@preconcurrency import AVFoundation
import FluidAudio
import Foundation

/// An explicit model choice; never silently replaces the user's multilingual
/// model. One leased decoder owns the streaming state until finish/cancel.
final class NemotronDictationAdapter: StreamingDictationTranscriber, @unchecked Sendable {
    let id = "nemotron-streaming-en-1120"
    let displayName = "Nemotron Streaming (Beta)"
    let description = "English · transcribes while you speak · Apple Neural Engine"
    let downloadSizeBytes: Int64 = 650_000_000
    let modelURL = URL(string: "https://huggingface.co/FluidInference/nemotron-speech-streaming-en-0.6b-coreml")
    let supportedLanguageCodes: Set<String> = ["en"]
    let supportsAutoLanguageDetection = false
    let supportsDiskBackedURLTranscription = true
    let requiresDownload = true
    private let lock = NSLock()
    private var engine: NemotronDictationEngine?
    private static let repo = NemotronChunkSize.ms1120.repo
    private static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
    }
    private static var directory: URL { root.appendingPathComponent(repo.folderName, isDirectory: true) }

    var isLoaded: Bool { lock.withLock { engine != nil } }
    var isDownloaded: Bool {
        let commonFiles = [
            ModelNames.NemotronStreaming.decoderFile,
            ModelNames.NemotronStreaming.jointFile,
            ModelNames.NemotronStreaming.tokenizer,
        ]
        let hasCommon = commonFiles.allSatisfy { Self.hasAsset($0) }
        let hasEncoder = Self.hasAsset(ModelNames.NemotronStreaming.encoderV2File)
            || Self.hasAsset(ModelNames.NemotronStreaming.encoderInt8File)
        return hasCommon && hasEncoder
    }

    private static func hasAsset(_ relativePath: String) -> Bool {
        let url = Self.directory.appendingPathComponent(relativePath)
        if relativePath.hasSuffix(".mlmodelc") {
            return ["coremldata.bin", "model.mil", "weights/weight.bin"].allSatisfy {
                let path = url.appendingPathComponent($0).path
                return ((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0) > 0
            }
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        // Use StreamingNemotronAsrManager.loadModels(to:) so FluidAudio 0.18.4+
        // fetches encoder_int8_v2.mlmodelc (M2/M3 ANE support) instead of the legacy v1 encoder.
        let manager = StreamingNemotronAsrManager(requestedChunkSize: .ms1120)
        try await ModelDownloadLock.withLock(reportingWaitTo: onProgress) {
            try await manager.loadModels(to: Self.root) { onProgress(ModelDownloadProgress($0)) }
        }
        try await Self.warmUp(manager)
        lock.withLock { engine = NemotronDictationEngine(manager: manager) }
    }
    func load() async throws {
        guard !isLoaded else { return }
        guard isDownloaded else { throw TranscriberError.notDownloaded }
        let manager = StreamingNemotronAsrManager(requestedChunkSize: .ms1120)
        if Self.hasAsset(ModelNames.NemotronStreaming.encoderV2File) {
            try await manager.loadModels(from: Self.directory)
        } else {
            // Upgrade pre-0.18.4 v1 caches once when online; falls back to cached v1 offline.
            try await ModelDownloadLock.withLock(reportingWaitTo: { _ in }) {
                try await manager.loadModels(to: Self.root)
            }
        }
        try await Self.warmUp(manager)
        lock.withLock { engine = NemotronDictationEngine(manager: manager) }
    }

    private static func warmUp(_ manager: StreamingNemotronAsrManager) async throws {
        try Task.checkCancellation()
        let frameCount = 20_000
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channel = pcm.floatChannelData?[0]
        else {
            return
        }
        pcm.frameLength = AVAudioFrameCount(frameCount)
        channel.initialize(repeating: 0, count: frameCount)
        do {
            _ = try await manager.process(audioBuffer: pcm)
            await manager.reset()
        } catch is CancellationError {
            await manager.reset()
            throw CancellationError()
        } catch {
            await manager.reset()
        }
        try Task.checkCancellation()
    }
    func unload() {
        let releaseHandle = lock.withLock {
            TranscriberAudioSupport.detachForOffMainRelease(&engine)
        }
        TranscriberAudioSupport.releaseOffMain(releaseHandle)
    }
    func purgeDownloadedModel() {
        unload()
        try? FileManager.default.removeItem(at: Self.directory)
    }

    func makeDictationStream(language: String?) async throws -> any DictationStreamingDecoder {
        if let language, language != "auto", !language.lowercased().hasPrefix("en") {
            throw TranscriberError.transcriptionFailed("Nemotron Streaming supports English. Choose another model for this language.")
        }
        guard let engine = lock.withLock({ engine }) else { throw TranscriberError.notLoaded }
        return try await engine.acquire()
    }

    func transcribe(audioSamples: [Float], language: String?) async throws -> String {
        try await transcribeDetailed(audioSamples: audioSamples, language: language).text
    }
    func transcribeDetailed(audioSamples: [Float], language: String?) async throws -> DetailedTranscription {
        if !isLoaded { try await load() }
        let decoder = try await makeDictationStream(language: language)
        do {
            let prepared = try TranscriberAudioSupport.preparedInput(audioSamples)
            let samples = prepared.preparedSamples
            for offset in stride(from: 0, to: samples.count, by: 16_000) {
                try Task.checkCancellation()
                _ = try await decoder.append(Array(samples[offset..<min(offset + 16_000, samples.count)]))
            }
            let result = try await decoder.finish()
            return DetailedTranscription(
                text: result.text,
                tokenTimings: TranscriberAudioSupport.normalizedTokenTimings(result.tokenTimings, for: prepared)
            )
        } catch { await decoder.cancel(); throw error }
    }
    func transcribe(audioURL: URL, language: String?) async throws -> String {
        try await transcribeDetailed(audioURL: audioURL, language: language).text
    }
    func transcribeDetailed(audioURL: URL, language: String?) async throws -> DetailedTranscription {
        if !isLoaded { try await load() }
        let decoder = try await makeDictationStream(language: language)
        do {
            let file = try AVAudioFile(forReading: audioURL)
            let converter = AudioConverter()
            let format = file.processingFormat
            guard let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate)) else {
                throw TranscriberError.transcriptionFailed("Cannot read recording")
            }
            while file.framePosition < file.length {
                try Task.checkCancellation()
                try file.read(into: chunk)
                guard chunk.frameLength > 0 else {
                    throw TranscriberError.transcriptionFailed("Incomplete recording")
                }
                _ = try await decoder.append(converter.resampleBuffer(chunk))
            }
            return try await decoder.finish()
        } catch { await decoder.cancel(); throw error }
    }
}

