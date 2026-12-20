import Accelerate
import Foundation
import os

/// Recovers empty ASR decodes caused by quiet microphones (low absolute level
/// with clear speech SNR above the room noise floor) without amplifying digital
/// silence, steady background hum, or isolated key-click transients.
enum DictationQuietSpeechRecovery {
    static let sampleRate = DictationAudioAnalyzer.sampleRate
    static let frameSize = 320 // 20 ms @ 16 kHz
    static let hopSize = 160   // 10 ms @ 16 kHz

    /// Minimum clip length eligible for gain-normalized recovery (excludes
    /// brief accidental hotkey taps).
    static let minimumDurationSeconds: TimeInterval = 0.40
    /// Upper bound matches the in-memory canonical buffer cap (30 s @ 16 kHz).
    static let maximumDurationSeconds: TimeInterval =
        Double(TranscriberAudioSupport.maximumInMemorySampleCount) / Double(sampleRate)
    static let minimumSampleCount = Int(minimumDurationSeconds * Double(sampleRate))
    static let maximumSampleCount = TranscriberAudioSupport.maximumInMemorySampleCount

    /// Below this peak RMS, audio is digital silence or a dead mic.
    static let minimumPeakDb: Float = -58
    /// Above this peak RMS (when truePeak is also healthy), speech is already
    /// in normal operating range and does not need gain boost.
    static let maximumQuietPeakDb: Float = -22
    static let normalTruePeakFloor: Float = 0.25

    /// Minimum peak-to-noise-floor headroom required to prove real speech
    /// dynamics rather than steady room/AC hum.
    static let minimumSignalToNoiseDb: Float = 10
    /// Require both total elevated energy (~80 ms) and a contiguous run of
    /// elevated frames (~70 ms) so isolated or separated key clicks and mic
    /// pops in silence never trigger amplification.
    static let minimumActiveFrameCount = 8
    static let minimumConsecutiveActiveFrames = 6
    static let activeFrameNoiseMultiplier: Float = 2.5
    static let activeFrameAbsoluteFloorRMS: Float = 0.0006

    /// Target peak RMS (~ -16 dB) and hard +24 dB gain ceiling.
    static let targetPeakRMS: Float = 0.16
    static let maximumGainLinear: Float = 16.0
    /// Minimum worthwhile boost (~ +3 dB) so we never re-run ASR on nearly
    /// identical amplitudes.
    static let minimumGainLinear: Float = 1.41

    /// Soft limiter parameters: bit-exact linear below `knee`, C1-smooth
    /// hyperbolic tangent saturation strictly below `ceiling` (0.90 < 0.95).
    static let softLimiterKnee: Float = 0.75
    static let softLimiterHeadroom: Float = 0.15

    private static let log = Logger.resonant("DictationQuietSpeechRecovery")

    struct SignalMetrics: Equatable, Sendable {
        let durationSeconds: TimeInterval
        let peakRMS: Float
        let truePeak: Float
        let noiseFloorRMS: Float
        let activeFrameCount: Int
        let longestActiveFrameRun: Int

        var peakDb: Float { DictationAudioAnalyzer.Diagnostics.toDecibels(peakRMS) }
        var truePeakDb: Float { DictationAudioAnalyzer.Diagnostics.toDecibels(truePeak) }
        var noiseFloorDb: Float { DictationAudioAnalyzer.Diagnostics.toDecibels(noiseFloorRMS) }
        var signalToNoiseDb: Float {
            let snr = peakDb - noiseFloorDb
            return snr.isFinite ? snr : 0
        }
    }

    struct PreTranscriptionGateEvaluation: Sendable {
        let diagnostics: DictationAudioAnalyzer.Diagnostics
        let shouldReject: Bool
        let quietSpeechEligible: Bool
    }

    struct NormalizationResult: Equatable, Sendable {
        let samples: [Float]
        let gainLinear: Float
        let gainDb: Float
        let metrics: SignalMetrics
    }

    struct RecoveryPlan: Equatable, Sendable {
        let samples: [Float]
        let gainLinear: Float
        let gainDb: Float
        let wasTrimmed: Bool
        let preservesRawTimings: Bool
    }

    static func hasSupportedSampleCount(_ count: Int) -> Bool {
        count >= minimumSampleCount && count <= maximumSampleCount
    }

