@preconcurrency import AVFoundation
import FluidAudio
import Foundation

/// Multilingual streaming dictation backed by NVIDIA Nemotron Unified ASR 0.6B
/// (25 European languages + auto-detect, int8 FastConformer-RNNT on ANE), with
/// built-in streaming CTC vocabulary boosting when dictating in English.
/// One leased decoder owns the streaming state until finish/cancel.
final class NemotronUnifiedAdapter: StreamingDictationTranscriber, VocabularyBoostSupporting, @unchecked Sendable {
    let id = "nemotron-unified-multilingual-int8"
    let displayName = "Nemotron Unified (Beta)"
    let description = "25 European languages · transcribes while you speak · Apple Neural Engine"
    let downloadSizeBytes: Int64 = 650_000_000
    let modelURL = URL(string: "https://huggingface.co/FluidInference/nemotron-labs-unified-asr-0.6b-coreml")
    let supportedLanguageCodes: Set<String> = Set(
        NemotronUnifiedLanguage.allCases
            .filter { $0 != .auto }
            .map(\.rawValue)
    )
    let supportsAutoLanguageDetection = true
    let supportsDiskBackedURLTranscription = true
    let requiresDownload = true

    private let lock = NSLock()
    private var engine: NemotronUnifiedEngine?
    private var vocabularyBoostEngine: ParakeetVocabularyBoostEngine?

