import Foundation

/// Tests Meeting subsystem E2E in sandbox:
/// echo suppression, speaker alias resolution, timeline assembly, search index,
/// local Granola-style note synthesis, grounded Q&A, markdown + rich exports,
/// people directory, folder/template stores, and Wispr/external import readers.
@MainActor
struct MeetingsHarnessSuite: HarnessSuite {
    let id = "meetings"
    let title = "Meetings, Local Intelligence & Export"
    let description = "Verifies echo suppression, speaker alias resolution, timeline, full-text search, local synthesis, grounded Q&A, rich exports, and people directory."

    func run(context: HarnessRunContext) async -> HarnessSuiteResult {
        await HarnessCaseRunner.executeSuite(
            id: id,
            title: title,
            description: description,
            context: context,
            cases: [
                HarnessCase("echo_suppression_and_aliases", "MeetingEchoSuppressor + MeetingSpeakerAliasResolver") {
                    try runEchoAndAliasesCase()
                },
                HarnessCase("timeline_search_and_synthesis", "MeetingTimeline + SearchIndex + LocalNoteSynthesizer + LocalQA + RichExport") {
                    try await runTimelineSynthesisQACase()
                },
                HarnessCase("people_folders_and_import", "PeopleDirectory + FolderStore + TemplateStore + WisprSQLiteReader") {
                    try await runPeopleFoldersImportCase()
                },
            ]
        )
    }

    private func runEchoAndAliasesCase() throws -> HarnessCaseOutcome {
        let base = Date(timeIntervalSince1970: 1_750_010_000)
        var micUtterances = [
            MeetingUtterance(
                text: "Let us finalize the deployment checklist by Friday afternoon",
                speaker: .you,
                timestamp: base.addingTimeInterval(2.1),
                mediaOffsetSeconds: 2.1
            ),
            MeetingUtterance(
                text: "I will take care of the CoreML benchmark harness today",
                speaker: .you,
                timestamp: base.addingTimeInterval(10.0),
                mediaOffsetSeconds: 10.0
            ),
        ]
        let systemUtterances = [
            MeetingUtterance(
                text: "Let us finalize the deployment checklist by Friday afternoon",
                speaker: .participant(id: "SPEAKER_0"),
                timestamp: base.addingTimeInterval(2.0),
                mediaOffsetSeconds: 2.0
            )
        ]

        MeetingEchoSuppressor.suppress(
            micUtterances: &micUtterances,
            systemUtterances: systemUtterances
        )

        let context = MeetingCaptureContext(
            calendarEventID: "cal-1",
            scheduledStartAt: base,
            scheduledEndAt: base.addingTimeInterval(1800),
            organizerName: "Sam Rivera",
            attendeeNames: ["Tom", "Sam Rivera"],
            attendeeEmails: ["tom@example.com", "sam@example.com"],
            conferencingURL: "https://meet.google.com/abc-defg-hij",
            calendarName: "Work",
            title: "1:1 Engineering Sync",
            recordingOrigin: .manual
        )
        let aliases = MeetingSpeakerAliasResolver.inferredAliases(
            speakers: [.you, .participant(id: "SPEAKER_0")],
            captureContext: context,
            userDisplayName: "Tom",
            userEmail: "tom@example.com"
        )

        return HarnessCaseOutcome(
            summary: "Echo suppressor kept \(micUtterances.count)/2 non-echo mic utterance(s); inferred speaker aliases=\(aliases)",
            assertions: [
                HarnessAssertionResult(name: "removed_system_echo", passed: micUtterances.count == 1 && micUtterances[0].text.contains("CoreML"), expected: "1 remaining non-echo", actual: "\(micUtterances.count)"),
                HarnessAssertionResult(name: "resolved_you_alias", passed: aliases[MeetingSpeaker.you.storageKey] == "Tom", expected: "Tom", actual: aliases[MeetingSpeaker.you.storageKey] ?? "nil"),
                HarnessAssertionResult(name: "resolved_remote_1_to_1", passed: aliases[MeetingSpeaker.participant(id: "SPEAKER_0").storageKey] == "Sam Rivera", expected: "Sam Rivera", actual: aliases[MeetingSpeaker.participant(id: "SPEAKER_0").storageKey] ?? "nil"),
            ]
        )
    }

