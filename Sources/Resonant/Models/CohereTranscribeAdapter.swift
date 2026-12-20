import CoreML
import Defaults
import FluidAudio
import Foundation
import os

/// Wraps FluidAudio's Core ML / Apple Neural Engine Cohere pipeline
/// (`CoherePipeline`), supporting both legacy Cohere Transcribe (`03-2026`)
/// and Cohere Transcribe 2 Nano (`2.0-nano`, 450M INT8 encoder + FP16 decoder).
final class CohereTranscribeAdapter: Transcriber, @unchecked Sendable {

    enum Variant: String, CaseIterable, Sendable {
        case march2026
        case transcribe2NanoANE

        var modelID: String {
            switch self {
            case .march2026: "cohere-transcribe-q8"
            case .transcribe2NanoANE: "cohere-transcribe-2-nano-ane"
            }
        }

        var displayName: String {
            switch self {
            case .march2026: "Cohere Transcribe (Beta)"
            case .transcribe2NanoANE: "Cohere Transcribe 2 Nano (ANE)"
            }
        }

        var description: String {
            switch self {
            case .march2026: "14 languages · ANE · ~2 GB"
            case .transcribe2NanoANE:
                "14 languages · auto-detect · Neural Engine · low RAM · \(ModelFileManifest.cohereTranscribe2NanoANE.approximateSizeText)"
            }
        }

        var downloadSizeBytes: Int64 {
            switch self {
            case .march2026: 2_000_000_000
            case .transcribe2NanoANE: ModelFileManifest.cohereTranscribe2NanoANE.totalBytes
            }
        }

        var modelURL: URL? {
            switch self {
            case .march2026: URL(string: "https://huggingface.co/FluidInference/cohere-transcribe-03-2026-coreml")
            case .transcribe2NanoANE: URL(string: "https://huggingface.co/FluidInference/cohere-transcribe-2.0-nano-coreml")
            }
        }

        var cohereModel: CohereAsrConfig.Model {
            switch self {
            case .march2026: .transcribeMarch2026
            case .transcribe2NanoANE: .transcribe2Nano
            }
        }

        var repo: Repo { cohereModel.repo }

        var supportsAutoLanguageDetection: Bool { cohereModel.detectsLanguage }

        /// The 03-2026 repo places `vocab.json` at the repo root instead of `q8/`;
        /// 2.0 Nano ships `q8/vocab.json` alongside its compiled bundles.
        var needsRootVocabWorkaround: Bool { self == .march2026 }
    }

    private static let log = Logger.resonant("CohereTranscribeAdapter")

    let variant: Variant
    var id: String { variant.modelID }
    var displayName: String { variant.displayName }
    var description: String { variant.description }
    var downloadSizeBytes: Int64 { variant.downloadSizeBytes }
    var modelURL: URL? { variant.modelURL }
    let supportedLanguageCodes: Set<String> = [
        "en", "fr", "de", "es", "it", "pt", "nl",
        "pl", "el", "ar", "ja", "zh", "vi", "ko",
    ]
    var supportsAutoLanguageDetection: Bool { variant.supportsAutoLanguageDetection }

    private let lock = NSLock()
    private var pipeline: CoherePipeline?
    private var loadedModels: CoherePipeline.LoadedModels?
    private var holdsSharedRef = false
    private var loadGeneration: UInt64 = 0

    /// Cohere 03-2026 has no language-ID; pick a default when caller doesn't specify one.
    /// English is the lowest-WER setting on the published benchmarks.
    private static let fallbackLanguage: CohereAsrConfig.Language = .english

    init(variant: Variant = .march2026) {
        self.variant = variant
    }

