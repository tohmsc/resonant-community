import Foundation
import SwiftData
import XCTest
@testable import Resonant

final class MeetingGranolaE2EFlowTests: XCTestCase {

    @MainActor
    func testEndToEndGranolaFlowFromPrepNoteToSearchAndRichExport() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = DataStore(storeURLOverride: root.appendingPathComponent("Meetings.store"))
        await store.setup()
        XCTAssertTrue(store.isReady)

        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let templateStore = MeetingTemplateStore(storageURL: root.appendingPathComponent("templates.json"))
        let folderStore = MeetingFolderStore(storageURL: root.appendingPathComponent("folders.json"))

        // 1. User creates pre-meeting prep note linked to calendar event
        let prepID = UUID()
        let start = Date(timeIntervalSince1970: 1_700_010_000)
        let prepEntry = MeetingEntry(
            id: prepID,
            startedAt: start,
            customTitle: "Q4 Planning & Staffing",
            wordCount: 0,
            userNotes: "launch timeline for iOS companion\n- [ ] Confirm hiring budget",
            calendarEventID: "cal-q4-plan",
            organizerName: "Alex",
            attendeeNamesJSON: nil,
            recordingOriginRaw: MeetingRecordingOrigin.manualNotes.rawValue,
            templateID: "weekly_team_sync",
            folderID: "engineering",
            isPinned: true
        )
        let prepSaved = await store.save(prepEntry)
        XCTAssertTrue(prepSaved)

        // 2. Verify live session continuity preserves the exact same MeetingEntry.id
        let fetchedBefore = await store.fetchInBackground(FetchDescriptor<MeetingEntry>())
        let matchedPrep = AppState.matchingPrepEntry(
            in: fetchedBefore,
            calendarEventID: "cal-q4-plan",
            explicitEntryID: nil
        )
        XCTAssertEqual(matchedPrep?.id, prepID)

        // 3. Simulate live transcript capture with echo filter + bookmark
        let echoFilter = MeetingLiveEchoFilter()
        let systemUtterance = MeetingUtterance(
            text: "We decided the iOS companion will ship on November 12",
            speaker: .them,
            timestamp: start.addingTimeInterval(35)
        )
        echoFilter.recordSystemUtterance(systemUtterance)

        let bleeds = MeetingUtterance(
            text: "the iOS companion will ship on November 12",
            speaker: .you,
            timestamp: start.addingTimeInterval(36)
        )
        XCTAssertTrue(echoFilter.shouldSuppressMicUtterance(bleeds))

        let ownReply = MeetingUtterance(
            text: "I will share the hiring budget doc by Wednesday.",
            speaker: .you,
            timestamp: start.addingTimeInterval(85)
        )
        XCTAssertFalse(echoFilter.shouldSuppressMicUtterance(ownReply))

        let utterances = [systemUtterance, ownReply]
        let bookmark = MeetingBookmark(timestampSeconds: 35, label: "iOS ship date")

