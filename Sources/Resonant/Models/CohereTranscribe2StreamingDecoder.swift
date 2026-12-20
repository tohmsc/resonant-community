import CTranscribe
import Foundation

/// Pause-committed speculative streaming decoder for Cohere Transcribe 2 Nano.
///
/// Wraps `PauseCommittedStreamingDecoder` while preserving the Cohere chunk-request,
/// language-hint resolution, and test inspection API.
actor CohereTranscribe2StreamingDecoder: DictationStreamingDecoder {

    typealias Policy = PauseCommittedStreamingPolicy
    typealias StreamingRejection = PauseCommittedStreamingRejection

    struct ChunkDecodeRequest: Sendable {
        let samples: [Float]
        let languageHint: String?
        let style: CohereTranscribe2TranscriptStyle
        let timestamps: transcribe_timestamp_kind
        let skipSilentChunks: Bool
        let isPreview: Bool
    }

    typealias DecodeChunk = @Sendable (ChunkDecodeRequest) async throws -> CohereTranscribe2Handle.Result
    typealias MeetingBusyCheck = @Sendable () async -> Bool
    typealias LivePreviewAllowedCheck = @Sendable () -> Bool

    private let core: PauseCommittedStreamingDecoder

    init(
        policy: Policy = Policy(),
        explicitLanguage: String?,
        primedLanguages: [String],
        style: CohereTranscribe2TranscriptStyle,
        emitRollingPreview: Bool,
        decodeChunk: @escaping DecodeChunk,
        isMeetingBusy: @escaping MeetingBusyCheck,
        isLivePreviewSystemAllowed: @escaping LivePreviewAllowedCheck = {
            SystemLoadLevel.resolve(
                thermalState: ProcessInfo.processInfo.thermalState,
                isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled
            ).allowsLiveTranscriptPreview
        },
        uptimeProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.core = PauseCommittedStreamingDecoder(
            policy: policy,
            emitRollingPreview: emitRollingPreview,
            decodeSegment: { request in
                let hint = Self.resolvedChunkLanguageHint(
                    explicitLanguage: explicitLanguage,
                    primedLanguages: primedLanguages,
                    detectedLanguageSoFar: request.detectedLanguageSoFar,
                    durationSeconds: request.durationSeconds
                )
                let result = try await decodeChunk(
                    ChunkDecodeRequest(
                        samples: request.samples,
                        languageHint: hint,
                        style: style,
                        timestamps: TRANSCRIBE_TIMESTAMPS_WORD,
                        skipSilentChunks: true,
                        isPreview: request.phase == .preview
                    )
                )
                let fallbackLanguage = result.detectedLanguage ?? request.detectedLanguageSoFar
                let effectiveLanguage = hint ?? fallbackLanguage
                let rawTimings = CohereTranscribe2Adapter.tokenTimings(
                    from: result.words,
                    language: effectiveLanguage
                )
                let timings: [TranscriptTokenTiming]
                if let preparedInput = request.preparedInput {
                    timings = TranscriberAudioSupport.normalizedTokenTimings(rawTimings, for: preparedInput)
                } else {
                    timings = rawTimings
                }
                return PauseCommittedStreamingDecoder.DecodeResult(
                    text: result.text,
                    detectedLanguage: result.detectedLanguage,
                    tokenTimings: timings
                )
            },
            isMeetingBusy: isMeetingBusy,
            isLivePreviewSystemAllowed: isLivePreviewSystemAllowed,
            uptimeProvider: uptimeProvider
        )
    }

    nonisolated func prepareForFinish() async {
        await core.prepareForFinish()
    }

    nonisolated func setRollingPreviewEnabled(_ enabled: Bool) {
        core.setRollingPreviewEnabled(enabled)
    }

    func append(_ samples: [Float]) async throws -> String {
        try await core.append(samples)
    }

    func finish(remainingSamples: [Float]) async throws -> DetailedTranscription {
        try await core.finish(remainingSamples: remainingSamples)
    }

    func finish() async throws -> DetailedTranscription {
        try await core.finish()
    }

    func cancel() async {
        await core.cancel()
    }

    func metricsSnapshot() async -> (
        committedChunks: Int,
        committedSamples: Int,
        pendingSamples: Int,
        rollingPreviewEmissions: Int
    ) {
        await core.metricsSnapshot()
    }

    private static func resolvedChunkLanguageHint(
        explicitLanguage: String?,
        primedLanguages: [String],
        detectedLanguageSoFar: String?,
        durationSeconds: Double
    ) -> String? {
        if let explicit = CohereTranscribe2Adapter.normalizedBaseLanguageCode(explicitLanguage),
           CohereTranscribe2Adapter.supportedLanguages.contains(explicit) {
            return explicit
        }
        if durationSeconds < CohereTranscribe2Adapter.shortClipAutoDetectThresholdSeconds,
           let prior = detectedLanguageSoFar,
           CohereTranscribe2Adapter.supportedLanguages.contains(prior) {
            return prior
        }
        return CohereTranscribe2Adapter.resolvedLanguageHint(
            explicitLanguage,
            durationSeconds: durationSeconds,
            primedLanguages: primedLanguages
        )
    }
}
