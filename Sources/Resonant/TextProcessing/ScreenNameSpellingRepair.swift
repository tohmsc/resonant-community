import Foundation

/// Aligns a transcribed name with the spelling visible on screen when the two
/// are sound-alike spellings of the same name: "Nick" → "Nik" while "Nik
/// Patel" is in the window title, selection, or the field being typed into.
///
/// The decode-time vocabulary boost cannot do this: homophone spellings are
/// acoustically identical, short names fall under its minimum term length, and
/// its real-word veto rightly refuses to overwrite a dictionary word like
/// "nick". This pass runs on the decoded text instead, so it also covers
/// low-latency and non-cloud dictations.
///
/// Conservative by construction — a token is rewritten only when:
/// - it is title-cased (a proper-noun use; "a nick in the paint" is left
///   alone), and at sentence start only with extra name evidence;
/// - exactly one screen name part shares its spelling-normalized sound key
///   and lies within two edits (both "Nick" and "Nik" on screen → no change);
/// - following capitalized words, if any, belong to the same visible person,
///   so "Nick Johnson" never becomes "Nik Johnson" because of "Nik Patel";
/// - the token is outside an explicit dictionary or entity correction.
///
/// The active conversation recipient is excluded: its first name participates
/// only in `ContextualEntityRepair`'s guarded direct-address repair, so a
/// message to Henri can still mention a different Henry.
enum ScreenNameSpellingRepair {
    /// Bounds the writable words; with the background gate below it rarely
    /// binds.
    private static let maxNameParts = 24
    private static let maxEditDistance = 2
    /// Background (visible-text sweep) people allowed before the screen
    /// counts as crowded and only direct names stay writable.
    private static let maxBackgroundPeople = 6
    private static let directSources: Set<EvidenceSource> = [
        .focusedField, .selectedText, .windowTitle,
    ]

    static func repair(
        _ text: String,
        using packet: ContextPacket,
        maxReplacements: Int,
        protectedValues: [String] = []
    ) -> (text: String, count: Int) {
        guard maxReplacements > 0, !text.isEmpty else { return (text, 0) }
        let words = screenNameWords(from: packet)
        guard !words.targets.isEmpty else { return (text, 0) }

        // Every visible name word vetoes and disambiguates, but only target
        // words may be written: a crowded screen's background names can block
        // a swap, never cause one.
        let targetSet = Set(words.targets.map(folded))
        let partKeys = words.all.map { (part: $0, folded: folded($0), key: soundKey($0)) }
        let foldedParts = Set(partKeys.map(\.folded))
        let fullRange = NSRange(text.startIndex..., in: text)
        let protectedRanges = protectedRanges(in: text, values: protectedValues)
        var replacements: [(range: Range<String.Index>, value: String)] = []

        for match in titleCaseTokenRegex.matches(in: text, range: fullRange) {
            guard replacements.count < maxReplacements else { break }
            guard !protectedRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else {
                continue
            }
            guard let range = Range(match.range, in: text) else { continue }
            let token = String(text[range])
            let foldedToken = folded(token)
            guard !foldedParts.contains(foldedToken) else { continue }

            let key = soundKey(token)
            var candidates: [String] = []
            for entry in partKeys where entry.key == key {
                guard CorrectionDiffEngine.levenshtein(foldedToken, entry.folded) <= maxEditDistance
                else { continue }
                if !candidates.contains(where: { folded($0) == entry.folded }) {
                    candidates.append(entry.part)
                }
            }
            guard candidates.count == 1, let replacement = candidates.first,
                  targetSet.contains(folded(replacement)) else { continue }
            guard followingNameIsOnScreen(
                after: range, in: text, replacement: replacement, targetNames: words.targetNames
            ) else {
                continue
            }
            if isSentenceInitial(range, in: text),
               !hasSentenceInitialNameEvidence(token: token, range: range, in: text) {
                continue
            }
            replacements.append((range, replacement))
        }

        guard !replacements.isEmpty else { return (text, 0) }
        var result = text
        for replacement in replacements.reversed() {
            result.replaceSubrange(replacement.range, with: replacement.value)
        }
        return (result, replacements.count)
    }

