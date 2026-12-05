import XCTest
@testable import Resonant

final class FillerRemoverTests: XCTestCase {

    // MARK: - Inline repairs: "X or Y, sorry" → "Y"

    func testChoiceRepairSwapsSecondWord() {
        XCTAssertEqual(
            repair("I'm using a Yeti external speaker or microphone, sorry."),
            "I'm using a Yeti external microphone."
        )
    }

    func testChoiceRepairWithoutCommaBeforeSorry() {
        XCTAssertEqual(
            repair("grab the red or blue sorry folder"),
            "grab the blue folder"
        )
    }

    func testPlainChoiceWithoutSorryUntouched() {
        XCTAssertEqual(
            repair("we can have pizza or pasta for lunch"),
            "we can have pizza or pasta for lunch"
        )
    }

    // MARK: - Inline repairs: "X, I mean Y" → "Y"

    func testIMeanSwapsSingleWordWithComma() {
        XCTAssertEqual(
            repair("meet on Tuesday, I mean Wednesday"),
            "meet on Wednesday"
        )
    }

    func testIMeanWithoutCommaLeavesTextAlone() {
        // "yeah I mean yes" is filler, not a correction — no comma guard.
        XCTAssertEqual(
            repair("yeah I mean yes"),
            "yeah I mean yes"
        )
    }

    // MARK: - Inline repairs: "X, no, Y" -> "Y"

    func testNoCommaSwapsSingleWordCorrection() {
        XCTAssertEqual(
            repair("meet on Monday, no, Tuesday"),
            "meet on Tuesday"
        )
    }

    func testNoWithoutCommaDoesNotEatValidNegativePhrase() {
        XCTAssertEqual(
            repair("there are no Tuesday meetings"),
            "there are no Tuesday meetings"
        )
    }

    // MARK: - Inline repairs: "X, or rather Y" → "Y"

    func testOrRatherSwapsSingleWordWithComma() {
        XCTAssertEqual(
            repair("he left Monday, or rather Tuesday"),
            "he left Tuesday"
        )
    }

    func testOrRatherSwapsSingleWordWithoutComma() {
        XCTAssertEqual(
            repair("he left Monday or rather Tuesday"),
            "he left Tuesday"
        )
    }

    // MARK: - Inline repairs: "X no actually Y" → "Y"

    func testNoActuallySwapsSingleWordWithoutDroppingSentenceFrame() {
        XCTAssertEqual(
            repair("meet on Tuesday no actually Wednesday"),
            "meet on Wednesday"
        )
    }

    func testActuallyNoSwapsSingleWordWithoutDroppingSentenceFrame() {
        XCTAssertEqual(
            repair("the deadline is Tuesday actually no Wednesday"),
            "the deadline is Wednesday"
        )
    }

    func testNoWaitSwapsSingleWordWithoutDroppingSentenceFrame() {
        XCTAssertEqual(
            repair("set it to blue no wait green"),
            "set it to green"
        )
    }

    func testWaitButActuallySwapsSingleWordWithoutDroppingSentenceFrame() {
        XCTAssertEqual(
            repair("set it to blue wait but actually green"),
            "set it to green"
        )
    }

    func testButActuallySwapsSingleWordWithoutDroppingSentenceFrame() {
        XCTAssertEqual(
            repair("send it Monday but actually Tuesday"),
            "send it Tuesday"
        )
    }

    // MARK: - Phrase-level repairs

    func testScratchThatWithReplacementStripsAbandonedPrefix() {
        XCTAssertEqual(
            repair("call Priya at noon scratch that call her at one"),
            "Call her at one"
        )
    }

    func testScratchThisWithReplacementStripsAbandonedPrefix() {
        XCTAssertEqual(
            repair("use the first paragraph scratch this use the second paragraph"),
            "Use the second paragraph"
        )
    }

    func testNeverMindWithReplacementStripsAbandonedPrefix() {
        XCTAssertEqual(
            repair("use the old plan never mind use the revised plan"),
            "Use the revised plan"
        )
    }

    // MARK: - Repeated restart repairs

    func testRepeatedRestartDropsAbandonedWord() {
        XCTAssertEqual(
            repair("we get a new recent mem we get a new recent session"),
            "We get a new recent session"
        )
    }

