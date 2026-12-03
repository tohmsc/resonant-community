import Foundation
import XCTest
@testable import Resonant

final class MeetingTimelineTests: XCTestCase {

    func testBuildIncludesActiveCalendarBoundRecording() {
        let startDate = Date(timeIntervalSince1970: 1_700_000_000)
        let endDate = startDate.addingTimeInterval(1_800)
        let event = MeetingCalendarEvent(
            id: "evt_123",
            title: "Customer sync",
            startDate: startDate,
            endDate: endDate,
            organizerName: "Ada",
            attendeeNames: ["Ada", "Grace"],
            attendeeEmails: ["ada@example.com"],
            conferencingURL: "https://meet.proton.me/room",
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: false
        )
        let entry = MeetingEntry(
            id: UUID(uuidString: "B7A474DA-3DD1-4672-9996-5C9D3741B113")!,
            startedAt: startDate,
            detectedApp: "Zoom",
            customTitle: "Customer sync",
            durationSeconds: 600,
            wordCount: 120,
            activeJSONLPath: "meetings-active/session.jsonl"
        )
        entry.calendarEventID = event.id
        let activeSession = MeetingSessionInfo(
            id: entry.id,
            startedAt: startDate,
            detectedApp: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            suggestedTitle: event.title,
            captureContext: event.captureContext(origin: .automatic),
            captureMode: .onlineCall,
            transcriptionBackendAtStart: "parakeet",
            jsonlRelativePath: "meetings-active/session.jsonl",
            jsonlURL: URL(fileURLWithPath: "/tmp/session.jsonl")
        )

        let items = MeetingTimelineBuilder.build(
            calendarEvents: [event],
            meetings: [entry],
            activeSession: activeSession,
            hiddenCalendarEventIDs: [],
            ignoredCalendarEventIDs: [],
            now: startDate.addingTimeInterval(300)
        )

        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].id, "event:\(event.occurrenceKey)")
        XCTAssertEqual(items[0].status, .recording)
        XCTAssertEqual(items[0].section, .now)
        XCTAssertEqual(items[0].meeting?.id, entry.id)
        XCTAssertTrue(items[0].isBoundToActiveRecording)
    }

    func testBuildIncludesAdHocManualNotesMeetingInRecordedSection() {
        let startedAt = Date(timeIntervalSince1970: 1_700_010_000)
        let entry = MeetingEntry(
            id: UUID(uuidString: "1A0D6DF6-4A17-4EF6-9136-2E5D92BF9D06")!,
            startedAt: startedAt,
            endedAt: startedAt,
            customTitle: "Offline capture",
            durationSeconds: 0,
            wordCount: 0
        )
        entry.applyCaptureContext(.adHoc(title: "Offline capture", recordingOrigin: .manualNotes))
        entry.userNotes = "Talked through launch blockers."

        let items = MeetingTimelineBuilder.build(
            calendarEvents: [],
            meetings: [entry],
            activeSession: nil,
            hiddenCalendarEventIDs: [],
            ignoredCalendarEventIDs: [],
            now: startedAt.addingTimeInterval(60)
        )

        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].id, "meeting:\(entry.id.uuidString)")
        XCTAssertEqual(items[0].section, .recorded)
        XCTAssertEqual(items[0].status, .recorded)
        XCTAssertEqual(items[0].meeting?.displayTitle, "Offline capture")
        XCTAssertNil(items[0].calendarEvent)
    }

    func testMeetingBackedItemsExposePersistedConferencingURL() {
        let startedAt = Date(timeIntervalSince1970: 1_700_020_000)
        let entry = MeetingEntry(
            id: UUID(uuidString: "56F3DB54-5F85-49D0-8983-CA448D19A72F")!,
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(600),
            customTitle: "Imported browser meeting",
            durationSeconds: 600,
            wordCount: 120
        )
        entry.conferencingURL = "https://meet.google.com/abc-defg-hij"

        let items = MeetingTimelineBuilder.build(
            calendarEvents: [],
            meetings: [entry],
            activeSession: nil,
            hiddenCalendarEventIDs: [],
            ignoredCalendarEventIDs: [],
            now: startedAt.addingTimeInterval(900)
        )

        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].conferencingURL, entry.conferencingURL)
        XCTAssertTrue(items[0].hasConferencingURL)
    }

    func testMeetingTimelineIndexMatchesDisplayTitleAppOrganizerAndAttendees() {
        let now = Date(timeIntervalSince1970: 1_700_030_000)
        let alphaEntry = MeetingEntry(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            startedAt: now,
            endedAt: now.addingTimeInterval(900),
            detectedApp: "Zoom",
            customTitle: "Roadmap Review",
            durationSeconds: 900,
            wordCount: 200,
            organizerName: "Ada Lovelace",
            attendeeNamesJSON: #"["Grace Hopper","Alan Turing"]"#
        )
        let betaEntry = MeetingEntry(
            id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
            startedAt: now.addingTimeInterval(-3_600),
            endedAt: now.addingTimeInterval(-2_700),
            detectedApp: "Google Meet",
            customTitle: "Design Critique",
            durationSeconds: 900,
            wordCount: 150,
            organizerName: "Katherine Johnson",
            attendeeNamesJSON: #"["Margaret Hamilton"]"#
        )

        let built = MeetingTimelineBuilder.build(
            calendarEvents: [],
            meetings: [alphaEntry, betaEntry],
            activeSession: nil,
            hiddenCalendarEventIDs: [],
            ignoredCalendarEventIDs: [],
            now: now
        )
        let index = MeetingTimelineIndex(items: built)

        XCTAssertEqual(index.filteredItems(matching: " ").count, 2)
        XCTAssertEqual(index.filteredItems(matching: "R").count, 2)
        XCTAssertEqual(index.filteredItems(matching: "  roadmap  ").map(\.meeting?.id), [alphaEntry.id])
        XCTAssertEqual(index.filteredItems(matching: "google meet").map(\.meeting?.id), [betaEntry.id])
        XCTAssertEqual(index.filteredItems(matching: "lovelace").map(\.meeting?.id), [alphaEntry.id])
        XCTAssertEqual(index.filteredItems(matching: "hamilton").map(\.meeting?.id), [betaEntry.id])
        XCTAssertEqual(index.itemsByID["meeting:\(alphaEntry.id.uuidString)"]?.meeting?.id, alphaEntry.id)
    }

    func testMeetingTimelineBuilderFallbackMatchesFirstMeetingByStartDateAndTitle() {
        let startedAt = Date(timeIntervalSince1970: 1_700_040_000)
        let endedAt = startedAt.addingTimeInterval(1_800)
        let first = MeetingEntry(
            id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
            startedAt: startedAt,
            endedAt: endedAt,
            customTitle: "Architecture Sync",
            durationSeconds: 1_800,
            wordCount: 300
        )
        let duplicate = MeetingEntry(
            id: UUID(uuidString: "44444444-4444-4444-4444-444444444444")!,
            startedAt: startedAt,
            endedAt: endedAt,
            customTitle: "Architecture Sync",
            durationSeconds: 1_800,
            wordCount: 300
        )
        let event = MeetingCalendarEvent(
            id: "evt_fallback",
            title: "Architecture Sync",
            startDate: startedAt,
            endDate: endedAt,
            organizerName: "Ada",
            attendeeNames: ["Ada"],
            attendeeEmails: ["ada@example.com"],
            conferencingURL: "https://meet.google.com/abc-defg-hij",
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: false
        )
        let activeSession = MeetingSessionInfo(
            id: UUID(),
            startedAt: startedAt,
            detectedApp: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            suggestedTitle: event.title,
            captureContext: event.captureContext(origin: .automatic),
            captureMode: .onlineCall,
            transcriptionBackendAtStart: "parakeet",
            jsonlRelativePath: "meetings-active/fallback.jsonl",
            jsonlURL: URL(fileURLWithPath: "/tmp/fallback.jsonl")
        )

        let items = MeetingTimelineBuilder.build(
            calendarEvents: [event],
            meetings: [first, duplicate],
            activeSession: activeSession,
            hiddenCalendarEventIDs: [],
            ignoredCalendarEventIDs: [],
            now: endedAt.addingTimeInterval(600)
        )

        let boundEventItem = items.first { $0.id == "event:\(event.occurrenceKey)" }
        XCTAssertEqual(boundEventItem?.status, .recording)
        XCTAssertEqual(boundEventItem?.meeting?.id, first.id)
        XCTAssertEqual(items.count, 3)
    }

    func testMeetingTimelinePresentationFiltersAndGroupsHistory() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2024, month: 6, day: 15, hour: 15))!

        let todayEntry = MeetingEntry(
            id: UUID(uuidString: "55555555-5555-5555-5555-555555555555")!,
            startedAt: now.addingTimeInterval(-3_600),
            endedAt: now.addingTimeInterval(-1_800),
            customTitle: "Today Sync",
            durationSeconds: 1_800,
            wordCount: 100
        )
        let earlierEntry = MeetingEntry(
            id: UUID(uuidString: "66666666-6666-6666-6666-666666666666")!,
            startedAt: now.addingTimeInterval(-3 * 86_400),
            endedAt: now.addingTimeInterval(-3 * 86_400 + 1_800),
            customTitle: "Yesterday Design",
            durationSeconds: 1_800,
            wordCount: 120
        )
        let olderEntry = MeetingEntry(
            id: UUID(uuidString: "77777777-7777-7777-7777-777777777777")!,
            startedAt: now.addingTimeInterval(-12 * 86_400),
            endedAt: now.addingTimeInterval(-12 * 86_400 + 1_800),
            customTitle: "Earlier Retro",
            durationSeconds: 1_800,
            wordCount: 140
        )

        let built = MeetingTimelineBuilder.build(
            calendarEvents: [],
            meetings: [todayEntry, earlierEntry, olderEntry],
            activeSession: nil,
            hiddenCalendarEventIDs: [],
            ignoredCalendarEventIDs: [],
            now: now
        )
        let index = MeetingTimelineIndex(items: built)

        let unfiltered = MeetingTimelinePresentation.compute(
            from: index,
            searchText: "y",
            historyDisplayLimit: 1,
            now: now,
            calendar: calendar
        )
        XCTAssertFalse(unfiltered.isSearchActive)
        XCTAssertEqual(unfiltered.todayHeroItems.map(\.meeting?.id), [todayEntry.id])
        XCTAssertEqual(unfiltered.historyItems.map(\.meeting?.id), [earlierEntry.id, olderEntry.id])
        XCTAssertTrue(unfiltered.hasMoreHistory)
        XCTAssertEqual(unfiltered.historyGroups.flatMap(\.items).count, 1)

        let searched = MeetingTimelinePresentation.compute(
            from: index,
            searchText: "retro",
            historyDisplayLimit: 1,
            now: now,
            calendar: calendar
        )
        XCTAssertTrue(searched.isSearchActive)
        XCTAssertTrue(searched.todayHeroItems.isEmpty)
        XCTAssertEqual(searched.historyItems.map(\.meeting?.id), [olderEntry.id])
        XCTAssertFalse(searched.hasMoreHistory)
        XCTAssertEqual(searched.historyGroups.count, 1)
    }

    func testExistingLinkedMeetingDistinguishesRecurringOccurrences() {
        let lastWeekStart = Date(timeIntervalSince1970: 1_700_000_000)
        let thisWeekStart = lastWeekStart.addingTimeInterval(7 * 86_400)

        let lastWeekMeeting = MeetingEntry(
            id: UUID(uuidString: "88888888-8888-8888-8888-888888888888")!,
            startedAt: lastWeekStart,
            endedAt: lastWeekStart.addingTimeInterval(1_800),
            customTitle: "Weekly Standup",
            durationSeconds: 1_800,
            wordCount: 120,
            calendarEventID: "evt_weekly"
        )
        let recurringThisWeek = MeetingCalendarEvent(
            id: "evt_weekly",
            title: "Weekly Standup",
            startDate: thisWeekStart,
            endDate: thisWeekStart.addingTimeInterval(1_800),
            organizerName: "Ada",
            attendeeNames: ["Ada"],
            attendeeEmails: ["ada@example.com"],
            conferencingURL: "https://meet.google.com/abc-defg-hij",
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: true
        )

        XCTAssertNil(MeetingTimelineBuilder.existingLinkedMeeting(for: recurringThisWeek, in: [lastWeekMeeting]))

        let thisWeekMeeting = MeetingEntry(
            id: UUID(uuidString: "99999999-9999-9999-9999-999999999999")!,
            startedAt: thisWeekStart.addingTimeInterval(120),
            endedAt: thisWeekStart.addingTimeInterval(1_800),
            customTitle: "Weekly Standup",
            durationSeconds: 1_680,
            wordCount: 110,
            calendarEventID: "evt_weekly"
        )
        XCTAssertEqual(
            MeetingTimelineBuilder.existingLinkedMeeting(for: recurringThisWeek, in: [thisWeekMeeting, lastWeekMeeting])?.id,
            thisWeekMeeting.id
        )

        let nonRecurring = MeetingCalendarEvent(
            id: "evt_weekly",
            title: "One-off",
            startDate: thisWeekStart,
            endDate: thisWeekStart.addingTimeInterval(1_800),
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: nil,
            calendarName: nil,
            calendarColor: nil,
            isRecurring: false
        )
        XCTAssertEqual(
            MeetingTimelineBuilder.existingLinkedMeeting(for: nonRecurring, in: [thisWeekMeeting, lastWeekMeeting])?.id,
            thisWeekMeeting.id
        )
    }

    func testExistingLinkedMeetingDoesNotCollideAdjacentRecurringOccurrences() {
        let nineAM = Date(timeIntervalSince1970: 1_700_046_000)
        let nineThirtyAM = nineAM.addingTimeInterval(30 * 60)
        let tenAM = nineAM.addingTimeInterval(60 * 60)

        let scheduledNineAM = MeetingEntry(
            id: UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!,
            startedAt: nineAM,
            endedAt: nineAM.addingTimeInterval(1_800),
            customTitle: "Hourly Check-In",
            durationSeconds: 1_800,
            wordCount: 90,
            calendarEventID: "evt_hourly"
        )
        scheduledNineAM.scheduledStartAt = nineAM

        let eventNineAM = MeetingCalendarEvent(
            id: "evt_hourly",
            title: "Hourly Check-In",
            startDate: nineAM,
            endDate: nineAM.addingTimeInterval(1_800),
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: "https://meet.google.com/aaa-bbbb-ccc",
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: true
        )
        let eventNineThirtyAM = MeetingCalendarEvent(
            id: "evt_hourly",
            title: "Hourly Check-In",
            startDate: nineThirtyAM,
            endDate: nineThirtyAM.addingTimeInterval(1_800),
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: "https://meet.google.com/aaa-bbbb-ccc",
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: true
        )
        let eventTenAM = MeetingCalendarEvent(
            id: "evt_hourly",
            title: "Hourly Check-In",
            startDate: tenAM,
            endDate: tenAM.addingTimeInterval(1_800),
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: "https://meet.google.com/aaa-bbbb-ccc",
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: true
        )

        XCTAssertEqual(
            MeetingTimelineBuilder.existingLinkedMeeting(for: eventNineAM, in: [scheduledNineAM])?.id,
            scheduledNineAM.id
        )
        XCTAssertNil(MeetingTimelineBuilder.existingLinkedMeeting(for: eventNineThirtyAM, in: [scheduledNineAM]))
        XCTAssertNil(MeetingTimelineBuilder.existingLinkedMeeting(for: eventTenAM, in: [scheduledNineAM]))

        // Timeline builder also surfaces 10:00 as unlinked rather than claiming 09:00's entry.
        let timelineItems = MeetingTimelineBuilder.build(
            calendarEvents: [eventNineAM, eventTenAM],
            meetings: [scheduledNineAM],
            activeSession: nil,
            hiddenCalendarEventIDs: [],
            ignoredCalendarEventIDs: [],
            now: tenAM.addingTimeInterval(2_400)
        )
        XCTAssertFalse(timelineItems.contains { $0.id == "event:\(eventNineAM.occurrenceKey)" })
        XCTAssertTrue(timelineItems.contains { $0.id == "event:\(eventTenAM.occurrenceKey)" })

        // Legacy entry without scheduledStartAt respects strict `< 3600s` tolerance.
        let legacyNineAM = MeetingEntry(
            id: UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!,
            startedAt: nineAM,
            endedAt: nineAM.addingTimeInterval(1_800),
            customTitle: "Hourly Check-In",
            durationSeconds: 1_800,
            wordCount: 90,
            calendarEventID: "evt_hourly"
        )
        XCTAssertNil(MeetingTimelineBuilder.existingLinkedMeeting(for: eventTenAM, in: [legacyNineAM]))

        let legacyLateTenAM = MeetingEntry(
            id: UUID(uuidString: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC")!,
            startedAt: tenAM.addingTimeInterval(120),
            endedAt: tenAM.addingTimeInterval(1_800),
            customTitle: "Hourly Check-In",
            durationSeconds: 1_680,
            wordCount: 80,
            calendarEventID: "evt_hourly"
        )
        XCTAssertEqual(
            MeetingTimelineBuilder.existingLinkedMeeting(for: eventTenAM, in: [legacyLateTenAM, legacyNineAM])?.id,
            legacyLateTenAM.id
        )

        // Late-start legacy 09:02 recording (both with endedAt and with nil endedAt)
        // must match 09:00 and never match the adjacent 10:00 occurrence.
        let legacyZeroNineOhTwoEnded = MeetingEntry(
            id: UUID(uuidString: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD")!,
            startedAt: nineAM.addingTimeInterval(120),
            endedAt: nineAM.addingTimeInterval(1_920),
            customTitle: "Hourly Check-In",
            durationSeconds: 1_800,
            wordCount: 95,
            calendarEventID: "evt_hourly"
        )
        let legacyZeroNineOhTwoOpenEnded = MeetingEntry(
            id: UUID(uuidString: "EEEEEEEE-EEEE-EEEE-EEEE-EEEEEEEEEEEE")!,
            startedAt: nineAM.addingTimeInterval(120),
            endedAt: nil,
            customTitle: "Hourly Check-In",
            durationSeconds: 1_800,
            wordCount: 95,
            calendarEventID: "evt_hourly"
        )
        XCTAssertEqual(
            MeetingTimelineBuilder.existingLinkedMeeting(for: eventNineAM, in: [legacyZeroNineOhTwoEnded])?.id,
            legacyZeroNineOhTwoEnded.id
        )
        XCTAssertNil(MeetingTimelineBuilder.existingLinkedMeeting(for: eventTenAM, in: [legacyZeroNineOhTwoEnded]))
        XCTAssertNil(MeetingTimelineBuilder.existingLinkedMeeting(for: eventTenAM, in: [legacyZeroNineOhTwoOpenEnded]))

        let legacyTimelineItems = MeetingTimelineBuilder.build(
            calendarEvents: [eventNineAM, eventTenAM],
            meetings: [legacyZeroNineOhTwoEnded],
            activeSession: nil,
            hiddenCalendarEventIDs: [],
            ignoredCalendarEventIDs: [],
            now: tenAM.addingTimeInterval(2_400)
        )
        XCTAssertFalse(legacyTimelineItems.contains { $0.id == "event:\(eventNineAM.occurrenceKey)" })
        XCTAssertTrue(legacyTimelineItems.contains { $0.id == "event:\(eventTenAM.occurrenceKey)" })

        // Legacy recording started 5 minutes early (09:55) matches 10:00.
        let legacyEarlyTenAM = MeetingEntry(
            id: UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!,
            startedAt: tenAM.addingTimeInterval(-300),
            endedAt: tenAM.addingTimeInterval(1_500),
            customTitle: "Hourly Check-In",
            durationSeconds: 1_800,
            wordCount: 85,
            calendarEventID: "evt_hourly"
        )
        XCTAssertEqual(
            MeetingTimelineBuilder.existingLinkedMeeting(for: eventTenAM, in: [legacyEarlyTenAM])?.id,
            legacyEarlyTenAM.id
        )

        // Back-to-back 30-min occurrences (09:00–09:30 and 09:30–10:00):
        // - Recording 09:20–09:30 matches only 09:00.
        // - Boundary-overlapping 09:25–09:50 claims at most one timeline occurrence (09:30, closest start).
        let legacyZeroNineTwenty = MeetingEntry(
            id: UUID(uuidString: "12121212-1212-1212-1212-121212121212")!,
            startedAt: nineAM.addingTimeInterval(20 * 60),
            endedAt: nineThirtyAM,
            customTitle: "Hourly Check-In",
            durationSeconds: 600,
            wordCount: 40,
            calendarEventID: "evt_hourly"
        )
        XCTAssertEqual(
            MeetingTimelineBuilder.existingLinkedMeeting(for: eventNineAM, in: [legacyZeroNineTwenty])?.id,
            legacyZeroNineTwenty.id
        )
        XCTAssertNil(MeetingTimelineBuilder.existingLinkedMeeting(for: eventNineThirtyAM, in: [legacyZeroNineTwenty]))

        let legacyOverlapping = MeetingEntry(
            id: UUID(uuidString: "13131313-1313-1313-1313-131313131313")!,
            startedAt: nineAM.addingTimeInterval(25 * 60),
            endedAt: nineAM.addingTimeInterval(50 * 60),
            customTitle: "Hourly Check-In",
            durationSeconds: 1_500,
            wordCount: 70,
            calendarEventID: "evt_hourly"
        )
        let boundaryTimelineItems = MeetingTimelineBuilder.build(
            calendarEvents: [eventNineAM, eventNineThirtyAM],
            meetings: [legacyOverlapping],
            activeSession: nil,
            hiddenCalendarEventIDs: [],
            ignoredCalendarEventIDs: [],
            now: tenAM
        )
        XCTAssertTrue(boundaryTimelineItems.contains { $0.id == "event:\(eventNineAM.occurrenceKey)" })
        XCTAssertFalse(boundaryTimelineItems.contains { $0.id == "event:\(eventNineThirtyAM.occurrenceKey)" })
        XCTAssertNil(MeetingTimelineBuilder.existingLinkedMeeting(
            for: eventNineAM,
            in: [legacyOverlapping],
            calendarEvents: [eventNineAM, eventNineThirtyAM]
        ))
        XCTAssertEqual(
            MeetingTimelineBuilder.existingLinkedMeeting(
                for: eventNineThirtyAM,
                in: [legacyOverlapping],
                calendarEvents: [eventNineAM, eventNineThirtyAM]
            )?.id,
            legacyOverlapping.id
        )
    }

    func testExistingLinkedMeetingMatchesRescheduledRecurringOccurrenceWithoutStealingAdjacent() {
        let tenAM = Date(timeIntervalSince1970: 1_700_049_600)
        let tenTenAM = tenAM.addingTimeInterval(10 * 60)
        let tenThirtyAM = tenAM.addingTimeInterval(30 * 60)
        let elevenAM = tenAM.addingTimeInterval(60 * 60)

        let recordedStandup = MeetingEntry(
            id: UUID(uuidString: "14141414-1414-1414-1414-141414141414")!,
            startedAt: tenAM,
            endedAt: tenThirtyAM,
            customTitle: "Weekly Standup",
            durationSeconds: 1_800,
            wordCount: 140,
            calendarEventID: "evt_standup"
        )
        recordedStandup.scheduledStartAt = tenAM

        let shiftedEvent = MeetingCalendarEvent(
            id: "evt_standup",
            title: "Weekly Standup",
            startDate: tenTenAM,
            endDate: tenTenAM.addingTimeInterval(1_800),
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: "https://meet.google.com/aaa-bbbb-ccc",
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: true
        )
        let adjacentEvent = MeetingCalendarEvent(
            id: "evt_standup",
            title: "Weekly Standup",
            startDate: elevenAM,
            endDate: elevenAM.addingTimeInterval(1_800),
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: "https://meet.google.com/aaa-bbbb-ccc",
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: true
        )

        XCTAssertEqual(
            MeetingTimelineBuilder.existingLinkedMeeting(
                for: shiftedEvent,
                in: [recordedStandup],
                calendarEvents: [shiftedEvent, adjacentEvent]
            )?.id,
            recordedStandup.id
        )
        XCTAssertNil(
            MeetingTimelineBuilder.existingLinkedMeeting(
                for: adjacentEvent,
                in: [recordedStandup],
                calendarEvents: [shiftedEvent, adjacentEvent]
            )
        )

        let timelineItems = MeetingTimelineBuilder.build(
            calendarEvents: [shiftedEvent, adjacentEvent],
            meetings: [recordedStandup],
            activeSession: nil,
            hiddenCalendarEventIDs: [],
            ignoredCalendarEventIDs: [],
            now: elevenAM.addingTimeInterval(2_400)
        )
        XCTAssertFalse(timelineItems.contains { $0.id == "event:\(shiftedEvent.occurrenceKey)" })
        XCTAssertTrue(timelineItems.contains { $0.id == "event:\(adjacentEvent.occurrenceKey)" })
    }

    func testHomeUpcomingMeetingsFilterReturnsOnlyTodayActiveAndUpcomingMeetings() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let startOfDay = calendar.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 0, minute: 0))!
        let now = startOfDay.addingTimeInterval(10 * 3600) // 10:00

        let endedEarlier = MeetingCalendarEvent(
            id: "evt_past",
            title: "Morning standup",
            startDate: startOfDay.addingTimeInterval(8 * 3600),
            endDate: startOfDay.addingTimeInterval(9 * 3600),
            organizerName: nil,
            attendeeNames: ["Ada"],
            attendeeEmails: ["ada@example.com"],
            conferencingURL: nil,
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: false
        )
        let inProgress = MeetingCalendarEvent(
            id: "evt_now",
            title: "Design review",
            startDate: startOfDay.addingTimeInterval(9.5 * 3600),
            endDate: startOfDay.addingTimeInterval(10.5 * 3600),
            organizerName: nil,
            attendeeNames: ["Ada"],
            attendeeEmails: ["ada@example.com"],
            conferencingURL: "https://meet.google.com/abc-defg-hij",
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: false
        )
        let laterToday = MeetingCalendarEvent(
            id: "evt_later",
            title: "Customer demo",
            startDate: startOfDay.addingTimeInterval(14 * 3600),
            endDate: startOfDay.addingTimeInterval(15 * 3600),
            organizerName: nil,
            attendeeNames: ["Grace"],
            attendeeEmails: ["grace@example.com"],
            conferencingURL: nil,
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: false
        )
        let tomorrow = MeetingCalendarEvent(
            id: "evt_tomorrow",
            title: "Tomorrow sync",
            startDate: startOfDay.addingTimeInterval(34 * 3600),
            endDate: startOfDay.addingTimeInterval(35 * 3600),
            organizerName: nil,
            attendeeNames: ["Grace"],
            attendeeEmails: ["grace@example.com"],
            conferencingURL: nil,
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: false
        )

        let items = HomeUpcomingMeetingsFilter.todayUpcoming(
            calendarEvents: [endedEarlier, inProgress, laterToday, tomorrow],
            recordedMeetings: [],
            activeSession: nil,
            hiddenCalendarEventIDs: [],
            now: now,
            calendar: calendar
        )

        XCTAssertEqual(items.map(\.displayTitle), ["Design review", "Customer demo"])
        XCTAssertEqual(items.map(\.section), [.now, .upcoming])
    }
}
