import XCTest
@testable import Resonant

@MainActor
final class MeetingAudioHealthTests: XCTestCase {
    func testMicHealthDetectsFirstBufferStallAndMidSessionGapEarly() {
        XCTAssertEqual(
            MeetingAudioHealthPolicy.evaluateMicHealth(
                secondsSinceEngineStart: 2.0,
                hasReceivedAnyBuffer: false,
                secondsSinceLastBuffer: nil,
                hasEverReceivedNonZeroAudio: false,
                secondsOfDigitalSilence: nil,
                isPaused: false,
                isMutedForDictation: false,
                isRestarting: false,
                stallRestartsSoFar: 0,
                digitalSilenceRestartsSoFar: 0,
                didWarnSilentMic: false
            ),
            .healthy
        )

        XCTAssertEqual(
            MeetingAudioHealthPolicy.evaluateMicHealth(
                secondsSinceEngineStart: MeetingAudioHealthPolicy.micFirstBufferGraceSeconds,
                hasReceivedAnyBuffer: false,
                secondsSinceLastBuffer: nil,
                hasEverReceivedNonZeroAudio: false,
                secondsOfDigitalSilence: nil,
                isPaused: false,
                isMutedForDictation: false,
                isRestarting: false,
                stallRestartsSoFar: 0,
                digitalSilenceRestartsSoFar: 0,
                didWarnSilentMic: false
            ),
            .restartStalled
        )

        XCTAssertEqual(
            MeetingAudioHealthPolicy.evaluateMicHealth(
                secondsSinceEngineStart: 10.0,
                hasReceivedAnyBuffer: true,
                secondsSinceLastBuffer: MeetingAudioHealthPolicy.micStalledAfterSeconds,
                hasEverReceivedNonZeroAudio: true,
                secondsOfDigitalSilence: nil,
                isPaused: false,
                isMutedForDictation: false,
                isRestarting: false,
                stallRestartsSoFar: MeetingAudioHealthPolicy.maxMicRestartAttempts,
                digitalSilenceRestartsSoFar: 0,
                didWarnSilentMic: false
            ),
            .fatalUnresponsive
        )
    }

    func testMicHealthRestartsThenWarnsOnDigitalSilenceAndRespectsMuteOrPause() {
        XCTAssertEqual(
            MeetingAudioHealthPolicy.evaluateMicHealth(
                secondsSinceEngineStart: 4.0,
                hasReceivedAnyBuffer: true,
                secondsSinceLastBuffer: 0.1,
                hasEverReceivedNonZeroAudio: false,
                secondsOfDigitalSilence: MeetingAudioHealthPolicy.micDigitalSilenceRestartAfterSeconds,
                isPaused: false,
                isMutedForDictation: false,
                isRestarting: false,
                stallRestartsSoFar: 0,
                digitalSilenceRestartsSoFar: 0,
                didWarnSilentMic: false
            ),
            .restartDigitalSilence
        )

        XCTAssertEqual(
            MeetingAudioHealthPolicy.evaluateMicHealth(
                secondsSinceEngineStart: 7.5,
                hasReceivedAnyBuffer: true,
                secondsSinceLastBuffer: 0.1,
                hasEverReceivedNonZeroAudio: false,
                secondsOfDigitalSilence: MeetingAudioHealthPolicy.micDigitalSilenceWarningAfterSeconds,
                isPaused: false,
                isMutedForDictation: false,
                isRestarting: false,
                stallRestartsSoFar: 0,
                digitalSilenceRestartsSoFar: MeetingAudioHealthPolicy.maxMicDigitalSilenceRestarts,
                didWarnSilentMic: false
            ),
            .warnSilentMic
        )

        // Muting the mic for mid-meeting dictation or pausing never triggers a failure.
        for (paused, muted, restarting) in [(true, false, false), (false, true, false), (false, false, true)] {
            XCTAssertEqual(
                MeetingAudioHealthPolicy.evaluateMicHealth(
                    secondsSinceEngineStart: 30,
                    hasReceivedAnyBuffer: false,
                    secondsSinceLastBuffer: 20,
                    hasEverReceivedNonZeroAudio: false,
                    secondsOfDigitalSilence: 20,
                    isPaused: paused,
                    isMutedForDictation: muted,
                    isRestarting: restarting,
                    stallRestartsSoFar: 5,
                    digitalSilenceRestartsSoFar: 5,
                    didWarnSilentMic: false
                ),
                .healthy
            )
        }
    }

