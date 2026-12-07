import Foundation

/// Hard rejects for cleanup output that changes a fact. The coverage gates
/// compare unordered token sets, so "15" → "50" or a dropped "not" passes them
/// in any sentence longer than a few words. A rejection only costs the polish:
/// the caller falls back to the local text.
enum CleanupFactGuard {
    static func rejectionReason(
        original: String,
        result: String,
        forbiddenContextTerms: [String] = []
    ) -> String? {
        if introducesURLOrDomain(original: original, result: result) {
            return "url-inserted"
        }
        if !forbiddenContextTerms.isEmpty,
           introducesUnspokenContextEntity(
               original: original,
               result: result,
               forbiddenContextTerms: forbiddenContextTerms
           ) {
            return "context-entity-inserted"
        }
        if introducesNumber(original: original, result: result) {
            return "number-changed"
        }
        if dropsOnlyNegation(original: original, result: result) {
            return "negation-dropped"
        }
        if splitsName(original: original, result: result) {
            return "name-split"
        }
        return nil
    }

    // MARK: - Names

    /// A name the recognizer got right must not come back as ordinary words.
    /// Cleanup models re-read unfamiliar names as phrases: "Oldendorf" came
    /// back as "Old end or" and "Schlossmacher" as "Sch loss mac her". The
    /// letters stay almost the same, so the coverage gates pass them.
    ///
    /// A name here is a capitalized word of at least five letters, the rest
    /// lowercase, that does not start a sentence or line ("Mr. Name" and
    /// "'Name'" still count; a possessive "'s" is ignored). It is split when
    /// the output has it fewer times than the input (a stutter counts once)
    /// and gains three or four adjacent words, separated only by spaces,
    /// whose letters spell it with at most one letter changed, added or
    /// dropped. Three or more capitalized pieces with every letter kept
    /// re-space a fused name ("Saltlakecity" → "Salt Lake City").
    ///
    /// Two-word splits are not judged: re-spacing a compound or a fused
    /// name ("Everyday" → "every day", "Sanfransisco" → "San Francisco") is
    /// ordinary cleanup, and every split seen in users' history had three or
    /// more pieces. Names at the start of a sentence are not checked either:
    /// their capital may be grammar.
    static func splitsName(original: String, result: String) -> Bool {
        let names = Set(midSentenceNames(in: original))
        guard !names.isEmpty else { return false }
        let originalTokens = wordTokens(in: original)
        let originalWords = originalTokens.map { nameKey($0.text) }
        let originalSpaced = spaced(originalTokens, in: original)
        let pieces = wordTokens(in: result)
        let resultWords = pieces.map { nameKey($0.text) }
        let resultSpaced = spaced(pieces, in: result)

        for name in names {
            // Still there as often as it was said: nothing was split.
            guard mentions(of: name, in: resultWords, spaced: resultSpaced)
                    < mentions(of: name, in: originalWords, spaced: originalSpaced) else { continue }
            let letters = Array(name)
            // Words the speaker said right before and after the name.
            let said = originalWords.indices.filter { originalWords[$0] == name }
            let before = Set(said.map { $0 > 0 ? originalWords[$0 - 1] : nil })
            let after = Set(said.map { $0 + 1 < originalWords.count ? originalWords[$0 + 1] : nil })
            for start in pieces.indices {
                var end = start
                while end + 1 < pieces.count, end - start + 1 < maximumNamePieces {
                    guard resultSpaced[end + 1] else { break }
                    end += 1
                    let window = Array(resultWords[start...end])
                    // The name itself is one of the words: nothing was split.
                    if window.contains(name) { break }
                    let joined = window.joined()
                    // Longer windows only add letters.
                    if joined.count > letters.count + 1 { break }
                    if window.count < minimumNamePieces { continue }
                    guard editDistanceIsAtMostOne(letters, Array(joined)) else { continue }
                    if isRespacing(pieces[start...end], of: name) { continue }
                    // A re-spaced name plus the word the speaker said next to
                    // it ("a New York", "Salt Lake City a").
                    if before.contains(window.first), isRespacing(pieces[(start + 1)...end], of: name) { continue }
                    if after.contains(window.last), isRespacing(pieces[start..<end], of: name) { continue }
                    // A split sits where the name was: it keeps a neighbor.
                    // Elsewhere, a phrase that happens to spell a dropped
                    // name ("do it or" for "Doctor") is not a split.
                    let wordBefore = start > 0 ? resultWords[start - 1] : nil
                    let wordAfter = end + 1 < resultWords.count ? resultWords[end + 1] : nil
                    guard before.contains(wordBefore) || after.contains(wordAfter) else { continue }
                    // The speaker said these words themselves, as often.
                    if count(of: window, in: resultWords, spaced: resultSpaced)
                        <= count(of: window, in: originalWords, spaced: originalSpaced) { continue }
                    return true
                }
            }
        }
        return false
    }

