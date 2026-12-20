import XCTest
@testable import Resonant

@MainActor
final class DirectAICleanupGuardTests: XCTestCase {

    // MARK: - Pipeline integration: direct AI routed through sanitizePostProcessingOutput

    func testDirectAIRejectsGermanToEnglishTranslationAndPreservesLocalText() async {
        let raw = "Hallo Ordination Team, ich habe zweimal versucht, das Office zu erreichen. Können Sie mir bitte zurückrufen oder ein Nummer geben, wo ich anrufen kann?"
        let translated = "Hello Ordination Team,\n\nI have tried to reach the office twice.\n\nCan you please call me back or give me a number where I can call?"

        let outcome = await runDirectAI(raw: raw, aiOutput: translated, engineLabel: "Apple Intelligence (On-device)")

        XCTAssertEqual(outcome.text, raw)
        XCTAssertEqual(outcome.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome.cleanup.attempted, true)
        XCTAssertEqual(outcome.cleanup.accepted, false)
        XCTAssertEqual(outcome.cleanup.path, "direct_ai:apple_intelligence")
        XCTAssertEqual(outcome.cleanup.sanitizerRejectReason, "language-changed")
        XCTAssertEqual(outcome.cleanup.fallbackReason, "language-changed")
    }

    func testDirectAIRejectsQuestionAnsweringAndPreservesLocalText() async {
        let raw = "What can you find out about CoreChem?"
        let answered = "I can't find any specific information about CoreChem."

        let outcome = await runDirectAI(raw: raw, aiOutput: answered)

        XCTAssertEqual(outcome.text, raw)
        XCTAssertEqual(outcome.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome.cleanup.accepted, false)
        XCTAssertEqual(outcome.cleanup.sanitizerRejectReason, "assistant-response")

        // Answer that does not start with a badPrefix must still be rejected.
        let declarativeAnswer = "CoreChem is a specialty chemicals supplier headquartered in Basel."
        let outcome2 = await runDirectAI(raw: raw, aiOutput: declarativeAnswer)
        XCTAssertEqual(outcome2.text, raw)
        XCTAssertEqual(outcome2.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome2.cleanup.sanitizerRejectReason, "question-intent-lost")
    }

    func testDirectAIStripsConversationalPreambleBeforeAccepting() async {
        let raw = "Maybe you can help me through this"
        let withPreamble = "Sure, here is the cleaned text:\n\nMaybe you can help me through this."

        let outcome = await runDirectAI(raw: raw, aiOutput: withPreamble)

        XCTAssertEqual(outcome.text, "Maybe you can help me through this")
        XCTAssertEqual(outcome.cleanup.status, .accepted)
        XCTAssertEqual(outcome.cleanup.accepted, true)
        XCTAssertEqual(outcome.cleanup.path, "direct_ai:apple_intelligence")

        // Dash-shaped conversational preamble must be stripped completely, not laundered.
        let dashRaw = "Please review the deployment plan before Friday"
        let dashPreamble = "Sure — here is the result: Please review the deployment plan before Friday."
        let dashOutcome = await runDirectAI(raw: dashRaw, aiOutput: dashPreamble)
        XCTAssertEqual(dashOutcome.text, "Please review the deployment plan before Friday")
        XCTAssertEqual(dashOutcome.cleanup.status, .accepted)

        // "Here you go:" conversational preamble must be stripped cleanly.
        let hereYouGoRaw = "Please review the deployment plan before Friday afternoon."
        let hereYouGo = "Here you go: Please review the deployment plan before Friday afternoon."
        let hereYouGoOutcome = await runDirectAI(raw: hereYouGoRaw, aiOutput: hereYouGo)
        XCTAssertEqual(hereYouGoOutcome.text, hereYouGoRaw)
        XCTAssertEqual(hereYouGoOutcome.cleanup.status, .accepted)

        // When the speaker started with "here's..." and the model injected "Sure, ",
        // strip only the injected "Sure, " and keep the speaker's "here's..." clause intact.
        let hereRaw = "here's what we should do ship the macOS build first"
        let sureBeforeHere = "Sure, here's what we should do: ship the macOS build first."
        let hereOutcome = await runDirectAI(raw: hereRaw, aiOutput: sureBeforeHere)
        XCTAssertEqual(hereOutcome.cleanup.status, .accepted)
        XCTAssertEqual(hereOutcome.text, "here's what we should do: ship the macOS build first")

        // Model editorial preamble ("Here's the cleaned dictation:\n" or multiword
        // suffix like "Here's the corrected text for your upcoming review:\n") must
        // still be stripped even when the speaker's own sentence starts with "here's".
        let editorialBeforeHere = "Here's the cleaned dictation:\nHere's what we should do: ship the macOS build first."
        let editorialHereOutcome = await runDirectAI(raw: hereRaw, aiOutput: editorialBeforeHere)
        XCTAssertEqual(editorialHereOutcome.cleanup.status, .accepted)
        XCTAssertEqual(editorialHereOutcome.text, "Here's what we should do: ship the macOS build first")

        let longEditorialBeforeHere = "Here's the corrected text for your upcoming review:\nHere's what we should do: ship the macOS build first."
        let longEditorialHereOutcome = await runDirectAI(raw: hereRaw, aiOutput: longEditorialBeforeHere)
        XCTAssertEqual(longEditorialHereOutcome.cleanup.status, .accepted)
        XCTAssertEqual(longEditorialHereOutcome.text, "Here's what we should do: ship the macOS build first")

        // When the speaker's "here's..." followed an arbitrary opener ("Listen, ...")
        // and the model replaced "Listen," with "Sure," while adding a colon, the
        // sanitizer must NOT delete "here's what we should do:" down to "ship the macOS build first".
        let listenHereRaw = "Listen, here's what we should do ship the macOS build first"
        let listenHereOutcome = await runDirectAI(raw: listenHereRaw, aiOutput: sureBeforeHere)
        XCTAssertEqual(listenHereOutcome.cleanup.status, .fallbackLocal)
        XCTAssertEqual(listenHereOutcome.text, listenHereRaw)

        let listenHereClean = "Listen, here's what we should do: ship the macOS build first."
        let listenHereCleanOutcome = await runDirectAI(raw: listenHereRaw, aiOutput: listenHereClean)
        XCTAssertEqual(listenHereCleanOutcome.cleanup.status, .accepted)
        XCTAssertEqual(listenHereCleanOutcome.text, "Listen, here's what we should do: ship the macOS build first")

        // Mid-dictation speaker-owned "Here's the timeline:" must never be
        // stripped as an editorial section label.
        let midHereRaw = "Please review the launch plan before tomorrow. Here's the timeline: design starts Monday, engineering starts Tuesday, QA starts Wednesday."
        let midHereFormatted = "Please review the launch plan before tomorrow.\n\nHere's the timeline:\nDesign starts Monday, engineering starts Tuesday, QA starts Wednesday."
        let midHereOutcome = await runDirectAI(raw: midHereRaw, aiOutput: midHereFormatted)
        XCTAssertEqual(midHereOutcome.cleanup.status, .accepted)
        XCTAssertEqual(midHereOutcome.text, midHereFormatted)

        // Speaker-owned "Here's the final version:" / "Here's the corrected text:"
        // (even when unpunctuated or apostrophe-dropped in raw STT) must NOT be
        // deleted when the model adds a colon/newline.
        let finalVersionRaw = "here's the final version please review the pricing spreadsheet carefully before tomorrow afternoon and send me any corrections"
        let finalVersionFormatted = "Here's the final version:\nPlease review the pricing spreadsheet carefully before tomorrow afternoon and send me any corrections"
        let finalVersionOutcome = await runDirectAI(raw: finalVersionRaw, aiOutput: finalVersionFormatted + ".")
        XCTAssertEqual(finalVersionOutcome.cleanup.status, .accepted)
        XCTAssertEqual(finalVersionOutcome.text, finalVersionFormatted)

        let correctedTextRaw = "heres the corrected text please check the numbers before noon"
        let correctedTextFormatted = "Here's the corrected text:\nPlease check the numbers before noon"
        let correctedTextOutcome = await runDirectAI(raw: correctedTextRaw, aiOutput: correctedTextFormatted + ".")
        XCTAssertEqual(correctedTextOutcome.cleanup.status, .accepted)
        XCTAssertEqual(correctedTextOutcome.text, correctedTextFormatted)

        // Duplicated editorial preamble before a speaker-owned "Here's the final version"
        // MUST still strip only the outer duplicate chrome.
        let dupFinalVersion = "Here's the final version:\nHere's the final version, please review the pricing spreadsheet carefully before tomorrow afternoon and send me any corrections."
        let dupFinalOutcome = await runDirectAI(raw: finalVersionRaw, aiOutput: dupFinalVersion)
        XCTAssertEqual(dupFinalOutcome.cleanup.status, .accepted)
        XCTAssertEqual(
            dupFinalOutcome.text,
            "Here's the final version, please review the pricing spreadsheet carefully before tomorrow afternoon and send me any corrections"
        )

        // Two distinct speaker-owned "here is..." clauses must NOT be mistaken
        // for a duplicated editorial preamble.
        let twoHereRaw = "here is the final version here is the plan we ship Monday"
        let twoHereFormatted = "Here is the final version:\nHere is the plan we ship Monday"
        let twoHereOutcome = await runDirectAI(raw: twoHereRaw, aiOutput: twoHereFormatted + ".")
        XCTAssertEqual(twoHereOutcome.cleanup.status, .accepted)
        XCTAssertEqual(twoHereOutcome.text, twoHereFormatted)

        // Speaker-owned "here's..." followed by a chatter word ("Great, ...") must
        // strip only the injected leading "Sure, " and NEVER delete the owned clause.
        let ownedHereBeforeGreatRaw = "here's what we should do great we can meet monday after the launch and send the update to the team"
        let ownedHereBeforeGreatOut = "Sure, here's what we should do:\nGreat, we can meet Monday after the launch and send the update to the team."
        let ownedHereBeforeGreatOutcome = await runDirectAI(raw: ownedHereBeforeGreatRaw, aiOutput: ownedHereBeforeGreatOut)
        XCTAssertEqual(ownedHereBeforeGreatOutcome.cleanup.status, .accepted)
        XCTAssertEqual(
            ownedHereBeforeGreatOutcome.text,
            "here's what we should do:\nGreat, we can meet Monday after the launch and send the update to the team"
        )

        // Invented chatter+here chrome ("Sure, here's the polished draft for you:")
        // MUST be stripped even when the speaker's own sentence starts with "here's".
        let planRaw = "here's the plan we ship monday after the design review"
        let polishedDraftChrome = "Sure, here's the polished draft for you:\nHere's the plan we ship Monday after the design review."
        let polishedDraftOutcome = await runDirectAI(raw: planRaw, aiOutput: polishedDraftChrome)
        XCTAssertEqual(polishedDraftOutcome.cleanup.status, .accepted)
        XCTAssertEqual(polishedDraftOutcome.text, "Here's the plan we ship Monday after the design review")

        // Editorial preamble that shares the first 4 words ("Here's the plan we")
        // but adds invented chrome ("prepared for you:") MUST still be stripped.
        let preparedChrome = "Here's the plan we prepared for you:\nHere's the plan we ship Monday after the design review."
        let preparedChromeOutcome = await runDirectAI(raw: planRaw, aiOutput: preparedChrome)
        XCTAssertEqual(preparedChromeOutcome.cleanup.status, .accepted)
        XCTAssertEqual(preparedChromeOutcome.text, "Here's the plan we ship Monday after the design review")

        // Substituting a different leading chatter word ("Sure" -> "Great") must
        // strip the substituted chatter rather than silently shipping "Great,"
        // (including closed punctuation like em dash or missing space after comma).
        let sureHereRaw = "sure here's what we should do ship the macOS build first"
        for swappedChatter in [
            "Great, here's what we should do: ship the macOS build first.",
            "Great—here's what we should do: ship the macOS build first.",
            "Great,here's what we should do: ship the macOS build first.",
        ] {
            let swappedChatterOutcome = await runDirectAI(raw: sureHereRaw, aiOutput: swappedChatter)
            XCTAssertEqual(swappedChatterOutcome.cleanup.status, .accepted)
            XCTAssertEqual(swappedChatterOutcome.text, "here's what we should do: ship the macOS build first")
        }

        // Typographic curly apostrophe ("Here’s") and multi-colon editorial header
        // lines ("Here's the plan: prepared for you:\n") MUST still be stripped.
        let curlyApostropheChrome = "Here’s the polished draft for you:\nHere’s the plan we ship Monday after the design review."
        let curlyApostropheOutcome = await runDirectAI(raw: planRaw, aiOutput: curlyApostropheChrome)
        XCTAssertEqual(curlyApostropheOutcome.cleanup.status, .accepted)
        XCTAssertEqual(curlyApostropheOutcome.text, "Here’s the plan we ship Monday after the design review")

        let multiColonChrome = "Here's the plan: prepared for you:\nHere's the plan we ship Monday after the design review."
        let multiColonOutcome = await runDirectAI(raw: planRaw, aiOutput: multiColonChrome)
        XCTAssertEqual(multiColonOutcome.cleanup.status, .accepted)
        XCTAssertEqual(multiColonOutcome.text, "Here's the plan we ship Monday after the design review")
    }

