import Foundation
import os

/// Bounded, text-free proof of what the local learned-entity consumer did.
/// Counts represent distinct learned entities, never transcript spans or
/// entity values. Manual dictionary and base context values are excluded.
struct ContextualEntityRepairProvenance: Sendable, Equatable, Hashable {
    static let maximumCount = ContextPersonalizationExposure.maximumCount

    let learnedEntityConsideredCount: Int
    let learnedEntityMatchedCount: Int
    let learnedEntityAppliedCount: Int

    static let none = ContextualEntityRepairProvenance()

    init(
        learnedEntityConsideredCount: Int = 0,
        learnedEntityMatchedCount: Int = 0,
        learnedEntityAppliedCount: Int = 0
    ) {
        self.learnedEntityConsideredCount = Self.bounded(learnedEntityConsideredCount)
        self.learnedEntityMatchedCount = min(
            Self.bounded(learnedEntityMatchedCount),
            self.learnedEntityConsideredCount
        )
        self.learnedEntityAppliedCount = min(
            Self.bounded(learnedEntityAppliedCount),
            self.learnedEntityMatchedCount
        )
    }

    private static func bounded(_ count: Int) -> Int {
        min(max(count, 0), maximumCount)
    }
}

struct ContextualEntityRepairResult: Sendable, Equatable {
    let text: String
    let personalization: ContextualEntityRepairProvenance
}

enum ContextualEntityRepair {
    private static let maxEntities = 16
    private static let maxReplacements = 12

    static func repair(
        _ text: String,
        using packet: ContextPacket?,
        suppressedDomainHosts: Set<String> = [],
        dictionaryWrittenForms: [String] = [],
        fallbackSenderName: String? = nil
    ) -> ContextualEntityRepairResult {
        guard let packet, !text.isEmpty, packet.intent.allowsBiasTerms else {
            return ContextualEntityRepairResult(text: text, personalization: .none)
        }

        var result = repairActiveRecipientDirectAddress(
            text,
            using: packet,
            fallbackSenderName: fallbackSenderName
        )
        // The pipeline supplies the full active dictionary, even when the
        // bounded context packet omits an entry. These values only veto
        // spelling swaps; they never seed screen-name replacements.
        var protectedValues = dictionaryWrittenForms
            + packet.entities.filter { $0.source == .dictionary }.map(\.value)
        var replacementCount = 0
        var learnedMatchedCount = 0
        var learnedAppliedCount = 0
        let entities = Array(packet.entities
            .filter { entity in
                guard entity.trustTier == .biasTerm || entity.trustTier == .grounding else { return false }
                guard !entity.isSensitive else { return false }
                guard entity.value.count >= 3, entity.value.count <= 80 else { return false }
                if entity.type == .siteDomain {
                    guard !entity.value.contains("/"), !entity.value.contains("://") else {
                        return false
                    }
                    if isSuppressedDomain(entity.value, hosts: suppressedDomainHosts) {
                        return false
                    }
                }
                return repairableTypes.contains(entity.type)
            }
            .sorted { $0.rankingScore > $1.rankingScore }
            .prefix(maxEntities))
        let learnedConsideredCount = entities.filter {
            $0.personalizationOrigin == .learned
                && $0.personalizationChangedEntityPayload == true
        }.count

        var cachedEmailClosingRanges: [NSRange]?
        for entity in entities {
            let isLearnedExperimentValue = entity.personalizationOrigin == .learned
                && entity.personalizationChangedEntityPayload == true
            guard replacementCount < maxReplacements else { break }
            guard !containsExactValue(result, entity.value) else { continue }

            for spokenForm in entity.spokenForms {
                guard replacementCount < maxReplacements else { break }
                guard shouldAttempt(spokenForm: spokenForm, entity: entity, surface: packet.surface) else { continue }
                let excludedRanges: [NSRange]
                if packet.surface.kind == .email
                    && entity.type == .personName
                    && entity.source != .dictionary {
                    if cachedEmailClosingRanges == nil {
                        cachedEmailClosingRanges = protectedClosingRanges(
                            in: result,
                            fallbackSenderName: fallbackSenderName,
                            isEmailSurface: true
                        )
                    }
                    excludedRanges = cachedEmailClosingRanges ?? []
                } else {
                    excludedRanges = []
                }
                let (updated, count) = replacePhrase(
                    spokenForm,
                    with: entity.value,
                    in: result,
                    entityType: entity.type,
                    excludedRanges: excludedRanges
                )
                if count > 0 {
                    if isLearnedExperimentValue {
                        learnedMatchedCount += 1
                    }
                    let changed = updated != result
                    result = updated
                    if changed {
                        cachedEmailClosingRanges = nil
                    }
                    replacementCount += count
                    protectedValues.append(entity.value)
                    if isLearnedExperimentValue, changed {
                        learnedAppliedCount += 1
                    }
                    break
                }
            }
        }

        // Explicit spoken forms win first; the remaining budget aligns
        // sound-alike name spellings ("Nick" → "Nik") with the screen.
        result = ScreenNameSpellingRepair.repair(
            result,
            using: packet,
            maxReplacements: maxReplacements - replacementCount,
            protectedValues: protectedValues,
            fallbackSenderName: fallbackSenderName
        ).text

        return ContextualEntityRepairResult(
            text: result,
            personalization: ContextualEntityRepairProvenance(
                learnedEntityConsideredCount: learnedConsideredCount,
                learnedEntityMatchedCount: learnedMatchedCount,
                learnedEntityAppliedCount: learnedAppliedCount
            )
        )
    }

