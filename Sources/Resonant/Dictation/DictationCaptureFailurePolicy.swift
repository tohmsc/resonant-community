import Foundation

enum DictationCaptureFailureDisposition: Equatable {
    case silentCancel
    case userActionRequired
    case audioUnrecognized
}

enum DictationCaptureFailurePolicy {
    static let shortWallClockThresholdMs = 500
    static let minimumMeaningfulCaptureDurationMs = 120
    /// A sub-second press whose audio never rose above the near-silence
    /// ceiling and produced zero speech segments is a fumbled/accidental
    /// trigger, not a dictation worth an error strip. Longer holds keep the
    /// visible guidance: the user was clearly waiting on a mic that gave
    /// them nothing, and silence there would hide a real hardware problem.
    static let nearSilentWallClockThresholdMs = 900
    static let nearSilentPeakDbCeiling: Float = -50
    /// Noise-relative twin of the absolute ceiling: in a loud room (machinery,
    /// AC) the peak never drops below -50 dB, but a fumbled tap still shows —
    /// zero speech segments with the peak hugging the steady noise bed means
    /// the capture contains nothing but the room.
    static let nearSilentDynamicsCeilingDb: Float = 6

    static func disposition(
        for error: Error,
        wallClockDurationMs: Int?,
        captureDiagnostics: DictationCaptureDiagnostics?,
        silenceDiagnostics: DictationAudioAnalyzer.Diagnostics? = nil
    ) -> DictationCaptureFailureDisposition {
        if requiresUserAction(error) {
            return .userActionRequired
        }

        if shouldTreatAsSilentCancel(
            wallClockDurationMs: wallClockDurationMs,
            captureDiagnostics: captureDiagnostics
        ) {
            return .silentCancel
        }

        if isNearSilentShortPress(
            wallClockDurationMs: wallClockDurationMs,
            silenceDiagnostics: silenceDiagnostics
        ) {
            return .silentCancel
        }

        if isShortTapWithoutSpeech(
            error: error,
            wallClockDurationMs: wallClockDurationMs,
            silenceDiagnostics: silenceDiagnostics
        ) {
            return .silentCancel
        }

        return .audioUnrecognized
    }

    /// How long the trigger was held: recording start to the moment the stop
    /// was accepted. Callers take `stoppedAt` before awaiting transcription;
    /// measured after it, a 340 ms tap plus 200 ms of processing would pass
    /// for a deliberate 540 ms dictation and miss the short-tap rules below.
    static func pressDurationMs(
        recordingStartedAt: Date?,
        stoppedAt: Date,
        recordingStartedUptime: TimeInterval? = nil,
        effectiveEndUptime: TimeInterval? = nil,
        nowUptime: TimeInterval? = nil
    ) -> Int? {
        if let effectiveEndUptime {
            if let recordingStartedUptime {
                let clampedEnd = nowUptime.map { min(effectiveEndUptime, $0) } ?? effectiveEndUptime
                return max(0, Int(((clampedEnd - recordingStartedUptime) * 1000).rounded()))
            }
            if let recordingStartedAt, let nowUptime {
                let delta = min(0, effectiveEndUptime - nowUptime)
                let adjustedStop = stoppedAt.addingTimeInterval(delta)
                return max(0, Int((adjustedStop.timeIntervalSince(recordingStartedAt) * 1000).rounded()))
            }
        }
        guard let recordingStartedAt else { return nil }
        return max(0, Int((stoppedAt.timeIntervalSince(recordingStartedAt) * 1000).rounded()))
    }

    /// Defer the audible stop click only for retroactive lone-tap ends that
    /// went through the double-tap gap, so a lone key brush never plays a
    /// delayed stop cue if silently cancelled. Ordinary short holds play the
    /// stop cue at capture stop as before.
    static func shouldDeferStopCue(
        effectiveEndUptime: TimeInterval?
    ) -> Bool {
        effectiveEndUptime != nil
    }

    /// A press shorter than the short wall-clock bound in which the analyzer
    /// found no speech segment is an accidental tap whatever its level: the
    /// key click or a breath gives a loud peak, but nobody dictated. Half of
    /// the "No speech detected." reports were captures this short. Presses
    /// past the bound keep the level checks above, so a spoken word that the
    /// recognizer missed still gets visible guidance.
    static func isShortTapWithoutSpeech(
        error: Error,
        wallClockDurationMs: Int?,
        silenceDiagnostics: DictationAudioAnalyzer.Diagnostics?
    ) -> Bool {
        guard case DictationError.emptyTranscription = error,
              let wallClockDurationMs,
              wallClockDurationMs < shortWallClockThresholdMs,
              let diagnostics = silenceDiagnostics
        else {
            return false
        }
        return diagnostics.speechSegmentCount == 0
    }

    static func isNearSilentShortPress(
        wallClockDurationMs: Int?,
        silenceDiagnostics: DictationAudioAnalyzer.Diagnostics?
    ) -> Bool {
        guard let wallClockDurationMs,
              wallClockDurationMs < nearSilentWallClockThresholdMs,
              let diagnostics = silenceDiagnostics,
              diagnostics.speechSegmentCount == 0,
              diagnostics.peakDb.isFinite
        else {
            return false
        }
        if diagnostics.peakDb < nearSilentPeakDbCeiling {
            return true
        }
        return diagnostics.noiseFloorDb.isFinite
            && diagnostics.peakDb - diagnostics.noiseFloorDb < nearSilentDynamicsCeilingDb
    }

    static func shouldTreatAsSilentCancel(
        wallClockDurationMs: Int?,
        captureDiagnostics: DictationCaptureDiagnostics?
    ) -> Bool {
        guard let wallClockDurationMs else {
            return captureDiagnostics?.durationMilliseconds ?? 0 < minimumMeaningfulCaptureDurationMs
        }

        guard wallClockDurationMs < shortWallClockThresholdMs else {
            return false
        }

        if let captureDiagnostics {
            return captureDiagnostics.durationMilliseconds < minimumMeaningfulCaptureDurationMs
        }

        return true
    }

    static func shouldPresentCaptureFailure(
        _ disposition: DictationCaptureFailureDisposition
    ) -> Bool {
        disposition != .silentCancel
    }

    private static func requiresUserAction(_ error: Error) -> Bool {
        if case DictationError.noModelSelected = error { return true }
        if case TranscriberError.notLoaded = error { return true }
        if case TranscriberError.notDownloaded = error { return true }
        return false
    }
}

enum DictationDeliveryFailurePresentation: Equatable {
    case copiedFallbackNotice
    case copiedFallbackIssue
    case blockingIssue
}

enum DictationDeliveryFailurePolicy {
    static func presentation(
        copiedFallback: Bool,
        recoverableIssueNoticesEnabled: Bool,
        failureNeedsUserAction: Bool = false
    ) -> DictationDeliveryFailurePresentation {
        guard copiedFallback else {
            return .blockingIssue
        }

        return recoverableIssueNoticesEnabled || failureNeedsUserAction
            ? .copiedFallbackIssue : .copiedFallbackNotice
    }
}
