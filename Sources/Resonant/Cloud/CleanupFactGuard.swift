import Foundation

/// Hard rejects for cleanup output that changes a fact. The coverage gates
/// compare unordered token sets, so "15" → "50" or a dropped "not" passes them
/// in any sentence longer than a few words. A rejection only costs the polish:
/// the caller falls back to the local text.
enum CleanupFactGuard {
    static func nonConditionalRejectionReason(
        original: String,
        result: String,
        forbiddenContextTerms: [String] = []
    ) -> String? {
        if introducesURLOrDomain(original: original, result: result) { return "url-inserted" }
        if !forbiddenContextTerms.isEmpty,
           introducesUnspokenContextEntity(
               original: original,
               result: result,
               forbiddenContextTerms: forbiddenContextTerms
           ) {
            return "context-entity-inserted"
        }
        if let numericDrift = numberOrCurrencyRejectionReason(original: original, result: result) {
            return numericDrift
        }
        if dropsOnlyNegation(original: original, result: result) { return "negation-dropped" }
        if introducesNegation(original: original, result: result) { return "negation-inserted" }
        if movesNegationBetweenClauses(original: original, result: result) { return "negation-moved" }
        if splitsName(original: original, result: result) { return "name-split" }
        return nil
    }

    static func rejectionReason(
        original: String,
        result: String,
        forbiddenContextTerms: [String] = []
    ) -> String? {
        if let reason = nonConditionalRejectionReason(
            original: original,
            result: result,
            forbiddenContextTerms: forbiddenContextTerms
        ) {
            return reason
        }
        if changesConditionalClause(original: original, result: result) { return "conditional-changed" }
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

    /// Fires only when polarity flips between input and output. Deduplicated stutters
    /// ("I don't, I don't think so"), antonym rewordings ("not possible" ↔ "impossible"),
    /// and dropped self-correction cues ("Monday actually no Wednesday", "Pay €500 on Monday,
    /// no wait, Tuesday") pass; literal "no"/"without" drops and inserted negations fail.
    static func dropsOnlyNegation(original: String, result: String) -> Bool {
        let originalTokens = words(in: original)
        let resultTokens = words(in: result)
        let originalCounts = tokenCounts(originalTokens)
        let resultCounts = tokenCounts(resultTokens)
        let origExplicit = meaningfulExplicitNegationCount(
            in: originalTokens,
            counts: originalCounts,
            comparedTo: resultCounts
        )
        let resExplicit = meaningfulExplicitNegationCount(
            in: resultTokens,
            counts: resultCounts,
            comparedTo: nil
        )
        let introducedRewordable = rewordableNegativeDelta(from: originalCounts, to: resultCounts)
        return origExplicit > resExplicit + introducedRewordable
    }

    static func introducesNegation(original: String, result: String) -> Bool {
        let originalTokens = words(in: original)
        let resultTokens = words(in: result)
        let originalCounts = tokenCounts(originalTokens)
        let resultCounts = tokenCounts(resultTokens)
        let origExplicit = meaningfulExplicitNegationCount(
            in: originalTokens,
            counts: originalCounts,
            comparedTo: resultCounts
        )
        let resExplicit = meaningfulExplicitNegationCount(
            in: resultTokens,
            counts: resultCounts,
            comparedTo: nil
        )
        let consumedRewordable = rewordableNegativeDelta(from: resultCounts, to: originalCounts)
        return resExplicit > origExplicit + consumedRewordable
    }

    private struct ClausePolaritySpan {
        let start: Int
        let end: Int
        let negCount: Int
    }

    private struct NegationCoreInterval {
        let minIdx: Int
        let maxIdx: Int
        let boundary: Int
        let token: String
    }

    private struct SentencePolarityEntry {
        let sortedCores: [[String]]
        let clausesByCore: [[String]: [[NegationCoreInterval]]]
    }

    private struct ClausePolaritySummary {
        var flatCore: [String] = []
        var clauses: [ClausePolaritySpan] = []
        var negIntervals: [NegationCoreInterval] = []
        var sentences: [SentencePolarityEntry] = []
        var byCore: [[String]: [[NegationCoreInterval]]] = [:]
        var joinedByCore: [[String]: [[NegationCoreInterval]]] = [:]
        var bySentenceCore: [[[String]]: [SentencePolarityEntry]] = [:]
    }

    static func movesNegationBetweenClauses(original: String, result: String) -> Bool {
        let origSegmented = clauseTokenSegments(in: original)
        let resSegmented = clauseTokenSegments(in: result)
        let originalCounts = tokenCounts(origSegmented.allTokens)
        let resultCounts = tokenCounts(resSegmented.allTokens)

        let origSummary = clausePolaritySummary(
            clauses: origSegmented.clauses,
            allTokens: origSegmented.allTokens,
            originalCounts: originalCounts,
            resultCounts: resultCounts,
            filterOriginalRepairs: true
        )
        let resSummary = clausePolaritySummary(
            clauses: resSegmented.clauses,
            allTokens: resSegmented.allTokens,
            originalCounts: resultCounts,
            resultCounts: originalCounts,
            filterOriginalRepairs: false
        )

        func occurrencesMismatch(
            core: [String],
            _ lhs: [[NegationCoreInterval]],
            _ rhs: [[NegationCoreInterval]]
        ) -> Bool {
            let allLhsMatched = lhs.allSatisfy { lNegs in
                rhs.contains { rNegs in !negationPositionsMismatch(flatCore: core, lNegs, rNegs) }
            }
            let allRhsMatched = rhs.allSatisfy { rNegs in
                lhs.contains { lNegs in !negationPositionsMismatch(flatCore: core, lNegs, rNegs) }
            }
            return !allLhsMatched || !allRhsMatched
        }

        for (core, origOccurrences) in origSummary.byCore {
            if let resOccurrences = resSummary.byCore[core],
               occurrencesMismatch(core: core, origOccurrences, resOccurrences) {
                return true
            }
        }
        for (joinedCore, origJoined) in origSummary.joinedByCore {
            if let resSingle = resSummary.byCore[joinedCore],
               occurrencesMismatch(core: joinedCore, origJoined, resSingle) {
                return true
            }
        }
        for (joinedCore, resJoined) in resSummary.joinedByCore {
            if let origSingle = origSummary.byCore[joinedCore],
               occurrencesMismatch(core: joinedCore, origSingle, resJoined) {
                return true
            }
        }
        for (sentenceCores, origSentences) in origSummary.bySentenceCore {
            guard let resSentences = resSummary.bySentenceCore[sentenceCores] else { continue }
            let allOrigMatched = origSentences.allSatisfy { origEntry in
                resSentences.contains { resEntry in !sentenceNegationsMismatch(origEntry, resEntry) }
            }
            let allResMatched = resSentences.allSatisfy { resEntry in
                origSentences.contains { origEntry in !sentenceNegationsMismatch(origEntry, resEntry) }
            }
            if !allOrigMatched || !allResMatched {
                return true
            }
        }
        if alignedSentencesMismatchNegation(origSummary.sentences, resSummary.sentences) {
            return true
        }

        if origSummary.flatCore == resSummary.flatCore,
           origSummary.negIntervals.count == resSummary.negIntervals.count {
            return projectedClausePolarityMismatches(
                resSummary.clauses,
                againstIntervals: origSummary.negIntervals
            ) || projectedClausePolarityMismatches(
                origSummary.clauses,
                againstIntervals: resSummary.negIntervals
            ) || negationPositionsMismatch(
                flatCore: origSummary.flatCore,
                origSummary.negIntervals,
                resSummary.negIntervals
            )
        }
        return false
    }

    private static func isPermittedAdjacentNegationShift(
        flatCore: [String],
        earlier: NegationCoreInterval,
        later: NegationCoreInterval
    ) -> Bool {
        guard later.boundary - earlier.boundary == 1,
              earlier.boundary >= 0,
              earlier.boundary < flatCore.count else {
            return false
        }
        let midWord = flatCore[earlier.boundary]
        if ["have", "has", "had"].contains(midWord),
           ["not", "don't", "doesn't", "didn't", "dont", "doesnt", "didnt"].contains(earlier.token),
           later.token == "no" {
            return true
        }
        let neverAuxiliaries: Set<String> = [
            "have", "has", "had", "will", "would", "can", "could",
            "should", "shall", "may", "might", "must",
        ]
        return earlier.token == "never"
            && later.token == "never"
            && neverAuxiliaries.contains(midWord)
    }

    private static func negationPositionsMismatch(
        flatCore: [String],
        _ lhs: [NegationCoreInterval],
        _ rhs: [NegationCoreInterval]
    ) -> Bool {
        guard lhs.count == rhs.count else { return true }
        func sortInterval(_ a: NegationCoreInterval, _ b: NegationCoreInterval) -> Bool {
            a.boundary != b.boundary ? a.boundary < b.boundary : a.token < b.token
        }
        let sortedLhs = lhs.sorted(by: sortInterval)
        let sortedRhs = rhs.sorted(by: sortInterval)
        return zip(sortedLhs, sortedRhs).contains { a, b in
            guard a.boundary != b.boundary else { return false }
            let (earlier, later) = a.boundary < b.boundary ? (a, b) : (b, a)
            return !isPermittedAdjacentNegationShift(
                flatCore: flatCore,
                earlier: earlier,
                later: later
            )
        }
    }

    private static func sentenceNegationsMismatch(
        _ lhs: SentencePolarityEntry,
        _ rhs: SentencePolarityEntry
    ) -> Bool {
        guard lhs.sortedCores == rhs.sortedCores else { return true }
        for (core, lhsList) in lhs.clausesByCore {
            guard let rhsList = rhs.clausesByCore[core],
                  lhsList.count == rhsList.count else {
                return true
            }
            if zip(lhsList, rhsList).contains(where: { negationPositionsMismatch(flatCore: core, $0, $1) }) {
                return true
            }
        }
        return false
    }

    private static func alignedSentencesMismatchNegation(
        _ orig: [SentencePolarityEntry],
        _ res: [SentencePolarityEntry]
    ) -> Bool {
        let m = orig.count
        let n = res.count
        guard m > 0, n > 0, m * n <= 16_384 else { return false }
        var prev = Array(repeating: (cores: 0, polarities: 0), count: n + 1)
        var curr = Array(repeating: (cores: 0, polarities: 0), count: n + 1)
        for i in 1...m {
            for j in 1...n {
                curr[j] = prev[j]
                if curr[j - 1] > curr[j] {
                    curr[j] = curr[j - 1]
                }
                if orig[i - 1].sortedCores == res[j - 1].sortedCores {
                    let polMatch = sentenceNegationsMismatch(orig[i - 1], res[j - 1]) ? 0 : 1
                    let candidate = (cores: prev[j - 1].cores + 1, polarities: prev[j - 1].polarities + polMatch)
                    if candidate > curr[j] {
                        curr[j] = candidate
                    }
                }
            }
            swap(&prev, &curr)
            for j in 0...n { curr[j] = (0, 0) }
        }
        return prev[n].polarities < prev[n].cores
    }

    private static func projectedClausePolarityMismatches(
        _ clauses: [ClausePolaritySpan],
        againstIntervals intervals: [NegationCoreInterval]
    ) -> Bool {
        for clause in clauses {
            var minNeg = 0
            var maxNeg = 0
            for interval in intervals {
                if interval.minIdx >= clause.start && interval.maxIdx < clause.end {
                    minNeg += 1
                }
                if interval.maxIdx >= clause.start && interval.minIdx < clause.end {
                    maxNeg += 1
                }
            }
            if clause.negCount < minNeg || clause.negCount > maxNeg {
                return true
            }
        }
        return false
    }

    private static func clauseTokenSegments(
        in text: String
    ) -> (allTokens: [String], clauses: [(sentenceIdx: Int, tokens: [(token: String, globalIdx: Int)])]) {
        let chars = Array(text.precomposedStringWithCanonicalMapping)
        var rawChunks: [(text: String, sentenceIdx: Int)] = []
        var chunkStart = 0
        var sentenceIdx = 0
        for index in chars.indices {
            let ch = chars[index]
            var isSplitPunct = clausePunctuation.contains(ch)
            if ch == "." && index > 0 && index + 1 < chars.count {
                let prev = chars[index - 1]
                let next = chars[index + 1]
                if (prev.isLetter || prev.isNumber) && (next.isLetter || next.isNumber) {
                    isSplitPunct = false
                }
            }
            if isSplitPunct {
                if index > chunkStart {
                    rawChunks.append((String(chars[chunkStart..<index]), sentenceIdx))
                }
                if sentenceBoundaryPunctuation.contains(ch) {
                    sentenceIdx += 1
                }
                chunkStart = index + 1
            }
        }
        if chunkStart < chars.count {
            rawChunks.append((String(chars[chunkStart..<chars.count]), sentenceIdx))
        }

        var allTokens: [String] = []
        var clauses: [(sentenceIdx: Int, tokens: [(token: String, globalIdx: Int)])] = []
        for chunk in rawChunks {
            let chunkTokens = words(in: chunk.text)
            guard !chunkTokens.isEmpty else { continue }
            var current: [(token: String, globalIdx: Int)] = []
            for token in chunkTokens {
                let globalIdx = allTokens.count
                allTokens.append(token)
                if clauseConjunctions.contains(token) {
                    if !current.isEmpty {
                        clauses.append((chunk.sentenceIdx, current))
                        current.removeAll(keepingCapacity: true)
                    }
                } else {
                    current.append((token, globalIdx))
                }
            }
            if !current.isEmpty {
                clauses.append((chunk.sentenceIdx, current))
            }
        }
        return (allTokens, clauses)
    }

    private static func clausePolaritySummary(
        clauses: [(sentenceIdx: Int, tokens: [(token: String, globalIdx: Int)])],
        allTokens: [String],
        originalCounts: [String: Int],
        resultCounts: [String: Int],
        filterOriginalRepairs: Bool
    ) -> ClausePolaritySummary {
        var summary = ClausePolaritySummary()
        var lastClauseInSummary: (sentenceIdx: Int, core: [String], negs: [NegationCoreInterval])?
        var sentenceClausesByIdx: [Int: [(core: [String], negs: [NegationCoreInterval])]] = [:]
        var sentenceOrder: [Int] = []
        for clauseItem in clauses {
            let clauseEntries = clauseItem.tokens
            let clauseTokens = clauseEntries.map { $0.token }
            let flatStart = summary.flatCore.count
            var core: [String] = []
            var negCount = 0
            var pureNegPositions: [(pos: Int, token: String)] = []
            var stemNegPositions: [(flatPos: Int, token: String)] = []
            for (localIdx, entry) in clauseEntries.enumerated() {
                if isExplicitNegationToken(entry.token) {
                    var discarded = false
                    if filterOriginalRepairs {
                        if isDiscardedSelfCorrectionNo(
                            at: entry.globalIdx,
                            in: allTokens,
                            originalCounts: originalCounts,
                            resultCounts: resultCounts
                        ) || isReducedStutterNegation(
                            at: localIdx,
                            in: clauseTokens,
                            originalCounts: originalCounts,
                            resultCounts: resultCounts
                        ) {
                            discarded = true
                        }
                    }
                    if let stem = negationCoreStem(for: entry.token) {
                        let flatPos = flatStart + core.count
                        core.append(stem)
                        if !discarded {
                            negCount += 1
                            stemNegPositions.append((flatPos: flatPos, token: entry.token))
                        }
                    } else if !discarded {
                        negCount += 1
                        pureNegPositions.append((pos: flatStart + core.count, token: entry.token))
                    }
                } else {
                    appendNormalizedCoreTokens(entry.token, to: &core)
                }
            }
            if !core.isEmpty {
                summary.flatCore.append(contentsOf: core)
                let flatEnd = summary.flatCore.count
                summary.clauses.append(ClausePolaritySpan(start: flatStart, end: flatEnd, negCount: negCount))
                var clauseNegIntervals: [NegationCoreInterval] = []
                for stemNeg in stemNegPositions {
                    summary.negIntervals.append(NegationCoreInterval(
                        minIdx: stemNeg.flatPos,
                        maxIdx: stemNeg.flatPos,
                        boundary: stemNeg.flatPos + 1,
                        token: stemNeg.token
                    ))
                    let localPos = stemNeg.flatPos - flatStart
                    clauseNegIntervals.append(NegationCoreInterval(
                        minIdx: localPos,
                        maxIdx: localPos,
                        boundary: localPos + 1,
                        token: stemNeg.token
                    ))
                }
                for pureNeg in pureNegPositions {
                    let pos = pureNeg.pos
                    let minIdx: Int
                    let maxIdx: Int
                    if pos <= flatStart {
                        minIdx = flatStart
                        maxIdx = flatStart
                    } else if pos >= flatEnd {
                        minIdx = flatEnd - 1
                        maxIdx = flatEnd - 1
                    } else {
                        minIdx = pos - 1
                        maxIdx = pos
                    }
                    summary.negIntervals.append(NegationCoreInterval(
                        minIdx: minIdx,
                        maxIdx: maxIdx,
                        boundary: pos,
                        token: pureNeg.token
                    ))
                    clauseNegIntervals.append(NegationCoreInterval(
                        minIdx: minIdx - flatStart,
                        maxIdx: maxIdx - flatStart,
                        boundary: pos - flatStart,
                        token: pureNeg.token
                    ))
                }
                summary.byCore[core, default: []].append(clauseNegIntervals)
                if sentenceClausesByIdx[clauseItem.sentenceIdx] == nil {
                    sentenceOrder.append(clauseItem.sentenceIdx)
                }
                sentenceClausesByIdx[clauseItem.sentenceIdx, default: []].append((core, clauseNegIntervals))
                if let prev = lastClauseInSummary, prev.sentenceIdx == clauseItem.sentenceIdx {
                    let shift = prev.core.count
                    let joinedCore = prev.core + core
                    let joinedNegs = prev.negs + clauseNegIntervals.map {
                        NegationCoreInterval(
                            minIdx: $0.minIdx + shift,
                            maxIdx: $0.maxIdx + shift,
                            boundary: $0.boundary + shift,
                            token: $0.token
                        )
                    }
                    summary.joinedByCore[joinedCore, default: []].append(joinedNegs)
                }
                lastClauseInSummary = (clauseItem.sentenceIdx, core, clauseNegIntervals)
            }
        }
        for sIdx in sentenceOrder {
            guard let entries = sentenceClausesByIdx[sIdx], !entries.isEmpty else { continue }
            let sortedCores = entries.map(\.core).sorted { $0.lexicographicallyPrecedes($1) }
            var clausesByCore: [[String]: [[NegationCoreInterval]]] = [:]
            for entry in entries {
                clausesByCore[entry.core, default: []].append(entry.negs)
            }
            let sentenceEntry = SentencePolarityEntry(
                sortedCores: sortedCores,
                clausesByCore: clausesByCore
            )
            summary.sentences.append(sentenceEntry)
            summary.bySentenceCore[sortedCores, default: []].append(sentenceEntry)
        }
        return summary
    }

    private static let unpunctuatedNegativeContractions: [String: String?] = [
        "cant": "can",
        "wont": "will",
        "shant": "shall",
        "dont": nil,
        "doesnt": nil,
        "didnt": nil,
        "isnt": "is",
        "arent": "are",
        "wasnt": "was",
        "werent": "were",
        "havent": "have",
        "hasnt": "has",
        "hadnt": "had",
        "wouldnt": "would",
        "couldnt": "could",
        "shouldnt": "should",
        "mustnt": "must",
        "mightnt": "might",
        "neednt": "need",
        "aint": "be",
    ]

    private static func negationCoreStem(for token: String) -> String? {
        switch token {
        case "cannot", "can't":
            return "can"
        case "won't":
            return "will"
        case "shan't":
            return "shall"
        case "don't", "doesn't", "didn't":
            return nil
        case "ain't":
            return "be"
        default:
            if let mapped = unpunctuatedNegativeContractions[token] {
                return mapped
            }
            if token.hasSuffix("n't") && token.count >= 4 {
                return String(token.dropLast(3))
            }
            return nil
        }
    }

    private static func appendNormalizedCoreTokens(_ token: String, to core: inout [String]) {
        if ignoredClauseSupportWords.contains(token) {
            return
        }
        if let expanded = positiveContractionExpansions[token] {
            core.append(contentsOf: expanded)
        } else {
            core.append(token)
        }
    }

    private static func meaningfulExplicitNegationCount(
        in tokens: [String],
        counts: [String: Int],
        comparedTo otherCounts: [String: Int]?
    ) -> Int {
        var total = 0
        for (idx, token) in tokens.enumerated() {
            guard isExplicitNegationToken(token) else { continue }
            if let otherCounts,
               isDiscardedSelfCorrectionNo(
                   at: idx,
                   in: tokens,
                   originalCounts: counts,
                   resultCounts: otherCounts
               ) || isReducedStutterNegation(
                   at: idx,
                   in: tokens,
                   originalCounts: counts,
                   resultCounts: otherCounts
               ) {
                continue
            }
            total += 1
        }
        return total
    }

    private static func isReducedStutterNegation(
        at idx: Int,
        in tokens: [String],
        originalCounts: [String: Int],
        resultCounts: [String: Int]
    ) -> Bool {
        guard isReduced(tokens[idx], originalCounts: originalCounts, resultCounts: resultCounts) else {
            return false
        }
        for phraseLength in 1...3 {
            for offsetInPhrase in 0..<phraseLength {
                let secondStart = idx - offsetInPhrase
                let secondEnd = secondStart + phraseLength
                let firstStart = secondStart - phraseLength
                guard firstStart >= 0, secondEnd <= tokens.count else { continue }
                if tokens[firstStart..<secondStart] == tokens[secondStart..<secondEnd] {
                    return true
                }
            }
        }
        return false
    }

    private static func rewordableNegativeDelta(
        from baseCounts: [String: Int],
        to targetCounts: [String: Int]
    ) -> Int {
        var delta = 0
        for word in rewordableNegativeSenseWords {
            let base = baseCounts[word] ?? 0
            let target = targetCounts[word] ?? 0
            if target > base {
                delta += target - base
            }
        }
        return delta
    }

    private static func isExplicitNegationToken(_ token: String) -> Bool {
        strictNegations.contains(token)
            || explicitNegationWords.contains(token)
            || unpunctuatedNegativeContractions.keys.contains(token)
            || (token.hasSuffix("n't") && token.count >= 4)
    }

    private static func tokenCounts(_ tokens: [String]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for token in tokens {
            counts[token, default: 0] += 1
        }
        return counts
    }

    private static func isReduced(
        _ token: String,
        originalCounts: [String: Int],
        resultCounts: [String: Int]
    ) -> Bool {
        let origCount = originalCounts[token] ?? 0
        let resCount = resultCounts[token] ?? 0
        return resCount < origCount
    }

    private static func isPresent(_ token: String, in counts: [String: Int]) -> Bool {
        let count = counts[token] ?? 0
        return count > 0
    }

    private static func isSubstantivelyReduced(
        _ token: String,
        originalCounts: [String: Int],
        resultCounts: [String: Int]
    ) -> Bool {
        !nonSubstantiveRepairWords.contains(token)
            && isReduced(token, originalCounts: originalCounts, resultCounts: resultCounts)
    }

    private static func isDiscardedSelfCorrectionNo(
        at idx: Int,
        in originalTokens: [String],
        originalCounts: [String: Int],
        resultCounts: [String: Int]
    ) -> Bool {
        guard originalTokens[idx] == "no", idx > 0 else { return false }

        let next = idx + 1 < originalTokens.count ? originalTokens[idx + 1] : nil
        let next2 = idx + 2 < originalTokens.count ? originalTokens[idx + 2] : nil
        let next3 = idx + 3 < originalTokens.count ? originalTokens[idx + 3] : nil
        let prior = originalTokens[..<idx]
        let hasDroppedSubstantivePrior = prior.contains {
            isSubstantivelyReduced($0, originalCounts: originalCounts, resultCounts: resultCounts)
        }

        // Branch A: forward "no wait" repair where a substantive prior token and "wait" are dropped.
        let waitFollowedByNoun = next2.map { noWaitFollowingNouns.contains($0) } ?? false
        let waitFollowedByClausePredicate = next2.map { clausePredicateWords.contains($0) } ?? false
        let isInvertedQuestionRestart = next3.map { invertedQuestionSubjectPronouns.contains($0) } ?? false
        if next == "wait",
           hasDroppedSubstantivePrior,
           isReduced("wait", originalCounts: originalCounts, resultCounts: resultCounts),
           !noWaitPrecedingNonCueWords.contains(originalTokens[idx - 1]),
           !waitFollowedByNoun,
           !(waitFollowedByClausePredicate && !isInvertedQuestionRestart) {
            return true
        }

        // Branch B: forward multi-word repair cues whose cue token and a substantive prior token were removed.
        if hasDroppedSubstantivePrior {
            if next == "nevermind",
               isReduced("nevermind", originalCounts: originalCounts, resultCounts: resultCounts) {
                return true
            }
            if next == "scratch", next2 == "that",
               isReduced("scratch", originalCounts: originalCounts, resultCounts: resultCounts) {
                return true
            }
            if next == "i", let verb = next2, verb == "meant" || verb == "mean",
               isReduced(verb, originalCounts: originalCounts, resultCounts: resultCounts) {
                return true
            }
            if let lead = next, lead == "sorry" || lead == "actually",
               next2 == "i", next3 == "meant",
               isReduced("meant", originalCounts: originalCounts, resultCounts: resultCounts) {
                return true
            }
        }

        // Branch C: backward repair ("... <value> actually/wait no <replacement>") replacing the immediate value.
        let cue = originalTokens[idx - 1]
        if idx >= 2,
           backwardRepairCueWords.contains(cue),
           isReduced(cue, originalCounts: originalCounts, resultCounts: resultCounts) {
            let candidateUnit = originalTokens[idx - 2]
            let abandonedIdx = (idx >= 3
                && repairUnitSuffixes.contains(candidateUnit)
                && !isReduced(candidateUnit, originalCounts: originalCounts, resultCounts: resultCounts))
                ? idx - 3
                : idx - 2
            let abandoned = originalTokens[abandonedIdx]
            let earlierKept = abandonedIdx == 0
                || originalTokens[..<abandonedIdx].contains { isPresent($0, in: resultCounts) }
            let tail = originalTokens[(idx + 1)...]
            if isSubstantivelyReduced(abandoned, originalCounts: originalCounts, resultCounts: resultCounts),
               earlierKept,
               tail.count <= 2,
               let firstTail = tail.first,
               isPresent(firstTail, in: resultCounts),
               !tail.contains(where: { clausePredicateWords.contains($0) }) {
                return true
            }
        }

        return false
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
        text.precomposedStringWithCanonicalMapping
            .lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .split { !($0.isLetter || $0.isNumber || $0 == "'") }
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
    }

    private static let strictNegations: Set<String> = ["not", "never", "cannot"]

    private static let explicitNegationWords: Set<String> = [
        "no", "none", "nothing", "nobody", "nowhere", "neither", "nor", "without",
        "hardly", "barely", "scarcely",
    ]

    private static let rewordableNegativeSenseWords: Set<String> = [
        "unable", "impossible", "unlikely", "refuse", "refused", "declined",
    ]

    private static let nonSubstantiveRepairWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "yet", "nor", "if", "then",
        "well", "oh", "uh", "um", "er", "ah", "however", "though", "although",
        "while", "whereas", "just", "only", "also", "even", "still", "now",
        "here", "there", "please", "okay", "ok", "yeah", "yes",
        "to", "for", "of", "with", "in", "on", "at", "by", "from", "about", "as",
        "that", "this", "these", "those", "it",
        "is", "are", "was", "were", "be", "been", "being",
        "have", "has", "had", "do", "does", "did",
    ]

