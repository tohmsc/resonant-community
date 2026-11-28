import Foundation

/// Whole spoken cardinals, claimed before any pass can split them. The
/// time/year/connector/magnitude passes each match a slice of a number and
/// hide it behind a placeholder, so nothing downstream can rejoin the rest:
/// "seven thousand five hundred a month" came out "7,000 500 a month", and
/// "eight hundred and twenty six" came out "820 6". This pass digitizes the
/// full `SpokenCardinal` span first. A run it can't read as exactly one
/// cardinal ("one eight hundred five five five", "fifteen hundred") is left
/// for the passes that own those shapes.
extension ITNProcessor {

    func protectingSpokenCardinals(in text: String) -> ProtectedPunctuation {
        let ranges = Self.cardinalTokenPattern
            .matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text) }
        let words = ranges.map { text[$0].lowercased() }

        // Tokens i and i+1 belong to one phrase only across plain whitespace.
        let joinsNext = ranges.indices.map { index in
            index + 1 < ranges.count
                && text[ranges[index].upperBound..<ranges[index + 1].lowerBound].allSatisfy(\.isWhitespace)
        }
        // "2.5 million", "1,200 thousand": digits split by a bare "." or ","
        // are one number even though the gap isn't whitespace. A comma
        // between words ("one, seven thousand") still separates them.
        let touchesNext = ranges.indices.map { index in
            joinsNext[index] || (
                index + 1 < ranges.count
                    && words[index].first?.isNumber == true
                    && words[index + 1].first?.isNumber == true
                    && [".", ","].contains(String(text[ranges[index].upperBound..<ranges[index + 1].lowerBound]))
            )
        }

        var spans: [(range: Range<String.Index>, formatted: String)] = []
        var index = 0
        while index < words.count {
            if !Self.startsCardinal(words[index])
                || (index > 0 && touchesNext[index - 1] && Self.continuesNumber(words[index - 1])) {
                index += 1
                continue
            }

            // The longest cardinal ("nine hundred and ninety nine billion …")
            // is well under the cap, which keeps long transcripts linear.
            var phraseEnd = index
            while phraseEnd < words.count - 1, phraseEnd - index < Self.maxCardinalTokens, joinsNext[phraseEnd] {
                phraseEnd += 1
            }
            let phrase = Array(words[index...phraseEnd])
            let allowsAnd = index == 0 || words[index - 1] != "between"

            func followedByNumber(_ match: SpokenCardinal.Match) -> Bool {
                let last = index + match.tokenCount - 1
                return last + 1 < words.count && touchesNext[last] && Self.continuesNumber(words[last + 1])
            }

            guard var match = SpokenCardinal.parse(phrase, from: 0, allowsAnd: allowsAnd) else {
                index += 1
                continue
            }
            // "five hundred and seven hundred" greedily reads "507" with
            // "hundred" left over; without "and" joins it's a range.
            if followedByNumber(match), allowsAnd,
               let split = SpokenCardinal.parse(phrase, from: 0, allowsAnd: false),
               !followedByNumber(split) {
                match = split
            }
            guard Self.isClaimedCardinal(match, phrase: phrase)
                    || Self.isRangeEndpoint(from: index, count: match.tokenCount, in: words, joinsNext: joinsNext)
            else {
                index += 1
                continue
            }

            let last = index + match.tokenCount - 1
            if followedByNumber(match) {
                // More number words follow that the grammar can't place:
                // not one cardinal, so leave the whole run alone.
                index = last + 1
                continue
            }

            let range = ranges[index].lowerBound..<ranges[last].upperBound
            let isAmount = NumberContext.currencyOrRateFollows(range.upperBound, in: text)
            spans.append((range, Self.formattedCardinal(match, phrase: phrase, isAmount: isAmount)))
            index = last + 1
        }

        var result = text
        var replacements: [String: String] = [:]
        for (offset, span) in spans.reversed().enumerated() {
            let placeholder = "__resonantcardinal\(offset)__"
            replacements[placeholder] = span.formatted
            result.replaceSubrange(span.range, with: placeholder)
        }
        return ProtectedPunctuation(text: result, replacements: replacements)
    }

    /// Only the shapes the later passes split: a scale ("seven thousand five
    /// hundred") or hundreds with a remainder ("eight hundred and twenty
    /// six"). Plain "five hundred" or "twenty six" stays on its usual path,
    /// as does an idiomatic "a thousand" / "a million".
    private static func isClaimedCardinal(_ match: SpokenCardinal.Match, phrase: [String]) -> Bool {
        if match.hasScale {
            return !(phrase[0] == "a" && match.tokenCount == 2)
        }
        return match.hasHundredsRemainder
    }

    /// A round "five hundred" is NeMo's to convert, except as one end of a
    /// range: "between five hundred and seven hundred" came out "507 100"
    /// and "from five hundred to seven hundred" came out "699:-440".
    private static func isRangeEndpoint(
        from start: Int, count: Int, in words: [String], joinsNext: [Bool]
    ) -> Bool {
        guard words[start..<(start + count)].contains("hundred") else { return false }
        let last = start + count - 1
        if last + 2 < words.count, joinsNext[last], joinsNext[last + 1],
           rangeConnectors.contains(words[last + 1]), startsNumber(words[last + 2]) {
            return true
        }
        if start >= 2, joinsNext[start - 2], joinsNext[start - 1],
           rangeConnectors.contains(words[start - 1]), continuesNumber(words[start - 2]) {
            return true
        }
        return false
    }

    private static let rangeConnectors: Set<String> = ["and", "to", "through", "or"]

    private static let maxCardinalTokens = 32

    private static func startsCardinal(_ word: String) -> Bool {
        word == "a" || startsNumber(word)
    }

    private static func startsNumber(_ word: String) -> Bool {
        word.first?.isNumber == true || NumberWords.cardinals[word] != nil
    }

    /// Comma-grouped like the rest of ITN ("75,000"), except a spoken
    /// "two thousand twenty six" reads as a year unless an amount follows
    /// ("two thousand ninety six a month" → "2,096 a month").
    private static func formattedCardinal(
        _ match: SpokenCardinal.Match, phrase: [String], isAmount: Bool
    ) -> String {
        let readsAsYear = !isAmount
            && phrase.starts(with: ["two", "thousand"])
            && (2001...2099).contains(match.value)
        if match.value < 1_000 || readsAsYear {
            return String(match.value)
        }
        return decimalIntegerFormatter.string(from: NSNumber(value: match.value)) ?? String(match.value)
    }

    /// A neighbour that makes the run part of a larger number shape: another
    /// number word, a digit, or a decimal/digit-sequence leader.
    private static func continuesNumber(_ word: String) -> Bool {
        word.first?.isNumber == true
            || NumberWords.cardinals[word] != nil
            || NumberWords.zero[word] != nil
            || word == "hundred"
            || SpokenCardinal.scales[word] != nil
            || ["point", "double", "triple"].contains(word)
    }

    private static let cardinalTokenPattern = try! NSRegularExpression(
        pattern: #"[\p{L}\p{N}_'’]+"#,
        options: []
    )
}
