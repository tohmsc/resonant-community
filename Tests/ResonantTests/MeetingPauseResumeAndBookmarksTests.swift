import Foundation
import XCTest
@testable import Resonant

final class MeetingPauseResumeAndBookmarksTests: XCTestCase {

    @MainActor
    func testLiveAudioMeterUpdatesZerosWhenPausedAndScalesPollingWithSystemLoad() {
        let meter = MeetingLiveAudioMeter()
        XCTAssertFalse(meter.isPaused)
        XCTAssertEqual(meter.barLevels.count, MeetingLiveAudioMeter.barCount)
        XCTAssertTrue(meter.barLevels.allSatisfy { $0 == 0 })

        meter.update(micLevel: 0.12, systemLevel: 0.04)
        XCTAssertGreaterThan(meter.micLevel, 0.1)
        XCTAssertGreaterThan(meter.barLevels.last ?? 0, 0)

        meter.setPaused(true)
        XCTAssertTrue(meter.isPaused)
        XCTAssertEqual(meter.micLevel, 0)
        XCTAssertEqual(meter.systemLevel, 0)
        XCTAssertTrue(meter.barLevels.allSatisfy { $0 == 0 })

        // Updates while paused remain muted until resumed.
        meter.update(micLevel: 0.5, systemLevel: 0.4)
        XCTAssertEqual(meter.micLevel, 0)
        XCTAssertTrue(meter.barLevels.allSatisfy { $0 == 0 })

        meter.setPaused(false)
        meter.update(micLevel: 0.18, systemLevel: 0.0)
        XCTAssertGreaterThan(meter.barLevels.last ?? 0, 0)

        XCTAssertLessThan(
            MeetingLiveAudioMeter.pollingInterval(for: .nominal),
            MeetingLiveAudioMeter.pollingInterval(for: .constrained)
        )
        XCTAssertLessThan(
            MeetingLiveAudioMeter.pollingInterval(for: .constrained),
            MeetingLiveAudioMeter.pollingInterval(for: .critical)
        )
    }

    @MainActor
    func testIdleRecorderManagerGuardsPauseResumeAndBookmarksSafely() {
        let manager = MeetingRecorderManager()
        XCTAssertFalse(manager.isRecording)
        XCTAssertFalse(manager.isPaused)
        XCTAssertEqual(manager.effectiveRecordingElapsed(), 0)

        // Should safely no-op when not recording
        manager.pauseSession()
        XCTAssertFalse(manager.isPaused)
        manager.resumeSession()
        XCTAssertNil(manager.addBookmark(label: "Should not record"))
        XCTAssertTrue(manager.notepad.bookmarks.isEmpty)
    }

    func testMeetingBookmarkFormattingAndClamping() {
        let early = MeetingBookmark(timestampSeconds: -4, label: "Negative clamped")
        XCTAssertEqual(early.timestampSeconds, 0)
        XCTAssertEqual(early.formattedTimestamp, "0:00")

        let mid = MeetingBookmark(timestampSeconds: 125, label: "Pricing change")
        XCTAssertEqual(mid.formattedTimestamp, "2:05")
    }

    func testAutoStopEvaluatorHoldsRecordingWhilePausedExceptStrongEnd() {
        let now = Date(timeIntervalSince1970: 1_700_005_000)

        let pausedWeakEnd = MeetingAutoStopEvaluator.Snapshot(
            lifecycleSignal: .weakEndSignal,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: 300,
            recordingDuration: 600,
            calendarPastEndGrace: true,
            pendingStopStartedAt: now.addingTimeInterval(-30),
            now: now,
            isPaused: true
        )
        XCTAssertEqual(MeetingAutoStopEvaluator.evaluate(pausedWeakEnd), .keepRecording)

        let pausedStrongEnd = MeetingAutoStopEvaluator.Snapshot(
            lifecycleSignal: .strongEndSignal,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: 300,
            recordingDuration: 600,
            calendarPastEndGrace: true,
            pendingStopStartedAt: now.addingTimeInterval(-(MeetingAutoStopEvaluator.strongPendingStopGrace - 5)),
            now: now,
            isPaused: true
        )
        // Closing the call while paused still ends it, after the rejoin buffer.
        XCTAssertEqual(MeetingAutoStopEvaluator.evaluate(pausedStrongEnd), .pendingStop(.strongLifecycleEnd))

        let pausedStrongEndAfterBuffer = MeetingAutoStopEvaluator.Snapshot(
            lifecycleSignal: .strongEndSignal,
            cameraActive: false,
            systemAudioSilent: true,
            secondsSinceLastUtterance: 300,
            recordingDuration: 600,
            calendarPastEndGrace: true,
            pendingStopStartedAt: now.addingTimeInterval(-MeetingAutoStopEvaluator.strongPendingStopGrace),
            now: now,
            isPaused: true
        )
        XCTAssertEqual(MeetingAutoStopEvaluator.evaluate(pausedStrongEndAfterBuffer), .stop(.strongLifecycleEnd))
    }
}