    /// Runs only direct-address + screen spelling repair (without full entity
    /// substitution), used after AI cleanup so an LLM cannot revert an
    /// on-screen spelling (e.g. "Nik" -> "Nick").
    static func repairScreenNamesOnly(
        _ text: String,
        using packet: ContextPacket?,
        dictionaryWrittenForms: [String] = [],
        fallbackSenderName: String? = nil
    ) -> String {
        guard let packet, !text.isEmpty, packet.intent.allowsBiasTerms else {
            return text
        }
        let directRepaired = repairActiveRecipientDirectAddress(
            text,
            using: packet,
            fallbackSenderName: fallbackSenderName
        )
        let protectedValues = dictionaryWrittenForms
            + packet.entities.filter { $0.source == .dictionary }.map(\.value)
        return ScreenNameSpellingRepair.repair(
            directRepaired,
            using: packet,
            maxReplacements: maxReplacements,
            protectedValues: protectedValues,
            fallbackSenderName: fallbackSenderName
        ).text
    }

    private static func repairActiveRecipientDirectAddress(
        _ text: String,
        using packet: ContextPacket,
        fallbackSenderName: String? = nil
    ) -> String {
        guard let recipient = packet.activeRecipient,
              recipient.confidence >= 0.9,
              isEligibleRecipientSurface(packet),
              recipient.firstName.count >= 2 else {
            return text
        }

        let normalizedRecipient = recipient.firstName
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
        let acceptedRanges = directAddressCandidateRanges(
            in: text,
            fallbackSenderName: fallbackSenderName,
            isEmailSurface: packet.surface.kind == .email
        ).filter { candidate in
            guard let range = Range(candidate.range, in: text) else { return false }
            let rawSpoken = String(text[range])
            let normalizedSpoken = rawSpoken
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                .lowercased()
            guard !commonDirectAddressVocatives.contains(normalizedSpoken),
                  !nonNameDirectAddressWords.contains(normalizedSpoken) else {
                return false
            }
            if candidate.isClosingCommaFree,
               rawSpoken.first?.isUppercase != true,
               ContextEntityExtractor.isCommonDictionaryWord(rawSpoken) {
                return false
            }
            if normalizedSpoken == normalizedRecipient {
                return true
            }
            let distance = CorrectionDiffEngine.levenshtein(
                normalizedSpoken,
                normalizedRecipient
            )
            if candidate.isCommaFree || normalizedRecipient.count <= 2 {
                return distance <= 2
                    && ScreenNameSpellingRepair.soundKey(normalizedSpoken)
                        == ScreenNameSpellingRepair.soundKey(normalizedRecipient)
            }
            if distance == 1 && CorrectionDiffEngine.phoneticallySimilar(
                normalizedSpoken,
                normalizedRecipient
            ) {
                return true
            }
            return distance <= 2 && (
                ScreenNameSpellingRepair.phoneticallyMatches(
                    normalizedSpoken,
                    normalizedRecipient
                )
                || ScreenNameSpellingRepair.isFrontVowelSpellingVariant(
                    rawSpoken,
                    recipient.firstName
                )
            )
        }
        guard !acceptedRanges.isEmpty else { return text }

        var result = text
        for candidate in acceptedRanges.sorted(by: {
            $0.range.location > $1.range.location
        }) {
            guard let range = Range(candidate.range, in: result) else { continue }
            result.replaceSubrange(range, with: recipient.firstName)
        }
        return result
    }

    private struct DirectAddressCandidateRule {
        let regex: NSRegularExpression
        let isCommaFree: Bool
        let isClosingCommaFree: Bool
    }