    func testRepeatedRestartPreservesLeadingContext() {
        XCTAssertEqual(
            repair("Make sure on the left hand side we get a new recent mem we get a new recent session"),
            "Make sure on the left hand side we get a new recent session"
        )
    }

    func testRepeatedRestartIgnoresUnsafeAbandonedConjunction() {
        XCTAssertEqual(
            repair("we get a new recent and we get a new recent session"),
            "we get a new recent and we get a new recent session"
        )
    }

    func testNeverMindWithoutReplacementDoesNotEraseTranscript() {
        let transcript = "ship the first version actually never mind"
        XCTAssertEqual(repair(transcript), transcript)
    }

    func testNeverMindButDoesNotStripPrefix() {
        let transcript = "sometimes we say actually never mind but keep the rest"
        XCTAssertEqual(repair(transcript), transcript)
    }

    func testWaitActuallyBeforeNeverMindButDoesNotStripPrefix() {
        let transcript = "let's use Tuesday wait actually never mind but keep exploring"
        XCTAssertEqual(repair(transcript), transcript)
    }

    // MARK: - Adjacent stutter collapse

    func testCollapsesDoubledArticle() {
        XCTAssertEqual(
            repair("I want the the button to look pressed"),
            "I want the button to look pressed"
        )
    }

    func testCollapsesRecapitalizedArticleRestart() {
        XCTAssertEqual(
            repair("move it to the user and the The step should show channels"),
            "move it to the user and the step should show channels"
        )
    }

    func testCollapsesDoubledSubjectPronoun() {
        XCTAssertEqual(
            repair("or I I don't know if he's good"),
            "or I don't know if he's good"
        )
    }

    func testCollapsesTripledPronoun() {
        XCTAssertEqual(
            repair("I I I think we should ship it"),
            "I think we should ship it"
        )
    }

    func testCollapsesDoubledContraction() {
        XCTAssertEqual(
            repair("it's it's probably something we need to do"),
            "it's probably something we need to do"
        )
    }

    // MARK: - Stutter collapse false-positive guards

    func testDoesNotCollapseDoubledAuxiliary() {
        // "had had" is grammatical (past perfect of "have").
        XCTAssertEqual(
            repair("the cake I had had went moldy"),
            "the cake I had had went moldy"
        )
    }

    func testDoesNotCollapseDoubledTo() {
        // "go to to what" — preposition + infinitive marker, both intended.
        XCTAssertEqual(
            repair("clear from what step we go to to what step we land on"),
            "clear from what step we go to to what step we land on"
        )
    }

    func testDoesNotCollapseDoubledThat() {
        XCTAssertEqual(
            repair("the thing that that he mentioned was wrong"),
            "the thing that that he mentioned was wrong"
        )
    }

    func testDoesNotCollapseEmphaticContentWord() {
        XCTAssertEqual(
            repair("that was very very good"),
            "that was very very good"
        )
    }

    func testDoesNotCollapseObjectPronounBeforeClauseSubject() {
        // "told you you should" — object pronoun then clause subject, valid.
        XCTAssertEqual(
            repair("I told you you should go now"),
            "I told you you should go now"
        )
    }

    func testDoesNotCollapseCollapsibleWordAcrossComma() {
        // A comma between the copies signals deliberate phrasing, not a stutter.
        XCTAssertEqual(
            repair("pick the, the second option please"),
            "pick the, the second option please"
        )
    }

    func testDoesNotCollapseArticleBeforeTitledProperNoun() {
        // "the The Office" / "the The North Face" are article + titled proper
        // noun, not stutters — the capital must survive.
        XCTAssertEqual(
            repair("we should watch the The Office reruns tonight"),
            "we should watch the The Office reruns tonight"
        )
        XCTAssertEqual(
            repair("buy the The North Face jacket today"),
            "buy the The North Face jacket today"
        )
    }

    func testPreservesBandNamedTheThe() {
        XCTAssertEqual(
            repair("I really love the band The The"),
            "I really love the band The The"
        )
    }

    func testCollapsesStutterButPreservesParagraphBreak() {
        // The stutter on the second line collapses; the paragraph break the
        // pause segmenter inserted upstream must survive cleanup.
        XCTAssertEqual(
            repair("That wraps up the update.\n\nThe the next topic is hiring."),
            "That wraps up the update.\n\nThe next topic is hiring."
        )
    }

