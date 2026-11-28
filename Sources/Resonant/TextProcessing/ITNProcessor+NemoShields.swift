import Foundation

/// Shields prose from NeMo's sentence normalizer. NeMo reads every cardinal
/// word as a quantity and swallows connectives it thinks belong to the
/// number, so real dictations came out "send them that 1 also", "1500
/// month" (from "fifteen hundred a month"), "email 1 then email 2" (from
/// "email one and then email two") and "a deal, e.g..". It also leaves a
/// number untouched when punctuation is glued to its last word, which is
/// why "Opus five point five?" stayed half words next to a converted "4.7".
///
/// The early passes reshape spans before the time/year/connector
/// protections can misread them; the pre-NeMo passes hide exactly the words
/// NeMo would damage. Everything is undone by the shared placeholder restore,
/// except detached punctuation, which `reattachingNumberPunctuation` glues
/// back on.
extension ITNProcessor {

    // MARK: - Hyphenated cardinals (early)

    /// "twenty-five" → "twenty five" so NeMo converts it (it skips the
    /// hyphenated form) and so the "X and Y" connector rule can't split the
    /// halves ("twenty-five and forty-five" used to become "twenty-5 and
    /// 40-five"). A compound that continues into a hyphenated modifier
    /// ("twenty-five-year-old") is digitized in place, because NeMo turns
    /// "twenty five-year-old" into "20 five-year-old". Also folds "per cent"
    /// after a number into "percent", which NeMo understands.
    func normalizingHyphenatedCardinals(in text: String) -> String {
        var result = text
        for match in Self.hyphenatedCardinalPattern.matches(
            in: result, range: NSRange(result.startIndex..., in: result)
        ).reversed() {
            guard let fullRange = Range(match.range, in: result),
                  let tensRange = Range(match.range(at: 1), in: result),
                  let onesRange = Range(match.range(at: 2), in: result),
                  let tens = NumberWords.tens[result[tensRange].lowercased()],
                  let ones = NumberWords.ones[result[onesRange].lowercased()]
            else { continue }

            let following = result[fullRange.upperBound...]
            let continuesIntoModifier = following.first == "-"
                && following.dropFirst().first?.isLetter == true
            let replacement = continuesIntoModifier
                ? "\(tens + ones)"
                : "\(result[tensRange]) \(result[onesRange])"
            result.replaceSubrange(fullRange, with: replacement)
        }

        let range = NSRange(result.startIndex..., in: result)
        return Self.perCentPattern.stringByReplacingMatches(
            in: result, range: range, withTemplate: "$1 percent"
        )
    }

    // MARK: - "one" idioms (early)

    /// "one to one", "one on one", "one by one" are idioms, not ranges or
    /// products. Hidden before the connector pass turns them into "1 to 1".
    func protectingOneIdioms(in text: String) -> ProtectedPunctuation {
        protecting(Self.oneIdiomPattern, in: text, prefix: "oneidiom")
    }

    // MARK: - "for example" (pre-NeMo)

    /// NeMo's whitelist rewrites "for example" to "e.g.", which leaves a
    /// double period at a sentence end ("a deal, e.g..") and reads stiff in
    /// conversational dictation. Keep the words the user said.
    func protectingForExample(in text: String) -> ProtectedPunctuation {
        protecting(Self.forExamplePattern, in: text, prefix: "forexample")
    }

    // MARK: - Connectives around numbers (pre-NeMo)

