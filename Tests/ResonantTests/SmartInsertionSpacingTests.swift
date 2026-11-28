import XCTest
@testable import Resonant

final class SmartInsertionSpacingTests: XCTestCase {
    func testAddsSpaceAndPreservesCapitalizationWhenContinuingProse() {
        XCTAssertEqual(
            adjusted("World", textBeforeCursor: "Hello", continuesFromLastDelivery: true),
            " World"
        )
    }

    func testPreservesExistingSpaceWhenContinuingProse() {
        XCTAssertEqual(
            adjusted("World", textBeforeCursor: "Hello ", continuesFromLastDelivery: true),
            "World"
        )
    }

    func testLowercasesAfterCommaWhenContinuing() {
        XCTAssertEqual(
            adjusted("World", textBeforeCursor: "Hello, ", continuesFromLastDelivery: true),
            "world"
        )
    }

    func testCapitalizesAfterSentenceBoundaryWhenContinuing() {
        XCTAssertEqual(
            adjusted("world", textBeforeCursor: "Hello.\" ", continuesFromLastDelivery: true),
            "World"
        )
    }

    func testCapitalizesAtFieldStartWithoutContinuationSignal() {
        XCTAssertEqual(
            adjusted("hello", textBeforeCursor: nil, continuesFromLastDelivery: false),
            "Hello"
        )
    }

    func testDoesNotTrustCursorContextWithoutContinuationSignal() {
        XCTAssertEqual(
            adjusted("Hello team", textBeforeCursor: "Best,", continuesFromLastDelivery: false),
            "Hello team"
        )
    }

    func testIgnoresFormattingOnlyCursorContext() {
        XCTAssertEqual(
            adjusted("hello", textBeforeCursor: "\u{200B}", continuesFromLastDelivery: true),
            "Hello"
        )
    }

    func testAddsSpaceBeforeFormattingMarkerWhenContinuingProse() {
        XCTAssertEqual(
            adjusted("World", textBeforeCursor: "Hello\u{200B}", continuesFromLastDelivery: true),
            " World"
        )
    }

    // MARK: Joining after a bare word

    func testRestoresPeriodWhenLastDeliveryEndedSentenceWithoutOne() {
        XCTAssertEqual(
            adjustedAfterDelivery(
                "Then I want to add something.",
                delivered: "I saw you requested the slides for our CEO dinner"
            ),
            ". Then I want to add something."
        )
    }

    func testContinuesSentenceWhenDictationStartsWithConjunction() {
        XCTAssertEqual(
            adjustedAfterDelivery(
                "And the guest list.",
                delivered: "I saw you requested the slides for our CEO dinner"
            ),
            " and the guest list."
        )
    }

    func testContinuesUnfinishedSentenceWithoutLowercasingNames() {
        XCTAssertEqual(
            adjusted("The deck.", textBeforeCursor: "Please send them", continuesFromLastDelivery: true),
            " The deck."
        )
        XCTAssertEqual(
            adjusted("The deck.", textBeforeCursor: "Please send it to", continuesFromLastDelivery: true),
            " the deck."
        )
        XCTAssertEqual(
            adjusted("Sarah tomorrow.", textBeforeCursor: "Please send it to", continuesFromLastDelivery: true),
            " Sarah tomorrow."
        )
    }

    func testContinuationKeepsPronounIAndAcronymsCapitalized() {
        XCTAssertEqual(
            adjusted("I think so.", textBeforeCursor: "Sounds good, ", continuesFromLastDelivery: true),
            "I think so."
        )
        XCTAssertEqual(
            adjusted("CEO approval.", textBeforeCursor: "We still need, ", continuesFromLastDelivery: true),
            "CEO approval."
        )
    }

    func testDoesNotRestorePeriodAfterShortFragment() {
        XCTAssertEqual(
            adjustedAfterDelivery("Are you free?", delivered: "Hi Sarah"),
            " Are you free?"
        )
    }