    private struct DirectAddressCandidateMatch {
        let range: NSRange
        let isCommaFree: Bool
        let isClosingCommaFree: Bool
    }

    static func directAddressTokenRanges(
        in text: String,
        fallbackSenderName: String? = nil,
        isEmailSurface: Bool = false
    ) -> [NSRange] {
        directAddressCandidateRanges(
            in: text,
            fallbackSenderName: fallbackSenderName,
            isEmailSurface: isEmailSurface
        ).map(\.range)
    }

    static func protectedClosingRanges(
        in text: String,
        fallbackSenderName: String? = nil,
        isEmailSurface: Bool = false
    ) -> [NSRange] {
        guard isEmailSurface else { return [] }
        let fullRange = NSRange(text.startIndex..., in: text)
        if let sender = fallbackSenderName?
               .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !sender.isEmpty {
            let collapsed = text
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: #"[.!?]+$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !collapsed.isEmpty,
               collapsed.compare(sender, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
                return [fullRange]
            }
        }
        let nsText = text as NSString
        var protectedClosingRanges: [NSRange] = []
        if let block = EmailClosingGrammar.extractTrailingClosingBlock(
            from: text,
            allowSingleNewline: true,
            fallbackSenderName: fallbackSenderName
        ) {
            if block.matchRange.location > 0 || nsText.substring(with: block.matchRange).contains("\n") {
                protectedClosingRanges.append(block.matchRange)
            }
        }
        if let inline = EmailClosingGrammar.extractInlineClosing(
            from: text,
            fallbackSenderName: fallbackSenderName
        ) {
            let matchesConfiguredEmailSender: Bool
            if isEmailSurface,
               let sender = fallbackSenderName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !sender.isEmpty,
               let matchedName = inline.name {
                matchesConfiguredEmailSender = matchedName.compare(
                    sender,
                    options: [.caseInsensitive, .diacriticInsensitive]
                ) == .orderedSame
            } else {
                matchesConfiguredEmailSender = false
            }
            if inline.matchRange.location > 0 || matchesConfiguredEmailSender {
                protectedClosingRanges.append(inline.matchRange)
            }
        }
        if let structuralRange = EmailClosingGrammar.structuralInlineClosingCueRange(
            in: text,
            fallbackSenderName: fallbackSenderName
        ), structuralRange.location > 0 {
            protectedClosingRanges.append(structuralRange)
        }
        return protectedClosingRanges
    }

    private static func directAddressCandidateRanges(
        in text: String,
        fallbackSenderName: String? = nil,
        isEmailSurface: Bool = false
    ) -> [DirectAddressCandidateMatch] {
        let fullRange = NSRange(text.startIndex..., in: text)
        let protectedClosingRanges = protectedClosingRanges(
            in: text,
            fallbackSenderName: fallbackSenderName,
            isEmailSurface: isEmailSurface
        )

        var candidates: [DirectAddressCandidateMatch] = []
        for rule in directAddressCandidateRules {
            for match in rule.regex.matches(in: text, range: fullRange).prefix(4) {
                let range = match.range(at: 1)
                guard range.location != NSNotFound, range.length > 0 else { continue }
                guard !protectedClosingRanges.contains(where: {
                    NSIntersectionRange($0, range).length > 0
                }) else {
                    continue
                }
                candidates.append(DirectAddressCandidateMatch(
                    range: range,
                    isCommaFree: rule.isCommaFree,
                    isClosingCommaFree: rule.isClosingCommaFree
                ))
            }
        }

        // Prefer the longest token at a shared start and keep only
        // non-overlapping source ranges. This removes duplicate name ranges
        // matched by more than one pattern without allowing one replacement to
        // mutate the range of another.
        let ordered = candidates.sorted {
            if $0.range.location == $1.range.location {
                if $0.range.length != $1.range.length {
                    return $0.range.length > $1.range.length
                }
                return !$0.isCommaFree && $1.isCommaFree
            }
            return $0.range.location < $1.range.location
        }
        var unique: [DirectAddressCandidateMatch] = []
        for candidate in ordered {
            guard !unique.contains(where: {
                NSIntersectionRange($0.range, candidate.range).length > 0
            }) else {
                continue
            }
            unique.append(candidate)
        }
        return unique
    }

    private static func isEligibleRecipientSurface(_ packet: ContextPacket) -> Bool {
        guard packet.targetFingerprint?.isSensitiveInput != true else {
            return false
        }
        let surface = packet.surface
        if BrowserCatalog.isBrowser(surface.bundleId) {
            return SurfaceClassifier.hostName(from: surface.browserURL) != nil
                && [.email, .chat, .social].contains(surface.kind)
                && [.compose, .reply, .comment].contains(surface.fieldKind)
        }
        return [.email, .chat].contains(surface.kind)
            && [.compose, .reply].contains(surface.fieldKind)
    }

