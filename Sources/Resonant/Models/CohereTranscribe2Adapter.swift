import Accelerate
import CTranscribe
import Darwin
import Defaults
import FluidAudio
import Foundation
import os

enum CohereTranscribe2TranscriptStyle: Sendable, Equatable {
    case clean
    case verbatim

    fileprivate var cValue: transcribe_transcript_style {
        switch self {
        case .clean: TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN
        case .verbatim: TRANSCRIBE_TRANSCRIPT_STYLE_VERBATIM
        }
    }
}

enum CohereTranscribe2LoadError: LocalizedError, Equatable {
    case corruptOrMissingFile(String)
    case resourceUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .corruptOrMissingFile(let message), .resourceUnavailable(let message):
            message
        }
    }
}

/// Wraps Cohere Transcribe 2 (`cohere-transcribe-2.0` and `cohere-transcribe-2.0-nano`)
/// via `CTranscribe.framework` (transcribe.cpp Q8_0 GGUF on Metal GPU with CPU fallback).
///
/// Supports 14 languages with native language auto-detection, 10 ms word-level timestamps,
/// verbatim/clean style controls, and energy-aware chunking for long audio.
/// Isolated behind the standard `Transcriber` protocol so it can later be swapped to
/// CoreML/ANE when upstream FluidAudio adds Cohere Transcribe 2 support.
final class CohereTranscribe2Adapter: LivePreviewCapableTranscriber, StreamingDictationTranscriber, @unchecked Sendable {

    enum Variant: String, CaseIterable, Sendable {
        case nano
        case large

        var modelID: String {
            switch self {
            case .nano: "cohere-transcribe-2-nano-q8"
            case .large: "cohere-transcribe-2-q8"
            }
        }

        var displayName: String {
            switch self {
            case .nano: "Cohere Transcribe 2 Nano"
            case .large: "Cohere Transcribe 2"
            }
        }

        var description: String {
            switch self {
            case .nano: "14 languages · auto-detect · 10 ms timings · Metal GPU · ~530 MB"
            case .large: "14 languages · auto-detect · 10 ms timings · Metal GPU · ~2.4 GB"
            }
        }

        var meetingDisplayName: String {
            switch self {
            case .nano: "Cohere Transcribe 2 Nano"
            case .large: "Cohere Transcribe 2"
            }
        }

        var meetingDescription: String {
            switch self {
            case .nano: "Fast 450M multilingual model with auto-detect and word timings across 14 languages."
            case .large: "Highest-accuracy 2B Cohere model with auto-detect and word timings across 14 languages."
            }
        }

        var downloadSizeText: String {
            switch self {
            case .nano: "~530 MB"
            case .large: "~2.4 GB"
            }
        }

        var modelURL: URL? {
            switch self {
            case .nano: URL(string: "https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano")
            case .large: URL(string: "https://huggingface.co/CohereLabs/cohere-transcribe-2.0")
            }
        }

        var cacheFolderName: String {
            switch self {
            case .nano: "cohere-transcribe-2.0-nano-gguf"
            case .large: "cohere-transcribe-2.0-gguf"
            }
        }

        var manifest: ModelFileManifest {
            switch self {
            case .nano: .cohereTranscribe2Nano
            case .large: .cohereTranscribe2Large
            }
        }

        var fileSpec: ModelFileManifest.File {
            manifest.files[0]
        }
    }

    static let supportedLanguages: Set<String> = [
        "ar", "de", "el", "en", "es", "fr", "it",
        "ja", "ko", "nl", "pl", "pt", "vi", "zh",
    ]

    static let shortClipAutoDetectThresholdSeconds: Double = 4.0
    private static let leadingAttachedPunctuation: Set<Character> = [
        ",", ".", "!", "?", ";", ":", ")", "]", "}", "%", "\u{2019}", "'",
    ]
    private static let log = Logger.resonant("CohereTranscribe2Adapter")

    private enum LoadWaiter {
        case pending(generation: UInt64)
        case attached(generation: UInt64, continuation: CheckedContinuation<Void, Error>)
        case finished(Result<Void, Error>)
    }

    let variant: Variant
    var id: String { variant.modelID }
    var displayName: String { variant.displayName }
    var description: String { variant.description }
    var downloadSizeBytes: Int64 { variant.manifest.totalBytes }
    var modelURL: URL? { variant.modelURL }
    var supportedLanguageCodes: Set<String> { Self.supportedLanguages }
    let supportsAutoLanguageDetection = true
    let requiresDownload = true
    let preservesVerifiedDownloadOnLoadTimeout = true

    var supportsLivePreview: Bool { variant == .nano }
    var supportsSpeculativeStreaming: Bool { variant == .nano }

    private let store: MeetingSharedModelStore
    private let lock = NSLock()
    private var handle: CohereTranscribe2Handle?
    private var holdingStoreRef = false
    private var loadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var loadWaiters: [UUID: LoadWaiter] = [:]

    init(variant: Variant, store: MeetingSharedModelStore = .shared) {
        self.variant = variant
        self.store = store
    }

    deinit {
        let shouldRelease = lock.withLock { () -> Bool in
            let wasHolding = holdingStoreRef
            holdingStoreRef = false
            handle = nil
            return wasHolding
        }
        if shouldRelease {
            let store = self.store
            let variant = self.variant
            Task { await store.releaseCohere2(variant: variant) }
        }
    }

    var isLoaded: Bool {
        lock.withLock { handle?.isUsable == true }
    }

    var hasHeldResources: Bool {
        lock.withLock { handle != nil || holdingStoreRef || loadTask != nil }
    }

    var isDownloaded: Bool {
        Self.isDownloaded(variant: variant)
    }

    func verifyDownloadedIntegrity() async throws -> DownloadedModelIntegrity {
        try await ResumableModelDownloader.verifyManifest(
            variant.manifest,
            in: Self.modelDirectory(for: variant)
        )
    }

    var onDiskCacheBytes: Int64 {
        let url = Self.modelFileURL(for: variant)
        let partialURL = URL(fileURLWithPath: url.path + ".partial")
        let present = ResumableModelDownloader.fileSize(url) + ResumableModelDownloader.fileSize(partialURL)
        return min(present, downloadSizeBytes)
    }

    static func modelDirectory(for variant: Variant) -> URL {
        MLModelConfigurationUtils.defaultModelsDirectory()
            .appendingPathComponent(variant.cacheFolderName, isDirectory: true)
    }

    static func modelFileURL(for variant: Variant) -> URL {
        modelDirectory(for: variant).appendingPathComponent(variant.fileSpec.path)
    }

    static func isDownloaded(variant: Variant) -> Bool {
        let url = modelFileURL(for: variant)
        return FileManager.default.fileExists(atPath: url.path)
            && ResumableModelDownloader.fileSize(url) == variant.fileSpec.size
    }

    /// Downloads only the verified GGUF file without instantiating the runtime,
    /// matching `CohereTranscribeAdapter` and `Qwen3AudioAdapter` so the
    /// meeting tab downloader can prepare weights without double-loading them.
    static func downloadFilesOnly(
        variant: Variant,
        onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void
    ) async throws {
        try await ModelDownloadLock.withLock(reportingWaitTo: onProgress) {
            onProgress(ModelDownloadProgress(fraction: 0, phase: .preparing))
            let parentDir = MLModelConfigurationUtils.defaultModelsDirectory()
            let dir = modelDirectory(for: variant)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            ModelCacheBackupExclusion.excludeDirectory(parentDir)
            ModelCacheBackupExclusion.excludeDirectory(dir)

            let downloader = ResumableModelDownloader(manifest: variant.manifest)
            try await downloader.download(to: dir) { completedBytes, totalBytes in
                let fraction = totalBytes > 0 ? Double(completedBytes) / Double(totalBytes) : 0
                onProgress(ModelDownloadProgress(fraction: min(fraction, 1), phase: .downloading))
            }
        }
    }

