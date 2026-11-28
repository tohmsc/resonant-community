import XCTest
@testable import Resonant

final class DictationMicrophoneGuidancePolicyTests: XCTestCase {

    private func diagnostics(
        peakRMS: Float,
        speechSegmentCount: Int = 0,
        audioDurationSeconds: TimeInterval = 3
    ) -> DictationAudioAnalyzer.Diagnostics {
        DictationAudioAnalyzer.Diagnostics(
            audioDurationSeconds: audioDurationSeconds,
            peakRMS: peakRMS,
            truePeak: peakRMS * 2,
            clipRatio: 0,
            meanRMS: peakRMS / 2,
            noiseFloorRMS: 0.0002,
            thresholdRMS: 0.0009,
            frameCount: Int(audioDurationSeconds * 100),
            speechSegmentCount: speechSegmentCount,
            voicedDurationSeconds: speechSegmentCount > 0 ? 0.3 : 0,
            segmenterSource: .energyFallback
        )
    }

    // MARK: - Denied permission: repeat guidance

    func testFirstDenialShowsThePlainStripWithTheErrorSound() {
        var policy = DictationMicrophonePermissionGuidancePolicy()
        let presentation = policy.recordDenial()
        XCTAssertEqual(presentation, .strip)
        XCTAssertTrue(DictationMicrophonePermissionGuidancePolicy.playsErrorSound(presentation))
    }

    func testSecondConsecutiveDenialShowsTheGuidanceStrip() {
        var policy = DictationMicrophonePermissionGuidancePolicy()
        XCTAssertEqual(policy.recordDenial(), .strip)
        XCTAssertEqual(policy.recordDenial(), .guidance)
    }

    func testEveryLaterPressShowsSoundlessGuidance() {
        // No press is left without visible feedback, and none after the first
        // plays the error sound, however fast or slow the presses come.
        var policy = DictationMicrophonePermissionGuidancePolicy()
        _ = policy.recordDenial()
        for _ in 0..<1_275 {
            let presentation = policy.recordDenial()
            XCTAssertEqual(presentation, .guidance)
            XCTAssertFalse(DictationMicrophonePermissionGuidancePolicy.playsErrorSound(presentation))
        }
    }

    func testSuccessfulRecordingResetsTheGuidance() {
        var policy = DictationMicrophonePermissionGuidancePolicy()
        _ = policy.recordDenial()
        _ = policy.recordDenial()
        _ = policy.recordDenial()

        policy.reset()

        XCTAssertEqual(policy, DictationMicrophonePermissionGuidancePolicy())
        XCTAssertEqual(policy.recordDenial(), .strip)
        XCTAssertEqual(policy.recordDenial(), .guidance)
    }

    func testPresentationAnalyticsValuesAreStable() {
        XCTAssertEqual(DictationMicrophonePermissionGuidancePolicy.Presentation.strip.rawValue, "strip")
        XCTAssertEqual(DictationMicrophonePermissionGuidancePolicy.Presentation.guidance.rawValue, "guidance")
    }

    // MARK: - Accidental short tap

