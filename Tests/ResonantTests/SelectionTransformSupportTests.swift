import XCTest
@testable import Resonant

@MainActor
final class SelectionTransformSupportTests: XCTestCase {

    // MARK: - Command-safe transcript

    func testCommandSafeTranscriptRescuesSpokenLayoutAndITNRewrites() {
        let bulletCommand = SelectionTransformSupport.commandSafeTranscript(
            rawTranscript: "um make bullet point",
            fallbackProcessed: "Make"
        )
        XCTAssertEqual(bulletCommand, "make bullet point")

        let itnCommand = SelectionTransformSupport.commandSafeTranscript(
            rawTranscript: "do it for companies",
            fallbackProcessed: "Do it 4 companies"
        )
        XCTAssertEqual(itnCommand, "do it for companies")

        let fallbackOnly = SelectionTransformSupport.commandSafeTranscript(
            rawTranscript: "",
            fallbackProcessed: "Make shorter"
        )
        XCTAssertEqual(fallbackOnly, "Make shorter")
    }

    // MARK: - Surrounding context

    func testSurroundingContextSlicesWithRangeAndSubstringFallback() {
        let field = "Intro paragraph before.\nHi Thomas, please review the deck.\nBest, Alex"
        let selection = "Hi Thomas, please review the deck."
        let nsRange = (field as NSString).range(of: selection)
        let exact = SelectionTransformSupport.surroundingContext(
            focusedFieldContent: field,
            selectedText: selection,
            selectedRange: SelectionRange(location: nsRange.location, length: nsRange.length),
            maxContextCharacters: 20
        )
        XCTAssertEqual(exact.before, "o paragraph before.\n")
        XCTAssertEqual(exact.after, "\nBest, Alex")

        let noRangeFallback = SelectionTransformSupport.surroundingContext(
            focusedFieldContent: field,
            selectedText: selection,
            selectedRange: nil,
            maxContextCharacters: 50
        )
        XCTAssertEqual(noRangeFallback.before, "Intro paragraph before.\n")
        XCTAssertEqual(noRangeFallback.after, "\nBest, Alex")

        let emptySurrounding = SelectionTransformSupport.surroundingContext(
            focusedFieldContent: "   \(selection)   ",
            selectedText: selection,
            selectedRange: nil
        )
        XCTAssertNil(emptySurrounding.before)
        XCTAssertNil(emptySurrounding.after)
    }

    // MARK: - Phonetic & homophone matching

    func testFindPhoneticTargetRangeHandlesExactHomophoneAndSoundexMatches() {
        let greeting = "Hi Thomas, glad you could make it."
        let hiRange = SelectionTransformSupport.findPhoneticTargetRange(for: "high", in: greeting)
        XCTAssertEqual(hiRange.map { String(greeting[$0]) }, "Hi")

        let sentence = "We should write the draft over there first."
        XCTAssertEqual(
            SelectionTransformSupport.findPhoneticTargetRange(for: "their", in: sentence).map { String(sentence[$0]) },
            "there"
        )
        XCTAssertEqual(
            SelectionTransformSupport.findPhoneticTargetRange(for: "right", in: sentence).map { String(sentence[$0]) },
            "write"
        )

        let phoneticSample = "Please contact Jonathon tomorrow."
        XCTAssertEqual(
            SelectionTransformSupport.findPhoneticTargetRange(for: "Jonathan", in: phoneticSample).map { String(phoneticSample[$0]) },
            "Jonathon"
        )

        XCTAssertNil(SelectionTransformSupport.findPhoneticTargetRange(for: "banana", in: greeting))
    }

    // MARK: - Deterministic local fast-paths

