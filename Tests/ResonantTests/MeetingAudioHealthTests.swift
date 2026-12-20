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
        var buffers = 0
        // Initial startup grace ticks (< systemSilenceStartGraceSeconds) do not accumulate.
        for _ in 0..<(Int(MeetingAudioHealthPolicy.systemSilenceStartGraceSeconds) - 1) {
            buffers += 5
            XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0.2, systemLevel: 0, receivedBufferCount: buffers), .healthy)
        }
        XCTAssertEqual(tracker.cumulativeMicActiveSeconds, 0)
        // 4 active seconds past startup grace accumulate.
        for _ in 0..<4 {
            buffers += 5
            XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0.2, systemLevel: 0, receivedBufferCount: buffers), .healthy)
        }
        XCTAssertEqual(tracker.cumulativeMicActiveSeconds, 4)
        // User pauses for 3 seconds to breathe.
        for _ in 0..<3 {
            buffers += 5
            XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0.0, systemLevel: 0, receivedBufferCount: buffers), .healthy)
        }
        // Recording paused freezes the tracker.
        XCTAssertEqual(tracker.tick(dt: 10, isPaused: true, micLevel: 0.5, systemLevel: 0, receivedBufferCount: buffers), .healthy)

        // Remaining active seconds reach the 30s cumulative threshold.
        let remaining = Int(MeetingAudioHealthPolicy.systemSilenceCumulativeMicSeconds) - 4
        for _ in 0..<(remaining - 1) {
            buffers += 5
            XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0.2, systemLevel: 0, receivedBufferCount: buffers), .healthy)
        }
        buffers += 5
        XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0.2, systemLevel: 0, receivedBufferCount: buffers), .tripSilentSystem)
    }

    func testSystemSilenceTrackerNeverTripsAfterSeeingSystemAudio() {
        var tracker = MeetingAudioHealthPolicy.SystemSilenceTracker()
        var buffers = 10

        XCTAssertEqual(
            tracker.tick(
                dt: 1,
                isPaused: false,
                micLevel: 0.0,
                systemLevel: 0.0,
                receivedBufferCount: buffers,
                hasReceivedNonZeroAudio: true
            ),
            .healthy
        )
        XCTAssertTrue(tracker.hasEverSeenSystemAudio)

        for _ in 0..<60 {
            buffers += 5
            XCTAssertEqual(
                tracker.tick(
                    dt: 1,
                    isPaused: false,
                    micLevel: 0.25,
                    systemLevel: 0.0,
                    receivedBufferCount: buffers,
                    hasReceivedNonZeroAudio: true
                ),
                .healthy
            )
        }
        XCTAssertFalse(tracker.isTripped)
    }

    func testSystemSilenceTrackerRestartsAndTripsWhenMidCallBuffersStopAdvancing() {
        var tracker = MeetingAudioHealthPolicy.SystemSilenceTracker()
        // Healthy start with advancing system-audio buffers.
        XCTAssertEqual(
            tracker.tick(
                dt: 1,
                isPaused: false,
                micLevel: 0.0,
                systemLevel: 0.2,
                receivedBufferCount: 10,
                hasReceivedNonZeroAudio: true
            ),
            .healthy
        )
        XCTAssertTrue(tracker.hasEverSeenSystemAudio)

        // System tap stalls mid-call: receivedBufferCount stops advancing at 10.
        for _ in 0..<Int(MeetingAudioHealthPolicy.systemTapStalledAfterSeconds - 1) {
            XCTAssertEqual(
                tracker.tick(
                    dt: 1,
                    isPaused: false,
                    micLevel: 0.0,
                    systemLevel: 0.0,
                    receivedBufferCount: 10,
                    hasReceivedNonZeroAudio: true
                ),
                .healthy
            )
        }
        XCTAssertEqual(
            tracker.tick(
                dt: 1,
                isPaused: false,
                micLevel: 0.0,
                systemLevel: 0.0,
                receivedBufferCount: 10,
                hasReceivedNonZeroAudio: true
            ),
            .restartStalledTap
        )

        // Tap still stalled post-restart grace -> must trip without falsely returning .recovered.
        for _ in 0..<Int(MeetingAudioHealthPolicy.systemTapPostRestartGraceSeconds - 1) {
            XCTAssertEqual(
                tracker.tick(
                    dt: 1,
                    isPaused: false,
                    micLevel: 0.0,
                    systemLevel: 0.0,
                    receivedBufferCount: 10,
                    hasReceivedNonZeroAudio: true
                ),
                .healthy
            )
        }
        XCTAssertEqual(
            tracker.tick(
                dt: 1,
                isPaused: false,
                micLevel: 0.0,
                systemLevel: 0.0,
                receivedBufferCount: 10,
                hasReceivedNonZeroAudio: true
            ),
            .tripSilentSystem
        )
        XCTAssertTrue(tracker.isTripped)

        // Once buffers advance again with non-zero audio, it recovers.
        XCTAssertEqual(
            tracker.tick(
                dt: 1,
                isPaused: false,
                micLevel: 0.0,
                systemLevel: 0.2,
                receivedBufferCount: 15,
                hasReceivedNonZeroAudio: true
            ),
            .recovered
        )
        XCTAssertFalse(tracker.isTripped)
    }

    func testSystemSilenceTrackerIgnoresAmbientMicNoiseAndRestarts() {
        var tracker = MeetingAudioHealthPolicy.SystemSilenceTracker()

        for _ in 0..<10 {
            XCTAssertEqual(
                tracker.tick(
                    dt: 1,
                    isPaused: false,
                    isRestarting: true,
                    micLevel: 0.5,
                    systemLevel: 0.0,
                    receivedBufferCount: 0
                ),
                .healthy
            )
        }
        XCTAssertEqual(tracker.secondsSinceTapStart, 0)
        XCTAssertFalse(tracker.isTripped)

        var buffers = 0
        for _ in 0..<60 {
            buffers += 5
            XCTAssertEqual(
                tracker.tick(
                    dt: 1,
                    isPaused: false,
                    micLevel: 0.02,
                    systemLevel: 0.0,
                    receivedBufferCount: buffers
                ),
                .healthy
            )
        }
        XCTAssertEqual(tracker.cumulativeMicActiveSeconds, 0)
        XCTAssertFalse(tracker.isTripped)
    }

    func testSystemSilenceTrackerPreservesTrippedStateAcrossDeviceSwitchAndRecovers() {
        var tracker = MeetingAudioHealthPolicy.SystemSilenceTracker()
        for _ in 0..<3 {
            _ = tracker.tick(dt: 1, isPaused: false, micLevel: 0, systemLevel: 0, receivedBufferCount: 0)
        }
        XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0, systemLevel: 0, receivedBufferCount: 0), .restartStalledTap)
        for _ in 0..<2 {
            _ = tracker.tick(dt: 1, isPaused: false, micLevel: 0, systemLevel: 0, receivedBufferCount: 0)
        }
        XCTAssertEqual(tracker.tick(dt: 1, isPaused: false, micLevel: 0, systemLevel: 0, receivedBufferCount: 0), .tripSilentSystem)
        XCTAssertTrue(tracker.isTripped)

        tracker.resetForTapRestart(isDeviceSwitch: true)
        XCTAssertTrue(tracker.isTripped)
        XCTAssertFalse(tracker.hasEverSeenSystemAudio)
        XCTAssertFalse(tracker.didRestartStalledTap)

        XCTAssertEqual(
            tracker.tick(
                dt: 1,
                isPaused: false,
                micLevel: 0,
                systemLevel: 0,
                receivedBufferCount: 5,
                hasReceivedNonZeroAudio: true
            ),
            .recovered
        )
        XCTAssertFalse(tracker.isTripped)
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

        // Dismiss sits in the header corner: it never adds a bottom row, and reserves trailing width when needed.
        let withoutDismiss = GlassPillIssue(message: "Not hearing the other side", solution: nil, showsDismiss: false)
        let withDismiss = GlassPillIssue(message: "Not hearing the other side", solution: nil, showsDismiss: true)
        XCTAssertEqual(withDismiss.size.height, withoutDismiss.size.height)
        XCTAssertGreaterThan(withDismiss.size.width, withoutDismiss.size.width)
    }

    func testGlassPillIssueRecordingCopyAndLayout() {
        let nonRecordingSys = GlassPillIssue.make(
            message: "Not hearing the other side",
            subtype: .meetingSystemAudio,
            offersRetry: false,
            offersMeetingRetry: false,
            showsDismiss: true,
            isRecordingActive: false
        )
        XCTAssertEqual(nonRecordingSys.message, "Not hearing the other side")

        let activeSys = GlassPillIssue.make(
            message: "Not hearing the other side",
            subtype: .meetingSystemAudio,
            offersRetry: false,
            offersMeetingRetry: false,
            showsDismiss: true,
            isRecordingActive: true
        )
        XCTAssertEqual(activeSys.message, "Still recording. No call audio detected")
        XCTAssertLessThanOrEqual(activeSys.lines, 2)
        XCTAssertEqual(activeSys.solution, GlassPillIssue.Solution(label: "Open Settings", fix: .standard))
        XCTAssertLessThan(activeSys.size.height + GlassPillMenuGeometry.gap, GlassPillGooShape.topMargin)

        let confirmedSysFailure = GlassPillIssue.make(
            message: "System audio could not restart because the previous transcription task is still finishing.",
            subtype: .meetingSystemAudio,
            offersRetry: false,
            offersMeetingRetry: false,
            showsDismiss: true,
            isRecordingActive: true
        )
        XCTAssertEqual(confirmedSysFailure.message, "Recording you, not others")
        XCTAssertEqual(confirmedSysFailure.lines, 1)

        let builtInSilent = GlassPillIssue.make(
            message: DictationMicrophoneGuidance.silentMicrophoneMessage(deviceName: "MacBook Pro Microphone"),
            subtype: .microphone,
            offersRetry: false,
            showsDismiss: true,
            isRecordingActive: true
        )
        XCTAssertEqual(builtInSilent.message, "Still recording. No sound from MacBook Pro")
        XCTAssertLessThanOrEqual(builtInSilent.lines, 2)
        XCTAssertLessThan(builtInSilent.size.height + GlassPillMenuGeometry.gap, GlassPillGooShape.topMargin)

        let genericSilent = GlassPillIssue.make(
            message: DictationMicrophoneGuidance.silentMicrophoneMessage(deviceName: "your microphone"),
            subtype: .microphone,
            offersRetry: false,
            showsDismiss: true,
            isRecordingActive: true
        )
        XCTAssertEqual(genericSilent.message, "Still recording. No sound from your mic")
        XCTAssertLessThanOrEqual(genericSilent.lines, 2)

        let unresponsiveMic = GlassPillIssue.make(
            message: "Microphone isn't responding",
            subtype: .microphone,
            offersRetry: false,
            showsDismiss: true,
            isRecordingActive: true
        )
        XCTAssertEqual(unresponsiveMic.message, "Still recording. Mic isn’t responding")
        XCTAssertLessThanOrEqual(unresponsiveMic.lines, 2)

        let permIssue = GlassPillIssue.make(
            message: "Microphone access is off",
            subtype: .microphone,
            offersRetry: false,
            showsDismiss: true,
            isRecordingActive: true
        )
        XCTAssertEqual(permIssue.message, "Microphone access is off")

        let noMicIssue = GlassPillIssue.make(
            message: DictationMicrophoneGuidance.noInputDeviceMessage,
            subtype: .microphone,
            offersRetry: false,
            showsDismiss: true,
            isRecordingActive: true
        )
        XCTAssertEqual(noMicIssue.message, "No microphone found")
    }
}
