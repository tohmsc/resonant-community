import XCTest
@testable import Resonant

/// Regressions from the user's dictation corpus where NeMo damaged prose:
/// pronoun "one" → "1", "for example" → "e.g.", deleted "and"/"a" next to
/// numbers, numbers skipped when punctuation was glued to their last word,
/// and hyphenated compounds split by the connector rule.
final class ITNNemoShieldTests: XCTestCase {

    private let processor = ITNProcessor()

    // MARK: - Pronoun and idiomatic "one"

    func testPronounOneStaysAWord() {
        XCTAssertEqual(
            processor.process(
                "You can send the first one to everyone, the welcome one, and then every time someone signs up into one of the forms, send them that one also."
            ),
            "You can send the first one to everyone, the welcome one, and then every time someone signs up into one of the forms, send them that one also."
        )
        XCTAssertEqual(
            processor.process("the demo environment, the one that we run with clients"),
            "the demo environment, the one that we run with clients"
        )
        XCTAssertEqual(
            processor.process("We have one if needed, happy to give you credits."),
            "We have one if needed, happy to give you credits."
        )
        XCTAssertEqual(
            processor.process("I got one at 152, at 210, and at 241."),
            "I got one at 152, at 210, and at 241."
        )
    }

    func testDeterminerAndIdiomOneStayWords() {
        XCTAssertEqual(
            processor.process("So on the one hand, that's the one place where no one cares."),
            "So on the one hand, that's the one place where no one cares."
        )
        XCTAssertEqual(
            processor.process("one more thing, one last time, one by one, the number one priority"),
            "one more thing, one last time, one by one, the number one priority"
        )
        XCTAssertEqual(
            processor.process("Literally one to one take this info."),
            "Literally one to one take this info."
        )
        XCTAssertEqual(
            processor.process("Which one? That one."),
            "Which one? That one."
        )
    }

    func testSentenceInitialOneStaysAWord() {
        XCTAssertEqual(
            processor.process("One of the first creators teaching people."),
            "One of the first creators teaching people."
        )
    }

    func testCountingOneStillDigitizes() {
        XCTAssertEqual(
            processor.process("it uses one GB and one core"),
            "it uses 1 GB and 1 core"
        )
        XCTAssertEqual(processor.process("I have twenty one apples"), "I have 21 apples")
        XCTAssertEqual(processor.process("page one of ten"), "page 1 of 10")
        XCTAssertEqual(processor.process("one hundred and one"), "101")
        XCTAssertEqual(processor.process("one and a half hours"), "1.5 hours")
        XCTAssertEqual(processor.process("one, two, three"), "1, 2, 3")
    }

    func testLabelOneMatchesItsSiblings() {
        XCTAssertEqual(
            processor.process(
                "Number one: a video talk. Number two, how to make AI sticky. Number three is our champions program."
            ),
            "Number 1: a video talk. Number 2, how to make AI sticky. Number 3 is our champions program."
        )
        XCTAssertEqual(
            processor.process("follow that up with email one and then email two"),
            "follow that up with email 1 and then email 2"
        )
        XCTAssertEqual(processor.process("ship version one"), "ship version 1")
    }

    func testWeakLabelWithoutSiblingStaysAWord() {
        // Only one "email <number>" in the dictation — "email one more time"
        // is an idiom, not a label.
        XCTAssertEqual(
            processor.process("send the email one more time"),
            "send the email one more time"
        )
    }

    // MARK: - "for example"

    func testForExampleIsNotAbbreviated() {
        XCTAssertEqual(
            processor.process("Because Samsung asked me for a deal, for example."),
            "Because Samsung asked me for a deal, for example."
        )
        XCTAssertEqual(
            processor.process("So for example, like I pushed a campaign today."),
            "So for example, like I pushed a campaign today."
        )
    }

    // MARK: - Connectives around numbers

    func testAndNextToANumberSurvives() {
        XCTAssertEqual(
            processor.process("I have one dog and one cat"),
            "I have 1 dog and 1 cat"
        )
        XCTAssertEqual(
            processor.process("five a.m. and seven at night"),
            "5 a.m. and 7 at night"
        )
        XCTAssertEqual(processor.process("two hundred and five people"), "205 people")
    }

    func testRateArticleAfterANumberSurvives() {
        XCTAssertEqual(
            processor.process("Usage rights should be fifteen hundred a month."),
            "Usage rights should be 1500 a month."
        )
        XCTAssertEqual(processor.process("seven a day"), "7 a day")
        XCTAssertEqual(processor.process("wow, a fifty-four"), "wow, a 54")
        XCTAssertEqual(processor.process("down to a hundred people"), "down to 100 people")
    }

    func testSpokenListPointIsNotADecimal() {
        XCTAssertEqual(
            processor.process("That's valid. Point one, we already cut it."),
            "That's valid. Point one, we already cut it."
        )
        XCTAssertEqual(processor.process("we could use Sonnet four point six."), "we could use Sonnet 4.6.")
    }

    // MARK: - Punctuation glued to a number

    func testNumberBeforePunctuationConverts() {
        XCTAssertEqual(
            processor.process("What does it cost versus Opus five point five?"),
            "What does it cost versus Opus 5.5?"
        )
        XCTAssertEqual(
            processor.process("Make the post number fifteen hundred."),
            "Make the post number 1500."
        )
        XCTAssertEqual(
            processor.process("And then lastly, number five, book a call."),
            "And then lastly, number 5, book a call."
        )
        XCTAssertEqual(
            processor.process("teaching the last two years and building the last four."),
            "teaching the last 2 years and building the last 4."
        )
    }

    // MARK: - Unit words

    func testSpokenUnitWordsAreNotAbbreviated() {
        XCTAssertEqual(
            processor.process("set a two hour meeting and take three hours at home"),
            "set a 2 hour meeting and take 3 hours at home"
        )
        XCTAssertEqual(
            processor.process("it was twenty five kilometers, sixty miles per hour"),
            "it was 25 kilometers, 60 miles per hour"
        )
        XCTAssertEqual(processor.process("two point five gigabytes"), "2.5 gigabytes")
        XCTAssertEqual(processor.process("two liters of water"), "2 liters of water")
    }

    func testSymbolUnitsStillConvert() {
        XCTAssertEqual(processor.process("about sixteen square meters"), "about 16 m²")
        XCTAssertEqual(processor.process("two degrees celsius"), "2 °C")
        XCTAssertEqual(processor.process("fifty percent"), "50%")
    }

    // MARK: - Hyphenated compounds and "per cent"

    func testHyphenatedCompoundsConvertWhole() {
        XCTAssertEqual(
            processor.process(
                "Sixty-five per cent male, thirty-five percent women aged between twenty-five and forty-five"
            ),
            "65% male, 35% women aged between 25 and 45"
        )
        XCTAssertEqual(
            processor.process("we have apparently ninety-three people"),
            "we have apparently 93 people"
        )
    }

    func testHyphenatedCompoundModifierStaysAttached() {
        XCTAssertEqual(
            processor.process("a twenty-five-year-old founder"),
            "a 25-year-old founder"
        )
        XCTAssertEqual(processor.process("a two-time founder"), "a two-time founder")
        XCTAssertEqual(processor.process("a one-on-one"), "a one-on-one")
    }
}