    func testDoesNotRestorePeriodWhenAutoPunctuationIsOff() {
        XCTAssertEqual(
            adjustedAfterDelivery(
                "Then I want to add something",
                delivered: "I saw you requested the slides for our CEO dinner",
                autoPunctuationEnabled: false
            ),
            " Then I want to add something"
        )
    }

    func testDoesNotRestorePeriodWhenCaretIsNotAfterOurDelivery() {
        let target = SmartInsertionSpacing.Target(bundleID: "com.example.chat", windowTitle: nil, browserURL: nil)
        let context = SmartInsertionSpacing.cursorContext(
            textBeforeCursor: "I saw you requested the slides for our CEO dinner and",
            lastDelivery: SmartInsertionSpacing.LastDelivery(
                deliveredText: "I saw you requested the slides for our CEO dinner",
                target: target
            ),
            target: target,
            autoPunctuationEnabled: true
        )

        XCTAssertFalse(context.lastDeliveryEndedSentenceWithoutPeriod)
        XCTAssertEqual(SmartInsertionSpacing.adjustedText("Then more.", context: context), "Then more.")
    }

    func testDoesNotRestorePeriodAfterUnfinishedOrPunctuatedDelivery() {
        XCTAssertFalse(SmartInsertionSpacing.endsSentenceWithoutPeriod("Please send the slides to"))
        XCTAssertFalse(SmartInsertionSpacing.endsSentenceWithoutPeriod("Please send the slides."))
        XCTAssertFalse(SmartInsertionSpacing.endsSentenceWithoutPeriod("Can you send the slides"))
        XCTAssertTrue(SmartInsertionSpacing.endsSentenceWithoutPeriod("Please send the slides"))
    }

    func testCursorContextContinuesOnlyForMatchingTargetAndSuffix() {
        let target = SmartInsertionSpacing.Target(
            bundleID: "com.example.editor",
            windowTitle: "Draft",
            browserURL: nil
        )
        let lastDelivery = SmartInsertionSpacing.LastDelivery(
            deliveredText: "Hello",
            target: target
        )

        XCTAssertTrue(
            SmartInsertionSpacing.cursorContext(
                textBeforeCursor: "Draft: Hello",
                lastDelivery: lastDelivery,
                target: target,
                autoPunctuationEnabled: true
            ).continuesFromLastDelivery
        )
        XCTAssertFalse(
            SmartInsertionSpacing.cursorContext(
                textBeforeCursor: "Draft: Hello",
                lastDelivery: lastDelivery,
                target: SmartInsertionSpacing.Target(
                    bundleID: "com.example.editor",
                    windowTitle: "Other Draft",
                    browserURL: nil
                ),
                autoPunctuationEnabled: true
            ).continuesFromLastDelivery
        )
        XCTAssertFalse(
            SmartInsertionSpacing.cursorContext(
                textBeforeCursor: "Draft: Hell",
                lastDelivery: lastDelivery,
                target: target,
                autoPunctuationEnabled: true
            ).continuesFromLastDelivery
        )
    }

    private func adjustedAfterDelivery(
        _ text: String,
        delivered: String,
        autoPunctuationEnabled: Bool = true
    ) -> String {
        let target = SmartInsertionSpacing.Target(bundleID: "com.example.chat", windowTitle: nil, browserURL: nil)
        let context = SmartInsertionSpacing.cursorContext(
            textBeforeCursor: delivered,
            lastDelivery: SmartInsertionSpacing.LastDelivery(deliveredText: delivered, target: target),
            target: target,
            autoPunctuationEnabled: autoPunctuationEnabled
        )
        return SmartInsertionSpacing.adjustedText(text, context: context)
    }

    private func adjusted(
        _ text: String,
        textBeforeCursor: String?,
        continuesFromLastDelivery: Bool
    ) -> String {
        SmartInsertionSpacing.adjustedText(
            text,
            context: SmartInsertionSpacing.CursorContext(
                textBeforeCursor: textBeforeCursor,
                continuesFromLastDelivery: continuesFromLastDelivery
            )
        )
    }
}