    private static let repairUnitSuffixes: Set<String> = [
        "am", "pm", "oclock", "dollars", "dollar", "euros", "euro",
        "pounds", "pound", "percent", "cents", "minutes", "hours", "days",
    ]

    static let noWaitPrecedingNonCueWords: Set<String> = [
        "is", "was", "are", "were", "be", "been", "being",
        "have", "has", "had", "with", "without", "means", "zero", "there's",
        "but", "yet", "nor", "although", "though", "whereas",
        "expect", "expects", "expected", "expecting",
        "want", "wants", "wanted", "need", "needs", "needed",
        "promise", "promises", "promised", "guarantee", "guarantees", "guaranteed",
        "offer", "offers", "offered", "allow", "allows", "allowed",
        "require", "requires", "required", "face", "faces", "faced",
        "see", "sees", "saw", "seen", "find", "finds", "found",
    ]

    static let invertedQuestionSubjectPronouns: Set<String> = [
        "i", "we", "you", "he", "she", "they", "it", "there",
    ]

    static let noWaitFollowingNouns: Set<String> = [
        "time", "times", "period", "periods", "list", "lists",
        "queue", "queues", "line", "lines", "fee", "fees",
        "limit", "limits", "at", "for", "in", "on", "during",
    ]

    private static let backwardRepairCueWords: Set<String> = [
        "actually", "wait",
    ]