    func testLocalFastPathHandlesCaseDashesEmojisSortAndHomophoneSubstitutions() {
        let upper = SelectionTransformSupport.applyLocalFastPath(
            command: "all caps please",
            selectedText: "Ship today"
        )
        XCTAssertEqual(upper, .init(text: "SHIP TODAY", kind: "case"))

        // Trailing/leading boundary whitespace on the selection is preserved.
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "all caps", selectedText: "hello "),
            .init(text: "HELLO ", kind: "case")
        )
        XCTAssertEqual(
            SelectionTransformSupport.preservingBoundaryWhitespace(of: "  Hi! \n", in: "Hello!"),
            "  Hello! \n"
        )

        let lower = SelectionTransformSupport.applyLocalFastPath(
            command: "make this lowercase",
            selectedText: "Ship Today"
        )
        XCTAssertEqual(lower, .init(text: "ship today", kind: "case"))

        let title = SelectionTransformSupport.applyLocalFastPath(
            command: "title case",
            selectedText: "ship the report on tuesday"
        )
        XCTAssertEqual(title, .init(text: "Ship the Report on Tuesday", kind: "case"))

        let noDashes = SelectionTransformSupport.applyLocalFastPath(
            command: "remove all em dashes",
            selectedText: "One — two"
        )
        XCTAssertEqual(noDashes?.kind, "remove_dashes")
        XCTAssertFalse(noDashes?.text.contains("—") ?? true)

        // Removing em dashes leaves en-dash numeric ranges untouched.
        XCTAssertNil(
            SelectionTransformSupport.applyLocalFastPath(
                command: "remove all em dashes",
                selectedText: "Roadmap 2019–2024"
            )
        )
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(
                command: "remove em dashes",
                selectedText: "Update — 2019–2024 "
            ),
            .init(text: "Update, 2019–2024 ", kind: "remove_dashes")
        )

        let noEmojis = SelectionTransformSupport.applyLocalFastPath(
            command: "remove emojis",
            selectedText: "Launched today! 🚀"
        )
        XCTAssertEqual(noEmojis, .init(text: "Launched today!", kind: "remove_emojis"))

        // Keycap emoji clusters are removed cleanly and script ZWJs remain intact.
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(
                command: "remove emojis",
                selectedText: "1️⃣ क\u{200D}ष"
            ),
            .init(text: "क\u{200D}ष", kind: "remove_emojis")
        )

        let sorted = SelectionTransformSupport.applyLocalFastPath(
            command: "sort alphabetically",
            selectedText: "Pear\nApple\nBanana"
        )
        XCTAssertEqual(sorted, .init(text: "Apple\nBanana\nPear", kind: "sort_lines"))
        XCTAssertTrue(
            SelectionTransformSupport.matchesMechanicalFastPathCommand(
                "sort alphabetically",
                selectedText: "Pear\nApple"
            )
        )

        // Numbered lists skip deterministic line-sort so the LLM preserves numbering.
        XCTAssertNil(
            SelectionTransformSupport.applyLocalFastPath(
                command: "sort alphabetically",
                selectedText: "2. Pear\n1. Apple"
            )
        )

        let greeting = "Hi Thomas,\n\nThanks for following up."
        let homophoneSwap = SelectionTransformSupport.applyLocalFastPath(
            command: "change it instead of high to dear",
            selectedText: greeting
        )
        XCTAssertEqual(homophoneSwap, .init(text: "Dear Thomas,\n\nThanks for following up.", kind: "substitution"))

        let directSwap = SelectionTransformSupport.applyLocalFastPath(
            command: "change high to dear",
            selectedText: greeting
        )
        XCTAssertEqual(directSwap, .init(text: "Dear Thomas,\n\nThanks for following up.", kind: "substitution"))

        let exactSwap = SelectionTransformSupport.applyLocalFastPath(
            command: "replace hi with hello",
            selectedText: greeting
        )
        XCTAssertEqual(exactSwap, .init(text: "Hello Thomas,\n\nThanks for following up.", kind: "substitution"))

        // Ambiguous phonetic matches across multiple distinct spellings defer to the LLM.
        XCTAssertNil(
            SelectionTransformSupport.applyLocalFastPath(
                command: "change two to three",
                selectedText: "Too many to count"
            )
        )

        // Chained commands defer to the LLM rather than partially transforming locally.
        XCTAssertNil(
            SelectionTransformSupport.applyLocalFastPath(
                command: "change high to dear and make it shorter",
                selectedText: greeting
            )
        )
    }

    func testLocalFastPathHandlesBulletsNumberedListsUnbulletAndParagraphJoins() {
        let lines = "Ship release notes\nFollow up with design\nConfirm billing"
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "make bullet points", selectedText: lines),
            .init(text: "- Ship release notes\n- Follow up with design\n- Confirm billing", kind: "bullet_list")
        )
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "make a numbered list", selectedText: lines),
            .init(text: "1. Ship release notes\n2. Follow up with design\n3. Confirm billing", kind: "numbered_list")
        )
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "make a numbered list", selectedText: "  A\nB "),
            .init(text: "  1. A\n2. B ", kind: "numbered_list")
        )
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "make bullet points", selectedText: "  one\n  two"),
            .init(text: "  - one\n  - two", kind: "bullet_list")
        )
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "make a numbered list", selectedText: "\n  one\n    two\n"),
            .init(text: "\n  1. one\n    2. two\n", kind: "numbered_list")
        )
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "make a numbered list", selectedText: "  - one\n  - two"),
            .init(text: "  1. one\n  2. two", kind: "numbered_list")
        )
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "make bullet points", selectedText: "\u{00A0}one\n\u{00A0}two"),
            .init(text: "\u{00A0}- one\n\u{00A0}- two", kind: "bullet_list")
        )

        let singleParagraph = "Revenue grew 20% in Q2. Churn dropped to 1.8%. We closed three deals."
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "make bullet points", selectedText: singleParagraph),
            .init(text: "- Revenue grew 20% in Q2.\n- Churn dropped to 1.8%.\n- We closed three deals.", kind: "bullet_list")
        )
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "numbered list", selectedText: singleParagraph),
            .init(text: "1. Revenue grew 20% in Q2.\n2. Churn dropped to 1.8%.\n3. We closed three deals.", kind: "numbered_list")
        )

        // Constrained summaries and multi-paragraph selections defer to the LLM.
        XCTAssertNil(
            SelectionTransformSupport.applyLocalFastPath(
                command: "summarize into 3 bullet points",
                selectedText: singleParagraph
            )
        )
        XCTAssertNil(
            SelectionTransformSupport.applyLocalFastPath(
                command: "make bullet points",
                selectedText: "First paragraph.\n\nSecond paragraph."
            )
        )

        let bulletedSentences = "- Revenue grew in Q2.\n- Churn dropped.\n- Three deals closed."
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "remove bullet points", selectedText: bulletedSentences),
            .init(text: "Revenue grew in Q2.\nChurn dropped.\nThree deals closed.", kind: "remove_bullets")
        )
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "unbullet", selectedText: bulletedSentences),
            .init(text: "Revenue grew in Q2.\nChurn dropped.\nThree deals closed.", kind: "remove_bullets")
        )
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "join into one paragraph", selectedText: bulletedSentences),
            .init(text: "Revenue grew in Q2. Churn dropped. Three deals closed.", kind: "join_paragraph")
        )

        // Fragment bullets without sentence punctuation defer to the LLM so they can be woven naturally.
        let fragmentBullets = "- Apples\n- Bananas"
        XCTAssertNil(
            SelectionTransformSupport.applyLocalFastPath(
                command: "join into one paragraph",
                selectedText: fragmentBullets
            )
        )
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "remove line breaks", selectedText: "Line one\nLine two"),
            .init(text: "Line one Line two", kind: "join_paragraph")
        )
    }

    // MARK: - AI Engine resolution & response parsing

    func testSelectionTransformResolverExcludesCLIAndEnforcesHIPAA() {
        let cli = DetectedCLI(id: "claude", name: "Claude Code", path: "/usr/local/bin/claude")

        let allAvailable = AICapabilities(
            appleIntelligenceAvailable: true,
            appleIntelligenceReason: nil,
            byokConfigured: true,
            byokProvider: .openai,
            byokModel: "gpt-4.1-mini",
            byokBaseURL: "",
            localAIReachable: true,
            localAIPreset: .ollama,
            localAIEndpointURL: "http://127.0.0.1:11434/v1",
            localAIModel: "llama3.2",
            detectedLocalModels: ["llama3.2"],
            detectedCLIs: [cli],
            preferredCLI: .auto,
            useCLIInAuto: true,
            hipaaMode: false,
            localAIUsedAutodetectedLoopback: false
        )
        XCTAssertEqual(
            AIEngineResolver.resolve(mode: .auto, task: .selectionTransform, capabilities: allAvailable).engineId,
            "byok"
        )
        XCTAssertEqual(
            AIEngineResolver.resolve(mode: .cli, task: .selectionTransform, capabilities: allAvailable).engineId,
            "apple"
        )

        let cliOnlyInAuto = AICapabilities(
            appleIntelligenceAvailable: false,
            appleIntelligenceReason: "Unavailable",
            byokConfigured: false,
            byokProvider: .anthropic,
            byokModel: "",
            byokBaseURL: "",
            localAIReachable: false,
            localAIPreset: .ollama,
            localAIEndpointURL: "http://127.0.0.1:11434/v1",
            localAIModel: "llama3.2",
            detectedLocalModels: [],
            detectedCLIs: [cli],
            preferredCLI: .auto,
            useCLIInAuto: true,
            hipaaMode: false,
            localAIUsedAutodetectedLoopback: false
        )
        XCTAssertEqual(
            AIEngineResolver.resolve(mode: .auto, task: .selectionTransform, capabilities: cliOnlyInAuto).engineId,
            "offline"
        )
        XCTAssertEqual(
            AIEngineResolver.resolve(mode: .cli, task: .selectionTransform, capabilities: cliOnlyInAuto).engineId,
            "offline"
        )

        let hipaaWithLocalAndByok = AICapabilities(
            appleIntelligenceAvailable: true,
            appleIntelligenceReason: nil,
            byokConfigured: true,
            byokProvider: .openai,
            byokModel: "gpt-4.1-mini",
            byokBaseURL: "",
            localAIReachable: true,
            localAIPreset: .ollama,
            localAIEndpointURL: "http://127.0.0.1:11434/v1",
            localAIModel: "llama3.2",
            detectedLocalModels: ["llama3.2"],
            detectedCLIs: [cli],
            preferredCLI: .auto,
            useCLIInAuto: false,
            hipaaMode: true,
            localAIUsedAutodetectedLoopback: false
        )
        XCTAssertEqual(
            AIEngineResolver.resolve(mode: .auto, task: .selectionTransform, capabilities: hipaaWithLocalAndByok).engineId,
            "local_ai"
        )
        XCTAssertEqual(
            AIEngineResolver.resolve(mode: .byok, task: .selectionTransform, capabilities: hipaaWithLocalAndByok).engineId,
            "apple"
        )

        let hipaaByokWithoutApple = AICapabilities(
            appleIntelligenceAvailable: false,
            appleIntelligenceReason: "Unavailable",
            byokConfigured: true,
            byokProvider: .openai,
            byokModel: "gpt-4.1-mini",
            byokBaseURL: "",
            localAIReachable: false,
            localAIPreset: .ollama,
            localAIEndpointURL: "http://127.0.0.1:11434/v1",
            localAIModel: "llama3.2",
            detectedLocalModels: [],
            detectedCLIs: [cli],
            preferredCLI: .auto,
            useCLIInAuto: false,
            hipaaMode: true,
            localAIUsedAutodetectedLoopback: false
        )
        XCTAssertEqual(
            AIEngineResolver.resolve(mode: .byok, task: .selectionTransform, capabilities: hipaaByokWithoutApple).engineId,
            "offline"
        )
    }

    func testParseSelectionTransformResponseHandlesJSONThinkTagsAndUncertainGuards() {
        let policy = CloudProcessingSupport.selectionTransformLengthPolicy(
            command: "make shorter",
            selectedText: "Hi Thomas, thanks for sending the update over.",
            hasUnlimitedAccess: true
        )

        let edited = AIEngineService.parseSelectionTransformResponse(
            "<think>reasoning</think>\n```json\n{\"intent\":\"edit\",\"text\":\"Dear Thomas, thanks for the update.\"}\n```",
            selectedText: "Hi Thomas, thanks for sending the update over.",
            command: "change high to dear",
            intentMode: .likelyEdit,
            forceEdit: false,
            lengthPolicy: policy
        )
        XCTAssertEqual(edited, .success(.edited("Dear Thomas, thanks for the update.")))

        // Only leading <think> wrappers are stripped; literal <think> tags inside replacement text stay intact.
        let preservedLiteralThink = AIEngineService.parseSelectionTransformResponse(
            "<think>reasoning</think>\n{\"intent\":\"edit\",\"text\":\"Keep <think>example</think> intact.\"}",
            selectedText: "Keep <think>old</think> intact.",
            command: "change old to example",
            intentMode: .likelyEdit,
            forceEdit: false,
            lengthPolicy: policy
        )
        XCTAssertEqual(preservedLiteralThink, .success(.edited("Keep <think>example</think> intact.")))

        let replace = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"replace","text":""}"#,
            selectedText: "Draft paragraph",
            command: "We should move the meeting to Friday",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: policy
        )
        XCTAssertEqual(replace, .success(.replace))

        let unclear = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"unclear","text":""}"#,
            selectedText: "Draft paragraph",
            command: "maybe shorter or something",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: policy
        )
        XCTAssertEqual(unclear, .success(.unclear))

        // Forced edits still reject contradictory non-edit intents rather than
        // pasting error/clarification text into the document.
        let contradictoryForced = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"unclear","text":"I need more context."}"#,
            selectedText: "Draft paragraph",
            command: "make this clearer",
            intentMode: .likelyEdit,
            forceEdit: true,
            lengthPolicy: policy
        )
        XCTAssertEqual(contradictoryForced, .failure(.outputRejected("invalid-format")))

        // In .uncertain mode, JSON without an explicit intent or raw unformatted
        // prose must be rejected rather than silently overwriting the selection.
        let missingIntent = AIEngineService.parseSelectionTransformResponse(
            #"{"text":"Updated draft"}"#,
            selectedText: "Draft paragraph",
            command: "make this tighter",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: policy
        )
        XCTAssertEqual(missingIntent, .failure(.outputRejected("invalid-format")))

        let rawProseInUncertain = AIEngineService.parseSelectionTransformResponse(
            "Updated draft.",
            selectedText: "Draft paragraph",
            command: "make this tighter",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: policy
        )
        XCTAssertEqual(rawProseInUncertain, .failure(.outputRejected("invalid-format")))
    }

    func testAIEngineServiceTransformSelectionRetriesOnceAfterInvalidFormat() async {
        let settings = SettingsManager.shared
        let policy = CloudProcessingSupport.selectionTransformLengthPolicy(
            command: "make shorter",
            selectedText: "This sentence is much longer than it strictly needs to be right now.",
            hasUnlimitedAccess: true
        )
        var attempts = 0
        let result = await AIEngineService.transformSelection(
            command: "make shorter",
            selectedText: "This sentence is much longer than it strictly needs to be right now.",
            intentMode: .likelyEdit,
            forceEdit: false,
            lengthPolicy: policy,
            settings: settings
        ) { _, _, _ in
            attempts += 1
            if attempts == 1 {
                return (text: "{not-json", engineLabel: "Mock")
            }
            return (text: #"{"intent":"edit","text":"This sentence is concise."}"#, engineLabel: "Mock")
        }

        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(
            result,
            .success(.init(outcome: .edited("This sentence is concise."), engineLabel: "Mock"))
        )
    }

    // MARK: - Notch selection badge lifecycle & precedence

    func testNotchSelectionBadgeLifecycleAndPrecedence() {
        let coordinator = NotchCoordinator()
        coordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 1))
        coordinator.recordingSelectionWordCount = 1
        XCTAssertEqual(coordinator.recordingSelectionLabel, "Editing selection · 1 word")

        coordinator.recordingSelectionWordCount = 4
        XCTAssertEqual(coordinator.recordingSelectionLabel, "Editing selection · 4 words")

        XCTAssertEqual(
            MinimalStrip.belowNotchRow(
                mode: "listening",
                statusText: "Listening…",
                isError: false,
                hasNotice: false,
                isHotMic: false,
                hotMicLiveText: nil,
                recordingLiveText: nil,
                recordingHint: nil,
                recordingSelectionLabel: coordinator.recordingSelectionLabel
            ),
            MinimalStrip.BelowNotchRow(text: "Editing selection · 4 words", isHint: false, isSelectionBadge: true)
        )

        // Live words and mic hints outrank the selection badge.
        XCTAssertEqual(
            MinimalStrip.belowNotchRow(
                mode: "listening",
                statusText: "Listening…",
                isError: false,
                hasNotice: false,
                isHotMic: false,
                hotMicLiveText: nil,
                recordingLiveText: "Make shorter",
                recordingHint: nil,
                recordingSelectionLabel: coordinator.recordingSelectionLabel
            ),
            MinimalStrip.BelowNotchRow(text: "Make shorter", isHint: false, isSelectionBadge: false)
        )

        coordinator.setState(.processing(progress: 0.5, stage: "Condensing selection..."))
        XCTAssertNil(coordinator.recordingSelectionWordCount)
        XCTAssertNil(coordinator.recordingSelectionLabel)
    }
}
