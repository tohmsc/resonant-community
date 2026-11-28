import Foundation

/// Keeps word boundaries that a text transform lost or invented.
///
/// The invariant: a transform may not turn a run of its input's words into
/// one token, or one input word into three or more pieces, unless the change
/// is something a legitimate repair could produce. Fluent speech once reached
/// users as one 86-letter token because a repair pass trusted the spell
/// checker, and NeMo's electronic grammar folded the words in front of a
/// spoken "dot dev" into the address. When a change fails the checks, the
/// words the transform was given come back, with their spaces.
///
/// The two texts are aligned token by token on each token's lowercased
/// letters and digits, so punctuation and case never decide a match and only
/// the changed stretches are examined. Within a changed stretch, an output
/// token is explained by the consecutive input words whose letters it
/// carries, in order, allowing spoken symbols and numbers ("dot", "at",
/// "three") to have become punctuation or digits:
///
/// - A letters-only token made of three or more input words is legitimate
///   only inside the merge-repair bounds (eight pieces, forty letters). It is
///   put back word for word, keeping the punctuation around it.
/// - Under a stage policy that only lets merges produce real words, a
///   letters-only join of two or more input words must be a word in the
///   dictation's language, a term the user taught or a visible name, a
///   spelled-out acronym, or a camel-cased identifier. When no dictionary
///   can tell (the language has none, or nobody chose one and macOS cannot
///   identify it), the join stands: un-joining a correct word is as bad as
///   fusing a sentence.
/// - A token with digits or URL, email or path punctuation may absorb many
///   spoken words ("john seven seven at gmail dot com"), but only a bounded
///   number, and only a few into one label between its separators. Its
///   letters changed, so exact restoration is impossible: the changed
///   stretch is reverted to the transform's input instead.
/// - One input word that comes back as three or more pieces by inserted
///   spaces alone is put back unless the split is one `CollapsedRunRepair`
///   would make, judged here on the output: the word was not a word or
///   term, every piece is, and the pieces read as a sentence (function
///   words in prose proportion). An address, path, hashtag or handle split
///   into pieces is put back, except prose fused in front of an email
///   address.
///
/// Scripts written without spaces have no word boundaries to keep and pass
/// through untouched.
enum WordBoundaryGuard {
    /// Bounds shared with `FragmentedWordRepair`: a merge inside both is a
    /// plausible repair of one split word, anything beyond is a lost boundary.
    static let maximumLegitimateFragmentCount = 8
    static let maximumLegitimateMergedLength = 40
    /// Two words joined is an ordinary repair or compound ("every thing");
    /// the length bounds are about runs.
    static let minimumFusedTokenCount = 3
    /// The most spoken words one address, email, file name or number token
    /// may absorb. The longest legitimate ones in the ITN tests and the
    /// owner's history take nine ("resonant dot com slash pricing slash
    /// enterprise plans"); digit and symbol words do not count.
    static let maximumAbsorbedWordCount = 12
    /// The most words one lowercase label of such a token (the part between
    /// two of `. @ / - _ :`) may absorb. ITN builds every label from one
    /// spoken word; three leaves room for a spoken handle like "jonathan
    /// alexander smithson" while "t three plus boat" (four) is a lost
    /// boundary.
    static let maximumWordsPerLabel = 3
    /// A split is only examined for input words at least this long.
    static let minimumShreddedWordLength = 4
    static let minimumShredPieceCount = 3

    /// What a transform is allowed to join.
    struct Policy: Sendable, Equatable {
        enum Joins: Sendable, Equatable {
            /// Only the run and absorption bounds apply. For comparisons that
            /// span several transforms (delivery, cloud candidates), where a
            /// user's dictionary entry may have joined real words.
            case bounded
            /// A letters-only join must also be a real word, a known term, a
            /// spelled acronym or an identifier. For local stages that are
            /// not the user's own mappings.
            case realWordsOnly
            /// No two words may be joined into one label at all. For NeMo,
            /// whose output ITN has already shielded from every legitimate
            /// join.
            case none
        }

        var joins: Joins
        var language: String?
        /// Lowercased letters and digits of terms the user taught or that
        /// are on screen. They count as words for joins and splits.
        var knownTermKeys: Set<String>
        var maximumWordsPerLabel: Int

        static let bounded = Policy(
            joins: .bounded,
            language: nil,
            knownTermKeys: [],
            maximumWordsPerLabel: WordBoundaryGuard.maximumWordsPerLabel
        )

        /// For the delivery check, which compares the recognizer's
        /// transcript with the final text across every stage and the cloud
        /// cleanup. Each of those already enforced its own join rules, and
        /// some joins are the user's own (a dictionary entry "Mailchimp
        /// Pro"), so only the hard bounds and the split rule apply here.
        static func delivery(language: String?, knownTerms: [String]) -> Policy {
            Policy(
                joins: .bounded,
                language: language,
                knownTermKeys: WordBoundaryGuard.termKeys(knownTerms),
                maximumWordsPerLabel: WordBoundaryGuard.maximumWordsPerLabel
            )
        }

        static let nemo = Policy(
            joins: .none,
            language: nil,
            knownTermKeys: [],
            maximumWordsPerLabel: 1
        )

        static func stage(language: String?, knownTerms: [String]) -> Policy {
            Policy(
                joins: .realWordsOnly,
                language: language,
                knownTermKeys: WordBoundaryGuard.termKeys(knownTerms),
                maximumWordsPerLabel: WordBoundaryGuard.maximumWordsPerLabel
            )
        }

        func allowingWordJoins() -> Policy {
            var policy = self
            policy.joins = .bounded
            return policy
        }
    }

    struct Outcome: Sendable, Equatable {
        let text: String
        /// Fused tokens undone, by exact restoration or by reverting the
        /// changed stretch.
        let restoredSpanCount: Int
        /// Of those, stretches reverted to the input because the fused
        /// token's letters had changed.
        var revertedSpanCount: Int = 0
        /// Input words that were split into pieces and put back.
        var shreddedSpanCount: Int = 0

        var changedText: Bool { restoredSpanCount + shreddedSpanCount > 0 }
    }

