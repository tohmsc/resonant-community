import Foundation

/// Derives clean, scannable one-line gists from meeting notes and filters out
/// legacy synthetic placeholder summaries (`"**Title** with ... focused on ..."`).
enum MeetingSummaryGist: Sendable {

    private static let boilerplateHeadings: Set<String> = [
        "overview",
        "summary",
        "meeting summary",
        "recap",
        "discussion",
        "topics",
        "key points",
        "key discussion points",
        "key takeaways",
        "takeaways",
        "highlights",
        "decisions",
        "decisions made",
        "agreed changes",
        "next steps",
        "action items",
        "follow-ups",
        "follow ups",
        "immediate actions",
        "deal next steps",
        "hiring next steps",
        "experiments & owners",
        "experiments and owners",
        "top of mind",
        "progress & wins",
        "progress and wins",
        "blockers",
        "blockers & support needed",
        "blockers and support needed",
        "blockers & risks",
        "blockers and risks",
        "status & updates",
        "status and updates",
        "customer context & goals",
        "customer context and goals",
        "pain points & requests",
        "pain points and requests",
        "open questions",
        "open questions & objections",
        "open questions and objections",
        "overall signal",
        "experience & deep-dive highlights",
        "experience and deep-dive highlights",
        "areas to probe / questions",
        "metrics & highlights",
        "problem & scope",
        "critique & feedback",
        "what went well",
        "what slowed us down",
        "root causes & agreements",
        "your notes, expanded",
        "notes",
        "bookmarked moments",
        "shared screens",
        "transcript",
        "enhanced notes",
        "user notes",
        "post-meeting notes",
        "context",
        "context and introductions",
        "context & introductions",
        "introductions",
        "background",
        "agenda",
        "parking lot",
        "additional notes",
    ]

    private static let exactNoisePhrases: Set<String> = [
        "meeting notes captured",
        "no notes or speech captured yet",
        "no notes yet",
        "recording only",
        "transcript only",
        "no explicit decisions detected in transcript",
        "no concrete action items detected",
        "no blockers raised during this session",
        "no open questions recorded",
        "no additional discussion points captured",
        "no discussion points captured",
        "no action items",
    ]

