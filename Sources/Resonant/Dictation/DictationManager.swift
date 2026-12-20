import Foundation
import AppKit
import os

@MainActor
private final class DictationCancellationToken {
    private var isCancelled = false

    func cancel() {
        isCancelled = true
    }

    func check() throws {
        if isCancelled {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }
}

/// Orchestrates: start recording → stop → transcribe → post-process → return result.
/// Knows only about Transcriber protocol — never about FluidAudio directly.
@MainActor
final class DictationManager {

    typealias CanonicalAudioLoader = @Sendable (URL) async throws -> [Float]

    private let log = Logger.resonant("DictationManager")

    let streaming = DictationStreamingController()
    private var captureTranscriber: (any Transcriber)?
    private var fallbackCaptureTranscriber: (any Transcriber)?
    private var requestedFallbackModelID: String?
    private(set) var isWaitingForModelAtStop = false
    private var captureLanguage: String?
    private let audioRecorder: AudioRecorder
    private let modelRegistry: ModelRegistry
    private let postProcessor: PostProcessor
    private let contextExtractor: ContextExtractor
    private let personalizationLearningEngine: PersonalizationLearningEngine?
    private let canonicalAudioLoader: CanonicalAudioLoader

    private var recordingURL: URL?
    private var recordingStart: Date?
    private(set) var lastCaptureDiagnostics: DictationCaptureDiagnostics?
    /// Wall-clock length of the most recent capture, kept alongside
    /// `lastCaptureDiagnostics` so callers can tell a short press from a
    /// device that stopped delivering audio mid-recording.
    private(set) var lastCaptureWallDurationSeconds: TimeInterval?
    private(set) var lastSilenceDiagnostics: DictationAudioAnalyzer.Diagnostics?
    /// Which stage produced `lastSilenceDiagnostics`: "pre_transcription_gate"
    /// (audio rejected before ASR ran) or "post_transcription" (ASR ran and
    /// returned nothing). Telemetry needs the split — the two have different
    /// fixes — and dB heuristics can't reconstruct it after the fact.
    private(set) var lastSilenceDiagnosticsReason: String?
    private(set) var lastFailureDiscardedRecording = false
    private(set) var lastFailedRecordingStash: FailedRecordingStash?
    private var activeCancellationToken: DictationCancellationToken?
    /// Tests shorten the decode deadline; production derives it from clip length.
    var decodeTimeoutOverride: Duration?
    /// Optional capture acquisition override so tests can exercise stop pipelines without opening a microphone.
    var acquireRecordingOverride: (() async throws -> URL?)?
    private var activePipeline: (id: UUID, task: Task<TranscriptionResult, Error>)?

    /// Whether the most recent recording used a warm capture session. Reset on next start.
    var lastDidUseWarmSession: Bool { audioRecorder.didUseWarmSession }

    /// Integrity of the most recent capture: how much of the wall-clock
    /// recording actually reached the file. `.intact` when unknown (no capture
    /// yet, or diagnostics unavailable).
    var lastCaptureIntegrity: DictationCaptureIntegrity {
        guard let wallSeconds = lastCaptureWallDurationSeconds,
              let diagnostics = lastCaptureDiagnostics else {
            return .intact
        }
        return DictationCaptureIntegrityPolicy.assessment(
            wallSeconds: wallSeconds,
            capturedSeconds: diagnostics.duration
        )
    }

    init(
        audioRecorder: AudioRecorder,
        modelRegistry: ModelRegistry,
        postProcessor: PostProcessor,
        contextExtractor: ContextExtractor,
        personalizationLearningEngine: PersonalizationLearningEngine? = nil,
        canonicalAudioLoader: @escaping CanonicalAudioLoader = { url in
            try await DictationManager.loadCanonicalAudio(from: url)
        }
    ) {
        self.audioRecorder = audioRecorder
        self.modelRegistry = modelRegistry
        self.postProcessor = postProcessor
        self.contextExtractor = contextExtractor
        self.personalizationLearningEngine = personalizationLearningEngine
        self.canonicalAudioLoader = canonicalAudioLoader
    }

    nonisolated private static func loadCanonicalAudio(from url: URL) async throws -> [Float] {
        try await Task.detached(priority: .userInitiated) {
            try DictationAudioAnalyzer.loadMono16kSamples(from: url)
        }.value
    }

    var currentCaptureModelID: String? {
        captureTranscriber?.id
    }

    var isStreamingCaptureActive: Bool {
        streaming.isActive
    }

    func setStreamingPreviewEnabled(_ enabled: Bool) {
        streaming.setRollingPreviewEnabled(enabled)
    }

    var currentFallbackModelOption: ModelSwitchFallbackOption? {
        guard let fallback = fallbackCaptureTranscriber,
              fallback.isLoaded || fallback.isDownloaded else {
            return nil
        }
        return ModelSwitchFallbackOption(
            id: fallback.id,
            name: ModelSwitchPolicy.cleanName(fallback.displayName),
            isLoaded: fallback.isLoaded
        )
    }

    /// Lets in-flight dictation respect a live language switch (e.g. clicking
    /// the bottom pill language chip while recording before release/transcribe).
    func updateCaptureLanguageIfRecording(_ language: String) {
        guard captureTranscriber != nil else { return }
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return }
        if captureLanguage != trimmed {
            captureLanguage = trimmed
            _ = streaming.cancel()
            audioRecorder.prepareStreamingCapture(enabled: false)
        }
    }

    /// Switches the model assigned to the active recording while keeping a
    /// previously loaded model pinned as an instant fallback if the new model
    /// needs warm-up at stop time.
    func switchCaptureModelIfRecording(to newModel: any Transcriber) {
        guard activePipeline == nil,
              let current = captureTranscriber,
              current.id != newModel.id else {
            return
        }
        if let existingFallback = fallbackCaptureTranscriber,
           existingFallback.id == newModel.id {
            fallbackCaptureTranscriber = current.isLoaded || current.isDownloaded ? current : nil
            if fallbackCaptureTranscriber == nil {
                modelRegistry.releaseAfterUse(current)
            }
            captureTranscriber = existingFallback
        } else {
            if let existingFallback = fallbackCaptureTranscriber {
                if !existingFallback.isLoaded && current.isLoaded {
                    modelRegistry.releaseAfterUse(existingFallback)
                    fallbackCaptureTranscriber = current
                } else {
                    modelRegistry.releaseAfterUse(current)
                }
            } else if current.isLoaded || current.isDownloaded {
                fallbackCaptureTranscriber = current
            } else {
                modelRegistry.releaseAfterUse(current)
            }
            modelRegistry.retainForUse(newModel)
            captureTranscriber = newModel
        }
        _ = streaming.cancel()
        audioRecorder.prepareStreamingCapture(enabled: false)
    }