    /// Undoes every fusion and split in `after` that `policy` does not allow,
    /// relative to `before`.
    static func restore(before: String, after: String, policy: Policy = .bounded) -> Outcome {
        let unchanged = Outcome(text: after, restoredSpanCount: 0)
        guard before != after else { return unchanged }

        var beforeTokens = keyedTokens(in: before)
        var afterTokens = keyedTokens(in: after)
        // Same words with the same letters: no boundary moved. Most stages
        // (casing, punctuation, layout) end here.
        if beforeTokens.count == afterTokens.count,
           zip(beforeTokens, afterTokens).allSatisfy({ $0.keyString == $1.keyString }) {
            return unchanged
        }

        var judge = WordJudge(policy: policy, text: before)
        var edits: [(range: Range<String.Index>, text: String)] = []
        var restored = 0
        var reverted = 0
        var shredded = 0
        var recutEdits: [Edit] = []

        let hunks = changedHunks(beforeTokens, afterTokens)
        var recuts = recutSegmentEdits(
            hunks,
            before: &beforeTokens,
            after: &afterTokens,
            beforeText: before,
            afterText: after,
            judge: &judge
        )

        for (hunkIndex, hunk) in hunks.enumerated() {
            guard !hunk.before.isEmpty, !hunk.after.isEmpty else { continue }
            materialize(&beforeTokens, hunk.before, in: before)
            materialize(&afterTokens, hunk.after, in: after)
            let recut = recuts.removeValue(forKey: hunkIndex) ?? []
            let analysis = analyse(
                hunk,
                before: beforeTokens,
                after: afterTokens,
                beforeText: before,
                afterText: after,
                judge: &judge
            )
            if !recut.isEmpty, !analysis.revertHunk {
                recutEdits.append(contentsOf: recut)
                shredded += recut.count
                edits.append(contentsOf: analysis.edits)
                restored += analysis.restoredFusions
                continue
            }
            if analysis.revertHunk {
                let afterRange = afterTokens[hunk.after.lowerBound].range.lowerBound
                    ..< afterTokens[hunk.after.upperBound - 1].range.upperBound
                let beforeRange = beforeTokens[hunk.before.lowerBound].range.lowerBound
                    ..< beforeTokens[hunk.before.upperBound - 1].range.upperBound
                edits.append((afterRange, String(before[beforeRange])))
                restored += 1
                reverted += 1
                continue
            }
            edits.append(contentsOf: analysis.edits)
            restored += analysis.restoredFusions
            shredded += analysis.restoredShreds
        }

        // A shred edit may reach past its own stretch into a re-cut one;
        // replacements must not overlap. Re-cut segments go first.
        var accepted = recutEdits
        for edit in edits.sorted(by: { $0.range.lowerBound < $1.range.lowerBound })
        where !accepted.contains(where: { $0.range.overlaps(edit.range) }) {
            accepted.append(edit)
        }
        guard !accepted.isEmpty else { return unchanged }
        var text = after
        for edit in accepted.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            text.replaceSubrange(edit.range, with: edit.text)
        }
        return Outcome(
            text: text,
            restoredSpanCount: restored,
            revertedSpanCount: reverted,
            shreddedSpanCount: shredded
        )
    }

    /// How many fused spans `after` holds relative to `before`. For gates
    /// that reject a candidate rather than repair it.
    static func fusedSpanCount(before: String, after: String, policy: Policy = .bounded) -> Int {
        restore(before: before, after: after, policy: policy).restoredSpanCount
    }

    /// Lowercased letters and digits of each term and of every word of a
    /// multi-word term ("Mailchimp Pro" gives "mailchimp" and "pro"), for
    /// `Policy.knownTermKeys`.
    static func termKeys(_ terms: [String]) -> Set<String> {
        var keys: Set<String> = []
        for term in terms {
            for word in term.split(whereSeparator: \.isWhitespace) {
                let key = String(matchKey(word).key)
                if key.count >= 2 { keys.insert(key) }
            }
        }
        return keys
    }

    // MARK: - Delivery

    /// The one check every path runs before recognized speech is pasted,
    /// shown or stored: `text` may not fuse or split the words of `source`,
    /// the recognizer's transcript before post-processing and cleanup,
    /// beyond what a repair may do. Only the hard bounds apply to joins
    /// (`Policy.delivery`): each stage and the cloud gate already held their
    /// joins to their own rules, and a join they accepted (a dictionary
    /// entry, a cloud cleanup, a word in a language without a spell
    /// dictionary) must reach the user as accepted. Splits are judged as in
    /// a stage, with the user's terms and names on screen counting as
    /// words. Without a source there is nothing to compare.
    static func checkedForDelivery(
        _ text: String,
        source: String?,
        language: String?,
        knownTerms: [String]
    ) -> Outcome {
        guard let source, !source.isEmpty else {
            return Outcome(text: text, restoredSpanCount: 0)
        }
        return restore(
            before: source,
            after: text,
            policy: .delivery(language: language, knownTerms: knownTerms)
        )
    }

    /// Text straight from a recognizer that no post-processing pass will see
    /// (re-transcription): runs the decoder fused are re-split, checked like
    /// the pipeline's collapsed-run stage.
    static func repairedRecognizerText(
        _ text: String,
        language: String?,
        knownTerms: [String]
    ) -> String {
        let repaired = CollapsedRunRepair.repair(text, language: language, knownTerms: knownTerms)
        guard repaired != text else { return text }
        return restore(before: text, after: repaired, policy: .stage(language: language, knownTerms: knownTerms)).text
    }

    // MARK: - Longest token

    /// Letter count of the longest letters-only token in a script written
    /// with spaces, ignoring punctuation at either end of the token. Used for
    /// text-free telemetry and the collapsed-run lint. Han, kana, Thai and the
    /// other scripts written without spaces are skipped: a whole sentence is
    /// one token there by design.
    static func longestSpacedScriptLetterToken(in text: String) -> Int {
        var longest = 0
        for token in text.split(whereSeparator: \.isWhitespace) {
            guard let first = token.firstIndex(where: \.isLetter),
                  let last = token.lastIndex(where: \.isLetter)
            else { continue }
            let core = token[first...last]
            guard core.allSatisfy(\.isLetter), !containsUnspacedScript(core) else { continue }
            longest = max(longest, core.count)
        }
        return longest
    }

    /// Whether `text` holds a script whose writing does not separate words
    /// with spaces.
    static func containsUnspacedScript<S: StringProtocol>(_ text: S) -> Bool {
        text.unicodeScalars.contains(where: isUnspacedScript)
    }

    private static func isUnspacedScript(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0EFF, // Thai, Lao
             0x0F00...0x0FFF, // Tibetan
             0x1000...0x109F, // Myanmar
             0x1780...0x17FF, // Khmer
             0x3040...0x30FF, // Hiragana, Katakana
             0x3400...0x4DBF, // CJK Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0xFF66...0xFF9F, // Halfwidth Katakana
             0x20000...0x3134F: // CJK Extensions B onward
            return true
        default:
            return false
        }
    }

    // MARK: - Tokens

    private struct Token {
        let range: Range<String.Index>
        /// Lowercased letters and digits after canonical normalisation.
        let key: [Character]
        let keyString: String
        /// Per key character: was it uppercase in the token.
        let uppercase: [Bool]
        /// Per key character: which label it belongs to, counting the
        /// separators (`.`, `@`, `/`, …) between letters and digits.
        let label: [Int]
        /// Letters only between the first and last letter or digit.
        let lettersOnlyCore: Bool
        /// The token's letters and digits in their original case.
        let core: String
        let isUnspacedScript: Bool
        var isMaterialized = true

        init(
            range: Range<String.Index>,
            key: [Character],
            keyString: String,
            uppercase: [Bool],
            label: [Int],
            lettersOnlyCore: Bool,
            core: String,
            isUnspacedScript: Bool
        ) {
            self.range = range
            self.key = key
            self.keyString = keyString
            self.uppercase = uppercase
            self.label = label
            self.lettersOnlyCore = lettersOnlyCore
            self.core = core
            self.isUnspacedScript = isUnspacedScript
        }

        /// Only the range and key, for aligning; `materialize` adds the rest.
        init(keyedOnly range: Range<String.Index>, keyString: String) {
            self.init(
                range: range,
                key: [],
                keyString: keyString,
                uppercase: [],
                label: [],
                lettersOnlyCore: false,
                core: "",
                isUnspacedScript: false
            )
            isMaterialized = false
        }
    }

    /// Whitespace-separated tokens with only their keys. Scanned by scalar:
    /// whitespace scalars always sit on character boundaries, and walking
    /// characters costs several times more on a long dictation.
    private static func keyedTokens(in text: String) -> [Token] {
        var result: [Token] = []
        let scalars = text.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex {
            if scalars[index].properties.isWhitespace {
                index = scalars.index(after: index)
                continue
            }
            var end = index
            while end < scalars.endIndex, !scalars[end].properties.isWhitespace {
                end = scalars.index(after: end)
            }
            result.append(Token(keyedOnly: index..<end, keyString: keyString(of: text[index..<end])))
            index = end
        }
        return result
    }

    /// A token's key without the rest of its analysis. ASCII tokens, nearly
    /// every token of a Latin-script dictation, skip normalisation.
    private static func keyString(of token: Substring) -> String {
        guard token.utf8.allSatisfy({ $0 < 0x80 }) else { return String(matchKey(token).key) }
        var scalars = String.UnicodeScalarView()
        for byte in token.utf8 {
            switch byte {
            case 0x41...0x5A: scalars.append(Unicode.Scalar(byte + 0x20))
            case 0x61...0x7A, 0x30...0x39: scalars.append(Unicode.Scalar(byte))
            default: continue
            }
        }
        return String(scalars)
    }

    /// Fills in the full analysis of the tokens in `range`, the only ones a
    /// changed stretch looks at.
    private static func materialize(_ tokens: inout [Token], _ range: Range<Int>, in text: String) {
        for index in range where !tokens[index].isMaterialized {
            let tokenRange = tokens[index].range
            let slice = text[tokenRange]
            let parts = matchKey(slice)
            tokens[index] = Token(
                range: tokenRange,
                key: parts.key,
                keyString: String(parts.key),
                uppercase: parts.uppercase,
                label: parts.label,
                lettersOnlyCore: parts.lettersOnlyCore,
                core: parts.core,
                isUnspacedScript: containsUnspacedScript(slice)
            )
        }
    }

    private static func matchKey(_ token: Substring) -> (
        key: [Character], uppercase: [Bool], label: [Int], lettersOnlyCore: Bool, core: String
    ) {
        var key: [Character] = []
        var uppercase: [Bool] = []
        var label: [Int] = []
        var core = ""
        var currentLabel = 0
        var separatorPending = false
        var lettersOnly = true
        for character in String(token).precomposedStringWithCanonicalMapping {
            guard isWordCharacter(character) else {
                if !key.isEmpty { separatorPending = true }
                continue
            }
            if separatorPending {
                currentLabel += 1
                separatorPending = false
                lettersOnly = false
            }
            if character.isNumber { lettersOnly = false }
            core.append(character)
            for lowered in String(character).lowercased() {
                key.append(lowered)
                uppercase.append(character.isUppercase)
                label.append(currentLabel)
            }
        }
        return (key, uppercase, label, lettersOnly && !key.isEmpty, core)
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    // MARK: - Alignment

    private struct Hunk {
        let before: Range<Int>
        let after: Range<Int>
    }

    /// Stretches where the two token sequences differ, between tokens whose
    /// keys match.
    private static func changedHunks(_ before: [Token], _ after: [Token]) -> [Hunk] {
        var low = 0
        while low < before.count, low < after.count, before[low].keyString == after[low].keyString {
            low += 1
        }
        var beforeHigh = before.count
        var afterHigh = after.count
        while beforeHigh > low, afterHigh > low,
              before[beforeHigh - 1].keyString == after[afterHigh - 1].keyString {
            beforeHigh -= 1
            afterHigh -= 1
        }
        guard low < beforeHigh || low < afterHigh else { return [] }

        // A diff's cost grows with the square of the number of changed
        // tokens. The multiset difference is a lower bound on that number;
        // a rewrite past the cap is treated as one changed stretch.
        let beforeKeys = before[low..<beforeHigh].map(\.keyString)
        let afterKeys = after[low..<afterHigh].map(\.keyString)
        var balance: [String: Int] = [:]
        for key in beforeKeys { balance[key, default: 0] += 1 }
        for key in afterKeys { balance[key, default: 0] -= 1 }
        let minimumChanges = balance.values.reduce(0) { $0 + abs($1) }
        guard minimumChanges <= maximumDiffChanges else {
            return [Hunk(before: low..<beforeHigh, after: low..<afterHigh)]
        }

        let difference = afterKeys.difference(from: beforeKeys)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in difference {
            switch change {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): inserted.insert(offset)
            }
        }

        var hunks: [Hunk] = []
        var i = 0
        var j = 0
        var hunkBefore = 0
        var hunkAfter = 0
        func closeHunk() {
            if hunkBefore < i || hunkAfter < j {
                hunks.append(Hunk(before: (low + hunkBefore)..<(low + i), after: (low + hunkAfter)..<(low + j)))
            }
        }
        while i < beforeKeys.count || j < afterKeys.count {
            if i < beforeKeys.count, removed.contains(i) {
                i += 1
            } else if j < afterKeys.count, inserted.contains(j) {
                j += 1
            } else {
                closeHunk()
                i += 1
                j += 1
                hunkBefore = i
                hunkAfter = j
            }
        }
        closeHunk()
        return hunks
    }

    private static let maximumDiffChanges = 2_000

    // MARK: - Analysis

    private struct HunkAnalysis {
        var revertHunk = false
        var edits: [(range: Range<String.Index>, text: String)] = []
        var restoredFusions = 0
        var restoredShreds = 0
    }

    private static func analyse(
        _ hunk: Hunk,
        before: [Token],
        after: [Token],
        beforeText: String,
        afterText: String,
        judge: inout WordJudge
    ) -> HunkAnalysis {
        var analysis = HunkAnalysis()
        var editedAfterTokens = Set<Int>()

        var startsByKey: [String: [Int]] = [:]
        var numberStarts: [Int] = []
        var longestKey = 0
        for index in hunk.before where !before[index].key.isEmpty {
            startsByKey[before[index].keyString, default: []].append(index)
            longestKey = max(longestKey, before[index].key.count)
            if isNumberWord(before[index].keyString) { numberStarts.append(index) }
        }

        // Where in the input the output has reached: past the words the
        // last explained token absorbed, or the last output word found
        // unchanged. Alignment is monotonic, so a token is explained by
        // input words near the cursor or near its proportional position.
        var cursor = hunk.before.lowerBound
        for afterIndex in hunk.after {
            let token = after[afterIndex]
            guard token.key.count >= 2, !token.isUnspacedScript else { continue }
            // A token the input already had as a word is not a fusion.
            if let indices = startsByKey[token.keyString] {
                if let position = firstIndex(in: indices, atLeast: cursor),
                   indices[position] - cursor <= nearbyStartRadius {
                    cursor = indices[position] + 1
                }
                continue
            }
            let proportional = hunk.before.lowerBound
                + (afterIndex - hunk.after.lowerBound) * hunk.before.count / max(hunk.after.count, 1)
            guard let explanation = explain(
                token,
                in: before,
                startsByKey: startsByKey,
                numberStarts: numberStarts,
                longestKey: longestKey,
                near: [cursor, proportional]
            ) else { continue }
            cursor = max(cursor, explanation.span.upperBound + 1)

            switch verdict(for: token, explanation: explanation, before: before, judge: &judge) {
            case .allowed:
                continue
            case .restoreWords:
                analysis.edits.append((
                    token.range,
                    restoredText(
                        for: token.range,
                        in: afterText,
                        from: before[explanation.span],
                        source: beforeText
                    )
                ))
                analysis.restoredFusions += 1
                editedAfterTokens.insert(afterIndex)
            case .revertStretch:
                analysis.revertHunk = true
                return analysis
            }
        }

        var afterStartsByKey: [String: [Int]] = [:]
        var longestAfterKey = 0
        for index in hunk.after where !after[index].key.isEmpty {
            afterStartsByKey[after[index].keyString, default: []].append(index)
            longestAfterKey = max(longestAfterKey, after[index].key.count)
        }
        for beforeIndex in hunk.before {
            let word = before[beforeIndex]
            let wordText = beforeText[word.range]
            guard word.key.count >= minimumShreddedWordLength,
                  !word.isUnspacedScript,
                  word.lettersOnlyCore || hasAddressPunctuation(wordText),
                  // Still a word of the output: nothing was split.
                  afterStartsByKey[word.keyString] == nil,
                  let pieces = shredPieces(
                      of: word,
                      in: after,
                      startsByKey: afterStartsByKey,
                      longestKey: longestAfterKey,
                      hunk: hunk.after
                  ),
                  !pieces.contains(where: editedAfterTokens.contains),
                  !isAllowedSplit(
                      of: word,
                      text: wordText,
                      into: pieces.map { analysed(after[$0], in: afterText) },
                      afterText: afterText,
                      judge: &judge
                  )
            else { continue }
            let range = after[pieces.lowerBound].range.lowerBound ..< after[pieces.upperBound].range.upperBound
            analysis.edits.append((
                range,
                restoredText(for: range, in: afterText, from: before[beforeIndex...beforeIndex], source: beforeText)
            ))
            analysis.restoredShreds += 1
            editedAfterTokens.formUnion(pieces)
        }
        return analysis
    }

    // MARK: Fusion

    private struct Explanation {
        /// The input tokens the output token absorbed.
        let span: ClosedRange<Int>
        /// Input tokens whose letters appear in the output token, with the
        /// key positions they cover.
        let letterMatches: [(index: Int, positions: Range<Int>)]
        /// Spoken symbol or number words that became punctuation or digits.
        let convertedWordCount: Int
    }

    /// The longest run of consecutive input tokens that accounts for every
    /// letter and digit of `token`, in order.
    private static func explain(
        _ token: Token,
        in before: [Token],
        startsByKey: [String: [Int]],
        numberStarts: [Int],
        longestKey: Int,
        near centers: [Int]
    ) -> Explanation? {
        var starts: [Int] = []
        if longestKey > 0 {
            for prefixLength in 1...min(token.key.count, longestKey) {
                if let indices = startsByKey[String(token.key[0..<prefixLength])] {
                    starts.append(contentsOf: nearbyStarts(indices, near: centers))
                }
            }
        }
        if token.key.first?.isNumber == true {
            starts.append(contentsOf: nearbyStarts(numberStarts, near: centers))
        }

        var best: Explanation?
        for start in starts {
            guard let explanation = explain(token.key, startingAt: start, in: before) else {
                continue
            }
            let absorbed = explanation.letterMatches.count + explanation.convertedWordCount
            let bestAbsorbed = best.map { $0.letterMatches.count + $0.convertedWordCount } ?? 0
            if absorbed > bestAbsorbed {
                best = explanation
            }
        }
        return best
    }

    /// A changed stretch can hold thousands of candidate starts for one
    /// token (a long rewritten meeting, or a list of spoken numbers that all
    /// became digits), and trying each made the check quadratic. Past this
    /// many, only the starts within `nearbyStartRadius` words of the
    /// token's place in the alignment are tried.
    private static let nearbyStartLimit = 48
    private static let nearbyStartRadius = 24

    /// The entries of the ascending `starts` near any of `centers`, or all of
    /// them when there are few.
    private static func nearbyStarts(_ starts: [Int], near centers: [Int]) -> [Int] {
        guard starts.count > nearbyStartLimit else { return starts }
        var result: [Int] = []
        var taken = Int.min
        for center in centers.sorted() {
            guard var index = firstIndex(in: starts, atLeast: max(center - nearbyStartRadius, taken)) else { continue }
            while index < starts.count, starts[index] <= center + nearbyStartRadius {
                result.append(starts[index])
                taken = starts[index] + 1
                index += 1
            }
        }
        return result
    }

    /// The position in the ascending `values` of the first value at least
    /// `minimum`, by binary search.
    private static func firstIndex(in values: [Int], atLeast minimum: Int) -> Int? {
        var low = 0
        var high = values.count
        while low < high {
            let middle = (low + high) / 2
            if values[middle] < minimum { low = middle + 1 } else { high = middle }
        }
        return low < values.count ? low : nil
    }

    /// The run may continue past the changed stretch: two alignments can be
    /// equally short, and one may pair a word inside the fused run with the
    /// same word later on ("...which is very important. We show").
    private static func explain(
        _ key: [Character],
        startingAt start: Int,
        in before: [Token]
    ) -> Explanation? {
        var position = 0
        var index = start
        var matches: [(index: Int, positions: Range<Int>)] = []
        var converted = 0
        while position < key.count, index < before.count {
            let piece = before[index]
            if piece.keyString.isEmpty {
                index += 1
                continue
            }
            let end = position + piece.keyString.count
            if end <= key.count, key[position..<end].elementsEqual(piece.keyString) {
                matches.append((index, position..<end))
                position = end
                index += 1
                continue
            }
            if isNumberWord(piece.keyString) {
                // "three" may have become "3", "twenty one" "21", "first"
                // "1st": the word takes the digits (and an ordinal suffix)
                // at this point, or nothing when an earlier number word
                // already took them.
                var cursor = position
                while cursor < key.count, key[cursor].isNumber { cursor += 1 }
                if cursor > position {
                    for suffix in ordinalSuffixes {
                        let suffixEnd = cursor + suffix.count
                        if suffixEnd <= key.count, key[cursor..<suffixEnd].elementsEqual(suffix) {
                            cursor = suffixEnd
                            break
                        }
                    }
                }
                position = cursor
                converted += 1
                index += 1
                continue
            }
            if convertedSymbolWords.contains(piece.keyString) {
                converted += 1
                index += 1
                continue
            }
            break
        }
        guard position == key.count, matches.count + converted >= 2 else { return nil }
        return Explanation(
            span: start...(index - 1),
            letterMatches: matches,
            convertedWordCount: converted
        )
    }

    private enum Verdict {
        case allowed
        /// Put the input words back in place of the token.
        case restoreWords
        /// The token's letters changed; revert the whole changed stretch.
        case revertStretch
    }

    private static func verdict(
        for token: Token,
        explanation: Explanation,
        before: [Token],
        judge: inout WordJudge
    ) -> Verdict {
        let matches = explanation.letterMatches
        let units = wordUnits(matches, in: token, before: before)
        let isPureConcatenation = explanation.convertedWordCount == 0

        if token.lettersOnlyCore {
            let violation: Bool
            if matches.count >= minimumFusedTokenCount,
               matches.count > maximumLegitimateFragmentCount || token.key.count > maximumLegitimateMergedLength {
                violation = true
            } else {
                switch judge.policy.joins {
                case .bounded:
                    violation = false
                case .none:
                    violation = units.total >= 2
                case .realWordsOnly:
                    violation = matches.count >= 2 && !isAllowedJoin(
                        token,
                        matches: matches,
                        before: before,
                        judge: &judge
                    )
                }
            }
            guard violation else { return .allowed }
            return isPureConcatenation ? .restoreWords : .revertStretch
        }

        guard matches.count >= 2 else { return .allowed }
        if units.total > maximumAbsorbedWordCount { return .revertStretch }
        for (label, count) in units.perLabel where count > judge.policy.maximumWordsPerLabel {
            // A camel-cased label ("WordBoundaryGuard.swift") is an
            // identifier someone wrote that way, not words that lost spaces.
            if !isIdentifierCased(token, label: label, matches: matches) { return .revertStretch }
        }
        return .allowed
    }

    /// Input words counted toward the bounds, in total and per label of
    /// the output token: a run of single letters ("A P I") is one spelled
    /// word, and digits count for nothing.
    private static func wordUnits(
        _ matches: [(index: Int, positions: Range<Int>)],
        in token: Token,
        before: [Token]
    ) -> (total: Int, perLabel: [Int: Int]) {
        var total = 0
        var perLabel: [Int: Int] = [:]
        var previousWasSingleLetter = false
        var previousLabels: Set<Int> = []
        for match in matches {
            let piece = before[match.index]
            guard piece.keyString.contains(where: \.isLetter) else {
                previousWasSingleLetter = false
                previousLabels = []
                continue
            }
            let labels = Set(match.positions.map { token.label[$0] })
            let isSingleLetter = piece.keyString.count == 1
            let continuesSpelling = isSingleLetter && previousWasSingleLetter
            if !continuesSpelling { total += 1 }
            for label in labels where !(continuesSpelling && previousLabels.contains(label)) {
                perLabel[label, default: 0] += 1
            }
            previousWasSingleLetter = isSingleLetter
            previousLabels = labels
        }
        return (total, perLabel)
    }

    /// Every word after the first in `label` starts with a capital where it
    /// joins the one before: "WordBoundaryGuard", "useWordBoundary".
    private static func isIdentifierCased(
        _ token: Token,
        label: Int,
        matches: [(index: Int, positions: Range<Int>)]
    ) -> Bool {
        let starts = matches.map(\.positions.lowerBound).filter { token.label[$0] == label }
        guard starts.count >= 2 else { return false }
        return starts.dropFirst().allSatisfy { token.uppercase[$0] }
    }

    /// A letters-only join a stage other than the user's own mappings may
    /// make: a real word or known term ("every thing" -> "everything"), a
    /// spelled acronym ("A P I" -> "API"), or a camel-cased identifier.
    private static func isAllowedJoin(
        _ token: Token,
        matches: [(index: Int, positions: Range<Int>)],
        before: [Token],
        judge: inout WordJudge
    ) -> Bool {
        if matches.allSatisfy({ before[$0.index].keyString.count == 1 }) { return true }
        if isIdentifierCased(token, label: 0, matches: matches) { return true }
        return judge.isKnownWord(token.core)
    }

    // MARK: Splits

    private static func shredPieces(
        of word: Token,
        in after: [Token],
        startsByKey: [String: [Int]],
        longestKey: Int,
        hunk: Range<Int>
    ) -> ClosedRange<Int>? {
        guard longestKey > 0 else { return nil }
        for prefixLength in 1...min(word.key.count - 1, longestKey) {
            guard let starts = startsByKey[String(word.key[0..<prefixLength])] else { continue }
            for start in starts {
                var consumed = 0
                var index = start
                while consumed < word.key.count, index < after.count {
                    // Past the stretch too, for the same reason as `explain`.
                    let piece = after[index].keyString
                    guard !piece.isEmpty else { break }
                    let end = consumed + piece.count
                    guard end <= word.key.count, word.key[consumed..<end].elementsEqual(piece) else { break }
                    consumed = end
                    index += 1
                }
                if consumed == word.key.count, index - start >= minimumShredPieceCount {
                    return start...(index - 1)
                }
            }
        }
        return nil
    }

    // MARK: Re-cut segments

    /// Fillers a cleanup may drop next to a re-cut, skipped when lining up
    /// a stretch's letters.
    private static let droppableFillerKeys: Set<String> = [
        "um", "umm", "uh", "uhh", "er", "ah", "hmm", "hm", "mhm", "erm", "uhm",
    ]

    /// The smallest run of input words and output tokens that hold the same
    /// letters, inside a stretch where only spaces moved.
    private struct Segment {
        let hunk: Int
        let before: [Int]
        let after: Range<Int>
    }

    typealias Edit = (range: Range<String.Index>, text: String)

    /// Edits, keyed by changed stretch, that put back words a transform
    /// re-cut at new places. Pieces of neighbouring words glued together
    /// ("compute or editing" → "comp ute ored it in g…") line up with no
    /// single input word, so the per-word shred check never sees them.
    ///
    /// A stretch whose letters stayed the same (fillers it dropped aside) is
    /// cut into segments at the boundaries both sides share. A segment of
    /// several input words and several output tokens has boundaries that
    /// cross: a repair either joins pieces into a word or splits a run into
    /// words, never both at once. It is put back when one of its pieces is
    /// not a word. Once the text shows such a re-cut, a plain split is put
    /// back too unless `CollapsedRunRepair` would make it or every piece is
    /// a common word ("may be", "will send"), provided it sits in a stretch
    /// with a re-cut ("comp ute") or leaves a piece or word the dictionary
    /// does not know ("Tela" → "tel a"). Without a dictionary
    /// nothing is judged. Punctuation inside a segment put back is not
    /// carried over; the punctuation around it is.
    private static func recutSegmentEdits(
        _ hunks: [Hunk],
        before: inout [Token],
        after: inout [Token],
        beforeText: String,
        afterText: String,
        judge: inout WordJudge
    ) -> [Int: [Edit]] {
        var crossing: [Segment] = []
        var splits: [Segment] = []
        for (hunkIndex, hunk) in hunks.enumerated() where !hunk.before.isEmpty && !hunk.after.isEmpty {
            let afterLetters = after[hunk.after].map(\.keyString).joined()
            var words = hunk.before.filter { !before[$0].keyString.isEmpty }
            if words.map({ before[$0].keyString }).joined() != afterLetters {
                // Fillers and repeated words ("the the") a cleanup dropped.
                var kept: [Int] = []
                for index in words {
                    let key = before[index].keyString
                    if droppableFillerKeys.contains(key) { continue }
                    if let last = kept.last, before[last].keyString == key { continue }
                    kept.append(index)
                }
                words = kept
                guard words.map({ before[$0].keyString }).joined() == afterLetters else { continue }
            }
            guard !words.isEmpty else { continue }

            var i = 0
            var j = hunk.after.lowerBound
            var segmentStart = (i, j)
            var beforeEnd = 0
            var afterEnd = 0
            while i < words.count || j < hunk.after.upperBound {
                if i < words.count, beforeEnd <= afterEnd || j == hunk.after.upperBound {
                    beforeEnd += before[words[i]].keyString.count
                    i += 1
                } else {
                    afterEnd += after[j].keyString.count
                    j += 1
                }
                guard beforeEnd == afterEnd else { continue }
                let segment = Segment(
                    hunk: hunkIndex,
                    before: Array(words[segmentStart.0..<i]),
                    after: segmentStart.1..<j
                )
                segmentStart = (i, j)
                let wordCount = segment.before.count
                let pieceCount = after[segment.after].filter { !$0.keyString.isEmpty }.count
                if wordCount >= 2, pieceCount >= 2 {
                    crossing.append(segment)
                } else if wordCount == 1, pieceCount >= 2 {
                    splits.append(segment)
                }
            }
        }
        guard !crossing.isEmpty, judge.hasDictionary() else { return [:] }

        var edits: [Int: [Edit]] = [:]
        var recutHunks = Set<Int>()
        func putBack(_ segment: Segment) {
            let range = after[segment.after.lowerBound].range.lowerBound
                ..< after[segment.after.upperBound - 1].range.upperBound
            let words = ArraySlice(segment.before.map { before[$0] })
            edits[segment.hunk, default: []].append(
                (range, restoredText(for: range, in: afterText, from: words, source: beforeText))
            )
        }
        func isNonWordPiece(_ token: Token) -> Bool {
            guard token.lettersOnlyCore else { return false }
            if token.key.count == 1 { return !judge.isStandaloneLetter(token.core) }
            return !judge.isDictionaryWord(token.core)
        }

        for segment in crossing {
            materialize(&before, hunks[segment.hunk].before, in: beforeText)
            materialize(&after, hunks[segment.hunk].after, in: afterText)
            // Only prose: spaces moved around code, numbers or addresses
            // ("result = max(x,y)" → "result=max(x, y)") are formatting.
            let pieces = after[segment.after].filter { !$0.keyString.isEmpty }
            guard segment.before.allSatisfy({ before[$0].lettersOnlyCore && before[$0].core.allSatisfy(\.isLetter) }),
                  pieces.allSatisfy({ $0.lettersOnlyCore && $0.core.allSatisfy(\.isLetter) }),
                  pieces.contains(where: isNonWordPiece)
            else { continue }
            putBack(segment)
            recutHunks.insert(segment.hunk)
        }
        guard !recutHunks.isEmpty else { return [:] }

        for segment in splits {
            materialize(&before, hunks[segment.hunk].before, in: beforeText)
            materialize(&after, hunks[segment.hunk].after, in: afterText)
            let word = before[segment.before[0]]
            let pieces = after[segment.after].filter { !$0.keyString.isEmpty }
            guard word.lettersOnlyCore,
                  !hasAddressPunctuation(beforeText[word.range]),
                  !judge.allowsSplit(of: word.core, into: pieces.map(\.core))
            else { continue }
            // A split into common words ("may be", "will send") is a
            // cleanup's; one into rarer words ("comp ute") is the shredder's.
            guard !pieces.allSatisfy({ judge.isCommonWord($0.core) }) else { continue }
            let suspicious = recutHunks.contains(segment.hunk)
                || !judge.isDictionaryWord(word.core)
                || pieces.contains(where: isNonWordPiece)
            if suspicious { putBack(segment) }
        }
        return edits
    }

    /// A word may be split only by the rules `CollapsedRunRepair` splits a
    /// collapsed run with, judged here on what the stage produced rather
    /// than trusted from whichever stage split it: the word was not a word
    /// or term, every piece is one, and the pieces read as a sentence. An
    /// address, path, hashtag or handle stays whole, except prose fused in
    /// front of an email address.
    private static func isAllowedSplit(
        of word: Token,
        text wordText: Substring,
        into pieces: [Token],
        afterText: String,
        judge: inout WordJudge
    ) -> Bool {
        if word.lettersOnlyCore, !hasAddressPunctuation(wordText) {
            return judge.allowsSplit(of: word.core, into: pieces.map(\.core))
        }
        guard CollapsedRunRepair.tokenShape(of: wordText) == .emailWithLeadingLetters,
              let address = pieces.last,
              pieces.dropLast().allSatisfy({ $0.lettersOnlyCore && $0.core.allSatisfy(\.isLetter) })
        else { return false }
        // The letters the address kept in front of its "@".
        let addressText = afterText[address.range]
        guard let at = addressText.firstIndex(of: "@") else { return false }
        let localPart = addressText[..<at].drop(while: { !isWordCharacter($0) })
        guard !localPart.isEmpty, localPart.allSatisfy(\.isLetter) else { return false }
        let localLetters = String(wordText.drop(while: { !isWordCharacter($0) }).prefix(while: { $0 != "@" }))
        guard localLetters.allSatisfy(\.isLetter) else { return false }
        return judge.allowsProseSplit(
            of: localLetters,
            into: pieces.dropLast().map(\.core),
            localPart: String(localPart)
        )
    }

    /// The token holds punctuation of an address, path, file name, hashtag
    /// or handle: `@`, `#` anywhere, or `.`, `/`, `_`, `-` between its
    /// letters and digits.
    private static func hasAddressPunctuation(_ token: Substring) -> Bool {
        if token.contains(where: { $0 == "@" || $0 == "#" }) { return true }
        guard let first = token.firstIndex(where: isWordCharacter),
              let last = token.lastIndex(where: isWordCharacter)
        else { return false }
        return token[first...last].contains { $0 == "." || $0 == "/" || $0 == "_" || $0 == "-" || $0 == "\\" }
    }

    /// `token` with its full analysis, for tokens past the changed stretch.
    private static func analysed(_ token: Token, in text: String) -> Token {
        guard !token.isMaterialized else { return token }
        var tokens = [token]
        materialize(&tokens, 0..<1, in: text)
        return tokens[0]
    }

    // MARK: - Restoration

    /// `before`'s words for the span with their own casing and inner
    /// punctuation, wrapped in the punctuation `after` gave the changed text
    /// (a sentence period the formatter added, an opening quote). A capital
    /// the formatter gave its first letter is kept.
    private static func restoredText(
        for changed: Range<String.Index>,
        in after: String,
        from span: ArraySlice<Token>,
        source before: String
    ) -> String {
        let fusedText = after[changed]
        let leading = fusedText.prefix(while: { !isWordCharacter($0) })
        let trailing = String(fusedText.reversed().prefix(while: { !isWordCharacter($0) }).reversed())

        var words = span.map { String(before[$0.range]) }
        if let first = words.first {
            words[0] = String(first.drop(while: { !isWordCharacter($0) }))
        }
        if let last = words.last {
            let trimmed = last.reversed().drop(while: { !isWordCharacter($0) })
            words[words.count - 1] = String(trimmed.reversed())
        }
        var restored = words.filter { !$0.isEmpty }.joined(separator: " ")

        if fusedText.first(where: isWordCharacter)?.isUppercase == true,
           let firstLetter = restored.firstIndex(where: isWordCharacter),
           restored[firstLetter].isLowercase {
            restored.replaceSubrange(
                firstLetter...firstLetter,
                with: restored[firstLetter].uppercased()
            )
        }
        return leading + restored + trailing
    }

    // MARK: - Word lists

    /// Spoken words that become punctuation inside addresses, paths and
    /// numbers, in the languages ITN and the cloud cleanup handle.
    private static let convertedSymbolWords: Set<String> = [
        "dot", "at", "slash", "backslash", "dash", "hyphen", "underscore",
        "plus", "colon", "point", "period", "comma", "hash", "hashtag",
        "ampersand", "tilde", "percent", "dollar", "dollars", "euro", "euros",
        "cent", "cents", "pound", "pounds", "punkt", "punto", "ponto", "arobase",
        "arroba", "chiocciola", "apenstaartje", "klammeraffe", "strich", "tiret",
        "guion", "trattino", "barra", "schrägstrich", "unterstrich",
    ]

    private static let ordinalSuffixes: [[Character]] = [
        Array("st"), Array("nd"), Array("rd"), Array("th"),
    ]

    private static func isNumberWord(_ key: String) -> Bool {
        if !key.isEmpty, key.allSatisfy(\.isNumber) { return true }
        return numberWords.contains(key)
    }

    private static let numberWords: Set<String> = {
        var words = Set(NumberWords.singleDigits.keys)
        words.formUnion(NumberWords.teens.keys)
        words.formUnion(NumberWords.tens.keys)
        words.formUnion([
            "hundred", "thousand", "million", "billion", "trillion", "double", "triple",
            "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth",
            "ninth", "tenth", "eleventh", "twelfth", "thirteenth", "fourteenth",
            "fifteenth", "sixteenth", "seventeenth", "eighteenth", "nineteenth",
            "twentieth", "thirtieth",
        ])
        // "o" and "oh" stay letters: "o" is a spelled letter far more often.
        words.remove("o")
        return words
    }()

    // MARK: - Word judgments

    /// Spell-checked and term-based word decisions for one comparison. Asked
    /// only about tokens that already look fused or split, so a dictation with
    /// no such token never reaches the spell checker.
    private struct WordJudge {
        let policy: Policy
        private let text: String
        private var resolvedSpellLanguage: FragmentedWordRepair.SpellLanguage?
        private var lexicon: CollapsedRunRepair.Lexicon?
        private var answers: [String: Bool] = [:]

        init(policy: Policy, text: String) {
            self.policy = policy
            self.text = text
        }

        private mutating func spellLanguage() -> FragmentedWordRepair.SpellLanguage {
            if let resolvedSpellLanguage { return resolvedSpellLanguage }
            let language = FragmentedWordRepair.spellLanguage(language: policy.language, text: text)
            resolvedSpellLanguage = language
            return language
        }

        private mutating func splitLexicon() -> CollapsedRunRepair.Lexicon {
            if let lexicon { return lexicon }
            let made = CollapsedRunRepair.Lexicon(language: policy.language, text: text, termKeys: policy.knownTermKeys)
            lexicon = made
            return made
        }

        private func isTerm(_ text: String) -> Bool {
            policy.knownTermKeys.contains(
                text.precomposedStringWithCanonicalMapping.lowercased().filter { $0.isLetter || $0.isNumber }
            )
        }

        /// The token is a word or term in its own right, or no dictionary can
        /// tell. Only the dictation language's own dictionary judges: the
        /// English one never stands in for a language macOS cannot check.
        /// Without a chosen language English is asked as well, since names
        /// and product words are often English in other languages' speech.
        mutating func isKnownWord(_ core: String) -> Bool {
            if isTerm(core) { return true }
            guard let locale = spellLanguage().locale else { return true }
            let key = "W:" + core
            if let answer = answers[key] { return answer }
            var locales = [locale]
            if !FragmentedWordRepair.isExplicitLanguage(policy.language), locale != "en" {
                locales.append("en")
            }
            let answer = core.allSatisfy(\.isLetter)
                && FragmentedWordRepair.isJoinableWholeWord(core, locales: locales)
            answers[key] = answer
            return answer
        }

        /// A single letter that may be a word by itself ("a", "I"). Only the
        /// English list is known; in other languages ("è", "y") every
        /// letter may be one.
        mutating func isStandaloneLetter(_ letter: String) -> Bool {
            guard spellLanguage().locale == "en" else { return true }
            return FragmentedWordRepair.isStandaloneWord(letter, locales: ["en"])
        }

        /// A short, function or frequent word of the text's language, or a
        /// term. Rarer words are the ones a shredder leaves behind.
        mutating func isCommonWord(_ word: String) -> Bool {
            if isTerm(word) { return true }
            return splitLexicon().isListedWord(word)
        }

        /// A dictionary can judge words of this text.
        mutating func hasDictionary() -> Bool {
            spellLanguage().locale != nil
        }

        /// The dictation language's dictionary, or the user's terms, know
        /// `core` as a word. Unlike `isKnownWord`, false when no dictionary
        /// can tell: a re-cut is only proven by words a dictionary vouches for.
        mutating func isDictionaryWord(_ core: String) -> Bool {
            if isTerm(core) { return true }
            guard spellLanguage().locale != nil else { return false }
            return isKnownWord(core)
        }

        /// Splitting the letters-only `word` into `pieces` is a split
        /// `CollapsedRunRepair` would make.
        mutating func allowsSplit(of word: String, into pieces: [String]) -> Bool {
            var lexicon = splitLexicon()
            defer { self.lexicon = lexicon }
            return lexicon.allowsSplit(of: word, into: pieces)
        }

        /// Splitting prose off the front of an email address is a split
        /// `CollapsedRunRepair` would make.
        mutating func allowsProseSplit(of localFragment: String, into prose: [String], localPart: String) -> Bool {
            var lexicon = splitLexicon()
            defer { self.lexicon = lexicon }
            return lexicon.allowsProseSplit(of: localFragment, into: prose, localPart: localPart)
        }
    }
}
