// Adapted from anomalyco/hex (MIT License)
//
// Copyright (c) 2026 Christopher Langton
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import CoreML
import Foundation
import os

/// Per-dictation deadline calculation for CleanupTagger v3.
enum CleanupV3Budget: Equatable, Sendable {
    case warm(TimeInterval)
    case loading

    static let warmFirstWindow: TimeInterval = 0.350
    static let perAdditionalWindow: TimeInterval = 0.250
    static let loadingCap: TimeInterval = 1.000
    static let wordsPerWindow = 300

    static func forText(_ text: String, loaded: Bool) -> CleanupV3Budget {
        guard loaded else { return .loading }
        let windows = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { acc, line in
                let wordCount = line.split(whereSeparator: \.isWhitespace).count
                let lineWindows = wordCount == 0 ? 0 : ((wordCount + wordsPerWindow - 1) / wordsPerWindow)
                return acc + lineWindows
            }
        let extra = Double(max(0, windows - 1)) * perAdditionalWindow
        return .warm(min(loadingCap, warmFirstWindow + extra))
    }

    var duration: TimeInterval {
        switch self {
        case .warm(let seconds): seconds
        case .loading: Self.loadingCap
        }
    }
}

/// On-device schema-3 `CleanupTaggerV3.1` engine for macOS Resonant.
///
/// Downloads `HexCleanupTagger-3-macos.zip` into the shared FluidAudio model store under
/// `cleanup-v3/` in the background when missing, loads `CleanupTaggerV3.mlpackage` strictly on
/// `.cpuOnly`, warms on a dedicated serial queue, unloads after 5 minutes of inactivity or on
/// shutdown, and fails open within its time budget while preserving every newline break.
final class CleanupV3Engine: Sendable {
    static let shared = CleanupV3Engine()

    private static let log = Logger.resonant("CleanupV3Engine")
    private static let warmUpLine =
        "Um, so I was going to send the notes at two thirty, actually let's meet tomorrow."
    private static let defaultIdleUnloadInterval: TimeInterval = 900

    enum EngineError: Error, Equatable, LocalizedError {
        case emptyInput
        case deadlineExpired
        case terminating
        case badOutputShape(String)
        case missingAtomScores

        var errorDescription: String? {
            switch self {
            case .emptyInput:
                "the cleanup v3 model was given no words"
            case .deadlineExpired:
                "cleanup deadline expired"
            case .terminating:
                "cleanup v3 is shutting down"
            case .badOutputShape(let name):
                "the cleanup v3 model's \(name) has the wrong shape"
            case .missingAtomScores:
                "cleanup v3 missing atom scores"
            }
        }
    }

    typealias LineScorer = @Sendable (
        _ words: [String],
        _ asr: CleanupV3Asr,
        _ casual: Bool
    ) throws -> ([CleanupV3Logits], CleanupV3Config)

    private struct Loaded {
        let model: MLModel
        let tokenizer: BpeTokenizer
        let config: CleanupV3Config
    }

    private struct MutableState {
        var loaded: Loaded?
        var idleUnloadWorkItem: DispatchWorkItem?
        var isTerminating = false
        var terminationObserverID: UUID?
    }

    private let queue = DispatchQueue(label: "com.resonant.cleanup-tagger-v3", qos: .userInitiated)
    private let directory: URL
    private let modelsDirectory: URL
    private let usesDefaultDirectory: Bool
    private let mayDownload: @Sendable () async -> Bool
    private let injectedScorer: LineScorer?
    private let defaultBudgetOverride: TimeInterval?
    private let idleUnloadInterval: TimeInterval
    private let stateLock = OSAllocatedUnfairLock<MutableState>(uncheckedState: MutableState())