    /// NeMo deletes "and" next to a number and "a"/"an" on either side of
    /// one: "email one and then email two" → "email 1 then email 2", "one
    /// dog and one cat" → "1 dog 1 cat", "fifteen hundred a month" → "1500
    /// month", "a fifty four" → "54". The "and" inside a cardinal ("two
    /// hundred and five"), "a hundred", and "a.m." are left for NeMo.
    func protectingNumberConnectives(
        in text: String, placeholders: [String: String] = [:]
    ) -> ProtectedPunctuation {
        let tokens = Self.wordTokens(in: text, placeholders: placeholders)
        var protectedRanges: [Range<String.Index>] = []

        for index in tokens.indices {
            let word = tokens[index].lowercased
            guard !tokens[index].isPlaceholder,
                  word == "and" || word == "a" || word == "an" else { continue }

            let previous = index > 0
                && !Self.gap(between: tokens[index - 1], and: tokens[index], in: text)
                    .contains(where: { !$0.isWhitespace })
                ? tokens[index - 1].lowercased
                : nil
            let nextGap = index + 1 < tokens.count
                ? Self.gap(between: tokens[index], and: tokens[index + 1], in: text)
                : nil
            let next = nextGap.map { !Self.endsSentence($0) } == true
                ? tokens[index + 1].lowercased
                : nil
            let numberBefore = previous.map(Self.isNumberToken) ?? false
            let numberAfter = next.map(Self.isNumberToken) ?? false

            if word == "and" {
                guard numberBefore || numberAfter else { continue }
                if let previous, Self.magnitudeWords.contains(previous), numberAfter { continue }
            } else if numberBefore {
                if next == "m", nextGap?.contains(".") == true { continue }
                if let next, Self.fractionWords.contains(next) { continue }
            } else {
                // NeMo also eats "a" before a cardinal ("a fifty four" →
                // "54"); "a hundred" / "a thousand" are its to convert.
                guard let next, NumberWords.cardinals[next] != nil else { continue }
            }
            protectedRanges.append(tokens[index].range)
        }

        return protecting(protectedRanges, in: text, prefix: "link")
    }

    // MARK: - Unit words (pre-NeMo)

    /// NeMo's measure grammar abbreviates some spoken units and not others:
    /// "two hours" → "2 h" next to "2 minutes", "five kilometers" → "5 km"
    /// while "5 kilometers" stays, "two gigabytes" → "2 gb", "two liters" →
    /// "2 l", "two kelvin" → "2k". Keep the unit word the user said after a
    /// number. Units NeMo leaves alone, "%", "°C", and the area/dimension
    /// passes ("16 m²", "4 m × 2 m") are unaffected.
    func protectingUnitWords(
        in text: String, placeholders: [String: String] = [:]
    ) -> ProtectedPunctuation {
        let tokens = Self.wordTokens(in: text, placeholders: placeholders)
        var protectedRanges: [Range<String.Index>] = []
        for index in tokens.indices.dropFirst()
        where !tokens[index].isPlaceholder && Self.abbreviatedUnitWords.contains(tokens[index].lowercased) {
            let gap = Self.gap(between: tokens[index - 1], and: tokens[index], in: text)
            guard gap.allSatisfy(\.isWhitespace),
                  Self.isNumberToken(tokens[index - 1].lowercased)
            else { continue }
            protectedRanges.append(tokens[index].range)
        }
        return protecting(protectedRanges, in: text, prefix: "unit")
    }

    // MARK: - Prose "one" (pre-NeMo)