    func testPreservesParagraphBreakWithNoStutter() {
        XCTAssertEqual(
            repair("First topic is done.\n\nSecond topic starts now."),
            "First topic is done.\n\nSecond topic starts now."
        )
    }

    // MARK: - Corrections across pause-inserted punctuation
    //
    // The pause before a self-correction routinely becomes a period — from
    // the model's own punctuation or pause segmentation — so repairs must
    // tolerate a sentence boundary sitting on top of the cue.

    func testActuallyNoSwapsAcrossPauseInsertedPeriod() {
        XCTAssertEqual(
            repair("the deadline is Tuesday. Actually no Wednesday."),
            "the deadline is Wednesday."
        )
    }

    func testNoWaitSwapsAcrossCommaAfterCue() {
        XCTAssertEqual(
            repair("set it to blue, no wait, green"),
            "set it to green"
        )
    }

    func testCrossBoundarySwapVetoedWhenReplacementOpensClause() {
        // Sentence-initial "No wait Sarah should join too" is an afterthought
        // clause, not a one-word replacement for "Tuesday".
        let transcript = "that's all for Tuesday. No wait Sarah should join too."
        XCTAssertEqual(repair(transcript), transcript)
    }

    func testStrongCueRetractsAcrossPauseInsertedPeriod() {
        XCTAssertEqual(
            repair("call Priya at noon. Scratch that call her at one."),
            "Call her at one."
        )
    }

    // MARK: - Sentence-scoped false starts

    func testStrongCueCorrectionPreservesEarlierSentence() {
        XCTAssertEqual(
            repair("Send the report to Alice. Call Priya at noon scratch that call her at one."),
            "Send the report to Alice. Call her at one."
        )
    }

    func testCorrectionRepairsOnLaterParagraph() {
        XCTAssertEqual(
            repair("First topic is done.\n\nUse the old plan never mind use the revised plan"),
            "First topic is done.\n\nUse the revised plan"
        )
    }

    func testWeakCueOpeningSentenceIsPreservedAsContent() {
        // A dictated reply like "actually no I disagree" carries the cue as
        // content — with nothing before it to retract, it must survive.
        let transcript = "actually no I disagree with him"
        XCTAssertEqual(repair(transcript), transcript)
    }

    func testWeakCueAfterSentenceBoundaryDoesNotEatPreviousSentence() {
        // Weak connective cues never reach back across a boundary; the
        // previous sentence may be exactly what the speaker meant to keep.
        let transcript = "Ship it Friday. Actually no let's revisit the plan tomorrow."
        XCTAssertEqual(repair(transcript), transcript)
    }

    func testStrongCueAtTextStartIsPreservedAsContent() {
        // "Scratch that off the list" — imperative content, nothing to retract.
        let transcript = "scratch that off the list please"
        XCTAssertEqual(repair(transcript), transcript)
    }

    // MARK: - Non-corrections pass through

    func testStandaloneSorryNotTreatedAsCorrection() {
        XCTAssertEqual(
            repair("I'm sorry I'm late"),
            "I'm sorry I'm late"
        )
    }

    func testSorryAfterChoiceOnlyFiresWithOrMarker() {
        // Without "or <word>" before it, trailing "sorry" is just an apology.
        XCTAssertEqual(
            repair("bring the folder, sorry"),
            "bring the folder, sorry"
        )
    }

    // MARK: - Repeated restart false-positive guards

    func testRepeatedRestartDoesNotCrossSentenceTerminators() {
        let cases = [
            "I love the hero right now. I love the section below the hero.",
            "Make sure it's referenced in the vault. Make sure it's referenced in the blog on my site.",
            "Where do we look? Where do we go? Where are you like?",
            "And they're on Big Hill. They're on Big Hill.",
            "You don't buy if you're neutral. You buy if you're scared.",
            "It's not just a harness. It's not just an individual workflow.",
            "First sentence about the model.\n\nFirst sentence about the server.",
        ]
        for input in cases {
            XCTAssertEqual(repair(input), input, "Unexpected mutation for: \(input)")
        }
    }