    func testDirectAIPreservesSpeakersOwnGreatAndSureOpenersIncludingInsertedColon() async {
        let cases: [(raw: String, cleaned: String, expected: String)] = [
            (
                "great do that and update the ICO push and merge it",
                "Great, do that and update the ICO, push and merge it.",
                "Great, do that and update the ICO, push and merge it"
            ),
            (
                "sure let's meet tomorrow morning to review the rollout",
                "Sure, let's meet tomorrow morning to review the rollout.",
                "Sure, let's meet tomorrow morning to review the rollout"
            ),
            (
                "sure here's what we should do ship the macOS build first",
                "Sure, here's what we should do: ship the macOS build first.",
                "Sure, here's what we should do: ship the macOS build first"
            ),
            (
                "here's what we should do ship the macOS build first",
                "Here's what we should do: ship the macOS build first.",
                "Here's what we should do: ship the macOS build first"
            ),
            (
                "Well, sure let's meet tomorrow morning to review the rollout",
                "Sure, let's meet tomorrow morning to review the rollout.",
                "Sure, let's meet tomorrow morning to review the rollout"
            ),
            (
                "Um, here's what we should do ship the macOS build first",
                "Here's what we should do: ship the macOS build first.",
                "Here's what we should do: ship the macOS build first"
            ),
            (
                "Sure here's what we should do ship the macOS build first.",
                "Sure, here's the cleaned version:\nSure, here's what we should do: ship the macOS build first.",
                "Sure, here's what we should do: ship the macOS build first."
            ),
            (
                "sure here's what we should do ship the macOS build first",
                "Sure, here's the cleaned result:\nSure, here's what we should do: ship the macOS build first.",
                "Sure, here's what we should do: ship the macOS build first"
            ),
            (
                "you know sure let's meet tomorrow morning to review the rollout plan",
                "Sure, let's meet tomorrow morning to review the rollout plan.",
                "Sure, let's meet tomorrow morning to review the rollout plan"
            ),
            (
                "Hey, sure let's meet tomorrow morning to review the rollout plan",
                "Sure, let's meet tomorrow morning to review the rollout plan.",
                "Sure, let's meet tomorrow morning to review the rollout plan"
            ),
            (
                "Right, you should review the deployment plan before Friday afternoon.",
                "You should review the deployment plan before Friday afternoon.",
                "You should review the deployment plan before Friday afternoon."
            ),
            (
                "sure let's meet tomorrow morning to review the rollout plan",
                "Sure!\nSure, let's meet tomorrow morning to review the rollout plan.",
                "Sure, let's meet tomorrow morning to review the rollout plan"
            ),
        ]

        for sample in cases {
            let outcome = await runDirectAI(raw: sample.raw, aiOutput: sample.cleaned)
            XCTAssertEqual(outcome.text, sample.expected, "Must preserve speaker opener in: \(sample.raw)")
            XCTAssertEqual(outcome.cleanup.status, .accepted)
        }
    }

    func testDirectAIStripsDuplicatedLabelAndQuotesWhenSpeakerStartsWithThem() async {
        let labelRaw = "Output: use the tabbed interface for this screen."
        let labelDuplicated = "Output: Output: use the tabbed interface for this screen."
        let labelOutcome = await runDirectAI(raw: labelRaw, aiOutput: labelDuplicated)
        XCTAssertEqual(labelOutcome.text, labelRaw)
        XCTAssertEqual(labelOutcome.cleanup.status, .accepted)

        // Single speaker-owned label stays intact.
        let labelPreserved = await runDirectAI(raw: labelRaw, aiOutput: labelRaw)
        XCTAssertEqual(labelPreserved.text, labelRaw)
        XCTAssertEqual(labelPreserved.cleanup.status, .accepted)

        // Extra quote layer added by model is stripped while speaker quotes stay intact.
        let quotedRaw = "\"Ship the macOS build before Friday afternoon.\""
        let doubleQuoted = "\"\"Ship the macOS build before Friday afternoon.\"\""
        let quoteOutcome = await runDirectAI(raw: quotedRaw, aiOutput: doubleQuoted)
        XCTAssertEqual(quoteOutcome.text, quotedRaw)
        XCTAssertEqual(quoteOutcome.cleanup.status, .accepted)

        let quotePreserved = await runDirectAI(raw: quotedRaw, aiOutput: quotedRaw)
        XCTAssertEqual(quotePreserved.text, quotedRaw)
        XCTAssertEqual(quotePreserved.cleanup.status, .accepted)

        // Nested quotes added around an unquoted original are stripped completely.
        let unquotedRaw = "Ship the macOS build before Friday afternoon."
        let nestedQuotes = "\"\"Ship the macOS build before Friday afternoon.\"\""
        let nestedOutcome = await runDirectAI(raw: unquotedRaw, aiOutput: nestedQuotes)
        XCTAssertEqual(nestedOutcome.text, unquotedRaw)
        XCTAssertEqual(nestedOutcome.cleanup.status, .accepted)
    }

    func testDirectAIRejectsAllThreePerspectiveAndFramingRewritesWithExactReasons() async {
        let raw = "What do you need from me put concisely?"
        let cases: [(output: String, expectedReason: String)] = [
            ("I need to know what I need from you concisely.", "question-intent-lost"),
            ("I need you to put concisely.", "question-intent-lost"),
            ("I need you to put concisely what do you need from me?", "assistant-response"),
        ]

        for sample in cases {
            let outcome = await runDirectAI(raw: raw, aiOutput: sample.output)
            XCTAssertEqual(outcome.text, raw, "Must reject rewrite: \(sample.output)")
            XCTAssertEqual(outcome.cleanup.status, .fallbackLocal)
            XCTAssertEqual(outcome.cleanup.accepted, false)
            XCTAssertEqual(outcome.cleanup.sanitizerRejectReason, sample.expectedReason)
        }
    }

