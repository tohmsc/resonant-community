import Defaults
import Foundation
import FluidAudio
import os

/// Wraps FluidAudio's Parakeet v3-family models (CoreML / Apple Neural Engine):
/// Parakeet TDT v3, Parakeet Ultra, and Underdog Bark 3.0 Clean.
final class FluidAudioAdapter: LivePreviewCapableTranscriber, StreamingDictationTranscriber, VocabularyBoostSupporting, @unchecked Sendable {

    var supportsSpeculativeStreaming: Bool { variant != .bark3Clean }

    enum Variant: Sendable, Equatable {
        case parakeetV3
        case parakeetUltra
        case bark3Clean

        var modelVersion: AsrModelVersion {
            switch self {
            case .parakeetV3: return .v3
            case .parakeetUltra: return .ultra
            case .bark3Clean: return .bark3Clean
            }
        }

        var repo: Repo {
            switch self {
            case .parakeetV3: return .parakeetV3
            case .parakeetUltra: return .parakeetUltra
            case .bark3Clean: return .bark3Clean
            }
        }

        var id: String {
            switch self {
            case .parakeetV3: return "parakeet-tdt-0.6b-v3"
            case .parakeetUltra: return "parakeet-ultra-0.6b"
            case .bark3Clean: return "bark-3.0-clean"
            }
        }

        var displayName: String {
            switch self {
            case .parakeetV3: return "Parakeet v3"
            case .parakeetUltra: return "Parakeet Ultra"
            case .bark3Clean: return "Bark 3.0 Clean (Beta)"
            }
        }

        var description: String {
            switch self {
            case .parakeetV3:
                return "Best accuracy · 25 languages · Apple Neural Engine · ~500 MB"
            case .parakeetUltra:
                return "Higher-accuracy Parakeet · 25 languages · Apple Neural Engine · ~630 MB"
            case .bark3Clean:
                return "Fast clean English · drops fillers & false starts · Apple Neural Engine · ~440 MB"
            }
        }

        var downloadSizeBytes: Int64 {
            switch self {
            case .parakeetV3: return 500_000_000
            case .parakeetUltra: return 630_000_000
            case .bark3Clean: return 440_000_000
            }
        }

        var modelURL: URL? {
            switch self {
            case .parakeetV3:
                return URL(string: "https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml")
            case .parakeetUltra:
                return URL(string: "https://huggingface.co/FluidInference/parakeet-ultra-coreml")
            case .bark3Clean:
                return URL(string: "https://huggingface.co/FluidInference/bark-3.0-coreml")
            }
        }

        var supportedLanguageCodes: Set<String> {
            switch self {
            case .parakeetV3, .parakeetUltra:
                return [
                    "bg", "cs", "da", "de", "el", "en", "es", "et",
                    "fi", "fr", "hr", "hu", "it", "lt", "lv", "mt",
                    "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "uk",
                ]
            case .bark3Clean:
                return ["en"]
            }
        }

        var supportsAutoLanguageDetection: Bool {
            switch self {
            case .parakeetV3, .parakeetUltra: return true
            case .bark3Clean: return false
            }
        }
    }

    private static let log = Logger.resonant("FluidAudioAdapter")

    /// FluidAudio 0.13.x renamed the v3 cache folder. Keep the old name here so existing
    /// users can have their cache migrated in place instead of re-downloading ~470 MB.
    private static let legacyV3FolderName = "parakeet-tdt-0.6b-v3-coreml"

    let variant: Variant
    var id: String { variant.id }
    var displayName: String { variant.displayName }
    var description: String { variant.description }
    /// Measured cache footprint. Overstating it makes the disk-space check
    /// refuse installs that would fit.
    var downloadSizeBytes: Int64 { variant.downloadSizeBytes }
    var modelURL: URL? { variant.modelURL }
    var supportedLanguageCodes: Set<String> { variant.supportedLanguageCodes }
    var supportsAutoLanguageDetection: Bool { variant.supportsAutoLanguageDetection }
    let supportsDiskBackedURLTranscription = true
    var preservesVerifiedDownloadOnLoadTimeout: Bool { variant == .parakeetV3 }

