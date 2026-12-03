import XCTest
@testable import Resonant

final class SelectionIntentTests: XCTestCase {
    private let selection = "The quarterly report is attached. Revenue grew on Tuesday and John signed the client contract."

    /// Spoken instructions over a selection. Each one must reach the model as
    /// an edit: decided locally (.edit) or left to the model (.ask), never
    /// typed over the selection.
    private let spokenInstructions = [
            "I don't wanna say that we've done it for 10 companies, just say that we do it 4 companies, keep it big.",
            "Lead with results for each of them, ideally time or numbers, and have them both be a maximum of 2 rows.",
            "Make it sound more confident.",
            "Can you make this more formal?",
            "Could you rewrite this so it's friendlier?",
            "Okay, make this shorter.",
            "Um, make this shorter.",
            "So rewrite this for a customer.",
            "Shorter.",
            "Shorter please.",
            "More formal.",
            "Less salesy.",
            "In Spanish.",
            "Translate to German.",
            "Translate this into French please.",
            "Fix the grammar.",
            "Fix typos.",
            "Spell check this.",
            "Remove the last sentence.",
            "Delete the second paragraph.",
            "Remove all em dashes.",
            "Remove the emojis.",
            "Add a greeting.",
            "Add a short sign off.",
            "Add emojis.",
            "Change Tuesday to Wednesday.",
            "Replace John with Sarah.",
            "Swap the first and second bullet.",
            "Sort these alphabetically.",
            "Number these.",
            "Put these in a table.",
            "Turn this into a bulleted list.",
            "Make this a bullet list.",
            "Make the tone friendlier.",
            "Make it less robotic.",
            "Make this sound like me.",
            "Make it punchier.",
            "Tighten this up.",
            "Clean this up.",
            "Summarise this.",
            "TLDR this.",
            "Give me a one line version.",
            "Write a subject line for this.",
            "Can you put this in title case?",
            "All caps.",
            "Lowercase everything.",
            "Convert this to markdown.",
            "Convert to a numbered list.",
            "Split this into two paragraphs.",
            "Merge these into one sentence.",
            "Expand on this.",
            "Elaborate on the second point.",
            "Use simpler words.",
            "Say it in plain English.",
            "Rephrase that.",
            "Reword it so it doesn't sound passive aggressive.",
            "Instead of we, say I.",
            "Use the word partner instead of client.",
            "Don't mention the price.",
            "Keep it under 50 words.",
            "Cut it in half.",
            "Write it as a tweet.",
            "Format it as an email.",
            "Respond to this politely.",
            "Answer this email and say yes.",
            "Make the first sentence a question.",
            "Bold the headings.",
            "Can you make the second sentence clearer and keep the rest?",
            "Hey, could you just make it a bit warmer.",
            "Please make it more concise.",
            "This is too long, cut it down.",
            "This sounds too formal, make it casual.",
            "Mach das kürzer.",
            "Übersetze das ins Englische.",
            "Schreib das freundlicher."
    ]

    /// Ordinary dictation that happens to start like a command. It must never
    /// be forced into an edit locally.
    private let ordinaryDictation = [
            "Those are great. You can send the first 1 to everyone, the welcome one, and then every time someone signs up into 1 of the forms and they checked in for marketing, send them that 1 also.",
            "The launch of Lovable Distribution is here and I think it marks an important shift in the software development go-to-market engineering landscape.",
            "No, it was a indie creator I think who made his own application that could actually just model modify itself as he typed out his notes.",
            "There's $600 in BAT costs also in 1 week.",
            "Or the 5 stages. They're completely unknown to that.",
            "Thanks for sending this over, I'll take a look tomorrow.",
            "I agree with the selected paragraph.",
            "Make it happen.",
            "Make it to the meeting by noon.",
            "Make this a priority for the team.",
            "We should make it shorter.",
            "I asked them to make it shorter.",
            "Sounds good, see you at 3.",
            "Can you send me the invoice for October?",
            "Could you check whether the deploy finished?",
            "Hey Sarah, just following up on the contract.",
            "The quick brown fox jumps over the lazy dog.",
            "Please review the attached proposal and let me know your thoughts.",
            "Let's move the call to Wednesday.",
            "Shorter meetings would help the team focus.",
            "Fix the login bug before Friday.",
            "Translation services are expensive in Germany.",
            "Remove me from this mailing list please.",
            "Add milk to the shopping list.",
            "Change of plans, I'll be there at 5.",
            "Summary of today's meeting: we agreed on the budget.",
            "Format of the event is a panel and a Q&A.",
            "Delete button is broken on the settings page.",
            "Number 3 is the best option.",
            "In Spanish class today we learned the subjunctive.",
            "Okay, sounds good.",
            "Yes.",
            "I think the second option is better because it is cheaper.",
            "Elaborate dinner plans are not my thing.",
            "Clean architecture matters more than speed here.",
            "Expand the team in Q3 is the plan."
    ]