    /// Strict detector safe for destructive persistence (`entry.summary` overwrite/clear):
    /// matches only single-line legacy `LocalMeetingNoteSynthesizer` outputs and fallbacks,
    /// never matching genuine prose or multiline imported summaries.
    static func isLegacySynthesizerSentence(_ text: String, title: String? = nil) -> Bool {
        guard !text.contains("\n"), !text.contains("\r") else { return false }
        let stripped = normalizedWhitespaceAndStrippedMarkdown(text)
        guard !stripped.isEmpty else { return true }

        let lower = stripped.lowercased()
        let withoutTrailingDot = lower.trimmingCharacters(in: CharacterSet(charactersIn: ".:"))
        if withoutTrailingDot == "meeting notes captured"
            || withoutTrailingDot == "no notes or speech captured yet" {
            return true
        }

        let cleanTitle = normalizedTitle(title)
        if lower.range(of: #"^discussion focused on [a-z0-9_-]+(?:,\s*[a-z0-9_-]+){0,3}\.?$"#, options: .regularExpression) != nil {
            return true
        }

        if let focusedRange = lower.range(of: " focused on ") {
            let prefix = String(lower[..<focusedRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let rawPrefix = strippedBeforeFocusedOn(stripped).trimmingCharacters(in: .whitespaces)
            let suffix = String(lower[focusedRange.upperBound...])
                .trimmingCharacters(in: CharacterSet(charactersIn: ". \t"))
            if !containsSentenceBreak(rawPrefix) {
                let hasDurationOrSpeakerHeader = prefix.range(of: #"\(\d+m\)$"#, options: .regularExpression) != nil
                    || hasRawSpeakerOrEmailWith(lowerPrefix: prefix, rawPrefix: rawPrefix)
                if hasDurationOrSpeakerHeader && isSingleWordKeywordList(suffix, minCount: 1, maxCount: 4) {
                    return true
                }
                if !cleanTitle.isEmpty,
                   isSingleWordKeywordList(suffix, minCount: 2, maxCount: 4),
                   prefix == cleanTitle || isCompleteLegacyTitleWithHeader(
                       rawText: rawPrefix,
                       lowerText: prefix,
                       cleanTitle: cleanTitle,
                       requireDuration: false
                   ) {
                    return true
                }
            }
        }

        if !cleanTitle.isEmpty {
            if lower.hasPrefix(cleanTitle),
               lower.dropFirst(cleanTitle.count).trimmingCharacters(in: .whitespaces).range(
                   of: #"^\(\d+m\)\.?$"#,
                   options: .regularExpression
               ) != nil {
                return true
            }
            if isCompleteLegacyTitleWithHeader(
                rawText: stripped,
                lowerText: lower,
                cleanTitle: cleanTitle,
                requireDuration: true
            ) {
                return true
            }
            if let rawTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawTitle.isEmpty {
                let trimmed = text.trimmingCharacters(in: .whitespaces)
                let marker = "**\(rawTitle)** with "
                if trimmed.hasPrefix(marker),
                   isLegacyParticipantHeaderTail(String(trimmed.dropFirst(marker.count)), requireDuration: false) {
                    return true
                }
            }
        }

        return hasRawSpeakerOrEmailWith(lowerPrefix: lower, rawPrefix: stripped, requireSentenceEnd: true)
    }

    /// Presentation-only filter for feed previews and topic gist extraction:
    /// hides legacy synthesizer outputs as well as bare template headings or exact title echoes.
    static func isSyntheticNoise(_ text: String, title: String? = nil) -> Bool {
        let stripped = normalizedWhitespaceAndStrippedMarkdown(text)
        guard !stripped.isEmpty else { return true }
        if isLegacySynthesizerSentence(text, title: title) {
            return true
        }

        let lower = stripped.lowercased()
        let withoutTrailingDot = lower.trimmingCharacters(in: CharacterSet(charactersIn: ".:"))
        if exactNoisePhrases.contains(withoutTrailingDot) || boilerplateHeadings.contains(withoutTrailingDot) {
            return true
        }

        let cleanTitle = normalizedTitle(title)
        if !cleanTitle.isEmpty && withoutTrailingDot == cleanTitle {
            return true
        }

        if let focusedRange = lower.range(of: " focused on ") {
            let suffix = String(lower[focusedRange.upperBound...])
                .trimmingCharacters(in: CharacterSet(charactersIn: ". \t"))
            if isSingleWordKeywordList(suffix, minCount: 2, maxCount: 4) {
                return true
            }
        }

        return false
    }

    /// Returns a clean one-line summary for `markdown`, or `""` when none exists.
    static func summary(forMarkdown markdown: String, title: String? = nil) -> String {
        deriveSummary(fromMarkdown: markdown, title: title) ?? ""
    }

    /// Returns `true` if `text` trims to a non-empty string.
    static func hasText(_ text: String?) -> Bool {
        cleanedNonEmpty(text) != nil
    }

    /// Returns `text` trimmed, or `nil` when nil/whitespace-only.
    static func cleanedNonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Resolves the initial `MeetingEntry.summary` during finalization without preserving legacy noise.
    static func resolvedInitialSummary(
        isContinuation: Bool,
        existing: String?,
        fallback: String?,
        synthesized: String,
        title: String?
    ) -> String? {
        if isContinuation {
            return nonLegacyCandidate(synthesized, title: title)
        }
        return nonLegacyCandidate(existing, title: title)
            ?? nonLegacyCandidate(fallback, title: title)
            ?? nonLegacyCandidate(synthesized, title: title)
    }

    /// Updates `entry.summary` during regeneration when empty, legacy noise, or matching
    /// the gist derived from `previousEnhancedNotes`, while preserving independent summaries.
    static func mergedRegeneratedSummary(
        existing: String?,
        previousEnhancedNotes: String? = nil,
        incoming: String,
        title: String?
    ) -> String? {
        mergedSummary(
            existing: existing,
            previousEnhancedNotes: previousEnhancedNotes,
            incoming: incoming,
            title: title
        )
    }

    /// Resolves persisted `entry.summary` during background enhancement: updates empty, legacy noise,
    /// or outdated generated gists while preserving independent authored/imported summaries.
    static func mergedPersistedSummary(
        existing: String?,
        previousEnhancedNotes: String? = nil,
        incoming: String?,
        title: String?
    ) -> String? {
        mergedSummary(
            existing: existing,
            previousEnhancedNotes: previousEnhancedNotes,
            incoming: incoming,
            title: title
        )
    }

    /// Builds the intro lines and summary bullet for `LocalMeetingQAEngine`'s follow-up email recipe,
    /// deduplicating against the first human anchors so bullets do not repeat verbatim.
    static func recapIntroLines(
        title: String,
        greetingTarget: String,
        enhancedNotes: String?,
        fallbackMarkdown: String,
        anchors: [String]
    ) -> [String] {
        var lines = [
            "**Subject:** Recap & Next Steps — \(title)",
            "",
            "Hi \(greetingTarget),",
            "",
            "Thanks for joining **\(title)**. Here is a quick summary:",
        ]
        let anchorKeys = Set(anchors.prefix(3).map(normalizedComparisonKey))
        if let gist = deriveSummary(fromMarkdown: enhancedNotes ?? fallbackMarkdown, title: title),
           !anchorKeys.contains(normalizedComparisonKey(gist)) {
            lines.append("- \(gist)")
        } else if anchors.isEmpty {
            lines.append("- Recap and next steps from our conversation are below.")
        }
        return lines
    }

    private static func mergedSummary(
        existing: String?,
        previousEnhancedNotes: String?,
        incoming: String?,
        title: String?
    ) -> String? {
        let cleanIncoming = nonLegacyCandidate(incoming, title: title)
        guard !isReplaceableSummary(existing, previousEnhancedNotes: previousEnhancedNotes, title: title) else {
            return cleanIncoming
        }
        return cleanedNonEmpty(existing)
    }

    private static func isReplaceableSummary(
        _ existing: String?,
        previousEnhancedNotes: String?,
        title: String?
    ) -> Bool {
        guard let trimmed = cleanedNonEmpty(existing) else {
            return true
        }
        if isLegacySynthesizerSentence(trimmed, title: title) {
            return true
        }
        if let previousEnhancedNotes,
           let previousGist = deriveSummary(fromMarkdown: previousEnhancedNotes, title: title),
           normalizedComparisonKey(previousGist) == normalizedComparisonKey(trimmed) {
            return true
        }
        return false
    }

    private static func nonLegacyCandidate(_ raw: String?, title: String?) -> String? {
        guard let trimmed = cleanedNonEmpty(raw),
              !isLegacySynthesizerSentence(trimmed, title: title) else {
            return nil
        }
        return trimmed
    }

    private static func normalizedWhitespaceAndStrippedMarkdown(_ text: String) -> String {
        stripInlineMarkdown(text)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizedTitle(_ title: String?) -> String {
        guard let title else { return "" }
        return normalizedWhitespaceAndStrippedMarkdown(title).lowercased()
    }

    private static func normalizedComparisonKey(_ text: String) -> String {
        normalizedWhitespaceAndStrippedMarkdown(text)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".:"))
            .lowercased()
    }

    private static func strippedBeforeFocusedOn(_ text: String) -> String {
        guard let range = text.range(of: " focused on ", options: .caseInsensitive) else {
            return text
        }
        return String(text[..<range.lowerBound])
    }

    private static func containsSentenceBreak(_ text: String) -> Bool {
        text.range(of: #"[.!?]\s+"#, options: .regularExpression) != nil
    }

    private static func isLegacyParticipantList(_ rawList: String) -> Bool {
        let trimmed = rawList.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.range(of: #"[!?;:]|[.!?]\s+"#, options: .regularExpression) == nil else {
            return false
        }
        let chunks = trimmed
            .split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard (1...4).contains(chunks.count),
              chunks.allSatisfy({ !$0.isEmpty }) else {
            return false
        }
        return chunks.allSatisfy { chunk in
            if chunk == "Them" || chunk == "You" {
                return true
            }
            if chunk.range(of: #"^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$"#, options: .regularExpression) != nil {
                return true
            }
            if chunk.range(of: #"^[Ss]peaker\s*\d+$"#, options: .regularExpression) != nil {
                return true
            }
            return chunk.range(
                of: #"^\p{Lu}[\p{L}\p{M}'’.-]*(?:\s+\p{Lu}[\p{L}\p{M}'’.-]*){0,2}$"#,
                options: .regularExpression
            ) != nil
        }
    }

    private static func isLegacyParticipantHeaderTail(_ rawTail: String, requireDuration: Bool) -> Bool {
        var tail = rawTail.trimmingCharacters(in: .whitespacesAndNewlines)
        if tail.hasSuffix(".") {
            tail = String(tail.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        if let durationRange = tail.range(of: #" \(\d+m\)$"#, options: .regularExpression) {
            tail = String(tail[..<durationRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        } else if requireDuration {
            return false
        }
        return isLegacyParticipantList(tail)
    }

    private static func isCompleteLegacyTitleWithHeader(
        rawText: String,
        lowerText: String,
        cleanTitle: String,
        requireDuration: Bool
    ) -> Bool {
        guard !cleanTitle.isEmpty,
              !containsSentenceBreak(rawText),
              lowerText.hasPrefix("\(cleanTitle) with ") else {
            return false
        }
        let searchStart = rawText.index(
            rawText.startIndex,
            offsetBy: min(cleanTitle.count, rawText.count),
            limitedBy: rawText.endIndex
        ) ?? rawText.startIndex
        guard let withRange = rawText.range(of: " with ", options: .caseInsensitive, range: searchStart..<rawText.endIndex)
            ?? rawText.range(of: " with ", options: .caseInsensitive) else {
            return false
        }
        return isLegacyParticipantHeaderTail(String(rawText[withRange.upperBound...]), requireDuration: requireDuration)
    }

    private static func isSingleWordKeywordList(_ suffix: String, minCount: Int, maxCount: Int) -> Bool {
        let chunks = suffix
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard chunks.count >= minCount && chunks.count <= maxCount else { return false }
        return chunks.allSatisfy { $0.range(of: #"^[a-z0-9_-]+$"#, options: .regularExpression) != nil }
    }

    private static func hasRawSpeakerOrEmailWith(
        lowerPrefix: String,
        rawPrefix: String,
        requireSentenceEnd: Bool = false
    ) -> Bool {
        let speakerPattern = requireSentenceEnd
            ? #"\bwith\s+(?:[^()\n]*,\s*)?speaker\s*\d+(?:\s*,\s*[^().\n]+)*(?:\s*\(\d+m\))?\.?$"#
            : #"\bwith\s+speaker\s*\d+\b"#
        if lowerPrefix.range(of: speakerPattern, options: .regularExpression) != nil {
            return true
        }
        let themPattern = requireSentenceEnd
            ? #"\bwith\s+(?:[^()\n]*,\s*)?Them(?:\s*,\s*[^().\n]+)*(?:\s*\(\d+m\))?\.?$"#
            : #"\bwith\s+(?:[^()\n]*,\s*)?Them(?:\b\s*(?:,|\(\d+m\)|\.|$))"#
        if rawPrefix.range(of: themPattern, options: .regularExpression) != nil {
            return true
        }
        let emailPattern = requireSentenceEnd
            ? #"\bwith\s+[^()\n]*[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}[^()\n]*\(\d+m\)\.?$"#
            : #"\bwith\s+[^()\n]*[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}[^()\n]*\(\d+m\)"#
        if lowerPrefix.range(of: emailPattern, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    /// Extracts ordered, deduplicated topic headings (`## ...`, or `### ...` if no
    /// level-2 headings exist) while discarding template/generic boilerplate headings.
    static func extractTopicHeadings(from markdown: String) -> [String] {
        let lines = markdown.components(separatedBy: .newlines)
        let h2 = parseHeadings(in: lines, prefix: "## ")
        let candidates = h2.isEmpty ? parseHeadings(in: lines, prefix: "### ") : h2

        var seen = Set<String>()
        var topics: [String] = []
        for rawHeading in candidates {
            let key = rawHeading.lowercased()
            guard !boilerplateHeadings.contains(key), !seen.contains(key) else {
                continue
            }
            seen.insert(key)
            topics.append(rawHeading)
        }
        return topics
    }

    /// Derives a concise, one-line summary from structured meeting notes without LLM calls.
    /// Prefers 2+ topic headings joined by ` · `, falling back to the first clean
    /// substantive note bullet or sentence, then a single topic heading.
    static func deriveSummary(fromMarkdown markdown: String, title: String? = nil) -> String? {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let topics = extractTopicHeadings(from: trimmed)
            .filter { !isSyntheticNoise($0, title: title) }
        if topics.count >= 2 {
            return clampTopicList(topics, maxTopics: 3, maxLength: 140)
        }

        if let substantive = firstSubstantiveLine(in: trimmed, title: title) {
            return substantive
        }

        if let singleTopic = topics.first, singleTopic.count >= 3 {
            return MeetingActionItemExtractor.wordBoundaryTruncate(singleTopic, maxLength: 140)
        }
        return nil
    }

    /// Resolves the one-line feed preview for a `MeetingEntry`, rejecting legacy
    /// synthesizer noise so older meetings automatically upgrade from `enhancedNotes`.
    static func feedPreview(
        summary: String?,
        enhancedNotes: String?,
        userNotes: String?,
        postMeetingNotes: String?,
        title: String
    ) -> String {
        if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines),
           !summary.isEmpty {
            if let direct = cleanSingleLine(summary, title: title) {
                return direct
            }
            if let derivedFromSummary = deriveSummary(fromMarkdown: summary, title: title) {
                return derivedFromSummary
            }
        }

        if let enhancedNotes = enhancedNotes?.trimmingCharacters(in: .whitespacesAndNewlines),
           !enhancedNotes.isEmpty,
           let derived = deriveSummary(fromMarkdown: enhancedNotes, title: title) {
            return derived
        }

        for rawNotes in [userNotes, postMeetingNotes] {
            guard let text = rawNotes?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            if let line = firstSubstantiveLine(in: text, title: title) {
                return line
            }
        }
        return ""
    }

    // MARK: - Helpers

    private static func parseHeadings(in lines: [String], prefix: String) -> [String] {
        var headings: [String] = []
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(prefix) else { continue }
            let rawTitle = String(trimmed.dropFirst(prefix.count))
            let cleaned = stripInlineMarkdown(rawTitle)
                .trimmingCharacters(in: CharacterSet(charactersIn: ": "))
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            if !cleaned.isEmpty {
                headings.append(cleaned)
            }
        }
        return headings
    }

    private static func clampTopicList(_ topics: [String], maxTopics: Int, maxLength: Int) -> String {
        var chosen: [String] = []
        for topic in topics.prefix(maxTopics) {
            let candidate = (chosen + [topic]).joined(separator: " · ")
            if !chosen.isEmpty && candidate.count > maxLength {
                break
            }
            chosen.append(topic)
        }
        let joined = chosen.joined(separator: " · ")
        return joined.count > maxLength
            ? MeetingActionItemExtractor.wordBoundaryTruncate(joined, maxLength: maxLength)
            : joined
    }

    private static func firstSubstantiveLine(in markdown: String, title: String?) -> String? {
        for rawLine in markdown.components(separatedBy: .newlines) {
            let leadingTrimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if leadingTrimmed.isEmpty || leadingTrimmed.hasPrefix("#") || leadingTrimmed == "---" {
                continue
            }
            // Skip italicized synthesizer placeholders (*No action items.*) and
            // synthesizer-generated raw speaker transcript excerpts (- *Speaker*: ...).
            if isItalicPlaceholder(leadingTrimmed) || isSynthesizerTranscriptLine(rawLine, trimmed: leadingTrimmed) {
                continue
            }
            if let cleaned = cleanSingleLine(leadingTrimmed, title: title) {
                return cleaned
            }
        }
        return nil
    }

    private static func cleanSingleLine(_ rawLine: String, title: String?) -> String? {
        for line in rawLine.components(separatedBy: .newlines) {
            var cleaned = line.trimmingCharacters(in: .whitespaces)
            if cleaned.isEmpty || cleaned.hasPrefix("#") || cleaned == "---" {
                continue
            }
            if isItalicPlaceholder(cleaned) {
                continue
            }
            for prefix in ["- [ ] ", "- [x] ", "- [X] ", "- ", "* ", "• "] {
                if cleaned.hasPrefix(prefix) {
                    cleaned = String(cleaned.dropFirst(prefix.count))
                    break
                }
            }
            cleaned = stripInlineMarkdown(cleaned)
            // Strip inline [MM:SS] or [H:MM:SS] citations so timeline rows stay crisp.
            cleaned = cleaned.replacingOccurrences(
                of: #"\s*\[\d{1,3}:\d{2}(?::\d{2})?\]"#,
                with: "",
                options: .regularExpression
            )
            cleaned = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !cleaned.isEmpty, !isSyntheticNoise(cleaned, title: title) else {
                continue
            }
            return MeetingActionItemExtractor.wordBoundaryTruncate(cleaned, maxLength: 160)
        }
        return nil
    }

    private static func isItalicPlaceholder(_ trimmed: String) -> Bool {
        trimmed.hasPrefix("*") && trimmed.hasSuffix("*") && !trimmed.hasPrefix("**") && trimmed.count > 2
    }

    private static func isSynthesizerTranscriptLine(_ rawLine: String, trimmed: String) -> Bool {
        if rawLine.hasPrefix("  - *") && !rawLine.hasPrefix("  - **") {
            return true
        }
        if trimmed.range(of: #"^-\s+\*[^*]+\*\s*:"#, options: .regularExpression) != nil {
            return true
        }
        if trimmed.range(of: #"\*\([^)]+\)\*\s*\[\d{1,3}:\d{2}(?::\d{2})?\]$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    private static func stripInlineMarkdown(_ text: String) -> String {
        text.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
