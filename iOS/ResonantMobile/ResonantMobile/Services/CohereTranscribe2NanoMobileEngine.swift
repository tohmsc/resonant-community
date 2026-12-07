import AVFoundation
import CryptoKit
import Foundation
import Observation
import UIKit

#if canImport(CTranscribeKit)
import CTranscribeKit
#endif

/// Manages on-device download, SHA-256 verification, and storage of the pinned
/// Cohere Transcribe 2 Nano Q8_0 GGUF (~528 MB) in `ResonantMobile`.
@MainActor
@Observable
final class CohereTranscribe2NanoModelStore {
    nonisolated static let modelFileName = "cohere-transcribe-2.0-nano-Q8_0.gguf"
    nonisolated static let expectedSizeBytes: Int64 = 527_797_280
    nonisolated static let expectedSHA256 = "2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89"
    // Compile-time constant HuggingFace URL; force-unwrap is guaranteed valid.
    nonisolated static let downloadURL = URL(
        string: "https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/e964315c3683c5c767418452ccce0819f455ac11/cohere-transcribe-2.0-nano-Q8_0.gguf"
    )!

    private(set) var isDownloaded: Bool = false
    private(set) var isDownloading: Bool = false
    private(set) var progress: Double = 0
    private(set) var statusText: String?
    private(set) var errorMessage: String?

    @ObservationIgnored var onDownloadCompleted: (@MainActor () -> Void)?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var downloadGeneration: UInt64 = 0
    @ObservationIgnored private let delegateProxy = DownloadSessionDelegate()

    let modelDirectory: URL
    var modelFileURL: URL {
        modelDirectory.appendingPathComponent(Self.modelFileName)
    }

    init(baseDirectory: URL? = nil) {
        let appSupport = baseDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.modelDirectory = appSupport
            .appendingPathComponent("ResonantMobile", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent("cohere-transcribe-2.0-nano-gguf", isDirectory: true)
        refreshState()
    }

    func refreshState() {
        let url = modelFileURL
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        isDownloaded = FileManager.default.fileExists(atPath: url.path) && size == Self.expectedSizeBytes
        if isDownloaded && !isDownloading {
            progress = 1
        }
    }

    func startDownload() {
        refreshState()
        guard !isDownloaded, !isDownloading else { return }

        if let spaceErr = checkAvailableDiskSpace() {
            errorMessage = spaceErr
            return
        }

        isDownloading = true
        progress = 0
        statusText = "Connecting…"
        errorMessage = nil
        downloadGeneration &+= 1
        let generation = downloadGeneration

        let dir = modelDirectory
        let dest = modelFileURL
        let proxy = delegateProxy

        downloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.downloadGeneration == generation {
                    self.isDownloading = false
                    self.downloadTask = nil
                    self.refreshState()
                }
            }
            do {
                try Self.prepareDirectory(dir)
                self.statusText = "Downloading Nano (~528 MB)…"
                let tempFile = try await proxy.download(url: Self.downloadURL) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self, self.isDownloading, self.downloadGeneration == generation else { return }
                        self.progress = max(0, min(0.95, fraction * 0.95))
                    }
                }
                defer { try? FileManager.default.removeItem(at: tempFile) }

                try Task.checkCancellation()
                guard self.downloadGeneration == generation else { throw CancellationError() }
                self.statusText = "Verifying checksum…"
                self.progress = 0.97

                let verifyTask = Task(priority: .utility) {
                    try await Self.verifyFileAsync(at: tempFile)
                }
                let verified = try await withTaskCancellationHandler {
                    try await verifyTask.value
                } onCancel: {
                    verifyTask.cancel()
                }
                guard verified else {
                    throw NSError(
                        domain: "CohereTranscribe2NanoModelStore",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Downloaded model failed SHA-256 verification. Retry the download."]
                    )
                }

