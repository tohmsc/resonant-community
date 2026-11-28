import AppKit
import XCTest
@testable import Resonant

@MainActor
final class NotchVoiceOverAnnouncerTests: XCTestCase {

    private final class Recorder {
        var messages: [String] = []
        var priorities: [NSAccessibilityPriorityLevel] = []
    }

    private func makeAnnouncer(
        recorder: Recorder,
        enabled: Bool = true,
        debounceInterval: TimeInterval = 2,
        clock: @escaping () -> Date = { Date(timeIntervalSince1970: 0) }
    ) -> VoiceOverAnnouncer {
        VoiceOverAnnouncer(
            debounceInterval: debounceInterval,
            isEnabled: { enabled },
            now: clock,
            poster: { message, priority in
                recorder.messages.append(message)
                recorder.priorities.append(priority)
            }
        )
    }

    // MARK: - Announcer

    func testAnnouncerNoOpsWhenVoiceOverDisabled() {
        let recorder = Recorder()
        let announcer = makeAnnouncer(recorder: recorder, enabled: false)

        announcer.announce("Recording")

        XCTAssertTrue(recorder.messages.isEmpty)
    }

    func testAnnouncerSkipsRepeatWithinDebounceWindow() {
        let recorder = Recorder()
        var now = Date(timeIntervalSince1970: 0)
        let announcer = makeAnnouncer(recorder: recorder, clock: { now })

        announcer.announce("Recording")
        now = now.addingTimeInterval(0.2)
        announcer.announce("Recording")

        XCTAssertEqual(recorder.messages, ["Recording"])

        // Same message again after the window is a genuine repeat, not flapping.
        now = now.addingTimeInterval(5)
        announcer.announce("Recording")

        XCTAssertEqual(recorder.messages, ["Recording", "Recording"])
    }

    func testAnnouncerIgnoresBlankMessages() {
        let recorder = Recorder()
        let announcer = makeAnnouncer(recorder: recorder)

        announcer.announce("   ")

        XCTAssertTrue(recorder.messages.isEmpty)
    }

    // MARK: - Coordinator wiring

