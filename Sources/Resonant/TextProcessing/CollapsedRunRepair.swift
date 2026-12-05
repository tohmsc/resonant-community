import AppKit
import Defaults
import Foundation

/// Detects and repairs "collapsed" ASR output where SentencePiece word
/// boundaries (▁) were lost, fusing entire phrases into a single run.
///
/// This typically happens when the TDT decoder encounters emails, URLs,
/// or technical terms and switches into sub-word-only mode for the entire
/// utterance, producing output like "Iwanttousemyemail@example.com".
///
/// A run is re-split by dynamic programming over candidate words that are
/// valid in the dictation's language: the spell checker for that language
/// (memoised and length-bounded), the user's dictionary and vocabulary terms,
/// names on screen, and per-language word lists. Among full splits the one
/// with the fewest and most common words wins.
///
/// A long token is far more often a real word (a German compound, a name, a
/// product) than a sentence that lost its spaces, and splitting a word is as
/// bad as fusing a sentence. So a split is kept only on positive evidence:
/// - every letter belongs to an accepted word, and words of three letters or
///   fewer come from the per-language lists, never from the spell checker
///   alone (it accepts "sun" in "Arbeitsunfähigkeitsbescheinigung");
/// - the token is not itself a word or term;
/// - all words come from one language. With the dictation language unknown
///   and too little text to detect it, each of the user's languages is
///   tried on its own, and the languages that accept a split must agree;
/// - the words read as prose. In a compounding language that takes function
///   words (articles, pronouns, conjunctions, auxiliaries) in the proportion
///   sentences have them, since a compound has none, or one linking piece.
///   Elsewhere three or more words with a function word or preposition
///   among them are enough; content words alone are a name.
///
/// Addresses, paths, hashtags and handles are never segmented, except prose
/// fused in front of an email address. A language macOS has no dictionary
/// for is left alone. When token timings are available, a boundary may only
/// fall where one sub-word piece ends and the next begins, and a pause
/// between pieces favours a boundary there. Scripts written without spaces
/// are left alone.
enum CollapsedRunRepair {

    /// Minimum length of a whitespace-free run before we attempt repair.
    private static let minRunLength = 10

    /// Minimum length of a letter-only fragment to attempt segmentation.
    private static let minFragmentLength = 6

    /// Longest candidate word in a split. Long enough for German compounds
    /// ("Datenschutzgrundverordnung"), and well under the spell checker's
    /// fail-open length.
    private static let maxWordLength = 30

    /// A split of a run longer than this needs at least
    /// `minimumLongRunWordCount` words: a long compound splits into two or
    /// three content words, a sentence into many words.
    private static let longRunLength = 20
    private static let minimumLongRunWordCount = 4

    /// A pause this long between two sub-word pieces is evidence of a word
    /// boundary between them.
    private static let boundaryPauseSeconds = 0.15

    /// Email addresses are especially prone to losing whitespace around the
    /// domain separator, e.g. `mail@example. com`.
    private static let emailAddressPattern = try! NSRegularExpression(
        pattern: #"\b[A-Z0-9._%+\-]+\s*@\s*[A-Z0-9\-]+(?:\s*\.\s*[A-Z0-9\-]+)+\b"#,
        options: [.caseInsensitive]
    )

    // MARK: - Public

    /// - Parameters:
    ///   - language: The dictation language, or nil to detect it.
    ///   - knownTerms: The user's dictionary and vocabulary terms and names
    ///     on screen. Each counts as a word.
    ///   - timings: Token timings that align with `text`, when known.
    ///   - userLanguages: The languages to try when `language` is nil and
    ///     the text is too short to detect one; nil asks the system (see
    ///     `Lexicon.userLanguages()`).
    static func repair(
        _ text: String,
        language: String? = nil,
        knownTerms: [String] = [],
        timings: [TranscriptTokenTiming] = [],
        userLanguages: [String]? = nil
    ) -> String {
        var result = text

        if text.count >= minRunLength {
            let runs = collapsedRuns(in: text)
            var lexicon = Lexicon(
                language: language,
                text: text,
                termKeys: WordBoundaryGuard.termKeys(knownTerms),
                userLanguages: userLanguages
            )
            // A language without a dictionary cannot be judged, and English
            // must not judge it in its place.
            if !runs.isEmpty, lexicon.canJudge {
                let pieceEdges = subwordPieceEdges(in: text, timings: timings)
                for run in runs.reversed() {
                    let runText = String(result[run.range])
                    if let fixed = segmentCollapsedRun(
                        runText,
                        pieceEdges: pieceEdges?[run.tokenIndex],
                        lexicon: &lexicon
                    ) {
                        result.replaceSubrange(run.range, with: fixed)
                    }
                }
            }
        }

        return repairEmailAddressWhitespace(in: result)
    }

    // MARK: - Run detection

    /// Non-whitespace runs of at least `minRunLength` characters, with the
    /// index of the whitespace token each one is.
    private static func collapsedRuns(in text: String) -> [(range: Range<String.Index>, tokenIndex: Int)] {
        var runs: [(range: Range<String.Index>, tokenIndex: Int)] = []
        var runStart: String.Index?
        var runLength = 0
        var tokenIndex = -1

        for idx in text.indices {
            if text[idx].isWhitespace {
                if let start = runStart, runLength >= minRunLength {
                    runs.append((start..<idx, tokenIndex))
                }
                runStart = nil
                runLength = 0
            } else {
                if runStart == nil {
                    runStart = idx
                    tokenIndex += 1
                }
                runLength += 1
            }
        }
        if let start = runStart, runLength >= minRunLength {
            runs.append((start..<text.endIndex, tokenIndex))
        }
        return runs
    }

    // MARK: - Segmentation

    /// What a whitespace token is, for deciding whether its letters may be
    /// segmented at all.
    enum TokenShape: Equatable {
        /// Ordinary text: its long letter fragments may be segmented.
        case text
        /// An email address, URL, dotted domain or file name, path, hashtag
        /// or @handle. Its letters are someone's chosen name and are never
        /// segmented.
        case address
        /// Letters directly followed by "@" at the start of the token: prose
        /// fused in front of an email address ("Iwanttousemyemail@…").
        case emailWithLeadingLetters
    }

    /// Classifies a whitespace token by its punctuation.
    static func tokenShape<S: StringProtocol>(of token: S) -> TokenShape {
        let characters = Array(token)
        guard let first = characters.firstIndex(where: { $0.isLetter || $0.isNumber }),
              let last = characters.lastIndex(where: { $0.isLetter || $0.isNumber })
        else { return .text }
        if characters[..<first].contains(where: { $0 == "#" || $0 == "@" }) { return .address }
        let core = characters[first...last]
        if let at = core.firstIndex(of: "@") {
            let local = core[core.startIndex..<at]
            return !local.isEmpty && local.allSatisfy(\.isLetter) ? .emailWithLeadingLetters : .address
        }
        if core.contains(where: { $0 == "/" || $0 == "\\" || $0 == "_" || $0 == "#" }) { return .address }
        // A dot between two letters or digits: "example.com", "notes.md".
        // A sentence period sits at the end of the token, outside the core.
        for index in core.indices.dropFirst().dropLast() where core[index] == "." {
            let before = core[index - 1]
            let after = core[index + 1]
            if (before.isLetter || before.isNumber) && (after.isLetter || after.isNumber) { return .address }
        }
        return .text
    }

    /// Splits a collapsed run into letter-only fragments and non-letter
    /// separators, segments the long letter fragments, and reassembles.
    private static func segmentCollapsedRun(
        _ run: String,
        pieceEdges: [PieceEdge]?,
        lexicon: inout Lexicon
    ) -> String? {
        guard !WordBoundaryGuard.containsUnspacedScript(run) else { return nil }
        let shape = tokenShape(of: run)
        guard shape != .address else { return nil }

        var fragments: [(text: String, isLetters: Bool, alphanumericOffset: Int)] = []
        var current = ""
        var currentIsLetters: Bool?
        var currentOffset = 0
        var alphanumericCount = 0

        for ch in run {
            let isLetter = ch.isLetter
            if let prev = currentIsLetters, isLetter != prev {
                fragments.append((current, prev, currentOffset))
                current = String(ch)
                currentIsLetters = isLetter
                currentOffset = alphanumericCount
            } else {
                current.append(ch)
                currentIsLetters = isLetter
            }
            alphanumericCount += alphanumericWidth(of: ch)
        }
        if !current.isEmpty, let isLetters = currentIsLetters {
            fragments.append((current, isLetters, currentOffset))
        }

        // In front of an email address only the letters before "@" may be
        // segmented, and the last word stays with the address as its local
        // part.
        let emailLocalFragment = shape == .emailWithLeadingLetters
            ? fragments.firstIndex(where: \.isLetters)
            : nil

        var anyChanged = false
        var output: [String] = []

        for (index, fragment) in fragments.enumerated() {
            if fragment.isLetters,
               shape == .text || index == emailLocalFragment,
               fragment.text.count >= minFragmentLength,
               isSegmentationCandidate(fragment.text),
               !lexicon.isProtectedWholeWord(fragment.text) {
                let edges = pieceEdges.map { edges in
                    fragmentEdges(edges, offset: fragment.alphanumericOffset, length: fragment.text.count)
                }
                if let words = lexicon.agreedSegmentation(
                    of: fragment.text,
                    edges: edges,
                    beforeAddress: index == emailLocalFragment
                ) {
                    output.append(words.joined(separator: " "))
                    anyChanged = true
                    continue
                }
            }
            output.append(fragment.text)
        }

        return anyChanged ? output.joined() : nil
    }

