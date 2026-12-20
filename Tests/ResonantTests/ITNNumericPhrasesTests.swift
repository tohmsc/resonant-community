import XCTest
@testable import Resonant

final class ITNNumericPhrasesTests: XCTestCase {

    private let processor = ITNProcessor()

    // MARK: - Fractions

    func testConvertsSpokenFraction() {
        XCTAssertEqual(
            processor.process("two thirds of users upgraded"),
            "2/3 of users upgraded"
        )
    }

    func testConvertsThreeQuarters() {
        XCTAssertEqual(
            processor.process("three quarters of the budget is gone"),
            "3/4 of the budget is gone"
        )
    }

    func testConvertsOneHalf() {
        XCTAssertEqual(
            processor.process("one half of the room agreed"),
            "1/2 of the room agreed"
        )
    }

    func testPluralityMismatchStaysProse() {
        // "two third" is not a fraction phrase.
        let result = processor.process("the two third basemen")
        XCTAssertFalse(result.contains("2/3"), result)
    }

    func testTimeSpanQuartersStayProse() {
        let result = processor.process("revenue grew over the last three quarters")
        XCTAssertFalse(result.contains("3/4"), result)
    }

    func testFinanceFirstQuarterStaysProse() {
        let result = processor.process("first quarter earnings look strong")
        XCTAssertFalse(result.contains("1/4"), result)
    }

    func testSecondsNeverBecomeFractions() {
        let result = processor.process("wait two seconds before retrying")
        XCTAssertFalse(result.contains("2/"), result)
    }

    // MARK: - N and a half

    func testConvertsNumberAndAHalf() {
        XCTAssertEqual(
            processor.process("it took two and a half hours"),
            "it took 2.5 hours"
        )
    }

    func testHourAndAHalfStaysProse() {
        let result = processor.process("it took an hour and a half")
        XCTAssertTrue(result.contains("hour and a half"), result)
    }

    // MARK: - Date ordinals

    func testConvertsOrdinalOfMonth() {
        XCTAssertEqual(
            processor.process("schedule it for the fifth of january"),
            "schedule it for the 5th of january"
        )
    }

    func testConvertsCompoundOrdinalOfMonth() {
        XCTAssertEqual(
            processor.process("we ship on the twenty third of march"),
            "we ship on the 23rd of march"
        )
    }

    func testOrdinalWithoutMonthStaysProse() {
        let result = processor.process("she was the fifth of seven children")
        XCTAssertTrue(result.contains("fifth"), result)
    }

    func testConvertsMonthFollowedByCompoundDateOrdinal() {
        XCTAssertEqual(
            processor.process("Great. On January twenty eighth, I refuse to spend time."),
            "Great. On January 28th, I refuse to spend time."
        )
        XCTAssertEqual(
            processor.process("Great. On January twenty-eighth, I refuse to spend time."),
            "Great. On January 28th, I refuse to spend time."
        )
        XCTAssertEqual(
            processor.process("On January the twenty eighth, I refuse to spend time."),
            "On January the 28th, I refuse to spend time."
        )
        XCTAssertEqual(
            processor.process("On January the twenty-eighth, I refuse to spend time."),
            "On January the 28th, I refuse to spend time."
        )
        XCTAssertEqual(
            processor.process("On March thirty first, we ship."),
            "On March 31st, we ship."
        )
        XCTAssertEqual(
            processor.process("On March thirty first twenty twenty six, we ship."),
            "On March 31st 2026, we ship."
        )
        XCTAssertEqual(
            processor.process("On May twenty second, we launch."),
            "On May 22nd, we launch."
        )
        XCTAssertEqual(
            processor.process("from the fifth of January to January twenty eighth"),
            "from the 5th of January to January 28th"
        )
    }