    /// Keeps "one" a word when it is a pronoun or part of an idiom: "one of
    /// the forms", "the one that we run", "send them that one also", "on the
    /// one hand", "no one", "one more thing", and at the start of a sentence.
    /// A label ("version one", "Number one:", or "email one" when "email two"
    /// is also dictated) becomes "1" directly, because NeMo leaves "one" after
    /// a label noun as a word while digitizing "two" and up. Anything
    /// else — a count before a noun or unit ("one hour", "one video") or a
    /// "one" inside a longer number — is left for NeMo as before.
    func protectingProseOne(
        in text: String, placeholders: [String: String] = [:]
    ) -> ProtectedPunctuation {
        let tokens = Self.wordTokens(in: text, placeholders: placeholders)
        var replacements: [String: String] = [:]
        var edits: [(Range<String.Index>, String)] = []

        for index in tokens.indices
        where tokens[index].lowercased == "one" && !tokens[index].isPlaceholder {
            let token = tokens[index]
            if let before = text[..<token.range.lowerBound].last, before == "-" { continue }
            if let after = text[token.range.upperBound...].first, after == "-" { continue }

            let context = OneContext(tokens: tokens, index: index, text: text)
            switch Self.classifyOne(context, in: text) {
            case .number:
                continue
            case .label:
                let placeholder = "__resonantlabel\(replacements.count)__"
                replacements[placeholder] = "1"
                edits.append((token.range, placeholder))
            case .word:
                let placeholder = "__resonantpronoun\(replacements.count)__"
                replacements[placeholder] = String(text[token.range])
                edits.append((token.range, placeholder))
            }
        }

        var result = text
        for (range, placeholder) in edits.reversed() {
            result.replaceSubrange(range, with: placeholder)
        }
        return ProtectedPunctuation(text: result, replacements: replacements)
    }

    // MARK: - Number punctuation (pre/post-NeMo)

    /// NeMo skips a number whose last word carries punctuation: "five
    /// point five?" stays words, "fifteen hundred." becomes "15 hundred.",
    /// "Number three:" stays words while "Number three is" converts. Moving
    /// the mark into its own placeholder token lets NeMo see the whole number.
    func detachingNumberPunctuation(in text: String) -> ProtectedPunctuation {
        var result = text
        var replacements: [String: String] = [:]
        for match in Self.numberPunctuationPattern.matches(
            in: result, range: NSRange(result.startIndex..., in: result)
        ).reversed() {
            guard let wordRange = Range(match.range(at: 1), in: result),
                  let markRange = Range(match.range(at: 2), in: result) else { continue }
            // "Point one, we already cut it" is a spoken list item; only a
            // number before "point" makes it a decimal.
            let preceding = result[..<wordRange.lowerBound]
                .split(whereSeparator: \.isWhitespace)
                .suffix(2)
                .map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
            if preceding.last == "point",
               !(preceding.count == 2 && Self.isNumberToken(preceding[0])) {
                continue
            }
            let placeholder = "__resonanttail\(replacements.count)__"
            replacements[placeholder] = String(result[markRange])
            result.replaceSubrange(markRange, with: " \(placeholder)")
        }
        return ProtectedPunctuation(text: result, replacements: replacements)
    }

    func reattachingNumberPunctuation(in text: String, marks: [String: String]) -> String {
        guard !marks.isEmpty else { return text }
        var result = text
        for (placeholder, mark) in marks {
            result = result.replacingOccurrences(
                of: "\\s*\(placeholder)",
                with: NSRegularExpression.escapedTemplate(for: mark),
                options: .regularExpression
            )
        }
        return result
    }

    // MARK: - "one" classification

    private enum OneReading {
        case number
        case label
        case word
    }

    /// The words around one "one", limited to its own sentence.
    private struct OneContext {
        let previous: String?
        let beforePrevious: String?
        let next: String?
        let afterNext: String?
        let startsSentence: Bool
        let punctuationFollows: Bool

        init(tokens: [WordToken], index: Int, text: String) {
            let leadingGap = index > 0
                ? ITNProcessor.gap(between: tokens[index - 1], and: tokens[index], in: text)
                : String(text[..<tokens[index].range.lowerBound])
            startsSentence = index == 0 || ITNProcessor.endsSentence(leadingGap)

            if !startsSentence, index > 0 {
                previous = tokens[index - 1].lowercased
                let earlierGap = index > 1
                    ? ITNProcessor.gap(between: tokens[index - 2], and: tokens[index - 1], in: text)
                    : ""
                beforePrevious = index > 1 && !ITNProcessor.endsSentence(earlierGap)
                    ? tokens[index - 2].lowercased
                    : nil
            } else {
                previous = nil
                beforePrevious = nil
            }

            if index + 1 < tokens.count {
                let nextGap = ITNProcessor.gap(between: tokens[index], and: tokens[index + 1], in: text)
                punctuationFollows = nextGap.contains { !$0.isWhitespace }
                next = ITNProcessor.endsSentence(nextGap) ? nil : tokens[index + 1].lowercased
                if next != nil, index + 2 < tokens.count {
                    let laterGap = ITNProcessor.gap(between: tokens[index + 1], and: tokens[index + 2], in: text)
                    afterNext = ITNProcessor.endsSentence(laterGap) ? nil : tokens[index + 2].lowercased
                } else {
                    afterNext = nil
                }
            } else {
                punctuationFollows = true
                next = nil
                afterNext = nil
            }
        }
    }

