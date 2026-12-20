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
        .focusedField, .selectedText, .windowTitle, .activePane,
    ]

    static func repair(
        _ text: String,
        using packet: ContextPacket,
        maxReplacements: Int,
        protectedValues: [String] = [],
        fallbackSenderName: String? = nil
    ) -> (text: String, count: Int) {
        guard maxReplacements > 0, !text.isEmpty else { return (text, 0) }
        let words = screenNameWords(from: packet)
        guard !words.targets.isEmpty else { return (text, 0) }

        let isEmailSurface = packet.surface.kind == .email
        let emailClosingProtectedRanges = isEmailSurface
            ? ContextualEntityRepair.protectedClosingRanges(
                in: text,
                fallbackSenderName: fallbackSenderName,
                isEmailSurface: true
            )
            : []
        let merged = repairMergedSplitNames(
            text,
            targetWords: words.targets,
            allParts: words.all,
            targetNames: words.targetNames,
            maxReplacements: maxReplacements,
            protectedValues: protectedValues,
            extraProtectedRanges: emailClosingProtectedRanges
        )
        let working = merged.text
        let remainingBudget = maxReplacements - merged.count
        guard remainingBudget > 0 else { return (working, merged.count) }

        // Every visible name word vetoes and disambiguates, but only target
        // words may be written: a crowded screen's background names can block
        // a swap, never cause one.
        let targetSet = Set(words.targets.map(folded))
        let partKeys = words.all.map {
            (part: $0, folded: folded($0), key: soundKey($0))
        }
        let foldedParts = Set(partKeys.map(\.folded))
        let fullRange = NSRange(working.startIndex..., in: working)
        let workingClosingProtectedRanges = isEmailSurface
            ? ContextualEntityRepair.protectedClosingRanges(
                in: working,
                fallbackSenderName: fallbackSenderName,
                isEmailSurface: true
            )
            : []
        let protectedRanges = protectedRanges(in: working, values: protectedValues)
            + workingClosingProtectedRanges
        let directAddressRanges = ContextualEntityRepair.directAddressTokenRanges(
            in: working,
            fallbackSenderName: fallbackSenderName,
            isEmailSurface: isEmailSurface
        )
        var replacements: [(range: Range<String.Index>, value: String)] = []

        for match in titleCaseTokenRegex.matches(in: working, range: fullRange) {
            guard replacements.count < remainingBudget else { break }
            guard !protectedRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else {
                continue
            }
            guard let range = Range(match.range, in: working) else { continue }
            let token = String(working[range])
            let foldedToken = folded(token)
            guard !foldedParts.contains(foldedToken) else { continue }

            let directAddress = directAddressRanges.contains(match.range)
                || hasGermanDirectGreetingPrefix(before: range, in: working)
            var candidates: [String] = []
            for entry in partKeys {
                let matched = phoneticallyMatches(token, entry.part)
                    || (isFrontVowelSpellingVariant(token, entry.part)
                        && (directAddress
                            || hasMatchingFollowingSurname(
                                after: range,
                                in: working,
                                candidate: entry.part,
                                targetNames: words.targetNames
                            )))
                if matched, !candidates.contains(where: { folded($0) == entry.folded }) {
                    candidates.append(entry.part)
                }
            }
            guard candidates.count == 1, let replacement = candidates.first,
                  targetSet.contains(folded(replacement)) else { continue }
            guard followingNameIsOnScreen(
                after: range, in: working, replacement: replacement, targetNames: words.targetNames
            ) else {
                continue
            }
            if isSentenceInitial(range, in: working),
               !hasSentenceInitialNameEvidence(token: token, range: range, in: working) {
                continue
            }
            replacements.append((range, replacement))
        }

        guard !replacements.isEmpty else { return (working, merged.count) }
        var result = working
        for replacement in replacements.reversed() {
            result.replaceSubrange(replacement.range, with: replacement.value)
        }
        return (result, merged.count + replacements.count)
    }

    /// Repairs 2-token Title-Cased ASR splits like "Kai Lee" -> "Kylie" when
    /// the joined name phonetically matches an unambiguous screen target.
    private static func repairMergedSplitNames(
        _ text: String,
        targetWords: [String],
        allParts: [String],
        targetNames: [[String]],
        maxReplacements: Int,
        protectedValues: [String],
        extraProtectedRanges: [NSRange] = []
    ) -> (text: String, count: Int) {
        guard maxReplacements > 0, !targetWords.isEmpty, !text.isEmpty else { return (text, 0) }
        let fullRange = NSRange(text.startIndex..., in: text)
        let matches = splitNamePairRegex.matches(in: text, range: fullRange)
        guard !matches.isEmpty else { return (text, 0) }

        let protectedRanges = protectedRanges(in: text, values: protectedValues) + extraProtectedRanges
        let foldedAll = Set(allParts.map(folded))
        var replacements: [(range: Range<String.Index>, value: String)] = []

        for match in matches {
            guard replacements.count < maxReplacements else { break }
            guard !protectedRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }),
                  let full = Range(match.range, in: text),
                  let firstRange = Range(match.range(at: 1), in: text),
                  let secondRange = Range(match.range(at: 2), in: text) else {
                continue
            }
            let first = String(text[firstRange])
            let second = String(text[secondRange])
            // If both tokens already belong to a real multi-word screen name, keep them.
            if foldedAll.contains(folded(first)) && foldedAll.contains(folded(second)) {
                continue
            }
            if ContextEntityExtractor.isCommonDictionaryWord(first),
               !ContextEntityExtractor.isFramedPersonalName(first) {
                continue
            }
            let merged = first + second

            let candidates = targetWords.filter { target in
                target.count >= 4 && phoneticallyMatches(merged, target)
            }
            let unique = Set(candidates.map(folded))
            guard unique.count == 1,
                  let replacement = candidates.first,
                  !SpellCheckSerialization.isSpelledCorrectly(replacement.lowercased(), language: "en"),
                  followingNameIsOnScreen(
                    after: full,
                    in: text,
                    replacement: replacement,
                    targetNames: targetNames
                  ) else {
                continue
            }
            replacements.append((full, replacement))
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

    static func phoneticallyMatches(_ spoken: String, _ target: String) -> Bool {
        let fSpoken = folded(spoken).filter(\.isLetter)
        let fTarget = folded(target).filter(\.isLetter)
        guard fSpoken.count >= 2, fTarget.count >= 2 else { return false }
        let distance = CorrectionDiffEngine.levenshtein(fSpoken, fTarget)
        if soundKey(spoken) == soundKey(target), distance <= maxEditDistance {
            return true
        }
        guard fSpoken.count >= 4, fTarget.count >= 4 else {
            return false
        }
        if ContextEntityExtractor.isCommonDictionaryWord(fSpoken),
           !ContextEntityExtractor.isFramedPersonalName(spoken) {
            return false
        }
        guard distance <= 4,
              initialSoundClass(fSpoken) == initialSoundClass(fTarget) else {
            return false
        }
        return extendedPhoneticKey(fSpoken) == extendedPhoneticKey(fTarget)
    }

    private static let frontVowelGroup: Set<Character> = ["e", "i", "y"]

    /// Matches equal-length names (4+ letters) that share an identical
    /// consonant skeleton and differ only in front-vowel spelling (`e`/`i`/`y`),
    /// such as "Ilona"/"Elona", "Elina"/"Elena", "Erwin"/"Irwin".
    /// Restricted by callers to direct address or surname-corroborated mentions
    /// so third-person pairs like "Evan"/"Ivan" are never rewritten blindly.
    static func isFrontVowelSpellingVariant(_ spoken: String, _ target: String) -> Bool {
        let a = folded(spoken).filter(\.isLetter)
        let b = folded(target).filter(\.isLetter)
        guard a.count >= 4, a.count == b.count else { return false }
        if ContextEntityExtractor.isCommonDictionaryWord(a),
           !ContextEntityExtractor.isFramedPersonalName(spoken) {
            return false
        }
        let distance = CorrectionDiffEngine.levenshtein(a, b)
        let maxVowelDiffs = a.count >= 5 ? 2 : 1
        guard distance >= 1, distance <= maxVowelDiffs else { return false }
        for (chA, chB) in zip(a, b) where chA != chB {
            if !frontVowelGroup.contains(chA) || !frontVowelGroup.contains(chB) {
                return false
            }
        }
        return true
    }

    private static func hasGermanDirectGreetingPrefix(
        before range: Range<String.Index>,
        in text: String
    ) -> Bool {
        let prefix = String(text[..<range.lowerBound])
        return prefix.range(
            of: #"(?i)(?:^|[\n.!?]\s*)(?:hallo|servus|moin|grüezi|liebe[rs]?|guten\s+(?:morgen|tag|abend))[\s,]+$"#,
            options: .regularExpression
        ) != nil
    }

    private static func hasMatchingFollowingSurname(
        after range: Range<String.Index>,
        in text: String,
        candidate: String,
        targetNames: [[String]]
    ) -> Bool {
        followingNameMatchesTarget(
            after: range,
            in: text,
            targetPart: candidate,
            targetNames: targetNames,
            requireFollowingPart: true
        )
    }

    private static func followingNameMatchesTarget(
        after range: Range<String.Index>,
        in text: String,
        targetPart: String,
        targetNames: [[String]],
        requireFollowingPart: Bool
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
        guard !followingParts.isEmpty else { return !requireFollowingPart }
        let foldedTarget = folded(targetPart)
        return targetNames.contains { name in
            name.indices.contains { index in
                name[index] == foldedTarget && name.dropFirst(index + 1).starts(with: followingParts)
            }
        }
    }

    static func initialSoundClass(_ foldedWord: String) -> Character {
        if foldedWord.hasPrefix("kn") || foldedWord.hasPrefix("gn") { return "n" }
        if foldedWord.hasPrefix("wr") { return "r" }
        if foldedWord.hasPrefix("ph") { return "f" }
        if foldedWord.hasPrefix("ps") { return "s" }
        if foldedWord.hasPrefix("ge") || foldedWord.hasPrefix("gi") || foldedWord.hasPrefix("gy") || foldedWord.hasPrefix("j") {
            return "j"
        }
        if foldedWord.hasPrefix("ch") && !foldedWord.hasPrefix("chr") { return "c" }
        if foldedWord.hasPrefix("ce") || foldedWord.hasPrefix("ci") || foldedWord.hasPrefix("cy") || foldedWord.hasPrefix("s") || foldedWord.hasPrefix("z") {
            return "s"
        }
        if foldedWord.hasPrefix("c") || foldedWord.hasPrefix("k") || foldedWord.hasPrefix("q") {
            return "k"
        }
        if foldedWord.hasPrefix("v") || foldedWord.hasPrefix("f") { return "f" }
        return foldedWord.first ?? " "
    }

    static func extendedPhoneticKey(_ word: String) -> String {
        var text = folded(word).filter(\.isLetter)
        if text == "sean" { return "shon" }
        if text == "shawn" || text == "shaun" { return "shon" }
        if text == "siobhan" || text == "shavon" || text == "shavonne" { return "shavon" }
        if text.hasPrefix("geoff") { text = "jeff" + text.dropFirst(5) }
        if text.hasPrefix("cait") || text.hasPrefix("kait") || text.hasPrefix("kate") {
            text = "kait" + text.dropFirst(4)
        } else if text.hasPrefix("chloe") || text.hasPrefix("khloe") || text.hasPrefix("kloe") {
            text = "kloi" + text.dropFirst(text.hasPrefix("kloe") ? 4 : 5)
        }
        if text.hasPrefix("kn") || text.hasPrefix("gn") || text.hasPrefix("wr") {
            text = String(text.dropFirst())
        }
        for (cluster, replacement) in [
            ("kyleigh", "kaili"), ("kailee", "kaili"), ("kylee", "kaili"), ("kylie", "kaili"),
            ("sch", "sh"), ("chr", "kr"), ("ph", "f"), ("ck", "k"), ("qu", "kw"),
            ("gh", ""), ("ee", "i"), ("ea", "i"), ("ey", "i"), ("ie", "i"), ("ei", "i"),
            ("ou", "u"), ("oo", "u"), ("lyn", "lin"),
        ] {
            text = text.replacingOccurrences(of: cluster, with: replacement)
        }
        return soundKey(text)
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
        followingNameMatchesTarget(
            after: range,
            in: text,
            targetPart: replacement,
            targetNames: targetNames,
            requireFollowingPart: false
        )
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

    private static let splitNamePairRegex = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{M}\p{N}'’\-])(\p{Lu}[\p{Ll}\p{M}]{1,19})[ \t]+(\p{Lu}[\p{Ll}\p{M}]{1,19})(?![\p{L}\p{M}\p{N}\-])"#
    )
}