    private static func shouldAttempt(
        spokenForm: String,
        entity: ContextEntity,
        surface: SurfaceDescriptor
    ) -> Bool {
        let trimmed = spokenForm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3 else { return false }
        if entity.type == .siteDomain {
            // A bare single token must never be rewritten into a domain; only
            // domain-shaped forms ("substack dot com", "substack.com") qualify.
            guard trimmed.contains(" ") || trimmed.contains(".") else { return false }
        }
        if entity.type == .codeSymbol {
            guard surface.kind == .code || surface.kind == .terminal else { return false }
            if !trimmed.contains(" ") && ContextEntityExtractor.isCommonDictionaryWord(trimmed) {
                return false
            }
        }
        if trimmed == entity.normalizedValue, entity.type == .personName {
            return trimmed.contains(" ")
        }
        if commonUnsafeSpokenForms.contains(trimmed) {
            return false
        }
        return true
    }

    private static let phraseRegexCache = OSAllocatedUnfairLock<[String: NSRegularExpression]>(initialState: [:])

    private static func cachedPhraseRegex(for pattern: String) -> NSRegularExpression? {
        if let cached = phraseRegexCache.withLock({ $0[pattern] }) {
            return cached
        }
        guard let compiled = try? NSRegularExpression(pattern: pattern) else { return nil }
        phraseRegexCache.withLock {
            if $0.count >= 256 { $0.removeAll(keepingCapacity: true) }
            $0[pattern] = compiled
        }
        return compiled
    }

