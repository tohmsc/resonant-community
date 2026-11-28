import XCTest
@testable import Resonant

/// Cases from the user's dictation corpus where a long recording's decode
/// windows were joined mid-sentence.
final class SeamCaseRepairTests: XCTestCase {

    func testCapitalizedRepeatIsDropped() {
        XCTAssertEqual(
            SeamCaseRepair.repair("we are highlighting the AI champions from From two companies"),
            "we are highlighting the AI champions from two companies"
        )
        XCTAssertEqual(
            SeamCaseRepair.repair("Could you help me understand how we How we could work together?"),
            "Could you help me understand how we could work together?"
        )
        XCTAssertEqual(
            SeamCaseRepair.repair("engineers and also Also now run an education firm"),
            "engineers and also now run an education firm"
        )
    }

    func testStrayCapitalMidSentenceIsLowered() {
        XCTAssertEqual(
            SeamCaseRepair.repair("the one that we run with clients Usually has a much more handheld onboarding"),
            "the one that we run with clients usually has a much more handheld onboarding"
        )
        XCTAssertEqual(
            SeamCaseRepair.repair("a startup in the ERP automation space Was one of the first creators"),
            "a startup in the ERP automation space was one of the first creators"
        )
        XCTAssertEqual(
            SeamCaseRepair.repair("I want to get into vocals and The flow will be different"),
            "I want to get into vocals and the flow will be different"
        )
    }

    func testMissingSentenceBreakGetsAPeriod() {
        XCTAssertEqual(
            SeamCaseRepair.repair("I love building software You can say that I'm based in Vienna."),
            "I love building software. You can say that I'm based in Vienna."
        )
        XCTAssertEqual(
            SeamCaseRepair.repair("use inter font Remove the client covers line."),
            "use inter font. Remove the client covers line."
        )
        XCTAssertEqual(
            SeamCaseRepair.repair("it could play a role here Yeah."),
            "it could play a role here. Yeah."
        )
    }

    func testNamesTitlesAndLabelsAreUntouched() {
        let untouched = [
            "Talk to Will about it.",
            "For the Do More with Super Center section.",
            "the shortest path from A to B.",
            "Images from Naira, TimeTac, and Speed Invest.",
            "I met with Jordan and Nick today.",
            "Hey May, I've been able to finish it.",
            "an Excel-based archaic system",
        ]
        for text in untouched {
            XCTAssertEqual(SeamCaseRepair.repair(text), text)
        }
    }

    func testGermanSentencesAreSkipped() {
        XCTAssertEqual(
            SeamCaseRepair.repair("Hallo, vielen Dank für die Update. Also, das passt."),
            "Hallo, vielen Dank für die Update. Also, das passt."
        )
        XCTAssertEqual(
            SeamCaseRepair.repair("from From two", language: "de"),
            "from From two"
        )
    }

    func testFillerBeforeCapitalNeverGetsAPeriod() {
        XCTAssertEqual(
            SeamCaseRepair.repair("there was an extra uh Okay. Well then allow it."),
            "there was an extra uh okay. Well then allow it."
        )
    }
}
