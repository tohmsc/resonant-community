import Foundation

/// Pure helpers for Selection Transform:
/// - Command-safe transcript extraction (avoids dictation layout/ITN mutating commands)
/// - Bounded surrounding context extraction from the focused field
/// - Homophone and phonetic target matching against `selectedText`
/// - Zero-latency deterministic local fast-paths
enum SelectionTransformSupport {

    struct SurroundingContext: Equatable, Sendable {
        let before: String?
        let after: String?
    }

    struct FastPathResult: Equatable, Sendable {
        let text: String
        let kind: String
    }

    private static let specialTokenPattern = try! NSRegularExpression(
        pattern: #"<\|[^|]+\|>"#
    )

    private static let fillerRemover = FillerRemover()

    // MARK: - Selection text eligibility

    /// True when `selectedText` contains at least one visible non-attachment
    /// character (not solely whitespace, control, Unicode format/zero-width,
    /// or `U+FFFC` object-replacement attachment placeholders).
    static func hasTransformableSelectedText(_ selectedText: String) -> Bool {
        selectedText.unicodeScalars.contains { scalar in
            !isNonTransformableSelectionScalar(scalar)
        }
    }

    static func normalizedTransformableSelectedText(_ selectedText: String?) -> String? {
        guard let selectedText else { return nil }
        let trimmed = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, hasTransformableSelectedText(trimmed) else { return nil }
        return trimmed
    }

    /// Removes `U+FFFC` object-replacement placeholders without leaving doubled
    /// horizontal spaces behind (e.g. `"Hello \u{FFFC} world"` and
    /// `"Hello \u{FFFC} \u{FFFC} world"` -> `"Hello world"`).
    static func strippingAttachmentPlaceholders(_ text: String) -> String {
        guard text.contains("\u{FFFC}") else { return text }
        return text
            .replacingOccurrences(of: "[ \\t]+(?:\u{FFFC}+[ \\t]+)+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\u{FFFC}", with: "")
    }

    private static func isNonTransformableSelectionScalar(_ scalar: UnicodeScalar) -> Bool {
        if scalar.value == 0xFFFC || scalar.value == 0x2800 { return true }
        if scalar.properties.isDefaultIgnorableCodePoint || scalar.properties.isNoncharacterCodePoint {
            return true
        }
        if CharacterSet.whitespacesAndNewlines.contains(scalar) { return true }
        if CharacterSet.controlCharacters.contains(scalar) { return true }
        let category = scalar.properties.generalCategory
        return category == .format
            || category == .control
            || category == .spaceSeparator
            || category == .lineSeparator
            || category == .paragraphSeparator
    }

    // MARK: - Command-safe transcript

    /// Extracts a command-safe transcript from raw ASR text so spoken layout
    /// directives ("make bullet point", "add new paragraph") and ITN rewrites
    /// ("for" -> "4") do not corrupt transform instructions before intent
    /// detection or LLM execution.
    static func commandSafeTranscript(rawTranscript: String, fallbackProcessed: String) -> String {
        let rawTrimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTrimmed = fallbackProcessed.trimmingCharacters(in: .whitespacesAndNewlines)
        let seed = rawTrimmed.isEmpty ? fallbackTrimmed : rawTrimmed
        guard !seed.isEmpty else { return "" }

        var working = specialTokenPattern.stringByReplacingMatches(
            in: seed,
            range: NSRange(seed.startIndex..., in: seed),
            withTemplate: ""
        )
        working = working
            .replacingOccurrences(of: #"[^\S\n]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        working = fillerRemover.process(
            working,
            removeFillersEnabled: true,
            removeFalseStartsEnabled: true
        )

        working = working
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^[,;:\s]+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return working.isEmpty ? fallbackTrimmed : working
    }

    // MARK: - Surrounding context