    /// Protect complete written forms, not every word they contain: a
    /// dictionary entry for "Nick Johnson" must not disable a legitimate
    /// "Nick Patel" → "Nik Patel" correction elsewhere in the same text.
    private static func protectedRanges(in text: String, values: [String]) -> [NSRange] {
        let fullRange = NSRange(text.startIndex..., in: text)
        return Set(values).flatMap { value -> [NSRange] in
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, text.range(of: value, options: .caseInsensitive) != nil else { return [] }
            let escaped = NSRegularExpression.escapedPattern(for: value)
            guard let regex = try? NSRegularExpression(
                pattern: #"(?<![\p{L}\p{M}\p{N}])"# + escaped + #"(?![\p{L}\p{M}\p{N}])"#,
                options: [.caseInsensitive]
            ) else { return [] }
            return regex.matches(in: text, range: fullRange).map(\.range)
        }
    }

    /// Name words a swap may write, highest-ranked first: see
    /// `screenNameWords(from:)`.
    static func screenNameParts(from packet: ContextPacket) -> [String] {
        screenNameWords(from: packet).targets
    }

    /// Words of trusted, non-sensitive person names read off the screen.
    /// Only title-cased words of three or more letters qualify, so initials
    /// and lowercased handles never seed a swap.
    ///
    /// `targets` are the words a swap may write. Names in what the user is
    /// working on — the focused field, the selection, the window title —
    /// always qualify. Names from the broad visible-text sweep (inbox rows,
    /// channel members, ads) qualify only while the screen shows a handful of
    /// people: on a crowded screen a spoken "Mark" is as likely to be someone
    /// off screen as the one "Marc" in view. `all` holds every screen name
    /// word, so a crowded screen still blocks ambiguous swaps.
    ///
    /// Dictionary, learned-memory, and contact names never seed screen
    /// replacements. The active recipient's parts remain in `all` but cannot
    /// enter `targets`, even through a partial mention in another entity.
    static func screenNameWords(from packet: ContextPacket) -> (targets: [String], all: [String], targetNames: [[String]]) {
        let recipientName = packet.activeRecipient.map {
            folded($0.fullName.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let recipientParts = Set(packet.activeRecipient.map {
            ($0.fullName + " " + $0.firstName).split(whereSeparator: \.isWhitespace).map { folded(String($0)) }
        } ?? [])
        let ranked = packet.entities
            .filter { entity in
                guard entity.type == .personName, !entity.isSensitive else { return false }
                guard entity.trustTier == .biasTerm || entity.trustTier == .grounding else {
                    return false
                }
                return directSources.contains(entity.source)
                    || entity.source == .visibleSnippet
            }
            .sorted { lhs, rhs in
                if lhs.rankingScore == rhs.rankingScore { return lhs.value < rhs.value }
                return lhs.rankingScore > rhs.rankingScore
            }
        // The recipient still blocks ambiguous swaps but is never written,
        // nor counted toward a crowded screen.
        let isRecipient: (ContextEntity) -> Bool = {
            folded($0.value.trimmingCharacters(in: .whitespacesAndNewlines)) == recipientName
        }
        let direct = ranked.filter { directSources.contains($0.source) && !isRecipient($0) }
        let background = ranked.filter { !directSources.contains($0.source) && !isRecipient($0) }
        let targetEntities = background.count <= maxBackgroundPeople
            ? direct + background
            : direct

        return (
            targets: nameWords(in: targetEntities, limit: maxNameParts, excluding: recipientParts),
            all: nameWords(in: ranked, limit: .max),
            targetNames: targetEntities.map { entity in
                entity.value.split(whereSeparator: \.isWhitespace).map { folded(String($0)) }
            }
        )
    }

    private static func nameWords(in entities: [ContextEntity], limit: Int, excluding: Set<String> = []) -> [String] {
        var seen = Set<String>()
        var parts: [String] = []
        for entity in entities {
            for word in entity.value.split(whereSeparator: \.isWhitespace) {
                guard parts.count < limit else { return parts }
                let part = String(word)
                guard isTitleCaseName(part) else { continue }
                guard !excluding.contains(folded(part)) else { continue }
                guard seen.insert(folded(part)).inserted else { continue }
                parts.append(part)
            }
        }
        return parts
    }

    /// Collapses spelling variants that sound the same in English names while
    /// keeping vowels, so "Nick"/"Nik", "Jon"/"John", "Sara"/"Sarah",
    /// "Katie"/"Katy", and "Steven"/"Stephen" share a key but "Dan"/"Don" or
    /// "Tim"/"Tom" do not.
    static func soundKey(_ word: String) -> String {
        var text = folded(word).filter(\.isLetter)
        for (cluster, replacement) in [
            ("chr", "kr"), ("ph", "f"), ("ck", "k"), ("th", "t"), ("qu", "kw"),
        ] {
            text = text.replacingOccurrences(of: cluster, with: replacement)
        }

        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]
        let chars = Array(text)
        var mapped: [Character] = []
        for (index, ch) in chars.enumerated() {
            let next = index + 1 < chars.count ? chars[index + 1] : nil
            switch ch {
            case "c":
                mapped.append(next == "e" || next == "i" || next == "y" ? "s" : "k")
            case "h":
                // Silent after a vowel or at the end: "John", "Sarah".
                let previous = index > 0 ? chars[index - 1] : nil
                if index == 0 || !(previous.map(vowels.contains) ?? false) && next != nil {
                    mapped.append(ch)
                }
            case "y": mapped.append("i")
            case "z": mapped.append("s")
            case "v": mapped.append("f")
            default: mapped.append(ch)
            }
        }

        var collapsed: [Character] = []
        for ch in mapped where collapsed.last != ch {
            collapsed.append(ch)
        }
        var key = String(collapsed)
        if key.count > 2, key.hasSuffix("ie") || key.hasSuffix("ei") {
            key = String(key.dropLast(2)) + "i"
        }
        return key
    }

    private static func folded(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
    }

    private static func isTitleCaseName(_ word: String) -> Bool {
        guard word.count >= 3,
              let first = word.first, first.isUppercase,
              word.allSatisfy(\.isLetter),
              word.dropFirst().contains(where: \.isLowercase) else {
            return false
        }
        return true
    }

    /// Following capitalized words must continue the same visible name.
    /// Seeing "Sam Johnson" cannot validate "Nick Johnson" against "Nik Patel".
    private static func followingNameIsOnScreen(
        after range: Range<String.Index>,
        in text: String,
        replacement: String,
        targetNames: [[String]]
    ) -> Bool {
        var rest = String(text[range.upperBound...])
        var followingParts: [String] = []
        while let match = followingTitleCaseWordRegex.firstMatch(
            in: rest,
            range: NSRange(rest.startIndex..., in: rest)
        ), let wordRange = Range(match.range(at: 1), in: rest),
           let matchedRange = Range(match.range, in: rest) {
            followingParts.append(folded(String(rest[wordRange])))
            rest = String(rest[matchedRange.upperBound...])
        }
        guard !followingParts.isEmpty else { return true }
        let replacement = folded(replacement)
        return targetNames.contains { name in
            name.indices.contains { index in
                name[index] == replacement && name.dropFirst(index + 1).starts(with: followingParts)
            }
        }
    }

    private static func isSentenceInitial(_ range: Range<String.Index>, in text: String) -> Bool {
        let prefix = text[..<range.lowerBound]
            .trimmingCharacters(in: .whitespaces.union(openingPunctuation))
        guard let last = prefix.last else { return true }
        return last.isNewline || sentenceTerminators.contains(last)
    }

    /// At sentence start capitalization proves nothing, so a common word
    /// ("Nick said…") needs direct name evidence: a vocative comma, a
    /// possessive, or a following capitalized surname.
    private static func hasSentenceInitialNameEvidence(
        token: String,
        range: Range<String.Index>,
        in text: String
    ) -> Bool {
        let rest = text[range.upperBound...]
        if rest.hasPrefix(",") || rest.hasPrefix("'s") || rest.hasPrefix("’s") {
            return true
        }
        let restString = String(rest)
        if followingTitleCaseWordRegex.firstMatch(
            in: restString,
            range: NSRange(restString.startIndex..., in: restString)
        ) != nil {
            return true
        }
        return !FragmentedWordRepair.isRealWord(token.lowercased(), language: nil)
    }

    private static let sentenceTerminators: Set<Character> = [".", "!", "?", ":", ";"]
    private static let openingPunctuation = CharacterSet(charactersIn: "\"“‘'([")

    /// Title-cased words of three or more letters, not glued to letters,
    /// digits, hyphens, or a leading apostrophe ("Anne-Marie", "O'Brien" and
    /// "x86" stay whole and untouched). A trailing possessive is allowed.
    private static let titleCaseTokenRegex = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{M}\p{N}'’\-])\p{Lu}[\p{Ll}\p{M}]{2,}(?![\p{L}\p{M}\p{N}\-])"#
    )

    private static let followingTitleCaseWordRegex = try! NSRegularExpression(
        pattern: #"^[ \t]+(\p{Lu}[\p{Ll}\p{M}]+)(?![\p{L}\p{M}\p{N}\-])"#
    )
}