    /// Wakes a stop-time model wait and switches transcription immediately to
    /// `id` (usually the already-loaded fallback model).
    func requestFallbackTranscriber(id: String) {
        requestedFallbackModelID = id
    }

    func setCaptureModelForTesting(_ model: any Transcriber) {
        releaseCaptureModel()
        captureTranscriber = model
        modelRegistry.retainForUse(model)
    }

    func releaseCaptureModelForTesting() {
        releaseCaptureModel()
    }

    // MARK: - Recording

    enum StreamingPreviewMode {
        case automatic
        case enabled
        case disabled
    }

    @discardableResult
    func startRecording(
        selectedInputDeviceUID: String?,
        outputURL: URL? = nil,
        recordingRetention: DictationRecordingRetentionPolicy = .recoverable,
        streamingPreviewMode: StreamingPreviewMode = .automatic
    ) async throws -> URL {
        guard activePipeline == nil, captureTranscriber == nil else {
            throw AudioRecorderError.startFailed
        }
        if let model = modelRegistry.active {
            captureTranscriber = model
            captureLanguage = SettingsManager.shared.transcriptionLanguage
            modelRegistry.retainForUse(model)
            if let streamModel = model as? any StreamingDictationTranscriber,
               streamModel.supportsSpeculativeStreaming,
               model.isLoaded {
                let resolvedRollingPreview: Bool
                switch streamingPreviewMode {
                case .automatic:
                    resolvedRollingPreview = SettingsManager.shared.liveTranscriptPreviewEnabled
                        || (SettingsManager.shared.liveFieldStreamingEnabled && SettingsManager.shared.autoPasteEnabled)
                case .enabled:
                    resolvedRollingPreview = true
                case .disabled:
                    resolvedRollingPreview = false
                }
                audioRecorder.prepareStreamingCapture(enabled: true)
                streaming.begin(
                    buffer: audioRecorder.streamingAudio,
                    transcriber: streamModel,
                    language: captureLanguage,
                    rollingPreviewEnabled: resolvedRollingPreview
                )
            } else {
                streaming.prepareForBatchCapture()
                audioRecorder.prepareStreamingCapture(enabled: false)
            }
        }
        recordingStart = Date()
        lastCaptureDiagnostics = nil
        lastCaptureWallDurationSeconds = nil
        lastSilenceDiagnostics = nil
        lastSilenceDiagnosticsReason = nil
        lastFailureDiscardedRecording = false
        lastFailedRecordingStash = nil
        SentryManager.shared.dictationStart()
        let url: URL
        do {
            url = try await audioRecorder.start(
                selectedInputDeviceUID: selectedInputDeviceUID,
                outputURL: outputURL,
                recordingRetention: recordingRetention
            )
        } catch {
            let retirement = streaming.cancel()
            await retirement?.value
            releaseCaptureModel()
            audioRecorder.prepareStreamingCapture(enabled: false)
            throw error
        }
        recordingURL = url
        return url
    }

