import Foundation
import NaturalLanguage

/// Single timestamped line in a meeting transcript used for alignment and citation.
struct MeetingTranscriptLine: Sendable, Equatable {
    let speakerLabel: String
    let text: String
    let offsetSeconds: TimeInterval

    var formattedTimestamp: String {
        MeetingEnhancedNotes.formatCitation(offsetSeconds)
    }

    static func parseLines(
        from utterances: [MeetingUtterance],
        startedAt: Date,
        speakerAliases: MeetingSpeakerAliasMap = [:]
    ) -> [MeetingTranscriptLine] {
        utterances.map { utterance in
            let offset = utterance.resolvedMediaOffset(sessionStartedAt: startedAt)
            return MeetingTranscriptLine(
                speakerLabel: utterance.speaker.resolvedDisplayLabel(using: speakerAliases),
                text: utterance.text.trimmingCharacters(in: .whitespacesAndNewlines),
                offsetSeconds: offset
            )
        }.filter { !$0.text.isEmpty }
    }

    /// Reconstructs speaker/timestamp/text lines from an exported meeting markdown `## Transcript` section.
    static func parseLines(fromMarkdownTranscript transcript: String) -> [MeetingTranscriptLine] {
        let rawLines = transcript.components(separatedBy: .newlines)
        var results: [MeetingTranscriptLine] = []
        var currentSpeaker = "Speaker"
        var currentOffset: TimeInterval = 0
        var hasHeader = false
        var bodyLines: [String] = []

        func flushCurrent() {
            let joined = bodyLines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if hasHeader && !joined.isEmpty {
                results.append(MeetingTranscriptLine(
                    speakerLabel: currentSpeaker,
                    text: joined,
                    offsetSeconds: currentOffset
                ))
            }
            bodyLines.removeAll(keepingCapacity: true)
        }

        for rawLine in rawLines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if hasHeader && !bodyLines.isEmpty {
                    flushCurrent()
                    hasHeader = false
                }
                continue
            }

