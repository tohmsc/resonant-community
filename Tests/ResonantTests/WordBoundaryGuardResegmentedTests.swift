import AppKit
import XCTest
@testable import Resonant

/// A recognizer transcript whose words came back re-cut at new places:
/// pieces of neighbouring words glued into new tokens ("or" + "ed" → "ored",
/// "re" + "al" → "real") between the shreds. Seen in a delivered dictation.
final class WordBoundaryGuardResegmentedTests: XCTestCase {
    private static let raw = "I think Tela has their own compute or editing environment and infrastructure already though."
    private static let delivered = "I think tel a has their own comp ute ored it in gen vir on ment and in fra structu real ready though."

    private func delivery(_ after: String, from before: String) -> WordBoundaryGuard.Outcome {
        WordBoundaryGuard.checkedForDelivery(after, source: before, language: "en", knownTerms: [])
    }

    // MARK: - Re-cuts are put back

    func testDeliveryCheckPutsBackWordsRecutAcrossBoundaries() {
        let outcome = delivery(Self.delivered, from: Self.raw)
        XCTAssertEqual(outcome.text, Self.raw)
        // "Tela", "compute", "or editing environment", "infrastructure already".
        XCTAssertEqual(outcome.shreddedSpanCount, 4)
        XCTAssertEqual(outcome.restoredSpanCount, 0)
    }

    func testStageGuardPutsBackWordsRecutAcrossBoundaries() {
        let outcome = WordBoundaryGuard.restore(
            before: Self.raw,
            after: Self.delivered,
            policy: .stage(language: "en", knownTerms: [])
        )
        XCTAssertEqual(outcome.text, Self.raw)
    }

    func testRecutInsideAShortStretchIsPutBack() {
        XCTAssertEqual(
            delivery("we need better in fra structu real ready today", from: "we need better infrastructure already today").text,
            "we need better infrastructure already today"
        )
    }

    /// One word cut while its tail absorbs the next word.
    func testWordCutIntoItsNeighbourIsPutBack() {
        XCTAssertEqual(
            delivery("we need in fra structu realready today", from: "we need infrastructure already today").text,
            "we need infrastructure already today"
        )
    }

    /// A filler the cleanup dropped next to the re-cut does not hide it.
    func testDroppedFillerDoesNotHideRecut() {
        XCTAssertEqual(
            delivery("we need in fra structu real ready today", from: "we need uh infrastructure already today").text,
            "we need infrastructure already today"
        )
    }

    func testDroppedRepeatAndLongFillerDoNotHideRecut() {
        XCTAssertEqual(
            delivery("we need in fra structu real ready today", from: "we need infrastructure infrastructure already today").text,
            "we need infrastructure already today"
        )
        XCTAssertEqual(
            delivery("we need in fra structu real ready today", from: "we need umm infrastructure already today").text,
            "we need infrastructure already today"
        )
    }

    func testSingleLetterShredsArePutBack() {
        XCTAssertEqual(
            delivery("we need i n f r a s t r u c t u real ready today", from: "we need infrastructure already today").text,
            "we need infrastructure already today"
        )
    }

    /// A shred edit that reaches past its own stretch must not overlap a
    /// re-cut edit in the next one.
    func testOverlappingEditsAcrossStretchesDoNotCrash() {
        for (before, after) in [
            ("abcdexyzq c dex yzq", "ab c d e xyzq"),
            ("infrastructure c already infrastructure", "in fra structu c al ready in fra structu re"),
        ] {
            let outcome = delivery(after, from: before)
            XCTAssertFalse(outcome.text.isEmpty)
        }
    }

    // MARK: - Repairs next to a re-cut stay

    func testCollapsedRunSplitNextToRecutStays() {
        XCTAssertEqual(
            delivery(
                "I proposed it to the team and in fra structu real ready works",
                from: "Iproposeditto the team and infrastructure already works"
            ).text,
            "I proposed it to the team and infrastructure already works"
        )
    }