    deinit {
        if lock.withLock({ holdsSharedRef }) {
            if #available(macOS 15, *) {
                let variant = self.variant
                Task { await MeetingSharedModelStore.shared.releaseCohere(variant: variant) }
            }
        }
    }

    var isLoaded: Bool {
        lock.withLock { loadedModels != nil }
    }

    var isDownloaded: Bool {
        Self.isDownloaded(variant: variant)
    }

    var onDiskCacheBytes: Int64 {
        let dir = Self.modelDirectory(for: variant)
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileSizeKey],
            options: [],
            errorHandler: nil
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey]) else {
                continue
            }
            if let allocated = values.totalFileAllocatedSize {
                total += Int64(allocated)
            } else if let size = values.fileSize {
                total += Int64(size)
            }
        }
        return min(total, downloadSizeBytes)
    }

    var requiresDownload: Bool { true }
    var preservesVerifiedDownloadOnLoadTimeout: Bool { variant == .transcribe2NanoANE }

    func verifyDownloadedIntegrity() async throws -> DownloadedModelIntegrity {
        switch variant {
        case .transcribe2NanoANE:
            return try await ResumableModelDownloader.verifyManifest(
                .cohereTranscribe2NanoANE,
                in: Self.repoDirectory(for: .transcribe2NanoANE)
            )
        case .march2026:
            return .noManifest
        }
    }

    static func repoDirectory(for variant: Variant = .transcribe2NanoANE) -> URL {
        modelDirectory(for: variant).deletingLastPathComponent()
    }

    static func isDownloaded(variant: Variant = .march2026) -> Bool {
        if variant == .transcribe2NanoANE {
            let repoDir = repoDirectory(for: .transcribe2NanoANE)
            return ModelFileManifest.cohereTranscribe2NanoANE.files.allSatisfy { file in
                ResumableModelDownloader.fileSize(repoDir.appendingPathComponent(file.path)) == file.size
            }
        }
        let dir = modelDirectory(for: variant)
        let fm = FileManager.default
        return ModelNames.CohereTranscribe.requiredModels.allSatisfy { fileName in
            let url = dir.appendingPathComponent(fileName)
            if fileName.hasSuffix(".mlmodelc") {
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory),
                      isDirectory.boolValue,
                      fm.fileExists(atPath: url.appendingPathComponent("coremldata.bin").path)
                else {
                    return false
                }
                return fileExistsAndNonEmpty(url.appendingPathComponent("model.mil"), fileManager: fm)
                    && fileExistsAndNonEmpty(url.appendingPathComponent("weights/weight.bin"), fileManager: fm)
            }
            return fileExistsAndNonEmpty(url, fileManager: fm)
        }
    }

    /// File-only download. Used by both the dictation `download(...)` flow
    /// and the meeting tab's downloader so neither path triggers a wasted
    /// `loadFromDisk()` against weights that the meeting `MeetingSharedModelStore`
    /// will load fresh anyway.
    static func downloadFilesOnly(
        variant: Variant = .march2026,
        onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void
    ) async throws {
        try await ModelDownloadLock.withLock(reportingWaitTo: onProgress) {
            if variant == .transcribe2NanoANE {
                let parent = parentDirectory()
                let repoDir = repoDirectory(for: .transcribe2NanoANE)
                let modelDir = modelDirectory(for: .transcribe2NanoANE)
                try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
                ModelCacheBackupExclusion.excludeDirectory(parent)
                ModelCacheBackupExclusion.excludeDirectory(repoDir)
                onProgress(ModelDownloadProgress(fraction: 0, phase: .preparing))
                try await ResumableModelDownloader(manifest: .cohereTranscribe2NanoANE)
                    .download(to: repoDir) { completedBytes, totalBytes in
                        let fraction = totalBytes > 0 ? Double(completedBytes) / Double(totalBytes) : 0
                        onProgress(ModelDownloadProgress(fraction: min(fraction, 1), phase: .downloading))
                    }
                ModelCacheBackupExclusion.excludeDirectory(modelDir)
                return
            }
            if variant.needsRootVocabWorkaround {
                // FluidAudio's ModelHub.download walks only the `q8/` subPath and then
                // verifies every entry in `requiredModels` is on disk — including
                // `vocab.json`, which lives at the repo root for 03-2026. Stage it first so
                // the post-download check passes.
                try await ensureVocabPresent(for: variant)
            }
            let parent = parentDirectory()
            ModelCacheBackupExclusion.excludeDirectory(parent)
            try await ModelHub.download(variant.repo, to: parent) { progress in
                onProgress(ModelDownloadProgress(progress))
            }
            ModelCacheBackupExclusion.excludeDirectory(modelDirectory(for: variant))
        }
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        try await Self.downloadFilesOnly(variant: variant, onProgress: onProgress)
        onProgress(ModelDownloadProgress(fraction: 1.0, phase: .downloading))
    }

    func load() async throws {
        guard !isLoaded else { return }
        guard isDownloaded else { throw TranscriberError.notDownloaded }
        if #available(macOS 15, *) {
            let generation = lock.withLock { loadGeneration }
            let (pipeline, models) = try await MeetingSharedModelStore.shared.acquireCohere(variant: variant)
            var ownsAcquisition = true
            do {
                try await Self.warmUp(pipeline: pipeline, models: models, variant: variant)
                let shouldRelease: Bool = lock.withLock {
                    guard self.loadGeneration == generation,
                          !AppTerminationGate.isTerminating,
                          self.loadedModels == nil else {
                        return true
                    }
                    self.pipeline = pipeline
                    self.loadedModels = models
                    self.holdsSharedRef = true
                    return false
                }
                if shouldRelease {
                    ownsAcquisition = false
                    await MeetingSharedModelStore.shared.releaseCohere(variant: variant)
                    if !isLoaded {
                        throw CancellationError()
                    }
                } else {
                    ownsAcquisition = false
                }
            } catch {
                if ownsAcquisition {
                    await MeetingSharedModelStore.shared.releaseCohere(variant: variant)
                }
                throw error
            }
        } else {
            try await loadFromDisk()
        }
    }

    func transcribe(audioURL: URL, language: String? = nil) async throws -> String {
        if !isLoaded { try await load() }
        let prepared = try TranscriberAudioSupport.preparedInput(from: audioURL)
        return try await runTranscription(prepared: prepared, language: language)
    }

    func transcribe(audioSamples: [Float], language: String? = nil) async throws -> String {
        if !isLoaded { try await load() }
        let prepared = try TranscriberAudioSupport.preparedInput(audioSamples)
        return try await runTranscription(prepared: prepared, language: language)
    }

    func unload() {
        let (releaseHandle, shouldRelease) = lock.withLock {
            () -> (TranscriberAudioSupport.OffMainReleaseHandle?, Bool) in
            loadGeneration &+= 1
            let handle = TranscriberAudioSupport.detachForOffMainRelease(&pipeline, &loadedModels)
            let held = holdsSharedRef
            holdsSharedRef = false
            return (handle, held)
        }
        TranscriberAudioSupport.releaseOffMain(releaseHandle)
        if shouldRelease, #available(macOS 15, *) {
            let variant = self.variant
            Task { await MeetingSharedModelStore.shared.releaseCohere(variant: variant) }
        }
    }

    /// Without this the registry's load-failure recovery re-runs the same failing
    /// load against the same corrupt cache, so a truncated bundle is unrecoverable
    /// from inside the app.
    func purgeDownloadedModel() {
        unload()
        Self.log.info("Purging Cohere CoreML (\(self.variant.rawValue, privacy: .public)) cache")
        try? FileManager.default.removeItem(at: Self.modelDirectory(for: variant))
    }

    // MARK: - Pure Helpers

    static func resolvedCoreMLLanguage(
        for variant: Variant,
        language: String?,
        durationSeconds: Double,
        primedLanguages: [String]
    ) -> CohereAsrConfig.Language? {
        switch variant {
        case .march2026:
            return mapFixedLanguage(language, primedLanguages: primedLanguages)
        case .transcribe2NanoANE:
            guard let hint = CohereTranscribe2Adapter.resolvedLanguageHint(
                language,
                durationSeconds: durationSeconds,
                primedLanguages: primedLanguages
            ) else {
                return nil
            }
            return CohereAsrConfig.Language(rawValue: hint)
        }
    }

    static func resolvedCoreMLTranscriptMode(
        for variant: Variant,
        removeFillersEnabled: Bool,
        removeFalseStartsEnabled: Bool
    ) -> CohereAsrConfig.TranscriptMode {
        guard variant.cohereModel.supportsTranscriptModes else {
            return .verbatim
        }
        return (removeFillersEnabled && removeFalseStartsEnabled) ? .clean : .verbatim
    }

    static func resolvedCoreMLChunkingMode(
        resolvedLanguage: CohereAsrConfig.Language?,
        primedLanguages: [String]
    ) -> CoherePipeline.ChunkingMode {
        if resolvedLanguage == nil {
            let hasSpacelessPrimed = primedLanguages.contains { raw in
                guard let code = CohereTranscribe2Adapter.normalizedBaseLanguageCode(raw) else { return false }
                return code == "ja" || code == "zh"
            }
            if hasSpacelessPrimed {
                return .pauseAligned()
            }
        }
        return .automatic
    }

    // MARK: - Internals

    private func loadFromDisk() async throws {
        try Task.checkCancellation()
        let generation = lock.withLock { loadGeneration }
        let dir = Self.modelDirectory(for: variant)
        let models = try await CoherePipeline.loadModels(
            encoderDir: dir,
            decoderDir: dir,
            vocabDir: dir,
            model: variant.cohereModel,
            wordTimestamps: false
        )
        try Task.checkCancellation()
        let pipeline = CoherePipeline()
        try await Self.warmUp(pipeline: pipeline, models: models, variant: variant)
        lock.withLock {
            guard self.loadGeneration == generation,
                  !AppTerminationGate.isTerminating,
                  self.loadedModels == nil else {
                return
            }
            self.pipeline = pipeline
            self.loadedModels = models
        }
    }

    private static func warmUp(
        pipeline: CoherePipeline,
        models: CoherePipeline.LoadedModels,
        variant: Variant
    ) async throws {
        try Task.checkCancellation()
        let silence = [Float](repeating: 0, count: TranscriberAudioSupport.minimumSampleCount)
        let mode: CohereAsrConfig.TranscriptMode = variant.cohereModel.supportsTranscriptModes ? .clean : .verbatim
        do {
            _ = try await pipeline.transcribe(
                audio: silence,
                models: models,
                language: .english,
                transcriptMode: mode,
                maxNewTokens: 1
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.log.debug("Cohere warm-up pass skipped: \(error.localizedDescription, privacy: .public)")
        }
        try Task.checkCancellation()
    }

    private func runTranscription(
        prepared: TranscriberAudioSupport.PreparedInput,
        language: String?
    ) async throws -> String {
        let (pipeline, models) = lock.withLock { (self.pipeline, self.loadedModels) }
        guard let pipeline, let models else {
            throw TranscriberError.notLoaded
        }
        let rawDurationSeconds = Double(prepared.originalSampleCount) / Double(DictationAudioAnalyzer.sampleRate)
        let primedLanguages = Defaults[.primedLanguages]
        let resolvedLanguage = Self.resolvedCoreMLLanguage(
            for: variant,
            language: language,
            durationSeconds: rawDurationSeconds,
            primedLanguages: primedLanguages
        )
        let transcriptMode = Self.resolvedCoreMLTranscriptMode(
            for: variant,
            removeFillersEnabled: Defaults[.removeFillersEnabled],
            removeFalseStartsEnabled: Defaults[.removeFalseStartsEnabled]
        )
        let chunking = Self.resolvedCoreMLChunkingMode(
            resolvedLanguage: resolvedLanguage,
            primedLanguages: primedLanguages
        )

        let result = try await pipeline.transcribeLong(
            audio: prepared.preparedSamples,
            models: models,
            language: resolvedLanguage,
            transcriptMode: transcriptMode,
            chunking: chunking,
            skipSilentWindows: true
        )
        if result.cappedWindows > 0 {
            Self.log.warning(
                "Cohere CoreML (\(self.variant.rawValue, privacy: .public)) hit KV-cache cap on \(result.cappedWindows, privacy: .public) window(s)"
            )
        }
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func mapFixedLanguage(
        _ language: String?,
        primedLanguages: [String]
    ) -> CohereAsrConfig.Language {
        let candidate: String? = {
            if let language, !language.isEmpty, language.lowercased() != "auto" {
                return language
            }
            return primedLanguages.first
        }()
        guard let candidate, !candidate.isEmpty else { return fallbackLanguage }
        let normalized = candidate.lowercased()
        let baseCode = normalized.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? normalized
        return CohereAsrConfig.Language(rawValue: baseCode) ?? fallbackLanguage
    }

    private static func parentDirectory() -> URL {
        MLModelConfigurationUtils.defaultModelsDirectory()
    }

    static func modelDirectory(for variant: Variant = .march2026) -> URL {
        MLModelConfigurationUtils.defaultModelsDirectory(for: variant.repo)
    }

    private static func fileExistsAndNonEmpty(_ url: URL, fileManager: FileManager) -> Bool {
        guard fileManager.fileExists(atPath: url.path) else { return false }
        let attrs = try? fileManager.attributesOfItem(atPath: url.path)
        return ((attrs?[.size] as? NSNumber)?.int64Value ?? 0) > 0
    }

    private static func ensureVocabPresent(for variant: Variant) async throws {
        let dir = modelDirectory(for: variant)
        let dest = dir.appendingPathComponent(ModelNames.CohereTranscribe.vocab)
        if FileManager.default.fileExists(atPath: dest.path) { return }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        ModelCacheBackupExclusion.excludeDirectory(parentDirectory())
        ModelCacheBackupExclusion.excludeDirectory(dir)
        // URL components are compile-time constants; force-unwrap is safe.
        let url = URL(
            string: "https://huggingface.co/FluidInference/cohere-transcribe-03-2026-coreml/resolve/main/\(ModelNames.CohereTranscribe.vocab)"
        )!
        let data = try await ModelHub.fetchFile(from: url, description: ModelNames.CohereTranscribe.vocab)
        try data.write(to: dest, options: .atomic)
    }
}
