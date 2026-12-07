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

    func testAttachmentAndInvisibleOnlySelectionsBypassSelectionTransform() {
        let nonTransformableSelections = [
            "",
            "   \n\t  ",
            "\u{FFFC}",
            " \u{FFFC}\n\u{200B}\u{2060}\u{FEFF} ",
            "\u{200B}\u{200C}\u{200D}\u{00AD}",
            "\u{0000}\u{0007}",
            "\u{FE0F}",
            "\u{115F}",
            "\u{FFA0}",
            "\u{2800}",
            "\u{FFFF}",
        ]
        for selected in nonTransformableSelections {
            XCTAssertFalse(
                SelectionTransformSupport.hasTransformableSelectedText(selected),
                "Expected non-transformable selection for \(selected.debugDescription)"
            )
            XCTAssertEqual(
                CloudProcessingSupport.selectionIntent(transcript: "Make this shorter.", selectedText: selected),
                .replace(reason: "empty_selection")
            )
            XCTAssertEqual(
                CloudProcessingSupport.selectionIntent(transcript: "How do people get the application on their iPhone?", selectedText: selected),
                .replace(reason: "empty_selection")
            )
        }

        // Visible symbols, emojis (including variation-selector clusters), and
        // selections with a leading U+FFFC plus real prose remain transformable.
        XCTAssertTrue(SelectionTransformSupport.hasTransformableSelectedText("🚀"))
        XCTAssertTrue(SelectionTransformSupport.hasTransformableSelectedText("❤️"))
        XCTAssertTrue(SelectionTransformSupport.hasTransformableSelectedText("—"))
        XCTAssertTrue(SelectionTransformSupport.hasTransformableSelectedText("\u{FFFC}Keep this sentence."))
        XCTAssertEqual(
            CloudProcessingSupport.selectionIntent(transcript: "Remove emojis.", selectedText: "🚀"),
            .edit(reason: "edit_verb_target")
        )
    }

    func testLongOpenEditInstructionIsNotOverwrittenLocally() {
        let paragraph = "Our quarterly rollout plan gives enterprise teams a confident path to adopt the platform without disrupting existing compliance workflows."
        let longInstruction = "Looking at what I highlighted here, I want you to tighten the language substantially, remove anything repetitive, keep the meaning exactly the same, and make the result suitable for a busy executive who only has a few seconds to understand the main point."

        XCTAssertEqual(
            CloudProcessingSupport.selectionIntent(transcript: longInstruction, selectedText: paragraph),
            .ask(reason: "open_phrasing")
        )
    }

    func testPassivelySelectedURLBypassesSelectionTransformOnOpenPhrasing() {
        let selectedURL = "https://example.com/article"
        XCTAssertEqual(
            CloudProcessingSupport.selectionIntent(
                transcript: "Let's meet tomorrow afternoon.",
                selectedText: selectedURL
            ),
            .replace(reason: "url_selection_open_phrasing")
        )
        XCTAssertEqual(
            CloudProcessingSupport.selectionIntent(
                transcript: "Let's meet tomorrow afternoon.",
                selectedText: "example.com/article"
            ),
            .replace(reason: "url_selection_open_phrasing")
        )
        XCTAssertEqual(
            CloudProcessingSupport.selectionIntent(
                transcript: "make this shorter",
                selectedText: selectedURL
            ),
            .edit(reason: "style_fragment")
        )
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

    func testSanitizeSelectionTransformOutputRejectsLeakedPromptXMLTagsAndInvisibleOnlyOutput() {
        let leakedApp = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "How do people install Resonant?",
            result: "How do people get the application on their iPhone? <app>parakeet-swift / Resonant Studio on TMS M4</app>",
            command: "make this clearer",
            structuredReply: true
        )
        XCTAssertFalse(leakedApp.accepted)
        XCTAssertEqual(leakedApp.reason, "prompt-markup-leak")

        let leakedClosingSelectedText = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Original sentence.",
            result: "\u{FFFC}</selected_text>\nOkay, it's good, but we need to make some changes here.",
            command: "clean this up",
            structuredReply: true
        )
        XCTAssertFalse(leakedClosingSelectedText.accepted)
        XCTAssertEqual(leakedClosingSelectedText.reason, "prompt-markup-leak")

        let leakedUnstructured = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Original sentence.",
            result: "<spoken_command>make shorter</spoken_command>\nOriginal.",
            command: "make shorter",
            structuredReply: false
        )
        XCTAssertFalse(leakedUnstructured.accepted)
        XCTAssertEqual(leakedUnstructured.reason, "prompt-markup-leak")

        let leakedThink = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Original sentence.",
            result: "<think>unclosed reasoning\nShorter.",
            command: "make shorter",
            structuredReply: true
        )
        XCTAssertFalse(leakedThink.accepted)
        XCTAssertEqual(leakedThink.reason, "prompt-markup-leak")

        // Truncated/malformed closing or opening wrapper tags at token boundaries are also caught.
        let truncatedClosing = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Original sentence.",
            result: "Rewritten text </selected_text",
            command: "make shorter",
            structuredReply: true
        )
        XCTAssertFalse(truncatedClosing.accepted)
        XCTAssertEqual(truncatedClosing.reason, "prompt-markup-leak")

        let truncatedAppClosing = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Original sentence.",
            result: "Rewritten text </app",
            command: "make shorter",
            structuredReply: true
        )
        XCTAssertFalse(truncatedAppClosing.accepted)
        XCTAssertEqual(truncatedAppClosing.reason, "prompt-markup-leak")

        let truncatedAppOpening = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Original sentence.",
            result: "Rewritten text <app",
            command: "make shorter",
            structuredReply: true
        )
        XCTAssertFalse(truncatedAppOpening.accepted)
        XCTAssertEqual(truncatedAppOpening.reason, "prompt-markup-leak")

        let truncatedSelectedTextOpening = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Original sentence.",
            result: "Rewritten text <selected_text",
            command: "make shorter",
            structuredReply: true
        )
        XCTAssertFalse(truncatedSelectedTextOpening.accepted)
        XCTAssertEqual(truncatedSelectedTextOpening.reason, "prompt-markup-leak")

        let partialSelectedOpening = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Original sentence.",
            result: "Rewritten text <selected",
            command: "make shorter",
            structuredReply: true
        )
        XCTAssertFalse(partialSelectedOpening.accepted)
        XCTAssertEqual(partialSelectedOpening.reason, "prompt-markup-leak")

        let partialSelectedClosing = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Original sentence.",
            result: "Rewritten text </selected",
            command: "make shorter",
            structuredReply: true
        )
        XCTAssertFalse(partialSelectedClosing.accepted)
        XCTAssertEqual(partialSelectedClosing.reason, "prompt-markup-leak")

        let spacedOpeningTag = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Original sentence.",
            result: "Short. < selected_text>",
            command: "make shorter",
            structuredReply: true
        )
        XCTAssertFalse(spacedOpeningTag.accepted)
        XCTAssertEqual(spacedOpeningTag.reason, "prompt-markup-leak")

        let spacedOpeningAppTag = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Original sentence.",
            result: "Short. < app>T3 Code | parakeet-swift",
            command: "make shorter",
            structuredReply: true
        )
        XCTAssertFalse(spacedOpeningAppTag.accepted)
        XCTAssertEqual(spacedOpeningAppTag.reason, "prompt-markup-leak")

        let mixedAttachmentOutput = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "\u{FFFC}Keep this sentence.",
            result: "\u{FFFC}Keep this.",
            command: "make shorter",
            structuredReply: true
        )
        XCTAssertFalse(mixedAttachmentOutput.accepted)
        XCTAssertEqual(mixedAttachmentOutput.reason, "prompt-markup-leak")

        // Natural speech referencing "selected text" or "app" over HTML markup
        // must NOT whitelist leaked prompt tags.
        let naturalSelectedTextOverHTML = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<div>Hello</div>",
            result: "Hello.</selected_text>",
            command: "make the selected text shorter",
            structuredReply: true
        )
        XCTAssertFalse(naturalSelectedTextOverHTML.accepted)
        XCTAssertEqual(naturalSelectedTextOverHTML.reason, "prompt-markup-leak")

        let naturalAppWordOverHTML = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<div>Hello</div>",
            result: "Short copy </app>",
            command: "make this app copy shorter",
            structuredReply: true
        )
        XCTAssertFalse(naturalAppWordOverHTML.accepted)
        XCTAssertEqual(naturalAppWordOverHTML.reason, "prompt-markup-leak")

        // Real HTML <select> elements are not confused with truncated <selected_text>.
        let realSelectElement = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<select><option>A</option></select>",
            result: "<select><option>B</option></select>",
            command: "change A to B",
            structuredReply: true
        )
        XCTAssertTrue(realSelectElement.accepted)
        XCTAssertEqual(realSelectElement.text, "<select><option>B</option></select>")

        let invisibleOnly = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Original sentence.",
            result: "\u{FFFC}\u{200B}\u{FE0F}",
            command: "shorten",
            structuredReply: true
        )
        XCTAssertFalse(invisibleOnly.accepted)
        XCTAssertEqual(invisibleOnly.reason, "empty-output")

        // Legitimate HTML/JSX edits introducing or keeping <app> are preserved.
        let legitimateJSX = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<App>Hello</App>",
            result: "<App>World</App>",
            command: "change Hello to World",
            structuredReply: true
        )
        XCTAssertTrue(legitimateJSX.accepted)
        XCTAssertEqual(legitimateJSX.text, "<App>World</App>")

        let divToApp = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<div>Hello</div>",
            result: "<app>Hello</app>",
            command: "change the div element to an app element",
            structuredReply: true,
            appContext: "VS Code | App.tsx"
        )
        XCTAssertTrue(divToApp.accepted)
        XCTAssertEqual(divToApp.text, "<app>Hello</app>")

        let changeTagNameToApp = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<div>Hello</div>",
            result: "<app>Hello</app>",
            command: "change the tag name to app",
            structuredReply: true,
            appContext: "VS Code | App.tsx"
        )
        XCTAssertTrue(changeTagNameToApp.accepted)
        XCTAssertEqual(changeTagNameToApp.text, "<app>Hello</app>")

        let changeDivIntoApp = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<div>Hello</div>",
            result: "<app>Hello</app>",
            command: "change the div into an app",
            structuredReply: true,
            appContext: "VS Code | App.tsx"
        )
        XCTAssertTrue(changeDivIntoApp.accepted)
        XCTAssertEqual(changeDivIntoApp.text, "<app>Hello</app>")

        let renameDivToApp = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<div>Hello</div>",
            result: "<app>Hello</app>",
            command: "rename the div to app",
            structuredReply: true,
            appContext: "VS Code | App.tsx"
        )
        XCTAssertTrue(renameDivToApp.accepted)
        XCTAssertEqual(renameDivToApp.text, "<app>Hello</app>")

        let swapDivForApp = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<div>content</div>",
            result: "<app>content</app>",
            command: "swap the div for an app",
            structuredReply: true,
            appContext: "VS Code | App.tsx"
        )
        XCTAssertTrue(swapDivForApp.accepted)
        XCTAssertEqual(swapDivForApp.text, "<app>content</app>")

        let pluralAppTags = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Hello world",
            result: "<app>Hello world</app>",
            command: "wrap this in app tags",
            structuredReply: true,
            appContext: "VS Code | App.tsx"
        )
        XCTAssertTrue(pluralAppTags.accepted)
        XCTAssertEqual(pluralAppTags.text, "<app>Hello world</app>")

        let explicitThinkTag = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Hello world",
            result: "<think>Hello world</think>",
            command: "wrap this in a think tag",
            structuredReply: true
        )
        XCTAssertTrue(explicitThinkTag.accepted)
        XCTAssertEqual(explicitThinkTag.text, "<think>Hello world</think>")

        let wrapInSelectedText = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Hello world",
            result: "<selected_text>Hello world</selected_text>",
            command: "wrap this in selected_text",
            structuredReply: true
        )
        XCTAssertTrue(wrapInSelectedText.accepted)
        XCTAssertEqual(wrapInSelectedText.text, "<selected_text>Hello world</selected_text>")

        let useSelectedTextAsXMLWrapper = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Hello world",
            result: "<selected_text>Hello world</selected_text>",
            command: "use selected text as the XML wrapper",
            structuredReply: true
        )
        XCTAssertTrue(useSelectedTextAsXMLWrapper.accepted)
        XCTAssertEqual(useSelectedTextAsXMLWrapper.text, "<selected_text>Hello world</selected_text>")

        // Innocent prose mentioning "app tags" must NOT whitelist a stray </app> leak.
        let innocentAppTagsMention = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Hello world",
            result: "Hello world </app>",
            command: "Ask Maya whether the app tags are correct.",
            structuredReply: true
        )
        XCTAssertFalse(innocentAppTagsMention.accepted)
        XCTAssertEqual(innocentAppTagsMention.reason, "prompt-markup-leak")

        // Duplicated injected <app> context is rejected even when original already had one copy.
        let duplicatedInjectedApp = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<app>code | App.tsx</app> Hello",
            result: "<app>code | App.tsx</app> World <app>code | App.tsx</app>",
            command: "change Hello to World",
            structuredReply: true,
            appContext: "code | App.tsx"
        )
        XCTAssertFalse(duplicatedInjectedApp.accepted)
        XCTAssertEqual(duplicatedInjectedApp.reason, "prompt-markup-leak")

        // Mutated/truncated extra <app> pair in lowercase <app> HTML is also rejected when command did not ask to duplicate.
        let mutatedExtraAppPair = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<app>Hello</app>",
            result: "<app>World</app> <app>parakeet-swift</app>",
            command: "change Hello to World",
            structuredReply: true,
            appContext: "T3 Code | parakeet-swift"
        )
        XCTAssertFalse(mutatedExtraAppPair.accepted)
        XCTAssertEqual(mutatedExtraAppPair.reason, "prompt-markup-leak")

        // Even when editing HTML/JSX (including <App>), echoing the injected <app> context header is rejected.
        let injectedAppLeakInHTML = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<div>Hello</div>",
            result: "<div>Hello</div> <app>VS Code | App.tsx</app>",
            command: "change the div element to an app element",
            structuredReply: true,
            appContext: "VS Code | App.tsx"
        )
        XCTAssertFalse(injectedAppLeakInHTML.accepted)
        XCTAssertEqual(injectedAppLeakInHTML.reason, "prompt-markup-leak")

        let injectedAppLeakInJSXApp = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<App>Hello</App>",
            result: "<App>World</App> <app>VS Code | App.tsx</app>",
            command: "change Hello to World",
            structuredReply: true,
            appContext: "VS Code | App.tsx"
        )
        XCTAssertFalse(injectedAppLeakInJSXApp.accepted)
        XCTAssertEqual(injectedAppLeakInJSXApp.reason, "prompt-markup-leak")

        let injectedAppLeakWithNewline = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<App>Hello</App>",
            result: "<App>World</App> <app>\nVS Code | App.tsx</app>",
            command: "change Hello to World",
            structuredReply: true,
            appContext: "VS Code | App.tsx"
        )
        XCTAssertFalse(injectedAppLeakWithNewline.accepted)
        XCTAssertEqual(injectedAppLeakWithNewline.reason, "prompt-markup-leak")

        let strayClosingAppInJSX = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<App>Hello</App>",
            result: "<App>World</App> </app>",
            command: "change Hello to World",
            structuredReply: true
        )
        XCTAssertFalse(strayClosingAppInJSX.accepted)
        XCTAssertEqual(strayClosingAppInJSX.reason, "prompt-markup-leak")

        let strayClosingAppInLowercaseHTML = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<app>Hello</app>",
            result: "<app>World</app> </app>",
            command: "change Hello to World",
            structuredReply: true
        )
        XCTAssertFalse(strayClosingAppInLowercaseHTML.accepted)
        XCTAssertEqual(strayClosingAppInLowercaseHTML.reason, "prompt-markup-leak")

        // Ordinary math comparisons like "x < app" are not treated as XML tags.
        let mathComparison = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "if (x < limit) return;",
            result: "if (x < app) return;",
            command: "change limit to app",
            structuredReply: true
        )
        XCTAssertTrue(mathComparison.accepted)
        XCTAssertEqual(mathComparison.text, "if (x < app) return;")

        // Ordinary prose like "format the selected text elements consistently" must NOT
        // allow leaked <selected_text> wrappers.
        let formatSelectedTextElements = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "First item. Second item.",
            result: "<selected_text>- First item.\n- Second item.</selected_text>",
            command: "format the selected text elements consistently",
            structuredReply: true
        )
        XCTAssertFalse(formatSelectedTextElements.accepted)
        XCTAssertEqual(formatSelectedTextElements.reason, "prompt-markup-leak")

        // Generic "add ..." instructions (e.g. punctuation) must NOT allow duplicated <app> pairs.
        let addCommaDoesNotAllowDuplicatedApp = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<app>Hello</app>",
            result: "<app>Hello,</app><app>Hello,</app>",
            command: "add a comma after Hello",
            structuredReply: true
        )
        XCTAssertFalse(addCommaDoesNotAllowDuplicatedApp.accepted)
        XCTAssertEqual(addCommaDoesNotAllowDuplicatedApp.reason, "prompt-markup-leak")

        // Explicit lowercase requests allow <App> -> <app>.
        let lowercaseAppTags = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<App>Hello</App>",
            result: "<app>Hello</app>",
            command: "lowercase the tags",
            structuredReply: true
        )
        XCTAssertTrue(lowercaseAppTags.accepted)
        XCTAssertEqual(lowercaseAppTags.text, "<app>Hello</app>")

        // Whitespace between "<" and "/" still counts as a leaked closing prompt wrapper.
        let spacedClosingApp = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Some text.",
            result: "Short. < /app>",
            command: "make shorter",
            structuredReply: true
        )
        XCTAssertFalse(spacedClosingApp.accepted)
        XCTAssertEqual(spacedClosingApp.reason, "prompt-markup-leak")

        let spacedClosingSelectedText = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Some text.",
            result: "Short. < /selected_text>",
            command: "make shorter",
            structuredReply: true
        )
        XCTAssertFalse(spacedClosingSelectedText.accepted)
        XCTAssertEqual(spacedClosingSelectedText.reason, "prompt-markup-leak")

        // Content mentions of "duplicate"/"twice" must NOT permit duplicated <app> pairs.
        let removeDuplicateWordsDoesNotAllowTagDuplication = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<app>duplicate duplicate</app>",
            result: "<app>duplicate</app><app>duplicate</app>",
            command: "remove duplicate words",
            structuredReply: true
        )
        XCTAssertFalse(removeDuplicateWordsDoesNotAllowTagDuplication.accepted)
        XCTAssertEqual(removeDuplicateWordsDoesNotAllowTagDuplication.reason, "prompt-markup-leak")

        let replaceWithTwiceDoesNotAllowTagDuplication = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<app>two times</app>",
            result: "<app>twice</app><app>twice</app>",
            command: "replace two times with twice",
            structuredReply: true
        )
        XCTAssertFalse(replaceWithTwiceDoesNotAllowTagDuplication.accepted)
        XCTAssertEqual(replaceWithTwiceDoesNotAllowTagDuplication.reason, "prompt-markup-leak")

        // Legitimate shell redirections like "cat <limit" -> "cat <app" / "cat <selected"
        // are preserved when the command explicitly renames the unclosed `<token`.
        let shellRedirectionApp = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "cat <limit",
            result: "cat <app",
            command: "change limit to app",
            structuredReply: true
        )
        XCTAssertTrue(shellRedirectionApp.accepted)
        XCTAssertEqual(shellRedirectionApp.text, "cat <app")

        let shellRedirectionSelected = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "cat <limit",
            result: "cat <selected",
            command: "change limit to selected",
            structuredReply: true
        )
        XCTAssertTrue(shellRedirectionSelected.accepted)
        XCTAssertEqual(shellRedirectionSelected.text, "cat <selected")

        let shellRedirectionSelectedText = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "cat <limit",
            result: "cat <selected_text",
            command: "change limit to selected_text",
            structuredReply: true
        )
        XCTAssertTrue(shellRedirectionSelectedText.accepted)
        XCTAssertEqual(shellRedirectionSelectedText.text, "cat <selected_text")

        // Legitimate boolean comparisons containing both `<` and `>` (including keyword operators like Python `and`) are NOT XML tags.
        let codeComparisonWithLessAndGreater = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Validate inputs.",
            result: "if (x < app && y > z) { validate(); }",
            command: "add a check that x is less than app and y is greater than z",
            structuredReply: true
        )
        XCTAssertTrue(codeComparisonWithLessAndGreater.accepted)
        XCTAssertEqual(codeComparisonWithLessAndGreater.text, "if (x < app && y > z) { validate(); }")

        let pythonComparisonWithLessAndGreater = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Validate inputs.",
            result: "if x < app and y > z:\n    validate()",
            command: "add a check that x is less than app and y is greater than z",
            structuredReply: true
        )
        XCTAssertTrue(pythonComparisonWithLessAndGreater.accepted)
        XCTAssertEqual(pythonComparisonWithLessAndGreater.text, "if x < app and y > z:\n    validate()")

        // Spaced truncated `< app` and `<before` wrappers are still rejected.
        let spacedTruncatedApp = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Original text.",
            result: "Rewritten text < app",
            command: "make shorter",
            structuredReply: true
        )
        XCTAssertFalse(spacedTruncatedApp.accepted)
        XCTAssertEqual(spacedTruncatedApp.reason, "prompt-markup-leak")

        let truncatedBefore = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Original text.",
            result: "Rewritten text <before",
            command: "make shorter",
            structuredReply: true
        )
        XCTAssertFalse(truncatedBefore.accepted)
        XCTAssertEqual(truncatedBefore.reason, "prompt-markup-leak")

        // Closing an unclosed opening <app> tag balances it rather than duplicating it.
        let closeUnclosedAppTag = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<app>Hello",
            result: "<app>Hello</app>",
            command: "close the app tag",
            structuredReply: true
        )
        XCTAssertTrue(closeUnclosedAppTag.accepted)
        XCTAssertEqual(closeUnclosedAppTag.text, "<app>Hello</app>")

        // Explicitly requested prompt tags cannot be duplicated without asking,
        // even when `original` already contains a copy of the target tag.
        let duplicatedExplicitAppWrap = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Hello world",
            result: "<app>Hello world</app><app>Hello world</app>",
            command: "wrap this in app tags",
            structuredReply: true
        )
        XCTAssertFalse(duplicatedExplicitAppWrap.accepted)
        XCTAssertEqual(duplicatedExplicitAppWrap.reason, "prompt-markup-leak")

        let duplicatedExplicitWrapOverExistingApp = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<app>Hello</app>",
            result: "<app>Hello</app><app>Hello</app>",
            command: "wrap this in app tags",
            structuredReply: true
        )
        XCTAssertFalse(duplicatedExplicitWrapOverExistingApp.accepted)
        XCTAssertEqual(duplicatedExplicitWrapOverExistingApp.reason, "prompt-markup-leak")

        // Ordinary prose referring to an "app component" does NOT whitelist <app> leaks.
        let makeCopyShorterForAppComponent = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Welcome to our product. We are glad you are here.",
            result: "<app>Welcome to our product.</app>",
            command: "make the copy shorter for the app component",
            structuredReply: true
        )
        XCTAssertFalse(makeCopyShorterForAppComponent.accepted)
        XCTAssertEqual(makeCopyShorterForAppComponent.reason, "prompt-markup-leak")

        let addAppComponentToRoadmap = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Roadmap: onboarding revamp.",
            result: "<app>Roadmap: onboarding revamp. Add an app component.</app>",
            command: "add an app component to the roadmap",
            structuredReply: true
        )
        XCTAssertFalse(addAppComponentToRoadmap.accepted)
        XCTAssertEqual(addAppComponentToRoadmap.reason, "prompt-markup-leak")

        let makeThisAppComponentCopyShorter = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "<div>Welcome to our product. We are glad you are here.</div>",
            result: "<app>Welcome to our product.</app>",
            command: "make this app component copy shorter",
            structuredReply: true
        )
        XCTAssertFalse(makeThisAppComponentCopyShorter.accepted)
        XCTAssertEqual(makeThisAppComponentCopyShorter.reason, "prompt-markup-leak")

        // Structured replies that echo the command as a prefix before replacement text
        // or retry meta-text are rejected as command-echo.
        let structuredCommandPrefixEcho = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "This draft needs a lot more work before we can ship it.",
            result: "make this shorter: This needs work.",
            command: "make this shorter",
            structuredReply: true
        )
        XCTAssertFalse(structuredCommandPrefixEcho.accepted)
        XCTAssertEqual(structuredCommandPrefixEcho.reason, "command-echo")

        let structuredChatterCommandPrefixEcho = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "This draft needs a lot more work before we can ship it.",
            result: "Sure, make this shorter: This needs work.",
            command: "make this shorter",
            structuredReply: true
        )
        XCTAssertFalse(structuredChatterCommandPrefixEcho.accepted)
        XCTAssertEqual(structuredChatterCommandPrefixEcho.reason, "command-echo")

        let structuredRetryMetaEcho = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "This draft needs a lot more work before we can ship it.",
            result: "make this shorter\n\nRetry because the previous response was rejected: prompt-markup-leak.",
            command: "make this shorter",
            structuredReply: true
        )
        XCTAssertFalse(structuredRetryMetaEcho.accepted)
        XCTAssertEqual(structuredRetryMetaEcho.reason, "command-echo")

        // Python chained comparisons (`if x < app > z:`) are not XML tags.
        let pythonChainedComparison = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "Validate inputs.",
            result: "if x < app > z:\n    validate()",
            command: "add a check that x is less than app and app is greater than z",
            structuredReply: true
        )
        XCTAssertTrue(pythonChainedComparison.accepted)
        XCTAssertEqual(pythonChainedComparison.text, "if x < app > z:\n    validate()")

        // Angle-bracket substitutions phrased with "use ... instead of ..." are accepted.
        let cppTemplateUseInsteadOf = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: "std::vector<limit> values;",
            result: "std::vector<app> values;",
            command: "use app instead of limit",
            structuredReply: true
        )
        XCTAssertTrue(cppTemplateUseInsteadOf.accepted)
        XCTAssertEqual(cppTemplateUseInsteadOf.text, "std::vector<app> values;")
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
