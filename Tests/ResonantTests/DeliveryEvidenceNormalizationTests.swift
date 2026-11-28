import Foundation
import XCTest
@testable import Resonant

/// APPLE-IOS-ZW: verification normalized the whole field on every readback,
/// and normalizing was quadratic in the field length.
final class DeliveryEvidenceNormalizationTests: XCTestCase {

    // MARK: - Reference: the implementation before APPLE-IOS-ZW, verbatim

    private static func referenceClassify(
        baseline: String,
        expected: String,
        current: String,
        inserted: String
    ) -> DeliveryEvidence {
        if current == expected { return .landed }
        if current == baseline { return .unchanged }

        let normalizedCurrent = referenceNormalize(current)
        if normalizedCurrent == referenceNormalize(expected) { return .landed }

        let needle = referenceNormalize(inserted)
        if !needle.isEmpty,
           referenceOccurrences(of: needle, in: normalizedCurrent)
            > referenceOccurrences(of: needle, in: referenceNormalize(baseline)) {
            return .landed
        }
        return .changedWithoutText
    }

    private static func referenceNormalize(_ value: String) -> String {
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\u{200B}", "\u{200C}", "\u{200D}", "\u{FEFF}", "\u{FFFC}":
                continue
            case "\u{2018}", "\u{2019}":
                scalars.append(contentsOf: referenceFlushingSpace(&pendingSpace, scalars.isEmpty))
                scalars.append("'")
            case "\u{201C}", "\u{201D}":
                scalars.append(contentsOf: referenceFlushingSpace(&pendingSpace, scalars.isEmpty))
                scalars.append("\"")
            default:
                if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    pendingSpace = true
                } else {
                    scalars.append(contentsOf: referenceFlushingSpace(&pendingSpace, scalars.isEmpty))
                    scalars.append(scalar)
                }
            }
        }
        return String(scalars)
    }

    private static func referenceFlushingSpace(_ pending: inout Bool, _ atStart: Bool) -> [Unicode.Scalar] {
        defer { pending = false }
        return pending && !atStart ? [" "] : []
    }

    private static func referenceOccurrences(of needle: String, in haystack: String) -> Int {
        var count = 0
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: needle, range: searchRange) {
            count += 1
            searchRange = found.upperBound..<haystack.endIndex
        }
        return count
    }

    // MARK: - Deterministic inputs

    /// SplitMix64, so every run sees the same strings.
    private struct SeededGenerator: RandomNumberGenerator {
        private var state: UInt64

        init(seed: UInt64) {
            state = seed
        }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Words plus everything `normalize` folds or drops, and some multi-scalar
    /// and canonically equivalent pieces.
    private static let pieces = [
        "ok", "dear", "Philip", "a", " ", "  ", "\t", "\n", "\r\n", "\u{000B}", "\u{000C}",
        "\u{0085}", "\u{00A0}", "\u{1680}", "\u{2002}", "\u{200A}", "\u{2028}", "\u{2029}",
        "\u{202F}", "\u{205F}", "\u{3000}", "\u{180E}", "\u{200B}", "\u{200C}", "\u{200D}",
        "\u{FEFF}", "\u{FFFC}", "\u{2018}", "\u{2019}", "\u{201C}", "\u{201D}", "'", "\"",
        "caf\u{E9}", "cafe\u{301}", "\u{1F600}", "\u{1F44D}\u{1F3FD}", "\u{65E5}\u{672C}", ".", ",", "!",
    ]

    private static func randomText(maxPieces: Int, using generator: inout SeededGenerator) -> String {
        let count = Int.random(in: 0...maxPieces, using: &generator)
        return (0..<count).map { _ in pieces.randomElement(using: &generator)! }.joined()
    }

    // MARK: - Normalization

    func testNormalizeMatchesTheReferenceByteForByte() {
        var generator = SeededGenerator(seed: 0x5EED_0001)
        for _ in 0..<3_000 {
            let text = Self.randomText(maxPieces: 24, using: &generator)
            XCTAssertEqual(
                Array(DeliveryEvidence.normalize(text).utf8),
                Array(Self.referenceNormalize(text).utf8),
                text.debugDescription
            )
        }
    }

    func testNormalizeMatchesTheReferenceForEveryScalarUpToCJK() {
        // Covers every ASCII, Latin, general-punctuation, and ideographic
        // space the whitespace set might contain, each between letters and
        // runs of itself.
        var text = String.UnicodeScalarView()
        var scalarCount = 0
        for value in 0...0x3100 {
            guard let scalar = Unicode.Scalar(value) else { continue }
            text.append(contentsOf: [scalar, "x", scalar, scalar, " "])
            scalarCount += 5
            // Small chunks: the reference is quadratic.
            if scalarCount >= 1_000 || value == 0x3100 {
                let chunk = String(text)
                XCTAssertEqual(
                    Array(DeliveryEvidence.normalize(chunk).utf8),
                    Array(Self.referenceNormalize(chunk).utf8),
                    "Near U+\(String(value, radix: 16))"
                )
                text = String.UnicodeScalarView()
                scalarCount = 0
            }
        }
    }

    // MARK: - Classification

    func testClassificationMatchesTheReferenceForNormalSizes() {
        var generator = SeededGenerator(seed: 0x5EED_0002)
        for _ in 0..<400 {
            let baseline = Self.randomText(maxPieces: 30, using: &generator)
            let inserted = Self.randomText(maxPieces: 8, using: &generator)
            let scalars = Array(baseline.unicodeScalars)
            let caret = Int.random(in: 0...scalars.count, using: &generator)
            let before = String(String.UnicodeScalarView(scalars[..<caret]))
            let after = String(String.UnicodeScalarView(scalars[caret...]))
            let expected = before + inserted + after
            let readbacks = [
                expected,
                baseline,
                before + inserted.replacingOccurrences(of: " ", with: "\u{00A0}") + after + "\n",
                before + inserted.replacingOccurrences(of: "'", with: "\u{2019}") + after,
                "\u{200B}" + inserted + baseline,
                baseline + Self.randomText(maxPieces: 4, using: &generator),
                Self.randomText(maxPieces: 30, using: &generator),
            ]

            // One expectation serves every read, as verification uses it.
            let expectation = DeliveryEvidence.Expectation(
                baseline: baseline,
                expected: expected,
                inserted: inserted
            )
            for current in readbacks {
                let reference = Self.referenceClassify(
                    baseline: baseline,
                    expected: expected,
                    current: current,
                    inserted: inserted
                )
                XCTAssertEqual(expectation.classify(current), reference, current.debugDescription)
                XCTAssertEqual(
                    DeliveryEvidence.classify(
                        baseline: baseline,
                        expected: expected,
                        current: current,
                        inserted: inserted
                    ),
                    reference
                )
            }
        }
    }

    func testFieldsAtTheFullComparisonLimitStillUseIt() {
        // A whitespace-only insertion can only land through the full
        // normalized comparison, so this shows which path ran.
        let base = String(repeating: "x", count: DeliveryEvidence.maximumFullComparisonByteCount - 2)
        XCTAssertEqual(
            DeliveryEvidence.classify(baseline: base, expected: base + "\n\n", current: base + "\n", inserted: "\n\n"),
            .landed
        )
    }

    // MARK: - Very large fields

    private static func document(byteCount: Int) -> String {
        var text = ""
        var paragraph = 0
        while text.utf8.count < byteCount {
            paragraph += 1
            text += "Paragraph \(paragraph): the quick brown fox jumps over the lazy dog.\n"
        }
        return text
    }

    /// Mimics an AX readback, which arrives as a bridged UTF-16 string.
    private static func bridged(_ text: String) -> String {
        (text as NSString).mutableCopy() as! NSMutableString as String
    }

    func testPasteIntoAHugeFieldLandsWithinBoundedWork() {
        let document = Self.document(byteCount: 4_000_000)
        let middle = document.index(document.startIndex, offsetBy: document.count / 2)
        let before = String(document[..<middle])
        let after = String(document[middle...])
        let inserted = " I saw your post"
        let expected = before + inserted + after
        let baseline = Self.bridged(document)

        let started = Date()
        let expectation = DeliveryEvidence.Expectation(baseline: baseline, expected: expected, inserted: inserted)
        // Web editors re-encode the space and append a trailing newline.
        let landed = Self.bridged(before + "\u{00A0}I saw your post" + after + "\n")
        for _ in 0..<5 {
            XCTAssertEqual(expectation.classify(landed), .landed)
        }
        XCTAssertEqual(expectation.classify(Self.bridged(expected)), .landed)
        XCTAssertEqual(expectation.classify(Self.bridged(document)), .unchanged)
        XCTAssertEqual(expectation.classify(before + " hello there" + after), .changedWithoutText)
        // The quadratic version needed minutes for one read of a field this size.
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testHugeFieldComparesOnlyAroundTheChange() throws {
        let document = Self.document(byteCount: 4_000_000)
        let middle = document.index(document.startIndex, offsetBy: document.count / 2)
        let current = String(document[..<middle]) + "caf\u{E9} \u{1F44D}\u{1F3FD} added" + String(document[middle...])

        let regions = try XCTUnwrap(DeliveryEvidence.changedRegions(current, document, margin: 300))
        let currentRegion = String(regions.current)
        let baselineRegion = String(regions.baseline)
        XCTAssertLessThan(currentRegion.utf8.count, 1_000)
        XCTAssertLessThan(baselineRegion.utf8.count, 1_000)
        XCTAssertTrue(currentRegion.contains("caf\u{E9} \u{1F44D}\u{1F3FD} added"))
        // The cuts share their context, so only the insertion differs.
        XCTAssertEqual(
            currentRegion.replacingOccurrences(of: "caf\u{E9} \u{1F44D}\u{1F3FD} added", with: ""),
            baselineRegion
        )
    }

    func testHugeFieldPhraseAlreadyPresentNeedsANewOccurrence() {
        let document = Self.document(byteCount: 1_000_000)
        // At a paragraph start, so the paste can't split an existing occurrence.
        let middle = document[document.index(document.startIndex, offsetBy: document.count / 2)...]
            .firstIndex(of: "\n")
            .map { document.index(after: $0) }!
        let before = String(document[..<middle])
        let after = String(document[middle...])
        // " the lazy dog" occurs in every paragraph, so only a new one counts.
        let inserted = " the lazy dog"
        let expectation = DeliveryEvidence.Expectation(
            baseline: document,
            expected: before + inserted + after,
            inserted: inserted
        )
        XCTAssertEqual(expectation.classify(before + "\u{00A0}the lazy dog" + after), .landed)
        XCTAssertEqual(expectation.classify(before + "!" + after), .changedWithoutText)
    }

    func testHugeFieldRewrittenWholesaleIsNoEvidence() {
        let document = Self.document(byteCount: 1_000_000)
        let inserted = " I saw your post"
        let expectation = DeliveryEvidence.Expectation(
            baseline: document,
            expected: document + inserted,
            inserted: inserted
        )
        let rewritten = "Intro." + document.uppercased() + inserted + " Outro."
        XCTAssertEqual(expectation.classify(rewritten), .changedWithoutText)
    }

    func testNormalizeScalesLinearly() {
        let text = String(repeating: "Hello \u{2018}world\u{2019},\u{00A0}fine\u{200B} text.\n", count: 30_000)
        let started = Date()
        let normalized = DeliveryEvidence.normalize(text)
        // About 1 MB: the quadratic version needed several seconds even in an
        // optimized build.
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertTrue(normalized.hasPrefix("Hello 'world', fine text. Hello"))
        XCTAssertFalse(normalized.hasSuffix(" "))
    }
}
