import XCTest
@testable import Resonant

final class MeetingSummaryGistTests: XCTestCase {

    func testRejectsLegacySyntheticNoiseAndPreservesGenuineSummaries() {
        XCTAssertTrue(
            MeetingSummaryGist.isSyntheticNoise(
                "Creator Call with Xavier Guida, mail@sourcetms.com (23m) focused on work, company, get, out.",
                title: "Creator Call"
            )
        )
        XCTAssertTrue(
            MeetingSummaryGist.isSyntheticNoise(
                "Meeting · Nov 30 at 9:07 AM with Speaker 1, Them, Thomas (34m) focused on get, need, build, hmm.",
                title: "Nik x Thomas {UDR}"
            )
        )
        XCTAssertTrue(
            MeetingSummaryGist.isSyntheticNoise(
                "**Interview about AI** with mail@sourcetms.com (41m) focused on hmm, thing, work, because.",
                title: "Interview about AI"
            )
        )
        XCTAssertTrue(MeetingSummaryGist.isSyntheticNoise("Discussion focused on hmm, thing."))
        XCTAssertTrue(MeetingSummaryGist.isSyntheticNoise("Meeting notes captured."))
        XCTAssertTrue(MeetingSummaryGist.isSyntheticNoise("Context and Introductions"))
        XCTAssertTrue(MeetingSummaryGist.isSyntheticNoise("Next Steps"))

        XCTAssertFalse(MeetingSummaryGist.isSyntheticNoise("Aligned on offline iPhone sync architecture."))
        XCTAssertFalse(MeetingSummaryGist.isSyntheticNoise("Agreed to email ops@acme.com by Friday."))
        XCTAssertFalse(MeetingSummaryGist.isSyntheticNoise("Team focused on reducing onboarding drop-off in step three."))
        XCTAssertFalse(MeetingSummaryGist.isSyntheticNoise("The team focused on churn."))
        XCTAssertFalse(MeetingSummaryGist.isSyntheticNoise("Agreed to share pricing with them."))
        XCTAssertFalse(MeetingSummaryGist.isSyntheticNoise("Discussion focused on reducing onboarding friction. We agreed to launch Friday.", title: "Sync"))
        XCTAssertFalse(MeetingSummaryGist.isSyntheticNoise("Meeting with Acme confirmed the renewal.", title: "Meeting"))

        // Strict destructive-overwrite guard preserves genuine prose & multiline imported summaries even when incoming is empty.
        let multilineImported = "## Executive Summary\n- Launch confirmed for Q1\n- Owner assigned"
        XCTAssertFalse(MeetingSummaryGist.isLegacySynthesizerSentence(multilineImported, title: "Launch"))

        let preservedProseCases: [(text: String, title: String)] = [
            ("Discussion focused on reducing onboarding friction. We agreed to launch Friday.", "Sync"),
            ("Meeting with Acme confirmed the renewal.", "Meeting"),
            ("Meeting with Acme confirmed renewal. We focused on onboarding.", "Meeting"),
            ("**Meeting** with Acme confirmed the renewal.", "Meeting"),
            ("Meeting with Acme focused on onboarding.", "Meeting"),
        ]
        for testCase in preservedProseCases {
            XCTAssertFalse(MeetingSummaryGist.isLegacySynthesizerSentence(testCase.text, title: testCase.title))
            XCTAssertFalse(MeetingSummaryGist.isSyntheticNoise(testCase.text, title: testCase.title))
            XCTAssertEqual(
                MeetingSummaryGist.mergedRegeneratedSummary(
                    existing: testCase.text,
                    previousEnhancedNotes: nil,
                    incoming: "",
                    title: testCase.title
                ),
                testCase.text
            )
            XCTAssertEqual(
                MeetingSummaryGist.mergedPersistedSummary(
                    existing: testCase.text,
                    previousEnhancedNotes: nil,
                    incoming: "",
                    title: testCase.title
                ),
                testCase.text
            )
        }

        let legacyHeaderCases: [(text: String, title: String)] = [
            ("**Meeting** with Alice, Bob.", "Meeting"),
            ("**Creator Call** with Xavier Guida, mail@sourcetms.com (23m).", "Creator Call"),
            ("Sync with Alice, Bob focused on work, company.", "Sync"),
        ]
        for testCase in legacyHeaderCases {
            XCTAssertTrue(MeetingSummaryGist.isLegacySynthesizerSentence(testCase.text, title: testCase.title))
            XCTAssertTrue(MeetingSummaryGist.isSyntheticNoise(testCase.text, title: testCase.title))
        }

        XCTAssertEqual(
            MeetingSummaryGist.mergedPersistedSummary(
                existing: multilineImported,
                previousEnhancedNotes: nil,
                incoming: "",
                title: "Launch"
            ),
            multilineImported
        )
    }

