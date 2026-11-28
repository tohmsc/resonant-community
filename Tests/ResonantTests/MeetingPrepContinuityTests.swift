import Foundation
import XCTest
@testable import Resonant

final class MeetingPrepContinuityTests: XCTestCase {

    @MainActor
    func testMatchingPrepEntryMatchesCalendarPrepNoteAndIgnoresCompletedOrActiveEntries() {
        let prepID = UUID()
        let activeID = UUID()
        let completedID = UUID()

        let prep = MeetingEntry(
            id: prepID,
            startedAt: Date(timeIntervalSince1970: 2_000),
            customTitle: "Product Sync Prep",
            wordCount: 0,
            userNotes: "- Check launch blocker",
            calendarEventID: "cal-123",
            recordingOriginRaw: MeetingRecordingOrigin.manualNotes.rawValue,
            templateID: "weekly_team_sync",
            folderID: "engineering",
            isPinned: true
        )
        let activeSameCalendar = MeetingEntry(
            id: activeID,
            startedAt: Date(timeIntervalSince1970: 2_100),
            wordCount: 0,
            activeJSONLPath: "meetings-active/in-flight.jsonl",
            calendarEventID: "cal-123",
            recordingOriginRaw: MeetingRecordingOrigin.automatic.rawValue
        )
        let completedWithTranscript = MeetingEntry(
            id: completedID,
            startedAt: Date(timeIntervalSince1970: 1_500),
            wordCount: 450,
            calendarEventID: "cal-456",
            recordingOriginRaw: MeetingRecordingOrigin.automatic.rawValue
        )

        let matched = AppState.matchingPrepEntry(
            in: [activeSameCalendar, prep, completedWithTranscript],
            calendarEventID: "cal-123",
            explicitEntryID: nil
        )
        XCTAssertEqual(matched?.id, prepID)
        XCTAssertEqual(matched?.userNotes, "- Check launch blocker")
        XCTAssertEqual(matched?.templateID, "weekly_team_sync")
        XCTAssertEqual(matched?.folderID, "engineering")
        XCTAssertEqual(matched?.pinned, true)

        // Completed entry with transcript words (> 0) should not match by calendar ID alone
        XCTAssertNil(AppState.matchingPrepEntry(
            in: [completedWithTranscript],
            calendarEventID: "cal-456",
            explicitEntryID: nil
        ))

        // Explicit ID matches direct prep note as long as it is not actively recording
        let directMatch = AppState.matchingPrepEntry(
            in: [prep, activeSameCalendar],
            calendarEventID: nil,
            explicitEntryID: prepID
        )
        XCTAssertEqual(directMatch?.id, prepID)

        // Active entry must never be matched even via explicitEntryID
        XCTAssertNil(AppState.matchingPrepEntry(
            in: [activeSameCalendar],
            calendarEventID: nil,
            explicitEntryID: activeID
        ))
    }

    @MainActor
    func testRecurringSeriesPrepMatchingRequiresSameOccurrenceAndStillAllowsExplicitEntryID() {
        let lastMonday = Date(timeIntervalSince1970: 1_700_000_000)
        let thisMonday = lastMonday.addingTimeInterval(7 * 24 * 60 * 60)

        let lastMondayPrep = MeetingEntry(
            id: UUID(),
            startedAt: lastMonday,
            customTitle: "Last Monday Prep",
            wordCount: 0,
            userNotes: "- Old agenda item",
            calendarEventID: "weekly-sync",
            scheduledStartAt: lastMonday,
            recordingOriginRaw: MeetingRecordingOrigin.manualNotes.rawValue
        )

        // Recording a later occurrence without its own prep must not match an earlier occurrence
        XCTAssertNil(AppState.matchingPrepEntry(
            in: [lastMondayPrep],
            calendarEventID: "weekly-sync",
            scheduledStartAt: thisMonday,
            explicitEntryID: nil
        ))

        // A series-only lookup without scheduledStartAt must not consume a scheduled occurrence's prep
        XCTAssertNil(AppState.matchingPrepEntry(
            in: [lastMondayPrep],
            calendarEventID: "weekly-sync",
            scheduledStartAt: nil,
            explicitEntryID: nil
        ))

        let thisMondayPrep = MeetingEntry(
            id: UUID(),
            startedAt: thisMonday,
            customTitle: "This Monday Prep",
            wordCount: 0,
            userNotes: "- Current agenda item",
            calendarEventID: "weekly-sync",
            scheduledStartAt: thisMonday,
            recordingOriginRaw: MeetingRecordingOrigin.manualNotes.rawValue
        )

        let matched = AppState.matchingPrepEntry(
            in: [lastMondayPrep, thisMondayPrep],
            calendarEventID: "weekly-sync",
            scheduledStartAt: thisMonday,
            explicitEntryID: nil
        )
        XCTAssertEqual(matched?.id, thisMondayPrep.id)

        // Explicit prep UUID still matches directly regardless of scheduledStartAt
        let directMatch = AppState.matchingPrepEntry(
            in: [lastMondayPrep, thisMondayPrep],
            calendarEventID: "weekly-sync",
            scheduledStartAt: thisMonday,
            explicitEntryID: lastMondayPrep.id
        )
        XCTAssertEqual(directMatch?.id, lastMondayPrep.id)

        // Occurrence tolerance helper accepts minor in-place reschedules (<= 15 min) and rejects other weeks
        XCTAssertTrue(AppState.matchesScheduledOccurrence(
            candidateScheduledStartAt: lastMonday,
            candidateStartedAt: lastMonday,
            targetScheduledStartAt: lastMonday.addingTimeInterval(10 * 60)
        ))
        XCTAssertFalse(AppState.matchesScheduledOccurrence(
            candidateScheduledStartAt: lastMonday,
            candidateStartedAt: lastMonday,
            targetScheduledStartAt: thisMonday
        ))
    }