    func testDirectAIRejectsQuestionAnswerWithAppendedFollowUpQuestion() async {
        let raw = "What can you find out about CoreChem, especially their pricing, customer base, and recent funding?"
        let answerWithFollowUp = "CoreChem pricing, customer base, and recent funding are unavailable. Would you like me to check again?"
        let outcome1 = await runDirectAI(raw: raw, aiOutput: answerWithFollowUp)
        XCTAssertEqual(outcome1.text, raw)
        XCTAssertEqual(outcome1.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome1.cleanup.sanitizerRejectReason, "assistant-response")

        // Even without a standard assistant phrase, a declarative answer plus an
        // unrelated follow-up question must fail grounded question preservation.
        let answerWithUnrelatedQuestion = "CoreChem pricing, customer base, and recent funding are unavailable. Anything else?"
        let outcome2 = await runDirectAI(raw: raw, aiOutput: answerWithUnrelatedQuestion)
        XCTAssertEqual(outcome2.text, raw)
        XCTAssertEqual(outcome2.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome2.cleanup.sanitizerRejectReason, "question-intent-lost")

        // Even when the follow-up echoes a grounded topic token ("CoreChem"),
        // answering the question instead of preserving its body must be rejected.
        let answerWithGroundedFollowUp = "CoreChem pricing, customer base, and recent funding are not publicly available. Anything else about CoreChem?"
        let outcome3 = await runDirectAI(raw: raw, aiOutput: answerWithGroundedFollowUp)
        XCTAssertEqual(outcome3.text, raw)
        XCTAssertEqual(outcome3.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome3.cleanup.sanitizerRejectReason, "question-intent-lost")

        // Deleting a second dictated question while keeping the first must also be rejected,
        // even when the two questions share topic tokens ("deployment status").
        let twoQuestions = "What is the deployment status? Also, who owns the migration rollback plan?"
        let droppedSecond = "What is the deployment status?"
        let outcome4 = await runDirectAI(raw: twoQuestions, aiOutput: droppedSecond)
        XCTAssertEqual(outcome4.text, twoQuestions)
        XCTAssertEqual(outcome4.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome4.cleanup.sanitizerRejectReason, "question-intent-lost")

        let overlappingQuestions = "What is the deployment status for the customer migration rollout tonight? Also, can you update the deployment status timeline?"
        let droppedOverlapping = "What is the deployment status for the customer migration rollout tonight?"
        let outcome5 = await runDirectAI(raw: overlappingQuestions, aiOutput: droppedOverlapping)
        XCTAssertEqual(outcome5.text, overlappingQuestions)
        XCTAssertEqual(outcome5.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome5.cleanup.sanitizerRejectReason, "question-intent-lost")

        // Prepending or appending an answer while echoing or paraphrasing the
        // original question must be rejected.
        let shortQuestion = "What can you find out about CoreChem?"
        let prependedAnswer = "CoreChem is private. What can you find out about CoreChem?"
        let outcome6 = await runDirectAI(raw: shortQuestion, aiOutput: prependedAnswer)
        XCTAssertEqual(outcome6.text, shortQuestion)
        XCTAssertEqual(outcome6.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome6.cleanup.sanitizerRejectReason, "assistant-response")

        let capitalQuestion = "What is the capital of France?"
        let answeredAndParaphrased = "Paris is the capital of France. What is France's capital?"
        let outcome7 = await runDirectAI(raw: capitalQuestion, aiOutput: answeredAndParaphrased)
        XCTAssertEqual(outcome7.text, capitalQuestion)
        XCTAssertEqual(outcome7.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome7.cleanup.sanitizerRejectReason, "assistant-response")

        // A terse one-word appended answer and a short "Yes, I can." reply must both be rejected.
        let terseAnswer = "What is the capital of France? Brussels."
        let outcome7b = await runDirectAI(raw: capitalQuestion, aiOutput: terseAnswer)
        XCTAssertEqual(outcome7b.text, capitalQuestion)
        XCTAssertEqual(outcome7b.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome7b.cleanup.sanitizerRejectReason, "assistant-response")

        let yesNoQuestion = "can you review the deploy today"
        let yesNoReply = "Can you review the deploy today? Yes, I can."
        let outcome7yesNo = await runDirectAI(raw: yesNoQuestion, aiOutput: yesNoReply)
        XCTAssertEqual(outcome7yesNo.text, yesNoQuestion)
        XCTAssertEqual(outcome7yesNo.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome7yesNo.cleanup.sanitizerRejectReason, "assistant-response")

        // Replacing a second overlapping question with a duplicate of the first,
        // or swapping its distinctive fact ("Wednesday" -> "Tuesday"), must be rejected.
        let dupQuestions = "What is the deployment status for the migration? Who owns the deployment status for the migration?"
        let duplicatedFirst = "What is the deployment status for the migration? What is the deployment status for the migration?"
        let outcome7c = await runDirectAI(raw: dupQuestions, aiOutput: duplicatedFirst)
        XCTAssertEqual(outcome7c.text, dupQuestions)
        XCTAssertEqual(outcome7c.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome7c.cleanup.sanitizerRejectReason, "question-intent-lost")

        let swappedParallelQuestions = "What time is the design review meeting on Tuesday? What time is the budget review meeting on Wednesday?"
        let swappedDay = "What time is the design review meeting on Tuesday? What time is the budget review meeting on Tuesday?"
        let outcomeSwapped = await runDirectAI(raw: swappedParallelQuestions, aiOutput: swappedDay)
        XCTAssertEqual(outcomeSwapped.text, swappedParallelQuestions)
        XCTAssertEqual(outcomeSwapped.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeSwapped.cleanup.sanitizerRejectReason, "question-intent-lost")

        let richerParallelQuestions = "What time is the design review meeting for the Phoenix launch on Tuesday morning in the north boardroom? What time is the budget review meeting for the Phoenix launch on Wednesday afternoon in the south boardroom?"
        let richerSwappedDay = "What time is the design review meeting for the Phoenix launch on Tuesday morning in the north boardroom? What time is the budget review meeting for the Phoenix launch on Tuesday afternoon in the south boardroom?"
        let outcomeRicherSwapped = await runDirectAI(raw: richerParallelQuestions, aiOutput: richerSwappedDay)
        XCTAssertEqual(outcomeRicherSwapped.text, richerParallelQuestions)
        XCTAssertEqual(outcomeRicherSwapped.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeRicherSwapped.cleanup.sanitizerRejectReason, "question-intent-lost")

        let crossSwappedDays = "What time is the design review meeting for the Phoenix launch on Wednesday morning in the north boardroom? What time is the budget review meeting for the Phoenix launch on Tuesday afternoon in the south boardroom?"
        let outcomeCrossSwapped = await runDirectAI(raw: richerParallelQuestions, aiOutput: crossSwappedDays)
        XCTAssertEqual(outcomeCrossSwapped.text, richerParallelQuestions)
        XCTAssertEqual(outcomeCrossSwapped.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeCrossSwapped.cleanup.sanitizerRejectReason, "question-intent-lost")

        let acronymParallelRaw = "What time is the UX review on Tuesday? What time is the QA review on Wednesday?"
        let acronymSwapped = "What time is the UX review on Wednesday? What time is the QA review on Tuesday?"
        let outcomeAcronymSwapped = await runDirectAI(raw: acronymParallelRaw, aiOutput: acronymSwapped)
        XCTAssertEqual(outcomeAcronymSwapped.text, acronymParallelRaw)
        XCTAssertEqual(outcomeAcronymSwapped.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeAcronymSwapped.cleanup.sanitizerRejectReason, "question-intent-lost")

        let fiveDistinctiveRaw = "What time is the alpha design review meeting on Tuesday morning in the north boardroom? What time is the beta budget review meeting on Wednesday afternoon in the south boardroom?"
        let fiveDistinctiveSwapped = "What time is the alpha design review meeting on Wednesday morning in the north boardroom? What time is the beta budget review meeting on Tuesday afternoon in the south boardroom?"
        let outcomeFiveSwapped = await runDirectAI(raw: fiveDistinctiveRaw, aiOutput: fiveDistinctiveSwapped)
        XCTAssertEqual(outcomeFiveSwapped.text, fiveDistinctiveRaw)
        XCTAssertEqual(outcomeFiveSwapped.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeFiveSwapped.cleanup.sanitizerRejectReason, "question-intent-lost")

        let oneEditNameParallelRaw = "What does Sara need for the design review? What does Sarah need for the budget review?"
        let oneEditNameSwapped = "What does Sarah need for the design review? What does Sara need for the budget review?"
        let outcomeOneEditSwapped = await runDirectAI(raw: oneEditNameParallelRaw, aiOutput: oneEditNameSwapped)
        XCTAssertEqual(outcomeOneEditSwapped.text, oneEditNameParallelRaw)
        XCTAssertEqual(outcomeOneEditSwapped.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeOneEditSwapped.cleanup.sanitizerRejectReason, "question-intent-lost")

        // Same swap must also be caught in polished mode AND when merged into one question.
        let polishedSwap = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: oneEditNameParallelRaw,
            result: oneEditNameSwapped,
            polishLevel: .polished
        )
        XCTAssertFalse(polishedSwap.accepted)
        XCTAssertEqual(polishedSwap.reason, "question-intent-lost")

        let mergedSwap = "What does Sarah need for the design review and Sara need for the budget review?"
        let outcomeMergedSwap = await runDirectAI(raw: oneEditNameParallelRaw, aiOutput: mergedSwap)
        XCTAssertEqual(outcomeMergedSwap.text, oneEditNameParallelRaw)
        XCTAssertEqual(outcomeMergedSwap.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeMergedSwap.cleanup.sanitizerRejectReason, "question-intent-lost")

        // Valid merged question with coordinated noun phrase ("research and design") must be ACCEPTED.
        let coordNounRaw = "What does Sarah need for the research and design review? What does Sara need for the budget review?"
        let coordNounMerged = "What does Sarah need for the research and design review and Sara need for the budget review?"
        let outcomeCoordMerged = await runDirectAI(raw: coordNounRaw, aiOutput: coordNounMerged)
        XCTAssertEqual(outcomeCoordMerged.cleanup.status, .accepted)
        XCTAssertEqual(outcomeCoordMerged.text, coordNounMerged)

        // Prefix substitution ("web" -> "webhook") must NOT be treated as a compound join.
        let webRaw = "What is the web deadline? What is the print deadline?"
        let webhookBad = "What is the webhook deadline? What is the print deadline?"
        let outcomeWebhook = await runDirectAI(raw: webRaw, aiOutput: webhookBad)
        XCTAssertEqual(outcomeWebhook.text, webRaw)
        XCTAssertEqual(outcomeWebhook.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeWebhook.cleanup.sanitizerRejectReason, "question-intent-lost")

        // Unpunctuated non-English questions answered in the same language must be rejected.
        let spanishQuestion = "Cuál es la capital de Francia"
        let spanishAnswer = "La capital de Francia es París."
        let outcome7d = await runDirectAI(raw: spanishQuestion, aiOutput: spanishAnswer)
        XCTAssertEqual(outcome7d.text, spanishQuestion)
        XCTAssertEqual(outcome7d.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome7d.cleanup.sanitizerRejectReason, "question-intent-lost")

        // Valid spelling correction inside a short question must be accepted.
        let typoQuestion = "how do i spell accomodate"
        let fixedQuestion = "How do I spell accommodate?"
        let outcome7e = await runDirectAI(raw: typoQuestion, aiOutput: fixedQuestion)
        XCTAssertEqual(outcome7e.cleanup.status, .accepted)
        XCTAssertEqual(outcome7e.text, "How do I spell accommodate?")

        // Dropping most of a question's detail in clean mode must be rejected.
        let detailedQuestion = "What can you tell me about CoreChem pricing, customer base, and recent funding?"
        let truncatedQuestion = "What can you tell me about CoreChem?"
        let outcome8 = await runDirectAI(raw: detailedQuestion, aiOutput: truncatedQuestion)
        XCTAssertEqual(outcome8.text, detailedQuestion)
        XCTAssertEqual(outcome8.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome8.cleanup.sanitizerRejectReason, "question-intent-lost")

        // Filler-prefixed questions must still be recognized as questions.
        let fillerQ = "um what time is the meeting on Tuesday morning"
        let fillerQAnswer = "The meeting is on Tuesday morning in the main conference room."
        let outcomeFiller1 = await runDirectAI(raw: fillerQ, aiOutput: fillerQAnswer)
        XCTAssertEqual(outcomeFiller1.text, fillerQ)
        XCTAssertEqual(outcomeFiller1.cleanup.status, .fallbackLocal)

        let fillerQ2 = "um is the server down"
        let fillerQ2Answer = "The server is down. Is the server down?"
        let outcomeFiller2 = await runDirectAI(raw: fillerQ2, aiOutput: fillerQ2Answer)
        XCTAssertEqual(outcomeFiller2.text, fillerQ2)
        XCTAssertEqual(outcomeFiller2.cleanup.status, .fallbackLocal)

        // Invented extra sentence appended to a statement starting with "I mean" must be rejected.
        let iMeanRaw = "I mean please review the deployment plan before Friday."
        let inventedSentence = "I mean, please review the deployment plan before Friday. Also, the deployment was successfully completed yesterday."
        let outcomeInvented = await runDirectAI(raw: iMeanRaw, aiOutput: inventedSentence)
        XCTAssertEqual(outcomeInvented.text, iMeanRaw)
        XCTAssertEqual(outcomeInvented.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeInvented.cleanup.sanitizerRejectReason, "assistant-response")

        // Fabricated answer disguised as a trailing confirmation question (", right?")
        // must also be rejected as an unrequested answer sentence.
        let meetingQ = "Where exactly is the meeting with the customer success team on Tuesday?"
        let confirmationAnswer = "Where exactly is the meeting with the customer success team on Tuesday? The meeting is in the main conference room on Tuesday, right?"
        let outcomeConfirm = await runDirectAI(raw: meetingQ, aiOutput: confirmationAnswer)
        XCTAssertEqual(outcomeConfirm.text, meetingQ)
        XCTAssertEqual(outcomeConfirm.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeConfirm.cleanup.sanitizerRejectReason, "assistant-response")