    func testSplitIntoRealWordsElsewhereStaysNextToRecut() {
        XCTAssertEqual(
            delivery(
                "We may be late, the in fra structu real ready works.",
                from: "We maybe late, the infrastructure already works."
            ).text,
            "We may be late, the infrastructure already works."
        )
    }

    func testSplitIntoCommonWordsInTheSameStretchStays() {
        XCTAssertEqual(
            delivery(
                "This may be in fra structu real ready in place.",
                from: "This maybe infrastructure already in place."
            ).text,
            "This may be infrastructure already in place."
        )
    }

    func testSplitOfANonWordIntoCommonWordsElsewhereStays() {
        XCTAssertEqual(
            delivery(
                "I will send the report; in fra structu real ready works.",
                from: "I willsend the report; infrastructure already works."
            ).text,
            "I will send the report; infrastructure already works."
        )
    }

    func testPhrasalVerbSplitInTheSameStretchStays() {
        for (before, after) in [
            ("Please setup infrastructure already available.", "Please set up in fra structu real ready available."),
            ("Please backup infrastructure already today.", "Please back up in fra structu real ready today."),
        ] {
            XCTAssertEqual(
                delivery(after, from: before).text,
                after.replacingOccurrences(of: "in fra structu real ready", with: "infrastructure already")
            )
        }
    }

    /// Spaces moved around code are formatting, not a re-cut.
    func testCodeSpacingIsNotARecut() {
        XCTAssertEqual(delivery("result=max(x, y)", from: "result = max(x,y)").text, "result=max(x, y)")
    }

    /// Single letters are words in other languages ("è", "y").
    func testSingleLetterWordsOfOtherLanguagesStay() throws {
        guard NSSpellChecker.shared.availableLanguages.contains(where: { $0.hasPrefix("it") }) else {
            throw XCTSkip("No Italian dictionary")
        }
        let outcome = WordBoundaryGuard.checkedForDelivery("lei è pronta.", source: "le iè pronta.", language: "it", knownTerms: [])
        XCTAssertEqual(outcome.text, "lei è pronta.")
    }

    func testMergeCapitalAndPeriodStayNextToRecut() {
        XCTAssertEqual(
            delivery("Everything in fra structu real ready.", from: "every thing infrastructure already").text,
            "Everything infrastructure already."
        )
    }

    // MARK: - Without a re-cut nothing new happens

    /// One real word split into two real words is an edit a cleanup may
    /// make; it proves no shredding.
    func testSingleSplitIntoRealWordsStays() {
        XCTAssertEqual(
            delivery("We may be late, I think.", from: "We maybe late, I think.").text,
            "We may be late, I think."
        )
    }

    func testSplitsIntoRealWordsOnlyStay() {
        XCTAssertEqual(
            delivery("we may be there any way", from: "we maybe there anyway").text,
            "we may be there any way"
        )
    }

    func testJoinsAreNotRecuts() {
        XCTAssertEqual(
            delivery("everything is in the database now", from: "every thing is in the data base now").text,
            "everything is in the database now"
        )
    }

    func testCollapsedRunSplitsStay() {
        XCTAssertEqual(
            delivery("and I proposed it to the team", from: "and Iproposeditto the team").text,
            "and I proposed it to the team"
        )
    }

    /// A re-cut whose pieces are all words is not proven wrong.
    func testRecutIntoRealWordsStays() {
        XCTAssertEqual(
            delivery("I want of there", from: "I want ofthe re").text,
            "I want of there"
        )
    }

    /// Without a dictionary no piece is judged, so nothing changes.
    func testNoDictionaryLeavesTextAlone() {
        let outcome = WordBoundaryGuard.restore(
            before: Self.raw,
            after: Self.delivered,
            policy: WordBoundaryGuard.Policy(
                joins: .bounded,
                language: "xx",
                knownTermKeys: [],
                maximumWordsPerLabel: WordBoundaryGuard.maximumWordsPerLabel
            )
        )
        XCTAssertEqual(outcome.text, Self.delivered)
    }
}