    static func loadHandle(
        variant: Variant,
        warmUp: Bool = true,
        preferGPU: Bool = CohereTranscribe2Handle.defaultPreferGPU
    ) async throws -> CohereTranscribe2Handle {
        guard !AppTerminationGate.isTerminating else {
            throw CancellationError()
        }
        guard isDownloaded(variant: variant) else {
            throw TranscriberError.notDownloaded
        }
        let modelURL = modelFileURL(for: variant)
        let loadedHandle = try await CohereTranscribe2Handle.open(
            modelURL: modelURL,
            preferringGPU: preferGPU
        )
        do {
            if warmUp {
                try await Self.warmUp(handle: loadedHandle)
            }
            return loadedHandle
        } catch {
            loadedHandle.closeAsync()
            throw error
        }
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        try await Self.downloadFilesOnly(variant: variant, onProgress: onProgress)
        onProgress(ModelDownloadProgress(fraction: 1.0, phase: .downloading))
    }

    func load() async throws {
        guard !AppTerminationGate.isTerminating else {
            throw CancellationError()
        }
        try Task.checkCancellation()
        guard isDownloaded else { throw TranscriberError.notDownloaded }

        let waiterID = UUID()
        let (shouldAwait, targetGeneration): (Bool, UInt64) = lock.withLock {
            if handle?.isUsable == true {
                return (false, 0)
            }
            if loadTask != nil {
                loadWaiters[waiterID] = .pending(generation: loadGeneration)
                return (true, loadGeneration)
            }
            let staleHandle = handle
            let releaseStaleRef = holdingStoreRef
            handle = nil
            holdingStoreRef = false

            loadGeneration &+= 1
            let generation = loadGeneration
            loadWaiters[waiterID] = .pending(generation: generation)

            let variant = self.variant
            let store = self.store
            let created = Task<Void, Never> { [weak self] in
                if let staleHandle {
                    await store.invalidateCohere2(variant: variant) { $0 === staleHandle }
                }
                if releaseStaleRef {
                    await store.releaseCohere2(variant: variant)
                }

                let outcome: Result<Void, Error>
                do {
                    try Task.checkCancellation()
                    let loaded = try await store.acquireCohere2(variant: variant)
                    guard let self else {
                        await store.releaseCohere2(variant: variant)
                        return
                    }
                    let (accepted, replacedRef): (Bool, Bool) = self.lock.withLock {
                        if self.loadGeneration == generation
                            && !Task.isCancelled
                            && !AppTerminationGate.isTerminating
                            && loaded.isUsable
                        {
                            let hadPreviousRef = self.holdingStoreRef
                            self.handle = loaded
                            self.holdingStoreRef = true
                            self.loadTask = nil
                            return (true, hadPreviousRef)
                        }
                        if self.loadGeneration == generation {
                            self.loadTask = nil
                        }
                        return (false, false)
                    }
                    if replacedRef {
                        await store.releaseCohere2(variant: variant)
                    }
                    if accepted {
                        outcome = .success(())
                    } else {
                        if !loaded.isUsable {
                            await store.invalidateCohere2(variant: variant) { $0 === loaded }
                        }
                        await store.releaseCohere2(variant: variant)
                        if !loaded.isUsable && !AppTerminationGate.isTerminating && !Task.isCancelled {
                            outcome = .failure(
                                CohereTranscribe2LoadError.resourceUnavailable("Cohere Transcribe 2 handle became unavailable during load.")
                            )
                        } else {
                            outcome = .failure(CancellationError())
                        }
                    }
                } catch {
                    self?.lock.withLock {
                        if self?.loadGeneration == generation {
                            self?.loadTask = nil
                        }
                    }
                    outcome = .failure(error)
                }
                self?.finishLoadWaiters(generation: generation, outcome: outcome)
            }
            loadTask = created
            return (true, generation)
        }

        guard shouldAwait else { return }
        try await awaitLoadWaiter(id: waiterID, generation: targetGeneration)
    }