    func testSystemSilenceTrackerRestartsStalledTapAndAccumulatesAcrossPauses() {
        var tracker = MeetingAudioHealthPolicy.SystemSilenceTracker()

        // 0 buffers for 4s triggers a stalled-tap restart once, then trips after post-restart grace.
        for _ in 0..<3 {
            XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0, systemLevel: 0, receivedBufferCount: 0), .healthy)
        }
        XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0, systemLevel: 0, receivedBufferCount: 0), .restartStalledTap)
        for _ in 0..<2 {
            XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0, systemLevel: 0, receivedBufferCount: 0), .healthy)
        }
        XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0, systemLevel: 0, receivedBufferCount: 0), .tripSilentSystem)
        XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0, systemLevel: 0.4, receivedBufferCount: 5), .recovered)

        // Cumulative speaking seconds survive brief silent gaps between sentences.
        tracker.resetForTapRestart()
        // Initial startup grace ticks (< systemSilenceStartGraceSeconds) do not accumulate.
        for _ in 0..<3 {
            XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0.2, systemLevel: 0, receivedBufferCount: 10), .healthy)
        }
        XCTAssertEqual(tracker.cumulativeMicActiveSeconds, 0)
        // 4 active seconds past startup grace accumulate.
        for _ in 0..<4 {
            XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0.2, systemLevel: 0, receivedBufferCount: 10), .healthy)
        }
        XCTAssertEqual(tracker.cumulativeMicActiveSeconds, 4)
        // User pauses for 3 seconds to breathe.
        for _ in 0..<3 {
            XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0.0, systemLevel: 0, receivedBufferCount: 20), .healthy)
        }
        // Recording paused freezes the tracker.
        XCTAssertEqual(tracker.tick(dt: 10, isPaused: true, micLevel: 0.5, systemLevel: 0, receivedBufferCount: 25), .healthy)

        // 6 more active seconds reach the 10s cumulative threshold.
        for _ in 0..<5 {
            XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0.2, systemLevel: 0, receivedBufferCount: 30), .healthy)
        }
        XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0.2, systemLevel: 0, receivedBufferCount: 35), .tripSilentSystem)
    }

    func testMeetingErrorClassifierStripsOSStatusAndMapsSubtypesAndRetryability() {
        XCTAssertEqual(
            MeetingErrorClassifier.stripOSStatusSuffix("System capture failed (OSStatus -536870212)"),
            "System capture failed"
        )

        let micPerm = MeetingErrorClassifier.classify(
            message: "Microphone access is not enabled. Open System Settings -> Privacy & Security -> Microphone and enable Resonant."
        )
        XCTAssertEqual(micPerm.message, "Microphone access is off")
        XCTAssertEqual(micPerm.subtype, .microphone)
        XCTAssertFalse(micPerm.isRetryable)

        let sysPerm = MeetingErrorClassifier.classify(
            message: "System audio capture could not start (OSStatus -536870212)"
        )
        XCTAssertEqual(sysPerm.message, "Not hearing the other side")
        XCTAssertEqual(sysPerm.subtype, .meetingSystemAudio)
        XCTAssertFalse(sysPerm.isRetryable)

        let modelMissing = MeetingErrorClassifier.classify(
            message: "Download a local speech model in Models before recording."
        )
        XCTAssertEqual(modelMissing.subtype, .model)
        XCTAssertFalse(modelMissing.isRetryable)

        let silentMic = MeetingErrorClassifier.classify(
            message: "Not receiving audio from AirPods Pro. Check your microphone and try again."
        )
        XCTAssertEqual(silentMic.subtype, .microphone)
        XCTAssertTrue(silentMic.isRetryable)

        let generic = MeetingErrorClassifier.classify(message: "Temporary capture hiccup (OSStatus 42).")
        XCTAssertEqual(generic.message, "Temporary capture hiccup")
        XCTAssertEqual(generic.subtype, .generic)
        XCTAssertTrue(generic.isRetryable)
    }

    func testNotchIssuePresentationAndGlassPillIssueHandleMeetingErrorsAndDismiss() {
        let micPermCard = notchIssuePresentation(message: "Microphone access is off", subtype: .microphone, offersRetry: false)
        XCTAssertEqual(micPermCard.actionLabel, "Open Settings")

        let sysCard = notchIssuePresentation(message: "Not hearing the other side", subtype: .meetingSystemAudio, offersRetry: false)
        XCTAssertEqual(sysCard.actionLabel, "Open Settings")

        // Retryable meeting failure offers retryMeeting and dismiss.
        let retryIssue = GlassPillIssue.make(
            message: "Couldn't start meeting recording",
            subtype: .generic,
            offersRetry: false,
            offersMeetingRetry: true,
            showsDismiss: true
        )
        XCTAssertEqual(retryIssue.solution, GlassPillIssue.Solution(label: "Try again", fix: .retryMeeting))
        XCTAssertTrue(retryIssue.showsDismiss)

        // Non-retryable permission / system audio / model issues never override their fix button with retryMeeting.
        let permIssue = GlassPillIssue.make(
            message: "Microphone access is off",
            subtype: .microphone,
            offersRetry: false,
            offersMeetingRetry: true,
            showsDismiss: true,
            mics: [MicSwitcherOption(id: "builtin", name: "Built-in Mic", isSelected: false)]
        )
        XCTAssertEqual(permIssue.solution, GlassPillIssue.Solution(label: "Open Settings", fix: .standard))

        let sysIssue = GlassPillIssue.make(
            message: "Call audio couldn't start",
            subtype: .meetingSystemAudio,
            offersRetry: false,
            offersMeetingRetry: true,
            showsDismiss: true
        )
        XCTAssertEqual(sysIssue.message, "Not hearing the other side")
        XCTAssertEqual(sysIssue.solution, GlassPillIssue.Solution(label: "Open Settings", fix: .standard))

        // Dismiss-only size accounts for the dismiss button without affecting non-dismiss dictation size.
        let withoutDismiss = GlassPillIssue(message: "Ok", solution: nil, showsDismiss: false)
        let withDismiss = GlassPillIssue(message: "Ok", solution: nil, showsDismiss: true)
        XCTAssertGreaterThan(withDismiss.size.height, withoutDismiss.size.height)
    }
}