            if let parsedHeader = parseTranscriptHeader(line) {
                flushCurrent()
                currentSpeaker = parsedHeader.speaker
                currentOffset = parsedHeader.offsetSeconds
                hasHeader = true
            } else if hasHeader {
                bodyLines.append(line)
            } else if let colonRange = line.range(of: ": ") {
                let speaker = String(line[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                let body = String(line[colonRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !speaker.isEmpty && !body.isEmpty {
                    results.append(MeetingTranscriptLine(speakerLabel: speaker, text: body, offsetSeconds: 0))
                }
            }
        }
        flushCurrent()
        return results
    }

    private static func parseTranscriptHeader(_ line: String) -> (speaker: String, offsetSeconds: TimeInterval)? {
        guard line.hasPrefix("**"),
              let closingBold = line.range(of: "**", range: line.index(line.startIndex, offsetBy: 2)..<line.endIndex),
              let openParen = line.range(of: "(", range: closingBold.upperBound..<line.endIndex),
              let closeParen = line.range(of: ")", range: openParen.upperBound..<line.endIndex) else {
            return nil
        }
        let speaker = String(line[line.index(line.startIndex, offsetBy: 2)..<closingBold.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let timeString = String(line[openParen.upperBound..<closeParen.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !speaker.isEmpty, let offset = parseTimestamp(timeString) else {
            return nil
        }
        return (speaker, offset)
    }

    private static func parseTimestamp(_ value: String) -> TimeInterval? {
        let parts = value.split(separator: ":").compactMap { Int($0) }
        switch parts.count {
        case 2:
            return TimeInterval(parts[0] * 60 + parts[1])
        case 3:
            return TimeInterval(parts[0] * 3600 + parts[1] * 60 + parts[2])
        default:
            return nil
        }
    }
}

/// Pure on-device meeting synthesizer implementing Granola's core workflow:
/// merges human-written live jottings as structural bold anchors enriched with
/// timestamp-cited transcript evidence, extracts typed action items, and populates
/// structured template sections using `NaturalLanguage` lexical scoring.
enum LocalMeetingNoteSynthesizer {

    struct Input: Sendable {
        let title: String
        let startedAt: Date
        let durationSeconds: TimeInterval
        let attendees: [String]
        let humanNotes: String
        let transcriptLines: [MeetingTranscriptLine]
        let bookmarks: [MeetingBookmark]
        let template: MeetingTemplate

        init(
            title: String,
            startedAt: Date = Date(),
            durationSeconds: TimeInterval = 0,
            attendees: [String] = [],
            humanNotes: String,
            transcriptLines: [MeetingTranscriptLine],
            bookmarks: [MeetingBookmark] = [],
            template: MeetingTemplate = MeetingTemplate.builtInTemplates[0]
        ) {
            self.title = title
            self.startedAt = startedAt
            self.durationSeconds = durationSeconds
            self.attendees = attendees
            self.humanNotes = humanNotes
            self.transcriptLines = transcriptLines
            self.bookmarks = bookmarks
            self.template = template
        }
    }

    private static let stopwords: Set<String> = [
        "the", "and", "for", "that", "this", "with", "from", "are", "was", "were",
        "have", "has", "had", "not", "but", "you", "your", "they", "their", "them",
        "she", "him", "his", "her", "our", "we", "will", "would", "could", "should",
        "can", "just", "like", "what", "when", "where", "which", "who", "how",
        "why", "about", "into", "over", "after", "before", "there", "here", "then",
        "than", "also", "very", "much", "more", "some", "any", "all", "one", "two",
        "yes", "yeah", "okay", "right", "well", "think", "know", "really", "actually",
        "going", "gonna", "want", "said", "says", "been", "being", "make", "made"
    ]

    private static let decisionVerbs: [String] = [
        "decided", "agreed", "approved", "confirmed", "chosen", "choose", "settled",
        "finalized", "finalize", "let's go with", "we'll go with", "locked in",
        "greenlit", "ship", "moving forward with", "signed off", "concluded"
    ]

    private static let blockerMarkers: [String] = [
        "blocked", "blocker", "risk", "concern", "worried", "issue", "problem",
        "delay", "delayed", "waiting on", "dependency", "bottleneck", "failing",
        "stuck", "slowed", "challenge", "hard to", "cannot", "can't"
    ]

    private static let actionLeadPhrases: [String] = [
        "action item", "next step", "todo", "to-do", "to do", "follow up",
        "follow-up", "i will", "i'll", "we will", "we'll", "we need to",
        "need to", "should", "must", "can you", "please send", "share the",
        "schedule ", "create a", "update the", "review the", "fix the", "draft ",
        "send ", "prepare ", "own ", "take a look"
    ]

    static func synthesize(_ input: Input) -> MeetingEnhancedNotes {
        let humanAnchors = extractHumanAnchors(from: input.humanNotes)
        let tokenFrequencies = buildTokenFrequencies(for: input.transcriptLines)
        let actionItems = extractActionItems(
            humanAnchors: humanAnchors,
            lines: input.transcriptLines,
            attendees: input.attendees
        )

        var markdownParts: [String] = []
        var usedLineIndices = Set<Int>()
        var usedAnchorIndices = Set<Int>()
        var expandedAnchorIndices = Set<Int>()

        // 1. Anchor expansion from the user's live human jottings (Granola-style) when transcript evidence exists.
        if !humanAnchors.isEmpty && !input.transcriptLines.isEmpty {
            var anchorSectionLines: [String] = ["## Your Notes, Expanded"]
            for (anchorIdx, anchor) in humanAnchors.enumerated() {
                anchorSectionLines.append("- **\(anchor)**")
                let strippedQuery = strippingCategoryPrefix(from: anchor)
                let supporting = bestMatchingTranscriptLines(
                    forQuery: strippedQuery.isEmpty ? anchor : strippedQuery,
                    in: input.transcriptLines,
                    excluding: usedLineIndices,
                    limit: 2,
                    minOverlapScore: 0.12
                )
                if !supporting.isEmpty {
                    expandedAnchorIndices.insert(anchorIdx)
                }
                for match in supporting {
                    usedLineIndices.insert(match.index)
                    let excerpt = conciseSentence(from: match.line.text, maxLength: 180)
                    anchorSectionLines.append(
                        "  - *\(match.line.speakerLabel)* \(match.line.formattedTimestamp): \(excerpt)"
                    )
                }
            }
            markdownParts.append(anchorSectionLines.joined(separator: "\n"))
        }

        // 2. Render specialized sections before generic keyPoints/custom sections so
        // salient transcript fallbacks cannot consume decision, blocker, or question lines.
        var renderedBodiesByOffset: [Int: String] = [:]
        let indexedSections = Array(input.template.sections.enumerated())
        let specializedFirst = indexedSections.filter { _, spec in
            spec.kind != .keyPoints && spec.kind != .custom && spec.kind != .topics
        } + indexedSections.filter { _, spec in
            spec.kind == .keyPoints || spec.kind == .custom || spec.kind == .topics
        }
        for (offset, section) in specializedFirst {
            renderedBodiesByOffset[offset] = renderSection(
                spec: section,
                input: input,
                humanAnchors: humanAnchors,
                expandedAnchorIndices: expandedAnchorIndices,
                tokenFrequencies: tokenFrequencies,
                actionItems: actionItems,
                usedIndices: &usedLineIndices,
                usedAnchorIndices: &usedAnchorIndices
            )
        }
        for (offset, section) in indexedSections {
            if let body = renderedBodiesByOffset[offset], !body.isEmpty {
                markdownParts.append("## \(section.title)\n\(body)")
            }
        }

        // Preserve any remaining uncaptured human notes when enhancing without a transcript.
        if input.transcriptLines.isEmpty && !humanAnchors.isEmpty {
            let templateHasActionItems = input.template.sections.contains { $0.kind == .actionItems }
            let remainingIndices = humanAnchors.indices.filter { idx in
                guard !usedAnchorIndices.contains(idx) else { return false }
                if templateHasActionItems,
                   isAnchorRepresentedInActionItems(humanAnchors[idx], actionItems: actionItems) {
                    return false
                }
                return true
            }
            if !remainingIndices.isEmpty {
                let fallbackBullets = remainingIndices.map { "- **\(humanAnchors[$0])**" }
                markdownParts.append("## Notes\n" + fallbackBullets.joined(separator: "\n"))
            }
        }

        // 3. Bookmarked key moments if any exist.
        if !input.bookmarks.isEmpty {
            var bookmarkLines: [String] = ["## Bookmarked Moments"]
            for bookmark in input.bookmarks.sorted(by: { $0.timestampSeconds < $1.timestampSeconds }) {
                let nearest = nearestTranscriptLine(to: bookmark.timestampSeconds, in: input.transcriptLines)
                if let nearest {
                    let excerpt = conciseSentence(from: nearest.text, maxLength: 140)
                    bookmarkLines.append(
                        "- **\(bookmark.label)** [\(bookmark.formattedTimestamp)] — *\(nearest.speakerLabel)*: \(excerpt)"
                    )
                } else {
                    bookmarkLines.append("- **\(bookmark.label)** [\(bookmark.formattedTimestamp)]")
                }
            }
            markdownParts.append(bookmarkLines.joined(separator: "\n"))
        }

        let markdown = markdownParts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let summaryLine = buildOverviewSentence(
            input: input,
            tokenFrequencies: tokenFrequencies
        )

        return MeetingEnhancedNotes(
            markdown: markdown.isEmpty ? "No notes or speech captured yet." : markdown,
            actionItems: actionItems,
            summaryLine: summaryLine,
            engineName: "On-Device Synthesizer",
            templateID: input.template.id,
            templateName: input.template.name,
            generatedAt: Date()
        )
    }

    // MARK: - Section Rendering

    private static func renderSection(
        spec: MeetingTemplate.SectionSpec,
        input: Input,
        humanAnchors: [String],
        expandedAnchorIndices: Set<Int>,
        tokenFrequencies: [String: Int],
        actionItems: [MeetingActionItem],
        usedIndices: inout Set<Int>,
        usedAnchorIndices: inout Set<Int>
    ) -> String {
        switch spec.kind {
        case .overview:
            return buildOverviewSentence(input: input, tokenFrequencies: tokenFrequencies)

        case .decisions:
            let decisionLines = rankedLines(
                in: input.transcriptLines,
                excluding: usedIndices,
                scorer: { line in
                    let lower = line.text.lowercased()
                    return decisionVerbs.reduce(0.0) { acc, verb in
                        lower.contains(verb) ? acc + 2.5 : acc
                    }
                },
                minimumScore: 1.5,
                limit: 5
            )
            return renderMergedSpecializedSection(
                transcriptLines: decisionLines,
                humanAnchors: humanAnchors,
                usedIndices: &usedIndices,
                usedAnchorIndices: &usedAnchorIndices,
                matching: isDecisionAnchor,
                emptyPlaceholder: "*No explicit decisions detected in transcript.*",
                formatTranscriptLine: { line in
                    "- \(conciseSentence(from: line.text, maxLength: 200)) *(\(line.speakerLabel))* \(line.formattedTimestamp)"
                }
            )

        case .actionItems:
            guard !actionItems.isEmpty else {
                return "*No concrete action items detected.*"
            }
            return actionItems.map { item in
                var details: [String] = []
                if let owner = item.owner, !owner.isEmpty { details.append(owner) }
                if let due = item.dueDate, !due.isEmpty { details.append(due) }
                let meta = details.isEmpty ? "" : " *(\(details.joined(separator: " · ")))*"
                let citation = item.sourceTimestamp.map { " \(MeetingEnhancedNotes.formatCitation($0))" } ?? ""
                return "- [ ] \(item.text)\(meta)\(citation)"
            }.joined(separator: "\n")

        case .blockers:
            let blockerLines = rankedLines(
                in: input.transcriptLines,
                excluding: usedIndices,
                scorer: { line in
                    let lower = line.text.lowercased()
                    return blockerMarkers.reduce(0.0) { acc, marker in
                        lower.contains(marker) ? acc + 2.0 : acc
                    }
                },
                minimumScore: 1.5,
                limit: 5
            )
            return renderMergedSpecializedSection(
                transcriptLines: blockerLines,
                humanAnchors: humanAnchors,
                usedIndices: &usedIndices,
                usedAnchorIndices: &usedAnchorIndices,
                matching: isBlockerAnchor,
                emptyPlaceholder: "*No blockers raised during this session.*",
                formatTranscriptLine: { line in
                    "- *\(line.speakerLabel)*: \(conciseSentence(from: line.text, maxLength: 190)) \(line.formattedTimestamp)"
                }
            )

        case .questions:
            let questionLines = rankedLines(
                in: input.transcriptLines,
                excluding: usedIndices,
                scorer: { line in
                    let lower = line.text.lowercased()
                    var score = line.text.contains("?") ? 2.5 : 0.0
                    for marker in ["unclear", "figure out", "open question", "tbd", "whether we"] {
                        if lower.contains(marker) { score += 1.5 }
                    }
                    return score
                },
                minimumScore: 1.5,
                limit: 5
            )
            return renderMergedSpecializedSection(
                transcriptLines: questionLines,
                humanAnchors: humanAnchors,
                usedIndices: &usedIndices,
                usedAnchorIndices: &usedAnchorIndices,
                matching: isQuestionAnchor,
                emptyPlaceholder: "*No open questions recorded.*",
                formatTranscriptLine: { line in
                    "- *\(line.speakerLabel)*: \(conciseSentence(from: line.text, maxLength: 190)) \(line.formattedTimestamp)"
                }
            )

        case .keyPoints, .custom, .topics:
            let guidanceQuery = "\(spec.title) \(spec.guidance)"
            var matches = bestMatchingTranscriptLines(
                forQuery: guidanceQuery,
                in: input.transcriptLines,
                excluding: usedIndices,
                limit: 4,
                minOverlapScore: 0.08
            )
            if matches.isEmpty {
                matches = salientTranscriptLines(
                    in: input.transcriptLines,
                    tokenFrequencies: tokenFrequencies,
                    excluding: usedIndices,
                    limit: 5
                )
            }

            let templateKinds = Set(input.template.sections.map(\.kind))
            let unused = humanAnchors.indices.filter { !usedAnchorIndices.contains($0) }
            let nonSpecializedUnused = unused.filter { index in
                let anchor = humanAnchors[index]
                if templateKinds.contains(.decisions) && isDecisionAnchor(anchor) { return false }
                if templateKinds.contains(.blockers) && isBlockerAnchor(anchor) { return false }
                if templateKinds.contains(.questions) && isQuestionAnchor(anchor) { return false }
                return true
            }
            let nonActionUnused = nonSpecializedUnused.filter { index in
                !(templateKinds.contains(.actionItems)
                  && isAnchorRepresentedInActionItems(humanAnchors[index], actionItems: actionItems))
            }
            let unexpandedNonAction = nonActionUnused.filter { !expandedAnchorIndices.contains($0) }

            guard !matches.isEmpty else {
                let chosenIndices: [Int]
                if !unexpandedNonAction.isEmpty {
                    chosenIndices = unexpandedNonAction
                } else if !nonActionUnused.isEmpty {
                    chosenIndices = nonActionUnused
                } else {
                    chosenIndices = []
                }
                if !chosenIndices.isEmpty {
                    return renderAnchorBullets(
                        indices: chosenIndices,
                        humanAnchors: humanAnchors,
                        usedAnchorIndices: &usedAnchorIndices
                    )
                }
                return !humanAnchors.isEmpty
                    ? "*No additional discussion points captured.*"
                    : "*No discussion points captured.*"
            }

            var renderedLines: [String] = []
            if !unexpandedNonAction.isEmpty {
                renderedLines.append(
                    renderAnchorBullets(
                        indices: unexpandedNonAction,
                        humanAnchors: humanAnchors,
                        usedAnchorIndices: &usedAnchorIndices
                    )
                )
            }
            renderedLines.append(contentsOf: matches.map { match in
                usedIndices.insert(match.index)
                return "- *\(match.line.speakerLabel)*: \(conciseSentence(from: match.line.text, maxLength: 200)) \(match.line.formattedTimestamp)"
            })
            return renderedLines.joined(separator: "\n")
        }
    }

    private static func isDecisionAnchor(_ anchor: String) -> Bool {
        let lower = anchor.lowercased()
        return lower.contains("decision") || decisionVerbs.contains(where: { lower.contains($0) })
    }

    private static func isBlockerAnchor(_ anchor: String) -> Bool {
        let lower = anchor.lowercased()
        return lower.contains("blocker") || blockerMarkers.contains(where: { lower.contains($0) })
    }

    private static func isQuestionAnchor(_ anchor: String) -> Bool {
        let lower = anchor.lowercased()
        if anchor.contains("?") { return true }
        return ["unclear", "figure out", "open question", "tbd", "whether we", "question:"].contains {
            lower.contains($0)
        }
    }

    private static func isAnchorRepresentedInActionItems(
        _ anchor: String,
        actionItems: [MeetingActionItem]
    ) -> Bool {
        let stripped = anchor
            .replacingOccurrences(of: "[ ]", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return false }
        let stem = normalizedTokens(stripped).sorted().joined(separator: " ")
        return actionItems.contains { item in
            if item.text.caseInsensitiveCompare(stripped) == .orderedSame {
                return true
            }
            let itemStem = normalizedTokens(item.text).sorted().joined(separator: " ")
            return !stem.isEmpty && stem == itemStem
        }
    }

    private static func strippingCategoryPrefix(from anchor: String) -> String {
        anchor
            .replacingOccurrences(
                of: #"^(?:decision|blocker|risk|open\s+question|question|action(?:\s+item)?)\s*:\s*"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isAnchorCoveredByTranscriptLines(
        _ anchor: String,
        lines: [IndexedLineMatch]
    ) -> Bool {
        let stripped = strippingCategoryPrefix(from: anchor)
        let coreText = stripped.isEmpty ? anchor : stripped
        let anchorTokens = normalizedTokens(coreText)
        guard !anchorTokens.isEmpty else { return false }
        let requiredDetails = MeetingIntelligenceService.distinguishingDetailTokens(in: coreText)
        return lines.contains { match in
            guard requiredDetails.isSubset(of: MeetingIntelligenceService.detailWordSet(in: match.line.text)) else {
                return false
            }
            let lineTokens = normalizedTokens(match.line.text)
            let overlap = anchorTokens.intersection(lineTokens).count
            return overlap * 4 >= anchorTokens.count * 3
        }
    }

    private static func renderMergedSpecializedSection(
        transcriptLines: [IndexedLineMatch],
        humanAnchors: [String],
        usedIndices: inout Set<Int>,
        usedAnchorIndices: inout Set<Int>,
        matching: (String) -> Bool,
        emptyPlaceholder: String,
        formatTranscriptLine: (MeetingTranscriptLine) -> String
    ) -> String {
        let matchingAnchorIdx = matchingAnchorIndices(
            in: humanAnchors,
            excluding: usedAnchorIndices,
            matching: matching
        )
        var uncoveredAnchorIndices: [Int] = []
        for idx in matchingAnchorIdx {
            if isAnchorCoveredByTranscriptLines(humanAnchors[idx], lines: transcriptLines) {
                usedAnchorIndices.insert(idx)
            } else {
                uncoveredAnchorIndices.append(idx)
            }
        }

        var parts: [String] = []
        if !uncoveredAnchorIndices.isEmpty {
            parts.append(
                renderAnchorBullets(
                    indices: uncoveredAnchorIndices,
                    humanAnchors: humanAnchors,
                    usedAnchorIndices: &usedAnchorIndices
                )
            )
        }
        for match in transcriptLines {
            usedIndices.insert(match.index)
            parts.append(formatTranscriptLine(match.line))
        }
        return parts.isEmpty ? emptyPlaceholder : parts.joined(separator: "\n")
    }

    private static func matchingAnchorIndices(
        in humanAnchors: [String],
        excluding usedAnchorIndices: Set<Int>,
        matching predicate: (String) -> Bool
    ) -> [Int] {
        humanAnchors.indices.filter { idx in
            !usedAnchorIndices.contains(idx) && predicate(humanAnchors[idx])
        }
    }

    private static func renderAnchorBullets(
        indices: [Int],
        humanAnchors: [String],
        usedAnchorIndices: inout Set<Int>
    ) -> String {
        for idx in indices {
            usedAnchorIndices.insert(idx)
        }
        return indices.map { "- **\(humanAnchors[$0])**" }.joined(separator: "\n")
    }

    // MARK: - Action Items Extraction

    static func extractActionItems(
        humanAnchors: [String],
        lines: [MeetingTranscriptLine],
        attendees: [String] = []
    ) -> [MeetingActionItem] {
        var items: [MeetingActionItem] = []
        var seenNormalized = Set<String>()

        func addItem(_ text: String, defaultOwner: String?, timestamp: TimeInterval?) {
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleaned.split(separator: " ").count >= 3 else { return }
            let stem = normalizedTokens(cleaned).sorted().joined(separator: " ")
            guard !stem.isEmpty, !seenNormalized.contains(stem) else { return }
            seenNormalized.insert(stem)

            let owner = inferOwner(in: cleaned, defaultSpeaker: defaultOwner, attendees: attendees)
            let due = inferDueDate(in: cleaned)
            items.append(MeetingActionItem(
                text: cleaned,
                owner: owner,
                dueDate: due,
                isCompleted: false,
                sourceTimestamp: timestamp
            ))
        }

        // First scan human anchors marked with task intent
        for anchor in humanAnchors {
            let lower = anchor.lowercased()
            if actionLeadPhrases.contains(where: { lower.contains($0) }) || lower.hasPrefix("[ ]") {
                let stripped = anchor.replacingOccurrences(of: "[ ]", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                addItem(stripped, defaultOwner: nil, timestamp: nil)
            }
        }

        // Then scan transcript sentences
        for line in lines {
            for sentence in splitSentences(line.text) {
                let lower = sentence.lowercased()
                let isActionable = actionLeadPhrases.contains(where: { lower.contains($0) })
                guard isActionable else { continue }
                // Avoid turning pure questions without assignment into tasks
                if sentence.hasSuffix("?") && !lower.contains("can you") && !lower.contains("could you") {
                    continue
                }
                addItem(conciseSentence(from: sentence, maxLength: 160), defaultOwner: line.speakerLabel, timestamp: line.offsetSeconds)
            }
        }

        return Array(items.prefix(12))
    }

    // MARK: - Linguistic Helpers

    static func extractHumanAnchors(from humanNotes: String) -> [String] {
        humanNotes
            .components(separatedBy: .newlines)
            .compactMap { rawLine -> String? in
                var trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                for prefix in ["- [ ] ", "- [x] ", "- ", "* ", "• ", "— "] {
                    if trimmed.hasPrefix(prefix) {
                        trimmed = String(trimmed.dropFirst(prefix.count))
                        break
                    }
                }
                if let numberedMatch = trimmed.range(of: #"^\d+[\.\)]\s+"#, options: .regularExpression) {
                    trimmed.removeSubrange(numberedMatch)
                }
                let final = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
                return final.isEmpty ? nil : final
            }
    }

    static func normalizedTokens(_ text: String) -> Set<String> {
        let tagger = NLTagger(tagSchemes: [.lemma])
        tagger.string = text
        var tokens = Set<String>()
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .lemma, options: [.omitPunctuation, .omitWhitespace]) { tag, range in
            let surface = String(text[range]).lowercased()
            let lemma = tag?.rawValue.lowercased() ?? surface
            let candidate = lemma.count >= 2 ? lemma : surface
            if candidate.count >= 3 && !stopwords.contains(candidate) {
                tokens.insert(candidate)
            }
            return true
        }
        if tokens.isEmpty {
            for word in text.lowercased().components(separatedBy: .alphanumerics.inverted) where word.count >= 3 && !stopwords.contains(word) {
                tokens.insert(word)
            }
        }
        return tokens
    }

    static func jaccardSimilarity(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let intersection = a.intersection(b).count
        let union = a.union(b).count
        return union > 0 ? Double(intersection) / Double(union) : 0
    }

    private struct IndexedLineMatch {
        let index: Int
        let line: MeetingTranscriptLine
        let score: Double
    }

    private static func bestMatchingTranscriptLines(
        forQuery query: String,
        in lines: [MeetingTranscriptLine],
        excluding excludedIndices: Set<Int>,
        limit: Int,
        minOverlapScore: Double
    ) -> [IndexedLineMatch] {
        let queryTokens = normalizedTokens(query)
        guard !queryTokens.isEmpty else { return [] }

        var scored: [IndexedLineMatch] = []
        for (index, line) in lines.enumerated() where !excludedIndices.contains(index) {
            let lineTokens = normalizedTokens(line.text)
            let overlap = jaccardSimilarity(queryTokens, lineTokens)
            let intersectionCount = queryTokens.intersection(lineTokens).count
            let coverage = Double(intersectionCount) / Double(max(1, queryTokens.count))
            let score = (overlap * 0.6) + (coverage * 0.4)
            if score >= minOverlapScore {
                scored.append(IndexedLineMatch(index: index, line: line, score: score))
            }
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.index < rhs.index
            }
            .prefix(limit)
            .map { $0 }
    }

    private static func rankedLines(
        in lines: [MeetingTranscriptLine],
        excluding excludedIndices: Set<Int>,
        scorer: (MeetingTranscriptLine) -> Double,
        minimumScore: Double,
        limit: Int
    ) -> [IndexedLineMatch] {
        var matches: [IndexedLineMatch] = []
        for (index, line) in lines.enumerated() where !excludedIndices.contains(index) {
            let score = scorer(line)
            if score >= minimumScore {
                matches.append(IndexedLineMatch(index: index, line: line, score: score))
            }
        }
        return matches
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.index < rhs.index
            }
            .prefix(limit)
            .map { $0 }
    }

    private static func salientTranscriptLines(
        in lines: [MeetingTranscriptLine],
        tokenFrequencies: [String: Int],
        excluding excludedIndices: Set<Int>,
        limit: Int
    ) -> [IndexedLineMatch] {
        var matches: [IndexedLineMatch] = []
        for (index, line) in lines.enumerated() where !excludedIndices.contains(index) {
            let wordCount = line.text.split(separator: " ").count
            guard wordCount >= 5 else { continue }
            let tokens = normalizedTokens(line.text)
            guard !tokens.isEmpty else { continue }
            let freqScore = tokens.reduce(0.0) { $0 + Double(tokenFrequencies[$1] ?? 1) } / Double(tokens.count)
            let lengthBonus = min(1.5, Double(wordCount) / 14.0)
            matches.append(IndexedLineMatch(index: index, line: line, score: freqScore + lengthBonus))
        }
        return matches
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.index < rhs.index
            }
            .prefix(limit)
            .map { $0 }
    }

    private static func buildTokenFrequencies(for lines: [MeetingTranscriptLine]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for line in lines {
            for token in normalizedTokens(line.text) {
                counts[token, default: 0] += 1
            }
        }
        return counts
    }

    private static func buildOverviewSentence(
        input: Input,
        tokenFrequencies: [String: Int]
    ) -> String {
        let speakers = Set(input.transcriptLines.map(\.speakerLabel)).sorted()
        let topTopics = tokenFrequencies
            .sorted { $0.value > $1.value }
            .prefix(4)
            .map(\.key)

        var parts: [String] = []
        let participantCount = max(speakers.count, input.attendees.count)
        let titleDisplay = input.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if participantCount > 0 {
            let names = (input.attendees.isEmpty ? speakers : input.attendees).prefix(4).joined(separator: ", ")
            parts.append("**\(titleDisplay.isEmpty ? "Meeting" : titleDisplay)** with \(names)")
        } else if !titleDisplay.isEmpty {
            parts.append("**\(titleDisplay)**")
        }

        if input.durationSeconds >= 60 {
            let mins = Int(input.durationSeconds / 60)
            parts.append("(\(mins)m)")
        }

        var sentence = parts.joined(separator: " ")
        if !topTopics.isEmpty {
            let topicPhrase = topTopics.joined(separator: ", ")
            sentence += sentence.isEmpty
                ? "Discussion focused on \(topicPhrase)."
                : " focused on \(topicPhrase)."
        } else if !sentence.isEmpty {
            sentence += "."
        } else {
            sentence = "Meeting notes captured."
        }
        return sentence
    }

    private static func nearestTranscriptLine(
        to offsetSeconds: TimeInterval,
        in lines: [MeetingTranscriptLine]
    ) -> MeetingTranscriptLine? {
        lines.min { abs($0.offsetSeconds - offsetSeconds) < abs($1.offsetSeconds - offsetSeconds) }
    }

    private static func splitSentences(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var results: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let s = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { results.append(s) }
            return true
        }
        return results.isEmpty ? [text] : results
    }

    private static func conciseSentence(from text: String, maxLength: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength else { return trimmed }
        let idx = trimmed.index(trimmed.startIndex, offsetBy: maxLength)
        return String(trimmed[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static func inferOwner(
        in sentence: String,
        defaultSpeaker: String?,
        attendees: [String]
    ) -> String? {
        let lower = sentence.lowercased()
        for attendee in attendees where !attendee.isEmpty {
            let firstName = attendee.split(separator: " ").first.map(String.init) ?? attendee
            if lower.contains(firstName.lowercased()) {
                return attendee
            }
        }
        if lower.hasPrefix("i'll ") || lower.hasPrefix("i will ") || lower.contains(" i'll ") || lower.contains(" i will ") {
            return defaultSpeaker
        }
        return defaultSpeaker
    }

    private static func inferDueDate(in sentence: String) -> String? {
        let lower = sentence.lowercased()
        let patterns = [
            "tomorrow", "today", "eod", "end of day", "end of week", "this week", "next week",
            "by monday", "by tuesday", "by wednesday", "by thursday", "by friday"
        ]
        for pattern in patterns where lower.contains(pattern) {
            return pattern.capitalized
        }
        return nil
    }
}