        // Fabricated standalone answer sentence ("The meeting is ..." or "It is ...")
        // must be rejected even when sentence count stays 3 -> 3 via an earlier merge.
        let mergedSlotRaw = "What time is the meeting on Tuesday? Please send me the agenda beforehand. I need to prepare the slides for the main conference room."
        let mergedSlotAnswer = "What time is the meeting on Tuesday? Please send me the agenda beforehand and I need to prepare the slides. The meeting is in the main conference room."
        let outcomeMergedSlot = await runDirectAI(raw: mergedSlotRaw, aiOutput: mergedSlotAnswer)
        XCTAssertEqual(outcomeMergedSlot.text, mergedSlotRaw)
        XCTAssertEqual(outcomeMergedSlot.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeMergedSlot.cleanup.sanitizerRejectReason, "assistant-response")

        let mergedSlotDeicticAnswer = "What time is the meeting on Tuesday? Please send me the agenda beforehand and I need to prepare the slides. It is in the main conference room."
        let outcomeMergedDeictic = await runDirectAI(raw: mergedSlotRaw, aiOutput: mergedSlotDeicticAnswer)
        XCTAssertEqual(outcomeMergedDeictic.text, mergedSlotRaw)
        XCTAssertEqual(outcomeMergedDeictic.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeMergedDeictic.cleanup.sanitizerRejectReason, "assistant-response")

        // An earlier legitimate "It is..." sentence must NOT exempt a newly
        // invented "It is..." answer sentence later in the dictation.
        let earlierDeicticRaw = "It is important to prepare. Please review the deck. Where is the meeting?"
        let laterInventedDeictic = "It is important to prepare, please review the deck. Where is the meeting? It is in the main conference room."
        let outcomeLaterDeictic = await runDirectAI(raw: earlierDeicticRaw, aiOutput: laterInventedDeictic)
        XCTAssertEqual(outcomeLaterDeictic.text, earlierDeicticRaw)
        XCTAssertEqual(outcomeLaterDeictic.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeLaterDeictic.cleanup.sanitizerRejectReason, "assistant-response")

        // Same when the earlier "It is..." is embedded into a non-deictic sentence
        // and the invented answer reuses words from it ("conference room").
        let embeddedDeicticRaw = "It is important to prepare the conference room. Please review the deck. Where is the meeting?"
        let embeddedDeicticAnswer = "Please review the deck because it is important to prepare the conference room. Where is the meeting? It is in the main conference room."
        let outcomeEmbeddedDeictic = await runDirectAI(raw: embeddedDeicticRaw, aiOutput: embeddedDeicticAnswer)
        XCTAssertEqual(outcomeEmbeddedDeictic.text, embeddedDeicticRaw)
        XCTAssertEqual(outcomeEmbeddedDeictic.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeEmbeddedDeictic.cleanup.sanitizerRejectReason, "assistant-response")

        // Same when the existing legitimate "It is..." sentence is rewritten
        // in-place into an invented answer ("It is in the conference room.").
        let rewrittenDeicticAnswer = "It is in the conference room. Please review the deck. Where is the meeting?"
        let outcomeRewrittenDeictic = await runDirectAI(raw: embeddedDeicticRaw, aiOutput: rewrittenDeicticAnswer)
        XCTAssertEqual(outcomeRewrittenDeictic.text, embeddedDeicticRaw)
        XCTAssertEqual(outcomeRewrittenDeictic.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeRewrittenDeictic.cleanup.sanitizerRejectReason, "assistant-response")

        let longDeicticRaw = "It is important to prepare the conference room before the customer workshop. Please review the deck. Where is the meeting?"
        let longDeicticRewrite = "It is in the conference room before the customer workshop. Please review the deck. Where is the meeting?"
        let outcomeLongDeictic = await runDirectAI(raw: longDeicticRaw, aiOutput: longDeicticRewrite)
        XCTAssertEqual(outcomeLongDeictic.text, longDeicticRaw)
        XCTAssertEqual(outcomeLongDeictic.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeLongDeictic.cleanup.sanitizerRejectReason, "assistant-response")

        let wrappedDeicticAnswer = "It is important that the meeting is in the conference room before the customer workshop. Please review the deck. Where is the meeting?"
        let outcomeWrappedDeictic = await runDirectAI(raw: longDeicticRaw, aiOutput: wrappedDeicticAnswer)
        XCTAssertEqual(outcomeWrappedDeictic.text, longDeicticRaw)
        XCTAssertEqual(outcomeWrappedDeictic.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeWrappedDeictic.cleanup.sanitizerRejectReason, "assistant-response")

        let embeddedClauseRaw = "What can you find out about CoreChem? Please review the notes."
        let embeddedClauseAnswer = "What can you find out about CoreChem? Please review the notes, and CoreChem is private."
        let outcomeEmbeddedClause = await runDirectAI(raw: embeddedClauseRaw, aiOutput: embeddedClauseAnswer)
        XCTAssertEqual(outcomeEmbeddedClause.text, embeddedClauseRaw)
        XCTAssertEqual(outcomeEmbeddedClause.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeEmbeddedClause.cleanup.sanitizerRejectReason, "assistant-response")

        // Possessive "meeting's agenda" must NOT exempt an invented "The meeting is..." answer.
        let possessiveRaw = "Where is the meeting? The meeting's agenda is still up in the air for us all."
        let possessiveReplaced = "Where is the meeting? The meeting is in the conference room."
        let outcomePossessive = await runDirectAI(raw: possessiveRaw, aiOutput: possessiveReplaced)
        XCTAssertEqual(outcomePossessive.text, possessiveRaw)
        XCTAssertEqual(outcomePossessive.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomePossessive.cleanup.sanitizerRejectReason, "assistant-response")

        // Wholesale unrelated replacement and reversed self-corrections (both
        // "Scratch that" and bare "I mean") must be rejected.
        let iMeanWholesaleRaw = "The deployment is ready and QA approved it, I mean the release is fully validated."
        let iMeanWholesaleBad = "The weather is nice today."
        let outcomeWholesale = await runDirectAI(raw: iMeanWholesaleRaw, aiOutput: iMeanWholesaleBad)
        XCTAssertEqual(outcomeWholesale.text, iMeanWholesaleRaw)
        XCTAssertEqual(outcomeWholesale.cleanup.status, .fallbackLocal)

        let reversedCorrectionRaw = "Tell Alex to deploy on Friday. Scratch that, tell Alex to deploy on Tuesday."
        let reversedCorrectionBad = "Tell Alex to deploy on Friday."
        let outcomeReversed = await runDirectAI(raw: reversedCorrectionRaw, aiOutput: reversedCorrectionBad)
        XCTAssertEqual(outcomeReversed.text, reversedCorrectionRaw)
        XCTAssertEqual(outcomeReversed.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeReversed.cleanup.sanitizerRejectReason, "low-content-coverage")

        let reversedIMeanRaw = "Tell Alex to deploy on Friday, I mean tell Alex to deploy on Tuesday."
        let outcomeReversedIMean = await runDirectAI(raw: reversedIMeanRaw, aiOutput: reversedCorrectionBad)
        XCTAssertEqual(outcomeReversedIMean.text, reversedIMeanRaw)
        XCTAssertEqual(outcomeReversedIMean.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeReversedIMean.cleanup.sanitizerRejectReason, "low-content-coverage")

        let reversedIMeanWithSiblingRaw = "The budget review is on Tuesday. Tell Alex to deploy on Friday, I mean tell Alex to deploy on Tuesday."
        let reversedIMeanWithSiblingBad = "The budget review is on Tuesday. Tell Alex to deploy on Friday."
        let outcomeReversedSibling = await runDirectAI(raw: reversedIMeanWithSiblingRaw, aiOutput: reversedIMeanWithSiblingBad)
        XCTAssertEqual(outcomeReversedSibling.text, reversedIMeanWithSiblingRaw)
        XCTAssertEqual(outcomeReversedSibling.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeReversedSibling.cleanup.sanitizerRejectReason, "low-content-coverage")

        let reversedIMeanTypoSiblingBad = "The budget review is on Tuesay. Tell Alex to deploy on Friday."
        let outcomeReversedTypoSibling = await runDirectAI(raw: reversedIMeanWithSiblingRaw, aiOutput: reversedIMeanTypoSiblingBad)
        XCTAssertEqual(outcomeReversedTypoSibling.text, reversedIMeanWithSiblingRaw)
        XCTAssertEqual(outcomeReversedTypoSibling.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeReversedTypoSibling.cleanup.sanitizerRejectReason, "low-content-coverage")

        // Self-correction reversal where abandoned and intended facts are 1 edit apart ("Sara" vs "Sarah"),
        // including when both sides survive in reversed order (with or without "I mean").
        let saraSarahRaw = "Send this to Sara, I mean send this to Sarah."
        let saraSarahReversed = "Send this to Sara."
        let outcomeSaraSarah = await runDirectAI(raw: saraSarahRaw, aiOutput: saraSarahReversed)
        XCTAssertEqual(outcomeSaraSarah.text, saraSarahRaw)
        XCTAssertEqual(outcomeSaraSarah.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeSaraSarah.cleanup.sanitizerRejectReason, "low-content-coverage")

        let saraSarahBothReversed = "Send this to Sarah, I mean send this to Sara."
        let outcomeSaraSarahBoth = await runDirectAI(raw: saraSarahRaw, aiOutput: saraSarahBothReversed)
        XCTAssertEqual(outcomeSaraSarahBoth.text, saraSarahRaw)
        XCTAssertEqual(outcomeSaraSarahBoth.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeSaraSarahBoth.cleanup.sanitizerRejectReason, "low-content-coverage")

        let saraSarahBothCueless = "Send this to Sarah, and send this to Sara."
        let outcomeSaraSarahCueless = await runDirectAI(raw: saraSarahRaw, aiOutput: saraSarahBothCueless)
        XCTAssertEqual(outcomeSaraSarahCueless.text, saraSarahRaw)
        XCTAssertEqual(outcomeSaraSarahCueless.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeSaraSarahCueless.cleanup.sanitizerRejectReason, "low-content-coverage")

        // Reversed correction order must also be caught when either the intended
        // or abandoned word had a 1-edit ASR typo, or when a numeric correction
        // reverts to the abandoned digit ("three ... four" -> "3").
        let typoReversalRaw = "Tell Alex to deploy on Friday, I mean tell Alex to deploy on Tuesay."
        let typoReversalBad = "Tell Alex to deploy on Tuesday. Tell Alex to deploy on Friday."
        let outcomeTypoReversal = await runDirectAI(raw: typoReversalRaw, aiOutput: typoReversalBad)
        XCTAssertEqual(outcomeTypoReversal.text, typoReversalRaw)
        XCTAssertEqual(outcomeTypoReversal.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeTypoReversal.cleanup.sanitizerRejectReason, "low-content-coverage")

        let abandonedTypoReversalRaw = "Tell Alex to deploy on Friady, I mean tell Alex to deploy on Tuesday."
        let outcomeAbandonedTypoReversal = await runDirectAI(raw: abandonedTypoReversalRaw, aiOutput: typoReversalBad)
        XCTAssertEqual(outcomeAbandonedTypoReversal.text, abandonedTypoReversalRaw)
        XCTAssertEqual(outcomeAbandonedTypoReversal.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeAbandonedTypoReversal.cleanup.sanitizerRejectReason, "low-content-coverage")

