import XCTest
@testable import Resonant

final class DictationCaptureFailurePolicyTests: XCTestCase {

    func testUserActionErrorsOverrideShortCaptureHeuristics() {
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: TranscriberError.notLoaded,
            wallClockDurationMs: 120,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 800)
        )

        XCTAssertEqual(disposition, .userActionRequired)
    }

    func testShortNearEmptyCaptureIsSilentCancel() {
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 280,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 1_600)
        )

        XCTAssertEqual(disposition, .silentCancel)
    }

    func testShortButMeaningfulCaptureIsNotSilentCancel() {
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 280,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 4_800)
        )

        XCTAssertEqual(disposition, .audioUnrecognized)
    }

    func testBorderlineSingleWordCaptureIsNotSilentCancel() {
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 220,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 2_080)
        )

        XCTAssertEqual(disposition, .audioUnrecognized)
    }

    func testLongWallClockCaptureIsNotSilentCancelEvenWhenSparse() {
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 900,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 1_200)
        )

        XCTAssertEqual(disposition, .audioUnrecognized)
    }

    func testSilentCancelPresentationStaysHidden() {
        XCTAssertFalse(DictationCaptureFailurePolicy.shouldPresentCaptureFailure(.silentCancel))
    }

    func testAudioUnrecognizedPresentationIsAlwaysVisible() {
        XCTAssertTrue(DictationCaptureFailurePolicy.shouldPresentCaptureFailure(.audioUnrecognized))
    }

    func testUserActionErrorsAreAlwaysVisible() {
        XCTAssertTrue(DictationCaptureFailurePolicy.shouldPresentCaptureFailure(.userActionRequired))
    }

    func testDeliveryFallbackUsesCompactNoticeWhenDetailedNoticesAreDisabled() {
        XCTAssertEqual(
            DictationDeliveryFailurePolicy.presentation(
                copiedFallback: true,
                recoverableIssueNoticesEnabled: false
            ),
            .copiedFallbackNotice
        )
    }

    func testDeliveryFallbackUsesIssuePopupWhenDetailedNoticesAreEnabled() {
        XCTAssertEqual(
            DictationDeliveryFailurePolicy.presentation(
                copiedFallback: true,
                recoverableIssueNoticesEnabled: true
            ),
            .copiedFallbackIssue
        )
    }

    func testFailureNeedingUserActionShowsIssueEvenWhenDetailedNoticesAreDisabled() {
        XCTAssertEqual(
            DictationDeliveryFailurePolicy.presentation(
                copiedFallback: true,
                recoverableIssueNoticesEnabled: false,
                failureNeedsUserAction: true
            ),
            .copiedFallbackIssue
        )
        XCTAssertTrue(PasteManager.DeliveryFailure.secureInputActive.needsUserAction)
        XCTAssertFalse(PasteManager.DeliveryFailure.deliveryUnverified.needsUserAction)
    }

    func testBlockingDeliveryFailureAlwaysUsesIssuePopup() {
        XCTAssertEqual(
            DictationDeliveryFailurePolicy.presentation(
                copiedFallback: false,
                recoverableIssueNoticesEnabled: false
            ),
            .blockingIssue
        )
        XCTAssertEqual(
            DictationDeliveryFailurePolicy.presentation(
                copiedFallback: false,
                recoverableIssueNoticesEnabled: true
            ),
            .blockingIssue
        )
    }
}

// MARK: - Near-silent short-press widening

extension DictationCaptureFailurePolicyTests {

    private func silenceDiagnostics(
        peakRMS: Float,
        speechSegmentCount: Int
    ) -> DictationAudioAnalyzer.Diagnostics {
        DictationAudioAnalyzer.Diagnostics(
            audioDurationSeconds: 0.7,
            peakRMS: peakRMS,
            truePeak: peakRMS * 2,
            clipRatio: 0,
            meanRMS: peakRMS / 2,
            noiseFloorRMS: 0.0002,
            thresholdRMS: 0.0009,
            frameCount: 70,
            speechSegmentCount: speechSegmentCount,
            voicedDurationSeconds: speechSegmentCount > 0 ? 0.3 : 0,
            segmenterSource: .energyFallback
        )
    }