                try Task.checkCancellation()
                guard self.downloadGeneration == generation else { throw CancellationError() }
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.moveItem(at: tempFile, to: dest)
                Self.excludeFromBackup(dest)
                self.progress = 1
                self.statusText = nil
                self.isDownloaded = true
                self.onDownloadCompleted?()
            } catch is CancellationError {
                if self.downloadGeneration == generation {
                    self.statusText = nil
                    self.progress = 0
                }
            } catch {
                if self.downloadGeneration == generation {
                    self.statusText = nil
                    self.progress = 0
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func cancelDownload() {
        downloadGeneration &+= 1
        delegateProxy.cancel(clearResumeData: false)
        downloadTask?.cancel()
        downloadTask = nil
        isDownloading = false
        statusText = nil
        progress = isDownloaded ? 1 : 0
    }

    func removeModel() {
        downloadGeneration &+= 1
        delegateProxy.cancel(clearResumeData: true)
        downloadTask?.cancel()
        downloadTask = nil
        isDownloading = false
        statusText = nil
        errorMessage = nil
        try? FileManager.default.removeItem(at: modelDirectory)
        refreshState()
        progress = 0
    }

    private func checkAvailableDiskSpace() -> String? {
        let probe = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? modelDirectory
        try? FileManager.default.createDirectory(at: probe, withIntermediateDirectories: true)
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let avail = values?.volumeAvailableCapacityForImportantUsage else { return nil }
        let needed = Self.expectedSizeBytes + 150_000_000
        if avail < needed {
            let neededGB = Double(needed) / 1_000_000_000.0
            return String(format: "Not enough free device storage — about %.1f GB is needed.", neededGB)
        }
        return nil
    }

    private nonisolated static func prepareDirectory(_ dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        excludeFromBackup(dir)
    }

    private nonisolated static func excludeFromBackup(_ url: URL) {
        var mutableURL = url
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(rv)
    }

    private nonisolated static func verifyFileAsync(at url: URL) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    continuation.resume(returning: try verifyFile(at: url))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func verifyFile(at url: URL) throws -> Bool {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size == expectedSizeBytes else { return false }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let chunk: Data? = autoreleasepool {
                try? handle.read(upToCount: 262_144)
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return digest == expectedSHA256
    }

    private final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var session: URLSession?
        private var activeTask: URLSessionDownloadTask?
        private var continuation: CheckedContinuation<URL, Error>?
        private var onProgress: (@Sendable (Double) -> Void)?
        private var resumeData: Data?
        private var resumeURL: URL?

        func download(url: URL, onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL {
            let config = URLSessionConfiguration.default
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 1800

            cancel(clearResumeData: false)

            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                    let resume = self.lock.withLock { () -> Data? in
                        guard self.resumeURL == url else { return nil }
                        let data = self.resumeData
                        self.resumeData = nil
                        self.resumeURL = nil
                        return data
                    }
                    let task = resume.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
                    let staleContinuation = self.lock.withLock { () -> CheckedContinuation<URL, Error>? in
                        let prior = self.continuation
                        self.session = session
                        self.activeTask = task
                        self.continuation = continuation
                        self.onProgress = onProgress
                        return prior
                    }
                    staleContinuation?.resume(throwing: CancellationError())
                    task.resume()
                }
            } onCancel: {
                self.cancel(clearResumeData: false)
            }
        }

        func cancel(clearResumeData: Bool) {
            let (task, cont, sess) = lock.withLock {
                let t = activeTask
                let c = continuation
                let s = session
                activeTask = nil
                continuation = nil
                onProgress = nil
                session = nil
                if clearResumeData {
                    resumeData = nil
                    resumeURL = nil
                }
                return (t, c, s)
            }
            task?.cancel()
            sess?.invalidateAndCancel()
            cont?.resume(throwing: CancellationError())
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData _: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            let expected = totalBytesExpectedToWrite > 0
                ? totalBytesExpectedToWrite
                : CohereTranscribe2NanoModelStore.expectedSizeBytes
            let fraction = Double(totalBytesWritten) / Double(max(1, expected))
            let callback = lock.withLock { onProgress }
            callback?(fraction)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                finish(with: .failure(NSError(
                    domain: "CohereTranscribe2NanoModelStore",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "Download host returned HTTP \(http.statusCode)."]
                )))
                return
            }

            let tempDest = FileManager.default.temporaryDirectory
                .appendingPathComponent("cohere2-nano-\(UUID().uuidString).gguf")
            do {
                if FileManager.default.fileExists(atPath: tempDest.path) {
                    try FileManager.default.removeItem(at: tempDest)
                }
                try FileManager.default.moveItem(at: location, to: tempDest)
                lock.withLock {
                    resumeData = nil
                    resumeURL = nil
                }
                finish(with: .success(tempDest))
            } catch {
                finish(with: .failure(error))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let error else { return }
            let nsErr = error as NSError
            if let data = nsErr.userInfo[NSURLSessionDownloadTaskResumeData] as? Data, !data.isEmpty {
                lock.withLock {
                    resumeData = data
                    resumeURL = task.originalRequest?.url
                }
            }
            if let urlErr = error as? URLError, urlErr.code == .cancelled {
                finish(with: .failure(CancellationError()))
            } else {
                finish(with: .failure(error))
            }
        }

        private func finish(with result: Result<URL, Error>) {
            let (cont, sess) = lock.withLock {
                let c = continuation
                let s = session
                continuation = nil
                activeTask = nil
                onProgress = nil
                session = nil
                return (c, s)
            }
            sess?.finishTasksAndInvalidate()
            cont?.resume(with: result)
        }
    }
}

