import Foundation
import NaturalLanguage

/// High-precision action item extractor for both structured AI Markdown output
/// and deterministic on-device local synthesis.
enum MeetingActionItemExtractor {

    private struct CandidateItem {
        var item: MeetingActionItem
        var score: Double
        let orderIndex: Int
        let isHumanAnchor: Bool
    }

    private struct ParsedMarkdownCandidate {
        let item: MeetingActionItem
        let orderIndex: Int
    }

    private static let placeholderTexts: Set<String> = [
        "none",
        "none captured",
        "none noted",
        "none stated",
        "none identified",
        "none detected",
        "none recorded",
        "none mentioned",
        "n/a",
        "na",
        "tbd",
        "nothing committed",
        "nothing to do",
        "no action items",
        "no concrete action items detected",
    ]

    private static let actionSectionTitles: Set<String> = [
        "action items",
        "action item",
        "next steps",
        "next step",
        "follow-ups",
        "follow ups",
        "follow-up",
        "follow up",
        "immediate actions",
        "deal next steps",
        "hiring next steps",
        "experiments & owners",
        "to-do",
        "to-dos",
        "todo",
        "todos",
        "tasks",
        "commitments",
        "deliverables",
    ]

    private static let nonOwnerLabels: Set<String> = [
        "unassigned",
        "unknown",
        "tbd",
        "none",
        "n/a",
        "na",
        "todo",
        "to-do",
        "to do",
        "action",
        "action item",
        "action items",
        "follow-up",
        "follow up",
        "follow-ups",
        "next step",
        "next steps",
        "task",
        "tasks",
        "note",
        "notes",
        "reminder",
        "urgent",
        "priority",
        "high priority",
        "low priority",
        "blocker",
        "risk",
        "decision",
        "summary",
        "update",
        "status",
        "owner",
        "due",
        "everyone",
        "all",
    ]

    private static let nonOwnerFirstWords: Set<String> = [
        "send", "share", "schedule", "book", "create", "draft", "write", "prepare",
        "update", "revise", "review", "fix", "resolve", "investigate", "check",
        "confirm", "verify", "test", "benchmark", "deploy", "ship", "publish",
        "merge", "open", "file", "submit", "email", "ping", "reach", "follow",
        "coordinate", "sync", "align", "document", "summarize", "circulate",
        "upload", "post", "add", "remove", "migrate", "refactor", "clean", "audit",
        "finalize", "sign", "approve", "deliver", "demo", "present", "prototype",
        "spec", "scope", "estimate", "prioritize", "triage", "unblock", "escalate",
        "order", "purchase", "renew", "cancel", "invite", "onboard", "export",
        "import", "configure", "enable", "disable", "integrate", "implement",
        "build", "design", "wire", "track", "measure", "monitor", "look", "take",
        "set", "get", "make", "run", "close", "move", "discuss", "clarify",
        "pricing", "billing", "onboarding", "launch", "security", "timeline",
        "budget", "hiring", "roadmap", "documentation", "docs", "testing",
        "release", "migration", "api", "ui", "ux", "backend", "frontend",
        "mobile", "ios", "windows", "macos",
    ]

    private static let nonOwnerAnyWord: Set<String> = [
        "action", "actions", "item", "items", "step", "steps", "task", "tasks",
        "note", "notes", "follow-up", "followup", "todo", "to-do", "reminder",
        "pricing", "billing", "onboarding", "launch", "security", "timeline",
        "budget", "hiring", "roadmap", "documentation", "docs", "testing",
        "release", "migration", "api", "ui", "ux", "backend", "frontend",
        "mobile", "ios", "windows", "macos", "database", "sharding", "customer",
        "enterprise", "platform", "infrastructure", "checkout", "analytics",
        "architecture", "deployment", "performance", "compliance", "legal",
        "finance", "marketing", "sales", "product", "engineering", "support",
        "design", "server", "client", "oauth", "mcp", "sync", "search",
        "export", "import", "webhook", "calendar", "audio", "video", "transcript",
        "summary", "meeting", "screen", "feature", "project", "sprint",
        "quarter", "checklist", "review", "update", "status", "goal", "goals",
        "plan", "scope", "risk", "risks", "blocker", "blockers", "decision",
        "decisions", "metric", "metrics", "overview", "recap",
    ]

    private static let actionVerbs: [String] = [
        "send", "share", "schedule", "book", "create", "draft", "write", "prepare",
        "update", "revise", "review", "fix", "resolve", "investigate", "check",
        "confirm", "verify", "test", "benchmark", "deploy", "ship", "publish",
        "merge", "open", "file", "submit", "email", "ping", "reach out",
        "follow up", "coordinate", "sync", "align", "document", "summarize",
        "circulate", "upload", "post", "add", "remove", "migrate", "refactor",
        "clean up", "audit", "finalize", "sign off", "approve", "deliver", "demo",
        "present", "prototype", "spec", "scope", "estimate", "prioritize",
        "triage", "unblock", "escalate", "order", "purchase", "renew", "cancel",
        "invite", "onboard", "export", "import", "configure", "enable", "disable",
        "integrate", "implement", "build", "design", "wire", "track", "measure",
        "monitor", "take over", "hand off", "set up", "put together",
        "look into", "finish", "complete", "clarify", "ask", "call", "text",
        "message", "remind", "notify", "handle", "address",
    ]

    private static let recipientPrepositions: Set<String> = [
        "to", "with", "for", "from", "about", "cc",
        "email", "ping", "ask", "call", "message", "text", "remind", "tell",
        "notify", "thank", "meet", "invite",
    ]