    private static let minimumNameLength = 5
    private static let minimumNamePieces = 3
    private static let maximumNamePieces = 4
    private static let honorifics: Set<String> = ["mr", "mrs", "ms", "dr", "prof", "st"]

    /// Lowercased, without quotes or a possessive "'s". Contractions such
    /// as "she's" keep theirs: "she's in a" must not spell "Sheila".
    private static func nameKey(_ word: String) -> String {
        var key = word.lowercased().replacingOccurrences(of: "’", with: "'")
        key = key.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
        if key.hasSuffix("'s"), !contractions.contains(key) { key.removeLast(2) }
        return key
    }

    private static let contractions: Set<String> = [
        "he's", "she's", "it's", "that's", "there's", "here's", "what's", "who's",
        "where's", "when's", "why's", "how's", "let's",
    ]

    /// Ordinary re-spacing, not a split: two words that spell the name with
    /// at most one letter changed ("New York"), or three or more pieces that
    /// spell it exactly, the first and last capitalized ("Salt Lake City",
    /// "Rio de Janeiro").
    private static func isRespacing(_ span: ArraySlice<(text: String, range: NSRange)>, of name: String) -> Bool {
        let joined = span.map { nameKey($0.text) }.joined()
        if span.count == 2 { return editDistanceIsAtMostOne(Array(name), Array(joined)) }
        guard span.count > 2, joined == name, let first = span.first, let last = span.last else { return false }
        let capitalized = { (text: String) in
            text.drop(while: { $0 == "'" || $0 == "’" }).first?.isUppercase == true
        }
        return capitalized(first.text) && capitalized(last.text)
    }

    /// Whether each token follows the one before it across spaces only, on
    /// the same line. The first token never does.
    private static func spaced(_ tokens: [(text: String, range: NSRange)], in text: String) -> [Bool] {
        let source = text as NSString
        return tokens.indices.map { index in
            guard index > 0 else { return false }
            let gap = source.substring(with: NSRange(
                location: NSMaxRange(tokens[index - 1].range),
                length: tokens[index].range.location - NSMaxRange(tokens[index - 1].range)
            ))
            return !gap.isEmpty && gap.allSatisfy { $0.isWhitespace && !$0.isNewline }
        }
    }

    /// Mentions of a single name. A stutter ("Peter Peter") counts once, so
    /// removing one is not a lost word; a repeat across punctuation
    /// ("to Peter. Peter has") counts twice.
    private static func mentions(of name: String, in words: [String], spaced: [Bool]) -> Int {
        words.indices.filter { index in
            words[index] == name && !(index > 0 && spaced[index] && words[index - 1] == name)
        }.count
    }

    /// Occurrences of `window` in `words` as one spaced phrase, repeated
    /// words kept ("old end. Or" is not "old end or").
    private static func count(of window: [String], in words: [String], spaced: [Bool]) -> Int {
        guard !window.isEmpty, words.count >= window.count else { return 0 }
        return (0...(words.count - window.count)).filter { start in
            Array(words[start..<(start + window.count)]) == window
                && (start + 1..<(start + window.count)).allSatisfy { spaced[$0] }
        }.count
    }

    /// Name keys of capitalized words that cannot owe their capital to a
    /// sentence or line start.
    private static func midSentenceNames(in text: String) -> [String] {
        let tokens = wordTokens(in: text)
        let source = text as NSString
        var names: [String] = []
        for (index, token) in tokens.enumerated() where index > 0 {
            var word = token.text.replacingOccurrences(of: "’", with: "'")
                .trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            if word.hasSuffix("'s") { word.removeLast(2) }
            guard word.count >= minimumNameLength,
                  word.allSatisfy(\.isLetter),
                  word.first?.isUppercase == true,
                  word.dropFirst().allSatisfy(\.isLowercase) else { continue }
            let previous = tokens[index - 1]
            let gap = source.substring(with: NSRange(
                location: NSMaxRange(previous.range),
                length: token.range.location - NSMaxRange(previous.range)
            ))
            let afterHonorific = honorifics.contains(previous.text.lowercased())
                && gap.trimmingCharacters(in: .whitespaces) == "."
            if !afterHonorific, gap.contains(where: { $0.isNewline || ".!?\u{2026}".contains($0) }) { continue }
            names.append(word.lowercased())
        }
        return names
    }

