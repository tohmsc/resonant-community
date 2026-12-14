import XCTest
@testable import Resonant

@MainActor
final class MeetingAutoStopEvaluatorTests: XCTestCase {

    func testStrongLifecycleEndWaitsForRejoinBuffer() {
        let snapshot = makeSnapshot(
            lifecycleSignal: .strongEndSignal,
            cameraActive: true,
            secondsSinceLastUtterance: 2
        )

        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(snapshot),
            .pendingStop(.strongLifecycleEnd)
        )
    }

    func testStrongLifecycleEndStopsAfterRejoinBuffer() {
        let now = Date(timeIntervalSince1970: 1_000)
        let snapshot = makeSnapshot(
            lifecycleSignal: .strongEndSignal,
            cameraActive: true,
            secondsSinceLastUtterance: 2,
            pendingStopStartedAt: now.addingTimeInterval(-MeetingAutoStopEvaluator.strongPendingStopGrace),
            now: now
        )

        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(snapshot),
            .stop(.strongLifecycleEnd)
        )
    }

    func testStrongLifecycleEndStillInsideBufferKeepsPending() {
        let now = Date(timeIntervalSince1970: 1_000)
        let snapshot = makeSnapshot(
            lifecycleSignal: .strongEndSignal,
            pendingStopStartedAt: now.addingTimeInterval(-(MeetingAutoStopEvaluator.strongPendingStopGrace - 5)),
            now: now
        )

        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(snapshot),
            .pendingStop(.strongLifecycleEnd)
        )
    }

    func testWeakEndWithSilentCallAudioAndQuietMicEntersPendingStop() {
        let snapshot = makeSnapshot(
            lifecycleSignal: .weakEndSignal,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: MeetingAutoStopEvaluator.silentCallSpeechGrace + 1,
            recordingDuration: 300
        )

        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(snapshot),
            .pendingStop(.weakLifecycleInactivity)
        )
    }

    func testActiveLifecycleKeepsRecordingEvenWhenRuntimeIsQuiet() {
        let snapshot = makeSnapshot(
            lifecycleSignal: .active(meeting()),
            cameraActive: false,
            secondsSinceLastUtterance: 180,
            recordingDuration: 300
        )

        XCTAssertEqual(MeetingAutoStopEvaluator.evaluate(snapshot), .keepRecording)
    }

    func testWeakEndWithQuietRuntimeEntersPendingStop() {
        let snapshot = makeSnapshot(
            lifecycleSignal: .weakEndSignal,
            cameraActive: false,
            secondsSinceLastUtterance: 120,
            recordingDuration: 300
        )

        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(snapshot),
            .pendingStop(.weakLifecycleInactivity)
        )
    }

    func testPendingWeakEndStopsAfterGrace() {
        let now = Date(timeIntervalSince1970: 1_000)
        let snapshot = makeSnapshot(
            lifecycleSignal: .weakEndSignal,
            cameraActive: false,
            secondsSinceLastUtterance: 120,
            recordingDuration: 300,
            pendingStopStartedAt: now.addingTimeInterval(-MeetingAutoStopEvaluator.pendingStopGrace),
            now: now
        )

        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(snapshot),
            .stop(.weakLifecycleInactivity)
        )
    }

    func testPresenterStillTalkingKeepsRecordingWhenCallAudioIsSilent() {
        let snapshot = makeSnapshot(
            lifecycleSignal: .weakEndSignal,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: 5,
            recordingDuration: 300
        )

        XCTAssertEqual(MeetingAutoStopEvaluator.evaluate(snapshot), .keepRecording)
    }

    func testRecentUtteranceCancelsWeakEndStop() {
        let snapshot = makeSnapshot(
            lifecycleSignal: .weakEndSignal,
            cameraActive: false,
            secondsSinceLastUtterance: 20,
            recordingDuration: 300
        )

        XCTAssertEqual(MeetingAutoStopEvaluator.evaluate(snapshot), .keepRecording)
    }

    func testWeakEndWithoutFirstUtteranceDoesNotStopFromRecordingDuration() {
        let snapshot = makeSnapshot(
            lifecycleSignal: .weakEndSignal,
            cameraActive: false,
            secondsSinceLastUtterance: nil,
            recordingDuration: MeetingAutoStopEvaluator.speechInactivityGrace + 30
        )

        XCTAssertEqual(MeetingAutoStopEvaluator.evaluate(snapshot), .keepRecording)
    }

    func testCameraActivityCancelsWeakEndStop() {
        let snapshot = makeSnapshot(
            lifecycleSignal: .weakEndSignal,
            cameraActive: true,
            secondsSinceLastUtterance: 180,
            recordingDuration: 300
        )

        XCTAssertEqual(MeetingAutoStopEvaluator.evaluate(snapshot), .keepRecording)
    }

    func testCalendarPastEndWithoutFirstUtteranceDoesNotStopFromRecordingDuration() {
        let snapshot = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            secondsSinceLastUtterance: nil,
            recordingDuration: MeetingAutoStopEvaluator.speechInactivityGrace + 30,
            calendarPastEndGrace: true
        )

        XCTAssertEqual(MeetingAutoStopEvaluator.evaluate(snapshot), .keepRecording)
    }

    func testCalendarPastEndCanEnterPendingStopFromAmbiguousLifecycle() {
        let snapshot = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            secondsSinceLastUtterance: 180,
            recordingDuration: 300,
            calendarPastEndGrace: true
        )

        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(snapshot),
            .pendingStop(.calendarInactivity)
        )
    }

    func testAmbiguousLifecycleWithReleasedMicAndSilentCallEntersPendingStop() {
        let snapshot = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: MeetingAutoStopEvaluator.silentCallSpeechGrace + 1,
            recordingDuration: 300,
            trackedAppHoldingMic: false
        )

        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(snapshot),
            .pendingStop(.weakLifecycleInactivity)
        )
    }

    func testUniversalContinuousSilenceFailsafeTriggersCountdownAndStop() {
        let now = Date(timeIntervalSince1970: 1_000)
        let threshold = MeetingAutoStopEvaluator.continuousSilenceThreshold
        let grace = MeetingAutoStopEvaluator.continuousSilenceGrace
        let pendingSnapshot = makeSnapshot(
            lifecycleSignal: .active(meeting()),
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: threshold + 5,
            recordingDuration: threshold + 100,
            now: now,
            continuousSilenceSeconds: threshold + 5
        )
        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(pendingSnapshot),
            .pendingStop(.continuousSilence)
        )

        let stopSnapshot = makeSnapshot(
            lifecycleSignal: .active(meeting()),
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: threshold + grace + 5,
            recordingDuration: threshold + grace + 100,
            pendingStopStartedAt: now.addingTimeInterval(-grace),
            now: now,
            continuousSilenceSeconds: threshold + grace + 5
        )
        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(stopSnapshot),
            .stop(.continuousSilence)
        )
    }

    func testWaitingRoomSilenceOfFourMinutesKeepsRecording() {
        let snapshot = makeSnapshot(
            lifecycleSignal: .active(meeting()),
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: 240,
            recordingDuration: 300,
            continuousSilenceSeconds: 240
        )

        XCTAssertEqual(MeetingAutoStopEvaluator.evaluate(snapshot), .keepRecording)
    }

    func testSmartV2StopsOnTrackedAppAudioEndedEvenWhenOtherSystemAudioPlays() {
        let now = Date(timeIntervalSince1970: 1_000)
        let pendingSnapshot = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            // Spotify/YouTube playing on global system audio while Zoom ended:
            systemAudioSilent: false,
            secondsSinceLastUtterance: MeetingAutoStopEvaluator.smartAudioDropSpeechGrace + 5,
            recordingDuration: 300,
            now: now,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: false,
            sustainedSilenceSeconds: 40,
            smartAutoStopEnabled: true
        )
        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(pendingSnapshot),
            .pendingStop(.trackedAppAudioEnded)
        )

        let stopSnapshot = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            systemAudioSilent: false,
            secondsSinceLastUtterance: MeetingAutoStopEvaluator.smartAudioDropSpeechGrace + 35,
            recordingDuration: 330,
            pendingStopStartedAt: now.addingTimeInterval(-MeetingAutoStopEvaluator.pendingStopGrace),
            now: now,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: false,
            sustainedSilenceSeconds: 70,
            smartAutoStopEnabled: true
        )
        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(stopSnapshot),
            .stop(.trackedAppAudioEnded)
        )
    }

    func testSmartV2NeverStopsWhileTrackedAppHoldsMicOrProducesOutput() {
        let presenterSnapshot = makeSnapshot(
            lifecycleSignal: .weakEndSignal,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: 5,
            recordingDuration: 300,
            trackedAppHoldingMic: true,
            trackedAppProducingOutput: false,
            sustainedSilenceSeconds: 2,
            smartAutoStopEnabled: true
        )
        XCTAssertEqual(MeetingAutoStopEvaluator.evaluate(presenterSnapshot), .keepRecording)

        let listenerOutputSnapshot = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: 90,
            recordingDuration: 300,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: true,
            sustainedSilenceSeconds: 10,
            smartAutoStopEnabled: true
        )
        XCTAssertEqual(MeetingAutoStopEvaluator.evaluate(listenerOutputSnapshot), .keepRecording)
    }

    func testSmartV2RoomModeIgnoresAppAudioAndOnlyUses15MinFailsafe() {
        let earlyRoom = makeSnapshot(
            lifecycleSignal: .weakEndSignal,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: 120,
            recordingDuration: 200,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: false,
            sustainedSilenceSeconds: 120,
            isRoomMode: true,
            smartAutoStopEnabled: true
        )
        XCTAssertEqual(MeetingAutoStopEvaluator.evaluate(earlyRoom), .keepRecording)

        let quietRoom = makeSnapshot(
            lifecycleSignal: .weakEndSignal,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: MeetingAutoStopEvaluator.continuousSilenceThreshold + 10,
            recordingDuration: MeetingAutoStopEvaluator.continuousSilenceThreshold + 20,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: false,
            sustainedSilenceSeconds: MeetingAutoStopEvaluator.continuousSilenceThreshold + 10,
            isRoomMode: true,
            smartAutoStopEnabled: true
        )
        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(quietRoom),
            .pendingStop(.continuousSilence)
        )
    }

    func testSmartV2UsesSustainedSilenceOverRawBlip() {
        // A short notification ding reset `continuousSilenceSeconds` to 2s, while
        // `sustainedSilenceSeconds` stayed past the 15-minute threshold.
        let snapshot = makeSnapshot(
            lifecycleSignal: .active(meeting()),
            cameraActive: false,
            systemAudioSilent: false,
            secondsSinceLastUtterance: MeetingAutoStopEvaluator.continuousSilenceThreshold + 5,
            recordingDuration: MeetingAutoStopEvaluator.continuousSilenceThreshold + 30,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: false,
            continuousSilenceSeconds: 2,
            sustainedSilenceSeconds: MeetingAutoStopEvaluator.continuousSilenceThreshold + 5,
            smartAutoStopEnabled: true
        )

        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(snapshot),
            .pendingStop(.continuousSilence)
        )
    }

    func testShadowTrackerDetectsFalsePositiveWhenSpeechResumesAfterWouldStop() {
        let start = Date(timeIntervalSince1970: 1_000)
        var tracker = MeetingAutoStopShadowTracker()
        tracker.reset(sessionID: UUID(), isRoomMode: false)

        let dropSnapshot = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            systemAudioSilent: false,
            secondsSinceLastUtterance: 35,
            recordingDuration: 300,
            now: start,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: false,
            sustainedSilenceSeconds: 35
        )
        tracker.evaluate(snapshot: dropSnapshot, appName: "Zoom", now: start)

        let wouldStopTime = start.addingTimeInterval(MeetingAutoStopEvaluator.pendingStopGrace + 1)
        let expiredSnapshot = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            systemAudioSilent: false,
            secondsSinceLastUtterance: 66,
            recordingDuration: 331,
            now: wouldStopTime,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: false,
            sustainedSilenceSeconds: 66
        )
        tracker.evaluate(snapshot: expiredSnapshot, appName: "Zoom", now: wouldStopTime)

        tracker.recordSpeechActivity(at: wouldStopTime.addingTimeInterval(15))
        let summary = tracker.finalize(
            stoppedAt: wouldStopTime.addingTimeInterval(60),
            recordingDuration: 391,
            fallbackAppName: "Zoom",
            actualStopWasAuto: false
        )

        XCTAssertTrue(summary.wouldHaveStopped)
        XCTAssertEqual(summary.wouldStopReason, MeetingAutoStopEvaluator.StopReason.trackedAppAudioEnded.rawValue)
        XCTAssertTrue(summary.speechAfterWouldStop)
        XCTAssertEqual(summary.speechEventsAfterWouldStop, 1)
        XCTAssertEqual(summary.leadTimeSeconds, 60)
    }

    func testShadowTrackerCapturesLeadTimeOnCleanEnd() {
        let start = Date(timeIntervalSince1970: 2_000)
        var tracker = MeetingAutoStopShadowTracker()
        tracker.reset(sessionID: UUID(), isRoomMode: false)

        let dropSnapshot = makeSnapshot(
            lifecycleSignal: .strongEndSignal,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: 10,
            recordingDuration: 600,
            now: start
        )
        tracker.evaluate(snapshot: dropSnapshot, appName: "Google Meet", now: start)

        let wouldStopTime = start.addingTimeInterval(MeetingAutoStopEvaluator.strongPendingStopGrace)
        let expiredSnapshot = makeSnapshot(
            lifecycleSignal: .strongEndSignal,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: 25,
            recordingDuration: 615,
            now: wouldStopTime
        )
        tracker.evaluate(snapshot: expiredSnapshot, appName: "Google Meet", now: wouldStopTime)

        let summary = tracker.finalize(
            stoppedAt: wouldStopTime.addingTimeInterval(45),
            recordingDuration: 660,
            fallbackAppName: "Google Meet",
            actualStopWasAuto: false
        )

        XCTAssertTrue(summary.wouldHaveStopped)
        XCTAssertEqual(summary.wouldStopReason, MeetingAutoStopEvaluator.StopReason.strongLifecycleEnd.rawValue)
        XCTAssertFalse(summary.speechAfterWouldStop)
        XCTAssertEqual(summary.leadTimeSeconds, 45)
    }

    func testSmartV2StopsWhenUnrelatedSystemAudioProducesUtterances() {
        let now = Date(timeIntervalSince1970: 2_000)
        // YouTube/podcast playing causes `secondsSinceLastUtterance` to stay at 2s, while the
        // user's mic has been silent for 35s and the tracked meeting app released mic + output.
        let snapshot = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            systemAudioSilent: false,
            secondsSinceLastUtterance: 2,
            secondsSinceLastMicUtterance: 35,
            recordingDuration: 300,
            now: now,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: false,
            sustainedSilenceSeconds: 2,
            sustainedMicSilenceSeconds: 35,
            smartAutoStopEnabled: true
        )
        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(snapshot),
            .pendingStop(.trackedAppAudioEnded)
        )

        let stopSnapshot = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            systemAudioSilent: false,
            secondsSinceLastUtterance: 1,
            secondsSinceLastMicUtterance: 65,
            recordingDuration: 330,
            pendingStopStartedAt: now.addingTimeInterval(-MeetingAutoStopEvaluator.pendingStopGrace),
            now: now,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: false,
            sustainedSilenceSeconds: 1,
            sustainedMicSilenceSeconds: 65,
            smartAutoStopEnabled: true
        )
        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(stopSnapshot),
            .stop(.trackedAppAudioEnded)
        )
    }

    func testShadowTrackerFailsafeOnlyIgnoresWeakInactivityOnManualRecording() {
        let sessionID = UUID()
        var tracker = MeetingAutoStopShadowTracker()
        tracker.reset(sessionID: sessionID, isRoomMode: false)

        let start = Date(timeIntervalSince1970: 5_000)
        // Manual recording with no tracked app looks `.ambiguous` to the 6s monitor tick.
        // `failsafeOnly: true` must NOT arm `weak_lifecycle_inactivity` after 30s.
        let tick1 = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: 25,
            recordingDuration: 120,
            now: start,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: nil,
            continuousSilenceSeconds: 25,
            sustainedSilenceSeconds: 25
        )
        tracker.evaluate(snapshot: tick1, appName: nil, now: start, failsafeOnly: true)

        let tick2 = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: 70,
            recordingDuration: 165,
            now: start.addingTimeInterval(45),
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: nil,
            continuousSilenceSeconds: 70,
            sustainedSilenceSeconds: 70
        )
        tracker.evaluate(
            snapshot: tick2,
            appName: nil,
            now: start.addingTimeInterval(45),
            failsafeOnly: true
        )

        let midSummary = tracker.finalize(
            stoppedAt: start.addingTimeInterval(90),
            recordingDuration: 210,
            fallbackAppName: nil,
            actualStopWasAuto: false
        )
        XCTAssertFalse(midSummary.wouldHaveStopped)
        XCTAssertEqual(midSummary.wouldStopReason, "none")

        // Reaching 900s + 60s failsafe on the monitor tick DOES record `continuous_silence`.
        let failsafeArmAt = start.addingTimeInterval(MeetingAutoStopEvaluator.continuousSilenceThreshold)
        let tickArm = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: MeetingAutoStopEvaluator.continuousSilenceThreshold + 5,
            recordingDuration: MeetingAutoStopEvaluator.continuousSilenceThreshold + 100,
            now: failsafeArmAt,
            trackedAppHoldingMic: false,
            continuousSilenceSeconds: MeetingAutoStopEvaluator.continuousSilenceThreshold + 5,
            sustainedSilenceSeconds: MeetingAutoStopEvaluator.continuousSilenceThreshold + 5
        )
        tracker.evaluate(snapshot: tickArm, appName: nil, now: failsafeArmAt, failsafeOnly: true)

        let failsafeStopAt = failsafeArmAt.addingTimeInterval(MeetingAutoStopEvaluator.continuousSilenceGrace)
        let tickStop = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: MeetingAutoStopEvaluator.continuousSilenceThreshold + MeetingAutoStopEvaluator.continuousSilenceGrace + 5,
            recordingDuration: MeetingAutoStopEvaluator.continuousSilenceThreshold + MeetingAutoStopEvaluator.continuousSilenceGrace + 100,
            now: failsafeStopAt,
            trackedAppHoldingMic: false,
            continuousSilenceSeconds: MeetingAutoStopEvaluator.continuousSilenceThreshold + MeetingAutoStopEvaluator.continuousSilenceGrace + 5,
            sustainedSilenceSeconds: MeetingAutoStopEvaluator.continuousSilenceThreshold + MeetingAutoStopEvaluator.continuousSilenceGrace + 5
        )
        tracker.evaluate(snapshot: tickStop, appName: nil, now: failsafeStopAt, failsafeOnly: true)

        let finalSummary = tracker.finalize(
            stoppedAt: failsafeStopAt.addingTimeInterval(15),
            recordingDuration: 1100,
            fallbackAppName: nil,
            actualStopWasAuto: false
        )
        XCTAssertTrue(finalSummary.wouldHaveStopped)
        XCTAssertEqual(finalSummary.wouldStopReason, MeetingAutoStopEvaluator.StopReason.continuousSilence.rawValue)
    }

    func testTrackedAppOutputStateGuardsWebKitFaceTimeAndUnobservedApps() {
        XCTAssertNil(
            MeetingContextDetector.trackedAppOutputState(
                for: "com.apple.Safari",
                supportsInspection: true,
                activeOutputBundleIDs: ["us.zoom.xos"],
                observedCanonicalAudioBundleIDs: ["com.apple.safari"]
            )
        )
        XCTAssertNil(
            MeetingContextDetector.trackedAppOutputState(
                for: "com.kagi.kagiMacOS",
                supportsInspection: true,
                activeOutputBundleIDs: [],
                observedCanonicalAudioBundleIDs: ["com.kagi.kagimacos"]
            )
        )
        XCTAssertNil(
            MeetingContextDetector.trackedAppOutputState(
                for: "com.apple.FaceTime",
                supportsInspection: true,
                activeOutputBundleIDs: [],
                observedCanonicalAudioBundleIDs: ["com.apple.facetime"]
            )
        )
        // Unobserved app must read `nil` rather than `false` when it was never seen in CoreAudio.
        XCTAssertNil(
            MeetingContextDetector.trackedAppOutputState(
                for: "us.zoom.xos",
                supportsInspection: true,
                activeOutputBundleIDs: [],
                observedCanonicalAudioBundleIDs: []
            )
        )
        XCTAssertEqual(
            MeetingContextDetector.trackedAppOutputState(
                for: "us.zoom.xos",
                supportsInspection: true,
                activeOutputBundleIDs: [],
                observedCanonicalAudioBundleIDs: ["us.zoom.xos"]
            ),
            false
        )
        XCTAssertEqual(
            MeetingContextDetector.trackedAppOutputState(
                for: "us.zoom.xos",
                supportsInspection: true,
                activeOutputBundleIDs: ["us.zoom.caphost"],
                observedCanonicalAudioBundleIDs: []
            ),
            true
        )
    }

    func testSmartV2AcceleratesStrongEndAndAudioDropAfterMutualFarewell() {
        let now = Date(timeIntervalSince1970: 1_000)

        let strongPending = makeSnapshot(
            lifecycleSignal: .strongEndSignal,
            recordingDuration: 60,
            pendingStopStartedAt: nil,
            now: now,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: false,
            smartAutoStopEnabled: true,
            hasMutualFarewell: true
        )
        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(strongPending),
            .pendingStop(.strongLifecycleEndWithFarewell)
        )
        XCTAssertEqual(
            MeetingAutoStopEvaluator.effectiveGrace(for: .strongLifecycleEndWithFarewell, snapshot: strongPending),
            2
        )

        let strongFired = makeSnapshot(
            lifecycleSignal: .strongEndSignal,
            recordingDuration: 60,
            pendingStopStartedAt: now.addingTimeInterval(-2.1),
            now: now,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: false,
            smartAutoStopEnabled: true,
            hasMutualFarewell: true
        )
        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(strongFired),
            .stop(.strongLifecycleEndWithFarewell)
        )

        let audioDropFarewell = makeSnapshot(
            lifecycleSignal: .ambiguous,
            cameraActive: false,
            systemAudioSilent: false,
            secondsSinceLastUtterance: 0.5,
            secondsSinceLastMicUtterance: 3.5,
            recordingDuration: 120,
            pendingStopStartedAt: now.addingTimeInterval(-5.1),
            now: now,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: false,
            sustainedMicSilenceSeconds: 3.5,
            smartAutoStopEnabled: true,
            hasMutualFarewell: true
        )
        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(audioDropFarewell),
            .stop(.trackedAppAudioEndedWithFarewell)
        )
    }

    func testSmartV2VetoesDeviceSwitchHoldsNetworkOrGlitchAndDetectsAloneInCall() {
        let now = Date(timeIntervalSince1970: 1_000)

        let headsetSwap = makeSnapshot(
            lifecycleSignal: .weakEndSignal,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: 40,
            secondsSinceLastMicUtterance: 40,
            recordingDuration: 120,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: false,
            sustainedMicSilenceSeconds: 40,
            smartAutoStopEnabled: true,
            recentAudioDeviceSwitch: true,
            hasMutualFarewell: true
        )
        XCTAssertEqual(MeetingAutoStopEvaluator.evaluate(headsetSwap), .keepRecording)

        let networkDropStrong = makeSnapshot(
            lifecycleSignal: .strongEndSignal,
            recordingDuration: 120,
            pendingStopStartedAt: now.addingTimeInterval(-20),
            now: now,
            trackedAppHoldingMic: false,
            trackedAppProducingOutput: false,
            smartAutoStopEnabled: true,
            recentNetworkDrop: true,
            hasMutualFarewell: true
        )
        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(networkDropStrong),
            .pendingStop(.strongLifecycleEnd)
        )
        XCTAssertEqual(
            MeetingAutoStopEvaluator.effectiveGrace(for: .strongLifecycleEnd, snapshot: networkDropStrong),
            60
        )

        let aloneInCallSnapshot = makeSnapshot(
            lifecycleSignal: .active(meeting()),
            cameraActive: false,
            systemAudioSilent: false,
            secondsSinceLastMicUtterance: 21,
            recordingDuration: 180,
            pendingStopStartedAt: now.addingTimeInterval(-21),
            now: now,
            trackedAppHoldingMic: true,
            trackedAppProducingOutput: false,
            smartAutoStopEnabled: true,
            aloneInCall: true
        )
        XCTAssertEqual(
            MeetingAutoStopEvaluator.evaluate(aloneInCallSnapshot),
            .stop(.aloneInCall)
        )
    }

    private func makeSnapshot(
        lifecycleSignal: MeetingContextDetector.LifecycleSignal,
        cameraActive: Bool = false,
        systemAudioSilent: Bool = false,
        secondsSinceLastUtterance: TimeInterval? = nil,
        secondsSinceLastMicUtterance: TimeInterval? = nil,
        recordingDuration: TimeInterval = 0,
        calendarPastEndGrace: Bool = false,
        pendingStopStartedAt: Date? = nil,
        now: Date = Date(timeIntervalSince1970: 1_000),
        trackedAppHoldingMic: Bool = true,
        trackedAppProducingOutput: Bool? = nil,
        continuousSilenceSeconds: TimeInterval? = nil,
        sustainedSilenceSeconds: TimeInterval? = nil,
        sustainedMicSilenceSeconds: TimeInterval? = nil,
        isRoomMode: Bool = false,
        smartAutoStopEnabled: Bool = false,
        recentAudioDeviceSwitch: Bool = false,
        recentNetworkDrop: Bool = false,
        hasMutualFarewell: Bool = false,
        hasGlitchVeto: Bool = false,
        aloneInCall: Bool = false
    ) -> MeetingAutoStopEvaluator.Snapshot {
        MeetingAutoStopEvaluator.Snapshot(
            lifecycleSignal: lifecycleSignal,
            cameraActive: cameraActive,
            systemAudioSilent: systemAudioSilent,
            secondsSinceLastUtterance: secondsSinceLastUtterance,
            secondsSinceLastMicUtterance: secondsSinceLastMicUtterance,
            recordingDuration: recordingDuration,
            calendarPastEndGrace: calendarPastEndGrace,
            pendingStopStartedAt: pendingStopStartedAt,
            now: now,
            trackedAppHoldingMic: trackedAppHoldingMic,
            trackedAppProducingOutput: trackedAppProducingOutput,
            continuousSilenceSeconds: continuousSilenceSeconds,
            sustainedSilenceSeconds: sustainedSilenceSeconds,
            sustainedMicSilenceSeconds: sustainedMicSilenceSeconds,
            isRoomMode: isRoomMode,
            smartAutoStopEnabled: smartAutoStopEnabled,
            recentAudioDeviceSwitch: recentAudioDeviceSwitch,
            recentNetworkDrop: recentNetworkDrop,
            hasMutualFarewell: hasMutualFarewell,
            hasGlitchVeto: hasGlitchVeto,
            aloneInCall: aloneInCall
        )
    }

    private func meeting() -> MeetingContextDetector.DetectedMeeting {
        MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Weekly sync",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )
    }
}
