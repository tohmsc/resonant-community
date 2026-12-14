import Foundation
import XCTest
@testable import Resonant

final class MeetingLocalIntelligenceTests: XCTestCase {

    func testSynthesizerPreservesHumanAnchorsAddsTimestampCitationsAndExtractsActionItems() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let lines = [
            MeetingTranscriptLine(
                speakerLabel: "You",
                text: "Let's finalize Q3 infrastructure budget and cut cold start latency by 40 percent.",
                offsetSeconds: 22
            ),
            MeetingTranscriptLine(
                speakerLabel: "Alex",
                text: "We decided to defer the legacy billing migration until October so mobile ships on time.",
                offsetSeconds: 68
            ),
            MeetingTranscriptLine(
                speakerLabel: "Alex",
                text: "I will send the updated pricing sheet by Friday.",
                offsetSeconds: 135
            ),
            MeetingTranscriptLine(
                speakerLabel: "You",
                text: "Watch out for a blocker on App Store notarization credentials.",
                offsetSeconds: 185
            ),
        ]
        let bookmarks = [
            MeetingBookmark(timestampSeconds: 68, label: "Billing deferral"),
        ]

        let input = LocalMeetingNoteSynthesizer.Input(
            title: "Q3 Launch Readiness",
            startedAt: start,
            durationSeconds: 240,
            attendees: ["You", "Alex"],
            humanNotes: """
            Q3 infrastructure budget & cold start latency
            defer legacy billing migration
            - [ ] Follow up with finance
            """,
            transcriptLines: lines,
            bookmarks: bookmarks,
            template: MeetingTemplate.builtInTemplates[0]
        )

        let enhanced = LocalMeetingNoteSynthesizer.synthesize(input)
        XCTAssertTrue(enhanced.markdown.contains("**Q3 infrastructure budget & cold start latency**"))
        XCTAssertTrue(enhanced.markdown.contains("[0:22]"))
        XCTAssertTrue(enhanced.markdown.contains("[1:08]"))
        XCTAssertTrue(enhanced.markdown.contains("## Bookmarked Moments"))
        XCTAssertTrue(enhanced.markdown.contains("Billing deferral"))

        let offsets = MeetingEnhancedNotes.extractTimestampOffsets(from: enhanced.markdown)
        XCTAssertTrue(offsets.contains(22))
        XCTAssertTrue(offsets.contains(68))