    /// Shape checks on a full split, on top of every word being valid.
    private static func isAcceptableCollapsedPhrase(_ words: [String], fragmentLength: Int) -> Bool {
        guard words.count >= 3 else { return false }

        // Real collapsed phrases usually contain at least two substantial
        // words. Single words with productive suffixes otherwise look like
        // plausible phrases: `production` -> `product i on`,
        // `visualization` -> `visual iz at i on`.
        let lowercased = words.map { $0.lowercased() }
        if fragmentLength < longRunLength,
           let first = lowercased.first,
           first.count >= 5,
           lowercased.dropFirst().allSatisfy({ $0.count <= 3 }) {
            return false
        }
        return true
    }

    /// Skip mixed-case identifiers like `WorkspaceSyncEngine` so we don't
    /// "repair" deliberate technical terms the user dictated as one token.
    private static func isSegmentationCandidate(_ fragment: String) -> Bool {
        let uppercaseIndices = fragment.indices.filter { fragment[$0].isUppercase }
        guard !uppercaseIndices.isEmpty else { return true }
        guard uppercaseIndices.count == 1, uppercaseIndices[0] == fragment.startIndex else {
            return false
        }
        let next = fragment.index(after: fragment.startIndex)
        return fragment[next...].allSatisfy { !$0.isUppercase }
    }

    private static func repairEmailAddressWhitespace(in text: String) -> String {
        let matches = emailAddressPattern.matches(
            in: text,
            range: NSRange(text.startIndex..., in: text)
        )
        guard !matches.isEmpty else { return text }

        var result = text
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let candidate = String(result[range])
            let fixed = candidate
                .replacingOccurrences(
                    of: #"\s*@\s*"#,
                    with: "@",
                    options: .regularExpression
                )
                .replacingOccurrences(
                    of: #"\s*\.\s*"#,
                    with: ".",
                    options: .regularExpression
                )
            result.replaceSubrange(range, with: fixed)
        }

