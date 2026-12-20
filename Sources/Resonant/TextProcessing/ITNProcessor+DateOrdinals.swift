import Foundation

/// Spoken date-ordinal normalization and prose ordinal protection.
///
/// Pre-NeMo date normalization converts unambiguous spoken date ordinals
/// ("the fifth of january" → "the 5th of january",
/// "January twenty eighth" → "January 28th",
/// "January the twenty-eighth" → "January the 28th") into shielded numeral
/// placeholders before connector or ordinal passes can split them.
///
/// Prose ordinal protection then shields remaining simple ("first"…"twelfth")
/// and compound ("twenty first", "twenty-eighth", "forty second") ordinals
/// so NeMo neither turns adjectives into "1st" nor splits compound ordinals
/// into half-digitized forms like "20 eighth" or "20 second".
extension ITNProcessor {

    // MARK: - Date ordinals (pre-connector, pre-NeMo)

    private static let monthMaxDays: [String: Int] = [
        "january": 31, "february": 29, "march": 31, "april": 30,
        "may": 31, "june": 30, "july": 31, "august": 31,
        "september": 30, "october": 31, "november": 30, "december": 31,
    ]

    private static let dateOrdinalValues: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5,
        "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10,
        "eleventh": 11, "twelfth": 12, "thirteenth": 13, "fourteenth": 14,
        "fifteenth": 15, "sixteenth": 16, "seventeenth": 17, "eighteenth": 18,
        "nineteenth": 19, "twentieth": 20, "thirtieth": 30,
    ]

    /// Derived from `dateOrdinalValues` (1…9) so compound and date tables share one source of truth.
    private static let dateOrdinalOnesValues: [String: Int] =
        dateOrdinalValues.filter { $0.value <= 9 }

    /// Derived from `dateOrdinalValues` (1…12) for simple prose-ordinal protection.
    private static let protectedSimpleOrdinalValues: [String: Int] =
        dateOrdinalValues.filter { $0.value <= 12 }

    private static let datePrepositions: Set<String> = [
        "on", "in", "by", "until", "till", "from", "to", "before", "after", "for", "since",
        "through", "thru", "of", "between", "and",
    ]

    /// Noun heads that commonly pair with an unhyphenated preceding ordinal
    /// ("first responders", "second graders", "second clips") so phrases like
    /// "In May twenty first responders" aren't misread as "May 21st responders".
    private static let sharedOrdinalNounHeads: Set<String> = [
        "grader", "graders", "grade", "party", "parties", "base", "baseman", "basemen",
        "cousin", "cousins", "class", "place", "edition", "editions", "prize", "prizes",
    ]

    private static let firstOrdinalNounHeads: Set<String> = sharedOrdinalNounHeads.union([
        "responder", "responders", "lady", "ladies", "aid", "timer", "timers",
        "draft", "drafts", "name", "names", "hand",
    ])

    private static let secondOrdinalNounHeads: Set<String> = sharedOrdinalNounHeads.union([
        "chance", "chances", "thought", "thoughts", "opinion", "opinions", "hand",
        "clip", "clips", "video", "videos", "ad", "ads", "spot", "spots",
        "delay", "delays", "pause", "pauses", "timeout", "timeouts", "break", "breaks",
        "interval", "intervals", "burst", "bursts", "window", "windows", "timer", "timers",
        "reel", "reels", "short", "shorts", "segment", "segments", "take", "takes",
        "buffer", "buffers", "script", "scripts", "recording", "recordings", "audio",
        "pitch", "pitches", "intro", "intros", "outro", "outros", "preview", "previews",
        "teaser", "teasers", "rule",
    ])

    private static let compoundOrdinalAlternation: String = {
        let tens = NumberWords.alternation(NumberWords.tens)
        let ones = NumberWords.alternation(dateOrdinalOnesValues)
        return "(?:\(tens))(?:[ \\t]+|-)(?:\(ones))"
    }()

    private static let monthAlternation: String =
        monthMaxDays.keys.sorted { $0.count > $1.count }.joined(separator: "|")

    private static let dateOrdinalOfMonthPattern: NSRegularExpression = {
        let simple = NumberWords.alternation(dateOrdinalValues)
        return compileRegex(
            "(?<![\\p{L}\\p{N}-])(\(compoundOrdinalAlternation)|\(simple))[ \\t]+of[ \\t]+(\(monthAlternation))(?![\\p{L}\\p{N}-])"
        )
    }()

    private static let monthCompoundDateOrdinalPattern: NSRegularExpression = compileRegex(
        "(?<![\\p{L}\\p{N}-])(\(monthAlternation))([ \\t]+the)?[ \\t]+(\(compoundOrdinalAlternation))(?![\\p{L}\\p{N}-])"
    )

    private static let ordinalProtectionPattern: NSRegularExpression = {
        let tens = NumberWords.alternation(NumberWords.tens)
        let ones = NumberWords.alternation(dateOrdinalOnesValues)
        let simple = NumberWords.alternation(protectedSimpleOrdinalValues)
        return compileRegex("\\b(?:(\(tens))([ \\t]+|-)(\(ones))|(\(simple)))\\b")
    }()

    private static let leadingOnesOrdinalPattern: NSRegularExpression = {
        let ones = NumberWords.alternation(dateOrdinalOnesValues)
        return compileRegex("(?:[ \\t]+|-)(?:\(ones))\\b")
    }()

    private static let followingOfMonthPattern: NSRegularExpression = compileRegex(
        "[ \\t]+of[ \\t]+(?:\(monthAlternation))(?![\\p{L}\\p{N}-])"
    )

    /// Converts spoken date ordinals into shielded numeral placeholders:
    /// - "the fifth of january" → "the 5th of january"
    /// - "twenty third of march" → "23rd of march"
    /// - "January twenty eighth" → "January 28th"
    /// - "January the twenty-eighth" → "January the 28th"
    ///
    /// Simple month-then-ordinal dates ("january fifth") stay on NeMo's
    /// existing path ("january 5"), impossible calendar days
    /// ("February thirty first", "thirty second of march") are skipped, and
    /// unhyphenated month + count + ordinal-noun phrases ("In May twenty first
    /// responders") stay untouched.
    func normalizingDateOrdinals(in text: String) -> ProtectedPunctuation {
        var result = text
        var replacements: [String: String] = [:]

        applyDateOrdinalPattern(
            Self.dateOrdinalOfMonthPattern,
            ordinalGroup: 1,
            monthGroup: 2,
            articleGroup: nil,
            to: &result,
            replacements: &replacements
        )
        applyDateOrdinalPattern(
            Self.monthCompoundDateOrdinalPattern,
            ordinalGroup: 3,
            monthGroup: 1,
            articleGroup: 2,
            to: &result,
            replacements: &replacements
        )

        return ProtectedPunctuation(text: result, replacements: replacements)
    }

    /// Prevents NeMo from turning prose ordinals ("first", "twenty first",
    /// "twenty second") into "1st", "20 first", or "20 second".
    /// Skips simple ordinals that directly follow a month name ("january fifth").
    func protectingOrdinalWords(in text: String) -> ProtectedPunctuation {
        var result = text
        var replacements: [String: String] = [:]
        let matches = Self.ordinalProtectionPattern.matches(
            in: result, range: NSRange(result.startIndex..., in: result)
        ).reversed()

        for match in matches {
            if match.range(at: 1).location != NSNotFound {
                guard let fullRange = Range(match.range, in: result),
                      let tensRange = Range(match.range(at: 1), in: result),
                      let separatorRange = Range(match.range(at: 2), in: result),
                      let onesRange = Range(match.range(at: 3), in: result) else { continue }

                if result[separatorRange] == "-" {
                    let placeholder = "__resonantord\(replacements.count)__"
                    replacements[placeholder] = String(result[fullRange])
                    result.replaceSubrange(fullRange, with: placeholder)
                } else {
                    // Shield each word separately so downstream shields still see
                    // the leading tens word after "a"/"and" and the trailing ordinal
                    // before prose "one" ("the twenty first one is ready").
                    let onesPlaceholder = "__resonantord\(replacements.count)__"
                    replacements[onesPlaceholder] = String(result[onesRange])
                    result.replaceSubrange(onesRange, with: onesPlaceholder)

                    let tensPlaceholder = "__resonantord\(replacements.count)__"
                    replacements[tensPlaceholder] = String(result[tensRange])
                    result.replaceSubrange(tensRange, with: tensPlaceholder)
                }
                continue
            }

            guard let range = Range(match.range, in: result) else { continue }
            if Self.isPrecededByDateMonth(before: range.lowerBound, in: result) {
                continue
            }

            let placeholder = "__resonantord\(replacements.count)__"
            replacements[placeholder] = String(result[range])
            result.replaceSubrange(range, with: placeholder)
        }

        return ProtectedPunctuation(text: result, replacements: replacements)
    }

    /// True when `phrase` ends in a tens word ("twenty"…"ninety") and the text
    /// immediately following `upperBound` continues into an ones-ordinal
    /// ("first"…"ninth"), as in "between twenty and twenty first" or
    /// "Make two twenty second clips".
    func compoundOrdinalFollowsTens(
        endingWith phrase: String,
        at upperBound: String.Index,
        in text: String
    ) -> Bool {
        guard let lastWord = phrase.split(whereSeparator: { $0.isWhitespace || $0 == "-" }).last,
              NumberWords.tens[lastWord.lowercased()] != nil else {
            return false
        }
        let tailRange = NSRange(upperBound..<text.endIndex, in: text)
        return Self.leadingOnesOrdinalPattern.firstMatch(
            in: text, options: [.anchored], range: tailRange
        ) != nil
    }

    /// True when an ordinal match in `text` is part of a calendar date
    /// ("January 24th", "January the 24th", "5th of January") so automatic list
    /// formatting does not split date sentences into numbered items.
    static func isCalendarDateOrdinal(_ nsRange: NSRange, in text: String) -> Bool {
        guard let range = Range(nsRange, in: text) else { return false }
        let isNumericOrdinal = text[range].first?.isNumber == true
        if isPrecededByDateMonth(before: range.lowerBound, in: text, allowLowercaseMay: isNumericOrdinal) {
            return true
        }
        if let previous = precedingHorizontalWord(before: range.lowerBound, in: text),
           previous.word.lowercased() == "the",
           isPrecededByDateMonth(before: previous.range.lowerBound, in: text, allowLowercaseMay: isNumericOrdinal) {
            return true
        }
        let tailRange = NSRange(range.upperBound..<text.endIndex, in: text)
        return followingOfMonthPattern.firstMatch(
            in: text, options: [.anchored], range: tailRange
        ) != nil
    }

    // MARK: - Helpers

    private func applyDateOrdinalPattern(
        _ pattern: NSRegularExpression,
        ordinalGroup: Int,
        monthGroup: Int,
        articleGroup: Int?,
        to result: inout String,
        replacements: inout [String: String]
    ) {
        let matches = pattern.matches(
            in: result, range: NSRange(result.startIndex..., in: result)
        ).reversed()

        for match in matches {
            guard let ordinalRange = Range(match.range(at: ordinalGroup), in: result),
                  let monthRange = Range(match.range(at: monthGroup), in: result) else { continue }
            let ordinalText = String(result[ordinalRange]).lowercased()
            let monthText = String(result[monthRange]).lowercased()
            guard let day = Self.dateOrdinalDay(from: ordinalText),
                  let maxDay = Self.monthMaxDays[monthText],
                  day <= maxDay else { continue }

            let hasArticle = articleGroup.map { match.range(at: $0).location != NSNotFound } ?? false
            if articleGroup != nil, !hasArticle, !ordinalText.contains("-"),
               Self.isBlockedOrdinalNounPhrase(
                   ordinalText: ordinalText, after: ordinalRange.upperBound, in: result
               ) {
                continue
            }

            let placeholder = "__resonantdateord\(replacements.count)__"
            replacements[placeholder] = Self.ordinalNumeral(day)
            result.replaceSubrange(ordinalRange, with: placeholder)
        }
    }

    private static func isBlockedOrdinalNounPhrase(
        ordinalText: String,
        after upperBound: String.Index,
        in text: String
    ) -> Bool {
        guard let trailingOrdinal = ordinalText.split(whereSeparator: { $0 == " " || $0 == "\t" }).last,
              let nextWord = followingHorizontalWord(after: upperBound, in: text)?.lowercased() else {
            return false
        }
        switch trailingOrdinal {
        case "first": return firstOrdinalNounHeads.contains(nextWord)
        case "second": return secondOrdinalNounHeads.contains(nextWord)
        default: return sharedOrdinalNounHeads.contains(nextWord)
        }
    }

    private static func isPrecededByDateMonth(
        before index: String.Index,
        in text: String,
        allowLowercaseMay: Bool = false
    ) -> Bool {
        guard let previous = precedingHorizontalWord(before: index, in: text) else {
            return false
        }
        let lowered = previous.word.lowercased()
        guard monthMaxDays[lowered] != nil else { return false }
        if lowered == "may" {
            if allowLowercaseMay || previous.word.first?.isUppercase == true {
                return true
            }
            guard let earlier = precedingHorizontalWord(before: previous.range.lowerBound, in: text) else {
                return false
            }
            return datePrepositions.contains(earlier.word.lowercased())
        }
        return true
    }

    private static func precedingHorizontalWord(
        before index: String.Index,
        in text: String
    ) -> (word: String, range: Range<String.Index>)? {
        var end = index
        while end > text.startIndex {
            let prev = text.index(before: end)
            if text[prev] == " " || text[prev] == "\t" {
                end = prev
            } else {
                break
            }
        }
        guard end < index else { return nil }
        var start = end
        while start > text.startIndex {
            let prev = text.index(before: start)
            if text[prev].isLetter || text[prev].isNumber || text[prev] == "-" {
                start = prev
            } else {
                break
            }
        }
        guard start < end else { return nil }
        return (String(text[start..<end]), start..<end)
    }

    private static func followingHorizontalWord(
        after index: String.Index,
        in text: String
    ) -> String? {
        var start = index
        while start < text.endIndex && (text[start] == " " || text[start] == "\t") {
            start = text.index(after: start)
        }
        guard start > index else { return nil }
        var end = start
        while end < text.endIndex && text[end].isLetter {
            end = text.index(after: end)
        }
        guard end > start else { return nil }
        return String(text[start..<end])
    }

    private static func dateOrdinalDay(from text: String) -> Int? {
        if let simple = dateOrdinalValues[text] { return simple }
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "-" }).map(String.init)
        guard parts.count == 2,
              let ones = dateOrdinalOnesValues[parts[1]] else { return nil }
        switch parts[0] {
        case "twenty": return 20 + ones
        case "thirty": return ones == 1 ? 31 : nil
        default: return nil
        }
    }

    private static func ordinalNumeral(_ value: Int) -> String {
        let suffix: String
        switch value % 100 {
        case 11, 12, 13: suffix = "th"
        default:
            switch value % 10 {
            case 1: suffix = "st"
            case 2: suffix = "nd"
            case 3: suffix = "rd"
            default: suffix = "th"
            }
        }
        return "\(value)\(suffix)"
    }

    private static func compileRegex(
        _ pattern: String,
        options: NSRegularExpression.Options = [.caseInsensitive]
    ) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            preconditionFailure("Invalid regex pattern: \(pattern): \(error)")
        }
    }
}
