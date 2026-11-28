import XCTest
@testable import Resonant

final class DeliveryEvidenceTests: XCTestCase {
    private func classify(_ baseline: String, _ current: String, inserted: String) -> DeliveryEvidence {
        DeliveryEvidence.classify(
            baseline: baseline,
            expected: baseline + inserted,
            current: current,
            inserted: inserted
        )
    }

    func testExactInsertionLands() {
        XCTAssertEqual(classify("Hello", "Hello world", inserted: " world"), .landed)
    }

    func testUnchangedFieldIsUnchanged() {
        XCTAssertEqual(classify("Hello", "Hello", inserted: " world"), .unchanged)
    }

    func testWebEditorWhitespaceEncodingStillLands() {
        // contenteditable stores the smart-spacing space as an NBSP and
        // appends a trailing newline to the last paragraph.
        XCTAssertEqual(classify("Hello", "Hello\u{00A0}world\n", inserted: " world"), .landed)
    }

    func testCurledQuotesStillLand() {
        XCTAssertEqual(classify("", "It\u{2019}s \u{201C}done\u{201D}", inserted: "It's \"done\""), .landed)
    }

    func testParagraphBreaksJoinedDifferentlyStillLand() {
        XCTAssertEqual(
            classify("", "First line\u{2029}\u{FFFC}Second line", inserted: "First line\n\nSecond line"),
            .landed
        )
    }

    func testTextInsertedMidFieldLands() {
        // The caret was mid-field, so `expected` (an append) doesn't match.
        XCTAssertEqual(
            DeliveryEvidence.classify(
                baseline: "Dear Philip, Thanks",
                expected: "Dear Philip, Thanks I saw your post",
                current: "Dear Philip, I saw your post Thanks",
                inserted: " I saw your post"
            ),
            .landed
        )
    }

    func testPhraseAlreadyInFieldNeedsANewOccurrence() {
        XCTAssertEqual(classify("ok ok", "ok ok!", inserted: " ok"), .changedWithoutText)
        XCTAssertEqual(classify("ok ok", "ok ok ok", inserted: " ok"), .landed)
    }

    func testUnrelatedChangeIsNotEvidence() {
        XCTAssertEqual(classify("Hello", "Hello there", inserted: " world"), .changedWithoutText)
    }

    func testWhitespaceOnlyInsertionNeverClaimsLanding() {
        XCTAssertEqual(classify("Hello", "Hello!", inserted: " "), .changedWithoutText)
    }
}