    init(
        directory: URL = CleanupV3ModelStore.defaultDirectory,
        modelsDirectory: URL = CleanupV3ModelStore.modelsDirectory,
        usesDefaultDirectory: Bool = CleanupV3ModelStore.usesDefaultDirectory,
        mayDownload: @escaping @Sendable () async -> Bool = CleanupV3ModelStore.defaultMayDownload,
        idleUnloadInterval: TimeInterval = CleanupV3Engine.defaultIdleUnloadInterval
    ) {
        self.directory = directory
        self.modelsDirectory = modelsDirectory
        self.usesDefaultDirectory = usesDefaultDirectory
        self.mayDownload = mayDownload
        self.injectedScorer = nil
        self.defaultBudgetOverride = nil
        self.idleUnloadInterval = idleUnloadInterval
        let observerID = AppTerminationGate.registerTeardownObserver { [weak self] in
            self?.drainAndUnloadForTermination() ?? true
        }
        stateLock.withLockUnchecked { state in
            state.terminationObserverID = observerID
            if AppTerminationGate.isTerminating {
                state.isTerminating = true
            }
        }
    }

    /// Deterministic test initializer exercising multi-line splitting, atomization,
    /// CRF decoding, safety vetoes, and seam rendering without weights on disk.
    init(scorer: @escaping LineScorer, budget: TimeInterval? = nil) {
        self.directory = CleanupV3ModelStore.defaultDirectory
        self.modelsDirectory = CleanupV3ModelStore.modelsDirectory
        self.usesDefaultDirectory = false
        self.mayDownload = { false }
        self.injectedScorer = scorer
        self.defaultBudgetOverride = budget
        self.idleUnloadInterval = CleanupV3Engine.defaultIdleUnloadInterval
    }

    deinit {
        let observerID = stateLock.withLockUnchecked { state -> UUID? in
            state.idleUnloadWorkItem?.cancel()
            state.idleUnloadWorkItem = nil
            let id = state.terminationObserverID
            state.terminationObserverID = nil
            return id
        }
        if let observerID {
            AppTerminationGate.unregisterTeardownObserver(observerID)
        }
    }

    private var isShuttingDown: Bool {
        AppTerminationGate.isTerminating || stateLock.withLockUnchecked { $0.isTerminating }
    }

    var isInstalled: Bool {
        if injectedScorer != nil { return true }
        return CleanupV3ModelStore.isInstalled(in: directory, requirePin: usesDefaultDirectory)
    }

    var isLoaded: Bool {
        stateLock.withLockUnchecked { $0.loaded != nil }
    }

    func prepare() {
        guard injectedScorer == nil, !isShuttingDown else { return }
        if CleanupV3ModelStore.isInstalled(in: directory, requirePin: usesDefaultDirectory) {
            warmInstalled()
        } else if usesDefaultDirectory {
            CleanupV3ModelStore.startInstall(
                modelsDir: modelsDirectory,
                mayDownload: mayDownload
            ) { [weak self] in
                self?.warmInstalled()
            }
        }
    }

