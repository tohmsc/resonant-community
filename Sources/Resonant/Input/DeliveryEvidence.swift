import Foundation

/// What an Accessibility readback says about whether delivered text reached
/// the field. Exact string equality is too strict for real composers: web
/// editors turn spaces into NBSPs, curl quotes, join paragraphs differently,
/// and append trailing newlines. Any of those used to read as "changed but
/// unexplained" and downgrade a landed paste to an unconfirmed one.
enum DeliveryEvidence: Equatable {
    /// The inserted text is in the field.
    case landed
    /// The field reads exactly as it did before delivery.
    case unchanged
    /// The field changed, but the inserted text can't be found in it.
    case changedWithoutText

    /// Fields up to this many UTF-8 bytes get the full comparison. Larger
    /// ones are compared only around the change, so a read of a huge
    /// document costs about as much as the paste itself.
    static let maximumFullComparisonByteCount = 256 * 1024

    static func classify(
        baseline: String,
        expected: String,
        current: String,
        inserted: String
    ) -> DeliveryEvidence {
        Expectation(baseline: baseline, expected: expected, inserted: inserted).classify(current)
    }

    /// One delivery's comparison inputs. Verification classifies up to five
    /// readbacks against the same baseline, and normalizing all four strings
    /// on every read ran over the whole field on the main thread
    /// (APPLE-IOS-ZW). Each input is now normalized at most once, on first
    /// need, and only the readback is processed per read.
    final class Expectation {
        let baseline: String
        let expected: String
        let inserted: String

        private lazy var normalizedExpected = DeliveryEvidence.normalize(expected)
        private lazy var needle = DeliveryEvidence.normalize(inserted)
        private lazy var baselineNeedleCount = DeliveryEvidence.occurrences(
            of: needle,
            in: DeliveryEvidence.normalize(baseline)
        )

        init(baseline: String, expected: String, inserted: String) {
            // AX values arrive as bridged UTF-16 strings. Native UTF-8 keeps
            // the comparisons below on their memcmp fast paths.
            var baseline = baseline
            baseline.makeContiguousUTF8()
            var expected = expected
            expected.makeContiguousUTF8()
            self.baseline = baseline
            self.expected = expected
            self.inserted = inserted
        }

        func classify(_ current: String) -> DeliveryEvidence {
            var current = current
            current.makeContiguousUTF8()
            if current == expected { return .landed }
            if current == baseline { return .unchanged }

            let largest = max(current.utf8.count, baseline.utf8.count, expected.utf8.count)
            guard largest <= DeliveryEvidence.maximumFullComparisonByteCount else {
                return classifyAroundChange(current)
            }

            let normalizedCurrent = DeliveryEvidence.normalize(current)
            if normalizedCurrent == normalizedExpected { return .landed }

            // The field gained an occurrence of the dictation it didn't have
            // before. Counting (rather than `contains`) keeps a repeated phrase
            // that was already in the field from passing as new evidence.
            if !needle.isEmpty,
               DeliveryEvidence.occurrences(of: needle, in: normalizedCurrent) > baselineNeedleCount {
                return .landed
            }
            return .changedWithoutText
        }

        /// The occurrence test, run only where the readback differs from the
        /// baseline. A difference too large to compare is no evidence either
        /// way, which verification treats as an unconfirmed landing.
        private func classifyAroundChange(_ current: String) -> DeliveryEvidence {
            guard !needle.isEmpty,
                  let regions = DeliveryEvidence.changedRegions(
                    current,
                    baseline,
                    margin: 4 * inserted.utf8.count + 256
                  )
            else { return .changedWithoutText }
            let currentCount = DeliveryEvidence.occurrences(
                of: needle,
                in: DeliveryEvidence.normalize(scalars: regions.current)
            )
            let baselineCount = DeliveryEvidence.occurrences(
                of: needle,
                in: DeliveryEvidence.normalize(scalars: regions.baseline)
            )
            return currentCount > baselineCount ? .landed : .changedWithoutText
        }
    }

    /// Folds the formatting differences editors introduce on insert, so the
    /// comparison is about the words rather than their encoding.
    static func normalize(_ value: String) -> String {
        normalize(scalars: value.unicodeScalars)
    }

    /// Builds the result as UTF-8 bytes. Appending scalar by scalar to a
    /// `String.UnicodeScalarView` re-copied the output, which made this
    /// quadratic in the field length (APPLE-IOS-ZW).
    private static func normalize<Scalars: Sequence<Unicode.Scalar>>(scalars: Scalars) -> String {
        var utf8: [UInt8] = []
        var pendingSpace = false
        // Collapses any whitespace run to one space and drops it at the edges.
        func append(_ scalar: Unicode.Scalar) {
            if pendingSpace, !utf8.isEmpty { utf8.append(UInt8(ascii: " ")) }
            pendingSpace = false
            utf8.append(contentsOf: scalar.utf8)
        }
        for scalar in scalars {
            switch scalar {
            case "\u{200B}", "\u{200C}", "\u{200D}", "\u{FEFF}", "\u{FFFC}":
                // Zero-width characters and AX embedded-object placeholders.
                continue
            case "\u{2018}", "\u{2019}":
                append("'")
            case "\u{201C}", "\u{201D}":
                append("\"")
            default:
                if isWhitespaceOrNewline(scalar) {
                    pendingSpace = true
                } else {
                    append(scalar)
                }
            }
        }
        return String(decoding: utf8, as: UTF8.self)
    }