    static func analyze(_ audioSamples: [Float]) -> SignalMetrics {
        guard !audioSamples.isEmpty else {
            return SignalMetrics(
                durationSeconds: 0,
                peakRMS: 0,
                truePeak: 0,
                noiseFloorRMS: 0,
                activeFrameCount: 0,
                longestActiveFrameRun: 0
            )
        }

        let durationSeconds = Double(audioSamples.count) / Double(sampleRate)
        var truePeak: Float = 0
        audioSamples.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress { vDSP_maxmgv(base, 1, &truePeak, vDSP_Length(buf.count)) }
        }
        if !truePeak.isFinite {
            truePeak = 0
            for sample in audioSamples where sample.isFinite {
                truePeak = max(truePeak, abs(sample))
            }
        }

        let frames = rmsFrames(audioSamples)
        guard !frames.isEmpty else {
            return SignalMetrics(
                durationSeconds: durationSeconds,
                peakRMS: 0,
                truePeak: truePeak,
                noiseFloorRMS: 0,
                activeFrameCount: 0,
                longestActiveFrameRun: 0
            )
        }

        let peakRMS = frames.max() ?? 0
        let sorted = frames.sorted()
        let floorIndex = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * 0.2)))
        let noiseFloorRMS = sorted[floorIndex]
        let activeThreshold = max(activeFrameAbsoluteFloorRMS, noiseFloorRMS * activeFrameNoiseMultiplier)
        var activeFrameCount = 0
        var currentRun = 0
        var longestActiveFrameRun = 0
        for rms in frames {
            if rms >= activeThreshold {
                activeFrameCount += 1
                currentRun += 1
                if currentRun > longestActiveFrameRun {
                    longestActiveFrameRun = currentRun
                }
            } else {
                currentRun = 0
            }
        }

        return SignalMetrics(
            durationSeconds: durationSeconds,
            peakRMS: peakRMS,
            truePeak: truePeak,
            noiseFloorRMS: noiseFloorRMS,
            activeFrameCount: activeFrameCount,
            longestActiveFrameRun: longestActiveFrameRun
        )
    }

    /// Computes linear gain (> 1) when `metrics` represents quiet, genuine
    /// speech that is likely starving ASR. Returns nil for normal-volume
    /// audio, dead mics, steady room noise, short taps, and separated clicks.
    static func recommendedGainLinear(for metrics: SignalMetrics) -> Float? {
        guard metrics.durationSeconds >= minimumDurationSeconds,
              metrics.durationSeconds <= maximumDurationSeconds,
              metrics.peakRMS > 0,
              metrics.peakDb.isFinite,
              metrics.peakDb >= minimumPeakDb,
              metrics.peakDb <= maximumQuietPeakDb || metrics.truePeak < normalTruePeakFloor,
              metrics.peakDb <= -18,
              metrics.signalToNoiseDb >= minimumSignalToNoiseDb,
              metrics.activeFrameCount >= minimumActiveFrameCount,
              metrics.longestActiveFrameRun >= minimumConsecutiveActiveFrames
        else {
            return nil
        }

        let rawGain = targetPeakRMS / metrics.peakRMS
        let clampedGain = min(maximumGainLinear, rawGain)
        guard clampedGain.isFinite, clampedGain >= minimumGainLinear else {
            return nil
        }
        return clampedGain
    }

    static func isEligible(_ audioSamples: [Float]) -> Bool {
        guard hasSupportedSampleCount(audioSamples.count) else { return false }
        return recommendedGainLinear(for: analyze(audioSamples)) != nil
    }

    static func evaluatePreTranscriptionGate(
        audioSamples: [Float]
    ) async throws -> PreTranscriptionGateEvaluation {
        try await Task.detached(priority: .userInitiated) {
            let diagnostics = try DictationAudioAnalyzer.preTranscriptionGateDiagnostics(
                audioSamples: audioSamples
            )
            let rejectedByGate = DictationAudioAnalyzer.shouldRejectBeforeTranscription(diagnostics)
            let needsQuietCheck = rejectedByGate
                || diagnostics.peakRMS < DictationAudioAnalyzer.preTranscriptionNoSpeechPeakRMS
            let quietEligible = needsQuietCheck && isEligible(audioSamples)
            return PreTranscriptionGateEvaluation(
                diagnostics: diagnostics,
                shouldReject: rejectedByGate && !quietEligible,
                quietSpeechEligible: quietEligible
            )
        }.value
    }

    static func normalizeQuietSpeechIfEligible(_ audioSamples: [Float]) -> NormalizationResult? {
        guard hasSupportedSampleCount(audioSamples.count) else {
            return nil
        }
        let metrics = analyze(audioSamples)
        guard let gain = recommendedGainLinear(for: metrics) else {
            return nil
        }
        let boosted = applySoftLimitedGain(to: audioSamples, gain: gain)
        let gainDb = 20 * log10f(gain)
        return NormalizationResult(
            samples: boosted,
            gainLinear: gain,
            gainDb: gainDb,
            metrics: metrics
        )
    }

    /// Prepares audio for an explicit user-initiated Retry: if the clip is
    /// quiet high-SNR speech, boosts it up front so Retry does not repeat the
    /// exact same failing un-amplified decode.
    static func samplesForExplicitRetry(_ audioSamples: [Float]) -> (samples: [Float], wasBoosted: Bool) {
        if let normalized = normalizeQuietSpeechIfEligible(audioSamples) {
            log.info(
                "Applying +\(String(format: "%.1f", normalized.gainDb), privacy: .public) dB quiet-speech boost on explicit retry (peak=\(String(format: "%.1f", normalized.metrics.peakDb), privacy: .public) dB, snr=\(String(format: "%.1f", normalized.metrics.signalToNoiseDb), privacy: .public) dB)"
            )
            return (normalized.samples, true)
        }
        return (audioSamples, false)
    }

    /// Async off-main wrapper for explicit user-initiated Retry so a 30 s
    /// buffer (480k samples) is never scanned on `@MainActor`.
    static func prepareSamplesForExplicitRetry(
        _ audioSamples: [Float]
    ) async -> (samples: [Float], wasBoosted: Bool) {
        await Task.detached(priority: .userInitiated) {
            samplesForExplicitRetry(audioSamples)
        }.value
    }

    /// Builds a single recovery decode plan after an empty full-clip decode:
    /// - Quiet high-SNR clips (up to 30 s) get gain normalization and, when
    ///   trimming removes >= 200 ms of silent margins, voiced-window cropping.
    /// - Normal-volume short clips (< 5 s) preserve existing voiced-window
    ///   cropping (skipping when trimming saves < 200 ms).
    static func buildRecoveryPlan(
        workingSamples: [Float],
        clipDuration: TimeInterval,
        normalization: NormalizationResult?,
        allowLongQuietCrop: Bool = false,
        segments: [DictationAudioAnalyzer.SpeechSegment]
    ) -> RecoveryPlan? {
        guard !workingSamples.isEmpty else { return nil }

        let canTrimWindow = (normalization != nil || allowLongQuietCrop)
            ? (clipDuration > 0 && clipDuration <= maximumDurationSeconds)
            : DictationVoicedWindowRetry.shouldAttempt(clipDuration: clipDuration)

        if canTrimWindow,
           let window = DictationVoicedWindowRetry.windowBounds(
               segments: segments,
               sampleCount: workingSamples.count
           ) {
            return RecoveryPlan(
                samples: Array(workingSamples[window]),
                gainLinear: normalization?.gainLinear ?? 1,
                gainDb: normalization?.gainDb ?? 0,
                wasTrimmed: true,
                preservesRawTimings: false
            )
        }

        if let normalization {
            return RecoveryPlan(
                samples: normalization.samples,
                gainLinear: normalization.gainLinear,
                gainDb: normalization.gainDb,
                wasTrimmed: false,
                preservesRawTimings: true
            )
        }

        return nil
    }

    /// Async orchestration called by `DictationManager` when pass-1 ASR
    /// returns empty text. Runs signal analysis & segmentation off-main and
    /// decodes once inside the caller's deadline/timeout wrapper.
    @MainActor
    static func recoverEmptyDecode(
        samples: [Float],
        clipDuration: TimeInterval,
        alreadyBoostedOnInitialPass: Bool,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() },
        segment: @escaping ([Float]) async throws -> [DictationAudioAnalyzer.SpeechSegment] = { working in
            let segmentationTask = Task.detached(priority: .userInitiated) {
                try await DictationAudioAnalyzer.segmentSpeechSamples(in: working).speechSegments
            }
            return try await withTaskCancellationHandler {
                try await DictationAsyncDeadline.throwingValueUnlessCancelled {
                    try await segmentationTask.value
                }
            } onCancel: {
                segmentationTask.cancel()
            }
        },
        decode: @escaping ([Float]) async throws -> DetailedTranscription
    ) async throws -> DetailedTranscription? {
        guard !samples.isEmpty,
              samples.count <= maximumSampleCount,
              clipDuration > 0,
              clipDuration <= maximumDurationSeconds else {
            return nil
        }
        try checkCancellation()

        let normalization: NormalizationResult?
        if alreadyBoostedOnInitialPass {
            normalization = nil
        } else {
            normalization = await Task.detached(priority: .userInitiated) {
                normalizeQuietSpeechIfEligible(samples)
            }.value
        }

        try checkCancellation()

        let canAttempt = normalization != nil
            || alreadyBoostedOnInitialPass
            || DictationVoicedWindowRetry.shouldAttempt(clipDuration: clipDuration)
        guard canAttempt else { return nil }

        let workingSamples = normalization?.samples ?? samples
        let segments: [DictationAudioAnalyzer.SpeechSegment]
        do {
            segments = try await segment(workingSamples)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            segments = []
        }

        try checkCancellation()

        guard let plan = buildRecoveryPlan(
            workingSamples: workingSamples,
            clipDuration: clipDuration,
            normalization: normalization,
            allowLongQuietCrop: alreadyBoostedOnInitialPass,
            segments: segments
        ) else {
            return nil
        }

        let retried: DetailedTranscription
        do {
            retried = try await decode(plan.samples)
        } catch DictationError.transcriptionTimedOut {
            throw DictationError.transcriptionTimedOut
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }

        guard !retried.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        log.info(
            "Empty-decode recovery succeeded (gain=+\(String(format: "%.1f", plan.gainDb), privacy: .public) dB, trimmed=\(plan.wasTrimmed, privacy: .public), samples=\(plan.samples.count, privacy: .public)/\(samples.count, privacy: .public))"
        )

        return DetailedTranscription(
            text: retried.text,
            tokenTimings: plan.preservesRawTimings ? retried.tokenTimings : [],
            boostAudit: retried.boostAudit
        )
    }

    static func applySoftLimitedGain(to samples: [Float], gain: Float) -> [Float] {
        var out = [Float]()
        out.reserveCapacity(samples.count)
        let knee = softLimiterKnee
        let headroom = softLimiterHeadroom

        for raw in samples {
            guard raw.isFinite else {
                out.append(0)
                continue
            }
            let scaled = raw * gain
            let magnitude = abs(scaled)
            if magnitude <= knee {
                out.append(scaled)
            } else {
                let limited = knee + headroom * tanhf((magnitude - knee) / headroom)
                out.append(scaled >= 0 ? limited : -limited)
            }
        }
        return out
    }

    private static func rmsFrames(_ samples: [Float]) -> [Float] {
        samples.withUnsafeBufferPointer { buf in
            guard buf.count > frameSize else { return [rms(buf, start: 0, end: buf.count)] }
            var values: [Float] = []
            values.reserveCapacity(((buf.count - frameSize) / hopSize) + 1)
            var start = 0
            while start < buf.count {
                let end = min(buf.count, start + frameSize)
                values.append(rms(buf, start: start, end: end))
                if end == buf.count { break }
                start += hopSize
            }
            return values
        }
    }

    private static func rms(_ buf: UnsafeBufferPointer<Float>, start: Int, end: Int) -> Float {
        let len = end - start
        guard let base = buf.baseAddress, len > 0 else { return 0 }
        var meanSquare: Float = 0
        vDSP_measqv(base + start, 1, &meanSquare, vDSP_Length(len))
        if meanSquare.isFinite { return sqrtf(max(0, meanSquare)) }
        var sum: Float = 0, count = 0
        for idx in start..<end where buf[idx].isFinite {
            let sq = buf[idx] * buf[idx]
            if sq.isFinite { sum += sq; count += 1 }
        }
        return count > 0 ? sqrtf(sum / Float(count)) : 0
    }
}