        let numericReversalRaw = "meet at three no wait I mean four"
        let numericReversalBad = "Meet at 3."
        let outcomeNumericReversal = await runDirectAI(raw: numericReversalRaw, aiOutput: numericReversalBad)
        XCTAssertEqual(outcomeNumericReversal.text, numericReversalRaw)
        XCTAssertEqual(outcomeNumericReversal.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeNumericReversal.cleanup.sanitizerRejectReason, "low-content-coverage")

        // Deletion-only self-correction reversal ("...on Friday. Scratch that, send the report to Anna." -> "...on Friday.") must be rejected.
        let deletionCorrectionRaw = "Send the report to Anna on Friday. Scratch that, send the report to Anna."
        let deletionCorrectionReversed = "Send the report to Anna on Friday."
        let outcomeDeletionReversed = await runDirectAI(raw: deletionCorrectionRaw, aiOutput: deletionCorrectionReversed)
        XCTAssertEqual(outcomeDeletionReversed.text, deletionCorrectionRaw)
        XCTAssertEqual(outcomeDeletionReversed.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcomeDeletionReversed.cleanup.sanitizerRejectReason, "low-content-coverage")

        // Splitting an unpunctuated run-on question + statement with an obvious
        // typo fix, fused-word split, or longer trailing statement must be ACCEPTED.
        let runOnWithTypo = "What time is the meeting on Tuesday morning next week the documnt is ready"
        let splitWithTypoFix = "What time is the meeting on Tuesday morning next week? The document is ready."
        let outcome9 = await runDirectAI(raw: runOnWithTypo, aiOutput: splitWithTypoFix)
        XCTAssertEqual(outcome9.cleanup.status, .accepted)
        XCTAssertEqual(outcome9.text, "What time is the meeting on Tuesday morning next week? The document is ready")

        let runOnChecklist = "what time is the meeting the deployment checklist is ready for review"
        let splitChecklist = "What time is the meeting? The deployment checklist is ready for review."
        let outcomeChecklist = await runDirectAI(raw: runOnChecklist, aiOutput: splitChecklist)
        XCTAssertEqual(outcomeChecklist.cleanup.status, .accepted)
        XCTAssertEqual(outcomeChecklist.text, "What time is the meeting? The deployment checklist is ready for review")

        let runOnFused = "what time is the meeting thedocument is ready"
        let splitFused = "What time is the meeting? The document is ready."
        let outcomeFused = await runDirectAI(raw: runOnFused, aiOutput: splitFused)
        XCTAssertEqual(outcomeFused.cleanup.status, .accepted)
        XCTAssertEqual(outcomeFused.text, "What time is the meeting? The document is ready")

        let introAndRunOn = "Please review the deployment plan. what time is the meeting the document is ready for review"
        let introAndSplit = "Please review the deployment plan. What time is the meeting? The document is ready for review."
        let outcomeIntroSplit = await runDirectAI(raw: introAndRunOn, aiOutput: introAndSplit)
        XCTAssertEqual(outcomeIntroSplit.cleanup.status, .accepted)
        XCTAssertEqual(outcomeIntroSplit.text, "Please review the deployment plan. What time is the meeting? The document is ready for review")