    func stopAndTranscribe(
        targetApplication: NSRunningApplication?,
        preloadedHotContext: Task<ContextExtractor.HotContext, Never>? = nil,
        preloadedColdContext: Task<ContextExtractor.ColdContext, Never>? = nil,
        activeRecipientContext: ActiveRecipientContext? = nil,
        fallbackSelectedText: String? = nil,
        fallbackSelectedRange: SelectionRange? = nil,
        extractColdContext: Bool = true,
        latencyLogger: DictationLatencyLogger? = nil,
        onCaptureStopped: (() -> Void)? = nil,
        onModelWaitBegan: (() -> Void)? = nil,
        onModelWaitEnded: (() -> Void)? = nil,
        recordingRetention: DictationRecordingRetentionPolicy = .recoverable,
        effectiveEndUptime: TimeInterval? = nil,
        effectiveDuration: TimeInterval? = nil,
        applyWritingStyleRules: Bool = true
    ) async throws -> TranscriptionResult {
        if let activePipeline {
            return try await activePipeline.task.value
        }

        let pipelineID = UUID()
        let task = Task { @MainActor [self] in
            try await performStopAndTranscribe(
                targetApplication: targetApplication,
                preloadedHotContext: preloadedHotContext,
                preloadedColdContext: preloadedColdContext,
                activeRecipientContext: activeRecipientContext,
                fallbackSelectedText: fallbackSelectedText,
                fallbackSelectedRange: fallbackSelectedRange,
                extractColdContext: extractColdContext,
                latencyLogger: latencyLogger,
                onCaptureStopped: onCaptureStopped,
                onModelWaitBegan: onModelWaitBegan,
                onModelWaitEnded: onModelWaitEnded,
                recordingRetention: recordingRetention,
                acquireRecording: acquireRecordingOverride,
                recordedDurationOverride: effectiveDuration,
                effectiveEndUptime: effectiveEndUptime,
                applyWritingStyleRules: applyWritingStyleRules
            )
        }
        activePipeline = (pipelineID, task)
        defer {
            if activePipeline?.id == pipelineID {
                activePipeline = nil
            }
        }

        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Re-runs the full transcription pipeline on an already-captured clip —
    /// the retry affordance for a failed dictation. The pre-transcription
    /// speech gate is bypassed: the user has explicitly vouched for the audio,
    /// so the recognizer gets a full chance even where the gate would reject.
    func retryTranscribeRecordedClip(
        at url: URL,
        duration: TimeInterval,
        targetApplication: NSRunningApplication?,
        latencyLogger: DictationLatencyLogger? = nil,
        onModelWaitBegan: (() -> Void)? = nil,
        onModelWaitEnded: (() -> Void)? = nil,
        bypassesPreTranscriptionGate: Bool = true,
        applyWritingStyleRules: Bool = true
    ) async throws -> TranscriptionResult {
        if let activePipeline {
            return try await activePipeline.task.value
        }

        let pipelineID = UUID()
        let task = Task { @MainActor [self] in
            try await performStopAndTranscribe(
                targetApplication: targetApplication,
                preloadedHotContext: nil,
                preloadedColdContext: nil,
                activeRecipientContext: nil,
                fallbackSelectedText: nil,
                fallbackSelectedRange: nil,
                extractColdContext: true,
                latencyLogger: latencyLogger,
                onCaptureStopped: nil,
                onModelWaitBegan: onModelWaitBegan,
                onModelWaitEnded: onModelWaitEnded,
                recordingRetention: .recoverable,
                acquireRecording: { url },
                recordedDurationOverride: duration,
                bypassesPreTranscriptionGate: bypassesPreTranscriptionGate,
                deletesRecordingOnCancellation: false,
                applyWritingStyleRules: applyWritingStyleRules
            )
        }
        activePipeline = (pipelineID, task)
        defer {
            if activePipeline?.id == pipelineID {
                activePipeline = nil
            }
        }

        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performStopAndTranscribe(
        targetApplication: NSRunningApplication?,
        preloadedHotContext: Task<ContextExtractor.HotContext, Never>?,
        preloadedColdContext: Task<ContextExtractor.ColdContext, Never>?,
        activeRecipientContext: ActiveRecipientContext?,
        fallbackSelectedText: String?,
        fallbackSelectedRange: SelectionRange?,
        extractColdContext: Bool,
        latencyLogger: DictationLatencyLogger?,
        onCaptureStopped: (() -> Void)?,
        onModelWaitBegan: (() -> Void)? = nil,
        onModelWaitEnded: (() -> Void)? = nil,
        recordingRetention: DictationRecordingRetentionPolicy,
        acquireRecording: (() async throws -> URL?)? = nil,
        recordedDurationOverride: TimeInterval? = nil,
        bypassesPreTranscriptionGate: Bool = false,
        deletesRecordingOnCancellation: Bool = true,
        effectiveEndUptime: TimeInterval? = nil,
        applyWritingStyleRules: Bool = true
    ) async throws -> TranscriptionResult {
        defer {
            streaming.cancel()
            releaseCaptureModel()
        }
        let cancellationToken = DictationCancellationToken()
        activeCancellationToken = cancellationToken
        defer {
            if activeCancellationToken === cancellationToken {
                activeCancellationToken = nil
            }
        }

        latencyLogger?.mark("captureStopStart")
        let acquiredURL: URL?
        if let acquireRecording {
            acquiredURL = try await acquireRecording()
        } else {
            acquiredURL = try await audioRecorder.stop(effectiveEndUptime: effectiveEndUptime)
        }
        guard let url = acquiredURL else {
            if effectiveEndUptime != nil {
                streaming.cancel()
                audioRecorder.streamingAudio.reset()
                if let previousURL = recordingURL {
                    discardFailedRecording(at: previousURL)
                } else {
                    lastFailureDiscardedRecording = true
                }
                recordingURL = nil
                recordingStart = nil
                lastCaptureDiagnostics = DictationCaptureDiagnostics(sampleCount: 0)
                lastCaptureWallDurationSeconds = recordedDurationOverride ?? 0
                try cancellationToken.check()
                latencyLogger?.mark("captureStopEnd")
                onCaptureStopped?()
                throw DictationError.emptyTranscription
            }
            throw DictationError.noRecording
        }
        var pipelineCompletedSuccessfully = false
        defer {
            if recordingRetention.deletesRecordingWhenPipelineExits {
                try? FileManager.default.removeItem(at: url)
                if !pipelineCompletedSuccessfully {
                    lastFailureDiscardedRecording = !FileManager.default.fileExists(atPath: url.path)
                }
            }
        }
        let mirroredSamples: [Float]? = acquireRecording == nil
            ? audioRecorder.consumeCanonicalSamples(for: url)
            : nil
        var coldTask: Task<ContextExtractor.ColdContext, Never>?
        do {
            try cancellationToken.check()
        } catch {
            if deletesRecordingOnCancellation {
                _ = DictationRecordingFileDeletion.removeIfPresent(url)
            }
            throw error
        }
        latencyLogger?.mark("captureStopEnd")
        onCaptureStopped?()

        let duration = recordedDurationOverride ?? Date().timeIntervalSince(recordingStart ?? Date())
        recordingURL = nil
        recordingStart = nil
        let estimatedCaptureDiagnostics: DictationCaptureDiagnostics
        if let mirroredSamples {
            estimatedCaptureDiagnostics = DictationCaptureDiagnostics(
                sampleCount: mirroredSamples.count,
                sampleRate: DictationAudioAnalyzer.sampleRate
            )
        } else {
            do {
                estimatedCaptureDiagnostics = try await Task.detached(priority: .userInitiated) {
                    try TranscriberAudioSupport.captureDiagnostics(from: url)
                }.value
            } catch {
                let captureError = AudioRecorderError.finishFailed("recording file could not be read")
                SentryManager.shared.micCaptureError(captureError)
                throw captureError
            }
        }
        guard var transcriber: any Transcriber = captureTranscriber ?? modelRegistry.active else {
            throw DictationError.noModelSelected
        }
        var pinnedTranscriber: any Transcriber = transcriber
        modelRegistry.retainForUse(pinnedTranscriber)
        defer { modelRegistry.releaseAfterUse(pinnedTranscriber) }

        func applyRequestedFallbackIfNeeded() -> Bool {
            guard let fallbackID = requestedFallbackModelID else { return false }
            requestedFallbackModelID = nil
            let candidate = (fallbackCaptureTranscriber?.id == fallbackID ? fallbackCaptureTranscriber : nil)
                ?? modelRegistry.all.first(where: { $0.id == fallbackID })
            guard let candidate, candidate.isLoaded || candidate.isDownloaded else { return false }
            if candidate.id != pinnedTranscriber.id {
                modelRegistry.retainForUse(candidate)
                modelRegistry.releaseAfterUse(pinnedTranscriber)
                pinnedTranscriber = candidate
                transcriber = candidate
            }
            return true
        }

        // The capture was accepted while the model was still preparing (launch/
        // wake bursts or right after switching models). The audio is safely on
        // disk — join or kick the single serialized ModelRegistry preparation so
        // stop-time waits for it cleanly instead of racing a duplicate self-load.
        if !transcriber.isLoaded, transcriber.id == modelRegistry.active?.id {
            if !modelRegistry.preparationState.isPreparing, transcriber.isDownloaded {
                _ = modelRegistry.ensureActivePreparationStarted(source: .dictationStart)
            }
            if modelRegistry.preparationState.isPreparing {
                isWaitingForModelAtStop = true
                defer { isWaitingForModelAtStop = false }
                onModelWaitBegan?()
                latencyLogger?.mark("modelWaitStart")
                let deadline = Date().addingTimeInterval(DictationModelReadinessPolicy.stopWaitSeconds)
                while !Task.isCancelled {
                    try cancellationToken.check()
                    if applyRequestedFallbackIfNeeded() {
                        if transcriber.isLoaded {
                            break
                        }
                        if !modelRegistry.preparationState.isPreparing,
                           transcriber.isDownloaded,
                           transcriber.id == modelRegistry.active?.id {
                            _ = modelRegistry.ensureActivePreparationStarted(source: .dictationStart)
                        }
                    }
                    guard DictationModelReadinessPolicy.shouldKeepWaiting(
                        isLoaded: transcriber.isLoaded,
                        isPreparing: modelRegistry.preparationState.isPreparing,
                        now: Date(),
                        deadline: deadline
                    ) else {
                        break
                    }
                    try? await Task.sleep(nanoseconds: DictationModelReadinessPolicy.pollIntervalNanoseconds)
                }
                latencyLogger?.mark("modelWaitEnd")
                try cancellationToken.check()
                _ = applyRequestedFallbackIfNeeded()
            }
            if !transcriber.isLoaded {
                let preparationFailed: Bool
                if case .failed = modelRegistry.preparationState {
                    preparationFailed = true
                } else {
                    preparationFailed = false
                }
                if modelRegistry.preparationState.isPreparing || preparationFailed || !transcriber.isDownloaded {
                    lastCaptureDiagnostics = estimatedCaptureDiagnostics
                    lastCaptureWallDurationSeconds = duration
                    if recordingRetention == .recoverable,
                       FileManager.default.fileExists(atPath: url.path) {
                        lastFailedRecordingStash = FailedRecordingStash(url: url, duration: duration)
                    }
                    throw transcriber.isDownloaded ? TranscriberError.notLoaded : TranscriberError.notDownloaded
                }
            }
        } else if !transcriber.isLoaded, !transcriber.isDownloaded {
            lastCaptureDiagnostics = estimatedCaptureDiagnostics
            lastCaptureWallDurationSeconds = duration
            if recordingRetention == .recoverable,
               FileManager.default.fileExists(atPath: url.path) {
                lastFailedRecordingStash = FailedRecordingStash(url: url, duration: duration)
            }
            throw TranscriberError.notDownloaded
        }
        if transcriber.isLoaded {
            try cancellationToken.check()
            onModelWaitEnded?()
        }
        let canonicalSamples: [Float]?
        if let mirroredSamples {
            canonicalSamples = DictationAudioRouting.shouldLoadCanonicalSamples(
                estimatedSampleCount: mirroredSamples.count,
                supportsDiskBackedURLTranscription: transcriber.supportsDiskBackedURLTranscription
            ) ? mirroredSamples : nil
        } else {
            do {
                canonicalSamples = try await DictationAudioRouting.loadCanonicalSamplesIfNeeded(
                    from: url,
                    estimatedSampleCount: estimatedCaptureDiagnostics.sampleCount,
                    supportsDiskBackedURLTranscription: transcriber.supportsDiskBackedURLTranscription,
                    loader: canonicalAudioLoader
                )
            } catch is CancellationError {
                if deletesRecordingOnCancellation {
                    _ = DictationRecordingFileDeletion.removeIfPresent(url)
                }
                throw CancellationError()
            } catch {
                let captureError = AudioRecorderError.finishFailed("recording file could not be decoded")
                SentryManager.shared.micCaptureError(captureError)
                throw captureError
            }
        }
        try cancellationToken.check()

        let captureDiagnostics = DictationCaptureDiagnostics(
            sampleCount: canonicalSamples?.count ?? estimatedCaptureDiagnostics.sampleCount,
            sampleRate: DictationAudioAnalyzer.sampleRate
        )
        latencyLogger?.mark("captureDiagnosticsEnd")
        lastCaptureDiagnostics = captureDiagnostics
        lastCaptureWallDurationSeconds = duration
        let settings = SettingsManager.shared
        let captureRichContext = settings.contextMetadataEnabled
        let language = captureLanguage ?? settings.transcriptionLanguage

        log.info(
            "Dictation capture duration_s=\(duration, privacy: .public) captured_duration_ms=\(captureDiagnostics.durationMilliseconds, privacy: .public) captured_samples=\(captureDiagnostics.sampleCount, privacy: .public)"
        )

        guard captureDiagnostics.sampleCount > 0 else {
            let captureError = AudioRecorderError.finishFailed("recording file contained no audio")
            SentryManager.shared.micCaptureError(captureError)
            discardFailedRecording(at: url)
            throw captureError
        }

        var quietSpeechEligible = false
        do {
            var recognitionDiagnostics: DictationAudioAnalyzer.Diagnostics?
            if let canonicalSamples {
                do {
                    let gate = try await DictationQuietSpeechRecovery.evaluatePreTranscriptionGate(
                        audioSamples: canonicalSamples
                    )
                    recognitionDiagnostics = gate.diagnostics
                    quietSpeechEligible = gate.quietSpeechEligible
                    if !bypassesPreTranscriptionGate, gate.shouldReject {
                        recordSilenceDiagnostics(
                            gate.diagnostics,
                            duration: duration,
                            reason: "pre_transcription_gate"
                        )
                        throw DictationError.emptyTranscription
                    }
                } catch DictationError.emptyTranscription {
                    throw DictationError.emptyTranscription
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    log.debug("Pre-transcription speech gate unavailable: \(error.localizedDescription, privacy: .public)")
                }
            } else {
                log.info("Skipping full-buffer speech gate for disk-backed long-form capture")
            }

            // Hot context: prefer the preloaded handle so the extract has run
            // during speech and the stop path is a cache read. Falls back to a
            // fresh extract if no preload exists.
            let extractor = self.contextExtractor
            let hotContextTask: Task<ContextExtractor.HotContext, Never> = preloadedHotContext
                ?? Task.detached(priority: .userInitiated) {
                    await extractor.extractHot(from: targetApplication)
                }

            // Start rich context as soon as hot context is available so the
            // tree walk can overlap transcription. It is only used for output
            // when already ready by post-processing time; otherwise it still
            // attaches to persisted metadata after paste.
            if captureRichContext && extractColdContext {
                coldTask = preloadedColdContext ?? Task.detached(priority: .userInitiated) {
                    let hot = await hotContextTask.value
                    return await extractor.extractCold(
                        from: targetApplication,
                        bundleId: hot.bundleId,
                        windowTitle: hot.windowTitle,
                        browserURL: hot.browserURL
                    )
                }
            } else {
                preloadedColdContext?.cancel()
                coldTask = nil
            }

            // Raw transcription
            try cancellationToken.check()
            // Segment recovery's VAD pass reads only the samples, so it runs
            // beside the decode instead of after it. The cases that skip
            // recovery are known up front. Instant-on controls microphone
            // readiness only; it must not skip missing-word recovery.
            let prestartedAnalysis: Task<DictationAudioAnalyzer.Analysis, Error>?
            if let canonicalSamples,
               DictationSegmentRecovery.shouldAnalyzeAudio(clipDuration: captureDiagnostics.duration) {
                prestartedAnalysis = Task.detached(priority: .userInitiated) {
                    try await DictationAudioAnalyzer.analyze(audioSamples: canonicalSamples)
                }
            } else {
                prestartedAnalysis = nil
            }
            defer { prestartedAnalysis?.cancel() }
            latencyLogger?.mark("txStart")
            var detailedTranscription: DetailedTranscription
            let decodeTimeout = decodeTimeoutOverride
                ?? DecodeDeadline.budget(forAudioDuration: duration)
            let retryInput: (samples: [Float], wasBoosted: Bool)?
            if bypassesPreTranscriptionGate, let canonicalSamples {
                retryInput = await DictationQuietSpeechRecovery.prepareSamplesForExplicitRetry(canonicalSamples)
                try cancellationToken.check()
            } else {
                retryInput = nil
            }
            let initialDecodeSamples = retryInput?.samples ?? canonicalSamples
            let initialDecodeBoosted = retryInput?.wasBoosted ?? false
            quietSpeechEligible = quietSpeechEligible || initialDecodeBoosted
            do {
                detailedTranscription = try await DecodeDeadline.run(timeout: decodeTimeout) {
                    if let streamed = await self.streaming.finish(canonicalSamples: canonicalSamples, audioURL: url),
                       !streamed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return streamed
                    }
                    if let initialDecodeSamples {
                        return try await transcriber.transcribeDetailed(
                            audioSamples: initialDecodeSamples,
                            language: language
                        )
                    }
                    return try await transcriber.transcribeDetailed(
                        audioURL: url,
                        language: language
                    )
                }
            } catch DictationError.transcriptionTimedOut {
                // The wedged manager is abandoned with its decode; the next
                // capture reloads a fresh one instead of queueing behind it.
                transcriber.unload()
                throw DictationError.transcriptionTimedOut
            }
            try cancellationToken.check()
            modelRegistry.noteModelLoadedIfReady(transcriber)
            latencyLogger?.mark("txEnd")
            latencyLogger?.streamingOutcome = streaming.lastOutcome
            // An empty full-clip decode gets one adaptive recovery pass
            // (quiet-speech gain normalization + voiced-window crop) before
            // the pipeline can conclude "no speech".
            if let recoverySamples = initialDecodeSamples,
               detailedTranscription.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let retried = try await recoverEmptyDecode(
                   samples: recoverySamples,
                   clipDuration: captureDiagnostics.duration,
                   alreadyBoostedOnInitialPass: initialDecodeBoosted,
                   transcriber: transcriber,
                   language: language,
                   cancellationToken: cancellationToken,
                   latencyLogger: latencyLogger
               ) {
                detailedTranscription = retried
            }
            let rawText = detailedTranscription.text
            try cancellationToken.check()
            latencyLogger?.mark("recoveryStart")
            let segmentRecoveryResult: DictationSegmentRecoveryResult
            if canonicalSamples == nil {
                segmentRecoveryResult = DictationSegmentRecoveryResult(
                    recoveredTranscript: nil,
                    trace: .skipped(
                        outcome: "skipped_disk_backed_long_form",
                        originalTranscript: rawText
                    )
                )
            } else if !DictationSegmentRecovery.shouldAnalyzeAudio(
                clipDuration: captureDiagnostics.duration
            ) {
                segmentRecoveryResult = DictationSegmentRecoveryResult(
                    recoveredTranscript: nil,
                    trace: .skipped(
                        outcome: "skipped_short_clip",
                        originalTranscript: rawText
                    )
                )
            } else {
                segmentRecoveryResult = try await recoverSegmentedTranscriptIfNeeded(
                    audioSamples: canonicalSamples!,
                    initialTranscript: rawText,
                    duration: captureDiagnostics.duration,
                    transcriber: transcriber,
                    language: language,
                    cancellationToken: cancellationToken,
                    prestartedAnalysis: prestartedAnalysis
                )
            }
            try cancellationToken.check()
            latencyLogger?.mark("recoveryEnd")
            latencyLogger?.mark("ctxAwaitStart")
            guard var resolvedHot = await DictationAsyncDeadline.valueUnlessCancelled(
                hotContextTask
            ) else {
                throw CancellationError()
            }
            resolvedHot.activeRecipient = activeRecipientContext
            try cancellationToken.check()
            latencyLogger?.mark("ctxAwaitEnd")
            latencyLogger?.setTargetBundleId(resolvedHot.bundleId)
            let resolvedSelection = Self.resolvedSelection(
                liveText: resolvedHot.selectedText,
                liveRange: resolvedHot.selectedRange,
                fallbackText: fallbackSelectedText,
                fallbackRange: fallbackSelectedRange
            )

            // Post-process
            let transcriptToProcess = segmentRecoveryResult.recoveredTranscript ?? rawText
            try cancellationToken.check()
            let usesAICleanup = settings.aiDictationCleanupEnabled && settings.aiProcessingModeEnum != .offline
            let coldWaitNanoseconds: UInt64 = usesAICleanup ? 15_000_000 : 2_000_000
            let coldForProcessing = await DictationAsyncDeadline.valueIfReady(
                coldTask,
                timeoutNanoseconds: coldWaitNanoseconds
            )
            try cancellationToken.check()
            let surface = SurfaceClassifier.classify(hot: resolvedHot)
            let contextPacket = ContextPacketBuilder.build(
                transcript: transcriptToProcess,
                hot: resolvedHot,
                cold: coldForProcessing,
                selectedTextOverride: resolvedSelection.selectedText,
                personalizationProfile: personalizationLearningEngine?.profile(for: surface)
            )
            // Timings only align with the original decode — a recovered
            // transcript came from a different pass, so segmentation skips it.
            let candidateTimings = segmentRecoveryResult.recoveredTranscript == nil
                ? detailedTranscription.tokenTimings
                : []
            let timingsForProcessing = PauseSegmenter.timingsStrictlyAlign(
                transcriptToProcess,
                timings: candidateTimings
            ) ? candidateTimings : []
            // Pause-annotated copy of the raw transcript for cloud cleanup —
            // built here because this is the last point where text and
            // timings still align.
            let pauseAnnotatedTranscript = PauseSegmenter.annotate(
                transcriptToProcess,
                timings: timingsForProcessing
            )
            let postProcessingResult = await postProcessor.processDetailed(
                transcriptToProcess,
                contextPacket: contextPacket,
                tokenTimings: timingsForProcessing,
                language: language,
                modelID: transcriber.id,
                primedLanguages: settings.primedLanguages,
                applyWritingStyleRules: applyWritingStyleRules
            )
            var text = postProcessingResult.text
            try cancellationToken.check()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            latencyLogger?.mark("postProcEnd")

            guard !text.isEmpty else {
                let diagnostics = await logSilenceDiagnostics(
                    audioSamples: canonicalSamples,
                    duration: duration
                )
                try cancellationToken.check()
                throw emptyTextError(for: diagnostics)
            }

            let wordCount = text.split(separator: " ").count
            SentryManager.shared.dictationEnd(duration: duration, wordCount: wordCount)

            let result = TranscriptionResult(
                text: text,
                rawTranscript: transcriptToProcess,
                pauseAnnotatedTranscript: pauseAnnotatedTranscript,
                duration: duration,
                captureDiagnostics: captureDiagnostics,
                recognitionDiagnostics: recognitionDiagnostics,
                segmentRecoveryTrace: segmentRecoveryResult.trace,
                postProcessingTrace: postProcessingResult.trace,
                contextEntityRepairProvenance: postProcessingResult.contextEntityRepairProvenance,
                styleApplicationProvenance: postProcessingResult.styleApplicationProvenance,
                recordingURL: url,
                selectedText: resolvedSelection.selectedText,
                rawSelectedText: resolvedSelection.rawSelectedText,
                selectedRange: resolvedSelection.selectedRange,
                targetApp: resolvedHot.appName.nilIfEmpty,
                targetBundleId: resolvedHot.bundleId.nilIfEmpty,
                windowTitle: resolvedHot.windowTitle.nilIfEmpty,
                browserURL: resolvedHot.browserURL.nilIfEmpty,
                codeFileName: nil,
                slackRecipient: nil,
                focusedFieldContent: resolvedHot.focusedFieldContent.nilIfEmpty,
                visibleTextSnippets: nil,
                contextPacket: contextPacket,
                coldContextTask: coldTask,
                vocabularyBoostAudit: segmentRecoveryResult.recoveredTranscript == nil
                    ? detailedTranscription.boostAudit
                    : nil,
                transcriptionLanguage: language
            )
            pipelineCompletedSuccessfully = true
            return result
        } catch is CancellationError {
            coldTask?.cancel()
            if deletesRecordingOnCancellation {
                _ = DictationRecordingFileDeletion.removeIfPresent(url)
            }
            throw CancellationError()
        } catch {
            coldTask?.cancel()
            if shouldCaptureSilenceDiagnostics(for: error) {
                _ = await logSilenceDiagnostics(
                    audioSamples: canonicalSamples,
                    duration: duration
                )
            }
            // Diagnostics run independently so a cancelled pipeline does not
            // wait for a non-cooperative FFT/VAD pass. Preserve cancellation
            // truth instead of reporting the earlier decode/no-speech error.
            do {
                try cancellationToken.check()
            } catch {
                if deletesRecordingOnCancellation {
                    _ = DictationRecordingFileDeletion.removeIfPresent(url)
                }
                throw CancellationError()
            }
            if let diagnostics = lastSilenceDiagnostics,
               DictationAudioAnalyzer.shouldRejectBeforeTranscription(diagnostics),
               !quietSpeechEligible {
                discardFailedRecording(at: url)
            }
            // Whatever survived on disk is retryable — the user's words are
            // worth one more decode attempt on explicit request.
            if recordingRetention == .recoverable,
               FileManager.default.fileExists(atPath: url.path) {
                lastFailedRecordingStash = FailedRecordingStash(url: url, duration: duration)
            }
            SentryManager.shared.dictationError(error)
            throw error
        }
    }

    /// A failed dictation's surviving audio, kept addressable for one-tap
    /// retry. Cleared when a new capture starts (the file itself is reclaimed
    /// by the recovery-store orphan purge on next launch).
    struct FailedRecordingStash: Equatable {
        let url: URL
        let duration: TimeInterval

        var fileStillExists: Bool {
            FileManager.default.fileExists(atPath: url.path)
        }
    }

    private func discardFailedRecording(at url: URL) {
        try? FileManager.default.removeItem(at: url)
        lastFailureDiscardedRecording = !FileManager.default.fileExists(atPath: url.path)
    }

    static func resolvedSelection(
        liveText: String?,
        liveRange: SelectionRange?,
        fallbackText: String?,
        fallbackRange: SelectionRange?
    ) -> (selectedText: String?, rawSelectedText: String?, selectedRange: SelectionRange?) {
        let normalizedLiveText = normalizedSelectionText(liveText)
        let normalizedFallbackText = normalizedSelectionText(fallbackText)

        guard let normalizedLiveText else {
            guard let normalizedFallbackText else {
                return (nil, nil, nil)
            }
            return (normalizedFallbackText, fallbackText, fallbackRange)
        }

        if let liveRange {
            return (normalizedLiveText, liveText, liveRange)
        }

        if normalizedFallbackText == normalizedLiveText {
            return (normalizedLiveText, liveText, fallbackRange)
        }

        return (normalizedLiveText, liveText, nil)
    }

    private func releaseCaptureModel() {
        captureLanguage = nil
        requestedFallbackModelID = nil
        if let model = captureTranscriber {
            captureTranscriber = nil
            modelRegistry.releaseAfterUse(model)
        }
        if let fallback = fallbackCaptureTranscriber {
            fallbackCaptureTranscriber = nil
            modelRegistry.releaseAfterUse(fallback)
        }
    }

    private static func normalizedSelectionText(_ text: String?) -> String? {
        SelectionTransformSupport.normalizedTransformableSelectedText(text)
    }

    /// Cancels owned work. A returned task represents non-cooperative audio or
    /// model work that is still retiring; the caller must keep capture/model
    /// reuse unavailable until it completes.
    @discardableResult
    func cancel() async -> Task<Void, Never>? {
        let streamingRetirement = streaming.cancel()
        let pipelineID = activePipeline?.id
        let pipelineTask = activePipeline?.task
        let cancellationToken = activeCancellationToken
        pipelineTask?.cancel()
        cancellationToken?.cancel()
        let recorderRetirement = await audioRecorder.cancel()
        let pendingAudioFinalization: Task<Void, Never>? = (recorderRetirement != nil || streamingRetirement != nil) ? Task {
            await recorderRetirement?.value
            await streamingRetirement?.value
            self.audioRecorder.prepareStreamingCapture(enabled: false)
            self.releaseCaptureModel()
        } : nil
        if pendingAudioFinalization == nil { releaseCaptureModel() }
        recordingURL = nil
        recordingStart = nil
        lastCaptureDiagnostics = nil
        lastCaptureWallDurationSeconds = nil

        if DictationCancellationJoinPolicy.requiresDeferredRetirement(
            hasPendingAudioFinalization: pendingAudioFinalization != nil,
            hasActivePipeline: pipelineTask != nil
        ) {
            return Task { @MainActor [weak self] in
                if let pendingAudioFinalization {
                    await pendingAudioFinalization.value
                }
                if let pipelineTask {
                    _ = try? await pipelineTask.value
                }
                guard let self else { return }
                if self.activePipeline?.id == pipelineID {
                    self.activePipeline = nil
                }
                if self.activeCancellationToken === cancellationToken {
                    self.activeCancellationToken = nil
                }
            }
        }
        if activePipeline?.id == pipelineID {
            activePipeline = nil
        }
        if activeCancellationToken === cancellationToken {
            activeCancellationToken = nil
        }
        return nil
    }

    func cleanup(preserveRecoveryArtifact: Bool) {
        streaming.cancel()
        guard !preserveRecoveryArtifact else { return }
        activePipeline?.task.cancel()
        activeCancellationToken?.cancel()
        Task {
            _ = await audioRecorder.cancel()
        }
    }

    private func logSilenceDiagnostics(
        audioSamples: [Float]?,
        duration: TimeInterval
    ) async -> DictationAudioAnalyzer.Diagnostics? {
        guard let audioSamples else {
            log.info("No-speech diagnostics skipped for disk-backed long-form capture")
            return nil
        }
        let diagnosticsTask = Task.detached(priority: .userInitiated) {
            await DictationAudioAnalyzer.diagnose(audioSamples: audioSamples)
        }
        let diagnostics = await withTaskCancellationHandler {
            await DictationAsyncDeadline.valueUnlessCancelled(diagnosticsTask) ?? nil
        } onCancel: {
            diagnosticsTask.cancel()
        }
        guard let diagnostics else {
            log.info("No-speech diagnostics unavailable (failed to load audio)")
            return nil
        }
        recordSilenceDiagnostics(diagnostics, duration: duration, reason: "post_transcription")
        return diagnostics
    }

    private func recordSilenceDiagnostics(
        _ diagnostics: DictationAudioAnalyzer.Diagnostics,
        duration: TimeInterval,
        reason: String
    ) {
        lastSilenceDiagnostics = diagnostics
        lastSilenceDiagnosticsReason = reason
        log.info(
            "No-speech diagnostics reason=\(reason, privacy: .public) duration_s=\(duration, privacy: .public) audio_s=\(diagnostics.audioDurationSeconds, privacy: .public) peak_db=\(diagnostics.peakDb, privacy: .public) true_peak_db=\(diagnostics.truePeakDb, privacy: .public) clip_ratio=\(diagnostics.clipRatio, privacy: .public) mean_db=\(diagnostics.meanDb, privacy: .public) noise_floor_db=\(diagnostics.noiseFloorDb, privacy: .public) threshold_db=\(diagnostics.thresholdDb, privacy: .public) frames=\(diagnostics.frameCount, privacy: .public) segments=\(diagnostics.speechSegmentCount, privacy: .public) voiced_s=\(diagnostics.voicedDurationSeconds, privacy: .public) segmenter=\(diagnostics.segmenterSource.rawValue, privacy: .public)"
        )
    }

    private func shouldCaptureSilenceDiagnostics(for error: Error) -> Bool {
        switch error {
        case DictationError.emptyTranscription,
             DictationError.speechDetectedButNoText,
             DictationError.noModelSelected,
             TranscriberError.notLoaded,
             TranscriberError.notDownloaded:
            return false
        default:
            return true
        }
    }

    private func emptyTextError(
        for diagnostics: DictationAudioAnalyzer.Diagnostics?
    ) -> DictationError {
        guard let diagnostics else { return .emptyTranscription }
        if DictationEmptyResultClassification.isSpeechDetected(
            speechSegmentCount: diagnostics.speechSegmentCount,
            voicedDurationSeconds: diagnostics.voicedDurationSeconds
        ) {
            return .speechDetectedButNoText
        }
        return .emptyTranscription
    }

    /// Delegates empty-decode recovery (quiet-speech gain normalization and/or
    /// voiced-window cropping) to `DictationQuietSpeechRecovery` inside the
    /// decode deadline and latency markers.
    private func recoverEmptyDecode(
        samples: [Float],
        clipDuration: TimeInterval,
        alreadyBoostedOnInitialPass: Bool,
        transcriber: any Transcriber,
        language: String?,
        cancellationToken: DictationCancellationToken,
        latencyLogger: DictationLatencyLogger?
    ) async throws -> DetailedTranscription? {
        let timeoutOverride = decodeTimeoutOverride
        return try await DictationQuietSpeechRecovery.recoverEmptyDecode(
            samples: samples,
            clipDuration: clipDuration,
            alreadyBoostedOnInitialPass: alreadyBoostedOnInitialPass,
            checkCancellation: { try cancellationToken.check() },
            decode: { candidateSamples in
                latencyLogger?.mark("emptyRetryStart")
                defer { latencyLogger?.mark("emptyRetryEnd") }
                return try await DecodeDeadline.run(
                    timeout: timeoutOverride ?? DecodeDeadline.budget(
                        forAudioDuration: Double(candidateSamples.count) / 16_000
                    ),
                    onTimeout: { transcriber.unload() }
                ) {
                    try await transcriber.transcribeDetailed(
                        audioSamples: candidateSamples,
                        language: language
                    )
                }
            }
        )
    }

    private func recoverSegmentedTranscriptIfNeeded(
        audioSamples: [Float],
        initialTranscript: String,
        duration: TimeInterval,
        transcriber: any Transcriber,
        language: String?,
        cancellationToken: DictationCancellationToken,
        prestartedAnalysis: Task<DictationAudioAnalyzer.Analysis, Error>? = nil
    ) async throws -> DictationSegmentRecoveryResult {
        let trimmedTranscript = initialTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let originalWordCount = trimmedTranscript.split(separator: " ").count

        let analysis: DictationAudioAnalyzer.Analysis
        do {
            let analysisTask = prestartedAnalysis ?? Task.detached(priority: .userInitiated) {
                try await DictationAudioAnalyzer.analyze(audioSamples: audioSamples)
            }
            analysis = try await withTaskCancellationHandler {
                try await DictationAsyncDeadline.throwingValueUnlessCancelled {
                    try await analysisTask.value
                }
            } onCancel: {
                analysisTask.cancel()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log.error("Dictation audio analysis failed: \(error.localizedDescription, privacy: .public)")
            return DictationSegmentRecoveryResult(
                recoveredTranscript: nil,
                trace: .skipped(
                    outcome: "analysis_failed",
                    originalTranscript: trimmedTranscript
                )
            )
        }
        try cancellationToken.check()

        log.info(
            "Initial dictation transcript words=\(originalWordCount, privacy: .public) duration_s=\(duration, privacy: .public) speech_segments=\(analysis.speechSegments.count, privacy: .public) voiced_s=\(analysis.voicedDuration, privacy: .public) segmenter=\(analysis.segmentationSource.rawValue, privacy: .public)"
        )

        guard DictationSegmentRecovery.shouldAttemptSegmentRecovery(
            originalTranscript: trimmedTranscript,
            clipDuration: duration,
            speechSegments: analysis.speechSegments
        ) else {
            return DictationSegmentRecoveryResult(
                recoveredTranscript: nil,
                trace: .skipped(
                    outcome: "not_needed",
                    originalTranscript: trimmedTranscript,
                    speechSegmentCount: analysis.speechSegments.count,
                    voicedDurationSeconds: analysis.voicedDuration,
                    segmenterSource: analysis.segmentationSource.rawValue
                )
            )
        }

        log.info("Attempting segmented dictation recovery")

        var recoveredSegments: [String] = []
        recoveredSegments.reserveCapacity(analysis.speechSegments.count)

        for segment in analysis.speechSegments {
            try cancellationToken.check()
            let segmentSamples = DictationAudioAnalyzer.slice(samples: analysis.samples, for: segment)

            do {
                let recoveredText = try await DecodeDeadline.run(
                    timeout: decodeTimeoutOverride ?? DecodeDeadline.budget(
                        forAudioDuration: Double(segmentSamples.count) / 16_000
                    ),
                    onTimeout: { transcriber.unload() }
                ) {
                    try await transcriber.transcribe(audioSamples: segmentSamples, language: language)
                }
                try cancellationToken.check()
                let trimmedSegment = recoveredText.trimmingCharacters(in: .whitespacesAndNewlines)
                let segmentWordCount = trimmedSegment.split(separator: " ").count
                if !trimmedSegment.isEmpty {
                    recoveredSegments.append(trimmedSegment)
                }
                log.debug(
                    "Recovered segment start_s=\(segment.startTime, privacy: .public) end_s=\(segment.endTime, privacy: .public) words=\(segmentWordCount, privacy: .public)"
                )
            } catch DictationError.transcriptionTimedOut {
                throw DictationError.transcriptionTimedOut
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                log.error(
                    "Segment recovery failed start_s=\(segment.startTime, privacy: .public) end_s=\(segment.endTime, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
            }
        }

        let recoveredTranscript = DictationSegmentRecovery.combine(recoveredSegments)
        guard DictationSegmentRecovery.shouldPreferRecoveredTranscript(
            originalTranscript: trimmedTranscript,
            recoveredTranscript: recoveredTranscript
        ) else {
            log.info("Segmented recovery kept original transcript")
            return DictationSegmentRecoveryResult(
                recoveredTranscript: nil,
                trace: .attempted(
                    outcome: "kept_original",
                    used: false,
                    originalTranscript: trimmedTranscript,
                    recoveredTranscript: recoveredTranscript,
                    speechSegmentCount: analysis.speechSegments.count,
                    voicedDurationSeconds: analysis.voicedDuration,
                    segmenterSource: analysis.segmentationSource.rawValue
                )
            )
        }

        let recoveredWordCount = recoveredTranscript.split(separator: " ").count
        log.info(
            "Segmented recovery selected words_before=\(originalWordCount, privacy: .public) words_after=\(recoveredWordCount, privacy: .public)"
        )
        return DictationSegmentRecoveryResult(
            recoveredTranscript: recoveredTranscript,
            trace: .attempted(
                outcome: "used",
                used: true,
                originalTranscript: trimmedTranscript,
                recoveredTranscript: recoveredTranscript,
                speechSegmentCount: analysis.speechSegments.count,
                voicedDurationSeconds: analysis.voicedDuration,
                segmenterSource: analysis.segmentationSource.rawValue
            )
        )
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private extension Array {
    var nilIfEmpty: Self? {
        isEmpty ? nil : self
    }
}

// MARK: - Errors

enum DictationError: LocalizedError {
    case noRecording
    case noModelSelected
    case transcriptionFailed
    case emptyTranscription
    case speechDetectedButNoText
    case transcriptionTimedOut

    var errorDescription: String? {
        switch self {
        case .noRecording: "No active recording to transcribe."
        case .noModelSelected: "No transcription model selected."
        case .transcriptionFailed: "Transcription failed."
        case .emptyTranscription: "No speech detected."
        case .speechDetectedButNoText: "Speech detected, but no text was produced."
        case .transcriptionTimedOut: "Transcription took too long. Your recording is saved — tap Retry."
        }
    }
}