    func verifyDownloadedIntegrity() async throws -> DownloadedModelIntegrity {
        guard variant == .parakeetV3 else { return .noManifest }
        return try await ResumableModelDownloader.verifyManifest(
            .parakeetV3,
            in: AsrModels.defaultCacheDirectory(for: .v3)
        )
    }

    private var asrManager: AsrManager?
    private var loadedModels: AsrModels?
    private var cachedDecoderLayerCount: Int?
    private var acquiredSharedModels = false
    private var didRegisterExternalModels = false
    private var sharedRegistrationGeneration: UInt64 = 0
    private var vocabularyBoostEngine: ParakeetVocabularyBoostEngine?
    private let lock = NSLock()

    init(variant: Variant = .parakeetV3) {
        self.variant = variant
        if variant == .parakeetV3 {
            Self.migrateV3CacheFolderIfNeeded()
        }
    }

    deinit {
        let (wasShared, didRegisterExternal, generation) = lock.withLock {
            (acquiredSharedModels, didRegisterExternalModels, sharedRegistrationGeneration &+ 1)
        }
        if wasShared {
            if variant == .parakeetV3 {
                Task { await MeetingSharedModelStore.shared.releaseParakeetModels() }
            } else if variant == .parakeetUltra {
                Task { await MeetingSharedModelStore.shared.releaseParakeetUltraModels() }
            }
        } else if didRegisterExternal {
            if variant == .parakeetV3 {
                Task { await MeetingSharedModelStore.shared.registerDictationParakeetModels(nil, generation: generation) }
            } else if variant == .parakeetUltra {
                Task { await MeetingSharedModelStore.shared.registerDictationParakeetUltraModels(nil, generation: generation) }
            }
        }
    }

    /// Installs (or removes) the engine that rescores decodes toward the
    /// user's vocabulary. The engine itself decides per-dictation whether it
    /// can run (terms available, CTC model downloaded, explicit English or a
    /// first-pass transcript confidently identified as English on device).
    func installVocabularyBoostEngine(_ engine: ParakeetVocabularyBoostEngine?) {
        lock.withLock { vocabularyBoostEngine = engine }
    }

    /// Vocabulary rescoring for in-memory decodes. The disk-backed URL route
    /// intentionally skips boosting: the CTC spotter needs the full sample
    /// array, and loading it would defeat that route's constant-memory point.
    private func applyVocabularyBoostIfAvailable(
        _ result: ASRResult,
        samples: [Float],
        languageHint: Language?,
        selectedLanguage: String?,
        acousticScores: ParakeetVocabularyBoostEngine.AcousticScores? = nil
    ) async -> (result: ASRResult, audit: VocabularyBoostAudit?) {
        guard let engine = lock.withLock({ vocabularyBoostEngine }) else {
            acousticScores?.cancel()
            return (result, nil)
        }
        return await engine.rescoredResult(
            result,
            audioSamples: samples,
            languageHint: languageHint,
            selectedLanguage: selectedLanguage,
            acousticScores: acousticScores
        )
    }

    var isLoaded: Bool {
        lock.withLock { asrManager != nil }
    }

    var isDownloaded: Bool {
        let dir = AsrModels.defaultCacheDirectory(for: variant.modelVersion)
        let fm = FileManager.default
        let requiredFiles = ModelNames.ASR.requiredModelsV3(precision: .int8)
            .union([ModelNames.ASR.vocabularyFile])
        return requiredFiles.allSatisfy { fileName in
            let url = dir.appendingPathComponent(fileName)
            if fileName.hasSuffix(".mlmodelc") {
                var isDirectory: ObjCBool = false
                // Interrupted downloads can leave the bundle and coremldata.bin without weights.
                guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
                    && isDirectory.boolValue
                    && fm.fileExists(atPath: url.appendingPathComponent("coremldata.bin").path)
                else {
                    return false
                }
                return fileExistsAndIsNonEmptyFile(url.appendingPathComponent("model.mil"), fileManager: fm)
                    && fileExistsAndIsNonEmptyFile(url.appendingPathComponent("weights/weight.bin"), fileManager: fm)
            }
            return fm.fileExists(atPath: url.path)
        }
    }