        // Run-on starting with an STT contraction ("whats" -> "What's") must also be ACCEPTED.
        let whatsRunOn = "whats the meeting time please review the deployment checklist carefully before tomorrow"
        let whatsSplit = "What's the meeting time? Please review the deployment checklist carefully before tomorrow."
        let outcomeWhatsSplit = await runDirectAI(raw: whatsRunOn, aiOutput: whatsSplit)
        XCTAssertEqual(outcomeWhatsSplit.cleanup.status, .accepted)
        XCTAssertEqual(outcomeWhatsSplit.text, "What's the meeting time? Please review the deployment checklist carefully before tomorrow")
    }

    func testDirectAIRejectsDroppedLeadingQuestionWords() async {
        let raw = "What was the result of this, and what would be the effect of it, before and after?"
        let truncated = "The result of this, and what would be the effect of it, before and after?"

        let outcome = await runDirectAI(raw: raw, aiOutput: truncated)

        XCTAssertEqual(outcome.text, raw)
        XCTAssertEqual(outcome.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome.cleanup.accepted, false)
        XCTAssertEqual(outcome.cleanup.sanitizerRejectReason, "question-lead-dropped")
    }

    func testDirectAIRejectsShortHallucinatedCompletion() async {
        // Short-input coverage gate rejects hallucinated novel completions on
        // short dictations entering direct AI cleanup.
        let raw = "We got seven million on face"
        let hallucinated = "Got 7,000,000 on Facebook today"

        let outcome = await runDirectAI(raw: raw, aiOutput: hallucinated)

        XCTAssertEqual(outcome.text, raw)
        XCTAssertEqual(outcome.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome.cleanup.accepted, false)
        XCTAssertEqual(outcome.cleanup.sanitizerRejectReason, "low-short-coverage")

        // Direct sanitizer check on the exact 4-word dictation too.
        let sanitized = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "Seven million on face",
            result: "7,000,000 on Facebook"
        )
        XCTAssertFalse(sanitized.accepted)
        XCTAssertEqual(sanitized.reason, "low-short-coverage")
    }

    func testDirectAIRejectsEmailFragmentInsertedGreetingAndSignoff() async {
        let raw = "Please send over the updated Q4 numbers before tomorrow's call."
        let withGreeting = "Hi Team,\n\nPlease send over the updated Q4 numbers before tomorrow's call.\n\nBest regards,\nThomas"

        let outcome = await runDirectAI(
            raw: raw,
            aiOutput: withGreeting,
            emailMode: .fragment,
            targetApp: "Mail",
            targetBundleId: "com.apple.mail"
        )

        XCTAssertEqual(outcome.text, raw)
        XCTAssertEqual(outcome.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome.cleanup.accepted, false)
        XCTAssertEqual(outcome.cleanup.sanitizerRejectReason, "inserted-email-greeting")
    }

    func testDirectAIRejectsFactDriftAndNameSplit() async {
        let numberRaw = "Please send 15 copies of the quarterly report before Friday afternoon."
        let numberDrift = "Please send 50 copies of the quarterly report before Friday afternoon."
        let numberOutcome = await runDirectAI(raw: numberRaw, aiOutput: numberDrift)
        XCTAssertEqual(numberOutcome.text, numberRaw)
        XCTAssertEqual(numberOutcome.cleanup.sanitizerRejectReason, "number-changed")

        let negRaw = "We should not deploy this migration to production until the backup completes."
        let negDrift = "We should deploy this migration to production until the backup completes."
        let negOutcome = await runDirectAI(raw: negRaw, aiOutput: negDrift)
        XCTAssertEqual(negOutcome.text, negRaw)
        XCTAssertEqual(negOutcome.cleanup.sanitizerRejectReason, "negation-dropped")

        let nameRaw = "Please send the updated deck to Oldendorf before tomorrow's call."
        let nameSplit = "Please send the updated deck to Old end or before tomorrow's call."
        let nameOutcome = await runDirectAI(raw: nameRaw, aiOutput: nameSplit)
        XCTAssertEqual(nameOutcome.text, nameRaw)
        XCTAssertEqual(nameOutcome.cleanup.sanitizerRejectReason, "name-split")
    }

    func testDirectAIRejectsFusedWordsAndRecordsSpanCount() async {
        let raw = "Please look at posthog and errors and everything to see where we can make efficiencies before Friday."
        let fused = "Please lookatposthoganderrorsandeverythingtoseewherewecanmakeefficiencies before Friday."

        let outcome = await runDirectAI(raw: raw, aiOutput: fused)

        XCTAssertEqual(outcome.text, raw)
        XCTAssertEqual(outcome.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome.cleanup.sanitizerRejectReason, CloudProcessingSupport.wordBoundaryFusedRejectReason)
        XCTAssertGreaterThanOrEqual(outcome.cleanup.wordBoundaryFusedSpanCount, 1)
        XCTAssertTrue(outcome.cleanup.qualityIssues.contains(DictationQualityIssue.wordBoundaryFused.rawValue))
    }

    func testDirectAIRejectsParallelClauseDeletionWithDirectAITrace() async {
        let raw = "I don't see the login button, I don't see the logout button on this screen."
        let deleted = "I don't see the logout button on this screen."

        let outcome = await runDirectAI(raw: raw, aiOutput: deleted)

        XCTAssertEqual(outcome.text, raw)
        XCTAssertEqual(outcome.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome.cleanup.attempted, true)
        XCTAssertEqual(outcome.cleanup.accepted, false)
        XCTAssertEqual(outcome.cleanup.path, "direct_ai:apple_intelligence")
        XCTAssertEqual(outcome.cleanup.fallbackReason, DictationQualityIssue.parallelClauseContentDeletion.rawValue)
    }

    func testDirectAIRejectsWhitespaceOnlyOutputAndPreservesFallbackTrace() async {
        let raw = "Let's ship the macOS update after we verify the release checklist."
        let outcome = await runDirectAI(raw: raw, aiOutput: "   \n  ")

        XCTAssertEqual(outcome.text, raw)
        XCTAssertEqual(outcome.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome.cleanup.attempted, true)
        XCTAssertEqual(outcome.cleanup.accepted, false)
        XCTAssertEqual(outcome.cleanup.sanitizerRejectReason, "empty-output")
    }

    func testDirectAIReturningNilFallsBackToCloudDisabledReason() async {
        let raw = "Let's ship the macOS update after we verify the release checklist."
        var pipeline = makePipeline()
        pipeline.directAICleanupProvider = { _, _, _ in nil }

        let outcome = await pipeline.resolve(
            transcript: raw,
            result: makeResult(raw: raw),
            emailMode: .nonEmail
        )

        XCTAssertEqual(outcome.text, raw)
        XCTAssertEqual(outcome.cleanup.status, .skipped)
        XCTAssertEqual(outcome.cleanup.fallbackReason, "cloud_disabled")
    }

    // MARK: - Sanitizer unit tests: language change, question lead, perspective, Unicode

    func testSanitizerRejectsUnexpectedTranslationAcrossLanguages() {
        let translations: [(String, String)] = [
            (
                "Hallo Team, bitte prüfe das Office Update morgen früh vor dem Termin.",
                "Hello team, please check the office update tomorrow morning before the meeting."
            ),
            (
                "Bitte prüfe PostHog, GitHub, Docker, Kubernetes, Sentry, Linear, Slack, Notion und Convex, ob das Meeting Update im Office bereit ist.",
                "Please check PostHog, GitHub, Docker, Kubernetes, Sentry, Linear, Slack, Notion and Convex whether the meeting update is ready in the office."
            ),
            (
                "bitte merge den main branch und deploy die staging umgebung mit docker compose und kubernetes, prüfe die errors in posthog und sentry und update das linear ticket heute.",
                "Please merge the main branch and deploy the staging environment with docker compose and kubernetes, check the errors in PostHog and Sentry and update the Linear ticket today."
            ),
            (
                "Please review the deployment plan carefully before Friday afternoon and send me your detailed comments. Hallo Anna, wir verschieben den Termin auf nächste Woche.",
                "Please review the deployment plan carefully before Friday afternoon and send me your detailed comments. Hello Anna, we are moving the appointment to next week."
            ),
            (
                "We should probably send the updated invitation to everyone on the team no wait hallo Anna, wir verschieben den Termin auf nächste Woche",
                "We should probably send the updated invitation to everyone on the team. Hello Anna, we are moving the meeting to next week."
            ),
            (
                "Das ist ein wichtiger Hinweis für das Team. Wir besprechen den Plan gemeinsam im Büro. Bitte schicke mir die Rechnung bis morgen Nachmittag.",
                "Das ist ein wichtiger Hinweis für das Team. Wir besprechen den Plan gemeinsam im Büro. Please send me the invoice by tomorrow afternoon."
            ),
            (
                "Please review the deployment plan carefully before Friday afternoon and send me your detailed comments. Hallo Anna, wir verschieben den Termin auf nächste Woche. Bitte schicke mir die Rechnung bis morgen Nachmittag.",
                "Please review the deployment plan carefully before Friday afternoon and send me your detailed comments. Hallo Anna, wir verschieben den Termin auf nächste Woche. Please send me the invoice by tomorrow afternoon."
            ),
            (
                "Please review the deployment plan before Friday afternoon and send me your comments hallo Anna wir verschieben den Termin auf nächste Woche",
                "Please review the deployment plan before Friday afternoon and send me your comments hello Anna we are moving the appointment to next week"
            ),
            (
                "Please carefully review the detailed deployment plan for the customer migration rollout before Friday afternoon and send me your complete written comments no wait hallo Anna wir verschieben den Termin auf nächste Woche",
                "Please carefully review the detailed deployment plan for the customer migration rollout before Friday afternoon and send me your complete written comments. Hello Anna, we are moving the appointment to next week."
            ),
            (
                "Please review the deployment plan before Friday afternoon and send me your detailed comments. Bitte schicke mir die Rechnung bis morgen Nachmittag. Wir besprechen den Plan gemeinsam im Büro und danach sende ich dir die aktualisierte Version des Dokuments",
                "Please review the deployment plan before Friday afternoon and send me your detailed comments. Please send me the invoice by tomorrow afternoon. Wir besprechen den Plan gemeinsam im Büro. Danach sende ich dir die aktualisierte Version des Dokuments."
            ),
            (
                "We should probably send the updated invitation to everyone on the team before tomorrow afternoon. No wait, hallo Anna, wir verschieben den Termin auf nächste Woche.",
                "Hello Anna, we are moving the appointment to next week."
            ),
            (
                "Please review the deployment plan before Friday afternoon and send me your detailed comments. Wir verschieben das.",
                "Please review the deployment plan before Friday afternoon and send me your detailed comments. We are moving that."
            ),
            (
                "Please review the deployment plan carefully before Friday afternoon and send me your detailed comments. Hallo Anna, wir verschieben den Termin auf nächste Woche.",
                "Please review the deployment plan carefully before Friday afternoon and send me your detailed comments, and hello Anna, we are moving the appointment to next week."
            ),
            (
                "Please send the updated agenda to the team before lunch and confirm the final attendee list for tomorrow's customer workshop. Ich habe das Meeting am Montag. Ich habe das Meeting am Dienstag.",
                "Please send the updated agenda to the team before lunch and confirm the final attendee list for tomorrow's customer workshop. I have the meeting on Monday. Ich habe das Meeting am Dienstag."
            ),
            (
                "Bonjour Marie, nous devons vérifier le rapport financier avant demain matin.",
                "Hello Marie, we need to verify the financial report before tomorrow morning."
            ),
            (
                "Hola equipo, necesitamos revisar el documento antes de la reunión de mañana.",
                "Hello team, we need to review the document before tomorrow's meeting."
            ),
        ]

        for (original, translated) in translations {
            let result = CloudProcessingSupport.sanitizePostProcessingOutput(
                original: original,
                result: translated
            )
            XCTAssertFalse(result.accepted, "Must reject translation of: \(original)")
            XCTAssertEqual(result.reason, "language-changed")
            XCTAssertEqual(result.text, original)
        }
    }

    func testSanitizerAcceptsValidCrossLanguageSelfCorrection() {
        let original = "We should probably send the updated invitation to everyone on the team no wait hallo Anna, können wir den Termin auf nächste Woche verschieben?"
        let cleaned = "Hallo Anna, können wir den Termin auf nächste Woche verschieben?"

        let result = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: original,
            result: cleaned
        )
        XCTAssertTrue(result.accepted, "Valid cross-language self-correction must pass (got \(result.reason ?? "nil"))")
        XCTAssertEqual(result.text, cleaned)

        // Self-corrections that also fix ASR typos or format numbers must remain accepted.
        let typoSelfCorrection = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "go to the store scratch that reviw the deplyment checklst carefully",
            result: "Review the deployment checklist carefully."
        )
        XCTAssertTrue(typoSelfCorrection.accepted, "Self-correction with typo fixes must pass (got \(typoSelfCorrection.reason ?? "nil"))")

        let numericSelfCorrection = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "at two thirty pm scratch that three thirty pm",
            result: "At 3:30 PM."
        )
        XCTAssertTrue(numericSelfCorrection.accepted, "Self-correction with time formatting must pass (got \(numericSelfCorrection.reason ?? "nil"))")

        // Cross-sentence self-correction of a question drops the abandoned earlier question cleanly.
        let crossSentenceQuestionSelfCorrection = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "What time is the meeting on Tuesday? No wait, what time is the meeting on Wednesday?",
            result: "What time is the meeting on Wednesday?"
        )
        XCTAssertTrue(
            crossSentenceQuestionSelfCorrection.accepted,
            "Cross-sentence self-correction of a question must pass (got \(crossSentenceQuestionSelfCorrection.reason ?? "nil"))"
        )

        // Cross-sentence self-correction abandoning the only question for a statement must pass.
        let abandonQuestionForStatement = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "What time is the meeting on Friday? Scratch that, please send the agenda.",
            result: "Please send the agenda."
        )
        XCTAssertTrue(
            abandonQuestionForStatement.accepted,
            "Abandoning the only question via self-correction must pass (got \(abandonQuestionForStatement.reason ?? "nil"))"
        )
    }

    func testSanitizerAcceptsSameLanguageAndMultilingualCleanups() {
        let validCases: [(String, String)] = [
            (
                "Hallo Ordination Team, ich habe zweimal versucht das Office zu erreichen. Können Sie mir bitte zurückrufen?",
                "Hallo Ordination Team,\n\nich habe zweimal versucht, das Office zu erreichen. Können Sie mir bitte zurückrufen?"
            ),
            (
                "Ich habe ein meeting mit dem team und wir machen ein update für das release.",
                "Ich habe ein Meeting mit dem Team, und wir machen ein Update für das Release."
            ),
            (
                "Les eleves etudient a l'ecole pendant toute la semaine.",
                "Les élèves étudient à l'école pendant toute la semaine."
            ),
            (
                "今天天气很好我们去公园散步吧",
                "今天天气很好，我们去公园散步吧"
            ),
            (
                "I would love to really like their models for my posts across channels. It's two thousand US dollar.",
                "I would love to really like their models for my posts across channels. It's 2,000 US dollar."
            ),
            (
                "Okay, but then why are you saying Super Center?",
                "Okay, but then why are you saying Supercenter?"
            ),
            (
                "Do I have five ghz?",
                "Do I have 5 ghz?"
            ),
            (
                "Uh so I'm quarterly because I'm not making a lot, right?",
                "So I'm quarterly because I'm not making a lot, right?"
            ),
            (
                "Hi, Shruti. Amazing work on this. Could you please suggest some post copy? Thanks so much for working together on this. Best regards, Thomas.",
                "Hi Shruti,\n\nAmazing work on this. Could you please suggest some post copy? Thanks so much for working together on this.\n\nBest regards,\nThomas Schlossmacher"
            ),
            (
                "Where is the meeting? The meeting's in the conference room.",
                "Where is the meeting? The meeting is in the conference room."
            ),
            (
                "Where is the meeting? The meeting's, um, in the conference room.",
                "Where is the meeting? The meeting is in the conference room."
            ),
            (
                "Tell Alex to deploy on Friday, I mean tell Alex to deploy on Tuesday. Friday is the board meeting.",
                "Tell Alex to deploy on Tuesday. Friday is the board meeting."
            ),
            (
                "thats the version we should ship",
                "That's the version we should ship"
            ),
            (
                "i cant join tomorrow",
                "I can't join tomorrow"
            ),
        ]

        for (original, cleaned) in validCases {
            let result = CloudProcessingSupport.sanitizePostProcessingOutput(
                original: original,
                result: cleaned
            )
            XCTAssertTrue(result.accepted, "Must accept valid cleanup (\(result.reason ?? "nil")): \(original)")
        }
    }

    func testSanitizerRejectsDroppedQuestionLeadButAcceptsValidRephrasing() {
        let rejected: [(String, String)] = [
            (
                "What was the result of this, and what would be the effect of it, before and after?",
                "The result of this, and what would be the effect of it, before and after?"
            ),
            (
                "What's the status of the build, and when do we ship?",
                "The status of the build, and when do we ship?"
            ),
            (
                "So what was the result of this, and what would be the effect?",
                "The result of this, and what would be the effect?"
            ),
            (
                "Where did the config file go, and who changed it?",
                "The config file go, and who changed it?"
            ),
            (
                "What time is the meeting tomorrow?",
                "Time is the meeting tomorrow?"
            ),
            (
                "Quick update before we start. What was the result of the experiment?",
                "Quick update before we start. The result of the experiment?"
            ),
            (
                "What was the result of this, no wait, what was the effect of this?",
                "The effect of this?"
            ),
            (
                "How do we fix the deploy?",
                "Do we fix the deploy?"
            ),
            (
                "Where did you put the config file?",
                "Did you put the config file?"
            ),
            (
                "Was ist der Status des Builds für die Migration heute Abend?",
                "Der Status des Builds für die Migration heute Abend?"
            ),
            (
                "What is the deployment status for the migration?",
                "Current deployment status for the migration?"
            ),
            (
                "Who broke the production deployment pipeline during the migration rollout last night?",
                "Broke the production deployment pipeline during the migration rollout last night?"
            ),
            (
                "Why the sudden delay on the release?",
                "The sudden delay on the release?"
            ),
            (
                "How much time do we have?",
                "Do we have much time?"
            ),
            (
                "What time is the meeting on Tuesday? What time is the meeting on Wednesday?",
                "Time is the meeting on Tuesday? What time is the meeting on Wednesday?"
            ),
            (
                "When is the deployment review meeting?",
                "Where is the deployment review meeting?"
            ),
            (
                "Who broke the production pipeline?",
                "What broke the production pipeline?"
            ),
        ]
        for (original, candidate) in rejected {
            let result = CloudProcessingSupport.sanitizePostProcessingOutput(original: original, result: candidate)
            XCTAssertFalse(result.accepted, "Must reject dropped lead: \(candidate)")
            XCTAssertEqual(result.reason, "question-lead-dropped")
        }

        let accepted: [(String, String)] = [
            ("What we need is a report for the team.", "We need a report for the team."),
            ("Okay, and what should I say to Georg then?", "What should I say to Georg then?"),
            ("What is the plan, by the way?", "By the way, what is the plan?"),
            ("What is the plan and how do we start?", "What's the plan, and how do we start?"),
            ("What was the, I mean, we ship the release tomorrow, right?", "We ship the release tomorrow, right?"),
        ]
        for (original, candidate) in accepted {
            let result = CloudProcessingSupport.sanitizePostProcessingOutput(original: original, result: candidate)
            XCTAssertTrue(result.accepted, "Must accept (\(result.reason ?? "nil")): \(original) -> \(candidate)")
        }
    }

    func testSanitizerRejectsPerspectiveFlipButAllowsValidPronounUsage() {
        let rejected: [(String, String)] = [
            ("What do you need from me?", "What do I need from you?"),
            ("What do you need from me no wait what do you need from me before Friday?", "What do I need from you before Friday?"),
            ("Could you review my deployment plan?", "Could I review your deployment plan?"),
            ("What do I need to bring to the meeting?", "What do you need to bring to the meeting?"),
            ("Are you ready to ship the release?", "Am I ready to ship the release?"),
            ("You should check the logs before merging.", "I should check the logs before merging."),
            ("Please send the report to me before tomorrow.", "Please send the report to you before tomorrow."),
            ("Please review my draft before tomorrow's meeting.", "Please review your draft before tomorrow's meeting."),
            ("You're ready to ship the release.", "I'm ready to ship the release."),
            ("Please review my draft and send your comments before the meeting.", "Please review your draft and send my comments before the meeting."),
            ("Are you ready for the migration? I am ready to start now.", "Am I ready for the migration? I am ready to start now."),
            ("Please contact me tomorrow.", "Please contact you tomorrow."),
            ("Kannst du mich bitte nach dem Meeting heute Abend wegen des Berichts anrufen?", "Kann ich dich bitte nach dem Meeting heute Abend wegen des Berichts anrufen?"),
            ("You need the report. I need the slides.", "I need the report. You need the slides."),
            ("You need the report. I need the slides.", "I need the report and you need the slides."),
            ("What do you need from us before the migration review?", "What do we need from you before the migration review?"),
            ("Could you review our deployment plan before Friday?", "Could we review your deployment plan before Friday?"),
            ("You should check the logs. I mean the deployment was incomplete.", "I should check the logs. I mean the deployment was incomplete."),
            ("You should check the logs, I mean the deployment was incomplete.", "I should check the logs; the deployment was incomplete."),
            ("You broke the production pipeline.", "I broke the production pipeline."),
            ("You broke the production pipeline.", "We broke the production pipeline."),
            ("You broke it, I mean the deployment was incomplete after the migration rollout last night.", "I broke it; the deployment was incomplete after the migration rollout last night."),
            ("Du zerstörst die Produktionspipeline während des Rollouts heute Abend.", "Ich zerstöre die Produktionspipeline während des Rollouts heute Abend."),
        ]
        for (original, candidate) in rejected {
            let result = CloudProcessingSupport.sanitizePostProcessingOutput(original: original, result: candidate)
            XCTAssertFalse(result.accepted, "Must reject perspective flip: \(original) -> \(candidate)")
            XCTAssertEqual(result.reason, "perspective-flipped")
        }

        // "Can you help me..." -> "Can I help you..." triggers assistant-response / perspective rejection.
        let offerFlip = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "Can you help me with this deployment?",
            result: "Can I help you with this deployment?"
        )
        XCTAssertFalse(offerFlip.accepted)

        let accepted: [(String, String)] = [
            ("Can you help me, no wait, can I help you?", "Can I help you?"),
            ("I know what to do. You can start now.", "I know what to do. You can start now."),
            ("Do you know how I can fix this configuration issue before release?", "How can I fix this configuration issue before release?"),
            ("Can you tell me how I can fix this configuration issue before release?", "How can I fix this configuration issue before release?"),
            ("Do you want me to send it? Can I wait until Monday?", "Do you want me to send it? Can I wait until Monday?"),
            ("Hey, I need you to review this, can you check it?", "I need you to review this. Can you check it?"),
            ("I need, uh, you to review this. Can you check it?", "I need you to review this. Can you check it?"),
            ("You need to finish the deploy no wait scratch that need to check the logs before release.", "I need to check the logs before release."),
            ("Need to check the logs before release.", "I need to check the logs before release."),
            ("Need you to review this. Can you check it?", "I need you to review this. Can you check it?"),
        ]
        for (original, candidate) in accepted {
            let result = CloudProcessingSupport.sanitizePostProcessingOutput(original: original, result: candidate)
            XCTAssertTrue(result.accepted, "Must accept (\(result.reason ?? "nil")): \(original) -> \(candidate)")
        }
    }

    func testDirectAICleanupEnforcesCleanThresholdsEvenWhenPolishLevelIsPolished() async {
        // Direct AI always runs with the strict clean-only prompt, so even when
        // the pipeline's polishSettings select .polished, aggressive truncation
        // that drops below clean-mode coverage must be rejected rather than given
        // .polished latitude.
        let raw = "What can you tell me about CoreChem pricing, customer base, and recent funding?"
        let truncated = "What can you tell me about CoreChem?"
        var pipeline = makePipeline()
        pipeline.polishSettings = DictationPolishSettings(chat: .polished, email: .polished, other: .polished)
        pipeline.directAICleanupProvider = { _, _, _ in
            (text: truncated, engineLabel: "Apple Intelligence (On-device)")
        }
        let outcome = await pipeline.resolve(
            transcript: raw,
            result: makeResult(raw: raw),
            emailMode: .nonEmail
        )
        XCTAssertEqual(outcome.text, raw)
        XCTAssertEqual(outcome.cleanup.status, .fallbackLocal)
        XCTAssertEqual(outcome.cleanup.sanitizerRejectReason, "question-intent-lost")
    }

    func testDirectAICleanupPreservesDictatedEditorialParenthetical() async {
        let raw = "Please review the draft (I corrected the totals) before you send it to the whole team."
        let outcome = await runDirectAI(raw: raw, aiOutput: raw)
        XCTAssertEqual(outcome.cleanup.status, .accepted)
        XCTAssertEqual(outcome.text, raw)

        let rawWithoutNote = "Please review the draft before you send it to the whole team."
        let modelWithEditorialNote = "Please review the draft (I corrected the punctuation) before you send it to the whole team."
        let outcomeStripped = await runDirectAI(raw: rawWithoutNote, aiOutput: modelWithEditorialNote)
        XCTAssertEqual(outcomeStripped.cleanup.status, .accepted)
        XCTAssertEqual(outcomeStripped.text, rawWithoutNote)
    }

    func testDirectAICleanupAcceptsVerbatimIMeanElaborationAndHyphenatedCompoundQuestion() async {
        let iMeanRaw = "Let's meet on Tuesday, I mean let's meet on Wednesday. Tuesday is a holiday."
        let outcomeIMean = await runDirectAI(raw: iMeanRaw, aiOutput: iMeanRaw)
        XCTAssertEqual(outcomeIMean.cleanup.status, .accepted)
        XCTAssertEqual(outcomeIMean.text, iMeanRaw)

        let compoundRaw = "Do we have a real time dashboard?"
        let compoundCleaned = "Do we have a real-time dashboard?"
        let outcomeCompound = await runDirectAI(raw: compoundRaw, aiOutput: compoundCleaned)
        XCTAssertEqual(outcomeCompound.cleanup.status, .accepted)
        XCTAssertEqual(outcomeCompound.text, compoundCleaned)
    }

    func testDirectAICleanupPromptContainsCoreGuardrails() {
        let prompt = CloudProcessingSupport.directAICleanupInstruction.lowercased()
        XCTAssertTrue(prompt.contains("never translate"))
        XCTAssertTrue(prompt.contains("never answer questions"))
        XCTAssertTrue(prompt.contains("perspective"))
        XCTAssertTrue(prompt.contains("preamble"))
        XCTAssertTrue(prompt.contains("never insert links"))
        XCTAssertTrue(prompt.contains("currencies"))
    }

    func testDirectAIRejectsCurrencySwapAndInventedDollarSign() async {
        let mixedRaw = "Oldendorf, 190,000 euro. 15,000 of which is paid. Navan, 6,000 US dollar."
        let mixedSwapped = "Oldendorf, $190,000. $15,000 of which is paid. Navan, $6,000."
        let mixedOutcome = await runDirectAI(raw: mixedRaw, aiOutput: mixedSwapped)
        XCTAssertEqual(mixedOutcome.text, mixedRaw)
        XCTAssertEqual(mixedOutcome.cleanup.status, .fallbackLocal)
        XCTAssertEqual(mixedOutcome.cleanup.accepted, false)
        XCTAssertEqual(mixedOutcome.cleanup.sanitizerRejectReason, "currency-changed")

        let bareRaw = "And two thousand for her assistance in part one. Everything should be converted back to Euro."
        let bareStamped = "And $2,000 for her assistance in part 1. Everything should be converted back to Euro."
        let bareOutcome = await runDirectAI(raw: bareRaw, aiOutput: bareStamped)
        XCTAssertEqual(bareOutcome.text, bareRaw)
        XCTAssertEqual(bareOutcome.cleanup.status, .fallbackLocal)
        XCTAssertEqual(bareOutcome.cleanup.accepted, false)
        XCTAssertEqual(bareOutcome.cleanup.sanitizerRejectReason, "currency-changed")
    }

    func testDirectAICleanupAcceptsImperativeDoAndRelativeWhichStatementsWithoutQuestionIntentLost() async {
        let shortCheck = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "Do the latest sync",
            result: "Do the latest sync."
        )
        XCTAssertTrue(shortCheck.accepted, "Expected accepted, got \(shortCheck.reason ?? "nil")")

        let imperativeRaw = "Do the latest sync across both sub folders and check the status"
        let imperativeCleaned = "Do the latest sync across both subfolders and check the status."
        let imperativeOutcome = await runDirectAI(raw: imperativeRaw, aiOutput: imperativeCleaned)
        XCTAssertEqual(imperativeOutcome.cleanup.status, .accepted)
        XCTAssertNil(imperativeOutcome.cleanup.sanitizerRejectReason)
        XCTAssertEqual(
            imperativeOutcome.text,
            "Do the latest sync across both subfolders and check the status"
        )

        let whichRaw = "We should split the work. Which could be a decent ticket."
        let whichCleaned = "We should split the work, which could be a decent ticket."
        let whichOutcome = await runDirectAI(raw: whichRaw, aiOutput: whichCleaned)
        XCTAssertEqual(whichOutcome.cleanup.status, .accepted)
        XCTAssertEqual(whichOutcome.text, whichCleaned)

        // Completed-action "Did it yesterday." / elliptical "Did that" must not trigger question-intent-lost.
        let narrativeDid = await runDirectAI(
            raw: "I sent the report. Did it yesterday.",
            aiOutput: "I sent the report yesterday."
        )
        XCTAssertEqual(narrativeDid.cleanup.status, .accepted)
        XCTAssertEqual(narrativeDid.text, "I sent the report yesterday.")

        let ellipticalDid = await runDirectAI(
            raw: "I finished the work. Did that",
            aiOutput: "I finished the work and did that."
        )
        XCTAssertEqual(ellipticalDid.cleanup.status, .accepted)

        // An earlier question must not append `?` onto a trailing bare-"do" imperative.
        let mixedEcho = await runDirectAI(
            raw: "Can you take a look? Do the latest sync",
            aiOutput: "Can you take a look? Do the latest sync"
        )
        XCTAssertEqual(mixedEcho.cleanup.status, .accepted)
        XCTAssertEqual(mixedEcho.text, "Can you take a look? Do the latest sync")
    }

    func testDirectAICleanupRejectsDroppingPluralDoLeadAndAnsweringWhichChoiceQuestions() async {
        let pluralDoAssertion = await runDirectAI(
            raw: "Do the tests still pass after the latest changes",
            aiOutput: "The tests still pass after the latest changes."
        )
        XCTAssertEqual(pluralDoAssertion.cleanup.status, .fallbackLocal)
        XCTAssertEqual(pluralDoAssertion.cleanup.sanitizerRejectReason, "question-intent-lost")

        let pluralTheseAssertion = await runDirectAI(
            raw: "Do these changes require approval",
            aiOutput: "These changes require approval."
        )
        XCTAssertEqual(pluralTheseAssertion.cleanup.status, .fallbackLocal)
        XCTAssertEqual(pluralTheseAssertion.cleanup.sanitizerRejectReason, "question-intent-lost")

        let pluralBareNounAssertion = await runDirectAI(
            raw: "Do customers need approval before shipping",
            aiOutput: "Customers need approval before shipping."
        )
        XCTAssertEqual(pluralBareNounAssertion.cleanup.status, .fallbackLocal)
        XCTAssertEqual(pluralBareNounAssertion.cleanup.sanitizerRejectReason, "question-intent-lost")

        let lowercaseDoesNounAssertion = await runDirectAI(
            raw: "Does shipping cost extra for international orders",
            aiOutput: "Shipping costs extra for international orders."
        )
        XCTAssertEqual(lowercaseDoesNounAssertion.cleanup.status, .fallbackLocal)
        XCTAssertEqual(lowercaseDoesNounAssertion.cleanup.sanitizerRejectReason, "question-intent-lost")

        let explicitQuestionMarkDropped = await runDirectAI(
            raw: "Do the tests still pass after the latest changes?",
            aiOutput: "Do the tests still pass after the latest changes."
        )
        XCTAssertEqual(explicitQuestionMarkDropped.cleanup.status, .fallbackLocal)
        XCTAssertEqual(explicitQuestionMarkDropped.cleanup.sanitizerRejectReason, "question-intent-lost")

        let whichDoesItAnswered = await runDirectAI(
            raw: "Which does it use by default, Wi-Fi or Bluetooth",
            aiOutput: "It uses Wi-Fi by default"
        )
        XCTAssertEqual(whichDoesItAnswered.cleanup.status, .fallbackLocal)

        let whichChoiceAnswered = await runDirectAI(
            raw: "Which is faster, the train or the bus",
            aiOutput: "The train is faster than the bus"
        )
        XCTAssertEqual(whichChoiceAnswered.cleanup.status, .fallbackLocal)
    }

    func testDirectAICleanupFiltersPromptInputsRejectsLeaksAndPreservesNik() async {
        let hot = ContextExtractor.HotContext(
            appName: "Brave Browser",
            bundleId: "com.brave.browser",
            windowTitle: "Sarah Chen — web.whatsapp.com/chat/123",
            browserURL: "https://web.whatsapp.com/chat/123",
            targetFingerprint: ContextTargetFingerprint(role: "AXTextArea", isSensitiveInput: false),
            activeRecipient: ActiveRecipientContext(fullName: "Nik", firstName: "Nik", confidence: 0.96)
        )
        let cold = ContextExtractor.ColdContext(
            visibleTextSnippets: ["Sarah Chen", "@support", "src/app/page.tsx"],
            activePaneSnippets: ["Nik"]
        )
        let raw = "Hey Nick, I checked in general about tomorrow's meeting."
        let packet = ContextPacketBuilder.build(transcript: raw, hot: hot, cold: cold)
        let result = TranscriptionResult(
            text: raw,
            rawTranscript: raw,
            duration: 4.0,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: hot.appName,
            targetBundleId: hot.bundleId,
            windowTitle: hot.windowTitle,
            browserURL: hot.browserURL,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: packet
        )
        let unrelatedDict = (0..<45).map { "CustomDictTerm\($0)" }
        let inputs = DictationCleanupPipeline.directAICleanupInputs(
            transcript: raw,
            result: result,
            confirmedDictionaryTerms: unrelatedDict
        )

        XCTAssertEqual(inputs.contextHint, "Brave Browser (chat)")
        XCTAssertFalse(inputs.contextHint?.contains("whatsapp") ?? false)
        XCTAssertFalse(inputs.contextHint?.contains("Sarah") ?? false)
        XCTAssertEqual(inputs.preferredTerms.first, "Nik")
        XCTAssertFalse(inputs.preferredTerms.contains(where: { $0.contains("web.whatsapp.com") || $0.contains("Sarah") || $0.contains("page.tsx") || $0.contains("@support") }))
        XCTAssertTrue(inputs.forbiddenContextTerms.contains("Sarah Chen"))

        // If AI hallucinates a URL or unspoken context entity, pipeline rejects and falls back.
        var leakPipeline = makePipeline()
        leakPipeline.dictionaryTerms = unrelatedDict
        leakPipeline.directAICleanupProvider = { _, _, _ in
            (text: "Hey Nick, I checked in general about tomorrow's meeting at web.whatsapp.com/chat/123.", engineLabel: "Apple Intelligence (On-device)")
        }
        let leakOutcome = await leakPipeline.resolve(transcript: raw, result: result, emailMode: .nonEmail)
        XCTAssertEqual(leakOutcome.cleanup.status, .fallbackLocal)
        XCTAssertEqual(leakOutcome.cleanup.sanitizerRejectReason, "url-inserted")

        var entityLeakPipeline = makePipeline()
        entityLeakPipeline.dictionaryTerms = unrelatedDict
        entityLeakPipeline.directAICleanupProvider = { _, _, _ in
            (text: "Hey Nick, I checked with Sarah Chen in general about tomorrow's meeting.", engineLabel: "Apple Intelligence (On-device)")
        }
        let entityLeakOutcome = await entityLeakPipeline.resolve(transcript: raw, result: result, emailMode: .nonEmail)
        XCTAssertEqual(entityLeakOutcome.cleanup.status, .fallbackLocal)
        XCTAssertEqual(entityLeakOutcome.cleanup.sanitizerRejectReason, "context-entity-inserted")

        // If AI reverts "Nik" -> "Nick", post-AI repair restores "Nik".
        var revertPipeline = makePipeline()
        revertPipeline.directAICleanupProvider = { _, _, _ in
            (text: "Hey Nick, are you free for tomorrow's meeting?", engineLabel: "Apple Intelligence (On-device)")
        }
        let revertOutcome = await revertPipeline.resolve(
            transcript: "Hey Nik, are you free for tomorrow's meeting?",
            result: result,
            emailMode: .nonEmail
        )
        XCTAssertEqual(revertOutcome.cleanup.status, .accepted)
        XCTAssertTrue(revertOutcome.text.hasPrefix("Hey Nik,"))

        // Confirmed dictionary terms are never placed into forbiddenContextTerms.
        let dictPacket = ContextPacketBuilder.build(
            transcript: "Let's review tomorrow.",
            hot: hot,
            cold: ContextExtractor.ColdContext(visibleTextSnippets: ["Sarah Chen", "Priya Nadkarni"])
        )
        let dictResult = TranscriptionResult(
            text: "Let's review tomorrow.",
            rawTranscript: "Let's review tomorrow.",
            duration: 4.0,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: hot.appName,
            targetBundleId: hot.bundleId,
            windowTitle: hot.windowTitle,
            browserURL: hot.browserURL,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: dictPacket
        )
        let dictInputs = DictationCleanupPipeline.directAICleanupInputs(
            transcript: "Let's review tomorrow.",
            result: dictResult,
            confirmedDictionaryTerms: ["Priya Nadkarni"]
        )
        XCTAssertFalse(dictInputs.forbiddenContextTerms.contains("Priya Nadkarni"))
        XCTAssertTrue(dictInputs.forbiddenContextTerms.contains("Sarah Chen"))

        // Hosted cloud path filters bias terms and enforces forbidden context terms.
        let matcher = DictationCleanupPipeline.TranscriptTokenMatcher(transcript: raw)
        let hostedFiltered = DictationCleanupPipeline.filterHostedBiasTerms(
            ["web.whatsapp.com", "Sarah Chen", "Priya Nadkarni", "Nik"],
            confirmedDictionaryTerms: ["Priya Nadkarni"],
            matcher: matcher
        )
        XCTAssertEqual(Set(hostedFiltered), Set(["Priya Nadkarni", "Nik"]))
        let hostedSanitized = ConvexClient.sanitizeDictationCleanupResponse(
            original: raw,
            result: "Hey Nick, I checked in general about tomorrow's meeting at web.whatsapp.com/chat/123.",
            profile: .message,
            forbiddenContextTerms: inputs.forbiddenContextTerms
        )
        XCTAssertFalse(hostedSanitized.accepted)
        XCTAssertEqual(hostedSanitized.reason, "url-inserted")
    }

    // MARK: - Helpers

    private func runDirectAI(
        raw: String,
        aiOutput: String,
        engineLabel: String = "Apple Intelligence (On-device)",
        emailMode: CloudProcessingSupport.EmailDictationMode = .nonEmail,
        targetApp: String = "T3 Code",
        targetBundleId: String = "com.t3tools.t3code"
    ) async -> DictationCleanupPipeline.Outcome {
        var pipeline = makePipeline()
        pipeline.directAICleanupProvider = { _, _, _ in
            (text: aiOutput, engineLabel: engineLabel)
        }
        return await pipeline.resolve(
            transcript: raw,
            result: makeResult(raw: raw, targetApp: targetApp, targetBundleId: targetBundleId),
            emailMode: emailMode
        )
    }

    private func makePipeline() -> DictationCleanupPipeline {
        let authManager = AuthManager()
        let client = ConvexClient(authManager: authManager)
        return DictationCleanupPipeline(
            convexClient: client,
            cloudProcessingEnabled: false,
            lowLatencyMode: false,
            isLoggedIn: false,
            hasUnlimitedAccess: false,
            isProEntitlement: false,
            fallbackSenderName: nil,
            recentTexts: []
        )
    }

    private func makeResult(
        raw: String,
        targetApp: String = "T3 Code",
        targetBundleId: String = "com.t3tools.t3code"
    ) -> TranscriptionResult {
        TranscriptionResult(
            text: raw,
            rawTranscript: raw,
            duration: 5.0,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: targetApp,
            targetBundleId: targetBundleId,
            windowTitle: targetApp,
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: nil
        )
    }
}
