import Foundation

/// Standard English cardinals over lowercased word tokens: "seven thousand
/// five hundred", "two hundred and forty", "one million five hundred
/// thousand", "75 thousand five hundred". One grammar for the whole number,
/// so an ITN pass can claim a cardinal's full span instead of the slice its
/// regex happens to match — "seven thousand | five hundred" used to come out
/// "7,000 500".
///
/// Colloquial forms ("fifteen hundred", "three sixty five") and digit
/// sequences ("one eight hundred five five five") are not cardinals here;
/// their own passes own them.
enum SpokenCardinal {

    struct Match: Equatable {
        let value: Int
        /// Tokens consumed from the start index, interior "and"s included.
        let tokenCount: Int
        /// Used "thousand", "million", or "billion".
        let hasScale: Bool
        /// Some group had hundreds and a remainder ("five hundred and two").
        let hasHundredsRemainder: Bool
    }

    static let scales: [String: Int] = [
        "thousand": 1_000, "million": 1_000_000, "billion": 1_000_000_000,
    ]

    /// The longest standard cardinal starting at `start`, or nil when no
    /// cardinal starts there. `allowsAnd: false` keeps "and" a conjunction
    /// ("between five hundred and seven hundred").
    static func parse(_ words: [String], from start: Int, allowsAnd: Bool = true) -> Match? {
        var index = start
        var total = 0
        var lastScale = Int.max
        var hasScale = false
        var hasHundredsRemainder = false
        var end = start

        while true {
            // After a scale, "and" joins two quantities ("fee goes up to six
            // thousand and twenty hours", "two thousand and twenty hours"),
            // so the span ends before it. "hundred and" is handled inside
            // the group.
            let isSpanStart = index == start
            guard let group = group(in: words, at: index, allowsAnd: allowsAnd, isSpanStart: isSpanStart)
            else { break }

            if group.end < words.count, let scale = scales[words[group.end]] {
                // "two thousand three thousand" is two numbers, not one.
                guard scale < lastScale else { break }
                total += group.value * scale
                lastScale = scale
                hasScale = true
                hasHundredsRemainder = hasHundredsRemainder || group.hasHundredsRemainder
                index = group.end + 1
                end = index
                continue
            }

            // Digits and "a" only count as a multiplier ("75 thousand", "a thousand").
            guard !group.needsScale else { break }
            total += group.value
            hasHundredsRemainder = hasHundredsRemainder || group.hasHundredsRemainder
            end = group.end
            break
        }

        guard end > start else { return nil }
        return Match(
            value: total,
            tokenCount: end - start,
            hasScale: hasScale,
            hasHundredsRemainder: hasHundredsRemainder
        )
    }

    // MARK: - Groups (0–999)

    private struct Group {
        let value: Int
        let end: Int
        let needsScale: Bool
        let hasHundredsRemainder: Bool
    }

    private static func group(
        in words: [String], at start: Int, allowsAnd: Bool, isSpanStart: Bool
    ) -> Group? {
        guard start < words.count else { return nil }
        var index = start
        var value = 0
        var hasHundreds = false

        let first = words[index]
        let next = index + 1 < words.count ? words[index + 1] : nil

        if let digits = Int(first), first.allSatisfy(\.isASCII), (1...999).contains(digits) {
            return Group(value: digits, end: index + 1, needsScale: true, hasHundredsRemainder: false)
        }
        if isSpanStart, first == "a", let next, scales[next] != nil {
            return Group(value: 1, end: index + 1, needsScale: true, hasHundredsRemainder: false)
        }

        if next == "hundred" {
            if let ones = NumberWords.ones[first] {
                value = ones * 100
            } else if isSpanStart, first == "a" {
                value = 100
            } else {
                // "fifteen hundred" is colloquial, not standard.
                return nil
            }
            hasHundreds = true
            index += 2
            if allowsAnd, index + 1 < words.count, words[index] == "and",
               startsRemainder(words[index + 1]) {
                index += 1
            }
        }

        if index < words.count {
            let word = words[index]
            if let tens = NumberWords.tens[word] {
                value += tens
                index += 1
                if index < words.count, let ones = NumberWords.ones[words[index]] {
                    value += ones
                    index += 1
                }
            } else if let small = NumberWords.teens[word] ?? NumberWords.ones[word] {
                value += small
                index += 1
            }
        }

        guard index > start else { return nil }
        // A dangling "and" was only consumed when a remainder follows it.
        return Group(
            value: value,
            end: index,
            needsScale: false,
            hasHundredsRemainder: hasHundreds && value % 100 != 0
        )
    }

    private static func startsRemainder(_ word: String) -> Bool {
        NumberWords.cardinals[word] != nil
    }
}