    /// One-shot migration for users who updated from a FluidAudio version < 0.13.x.
    /// Renames the legacy cache folder to the current name so the existing models are
    /// reused instead of triggering a silent ~470 MB re-download on first launch.
    ///
    /// Safe under all conditions:
    /// - If the new folder already exists, this is a no-op (keeps new, leaves legacy alone).
    /// - If the legacy folder doesn't exist, this is a no-op.
    /// - If the move fails, we fall through to FluidAudio's normal download path — same
    ///   behavior as if this migration had never run.
    private static func migrateV3CacheFolderIfNeeded() {
        let current = AsrModels.defaultCacheDirectory(for: .v3)
        let legacy = current.deletingLastPathComponent().appendingPathComponent(legacyV3FolderName)
        let fm = FileManager.default

        guard fm.fileExists(atPath: legacy.path) else { return }
        guard !fm.fileExists(atPath: current.path) else { return }

        do {
            try fm.moveItem(at: legacy, to: current)
            log.info("Migrated Parakeet v3 cache: \(legacyV3FolderName, privacy: .public) -> \(current.lastPathComponent, privacy: .public)")
        } catch {
            log.error("Parakeet v3 cache migration failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    var requiresDownload: Bool { true }

    var onDiskCacheBytes: Int64 {
        let dir = AsrModels.defaultCacheDirectory(for: variant.modelVersion)
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileSizeKey],
            options: [],
            errorHandler: nil
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
            total += Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
        }
        return total
    }

    static func downloadFilesOnly(
        variant: Variant = .parakeetV3,
        onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void
    ) async throws {
        switch variant {
        case .parakeetV3:
            // FluidAudio's own downloader restarts a dropped file from byte zero
            // and never verifies content. The manifest is the same file set it
            // would fetch, so the cache it later loads from is identical.
            let cacheDirectory = AsrModels.defaultCacheDirectory(for: .v3)
            try await ModelDownloadLock.withLock(reportingWaitTo: onProgress) {
                onProgress(ModelDownloadProgress(fraction: 0, phase: .preparing))
                try await ResumableModelDownloader(manifest: .parakeetV3)
                    .download(to: cacheDirectory) { completedBytes, totalBytes in
                        let fraction = totalBytes > 0 ? Double(completedBytes) / Double(totalBytes) : 0
                        onProgress(ModelDownloadProgress(fraction: min(fraction, 1), phase: .downloading))
                    }
            }
        case .parakeetUltra, .bark3Clean:
            if variant == .bark3Clean {
                guard #available(macOS 15, *) else {
                    throw AsrModelsError.loadingFailed(
                        "Bark 3.0 Clean requires macOS 15 (its compressed encoder uses macOS 15 Core ML ops)."
                    )
                }
            }
            try await ModelDownloadLock.withLock(reportingWaitTo: onProgress) {
                try await ModelHub.download(
                    variant.repo,
                    to: MLModelConfigurationUtils.defaultModelsDirectory(),
                    additionalModelNames: [ModelNames.ASR.vocabularyFile]
                ) { progress in
                    onProgress(ModelDownloadProgress(progress))
                }
            }
        }
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        try await Self.downloadFilesOnly(variant: variant, onProgress: onProgress)
        onProgress(ModelDownloadProgress(fraction: 1.0, phase: .downloading))
    }