/// Offline `MobileDictationEngine` powered by Cohere Transcribe 2 Nano (GGUF via `CTranscribeKit`).
@MainActor
final class CohereTranscribe2NanoMobileEngine: MobileDictationEngine {
    let engineName = "Cohere Transcribe 2 Nano"

    private let modelStore: CohereTranscribe2NanoModelStore
    private let audioEngine = AVAudioEngine()
    private let sampleBuffer = MobileSampleCollector()
    private let runtime = CohereMobileNativeRuntime()
    private var captureLocale: Locale = .current
    private var isCapturing = false
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?

    init(modelStore: CohereTranscribe2NanoModelStore) {
        self.modelStore = modelStore
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isCapturing else { return }
                self.runtime.unloadWhenIdle()
            }
        }
    }

    deinit {
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        runtime.unload()
    }

    var isOnDeviceAvailable: Bool {
        modelStore.refreshState()
        return modelStore.isDownloaded
    }

    func requestPermissions() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    func startStreaming(
        locale: Locale,
        onPartial _: @escaping @MainActor (String) -> Void,
        onLevel: @escaping @MainActor (Float) -> Void
    ) async throws {
        await cancel()
        modelStore.refreshState()
        guard modelStore.isDownloaded else {
            throw NSError(
                domain: "CohereTranscribe2NanoMobileEngine",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Download Cohere Transcribe 2 Nano in Sync settings before dictating with it."]
            )
        }

        captureLocale = locale
        sampleBuffer.reset()

        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw OnDeviceDictationError.audioInputUnavailable
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ),
        let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw OnDeviceDictationError.audioInputUnavailable
        }

        let meterThrottle = MobileMeterThrottle()
        let collector = sampleBuffer
        let ratio = 16_000.0 / inputFormat.sampleRate

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
            let estimatedFrames = max(
                1,
                AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up) + 16)
            )
            if let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: estimatedFrames) {
                var didSupplyInput = false
                var convError: NSError?
                converter.convert(to: converted, error: &convError) { _, outStatus in
                    if didSupplyInput {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    didSupplyInput = true
                    outStatus.pointee = .haveData
                    return buffer
                }
                if convError == nil, converted.frameLength > 0, let channel = converted.floatChannelData?[0] {
                    collector.append(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
                }
            }

            guard meterThrottle.shouldEmit() else { return }
            let level = Self.computeNormalizedLevel(from: buffer)
            Task { @MainActor in
                onLevel(level)
            }
        }

        audioEngine.prepare()
        try audioEngine.start()
        isCapturing = true
    }

    func stopAndFinalize() async throws -> String {
        guard isCapturing else { return "" }
        isCapturing = false
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()

        let captured = sampleBuffer.drain()
        guard let prepared = CohereMobileAudioPrep.prepare(captured) else {
            return ""
        }

        let modelURL = modelStore.modelFileURL
        let rawDuration = Double(prepared.originalCount) / 16_000.0
        let hint = CohereMobileAudioPrep.languageHint(for: captureLocale, durationSeconds: rawDuration)
        let preferGPU = UIApplication.shared.applicationState == .active
        return try await runtime.transcribe(
            samples: prepared.samples,
            modelURL: modelURL,
            languageHint: hint,
            preferGPU: preferGPU
        )
    }

    func cancel() async {
        isCapturing = false
        audioEngine.inputNode.removeTap(onBus: 0)
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        sampleBuffer.reset()
        runtime.abortActive()
    }

    func unloadModel() {
        runtime.unload()
    }

    func unloadWhenIdle() {
        guard !isCapturing else { return }
        runtime.unloadWhenIdle()
    }

    private nonisolated static func computeNormalizedLevel(from buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }
        var sumSquares: Float = 0
        for i in 0..<frameLength {
            let sample = channelData[i]
            sumSquares += sample * sample
        }
        let rms = sqrt(sumSquares / Float(frameLength))
        let db = 20 * log10(max(rms, 0.000_01))
        let clamped = max(-50.0, min(0.0, db))
        return (clamped + 50.0) / 50.0
    }
}