    @MainActor
    func testPrepSeedAndNotepadInitializationPreservePostMeetingAdditions() {
        let postOnlyPrep = MeetingEntry(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 3_000),
            customTitle: "Legal Check-In",
            wordCount: 0,
            userNotes: nil,
            postMeetingNotes: "Follow up with legal",
            calendarEventID: "cal-post-only",
            recordingOriginRaw: MeetingRecordingOrigin.manualNotes.rawValue
        )

        let postOnlySeed = AppState.prepSeed(from: postOnlyPrep)
        XCTAssertEqual(postOnlySeed.userNotes, "")
        XCTAssertEqual(postOnlySeed.postMeetingNotes, "Follow up with legal")

        let manager = MeetingRecorderManager()
        manager.seedNotepadForSessionStart(
            initialLiveNotes: postOnlySeed.userNotes,
            initialPostMeetingNotes: postOnlySeed.postMeetingNotes
        )
        XCTAssertEqual(manager.notepad.liveNotes, "")
        XCTAssertEqual(manager.notepad.postMeetingNotes, "Follow up with legal")

        let bothFieldsPrep = MeetingEntry(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 4_000),
            wordCount: 0,
            userNotes: "- Pre-read question",
            postMeetingNotes: "Action: email recap",
            recordingOriginRaw: MeetingRecordingOrigin.manualNotes.rawValue
        )
        let bothSeed = AppState.prepSeed(from: bothFieldsPrep)
        manager.seedNotepadForSessionStart(
            initialLiveNotes: bothSeed.userNotes,
            initialPostMeetingNotes: bothSeed.postMeetingNotes
        )
        XCTAssertEqual(manager.notepad.liveNotes, "- Pre-read question")
        XCTAssertEqual(manager.notepad.postMeetingNotes, "Action: email recap")
    }

    @MainActor
    func testResolvedRecordingTitlePrefersRenamedPrepNoteAndPreservesAcrossApplyCaptureContext() {
        let renamedTitle = AppState.resolvedRecordingTitle(
            prepCustomTitle: "Q4 Launch Review",
            suggestedTitle: "Weekly Sync",
            captureContextTitle: "Weekly Sync"
        )
        XCTAssertEqual(renamedTitle, "Q4 Launch Review")

        XCTAssertEqual(
            AppState.resolvedRecordingTitle(
                prepCustomTitle: "   \n ",
                suggestedTitle: "Suggested Title",
                captureContextTitle: "Calendar Title"
            ),
            "Suggested Title"
        )
        XCTAssertEqual(
            AppState.resolvedRecordingTitle(
                prepCustomTitle: nil,
                suggestedTitle: nil,
                captureContextTitle: "Calendar Title"
            ),
            "Calendar Title"
        )

        let entry = MeetingEntry(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 5_000),
            customTitle: "Q4 Launch Review",
            wordCount: 0,
            calendarEventID: "weekly-sync",
            recordingOriginRaw: MeetingRecordingOrigin.manualNotes.rawValue
        )
        let resolvedContext = MeetingCaptureContext(
            calendarEventID: "weekly-sync",
            scheduledStartAt: nil,
            scheduledEndAt: nil,
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: nil,
            calendarName: nil,
            title: renamedTitle,
            recordingOrigin: .manual
        )
        entry.applyCaptureContext(resolvedContext)
        XCTAssertEqual(entry.customTitle, "Q4 Launch Review")
    }
}