    private func warmInstalled() {
        guard !isShuttingDown else { return }
        queue.async {
            guard !self.isShuttingDown else { return }
            do {
                _ = try self.loadedOnQueue()
            } catch {
                Self.log.warning("CleanupV3 warm load failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func unload() {
        queue.async {
            self.stateLock.withLockUnchecked { state in
                state.idleUnloadWorkItem?.cancel()
                state.idleUnloadWorkItem = nil
                state.loaded = nil
            }
        }
    }

    @discardableResult
    func drainAndUnloadForTermination(timeout: DispatchTimeInterval = .milliseconds(1500)) -> Bool {
        stateLock.withLockUnchecked { state in
            state.isTerminating = true
            state.idleUnloadWorkItem?.cancel()
            state.idleUnloadWorkItem = nil
        }
        let drained = DispatchSemaphore(value: 0)
        queue.async {
            self.stateLock.withLockUnchecked { state in
                state.loaded = nil
            }
            drained.signal()
        }
        return drained.wait(timeout: .now() + timeout) == .success
    }

    /// Synchronous, deadline-bounded cleanup for `PostProcessingPipeline.run(...)`.
    /// Fails open to `nil` when the model isn't installed or when the latency budget expires.
    func cleanSync(
        _ text: String,
        asr: CleanupV3Asr = .qwen3,
        removeFillers: Bool = true,
        removeFalseStarts: Bool = true,
        protectedTerms: [String] = [],
        formatting: CleanupV3FormattingPermissions = CleanupV3FormattingPermissions(),
        budget: TimeInterval? = nil
    ) -> String? {
        guard !isShuttingDown else { return nil }
        guard removeFillers || removeFalseStarts else { return nil }
        if injectedScorer == nil && !isLoaded && !CleanupV3ModelStore.isInstalled(in: directory, requirePin: usesDefaultDirectory) {
            prepare()
            return nil
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return text
        }

        let effectiveBudget = resolveBudget(for: text, explicit: budget)
        let nanos = Int64(max(1, (effectiveBudget * 1_000_000_000).rounded()))
        let deadline = ContinuousClock.now.advanced(by: .nanoseconds(nanos))
        let semaphore = DispatchSemaphore(value: 0)
        let resultLock = OSAllocatedUnfairLock<String?>(initialState: nil)

        queue.async {
            defer { semaphore.signal() }
            guard !self.isShuttingDown, ContinuousClock.now < deadline else { return }
            do {
                let result = try self.cleanOnQueue(
                    text,
                    asr: asr,
                    removeFillers: removeFillers,
                    removeFalseStarts: removeFalseStarts,
                    protectedTerms: protectedTerms,
                    formatting: formatting,
                    deadline: deadline
                )
                resultLock.withLock { $0 = result }
            } catch {
                resultLock.withLock { $0 = nil }
            }
        }

        _ = semaphore.wait(timeout: .now() + effectiveBudget)
        return resultLock.withLock { $0 }
    }

    func clean(
        _ text: String,
        asr: CleanupV3Asr = .qwen3,
        removeFillers: Bool = true,
        removeFalseStarts: Bool = true,
        protectedTerms: [String] = [],
        formatting: CleanupV3FormattingPermissions = CleanupV3FormattingPermissions(),
        within budget: TimeInterval? = nil
    ) async -> String? {
        guard !isShuttingDown, !Task.isCancelled else { return nil }
        guard removeFillers || removeFalseStarts else { return nil }
        if injectedScorer == nil && !isLoaded && !CleanupV3ModelStore.isInstalled(in: directory, requirePin: usesDefaultDirectory) {
            prepare()
            return nil
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return text
        }

        let effectiveBudget = resolveBudget(for: text, explicit: budget)
        let nanos = Int64(max(1, (effectiveBudget * 1_000_000_000).rounded()))
        let deadline = ContinuousClock.now.advanced(by: .nanoseconds(nanos))
        let flag = OnceFlag()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                self.queue.async {
                    guard flag.isUnclaimed,
                          !self.isShuttingDown,
                          ContinuousClock.now < deadline,
                          !Task.isCancelled else {
                        if flag.claim() {
                            continuation.resume(returning: nil)
                        }
                        return
                    }
                    let cleaned: String?
                    do {
                        cleaned = try self.cleanOnQueue(
                            text,
                            asr: asr,
                            removeFillers: removeFillers,
                            removeFalseStarts: removeFalseStarts,
                            protectedTerms: protectedTerms,
                            formatting: formatting,
                            deadline: deadline
                        )
                    } catch {
                        cleaned = nil
                    }
                    if flag.claim() {
                        continuation.resume(returning: cleaned)
                    }
                }
                let timeout = Task.detached(priority: .userInitiated) {
                    do {
                        try await Task.sleep(for: .nanoseconds(nanos))
                    } catch {
                        return
                    }
                    if flag.claim() {
                        continuation.resume(returning: nil)
                    }
                }
                flag.attach(timeout: timeout) {
                    continuation.resume(returning: nil)
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    private func resolveBudget(for text: String, explicit: TimeInterval?) -> TimeInterval {
        if let explicit {
            return explicit
        }
        if let defaultBudgetOverride {
            return defaultBudgetOverride
        }
        return CleanupV3Budget.forText(text, loaded: isLoaded).duration
    }

    /// Overlapping whole-word BPE window scoring with central-emission stitching.
    static func scoreWords(
        _ words: [String],
        tokenizer: BpeTokenizer,
        config: CleanupV3Config,
        asr: CleanupV3Asr,
        casual: Bool,
        deadline: ContinuousClock.Instant? = nil,
        shouldAbort: () -> Bool = { false },
        runWindow: ([Int32]) throws -> [[Float]]
    ) throws -> [CleanupV3Logits] {
        guard !words.isEmpty else { return [] }
        let prefix: [Int32]
        if config.prefixTokens {
            prefix = [
                try tokenizer.prefixID("<asr:\(asr.name)>"),
                try tokenizer.prefixID(casual ? "<style:casual>" : "<style:prose>"),
            ]
        } else {
            prefix = []
        }
        let maxTokens = min(512, config.maxSeqLen)
        var logits = [CleanupV3Logits](repeating: CleanupV3Logits(), count: words.count)
        var margins = [Int](repeating: 0, count: words.count)

        for window in tokenizer.overlapping(words: words, maxTokens: maxTokens, prefix: prefix, overlap: 16) {
            if shouldAbort() {
                throw EngineError.terminating
            }
            if let deadline, ContinuousClock.now >= deadline {
                throw EngineError.deadlineExpired
            }
            let heads = try runWindow(window.inputIDs)
            if shouldAbort() {
                throw EngineError.terminating
            }
            if let deadline, ContinuousClock.now >= deadline {
                throw EngineError.deadlineExpired
            }
            let tokenLogits = try CleanupV3Logits.fromHeads(heads, count: window.inputIDs.count)
            let windowCount = window.firstTokenPositions.count
            for (local, at) in window.firstTokenPositions.enumerated() {
                let wordIndex = window.wordRange.lowerBound + local
                let margin = min(local, windowCount - 1 - local) + 1
                if margin > margins[wordIndex] {
                    logits[wordIndex] = tokenLogits[at]
                    margins[wordIndex] = margin
                }
            }
        }

        if margins.contains(0) {
            throw EngineError.missingAtomScores
        }
        return logits
    }

    // MARK: - Queue-Isolated Pipeline

    private func scheduleIdleUnloadOnQueue() {
        let newItem: DispatchWorkItem?
        if idleUnloadInterval > 0 {
            newItem = DispatchWorkItem { [weak self] in
                self?.stateLock.withLockUnchecked { state in
                    state.loaded = nil
                    state.idleUnloadWorkItem = nil
                }
            }
        } else {
            newItem = nil
        }
        stateLock.withLockUnchecked { state in
            state.idleUnloadWorkItem?.cancel()
            state.idleUnloadWorkItem = newItem
        }
        if let newItem {
            queue.asyncAfter(deadline: .now() + idleUnloadInterval, execute: newItem)
        }
    }

    private func cleanOnQueue(
        _ text: String,
        asr: CleanupV3Asr,
        removeFillers: Bool,
        removeFalseStarts: Bool,
        protectedTerms: [String],
        formatting: CleanupV3FormattingPermissions,
        deadline: ContinuousClock.Instant
    ) throws -> String {
        guard !isShuttingDown else { throw EngineError.terminating }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let hasWords = lines.contains { line in
            line.unicodeScalars.contains { !$0.properties.isWhitespace }
        }
        guard hasWords else { return text }

        let protected = CleanupV3ProtectedTerms(protectedTerms)
        var cleanedLines: [String] = []
        cleanedLines.reserveCapacity(lines.count)
        for line in lines {
            guard !isShuttingDown else { throw EngineError.terminating }
            let atoms = CleanupV3Atoms(line)
            if atoms.items.isEmpty {
                cleanedLines.append(line)
                continue
            }
            let modelWords = atoms.modelWords()
            let (logits, config) = try scoreLineOnQueue(
                words: modelWords,
                asr: asr,
                casual: false,
                deadline: deadline
            )
            let (rendered, _, _) = try CleanupV3Decoder.decode(
                atoms: atoms,
                logits: logits,
                config: config,
                asr: asr,
                protectedTerms: protected,
                removeFillers: removeFillers,
                removeFalseStarts: removeFalseStarts,
                seamOnlyFormatting: true,
                formatting: formatting
            )
            cleanedLines.append(rendered)
        }

        if injectedScorer == nil, !isShuttingDown {
            scheduleIdleUnloadOnQueue()
        }
        return cleanedLines.joined(separator: "\n")
    }

    private func scoreLineOnQueue(
        words: [String],
        asr: CleanupV3Asr,
        casual: Bool,
        deadline: ContinuousClock.Instant
    ) throws -> ([CleanupV3Logits], CleanupV3Config) {
        guard !isShuttingDown else { throw EngineError.terminating }
        if let injectedScorer {
            return try injectedScorer(words, asr, casual)
        }
        let state = try loadedOnQueue()
        let logits = try Self.scoreWords(
            words,
            tokenizer: state.tokenizer,
            config: state.config,
            asr: asr,
            casual: casual,
            deadline: deadline,
            shouldAbort: { self.isShuttingDown }
        ) { inputIDs in
            try Self.runCoreML(model: state.model, inputIDs: inputIDs)
        }
        return (logits, state.config)
    }

    private func loadedOnQueue() throws -> Loaded {
        guard !isShuttingDown else { throw EngineError.terminating }
        if let existing = stateLock.withLockUnchecked({ $0.loaded }) {
            scheduleIdleUnloadOnQueue()
            return existing
        }

        let runtimeData = try Data(contentsOf: directory.appendingPathComponent(CleanupV3ModelStore.runtimeName))
        let config = try CleanupV3Config.parse(runtimeData)
        let tokenizerData = try Data(contentsOf: directory.appendingPathComponent(CleanupV3ModelStore.tokenizerName))
        let tokenizer = try BpeTokenizer.fromJSON(tokenizerData)

        if config.prefixTokens {
            for token in CleanupV3Config.requiredPrefixTokens {
                _ = try tokenizer.prefixID(token)
            }
        }

        guard !isShuttingDown else { throw EngineError.terminating }
        let compiledURL = try CleanupV3ModelStore.resolveCompiledModelURL(in: directory)
        let configuration = MLModelConfiguration()
        // Weight-only INT8 ModernBERT/GeGLU gives only 44% fixture agreement on
        // GPU/ANE versus 100% on .cpuOnly. This is a correctness lock, not a preference.
        configuration.computeUnits = .cpuOnly

        let model: MLModel
        do {
            model = try MLModel(contentsOf: compiledURL, configuration: configuration)
        } catch {
            if compiledURL.lastPathComponent.hasPrefix("CleanupTaggerV3.") {
                do {
                    try FileManager.default.removeItem(at: compiledURL)
                } catch {}
            }
            throw error
        }

        let warmWords = CleanupV3Atoms(Self.warmUpLine).modelWords()
        _ = try Self.scoreWords(
            warmWords,
            tokenizer: tokenizer,
            config: config,
            asr: .qwen3,
            casual: false,
            shouldAbort: { self.isShuttingDown }
        ) { ids in
            try Self.runCoreML(model: model, inputIDs: ids)
        }

        guard !isShuttingDown else { throw EngineError.terminating }
        let newState = Loaded(model: model, tokenizer: tokenizer, config: config)
        stateLock.withLockUnchecked { $0.loaded = newState }
        scheduleIdleUnloadOnQueue()
        return newState
    }

    private static func runCoreML(model: MLModel, inputIDs: [Int32]) throws -> [[Float]] {
        let count = inputIDs.count
        guard count > 0 else { throw EngineError.emptyInput }

        let ids = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
        let mask = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
        ids.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, strides in
            let step = strides[1]
            if step == 1, let base = buffer.baseAddress {
                inputIDs.withUnsafeBufferPointer { src in
                    if let srcBase = src.baseAddress { base.update(from: srcBase, count: count) }
                }
            } else {
                for position in 0..<count { buffer[position * step] = inputIDs[position] }
            }
        }
        mask.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, strides in
            let step = strides[1]
            if step == 1, let base = buffer.baseAddress {
                base.update(repeating: 1, count: count)
            } else {
                for position in 0..<count { buffer[position * step] = 1 }
            }
        }

        let input = try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: ids),
            "attention_mask": MLFeatureValue(multiArray: mask),
        ])
        let output = try model.prediction(from: input)

        return try zip(CleanupV3Config.outputs, CleanupV3Config.widths).map { name, width in
            try readHeadFlat(output, name: name, length: count, classes: width)
        }
    }