    func testCoordinatorAnnouncesLifecycleTransitions() {
        let recorder = Recorder()
        let coordinator = NotchCoordinator()
        coordinator.voiceOverAnnouncer = makeAnnouncer(recorder: recorder)

        coordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 0))
        // ~20 Hz level updates must not re-announce.
        coordinator.setState(.recording(mode: .dictation, level: 0.8, elapsed: 1))
        coordinator.setState(.processing(progress: 0.1, stage: "Transcribing…"))
        coordinator.setState(.processing(progress: 0.9, stage: "Cleaning up…"))
        coordinator.showDone("Delivered to Slack")
        coordinator.setState(.idle)

        XCTAssertEqual(recorder.messages, ["Recording", "Transcribing", "Delivered to Slack"])
    }

    func testCoordinatorAnnouncesErrorsAtHighPriority() {
        let recorder = Recorder()
        let coordinator = NotchCoordinator()
        coordinator.voiceOverAnnouncer = makeAnnouncer(recorder: recorder)

        coordinator.showError("Microphone unavailable", subtype: .microphone)

        XCTAssertEqual(recorder.messages, ["Microphone unavailable"])
        XCTAssertEqual(recorder.priorities, [.high])
    }

    func testAnnouncementTextIsSilentForNonSpeakingStates() {
        XCTAssertNil(NotchCoordinator.announcement(for: .idle))
        XCTAssertNil(NotchCoordinator.announcement(for: .hotMic(level: 0, liveText: "hello")))
        XCTAssertEqual(
            NotchCoordinator.announcement(for: .recording(mode: .memo, level: 0, elapsed: 0)),
            "Recording memo"
        )
    }

    func testCoordinatorAnnouncesListeningOnMicOnceAtDictationStart() {
        let recorder = Recorder()
        let coordinator = NotchCoordinator()
        coordinator.silenceCheckSleep = nil
        defer { coordinator.setState(.idle) }
        coordinator.voiceOverAnnouncer = makeAnnouncer(recorder: recorder)
        coordinator.micInfoProvider = {
            RecordingMicrophoneInfo(name: "MacBook Pro Microphone", reason: nil, isFallback: false)
        }

        coordinator.setState(.recording(mode: .dictation, level: 0.1, elapsed: 0))
        // ~20 Hz level updates must not re-announce.
        coordinator.setState(.recording(mode: .dictation, level: 0.4, elapsed: 0.05))
        coordinator.setState(.recording(mode: .dictation, level: 0.8, elapsed: 0.10))

        XCTAssertEqual(recorder.messages, ["Listening on MacBook Pro Microphone"])
        XCTAssertEqual(
            NotchCoordinator.announcement(
                for: .recording(mode: .dictation, level: 0, elapsed: 0),
                micName: "MacBook Pro Microphone"
            ),
            "Listening on MacBook Pro Microphone"
        )
    }

    func testCoordinatorAnnouncesMemoAndCommandWithMicOnce() {
        let recorder = Recorder()
        let coordinator = NotchCoordinator()
        coordinator.silenceCheckSleep = nil
        defer { coordinator.setState(.idle) }
        coordinator.voiceOverAnnouncer = makeAnnouncer(recorder: recorder)
        coordinator.micInfoProvider = {
            RecordingMicrophoneInfo(name: "Yeti", reason: nil, isFallback: false)
        }

        coordinator.setState(.recording(mode: .memo, level: 0.1, elapsed: 0))
        coordinator.setState(.recording(mode: .memo, level: 0.6, elapsed: 0.05))
        coordinator.setState(.command(stage: .thinking(status: "Running agent command...")))
        coordinator.setState(.command(stage: .listening(level: 0.2, elapsed: 0)))
        coordinator.setState(.command(stage: .listening(level: 0.7, elapsed: 0.05)))
        coordinator.setState(.command(stage: .listening(level: 0.3, elapsed: 0.10)))

        XCTAssertEqual(
            recorder.messages,
            ["Recording memo on Yeti", "Listening for command on Yeti"]
        )
        XCTAssertEqual(
            NotchCoordinator.announcement(
                for: .recording(mode: .memo, level: 0, elapsed: 0),
                micName: "MacBook Pro Microphone"
            ),
            "Recording memo on MacBook Pro Microphone"
        )
        XCTAssertEqual(
            NotchCoordinator.announcement(
                for: .recording(mode: .command, level: 0, elapsed: 0),
                micName: "MacBook Pro Microphone"
            ),
            "Listening for command on MacBook Pro Microphone"
        )
        XCTAssertEqual(
            NotchCoordinator.announcement(
                for: .command(stage: .listening(level: 0, elapsed: 0)),
                micName: "MacBook Pro Microphone"
            ),
            "Listening for command on MacBook Pro Microphone"
        )
        XCTAssertEqual(
            NotchCoordinator.announcement(for: .recording(mode: .command, level: 0, elapsed: 0)),
            "Listening for command"
        )
        XCTAssertNil(NotchCoordinator.announcement(for: .command(stage: .thinking(status: "Running…"))))
        XCTAssertNil(NotchCoordinator.announcement(for: .command(stage: .result(text: "Done", success: true))))
        XCTAssertNil(NotchCoordinator.announcement(for: .notice(.init(title: "Notice"))))
    }

    func testMidSessionMicrophoneUpdateDoesNotReannounceVoiceOver() {
        let recorder = Recorder()
        let coordinator = NotchCoordinator()
        coordinator.silenceCheckSleep = nil
        defer { coordinator.setState(.idle) }
        coordinator.voiceOverAnnouncer = makeAnnouncer(recorder: recorder)
        coordinator.micInfoProvider = {
            RecordingMicrophoneInfo(name: "Yeti", reason: "Selected in Settings", isFallback: false)
        }

        coordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 0))
        XCTAssertEqual(recorder.messages, ["Listening on Yeti"])

        coordinator.updateRecordingMicrophone(
            RecordingMicrophoneInfo(name: "MacBook Pro Microphone", reason: "Fallback (Yeti unavailable)", isFallback: true)
        )
        XCTAssertEqual(coordinator.recordingMicInfo?.name, "MacBook Pro Microphone")

        coordinator.setState(.recording(mode: .dictation, level: 0.5, elapsed: 1))
        XCTAssertEqual(recorder.messages, ["Listening on Yeti"])
    }

    func testOpeningMicrophoneDoesNotAnnounceTranscribing() {
        XCTAssertNil(NotchCoordinator.announcement(for: .processing(progress: 0, stage: "Opening microphone…")))
        XCTAssertEqual(
            NotchCoordinator.announcement(for: .processing(progress: 0, stage: "Transcribing…")),
            "Transcribing"
        )

        let recorder = Recorder()
        let coordinator = NotchCoordinator()
        coordinator.silenceCheckSleep = nil
        defer { coordinator.setState(.idle) }
        coordinator.voiceOverAnnouncer = makeAnnouncer(recorder: recorder)

        coordinator.setState(.processing(progress: 0, stage: "Opening microphone…"))
        XCTAssertTrue(recorder.messages.isEmpty)

        coordinator.setState(.processing(progress: 0, stage: "Transcribing…"))
        XCTAssertEqual(recorder.messages, ["Transcribing"])
    }

    func testRecordingLockedAnnouncesHandsFreeOnce() {
        let recorder = Recorder()
        var now = Date(timeIntervalSince1970: 0)
        let coordinator = NotchCoordinator()
        coordinator.silenceCheckSleep = nil
        defer { coordinator.setState(.idle) }
        coordinator.voiceOverAnnouncer = makeAnnouncer(recorder: recorder, clock: { now })

        coordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 0))
        coordinator.recordingLocked = true
        coordinator.recordingLocked = true
        coordinator.setState(.recording(mode: .dictation, level: 0.6, elapsed: 1))

        XCTAssertEqual(recorder.messages, ["Recording", "Hands-free"])

        coordinator.setState(.idle)
        XCTAssertFalse(coordinator.recordingLocked)

        now = now.addingTimeInterval(5)
        coordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 0))
        coordinator.recordingLocked = true

        XCTAssertEqual(recorder.messages, ["Recording", "Hands-free", "Recording", "Hands-free"])
    }
}
