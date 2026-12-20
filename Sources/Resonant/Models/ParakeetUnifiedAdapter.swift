@preconcurrency import AVFoundation
import FluidAudio
import Foundation

/// English real-time streaming dictation backed by NVIDIA Parakeet Unified 0.6B
/// (`nvidia/parakeet-unified-en-0.6b`, int8 FastConformer-RNNT on ANE).
/// Uses the `[70, 7, 7]` (1120 ms) chunked-attention tier — FluidAudio's
/// lowest-WER English streaming tier — with native punctuation/capitalization
/// and built-in streaming CTC vocabulary boosting.
final class ParakeetUnifiedAdapter: StreamingDictationTranscriber, VocabularyBoostSupporting, @unchecked Sendable {
    let id = "parakeet-unified-en-1120"
    let displayName = "Parakeet Unified (English)"
    let description = "Best English streaming · transcribes while you speak · Apple Neural Engine"
    let downloadSizeBytes: Int64 = 650_000_000
    let modelURL = URL(string: "https://huggingface.co/FluidInference/parakeet-unified-en-0.6b-coreml")
    let supportedLanguageCodes: Set<String> = ["en"]
    let supportsAutoLanguageDetection = false
    let supportsDiskBackedURLTranscription = true
    let requiresDownload = true

    private let lock = NSLock()
    private var engine: ParakeetUnifiedEngine?
    private var vocabularyBoostEngine: ParakeetVocabularyBoostEngine?

    static let streamingConfig = UnifiedConfig(
        leftFrames: 70,
        chunkFrames: 7,
        rightFrames: 7,
        family: .parakeetEnglish
    )

    private static let repo = UnifiedModelFamily.parakeetEnglish.repo
    private static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
    }
    private static var directory: URL { root.appendingPathComponent(repo.folderName, isDirectory: true) }

    func installVocabularyBoostEngine(_ engine: ParakeetVocabularyBoostEngine?) {
        lock.withLock { vocabularyBoostEngine = engine }
    }

    var isLoaded: Bool { lock.withLock { engine != nil } }

    var isDownloaded: Bool {
        let family = UnifiedModelFamily.parakeetEnglish
        let files = [
            family.streamingEncoderFile(precision: .int8, contextSuffix: Self.streamingConfig.contextSuffix),
            family.decoderFile,
            family.jointDecisionFile,
            family.vocab,
        ]
        return files.allSatisfy { name in
            let url = Self.directory.appendingPathComponent(name)
            if name.hasSuffix(".mlmodelc") {
                return ["coremldata.bin", "model.mil", "weights/weight.bin"].allSatisfy {
                    let path = url.appendingPathComponent($0).path
                    return ((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0) > 0
                }
            }
            return FileManager.default.fileExists(atPath: url.path)
        }
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        let manager = StreamingUnifiedAsrManager(
            config: Self.streamingConfig,
            encoderPrecision: .int8
        )
        try await ModelDownloadLock.withLock(reportingWaitTo: onProgress) {
            try await manager.loadModels(to: Self.root) { onProgress(ModelDownloadProgress($0)) }
        }
        try await Self.warmUp(manager)
        lock.withLock {
            engine = ParakeetUnifiedEngine(manager: manager, modelDirectory: Self.directory)
        }
    }

    func load() async throws {
        guard !isLoaded else { return }
        guard isDownloaded else { throw TranscriberError.notDownloaded }
        let manager = StreamingUnifiedAsrManager(
            config: Self.streamingConfig,
            encoderPrecision: .int8
        )
        try await manager.loadModels(from: Self.directory)
        try await Self.warmUp(manager)
        lock.withLock {
            engine = ParakeetUnifiedEngine(manager: manager, modelDirectory: Self.directory)
        }
    }

    private static func warmUp(_ manager: StreamingUnifiedAsrManager) async throws {
        try Task.checkCancellation()
        let frameCount = max(Self.streamingConfig.chunkSamples + Self.streamingConfig.rightSamples, 1)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channel = pcm.floatChannelData?[0]
        else {
            return
        }
        pcm.frameLength = AVAudioFrameCount(frameCount)
        channel.initialize(repeating: 0, count: frameCount)
        do {
            try await manager.appendAudio(pcm)
            try await manager.processBufferedAudio()
            try await manager.reset()
        } catch is CancellationError {
            try? await manager.reset()
            throw CancellationError()
        } catch {
            try? await manager.reset()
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
            throw TranscriberError.transcriptionFailed(
                "Parakeet Unified (English) supports English. Choose another model for this language."
            )
        }
        let (engine, boostEngine) = lock.withLock { (self.engine, self.vocabularyBoostEngine) }
        guard let engine else { throw TranscriberError.notLoaded }
        let boostAssets = await boostEngine?.streamingAssets(
            for: language,
            defaultToEnglishWhenAuto: true
        )
        return try await engine.acquire(boostEngine: boostEngine, boostAssets: boostAssets)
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
                tokenTimings: TranscriberAudioSupport.normalizedTokenTimings(result.tokenTimings, for: prepared),
                boostAudit: result.boostAudit
            )
        } catch {
            await decoder.cancel()
            throw error
        }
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
        } catch {
            await decoder.cancel()
            throw error
        }
    }
}