    private static let whitespacesAndNewlines = CharacterSet.whitespacesAndNewlines
    /// The same set's ASCII members, so ordinary text skips the set lookup.
    private static let asciiWhitespacesAndNewlines: [Bool] = (0..<128).map { value in
        whitespacesAndNewlines.contains(Unicode.Scalar(UInt8(value)))
    }

    private static func isWhitespaceOrNewline(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII
            ? asciiWhitespacesAndNewlines[Int(scalar.value)]
            : whitespacesAndNewlines.contains(scalar)
    }

    private static func occurrences(of needle: String, in haystack: String) -> Int {
        var count = 0
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: needle, range: searchRange) {
            count += 1
            searchRange = found.upperBound..<haystack.endIndex
        }
        return count
    }

    /// `current` and `baseline` cut down to where they differ plus `margin`
    /// bytes of their shared text on each side, at scalar boundaries. Nil
    /// when either cut is still too large to compare in full.
    static func changedRegions(
        _ current: String,
        _ baseline: String,
        margin: Int
    ) -> (current: Substring.UnicodeScalarView, baseline: Substring.UnicodeScalarView)? {
        var current = current
        current.makeContiguousUTF8()
        var baseline = baseline
        baseline.makeContiguousUTF8()
        let bounds = current.utf8.withContiguousStorageIfAvailable { currentBytes in
            baseline.utf8.withContiguousStorageIfAvailable { baselineBytes in
                changedByteRanges(currentBytes, baselineBytes, margin: margin)
            }
        }
        guard let bounds = bounds.flatMap({ $0 }),
              bounds.current.count <= maximumFullComparisonByteCount,
              bounds.baseline.count <= maximumFullComparisonByteCount
        else { return nil }
        return (
            scalars(of: current, utf8Offsets: bounds.current),
            scalars(of: baseline, utf8Offsets: bounds.baseline)
        )
    }

    private static func changedByteRanges(
        _ current: UnsafeBufferPointer<UInt8>,
        _ baseline: UnsafeBufferPointer<UInt8>,
        margin: Int
    ) -> (current: Range<Int>, baseline: Range<Int>) {
        // Editors append a trailing newline to the last paragraph. Normalizing
        // drops trailing whitespace anyway, and leaving it out keeps a paste
        // mid-document from stretching the cut to the end of the field.
        let currentEnd = endIgnoringTrailingASCIIWhitespace(current)
        let baselineEnd = endIgnoringTrailingASCIIWhitespace(baseline)
        let shorter = min(currentEnd, baselineEnd)
        var prefix = 0
        while prefix < shorter, current[prefix] == baseline[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < shorter - prefix,
              current[currentEnd - 1 - suffix] == baseline[baselineEnd - 1 - suffix] {
            suffix += 1
        }
        // The shared prefix is byte-identical, so one start fits both.
        let start = scalarStart(atOrBefore: max(0, prefix - margin), in: current)
        let sharedTail = min(margin, suffix)
        return (
            start..<scalarStart(atOrAfter: currentEnd - suffix + sharedTail, in: current),
            start..<scalarStart(atOrAfter: baselineEnd - suffix + sharedTail, in: baseline)
        )
    }

    private static func endIgnoringTrailingASCIIWhitespace(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
        var end = bytes.count
        while end > 0, bytes[end - 1] < 0x80, asciiWhitespacesAndNewlines[Int(bytes[end - 1])] {
            end -= 1
        }
        return end
    }

    private static func scalarStart(atOrBefore offset: Int, in bytes: UnsafeBufferPointer<UInt8>) -> Int {
        var offset = offset
        while offset > 0, offset < bytes.count, isUTF8Continuation(bytes[offset]) { offset -= 1 }
        return offset
    }

    private static func scalarStart(atOrAfter offset: Int, in bytes: UnsafeBufferPointer<UInt8>) -> Int {
        var offset = offset
        while offset < bytes.count, isUTF8Continuation(bytes[offset]) { offset += 1 }
        return offset
    }

    private static func isUTF8Continuation(_ byte: UInt8) -> Bool {
        byte & 0b1100_0000 == 0b1000_0000
    }

    private static func scalars(of string: String, utf8Offsets: Range<Int>) -> Substring.UnicodeScalarView {
        let utf8 = string.utf8
        let lower = utf8.index(utf8.startIndex, offsetBy: utf8Offsets.lowerBound)
        let upper = utf8.index(lower, offsetBy: utf8Offsets.count)
        return string.unicodeScalars[lower..<upper]
    }
}