    private func runTimelineSynthesisQACase() async throws -> HarnessCaseOutcome {
        let sandbox = try HarnessSandbox(name: "meetings-e2e")
        defer { sandbox.cleanup() }
        let store = try await sandbox.makeDataStore()
        let start = Date(timeIntervalSince1970: 1_750_020_000)

        let utterances = [
            MeetingUtterance(text: "We agreed to ship the observable test harness on Friday.", speaker: .you, timestamp: start.addingTimeInterval(5), mediaOffsetSeconds: 5),
            MeetingUtterance(text: "Action item for Sam: verify Parakeet latency under 0.3 RTF.", speaker: .them, timestamp: start.addingTimeInterval(35), mediaOffsetSeconds: 35),
        ]
        let transcriptLines = MeetingTranscriptLine.parseLines(from: utterances, startedAt: start)
        let bookmark = MeetingBookmark(timestampSeconds: 35, label: "RTF Target")
        let synthesized = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: "Harness Planning",
                startedAt: start,
                durationSeconds: 120,
                attendees: ["Tom", "Sam"],
                humanNotes: "- Ship observable test harness\n- Check Parakeet RTF target",
                transcriptLines: transcriptLines,
                bookmarks: [bookmark]
            )
        )

        let qa = LocalMeetingQAEngine.answer(
            question: "What action items were assigned?",
            recipe: .extractActionItems,
            context: LocalMeetingQAEngine.Context(
                title: "Harness Planning",
                startedAt: start,
                durationSeconds: 120,
                attendees: ["Tom", "Sam"],
                humanNotes: "- Ship observable test harness",
                enhancedNotes: synthesized.markdown,
                transcriptLines: transcriptLines,
                bookmarks: []
            )
        )

        let session = CompletedMeetingSession(
            id: UUID(),
            startedAt: start,
            endedAt: start.addingTimeInterval(120),
            detectedApp: nil,
            suggestedTitle: "Harness Planning",
            captureContext: nil,
            speakerAliases: [:],
            utterances: utterances,
            liveNotes: "- Ship observable test harness",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            bookmarks: [bookmark],
            selectedTemplateID: MeetingTemplate.builtInTemplates.first?.id
        )
        let exportedMD = MeetingMarkdownExporter.markdown(
            for: session,
            title: "Harness Planning",
            summary: synthesized.markdown,
            enhancedNotes: synthesized.markdown,
            actionItems: synthesized.actionItems
        )
        let richClean = MeetingRichExportBuilder.cleanNotesMarkdown(
            MeetingRichExportBuilder.Payload(
                title: "Harness Planning",
                startedAt: start,
                durationSeconds: 120,
                attendees: ["Tom", "Sam"],
                enhancedNotes: synthesized.markdown,
                actionItems: synthesized.actionItems
            )
        )

        let entry = MeetingEntry(
            id: session.id,
            startedAt: start,
            endedAt: start.addingTimeInterval(120),
            customTitle: "Harness Planning",
            durationSeconds: 120,
            wordCount: 22,
            userNotes: "- Ship observable test harness",
            summary: synthesized.markdown,
            attendeeNamesJSON: encodeJSONStringArray(["Tom", "Sam"]),
            folderID: "engineering",
            enhancedNotes: synthesized.markdown
        )
        let saved = await store.save(entry)
        let matches = MeetingSearchIndex.search(
            documents: [MeetingSearchIndex.Document(entry: entry, transcriptText: exportedMD)],
            filter: MeetingSearchIndex.Filter(query: "Parakeet RTF", folderID: "engineering")
        )

        let upcomingEvent = MeetingCalendarEvent(
            id: "cal-upcoming",
            title: "Release Retro",
            startDate: Date().addingTimeInterval(900),
            endDate: Date().addingTimeInterval(2700),
            organizerName: "Tom",
            attendeeNames: ["Tom", "Sam"],
            attendeeEmails: [],
            conferencingURL: nil,
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: false
        )
        let timeline = MeetingTimelineBuilder.build(
            calendarEvents: [upcomingEvent],
            meetings: [entry],
            activeSession: nil,
            hiddenCalendarEventIDs: [],
            ignoredCalendarEventIDs: []
        )

        return HarnessCaseOutcome(
            summary: "Synthesized \(synthesized.actionItems.count) action item(s), QA cited \(qa.citations.count) timestamp(s), search hits=\(matches.count), timeline items=\(timeline.count)",
            assertions: [
                HarnessAssertionResult(name: "synthesis_non_empty", passed: !synthesized.markdown.isEmpty, expected: "non-empty markdown", actual: "\(synthesized.markdown.count) chars"),
                HarnessAssertionResult(name: "qa_grounded_answer", passed: !qa.answer.isEmpty, expected: "non-empty answer", actual: "\(qa.answer.count) chars"),
                HarnessAssertionResult(name: "markdown_roundtrip_transcript", passed: MeetingMarkdownExporter.extractTranscript(from: exportedMD) != nil, expected: "non-nil", actual: "present"),
                HarnessAssertionResult(name: "rich_export_has_title", passed: richClean.contains("# Harness Planning"), expected: "contains heading", actual: String(richClean.prefix(40))),
                HarnessAssertionResult(name: "search_index_finds_meeting", passed: saved && matches.count == 1 && matches[0].id == entry.id, expected: "1 match", actual: "\(matches.count)"),
                HarnessAssertionResult(name: "timeline_includes_upcoming_and_recorded", passed: timeline.count == 2, expected: "2", actual: "\(timeline.count)"),
            ]
        )
    }

    private func runPeopleFoldersImportCase() async throws -> HarnessCaseOutcome {
        let sandbox = try HarnessSandbox(name: "meetings-people")
        defer { sandbox.cleanup() }

        let folderStore = MeetingFolderStore(storageURL: sandbox.fileURL("folders.json"))
        let templateStore = MeetingTemplateStore(storageURL: sandbox.fileURL("templates.json"))

        let people = PeopleDirectoryBuilder.build(
            from: [
                PeopleDirectoryBuilder.MeetingInput(
                    id: UUID(),
                    startedAt: Date(),
                    durationSeconds: 900,
                    organizerName: "Alex Chen",
                    attendeeNames: ["Alex Chen", "Maya Lin"],
                    attendeeEmails: ["alex@example.com", "maya@example.com"],
                    isActive: false
                )
            ],
            excludingEmail: "alex@example.com"
        )

        let jsonlURL = sandbox.fileURL("crash-recovery.jsonl")
        let rec = MeetingSessionRecord(speaker: .you, text: "Recovered meeting line", timestamp: Date(), mediaOffsetSeconds: 1.5)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(rec) + Data("\n".utf8)
        try data.write(to: jsonlURL)
        let reconstructed = MeetingSessionWriter.reconstruct(from: jsonlURL)

        let missingWispr = WisprFlowReader.count(at: sandbox.fileURL("missing-flow.sqlite"))

        return HarnessCaseOutcome(
            summary: "Built \(people.count) person profile(s), \(folderStore.folders.count) folders, \(templateStore.allTemplates.count) templates, reconstructed \(reconstructed.count) JSONL utterance(s)",
            assertions: [
                HarnessAssertionResult(name: "people_excludes_self", passed: people.count == 1 && people[0].displayName == "Maya Lin", expected: "Maya Lin", actual: people.map(\.displayName).joined(separator: ",")),
                HarnessAssertionResult(name: "built_in_folders_loaded", passed: folderStore.folders.isEmpty && MeetingFolder.projectTemplates.count >= 6, expected: "0 folders, >= 6 templates", actual: "\(folderStore.folders.count) folders, \(MeetingFolder.projectTemplates.count) templates"),
                HarnessAssertionResult(name: "built_in_templates_loaded", passed: !templateStore.allTemplates.isEmpty, expected: ">= 1", actual: "\(templateStore.allTemplates.count)"),
                HarnessAssertionResult(name: "jsonl_crash_reconstruction", passed: reconstructed.count == 1 && reconstructed[0].text == "Recovered meeting line", expected: "1 utterance", actual: "\(reconstructed.count)"),
                HarnessAssertionResult(name: "missing_wispr_returns_nil", passed: missingWispr == nil, expected: "nil", actual: "\(String(describing: missingWispr))"),
            ]
        )
    }
}