    func testShortTapWithLoudClickAndNoSpeechIsSilentCancel() {
        // 340 ms press whose only content is the key click (~-26 dB peak):
        // the level checks alone would have shown "No speech detected".
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 340,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 5_440),
            silenceDiagnostics: diagnostics(peakRMS: 0.05, audioDurationSeconds: 0.34)
        )

        XCTAssertEqual(disposition, .silentCancel)
        XCTAssertFalse(DictationCaptureFailurePolicy.shouldPresentCaptureFailure(disposition))
    }

    func testShortTapIsJudgedByThePressNotByTranscriptionLatency() {
        // 340 ms tap with a loud click, then 200 ms of transcription before
        // the failure is handled. Measured at failure time the press would be
        // 540 ms and show "No speech detected".
        let started = Date(timeIntervalSince1970: 1_000)
        let stopped = started.addingTimeInterval(0.340)
        let failureHandled = stopped.addingTimeInterval(0.200)

        let pressMs = DictationCaptureFailurePolicy.pressDurationMs(recordingStartedAt: started, stoppedAt: stopped)
        XCTAssertEqual(pressMs, 340)
        XCTAssertEqual(
            DictationCaptureFailurePolicy.disposition(
                for: DictationError.emptyTranscription,
                wallClockDurationMs: pressMs,
                captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 5_440),
                silenceDiagnostics: diagnostics(peakRMS: 0.05, audioDurationSeconds: 0.34)
            ),
            .silentCancel
        )
        // The latency-inflated figure is the one that used to be passed.
        XCTAssertEqual(
            DictationCaptureFailurePolicy.disposition(
                for: DictationError.emptyTranscription,
                wallClockDurationMs: DictationCaptureFailurePolicy.pressDurationMs(
                    recordingStartedAt: started, stoppedAt: failureHandled
                ),
                captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 5_440),
                silenceDiagnostics: diagnostics(peakRMS: 0.05, audioDurationSeconds: 0.34)
            ),
            .audioUnrecognized
        )
        XCTAssertNil(DictationCaptureFailurePolicy.pressDurationMs(recordingStartedAt: nil, stoppedAt: stopped))
    }

    func testShortTapBoundIsTheExistingShortWallClockThreshold() {
        let threshold = DictationCaptureFailurePolicy.shortWallClockThresholdMs
        XCTAssertTrue(
            DictationCaptureFailurePolicy.isShortTapWithoutSpeech(
                error: DictationError.emptyTranscription,
                wallClockDurationMs: threshold - 1,
                silenceDiagnostics: diagnostics(peakRMS: 0.05)
            )
        )
        XCTAssertFalse(
            DictationCaptureFailurePolicy.isShortTapWithoutSpeech(
                error: DictationError.emptyTranscription,
                wallClockDurationMs: threshold,
                silenceDiagnostics: diagnostics(peakRMS: 0.05)
            )
        )
    }

    func testShortTapWithSpeechSegmentsStillShowsGuidance() {
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 340,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 5_440),
            silenceDiagnostics: diagnostics(peakRMS: 0.05, speechSegmentCount: 1, audioDurationSeconds: 0.34)
        )

        XCTAssertEqual(disposition, .audioUnrecognized)
    }

    func testShortTapRuleNeedsDiagnosticsAndAnEmptyTranscription() {
        XCTAssertFalse(
            DictationCaptureFailurePolicy.isShortTapWithoutSpeech(
                error: DictationError.emptyTranscription,
                wallClockDurationMs: 340,
                silenceDiagnostics: nil
            )
        )
        XCTAssertFalse(
            DictationCaptureFailurePolicy.isShortTapWithoutSpeech(
                error: DictationError.emptyTranscription,
                wallClockDurationMs: nil,
                silenceDiagnostics: diagnostics(peakRMS: 0.05)
            )
        )
        XCTAssertFalse(
            DictationCaptureFailurePolicy.isShortTapWithoutSpeech(
                error: AudioRecorderError.finishFailed("recording start was not acknowledged"),
                wallClockDurationMs: 340,
                silenceDiagnostics: diagnostics(peakRMS: 0.05)
            )
        )
    }

    // MARK: - Silent microphone

    func testLongRecordingAtTheNoiseFloorIsASilentMicrophone() {
        // 3 s hold, peak ~-80 dB, no speech: the input device gave nothing.
        XCTAssertTrue(
            DictationSilentMicrophonePolicy.isSilentMicrophone(
                error: DictationError.emptyTranscription,
                wallClockDurationMs: 3_000,
                silenceDiagnostics: diagnostics(peakRMS: 0.0001)
            )
        )
    }

    func testSilentMicrophoneStillSurfacesAsAVisibleFailure() {
        let disposition = DictationCaptureFailurePolicy.disposition(
            for: DictationError.emptyTranscription,
            wallClockDurationMs: 3_000,
            captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 48_000),
            silenceDiagnostics: diagnostics(peakRMS: 0.0001)
        )

        XCTAssertEqual(disposition, .audioUnrecognized)
    }

    func testShortSilentPressIsATapNotASilentMicrophone() {
        let shortPress = DictationCaptureFailurePolicy.nearSilentWallClockThresholdMs - 1
        XCTAssertFalse(
            DictationSilentMicrophonePolicy.isSilentMicrophone(
                error: DictationError.emptyTranscription,
                wallClockDurationMs: shortPress,
                silenceDiagnostics: diagnostics(peakRMS: 0.0001)
            )
        )
        XCTAssertEqual(
            DictationCaptureFailurePolicy.disposition(
                for: DictationError.emptyTranscription,
                wallClockDurationMs: shortPress,
                captureDiagnostics: DictationCaptureDiagnostics(sampleCount: 14_000),
                silenceDiagnostics: diagnostics(peakRMS: 0.0001)
            ),
            .silentCancel
        )
    }

    func testEveryNearSilentCaptureIsEitherATapOrASilentMicrophone() {
        // The two policies share one wall-clock bound, so no near-silent
        // capture falls between "quiet dismiss" and "silent microphone".
        for wallClockMs in stride(from: 100, through: 3_000, by: 100) {
            let silence = diagnostics(peakRMS: 0.0001)
            let isTap = DictationCaptureFailurePolicy.disposition(
                for: DictationError.emptyTranscription,
                wallClockDurationMs: wallClockMs,
                captureDiagnostics: DictationCaptureDiagnostics(sampleCount: wallClockMs * 16),
                silenceDiagnostics: silence
            ) == .silentCancel
            let isSilentMicrophone = DictationSilentMicrophonePolicy.isSilentMicrophone(
                error: DictationError.emptyTranscription,
                wallClockDurationMs: wallClockMs,
                silenceDiagnostics: silence
            )
            XCTAssertNotEqual(isTap, isSilentMicrophone, "wall clock \(wallClockMs) ms")
        }
    }

    func testAudibleRecordingIsNotASilentMicrophone() {
        // Peak ~-26 dB: the mic works; this is a recognition problem.
        XCTAssertFalse(
            DictationSilentMicrophonePolicy.isSilentMicrophone(
                error: DictationError.emptyTranscription,
                wallClockDurationMs: 3_000,
                silenceDiagnostics: diagnostics(peakRMS: 0.05)
            )
        )
    }

    func testSilentMicrophoneNeedsAnIntactEmptyCaptureWithDiagnostics() {
        XCTAssertFalse(
            DictationSilentMicrophonePolicy.isSilentMicrophone(
                error: DictationError.emptyTranscription,
                wallClockDurationMs: 3_000,
                silenceDiagnostics: nil
            )
        )
        XCTAssertFalse(
            DictationSilentMicrophonePolicy.isSilentMicrophone(
                error: DictationError.emptyTranscription,
                wallClockDurationMs: 3_000,
                silenceDiagnostics: diagnostics(peakRMS: 0.0001),
                captureIsIntact: false
            ),
            "A dropped-out capture has its own hardware guidance"
        )
        XCTAssertFalse(
            DictationSilentMicrophonePolicy.isSilentMicrophone(
                error: DictationError.speechDetectedButNoText,
                wallClockDurationMs: 3_000,
                silenceDiagnostics: diagnostics(peakRMS: 0.0001)
            )
        )
        XCTAssertFalse(
            DictationSilentMicrophonePolicy.isSilentMicrophone(
                error: DictationError.emptyTranscription,
                wallClockDurationMs: 3_000,
                silenceDiagnostics: diagnostics(peakRMS: 0.0001, speechSegmentCount: 1)
            )
        )
    }

    // MARK: - Notch presentation

    func testDeniedPermissionOffersSystemSettings() {
        let presentation = notchIssuePresentation(
            message: DictationMicrophoneGuidance.permissionDeniedMessage,
            subtype: .microphone
        )

        XCTAssertEqual(presentation.title, "Microphone access needed")
        XCTAssertEqual(presentation.actionLabel, "Open Settings")
    }

    func testPermissionGuidanceSaysWhereToSwitchResonantOn() {
        let presentation = notchIssuePresentation(
            message: DictationMicrophoneGuidance.permissionGuidanceMessage,
            subtype: .microphone
        )

        XCTAssertEqual(presentation.title, "Turn on Resonant under Microphone")
        XCTAssertEqual(
            presentation.detail,
            "Open System Settings › Privacy & Security › Microphone and switch Resonant on."
        )
        XCTAssertFalse(
            (presentation.detail ?? "").contains("is open"),
            "System Settings is opened by the action, never automatically"
        )
        XCTAssertEqual(presentation.actionLabel, "Open Settings")
    }

    func testPermissionMessagesKeepTheSettingsDeepLinkTrigger() {
        // The strip's action opens the Microphone privacy pane for messages
        // that contain this phrase.
        XCTAssertTrue(DictationMicrophoneGuidance.permissionDeniedMessage.lowercased().contains("enable microphone"))
        XCTAssertTrue(DictationMicrophoneGuidance.permissionGuidanceMessage.lowercased().contains("enable microphone"))
        XCTAssertEqual(
            DictationMicrophoneGuidance.privacySettingsURLString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        )
    }

    func testSilentMicrophoneNamesTheDeviceAndPointsAtThePicker() {
        let presentation = notchIssuePresentation(
            message: DictationMicrophoneGuidance.silentMicrophoneMessage(deviceName: "MacBook Pro Microphone"),
            subtype: .microphone,
            offersRetry: true
        )

        XCTAssertEqual(presentation.title, "No sound from MacBook Pro Microphone")
        XCTAssertEqual(presentation.detail, "Check it isn't muted, or choose a different microphone.")
        XCTAssertEqual(presentation.actionLabel, "Change Mic")
        XCTAssertFalse(presentation.performsRetry, "Replaying silence cannot produce text")
    }

    func testSilentMicrophoneDeviceNameIsNotMatchedByKeywordChecks() {
        // "model" in a device name used to route any message to "Model not ready".
        let presentation = notchIssuePresentation(
            message: DictationMicrophoneGuidance.silentMicrophoneMessage(deviceName: "Studio Model 7 Privacy Mic"),
            subtype: .microphone
        )

        XCTAssertEqual(presentation.title, "No sound from Studio Model 7 Privacy Mic")
        XCTAssertEqual(presentation.actionLabel, "Change Mic")
    }

    func testSilentMicrophoneAndMissingDeviceActionsOpenTheMicrophonePicker() {
        // Device names containing "privacy" or "accessibility" must not turn
        // the action into a System Settings deep link.
        XCTAssertTrue(
            DictationMicrophoneGuidance.opensMicrophonePicker(
                DictationMicrophoneGuidance.silentMicrophoneMessage(deviceName: "Studio Model 7 Privacy Mic")
            )
        )
        XCTAssertTrue(
            DictationMicrophoneGuidance.opensMicrophonePicker(DictationMicrophoneGuidance.noInputDeviceMessage)
        )
        XCTAssertFalse(
            DictationMicrophoneGuidance.opensMicrophonePicker(DictationMicrophoneGuidance.permissionDeniedMessage)
        )
        XCTAssertFalse(
            DictationMicrophoneGuidance.opensMicrophonePicker(DictationMicrophoneGuidance.permissionGuidanceMessage)
        )
    }

    func testSilentMicrophoneWithoutADeviceNameStillReadsAsASentence() {
        for missingName in [nil, "", "   "] as [String?] {
            let message = DictationMicrophoneGuidance.silentMicrophoneMessage(deviceName: missingName)
            XCTAssertEqual(message, "No sound from your microphone")
            XCTAssertEqual(
                DictationMicrophoneGuidance.silentMicrophoneDeviceName(in: message),
                "your microphone"
            )
        }
        XCTAssertNil(DictationMicrophoneGuidance.silentMicrophoneDeviceName(in: "Could not start microphone"))
    }

    func testMissingInputDeviceIsActionable() {
        let presentation = notchIssuePresentation(
            message: DictationMicrophoneGuidance.noInputDeviceMessage,
            subtype: .microphone
        )

        XCTAssertEqual(presentation.title, "No microphone found")
        XCTAssertEqual(presentation.detail, "Connect a microphone or headset, then choose it in Settings.")
        XCTAssertEqual(presentation.actionLabel, "Choose Mic")
    }
}
