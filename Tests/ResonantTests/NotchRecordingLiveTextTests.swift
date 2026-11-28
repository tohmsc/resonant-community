import XCTest
@testable import Resonant

@MainActor
final class NotchRecordingLiveTextTests: XCTestCase {

    func testRecordingLiveTextClearsWhenRecordingEnds() {
        let coordinator = NotchCoordinator()
        coordinator.setState(.recording(mode: .dictation, level: 0.4, elapsed: 1))
        coordinator.recordingLiveText = "hello world"

        coordinator.setState(.processing(progress: 0, stage: "Transcribing…"))

        XCTAssertNil(coordinator.recordingLiveText)
    }

    func testRecordingLiveTextSurvivesRecordingStateUpdates() {
        // Audio-level updates re-set the .recording state ~20 Hz; live text
        // must persist across them or the preview would flicker.
        let coordinator = NotchCoordinator()
        coordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 1))
        coordinator.recordingLiveText = "hello"

        coordinator.setState(.recording(mode: .dictation, level: 0.6, elapsed: 2))

        XCTAssertEqual(coordinator.recordingLiveText, "hello")
    }

    func testRecordingHintExpandsMinimalNotchAndOverridesLockedLabel() {
        let coordinator = NotchCoordinator()
        coordinator.setState(.recording(mode: .dictation, level: 0, elapsed: 2))
        coordinator.recordingLocked = true
        let baseSize = coordinator.preferredSize(for: .notch)

        coordinator.recordingHint = "No voice yet. Check Yeti Stereo Microphone."
        let hintSize = coordinator.preferredSize(for: .notch)

        XCTAssertGreaterThan(hintSize.height, baseSize.height)
        XCTAssertEqual(coordinator.modeLabel, "No voice yet. Check Yeti Stereo Microphone.")

        coordinator.recordingHint = nil
        XCTAssertEqual(coordinator.preferredSize(for: .notch), baseSize)
        XCTAssertEqual(coordinator.modeLabel, "Locked. Keep talking…")
    }

    func testMinimalStripSurfacesRecordingHintInListeningAndMemoModes() {
        let listeningRow = MinimalStrip.belowNotchRow(
            mode: "listening",
            statusText: "No voice yet. Check Yeti Stereo Microphone.",
            isError: false,
            hasNotice: false,
            isHotMic: false,
            hotMicLiveText: nil,
            recordingLiveText: nil,
            recordingHint: "No voice yet. Check Yeti Stereo Microphone."
        )
        XCTAssertEqual(
            listeningRow,
            MinimalStrip.BelowNotchRow(text: "No voice yet. Check Yeti Stereo Microphone.", isHint: true)
        )

        let memoRow = MinimalStrip.belowNotchRow(
            mode: "memo",
            statusText: "No voice in memo yet. Check Yeti Stereo Microphone.",
            isError: false,
            hasNotice: false,
            isHotMic: false,
            hotMicLiveText: nil,
            recordingLiveText: nil,
            recordingHint: "No voice in memo yet. Check Yeti Stereo Microphone."
        )
        XCTAssertEqual(
            memoRow,
            MinimalStrip.BelowNotchRow(text: "No voice in memo yet. Check Yeti Stereo Microphone.", isHint: true)
        )

        // Live transcript words take precedence over a hint once speech is transcribed.
        let transcriptRow = MinimalStrip.belowNotchRow(
            mode: "listening",
            statusText: "hello world",
            isError: false,
            hasNotice: false,
            isHotMic: false,
            hotMicLiveText: nil,
            recordingLiveText: "hello world",
            recordingHint: "No voice yet. Check Yeti Stereo Microphone."
        )
        XCTAssertEqual(
            transcriptRow,
            MinimalStrip.BelowNotchRow(text: "hello world", isHint: false)
        )
    }

    func testSpectrumDisplayLevelStaysZeroOnSilenceDuringRecording() {
        XCTAssertEqual(spectrumDisplayLevel(reactiveLevel: 0, isProcessing: false, progress: 0), 0)
        XCTAssertEqual(spectrumDisplayLevel(reactiveLevel: 0.002, isProcessing: false, progress: 0), 0)
        XCTAssertEqual(spectrumDisplayLevel(reactiveLevel: nil, isProcessing: false, progress: 0), 0)
        XCTAssertGreaterThan(spectrumDisplayLevel(reactiveLevel: 0.25, isProcessing: false, progress: 0), 0.5)
        XCTAssertGreaterThan(spectrumDisplayLevel(reactiveLevel: 0, isProcessing: true, progress: 0.5), 0.3)
    }

    func testSettingsMicrophoneMeterReportsSignalLossAfterHardwareMute() {
        // Before any signal arrives: idle until timeout, then noSignal.
        XCTAssertEqual(
            MicrophoneInputLevelMonitor.resolvedStatus(
                normalizedLevel: 0,
                now: 11.0,
                startedAt: 10.0,
                lastAudibleUptime: nil,
                lastNonZeroUptime: nil
            ),
            .idle
        )
        XCTAssertEqual(
            MicrophoneInputLevelMonitor.resolvedStatus(
                normalizedLevel: 0,
                now: 12.1,
                startedAt: 10.0,
                lastAudibleUptime: nil,
                lastNonZeroUptime: nil
            ),
            .noSignal
        )

        // Quiet room with continuous non-zero noise floor stays idle, not noSignal.
        XCTAssertEqual(
            MicrophoneInputLevelMonitor.resolvedStatus(
                normalizedLevel: 0.01,
                now: 20.0,
                startedAt: 10.0,
                lastAudibleUptime: 12.0,
                lastNonZeroUptime: 19.8
            ),
            .idle
        )

        // Mic worked earlier, then hardware mute sends exact zeros for >2s past audible grace.
        XCTAssertEqual(
            MicrophoneInputLevelMonitor.resolvedStatus(
                normalizedLevel: 0,
                now: 20.0,
                startedAt: 10.0,
                lastAudibleUptime: 15.0,
                lastNonZeroUptime: 16.0
            ),
            .noSignal
        )
    }

    func testSettingsMicrophoneMeterSuppressesMeetingAutomationWhileActive() {
        XCTAssertFalse(
            AppState.localCaptureSuppressesMeetingAutomation(
                isRecording: false,
                isStartingRecording: false,
                isFinishingCapture: false,
                isHotMicActive: false,
                isSettingsMicrophoneMeterActive: false
            )
        )
        XCTAssertTrue(
            AppState.localCaptureSuppressesMeetingAutomation(
                isRecording: false,
                isStartingRecording: false,
                isFinishingCapture: false,
                isHotMicActive: false,
                isSettingsMicrophoneMeterActive: true
            )
        )
    }
}