    private static let defaultConfig = UnifiedConfig(family: .nemotronMultilingual(.auto))
    private static let repo = UnifiedModelFamily.nemotronMultilingual(.auto).repo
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
        let family = UnifiedModelFamily.nemotronMultilingual(.auto)
        let files = [
            family.streamingEncoderFile(precision: .int8, contextSuffix: Self.defaultConfig.contextSuffix),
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

    static func mapLanguage(_ language: String?) -> NemotronUnifiedLanguage {
        guard let language, !language.isEmpty else { return .auto }
        let normalized = language.lowercased()
        if normalized == "auto" { return .auto }
        let baseCode = normalized.split(separator: "-").first.map(String.init) ?? normalized
        return NemotronUnifiedLanguage(rawValue: baseCode) ?? .auto
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        let manager = StreamingUnifiedAsrManager(
            config: Self.defaultConfig,
            encoderPrecision: .int8
        )
        try await ModelDownloadLock.withLock(reportingWaitTo: onProgress) {
            try await manager.loadModels(to: Self.root) { onProgress(ModelDownloadProgress($0)) }
        }
        try await Self.warmUp(manager, config: Self.defaultConfig)
        lock.withLock {
            engine = NemotronUnifiedEngine(
                manager: manager,
                loadedLanguage: .auto,
                modelDirectory: Self.directory
            )
        }
    }

    func load() async throws {
        guard !isLoaded else { return }
        guard isDownloaded else { throw TranscriberError.notDownloaded }
        let manager = StreamingUnifiedAsrManager(
            config: Self.defaultConfig,
            encoderPrecision: .int8
        )
        try await manager.loadModels(from: Self.directory)
        try await Self.warmUp(manager, config: Self.defaultConfig)
        lock.withLock {
            engine = NemotronUnifiedEngine(
                manager: manager,
                loadedLanguage: .auto,
                modelDirectory: Self.directory
            )
        }
    }

    fileprivate static func warmUp(_ manager: StreamingUnifiedAsrManager, config: UnifiedConfig) async throws {
        try Task.checkCancellation()
        let frameCount = max(config.chunkSamples + config.rightSamples, 1)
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

    func prewarm(language: String?) async {
        let (engine, boostEngine) = lock.withLock { (self.engine, self.vocabularyBoostEngine) }
        guard let engine else { return }
        let resolvedLanguage = Self.mapLanguage(language)
        let boostAssets = await boostEngine?.streamingAssets(
            for: language,
            defaultToEnglishWhenAuto: false
        )
        await engine.prewarm(language: resolvedLanguage, boostAssets: boostAssets)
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
        let (engine, boostEngine) = lock.withLock { (self.engine, self.vocabularyBoostEngine) }
        guard let engine else { throw TranscriberError.notLoaded }
        let resolvedLanguage = Self.mapLanguage(language)
        let boostAssets = await boostEngine?.streamingAssets(
            for: language,
            defaultToEnglishWhenAuto: false
        )
        return try await engine.acquire(
            language: resolvedLanguage,
            boostEngine: boostEngine,
            boostAssets: boostAssets
        )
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

private actor NemotronUnifiedEngine {
    private var manager: StreamingUnifiedAsrManager?
    private var loadedLanguage: NemotronUnifiedLanguage?
    private let modelDirectory: URL
    private var configuredBoostFingerprint: [String]?
    private var owner: UUID?
    private var generation: UInt64 = 0
    private var managerID = UUID()
    private var inFlightBoostConfiguration: Task<Void, Never>?

    init(
        manager: StreamingUnifiedAsrManager,
        loadedLanguage: NemotronUnifiedLanguage,
        modelDirectory: URL
    ) {
        self.manager = manager
        self.loadedLanguage = loadedLanguage
        self.modelDirectory = modelDirectory
    }

    private func recordBoostConfiguredIfMatching(managerID targetManagerID: UUID, fingerprint: [String]) {
        if self.managerID == targetManagerID {
            configuredBoostFingerprint = fingerprint
        }
    }

    func prewarm(
        language: NemotronUnifiedLanguage,
        boostAssets: ParakeetVocabularyBoostEngine.StreamingBoostAssets?
    ) async {
        guard owner == nil, !Task.isCancelled else { return }
        generation &+= 1
        let targetGeneration = generation
        if let existing = inFlightBoostConfiguration {
            await existing.value
            if inFlightBoostConfiguration == existing {
                inFlightBoostConfiguration = nil
            }
        }
        guard !Task.isCancelled, owner == nil, generation == targetGeneration else { return }
        let needsFreshManager = manager == nil
            || language != loadedLanguage
            || (boostAssets == nil && configuredBoostFingerprint != nil)
        if needsFreshManager {
            // Free the previous manager before allocating the replacement so two
            // 0.6B CoreML weight sets are never resident simultaneously (~1.3 GB).
            if let previousManager = manager {
                manager = nil
                loadedLanguage = nil
                configuredBoostFingerprint = nil
                managerID = UUID()
                await previousManager.cleanup()
            }
            guard !Task.isCancelled, owner == nil, generation == targetGeneration else { return }

            let nextConfig = UnifiedConfig(family: .nemotronMultilingual(language))
            let nextManager = StreamingUnifiedAsrManager(
                config: nextConfig,
                encoderPrecision: .int8
            )
            var nextBoostFingerprint: [String]?
            do {
                try Task.checkCancellation()
                try await nextManager.loadModels(from: modelDirectory)
                try await NemotronUnifiedAdapter.warmUp(nextManager, config: nextConfig)
                try Task.checkCancellation()
                if let boostAssets {
                    if (try? await nextManager.configureVocabularyBoosting(
                        vocabulary: boostAssets.vocabulary,
                        ctcModels: boostAssets.ctcModels
                    )) != nil {
                        nextBoostFingerprint = boostAssets.fingerprint
                    }
                    try Task.checkCancellation()
                }
            } catch {
                await nextManager.cleanup()
                return
            }
            guard !Task.isCancelled, owner == nil, generation == targetGeneration else {
                await nextManager.cleanup()
                return
            }
            manager = nextManager
            managerID = UUID()
            loadedLanguage = language
            configuredBoostFingerprint = nextBoostFingerprint
            return
        }
        guard !Task.isCancelled, owner == nil, generation == targetGeneration else { return }
        if let boostAssets, configuredBoostFingerprint != boostAssets.fingerprint, let targetManager = manager {
            let targetManagerID = managerID
            let boostTask = Task {
                if (try? await targetManager.configureVocabularyBoosting(
                    vocabulary: boostAssets.vocabulary,
                    ctcModels: boostAssets.ctcModels
                )) != nil {
                    self.recordBoostConfiguredIfMatching(
                        managerID: targetManagerID,
                        fingerprint: boostAssets.fingerprint
                    )
                }
            }
            inFlightBoostConfiguration = boostTask
            await boostTask.value
            if inFlightBoostConfiguration == boostTask {
                inFlightBoostConfiguration = nil
            }
        }
    }

    func acquire(
        language: NemotronUnifiedLanguage,
        boostEngine: ParakeetVocabularyBoostEngine?,
        boostAssets: ParakeetVocabularyBoostEngine.StreamingBoostAssets?
    ) async throws -> NemotronUnifiedDecoder {
        guard owner == nil else {
            throw TranscriberError.transcriptionFailed("Speech decoder is still finishing")
        }
        let id = UUID()
        owner = id
        generation &+= 1
        do {
            if let pendingBoost = inFlightBoostConfiguration {
                await pendingBoost.value
                if inFlightBoostConfiguration == pendingBoost {
                    inFlightBoostConfiguration = nil
                }
            }
            let needsFreshManager = manager == nil
                || language != loadedLanguage
                || (boostAssets == nil && configuredBoostFingerprint != nil)
            let activeManager: StreamingUnifiedAsrManager
            if needsFreshManager {
                if let previousManager = manager {
                    manager = nil
                    loadedLanguage = nil
                    configuredBoostFingerprint = nil
                    managerID = UUID()
                    await previousManager.cleanup()
                }
                let nextManager = StreamingUnifiedAsrManager(
                    config: UnifiedConfig(family: .nemotronMultilingual(language)),
                    encoderPrecision: .int8
                )
                do {
                    try await nextManager.loadModels(from: modelDirectory)
                } catch {
                    await nextManager.cleanup()
                    throw error
                }
                manager = nextManager
                managerID = UUID()
                loadedLanguage = language
                configuredBoostFingerprint = nil
                activeManager = nextManager
            } else if let existingManager = manager {
                try await existingManager.reset()
                activeManager = existingManager
            } else {
                throw TranscriberError.notLoaded
            }
            if let boostAssets, configuredBoostFingerprint != boostAssets.fingerprint {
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
            return NemotronUnifiedDecoder(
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

private actor NemotronUnifiedDecoder: DictationStreamingDecoder {
    let manager: StreamingUnifiedAsrManager
    let engine: NemotronUnifiedEngine
    let id: UUID
    private let boostEngine: ParakeetVocabularyBoostEngine?
    private let boostAssets: ParakeetVocabularyBoostEngine.StreamingBoostAssets?
    private var finished = false
    private var sampleCount = 0
    private var accumulatedTimings: [TranscriptTokenTiming] = []
    private var accumulatedReplacements: [VocabularyRescorer.RescoringResult] = []

    init(
        manager: StreamingUnifiedAsrManager,
        engine: NemotronUnifiedEngine,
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
        let buffer = try TranscriberAudioSupport.copyIntoReusableMonoPCMBuffer(samples, cache: &reusablePCMBuffer)
        try await manager.appendAudio(buffer)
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