    private func awaitLoadWaiter(id: UUID, generation: UInt64) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediateResult: Result<Void, Error>? = lock.withLock {
                    switch loadWaiters[id] {
                    case .pending:
                        loadWaiters[id] = .attached(generation: generation, continuation: continuation)
                        return nil
                    case .finished(let result):
                        loadWaiters.removeValue(forKey: id)
                        return result
                    case .attached, nil:
                        return .failure(CancellationError())
                    }
                }
                if let immediateResult {
                    continuation.resume(with: immediateResult)
                }
            }
        } onCancel: {
            cancelLoadWaiter(id: id, generation: generation)
        }
    }

    private func cancelLoadWaiter(id: UUID, generation: UInt64) {
        let (continuationToCancel, taskToCancel): (CheckedContinuation<Void, Error>?, Task<Void, Never>?) = lock.withLock {
            guard let entry = loadWaiters.removeValue(forKey: id) else {
                return (nil, nil)
            }
            let continuation: CheckedContinuation<Void, Error>?
            switch entry {
            case .pending, .finished:
                continuation = nil
            case .attached(_, let attachedContinuation):
                continuation = attachedContinuation
            }
            var cancelledTask: Task<Void, Never>?
            if loadGeneration == generation, loadTask != nil {
                let hasRemainingWaiter = loadWaiters.values.contains { waiter in
                    switch waiter {
                    case .pending(let g), .attached(let g, _):
                        return g == generation
                    case .finished:
                        return false
                    }
                }
                if !hasRemainingWaiter {
                    loadGeneration &+= 1
                    cancelledTask = loadTask
                    loadTask = nil
                }
            }
            return (continuation, cancelledTask)
        }
        continuationToCancel?.resume(throwing: CancellationError())
        taskToCancel?.cancel()
    }

    private func finishLoadWaiters(generation: UInt64, outcome: Result<Void, Error>) {
        let continuations: [CheckedContinuation<Void, Error>] = lock.withLock {
            var toResume: [CheckedContinuation<Void, Error>] = []
            for (id, waiter) in loadWaiters {
                switch waiter {
                case .pending(let g) where g == generation:
                    loadWaiters[id] = .finished(outcome)
                case .attached(let g, let continuation) where g == generation:
                    loadWaiters.removeValue(forKey: id)
                    toResume.append(continuation)
                default:
                    break
                }
            }
            return toResume
        }
        for continuation in continuations {
            continuation.resume(with: outcome)
        }
    }

    func transcribe(audioURL: URL, language: String? = nil) async throws -> String {
        if !isLoaded { try await load() }
        let prepared = try TranscriberAudioSupport.preparedInput(from: audioURL)
        return try await runTranscription(
            prepared: prepared,
            language: language,
            timestamps: TRANSCRIBE_TIMESTAMPS_NONE
        ).text
    }

    func transcribe(audioSamples: [Float], language: String? = nil) async throws -> String {
        if !isLoaded { try await load() }
        let prepared = try TranscriberAudioSupport.preparedInput(audioSamples)
        return try await runTranscription(
            prepared: prepared,
            language: language,
            timestamps: TRANSCRIBE_TIMESTAMPS_NONE
        ).text
    }

    func transcribeDetailed(audioURL: URL, language: String? = nil) async throws -> DetailedTranscription {
        if !isLoaded { try await load() }
        let prepared = try TranscriberAudioSupport.preparedInput(from: audioURL)
        return try await runTranscription(
            prepared: prepared,
            language: language,
            timestamps: TRANSCRIBE_TIMESTAMPS_WORD
        )
    }

    func transcribeDetailed(audioSamples: [Float], language: String? = nil) async throws -> DetailedTranscription {
        if !isLoaded { try await load() }
        let prepared = try TranscriberAudioSupport.preparedInput(audioSamples)
        return try await runTranscription(
            prepared: prepared,
            language: language,
            timestamps: TRANSCRIBE_TIMESTAMPS_WORD
        )
    }

    func makeDictationStream(language: String?) async throws -> any DictationStreamingDecoder {
        guard variant == .nano else {
            throw TranscriberError.transcriptionFailed("Cohere Transcribe 2 Large does not support speculative streaming.")
        }
        if !isLoaded {
            try await load()
        }
        let emitRollingPreview = Defaults[.liveTranscriptPreviewEnabled]
            || (Defaults[.liveFieldStreamingEnabled] && Defaults[.autoPasteEnabled])
        return try makeCohere2Stream(
            language: language,
            emitRollingPreview: emitRollingPreview
        )
    }

    func makeCohere2Stream(
        language: String?,
        emitRollingPreview: Bool,
        policy: CohereTranscribe2StreamingDecoder.Policy = .init(),
        isLivePreviewSystemAllowed: @escaping CohereTranscribe2StreamingDecoder.LivePreviewAllowedCheck = {
            SystemLoadLevel.resolve(
                thermalState: ProcessInfo.processInfo.thermalState,
                isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled
            ).allowsLiveTranscriptPreview
        },
        uptimeProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) throws -> CohereTranscribe2StreamingDecoder {
        guard variant == .nano else {
            throw TranscriberError.transcriptionFailed("Cohere Transcribe 2 Large does not support speculative streaming.")
        }
        guard let handle = lock.withLock({ handle }), handle.isUsable else {
            throw TranscriberError.notLoaded
        }
        let store = self.store
        let variant = self.variant
        let primedLanguages = Defaults[.primedLanguages]
        let style = Self.resolvedTranscriptStyle(
            removeFillersEnabled: Defaults[.removeFillersEnabled],
            removeFalseStartsEnabled: Defaults[.removeFalseStartsEnabled]
        )
        return CohereTranscribe2StreamingDecoder(
            policy: policy,
            explicitLanguage: language,
            primedLanguages: primedLanguages,
            style: style,
            emitRollingPreview: emitRollingPreview,
            decodeChunk: { [weak self] request in
                guard handle.isUsable else {
                    self?.releaseUnusableHandle(handle)
                    throw TranscriberError.notLoaded
                }
                do {
                    return try await handle.transcribe(
                        samples: request.samples,
                        languageHint: request.languageHint,
                        style: request.style,
                        timestamps: request.timestamps,
                        skipSilentChunks: request.skipSilentChunks
                    )
                } catch {
                    if !handle.isUsable {
                        self?.releaseUnusableHandle(handle)
                    }
                    throw error
                }
            },
            isMeetingBusy: {
                await store.cohere2RefCount(variant: variant) > 1
            },
            isLivePreviewSystemAllowed: isLivePreviewSystemAllowed,
            uptimeProvider: uptimeProvider
        )
    }

    /// Rolling live-preview decoder for Cohere Transcribe 2 Nano. Reuses the already-loaded
    /// Metal handle, yields when a live meeting shares the same handle, and cancels in-flight
    /// decodes via `CohereTranscribe2Handle`'s abort hook as soon as recording stops.
    func makePreviewDecoder(language: String?) -> DictationLivePreviewController.Decode? {
        guard variant == .nano else { return nil }
        guard let handle = lock.withLock({ handle }), handle.isUsable else { return nil }
        let store = self.store
        let variant = self.variant
        let primedLanguages = Defaults[.primedLanguages]
        let style = Self.resolvedTranscriptStyle(
            removeFillersEnabled: Defaults[.removeFillersEnabled],
            removeFalseStartsEnabled: Defaults[.removeFalseStartsEnabled]
        )
        return { [weak self] samples in
            try Task.checkCancellation()
            guard handle.isUsable else {
                self?.releaseUnusableHandle(handle)
                throw TranscriberError.notLoaded
            }
            // Skip preview ticks when a live meeting shares this handle so preview
            // decodes never queue ahead of meeting segments on the serial computeQueue.
            if await store.cohere2RefCount(variant: variant) > 1 {
                return []
            }
            let prepared = try TranscriberAudioSupport.preparedInput(samples)
            let rawDurationSeconds = Double(prepared.originalSampleCount) / Double(DictationAudioAnalyzer.sampleRate)
            let hint = Self.resolvedLanguageHint(
                language,
                durationSeconds: rawDurationSeconds,
                primedLanguages: primedLanguages
            )
            let result: CohereTranscribe2Handle.Result
            do {
                result = try await handle.transcribe(
                    samples: prepared.preparedSamples,
                    languageHint: hint,
                    style: style,
                    timestamps: TRANSCRIBE_TIMESTAMPS_WORD
                )
            } catch {
                if !handle.isUsable {
                    self?.releaseUnusableHandle(handle)
                }
                throw error
            }
            try Task.checkCancellation()
            let effectiveLanguage = hint ?? result.detectedLanguage
            let timings = Self.tokenTimings(from: result.words, language: effectiveLanguage)
            return TranscriberAudioSupport.normalizedTokenTimings(timings, for: prepared)
        }
    }

    private func releaseUnusableHandle(_ broken: CohereTranscribe2Handle) {
        let shouldRelease = lock.withLock { () -> Bool in
            guard handle === broken else { return false }
            let wasHolding = holdingStoreRef
            handle = nil
            holdingStoreRef = false
            return wasHolding
        }
        let store = self.store
        let variant = self.variant
        Task {
            await store.invalidateCohere2(variant: variant) { $0 === broken }
            if shouldRelease {
                await store.releaseCohere2(variant: variant)
            }
        }
    }

    func unload() {
        let (taskToCancel, continuationsToCancel, releaseHandle, shouldRelease) = lock.withLock {
            () -> (Task<Void, Never>?, [CheckedContinuation<Void, Error>], TranscriberAudioSupport.OffMainReleaseHandle?, Bool) in
            loadGeneration &+= 1
            let t = loadTask
            loadTask = nil
            var continuations: [CheckedContinuation<Void, Error>] = []
            for waiter in loadWaiters.values {
                if case .attached(_, let continuation) = waiter {
                    continuations.append(continuation)
                }
            }
            loadWaiters.removeAll()
            let detached = TranscriberAudioSupport.detachForOffMainRelease(&handle)
            let wasHolding = holdingStoreRef
            holdingStoreRef = false
            return (t, continuations, detached, wasHolding)
        }
        for continuation in continuationsToCancel {
            continuation.resume(throwing: CancellationError())
        }
        TranscriberAudioSupport.releaseOffMain(releaseHandle)
        taskToCancel?.cancel()
        if shouldRelease {
            let store = self.store
            let variant = self.variant
            Task { await store.releaseCohere2(variant: variant) }
        }
    }

    func purgeDownloadedModel() {
        unload()
        Self.log.info("Purging Cohere Transcribe 2 (\(self.variant.rawValue, privacy: .public)) cache")
        try? FileManager.default.removeItem(at: Self.modelDirectory(for: variant))
    }

    // MARK: - Transcription

    private static func warmUp(handle: CohereTranscribe2Handle) async throws {
        try Task.checkCancellation()
        let silence = [Float](repeating: 0, count: TranscriberAudioSupport.minimumSampleCount)
        do {
            _ = try await handle.transcribe(
                samples: silence,
                languageHint: "en",
                style: .clean,
                timestamps: TRANSCRIBE_TIMESTAMPS_NONE,
                skipSilentChunks: false
            )
        } catch is CancellationError {
            if !handle.isUsable && !AppTerminationGate.isTerminating {
                throw CohereTranscribe2LoadError.resourceUnavailable("Cohere Transcribe 2 failed backend warm-up.")
            }
            throw CancellationError()
        } catch {
            if !handle.isUsable {
                throw CohereTranscribe2LoadError.resourceUnavailable(
                    "Cohere Transcribe 2 failed backend warm-up: \(error.localizedDescription)"
                )
            }
            log.debug("Cohere Transcribe 2 warm-up pass skipped: \(error.localizedDescription, privacy: .private)")
        }
        try Task.checkCancellation()
    }

    private func runTranscription(
        prepared: TranscriberAudioSupport.PreparedInput,
        language: String?,
        timestamps: transcribe_timestamp_kind
    ) async throws -> DetailedTranscription {
        guard !AppTerminationGate.isTerminating else {
            throw CancellationError()
        }
        guard let handle = lock.withLock({ handle }), handle.isUsable else {
            if let broken = lock.withLock({ handle }) {
                releaseUnusableHandle(broken)
            } else {
                unload()
            }
            throw TranscriberError.notLoaded
        }

        let rawDurationSeconds = Double(prepared.originalSampleCount) / Double(DictationAudioAnalyzer.sampleRate)
        let hint = Self.resolvedLanguageHint(
            language,
            durationSeconds: rawDurationSeconds,
            primedLanguages: Defaults[.primedLanguages]
        )
        let style = Self.resolvedTranscriptStyle(
            removeFillersEnabled: Defaults[.removeFillersEnabled],
            removeFalseStartsEnabled: Defaults[.removeFalseStartsEnabled]
        )

        let result: CohereTranscribe2Handle.Result
        do {
            result = try await handle.transcribe(
                samples: prepared.preparedSamples,
                languageHint: hint,
                style: style,
                timestamps: timestamps
            )
        } catch {
            if !handle.isUsable {
                releaseUnusableHandle(handle)
            }
            throw error
        }

        let effectiveLanguage = hint ?? result.detectedLanguage
        let timings = timestamps == TRANSCRIBE_TIMESTAMPS_NONE
            ? []
            : Self.tokenTimings(from: result.words, language: effectiveLanguage)
        return DetailedTranscription(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            tokenTimings: TranscriberAudioSupport.normalizedTokenTimings(timings, for: prepared)
        )
    }

    // MARK: - Pure Helpers

    /// Maps Resonant's dictation cleanup toggles to Cohere Transcribe 2's native
    /// transcript style. Cohere's `<|clean|>` strips both fillers and false starts,
    /// so `.clean` runs only when both toggles are enabled; otherwise `.verbatim`
    /// preserves speech so downstream `FillerRemover` can honor each toggle individually.
    static func resolvedTranscriptStyle(
        removeFillersEnabled: Bool,
        removeFalseStartsEnabled: Bool
    ) -> CohereTranscribe2TranscriptStyle {
        (removeFillersEnabled && removeFalseStartsEnabled) ? .clean : .verbatim
    }

    static func normalizedBaseLanguageCode(_ code: String?) -> String? {
        guard let raw = code?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower == "auto" { return nil }
        let base = lower.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? lower
        return base.isEmpty ? nil : base
    }

    /// Resolves the language hint to pass to Cohere Transcribe 2.
    /// Per CohereLabs/cohere-transcribe-2.0, auto-detect matches explicit prompting
    /// on audio >= 4 s, while clips under 4 s benefit from an unambiguous primed hint.
    static func resolvedLanguageHint(
        _ language: String?,
        durationSeconds: Double,
        primedLanguages: [String]
    ) -> String? {
        if let explicit = normalizedBaseLanguageCode(language) {
            return supportedLanguages.contains(explicit) ? explicit : nil
        }
        guard durationSeconds < shortClipAutoDetectThresholdSeconds else {
            return nil
        }
        var uniqueSupported: [String] = []
        for candidate in primedLanguages {
            guard let normalized = normalizedBaseLanguageCode(candidate),
                  supportedLanguages.contains(normalized),
                  !uniqueSupported.contains(normalized)
            else {
                continue
            }
            uniqueSupported.append(normalized)
        }
        return uniqueSupported.count == 1 ? uniqueSupported[0] : nil
    }

    static func isCJKCharacter(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3000...0x303F,
             0x3040...0x309F,
             0x30A0...0x30FF,
             0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xFF00...0xFFEF:
            return true
        default:
            return false
        }
    }

    static func shouldInsertSpace(between previous: String, and next: String) -> Bool {
        guard let prevLast = previous.last, let nextFirst = next.first else { return false }
        if leadingAttachedPunctuation.contains(nextFirst) { return false }
        if isCJKCharacter(prevLast) || isCJKCharacter(nextFirst) { return false }
        return true
    }

    static func joinChunkTexts(_ parts: [String]) -> String {
        var combined = ""
        for raw in parts {
            let part = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !part.isEmpty else { continue }
            if shouldInsertSpace(between: combined, and: part) {
                combined += " "
            }
            combined += part
        }
        return combined
    }

    static func tokenTimings(
        from words: [CohereTranscribe2Handle.RawWord],
        language _: String?
    ) -> [TranscriptTokenTiming] {
        guard !words.isEmpty else { return [] }
        var result: [TranscriptTokenTiming] = []
        result.reserveCapacity(words.count)
        var lastTokenText = ""

        for word in words {
            let trimmed = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let tokenText = shouldInsertSpace(between: lastTokenText, and: trimmed)
                ? " \(trimmed)"
                : trimmed
            lastTokenText = trimmed

            let start = max(0, word.startTime)
            let end = max(start, word.endTime)
            result.append(TranscriptTokenTiming(token: tokenText, startTime: start, endTime: end))
        }
        return result
    }

    static let silencePeakFrameRMSThreshold: Float = 3e-4

    private static func frameMeanSquareExcludingPeak(_ samples: [Float], range: Range<Int>) -> Float {
        let count = range.count
        if count > 1 {
            var sumSq: Float = 0
            var maxMag: Float = 0
            samples.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                let ptr = base + range.lowerBound
                vDSP_svesq(ptr, 1, &sumSq, vDSP_Length(count))
                vDSP_maxmgv(ptr, 1, &maxMag, vDSP_Length(count))
            }
            if sumSq.isFinite && maxMag.isFinite {
                let remaining = max(0.0, Double(sumSq) - Double(maxMag) * Double(maxMag))
                return Float(remaining / Double(count - 1))
            }
        }
        var sumSq = 0.0
        var maxSq = 0.0
        var finiteCount = 0
        for index in range {
            let sample = samples[index]
            if sample.isFinite {
                let sq = Double(sample) * Double(sample)
                sumSq += sq
                if sq > maxSq { maxSq = sq }
                finiteCount += 1
            }
        }
        guard finiteCount > 0 else { return 0 }
        return finiteCount == 1 ? Float(sumSq) : Float((sumSq - maxSq) / Double(finiteCount - 1))
    }

    /// Returns `true` when every 20 ms window sits below `silencePeakFrameRMSThreshold`
    /// (~-70 dBFS) after excluding each window's single largest sample, blocking
    /// digital silence and isolated clicks while keeping quiet whispers.
    static func isSilentAudio(_ samples: [Float], sampleRate: Int = 16_000) -> Bool {
        guard !samples.isEmpty else { return true }
        let frameSize = max(1, sampleRate / 50)
        let hopSize = max(1, sampleRate / 100)
        let thresholdSquared = silencePeakFrameRMSThreshold * silencePeakFrameRMSThreshold
        if samples.count < frameSize {
            return frameMeanSquareExcludingPeak(samples, range: 0..<samples.count) < thresholdSquared
        }
        var offset = 0
        while offset + frameSize <= samples.count {
            if frameMeanSquareExcludingPeak(samples, range: offset..<(offset + frameSize)) >= thresholdSquared {
                return false
            }
            offset += hopSize
        }
        let tailStart = samples.count - frameSize
        if tailStart > offset - hopSize {
            if frameMeanSquareExcludingPeak(samples, range: tailStart..<samples.count) >= thresholdSquared {
                return false
            }
        }
        return true
    }

    static func resolvedCPUThreadCount(
        perfLevel0PhysicalCores: Int?,
        physicalCores: Int?,
        activeProcessorCount: Int
    ) -> Int {
        let preferred: Int
        if let pCores = perfLevel0PhysicalCores, pCores > 0 {
            preferred = pCores
        } else if let phys = physicalCores, phys > 0 {
            preferred = phys
        } else {
            preferred = activeProcessorCount
        }
        return min(8, max(1, preferred))
    }

    static func optimalCPUThreadCount() -> Int {
        resolvedCPUThreadCount(
            perfLevel0PhysicalCores: sysctlInt("hw.perflevel0.physicalcpu"),
            physicalCores: sysctlInt("hw.physicalcpu"),
            activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount
        )
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0, value > 0 else {
            return nil
        }
        return Int(value)
    }

    /// Computes a safe restart offset when `transcribe_run` truncates or hits repetition.
    /// Returns `nil` when no progress can safely advance past the decoded prefix.
    static func truncationContinuationStartSample(
        sliceCount: Int,
        words: [CohereTranscribe2Handle.RawWord],
        sampleRate: Int = 16_000
    ) -> Int? {
        guard !words.isEmpty, sliceCount > 0 else { return nil }
        let maxEndSeconds = words.map(\.endTime).max() ?? 0
        let nextSample = Int((max(0, maxEndSeconds) * Double(sampleRate)).rounded())
        let minAdvance = sampleRate / 5      // 200 ms forward progress
        let minRemaining = (sampleRate * 2) / 5 // 400 ms remaining tail worth decoding
        guard nextSample >= minAdvance, sliceCount - nextSample >= minRemaining else {
            return nil
        }
        return nextSample
    }

    /// Determines whether a truncated chunk that cannot continue from a usable timestamp
    /// should fall back to midpoint bisection (>= 4 s ensures each half stays >= 2 s).
    static func shouldBisectTruncatedChunk(
        sliceCount: Int,
        continuationStartSample: Int?,
        sampleRate: Int = 16_000
    ) -> Bool {
        continuationStartSample == nil && sliceCount >= 4 * sampleRate
    }

    /// Splits audio exceeding `maxChunkSamples` at low-energy boundaries, balancing the
    /// final split near the midpoint so no short unpadded tail chunk is produced.
    static func splitAudioRanges(
        samples: [Float],
        maxChunkSamples: Int,
        sampleRate: Int = 16_000
    ) -> [Range<Int>] {
        guard !samples.isEmpty else { return [] }
        guard maxChunkSamples > 0, samples.count > maxChunkSamples else {
            return [0..<samples.count]
        }

        let hopSamples = max(1, sampleRate / 20) // 50 ms RMS windows
        let minChunkSamples = min(maxChunkSamples / 2, 2 * sampleRate)
        let searchSpan = min(5 * sampleRate, max(hopSamples, maxChunkSamples / 4))
        var ranges: [Range<Int>] = []
        var start = 0

        while start < samples.count {
            let remaining = samples.count - start
            if remaining <= maxChunkSamples {
                ranges.append(start..<samples.count)
                break
            }

            let windowLow: Int
            let windowHigh: Int
            if remaining <= 2 * maxChunkSamples {
                let mid = start + remaining / 2
                let halfSpan = max(hopSamples, searchSpan / 2)
                windowLow = max(start + minChunkSamples, mid - halfSpan)
                windowHigh = min(start + maxChunkSamples, samples.count - minChunkSamples, mid + halfSpan)
            } else {
                let hardEnd = min(samples.count - minChunkSamples, start + maxChunkSamples)
                windowLow = max(start + minChunkSamples, hardEnd - searchSpan)
                windowHigh = hardEnd
            }

            var bestSplit = min(windowHigh, start + maxChunkSamples)
            if windowHigh - windowLow >= hopSamples {
                var bestRMS = Float.greatestFiniteMagnitude
                var windowStart = windowLow
                while windowStart + hopSamples <= windowHigh {
                    var sumSquares: Float = 0
                    for idx in windowStart..<(windowStart + hopSamples) {
                        let sample = samples[idx]
                        sumSquares += sample * sample
                    }
                    let rms = (sumSquares / Float(hopSamples)).squareRoot()
                    if rms < bestRMS {
                        bestRMS = rms
                        bestSplit = windowStart + hopSamples / 2
                    }
                    windowStart += hopSamples
                }
            }

            let upperLimit = max(start + 1, samples.count - minChunkSamples)
            let split = min(upperLimit, max(start + max(1, minChunkSamples), bestSplit))
            ranges.append(start..<split)
            start = split
        }

        return ranges
    }
}