    func testRepeatedRestartDoesNotCollapseParallelCommaOrConjunctionClauses() {
        let cases = [
            "You can do number two, you can do number three for what makes sense.",
            "Get meetings there as well and also be an iPhone keyboard and also be a sync.",
            "It clicks and then it shimmers and then it goes back.",
            "Change the border radius in the bottom left and in the bottom right of the preview.",
            "So the AI models used for dictation and the AI models used for meetings are separate.",
            "Use either option, or FN and control holding, or FN and control spacebar.",
            "If I sign in with Google or if I sign in with Apple, both work.",
            "That could be data, that could be wood shavings, that could be anything.",
            "Hit the top point of the logo and the lowest point of the logo and align them.",
        ]
        for input in cases {
            XCTAssertEqual(repair(input), input, "Unexpected mutation for: \(input)")
        }
    }

    func testRepeatedRestartDoesNotCollapseRelationalOrComparativeClauses() {
        let cases = [
            "Make it so that the color of the progression orb matches the color of the default dictation orb.",
            "The settings you change here should match the settings you change there.",
            "The value in column A must equal the value in column B.",
            "The color of A complements the color of B.",
            "The color of A is below the color of B.",
            "The manager of Alice called the manager of Bob.",
            "The primary color of Alice complements the primary color of Bob.",
            "A public page is just a public page.",
            "It is better to use their voice than to use their hands to type.",
            "A design that I based off of a design that I liked.",
            "I would prefer it if the bottom of the hero was at the bottom of the above the fold.",
            "They focus on their roadmap while we focus on their AI roadmap.",
            "She said that he said that she said that he lied.",
            "I know that you know that I know that you care.",
            "I know you know I know you care.",
            "I think you think I think you are wrong.",
            "You can do number two you can do number three for what makes sense.",
            "You can click number one you can click number two and then continue.",
            "You can do number two iterations you can do number three iterations.",
            "Move it to the left move it to the right at the same time.",
            "Move it to the left side move it to the right side.",
        ]
        for input in cases {
            XCTAssertEqual(repair(input), input, "Unexpected mutation for: \(input)")
        }
    }

    func testRepeatedRestartPreservesExactAdjacentPhraseRepeatsAndSentenceStartCapitalization() {
        XCTAssertEqual(
            repair("Done. We get a new recent mem we get a new recent session."),
            "Done. We get a new recent session."
        )
        XCTAssertEqual(
            repair("I want to eat I want to eat dinner."),
            "I want to eat dinner."
        )
        XCTAssertEqual(
            repair("We need to build we need to build it differently."),
            "We need to build it differently."
        )
        XCTAssertEqual(
            repair("I need to put it in the I need to put it away."),
            "I need to put it away."
        )
        XCTAssertEqual(
            repair("I want to look at the I want to look at it differently."),
            "I want to look at it differently."
        )
    }

    // MARK: - Guarded inline repairs (", I mean" and ", no,")

    func testIMeanPreservesDiscourseStartersAndDefinitions() {
        let cases = [
            "No, I mean the SVS.",
            "Yeah, I mean we can capture both, right?",
            "Okay, I mean Dad is already here.",
            "Great, I mean you can test all of it.",
            "Oh, I mean wow, that's impressive.",
            "Boy, I mean wow, that's fast.",
            "Man, I mean wow, that works.",
            "Think for those kinds of companies, I mean yes, it's similar.",
            "By the system, I mean the connected devices inside.",
            "By the connected system, I mean Resonant and the devices.",
            "By Resonant, I mean Resonant Mac.",
            "When I say local, I mean private.",
            "When I say Friday, I mean Saturday.",
            "When I say morning, I mean evening.",
            "By evening, I mean night.",
            "By evening, I mean night, not afternoon.",
            "By evening, I mean night, not afternoon, in this document.",
            "By evening, I mean night, in this document, unless otherwise specified.",
            "By evening, I mean night, in this document, as amended from time to time.",
            "We use local here and by local, I mean private.",
            "In this document, by local, I mean private.",
            "In this document, by local search, I mean private search.",
            "No kidding, I mean truly impressive.",
            "Use the red folder, I mean blue folder.",
            "Open the first window, I mean second window.",
        ]
        for input in cases {
            XCTAssertEqual(repair(input), input, "Unexpected mutation for: \(input)")
        }
    }

