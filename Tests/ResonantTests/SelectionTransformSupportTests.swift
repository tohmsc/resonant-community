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

    func testAIEngineServiceTransformSelectionRejectsAttachmentOnlySelectionAndPreservesUncertainRetry() async {
        let settings = SettingsManager.shared
        let policy = CloudProcessingSupport.selectionTransformLengthPolicy(
            command: "How do people get the app?",
            selectedText: "\u{FFFC}",
            hasUnlimitedAccess: true
        )
        var called = false
        let emptyResult = await AIEngineService.transformSelection(
            command: "How do people get the app?",
            selectedText: "\u{FFFC}",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: policy,
            settings: settings
        ) { _, _, _ in
            called = true
            return (text: #"{"intent":"edit","text":"Should never run"}"#, engineLabel: "Mock")
        }
        XCTAssertFalse(called)
        XCTAssertEqual(emptyResult, .failure(.emptyInput))

        // On an .uncertain retry after a prompt-markup leak, do NOT escalate to forceEdit:
        // the model must still be allowed to return "replace" or "unclear".
        let realSelection = "Quarterly forecast notes."
        let uncertainPolicy = CloudProcessingSupport.selectionTransformLengthPolicy(
            command: "How do people get the application on their iPhone?",
            selectedText: realSelection,
            hasUnlimitedAccess: true
        )
        var capturedSystems: [String] = []
        var capturedUsers: [String] = []
        let uncertainResult = await AIEngineService.transformSelection(
            command: "How do people get the application on their iPhone?",
            selectedText: realSelection,
            appKey: "T3 Code",
            windowTitle: "parakeet-swift",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy,
            settings: settings
        ) { system, user, _ in
            capturedSystems.append(system)
            capturedUsers.append(user)
            if capturedSystems.count == 1 {
                return (
                    text: #"{"intent":"edit","text":"How do people get the application on their iPhone? <app>T3 Code | parakeet-swift</app>"}"#,
                    engineLabel: "Mock"
                )
            }
            return (text: #"{"intent":"replace","text":""}"#, engineLabel: "Mock")
        }

        XCTAssertEqual(capturedSystems.count, 2)
        XCTAssertFalse(
            capturedSystems[1].contains(#"Always return {"intent":"edit""#),
            "Uncertain sanitizer retry must not force edit intent"
        )
        XCTAssertTrue(
            capturedUsers[1].contains(#"Respond ONLY with a single valid JSON object matching {"intent":"edit"|"replace"|"unclear","text":"..."}"#),
            "Uncertain sanitizer retry prompt must match the JSON parser contract"
        )
        XCTAssertFalse(
            capturedUsers[1].contains("Return only the replacement text for the selected text."),
            "Uncertain sanitizer retry prompt must not ask for raw replacement text"
        )
        XCTAssertEqual(
            uncertainResult,
            .success(.init(outcome: .replace, engineLabel: "Mock"))
        )

        // When an uncertain model reply echoes the spoken command as intent="edit"
        // (including after a sanitizer retry), promote it to .replace so normal
        // dictation cleanup capitalizes and punctuates it.
        var echoAttempts = 0
        let echoedRetryResult = await AIEngineService.transformSelection(
            command: "how do people get the app",
            selectedText: realSelection,
            appKey: "T3 Code",
            windowTitle: "parakeet-swift",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy,
            settings: settings
        ) { _, _, _ in
            echoAttempts += 1
            if echoAttempts == 1 {
                return (
                    text: #"{"intent":"edit","text":"how do people get the app <app>T3 Code | parakeet-swift</app>"}"#,
                    engineLabel: "Mock"
                )
            }
            return (
                text: #"{"intent":"edit","text":"how do people get the app"}"#,
                engineLabel: "Mock"
            )
        }
        XCTAssertEqual(echoAttempts, 2)
        XCTAssertEqual(
            echoedRetryResult,
            .success(.init(outcome: .replace, engineLabel: "Mock"))
        )

        // Sub-4-word uncertain edits that echo the spoken command ("see you tomorrow", "yes")
        // also promote to .replace so normal dictation cleanup runs.
        let shortEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"see you tomorrow"}"#,
            selectedText: realSelection,
            command: "see you tomorrow",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(shortEcho, .success(.replace))

        let oneWordEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"yes"}"#,
            selectedText: realSelection,
            command: "yes",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(oneWordEcho, .success(.replace))

        let chatterPrefixedEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"Sure, how do people get the app"}"#,
            selectedText: realSelection,
            command: "how do people get the app",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(chatterPrefixedEcho, .success(.replace))

        let resultLabelPrefixedEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"Here's the result: how do people get the app"}"#,
            selectedText: realSelection,
            command: "how do people get the app",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(resultLabelPrefixedEcho, .success(.replace))

        let emDashChatterEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"Sure—how do people get the app"}"#,
            selectedText: realSelection,
            command: "how do people get the app",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(emDashChatterEcho, .success(.replace))

        let hereYouGoEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"Here you go: how do people get the app"}"#,
            selectedText: realSelection,
            command: "how do people get the app",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(hereYouGoEcho, .success(.replace))

        let sureThingEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"Sure thing, how do people get the app"}"#,
            selectedText: realSelection,
            command: "how do people get the app",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(sureThingEcho, .success(.replace))

        let absolutelyEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"Absolutely, how do people get the app"}"#,
            selectedText: realSelection,
            command: "how do people get the app",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(absolutelyEcho, .success(.replace))

        let definitelyDashEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"Definitely — how do people get the app"}"#,
            selectedText: realSelection,
            command: "how do people get the app",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(definitelyDashEcho, .success(.replace))

        // Spoken lead-ins ("so", "well", "actually") stripped by the model still promote
        // echoed dictation to .replace rather than bypassing normal dictation cleanup.
        let spokenLeadInEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"see you tomorrow"}"#,
            selectedText: realSelection,
            command: "so see you tomorrow",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(spokenLeadInEcho, .success(.replace))

        // A long "write: ..." imperative whose leading verb was cleanly stripped by the
        // model stays .edited rather than being promoted to .replace (which would paste "Write:").
        let writeImperativeEdit = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"the quick brown fox jumps over the lazy dog"}"#,
            selectedText: "Draft",
            command: "write: the quick brown fox jumps over the lazy dog",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(
            writeImperativeEdit,
            .success(.edited("the quick brown fox jumps over the lazy dog"))
        )

        let politeWriteImperativeEdit = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"the quick brown fox jumps over the lazy dog and then runs home through the quiet green forest"}"#,
            selectedText: "Draft",
            command: "please write: the quick brown fox jumps over the lazy dog and then runs home through the quiet green forest",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(
            politeWriteImperativeEdit,
            .success(.edited("the quick brown fox jumps over the lazy dog and then runs home through the quiet green forest"))
        )

        // Explicit `write:` payload that itself starts with `write` stays `.edited`.
        let repeatedVerbImperativeEdit = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"write me back when you can because I need it soon"}"#,
            selectedText: "Draft",
            command: "write: write me back when you can because I need it soon",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(
            repeatedVerbImperativeEdit,
            .success(.edited("write me back when you can because I need it soon"))
        )

        // Unpunctuated spoken speech-content imperatives (`type ...`) also stay `.edited`
        // when the model cleanly executes them and strips the leading verb.
        let unpunctuatedTypeImperativeEdit = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"the quick brown fox jumps over the lazy dog"}"#,
            selectedText: "Draft",
            command: "type the quick brown fox jumps over the lazy dog",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(
            unpunctuatedTypeImperativeEdit,
            .success(.edited("the quick brown fox jumps over the lazy dog"))
        )

        // An edit-verb instruction without an explicit payload delimiter (e.g. `add ...`)
        // whose leading verb was stripped is still caught as an instruction echo.
        let strippedEditVerbEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"a comma after hello and before the closing sentence"}"#,
            selectedText: "Hello there, thanks for reaching out.",
            command: "add a comma after hello and before the closing sentence",
            intentMode: .likelyEdit,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(strippedEditVerbEcho, .failure(.outputRejected("command-echo")))

        let shortStrippedEditVerbEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"a comma"}"#,
            selectedText: "Hello there, thanks for reaching out.",
            command: "add a comma",
            intentMode: .likelyEdit,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(shortStrippedEditVerbEcho, .failure(.outputRejected("command-echo")))

        let punctuatedAddEditVerbEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"a comma"}"#,
            selectedText: "Hello there, thanks for reaching out.",
            command: "add, a comma",
            intentMode: .likelyEdit,
            forceEdit: true,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(punctuatedAddEditVerbEcho, .failure(.outputRejected("command-echo")))

        // 4–9 word structural edit instructions whose leading verb was stripped are also
        // caught as command-echo rather than overwriting the selection.
        let midLengthStrippedEditVerbEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"the second paragraph"}"#,
            selectedText: "First paragraph.\n\nSecond paragraph.",
            command: "delete the second paragraph",
            intentMode: .likelyEdit,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(midLengthStrippedEditVerbEcho, .failure(.outputRejected("command-echo")))

        let translateStrippedVerbEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"this into German"}"#,
            selectedText: "Hello world",
            command: "translate this into German",
            intentMode: .likelyEdit,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(translateStrippedVerbEcho, .failure(.outputRejected("command-echo")))

        // Structural write/say commands routed as edits ("write it as...", "say it in...")
        // are NOT exempt as literal speech-content payloads when echoed without their verb.
        let structuralWriteStrippedEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"it as a formal email"}"#,
            selectedText: "Hi team, I wanted to follow up.",
            command: "write it as a formal email",
            intentMode: .likelyEdit,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(structuralWriteStrippedEcho, .failure(.outputRejected("command-echo")))

        let structuralSayStrippedEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"it in simpler words"}"#,
            selectedText: "Hi team, I wanted to follow up.",
            command: "say it in simpler words",
            intentMode: .likelyEdit,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(structuralSayStrippedEcho, .failure(.outputRejected("command-echo")))

        // Compound edit lead phrases ("give me ...", "spell check ...") stripped by the
        // model are also caught as command-echo.
        let compoundGiveMeStrippedEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"a subject line for this"}"#,
            selectedText: "Hi team, the rollout starts Monday.",
            command: "give me a subject line for this",
            intentMode: .likelyEdit,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(compoundGiveMeStrippedEcho, .failure(.outputRejected("command-echo")))

        // When the user explicitly forces an edit (forceEdit: true), unpunctuated
        // write/say/type commands are NOT exempted as literal speech-content payloads.
        let forceEditWriteStrippedEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"it better"}"#,
            selectedText: "Our onboarding email is long and confusing.",
            command: "write it better",
            intentMode: .uncertain,
            forceEdit: true,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(forceEditWriteStrippedEcho, .failure(.outputRejected("command-echo")))

        // In likely-edit mode, echoing the spoken instruction as an "edit" is
        // rejected as command-echo rather than overwriting the selection — in both
        // structured JSON replies and non-JSON fallback replies (including stripped lead-ins).
        let likelyEditCommandEcho = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"make this shorter"}"#,
            selectedText: realSelection,
            command: "make this shorter",
            intentMode: .likelyEdit,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(likelyEditCommandEcho, .failure(.outputRejected("command-echo")))

        let nonJSONLeadInEcho = AIEngineService.parseSelectionTransformResponse(
            "make this shorter",
            selectedText: realSelection,
            command: "Can you make this shorter?",
            intentMode: .likelyEdit,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(nonJSONLeadInEcho, .failure(.outputRejected("command-echo")))

        // Reordering edits whose output shares the same words in a different order
        // are real edits, NOT echoed dictation.
        let reorderedWordsEdit = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"alphabetically\narrange\nthese\nwords"}"#,
            selectedText: "words\nalphabetically\nthese\narrange",
            command: "arrange these words alphabetically",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(
            reorderedWordsEdit,
            .success(.edited("alphabetically\narrange\nthese\nwords"))
        )

        let genuineShortEdit = AIEngineService.parseSelectionTransformResponse(
            #"{"intent":"edit","text":"Thanks!"}"#,
            selectedText: "Thank you very much.",
            command: "say thanks",
            intentMode: .uncertain,
            forceEdit: false,
            lengthPolicy: uncertainPolicy
        )
        XCTAssertEqual(genuineShortEdit, .success(.edited("Thanks!")))
    }

    func testResolvedSelectionIgnoresAttachmentAndInvisibleOnlyText() {
        let attachmentOnly = DictationManager.resolvedSelection(
            liveText: "\u{FFFC}",
            liveRange: SelectionRange(location: 0, length: 1),
            fallbackText: " \u{FFFC}\u{200B} ",
            fallbackRange: SelectionRange(location: 0, length: 2)
        )
        XCTAssertNil(attachmentOnly.selectedText)
        XCTAssertNil(attachmentOnly.selectedRange)

        let liveAttachmentFallsBackToReal = DictationManager.resolvedSelection(
            liveText: "\u{FFFC}",
            liveRange: SelectionRange(location: 0, length: 1),
            fallbackText: "Real selected text",
            fallbackRange: SelectionRange(location: 4, length: 18)
        )
        XCTAssertEqual(liveAttachmentFallsBackToReal.selectedText, "Real selected text")
        XCTAssertEqual(liveAttachmentFallsBackToReal.selectedRange, SelectionRange(location: 4, length: 18))

        XCTAssertNil(SelectionTransformSupport.applyLocalFastPath(command: "all caps", selectedText: "\u{FFFC}"))
        XCTAssertFalse(SelectionTransformSupport.matchesMechanicalFastPathCommand("all caps", selectedText: "\u{FFFC}"))

        // Mixed attachment + prose selections strip U+FFFC without leaving double spaces
        // across fast-path and all prompt sections (including before/after selection).
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "all caps", selectedText: "\u{FFFC}Keep this sentence."),
            .init(text: "KEEP THIS SENTENCE.", kind: "case")
        )
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "all caps", selectedText: "Hello \u{FFFC} world"),
            .init(text: "HELLO WORLD", kind: "case")
        )
        XCTAssertEqual(
            SelectionTransformSupport.applyLocalFastPath(command: "all caps", selectedText: "Hello \u{FFFC} \u{FFFC} world"),
            .init(text: "HELLO WORLD", kind: "case")
        )
        let prompt = AIEngineService.selectionTransformUserPrompt(
            command: "make shorter",
            selectedText: "\u{FFFC}Keep this sentence.",
            surroundingBefore: "Before \u{FFFC} context",
            surroundingAfter: "After \u{FFFC} context"
        )
        XCTAssertFalse(prompt.contains("\u{FFFC}"))
        XCTAssertTrue(prompt.contains("Before context"))
        XCTAssertTrue(prompt.contains("After context"))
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