private actor ParakeetUnifiedEngine {
    private var manager: StreamingUnifiedAsrManager?
    private let modelDirectory: URL
    private var configuredBoostFingerprint: [String]?
    private var owner: UUID?

    init(manager: StreamingUnifiedAsrManager, modelDirectory: URL) {
        self.manager = manager
        self.modelDirectory = modelDirectory
    }

    func acquire(
        boostEngine: ParakeetVocabularyBoostEngine?,
        boostAssets: ParakeetVocabularyBoostEngine.StreamingBoostAssets?
    ) async throws -> ParakeetUnifiedDecoder {
        guard owner == nil else {
            throw TranscriberError.transcriptionFailed("Speech decoder is still finishing")
        }
        let id = UUID()
        owner = id
        do {
            let needsCleanReload = manager == nil || (boostAssets == nil && configuredBoostFingerprint != nil)
            let activeManager: StreamingUnifiedAsrManager
            if needsCleanReload {
                // Free the previous manager before loading the replacement so two
                // 0.6B CoreML weight sets are never resident simultaneously (~1.3 GB).
                if let previousManager = manager {
                    manager = nil
                    configuredBoostFingerprint = nil
                    await previousManager.cleanup()
                }
                let cleanManager = StreamingUnifiedAsrManager(
                    config: ParakeetUnifiedAdapter.streamingConfig,
                    encoderPrecision: .int8
                )
                do {
                    try await cleanManager.loadModels(from: modelDirectory)
                } catch {
                    await cleanManager.cleanup()
                    throw error
                }
                manager = cleanManager
                activeManager = cleanManager
                if let boostAssets {
                    do {
                        try await activeManager.configureVocabularyBoosting(
                            vocabulary: boostAssets.vocabulary,
                            ctcModels: boostAssets.ctcModels
                        )
                        configuredBoostFingerprint = boostAssets.fingerprint
                    } catch {
                        // Fail-open: never block dictation when CTC boosting setup fails.
                    }
                }
            } else if let boostAssets, let existingManager = manager {
                try await existingManager.reset()
                if configuredBoostFingerprint != boostAssets.fingerprint {
                    do {
                        try await existingManager.configureVocabularyBoosting(
                            vocabulary: boostAssets.vocabulary,
                            ctcModels: boostAssets.ctcModels
                        )
                        configuredBoostFingerprint = boostAssets.fingerprint
                    } catch {
                        // Fail-open: never block dictation when CTC boosting setup fails.
                    }
                }
                activeManager = existingManager
            } else if let existingManager = manager {
                try await existingManager.reset()
                activeManager = existingManager
            } else {
                throw TranscriberError.notLoaded
            }
            return ParakeetUnifiedDecoder(
                manager: activeManager,
                engine: self,
                id: id,
                boostEngine: boostEngine,
                boostAssets: configuredBoostFingerprint != nil ? boostAssets : nil
            )
        } catch {
            owner = nil
            throw error
        }
    }

    func release(_ id: UUID) {
        if owner == id { owner = nil }
    }
}