    private static func classifyOne(_ context: OneContext, in text: String) -> OneReading {
        if isNumericOne(context) {
            return .number
        }

        if let previous = context.previous,
           strongLabels.contains(previous) || weakLabels.contains(previous),
           context.next != "of", !idiomFollowers.contains(context.next ?? "") {
            // A noun that numbers other items in the same dictation is a
            // label: "email one … email two", "the number one and number two".
            if labelRepeats(previous, in: text) {
                return .label
            }
            // A determiner turns "number one" into the idiom ("the number
            // one priority") and a weak label into a modifier ("the email
            // one"); "the version one" stays a label.
            if determiners.contains(context.beforePrevious ?? ""),
               previous == "number" || weakLabels.contains(previous) {
                return .word
            }
            // "version one", "Number one:". An unrepeated "week one" is still
            // number-shaped, so NeMo's "week 1" stands.
            return strongLabels.contains(previous) ? .label : .number
        }

        if context.startsSentence
            || determiners.contains(context.previous ?? "")
            || context.next == "of"
            || idiomFollowers.contains(context.next ?? "")
            || functionFollowers.contains(context.next ?? "")
            || context.next == nil
            || context.punctuationFollows {
            return .word
        }
        return .number
    }

    private static func isNumericOne(_ context: OneContext) -> Bool {
        if let previous = context.previous {
            if isNumberToken(previous) {
                return true
            }
            // "two point one", "plus one"; a bare "Point one," is a list item.
            if numericLeaders.contains(previous),
               previous != "point" || isNumberToken(context.beforePrevious ?? "") {
                return true
            }
            if previous == "and", magnitudeWords.contains(context.beforePrevious ?? "") {
                return true
            }
        }
        guard let next = context.next else { return false }
        if isNumberToken(next) || numericFollowers.contains(next) || fractionWords.contains(next) {
            return true
        }
        if (next == "a" || next == "p"), context.afterNext == "m" {
            return true
        }
        if rangeWords.contains(next), let afterNext = context.afterNext, isNumberToken(afterNext) {
            return true
        }
        return false
    }