    func testImpossibleCalendarDateOrdinalsDoNotConvert() {
        XCTAssertEqual(
            processor.process("thirty second of march"),
            "thirty second of march"
        )
        XCTAssertEqual(
            processor.process("forty second of march"),
            "forty second of march"
        )
        XCTAssertEqual(
            processor.process("February thirty first"),
            "February thirty first"
        )
        XCTAssertEqual(
            processor.process("April thirty first"),
            "April thirty first"
        )
        XCTAssertEqual(
            processor.process("May thirty second"),
            "May thirty second"
        )
    }

    func testStandaloneCompoundOrdinalsAreNotSplitByNeMo() {
        XCTAssertEqual(
            processor.process("twenty second remote"),
            "twenty second remote"
        )
        XCTAssertEqual(
            processor.process("in the twenty second."),
            "in the twenty second."
        )
        XCTAssertEqual(
            processor.process("twenty first century"),
            "twenty first century"
        )
        XCTAssertEqual(
            processor.process("forty second street"),
            "forty second street"
        )
        XCTAssertEqual(
            processor.process("on the twenty-eighth"),
            "on the twenty-eighth"
        )
        XCTAssertEqual(
            processor.process("the twenty first one is ready"),
            "the twenty first one is ready"
        )
        XCTAssertEqual(
            processor.process("the twenty-first one is ready"),
            "the twenty-first one is ready"
        )
    }

    func testSecondDurationsNeverBecomeTwentySecondOrThirtySecondOrdinal() {
        XCTAssertEqual(
            processor.process("a twenty second video"),
            "a twenty second video"
        )
        XCTAssertEqual(
            processor.process("a thirty second clip"),
            "a thirty second clip"
        )
        XCTAssertEqual(
            processor.process("Make two twenty second clips"),
            "Make 2 twenty second clips"
        )
        XCTAssertEqual(
            processor.process("Record three thirty-second videos"),
            "Record 3 thirty-second videos"
        )
        XCTAssertEqual(
            processor.process("Make two sixty second clips"),
            "Make 2 sixty second clips"
        )
        XCTAssertEqual(
            processor.process("Make fifteen twenty second clips"),
            "Make 15 twenty second clips"
        )
        XCTAssertEqual(
            processor.process("wait twenty seconds before retrying"),
            "wait 20 seconds before retrying"
        )
    }

    func testMonthPlusCountBeforeOrdinalNounPhraseDoesNotFabricateDate() {
        XCTAssertEqual(
            processor.process("In May twenty first responders received awards"),
            "In May twenty first responders received awards"
        )
        XCTAssertEqual(
            processor.process("In January twenty second graders arrived"),
            "In January twenty second graders arrived"
        )
        XCTAssertEqual(
            processor.process("In May twenty second clips performed best"),
            "In May twenty second clips performed best"
        )
        // Explicit comma, article, or hyphen still reads as a date.
        XCTAssertEqual(
            processor.process("On January twenty first, responders arrived"),
            "On January 21st, responders arrived"
        )
        XCTAssertEqual(
            processor.process("On January twenty-first responders arrived"),
            "On January 21st responders arrived"
        )
        XCTAssertEqual(
            processor.process("On January the twenty first responders arrived"),
            "On January the 21st responders arrived"
        )
    }