        return result
    }

    // MARK: - DP word break

    /// The full split of `chars` into accepted words with the lowest cost:
    /// fewest words, common words over rare ones, then longer words, and
    /// boundaries at a pause between pieces over boundaries without one.
    /// Every word comes from one language's lexicon (`language`, an index
    /// into `lexicon.languages`). Returns nil when no split covers every
    /// letter.
    fileprivate static func bestSegmentation(
        _ chars: [Character],
        edges: [PieceEdge]?,
        lexicon: inout Lexicon,
        language: Int
    ) -> [String]? {
        if let edges, !edges.isEmpty,
           let constrained = bestSegmentation(chars, allowedEdges: edges, lexicon: &lexicon, language: language) {
            return constrained
        }
        // Without timings, or when the pieces do not allow a full split
        // (the decoder's pieces need not end where words end), any boundary
        // is allowed.
        return bestSegmentation(chars, allowedEdges: nil, lexicon: &lexicon, language: language)
    }

    private static func bestSegmentation(
        _ chars: [Character],
        allowedEdges: [PieceEdge]?,
        lexicon: inout Lexicon,
        language: Int
    ) -> [String]? {
        let n = chars.count
        guard n > 0 else { return nil }
        // Lowercasing can change a character's length; then each character
        // is lowercased on its own and keeps its first character.
        let lowered = Array(String(chars).lowercased())
        let lowerChars = lowered.count == n
            ? lowered
            : chars.map { String($0).lowercased().first ?? $0 }

        var allowed: [Bool]?
        var paused = [Bool](repeating: false, count: n + 1)
        if let allowedEdges {
            var mask = [Bool](repeating: false, count: n + 1)
            mask[0] = true
            mask[n] = true
            for edge in allowedEdges where edge.offset > 0 && edge.offset < n {
                mask[edge.offset] = true
                paused[edge.offset] = edge.pause >= boundaryPauseSeconds
            }
            allowed = mask
        }

        struct Entry: Comparable {
            var cost: Int
            var squares: Int
            static func < (lhs: Entry, rhs: Entry) -> Bool {
                lhs.cost != rhs.cost ? lhs.cost < rhs.cost : lhs.squares > rhs.squares
            }
        }

        var best = [Entry?](repeating: nil, count: n + 1)
        var wordStart = [Int](repeating: -1, count: n + 1)
        best[0] = Entry(cost: 0, squares: 0)

        for start in 0..<n {
            guard let entry = best[start] else { continue }
            if let allowed, !allowed[start] { continue }
            for end in (start + 1)...min(n, start + maxWordLength) {
                if let allowed, !allowed[end] { continue }
                let length = end - start
                guard let wordCost = lexicon.cost(of: String(lowerChars[start..<end]), in: language) else {
                    continue
                }
                // A boundary at a pause between pieces is cheaper than one
                // inside fluent speech.
                let pauseBonus = end < n && paused[end] ? Lexicon.pauseBonus : 0
                let candidate = Entry(
                    cost: entry.cost + wordCost - pauseBonus,
                    squares: entry.squares + length * length
                )
                if best[end].map({ candidate < $0 }) ?? true {
                    best[end] = candidate
                    wordStart[end] = start
                }
            }
        }
        guard best[n] != nil else { return nil }

        var boundaries: [Int] = []
        var position = n
        while position > 0 {
            let start = wordStart[position]
            guard start >= 0 else { return nil }
            boundaries.append(start)
            position = start
        }
        boundaries.reverse()
        var words: [String] = []
        for (index, start) in boundaries.enumerated() {
            let end = index + 1 < boundaries.count ? boundaries[index + 1] : n
            words.append(String(chars[start..<end]))
        }
        return words
    }

    // MARK: - Token timings

    /// Where one sub-word piece ends and the next begins inside a token,
    /// counted in the token's letters and digits, with the pause there.
    fileprivate struct PieceEdge {
        let offset: Int
        let pause: Double
    }

    /// Piece edges for every whitespace token of `text`, or nil when the
    /// timings do not align with it.
    private static func subwordPieceEdges(
        in text: String,
        timings: [TranscriptTokenTiming]
    ) -> [[PieceEdge]]? {
        guard !timings.isEmpty else { return nil }
        let words = text.split(whereSeparator: \.isWhitespace)
        var result: [[PieceEdge]] = []
        result.reserveCapacity(words.count)
        var tokenIndex = 0
        for word in words {
            let target = normalizedForAlignment(String(word))
            var edges: [PieceEdge] = []
            guard !target.isEmpty else {
                result.append(edges)
                continue
            }
            var accumulated = 0
            var previousEnd: Double?
            while tokenIndex < timings.count, accumulated < target.count {
                let timing = timings[tokenIndex]
                tokenIndex += 1
                let piece = normalizedForAlignment(timing.token)
                guard !piece.isEmpty else { continue }
                if accumulated > 0 {
                    edges.append(PieceEdge(
                        offset: accumulated,
                        pause: max(0, timing.startTime - (previousEnd ?? timing.startTime))
                    ))
                }
                accumulated += piece.count
                previousEnd = timing.endTime
            }
            guard accumulated == target.count else { return nil }
            result.append(edges)
        }
        return result
    }

    private static func fragmentEdges(_ edges: [PieceEdge], offset: Int, length: Int) -> [PieceEdge] {
        edges.compactMap { edge in
            let local = edge.offset - offset
            guard local > 0, local < length else { return nil }
            return PieceEdge(offset: local, pause: edge.pause)
        }
    }

    private static func normalizedForAlignment(_ text: String) -> String {
        String(text.lowercased().filter { alphanumericWidth(of: $0) > 0 })
    }

    private static func alphanumericWidth(of character: Character) -> Int {
        character.isLetter || character.isNumber ? 1 : 0
    }

    // MARK: - Lexicon

    /// Languages that write compounds as one word. A long token in one of
    /// them is far more often a compound than a fused sentence.
    private static let compoundingLanguages: Set<String> = [
        "de", "nl", "sv", "da", "nb", "nn", "no", "fi", "hu", "et", "tr", "is",
    ]

    /// Most languages a split is tried in when the dictation language is
    /// not known.
    private static let maximumCandidateLanguages = 3

    /// Word decisions for one text, memoised: which strings may be a word of
    /// a split, at what cost, and whether a split reads as a sentence.
    /// `WordBoundaryGuard` judges every split a stage makes with the same
    /// rules, so a split this repair would refuse is undone whoever made it.
    ///
    /// Every split is made and judged in one language at a time: all its
    /// words come from that language's lexicon. With the dictation language
    /// known, or detected from enough surrounding text, that is the only
    /// language. Otherwise each of the user's languages is tried on its own,
    /// and a split stands only when the languages that accept a split agree
    /// on it.
    struct Lexicon {
        /// Cost of a common word or known term, and the base cost of a word
        /// only the spell checker vouches for. A rare word costs more than
        /// one extra common word ("I proposed it to" over "I propose
        /// ditto"), and more the longer it is, so a split does not hand
        /// letters to a long rare compound ("alles aufschreiben" over "alle
        /// saufschreiben").
        static let commonCost = 100
        static let rareBaseCost = 200
        static let pauseBonus = 30

        /// One language's word lists and the rule its splits must meet.
        struct Language {
            let locale: String
            /// A compounding language: a split needs function words in the
            /// proportion sentences have them, and prepositions do not
            /// count.
            let isStrict: Bool
            let usesEnglishList: Bool
            let shortWords: Set<String>
            let frequentWords: Set<String>
            let coreFunctionWords: Set<String>
            /// The function words a strict split counts. One- and two-letter
            /// ones of a compounding language are also word endings ("Und
            /// er think er", "Lehr er"), so only its longer ones count.
            let strictFunctionWords: Set<String>
            let prepositions: Set<String>

            init(locale: String) {
                self.locale = locale
                isStrict = CollapsedRunRepair.compoundingLanguages.contains(locale)
                usesEnglishList = locale == "en"
                let core = CollapsedRunRepair.coreFunctionWords[locale] ?? []
                coreFunctionWords = core
                strictFunctionWords = isStrict ? core.filter { $0.count >= 3 } : core
                prepositions = CollapsedRunRepair.prepositions[locale] ?? []
                shortWords = (CollapsedRunRepair.shortWords[locale] ?? [])
                    .union(core)
                    .union(prepositions)
                frequentWords = CollapsedRunRepair.frequentWords[locale] ?? []
            }

            func isFunctionWord(_ word: String) -> Bool {
                coreFunctionWords.contains(word) || prepositions.contains(word)
            }
        }

        /// The languages a split may be made in, each on its own.
        let languages: [Language]
        let termKeys: Set<String>
        private var answers: [String: Bool] = [:]

        /// A dictionary can judge the text's words. False for a language
        /// macOS has no dictionary for: nothing is split there.
        var canJudge: Bool { !languages.isEmpty }

        /// - Parameters:
        ///   - language: The dictation language, or nil or "auto" to detect
        ///     it from `text`.
        ///   - termKeys: `WordBoundaryGuard.termKeys` of the user's terms and
        ///     names on screen.
        ///   - userLanguages: The languages to try when no language is chosen
        ///     and none can be detected; nil asks the system.
        init(language: String?, text: String, termKeys: Set<String>, userLanguages: [String]? = nil) {
            let locales: [String]
            switch FragmentedWordRepair.spellLanguage(language: language, text: text) {
            case .known(let locale):
                locales = [locale]
            case .unknown:
                locales = userLanguages.map(FragmentedWordRepair.dictionaryCodes(for:)) ?? Self.userLanguages()
            case .withoutDictionary:
                locales = []
            }
            languages = locales
                .prefix(CollapsedRunRepair.maximumCandidateLanguages)
                .map(Language.init(locale:))
            self.termKeys = termKeys
        }

        /// The user's languages that have a spell dictionary, most preferred
        /// first: the app's chosen transcription language, then the
        /// system's preferred languages, then the spell checker's own list
        /// when the user set one instead of automatic identification.
        static func userLanguages() -> [String] {
            var preferred: [String] = []
            let chosen = Defaults[.transcriptionLanguage]
            if FragmentedWordRepair.isExplicitLanguage(chosen) { preferred.append(chosen) }
            for primed in Defaults[.primedLanguages] where FragmentedWordRepair.isExplicitLanguage(primed) {
                preferred.append(primed)
            }
            preferred += Locale.preferredLanguages
            let spellCheckerList = SpellCheckSerialization.lock.withLock { () -> [String] in
                let checker = NSSpellChecker.shared
                return checker.automaticallyIdentifiesLanguages ? [] : checker.userPreferredLanguages
            }
            preferred += spellCheckerList
            return Array(FragmentedWordRepair.dictionaryCodes(for: preferred)
                .prefix(CollapsedRunRepair.maximumCandidateLanguages))
        }

        /// The cost of `word` (lowercased) as one word of a split in
        /// `languages[language]`, or nil when it cannot be one.
        mutating func cost(of word: String, in language: Int) -> Int? {
            if isListed(word, in: language) { return Self.commonCost }
            // Four letters or fewer: listed words only. The spell checker
            // accepts too many short strings ("sun", "orf", "ent", "sion")
            // to vouch for one.
            if word.count <= 4 { return nil }
            return isSpelledPiece(word, locale: languages[language].locale)
                ? Self.rareBaseCost + word.count * word.count
                : nil
        }

        /// `word` (lowercased) is a term or on one of the word lists of
        /// `languages[language]`, not only in its spell checker.
        private func isListed(_ word: String, in language: Int) -> Bool {
            let lexicon = languages[language]
            if termKeys.contains(word) || lexicon.frequentWords.contains(word) { return true }
            if lexicon.usesEnglishList,
               CollapsedRunRepair.commonWords.contains(word)
                || CollapsedRunRepair.protectedWholeWords.contains(word)
                || CollapsedRunRepair.isInflectionOfCommonWord(word) {
                return true
            }
            return lexicon.shortWords.contains(word)
        }

        /// `word` is a term or on a word list of one of the languages: a
        /// common word, not only one the spell checker knows.
        func isListedWord(_ word: String) -> Bool {
            let lowered = word.lowercased()
            return languages.indices.contains { isListed(lowered, in: $0) }
        }

        /// The fragment is a word or term in its own right, in any of the
        /// languages or in English.
        mutating func isProtectedWholeWord(_ fragment: String) -> Bool {
            let normalized = fragment.lowercased()
            if termKeys.contains(normalized) { return true }
            if CollapsedRunRepair.protectedWholeWords.contains(normalized) { return true }
            if languages.contains(where: \.usesEnglishList), CollapsedRunRepair.commonWords.contains(normalized) {
                return true
            }
            return isSpelled(fragment)
        }

        /// Whether a full split, every word from `languages[language]`,
        /// reads as a sentence that lost its spaces rather than one long
        /// word or name.
        ///
        /// A compounding language needs prose evidence: at least four words,
        /// and function words (articles, pronouns, conjunctions, auxiliaries,
        /// negation; prepositions double as compound prefixes there) for a
        /// third of them, never fewer than two. A compound carries none, or
        /// one linking piece ("verga de rings verslag").
        ///
        /// Elsewhere one function word or preposition is enough: four or
        /// more words with one among them ("please fix these issues now"),
        /// or three words within twenty letters with a function word of two
        /// letters or more among them ("they needed it"); outside English
        /// all three must be on the word lists. Content words alone are a name, however many there are
        /// ("Bright line solutions", "Sun set boulevard realty"). Checked
        /// against the long words and names in `CollapsedRunRepairTests` and
        /// the owner's stored dictations.
        func isFusedSentence(_ words: [String], in language: Int) -> Bool {
            let lexicon = languages[language]
            let lowered = words.map { $0.lowercased() }
            guard lowered.count >= 3 else { return false }
            if lexicon.isStrict {
                guard lowered.count >= CollapsedRunRepair.minimumLongRunWordCount else { return false }
                let functionWords = lowered.filter { lexicon.strictFunctionWords.contains($0) }.count
                return functionWords >= max(2, (lowered.count + 2) / 3)
            }
            guard lowered.contains(where: lexicon.isFunctionWord) else { return false }
            if lowered.count >= CollapsedRunRepair.minimumLongRunWordCount { return true }
            // Three words are weak evidence. A one-letter function word is
            // also a word ending ("enter prise y" in French) and does not
            // count. Outside English, whose word list is large, short
            // function words are often pieces of a word ("su per center" in
            // Italian, "te les sessions" in French), so every word must be
            // listed, not only spell-checked.
            let letters = lowered.reduce(0) { $0 + $1.count }
            return letters <= CollapsedRunRepair.longRunLength
                && lowered.contains { $0.count >= 2 && lexicon.isFunctionWord($0) }
                && (lexicon.usesEnglishList || lowered.allSatisfy { isListed($0, in: language) })
        }

        /// `words`, every one from `languages[language]`, are a split this
        /// repair accepts. Before an email address the last word is the
        /// address's local part: a plausible name, not a stray letter or
        /// function word, and the rest read as a sentence with it.
        private func accepts(_ words: [String], in language: Int, beforeAddress: Bool) -> Bool {
            guard beforeAddress else {
                return CollapsedRunRepair.isAcceptableCollapsedPhrase(
                    words,
                    fragmentLength: words.reduce(0) { $0 + $1.count }
                ) && isFusedSentence(words, in: language)
            }
            guard words.count >= 2, let localPart = words.last?.lowercased(), localPart.count >= 3,
                  !languages[language].isFunctionWord(localPart)
            else { return false }
            return isFusedSentence(words, in: language)
        }

        /// The split of `fragment` this repair makes: the best split in each
        /// language that it accepts, when those languages agree on one. Nil
        /// when no language accepts a split, or two accept different ones.
        fileprivate mutating func agreedSegmentation(
            of fragment: String,
            edges: [PieceEdge]?,
            beforeAddress: Bool
        ) -> [String]? {
            let characters = Array(fragment)
            var agreed: [String]?
            for language in languages.indices {
                guard let words = CollapsedRunRepair.bestSegmentation(
                    characters, edges: edges, lexicon: &self, language: language
                ), accepts(words, in: language, beforeAddress: beforeAddress)
                else { continue }
                if let agreed, agreed != words { return nil }
                agreed = words
            }
            return agreed
        }

        /// Whether splitting `word` into `pieces` is a split this repair
        /// would make: the word is not a word or term itself, one language
        /// has every piece and accepts the split, and no other language
        /// would split the word differently.
        mutating func allowsSplit(of word: String, into pieces: [String]) -> Bool {
            guard canJudge, !isProtectedWholeWord(word) else { return false }
            return allowsSplit(of: word, into: pieces, beforeAddress: false)
        }

        /// Whether splitting the letters in front of an email's "@"
        /// (`localFragment`) into `prose` and the new `localPart` is a split
        /// this repair would make.
        mutating func allowsProseSplit(of localFragment: String, into prose: [String], localPart: String) -> Bool {
            guard canJudge, !prose.isEmpty, !isProtectedWholeWord(localFragment) else { return false }
            return allowsSplit(of: localFragment, into: prose + [localPart], beforeAddress: true)
        }

        private mutating func allowsSplit(of word: String, into pieces: [String], beforeAddress: Bool) -> Bool {
            var accepting: [Int] = []
            for language in languages.indices
            where pieces.allSatisfy({ cost(of: $0.lowercased(), in: language) != nil })
                && accepts(pieces, in: language, beforeAddress: beforeAddress) {
                accepting.append(language)
            }
            guard !accepting.isEmpty else { return false }
            guard languages.count > 1 else { return true }
            // A language that would split the word another way makes the
            // split a guess between languages.
            let lowered = pieces.map { $0.lowercased() }
            let characters = Array(word)
            for language in languages.indices where !accepting.contains(language) {
                if let words = CollapsedRunRepair.bestSegmentation(
                    characters, edges: nil, lexicon: &self, language: language
                ), accepts(words, in: language, beforeAddress: beforeAddress),
                   words.map({ $0.lowercased() }) != lowered {
                    return false
                }
            }
            return true
        }

        /// A piece of a split, lowercased, spell-checks in its language as
        /// written. Only German may capitalise it first, since its nouns are
        /// capitalised; elsewhere a capital makes any proper name a word
        /// ("Sion" in "app as sion a to").
        private mutating func isSpelledPiece(_ word: String, locale: String) -> Bool {
            let key = "P:" + locale + ":" + word
            if let answer = answers[key] { return answer }
            let answer = locale == "de"
                ? FragmentedWordRepair.isJoinableWholeWord(word, locales: [locale])
                : FragmentedWordRepair.isStandaloneWord(word, locales: [locale])
            answers[key] = answer
            return answer
        }

        /// A word in any of the languages, or in English, which names and
        /// product words in other languages' speech often are ("secondary"
        /// is "se con dar y" in Spanish).
        private mutating func isSpelled(_ word: String) -> Bool {
            if let answer = answers[word] { return answer }
            var locales = languages.map(\.locale)
            if !locales.contains("en") { locales.append("en") }
            let answer = FragmentedWordRepair.isJoinableWholeWord(word, locales: locales)
            answers[word] = answer
            return answer
        }
    }

    /// An inflection of a listed word of at least three letters ("needs",
    /// "called"). Shorter bases make nonsense: "at" + "ing" is not "ating".
    fileprivate static func isInflectionOfCommonWord(_ word: String) -> Bool {
        guard word.count >= 5 else { return false }
        if word.hasSuffix("s") {
            let base = String(word.dropLast())
            if commonWords.contains(base) {
                return true
            }
        }

        if word.hasSuffix("es") {
            let base = String(word.dropLast(2))
            if commonWords.contains(base) {
                return true
            }
        }

        if word.hasSuffix("ed") {
            let base = String(word.dropLast(2))
            if base.count >= 3, commonWords.contains(base) || commonWords.contains(base + "e") {
                return true
            }
        }

        if word.hasSuffix("ing") {
            let base = String(word.dropLast(3))
            if base.count >= 3, commonWords.contains(base) || commonWords.contains(base + "e") {
                return true
            }
        }

        return false
    }

    /// Frequent words of four or more letters per language, counted as
    /// common so a split prefers them over rare words the spell checker
    /// also knows ("quero que" over "que roque"). English uses
    /// `commonWords`.
    fileprivate static let frequentWords: [String: Set<String>] = [
        "de": [
            "aber", "alle", "alles", "also", "andere", "anderen", "auch", "bitte", "dann",
            "danke", "darf", "dass", "dein", "deine", "denn", "diese", "dieser", "dieses",
            "doch", "dort", "eine", "einen", "einem", "einer", "etwas", "gehen", "genau",
            "gerade", "gern", "gerne", "geht", "habe", "haben", "heute", "hier", "immer",
            "jetzt", "kann", "kannst", "keine", "kommt", "machen", "mache", "mehr", "mein",
            "meine", "morgen", "muss", "nach", "nicht", "noch", "oder", "schon", "sehen",
            "sehr", "sein", "sind", "soll", "team", "über", "unter", "viel", "vielleicht",
            "wann", "warum", "weil", "wenn", "werden", "wird", "wieder", "will", "wollen",
            "zeit", "zusammen", "damit", "einfach", "sagen",
        ],
        "fr": [
            "alors", "aussi", "avec", "avoir", "bien", "cela", "cette", "comme", "dans",
            "demain", "depuis", "donc", "elle", "encore", "entre", "être", "faire", "fait",
            "faut", "jour", "juste", "leur", "maintenant", "mais", "même", "merci", "moins",
            "nous", "parce", "parler", "peut", "plus", "pour", "pourquoi", "quand", "quelque",
            "rien", "sans", "sont", "suis", "tous", "tout", "toute", "très", "trop", "vais",
            "veux", "voir", "vous", "voudrais", "équipe", "chose", "choses", "autre",
        ],
        "es": [
            "ahora", "algo", "antes", "aquí", "bien", "cada", "como", "cómo", "creo", "cuando",
            "decir", "desde", "después", "donde", "dónde", "equipo", "esta", "este", "esto",
            "están", "estoy", "gracias", "hablar", "hablemos", "hacer", "hasta", "hola",
            "mañana", "mejor", "mismo", "mucho", "nada", "nosotros", "otro", "para", "pero",
            "poco", "porque", "puede", "puedo", "quiero", "sobre", "también", "tengo", "tiene",
            "todo", "todos", "vamos", "claro", "favor", "tiempo",
        ],
        "it": [
            "adesso", "allora", "anche", "ancora", "bene", "come", "cosa", "domani", "dove",
            "essere", "fare", "grazie", "molto", "nella", "nello", "niente", "oggi", "perché",
            "però", "poco", "posso", "prima", "proprio", "quando", "quello", "questa", "questo",
            "sempre", "siamo", "sono", "squadra", "stato", "tutto", "tutti", "vorrei", "parlare",
            "parlassimo", "voglio", "abbiamo", "dopo",
        ],
        "nl": [
            "alles", "andere", "daar", "dachten", "denk", "deze", "door", "echt", "gaan",
            "goed", "hebben", "heel", "hier", "kunnen", "maar", "meer", "misschien", "moet",
            "morgen", "naar", "niet", "niks", "omdat", "over", "praten", "team", "veel", "voor",
            "waar", "want", "weer", "weet", "willen", "worden", "zijn", "zullen", "graag",
            "vandaag", "samen",
        ],
        "pt": [
            "agora", "ainda", "amanhã", "antes", "aqui", "bem", "como", "depois", "equipe",
            "equipa", "esse", "essa", "esta", "este", "estou", "fazer", "falar", "falemos",
            "isso", "isto", "mais", "muito", "nada", "obrigado", "onde", "para", "pela",
            "pelo", "porque", "pode", "posso", "quando", "quero", "sempre", "também", "tenho",
            "todo", "tudo", "você", "vamos", "coisa",
        ],
    ]

    /// Words of one to three letters that may stand in a split, per
    /// language, besides the function words and prepositions below. The
    /// spell checker accepts too many short strings to decide these, so only
    /// listed ones count. English also uses `commonWords`.
    fileprivate static let shortWords: [String: Set<String>] = [
        "en": [
            "a", "i", "am", "an", "as", "at", "be", "by", "do", "go", "he", "hi", "if", "in",
            "is", "it", "me", "my", "no", "of", "oh", "ok", "on", "or", "so", "to", "up", "us",
            "we",
        ],
        "de": [
            "ab", "am", "an", "da", "du", "er", "es", "im", "in", "ja", "ob", "so", "um", "wo",
            "zu", "ich", "die", "der", "das", "den", "dem", "des", "ein", "und", "ist", "mit",
            "auf", "aus", "bei", "bis", "für", "hat", "man", "mal", "nur", "nun", "oft", "vor",
            "was", "wie", "wir", "zum", "zur", "sie", "uns", "mir", "dir", "ihm", "ihr", "ihn",
            "war", "gut", "neu", "alt", "tun", "hin", "her", "los", "weg", "vom", "ins", "als",
            "wer", "gar", "eh", "je",
        ],
        "fr": [
            "a", "à", "y", "en", "et", "il", "je", "la", "le", "de", "du", "un", "tu", "on",
            "ne", "se", "sa", "ce", "ci", "ça", "ma", "me", "mon", "ton", "son", "les", "des",
            "une", "est", "pas", "par", "qui", "que", "sur", "moi", "toi", "lui", "eux", "nos",
            "vos", "aux", "ses", "tes", "mes", "oui", "non", "car", "peu", "bon", "fin", "dit",
            "été", "au", "ou", "où", "si", "te", "nous",
        ],
        "es": [
            "a", "y", "o", "e", "u", "en", "el", "la", "lo", "de", "da", "un", "al", "le", "se",
            "te", "me", "mi", "tu", "su", "ya", "no", "si", "sí", "es", "más", "con", "por",
            "sin", "los", "las", "del", "una", "que", "qué", "muy", "hay", "fue", "soy", "son",
            "voy", "dos", "así", "ha", "he", "va", "yo", "nos", "les", "mis", "tus", "sus",
            "ver", "dar", "ir", "tan", "vez", "eso", "esa", "ese", "era", "han", "has", "hoy",
        ],
        "it": [
            "a", "e", "i", "o", "è", "di", "da", "in", "il", "lo", "la", "le", "gli", "un",
            "uno", "una", "con", "per", "tra", "fra", "che", "non", "chi", "mi", "ti", "si",
            "ci", "vi", "ne", "ho", "ha", "hai", "sei", "era", "più", "può", "qui", "qua",
            "già", "ma", "se", "al", "del", "dei", "nel", "sul", "noi", "voi", "lei", "lui",
        ],
        "nl": [
            "ik", "je", "jij", "u", "we", "wij", "zij", "ze", "hij", "het", "de", "een", "en",
            "in", "op", "te", "of", "is", "er", "om", "al", "na", "nu", "zo", "ja", "nee",
            "aan", "bij", "dat", "die", "dit", "wat", "wie", "hoe", "met", "dan", "als", "ook",
            "nog", "was", "ben", "kan", "heb", "had", "uit", "tot", "van", "mij", "jou", "ons",
        ],
        "pt": [
            "a", "e", "o", "é", "à", "ao", "os", "as", "um", "em", "no", "na", "do", "da", "de",
            "se", "te", "me", "já", "eu", "tu", "ele", "ela", "nós", "por", "com", "sem", "que",
            "não", "mas", "uma", "dos", "das", "nos", "nas", "meu", "seu", "sua", "foi", "sou",
            "são", "vou", "dar", "ver", "ter", "há", "lá", "aí", "só",
        ],
    ]

    /// Function words per language that mark prose: articles, pronouns,
    /// conjunctions, auxiliaries and negation. They never stand alone as
    /// the pieces of a compound. Each also counts as a word of a split.
    fileprivate static let coreFunctionWords: [String: Set<String>] = [
        "en": [
            "a", "an", "the", "i", "me", "my", "we", "us", "our", "you", "your", "he", "him",
            "his", "she", "her", "it", "its", "they", "them", "their", "this", "that", "these",
            "those", "and", "or", "but", "so", "if", "nor", "as", "than", "then", "is", "am",
            "are", "was", "were", "be", "been", "do", "does", "did", "have", "has", "had",
            "can", "could", "will", "would", "shall", "should", "may", "might", "must", "not",
            "all", "what", "which", "who", "when", "where", "how", "why",
        ],
        "de": [
            "ich", "du", "er", "es", "sie", "wir", "ihr", "mir", "dir", "mich", "dich", "uns",
            "euch", "ihm", "ihn", "man", "der", "die", "das", "den", "dem", "des", "ein", "eine",
            "einen", "einem", "einer", "und", "oder", "aber", "denn", "dass", "weil", "wenn",
            "ob", "als", "wie", "ist", "sind", "bin", "bist", "war", "hat", "habe", "haben",
            "hast", "wird", "werden", "kann", "muss", "soll", "will", "nicht", "doch", "noch",
            "auch", "schon", "was", "wer", "wo", "alles", "diese", "dieser", "dieses", "mein",
            "meine", "dein", "deine",
        ],
        "nl": [
            "ik", "jij", "je", "hij", "zij", "ze", "wij", "we", "u", "het", "de", "een", "en",
            "of", "maar", "dat", "die", "dit", "deze", "wat", "wie", "is", "ben", "bent",
            "zijn", "was", "waren", "heb", "hebt", "heeft", "hebben", "had", "kan", "kun",
            "kunnen", "wil", "wilt", "willen", "moet", "zal", "niet", "ook", "nog", "als",
            "dan", "mij", "me", "jou", "ons", "hun", "mijn", "jouw",
        ],
        "fr": [
            "je", "tu", "il", "elle", "on", "nous", "vous", "ils", "elles", "le", "la", "les",
            "un", "une", "des", "du", "et", "ou", "mais", "donc", "car", "que", "qui", "ce",
            "cette", "ces", "cela", "mon", "ma", "mes", "ton", "ta", "tes", "son", "sa", "ses",
            "notre", "votre", "leur", "est", "suis", "sont", "ai", "as", "avons", "avez", "ont",
            "ne", "pas", "se", "me", "te", "lui", "y", "en",
        ],
        "es": [
            "yo", "tú", "él", "ella", "nosotros", "ellos", "usted", "el", "la", "los", "las",
            "un", "una", "unos", "y", "o", "pero", "que", "qué", "como", "si", "no", "es",
            "son", "soy", "está", "están", "estoy", "ha", "he", "hay", "me", "te", "se", "le",
            "lo", "les", "nos", "mi", "tu", "su", "mis", "sus", "este", "esta", "eso", "esa",
            "ese",
        ],
        "it": [
            "io", "tu", "lui", "lei", "noi", "voi", "loro", "il", "lo", "la", "i", "gli", "le",
            "un", "uno", "una", "e", "o", "ma", "che", "chi", "se", "non", "è", "sono", "sei",
            "siamo", "ho", "hai", "ha", "abbiamo", "mi", "ti", "si", "ci", "vi", "ne", "mio",
            "mia", "questo", "questa", "quello",
        ],
        "pt": [
            "eu", "tu", "ele", "ela", "nós", "você", "eles", "o", "a", "os", "as", "um", "uma",
            "e", "ou", "mas", "que", "se", "não", "é", "são", "sou", "está", "estou", "foi",
            "tem", "tenho", "há", "me", "te", "lhe", "meu", "minha", "seu", "sua", "esse",
            "essa", "este", "esta", "isso", "isto",
        ],
    ]

    /// Prepositions per language. Prose has them too, but in compounding
    /// languages they double as compound prefixes ("Aufenthalt",
    /// "Mitarbeiter", "Voorstel"), so there they are not evidence of a
    /// sentence. Each counts as a word of a split.
    fileprivate static let prepositions: [String: Set<String>] = [
        "en": ["at", "by", "in", "of", "on", "to", "up", "for", "from", "into", "with", "about", "after", "over"],
        "de": [
            "ab", "am", "an", "auf", "aus", "bei", "bis", "durch", "für", "gegen", "im", "in",
            "mit", "nach", "ohne", "um", "von", "vom", "vor", "zu", "zum", "zur", "über", "unter",
        ],
        "nl": ["aan", "bij", "in", "met", "naar", "om", "op", "over", "te", "tot", "uit", "van", "voor", "door", "na"],
        "fr": ["à", "au", "aux", "avec", "dans", "de", "par", "pour", "sans", "sur", "chez", "entre"],
        "es": ["a", "al", "con", "de", "del", "en", "para", "por", "sin", "sobre", "desde", "hasta", "entre"],
        "it": ["a", "al", "con", "da", "di", "del", "dei", "in", "nel", "per", "su", "sul", "tra", "fra"],
        "pt": ["ao", "com", "da", "de", "do", "das", "dos", "em", "na", "no", "nas", "nos", "para", "pela", "pelo", "por", "sem"],
    ]

    // MARK: - Dictionary

    // swiftlint:disable:next closure_body_length
    fileprivate static let commonWords: Set<String> = {
        var words: Set<String> = []
        let raw = [
            // 1-2 letter
            "a", "i", "am", "an", "as", "at", "be", "by", "do", "go",
            "he", "if", "in", "is", "it", "me", "my", "no", "of", "oh",
            "ok", "on", "or", "so", "to", "up", "us", "we",
            // 3 letter
            "add", "ago", "air", "all", "and", "any", "app", "are", "art",
            "ask", "bad", "big", "bit", "box", "bug", "bus", "but", "buy",
            "can", "car", "cut", "day", "did", "due", "end", "eye", "far",
            "few", "fit", "fix", "fly", "for", "fun", "gap", "get", "god",
            "got", "guy", "had", "has", "her", "him", "his", "hit", "hot",
            "how", "its", "job", "key", "kid", "law", "lay", "led", "let",
            "lie", "log", "lot", "low", "man", "map", "may", "men", "met",
            "mix", "net", "new", "nor", "not", "now", "odd", "off", "oil",
            "old", "one", "our", "out", "own", "pay", "per", "pin", "pop",
            "pro", "put", "ran", "raw", "red", "rid", "row", "run", "sad",
            "sat", "saw", "say", "sea", "set", "she", "sir", "sit", "six",
            "son", "sum", "sun", "tab", "tax", "ten", "the", "tie", "tip",
            "too", "top", "try", "two", "use", "van", "via", "war", "was",
            "way", "web", "who", "why", "win", "won", "yes", "yet", "you",
            // Three-letter words a split may only take from a list, since
            // the spell checker accepts too many three-letter strings.
            "age", "ate", "bag", "bar", "bed", "boy", "cat", "cup", "dad", "dog",
            "eat", "ego", "era", "fan", "fee", "gas", "hat", "hey", "ice", "ill",
            "joy", "lab", "leg", "mom", "owe", "pen", "pet", "see", "sky", "tea",
            "ton", "toy", "wet", "wow",
            // 4 letter
            "able", "also", "area", "auto", "away", "back", "base", "been",
            "best", "bill", "body", "book", "both", "burn", "busy", "call",
            "came", "card", "care", "case", "chat", "city", "clip", "code",
            "cold", "come", "cool", "copy", "core", "cost", "dark", "data",
            "date", "days", "dead", "deal", "deep", "dial", "does", "done",
            "door", "down", "draw", "drop", "drug", "each", "earn", "ease",
            "east", "easy", "edge", "edit", "else", "even", "ever", "face",
            "fact", "fail", "fair", "fall", "fast", "fear", "feed", "feel",
            "fell", "file", "fill", "film", "find", "fine", "fire", "firm",
            "five", "flag", "flat", "flow", "food", "foot", "form", "four",
            "free", "from", "full", "fund", "gain", "game", "gave", "gift",
            "girl", "give", "glad", "goal", "goes", "gold", "gone", "good",
            "grab", "grew", "grow", "guys", "hack", "half", "hand", "hang",
            "hard", "hate", "have", "head", "hear", "heat", "held", "help",
            "here", "hero", "hide", "high", "hill", "hold", "hole", "home",
            "hope", "host", "hour", "huge", "hung", "hurt", "icon", "idea",
            "into", "item", "join", "joke", "jump", "just", "keen", "keep",
            "kept", "kick", "kind", "knew", "know", "lack", "laid", "land",
            "lane", "last", "late", "lead", "left", "lend", "less", "life",
            "lift", "like", "line", "link", "list", "live", "load", "lock",
            "logo", "long", "look", "loop", "lose", "loss", "lost", "love",
            "luck", "made", "mail", "main", "make", "male", "many", "mark",
            "mass", "mean", "meet", "menu", "mild", "mind", "mine", "miss",
            "mode", "mood", "more", "most", "move", "much", "must", "name",
            "near", "neat", "need", "news", "next", "nice", "nine", "node",
            "none", "note", "okay", "once", "only", "onto", "open", "over",
            "pack", "page", "paid", "pain", "pair", "part", "pass", "past",
            "path", "peak", "pick", "plan", "play", "plus", "poem", "poll",
            "pool", "poor", "port", "post", "pour", "pull", "pure", "push",
            "quit", "race", "rain", "rank", "rare", "rate", "read", "real",
            "rely", "rent", "rest", "rich", "ride", "ring", "rise", "risk",
            "road", "rock", "role", "roll", "roof", "room", "root", "rose",
            "rule", "rush", "safe", "said", "sake", "sale", "same", "sand",
            "save", "says", "scan", "seed", "seek", "seem", "seen", "self",
            "sell", "send", "sent", "ship", "shop", "shot", "show", "shut",
            "sick", "side", "sign", "site", "size", "skin", "slip", "slot",
            "slow", "snap", "soft", "sold", "sole", "some", "song", "soon",
            "sort", "soul", "spin", "spot", "star", "stay", "stem", "step",
            "stop", "such", "suit", "sure", "swim", "sync", "tail", "take",
            "tale", "talk", "tall", "tank", "tape", "task", "team", "tear",
            "tech", "tell", "tend", "term", "test", "text", "than", "that",
            "them", "then", "they", "thin", "this", "thus", "till", "time",
            "tiny", "tire", "told", "toll", "tone", "took", "tool", "tops",
            "tour", "town", "trap", "tree", "trim", "trip", "true", "tube",
            "tune", "turn", "type", "ugly", "undo", "unit", "upon", "urge",
            "used", "user", "vary", "vast", "very", "vice", "view", "void",
            "vote", "wage", "wait", "wake", "walk", "wall", "want", "warm",
            "warn", "wash", "wave", "weak", "wear", "week", "well", "went",
            "were", "west", "what", "when", "whom", "wide", "wife", "wild",
            "will", "wind", "wine", "wing", "wire", "wise", "wish", "with",
            "woke", "wood", "word", "wore", "work", "worm", "worn", "wrap",
            "yard", "yeah", "year", "your", "zero", "zone", "zoom",
            // 5 letter
            "about", "above", "adapt", "added", "admit", "adopt", "adult",
            "after", "again", "agent", "agree", "ahead", "alarm", "alert",
            "align", "alive", "allow", "alone", "along", "alter", "among",
            "angel", "anger", "angle", "apart", "apply", "arena", "argue",
            "arise", "aside", "asked", "avoid", "award", "aware", "based",
            "basic", "batch", "began", "begin", "being", "below", "black",
            "blame", "blank", "blend", "blind", "block", "blown", "board",
            "bonus", "boost", "bound", "brain", "brand", "brave", "bread",
            "break", "brief", "bring", "broad", "broke", "brown", "brush",
            "buddy", "build", "built", "bunch", "buyer", "carry", "catch",
            "cause", "chain", "chair", "cheap", "check", "chest", "chief",
            "child", "chunk", "claim", "class", "clean", "clear", "click",
            "climb", "clone", "close", "cloud", "coach", "coast", "comes",
            "could", "count", "court", "cover", "crack", "craft", "crash",
            "crazy", "crowd", "cycle", "daily", "dance", "death", "debug",
            "delay", "depth", "dirty", "doing", "doubt", "draft", "drain",
            "drama", "drawn", "dream", "dress", "drink", "drive", "drove",
            "dying", "eager", "early", "earth", "eight", "elect", "email",
            "empty", "ended", "enemy", "enjoy", "enter", "equal", "error",
            "essay", "event", "every", "exact", "exist", "extra", "faith",
            "fancy", "fatal", "fault", "favor", "feast", "fetch", "fewer",
            "field", "fight", "final", "first", "fixed", "flame", "flash",
            "fleet", "float", "flood", "floor", "fluid", "flush", "focus",
            "force", "forth", "forum", "found", "frame", "fraud", "fresh",
            "front", "fruit", "fully", "funny", "giant", "given", "glass",
            "globe", "going", "grace", "grade", "grain", "grand", "grant",
            "graph", "grasp", "grave", "great", "green", "greet", "gross",
            "group", "grown", "guard", "guess", "guide", "habit", "happy",
            "heard", "heart", "heavy", "hence", "horse", "hotel", "hours",
            "house", "human", "humor", "hurry", "ideal", "image", "imply",
            "inbox", "index", "indie", "inner", "input", "issue", "joint",
            "judge", "juice", "known", "label", "labor", "large", "laser",
            "later", "laugh", "layer", "learn", "lease", "least", "leave",
            "legal", "level", "light", "limit", "lived", "local", "logic",
            "login", "loose", "lover", "lower", "lucky", "lunch", "magic",
            "major", "maker", "match", "maybe", "mayor", "meant", "media",
            "merge", "metal", "might", "minor", "minus", "mixed", "model",
            "money", "month", "moral", "mount", "mouse", "mouth", "moved",
            "movie", "music", "named", "nerve", "never", "newly", "night",
            "noble", "noise", "north", "noted", "novel", "occur", "ocean",
            "offer", "often", "olive", "order", "other", "ought", "outer",
            "owned", "owner", "paint", "panel", "paper", "party", "paste",
            "patch", "pause", "peace", "penny", "phone", "photo", "piece",
            "pilot", "pitch", "pixel", "pizza", "place", "plain", "plane",
            "plant", "plate", "point", "power", "press", "price", "pride",
            "prime", "print", "prior", "prize", "proof", "prove", "proxy",
            "pulse", "queen", "query", "queue", "quick", "quiet", "quite",
            "quote", "radio", "raise", "rally", "range", "rapid", "ratio",
            "reach", "ready", "realm", "rebel", "reign", "relax", "relay",
            "renew", "reply", "reset", "ridge", "right", "rigid", "rival",
            "river", "robot", "rough", "round", "route", "royal", "sadly",
            "saint", "scale", "scene", "scope", "score", "scout", "sense",
            "serve", "setup", "seven", "shade", "shake", "shall", "shame",
            "shape", "share", "sharp", "sheet", "shelf", "shift", "shirt",
            "shock", "shore", "short", "shown", "sight", "since", "sixth",
            "sixty", "skill", "sleep", "slice", "slide", "slope", "small",
            "smart", "smell", "smile", "smoke", "solid", "solve", "sorry",
            "sound", "south", "space", "spare", "spark", "speak", "speed",
            "spell", "spend", "spent", "split", "spoke", "sport", "spray",
            "stack", "staff", "stage", "stain", "stake", "stand", "stare",
            "start", "state", "stays", "steak", "steal", "steam", "steel",
            "steep", "stern", "stick", "still", "stock", "stone", "stood",
            "store", "storm", "story", "strap", "strip", "stuck", "study",
            "stuff", "style", "suite", "super", "surge", "swear", "sweet",
            "swept", "swift", "swing", "table", "taken", "taste", "taxes",
            "teach", "thank", "theft", "their", "theme", "there", "these",
            "thick", "thing", "think", "third", "those", "three", "threw",
            "throw", "thumb", "tight", "timer", "tired", "title", "today",
            "token", "topic", "total", "touch", "tough", "tower", "toxic",
            "trace", "track", "trade", "trail", "train", "trait", "trash",
            "treat", "trend", "trial", "tribe", "trick", "tried", "truly",
            "trunk", "trust", "truth", "twice", "twist", "ultra", "under",
            "union", "unite", "unity", "until", "upper", "upset", "urban",
            "usage", "using", "usual", "utter", "valid", "value", "video",
            "vigor", "vinyl", "viral", "visit", "vital", "vivid", "vocal",
            "voice", "voter", "watch", "water", "weigh", "weird", "whale",
            "wheat", "wheel", "where", "which", "while", "white", "whole",
            "whose", "width", "women", "world", "worry", "worse", "worst",
            "worth", "would", "wound", "write", "wrong", "wrote", "yield",
            "young", "yours", "youth",
            // 6 letter – common words that also prevent false sub-word splits
            "accept", "access", "across", "action", "active", "actual",
            "adding", "adjust", "advice", "afford", "agreed", "almost",
            "always", "amount", "animal", "annual", "answer", "anyway",
            "appear", "around", "arrive", "assume", "attach", "attack",
            "august", "barely", "battle", "became", "become", "before",
            "behind", "belong", "beside", "better", "beyond", "bitter",
            "border", "bother", "bottom", "bounce", "branch", "bright",
            "broken", "browse", "budget", "bundle", "burden", "bureau",
            "button", "called", "camera", "campus", "cancel", "cannot",
            "carbon", "career", "caught", "center", "chance", "change",
            "charge", "chosen", "church", "circle", "client", "closed",
            "closer", "coffee", "column", "combat", "coming", "commit",
            "common", "comply", "config", "corner", "costly", "cotton",
            "county", "couple", "course", "create", "credit", "crisis",
            "custom", "damage", "danger", "debate", "decade", "decent",
            "decide", "defeat", "defend", "define", "degree", "delete",
            "demand", "dental", "depend", "deploy", "derive", "desert",
            "design", "desire", "detail", "detect", "device", "differ",
            "dinner", "direct", "divide", "doctor", "domain", "double",
            "dozens", "driven", "driver", "during", "easily", "eating",
            "editor", "effect", "effort", "eighth", "either", "eleven",
            "empire", "employ", "enable", "ending", "energy", "engage",
            "engine", "enough", "ensure", "entire", "entity", "equals",
            "equity", "escape", "estate", "evolve", "exceed", "except",
            "excuse", "exempt", "expand", "expect", "expert", "export",
            "expose", "extend", "extent", "fabric", "factor", "fairly",
            "family", "farmer", "father", "female", "figure", "filter",
            "finale", "finger", "finish", "flight", "follow", "forced",
            "forest", "forget", "formal", "format", "former", "foster",
            "fourth", "friend", "frozen", "future", "gained", "garden",
            "gather", "gender", "gentle", "gifted", "giving", "global",
            "golden", "govern", "ground", "growth", "guided", "guilty",
            "handle", "happen", "harbor", "hardly", "having", "header",
            "health", "heaven", "height", "helped", "hidden", "highly",
            "honest", "hoping", "hosted", "hunger", "hybrid", "ignore",
            "impact", "import", "impose", "income", "indeed", "indoor",
            "inform", "injury", "inline", "insert", "inside", "insist",
            "intact", "intend", "intent", "invest", "invite", "island",
            "itself", "junior", "launch", "lawyer", "layout", "leader",
            "league", "legend", "length", "lesson", "letter", "likely",
            "linear", "linked", "listen", "little", "lively", "loaded",
            "locate", "locked", "logged", "longer", "lookup", "lovely",
            "mainly", "manage", "manner", "manual", "margin", "marine",
            "marked", "market", "master", "matter", "mature", "medium",
            "member", "memory", "mental", "merely", "method", "middle",
            "mighty", "minute", "mirror", "mobile", "modern", "modest",
            "modify", "module", "moment", "mostly", "motion", "mother",
            "moving", "murder", "muscle", "mutual", "myself", "namely",
            "narrow", "nation", "native", "nature", "nearby", "nearly",
            "needed", "nicely", "nobody", "normal", "notice", "notion",
            "number", "object", "obtain", "occupy", "offset", "online",
            "opened", "oppose", "option", "orange", "origin", "outfit",
            "output", "oxygen", "packed", "palace", "parent", "partly",
            "passed", "patent", "patrol", "paying", "pencil", "people",
            "period", "permit", "person", "phrase", "picked", "planet",
            "player", "please", "pledge", "plenty", "plugin", "pocket",
            "poetry", "poison", "police", "policy", "polite", "portal",
            "posted", "powder", "prayer", "prefer", "prefix", "pretty",
            "prince", "prison", "profit", "prompt", "proper", "propose",
            "proven",
            "public", "purely", "pursue", "pushed", "puzzle", "racial",
            "raised", "random", "rarely", "rather", "rating", "reader",
            "really", "reason", "recall", "recent", "record", "reduce",
            "reform", "refuse", "regard", "regime", "region", "reject",
            "relate", "relief", "remain", "remote", "remove", "rename",
            "render", "rental", "repeat", "report", "rescue", "resign",
            "resist", "resort", "result", "retain", "retire", "return",
            "reveal", "review", "revise", "reward", "rising", "robust",
            "rotate", "ruling", "runner", "sacred", "safely", "safety",
            "salary", "sample", "saving", "saying", "scheme", "school",
            "screen", "script", "scroll", "search", "season", "second",
            "secret", "sector", "secure", "seeing", "select", "seller",
            "sender", "senior", "serial", "series", "server", "settle",
            "severe", "shadow", "shaped", "shared", "shield", "signal",
            "signed", "silent", "silver", "simple", "simply", "single",
            "slight", "slowly", "smooth", "social", "solved", "sought",
            "source", "speech", "spirit", "spoken", "spread", "spring",
            "square", "stable", "status", "steady", "stolen", "stored",
            "strain", "stream", "street", "strict", "strike", "string",
            "strong", "struck", "studio", "submit", "sudden", "suffer",
            "summit", "supply", "surely", "survey", "switch", "symbol",
            "syntax", "system", "tackle", "talent", "target", "taught",
            "tenant", "tender", "thanks", "theory", "thirty", "though",
            "thread", "threat", "thrown", "timber", "toggle", "tongue",
            "toward", "travel", "treaty", "tribal", "trophy", "tunnel",
            "twelve", "twenty", "unable", "unfair", "unique", "united",
            "unless", "unlike", "unlock", "update", "upload", "urgent",
            "useful", "valley", "valued", "vendor", "verbal", "versus",
            "vessel", "victim", "viewer", "virtue", "vision", "visual",
            "volume", "walker", "wander", "warmth", "wealth", "weapon",
            "weekly", "weight", "wholly", "widely", "widget", "window",
            "winner", "winter", "wisdom", "within", "wonder", "wooden",
            "worker", "worthy", "writer", "yearly",
            // 7+ letter – high-frequency words (prevents false sub-word splits)
            "ability", "about", "absence", "account", "achieve", "address",
            "against", "already", "amazing", "another", "anymore", "applied",
            "attempt", "balance", "because", "becomes", "believe", "benefit",
            "between", "billion", "brought", "browser", "building",
            "business", "calendar", "campaign", "capture", "careful",
            "central", "certain", "chapter", "clearly", "combine", "command",
            "comment", "company", "compare", "complex", "concern", "confirm",
            "connect", "contact", "content", "context", "control", "convert",
            "correct", "counter", "country", "created", "current", "customer",
            "database", "deadline", "decision", "declined", "default",
            "deliver", "delivery", "desktop", "develop", "digital",
            "distribute",
            "directly", "discover", "discuss", "display", "document",
            "download", "dropped", "earlier", "economic", "election",
            "element", "employee", "entirely", "envelope", "estimate",
            "evaluate", "eventual", "everyone", "evidence", "exactly",
            "examine", "example", "exchange", "exciting", "exercise",
            "existing", "expected", "explicit", "exposure", "extended",
            "external", "familiar", "favorite", "featured", "feedback",
            "filename", "finally", "finding", "flexible", "floating",
            "followed", "football", "formerly", "forward", "fraction",
            "frequent", "friendly", "frontier", "function", "further",
            "general", "generate", "getting", "governor", "gradient",
            "graphics", "grateful", "greatly", "growing", "guidance",
            "handling", "happened", "headline", "helpful", "herself",
            "himself", "history", "hospital", "however", "hundred",
            "identity", "imagine", "implicit", "important", "improved",
            "incident", "included", "increase", "indicate", "industry",
            "informal", "informed", "initially", "instance", "intended",
            "interest", "internal", "internet", "invested", "involved",
            "isolated", "keyboard", "language", "launched", "learning",
            "leverage", "lifetime", "limiting", "linkedin", "listener",
            "literary", "location", "maintain", "majority", "managing",
            "material", "maximize", "measured", "medicine", "meeting",
            "membrane", "mentioned", "midnight", "military", "millions",
            "minimize", "ministry", "minority", "moderate", "modified",
            "mortgage", "movement", "multiple", "national", "negative",
            "neighbor", "normally", "notebook", "numerous", "observed",
            "obstacle", "obtained", "occasion", "offering", "official",
            "opening", "operated", "opponent", "opposite", "optional",
            "ordering", "ordinary", "organize", "original", "outlined",
            "overcome", "overhead", "overview", "painting", "parallel",
            "password", "patience", "personal", "physical", "pipeline",
            "planning", "platform", "pleasant", "pleasure", "pointing",
            "politics", "position", "positive", "possible", "possibly",
            "powerful", "practice", "precious", "prepared", "presence",
            "preserve", "pressing", "pressure", "previous", "printing",
            "priority", "probably", "problem", "process", "produce",
            "product", "profile", "program", "project", "promise",
            "proposed",
            "promote", "protect", "provide", "publish", "purpose",
            "quality", "quickly", "question", "reaction", "reading",
            "reality", "realize", "receive", "recently", "recovery",
            "reducing", "register", "regional", "relation", "relative",
            "released", "relevant", "reliable", "remained", "remember",
            "removing", "rendered", "repeated", "replaced", "reported",
            "required", "research", "reserved", "resident", "resource",
            "response", "restrain", "restrict", "resulted", "revealed",
            "reviewed", "rotation", "running", "runtime", "schedule",
            "scholars", "sciences", "seasonal", "sections", "security",
            "selected", "sentence", "separate", "sequence", "services",
            "session", "setting", "settings", "several", "sharing",
            "shipping", "shopping", "shortage", "shoulder", "shutdown",
            "similar", "slightly", "snapshot", "social", "software",
            "solution", "somebody", "somewhat", "special", "specific",
            "spending", "standard", "standing", "starting", "straight",
            "strategy", "strength", "strictly", "striking", "strongly",
            "struggle", "students", "studying", "subjects", "suddenly",
            "suitable", "supplied", "supposed", "surprise", "switched",
            "targeted", "teaching", "teammate", "teamwork", "terminal",
            "thinking", "thorough", "thousand", "together", "tomorrow",
            "touching", "tracking", "training", "transfer", "trillion",
            "ultimate", "umbrella", "uncommon", "underway", "universe",
            "unlocked", "uploaded", "username", "valuable", "violence",
            "volatile", "whatever", "whenever", "wherever", "workshop",
            "writing", "written", "yourself",
            // Tech terms common in dictation
            "proton", "gmail", "outlook", "yahoo", "slack", "github",
            "notion", "figma", "cursor", "chrome", "safari", "firefox",
            "docker", "linux", "macos", "apple", "google", "microsoft",
            "windows", "react", "swift", "python", "pixel", "iphone",
            "android", "samsung", "amazon", "netflix", "spotify",
            "youtube", "instagram", "twitter", "whatsapp", "telegram",
            "signal", "bluetooth", "wifi",
            // Closed compounds people dictate as one word
            "cleanup", "backup", "checkout", "workflow", "dashboard", "username",
            "website", "online", "offline", "inbox", "homepage", "smartphone",
        ]
        for w in raw { words.insert(w) }
        return words
    }()

    fileprivate static let protectedWholeWords: Set<String> = [
        "cloudflare",
        "diarisation",
        "diarization",
        "everything",
        "standardised",
        "standardized",
        "reprompt",
        "reprompted",
        "reprompting",
        "reprompts",
        "transcript",
        "transcription",
        "transcriptions",
        "transcripts",
        "underneath",
        "visualisation",
        "visualization"
    ]
}