        // 4. Local zero-latency note synthesis on session stop
        let initialTemplate = templateStore.template(for: matchedPrep?.templateID)
        let transcriptLines = MeetingTranscriptLine.parseLines(from: utterances, startedAt: start)
        let initialSynthesis = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: "Q4 Planning & Staffing",
                startedAt: start,
                durationSeconds: 180,
                attendees: ["You", "Alex"],
                humanNotes: prepEntry.userNotes ?? "",
                transcriptLines: transcriptLines,
                bookmarks: [bookmark],
                template: initialTemplate
            )
        )
        XCTAssertTrue(initialSynthesis.markdown.contains("**launch timeline for iOS companion**"))
        XCTAssertTrue(initialSynthesis.markdown.contains("[0:35]"))

        // 5. Complete session updating same prepEntry row + ArchiveWriter write
        let session = CompletedMeetingSession(
            id: prepID,
            startedAt: start,
            endedAt: start.addingTimeInterval(180),
            detectedApp: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            suggestedTitle: "Q4 Planning & Staffing",
            captureContext: nil,
            speakerAliases: [MeetingSpeaker.them.storageKey: "Alex"],
            utterances: utterances,
            liveNotes: prepEntry.userNotes ?? "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            bookmarks: [bookmark],
            selectedTemplateID: initialTemplate.id
        )

        prepEntry.endedAt = session.endedAt
        prepEntry.durationSeconds = session.durationSeconds
        prepEntry.wordCount = session.wordCount
        prepEntry.speakerAliases = [MeetingSpeaker.them.storageKey: "Alex"]
        prepEntry.enhancedNotes = initialSynthesis.markdown
        prepEntry.enhancedNotesEngine = initialSynthesis.engineName
        prepEntry.actionItems = initialSynthesis.actionItems
        prepEntry.bookmarks = [bookmark]
        prepEntry.recordingOrigin = .automatic
        await archiveWriter.writeMeeting(session: session, entry: prepEntry)
        XCTAssertTrue(store.saveChanges())

        // Ensure zero duplicate rows created for prep -> recorded meeting continuity
        let allEntries = await store.fetchInBackground(FetchDescriptor<MeetingEntry>())
        XCTAssertEqual(allEntries.count, 1)
        let markdownPath = try XCTUnwrap(prepEntry.markdownPath)
        let archivedMarkdown = try String(contentsOf: root.appendingPathComponent(markdownPath), encoding: .utf8)
        XCTAssertTrue(archivedMarkdown.contains("folder_id: engineering"))
        XCTAssertTrue(archivedMarkdown.contains("template_id: weekly_team_sync"))

        // 6. Switch template to "one_on_one", re-synthesize, rewrite markdown section, toggle checkbox
        let switchedTemplate = templateStore.template(for: "one_on_one")
        let resynthesis = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: "Q4 Planning & Staffing",
                startedAt: start,
                durationSeconds: 180,
                attendees: ["You", "Alex"],
                humanNotes: prepEntry.userNotes ?? "",
                transcriptLines: transcriptLines,
                bookmarks: [bookmark],
                template: switchedTemplate
            )
        )
        prepEntry.templateID = switchedTemplate.id
        prepEntry.enhancedNotes = resynthesis.markdown
        if !prepEntry.actionItems.isEmpty {
            var updatedItems = prepEntry.actionItems
            updatedItems[0].isCompleted = true
            prepEntry.actionItems = updatedItems
        }
        let didRewrite = await archiveWriter.rewriteMeetingSection(
            markdownPath: markdownPath,
            heading: "Enhanced Notes",
            body: resynthesis.markdown
        )
        XCTAssertTrue(didRewrite)

        // 7. Ask Meeting Q&A
        let qa = LocalMeetingQAEngine.answer(
            question: MeetingAskRecipe.draftFollowUpEmail.prompt,
            recipe: .draftFollowUpEmail,
            context: LocalMeetingQAEngine.Context(
                title: prepEntry.displayTitle,
                startedAt: start,
                durationSeconds: 180,
                attendees: ["You", "Alex"],
                humanNotes: prepEntry.userNotes ?? "",
                enhancedNotes: prepEntry.enhancedNotes,
                transcriptLines: transcriptLines,
                bookmarks: [bookmark]
            )
        )
        XCTAssertTrue(qa.answer.contains("Subject:"))

        // 8. Search & Rich Export
        let doc = MeetingSearchIndex.Document(entry: prepEntry, transcriptText: session.transcriptText)
        let matches = MeetingSearchIndex.search(
            documents: [doc],
            filter: MeetingSearchIndex.Filter(
                query: "November hiring",
                folderID: folderStore.folder(for: "engineering")?.id,
                pinnedOnly: true
            )
        )
        XCTAssertEqual(matches.map(\.id), [prepID])

        let exportPayload = MeetingRichExportBuilder.Payload(
            title: prepEntry.displayTitle,
            startedAt: start,
            durationSeconds: 180,
            attendees: ["You", "Alex"],
            enhancedNotes: prepEntry.enhancedNotes,
            humanNotes: prepEntry.userNotes,
            actionItems: prepEntry.actionItems,
            bookmarks: prepEntry.bookmarks,
            transcript: session.transcriptText
        )
        let slackText = MeetingRichExportBuilder.slackFormatted(exportPayload)
        XCTAssertTrue(slackText.contains("☑ ") || slackText.contains("☐ "))
    }
}