    private static func readHeadFlat(
        _ output: MLFeatureProvider,
        name: String,
        length: Int,
        classes: Int
    ) throws -> [Float] {
        guard let scores = output.featureValue(for: name)?.multiArrayValue,
              scores.shape.count == 3,
              scores.shape[0].intValue == 1,
              scores.shape[1].intValue == length,
              scores.shape[2].intValue == classes else {
            throw EngineError.badOutputShape(name)
        }
        let rowStride = scores.strides[1].intValue
        let classStride = scores.strides[2].intValue
        if scores.dataType == .float32 {
            return scores.withUnsafeBufferPointer(ofType: Float.self) { buffer in
                if classStride == 1 && rowStride == classes {
                    return Array(buffer.prefix(length * classes))
                }
                return [Float](unsafeUninitializedCapacity: length * classes) { out, outCount in
                    if classStride == 1, let dst = out.baseAddress, let src = buffer.baseAddress {
                        for row in 0..<length { (dst + row * classes).update(from: src + row * rowStride, count: classes) }
                    } else {
                        for row in 0..<length {
                            for col in 0..<classes { out[row * classes + col] = buffer[row * rowStride + col * classStride] }
                        }
                    }
                    outCount = length * classes
                }
            }
        }
        if scores.dataType == .float16 {
            return scores.withUnsafeBufferPointer(ofType: Float16.self) { buffer in
                [Float](unsafeUninitializedCapacity: length * classes) { out, outCount in
                    for row in 0..<length {
                        let dstBase = row * classes, srcBase = row * rowStride
                        for col in 0..<classes { out[dstBase + col] = Float(buffer[srcBase + col * classStride]) }
                    }
                    outCount = length * classes
                }
            }
        }
        var flat = [Float](repeating: 0, count: length * classes)
        for row in 0..<length {
            let dstBase = row * classes
            for col in 0..<classes {
                flat[dstBase + col] = scores[[0, NSNumber(value: row), NSNumber(value: col)]].floatValue
            }
        }
        return flat
    }
}