private actor NemotronDictationEngine {
    private let manager: StreamingNemotronAsrManager
    private var owner: UUID?
    init(manager: StreamingNemotronAsrManager) { self.manager = manager }

    func acquire() async throws -> NemotronDictationDecoder {
        guard owner == nil else { throw TranscriberError.transcriptionFailed("Speech decoder is still finishing") }
        let id = UUID()
        owner = id
        await manager.reset()
        return NemotronDictationDecoder(manager: manager, engine: self, id: id)
    }
    func release(_ id: UUID) { if owner == id { owner = nil } }
}

private actor NemotronDictationDecoder: DictationStreamingDecoder {
    let manager: StreamingNemotronAsrManager
    let engine: NemotronDictationEngine
    let id: UUID
    private var finished = false
    private var sampleCount = 0
    init(manager: StreamingNemotronAsrManager, engine: NemotronDictationEngine, id: UUID) {
        self.manager = manager; self.engine = engine; self.id = id
    }
    func append(_ samples: [Float]) async throws -> String {
        guard !finished else { throw CancellationError() }
        try Task.checkCancellation()
        guard !samples.isEmpty else { return await manager.getPartialTranscript() }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = pcm.floatChannelData?[0] else { throw TranscriberError.transcriptionFailed("Cannot prepare audio") }
        pcm.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        _ = try await manager.process(audioBuffer: pcm)
        sampleCount += samples.count
        return await manager.getPartialTranscript()
    }
    func finish() async throws -> DetailedTranscription {
        guard !finished else { throw CancellationError() }
        let result = try await manager.finishWithTokenTimings()
        finished = true
        await engine.release(id)
        let timings = result.timings.map {
            TranscriptTokenTiming(token: $0.token, startTime: $0.startTime, endTime: $0.endTime)
        }
        return DetailedTranscription(
            text: result.text,
            tokenTimings: TranscriberAudioSupport.normalizedTokenTimings(timings, originalSampleCount: sampleCount)
        )
    }
    func cancel() async {
        guard !finished else { return }
        finished = true
        await manager.reset()
        await engine.release(id)
    }
}