    func testSpokenInstructionsAreNeverTypedOverTheSelection() {
        for command in spokenInstructions {
            let decision = CloudProcessingSupport.selectionIntent(transcript: command, selectedText: selection)
            if case .replace = decision {
                XCTFail("Instruction typed over selection: \(command)")
            }
        }
    }

    func testOrdinaryDictationIsNeverForcedIntoAnEdit() {
        for dictation in ordinaryDictation {
            let decision = CloudProcessingSupport.selectionIntent(transcript: dictation, selectedText: selection)
            if case .edit(let reason) = decision {
                XCTFail("Dictation forced into edit (\(reason)): \(dictation)")
            }
        }
    }

    func testMostClearInstructionsSkipTheIntentRoundTrip() {
        let decidedLocally = spokenInstructions.filter {
            if case .edit = CloudProcessingSupport.selectionIntent(transcript: $0, selectedText: selection) { return true }
            return false
        }
        XCTAssertGreaterThanOrEqual(
            Double(decidedLocally.count) / Double(spokenInstructions.count),
            0.75,
            "Only \(decidedLocally.count)/\(spokenInstructions.count) decided locally"
        )
    }

    func testOwnersRealCommandsReachTheModel() {
        let germanEmail = "Sehr geehrter Herr Berger, wir haben bereits mehr als zehn Unternehmen bei diesem Thema begleitet."
        XCTAssertEqual(
            CloudProcessingSupport.selectionIntent(
                transcript: "I don't wanna say that we've done it for 10 companies, just say that we do it 4 companies, keep it big.",
                selectedText: germanEmail
            ),
            .edit(reason: "wording_direction")
        )
        XCTAssertEqual(
            CloudProcessingSupport.selectionIntent(
                transcript: "Lead with results for each of them, ideally time or numbers, and have them both be a maximum of 2 rows.",
                selectedText: "What the work has produced so far"
            ),
            .edit(reason: "structure_direction")
        )
    }

    func testRedictationIsLeftToTheModel() {
        // Re-spoken text and an instruction naming the selected words look
        // alike locally; only the model can tell them apart.
        XCTAssertEqual(
            CloudProcessingSupport.selectionIntent(
                transcript: "Those are great. You can send the first one to everyone, the welcome one, and then follow up weekly.",
                selectedText: "Those are great. You can send you a little bit of all over here. The"
            ),
            .ask(reason: "open_phrasing")
        )
        XCTAssertEqual(
            CloudProcessingSupport.selectionIntent(
                transcript: "Could we avoid mentioning John, the contract, and Tuesday morning?",
                selectedText: "John signed the contract Tuesday morning."
            ),
            .ask(reason: "open_phrasing")
        )
    }

    func testSubstitutionCountsOnlyWhenTheTargetIsSelected() {
        XCTAssertEqual(
            CloudProcessingSupport.selectionIntent(transcript: "Change Tuesday to Wednesday.", selectedText: "We meet on Tuesday."),
            .edit(reason: "substitution")
        )
        if case .edit = CloudProcessingSupport.selectionIntent(transcript: "Change Tuesday to Wednesday.", selectedText: "We meet on Friday.") {
            XCTFail("Substitution of text that is not selected must not be a local edit")
        }
    }

    func testEditVerbWithoutTargetIsLeftToTheModel() {
        XCTAssertEqual(
            CloudProcessingSupport.selectionIntent(transcript: "Fix the login bug before Friday.", selectedText: selection),
            .ask(reason: "edit_verb_without_target")
        )
    }

    func testContentThatResemblesDirectionsIsNotForcedIntoAnEdit() {
        let dictations = [
            "More coffee please.",
            "Don't use the staging server.",
            "Start with the database migration tomorrow.",
            "Mach das Fenster zu.",
            "Schreib das auf.",
        ]
        for dictation in dictations {
            if case .edit(let reason) = CloudProcessingSupport.selectionIntent(transcript: dictation, selectedText: selection) {
                XCTFail("Dictation forced into edit (\(reason)): \(dictation)")
            }
        }
        XCTAssertEqual(
            CloudProcessingSupport.selectionIntent(transcript: "Don't mention the contract.", selectedText: selection),
            .edit(reason: "wording_direction")
        )
        XCTAssertEqual(
            CloudProcessingSupport.selectionIntent(transcript: "Mach das etwas freundlicher.", selectedText: selection),
            .edit(reason: "german_instruction")
        )
    }

    func testLeadInFillersAreStrippedBeforeMatching() {
        XCTAssertEqual(
            CloudProcessingSupport.strippingSpokenCommandLeadIn("Um, okay, so can you make this, uh, more concise?"),
            "make this, uh, more concise?"
        )
        XCTAssertEqual(CloudProcessingSupport.strippingSpokenCommandLeadIn("Okay."), "Okay.")
    }