private final class OnceFlag: Sendable {
    private enum Phase: Sendable {
        case pending
        case claimed
        case cancelledUnresumed
    }

    private struct FlagState: Sendable {
        var phase: Phase = .pending
        var timeout: Task<Void, Never>?
        var onCancel: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock<FlagState>(initialState: FlagState())

    var isUnclaimed: Bool {
        state.withLock { $0.phase == .pending }
    }

    func claim() -> Bool {
        let (didClaim, timeoutToCancel): (Bool, Task<Void, Never>?) = state.withLock { s in
            guard s.phase == .pending else { return (false, nil) }
            s.phase = .claimed
            s.onCancel = nil
            let t = s.timeout
            s.timeout = nil
            return (true, t)
        }
        timeoutToCancel?.cancel()
        return didClaim
    }

    func attach(timeout: Task<Void, Never>, onCancel: @escaping @Sendable () -> Void) {
        enum AttachAction {
            case none
            case cancelTimeout
            case cancelTimeoutAndResume
        }
        let action: AttachAction = state.withLock { s in
            switch s.phase {
            case .pending:
                s.timeout = timeout
                s.onCancel = onCancel
                return .none
            case .claimed:
                return .cancelTimeout
            case .cancelledUnresumed:
                s.phase = .claimed
                return .cancelTimeoutAndResume
            }
        }
        switch action {
        case .none:
            break
        case .cancelTimeout:
            timeout.cancel()
        case .cancelTimeoutAndResume:
            timeout.cancel()
            onCancel()
        }
    }

    func cancel() {
        let (timeoutToCancel, handler): (Task<Void, Never>?, (@Sendable () -> Void)?) = state.withLock { s in
            guard s.phase == .pending else { return (nil, nil) }
            let t = s.timeout
            let h = s.onCancel
            s.timeout = nil
            s.onCancel = nil
            s.phase = h == nil ? .cancelledUnresumed : .claimed
            return (t, h)
        }
        timeoutToCancel?.cancel()
        handler?()
    }
}