    func testAutomaticBulletsDoNotSplitCalendarDateOrdinals() {
        let configuration = PostProcessingConfiguration(
            removeFillersEnabled: false,
            removeFalseStartsEnabled: false,
            itnEnabled: true,
            autoPunctuationEnabled: true,
            bulletPointsEnabled: true
        )
        let mixed = PostProcessingPipeline.run(
            "On January twenty fourth we review fourth quarter earnings",
            configuration: configuration,
            corrections: []
        ).text
        XCTAssertEqual(mixed, "On January 24th we review fourth quarter earnings.")

        let range = PostProcessingPipeline.run(
            "From January twenty fourth to February twenty eighth we ship",
            configuration: configuration,
            corrections: []
        ).text
        XCTAssertEqual(range, "From January 24th to February 28th we ship.")

        let ofMonth = PostProcessingPipeline.run(
            "Between the fifth of January and the eighth of February we ship",
            configuration: configuration,
            corrections: []
        ).text
        XCTAssertEqual(ofMonth, "Between the 5th of January and the 8th of February we ship.")

        let lowercaseMayRange = PostProcessingPipeline.run(
            "Between may twenty fourth and may twenty eighth we ship",
            configuration: configuration,
            corrections: []
        ).text
        XCTAssertEqual(lowercaseMayRange, "Between may 24th and may 28th we ship.")

        let directLowercaseMay = TextFormatter.finalize(
            "Ship may 24th or may 28th",
            bulletPointsEnabled: true
        )
        XCTAssertEqual(directLowercaseMay, "Ship may 24th or may 28th")

        // Genuine ordinal lists still format normally.
        XCTAssertEqual(
            TextFormatter.finalize(
                "In May, first buy milk second call john",
                bulletPointsEnabled: true
            ),
            "In May,\n1. Buy milk\n2. Call john"
        )
    }

    func testNumberConnectorsDoNotSplitTrailingCompoundOrdinals() {
        XCTAssertEqual(
            processor.process("from January twenty to twenty eighth"),
            "from January 20 to twenty eighth"
        )
        XCTAssertEqual(
            processor.process("between twenty and twenty first"),
            "between 20 and twenty first"
        )
        XCTAssertEqual(
            processor.process("from twenty to twenty third of march"),
            "from 20 to 23rd of march"
        )
    }

    func testPrecedingMonthCheckRequiresWordBoundaryAndDisambiguatesModalMay() {
        XCTAssertEqual(
            processor.process("dismay first"),
            "dismay first"
        )
        XCTAssertEqual(
            processor.process("you may first want to check"),
            "you may first want to check"
        )
        XCTAssertEqual(
            processor.process("In January, first we test."),
            "In January, first we test."
        )
        XCTAssertEqual(
            processor.process("schedule it for may fifth"),
            "schedule it for may 5"
        )
        XCTAssertEqual(
            processor.process("Move it to may fifth"),
            "Move it to may 5"
        )
        XCTAssertEqual(
            processor.process("from may first to may fifth"),
            "from may 1 to may 5"
        )
        XCTAssertEqual(
            processor.process("between may first and may fifth"),
            "between may 1 and may 5"
        )
        XCTAssertEqual(
            processor.process("May fifth is the deadline"),
            "May 5 is the deadline"
        )
    }

    func testCompoundOrdinalDoesNotBridgeNewlinesOrSpacedDash() {
        let newlineProtected = processor.protectingOrdinalWords(in: "I need twenty\nfirst let's check")
        XCTAssertTrue(newlineProtected.text.contains("twenty\n__resonantord"), newlineProtected.text)
        XCTAssertEqual(newlineProtected.replacements.values.sorted(), ["first"])

        let dashProtected = processor.protectingOrdinalWords(in: "I need twenty - first let's check")
        XCTAssertTrue(dashProtected.text.contains("twenty - __resonantord"), dashProtected.text)
        XCTAssertEqual(dashProtected.replacements.values.sorted(), ["first"])
    }

    // MARK: - Currency phrases

    func testConvertsGrandToCompactCurrency() {
        XCTAssertEqual(
            processor.process("the deck costs five grand"),
            "the deck costs $5k"
        )
    }

    func testGrandTotalStaysProse() {
        let result = processor.process("the grand total is 50")
        XCTAssertFalse(result.contains("$"), result)
    }

    func testGrandPianoStaysProse() {
        let result = processor.process("we moved 2 grand pianos")
        XCTAssertFalse(result.contains("$2k"), result)
    }

    func testConvertsEuros() {
        XCTAssertEqual(
            processor.process("the ticket costs fifty euros"),
            "the ticket costs €50"
        )
    }
}