    private static func replacePhrase(
        _ phrase: String,
        with replacement: String,
        in text: String,
        entityType: ContextEntityType,
        excludedRanges: [NSRange] = []
    ) -> (String, Int) {
        let escaped = NSRegularExpression.escapedPattern(for: phrase)
        let pattern: String
        switch entityType {
        case .personHandle, .chatChannel:
            pattern = #"(?i)(?<![A-Za-z0-9_@#])"# + escaped + #"(?![A-Za-z0-9_])"#
        case .fileName, .filePath, .codeSymbol, .ticketID:
            pattern = #"(?i)(?<![A-Za-z0-9_./-])"# + escaped + #"(?![A-Za-z0-9_./-])"#
        default:
            // Negative lookahead prevents re-casing a token that is the leading
            // label of a domain (e.g. brand "Substack" must not turn the
            // "substack" in "substack.com" into "Substack.com").
            pattern = #"(?i)\b"# + escaped + #"\b(?!\.[A-Za-z]{2,})"#
        }

        guard let regex = cachedPhraseRegex(for: pattern) else { return (text, 0) }
        let range = NSRange(text.startIndex..., in: text)
        let matches = regex.matches(in: text, range: range).filter { match in
            !excludedRanges.contains { NSIntersectionRange($0, match.range).length > 0 }
        }
        guard !matches.isEmpty else { return (text, 0) }

        let limitedMatches = Array(matches.prefix(maxReplacements))
        var result = text
        for match in limitedMatches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: replacement)
        }
        return (result, limitedMatches.count)
    }

    private static func containsExactValue(_ text: String, _ value: String) -> Bool {
        text.range(of: value) != nil
    }

    /// True when the entity's host matches a learned "stop expanding this
    /// domain" preference. Hosts compare lowercased with any "www." stripped.
    private static func isSuppressedDomain(_ value: String, hosts: Set<String>) -> Bool {
        guard !hosts.isEmpty else { return false }
        var host = value.lowercased()
            .replacingOccurrences(of: #"^[a-z]+://"#, with: "", options: .regularExpression)
        if let slash = host.firstIndex(of: "/") {
            host = String(host[..<slash])
        }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return hosts.contains(host) || hosts.contains("www." + host)
    }

    private static let repairableTypes: Set<ContextEntityType> = [
        .personName,
        .personHandle,
        .chatChannel,
        .fileName,
        .filePath,
        .repoName,
        .codeSymbol,
        .ticketID,
        .siteDomain,
        .customTerm,
    ]

    private static let commonUnsafeSpokenForms: Set<String> = [
        "mail", "email", "message", "chat", "reply", "search", "file", "code",
        "app", "docs", "team", "teams"
    ]

    private static let commonDirectAddressVocatives: Set<String> = [
        "all", "everyone", "everybody", "folks", "friend", "friends", "guys",
        "people", "team", "teams", "there",
    ]

    private static let nonNameDirectAddressWords: Set<String> = [
        "and", "or", "but", "so", "no", "yes", "yeah", "yep", "nope",
        "well", "now", "then", "when", "where", "what", "why", "how", "who", "which",
        "that", "this", "these", "those", "it", "me", "us", "him", "her", "them",
        "you", "we", "he", "she", "they", "to", "do", "go", "be", "if", "in",
        "on", "at", "by", "up", "of", "as", "is", "my", "an", "am", "back",
        "here", "just", "still", "also", "too", "very", "really", "please",
        "maybe", "actually", "basically",
    ]

    private static let directAddressContinuationPattern =
        #"(?:please\b|(?:can|could|would|will|do|did|are|were|have|had|may|might|should)\s+(?:you|we|i)\b|(?:you|your|yours|yourself|yourselves)\b|(?:i(?:['’](?:m|d|ve|ll))?|we(?:['’](?:re|d|ve|ll))?)\b|let(?:['’]s|\s+us)\b|(?:what|when|where|why|how)\b[^,\n]{0,48}\b(?:you|your)\b)"#

    private static let directAddressCandidateSpecs: [(pattern: String, isCommaFree: Bool, isClosingCommaFree: Bool)] = [
        // Leading closed-class salutation or acknowledgement.
        (#"^\s*(?:hey|hi|hello|yo|sup|dear|hallo|servus|moin|grüezi|liebe[rs]?|thanks|thank\s+you|sorry|okay|ok|cheers|bye|morning|good\s+(?:morning|afternoon|evening|day)|guten\s+(?:morgen|tag|abend))[\s,]+([\p{L}\p{M}'’\-]+)(?=$|[\s,!.?;:—–-])"#, false, false),
        // A leading comma is vocative only when the following clause has
        // explicit conversational evidence. This rejects appositives such as
        // "Henry, the account manager, will join." A later comma may only
        // close with the same addressed token or "please"; otherwise it could
        // be a conversational-looking parenthetical.
        (#"^\s*([\p{L}\p{M}'’\-]+)\s*,\s*(?="#
            + directAddressContinuationPattern
            + #")(?:[^,\n]*|[^,\n]*,\s+(?:\1|please)\s*[.!?]?)\s*$"#, false, false),
        // Comma-free direct second-person opener ("Nick can you send it?",
        // "Nick please check this").
        (#"^\s*([\p{L}\p{M}'’\-]+)\s+(?:(?:can|could|would|will|do|did|are|have)\s+you\b|please\b)"#, true, false),
        // A dash is a delimiter only with whitespace on both sides, never the
        // intra-word hyphen in a name such as Anne-Marie. Like a comma, it
        // requires conversational evidence after it and cannot enclose a
        // later parenthetical.
        (#"^\s*([\p{L}\p{M}'’\-]+)\s+[—–-]\s+(?="#
            + directAddressContinuationPattern
            + #")(?:(?!\s+[—–-]\s+)[\s\S])*$"#, false, false),
        // A closing comma-separated name needs second-person evidence
        // in its final comma-free sentence. This rejects list-like text such as
        // "We shortlisted Alice, Henry." and trailing signatures after a period.
        (#"\b(?:you|your|yours|yourself|yourselves)\b[^,.\n!?;]*,\s+([\p{L}\p{M}'’\-]+)\s*[.!?]?\s*$"#, false, false),
        // Comma-free closing vocative after an explicit second-person question.
        (#"^\s*(?:how\s+are\s+you|are\s+you\s+[\p{L}\p{M}'’\-]+|what\s+do\s+you\s+think|did\s+you\s+[\p{L}\p{M}'’\-]+|do\s+you\s+[\p{L}\p{M}'’\-]+|can\s+you\s+[^,.\n]{1,40}|could\s+you\s+[^,.\n]{1,40})\s+([\p{L}\p{M}'’\-]+)\s*[?!.]?\s*$"#, true, true),
        // Name-only utterance, with optional terminal punctuation.
        (#"^\s*([\p{L}\p{M}'’\-]+)\s*[.!?]?\s*$"#, false, false),
    ]

    private static let directAddressCandidateRules: [DirectAddressCandidateRule] =
        directAddressCandidateSpecs.compactMap { spec in
            guard let regex = try? NSRegularExpression(pattern: spec.pattern, options: [.caseInsensitive]) else {
                return nil
            }
            return DirectAddressCandidateRule(
                regex: regex,
                isCommaFree: spec.isCommaFree,
                isClosingCommaFree: spec.isClosingCommaFree
            )
        }
}