private actor ParakeetUnifiedDecoder: DictationStreamingDecoder {
    let manager: StreamingUnifiedAsrManager
    let engine: ParakeetUnifiedEngine
    let id: UUID
    private let boostEngine: ParakeetVocabularyBoostEngine?
    private let boostAssets: ParakeetVocabularyBoostEngine.StreamingBoostAssets?
    private var finished = false
    private var sampleCount = 0
    private var accumulatedTimings: [TranscriptTokenTiming] = []
    private var accumulatedReplacements: [VocabularyRescorer.RescoringResult] = []

    init(
        manager: StreamingUnifiedAsrManager,
        engine: ParakeetUnifiedEngine,
        id: UUID,
        boostEngine: ParakeetVocabularyBoostEngine?,
        boostAssets: ParakeetVocabularyBoostEngine.StreamingBoostAssets?
    ) {
        self.manager = manager
        self.engine = engine
        self.id = id
        self.boostEngine = boostEngine
        self.boostAssets = boostAssets
    }

    private var reusablePCMBuffer: AVAudioPCMBuffer?

    private func enqueueSamples(_ samples: [Float]) async throws {
        guard !finished else { throw CancellationError() }
        try Task.checkCancellation()
        guard !samples.isEmpty else { return }
        let pcm = try TranscriberAudioSupport.copyIntoReusableMonoPCMBuffer(samples, cache: &reusablePCMBuffer)
        try await manager.appendAudio(pcm)
        try await manager.processBufferedAudio()
        drainTimings(await manager.consumeTokenTimings())
        if boostAssets != nil {
            accumulatedReplacements.append(contentsOf: await manager.consumeVocabularyReplacements())
        }
        sampleCount += samples.count
    }

    func append(_ samples: [Float]) async throws -> String {
        guard !finished else { throw CancellationError() }
        try Task.checkCancellation()
        try await enqueueSamples(samples)
        return await manager.getPartialTranscript()
    }

    func finish(remainingSamples: [Float]) async throws -> DetailedTranscription {
        try await enqueueSamples(remainingSamples)
        return try await finish()
    }

    func finish() async throws -> DetailedTranscription {
        guard !finished else { throw CancellationError() }
        let text = try await manager.finish()
        drainTimings(await manager.consumeTokenTimings())
        if boostAssets != nil {
            accumulatedReplacements.append(contentsOf: await manager.consumeVocabularyReplacements())
        }
        let audit: VocabularyBoostAudit?
        if let boostEngine, let boostAssets {
            audit = await boostEngine.recordStreamingReplacements(
                accumulatedReplacements,
                terms: boostAssets.terms,
                attemptLanguage: boostAssets.attemptLanguage
            )
        } else {
            audit = nil
        }
        finished = true
        await engine.release(id)
        return DetailedTranscription(
            text: text,
            tokenTimings: TranscriberAudioSupport.normalizedTokenTimings(
                accumulatedTimings,
                originalSampleCount: sampleCount
            ),
            boostAudit: audit
        )
    }

    func cancel() async {
        guard !finished else { return }
        finished = true
        try? await manager.reset()
        await engine.release(id)
    }

    private func drainTimings(_ timings: [TokenTiming]) {
        for timing in timings {
            accumulatedTimings.append(
                TranscriptTokenTiming(
                    token: timing.token,
                    startTime: timing.startTime,
                    endTime: timing.endTime
                )
            )
        }
    }
}