// MARK: - CTranscribe Runtime Handle

/// Owns a loaded `transcribe_model` and `transcribe_session`, serializing all
/// native load/compute/teardown onto a dedicated serial queue (required by transcribe.cpp 0.x).
final class CohereTranscribe2Handle: @unchecked Sendable {

    enum LifecycleState: Sendable, Equatable {
        case initializing
        case ready
        case recovering
        case failed
        case closed
    }

    struct RawWord: Sendable, Equatable {
        let text: String
        let startTime: Double
        let endTime: Double
    }

    struct Result: Sendable, Equatable {
        let text: String
        let detectedLanguage: String?
        let words: [RawWord]
        let wasTruncated: Bool
    }

    private final class AbortFlag: @unchecked Sendable {
        private let aborted = OSAllocatedUnfairLock(initialState: false)
        var isAborted: Bool { aborted.withLock { $0 } }
        func abort() { aborted.withLock { $0 = true } }
    }

    private enum BackendFailure: Error {
        case runtimeBackendError(String)
    }

    #if arch(arm64)
    static let defaultPreferGPU = true
    #else
    static let defaultPreferGPU = false
    #endif

    private static let cLog = Logger.resonant("CTranscribe")
    private static let log = Logger.resonant("CohereTranscribe2Handle")
    private static let lastLogLevel = OSAllocatedUnfairLock<transcribe_log_level>(initialState: TRANSCRIBE_LOG_LEVEL_INFO)