    func load() async throws {
        guard !isLoaded else { return }
        // Use AsrModels.loadLocal instead of loadFromCache: loadFromCache delegates to
        // ModelHub.loadModels, which silently deletes bundles and re-downloads hundreds
        // of MB with zero progress inside the registry's load watchdog.
        // Fail fast if files are missing so the registry's download path (progress UI,
        // stall watchdog, retries) owns all network work.
        guard isDownloaded else {
            throw TranscriberError.notDownloaded
        }
        if let sharedModels = await acquireSharedModelsIfLoaded() {
            do {
                let manager = AsrManager(config: .default)
                try await manager.loadModels(sharedModels)
                let decoderLayers = await manager.decoderLayerCount
                try await warmUp(manager, decoderLayers: decoderLayers)
                try Task.checkCancellation()
                let committed = lock.withLock { () -> Bool in
                    guard asrManager == nil else { return false }
                    asrManager = manager
                    loadedModels = sharedModels
                    cachedDecoderLayerCount = decoderLayers
                    acquiredSharedModels = true
                    didRegisterExternalModels = false
                    sharedRegistrationGeneration &+= 1
                    return true
                }
                if !committed {
                    await releaseAcquiredSharedModels()
                }
                return
            } catch {
                await releaseAcquiredSharedModels()
                throw error
            }
        }
        let version = variant.modelVersion
        let cacheDirectory = AsrModels.defaultCacheDirectory(for: version)
        let loadTask = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try AsrModels.loadLocal(from: cacheDirectory, version: version)
        }
        let models = try await withTaskCancellationHandler {
            try await loadTask.value
        } onCancel: {
            loadTask.cancel()
        }
        try Task.checkCancellation()
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        let decoderLayers = await manager.decoderLayerCount
        try await warmUp(manager, decoderLayers: decoderLayers)
        try Task.checkCancellation()
        let generation = lock.withLock { () -> UInt64 in
            asrManager = manager
            loadedModels = models
            cachedDecoderLayerCount = decoderLayers
            acquiredSharedModels = false
            didRegisterExternalModels = variant == .parakeetV3 || variant == .parakeetUltra
            sharedRegistrationGeneration &+= 1
            return sharedRegistrationGeneration
        }
        if variant == .parakeetV3 {
            Task { await MeetingSharedModelStore.shared.registerDictationParakeetModels(models, generation: generation) }
        } else if variant == .parakeetUltra {
            Task { await MeetingSharedModelStore.shared.registerDictationParakeetUltraModels(models, generation: generation) }
        }
    }

    private func acquireSharedModelsIfLoaded() async -> AsrModels? {
        switch variant {
        case .parakeetV3:
            return await MeetingSharedModelStore.shared.acquireParakeetModelsIfLoaded()
        case .parakeetUltra:
            return await MeetingSharedModelStore.shared.acquireParakeetUltraModelsIfLoaded()
        case .bark3Clean:
            return nil
        }
    }

    private func releaseAcquiredSharedModels() async {
        switch variant {
        case .parakeetV3:
            await MeetingSharedModelStore.shared.releaseParakeetModels()
        case .parakeetUltra:
            await MeetingSharedModelStore.shared.releaseParakeetUltraModels()
        case .bark3Clean:
            break
        }
    }

    /// The first prediction after a load pays Core ML's ANE program setup.
    /// Spend it on a second of silence inline before reporting ready so the
    /// user's first dictation runs against an already-compiled ANE graph.
    private func warmUp(_ manager: AsrManager, decoderLayers: Int) async throws {
        try Task.checkCancellation()
        let silence = [Float](repeating: 0, count: TranscriberAudioSupport.minimumSampleCount)
        do {
            var decoderState = TdtDecoderState.make(decoderLayers: decoderLayers)
            _ = try await manager.transcribe(silence, decoderState: &decoderState, language: nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.log.debug("Parakeet warm-up pass skipped: \(error.localizedDescription, privacy: .public)")
        }
        try Task.checkCancellation()
    }

    func transcribe(audioURL: URL, language: String? = nil) async throws -> String {
        try await transcribeDetailed(audioURL: audioURL, language: language).text
    }

    func transcribeDetailed(audioURL: URL, language: String?) async throws -> DetailedTranscription {
        if !isLoaded {
            // Model was evicted or never fully initialised — attempt a warm reload
            // before giving up, so the user's dictation isn't lost.
            try await load()
        }
        guard let manager = lock.withLock({ asrManager }) else {
            throw TranscriberError.notLoaded
        }
        let languageHint = FluidAudioLanguageHint.map(language)
        let estimatedSampleCount = try TranscriberAudioSupport.estimatedSampleCount(from: audioURL)

        if estimatedSampleCount > TranscriberAudioSupport.maximumInMemorySampleCount,
           let engine = lock.withLock({ vocabularyBoostEngine }) {
            await engine.recordDiskBackedBypass(selectedLanguage: language)
        }

        if estimatedSampleCount < TranscriberAudioSupport.minimumSampleCount {
            return try await transcribePreparedInput(
                manager,
                audioURL: audioURL,
                languageHint: languageHint,
                selectedLanguage: language
            )
        }
        do {
            let result = try await transcribe(manager, audioURL: audioURL, language: languageHint)
            return try await resolvedTranscriptionOrPreparedRetry(
                from: result,
                manager: manager,
                audioURL: audioURL,
                languageHint: languageHint,
                selectedLanguage: language,
                originalSampleCount: estimatedSampleCount
            )
        } catch let cancellationError as CancellationError {
            throw cancellationError
        } catch {
            try Task.checkCancellation()
            if estimatedSampleCount > TranscriberAudioSupport.maximumInMemorySampleCount {
                Self.log.info("Parakeet disk-backed transcription failed; retrying disk-backed URL")
                let result = try await transcribe(manager, audioURL: audioURL, language: languageHint)
                return try await resolvedTranscriptionOrPreparedRetry(
                    from: result,
                    manager: manager,
                    audioURL: audioURL,
                    languageHint: languageHint,
                    selectedLanguage: language,
                    originalSampleCount: estimatedSampleCount,
                    allowsEmptyResultRetry: false
                )
            }
            if estimatedSampleCount > 0 {
                Self.log.info("Parakeet file transcription failed; retrying prepared samples")
                return try await transcribePreparedInput(
                    manager,
                    audioURL: audioURL,
                    languageHint: languageHint,
                    selectedLanguage: language
                )
            }
            // ANE timeouts and transient CoreML failures can occur under thermal
            // pressure or scheduler contention — retry once before giving up.
            let result = try await transcribe(manager, audioURL: audioURL, language: languageHint)
            return try await resolvedTranscriptionOrPreparedRetry(
                from: result,
                manager: manager,
                audioURL: audioURL,
                languageHint: languageHint,
                selectedLanguage: language,
                originalSampleCount: estimatedSampleCount,
                allowsEmptyResultRetry: false
            )
        }
    }

    func transcribe(audioSamples: [Float], language: String? = nil) async throws -> String {
        try await transcribeDetailed(audioSamples: audioSamples, language: language).text
    }

    func transcribeDetailed(audioSamples: [Float], language: String? = nil) async throws -> DetailedTranscription {
        if !isLoaded {
            try await load()
        }
        guard let manager = lock.withLock({ asrManager }) else {
            throw TranscriberError.notLoaded
        }

        let languageHint = FluidAudioLanguageHint.map(language)
        let preparedInput = try TranscriberAudioSupport.preparedInput(audioSamples)
        return try await decodedAndBoostedTranscription(
            manager,
            preparedInput: preparedInput,
            languageHint: languageHint,
            selectedLanguage: language
        )
    }

    func makePreviewDecoder(language _: String?) -> DictationLivePreviewController.Decode? {
        makePreviewDecoder()
    }

    func makeDictationStream(language: String?) async throws -> any DictationStreamingDecoder {
        guard variant != .bark3Clean else {
            throw TranscriberError.transcriptionFailed("Bark 3.0 Clean does not support speculative streaming.")
        }
        if !isLoaded {
            try await load()
        }
        let emitRollingPreview = Defaults[.liveTranscriptPreviewEnabled]
            || (Defaults[.liveFieldStreamingEnabled] && Defaults[.autoPasteEnabled])
        return try makeFluidAudioStream(
            language: language,
            emitRollingPreview: emitRollingPreview
        )
    }

    func makeFluidAudioStream(
        language: String?,
        emitRollingPreview: Bool,
        policy: PauseCommittedStreamingPolicy = PauseCommittedStreamingPolicy(),
        isMeetingBusy: PauseCommittedStreamingDecoder.MeetingBusyCheck? = nil,
        isLivePreviewSystemAllowed: @escaping PauseCommittedStreamingDecoder.LivePreviewAllowedCheck = {
            SystemLoadLevel.resolve(
                thermalState: ProcessInfo.processInfo.thermalState,
                isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled
            ).allowsLiveTranscriptPreview
        },
        uptimeProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) throws -> PauseCommittedStreamingDecoder {
        guard variant != .bark3Clean else {
            throw TranscriberError.transcriptionFailed("Bark 3.0 Clean does not support speculative streaming.")
        }
        let (manager, models) = lock.withLock { (asrManager, loadedModels) }
        guard manager != nil, let models else {
            throw TranscriberError.notLoaded
        }
        let variant = self.variant
        let languageHint = FluidAudioLanguageHint.map(language)
        let previewManager = AsrManager(config: .default, models: models)
        let store = MeetingSharedModelStore.shared
        let meetingBusyCheck: PauseCommittedStreamingDecoder.MeetingBusyCheck = isMeetingBusy ?? {
            let excludesOwned = self.lock.withLock { self.acquiredSharedModels }
            return await store.isParakeetMeetingBusy(
                variant: variant,
                excludingOwnedReference: excludesOwned
            )
        }

        return PauseCommittedStreamingDecoder(
            policy: policy,
            emitRollingPreview: emitRollingPreview,
            decodeSegment: { request in
                if request.phase == .preview {
                    try Task.checkCancellation()
                    guard let prepared = try Self.preparePreviewInput(request.samples) else {
                        return PauseCommittedStreamingDecoder.DecodeResult(
                            text: "",
                            detectedLanguage: nil,
                            tokenTimings: []
                        )
                    }
                    let layers = await self.resolvedDecoderLayerCount(for: previewManager)
                    var state = TdtDecoderState.make(decoderLayers: layers)
                    let result = try await previewManager.transcribe(
                        prepared.preparedSamples,
                        decoderState: &state,
                        language: languageHint
                    )
                    try Task.checkCancellation()
                    let rawTimings = self.rawDetailedTranscription(from: result).tokenTimings
                    return PauseCommittedStreamingDecoder.DecodeResult(
                        text: result.text,
                        detectedLanguage: nil,
                        tokenTimings: TranscriberAudioSupport.normalizedTokenTimings(rawTimings, for: prepared)
                    )
                }

                guard let activeManager = self.lock.withLock({ self.asrManager }) else {
                    throw TranscriberError.notLoaded
                }
                let prepared = try request.preparedInput ?? TranscriberAudioSupport.preparedInput(request.samples)
                let detailed = try await self.decodedAndBoostedTranscription(
                    activeManager,
                    preparedInput: prepared,
                    languageHint: languageHint,
                    selectedLanguage: language
                )
                return PauseCommittedStreamingDecoder.DecodeResult(
                    text: detailed.text,
                    detectedLanguage: nil,
                    tokenTimings: detailed.tokenTimings,
                    boostAudit: detailed.boostAudit
                )
            },
            isMeetingBusy: meetingBusyCheck,
            isLivePreviewSystemAllowed: isLivePreviewSystemAllowed,
            uptimeProvider: uptimeProvider
        )
    }

    /// Prepares a rolling preview window without rejecting silent or short buffers
    /// so active speculative streams stay intact when the user pauses.
    static func preparePreviewInput(
        _ samples: [Float]
    ) throws -> TranscriberAudioSupport.PreparedInput? {
        do {
            return try TranscriberAudioSupport.preparedInput(samples)
        } catch is TranscriberError {
            return nil
        }
    }

    /// A separate decoder state with the same loaded Core ML model objects.
    /// Never loads/downloads weights or invokes vocabulary recovery for preview.
    func makePreviewDecoder() -> DictationLivePreviewController.Decode? {
        guard let models = lock.withLock({ loadedModels }) else { return nil }
        let manager = AsrManager(config: .default, models: models)
        return { samples in
            try Task.checkCancellation()
            var state = TdtDecoderState.make(decoderLayers: await self.resolvedDecoderLayerCount(for: manager))
            let result = try await manager.transcribe(samples, decoderState: &state)
            try Task.checkCancellation()
            return (result.tokenTimings ?? []).map {
                TranscriptTokenTiming(token: $0.token, startTime: $0.startTime, endTime: $0.endTime)
            }
        }
    }

    func unload() {
        let (releaseHandle, wasShared, didRegisterExternal, generation) = lock.withLock {
            () -> (TranscriberAudioSupport.OffMainReleaseHandle?, Bool, Bool, UInt64) in
            let handle = TranscriberAudioSupport.detachForOffMainRelease(&asrManager, &loadedModels)
            cachedDecoderLayerCount = nil
            let shared = acquiredSharedModels
            let registered = didRegisterExternalModels
            acquiredSharedModels = false
            didRegisterExternalModels = false
            sharedRegistrationGeneration &+= 1
            return (handle, shared, registered, sharedRegistrationGeneration)
        }
        TranscriberAudioSupport.releaseOffMain(releaseHandle)
        if wasShared {
            if variant == .parakeetV3 {
                Task { await MeetingSharedModelStore.shared.releaseParakeetModels() }
            } else if variant == .parakeetUltra {
                Task { await MeetingSharedModelStore.shared.releaseParakeetUltraModels() }
            }
        } else if didRegisterExternal {
            if variant == .parakeetV3 {
                Task { await MeetingSharedModelStore.shared.registerDictationParakeetModels(nil, generation: generation) }
            } else if variant == .parakeetUltra {
                Task { await MeetingSharedModelStore.shared.registerDictationParakeetUltraModels(nil, generation: generation) }
            }
        }
    }

    func purgeDownloadedModel() {
        unload()

        let fm = FileManager.default
        let current = AsrModels.defaultCacheDirectory(for: variant.modelVersion)

        Self.log.info("Purging \(self.displayName, privacy: .public) cache")
        try? fm.removeItem(at: current)
        if variant == .parakeetV3 {
            let legacy = current.deletingLastPathComponent().appendingPathComponent(Self.legacyV3FolderName)
            try? fm.removeItem(at: legacy)
        }
    }

    private func resolvedText(from result: ASRResult) -> String {
        TranscriptionSpacingDebug.logSuspiciousSampleIfNeeded(result, source: "dictation")
        return result.text
    }

    private func resolvedTranscription(
        from result: ASRResult,
        originalSampleCount: Int
    ) -> DetailedTranscription {
        let transcription = rawDetailedTranscription(from: result)
        return DetailedTranscription(
            text: transcription.text,
            tokenTimings: TranscriberAudioSupport.normalizedTokenTimings(
                transcription.tokenTimings,
                originalSampleCount: originalSampleCount
            )
        )
    }

    private func resolvedTranscription(
        from result: ASRResult,
        preparedInput: TranscriberAudioSupport.PreparedInput
    ) -> DetailedTranscription {
        let transcription = rawDetailedTranscription(from: result)
        return DetailedTranscription(
            text: transcription.text,
            tokenTimings: TranscriberAudioSupport.normalizedTokenTimings(
                transcription.tokenTimings,
                for: preparedInput
            )
        )
    }

    private func rawDetailedTranscription(from result: ASRResult) -> DetailedTranscription {
        DetailedTranscription(
            text: resolvedText(from: result),
            tokenTimings: (result.tokenTimings ?? []).map {
                TranscriptTokenTiming(
                    token: $0.token,
                    startTime: Double($0.startTime),
                    endTime: Double($0.endTime)
                )
            }
        )
    }

    private func resolvedTranscriptionOrPreparedRetry(
        from result: ASRResult,
        manager: AsrManager,
        audioURL: URL,
        languageHint: Language?,
        selectedLanguage: String?,
        originalSampleCount: Int,
        allowsEmptyResultRetry: Bool = true
    ) async throws -> DetailedTranscription {
        let transcription = resolvedTranscription(
            from: result,
            originalSampleCount: originalSampleCount
        )
        guard transcription.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return transcription
        }

        // Preserve FluidAudio's constant-memory URL route for long recordings.
        // Loading a full prepared array here would defeat the routing decision
        // made before inference and can multiply memory use for long memos.
        guard originalSampleCount <= TranscriberAudioSupport.maximumInMemorySampleCount else {
            guard allowsEmptyResultRetry else { return transcription }
            try Task.checkCancellation()
            Self.log.info("Parakeet disk-backed transcription returned empty; retrying disk-backed URL")
            let retryResult = try await transcribe(manager, audioURL: audioURL, language: languageHint)
            return resolvedTranscription(
                from: retryResult,
                originalSampleCount: originalSampleCount
            )
        }

        Self.log.info("Parakeet file transcription returned empty; retrying prepared samples")
        return try await transcribePreparedInput(
            manager,
            audioURL: audioURL,
            languageHint: languageHint,
            selectedLanguage: selectedLanguage
        )
    }

    private func transcribePreparedInput(
        _ manager: AsrManager,
        audioURL: URL,
        languageHint: Language?,
        selectedLanguage: String?
    ) async throws -> DetailedTranscription {
        let preparedInput = try TranscriberAudioSupport.preparedInput(from: audioURL)
        return try await decodedAndBoostedTranscription(
            manager,
            preparedInput: preparedInput,
            languageHint: languageHint,
            selectedLanguage: selectedLanguage
        )
    }

    /// Decodes prepared samples and applies vocabulary rescoring. The CTC
    /// pass the rescoring needs starts with the decode so the two overlap.
    private func decodedAndBoostedTranscription(
        _ manager: AsrManager,
        preparedInput: TranscriberAudioSupport.PreparedInput,
        languageHint: Language?,
        selectedLanguage: String?
    ) async throws -> DetailedTranscription {
        let acousticScores = lock.withLock { vocabularyBoostEngine }?.startAcousticScores(
            audioSamples: preparedInput.preparedSamples,
            selectedLanguage: selectedLanguage
        )
        let result: ASRResult
        do {
            result = try await FluidAudioRetryPolicy.retryOnce(
                operation: {
                    try await self.transcribe(
                        manager,
                        samples: preparedInput.preparedSamples,
                        language: languageHint
                    )
                },
                retry: {
                    try await self.transcribe(
                        manager,
                        samples: preparedInput.preparedSamples,
                        language: languageHint
                    )
                }
            )
        } catch {
            acousticScores?.cancel()
            throw error
        }
        let boosted = await applyVocabularyBoostIfAvailable(
            result,
            samples: preparedInput.preparedSamples,
            languageHint: languageHint,
            selectedLanguage: selectedLanguage,
            acousticScores: acousticScores
        )
        var transcription = resolvedTranscription(
            from: boosted.result, preparedInput: preparedInput
        )
        transcription.boostAudit = boosted.audit
        return transcription
    }

    private func fileExistsAndIsNonEmptyFile(_ url: URL, fileManager: FileManager) -> Bool {
        guard fileManager.fileExists(atPath: url.path) else {
            return false
        }
        do {
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            return ((attributes[.size] as? NSNumber)?.int64Value ?? 0) > 0
        } catch {
            return false
        }
    }

    private func resolvedDecoderLayerCount(for manager: AsrManager) async -> Int {
        if let cached = lock.withLock({ cachedDecoderLayerCount }) {
            return cached
        }
        let layers = await manager.decoderLayerCount
        lock.withLock {
            if cachedDecoderLayerCount == nil {
                cachedDecoderLayerCount = layers
            }
        }
        return layers
    }

    private func transcribe(_ manager: AsrManager, audioURL: URL, language: Language?) async throws -> ASRResult {
        var decoderState = TdtDecoderState.make(decoderLayers: await resolvedDecoderLayerCount(for: manager))
        return try await manager.transcribe(audioURL, decoderState: &decoderState, language: language)
    }

    private func transcribe(_ manager: AsrManager, samples: [Float], language: Language?) async throws -> ASRResult {
        var decoderState = TdtDecoderState.make(decoderLayers: await resolvedDecoderLayerCount(for: manager))
        return try await manager.transcribe(samples, decoderState: &decoderState, language: language)
    }
}

/// Centralizes Fluid's one-shot transient retry rule so cancellation can never
/// be mistaken for an ANE/Core ML failure and replayed.
enum FluidAudioRetryPolicy {
    static func retryOnce<Value>(
        operation: () async throws -> Value,
        retry: () async throws -> Value
    ) async throws -> Value {
        do {
            return try await operation()
        } catch let cancellationError as CancellationError {
            throw cancellationError
        } catch {
            try Task.checkCancellation()
            return try await retry()
        }
    }
}

/// Maps Resonant's ISO 639-1 language strings to FluidAudio's script-aware
/// `Language` enum used by the v3 joint decoder. Returns `nil` for "auto",
/// unknown codes, or unsupported languages — the model then runs without
/// script bias.
enum FluidAudioLanguageHint {
    static func map(_ language: String?) -> Language? {
        guard let base = CohereTranscribe2Adapter.normalizedBaseLanguageCode(language) else { return nil }
        return Language(rawValue: base)
    }
}