    func testInlineRepairsKeepMidClauseContentWordAndLocativeSwaps() {
        XCTAssertEqual(
            repair("Turn right, I mean left at the light."),
            "Turn left at the light."
        )
        XCTAssertEqual(
            repair("Turn right, no, left at the light."),
            "Turn left at the light."
        )
        XCTAssertEqual(
            repair("Click okay, I mean cancel in the dialog."),
            "Click cancel in the dialog."
        )
        XCTAssertEqual(
            repair("Meet me by the bank, I mean library."),
            "Meet me by the library."
        )
        XCTAssertEqual(
            repair("At the corner, by the bank, I mean library, wait there."),
            "At the corner, by the library, wait there."
        )
        XCTAssertEqual(
            repair("Choose yes, I mean no before continuing."),
            "Choose no before continuing."
        )
        XCTAssertEqual(
            repair("Move it there, I mean here please."),
            "Move it here please."
        )
        XCTAssertEqual(
            repair("Send it to him, I mean her instead."),
            "Send it to her instead."
        )
        XCTAssertEqual(
            repair("Send it to him, I mean you instead."),
            "Send it to you instead."
        )
        XCTAssertEqual(
            repair("Pick mine, I mean his instead."),
            "Pick his instead."
        )
        XCTAssertEqual(
            repair("I, I mean we should go."),
            "We should go."
        )
        XCTAssertEqual(
            repair("hello, I, I mean we should go."),
            "hello, we should go."
        )
        XCTAssertEqual(
            repair("By Friday, I mean Saturday, not Sunday, we need to ship."),
            "By Saturday, not Sunday, we need to ship."
        )
        XCTAssertEqual(
            repair("By Friday, I mean Saturday, the team ships."),
            "By Saturday, the team ships."
        )
        XCTAssertEqual(
            repair("By Friday, I mean Saturday, at the latest, we need to ship."),
            "By Saturday, at the latest, we need to ship."
        )
        XCTAssertEqual(
            repair("By Friday, I mean Saturday, in the worst case, we need to ship."),
            "By Saturday, in the worst case, we need to ship."
        )
        XCTAssertEqual(
            repair("Use John's, I mean Mary's."),
            "Use Mary's."
        )
        XCTAssertEqual(
            repair("Choose check-in, I mean check-out."),
            "Choose check-out."
        )
        XCTAssertEqual(
            repair("By Friday, I mean Saturday, we need to ship."),
            "By Saturday, we need to ship."
        )
        XCTAssertEqual(
            repair("Use a, I mean the red folder."),
            "Use the red folder."
        )
        XCTAssertEqual(
            repair("Use the, no, a red folder."),
            "Use a red folder."
        )
    }

    func testCommaNoPreservesListsDiscourseAndRepeats() {
        let cases = [
            "Check off yes, no, maybe on the form.",
            "The options are yes, no, sometimes.",
            "Actually, no, keep them there.",
            "As I said, no, do not touch it.",
            "No, no, no, we are not going.",
            "Need engineers, no, you can help make every department faster.",
            "Slack and email forward pack, no, not necessary.",
            "Use the red folder, no, blue folder.",
        ]
        for input in cases {
            XCTAssertEqual(repair(input), input, "Unexpected mutation for: \(input)")
        }
    }

    // MARK: - Filler removal punctuation & capitalization

    func testFillerRemovalPreservesSentenceStartCapitalization() {
        XCTAssertEqual(
            clean("Update the login section. Um and yeah that works."),
            "Update the login section. And yeah that works."
        )
        XCTAssertEqual(
            clean("Update the login section. um and yeah that works."),
            "Update the login section. And yeah that works."
        )
        XCTAssertEqual(
            clean("Keep it as they like. Uh um but for now wait."),
            "Keep it as they like. But for now wait."
        )
        XCTAssertEqual(
            clean("How do I use it? Um and then click save."),
            "How do I use it? And then click save."
        )
        XCTAssertEqual(
            clean("Those heroes we can remove. Uh those uh descriptions in the hero we can remove."),
            "Those heroes we can remove. Those descriptions in the hero we can remove."
        )
        XCTAssertEqual(
            clean("Um, before emailing people, check the footer."),
            "Before emailing people, check the footer."
        )
        XCTAssertEqual(
            clean("um, before emailing people, check the footer."),
            "Before emailing people, check the footer."
        )
    }

    func testFillerRemovalPreservesCamelCaseAfterSentenceBoundary() {
        XCTAssertEqual(
            clean("Check the docs. Um iPhone sync works now."),
            "Check the docs. iPhone sync works now."
        )
        XCTAssertEqual(
            clean("Ship it. Uh macOS 15 is ready."),
            "Ship it. macOS 15 is ready."
        )
    }