    func testNearSilentShortPressIsSilentCancel() {
        // 700ms press, peak ~-60 dB, no speech segments: a fumbled trigger,
        // not a dictation worth an error strip.
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 700,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 11_200),
            silenceDiagnostics: silenceDiagnostics(peakRMS: 0.001, speechSegmentCount: 0)
        )

        XCTAssertEqual(disposition, .silentCancel)
    }

    func testNearSilentLongHoldStillShowsGuidance() {
        // Holding past the bound means the user was waiting on a mic that gave
        // them nothing — silence here would hide a real hardware problem.
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 1_500,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 24_000),
            silenceDiagnostics: silenceDiagnostics(peakRMS: 0.001, speechSegmentCount: 0)
        )

        XCTAssertEqual(disposition, .audioUnrecognized)
    }

    func testShortPressWithSpeechLevelAudioStillShowsGuidance() {
        // Speech-level peak (~-26 dB): the user said something — never
        // swallow that silently.
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 700,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 11_200),
            silenceDiagnostics: silenceDiagnostics(peakRMS: 0.05, speechSegmentCount: 0)
        )

        XCTAssertEqual(disposition, .audioUnrecognized)
    }

    func testShortQuietPressWithSpeechSegmentsStillShowsGuidance() {
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 700,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 11_200),
            silenceDiagnostics: silenceDiagnostics(peakRMS: 0.001, speechSegmentCount: 1)
        )

        XCTAssertEqual(disposition, .audioUnrecognized)
    }

    func testMissingSilenceDiagnosticsKeepsLegacyBehavior() {
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 700,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 11_200),
            silenceDiagnostics: nil
        )

        XCTAssertEqual(disposition, .audioUnrecognized)
    }

    func testUserActionErrorsAreNeverSilentCancelledByNearSilence() {
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: TranscriberError.notDownloaded,
            wallClockDurationMs: 700,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 11_200),
            silenceDiagnostics: silenceDiagnostics(peakRMS: 0.001, speechSegmentCount: 0)
        )

        XCTAssertEqual(disposition, .userActionRequired)
    }
}

// MARK: - Noise-relative tap detection (loud environments)

extension DictationCaptureFailurePolicyTests {

    private func noisyRoomDiagnostics(
        peakRMS: Float,
        noiseFloorRMS: Float,
        speechSegmentCount: Int = 0
    ) -> DictationAudioAnalyzer.Diagnostics {
        DictationAudioAnalyzer.Diagnostics(
            audioDurationSeconds: 0.7,
            peakRMS: peakRMS,
            truePeak: peakRMS * 2,
            clipRatio: 0,
            meanRMS: peakRMS / 2,
            noiseFloorRMS: noiseFloorRMS,
            thresholdRMS: noiseFloorRMS * 3,
            frameCount: 70,
            speechSegmentCount: speechSegmentCount,
            voicedDurationSeconds: speechSegmentCount > 0 ? 0.3 : 0,
            segmenterSource: .energyFallback
        )
    }

    func testNoisyRoomTapWithNoDynamicsIsSilentCancel() {
        // Machinery bed: peak -35 dB hugging a -38 dB floor (3 dB dynamics),
        // zero segments — the capture contains nothing but the room.
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 700,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 11_200),
            silenceDiagnostics: noisyRoomDiagnostics(peakRMS: 0.0178, noiseFloorRMS: 0.0126)
        )

        XCTAssertEqual(disposition, .silentCancel)
    }

    func testNoisyRoomTapWithSpeechDynamicsStillShowsGuidance() {
        // Peak -20 dB over a -40 dB floor: something rose well above the bed.
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 700,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 11_200),
            silenceDiagnostics: noisyRoomDiagnostics(peakRMS: 0.1, noiseFloorRMS: 0.01)
        )

        XCTAssertEqual(disposition, .audioUnrecognized)
    }

    func testNoisyRoomLongHoldStillShowsGuidance() {
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 1_500,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 24_000),
            silenceDiagnostics: noisyRoomDiagnostics(peakRMS: 0.0178, noiseFloorRMS: 0.0126)
        )

        XCTAssertEqual(disposition, .audioUnrecognized)
    }
}

