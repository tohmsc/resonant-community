import XCTest
@testable import Resonant

final class ITNSpokenCardinalTests: XCTestCase {

    private let processor = ITNProcessor()

    // MARK: - Regressions from real dictations

    func testThousandWithHundredsRemainderStaysOneNumber() {
        XCTAssertEqual(
            processor.process("Included the overview I want seven thousand five hundred a month because Yeah."),
            "Included the overview I want 7,500 a month because Yeah."
        )
    }

    func testAndAfterThousandKeepsTwoQuantities() {
        XCTAssertEqual(
            processor.process("this bill as you go fee goes up to six thousand and twenty hours if they'd like"),
            "this bill as you go fee goes up to 6,000 and 20 hours if they'd like"
        )
        XCTAssertEqual(
            processor.process("cap it at two thousand and twenty hours"),
            "cap it at 2,000 and 20 hours"
        )
    }

    // MARK: - Generated round trip

    /// Every spoken standard cardinal must come back as one number, in each
    /// context the downstream passes treat differently. Before the span pass,
    /// every compound at or above a thousand split ("2,000 $340").
    func testGeneratedCardinalsRoundTrip() {
        var values = Array(stride(from: 1_001, through: 9_999, by: 37))
        values += Array(stride(from: 10_003, through: 999_999, by: 7_919))
        values += Array(stride(from: 1_000_007, through: 999_999_999, by: 9_765_431))
        values += Array(stride(from: 101, through: 999, by: 13))

        var failures: [String] = []
        for value in values {
            for british in [false, true] {
                let spoken = Self.spoken(value, british: british)
                if british, !spoken.contains(" and ") { continue }
                let digits = Self.expectedDigits(value, spoken: spoken)
                let cases = [
                    ("I want \(spoken) a month", "I want \(Self.grouped(value)) a month"),
                    ("it costs \(spoken) dollars", "it costs $\(Self.grouped(value))"),
                    ("we have \(spoken) people", "we have \(digits) people"),
                ]
                for (input, expected) in cases {
                    let output = processor.process(input)
                    if output != expected { failures.append("\(input) → \(output) (want \(expected))") }
                }
            }
        }
        XCTAssertTrue(failures.isEmpty, "\(failures.count) failures:\n" + failures.prefix(20).joined(separator: "\n"))
    }

    // MARK: - Shapes the span pass must leave to other passes

    func testNonStandardNumberShapesKeepTheirExistingHandling() {
        let cases: [(String, String)] = [
            ("Usage rights should be fifteen hundred a month.", "Usage rights should be 1500 a month."),
            ("the room number is twenty six seventy seven", "the room number is 2677"),
            ("the budget is seventy five thousand", "the budget is 75,000"),
            ("we closed at two and a half million dollars", "we closed at $2,500,000"),
            ("a million dollars", "$1,000,000"),
            ("Change the figure to 75 thousand people", "Change the figure to 75,000 people"),
            ("the quote was 2005 hundred", "the quote was 2500"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(processor.process(input), expected, input)
        }
    }

    func testHundredRangesKeepBothEndpoints() {
        let cases: [(String, String)] = [
            ("somewhere between five hundred and seven hundred people", "somewhere between 500 and 700 people"),
            ("five hundred and seven hundred people", "500 and 700 people"),
            ("from five hundred to seven hundred people", "from 500 to 700 people"),
            ("between two thousand and five thousand", "between 2,000 and 5,000"),
            ("one hundred and one dalmatians", "101 dalmatians"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(processor.process(input), expected, input)
        }
    }

    func testTwoThousandFormsReadAsYears() {
        XCTAssertEqual(processor.process("back in two thousand nineteen"), "back in 2019")
        XCTAssertEqual(
            processor.process("I want two thousand ninety six a month"),
            "I want 2,096 a month"
        )
    }

    func testHundredAndRemainderStaysOneNumber() {
        XCTAssertEqual(
            processor.process("we have eight hundred and twenty six people"),
            "we have 826 people"
        )
    }

    func testCommaBetweenWordsDoesNotBlockTheNextNumber() {
        XCTAssertEqual(
            processor.process("options are one, seven thousand five hundred a month"),
            "options are 1, 7,500 a month"
        )
    }

    func testLongTranscriptStaysFast() {
        let long = Array(repeating: "we talked about the plan for a while and then", count: 2_000)
            .joined(separator: " ") + " seven thousand five hundred a month"
        let started = Date()
        let output = processor.protectingSpokenCardinals(in: long)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
        XCTAssertEqual(output.replacements.values.sorted(), ["7,500"])
    }

    func testDescendingScalesCombine() {
        XCTAssertEqual(
            processor.process("the raise was one million five hundred thousand dollars"),
            "the raise was $1,500,000"
        )
        XCTAssertEqual(
            processor.process("about 75 thousand five hundred people"),
            "about 75,500 people"
        )
    }

    // MARK: - Parser

    func testParserStopsAtNonStandardContinuations() {
        func parse(_ text: String) -> SpokenCardinal.Match? {
            SpokenCardinal.parse(text.split(separator: " ").map(String.init), from: 0)
        }

        XCTAssertEqual(parse("seven thousand five hundred a month")?.value, 7_500)
        XCTAssertEqual(parse("seven thousand five hundred a month")?.tokenCount, 4)
        XCTAssertEqual(parse("two thousand three thousand")?.tokenCount, 2)
        XCTAssertEqual(parse("five hundred and")?.tokenCount, 2)
        XCTAssertEqual(parse("a hundred and twenty")?.value, 120)
        XCTAssertNil(parse("fifteen hundred"))
        XCTAssertNil(parse("a month"))
        XCTAssertNil(parse("75 people"))
    }

    // MARK: - Helpers

    private static let ones = [
        "", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen",
        "seventeen", "eighteen", "nineteen",
    ]
    private static let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]

    /// Standard American form, or British with "and" inside each hundreds
    /// group ("two hundred and forty"). "and" right after a scale is a
    /// conjunction by design, so the generator never emits it.
    private static func spoken(_ value: Int, british: Bool) -> String {
        var parts: [String] = []
        var rest = value
        for (scale, name) in [(1_000_000_000, "billion"), (1_000_000, "million"), (1_000, "thousand")]
        where rest >= scale {
            parts.append("\(group(rest / scale, british: british)) \(name)")
            rest %= scale
        }
        if rest > 0 { parts.append(group(rest, british: british)) }
        return parts.joined(separator: " ")
    }

    private static func group(_ value: Int, british: Bool) -> String {
        var parts: [String] = []
        if value >= 100 { parts.append("\(ones[value / 100]) hundred") }
        let remainder = value % 100
        guard remainder > 0 else { return parts.joined(separator: " ") }
        if value >= 100, british { parts.append("and") }
        if remainder < 20 {
            parts.append(ones[remainder])
        } else {
            parts.append(tens[remainder / 10])
            if remainder % 10 > 0 { parts.append(ones[remainder % 10]) }
        }
        return parts.joined(separator: " ")
    }

    private static func grouped(_ value: Int) -> String {
        ITNProcessor.decimalIntegerFormatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    /// "two thousand nineteen" outside an amount context is a year.
    private static func expectedDigits(_ value: Int, spoken: String) -> String {
        if spoken.hasPrefix("two thousand "), (2_001...2_099).contains(value) { return String(value) }
        return grouped(value)
    }
}