    private static let installLogSinkOnce: Void = {
        let callback: transcribe_log_callback = { level, msg, _ in
            guard let msg else { return }
            let text = String(cString: msg).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let effectiveLevel: transcribe_log_level
            if level == TRANSCRIBE_LOG_LEVEL_CONT {
                effectiveLevel = CohereTranscribe2Handle.lastLogLevel.withLock { $0 }
            } else {
                CohereTranscribe2Handle.lastLogLevel.withLock { $0 = level }
                effectiveLevel = level
            }
            switch effectiveLevel {
            case TRANSCRIBE_LOG_LEVEL_ERROR:
                CohereTranscribe2Handle.cLog.error("\(text, privacy: .private)")
            case TRANSCRIBE_LOG_LEVEL_WARN:
                CohereTranscribe2Handle.cLog.warning("\(text, privacy: .private)")
            default:
                break
            }
        }
        transcribe_log_set(callback, nil)
    }()

    private let modelURL: URL
    private let computeQueue = DispatchQueue(label: "com.resonant.cohere2.compute", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()
    private let lifecycleState = OSAllocatedUnfairLock<LifecycleState>(initialState: .initializing)
    private let activeAbortFlag = OSAllocatedUnfairLock<AbortFlag?>(initialState: nil)
    private let terminationObserverLock = OSAllocatedUnfairLock<UUID?>(initialState: nil)
    private var model: OpaquePointer?
    private var session: OpaquePointer?
    private var activeBackendRequest: transcribe_backend_request = TRANSCRIBE_BACKEND_AUTO
    private var effectiveMaxAudioMs: Int64 = 0

    var isUsable: Bool {
        guard !AppTerminationGate.isTerminating else { return false }
        return lifecycleState.withLock { $0 == .ready || $0 == .recovering }
    }

    static func open(
        modelURL: URL,
        preferringGPU: Bool = CohereTranscribe2Handle.defaultPreferGPU
    ) async throws -> CohereTranscribe2Handle {
        guard !AppTerminationGate.isTerminating else {
            throw CancellationError()
        }
        _ = Self.installLogSinkOnce
        let handle = CohereTranscribe2Handle(deferredInitModelURL: modelURL)
        try await handle.initializeOnComputeQueue(preferringGPU: preferringGPU)
        return handle
    }

    private init(deferredInitModelURL modelURL: URL) {
        self.modelURL = modelURL
        self.computeQueue.setSpecific(key: queueKey, value: ())
    }

    deinit {
        unregisterTerminationObserver()
        lifecycleState.withLock { $0 = .closed }
        freeNativeHandles()
    }

    private func unregisterTerminationObserver() {
        if let observerID = terminationObserverLock.withLock({ id -> UUID? in
            let current = id
            id = nil
            return current
        }) {
            AppTerminationGate.unregisterTeardownObserver(observerID)
        }
    }

    func closeAsync() {
        lifecycleState.withLock { $0 = .closed }
        activeAbortFlag.withLock { $0 }?.abort()
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            freeNativeHandles()
            unregisterTerminationObserver()
        } else {
            // Keep the termination observer registered until `computeQueue` actually drains so an
            // in-flight stuck driver load still forces the bounded `_exit(0)` shutdown path on quit.
            computeQueue.async { [self] in
                self.freeNativeHandles()
                self.unregisterTerminationObserver()
            }
        }
    }