    func testFillerRemovalEliminatesDoublePeriodsFromStandaloneFillerSentence() {
        XCTAssertEqual(
            clean("Check if it's on or off. Hmm. I'm not sure."),
            "Check if it's on or off. I'm not sure."
        )
        XCTAssertEqual(
            clean("Yeah, got it. Hmm. Hmm. Okay."),
            "Yeah, got it. Okay."
        )
        XCTAssertEqual(
            clean("Hmm. Let's go."),
            "Let's go."
        )
        XCTAssertEqual(
            clean("I think we should go, um."),
            "I think we should go."
        )
    }

    func testFillerRemovalCleansOrphanedParentheticalCommaButKeepsGrammaticalComma() {
        XCTAssertEqual(
            clean("Bring in all of the, um, PRs from today."),
            "Bring in all of the PRs from today."
        )
        XCTAssertEqual(
            clean("He said he would, um, which surprised me."),
            "He said he would, which surprised me."
        )
        XCTAssertEqual(
            clean("He said he would, um, you know?"),
            "He said he would, you know?"
        )
        XCTAssertEqual(
            clean("He said he would, um, I think."),
            "He said he would, I think."
        )
        XCTAssertEqual(
            clean("You can, um, can't you?"),
            "You can, can't you?"
        )
        XCTAssertEqual(
            clean("We should, um, shouldn't we?"),
            "We should, shouldn't we?"
        )
        XCTAssertEqual(
            clean("For the vault, uh, I don't love the eyebrows."),
            "For the vault, I don't love the eyebrows."
        )
        XCTAssertEqual(
            clean("If you are looking for that, um, check the manual."),
            "If you are looking for that, check the manual."
        )
        XCTAssertEqual(
            clean("As for that, uh, we should discuss it later."),
            "As for that, we should discuss it later."
        )
        XCTAssertEqual(
            clean("When it is red, um, cars should stop."),
            "When it is red, cars should stop."
        )
        XCTAssertEqual(
            clean("Though small, um, businesses matter here."),
            "Though small, businesses matter here."
        )
        XCTAssertEqual(
            clean("To finish, um, the team worked late."),
            "To finish, the team worked late."
        )
        XCTAssertEqual(
            clean("Having finished, um, the team left."),
            "Having finished, the team left."
        )
        XCTAssertEqual(
            clean("Finished, um, the project that we approved was archived."),
            "Finished, the project that we approved was archived."
        )
        XCTAssertEqual(
            clean("Please stop, um, John."),
            "Please stop, John."
        )
        XCTAssertEqual(
            clean("Please stop, um, children."),
            "Please stop, children."
        )
        XCTAssertEqual(
            clean("Among the young, um, voters are skeptical."),
            "Among the young, voters are skeptical."
        )
        XCTAssertEqual(
            clean("Among the young, um, men and women are skeptical."),
            "Among the young, men and women are skeptical."
        )
        XCTAssertEqual(
            clean("Among the young, um, voters who care are skeptical."),
            "Among the young, voters who care are skeptical."
        )
    }

    func testFillerRemovalPreservesParagraphBreaksAndEllipses() {
        XCTAssertEqual(
            clean("First line. Um\n\nUm, second line."),
            "First line.\n\nSecond line."
        )
        XCTAssertEqual(
            clean("First line.\n\nUm\n\nsecond line."),
            "First line.\n\nSecond line."
        )
        XCTAssertEqual(
            clean("Um\nnext sentence is here."),
            "Next sentence is here."
        )
        XCTAssertEqual(
            clean("Next sentence is here.\nUm"),
            "Next sentence is here."
        )
        XCTAssertEqual(
            clean("Wait... um... okay."),
            "Wait... okay."
        )
        XCTAssertEqual(
            clean("Wait um... okay."),
            "Wait... okay."
        )
        XCTAssertEqual(
            clean("Um... okay."),
            "Okay."
        )
    }

    // MARK: - Helpers

    private func repair(_ text: String) -> String {
        FillerRemover().process(
            text,
            removeFillersEnabled: false,
            removeFalseStartsEnabled: true
        )
    }

    private func clean(_ text: String) -> String {
        FillerRemover().process(
            text,
            removeFillersEnabled: true,
            removeFalseStartsEnabled: true
        )
    }
}