        XCTAssertFalse(enhanced.actionItems.isEmpty)
        XCTAssertTrue(enhanced.actionItems.contains { $0.text.lowercased().contains("finance") })
        XCTAssertTrue(enhanced.actionItems.contains {
            ($0.owner?.contains("Alex") == true) && ($0.dueDate?.lowercased().contains("friday") == true)
        })
    }

    func testSynthesizerHandlesAllBuiltInTemplatesCleanly() {
        let lines = [
            MeetingTranscriptLine(speakerLabel: "You", text: "Completed onboarding redesign.", offsetSeconds: 10),
            MeetingTranscriptLine(speakerLabel: "Sam", text: "Blocked on CI runner quota.", offsetSeconds: 45),
        ]

        for template in MeetingTemplate.builtInTemplates {
            let input = LocalMeetingNoteSynthesizer.Input(
                title: template.name,
                durationSeconds: 120,
                attendees: ["You", "Sam"],
                humanNotes: "onboarding redesign",
                transcriptLines: lines,
                template: template
            )
            let enhanced = LocalMeetingNoteSynthesizer.synthesize(input)
            XCTAssertFalse(enhanced.markdown.isEmpty, "Empty markdown for template \(template.id)")
            XCTAssertEqual(enhanced.templateID, template.id)
            XCTAssertEqual(enhanced.templateName, template.name)
        }
    }

    func testTimestampOffsetParserSupportsMinutesAndHours() {
        let sample = "Discussed metrics [0:42], then architecture [12:09], and wrap-up [1:02:05]."
        let offsets = MeetingEnhancedNotes.extractTimestampOffsets(from: sample)
        XCTAssertEqual(offsets, [42, 729, 3725])
    }

    func testAskMeetingRecipesAndGroundedQAAvoidHallucination() {
        let context = LocalMeetingQAEngine.Context(
            title: "Architecture Review",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 600,
            attendees: ["You", "Maya"],
            humanNotes: "- **Cache key**: keep tenant prefix",
            enhancedNotes: "## Decisions\n- Approved shared Parakeet weight reuse [1:15]",
            transcriptLines: [
                MeetingTranscriptLine(speakerLabel: "Maya", text: "We agreed to reuse the shared Parakeet model across channels.", offsetSeconds: 75),
                MeetingTranscriptLine(speakerLabel: "You", text: "I will benchmark memory usage before Thursday.", offsetSeconds: 140),
                MeetingTranscriptLine(speakerLabel: "Maya", text: "The main risk is macOS 14 compatibility if FluidAudio APIs shift.", offsetSeconds: 210),
            ],
            bookmarks: [MeetingBookmark(timestampSeconds: 75, label: "Shared model decision")]
        )

        for recipe in MeetingAskRecipe.allCases {
            let result = LocalMeetingQAEngine.answer(question: recipe.prompt, recipe: recipe, context: context)
            XCTAssertFalse(result.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           "Recipe \(recipe.id) produced empty answer")
        }

        let targeted = LocalMeetingQAEngine.answer(
            question: "What was decided about Parakeet model reuse?",
            recipe: nil,
            context: context
        )
        XCTAssertTrue(targeted.answer.contains("[1:15]"))
        XCTAssertFalse(targeted.citations.isEmpty)

        let missingTopic = LocalMeetingQAEngine.answer(
            question: "What did we say about Kubernetes Helm charts?",
            recipe: nil,
            context: context
        )
        XCTAssertTrue(
            missingTopic.answer.lowercased().contains("didn't find") ||
            missingTopic.answer.lowercased().contains("couldn't find") ||
            missingTopic.answer.lowercased().contains("not mentioned")
        )
        XCTAssertTrue(missingTopic.citations.isEmpty)
    }

    func testEchoSuppressorFixesShortSystemSubsetFalsePositiveAndLiveEchoFilterWorks() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Short 1-word system utterance ("yeah") must NOT suppress a 6-word user utterance containing "yeah"
        let mic = MeetingUtterance(
            text: "yeah let's deploy the release tomorrow",
            speaker: .you,
            timestamp: t0
        )
        let shortSys = MeetingUtterance(text: "yeah", speaker: .them, timestamp: t0)
        var micKeep = [mic]
        MeetingEchoSuppressor.suppress(micUtterances: &micKeep, systemUtterances: [shortSys])
        XCTAssertEqual(micKeep.count, 1)

        // Real live echo bleed (>= minimumWordCount matching recent system utterance) IS suppressed
        let liveFilter = MeetingLiveEchoFilter(retentionSeconds: 15)
        let remoteSpeech = MeetingUtterance(
            text: "Please share the updated quarterly forecast before the board meeting",
            speaker: .them,
            timestamp: t0
        )
        liveFilter.recordSystemUtterance(remoteSpeech)

        let micBleed = MeetingUtterance(
            text: "Please share the updated quarterly forecast",
            speaker: .you,
            timestamp: t0.addingTimeInterval(0.6)
        )
        let micOwnSpeech = MeetingUtterance(
            text: "Sure I can send that deck right after lunch today",
            speaker: .you,
            timestamp: t0.addingTimeInterval(0.8)
        )

        XCTAssertTrue(liveFilter.shouldSuppressMicUtterance(micBleed))
        XCTAssertFalse(liveFilter.shouldSuppressMicUtterance(micOwnSpeech))
    }

    func testAcousticSplitIndexCutsInsideLowEnergyValleyBetweenSoftAndHardLimits() {
        // Below softStart: should not cut yet.
        let shortSpeech = [Float](repeating: 0.25, count: 16_000 * 3)
        XCTAssertNil(MeetingStreamingTranscriber.findAcousticSplitIndex(in: shortSpeech))

        // Build 6.0 seconds at 16kHz with a silent pause valley between 4.8s and 5.1s
        let sampleRate = 16_000
        var samples = [Float](repeating: 0.25, count: sampleRate * 6)
        let valleyStart = Int(Double(sampleRate) * 4.8)
        let valleyEnd = Int(Double(sampleRate) * 5.1)
        for i in valleyStart..<valleyEnd {
            samples[i] = 0.0
        }

        let cut = MeetingStreamingTranscriber.findAcousticSplitIndex(in: samples)
        XCTAssertNotNil(cut)
        if let cut {
            XCTAssertGreaterThanOrEqual(cut, valleyStart)
            XCTAssertLessThanOrEqual(cut, valleyEnd)
        }
    }

    func testNotesOnlySynthesisIncludesDecisionsDirectlyWithoutDanglingReferences() {
        let standupTemplate = MeetingTemplate.builtInTemplates.first { $0.id == "standup" }!
        let generalTemplate = MeetingTemplate.builtInTemplates.first { $0.id == "default" }!
        let humanNotes = """
        - Decision: Ship v1 on Monday
        - I will send the release checklist by Friday
        """

        let standup = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: "Morning Standup",
                humanNotes: humanNotes,
                transcriptLines: [],
                template: standupTemplate
            )
        )
        XCTAssertFalse(standup.markdown.contains("Covered under your anchored notes above"))
        XCTAssertFalse(standup.markdown.contains("## Your Notes, Expanded"))
        XCTAssertTrue(standup.markdown.contains("Decision: Ship v1 on Monday"))
        XCTAssertTrue(standup.markdown.contains("send the release checklist by Friday"))

        let general = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: "Weekly Plan",
                humanNotes: humanNotes,
                transcriptLines: [],
                template: generalTemplate
            )
        )
        XCTAssertFalse(general.markdown.contains("Covered under your anchored notes above"))
        XCTAssertFalse(general.markdown.contains("## Your Notes, Expanded"))
        XCTAssertTrue(general.markdown.contains("Decision: Ship v1 on Monday"))
        XCTAssertTrue(general.markdown.contains("send the release checklist by Friday"))

        let actionOnlyStandup = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: "Action Only Standup",
                humanNotes: "- I will send the release checklist by Friday",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        XCTAssertEqual(
            actionOnlyStandup.markdown
                .components(separatedBy: "send the release checklist by Friday")
                .count - 1,
            1
        )
        XCTAssertTrue(actionOnlyStandup.markdown.contains("## Immediate Actions"))
        XCTAssertFalse(actionOnlyStandup.markdown.contains("## Notes\n- **I will send the release checklist by Friday**"))
    }

    func testTranscriptBackedSynthesisMergesHumanAndTranscriptSpecializedSectionsWithoutDuplication() {
        let fullTemplate = MeetingTemplate(
            id: "full_test",
            name: "Full Merge Template",
            summary: "Test template",
            iconName: "doc.text",
            isBuiltIn: false,
            autoMatchKeywords: [],
            sections: [
                .init(id: "key", title: "Key Discussion Points", guidance: "Discussion", kind: .keyPoints),
                .init(id: "decisions", title: "Decisions", guidance: "Decisions", kind: .decisions),
                .init(id: "blockers", title: "Blockers & Risks", guidance: "Blockers", kind: .blockers),
                .init(id: "questions", title: "Open Questions", guidance: "Questions", kind: .questions),
                .init(id: "actions", title: "Action Items", guidance: "Actions", kind: .actionItems),
            ]
        )
        let lines = [
            MeetingTranscriptLine(
                speakerLabel: "You",
                text: "We decided to defer the mobile SDK upgrade until October.",
                offsetSeconds: 20
            ),
            MeetingTranscriptLine(
                speakerLabel: "Sam",
                text: "We agreed to ship the Q4 billing patch on Tuesday.",
                offsetSeconds: 45
            ),
            MeetingTranscriptLine(
                speakerLabel: "Sam",
                text: "We are blocked on Apple notarization credentials.",
                offsetSeconds: 80
            ),
            MeetingTranscriptLine(
                speakerLabel: "You",
                text: "Open question: should onboarding trial stay 14 days?",
                offsetSeconds: 115
            ),
        ]
        let enhanced = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: "Weekly Sync",
                durationSeconds: 300,
                attendees: ["You", "Sam"],
                humanNotes: """
                - Decision: Prioritize enterprise escalation dashboard
                - Decision: Ship the Q4 billing patch on Tuesday
                - Blocker: Security audit sign-off still pending
                - Question: Do we need EU data residency in Q1?
                """,
                transcriptLines: lines,
                template: fullTemplate
            )
        )

        func sectionBody(_ heading: String, in markdown: String) -> String {
            markdown
                .components(separatedBy: "\n\n")
                .first { $0.hasPrefix("## \(heading)\n") } ?? ""
        }

        let decisionsSection = sectionBody("Decisions", in: enhanced.markdown)
        let blockersSection = sectionBody("Blockers & Risks", in: enhanced.markdown)
        let questionsSection = sectionBody("Open Questions", in: enhanced.markdown)

        XCTAssertTrue(decisionsSection.contains("- **Decision: Prioritize enterprise escalation dashboard**"))
        XCTAssertTrue(decisionsSection.contains("defer the mobile SDK upgrade"))
        XCTAssertEqual(
            decisionsSection.components(separatedBy: "Q4 billing patch on Tuesday").count - 1,
            1
        )
        XCTAssertTrue(blockersSection.contains("- **Blocker: Security audit sign-off still pending**"))
        XCTAssertTrue(blockersSection.contains("Apple notarization credentials"))
        XCTAssertTrue(questionsSection.contains("- **Question: Do we need EU data residency in Q1?**"))
        XCTAssertTrue(questionsSection.contains("onboarding trial stay 14 days?"))

        // When a transcript decision survives outside Your Notes, Expanded (top 2) into ## Decisions,
        // the matching human anchor is deduplicated so ## Decisions renders it once with transcript attribution.
        let overflowLines = [
            MeetingTranscriptLine(
                speakerLabel: "You",
                text: "Confirmed we will ship the Q4 billing patch on Tuesday",
                offsetSeconds: 10
            ),
            MeetingTranscriptLine(
                speakerLabel: "You",
                text: "Finalized plan to ship the Q4 billing patch on Tuesday",
                offsetSeconds: 20
            ),
            MeetingTranscriptLine(
                speakerLabel: "Sam",
                text: "Agreed with the finance and engineering leads to ship the Q4 billing patch on Tuesday.",
                offsetSeconds: 30
            ),
        ]
        let deduplicated = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: "Deduplication Check",
                durationSeconds: 120,
                attendees: ["You", "Sam"],
                humanNotes: "- Decision: Ship the Q4 billing patch on Tuesday",
                transcriptLines: overflowLines,
                template: fullTemplate
            )
        )
        let deduplicatedDecisions = sectionBody("Decisions", in: deduplicated.markdown)
        XCTAssertEqual(
            deduplicatedDecisions.components(separatedBy: "Q4 billing patch on Tuesday").count - 1,
            1
        )
        XCTAssertTrue(deduplicatedDecisions.contains("*(Sam)*"))

        // Distinct temporal details ("Tuesday" vs "Thursday") must NOT suppress the human decision.
        let differentDayLines = [
            overflowLines[0],
            overflowLines[1],
            MeetingTranscriptLine(
                speakerLabel: "Sam",
                text: "Agreed with the finance and engineering leads to ship the Q4 billing patch on Thursday.",
                offsetSeconds: 30
            ),
        ]
        let preservedDifferentDay = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: "Distinct Day Check",
                durationSeconds: 120,
                attendees: ["You", "Sam"],
                humanNotes: "- Decision: Ship the Q4 billing patch on Tuesday",
                transcriptLines: differentDayLines,
                template: fullTemplate
            )
        )
        let preservedDecisions = sectionBody("Decisions", in: preservedDifferentDay.markdown)
        XCTAssertTrue(preservedDecisions.contains("Tuesday"))
        XCTAssertTrue(preservedDecisions.contains("Thursday"))

        // Conflicting time + meridiem ("9 am" vs "9 pm") must NOT suppress the human decision.
        let timeConflictLines = [
            MeetingTranscriptLine(
                speakerLabel: "You",
                text: "Confirmed we will ship the billing patch at 9 am",
                offsetSeconds: 10
            ),
            MeetingTranscriptLine(
                speakerLabel: "You",
                text: "Finalized plan to ship the billing patch at 9 am",
                offsetSeconds: 20
            ),
            MeetingTranscriptLine(
                speakerLabel: "Sam",
                text: "Agreed with the finance and engineering leads to ship the billing patch at 9 pm.",
                offsetSeconds: 30
            ),
        ]
        let preservedDifferentTime = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: "Distinct Meridiem Check",
                durationSeconds: 120,
                attendees: ["You", "Sam"],
                humanNotes: "- Decision: Ship the billing patch at 9 am",
                transcriptLines: timeConflictLines,
                template: fullTemplate
            )
        )
        let timeDecisions = sectionBody("Decisions", in: preservedDifferentTime.markdown)
        XCTAssertTrue(timeDecisions.contains("9 am"))
        XCTAssertTrue(timeDecisions.contains("9 pm"))
    }

    func testTranscriptBackedSynthesisSurfacesUnusedHumanNotesInKeyPointsSection() {
        let oneOnOneTemplate = MeetingTemplate.builtInTemplates.first { $0.id == "one_on_one" }!
        let lines = [
            MeetingTranscriptLine(
                speakerLabel: "You",
                text: "Completed onboarding redesign.",
                offsetSeconds: 10
            ),
            MeetingTranscriptLine(
                speakerLabel: "Sam",
                text: "Blocked on CI runner quota.",
                offsetSeconds: 45
            ),
        ]
        let input = LocalMeetingNoteSynthesizer.Input(
            title: "Weekly 1:1",
            durationSeconds: 120,
            attendees: ["You", "Sam"],
            humanNotes: """
            onboarding redesign
            Discuss Q4 enterprise support SLA targets
            """,
            transcriptLines: lines,
            template: oneOnOneTemplate
        )

        let enhanced = LocalMeetingNoteSynthesizer.synthesize(input)
        XCTAssertFalse(enhanced.markdown.contains("*No additional discussion points captured.*"))
        XCTAssertTrue(enhanced.markdown.contains("## Progress & Wins\n- **Discuss Q4 enterprise support SLA targets**"))

        // When all transcript lines are consumed by anchor expansion, unused human notes still populate the template section.
        let consumedOnly = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: "Weekly 1:1",
                durationSeconds: 120,
                attendees: ["You", "Sam"],
                humanNotes: """
                onboarding redesign
                Discuss Q4 enterprise support SLA targets
                """,
                transcriptLines: [lines[0]],
                template: oneOnOneTemplate
            )
        )
        XCTAssertFalse(consumedOnly.markdown.contains("*No additional discussion points captured.*"))
        XCTAssertTrue(consumedOnly.markdown.contains("## Progress & Wins\n- **Discuss Q4 enterprise support SLA targets**"))
    }

    func testActionItemExtractorRejectsNoiseDisambiguatesOwnersAndAIReplacesLocalBaseline() async {
        let lines = [
            MeetingTranscriptLine(
                speakerLabel: "You",
                text: "That should be fine. We don't need to change it. This won't go down the road until Q4.",
                offsetSeconds: 10
            ),
            MeetingTranscriptLine(
                speakerLabel: "You",
                text: "I'll be honest, I'll be on my own today. We'll see. Can you hear me? Could you repeat that?",
                offsetSeconds: 25
            ),
            MeetingTranscriptLine(
                speakerLabel: "Alex",
                text: "We already sent the contract yesterday. We discussed it today.",
                offsetSeconds: 40
            ),
            MeetingTranscriptLine(
                speakerLabel: "You",
                text: "I will send the deck to Sara by Friday.",
                offsetSeconds: 65
            ),
            MeetingTranscriptLine(
                speakerLabel: "You",
                text: "Alex, can you review the spec by EOD?",
                offsetSeconds: 95
            ),
            MeetingTranscriptLine(
                speakerLabel: "You",
                text: "I'll send the deck to Sara by Friday.",
                offsetSeconds: 110
            ),
        ]

        let extracted = MeetingActionItemExtractor.extractLocal(
            humanAnchors: ["[ ] Email Alex", "Note: Background context only"],
            lines: lines,
            attendees: ["You", "Alex", "Sara"]
        )
        XCTAssertEqual(extracted.count, 3)
        XCTAssertEqual(extracted[0].text, "Email Alex")
        XCTAssertNil(extracted[0].owner)
        XCTAssertTrue(extracted[1].text.contains("send the deck to Sara"))
        XCTAssertEqual(extracted[1].owner, "You")
        XCTAssertEqual(extracted[1].dueDate, "Friday")
        XCTAssertTrue(extracted[2].text.contains("review the spec"))
        XCTAssertEqual(extracted[2].owner, "Alex")
        XCTAssertEqual(extracted[2].dueDate, "EOD")

        let parsedParens = MeetingActionItemExtractor.extractFromMarkdown(
            "## Next Steps\n- [ ] Fix auth bug (iOS) [1:05]",
            template: MeetingTemplate.builtInTemplates[0],
            transcriptLines: lines,
            attendees: ["You", "Alex"]
        )
        XCTAssertEqual(parsedParens.first?.text, "Fix auth bug (iOS)")
        XCTAssertNil(parsedParens.first?.dueDate)

        // Mock direct AI enhancement replaces localBaseline.actionItems with AI-parsed structured items.
        let context = MeetingIntelligenceContext(
            title: "Pricing Review",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 180,
            appName: "Zoom",
            attendees: ["You", "Maya"],
            humanNotes: "",
            enhancedNotes: nil,
            transcriptLines: [
                MeetingTranscriptLine(speakerLabel: "Maya", text: "I will send the pricing sheet by Friday.", offsetSeconds: 80)
            ],
            bookmarks: []
        )
        let aiEnhanced = await MeetingIntelligenceService.enhance(
            context: context,
            template: MeetingTemplate.builtInTemplates[0],
            mode: .automatic,
            allowCloud: false,
            allowAppleIntelligence: false,
            directAIEnhancer: { _, _ in
                (
                    text: "## Pricing\n- **Target rate:** Aligned on $40/seat [1:20]\n\n## Next Steps\n- [ ] **Maya** — Send pricing sheet (due Friday) [1:20]",
                    engineLabel: "Mock AI"
                )
            }
        )
        XCTAssertEqual(aiEnhanced.actionItems.count, 1)
        XCTAssertEqual(aiEnhanced.actionItems[0].owner, "Maya")
        XCTAssertEqual(aiEnhanced.actionItems[0].text, "Send pricing sheet")
        XCTAssertEqual(aiEnhanced.actionItems[0].dueDate, "Friday")
        XCTAssertEqual(aiEnhanced.actionItems[0].sourceTimestamp, 80)

        // Toggle AI-formatted markdown line in place.
        var items = aiEnhanced.actionItems
        var md: String? = aiEnhanced.markdown
        XCTAssertTrue(MeetingTranscriptSupport.applyActionItemToggle(items[0], items: &items, enhancedNotes: &md))
        XCTAssertTrue(items[0].isCompleted)
        XCTAssertTrue(md?.contains("- [x] **Maya** — Send pricing sheet (due Friday) [1:20]") == true)

        // When AI outputs *No action items.*, heuristic baseline items are cleared.
        let clearedEnhanced = await MeetingIntelligenceService.enhance(
            context: context,
            template: MeetingTemplate.builtInTemplates[0],
            mode: .automatic,
            allowCloud: false,
            allowAppleIntelligence: false,
            directAIEnhancer: { _, _ in
                (
                    text: "## Pricing\n- **Discussion:** Casual chat only [1:20]\n\n## Next Steps\n*No action items.*",
                    engineLabel: "Mock AI"
                )
            }
        )
        XCTAssertTrue(clearedEnhanced.actionItems.isEmpty)
    }
}