    static func surroundingContext(
        focusedFieldContent: String?,
        selectedText: String,
        selectedRange: SelectionRange?,
        maxContextCharacters: Int = 250
    ) -> SurroundingContext {
        guard let field = focusedFieldContent,
              !field.isEmpty,
              maxContextCharacters > 0 else {
            return SurroundingContext(before: nil, after: nil)
        }

        let trimmedSelection = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSelection.isEmpty else {
            return SurroundingContext(before: nil, after: nil)
        }

        if let selectedRange,
           selectedRange.location >= 0,
           selectedRange.length > 0 {
            let nsField = field as NSString
            if selectedRange.location + selectedRange.length <= nsField.length,
               let swiftRange = Range(NSRange(location: selectedRange.location, length: selectedRange.length), in: field) {
                let candidate = String(field[swiftRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate == trimmedSelection {
                    return sliceSurroundingContext(
                        in: field,
                        range: swiftRange,
                        maxContextCharacters: maxContextCharacters
                    )
                }
            }
        }

        // Fallback when selectedRange is unavailable or truncated: only slice if
        // selectedText appears exactly once in the focused field.
        if let firstRange = field.range(of: selectedText) {
            if field.range(of: selectedText, range: firstRange.upperBound..<field.endIndex) == nil {
                return sliceSurroundingContext(
                    in: field,
                    range: firstRange,
                    maxContextCharacters: maxContextCharacters
                )
            }
            return SurroundingContext(before: nil, after: nil)
        }

        if let trimmedRange = field.range(of: trimmedSelection) {
            if field.range(of: trimmedSelection, range: trimmedRange.upperBound..<field.endIndex) == nil {
                return sliceSurroundingContext(
                    in: field,
                    range: trimmedRange,
                    maxContextCharacters: maxContextCharacters
                )
            }
        }

        return SurroundingContext(before: nil, after: nil)
    }

    private static func sliceSurroundingContext(
        in field: String,
        range: Range<String.Index>,
        maxContextCharacters: Int
    ) -> SurroundingContext {
        let rawBefore = String(field[..<range.lowerBound].suffix(maxContextCharacters))
        let rawAfter = String(field[range.upperBound...].prefix(maxContextCharacters))
        let before = rawBefore.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : rawBefore
        let after = rawAfter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : rawAfter
        return SurroundingContext(before: before, after: after)
    }

    // MARK: - Homophone & phonetic target matching

    private static let homophoneGroups: [[String]] = [
        ["hi", "high"],
        ["dear", "deer"],
        ["to", "too", "two"],
        ["for", "four", "4"],
        ["there", "their", "they're"],
        ["your", "you're"],
        ["its", "it's"],
        ["no", "know"],
        ["by", "buy", "bye"],
        ["write", "right"],
        ["here", "hear"],
        ["new", "knew"],
        ["one", "won", "1"],
        ["be", "bee"],
        ["see", "sea"],
        ["hour", "our"],
        ["week", "weak"],
        ["mail", "male"],
        ["sent", "cent", "scent"],
        ["meet", "meat"],
        ["wait", "weight"],
        ["peace", "piece"],
        ["weather", "whether"],
        ["through", "threw"],
        ["plain", "plane"],
        ["principal", "principle"],
        ["stationary", "stationery"],
        ["compliment", "complement"],
        ["then", "than"],
        ["affect", "effect"],
        ["accept", "except"],
        ["loose", "lose"],
        ["sie", "see"],
        ["du", "do"],
    ]

    private static let homophoneLookup: [String: Set<String>] = {
        var map: [String: Set<String>] = [:]
        for group in homophoneGroups {
            let normalized = Set(group.map { normalizedTokenKey($0) })
            for member in normalized {
                map[member, default: []].formUnion(normalized)
            }
        }
        return map
    }()

    static func findPhoneticTargetRange(for target: String, in selectedText: String) -> Range<String.Index>? {
        findAllPhoneticTargetRanges(for: target, in: selectedText).first
    }

    static func findAllPhoneticTargetRanges(for target: String, in selectedText: String) -> [Range<String.Index>] {
        let cleanedTarget = target
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedTarget.isEmpty, !selectedText.isEmpty else { return [] }

        // 1. Exact whole-word / whole-phrase match (case + diacritic insensitive)
        let exactRanges = findExactBoundedRanges(for: cleanedTarget, in: selectedText)
        if !exactRanges.isEmpty {
            return exactRanges
        }

        // Phonetic and homophone fallbacks apply only to single-word targets.
        let isSingleWord = cleanedTarget.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        guard isSingleWord else { return [] }

        let targetKey = normalizedTokenKey(cleanedTarget)
        guard !targetKey.isEmpty else { return [] }

        let wordTokens = extractWordTokens(in: selectedText)
        guard !wordTokens.isEmpty else { return [] }

        // 2. Curated homophone sets on whole-word boundaries
        if let homophones = homophoneLookup[targetKey] {
            let homophoneRanges = wordTokens.compactMap { token -> Range<String.Index>? in
                homophones.contains(token.normalized) ? token.range : nil
            }
            if !homophoneRanges.isEmpty {
                return homophoneRanges
            }
        }

        // 3. Light phonetic fallback for single alphabetic words (len >= 4):
        // same initial letter + identical Soundex + Levenshtein <= 1.
        guard targetKey.count >= 4, isASCIIAlphabetic(targetKey),
              let targetFirst = targetKey.first,
              let targetSoundex = soundexCode(for: targetKey) else {
            return []
        }

        return wordTokens.compactMap { token -> Range<String.Index>? in
            guard token.normalized.count >= 4,
                  isASCIIAlphabetic(token.normalized),
                  token.normalized.first == targetFirst,
                  soundexCode(for: token.normalized) == targetSoundex,
                  levenshteinDistance(token.normalized, targetKey) <= 1 else {
                return nil
            }
            return token.range
        }
    }

    private struct TokenMatch {
        let normalized: String
        let range: Range<String.Index>
    }

    private static func extractWordTokens(in text: String) -> [TokenMatch] {
        // Matches word tokens including internal apostrophes or hyphens (e.g. "they're", "follow-up", "4")
        let pattern = #"[\p{L}\p{N}]+(?:['’\-][\p{L}\p{N}]+)*"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsText = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: nsText.length)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let raw = String(text[range])
            return TokenMatch(normalized: normalizedTokenKey(raw), range: range)
        }
    }

    private static func findExactBoundedRanges(for target: String, in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var searchStart = text.startIndex
        let startsWithWord = target.first.map(isWordChar) ?? false
        let endsWithWord = target.last.map(isWordChar) ?? false

        while searchStart < text.endIndex,
              let matchRange = text.range(
                  of: target,
                  options: [.caseInsensitive, .diacriticInsensitive],
                  range: searchStart..<text.endIndex
              ) {
            let validStart: Bool = {
                guard startsWithWord, matchRange.lowerBound > text.startIndex else { return true }
                let prev = text[text.index(before: matchRange.lowerBound)]
                return !isWordChar(prev)
            }()
            let validEnd: Bool = {
                guard endsWithWord, matchRange.upperBound < text.endIndex else { return true }
                let next = text[matchRange.upperBound]
                return !isWordChar(next)
            }()

            if validStart && validEnd {
                ranges.append(matchRange)
                searchStart = matchRange.upperBound
            } else {
                searchStart = text.index(after: matchRange.lowerBound)
            }
        }
        return ranges
    }

    private static func normalizedTokenKey(_ token: String) -> String {
        token
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
    }

    private static func isWordChar(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "'" || character == "\u{2019}"
    }

    private static func isASCIIAlphabetic(_ string: String) -> Bool {
        !string.isEmpty && string.unicodeScalars.allSatisfy {
            ($0.value >= 97 && $0.value <= 122)
        }
    }

    private static func soundexCode(for word: String) -> String? {
        let scalars = Array(word.lowercased().unicodeScalars)
        guard let first = scalars.first, first.value >= 97, first.value <= 122 else { return nil }

        func code(for scalar: UnicodeScalar) -> Character? {
            switch scalar.value {
            case 98, 102, 112, 118: return "1" // b, f, p, v
            case 99, 103, 106, 107, 113, 115, 120, 122: return "2" // c, g, j, k, q, s, x, z
            case 100, 116: return "3" // d, t
            case 108: return "4" // l
            case 109, 110: return "5" // m, n
            case 114: return "6" // r
            default: return nil
            }
        }

        var result = String(Character(first)).uppercased()
        var previousCode = code(for: first)

        for scalar in scalars.dropFirst() {
            // h and w do not reset duplicate separation in standard Soundex
            if scalar.value == 104 || scalar.value == 119 {
                continue
            }
            let currentCode = code(for: scalar)
            if let currentCode, currentCode != previousCode {
                result.append(currentCode)
                if result.count == 4 { break }
            }
            previousCode = currentCode
        }

        while result.count < 4 {
            result.append("0")
        }
        return result
    }

    private static func levenshteinDistance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs.unicodeScalars)
        let b = Array(rhs.unicodeScalars)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }

        var previousRow = Array(0...b.count)
        for (i, ca) in a.enumerated() {
            var currentRow = [i + 1]
            currentRow.reserveCapacity(b.count + 1)
            for (j, cb) in b.enumerated() {
                let cost = ca == cb ? 0 : 1
                let insertion = currentRow[j] + 1
                let deletion = previousRow[j + 1] + 1
                let substitution = previousRow[j] + cost
                currentRow.append(min(insertion, deletion, substitution))
            }
            previousRow = currentRow
        }
        return previousRow[b.count]
    }

    // MARK: - Deterministic local fast-paths

    private static let uppercaseCommandRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:make|turn|put|convert)\s+(?:(?:this|it|that|them|everything|the\s+(?:text|selection|selected\s+text))\s+)?(?:(?:into|in|to)\s+)?)?(?:all\s+caps|uppercase)$"#,
        options: [.caseInsensitive]
    )

    private static let lowercaseCommandRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:make|turn|put|convert)\s+(?:(?:this|it|that|them|everything|the\s+(?:text|selection|selected\s+text))\s+)?(?:(?:into|in|to)\s+)?)?(?:all\s+)?lowercase(?:\s+(?:this|it|everything))?$"#,
        options: [.caseInsensitive]
    )

    private static let titleCaseCommandRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:make|turn|put|convert)\s+(?:(?:this|it|that|them|everything|the\s+(?:text|selection|selected\s+text))\s+)?(?:(?:into|in|to)\s+)?)?title[\s-]?case$"#,
        options: [.caseInsensitive]
    )

    private static let removeDashesCommandRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:remove|delete|drop|strip)\s+(?:all\s+(?:the\s+|of\s+the\s+)?)?(?:em|en)?[\s-]?dash(?:es)?|no\s+(?:em|en)?[\s-]?dash(?:es)?)$"#,
        options: [.caseInsensitive]
    )

    private static let removeEmDashesOnlyRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:remove|delete|drop|strip)\s+(?:all\s+(?:the\s+|of\s+the\s+)?)?em[\s-]?dash(?:es)?|no\s+em[\s-]?dash(?:es)?)$"#,
        options: [.caseInsensitive]
    )

    private static let removeEnDashesOnlyRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:remove|delete|drop|strip)\s+(?:all\s+(?:the\s+|of\s+the\s+)?)?en[\s-]?dash(?:es)?|no\s+en[\s-]?dash(?:es)?)$"#,
        options: [.caseInsensitive]
    )

    private static let removeEmojisCommandRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:remove|delete|drop|strip)\s+(?:all\s+(?:the\s+|of\s+the\s+)?)?emojis?|no\s+emojis?)$"#,
        options: [.caseInsensitive]
    )

    private static let sortLinesCommandRegex = try! NSRegularExpression(
        pattern: #"^(?:sort(?:\s+(?:this|it|these|them|the\s+(?:list|lines|items)))?\s+alphabetically|alphabeti[sz]e(?:\s+(?:this|it|these|them|the\s+(?:list|lines|items)))?)$"#,
        options: [.caseInsensitive]
    )

    private static let bulletListCommandRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:make|turn|put|convert|format|reformat)\s+(?:(?:this|it|that|them|these|everything|the\s+(?:text|selection|selected\s+text|lines|items|list))\s+)?(?:(?:into|in|as|to)\s+)?(?:a\s+)?)?(?:bullet(?:ed)?\s*(?:points?|list)|bullets?|bulletize)(?:\s+(?:this|it|them))?$"#,
        options: [.caseInsensitive]
    )

    private static let numberedListCommandRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:(?:make|turn|put|convert|format|reformat)\s+(?:(?:this|it|that|them|these|everything|the\s+(?:text|selection|selected\s+text|lines|items|list))\s+)?(?:(?:into|in|as|to)\s+)?(?:a\s+)?)?numbered\s*(?:list|points?)|(?:make|turn|put|convert|format|reformat)\s+(?:this|it|that|them|these|everything|the\s+(?:text|selection|selected\s+text|lines|items|list))\s+numbered|number\s+(?:this(?:\s+list)?|these|them|it|the\s+(?:lines|items|list)))$"#,
        options: [.caseInsensitive]
    )

    private static let unbulletCommandRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:remove|strip|drop|delete|clear)\s+(?:all\s+(?:the\s+|of\s+the\s+)?)?(?:bullet(?:\s*points?)?|bullets?|numbering|list\s+markers?)|unbullet(?:\s+(?:this|it|these|them|the\s+(?:text|selection|list)))?)$"#,
        options: [.caseInsensitive]
    )

    private static let joinLinesCommandRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:remove|strip|drop|delete)\s+(?:all\s+(?:the\s+|of\s+the\s+)?)?line\s+breaks?|(?:join|combine|merge)\s+(?:these\s+|the\s+|all\s+(?:the\s+)?)?lines)$"#,
        options: [.caseInsensitive]
    )

    private static let oneParagraphCommandRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:make|turn|put|convert|format|reformat|join|combine|merge)\s+(?:(?:this|it|that|them|these|everything|the\s+(?:text|selection|selected\s+text|lines|items|list))\s+)?(?:(?:into|in|as|to)\s+)?(?:(?:one|a\s+single|a)\s+)?paragraph|(?:one|a\s+single)\s+paragraph)$"#,
        options: [.caseInsensitive]
    )

    private static let listMarkerRegex = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:[-*•◦▪]|\d+[.)])[ \t]+"#
    )

    private static let chainedCommandMarkerRegex = try! NSRegularExpression(
        pattern: #"(?:;|\s+(?:and|then|also|but)\s+)"#,
        options: [.caseInsensitive]
    )

    private static let substitutionInsteadLeadRegex = try! NSRegularExpression(
        pattern: #"^(?:change|replace|swap|switch)\s+(?:(?:it|this|that)\s+)?instead\s+of\s+["“']?(.{1,40}?)["”']?[\s,]+(?:to|with|for|into|say|use|write)\s+["“']?(.{1,40}?)["”']?$"#,
        options: [.caseInsensitive]
    )

    private static let substitutionDirectRegex = try! NSRegularExpression(
        pattern: #"^(?:change|replace|swap|switch|rename)\s+(?:the\s+word\s+|the\s+name\s+)?["“']?(.{1,40}?)["”']?[\s,]+(?:to|with|for|into)\s+["“']?(.{1,40}?)["”']?$"#,
        options: [.caseInsensitive]
    )

    private static let substitutionInsteadCommaRegex = try! NSRegularExpression(
        pattern: #"^instead\s+of\s+["“']?(.{1,40}?)["”']?\s*,\s*(?:(?:say|use|write|put|to|make\s+it)\s+)?["“']?(.{1,40}?)["”']?$"#,
        options: [.caseInsensitive]
    )

    private static let substitutionInsteadKeywordRegex = try! NSRegularExpression(
        pattern: #"^instead\s+of\s+["“']?(.{1,40}?)["”']?\s+(?:say|use|write|put|to|make\s+it)\s+["“']?(.{1,40}?)["”']?$"#,
        options: [.caseInsensitive]
    )

    private static let substitutionInsteadBareRegex = try! NSRegularExpression(
        pattern: #"^instead\s+of\s+["“']?([^\s,"“'”]+)["”']?\s+["“']?([^\s,"“'”]+)["”']?$"#,
        options: [.caseInsensitive]
    )

    private static let substitutionUseInsteadRegex = try! NSRegularExpression(
        pattern: #"^(?:use|say|write)\s+["“']?(.{1,40}?)["”']?\s+instead\s+of\s+["“']?(.{1,40}?)["”']?$"#,
        options: [.caseInsensitive]
    )

    private static let blockedSubstitutionTargets: Set<String> = [
        "of", "it", "this", "that", "them", "these", "me", "us",
    ]

    private static let minorTitleCaseWords: Set<String> = [
        "a", "an", "and", "as", "at", "but", "by", "for", "from",
        "in", "nor", "of", "on", "or", "per", "the", "to", "via",
    ]

    /// Preserves any outer leading or trailing whitespace captured in `original`
    /// so boundary spaces/newlines on a selection are never clipped on replacement.
    static func preservingBoundaryWhitespace(of original: String, in replacement: String) -> String {
        let trimmedReplacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedReplacement.isEmpty,
              let firstNonWhitespace = original.firstIndex(where: { !$0.isWhitespace }),
              let lastNonWhitespace = original.lastIndex(where: { !$0.isWhitespace }) else {
            return trimmedReplacement.isEmpty ? replacement : trimmedReplacement
        }
        let leading = String(original[..<firstNonWhitespace])
        let trailing = String(original[original.index(after: lastNonWhitespace)...])
        return leading + trimmedReplacement + trailing
    }

    /// True when `command` matches one of the explicit deterministic transform
    /// instructions supported offline so intent routing never drops it to `.ask`.
    static func matchesMechanicalFastPathCommand(
        _ command: String,
        selectedText: String
    ) -> Bool {
        guard hasTransformableSelectedText(selectedText) else {
            return false
        }
        let normalized = normalizeFastPathCommand(command)
        guard !normalized.isEmpty,
              !matches(chainedCommandMarkerRegex, in: normalized) else {
            return false
        }
        let commandRegexes = [
            uppercaseCommandRegex,
            lowercaseCommandRegex,
            titleCaseCommandRegex,
            removeDashesCommandRegex,
            removeEmojisCommandRegex,
            sortLinesCommandRegex,
            bulletListCommandRegex,
            numberedListCommandRegex,
            unbulletCommandRegex,
            joinLinesCommandRegex,
            oneParagraphCommandRegex,
        ]
        if commandRegexes.contains(where: { matches($0, in: normalized) }) {
            return true
        }
        if let (target, _) = parseSingleSubstitution(in: normalized),
           !findAllPhoneticTargetRanges(for: target, in: selectedText).isEmpty {
            return true
        }
        return false
    }

    static func applyLocalFastPath(command: String, selectedText: String) -> FastPathResult? {
        guard hasTransformableSelectedText(selectedText) else {
            return nil
        }
        let selectedText = strippingAttachmentPlaceholders(selectedText)

        let normalized = normalizeFastPathCommand(command)
        guard !normalized.isEmpty else { return nil }

        // Multi-step instructions must fall through to the LLM.
        if matches(chainedCommandMarkerRegex, in: normalized) {
            return nil
        }

        if matches(uppercaseCommandRegex, in: normalized) {
            return FastPathResult(text: selectedText.uppercased(), kind: "case")
        }

        if matches(lowercaseCommandRegex, in: normalized) {
            return FastPathResult(text: selectedText.lowercased(), kind: "case")
        }

        if matches(titleCaseCommandRegex, in: normalized) {
            return FastPathResult(text: titleCased(selectedText), kind: "case")
        }

        if matches(removeDashesCommandRegex, in: normalized) {
            let dashCharacters: String?
            if matches(removeEmDashesOnlyRegex, in: normalized) {
                dashCharacters = selectedText.contains("—") ? "—" : nil
            } else if matches(removeEnDashesOnlyRegex, in: normalized) {
                dashCharacters = selectedText.contains("–") ? "–" : nil
            } else {
                dashCharacters = (selectedText.contains("—") || selectedText.contains("–")) ? "—–" : nil
            }
            if let dashCharacters {
                let cleaned = removingDashes(in: selectedText, characters: dashCharacters)
                if cleaned != selectedText, !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return FastPathResult(text: cleaned, kind: "remove_dashes")
                }
            }
        }

        if matches(removeEmojisCommandRegex, in: normalized),
           containsEmojiCharacter(selectedText) {
            let stripped = removingEmojis(in: selectedText)
            if stripped != selectedText, !stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return FastPathResult(text: stripped, kind: "remove_emojis")
            }
        }

        if matches(sortLinesCommandRegex, in: normalized),
           let sorted = sortingLinesAlphabetically(in: selectedText) {
            return FastPathResult(text: sorted, kind: "sort_lines")
        }

        if matches(bulletListCommandRegex, in: normalized),
           let bulleted = formattingAsList(in: selectedText, numbered: false) {
            return FastPathResult(text: bulleted, kind: "bullet_list")
        }

        if matches(numberedListCommandRegex, in: normalized),
           let numbered = formattingAsList(in: selectedText, numbered: true) {
            return FastPathResult(text: numbered, kind: "numbered_list")
        }

        if matches(unbulletCommandRegex, in: normalized),
           let unbulleted = removingBullets(in: selectedText) {
            return FastPathResult(text: unbulleted, kind: "remove_bullets")
        }

        if matches(joinLinesCommandRegex, in: normalized),
           let joined = joiningIntoParagraph(in: selectedText, requireSentencePunctuationForBullets: false) {
            return FastPathResult(text: joined, kind: "join_paragraph")
        }

        if matches(oneParagraphCommandRegex, in: normalized),
           let paragraph = joiningIntoParagraph(in: selectedText, requireSentencePunctuationForBullets: true) {
            return FastPathResult(text: paragraph, kind: "join_paragraph")
        }

        if let (target, replacement) = parseSingleSubstitution(in: normalized),
           let substituted = applySingleSubstitution(target: target, replacement: replacement, to: selectedText) {
            return FastPathResult(text: substituted, kind: "substitution")
        }

        return nil
    }

    private static func normalizeFastPathCommand(_ raw: String) -> String {
        let collapsed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard !collapsed.isEmpty else { return "" }

        var working = CloudProcessingSupport.strippingSpokenCommandLeadIn(collapsed)
        working = working
            .replacingOccurrences(of: #"(?:,?\s+please)?[.!?;:,\s]+$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #",?\s+please$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return working
    }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func titleCased(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        return lines.map { line in
            titleCasedLine(line)
        }.joined(separator: "\n")
    }

    private static func titleCasedLine(_ line: String) -> String {
        guard let tokenRegex = try? NSRegularExpression(pattern: #"\S+"#) else { return line }
        let nsLine = line as NSString
        let matches = tokenRegex.matches(in: line, range: NSRange(location: 0, length: nsLine.length))
        guard !matches.isEmpty else { return line }

        var result = line
        for (index, match) in matches.enumerated().reversed() {
            guard let swiftRange = Range(match.range, in: result) else { continue }
            let token = String(result[swiftRange])
            let transformed = titleCaseToken(token, isEdgeWord: index == 0 || index == matches.count - 1)
            result.replaceSubrange(swiftRange, with: transformed)
        }
        return result
    }

    private static func titleCaseToken(_ token: String, isEdgeWord: Bool) -> String {
        let parts = token.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count > 1 {
            return parts.enumerated().map { idx, part in
                titleCaseWord(String(part), isEdgeWord: isEdgeWord && (idx == 0 || idx == parts.count - 1))
            }.joined(separator: "-")
        }
        return titleCaseWord(token, isEdgeWord: isEdgeWord)
    }

    private static func titleCaseWord(_ word: String, isEdgeWord: Bool) -> String {
        let scalars = Array(word.unicodeScalars)
        guard let firstLetterIdx = scalars.firstIndex(where: { CharacterSet.letters.contains($0) }),
              let lastLetterIdx = scalars.lastIndex(where: { CharacterSet.letters.contains($0) }) else {
            return word
        }

        let leading = String(String.UnicodeScalarView(scalars[..<firstLetterIdx]))
        let core = String(String.UnicodeScalarView(scalars[firstLetterIdx...lastLetterIdx]))
        let trailing = String(String.UnicodeScalarView(scalars[scalars.index(after: lastLetterIdx)...]))

        let letterCount = core.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        if letterCount >= 2 && core == core.uppercased() && core != core.lowercased() {
            return word
        }

        let loweredCore = core.lowercased()
        if !isEdgeWord && minorTitleCaseWords.contains(loweredCore) {
            return leading + loweredCore + trailing
        }

        guard let firstChar = loweredCore.first else { return word }
        return leading + firstChar.uppercased() + String(loweredCore.dropFirst()) + trailing
    }

    private static func removingDashes(in text: String, characters: String) -> String {
        let escapedChars = characters.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined()
        guard let regex = try? NSRegularExpression(pattern: "[ \\t]*[\(escapedChars)][ \\t]*") else {
            return text
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        var working = text
        for match in matches.reversed() {
            guard let swiftRange = Range(match.range, in: working) else { continue }
            let beforeChar: Character? = swiftRange.lowerBound > working.startIndex
                ? working[working.index(before: swiftRange.lowerBound)]
                : nil
            let afterChar: Character? = swiftRange.upperBound < working.endIndex
                ? working[swiftRange.upperBound]
                : nil

            let replacement: String
            if afterChar == nil || afterChar == "\n" || beforeChar == nil || beforeChar == "\n" {
                replacement = ""
            } else if let beforeChar, ",.;:!?([{".contains(beforeChar) {
                replacement = " "
            } else if let afterChar, ",.;:!?) ]}".contains(afterChar) {
                replacement = ""
            } else {
                replacement = ", "
            }
            working.replaceSubrange(swiftRange, with: replacement)
        }

        let cleanedCore = working
            .replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[ \t]+\n"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"\n[ \t]+"#, with: "\n", options: .regularExpression)
        return preservingBoundaryWhitespace(of: text, in: cleanedCore)
    }

    private static func containsEmojiCharacter(_ text: String) -> Bool {
        text.contains(where: isEmojiCharacter)
    }

    private static func isEmojiCharacter(_ character: Character) -> Bool {
        let scalars = Array(character.unicodeScalars)
        guard !scalars.isEmpty else { return false }
        // Keycap sequences (e.g. "1️⃣", "#️⃣") end with U+20E3.
        if scalars.contains(where: { $0.value == 0x20E3 }) {
            return true
        }
        if scalars.contains(where: { $0.properties.isEmojiPresentation }) {
            return true
        }
        // Text-default symbol + U+FE0F variation selector (e.g. ❤️, ✌️).
        if scalars.contains(where: { $0.properties.isEmoji && !$0.isASCII })
            && scalars.contains(where: { $0.value == 0xFE0F }) {
            return true
        }
        // Single non-ASCII symbol emoji in classic BMP emoji blocks.
        if scalars.count == 1,
           let only = scalars.first,
           !only.isASCII,
           only.properties.isEmoji,
           only.value >= 0x2600 {
            return true
        }
        return false
    }

    private static func removingEmojis(in text: String) -> String {
        let cleanedCore = String(text.filter { !isEmojiCharacter($0) })
            .replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"[ \t]+([,.;:!?])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"[ \t]+\n"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"\n[ \t]+"#, with: "\n", options: .regularExpression)
        return preservingBoundaryWhitespace(of: text, in: cleanedCore)
    }

    private static func sortingLinesAlphabetically(in text: String) -> String? {
        var lines = text.components(separatedBy: "\n")
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeLast()
        }
        while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeFirst()
        }
        guard lines.count >= 2 else { return nil }
        // Multi-paragraph prose with blank lines between items is ambiguous.
        guard lines.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return nil
        }

        // Leave numbered lists to the LLM so numbers stay sequential.
        if let numberedRegex = try? NSRegularExpression(pattern: #"^[ \t]*\d+[.)][ \t]+"#),
           lines.contains(where: { matches(numberedRegex, in: $0) }) {
            return nil
        }

        struct SortableLine {
            let prefix: String
            let body: String
        }

        let bulletRegex = try? NSRegularExpression(pattern: #"^([ \t]*[-*•][ \t]+)(.+)$"#)
        let parsed: [SortableLine] = lines.map { line in
            if let bulletRegex,
               let match = bulletRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let prefixRange = Range(match.range(at: 1), in: line),
               let bodyRange = Range(match.range(at: 2), in: line) {
                return SortableLine(prefix: String(line[prefixRange]), body: String(line[bodyRange]))
            }
            return SortableLine(prefix: "", body: line)
        }

        let sorted = parsed.sorted {
            $0.body.trimmingCharacters(in: .whitespaces)
                .localizedCaseInsensitiveCompare($1.body.trimmingCharacters(in: .whitespaces)) == .orderedAscending
        }
        let joined = sorted.map { $0.prefix + $0.body }.joined(separator: "\n")
        return preservingBoundaryWhitespace(of: text, in: joined)
    }

    private static func parseSingleSubstitution(in command: String) -> (target: String, replacement: String)? {
        func extractPair(_ regex: NSRegularExpression, targetGroup: Int, replacementGroup: Int) -> (String, String)? {
            let ns = command as NSString
            guard let match = regex.firstMatch(in: command, range: NSRange(location: 0, length: ns.length)),
                  match.numberOfRanges > max(targetGroup, replacementGroup),
                  let tRange = Range(match.range(at: targetGroup), in: command),
                  let rRange = Range(match.range(at: replacementGroup), in: command) else {
                return nil
            }
            let target = cleanSubstitutionOperand(String(command[tRange]))
            let replacement = cleanSubstitutionOperand(String(command[rRange]))
            guard !target.isEmpty,
                  !replacement.isEmpty,
                  !blockedSubstitutionTargets.contains(target.lowercased()),
                  target.split(whereSeparator: \.isWhitespace).count <= 3,
                  replacement.split(whereSeparator: \.isWhitespace).count <= 3,
                  target.lowercased() != replacement.lowercased() else {
                return nil
            }
            return (target, replacement)
        }

        if let pair = extractPair(substitutionInsteadLeadRegex, targetGroup: 1, replacementGroup: 2) {
            return pair
        }
        if let pair = extractPair(substitutionDirectRegex, targetGroup: 1, replacementGroup: 2),
           !pair.0.lowercased().contains("instead of") {
            return pair
        }
        if let pair = extractPair(substitutionInsteadCommaRegex, targetGroup: 1, replacementGroup: 2) {
            return pair
        }
        if let pair = extractPair(substitutionInsteadKeywordRegex, targetGroup: 1, replacementGroup: 2) {
            return pair
        }
        if let pair = extractPair(substitutionInsteadBareRegex, targetGroup: 1, replacementGroup: 2) {
            return pair
        }
        if let pair = extractPair(substitutionUseInsteadRegex, targetGroup: 2, replacementGroup: 1) {
            return pair
        }
        return nil
    }

    private static func cleanSubstitutionOperand(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func applySingleSubstitution(
        target: String,
        replacement: String,
        to selectedText: String
    ) -> String? {
        let ranges = findAllPhoneticTargetRanges(for: target, in: selectedText)
        guard !ranges.isEmpty else { return nil }
        let distinctMatches = Set(ranges.map { normalizedTokenKey(String(selectedText[$0])) })
        // Defer to the LLM when a phonetic fallback hits multiple distinct spellings
        // (e.g. both "Too" and "to") instead of corrupting multiple words.
        guard distinctMatches.count == 1 else { return nil }

        var working = selectedText
        for range in ranges.reversed() {
            let matchedSpan = String(working[range])
            let adjusted = mirroringCasing(of: matchedSpan, onto: replacement)
            working.replaceSubrange(range, with: adjusted)
        }
        return working == selectedText ? nil : working
    }

    private static func mirroringCasing(of matchedSpan: String, onto replacement: String) -> String {
        let matchedLetters = matchedSpan.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        if matchedLetters.count >= 2,
           matchedSpan == matchedSpan.uppercased(),
           matchedSpan != matchedSpan.lowercased() {
            return replacement.uppercased()
        }

        if let matchedFirst = matchedSpan.first, matchedFirst.isUppercase,
           let repFirst = replacement.first, repFirst.isLowercase {
            let hasInternalUppercase = replacement.dropFirst().contains(where: \.isUppercase)
            if !hasInternalUppercase {
                return repFirst.uppercased() + String(replacement.dropFirst())
            }
        }

        return replacement
    }

    private static func strippingListMarker(from line: String) -> String {
        let nsLine = line as NSString
        guard let match = listMarkerRegex.firstMatch(
            in: line,
            range: NSRange(location: 0, length: nsLine.length)
        ),
        let swiftRange = Range(match.range, in: line) else {
            return line
        }
        return String(line[swiftRange.upperBound...])
    }

    private struct ExtractedListItem {
        let indent: String
        let body: String
    }

    private struct ExtractedListBlock {
        let leadingBlankPrefix: String
        let items: [ExtractedListItem]
        let trailingSuffix: String
    }

    private static func splittingLeadingHorizontalWhitespace(of line: String) -> (indent: String, remainder: String) {
        let scalars = line.unicodeScalars
        let splitIndex = scalars.firstIndex(where: { !CharacterSet.whitespaces.contains($0) }) ?? scalars.endIndex
        return (
            String(String.UnicodeScalarView(scalars[..<splitIndex])),
            String(String.UnicodeScalarView(scalars[splitIndex...]))
        )
    }

    private static func extractListBlock(from text: String) -> ExtractedListBlock? {
        guard let lastNonWhitespace = text.lastIndex(where: { !$0.isWhitespace }) else {
            return nil
        }
        let trailingSuffix = String(text[text.index(after: lastNonWhitespace)...])
        let rawLines = text.components(separatedBy: "\n")
        guard let firstContentIndex = rawLines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              let lastContentIndex = rawLines.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              firstContentIndex <= lastContentIndex else {
            return nil
        }

        let leadingBlankPrefix = rawLines[..<firstContentIndex]
            .map { $0 + "\n" }
            .joined()
        let contentLines = Array(rawLines[firstContentIndex...lastContentIndex])

        if contentLines.count >= 2 {
            // Blank paragraph breaks suggest multi-paragraph prose rather than one flat list.
            guard contentLines.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
                return nil
            }
            let items = contentLines.map { line -> ExtractedListItem in
                let (indent, withoutIndent) = splittingLeadingHorizontalWhitespace(of: line)
                let body = strippingListMarker(from: withoutIndent).trimmingCharacters(in: .whitespaces)
                return ExtractedListItem(indent: indent, body: body)
            }
            guard items.count >= 2, items.allSatisfy({ !$0.body.isEmpty }) else {
                return nil
            }
            return ExtractedListBlock(
                leadingBlankPrefix: leadingBlankPrefix,
                items: items,
                trailingSuffix: trailingSuffix
            )
        }

        let singleRawLine = contentLines[0]
        let (singleIndent, withoutIndent) = splittingLeadingHorizontalWhitespace(of: singleRawLine)
        let singleLine = strippingListMarker(from: withoutIndent).trimmingCharacters(in: .whitespaces)
        guard !singleLine.isEmpty else { return nil }

        var sentences: [String] = []
        singleLine.enumerateSubstrings(
            in: singleLine.startIndex..<singleLine.endIndex,
            options: .bySentences
        ) { substring, _, _, _ in
            if let trimmed = substring?.trimmingCharacters(in: .whitespacesAndNewlines),
               !trimmed.isEmpty {
                sentences.append(trimmed)
            }
        }
        guard (2...15).contains(sentences.count) else {
            return nil
        }
        return ExtractedListBlock(
            leadingBlankPrefix: leadingBlankPrefix,
            items: sentences.map { ExtractedListItem(indent: singleIndent, body: $0) },
            trailingSuffix: trailingSuffix
        )
    }

    private static func formattingAsList(in text: String, numbered: Bool) -> String? {
        guard let block = extractListBlock(from: text) else {
            return nil
        }
        let formatted = block.items.enumerated().map { index, item in
            let marker = numbered ? "\(index + 1). " : "- "
            return "\(item.indent)\(marker)\(item.body)"
        }.joined(separator: "\n")
        let output = block.leadingBlankPrefix + formatted + block.trailingSuffix
        return output == text ? nil : output
    }

    private static func removingBullets(in text: String) -> String? {
        let result = text
            .components(separatedBy: "\n")
            .map { strippingListMarker(from: $0) }
            .joined(separator: "\n")
        guard result != text,
              !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return result
    }

    private static func joiningIntoParagraph(
        in text: String,
        requireSentencePunctuationForBullets: Bool
    ) -> String? {
        let lines = text.components(separatedBy: "\n")
        let nonEmptyLines = lines
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !nonEmptyLines.isEmpty else { return nil }

        let hadListMarkers = nonEmptyLines.contains { matches(listMarkerRegex, in: $0) }
        guard lines.count >= 2 || hadListMarkers else {
            return nil
        }

        let cleanedItems = nonEmptyLines.map {
            strippingListMarker(from: $0).trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        guard !cleanedItems.isEmpty else { return nil }

        if requireSentencePunctuationForBullets && hadListMarkers && cleanedItems.count >= 2 {
            let punctuation = CharacterSet(charactersIn: ".!?:;")
            let allNonFinalEndWithPunctuation = cleanedItems.dropLast().allSatisfy { item in
                guard let lastScalar = item.unicodeScalars.last else { return false }
                return punctuation.contains(lastScalar)
            }
            if !allNonFinalEndWithPunctuation {
                return nil
            }
        }

        let joined = cleanedItems.joined(separator: " ")
            .replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else { return nil }
        let output = preservingBoundaryWhitespace(of: text, in: joined)
        return output == text ? nil : output
    }
}
