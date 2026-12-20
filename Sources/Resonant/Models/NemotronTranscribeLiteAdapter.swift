import CoreML
import FluidAudio
import Foundation
import os

/// Wraps FluidAudio's Nemotron 3.5 Transcribe Lite (ASR encoder + CTC timestamp head)
/// for ultra-fast English batch transcription with 40 ms word start times.
@available(macOS 15, *)
final class NemotronTranscribeLiteAdapter: Transcriber, @unchecked Sendable {

    private static let log = Logger.resonant("NemotronTranscribeLiteAdapter")

    let id = "nemotron-3.5-transcribe-lite"
    let displayName = "Nemotron 3.5 Lite (Beta)"
    let description = "Ultra-fast English · 40 ms word timings · ~1.3 GB"
    let downloadSizeBytes: Int64 = 1_300_000_000
    let modelURL: URL? = URL(string: "https://huggingface.co/FluidInference/nemotron-3.5-transcribe-lite-coreml")
    let supportedLanguageCodes: Set<String> = ["en"]
    let supportsAutoLanguageDetection = false
    let requiresDownload = true

    private let lock = NSLock()
    private var manager: NemotronTranscribeLiteManager?
    private var holdsSharedRef = false
    private var loadGeneration: UInt64 = 0

    deinit {
        if lock.withLock({ holdsSharedRef }) {
            Task { await MeetingSharedModelStore.shared.releaseNemotron35Lite() }
        }
    }

    var isLoaded: Bool {
        lock.withLock { manager != nil }
    }

    var isDownloaded: Bool {
        Self.isDownloadedOnDisk()
    }

    static func isDownloadedOnDisk() -> Bool {
        let dir = modelDirectory()
        let fm = FileManager.default
        return ModelNames.NemotronTranscribeLite.requiredModels.allSatisfy { relativePath in
            let url = dir.appendingPathComponent(relativePath)
            if relativePath.hasSuffix(".mlmodelc") {
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory),
                      isDirectory.boolValue
                else {
                    return false
                }
                return ["coremldata.bin", "model.mil", "weights/weight.bin"].allSatisfy {
                    let path = url.appendingPathComponent($0).path
                    return ((try? fm.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0) > 0
                }
            }
            return ((try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0) > 0
        }
    }

    /// File-only download shared by the dictation model registry and meeting
    /// backend downloader so neither path triggers a redundant model load.
    static func downloadFilesOnly(
        onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void
    ) async throws {
        try await ModelDownloadLock.withLock(reportingWaitTo: onProgress) {
            try await ModelHub.download(.nemotron35TranscribeLite, to: parentDirectory()) { progress in
                onProgress(ModelDownloadProgress(progress))
            }
        }
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        try await Self.downloadFilesOnly(onProgress: onProgress)
        onProgress(ModelDownloadProgress(fraction: 1.0, phase: .downloading))
    }

    func load() async throws {
        guard !isLoaded else { return }
        guard isDownloaded else { throw TranscriberError.notDownloaded }
        let generation = lock.withLock { loadGeneration }
        let loaded = try await MeetingSharedModelStore.shared.acquireNemotron35Lite()
        var ownsAcquisition = true
        do {
            try await Self.warmUp(loaded)
            let shouldRelease: Bool = lock.withLock {
                guard self.loadGeneration == generation,
                      !AppTerminationGate.isTerminating,
                      self.manager == nil else {
                    return true
                }
                self.manager = loaded
                self.holdsSharedRef = true
                return false
            }
            if shouldRelease {
                ownsAcquisition = false
                await MeetingSharedModelStore.shared.releaseNemotron35Lite()
                if !isLoaded {
                    throw CancellationError()
                }
            } else {
                ownsAcquisition = false
            }
        } catch {
            if ownsAcquisition {
                await MeetingSharedModelStore.shared.releaseNemotron35Lite()
            }
            throw error
        }
    }

    private static func warmUp(_ manager: NemotronTranscribeLiteManager) async throws {
        try Task.checkCancellation()
        let silence = [Float](repeating: 0, count: TranscriberAudioSupport.minimumSampleCount)
        do {
            _ = try await manager.transcribe(audio: silence)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.log.debug("Nemotron Transcribe Lite warm-up pass skipped: \(error.localizedDescription, privacy: .public)")
        }
        try Task.checkCancellation()
    }

    func transcribe(audioURL: URL, language: String? = nil) async throws -> String {
        try await transcribeDetailed(audioURL: audioURL, language: language).text
    }

    func transcribe(audioSamples: [Float], language: String? = nil) async throws -> String {
        try await transcribeDetailed(audioSamples: audioSamples, language: language).text
    }

    func transcribeDetailed(audioURL: URL, language: String? = nil) async throws -> DetailedTranscription {
        if !isLoaded { try await load() }
        let prepared = try TranscriberAudioSupport.preparedInput(from: audioURL)
        return try await runTranscription(prepared: prepared, language: language)
    }

    func transcribeDetailed(audioSamples: [Float], language: String? = nil) async throws -> DetailedTranscription {
        if !isLoaded { try await load() }
        let prepared = try TranscriberAudioSupport.preparedInput(audioSamples)
        return try await runTranscription(prepared: prepared, language: language)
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
            Task { await MeetingSharedModelStore.shared.releaseNemotron35Lite() }
        }
    }

    func purgeDownloadedModel() {
        unload()
        Self.log.info("Purging Nemotron 3.5 Transcribe Lite cache")
        try? FileManager.default.removeItem(at: Self.modelDirectory())
    }

    // MARK: - Internals

    private func runTranscription(
        prepared: TranscriberAudioSupport.PreparedInput,
        language: String?
    ) async throws -> DetailedTranscription {
        if let language, language != "auto", !language.lowercased().hasPrefix("en") {
            throw TranscriberError.transcriptionFailed(
                "Nemotron 3.5 Transcribe Lite supports English. Choose another model for this language."
            )
        }
        guard let manager = lock.withLock({ manager }) else {
            throw TranscriberError.notLoaded
        }
        let result = try await manager.transcribe(audio: prepared.preparedSamples)
        let timings = Self.tokenTimings(from: result.words, durationSeconds: result.durationSeconds)
        return DetailedTranscription(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            tokenTimings: TranscriberAudioSupport.normalizedTokenTimings(timings, for: prepared)
        )
    }

    static func tokenTimings(
        from words: [NemotronTranscribeLiteWord],
        durationSeconds: Double
    ) -> [TranscriptTokenTiming] {
        guard !words.isEmpty else { return [] }
        let frameSeconds = 0.04
        return words.indices.map { index in
            let word = words[index]
            let token = index == 0 ? word.text : " \(word.text)"
            let nextStart = index + 1 < words.count ? words[index + 1].start : min(durationSeconds, word.start + frameSeconds)
            let endTime = max(word.start, min(durationSeconds, nextStart))
            return TranscriptTokenTiming(
                token: token,
                startTime: word.start,
                endTime: endTime
            )
        }
    }

    static func parentDirectory() -> URL {
        MLModelConfigurationUtils.defaultModelsDirectory()
    }

    static func modelDirectory() -> URL {
        MLModelConfigurationUtils.defaultModelsDirectory(for: .nemotron35TranscribeLite)
    }
}
