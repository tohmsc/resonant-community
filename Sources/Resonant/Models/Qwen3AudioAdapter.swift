import Foundation
import os

/// Wraps the Qwen3-ASR model (CoreML / Apple Neural Engine). The inference code
/// is vendored in `Models/Qwen3/` since FluidAudio dropped it.
/// Supports 30 languages with optional language hinting.
@available(macOS 15, *)
final class Qwen3AudioAdapter: Transcriber, @unchecked Sendable {

    private static let log = Logger.resonant("Qwen3AudioAdapter")

    let id = "qwen3-asr-0.6b"
    let displayName = "Qwen3 ASR"
    let description = "30 languages · Apple Neural Engine · \(ModelFileManifest.qwen3AsrF32.approximateSizeText)"
    let downloadSizeBytes: Int64 = ModelFileManifest.qwen3AsrF32.totalBytes
    let preservesVerifiedDownloadOnLoadTimeout = true
    let modelURL: URL? = URL(string: "https://huggingface.co/FluidInference/qwen3-asr-0.6b-coreml")
    let supportedLanguageCodes: Set<String> = [
        "zh", "en", "yue", "ar", "de", "fr", "es", "pt", "id", "it",
        "ko", "ru", "th", "vi", "ja", "tr", "hi", "ms", "nl", "sv",
        "da", "fi", "pl", "cs", "fil", "fa", "el", "hu", "mk", "ro",
    ]
    let supportsAutoLanguageDetection = true

    private var manager: Qwen3AsrManager?
    private var holdsSharedRef = false
    private var loadGeneration: UInt64 = 0
    private let lock = NSLock()

    deinit {
        if lock.withLock({ holdsSharedRef }) {
            Task { await MeetingSharedModelStore.shared.releaseQwen3() }
        }
    }

    var isLoaded: Bool {
        lock.withLock { manager != nil }
    }

    var isDownloaded: Bool {
        let root = Qwen3AsrModels.repoCacheDirectory()
        let fm = FileManager.default
        return ModelFileManifest.qwen3AsrF32.files.allSatisfy { file in
            let url = root.appendingPathComponent(file.path)
            return fm.fileExists(atPath: url.path)
                && ResumableModelDownloader.fileSize(url) == file.size
        }
    }

    func verifyDownloadedIntegrity() async throws -> DownloadedModelIntegrity {
        try await ResumableModelDownloader.verifyManifest(
            .qwen3AsrF32,
            in: Qwen3AsrModels.repoCacheDirectory()
        )
    }

    var requiresDownload: Bool { true }

    static func downloadFilesOnly(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        try await ModelDownloadLock.withLock(reportingWaitTo: onProgress) {
            onProgress(ModelDownloadProgress(fraction: 0, phase: .preparing))
            try await ResumableModelDownloader(manifest: .qwen3AsrF32)
                .download(to: Qwen3AsrModels.repoCacheDirectory()) { completedBytes, totalBytes in
                    let fraction = totalBytes > 0 ? Double(completedBytes) / Double(totalBytes) : 0
                    onProgress(ModelDownloadProgress(fraction: min(fraction, 1), phase: .downloading))
                }
        }
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        try await Self.downloadFilesOnly(onProgress: onProgress)
        onProgress(ModelDownloadProgress(fraction: 1.0, phase: .downloading))
    }

    func load() async throws {
        guard !isLoaded else { return }
        guard isDownloaded else {
            throw TranscriberError.notDownloaded
        }
        let generation = lock.withLock { loadGeneration }
        let mgr = try await MeetingSharedModelStore.shared.acquireQwen3()
        var ownsAcquisition = true
        do {
            try await Self.warmUp(mgr)
            let shouldRelease: Bool = lock.withLock {
                guard self.loadGeneration == generation,
                      !AppTerminationGate.isTerminating,
                      self.manager == nil else {
                    return true
                }
                self.manager = mgr
                self.holdsSharedRef = true
                return false
            }
            if shouldRelease {
                ownsAcquisition = false
                await MeetingSharedModelStore.shared.releaseQwen3()
                if !isLoaded {
                    throw CancellationError()
                }
            } else {
                ownsAcquisition = false
            }
        } catch {
            if ownsAcquisition {
                await MeetingSharedModelStore.shared.releaseQwen3()
            }
            throw error
        }
    }

    private static func warmUp(_ manager: Qwen3AsrManager) async throws {
        try Task.checkCancellation()
        let silence = [Float](repeating: 0, count: TranscriberAudioSupport.minimumSampleCount)
        do {
            _ = try await manager.transcribe(audioSamples: silence, maxNewTokens: 8)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.log.debug("Qwen3 warm-up pass skipped: \(error.localizedDescription, privacy: .public)")
        }
        try Task.checkCancellation()
    }

    func transcribe(audioURL: URL, language: String? = nil) async throws -> String {
        if !isLoaded {
            try await load()
        }
        guard let mgr = lock.withLock({ manager }) else {
            throw TranscriberError.notLoaded
        }

        let preparedInput = try TranscriberAudioSupport.preparedInput(from: audioURL)
        let text = try await mgr.transcribe(audioSamples: preparedInput.preparedSamples, language: language)
        return text
    }

    func transcribe(audioSamples: [Float], language: String? = nil) async throws -> String {
        if !isLoaded {
            try await load()
        }
        guard let mgr = lock.withLock({ manager }) else {
            throw TranscriberError.notLoaded
        }

        let preparedSamples = try TranscriberAudioSupport.preparedSamples(audioSamples)
        return try await mgr.transcribe(audioSamples: preparedSamples, language: language)
    }

    func unload() {
        let (releaseHandle, shouldRelease) = lock.withLock {
            () -> (TranscriberAudioSupport.OffMainReleaseHandle?, Bool) in
            loadGeneration &+= 1
            let handle = TranscriberAudioSupport.detachForOffMainRelease(&manager)
            let held = holdsSharedRef
            holdsSharedRef = false
            return (handle, held)
        }
        TranscriberAudioSupport.releaseOffMain(releaseHandle)
        if shouldRelease {
            Task { await MeetingSharedModelStore.shared.releaseQwen3() }
        }
    }

    /// Without this the registry's load-failure recovery re-runs the same failing
    /// load against the same corrupt cache, so a truncated bundle is unrecoverable
    /// from inside the app.
    func purgeDownloadedModel() {
        unload()
        Self.log.info("Purging Qwen3 ASR cache")
        try? FileManager.default.removeItem(at: Qwen3AsrModels.repoCacheDirectory())
    }
}