private final class MobileSampleCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []

    func reset() {
        lock.withLock { samples.removeAll(keepingCapacity: false) }
    }

    func append(_ ptr: UnsafeBufferPointer<Float>) {
        lock.withLock { samples.append(contentsOf: ptr) }
    }

    func drain() -> [Float] {
        lock.withLock {
            let copy = samples
            samples.removeAll(keepingCapacity: false)
            return copy
        }
    }
}

private final class MobileMeterThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEmittedAt: CFAbsoluteTime = 0
    private let minInterval: CFAbsoluteTime = 0.10

    func shouldEmit(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
        lock.withLock {
            guard now - lastEmittedAt >= minInterval else { return false }
            lastEmittedAt = now
            return true
        }
    }
}

enum CohereMobileAudioPrep {
    static let supportedLanguages: Set<String> = [
        "ar", "de", "el", "en", "es", "fr", "it",
        "ja", "ko", "nl", "pl", "pt", "vi", "zh",
    ]
    static let minimumSampleCount = 16_000
    static let preferredLeadingPadding = 1_920

    struct Prepared {
        let originalCount: Int
        let samples: [Float]
    }

    static func prepare(_ audioSamples: [Float]) -> Prepared? {
        guard !audioSamples.isEmpty else { return nil }
        var sanitized = [Float]()
        sanitized.reserveCapacity(max(audioSamples.count, minimumSampleCount))
        var hasUsable = false
        var peak: Float = 0
        for sample in audioSamples {
            let s = sample.isFinite ? sample : 0
            let mag = abs(s)
            if mag > 1e-7 { hasUsable = true }
            if mag > peak { peak = mag }
            sanitized.append(s)
        }
        guard hasUsable else { return nil }
        if peak > 0.95 {
            let scale = 0.9 / peak
            for i in sanitized.indices {
                sanitized[i] *= scale
            }
        }
        let originalCount = sanitized.count
        if originalCount >= minimumSampleCount {
            return Prepared(originalCount: originalCount, samples: sanitized)
        }
        let totalPad = minimumSampleCount - originalCount
        let leading = min(preferredLeadingPadding, totalPad / 2)
        let trailing = totalPad - leading
        let padded = Array(repeating: Float(0), count: leading) + sanitized + Array(repeating: Float(0), count: trailing)
        return Prepared(originalCount: originalCount, samples: padded)
    }