    private static let spokenLeadFillers: [String] = [
        "sounds good", "all right", "alright", "actually", "basically",
        "um", "uh", "yeah", "yes", "okay", "ok", "so", "well", "right",
        "like", "sure", "great", "cool", "perfect", "hey", "and", "but",
    ]

    // MARK: - Shared Helpers

    static func isPlaceholderActionText(_ raw: String) -> Bool {
        let stripped = raw
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "_", with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!")))
            .lowercased()
        if stripped.isEmpty || placeholderTexts.contains(stripped) {
            return true
        }
        return stripped == "no"
            || stripped.range(
                of: #"^no\s+(?:action|concrete|follow|next|explicit|item|task|commitment|to-?do|deliverable)"#,
                options: .regularExpression
            ) != nil
    }

    static func normalizedHeading(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix("#") {
            text.removeFirst()
        }
        return text
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "*_`:")))
            .lowercased()
    }

    static func isActionSectionHeading(_ heading: String, template: MeetingTemplate? = nil) -> Bool {
        let normalized = normalizedHeading(heading)
        guard !normalized.isEmpty else { return false }
        if actionSectionTitles.contains(normalized) {
            return true
        }
        if let template {
            return template.sections.contains {
                $0.kind == .actionItems && normalizedHeading($0.title) == normalized
            }
        }
        return false
    }

    static func buildKnownNames(attendees: [String], transcriptLines: [MeetingTranscriptLine]) -> Set<String> {
        var names = Set<String>()
        let sources = attendees + transcriptLines.map(\.speakerLabel)
        for source in sources {
            let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            names.insert(lower)
            if !isGenericSpeakerLabel(lower),
               let first = trimmed.split(whereSeparator: { $0.isWhitespace }).first,
               first.count >= 2 {
                names.insert(String(first).lowercased())
            }
        }
        return names
    }

    static func isPlausibleOwnerName(_ raw: String, knownNames: Set<String> = []) -> Bool {
        let cleaned = raw
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "*", with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":")))
        guard !cleaned.isEmpty, cleaned.count <= 36, !cleaned.hasSuffix("?") else {
            return false
        }
        let lower = cleaned.lowercased()
        if nonOwnerLabels.contains(lower) {
            return false
        }
        if knownNames.contains(lower) {
            return true
        }
        let words = cleaned.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty, words.count <= 4 else { return false }
        let isSpeakerLabel = lower.range(of: #"^speaker\s+\d+$"#, options: .regularExpression) != nil
        if cleaned.contains(where: \.isNumber) && !isSpeakerLabel {
            return false
        }
        if cleaned.contains("/") || cleaned.contains("[") || cleaned.contains("]") {
            return false
        }
        if let firstWord = words.first?.lowercased(), nonOwnerFirstWords.contains(firstWord) {
            return false
        }
        if words.contains(where: { nonOwnerAnyWord.contains($0.lowercased()) }) {
            return false
        }
        if lower == "you" || lower == "me" || lower == "team" {
            return lower == "you"
        }
        guard let firstScalar = cleaned.first, firstScalar.isUppercase else {
            return false
        }
        return true
    }

    static func normalizeDueDate(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,;:")))
        if let prefix = text.range(of: #"^(?:due:?|by|before|until|on)\s+"#, options: [.regularExpression, .caseInsensitive]) {
            text = String(text[prefix.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { return nil }
        let lower = text.lowercased()
        let invalid: Set<String> = ["not stated", "none", "n/a", "na", "tbd", "unknown", "unstated"]
        if invalid.contains(lower) {
            return nil
        }
        switch lower {
        case "eod", "end of day", "end of the day":
            return "EOD"
        case "eow", "end of week", "end of the week":
            return "end of week"
        case "end of month", "end of the month":
            return "end of month"
        case "end of quarter", "end of the quarter":
            return "end of quarter"
        case "today", "tomorrow", "this week", "next week", "noon", "midnight":
            return lower
        case "q1", "q2", "q3", "q4":
            return lower.uppercased()
        default:
            break
        }
        let weekdays: Set<String> = [
            "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        ]
        if weekdays.contains(lower) {
            return lower.capitalized
        }
        if lower.hasPrefix("next ") {
            let suffix = String(lower.dropFirst(5))
            if weekdays.contains(suffix) {
                return "next \(suffix.capitalized)"
            }
        }
        if lower.range(
            of: #"^(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\s+\d{1,2}(?:st|nd|rd|th)?$"#,
            options: .regularExpression
        ) != nil {
            let parts = lower.split(separator: " ", maxSplits: 1)
            if parts.count == 2 {
                return "\(String(parts[0]).capitalized) \(parts[1])"
            }
        }
        return text
    }

    static func extractDueDate(in text: String) -> String? {
        let patterns: [String] = [
            #"\b(?:by|before|until|due|on)\s+(?:next\s+)?(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b"#,
            #"\bnext\s+(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b"#,
            #"\b(?:by|before|until|due|on)\s+(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\s+\d{1,2}(?:st|nd|rd|th)?\b"#,
            #"\b(?:by|before|until|due)\s+(?:(?:eod|eow|end of (?:the )?day|end of (?:the )?week|end of (?:the )?month|end of (?:the )?quarter|noon|midnight|q[1-4])\b|\d{1,2}(?::\d{2})?\s*(?:a\.?m\.?|p\.?m\.?)(?=\s|$|[,;!?]|\.(?!\w)))"#,
            #"\b(?:tomorrow|eod|end of (?:the )?day|end of (?:the )?week|end of (?:the )?month|next week|this week)\b"#,
        ]
        for pattern in patterns {
            if let range = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) {
                return normalizeDueDate(String(text[range]))
            }
        }
        let lower = text.lowercased()
        if lower.range(of: #"\btoday\b"#, options: .regularExpression) != nil {
            let hasPastReference = lower.range(
                of: #"\b(?:earlier|discussed|met|talked|mentioned|shipped|finished|completed)\b"#,
                options: .regularExpression
            ) != nil
            let hasDeadlinePair = lower.range(
                of: #"(?:\b(?:by|before|due|later)\s+today\b|\btoday\s+(?:by|before|at)\b|\b(?:will|'ll|need to|should|must|going to)\b)"#,
                options: .regularExpression
            ) != nil
            if hasDeadlinePair && !hasPastReference {
                return "today"
            }
        }
        return nil
    }

    static func wordBoundaryTruncate(_ text: String, maxLength: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength, maxLength > 4 else { return trimmed }
        let limitIdx = trimmed.index(trimmed.startIndex, offsetBy: maxLength)
        let prefix = trimmed[..<limitIdx]
        let cutIdx: String.Index
        if let lastSpace = prefix.lastIndex(where: \.isWhitespace),
           trimmed.distance(from: trimmed.startIndex, to: lastSpace) >= maxLength / 2 {
            cutIdx = lastSpace
        } else {
            cutIdx = limitIdx
        }
        let clipped = String(trimmed[..<cutIdx])
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:-")))
        return clipped + "…"
    }

    // MARK: - Markdown AI Output Parser

    static func extractFromMarkdown(
        _ markdown: String,
        template: MeetingTemplate? = nil,
        transcriptLines: [MeetingTranscriptLine] = [],
        attendees: [String] = []
    ) -> [MeetingActionItem] {
        let knownNames = buildKnownNames(attendees: attendees, transcriptLines: transcriptLines)
        let maxTimestamp: TimeInterval? = transcriptLines.isEmpty
            ? nil
            : ((transcriptLines.map(\.offsetSeconds).max() ?? 0) + 15)

        var inActionSection = false
        var candidates: [ParsedMarkdownCandidate] = []
        var order = 0

        for rawLine in markdown.components(separatedBy: .newlines) {
            let indent = rawLine.prefix { $0 == " " || $0 == "\t" }
                .replacingOccurrences(of: "\t", with: "  ")
                .count
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            if isHeadingLine(trimmed) {
                inActionSection = isActionSectionHeading(trimmed, template: template)
                continue
            }

            if let parsedBox = parseExplicitCheckboxLine(trimmed) {
                if let item = buildMarkdownActionItem(
                    rawBody: parsedBox.body,
                    isCompleted: parsedBox.isCompleted,
                    knownNames: knownNames,
                    maxTimestamp: maxTimestamp
                ) {
                    candidates.append(ParsedMarkdownCandidate(item: item, orderIndex: order))
                    order += 1
                }
                continue
            }

            if inActionSection && indent < 2, let bulletBody = parsePlainBulletBody(trimmed) {
                if let item = buildMarkdownActionItem(
                    rawBody: bulletBody,
                    isCompleted: false,
                    knownNames: knownNames,
                    maxTimestamp: maxTimestamp
                ) {
                    candidates.append(ParsedMarkdownCandidate(item: item, orderIndex: order))
                    order += 1
                }
            }
        }

        return deduplicateParsedMarkdown(candidates)
    }

    private static func buildMarkdownActionItem(
        rawBody: String,
        isCompleted: Bool,
        knownNames: Set<String>,
        maxTimestamp: TimeInterval?
    ) -> MeetingActionItem? {
        var body = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, !isPlaceholderActionText(body) else { return nil }

        var timestamp = extractValidTimestamp(from: body, maxTimestamp: maxTimestamp)
        body = stripTimestamps(from: body)

        var owner: String?
        var due: String?

        // 1. Peel trailing `*(Owner · Due)*`
        let italicMeta = peelTrailingItalicMetadata(from: body)
        body = italicMeta.body
        for seg in italicMeta.segments {
            if let parsedDue = normalizeDueDateOrExtract(seg) {
                if due == nil { due = parsedDue }
            } else if isPlausibleOwnerName(seg, knownNames: knownNames) {
                if owner == nil { owner = cleanInlineFormatting(seg) }
            }
        }

        // 2. Peel trailing `- Owner: X - Due: Y` or `| Owner: X | Due: Y`
        let pipeMeta = peelTrailingKeyValueMetadata(from: body, knownNames: knownNames)
        body = pipeMeta.body
        if owner == nil { owner = pipeMeta.owner }
        if due == nil { due = pipeMeta.due }

        // 3. Peel trailing `(due ...)` / `(by ...)` / `(Owner · Due)`
        let parenMeta = peelTrailingParentheticalMetadata(from: body, knownNames: knownNames)
        body = parenMeta.body
        if owner == nil { owner = parenMeta.owner }
        if due == nil { due = parenMeta.due }

        // 4. Peel leading `**Owner** — `, `Owner — `, `**Owner**: `, `Owner: `
        if owner == nil {
            let leading = peelLeadingOwnerPrefix(from: body, knownNames: knownNames)
            if let extractedOwner = leading.owner {
                owner = extractedOwner
                body = leading.body
            }
        }

        // 5. Fallback timestamp check if stripped inline `(M:SS)` wasn't caught
        if timestamp == nil {
            timestamp = extractValidTimestamp(from: body, maxTimestamp: maxTimestamp)
        }

        let cleanText = cleanInlineFormatting(body)
        guard !cleanText.isEmpty, !isPlaceholderActionText(cleanText) else { return nil }

        if due == nil {
            due = extractDueDate(in: cleanText)
        }

        return MeetingActionItem(
            text: cleanText,
            owner: owner,
            dueDate: due,
            isCompleted: isCompleted,
            sourceTimestamp: timestamp
        )
    }

    private static func deduplicateParsedMarkdown(_ candidates: [ParsedMarkdownCandidate]) -> [MeetingActionItem] {
        var accepted: [ParsedMarkdownCandidate] = []
        for candidate in candidates {
            let candidateNorm = normalizedComparisonStem(candidate.item.text)
            guard !candidateNorm.isEmpty else { continue }
            let candidateTokens = LocalMeetingNoteSynthesizer.normalizedTokens(candidate.item.text)
            if let existingIdx = accepted.firstIndex(where: { existing in
                if normalizedComparisonStem(existing.item.text) == candidateNorm {
                    return sameOrUnspecifiedOwner(existing.item.owner, candidate.item.owner)
                }
                let existingTokens = LocalMeetingNoteSynthesizer.normalizedTokens(existing.item.text)
                let sim = LocalMeetingNoteSynthesizer.jaccardSimilarity(candidateTokens, existingTokens)
                return sim >= 0.80 && sameOrUnspecifiedOwner(existing.item.owner, candidate.item.owner)
            }) {
                let existing = accepted[existingIdx].item
                if metadataRichness(candidate.item) > metadataRichness(existing) {
                    accepted[existingIdx] = mergedCandidate(existing: accepted[existingIdx], incoming: candidate)
                }
            } else {
                accepted.append(candidate)
            }
        }
        return accepted.sorted { $0.orderIndex < $1.orderIndex }.prefix(15).map(\.item)
    }

    private static func mergedCandidate(
        existing: ParsedMarkdownCandidate,
        incoming: ParsedMarkdownCandidate
    ) -> ParsedMarkdownCandidate {
        var merged = incoming.item
        if merged.owner == nil { merged.owner = existing.item.owner }
        if merged.dueDate == nil { merged.dueDate = existing.item.dueDate }
        if merged.sourceTimestamp == nil { merged.sourceTimestamp = existing.item.sourceTimestamp }
        if !merged.isCompleted && existing.item.isCompleted { merged.isCompleted = true }
        return ParsedMarkdownCandidate(item: merged, orderIndex: existing.orderIndex)
    }

    private static func metadataRichness(_ item: MeetingActionItem) -> Int {
        var score = 0
        if item.owner != nil { score += 2 }
        if item.dueDate != nil { score += 2 }
        if item.sourceTimestamp != nil { score += 1 }
        return score
    }

    private static func sameOrUnspecifiedOwner(_ lhs: String?, _ rhs: String?) -> Bool {
        let a = lhs?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let b = rhs?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return a.isEmpty || b.isEmpty || a == b
    }

    // MARK: - Local Deterministic Extractor

    static func extractLocal(
        humanAnchors: [String],
        lines: [MeetingTranscriptLine],
        attendees: [String] = []
    ) -> [MeetingActionItem] {
        let allSpeakers = Array(Set(lines.map(\.speakerLabel)))
        var humanCandidates: [CandidateItem] = []
        var order = 0

        for anchor in humanAnchors {
            let trimmed = anchor.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let isDone = trimmed.lowercased().hasPrefix("[x]")
            let isExplicitCheckbox = trimmed.hasPrefix("[ ]") || isDone
            var cleaned = trimmed
                .replacingOccurrences(of: "[ ]", with: "")
                .replacingOccurrences(of: "[x]", with: "")
                .replacingOccurrences(of: "[X]", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            var hasExplicitLabel = false
            if let labelRange = cleaned.range(
                of: #"^(?:action(?:\s+item)?|to-?do|next\s+step|follow[- ]up)\s*:\s*"#,
                options: [.regularExpression, .caseInsensitive]
            ) {
                hasExplicitLabel = true
                cleaned = String(cleaned[labelRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }

            let wordCount = cleaned.split(whereSeparator: \.isWhitespace).count
            let minWords = (isExplicitCheckbox || hasExplicitLabel) ? 2 : 3
            guard wordCount >= minWords, !isPlaceholderActionText(cleaned) else { continue }

            let lower = cleaned.lowercased()
            let startsImperative = startsWithActionVerb(lower)
            let score = scoreSentence(cleaned, lineIndex: 0, totalLines: max(1, lines.count), attendees: attendees, defaultSpeaker: nil, allSpeakers: allSpeakers)
            guard isExplicitCheckbox || hasExplicitLabel || startsImperative || score >= 3.0 else {
                continue
            }

            let owner = inferOwner(
                in: cleaned,
                defaultSpeaker: nil,
                attendees: attendees,
                allSpeakers: allSpeakers
            )
            let due = extractDueDate(in: cleaned)
            let item = MeetingActionItem(
                text: cleaned,
                owner: owner,
                dueDate: due,
                isCompleted: isDone,
                sourceTimestamp: nil
            )
            humanCandidates.append(CandidateItem(item: item, score: 10.0, orderIndex: order, isHumanAnchor: true))
            order += 1
        }

        var transcriptCandidates: [CandidateItem] = []
        for (lineIdx, line) in lines.enumerated() {
            for rawSentence in splitSentences(line.text) {
                let sentence = stripLeadingFillers(rawSentence)
                let sentenceScore = scoreSentence(
                    sentence,
                    lineIndex: lineIdx,
                    totalLines: lines.count,
                    attendees: attendees,
                    defaultSpeaker: line.speakerLabel,
                    allSpeakers: allSpeakers
                )
                guard sentenceScore >= 3.0 else { continue }

                let owner = inferOwner(
                    in: sentence,
                    defaultSpeaker: line.speakerLabel,
                    attendees: attendees,
                    allSpeakers: allSpeakers
                )
                let due = extractDueDate(in: sentence)
                let cleanedText = wordBoundaryTruncate(sentence, maxLength: 140)
                let item = MeetingActionItem(
                    text: cleanedText,
                    owner: owner,
                    dueDate: due,
                    isCompleted: false,
                    sourceTimestamp: line.offsetSeconds
                )
                transcriptCandidates.append(
                    CandidateItem(item: item, score: sentenceScore, orderIndex: order, isHumanAnchor: false)
                )
                order += 1
            }
        }

        // Deduplicate chronologically first (preserving earliest anchor/timestamp and highest score),
        // then pick the highest-scoring items and restore chronological order.
        var selected: [CandidateItem] = []
        for candidate in humanCandidates {
            if !isDuplicateCandidate(candidate.item, in: selected) {
                selected.append(candidate)
            }
        }
        var dedupedTranscript: [CandidateItem] = []
        for candidate in transcriptCandidates {
            if isDuplicateCandidate(candidate.item, in: selected) {
                continue
            }
            if let existingIdx = duplicateCandidateIndex(candidate.item, in: dedupedTranscript) {
                dedupedTranscript[existingIdx].score = max(dedupedTranscript[existingIdx].score, candidate.score)
                if dedupedTranscript[existingIdx].item.owner == nil {
                    dedupedTranscript[existingIdx].item.owner = candidate.item.owner
                }
                if dedupedTranscript[existingIdx].item.dueDate == nil {
                    dedupedTranscript[existingIdx].item.dueDate = candidate.item.dueDate
                }
            } else {
                dedupedTranscript.append(candidate)
            }
        }
        let remainingSlots = max(0, 10 - selected.count)
        var selectedTranscript = Array(
            dedupedTranscript
                .sorted { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return lhs.orderIndex < rhs.orderIndex
                }
                .prefix(remainingSlots)
        )
        selectedTranscript.sort { $0.orderIndex < $1.orderIndex }
        return (selected + selectedTranscript).prefix(10).map(\.item)
    }

    private static func isDuplicateCandidate(_ candidate: MeetingActionItem, in existing: [CandidateItem]) -> Bool {
        normalizedComparisonStem(candidate.text).isEmpty
            || duplicateCandidateIndex(candidate, in: existing) != nil
    }

    private static func duplicateCandidateIndex(_ candidate: MeetingActionItem, in existing: [CandidateItem]) -> Int? {
        let candidateNorm = normalizedComparisonStem(candidate.text)
        guard !candidateNorm.isEmpty else { return nil }
        let candidateTokens = LocalMeetingNoteSynthesizer.normalizedTokens(candidate.text)
        return existing.firstIndex { entry in
            if normalizedComparisonStem(entry.item.text) == candidateNorm {
                return sameOrUnspecifiedOwner(entry.item.owner, candidate.owner)
            }
            let entryTokens = LocalMeetingNoteSynthesizer.normalizedTokens(entry.item.text)
            let sim = LocalMeetingNoteSynthesizer.jaccardSimilarity(candidateTokens, entryTokens)
            return sim >= 0.65 && sameOrUnspecifiedOwner(entry.item.owner, candidate.owner)
        }
    }

    private static func scoreSentence(
        _ sentence: String,
        lineIndex: Int,
        totalLines: Int,
        attendees: [String],
        defaultSpeaker: String?,
        allSpeakers: [String]
    ) -> Double {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.split(whereSeparator: \.isWhitespace).count >= 4 else { return 0 }
        let lower = trimmed.lowercased()

        // Disqualify negations, past/speculative modals, filler/meta-chatter, unanchored hypotheticals.
        if isDisqualifiedSentence(trimmed, lower: lower) {
            return 0
        }

        let hasTier1Marker = lower.range(
            of: #"\b(?:action item|next step|to-?do|follow[- ]up\s+(?:with|on)|take ownership of|take the lead on)\b"#,
            options: .regularExpression
        ) != nil

        let isQuestion = trimmed.hasSuffix("?")
        let isActionableRequest = lower.range(
            of: #"\b(?:can|could|would|will)\s+you\b|\bmind\s+\w+ing\b"#,
            options: .regularExpression
        ) != nil
        let hasActionVerb = containsActionVerb(lower)

        if isQuestion && !(isActionableRequest && hasActionVerb) && !hasTier1Marker {
            return 0
        }

        var score = 0.0
        if hasTier1Marker {
            score += 4.0
        }

        let hasCommitmentLead = lower.range(
            of: #"\b(?:i will|i'll|i can|i'm going to|i am going to|let me|i need to|we will|we'll|we need to|we're going to|we are going to|we should|we must|let's|make sure\s+(?:to|we)|please|can you|could you|would you|will you|need to|needs to|has to|have to)\b"#,
            options: .regularExpression
        ) != nil || hasNamedAttendeeCommitment(lower, attendees: attendees, allSpeakers: allSpeakers)

        if hasCommitmentLead && hasActionVerb {
            score += 3.0
        }

        guard score >= 3.0 else { return 0 }

        if extractDueDate(in: trimmed) != nil {
            score += 1.5
        }
        if inferOwner(in: trimmed, defaultSpeaker: defaultSpeaker, attendees: attendees, allSpeakers: allSpeakers) != nil {
            score += 1.0
        }
        if totalLines >= 6 && (lineIndex * 4) >= (totalLines * 3) {
            score += 0.5
        }
        return score
    }

    private static func isDisqualifiedSentence(_ trimmed: String, lower: String) -> Bool {
        let disqualifiers = [
            #"\b(?:don't|do not|doesn't|does not|didn't|did not|won't|will not|no)\s+need\s+to\b"#,
            #"\b(?:shouldn't|should not|mustn't|must not|don't have to|doesn't have to|not going to|isn't going to|aren't going to|never going to|didn't send|won't send)\b"#,
            #"\b(?:should|would|could|must)\s+(?:have|'ve)\b"#,
            #"\bshould\s+be\s+(?:fine|good|ok|okay|ready|easy|simple|fast|enough|clear|helpful|able)\b"#,
            #"\bshould\s+(?:work|help)\b"#,
            #"\bused\s+to\b"#,
            #"\balready\s+(?:sent|created|updated|fixed|shared|done|finished|shipped|scheduled|emailed|filed)\b"#,
            #"\bi'll\s+(?:be honest|say|see|think about|let you know|be right back|share my screen|mute|unmute|drop off|hop off|pass it)\b"#,
            #"\bwe'll\s+(?:see|talk|catch up|figure it out later)\b"#,
            #"\b(?:nothing|what|how|hard|easy)\s+to\s+do\b"#,
            #"\blet me\s+(?:share my screen|pull up|check my screen|know)\b"#,
            #"\b(?:can|could)\s+you\s+(?:hear|see my screen|repeat|mute|unmute|believe)\b"#,
            #"\b(?:nice to meet|good to see|hold on|one second|give me a second)\b"#,
        ]
        for pattern in disqualifiers {
            if lower.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }
        let isHypothetical = lower.range(
            of: #"^(?:if\s+(?:we|you|they|someone)|suppose|imagine|in theory|hypothetically)\b"#,
            options: .regularExpression
        ) != nil
        let hasExplicitMarker = lower.range(
            of: #"\b(?:action item|next step|to-?do|follow[- ]up)\b"#,
            options: .regularExpression
        ) != nil
        return isHypothetical && !hasExplicitMarker
    }

    private static func hasNamedAttendeeCommitment(_ lower: String, attendees: [String], allSpeakers: [String]) -> Bool {
        for candidate in candidateParticipantNames(attendees: attendees, allSpeakers: allSpeakers) {
            let escaped = NSRegularExpression.escapedPattern(for: candidate.lowercased())
            let pattern = #"\b"# + escaped + #"\s+(?:will|'ll|can|is going to|needs to|has to|should|to|owns)\b"#
            if lower.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    // MARK: - Owner Inference

    private static func inferOwner(
        in sentence: String,
        defaultSpeaker: String?,
        attendees: [String],
        allSpeakers: [String]
    ) -> String? {
        let lower = sentence.lowercased()

        // 1. First-person speaker ownership takes precedence over recipients ("I will send the deck to Sara").
        if lower.range(
            of: #"\b(?:i will|i'll|i'm going to|i am going to|i can|let me|i need to)\b"#,
            options: .regularExpression
        ) != nil {
            return defaultSpeaker
        }

        // 2. Direct request ("Alex, can you..." / "Can you send...") assigns addressed person, NEVER asker.
        if lower.range(
            of: #"\b(?:can|could|would|will)\s+you\b|\bplease\b"#,
            options: .regularExpression
        ) != nil {
            if let addressed = findAddressedParticipant(in: lower, attendees: attendees, allSpeakers: allSpeakers) {
                return addressed
            }
            let participants = distinctNonSelfParticipants(
                defaultSpeaker: defaultSpeaker,
                attendees: attendees,
                allSpeakers: allSpeakers
            )
            if participants.count == 1 {
                return participants[0]
            }
            return nil
        }

        // 3. Explicit assignee subject ("Alex will...", "Assigned to Alex", "Alex: ...") excluding recipients ("to Sara").
        if let assignee = findSubjectAssignee(in: lower, attendees: attendees, allSpeakers: allSpeakers) {
            return assignee
        }

        // 4. Collective commitment ("We'll...", "Let's...") has no single owner.
        if lower.range(
            of: #"\b(?:we will|we'll|we need to|we're going to|we are going to|we should|we must|let's)\b"#,
            options: .regularExpression
        ) != nil {
            return nil
        }

        return nil
    }

    private static func findAddressedParticipant(
        in lower: String,
        attendees: [String],
        allSpeakers: [String]
    ) -> String? {
        for (full, token) in participantMatchPairs(attendees: attendees, allSpeakers: allSpeakers) {
            let escaped = NSRegularExpression.escapedPattern(for: token)
            let vocativeStart = #"^"# + escaped + #"(?:,(?:\s|$)|\s+(?:can|could|would|will|please)\b)"#
            let vocativeEnd = #",\s*"# + escaped + #"[.!?]?$"#
            if lower.range(of: vocativeStart, options: .regularExpression) != nil
                || lower.range(of: vocativeEnd, options: .regularExpression) != nil {
                return full
            }
        }
        return nil
    }

    private static func findSubjectAssignee(
        in lower: String,
        attendees: [String],
        allSpeakers: [String]
    ) -> String? {
        for (full, token) in participantMatchPairs(attendees: attendees, allSpeakers: allSpeakers) {
            let escaped = NSRegularExpression.escapedPattern(for: token)
            let subjectPattern = #"\b"# + escaped + #"(?:\s*:\s*|\s+(?:will|'ll|can|is going to|needs to|has to|should|owns|to)\b)"#
            let assignPattern = #"\b(?:assign(?:ed)? to|owner[:\s]+)"# + escaped + #"\b"#
            if let range = lower.range(of: subjectPattern, options: .regularExpression) {
                if !isPrecededByRecipientCue(in: lower, before: range.lowerBound) {
                    return full
                }
            }
            if lower.range(of: assignPattern, options: .regularExpression) != nil {
                return full
            }
        }
        return nil
    }

    private static func isPrecededByRecipientCue(in lower: String, before index: String.Index) -> Bool {
        let prefix = String(lower[..<index]).trimmingCharacters(in: .whitespaces)
        guard let lastWord = prefix.split(whereSeparator: \.isWhitespace).last else { return false }
        let clean = String(lastWord).trimmingCharacters(in: .punctuationCharacters)
        return recipientPrepositions.contains(clean)
    }

    private static func distinctNonSelfParticipants(
        defaultSpeaker: String?,
        attendees: [String],
        allSpeakers: [String]
    ) -> [String] {
        let speakerLower = defaultSpeaker?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        var seen = Set<String>()
        var others: [String] = []
        for raw in attendees + allSpeakers {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            guard !trimmed.isEmpty, lower != speakerLower else { continue }
            if seen.insert(lower).inserted {
                others.append(trimmed)
            }
        }
        return others
    }

    private static func candidateParticipantNames(attendees: [String], allSpeakers: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in attendees + allSpeakers {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            guard !trimmed.isEmpty, !isGenericSpeakerLabel(lower), lower != "you" else { continue }
            if seen.insert(lower).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private static func participantMatchPairs(attendees: [String], allSpeakers: [String]) -> [(full: String, token: String)] {
        var pairs: [(full: String, token: String)] = []
        for full in candidateParticipantNames(attendees: attendees, allSpeakers: allSpeakers) {
            pairs.append((full, full.lowercased()))
            if let first = full.split(whereSeparator: \.isWhitespace).first, first.count >= 2 {
                let firstLower = String(first).lowercased()
                if firstLower != full.lowercased() {
                    pairs.append((full, firstLower))
                }
            }
        }
        return pairs
    }

    private static func isGenericSpeakerLabel(_ lower: String) -> Bool {
        lower == "them" || lower == "speaker" || lower.range(of: #"^speaker\s+\d+$"#, options: .regularExpression) != nil
    }

    // MARK: - Line & Metadata Parsing Helpers

    private static func isHeadingLine(_ trimmed: String) -> Bool {
        trimmed.range(of: #"^#{1,6}[ \t]+\S"#, options: .regularExpression) != nil
    }

    private static func parseExplicitCheckboxLine(_ trimmed: String) -> (isCompleted: Bool, body: String)? {
        guard let prefix = trimmed.range(of: #"^[-*+][ \t]+\[([ xX])\][ \t]+"#, options: .regularExpression) else {
            return nil
        }
        let marker = String(trimmed[prefix])
        let isCompleted = !marker.contains("[ ]")
        let body = String(trimmed[prefix.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : (isCompleted, body)
    }

    private static func parsePlainBulletBody(_ trimmed: String) -> String? {
        guard let prefix = trimmed.range(of: #"^(?:[-*+•][ \t]+|\d+[.)][ \t]+)"#, options: .regularExpression) else {
            return nil
        }
        let body = String(trimmed[prefix.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : body
    }

    private static func extractValidTimestamp(from text: String, maxTimestamp: TimeInterval?) -> TimeInterval? {
        let bracketStamps = MeetingEnhancedNotes.extractTimestampOffsets(from: text)
        for stamp in bracketStamps {
            if maxTimestamp == nil || stamp <= (maxTimestamp ?? stamp) {
                return stamp
            }
        }
        if let parenRange = text.range(of: #"\((\d{1,2}):(\d{2})\)\s*$"#, options: .regularExpression) {
            let inner = String(text[parenRange]).trimmingCharacters(in: CharacterSet(charactersIn: "() \t\n\r"))
            if let parsed = MeetingTranscriptSupport.parseTimestampSeconds(inner) {
                if maxTimestamp == nil || parsed <= (maxTimestamp ?? parsed) {
                    return parsed
                }
            }
        }
        return nil
    }

    private static func stripTimestamps(from text: String) -> String {
        text
            .replacingOccurrences(of: #"\s*\[\d{1,3}:\d{2}(?::\d{2})?\]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*\(\d{1,2}:\d{2}\)\s*$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func peelTrailingItalicMetadata(from text: String) -> (body: String, segments: [String]) {
        var current = text
        var segments: [String] = []
        while true {
            let metaRange: Range<String.Index>
            let closeLen: Int
            if current.hasSuffix(")*"), let range = current.range(of: "*(", options: .backwards) {
                metaRange = range
                closeLen = 2
            } else if current.hasSuffix(")"), let range = current.range(of: " *(", options: .backwards) {
                metaRange = range
                closeLen = 1
            } else {
                break
            }
            let prefix = String(current[..<metaRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prefix.isEmpty else { break }
            let endIdx = current.index(current.endIndex, offsetBy: -closeLen)
            if metaRange.upperBound < endIdx {
                let inner = String(current[metaRange.upperBound..<endIdx])
                let parts = inner.components(separatedBy: "·")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                segments.insert(contentsOf: parts, at: 0)
            }
            current = prefix
        }
        return (current, segments)
    }

    private static func peelTrailingKeyValueMetadata(
        from text: String,
        knownNames: Set<String>
    ) -> (body: String, owner: String?, due: String?) {
        guard let range = text.range(
            of: #"\s+[-|]\s+Owner:\s*(.+?)(?:\s+[-|]\s+Due:\s*([^|\n]+))?$"#,
            options: [.regularExpression, .caseInsensitive]
        ) else {
            return (text, nil, nil)
        }
        let body = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return (text, nil, nil) }
        let suffix = String(text[range])
        var owner: String?
        var due: String?
        if let ownerRange = suffix.range(
            of: #"Owner:\s*(.+?)(?=\s+[-|]\s+Due:|$)"#,
            options: [.regularExpression, .caseInsensitive]
        ) {
            let rawOwner = String(suffix[ownerRange])
                .replacingOccurrences(of: #"(?i)^Owner:\s*"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if isPlausibleOwnerName(rawOwner, knownNames: knownNames) {
                owner = rawOwner
            }
        }
        if let dueRange = suffix.range(of: #"Due:\s*([^|\n]+)$"#, options: [.regularExpression, .caseInsensitive]) {
            let rawDue = String(suffix[dueRange])
                .replacingOccurrences(of: #"(?i)^Due:\s*"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            due = normalizeDueDate(rawDue)
        }
        return (body, owner, due)
    }

    private static func peelTrailingParentheticalMetadata(
        from text: String,
        knownNames: Set<String>
    ) -> (body: String, owner: String?, due: String?) {
        guard text.hasSuffix(")"), let openIdx = text.lastIndex(of: "(") else {
            return (text, nil, nil)
        }
        let prefix = String(text[..<openIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty else { return (text, nil, nil) }
        let inner = String(text[text.index(after: openIdx)..<text.index(before: text.endIndex)])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let innerLower = inner.lowercased()
        let isExplicitDueTag = innerLower.hasPrefix("due ")
            || innerLower.hasPrefix("due:")
            || innerLower.hasPrefix("by ")
            || innerLower.hasPrefix("before ")
            || innerLower.hasPrefix("until ")
            || innerLower.contains("owner:")
        if isExplicitDueTag {
            var owner: String?
            var due: String?
            for part in inner.components(separatedBy: CharacterSet(charactersIn: "·,;")) {
                let piece = part.trimmingCharacters(in: .whitespacesAndNewlines)
                let pieceLower = piece.lowercased()
                if pieceLower.hasPrefix("owner:") {
                    let rawOwner = String(piece.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if isPlausibleOwnerName(rawOwner, knownNames: knownNames) {
                        owner = rawOwner
                    }
                } else if let parsedDue = normalizeDueDateOrExtract(piece) {
                    if due == nil { due = parsedDue }
                }
            }
            return (prefix, owner, due)
        }
        if isStandaloneDueExpression(innerLower), let exactDue = normalizeDueDate(inner) {
            return (prefix, nil, exactDue)
        }
        return (text, nil, nil)
    }

    static func peelLeadingOwnerPrefix(
        from text: String,
        knownNames: Set<String>
    ) -> (owner: String?, body: String) {
        let patterns: [String] = [
            #"^\*\*([^*\n:]+?):\*\*[ \t]+(.+)$"#,
            #"^\*\*([^*\n]+?)\*\*[ \t]*(?:[:—–-])[ \t]+(.+)$"#,
            #"^([^:—–\n]{1,36}?)[ \t]+[—–][ \t]+(.+)$"#,
            #"^([^:\n]{1,36}?):[ \t]+(.+)$"#,
        ]
        for pattern in patterns {
            if let range = text.range(of: pattern, options: .regularExpression) {
                let matched = String(text[range])
                if let sepRange = matched.range(of: #"(?::\*\*|\*\*[ \t]*(?:[:—–-])|[ \t]+[—–]|[:])[ \t]+"#, options: .regularExpression) {
                    let rawCandidate = String(matched[..<sepRange.lowerBound])
                    let remainder = String(matched[sepRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanedCandidate = rawCandidate
                        .replacingOccurrences(of: "**", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !remainder.isEmpty && isPlausibleOwnerName(cleanedCandidate, knownNames: knownNames) {
                        return (cleanedCandidate, remainder)
                    }
                }
            }
        }
        return (nil, text)
    }

    private static func normalizeDueDateOrExtract(_ segment: String) -> String? {
        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let dueCue = lower.hasPrefix("due ") || lower.hasPrefix("by ") || lower.hasPrefix("before ") || lower.hasPrefix("until ")
        if dueCue {
            return normalizeDueDate(trimmed)
        }
        if isStandaloneDueExpression(lower), let normalized = normalizeDueDate(trimmed) {
            return normalized
        }
        if let extracted = extractDueDate(in: trimmed),
           trimmed.split(whereSeparator: \.isWhitespace).count <= 3 {
            return extracted
        }
        return nil
    }

    private static func isStandaloneDueExpression(_ lower: String) -> Bool {
        let exact: Set<String> = [
            "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
            "today", "tomorrow", "eod", "eow", "this week", "next week",
            "end of day", "end of the day", "end of week", "end of the week",
            "end of month", "end of the month", "end of quarter", "end of the quarter",
            "q1", "q2", "q3", "q4", "noon", "midnight",
        ]
        if exact.contains(lower) {
            return true
        }
        if lower.range(
            of: #"^(?:next\s+(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)|(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\s+\d{1,2}(?:st|nd|rd|th)?)$"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        return false
    }

    private static func cleanInlineFormatting(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripLeadingFillers(_ sentence: String) -> String {
        var current = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = true
        while changed {
            changed = false
            let lower = current.lowercased()
            for filler in spokenLeadFillers {
                if lower.hasPrefix(filler) {
                    let afterIdx = current.index(current.startIndex, offsetBy: filler.count)
                    if afterIdx < current.endIndex {
                        let nextChar = current[afterIdx]
                        if nextChar == "," || nextChar == "." || nextChar.isWhitespace {
                            current = String(current[afterIdx...])
                                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.")))
                            changed = true
                            break
                        }
                    }
                }
            }
        }
        return current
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

    private static func startsWithActionVerb(_ lower: String) -> Bool {
        for verb in actionVerbs {
            let escaped = NSRegularExpression.escapedPattern(for: verb)
            if lower.range(of: #"^"# + escaped + #"\b"#, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    private static func containsActionVerb(_ lower: String) -> Bool {
        for verb in actionVerbs {
            let escaped = NSRegularExpression.escapedPattern(for: verb)
            if lower.range(of: #"\b"# + escaped + #"(?:ing|s|ed)?\b"#, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    private static func normalizedComparisonStem(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