    /// "email one … email two": a weak label only reads as a label when the
    /// same noun also carries another number in the dictation.
    private static func labelRepeats(_ label: String, in text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: label)
        let numbers = NumberWords.alternation(NumberWords.ones, NumberWords.teens, NumberWords.tens)
        guard let regex = try? NSRegularExpression(
            pattern: "\\b\(escaped)\\s+(?:\\d+|\(numbers))\\b",
            options: [.caseInsensitive]
        ) else { return false }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .contains { match in
                guard let range = Range(match.range, in: text) else { return false }
                return !text[range].lowercased().hasSuffix(" one")
            }
    }

    // MARK: - Tokens

    struct WordToken {
        let range: Range<String.Index>
        let lowercased: String
        /// An earlier pass's placeholder: readable as context, never rewritten.
        let isPlaceholder: Bool
    }

    /// Word tokens with earlier placeholders read as the first word they
    /// stand for, so "__resonantat0__" counts as "at" and a protected time
    /// as a number.
    private static func wordTokens(
        in text: String, placeholders: [String: String] = [:]
    ) -> [WordToken] {
        wordTokenPattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { match in
                guard let range = Range(match.range, in: text) else { return nil }
                let word = String(text[range])
                let original = placeholders[word]
                let resolved = original
                    .flatMap { $0.split(whereSeparator: \.isWhitespace).first }
                    .map(String.init) ?? word
                return WordToken(
                    range: range,
                    lowercased: resolved.lowercased(),
                    isPlaceholder: original != nil
                )
            }
    }

    private static func gap(between first: WordToken, and second: WordToken, in text: String) -> String {
        String(text[first.range.upperBound..<second.range.lowerBound])
    }

    private static func endsSentence(_ gap: String) -> Bool {
        gap.contains { ".!?\n".contains($0) }
    }

    private static func isNumberToken(_ word: String) -> Bool {
        if word.first?.isNumber == true { return true }
        return NumberWords.cardinals[word] != nil
            || NumberWords.zero[word] != nil
            || magnitudeWords.contains(word)
    }

    // MARK: - Placeholder helpers

    private func protecting(
        _ pattern: NSRegularExpression, in text: String, prefix: String
    ) -> ProtectedPunctuation {
        let ranges = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text) }
        return protecting(ranges, in: text, prefix: prefix)
    }

    private func protecting(
        _ ranges: [Range<String.Index>], in text: String, prefix: String
    ) -> ProtectedPunctuation {
        guard !ranges.isEmpty else { return ProtectedPunctuation(text: text, replacements: [:]) }
        var result = text
        var replacements: [String: String] = [:]
        for (index, range) in ranges.reversed().enumerated() {
            let placeholder = "__resonant\(prefix)\(index)__"
            replacements[placeholder] = String(result[range])
            result.replaceSubrange(range, with: placeholder)
        }
        return ProtectedPunctuation(text: result, replacements: replacements)
    }

    // MARK: - Word sets

    private static let magnitudeWords: Set<String> = [
        "hundred", "thousand", "million", "billion", "trillion",
    ]

    /// Spoken units NeMo rewrites to an abbreviation after a number.
    private static let abbreviatedUnitWords: Set<String> = [
        "hour", "hours", "kilometer", "kilometers", "mile", "miles",
        "meter", "meters", "centimeter", "centimeters", "millimeter",
        "millimeters", "kilogram", "kilograms", "gram", "grams", "foot", "feet",
        "liter", "liters", "milliliter", "milliliters", "byte", "bytes",
        "kilobyte", "kilobytes", "megabyte", "megabytes", "gigabyte",
        "gigabytes", "hertz", "kilohertz", "megahertz", "watt", "watts",
        "kilowatt", "kilowatts", "volt", "volts", "hectare", "hectares",
        "kelvin",
    ]

    private static let fractionWords: Set<String> = [
        "half", "halves", "third", "thirds", "quarter", "quarters",
    ]

    /// Words before "one" that make it part of a number ("two point one",
    /// "plus one").
    private static let numericLeaders: Set<String> = [
        "point", "plus", "minus", "times",
    ]

    /// Units and symbols after "one" that make it a quantity even where a
    /// pronoun reading would otherwise win ("the one percent").
    private static let numericFollowers: Set<String> = NumberContext.currencyAnchors.union([
        "percent", "k", "x", "gb", "mb", "tb", "kb", "gig", "gigs", "am", "pm",
    ])

    /// "one or two", "one to five", "one in ten", "one of three".
    private static let rangeWords: Set<String> = [
        "or", "to", "and", "through", "in", "out", "of", "by", "on", "over", "from",
        "point", "times", "plus", "minus",
    ]

    /// Nouns whose following number is a label: "version one", "step one",
    /// "Number one:".
    static let strongLabels: Set<String> = [
        "number", "version", "step", "option", "phase", "part", "chapter",
        "episode", "season", "level", "tier", "round", "stage", "slide",
        "section", "lesson", "module", "item", "page", "question", "exercise",
        "sprint", "milestone", "batch", "iteration", "generation", "gen",
        "cohort", "scenario", "priority", "figure", "table", "row", "column",
        "room", "gate", "floor", "track", "verse", "problem", "ticket", "issue",
    ]

    /// Nouns that only read as labels when the dictation numbers them more
    /// than once: "email one … email two", "week one … week two".
    static let weakLabels: Set<String> = [
        "email", "video", "week", "day", "month", "year", "draft", "post",
        "plan", "team", "group", "test", "case", "call", "meeting",
        "workshop", "session", "unit", "category", "type",
    ]

    private static let determiners: Set<String> = [
        "the", "this", "that", "which", "whichever", "each", "every", "any",
        "no", "another", "some", "only", "just", "my", "your", "his", "her",
        "our", "their", "its", "a",
    ]

    /// Words after "one" that mark an idiom rather than a count.
    private static let idiomFollowers: Set<String> = [
        "more", "last", "final", "another", "other", "way", "thing", "point",
        "side", "hand", "day", "time", "bit", "moment", "sec", "off", "shot",
    ]

    /// Function words that can't be the noun a count "one" quantifies, so
    /// "one" before them is a pronoun: "the first one to everyone", "that
    /// one also", "one if needed".
    private static let functionFollowers: Set<String> = [
        "to", "that", "which", "who", "whom", "whose", "also", "too", "if",
        "is", "was", "isn't", "wasn't", "will", "won't", "would", "can",
        "can't", "could", "should", "might", "must", "has", "had", "have",
        "does", "doesn't", "did", "didn't", "do", "don't", "i", "you", "we",
        "they", "he", "she", "it", "me", "him", "them", "us", "and", "or",
        "but", "for", "in", "on", "at", "with", "from", "here", "there",
        "again", "yet", "as", "so", "because", "since", "then", "than", "now",
        "instead", "either", "already", "still", "just", "really", "though",
        "where", "when", "while", "like", "about", "into", "over", "after",
        "before", "up", "out", "back", "right", "else", "i'm", "you're",
        "we're", "they're", "it's", "that's", "there's", "he's", "she's",
        "being", "been", "are", "were", "be", "by",
    ]

    // MARK: - Patterns

    private static let wordTokenPattern = try! NSRegularExpression(
        pattern: #"[\p{L}\p{N}_'’]+"#,
        options: []
    )

    private static let hyphenatedCardinalPattern: NSRegularExpression = {
        let tens = NumberWords.alternation(NumberWords.tens)
        let ones = NumberWords.alternation(NumberWords.ones)
        return try! NSRegularExpression(
            pattern: "(?<![\\p{L}-])(\(tens))-(\(ones))(?![\\p{L}])",
            options: [.caseInsensitive]
        )
    }()

    private static let perCentPattern: NSRegularExpression = {
        let words = NumberWords.alternation(NumberWords.ones, NumberWords.teens, NumberWords.tens)
        return try! NSRegularExpression(
            pattern: "\\b(\\d[\\d,]*(?:\\.\\d+)?|\(words)|hundred)\\s+per\\s+cent\\b",
            options: [.caseInsensitive]
        )
    }()

    private static let oneIdiomPattern = try! NSRegularExpression(
        pattern: #"(?<![\p{L}-])one\s+(?:to|on|by)\s+one(?![\p{L}-])"#,
        options: [.caseInsensitive]
    )

    private static let forExamplePattern = try! NSRegularExpression(
        pattern: #"\bfor\s+example\b"#,
        options: [.caseInsensitive]
    )

    private static let numberPunctuationPattern: NSRegularExpression = {
        let words = NumberWords.alternation(NumberWords.ones, NumberWords.teens, NumberWords.tens)
        return try! NSRegularExpression(
            pattern: "(?<![\\p{L}-])(\(words)|hundred|thousand|million|billion|percent)([.,!?;:])(?=\\s|$)",
            options: [.caseInsensitive]
        )
    }()
}