    /// Synchronously aborts any active compute and frees native ggml/Metal resources on
    /// `computeQueue` before process `exit()` tears down C++ static destructors.
    func closeSynchronously(timeout: DispatchTimeInterval = .seconds(3)) -> Bool {
        lifecycleState.withLock { $0 = .closed }
        activeAbortFlag.withLock { $0 }?.abort()

        if DispatchQueue.getSpecific(key: queueKey) != nil {
            freeNativeHandles()
            unregisterTerminationObserver()
            return true
        }

        let semaphore = DispatchSemaphore(value: 0)
        computeQueue.async { [self] in
            self.freeNativeHandles()
            self.unregisterTerminationObserver()
            semaphore.signal()
        }
        return semaphore.wait(timeout: .now() + timeout) == .success
    }

    func transcribe(
        samples: [Float],
        languageHint: String?,
        style: CohereTranscribe2TranscriptStyle,
        timestamps: transcribe_timestamp_kind = TRANSCRIBE_TIMESTAMPS_WORD,
        skipSilentChunks: Bool = true
    ) async throws -> Result {
        guard !AppTerminationGate.isTerminating else {
            throw CancellationError()
        }
        guard !samples.isEmpty else {
            return Result(text: "", detectedLanguage: nil, words: [], wasTruncated: false)
        }

        let abortFlag = AbortFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                computeQueue.async {
                    do {
                        let output = try self.runOnComputeQueue(
                            samples: samples,
                            languageHint: languageHint,
                            transcriptStyle: style.cValue,
                            timestamps: timestamps,
                            skipSilentChunks: skipSilentChunks,
                            abortFlag: abortFlag
                        )
                        continuation.resume(returning: output)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            abortFlag.abort()
        }
    }

    // MARK: - Queue-Confined Native Access

    private func initializeOnComputeQueue(preferringGPU: Bool) async throws {
        try Task.checkCancellation()
        // Register before dispatching so a quit during load still drains computeQueue cleanly.
        let observerID = AppTerminationGate.registerTeardownObserver { [weak self] in
            self?.closeSynchronously(timeout: .seconds(3)) ?? true
        }
        let installed = terminationObserverLock.withLock { current -> Bool in
            guard lifecycleState.withLock({ $0 != .closed }) && !AppTerminationGate.isTerminating else {
                return false
            }
            current = observerID
            return true
        }
        if !installed {
            AppTerminationGate.unregisterTeardownObserver(observerID)
            throw CancellationError()
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                computeQueue.async {
                    do {
                        guard !AppTerminationGate.isTerminating,
                              self.lifecycleState.withLock({ $0 != .closed })
                        else {
                            self.freeNativeHandles()
                            throw CancellationError()
                        }
                        try self.loadModelAndSession(preferringGPU: preferringGPU)
                        if AppTerminationGate.isTerminating || self.lifecycleState.withLock({ $0 == .closed }) {
                            self.freeNativeHandles()
                            throw CancellationError()
                        }
                        continuation.resume(returning: ())
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            self.closeAsync()
        }
    }

    private func freeNativeHandles() {
        if let existingSession = session {
            transcribe_set_abort_callback(existingSession, nil, nil)
            transcribe_session_free(existingSession)
            session = nil
        }
        if let existingModel = model {
            transcribe_model_free(existingModel)
            model = nil
        }
    }

    private func loadModelAndSession(preferringGPU: Bool) throws {
        freeNativeHandles()

        let candidates: [transcribe_backend_request] = preferringGPU
            ? [TRANSCRIBE_BACKEND_AUTO, TRANSCRIBE_BACKEND_CPU_ACCEL, TRANSCRIBE_BACKEND_CPU]
            : [TRANSCRIBE_BACKEND_CPU_ACCEL, TRANSCRIBE_BACKEND_CPU]

        var loadedModel: OpaquePointer?
        var createdSession: OpaquePointer?
        var resolvedBackend = TRANSCRIBE_BACKEND_CPU
        var lastError: Error?
        let threadCount = Int32(CohereTranscribe2Adapter.optimalCPUThreadCount())

        for backend in candidates {
            if AppTerminationGate.isTerminating || lifecycleState.withLock({ $0 == .closed }) {
                throw CancellationError()
            }
            var loadParams = transcribe_model_load_params()
            transcribe_model_load_params_init(&loadParams)
            loadParams.backend = backend

            var candidateModel: OpaquePointer?
            let status = modelURL.path.withCString { cPath in
                transcribe_model_load_file(cPath, &loadParams, &candidateModel)
            }
            guard status == TRANSCRIBE_OK, let candidateModel else {
                if let candidateModel {
                    transcribe_model_free(candidateModel)
                }
                switch status {
                case TRANSCRIBE_ERR_BACKEND, TRANSCRIBE_ERR_OOM:
                    lastError = Self.loadError(for: status)
                    Self.log.warning("Backend \(backend.rawValue) unavailable during load; falling back")
                    continue
                default:
                    throw Self.loadError(for: status)
                }
            }

            if AppTerminationGate.isTerminating || lifecycleState.withLock({ $0 == .closed }) {
                transcribe_model_free(candidateModel)
                throw CancellationError()
            }

            var sessionParams = transcribe_session_params()
            transcribe_session_params_init(&sessionParams)
            sessionParams.n_threads = threadCount
            var candidateSession: OpaquePointer?
            let sessionStatus = transcribe_session_init(candidateModel, &sessionParams, &candidateSession)
            if sessionStatus == TRANSCRIBE_OK, let candidateSession {
                loadedModel = candidateModel
                createdSession = candidateSession
                resolvedBackend = backend
                break
            }
            if let candidateSession {
                transcribe_session_free(candidateSession)
            }
            transcribe_model_free(candidateModel)
            let sessionMessage = Self.statusDescription(sessionStatus)
            if sessionStatus == TRANSCRIBE_ERR_BACKEND || sessionStatus == TRANSCRIBE_ERR_OOM {
                lastError = CohereTranscribe2LoadError.resourceUnavailable(
                    "Unable to initialize Cohere Transcribe 2 session (\(sessionMessage))."
                )
                Self.log.warning("Session init failed on backend \(backend.rawValue) (\(sessionMessage, privacy: .public)); falling back")
                continue
            }
            throw CohereTranscribe2LoadError.resourceUnavailable(
                "Unable to initialize Cohere Transcribe 2 session (\(sessionMessage))."
            )
        }

        guard let loadedModel, let createdSession else {
            throw lastError ?? CohereTranscribe2LoadError.resourceUnavailable("Unable to load Cohere Transcribe 2 model.")
        }

        self.model = loadedModel
        self.session = createdSession
        self.activeBackendRequest = resolvedBackend
        self.effectiveMaxAudioMs = Self.queryMaxAudioMs(model: loadedModel, session: createdSession)
        lifecycleState.withLock { current in
            if current != .closed {
                current = .ready
            }
        }

        let actualBackend = transcribe_model_backend(loadedModel).map { String(cString: $0) } ?? "unknown"
        Self.log.info(
            "Loaded Cohere Transcribe 2 on backend=\(actualBackend, privacy: .public) nThreads=\(threadCount, privacy: .public) maxAudioMs=\(self.effectiveMaxAudioMs, privacy: .public)"
        )
    }

    private func runOnComputeQueue(
        samples: [Float],
        languageHint: String?,
        transcriptStyle: transcribe_transcript_style,
        timestamps: transcribe_timestamp_kind,
        skipSilentChunks: Bool,
        abortFlag: AbortFlag
    ) throws -> Result {
        if abortFlag.isAborted || AppTerminationGate.isTerminating {
            throw CancellationError()
        }
        guard isUsable else {
            throw TranscriberError.notLoaded
        }

        activeAbortFlag.withLock { $0 = abortFlag }
        defer {
            activeAbortFlag.withLock { $0 = nil }
        }

        let maxChunkSamples: Int
        if effectiveMaxAudioMs > 0 {
            let headroomSamples = 16_000
            let budgetSamples = Int(Double(effectiveMaxAudioMs) * 16.0)
            maxChunkSamples = max(32_000, budgetSamples - headroomSamples)
        } else {
            maxChunkSamples = samples.count
        }

        let ranges = CohereTranscribe2Adapter.splitAudioRanges(
            samples: samples,
            maxChunkSamples: maxChunkSamples,
            sampleRate: 16_000
        )

        var chunkTexts: [String] = []
        chunkTexts.reserveCapacity(ranges.count)
        var allWords: [RawWord] = []
        var detectedLanguage: String?

        for range in ranges {
            if abortFlag.isAborted || AppTerminationGate.isTerminating {
                throw CancellationError()
            }
            let slice = (range.lowerBound == 0 && range.upperBound == samples.count) ? samples : Array(samples[range])

            let chunkDuration = Double(slice.count) / 16_000.0
            let effectiveChunkHint: String? = {
                if let explicit = languageHint, !explicit.isEmpty {
                    return explicit
                }
                if chunkDuration < CohereTranscribe2Adapter.shortClipAutoDetectThresholdSeconds,
                   let prior = detectedLanguage,
                   CohereTranscribe2Adapter.supportedLanguages.contains(prior)
                {
                    return prior
                }
                return nil
            }()

            let chunkOffsetSeconds = Double(range.lowerBound) / 16_000.0
            let chunkResult = try executeChunkRecoveringTruncation(
                slice: slice,
                languageHint: effectiveChunkHint,
                transcriptStyle: transcriptStyle,
                timestamps: timestamps,
                skipSilentChunks: skipSilentChunks,
                abortFlag: abortFlag,
                remainingRecoveryDepth: 3
            )
            if detectedLanguage == nil {
                detectedLanguage = chunkResult.detectedLanguage
            }
            let trimmed = chunkResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                chunkTexts.append(trimmed)
            }
            for word in chunkResult.words {
                allWords.append(RawWord(
                    text: word.text,
                    startTime: word.startTime + chunkOffsetSeconds,
                    endTime: word.endTime + chunkOffsetSeconds
                ))
            }
        }

        let combinedText = CohereTranscribe2Adapter.joinChunkTexts(chunkTexts)
        return Result(
            text: combinedText,
            detectedLanguage: detectedLanguage,
            words: allWords,
            wasTruncated: false
        )
    }

    private func executeChunkRecoveringTruncation(
        slice: [Float],
        languageHint: String?,
        transcriptStyle: transcribe_transcript_style,
        timestamps: transcribe_timestamp_kind,
        skipSilentChunks: Bool,
        abortFlag: AbortFlag,
        remainingRecoveryDepth: Int
    ) throws -> Result {
        if skipSilentChunks && CohereTranscribe2Adapter.isSilentAudio(slice) {
            return Result(text: "", detectedLanguage: nil, words: [], wasTruncated: false)
        }
        var initial = try executeChunkWithFallback(
            slice: slice,
            languageHint: languageHint,
            transcriptStyle: transcriptStyle,
            timestamps: timestamps,
            abortFlag: abortFlag
        )
        guard initial.wasTruncated else {
            return initial
        }

        // Plain-text runs skip timestamp heads on the happy path; if a chunk truncates,
        // re-run that chunk with word timestamps so continuation recovery can advance cleanly.
        var recoveryTimestamps = timestamps
        if timestamps == TRANSCRIBE_TIMESTAMPS_NONE {
            recoveryTimestamps = TRANSCRIBE_TIMESTAMPS_WORD
            initial = try executeChunkWithFallback(
                slice: slice,
                languageHint: languageHint,
                transcriptStyle: transcriptStyle,
                timestamps: recoveryTimestamps,
                abortFlag: abortFlag
            )
            guard initial.wasTruncated else {
                return initial
            }
        }

        let continuationStart = CohereTranscribe2Adapter.truncationContinuationStartSample(
            sliceCount: slice.count,
            words: initial.words,
            sampleRate: 16_000
        )

        if remainingRecoveryDepth > 0 {
            if let nextSample = continuationStart {
                let tailSlice = Array(slice[nextSample...])
                let tailHint = languageHint ?? initial.detectedLanguage
                let tail = try executeChunkRecoveringTruncation(
                    slice: tailSlice,
                    languageHint: tailHint,
                    transcriptStyle: transcriptStyle,
                    timestamps: recoveryTimestamps,
                    skipSilentChunks: skipSilentChunks,
                    abortFlag: abortFlag,
                    remainingRecoveryDepth: remainingRecoveryDepth - 1
                )
                let offsetSeconds = Double(nextSample) / 16_000.0
                var stitchedWords = initial.words
                for w in tail.words {
                    stitchedWords.append(RawWord(
                        text: w.text,
                        startTime: w.startTime + offsetSeconds,
                        endTime: w.endTime + offsetSeconds
                    ))
                }
                let mergedText = CohereTranscribe2Adapter.joinChunkTexts([initial.text, tail.text])
                return Result(
                    text: mergedText,
                    detectedLanguage: initial.detectedLanguage ?? tail.detectedLanguage,
                    words: stitchedWords,
                    wasTruncated: false
                )
            }

            if CohereTranscribe2Adapter.shouldBisectTruncatedChunk(
                sliceCount: slice.count,
                continuationStartSample: continuationStart,
                sampleRate: 16_000
            ) {
                let splitCap = max(2 * 16_000, slice.count / 2 + 8_000)
                let subRanges = CohereTranscribe2Adapter.splitAudioRanges(
                    samples: slice,
                    maxChunkSamples: splitCap,
                    sampleRate: 16_000
                )
                if subRanges.count > 1 {
                    var subTexts: [String] = []
                    var subWords: [RawWord] = []
                    var detected: String?
                    for subRange in subRanges {
                        if abortFlag.isAborted || AppTerminationGate.isTerminating {
                            throw CancellationError()
                        }
                        let subResult = try executeChunkRecoveringTruncation(
                            slice: Array(slice[subRange]),
                            languageHint: languageHint ?? detected,
                            transcriptStyle: transcriptStyle,
                            timestamps: timestamps,
                            skipSilentChunks: skipSilentChunks,
                            abortFlag: abortFlag,
                            remainingRecoveryDepth: remainingRecoveryDepth - 1
                        )
                        if detected == nil { detected = subResult.detectedLanguage }
                        let trimmed = subResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { subTexts.append(trimmed) }
                        let offsetSec = Double(subRange.lowerBound) / 16_000.0
                        for w in subResult.words {
                            subWords.append(RawWord(
                                text: w.text,
                                startTime: w.startTime + offsetSec,
                                endTime: w.endTime + offsetSec
                            ))
                        }
                    }
                    return Result(
                        text: CohereTranscribe2Adapter.joinChunkTexts(subTexts),
                        detectedLanguage: detected,
                        words: subWords,
                        wasTruncated: false
                    )
                }
            }
        }

        throw TranscriberError.transcriptionFailed(
            "Cohere Transcribe 2 transcript was incomplete (truncated or stopped by repetition)."
        )
    }

    private func executeChunkWithFallback(
        slice: [Float],
        languageHint: String?,
        transcriptStyle: transcribe_transcript_style,
        timestamps: transcribe_timestamp_kind,
        abortFlag: AbortFlag
    ) throws -> Result {
        do {
            return try executeSingleChunk(
                slice: slice,
                languageHint: languageHint,
                transcriptStyle: transcriptStyle,
                timestamps: timestamps,
                abortFlag: abortFlag
            )
        } catch BackendFailure.runtimeBackendError(let detail)
            where activeBackendRequest != TRANSCRIBE_BACKEND_CPU && activeBackendRequest != TRANSCRIBE_BACKEND_CPU_ACCEL
        {
            Self.log.warning("Metal runtime failure (\(detail, privacy: .public)); reloading Cohere Transcribe 2 on CPU")
            lifecycleState.withLock { current in
                if current != .closed {
                    current = .recovering
                }
            }
            freeNativeHandles()
            do {
                try loadModelAndSession(preferringGPU: false)
            } catch {
                lifecycleState.withLock { current in
                    if current != .closed {
                        current = .failed
                    }
                }
                if error is CancellationError { throw error }
                throw TranscriberError.transcriptionFailed(
                    "Cohere Transcribe 2 CPU fallback reload failed: \(error.localizedDescription)"
                )
            }
            do {
                return try executeSingleChunk(
                    slice: slice,
                    languageHint: languageHint,
                    transcriptStyle: transcriptStyle,
                    timestamps: timestamps,
                    abortFlag: abortFlag
                )
            } catch BackendFailure.runtimeBackendError(let cpuDetail) {
                freeNativeHandles()
                lifecycleState.withLock { current in
                    if current != .closed {
                        current = .failed
                    }
                }
                throw TranscriberError.transcriptionFailed(
                    "Cohere Transcribe 2 failed after CPU fallback (\(cpuDetail))."
                )
            }
        } catch BackendFailure.runtimeBackendError(let detail) {
            freeNativeHandles()
            lifecycleState.withLock { current in
                if current != .closed {
                    current = .failed
                }
            }
            throw TranscriberError.transcriptionFailed(
                "Cohere Transcribe 2 backend error (\(detail))."
            )
        }
    }

    private func executeSingleChunk(
        slice: [Float],
        languageHint: String?,
        transcriptStyle: transcribe_transcript_style,
        timestamps: transcribe_timestamp_kind,
        abortFlag: AbortFlag
    ) throws -> Result {
        guard let session, isUsable else {
            throw TranscriberError.notLoaded
        }

        let abortCallback: transcribe_abort_callback = { userData in
            guard let userData else { return false }
            let flag = Unmanaged<AbortFlag>.fromOpaque(userData).takeUnretainedValue()
            return flag.isAborted
        }

        let abortPtr = Unmanaged.passUnretained(abortFlag).toOpaque()
        transcribe_set_abort_callback(session, abortCallback, abortPtr)
        defer {
            transcribe_set_abort_callback(session, nil, nil)
        }

        var params = transcribe_run_params()
        transcribe_run_params_init(&params)
        params.task = TRANSCRIBE_TASK_TRANSCRIBE
        params.timestamps = timestamps
        params.transcript_style = transcriptStyle

        let status: transcribe_status = slice.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else {
                return TRANSCRIBE_ERR_INVALID_ARG
            }
            if let languageHint, !languageHint.isEmpty {
                return languageHint.withCString { cLang in
                    params.language = cLang
                    return transcribe_run(session, baseAddress, Int32(slice.count), &params)
                }
            } else {
                params.language = nil
                return transcribe_run(session, baseAddress, Int32(slice.count), &params)
            }
        }

        if status == TRANSCRIBE_ERR_ABORTED || transcribe_was_aborted(session) || abortFlag.isAborted || AppTerminationGate.isTerminating {
            throw CancellationError()
        }

        if status == TRANSCRIBE_ERR_BACKEND {
            throw BackendFailure.runtimeBackendError(Self.statusDescription(status))
        }

        let truncated = (status == TRANSCRIBE_ERR_OUTPUT_TRUNCATED || status == TRANSCRIBE_ERR_OUTPUT_REPETITION)
        if status != TRANSCRIBE_OK && !truncated {
            throw TranscriberError.transcriptionFailed(
                "Cohere Transcribe 2 failed (\(Self.statusDescription(status)))."
            )
        }

        let text = transcribe_full_text(session).map { String(cString: $0) } ?? ""
        if truncated {
            Self.log.warning("Cohere Transcribe 2 decode truncated (\(Self.statusDescription(status), privacy: .public))")
        }

        let detectedRaw = transcribe_detected_language(session).map { String(cString: $0) } ?? ""
        let detected = CohereTranscribe2Adapter.normalizedBaseLanguageCode(detectedRaw)

        let wordCount = Int(transcribe_n_words(session))
        var words: [RawWord] = []
        words.reserveCapacity(max(0, wordCount))
        for idx in 0..<max(0, wordCount) {
            var wordRow = transcribe_word()
            transcribe_word_init(&wordRow)
            if transcribe_get_word(session, Int32(idx), &wordRow) == TRANSCRIBE_OK,
               let textPtr = wordRow.text
            {
                let wordText = String(cString: textPtr)
                let startSec = Double(wordRow.t0_ms) / 1_000.0
                let endSec = Double(max(wordRow.t0_ms, wordRow.t1_ms)) / 1_000.0
                words.append(RawWord(text: wordText, startTime: startSec, endTime: endSec))
            }
        }

        return Result(
            text: text,
            detectedLanguage: detected,
            words: words,
            wasTruncated: truncated
        )
    }

    private static func queryMaxAudioMs(model: OpaquePointer, session: OpaquePointer) -> Int64 {
        var limits = transcribe_session_limits()
        transcribe_session_limits_init(&limits)
        if transcribe_session_get_limits(session, &limits) == TRANSCRIBE_OK,
           limits.effective_max_audio_ms > 0
        {
            return limits.effective_max_audio_ms
        }
        var caps = transcribe_capabilities()
        transcribe_capabilities_init(&caps)
        if transcribe_model_get_capabilities(model, &caps) == TRANSCRIBE_OK,
           caps.max_audio_ms > 0
        {
            return caps.max_audio_ms
        }
        return 0
    }

    static func loadError(for status: transcribe_status) -> CohereTranscribe2LoadError {
        let message = statusDescription(status)
        switch status {
        case TRANSCRIBE_ERR_GGUF,
             TRANSCRIBE_ERR_FILE_NOT_FOUND:
            return .corruptOrMissingFile(
                "Cohere Transcribe 2 model file is invalid or missing (\(message))."
            )
        case TRANSCRIBE_ERR_BACKEND, TRANSCRIBE_ERR_OOM:
            return .resourceUnavailable(
                "Cohere Transcribe 2 compute backend unavailable (\(message))."
            )
        default:
            return .resourceUnavailable(
                "Unable to load Cohere Transcribe 2 model (\(message))."
            )
        }
    }

    private static func statusDescription(_ status: transcribe_status) -> String {
        if let ptr = transcribe_status_string(Int32(status.rawValue)) {
            return String(cString: ptr)
        }
        return "status \(status.rawValue)"
    }
}