    static let clausePredicateWords: Set<String> = [
        "is", "are", "was", "were", "be", "been", "being",
        "have", "has", "had", "do", "does", "did",
        "will", "would", "can", "could", "should", "must", "may", "might",
        "allowed", "required", "available", "needed",
    ]

    private static let sentenceBoundaryPunctuation: Set<Character> = [
        ".", "!", "?", ";", "\n", "\r",
    ]

    private static let clausePunctuation: Set<Character> = [
        ".", "!", "?", ";", ":", ",", "\n", "\r", "\u{2014}", "\u{2013}",
    ]

    private static let clauseConjunctions: Set<String> = [
        "and", "but", "yet", "while", "whereas", "although", "though", "however",
        "because", "until", "unless", "since", "before", "after", "when", "whenever", "if",
        "so", "or",
    ]

    private static let ignoredClauseSupportWords: Set<String> = [
        "do", "does", "did", "um", "uh", "erm", "uhh", "umm", "hmm",
    ]

    private static let positiveContractionExpansions: [String: [String]] = [
        "i'm": ["i", "am"],
        "you're": ["you", "are"], "we're": ["we", "are"], "they're": ["they", "are"],
        "he's": ["he", "is"], "she's": ["she", "is"], "it's": ["it", "is"],
        "that's": ["that", "is"], "there's": ["there", "is"], "here's": ["here", "is"],
        "what's": ["what", "is"], "who's": ["who", "is"],
        "i'll": ["i", "will"], "you'll": ["you", "will"], "we'll": ["we", "will"],
        "they'll": ["they", "will"], "he'll": ["he", "will"], "she'll": ["she", "will"],
        "it'll": ["it", "will"], "that'll": ["that", "will"],
        "i've": ["i", "have"], "you've": ["you", "have"], "we've": ["we", "have"],
        "they've": ["they", "have"],
        "i'd": ["i", "would"], "you'd": ["you", "would"], "we'd": ["we", "would"],
        "they'd": ["they", "would"], "he'd": ["he", "would"], "she'd": ["she", "would"],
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