    func testOutdatedGeneratedGistIsReplacedOnRegenerationWhileAuthoredSummarySurvives() {
        let previousNotes = """
        ## Pricing
        - **Rate:** $40/seat

        ## Timeline
        - **Launch:** Q1

        ## Next Steps
        - [ ] Send deck
        """
        XCTAssertEqual(
            MeetingSummaryGist.mergedRegeneratedSummary(
                existing: "Pricing · Timeline",
                previousEnhancedNotes: previousNotes,
                incoming: "Rollout · SLA",
                title: "Sync"
            ),
            "Rollout · SLA"
        )
        XCTAssertNil(
            MeetingSummaryGist.mergedRegeneratedSummary(
                existing: "Pricing · Timeline",
                previousEnhancedNotes: previousNotes,
                incoming: "",
                title: "Sync"
            )
        )
        XCTAssertEqual(
            MeetingSummaryGist.mergedRegeneratedSummary(
                existing: "Board prep notes.",
                previousEnhancedNotes: previousNotes,
                incoming: "Rollout · SLA",
                title: "Sync"
            ),
            "Board prep notes."
        )
    }

    func testFollowUpEmailDoesNotDuplicateFirstHumanAnchorAsGist() {
        let context = LocalMeetingQAEngine.Context(
            title: "Pilot Review",
            startedAt: Date(timeIntervalSince1970: 1_750_000_000),
            durationSeconds: 600,
            attendees: ["You", "Maya"],
            humanNotes: "- Budget approved for the pilot",
            enhancedNotes: "## Your Notes, Expanded\n- **Budget approved for the pilot**\n\n## Next Steps\n*No concrete action items detected.*",
            transcriptLines: [
                MeetingTranscriptLine(speakerLabel: "Maya", text: "Yes, the budget is approved for the pilot.", offsetSeconds: 20)
            ],
            bookmarks: []
        )

        let qa = LocalMeetingQAEngine.answer(
            question: MeetingAskRecipe.draftFollowUpEmail.prompt,
            recipe: .draftFollowUpEmail,
            context: context
        )
        let occurrences = qa.answer.components(separatedBy: "Budget approved for the pilot").count - 1
        XCTAssertEqual(occurrences, 1, "Follow-up email should not repeat the first human anchor verbatim:\n\(qa.answer)")
    }

    @MainActor
    func testArchiveWriterSyncMeetingSummaryRewritesAndRemovesSummarySection() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchiveSummarySyncTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let writer = ArchiveWriter(appSupportRoot: tempRoot)
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        let session = CompletedMeetingSession(
            id: UUID(),
            startedAt: start,
            endedAt: start.addingTimeInterval(300),
            detectedApp: nil,
            suggestedTitle: "Creator Call",
            captureContext: nil,
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(text: "Let's finalize affiliate terms.", speaker: .you, timestamp: start.addingTimeInterval(5), mediaOffsetSeconds: 5)
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            bookmarks: []
        )
        let entry = MeetingEntry(id: session.id, startedAt: start, customTitle: "Creator Call", durationSeconds: 300, wordCount: 5)
        _ = await writer.writeMeeting(
            session: session,
            entry: entry,
            summary: "Creator Call with Xavier Guida, mail@sourcetms.com (23m) focused on work, company, get, out."
        )
        let relPath = try XCTUnwrap(entry.markdownPath)
        let fileURL = ArchiveWriter.resolveAppSupportPath(relPath, appSupportRoot: tempRoot)
        XCTAssertTrue((try String(contentsOf: fileURL, encoding: .utf8)).contains("## Summary"))