    private static let wordPattern = try! NSRegularExpression(pattern: #"[\p{L}\p{M}\p{N}'’]+"#)

    private static func wordTokens(in text: String) -> [(text: String, range: NSRange)] {
        let source = text as NSString
        return wordPattern.matches(in: text, range: NSRange(location: 0, length: source.length)).map {
            (source.substring(with: $0.range), $0.range)
        }
    }

    private static func editDistanceIsAtMostOne(_ a: [Character], _ b: [Character]) -> Bool {
        guard abs(a.count - b.count) <= 1 else { return false }
        var i = 0, j = 0, edits = 0
        while i < a.count, j < b.count {
            if a[i] == b[j] {
                i += 1; j += 1
                continue
            }
            edits += 1
            if edits > 1 { return false }
            if a.count > b.count { i += 1 } else if b.count > a.count { j += 1 } else { i += 1; j += 1 }
        }
        return edits + (a.count - i) + (b.count - j) <= 1
    }

    // MARK: - Numbers

    /// Compare complete values, allowing only recognized presentation changes.
    /// Spell-out conversion is left to cleanup when there are no input digits;
    /// mixed text keeps digit checks active, so "one box of 15" cannot become 5.
    static func introducesNumber(original: String, result: String) -> Bool {
        let inputValues = numericValues(in: original)
        let outputValues = numericValues(in: result)
        if inputValues.isEmpty, !Set(words(in: original)).isDisjoint(with: numberWords) {
            return false
        }
        return inputValues.sorted() != outputValues.sorted()
    }

    private static func numericValues(in text: String) -> [String] {
        let pattern = #"[0-9]+(?:[.,:/-][0-9]+|[ \u00a0][0-9]{3,4}(?![0-9]))*"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let source = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
            let token = source.substring(with: match.range)
            if token.range(of: #"^[0-9]{1,3}(?:,[0-9]{3})+(?:\.[0-9]+)?$"#,
                           options: .regularExpression) != nil {
                return token.replacingOccurrences(of: ",", with: "")
            }
            // Conventional thousands groups and phone-number groups. Keep
            // decimal points, dates and other separators meaningful.
            if token.range(of: #"^(?:[0-9]{1,3}(?:[ \u00a0][0-9]{3})+|[0-9]{3,4}(?:[ -][0-9]{3,4})+)$"#,
                           options: .regularExpression) != nil {
                return token.filter { $0.isASCII && $0.isNumber }
            }
            return token
        }
    }

    // MARK: - Negation

    /// Fires only when the input negates and the output carries no negative
    /// sense at all. Deduplicated stutters ("I don't, I don't think so") and
    /// rewordings ("not possible" → "impossible") keep one and pass.
    static func dropsOnlyNegation(original: String, result: String) -> Bool {
        guard containsStrictNegation(original) else { return false }
        if containsStrictNegation(result) { return false }
        return Set(words(in: result)).isDisjoint(with: negativeSenseWords)
    }

    private static func containsStrictNegation(_ text: String) -> Bool {
        let tokens = words(in: text)
        return tokens.contains { token in
            strictNegations.contains(token) || token.hasSuffix("n't")
        }
    }

    // MARK: - URLs and Unspoken Context Entities

    private struct NormalizedURLToken {
        let host: String
        let path: String
    }

    private static let urlOrDomainPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(?:https?://|www\.)[^\s<>"')\]\}]+|(?<![@A-Za-z0-9._%+\-])\b(?:[A-Za-z0-9-]*[A-Za-z][A-Za-z0-9-]*\.)+(?:com|org|net|io|ai|app|dev|co|gov|edu|info|biz|me|us|so|be|ee|xyz|tv|fm|gg|uk|de|fr|nl|ch|eu|ca|au|nz|jp|br|es|it|se|no|fi|dk|pl|pt|cz|sg|hk|kr|tw|ly|sh|cc|to|tech|pro|shop|blog|site|store|online|cloud|page|design|news|live|link|wiki)\b(?:/[^\s<>"')\]\}]*)?"#
    )

    static func containsURLOrDomain(_ text: String) -> Bool {
        !extractedURLTokens(in: text).isEmpty
    }

    static func introducesURLOrDomain(original: String, result: String) -> Bool {
        let outputURLs = extractedURLTokens(in: result)
        guard !outputURLs.isEmpty else { return false }

        let inputURLs = extractedURLTokens(in: original)
        let loweredOriginal = original.lowercased()

        for output in outputURLs {
            let matchedInOriginal = inputURLs.contains { input in
                guard input.host == output.host else { return false }
                if output.path.isEmpty { return true }
                return input.path == output.path
            }
            if matchedInOriginal { continue }

            // Allow converting explicit spoken domain phrasing ("example dot com"
            // or "example com") into a bare host, never expanding a host into a path.
            if output.path.isEmpty {
                let spaced = NSRegularExpression.escapedPattern(for: output.host.replacingOccurrences(of: ".", with: " "))
                let dotted = NSRegularExpression.escapedPattern(for: output.host.replacingOccurrences(of: ".", with: " dot "))
                let spokenPattern = #"(?i)(?<![\p{L}\p{M}\p{N}])(?:"# + dotted + "|" + spaced + #")(?![\p{L}\p{M}\p{N}])"#
                if loweredOriginal.range(of: spokenPattern, options: .regularExpression) != nil {
                    continue
                }
            }
            return true
        }
        return false
    }