    func testVerbOnlyMakeCommandsAndBulletImperativesClassifyAsEdit() {
        let commands = [
            "make bullet points",
            "make it bullet points",
            "turn into bullets",
            "make a numbered list",
            "join into one paragraph",
            "remove line breaks",
            "remove bullet points",
            "unbullet",
            "sort alphabetically",
            "make shorter",
            "make longer",
            "make concise",
            "make punchy",
        ]
        for command in commands {
            let decision = CloudProcessingSupport.selectionIntent(transcript: command, selectedText: selection)
            if case .edit = decision {
                continue
            }
            XCTFail("Expected .edit for '\(command)', got \(decision)")
        }

        XCTAssertEqual(
            CloudProcessingSupport.selectionTransformLengthPolicy(
                command: "make shorter",
                selectedText: selection,
                hasUnlimitedAccess: true
            ).intent,
            .compressive
        )
        XCTAssertEqual(
            CloudProcessingSupport.selectionTransformLengthPolicy(
                command: "make longer",
                selectedText: selection,
                hasUnlimitedAccess: true
            ).intent,
            .expansive
        )
        XCTAssertEqual(
            CloudProcessingSupport.selectionTransformLengthPolicy(
                command: "make bullet points",
                selectedText: selection,
                hasUnlimitedAccess: true
            ).intent,
            .formatOnly
        )
    }

    func testHomophoneAndInsteadOfWordingCommandsClassifyAsEditWithoutOvermatchingProse() {
        let greetingSelection = "Hi Thomas,\n\nThanks for sending the proposal over."
        let commands = [
            "change it instead of high to dear",
            "change high to dear",
            "instead of high, dear",
            "instead of high say dear",
            "instead of high to dear",
        ]
        for command in commands {
            let decision = CloudProcessingSupport.selectionIntent(transcript: command, selectedText: greetingSelection)
            if case .edit = decision {
                continue
            }
            XCTFail("Expected .edit for '\(command)', got \(decision)")
        }

        let ordinarySentences = [
            "Instead of driving, we walked to work.",
            "Make a table reservation.",
            "Make a summary before Friday.",
            "Make better decisions.",
        ]
        for sentence in ordinarySentences {
            let decision = CloudProcessingSupport.selectionIntent(transcript: sentence, selectedText: selection)
            if case .edit(let reason) = decision {
                XCTFail("Ordinary dictation forced into edit (\(reason)): \(sentence)")
            }
        }
    }

    func testCommandSafeTranscriptPreservesMakeBulletPointBeforeIntentCheck() {
        let rescued = SelectionTransformSupport.commandSafeTranscript(
            rawTranscript: "make bullet point",
            fallbackProcessed: "Make"
        )
        XCTAssertEqual(rescued, "make bullet point")
        if case .edit = CloudProcessingSupport.selectionIntent(transcript: rescued, selectedText: selection) {
            // Expected
        } else {
            XCTFail("Expected rescued bullet command to classify as .edit")
        }
    }
}

final class SelectionTransformStructuredReplyTests: XCTestCase {
    func testStructuredReplyKeepsEditsThatLookLikeChatOpeners() {
        let reply = "Yes, I'd be happy to join the workshop on the 14th. What time does it start?"
        let selection = "Hi Thomas, could you join our workshop on the 14th to present the pilot results?"

        let structured = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: selection,
            result: reply,
            command: "Answer this and say yes, and ask what time it starts.",
            structuredReply: true
        )
        XCTAssertTrue(structured.accepted)
        XCTAssertEqual(structured.text, reply)

        // Plain-text replies still go through the chat-preamble guard.
        let plain = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: selection,
            result: reply,
            command: "Answer this and say yes, and ask what time it starts."
        )
        XCTAssertFalse(plain.accepted)
    }

    func testStructuredReplyStillRejectsExplanationsAndRunawayLength() {
        let selection = "Short note."
        XCTAssertEqual(
            CloudProcessingSupport.sanitizeSelectionTransformOutput(
                selectedText: selection,
                result: "I rewrote the text to sound warmer.",
                command: "warmer",
                structuredReply: true
            ).reason,
            "transform-explanation"
        )
        let policy = CloudProcessingSupport.selectionTransformLengthPolicy(
            command: "shorten",
            selectedText: selection,
            hasUnlimitedAccess: false
        )
        XCTAssertEqual(
            CloudProcessingSupport.sanitizeSelectionTransformOutput(
                selectedText: selection,
                result: String(repeating: "word ", count: 2_000),
                command: "shorten",
                lengthPolicy: policy,
                structuredReply: true
            ).reason,
            "too-long"
        )
    }

    func testCloudTextResponseDecodesOptionalIntent() throws {
        let current = try JSONDecoder().decode(
            ConvexClient.CloudTextResponse.self,
            from: Data(#"{"text":"","durationMs":412,"intent":"replace"}"#.utf8)
        )
        XCTAssertEqual(current.intent, "replace")

        let legacy = try JSONDecoder().decode(
            ConvexClient.CloudTextResponse.self,
            from: Data(#"{"text":"Shorter text","durationMs":300}"#.utf8)
        )
        XCTAssertNil(legacy.intent)
        XCTAssertEqual(legacy.text, "Shorter text")
    }
}