// MARK: - Retroactive lone-tap effective end timing

extension DictationCaptureFailurePolicyTests {

    func testLoneQuickTapEffectiveEndUptimeClassifiesAsSilentCancelAndDefersStopCue() throws {
        let startedAt = Date(timeIntervalSinceReferenceDate: 1_000)
        let now = startedAt.addingTimeInterval(0.53)
        let timing = AppState.resolveDictationEndTiming(
            recordingStartedAt: startedAt,
            recordingStartedUptime: 100.00,
            triggerUptime: 100.18,
            effectiveEndUptime: 100.18,
            pendingStopUptime: nil,
            pendingEffectiveEndUptime: nil,
            now: now,
            nowUptime: 100.53
        )

        XCTAssertEqual(timing.pressDurationMs, 180)
        XCTAssertEqual(timing.stopUptime, 100.18, accuracy: 1e-6)
        XCTAssertTrue(timing.deferStopCue)
        XCTAssertEqual(try XCTUnwrap(timing.effectiveDuration), 0.18, accuracy: 1e-6)

        let loudKeyClickDiagnostics = DictationAudioAnalyzer.Diagnostics(
            audioDurationSeconds: 0.18,
            peakRMS: 0.1,
            truePeak: 0.2,
            clipRatio: 0,
            meanRMS: 0.05,
            noiseFloorRMS: 0.0002,
            thresholdRMS: 0.0009,
            frameCount: 18,
            speechSegmentCount: 0,
            voicedDurationSeconds: 0,
            segmenterSource: .energyFallback
        )

        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: timing.pressDurationMs,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 2_880),
            silenceDiagnostics: loudKeyClickDiagnostics
        )
        XCTAssertEqual(disposition, .silentCancel)

        let untrimmedTiming = AppState.resolveDictationEndTiming(
            recordingStartedAt: startedAt,
            recordingStartedUptime: 100.00,
            triggerUptime: 100.53,
            effectiveEndUptime: nil,
            pendingStopUptime: nil,
            pendingEffectiveEndUptime: nil,
            now: now,
            nowUptime: 100.53
        )
        XCTAssertEqual(untrimmedTiming.pressDurationMs, 530)
        XCTAssertFalse(untrimmedTiming.deferStopCue)
        XCTAssertNil(untrimmedTiming.effectiveDuration)

        let untrimmedDisposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: untrimmedTiming.pressDurationMs,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 8_480),
            silenceDiagnostics: loudKeyClickDiagnostics
        )
        XCTAssertEqual(untrimmedDisposition, .audioUnrecognized)

        // Exact 500 ms press rounds accurately across all branches instead of truncating to 499 ms.
        let exact500At = startedAt.addingTimeInterval(0.50)
        let exact500ViaUptime = AppState.resolveDictationEndTiming(
            recordingStartedAt: startedAt,
            recordingStartedUptime: 100.00,
            triggerUptime: 100.50,
            effectiveEndUptime: 100.50,
            pendingStopUptime: nil,
            pendingEffectiveEndUptime: nil,
            now: exact500At,
            nowUptime: 100.60
        )
        XCTAssertEqual(exact500ViaUptime.pressDurationMs, 500)

        let exact500ViaDateFallback = DictationCaptureFailurePolicy.pressDurationMs(
            recordingStartedAt: startedAt,
            stoppedAt: startedAt.addingTimeInterval(0.60),
            recordingStartedUptime: nil,
            effectiveEndUptime: 100.50,
            nowUptime: 100.60
        )
        XCTAssertEqual(exact500ViaDateFallback, 500)

        let exact500PlainHold = AppState.resolveDictationEndTiming(
            recordingStartedAt: startedAt,
            recordingStartedUptime: 100.00,
            triggerUptime: 100.50,
            effectiveEndUptime: nil,
            pendingStopUptime: nil,
            pendingEffectiveEndUptime: nil,
            now: exact500At,
            nowUptime: 100.50
        )
        XCTAssertEqual(exact500PlainHold.pressDurationMs, 500)
        XCTAssertFalse(exact500PlainHold.deferStopCue)

        // Ordinary short hold (< 500 ms) without effectiveEndUptime plays stop cue immediately.
        let ordinaryShortHold = AppState.resolveDictationEndTiming(
            recordingStartedAt: startedAt,
            recordingStartedUptime: 100.00,
            triggerUptime: 100.18,
            effectiveEndUptime: nil,
            pendingStopUptime: nil,
            pendingEffectiveEndUptime: nil,
            now: startedAt.addingTimeInterval(0.18),
            nowUptime: 100.18
        )
        XCTAssertEqual(ordinaryShortHold.pressDurationMs, 180)
        XCTAssertFalse(ordinaryShortHold.deferStopCue)
    }

    func testLockedDoubleTapAndDeliberateHoldDoNotDeferStopCueOrInflateStopUptime() {
        let startedAt = Date(timeIntervalSinceReferenceDate: 1_000)
        let now = startedAt.addingTimeInterval(5.0)
        let timing = AppState.resolveDictationEndTiming(
            recordingStartedAt: startedAt,
            recordingStartedUptime: 100.00,
            triggerUptime: 105.00,
            effectiveEndUptime: nil,
            pendingStopUptime: nil,
            pendingEffectiveEndUptime: nil,
            now: now,
            nowUptime: 105.00
        )

        XCTAssertEqual(timing.stopUptime, 105.00, accuracy: 1e-6)
        XCTAssertEqual(timing.pressDurationMs, 5_000)
        XCTAssertFalse(timing.deferStopCue)
        XCTAssertNil(timing.effectiveDuration)
    }

    @MainActor
    func testEffectiveCapturedDurationMsClampsUntrimmedFallbackToPressDuration() {
        let capturedDurationMs = AppState.effectiveCapturedDurationMs(
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 8_480),
            preRollRecoveredMilliseconds: 50,
            pressDurationMs: 180,
            effectiveEndUptime: 100.18
        )
        XCTAssertEqual(capturedDurationMs, 180)
        XCTAssertTrue(
            AppState.isLikelyAccidentalTap(
                error: DictationError.emptyTranscription,
                capturedDurationMs: capturedDurationMs,
                peakDb: -50
            )
        )
    }

    @MainActor
    func testLoneTapAccidentalTapSuppressionOnFallbackCoversEmptyAndSpeechDetectedButNotFinishFailed() {
        XCTAssertTrue(
            AppState.isLikelyAccidentalTap(
                error: DictationError.speechDetectedButNoText,
                capturedDurationMs: 530,
                peakDb: -10,
                pressDurationMs: 350,
                effectiveEndUptime: 100.35
            )
        )
        XCTAssertTrue(
            AppState.isLikelyAccidentalTap(
                error: DictationError.emptyTranscription,
                capturedDurationMs: 530,
                peakDb: -15,
                pressDurationMs: 180,
                effectiveEndUptime: 100.18
            )
        )
        XCTAssertFalse(
            AppState.isLikelyAccidentalTap(
                error: AudioRecorderError.finishFailed("device disconnected"),
                capturedDurationMs: 180,
                peakDb: -60,
                pressDurationMs: 180,
                effectiveEndUptime: 100.18
            )
        )
        XCTAssertFalse(
            AppState.isLikelyAccidentalTap(
                error: DictationError.speechDetectedButNoText,
                capturedDurationMs: 180,
                peakDb: -55,
                pressDurationMs: 180,
                effectiveEndUptime: nil
            )
        )
        XCTAssertFalse(
            AppState.isLikelyAccidentalTap(
                error: DictationError.speechDetectedButNoText,
                capturedDurationMs: 360,
                peakDb: -10,
                pressDurationMs: 360,
                effectiveEndUptime: 100.36
            )
        )
    }

    @MainActor
    func testDoubleTapEnabledBriefSpeechDetectedButNoTextSuppressesNoiseButKeepsRealSpeechGuidance() {
        // Brief press (< 500ms) with brief voiced audio (< 0.30s) when doubleTapLockEnabled is true -> suppressed.
        XCTAssertTrue(
            AppState.isLikelyAccidentalTap(
                error: DictationError.speechDetectedButNoText,
                capturedDurationMs: 420,
                peakDb: -18,
                pressDurationMs: 420,
                effectiveEndUptime: nil,
                doubleTapLockEnabled: true,
                voicedDurationSeconds: 0.22
            )
        )
        // Missing voicedDurationSeconds defaults to 0 (< 0.30s) -> suppressed for brief press when enabled.
        XCTAssertTrue(
            AppState.isLikelyAccidentalTap(
                error: DictationError.speechDetectedButNoText,
                capturedDurationMs: 380,
                peakDb: -18,
                pressDurationMs: 380,
                effectiveEndUptime: nil,
                doubleTapLockEnabled: true,
                voicedDurationSeconds: nil
            )
        )
        // Real spoken phrase (voicedDurationSeconds >= 0.30s) -> still shows guidance.
        XCTAssertFalse(
            AppState.isLikelyAccidentalTap(
                error: DictationError.speechDetectedButNoText,
                capturedDurationMs: 450,
                peakDb: -18,
                pressDurationMs: 450,
                effectiveEndUptime: nil,
                doubleTapLockEnabled: true,
                voicedDurationSeconds: 0.30
            )
        )
        // Deliberate press (>= 500ms) -> still shows guidance even with brief voiced audio.
        XCTAssertFalse(
            AppState.isLikelyAccidentalTap(
                error: DictationError.speechDetectedButNoText,
                capturedDurationMs: 500,
                peakDb: -18,
                pressDurationMs: 500,
                effectiveEndUptime: nil,
                doubleTapLockEnabled: true,
                voicedDurationSeconds: 0.20
            )
        )
        // Double-tap lock disabled -> keeps legacy guidance behavior.
        XCTAssertFalse(
            AppState.isLikelyAccidentalTap(
                error: DictationError.speechDetectedButNoText,
                capturedDurationMs: 420,
                peakDb: -18,
                pressDurationMs: 420,
                effectiveEndUptime: nil,
                doubleTapLockEnabled: false,
                voicedDurationSeconds: 0.22
            )
        )
    }

    @MainActor
    func testRetroactiveLoneTapSilentOrSuppressedFailuresSkipUnproductiveRestartThrottle() {
        XCTAssertFalse(
            AppState.shouldNoteUnproductiveCaptureEnded(
                effectiveEndUptime: 100.18,
                disposition: .silentCancel,
                suppressPresentation: false
            )
        )
        XCTAssertFalse(
            AppState.shouldNoteUnproductiveCaptureEnded(
                effectiveEndUptime: 100.18,
                disposition: .audioUnrecognized,
                suppressPresentation: true
            )
        )
        XCTAssertTrue(
            AppState.shouldNoteUnproductiveCaptureEnded(
                effectiveEndUptime: 100.18,
                disposition: .audioUnrecognized,
                suppressPresentation: false
            )
        )
        XCTAssertTrue(
            AppState.shouldNoteUnproductiveCaptureEnded(
                effectiveEndUptime: 100.18,
                disposition: .userActionRequired,
                suppressPresentation: false
            )
        )
        XCTAssertTrue(
            AppState.shouldNoteUnproductiveCaptureEnded(
                effectiveEndUptime: nil,
                disposition: .silentCancel,
                suppressPresentation: false
            )
        )
        XCTAssertTrue(
            AppState.shouldNoteUnproductiveCaptureEnded(
                effectiveEndUptime: nil,
                disposition: .audioUnrecognized,
                suppressPresentation: true
            )
        )
    }
}