        let didClear = await writer.syncMeetingSummary(markdownPath: relPath, effectiveSummary: nil, hadPreviousSummary: true)
        XCTAssertTrue(didClear)
        XCTAssertFalse((try String(contentsOf: fileURL, encoding: .utf8)).contains("## Summary"))

        let didUpdate = await writer.syncMeetingSummary(markdownPath: relPath, effectiveSummary: "Affiliate terms · Onboarding", hadPreviousSummary: false)
        XCTAssertTrue(didUpdate)
        let updated = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(updated.contains("## Summary"))
        XCTAssertTrue(updated.contains("Affiliate terms · Onboarding"))
    }

    @MainActor
    func testPersistMeetingSummaryRefreshesLiveFeedAndSkipsEmptyWebhooks() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PersistSummaryFeedTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let dataStore = DataStore(storeURLOverride: tempRoot.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: tempRoot)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: tempRoot),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: tempRoot)
        )
        appState.authManager.onActiveSessionChanged = nil

        let meetingID = UUID()
        let startedAt = Date().addingTimeInterval(-300)
        let endedAt = Date().addingTimeInterval(-60)
        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: startedAt,
                endedAt: endedAt,
                customTitle: "Creator Call",
                durationSeconds: 240,
                wordCount: 40
            )
            row.syncUpdatedAt = endedAt
            row.sourceDeviceID = "mac-local"
            context.insert(row)
        }
        let initialRow = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        appState.feedManager.record(initialRow)
        XCTAssertEqual(appState.feedManager.items.first?.metadata["notesPreview"], "")

        let session = CompletedMeetingSession(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            detectedApp: nil,
            suggestedTitle: "Creator Call",
            captureContext: .adHoc(title: "Creator Call", recordingOrigin: .manual),
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(text: "Affiliate terms look good.", speaker: .you, timestamp: startedAt.addingTimeInterval(5), mediaOffsetSeconds: 5)
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            bookmarks: []
        )

        // 1. Persisting empty summary with enhanced notes leaves summary nil and does not enqueue empty webhook.
        try await appState.persistMeetingSummaryForTesting(
            for: session,
            summary: "",
            enhancedNotes: "## Discussion\n- *You*: Affiliate terms look good. [0:05]"
        )
        let afterEmptyRow = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        XCTAssertNil(afterEmptyRow.summary)

        // 2. Persisting AI summary updates live feedManager immediately.
        try await appState.persistMeetingSummaryForTesting(
            for: session,
            summary: "Affiliate terms · Onboarding",
            enhancedNotes: "## Affiliate terms\n- **Split:** 20% recurring [0:05]\n\n## Onboarding\n- **Portal:** Self-serve [0:10]"
        )
        XCTAssertEqual(appState.feedManager.items.first?.metadata["notesPreview"], "Affiliate terms · Onboarding")
    }

    func testDeriveSummaryPrefersTopicHeadingsExcludingBoilerplate() {
        let markdown = """
        ## Context and Introductions
        - **Format:** Quick intro round [00:25]

        ## Affiliate terms
        - **Commission:** 20% recurring share for launch partners [04:10]

        ## Onboarding
        - **Checklist:** Self-serve creator setup flow [09:30]

        ## Payout timing
        - **Cadence:** Monthly payouts on the 5th [14:15]

        ## Next Steps
        - [ ] Xavier — Send partner agreement by Friday [18:00]
        """

        let gist = MeetingSummaryGist.deriveSummary(fromMarkdown: markdown, title: "Creator Call")
        XCTAssertEqual(gist, "Affiliate terms · Onboarding · Payout timing")
    }

    func testDeriveSummaryFallsBackToFirstSubstantiveBulletWhenOnlyGenericHeadingsExist() {
        let markdown = """
        ## Overview

        ## Key Discussion Points
        - **Target rate:** Aligned on $40/seat for the pilot [1:20]

        ## Next Steps
        - [ ] Maya — Send pricing sheet [1:45]
        """

        let gist = MeetingSummaryGist.deriveSummary(fromMarkdown: markdown, title: "Pricing Review")
        XCTAssertEqual(gist, "Target rate: Aligned on $40/seat for the pilot")
    }

    func testLocalSynthesizerProducesEmptySummaryLineAndNoOverviewNoise() {
        let generalTemplate = MeetingTemplate.builtInTemplates.first { $0.id == "default" }!
        let enhanced = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: "Claudathon Prep",
                durationSeconds: 3180,
                attendees: ["nik@redl.page", "thomas@specialtytokens.com"],
                humanNotes: "Split demo and backend work",
                transcriptLines: [
                    MeetingTranscriptLine(speakerLabel: "Speaker 1", text: "Yeah hmm because the thing we need to build is the demo.", offsetSeconds: 15),
                    MeetingTranscriptLine(speakerLabel: "Them", text: "Need to get the thing done person by person.", offsetSeconds: 45),
                ],
                template: generalTemplate
            )
        )

        XCTAssertEqual(enhanced.summaryLine, "")
        XCTAssertFalse(enhanced.markdown.contains("focused on"))
        XCTAssertFalse(enhanced.markdown.contains("## Overview"))
    }

    func testIntelligenceServiceDerivesSummaryFromMarkdownHeadings() async {
        let context = MeetingIntelligenceContext(
            title: "Creator Call",
            startedAt: Date(timeIntervalSince1970: 1_750_000_000),
            durationSeconds: 1380,
            appName: "Google Meet",
            attendees: ["Xavier Guida"],
            humanNotes: "",
            enhancedNotes: nil,
            transcriptLines: [
                MeetingTranscriptLine(speakerLabel: "Xavier", text: "Let's finalize affiliate terms and payout timing.", offsetSeconds: 30)
            ],
            bookmarks: []
        )

        let result = await MeetingIntelligenceService.enhance(
            context: context,
            template: MeetingTemplate.builtInTemplates[0],
            mode: .automatic,
            allowCloud: false,
            allowAppleIntelligence: false,
            directAIEnhancer: { _, _ in
                (
                    text: """
                    ## Affiliate terms
                    - **Split:** 20% recurring share [0:30]

                    ## Payout timing
                    - **Schedule:** Monthly NET-15 [0:30]

                    ## Next Steps
                    - [ ] Xavier — Share final contract [0:30]
                    """,
                    engineLabel: "Mock AI"
                )
            }
        )

        XCTAssertEqual(result.summaryLine, "Affiliate terms · Payout timing")
    }

    @MainActor
    func testFeedManagerUpgradesLegacyNoiseSummaryFromEnhancedNotes() {
        let feedManager = FeedManager()
        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 1_750_000_000),
            customTitle: "Creator Call",
            durationSeconds: 1380,
            wordCount: 420
        )
        meeting.summary = "Creator Call with Xavier Guida, mail@sourcetms.com (23m) focused on work, company, get, out."
        meeting.enhancedNotes = """
        ## Affiliate terms
        - **Terms:** 20% recurring partner split [02:10]

        ## Onboarding
        - **Launch:** Self-serve partner portal [08:40]

        ## Next Steps
        - [ ] Send agreement
        """

        feedManager.record(meeting)
        XCTAssertEqual(feedManager.items.first?.metadata["notesPreview"], "Affiliate terms · Onboarding")
        XCTAssertEqual(feedManager.items.first?.metadata["hasNotes"], "1")

        let noisyOnly = MeetingEntry(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 1_750_001_000),
            customTitle: "Nik x Thomas {UDR}",
            durationSeconds: 2100,
            wordCount: 300
        )
        noisyOnly.summary = "Meeting · Nov 30 at 9:07 AM with Speaker 1, Them, Thomas (34m) focused on get, need, build, hmm."
        feedManager.record(noisyOnly)
        let noisyItem = feedManager.items.first { $0.id == noisyOnly.id }
        XCTAssertEqual(noisyItem?.metadata["notesPreview"], "")
        XCTAssertEqual(noisyItem?.metadata["hasNotes"], "0")
    }
}