    static func supportsLocale(_ locale: Locale) -> Bool {
        let code = locale.language.languageCode?.identifier.lowercased() ?? ""
        return supportedLanguages.contains(code)
    }

    static func languageHint(for locale: Locale, durationSeconds: Double) -> String? {
        guard durationSeconds < 4.0, supportsLocale(locale) else { return nil }
        return locale.language.languageCode?.identifier.lowercased()
    }
}

/// Queue-confined native wrapper around `CTranscribeKit` (`transcribe.cpp v0.6.0`) for iOS.
private final class CohereMobileNativeRuntime: @unchecked Sendable {
    private final class AbortFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var aborted = false
        var isAborted: Bool { lock.withLock { aborted } }
        func abort() { lock.withLock { aborted = true } }
    }

    private let queue = DispatchQueue(label: "com.resonant.mobile.cohere2", qos: .userInitiated)
    private let stateLock = NSLock()
    private var activeAbort: AbortFlag?

    #if canImport(CTranscribeKit)
    private var loadedModelURL: URL?
    private var model: OpaquePointer?
    private var session: OpaquePointer?
    private var activeBackendRequest: transcribe_backend_request = TRANSCRIBE_BACKEND_AUTO
    private var effectiveMaxAudioMs: Int64 = 0
    #endif

    func abortActive() {
        stateLock.withLock { activeAbort }?.abort()
    }

    func unload() {
        abortActive()
        queue.async { [self] in
            self.freeNativeHandles()
        }
    }

    func unloadWhenIdle() {
        let busy = stateLock.withLock { activeAbort != nil }
        guard !busy else { return }
        queue.async { [self] in
            let stillBusy = self.stateLock.withLock { self.activeAbort != nil }
            guard !stillBusy else { return }
            self.freeNativeHandles()
        }
    }

    func transcribe(
        samples: [Float],
        modelURL: URL,
        languageHint: String?,
        preferGPU: Bool
    ) async throws -> String {
        let flag = AbortFlag()
        stateLock.withLock { activeAbort = flag }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    defer {
                        self.stateLock.withLock {
                            if self.activeAbort === flag {
                                self.activeAbort = nil
                            }
                        }
                    }
                    do {
                        let text = try self.runOnQueue(
                            samples: samples,
                            modelURL: modelURL,
                            languageHint: languageHint,
                            preferGPU: preferGPU,
                            abortFlag: flag
                        )
                        continuation.resume(returning: text)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            flag.abort()
        }
    }

    private func freeNativeHandles() {
        #if canImport(CTranscribeKit)
        if let existingSession = session {
            transcribe_set_abort_callback(existingSession, nil, nil)
            transcribe_session_free(existingSession)
            session = nil
        }
        if let existingModel = model {
            transcribe_model_free(existingModel)
            model = nil
        }
        loadedModelURL = nil
        effectiveMaxAudioMs = 0
        #endif
    }

    private func runOnQueue(
        samples: [Float],
        modelURL: URL,
        languageHint: String?,
        preferGPU: Bool,
        abortFlag: AbortFlag
    ) throws -> String {
        if abortFlag.isAborted { throw CancellationError() }

        #if canImport(CTranscribeKit)
        #if targetEnvironment(simulator)
        let effectivePreferGPU = false
        #elseif arch(arm64)
        let effectivePreferGPU = preferGPU
        #else
        let effectivePreferGPU = false
        #endif

        let needsCPUReloadForBackground = !effectivePreferGPU && activeBackendRequest == TRANSCRIBE_BACKEND_AUTO
        if loadedModelURL != modelURL || model == nil || session == nil || needsCPUReloadForBackground {
            try loadHandles(modelURL: modelURL, preferGPU: effectivePreferGPU)
        }

        let maxChunkSamples: Int
        if effectiveMaxAudioMs > 0 {
            let budget = Int(Double(effectiveMaxAudioMs) * 16.0)
            maxChunkSamples = max(32_000, budget - 16_000)
        } else {
            maxChunkSamples = samples.count
        }

        let ranges = splitAudioRanges(samples: samples, maxChunkSamples: maxChunkSamples)
        var parts: [String] = []
        parts.reserveCapacity(ranges.count)

        for range in ranges {
            if abortFlag.isAborted { throw CancellationError() }
            let slice = Array(samples[range])
            let chunkText = try executeChunkWithFallback(
                slice: slice,
                modelURL: modelURL,
                languageHint: languageHint,
                abortFlag: abortFlag,
                depth: 3
            )
            let trimmed = chunkText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                parts.append(trimmed)
            }
        }
        return joinChunks(parts)
        #else
        throw NSError(
            domain: "CohereMobileNativeRuntime",
            code: 99,
            userInfo: [NSLocalizedDescriptionKey: "CTranscribeKit framework is not linked in this build."]
        )
        #endif
    }

    #if canImport(CTranscribeKit)
    private func loadHandles(modelURL: URL, preferGPU: Bool) throws {
        freeNativeHandles()
        let candidates: [transcribe_backend_request] = preferGPU
            ? [TRANSCRIBE_BACKEND_AUTO, TRANSCRIBE_BACKEND_CPU_ACCEL, TRANSCRIBE_BACKEND_CPU]
            : [TRANSCRIBE_BACKEND_CPU_ACCEL, TRANSCRIBE_BACKEND_CPU]

        var loadedModel: OpaquePointer?
        var resolvedBackend = TRANSCRIBE_BACKEND_CPU
        var lastError: Error?

        for backend in candidates {
            var loadParams = transcribe_model_load_params()
            transcribe_model_load_params_init(&loadParams)
            loadParams.backend = backend

            var candidate: OpaquePointer?
            let status = modelURL.path.withCString { cPath in
                transcribe_model_load_file(cPath, &loadParams, &candidate)
            }
            if status == TRANSCRIBE_OK, let candidate {
                loadedModel = candidate
                resolvedBackend = backend
                break
            }
            if let candidate {
                transcribe_model_free(candidate)
            }
            let detail = statusText(status)
            if status == TRANSCRIBE_ERR_BACKEND {
                lastError = NSError(
                    domain: "CohereMobileNativeRuntime",
                    code: Int(status.rawValue),
                    userInfo: [NSLocalizedDescriptionKey: "Cohere Nano backend unavailable (\(detail))."]
                )
                continue
            }
            throw NSError(
                domain: "CohereMobileNativeRuntime",
                code: Int(status.rawValue),
                userInfo: [NSLocalizedDescriptionKey: "Failed to load Cohere Nano model (\(detail))."]
            )
        }

        guard let loadedModel else {
            throw lastError ?? NSError(
                domain: "CohereMobileNativeRuntime",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unable to load Cohere Transcribe 2 Nano."]
            )
        }

        var sessionParams = transcribe_session_params()
        transcribe_session_params_init(&sessionParams)
        var createdSession: OpaquePointer?
        let sessionStatus = transcribe_session_init(loadedModel, &sessionParams, &createdSession)
        guard sessionStatus == TRANSCRIBE_OK, let createdSession else {
            if let createdSession { transcribe_session_free(createdSession) }
            transcribe_model_free(loadedModel)
            throw NSError(
                domain: "CohereMobileNativeRuntime",
                code: Int(sessionStatus.rawValue),
                userInfo: [NSLocalizedDescriptionKey: "Unable to initialize Cohere Nano session (\(statusText(sessionStatus)))."]
            )
        }

        model = loadedModel
        session = createdSession
        loadedModelURL = modelURL
        activeBackendRequest = resolvedBackend
        effectiveMaxAudioMs = queryMaxAudioMs(model: loadedModel, session: createdSession)
    }

    private func executeChunkWithFallback(
        slice: [Float],
        modelURL: URL,
        languageHint: String?,
        abortFlag: AbortFlag,
        depth: Int,
        allowCPURetry: Bool = true
    ) throws -> String {
        do {
            let (text, wordEnds, truncated) = try executeSingleChunk(
                slice: slice,
                languageHint: languageHint,
                abortFlag: abortFlag
            )
            if !truncated { return text }

            if depth > 0 {
                if let maxEnd = wordEnds.max() {
                    let nextSample = Int((max(0, maxEnd) * 16_000.0).rounded())
                    if nextSample >= 3_200, slice.count - nextSample >= 6_400 {
                        let tail = try executeChunkWithFallback(
                            slice: Array(slice[nextSample...]),
                            modelURL: modelURL,
                            languageHint: languageHint,
                            abortFlag: abortFlag,
                            depth: depth - 1,
                            allowCPURetry: allowCPURetry
                        )
                        return joinChunks([text, tail])
                    }
                }
                if slice.count >= 64_000 {
                    let mid = slice.count / 2
                    let left = try executeChunkWithFallback(
                        slice: Array(slice[..<mid]),
                        modelURL: modelURL,
                        languageHint: languageHint,
                        abortFlag: abortFlag,
                        depth: depth - 1,
                        allowCPURetry: allowCPURetry
                    )
                    let right = try executeChunkWithFallback(
                        slice: Array(slice[mid...]),
                        modelURL: modelURL,
                        languageHint: languageHint,
                        abortFlag: abortFlag,
                        depth: depth - 1,
                        allowCPURetry: allowCPURetry
                    )
                    return joinChunks([left, right])
                }
            }
            throw NSError(
                domain: "CohereMobileNativeRuntime",
                code: Int(TRANSCRIBE_ERR_OUTPUT_TRUNCATED.rawValue),
                userInfo: [NSLocalizedDescriptionKey: "Cohere Nano output was truncated and could not be split further."]
            )
        } catch let err as NSError where allowCPURetry
            && err.domain == "CohereMobileNativeRuntime"
            && err.code == Int(TRANSCRIBE_ERR_BACKEND.rawValue)
            && activeBackendRequest != TRANSCRIBE_BACKEND_CPU
            && activeBackendRequest != TRANSCRIBE_BACKEND_CPU_ACCEL
        {
            try loadHandles(modelURL: modelURL, preferGPU: false)
            return try executeChunkWithFallback(
                slice: slice,
                modelURL: modelURL,
                languageHint: languageHint,
                abortFlag: abortFlag,
                depth: depth,
                allowCPURetry: false
            )
        }
    }

    private func executeSingleChunk(
        slice: [Float],
        languageHint: String?,
        abortFlag: AbortFlag
    ) throws -> (text: String, wordEnds: [Double], truncated: Bool) {
        guard let session else {
            throw NSError(
                domain: "CohereMobileNativeRuntime",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Cohere Nano session is not ready."]
            )
        }

        let callback: transcribe_abort_callback = { userData in
            guard let userData else { return false }
            return Unmanaged<AbortFlag>.fromOpaque(userData).takeUnretainedValue().isAborted
        }
        let abortPtr = Unmanaged.passUnretained(abortFlag).toOpaque()
        transcribe_set_abort_callback(session, callback, abortPtr)
        defer { transcribe_set_abort_callback(session, nil, nil) }

        var params = transcribe_run_params()
        transcribe_run_params_init(&params)
        params.task = TRANSCRIBE_TASK_TRANSCRIBE
        params.timestamps = TRANSCRIBE_TIMESTAMPS_WORD
        params.transcript_style = TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN

        let status: transcribe_status = slice.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return TRANSCRIBE_ERR_INVALID_ARG }
            var localParams = params
            if let languageHint, !languageHint.isEmpty {
                return languageHint.withCString { cLang in
                    localParams.language = cLang
                    return transcribe_run(session, base, Int32(slice.count), &localParams)
                }
            }
            localParams.language = nil
            return transcribe_run(session, base, Int32(slice.count), &localParams)
        }

        if status == TRANSCRIBE_ERR_ABORTED || transcribe_was_aborted(session) || abortFlag.isAborted {
            throw CancellationError()
        }
        let truncated = (status == TRANSCRIBE_ERR_OUTPUT_TRUNCATED || status == TRANSCRIBE_ERR_OUTPUT_REPETITION)
        if status != TRANSCRIBE_OK && !truncated {
            throw NSError(
                domain: "CohereMobileNativeRuntime",
                code: Int(status.rawValue),
                userInfo: [NSLocalizedDescriptionKey: "Cohere Nano transcription failed (\(statusText(status)))."]
            )
        }

        let text = transcribe_full_text(session).map { String(cString: $0) } ?? ""
        let count = Int(transcribe_n_words(session))
        var wordEnds: [Double] = []
        wordEnds.reserveCapacity(max(0, count))
        for idx in 0..<max(0, count) {
            var word = transcribe_word()
            transcribe_word_init(&word)
            if transcribe_get_word(session, Int32(idx), &word) == TRANSCRIBE_OK {
                wordEnds.append(Double(max(word.t0_ms, word.t1_ms)) / 1_000.0)
            }
        }
        return (text, wordEnds, truncated)
    }

    private func queryMaxAudioMs(model: OpaquePointer, session: OpaquePointer) -> Int64 {
        var limits = transcribe_session_limits()
        transcribe_session_limits_init(&limits)
        if transcribe_session_get_limits(session, &limits) == TRANSCRIBE_OK, limits.effective_max_audio_ms > 0 {
            return limits.effective_max_audio_ms
        }
        var caps = transcribe_capabilities()
        transcribe_capabilities_init(&caps)
        if transcribe_model_get_capabilities(model, &caps) == TRANSCRIBE_OK, caps.max_audio_ms > 0 {
            return caps.max_audio_ms
        }
        return 0
    }

    private func statusText(_ status: transcribe_status) -> String {
        transcribe_status_string(Int32(status.rawValue)).map { String(cString: $0) } ?? "status \(status.rawValue)"
    }
    #endif

    private func splitAudioRanges(samples: [Float], maxChunkSamples: Int) -> [Range<Int>] {
        guard !samples.isEmpty else { return [] }
        guard maxChunkSamples > 0, samples.count > maxChunkSamples else {
            return [0..<samples.count]
        }
        let chunkCount = Int(ceil(Double(samples.count) / Double(maxChunkSamples)))
        let minEdge = min(16_000, max(1_600, maxChunkSamples / 4))
        let searchRadius = 16_000
        let winLen = 320
        let hop = 160

        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(chunkCount)
        var start = 0
        for idx in 1..<chunkCount {
            let remainingChunks = chunkCount - idx
            let remainingSamples = samples.count - start
            let ideal = start + remainingSamples / (remainingChunks + 1)
            let minSplit = max(start + minEdge, samples.count - remainingChunks * maxChunkSamples)
            let maxSplit = min(start + maxChunkSamples, samples.count - remainingChunks * minEdge)
            var bestSplit = max(minSplit, min(maxSplit, ideal))
            if maxSplit > minSplit + winLen {
                let lo = max(minSplit, ideal - searchRadius)
                let hi = min(maxSplit - winLen, ideal + searchRadius)
                if hi >= lo {
                    var bestEnergy = Float.greatestFiniteMagnitude
                    var pos = lo
                    while pos <= hi {
                        var sumSq: Float = 0
                        for i in pos..<(pos + winLen) {
                            let s = samples[i]
                            sumSq += s * s
                        }
                        if sumSq < bestEnergy {
                            bestEnergy = sumSq
                            bestSplit = pos + winLen / 2
                        }
                        pos += hop
                    }
                }
            }
            ranges.append(start..<bestSplit)
            start = bestSplit
        }
        if start < samples.count {
            ranges.append(start..<samples.count)
        }
        return ranges
    }

    private func joinChunks(_ parts: [String]) -> String {
        var out = ""
        for raw in parts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !out.isEmpty, let first = trimmed.first, ![",", ".", "!", "?", ";", ":"].contains(first) {
                out += " "
            }
            out += trimmed
        }
        return out
    }
}