    private static func extractedURLTokens(in text: String) -> [NormalizedURLToken] {
        let nsText = text as NSString
        let matches = urlOrDomainPattern.matches(
            in: text,
            range: NSRange(location: 0, length: nsText.length)
        )
        let trailingPunct = CharacterSet(charactersIn: ".,;:!?)']}\"")
        var tokens: [NormalizedURLToken] = []
        for match in matches {
            let raw = nsText.substring(with: match.range)
                .trimmingCharacters(in: trailingPunct)
            let loweredRaw = raw.lowercased()
            let hasExplicitSchemeOrWww = loweredRaw.hasPrefix("http://")
                || loweredRaw.hasPrefix("https://")
                || loweredRaw.hasPrefix("www.")
            var normalized = loweredRaw
                .replacingOccurrences(of: #"^https?://"#, with: "", options: .regularExpression)
            if normalized.hasPrefix("www.") {
                normalized = String(normalized.dropFirst(4))
            }
            guard !normalized.isEmpty else { continue }
            let parts = normalized.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            let host = String(parts[0])
            guard host.contains("."), host.contains(where: { $0.isLetter }) else { continue }
            var path = parts.count > 1 ? "/" + String(parts[1]) : ""
            while path.hasSuffix("/") { path.removeLast() }
            // Avoid false positives on missing-space sentence joins like "home.In"
            // where the trailing TLD label starts uppercase without scheme/www/path.
            if !hasExplicitSchemeOrWww && path.isEmpty,
               let rawHost = raw.split(separator: "/", maxSplits: 1).first,
               let lastLabel = rawHost.split(separator: ".").last,
               lastLabel.first?.isUppercase == true {
                continue
            }
            tokens.append(NormalizedURLToken(host: host, path: path))
        }
        return tokens
    }

    static func introducesUnspokenContextEntity(
        original: String,
        result: String,
        forbiddenContextTerms: [String]
    ) -> Bool {
        guard !forbiddenContextTerms.isEmpty else { return false }
        let originalTokens = Set(
            original.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .lowercased()
                .split { !($0.isLetter || $0.isNumber) }
                .map(String.init)
                .filter { $0.count >= 2 }
        )

        for rawTerm in forbiddenContextTerms {
            let term = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
            guard term.count >= 3 else { continue }
            let escaped = NSRegularExpression.escapedPattern(for: term)
            let boundaryPattern = #"(?i)(?<![\p{L}\p{M}\p{N}_])"# + escaped + #"(?![\p{L}\p{M}\p{N}_])"#
            guard result.range(of: boundaryPattern, options: .regularExpression) != nil else {
                continue
            }
            if original.range(of: boundaryPattern, options: .regularExpression) != nil {
                continue
            }

            let termWords = term
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .lowercased()
                .split { !($0.isLetter || $0.isNumber) }
                .map(String.init)
                .filter { $0.count >= 2 }
            guard !termWords.isEmpty else { continue }

            // Allow legitimate spelling corrections of a word the speaker
            // actually said (e.g. "Nick" -> "Nik").
            let allWordsSpokenOrNearSpoken = termWords.allSatisfy { termWord in
                originalTokens.contains { orig in
                    orig == termWord
                        || (termWord.count >= 3 && orig.count >= 3
                            && CorrectionDiffEngine.levenshtein(orig, termWord) <= 2
                            && (CorrectionDiffEngine.phoneticallySimilar(orig, termWord)
                                || CorrectionDiffEngine.levenshtein(orig, termWord) <= 1))
                }
            }
            if !allWordsSpokenOrNearSpoken {
                return true
            }
        }
        return false
    }

    // MARK: - Tokenizing

    private static func words(in text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split { !($0.isLetter || $0 == "'") }
            .map(String.init)
    }

    private static let strictNegations: Set<String> = ["not", "never", "cannot"]

    private static let negativeSenseWords: Set<String> = [
        "no", "none", "nothing", "nobody", "nowhere", "neither", "nor", "without",
        "unable", "impossible", "unlikely", "refuse", "refused", "declined", "against",
    ]

    private static let numberWords: Set<String> = [
        "zero", "oh", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
        "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy",
        "eighty", "ninety", "hundred", "thousand", "million", "billion", "half", "quarter",
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth",
        "tenth", "dozen", "couple", "double", "triple",
    ]
}
