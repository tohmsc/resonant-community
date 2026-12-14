import Foundation

/// Preset Granola-style prompt recipes surfaced directly in the Ask Meeting bar.
enum MeetingAskRecipe: String, CaseIterable, Identifiable, Sendable {
    case summarizeKeyDecisions
    case extractActionItems
    case draftFollowUpEmail
    case whatDidIMiss
    case objectionsAndRisks

    var id: String { rawValue }

    var title: String {
        switch self {
        case .summarizeKeyDecisions:
            return "Key Decisions"
        case .extractActionItems:
            return "Action Items"
        case .draftFollowUpEmail:
            return "Follow-up Email"
        case .whatDidIMiss:
            return "Quick Recap"
        case .objectionsAndRisks:
            return "Risks & Blockers"
        }
    }

    var iconName: String {
        switch self {
        case .summarizeKeyDecisions:
            return "checkmark.seal"
        case .extractActionItems:
            return "checklist"
        case .draftFollowUpEmail:
            return "envelope"
        case .whatDidIMiss:
            return "questionmark.bubble"
        case .objectionsAndRisks:
            return "exclamationmark.triangle"
        }
    }

    var prompt: String {
        switch self {
        case .summarizeKeyDecisions:
            return "What key decisions were agreed upon, and who drove each decision?"
        case .extractActionItems:
            return "List every action item, owner, and due date mentioned."
        case .draftFollowUpEmail:
            return "Draft a concise follow-up email summarizing outcomes and next steps."
        case .whatDidIMiss:
            return "Summarize the core points, open questions, and highlights from this meeting."
        case .objectionsAndRisks:
            return "What blockers, risks, objections, or unresolved questions came up?"
        }
    }
}

/// On-device retrieval-grounded Q&A engine that answers questions strictly from
/// the meeting's human notes, enhanced notes, bookmarks, and timestamped transcript.
enum LocalMeetingQAEngine {

    struct Context: Sendable {
        let title: String
        let startedAt: Date
        let durationSeconds: TimeInterval
        let attendees: [String]
        let humanNotes: String
        let enhancedNotes: String?
        let transcriptLines: [MeetingTranscriptLine]
        let bookmarks: [MeetingBookmark]
        let screenScenes: [MeetingScreenScene]

        init(
            title: String,
            startedAt: Date,
            durationSeconds: TimeInterval,
            attendees: [String],
            humanNotes: String,
            enhancedNotes: String?,
            transcriptLines: [MeetingTranscriptLine],
            bookmarks: [MeetingBookmark],
            screenScenes: [MeetingScreenScene] = []
        ) {
            self.title = title
            self.startedAt = startedAt
            self.durationSeconds = durationSeconds
            self.attendees = attendees
            self.humanNotes = humanNotes
            self.enhancedNotes = enhancedNotes
            self.transcriptLines = transcriptLines
            self.bookmarks = bookmarks
            self.screenScenes = screenScenes
        }
    }

    static func answer(
        question: String,
        recipe: MeetingAskRecipe? = nil,
        context: Context
    ) -> (answer: String, citations: [MeetingTimestampCitation]) {
        let resolvedQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeRecipe = recipe ?? inferredRecipe(from: resolvedQuestion)

        if let activeRecipe {
            switch activeRecipe {
            case .draftFollowUpEmail:
                return buildFollowUpEmail(context: context)
            case .extractActionItems:
                return buildActionItemsAnswer(context: context)
            case .summarizeKeyDecisions:
                return buildDecisionsAnswer(context: context)
            case .objectionsAndRisks:
                return buildRisksAnswer(context: context)
            case .whatDidIMiss:
                return buildRecapAnswer(context: context)
            }
        }

        // Open-ended grounded question
        let queryTokens = LocalMeetingNoteSynthesizer.normalizedTokens(resolvedQuestion)
        guard !queryTokens.isEmpty else {
            return buildRecapAnswer(context: context)
        }

        // Score transcript lines
        var lineMatches: [(line: MeetingTranscriptLine, score: Double)] = []
        for line in context.transcriptLines {
            let lineTokens = LocalMeetingNoteSynthesizer.normalizedTokens(line.text)
            let overlap = queryTokens.intersection(lineTokens).count
            guard overlap > 0 else { continue }
            var score = Double(overlap) / Double(max(1, queryTokens.count))
            // Exact phrase boost
            let lowerLine = line.text.lowercased()
            let lowerQ = resolvedQuestion.lowercased()
            if lowerLine.contains(lowerQ) {
                score += 2.0
            }
            // Attendee / speaker match boost
            if queryTokens.contains(line.speakerLabel.lowercased()) {
                score += 0.5
            }
            lineMatches.append((line, score))
        }

        let topTranscriptMatches = lineMatches
            .sorted { $0.score > $1.score }
            .prefix(4)
            .map { $0.line }

        // Check human note anchors too
        let matchingNoteAnchors = LocalMeetingNoteSynthesizer.extractHumanAnchors(from: context.humanNotes).filter { anchor in
            let anchorTokens = LocalMeetingNoteSynthesizer.normalizedTokens(anchor)
            return !anchorTokens.intersection(queryTokens).isEmpty
        }

        // Score shared screen scenes (OCR, titles, visual summaries, extracted entities)
        var screenMatches: [(scene: MeetingScreenScene, score: Double)] = []
        let lowerQuestion = resolvedQuestion.lowercased()
        for scene in context.screenScenes {
            let haystack = [
                scene.title,
                scene.presenter ?? "",
                scene.visualSummary ?? "",
                scene.keyPoints.joined(separator: " "),
                scene.ocrText,
                scene.entities.urls.joined(separator: " "),
                scene.entities.filesAndTickets.joined(separator: " "),
                scene.entities.metrics.joined(separator: " ")
            ].joined(separator: " ")
            let sceneTokens = LocalMeetingNoteSynthesizer.normalizedTokens(haystack)
            let overlap = queryTokens.intersection(sceneTokens).count
            guard overlap > 0 else { continue }
            var score = Double(overlap) / Double(max(1, queryTokens.count))
            if haystack.lowercased().contains(lowerQuestion) {
                score += 2.0
            }
            screenMatches.append((scene, score))
        }
        let topScreenMatches = screenMatches
            .sorted { $0.score > $1.score }
            .prefix(2)
            .map { $0.scene }

        guard !topTranscriptMatches.isEmpty || !matchingNoteAnchors.isEmpty || !topScreenMatches.isEmpty else {
            return (
                answer: "I couldn't find any mention of \"\(resolvedQuestion)\" in the transcript or your notes.",
                citations: []
            )
        }

        var responseLines: [String] = []
        if !matchingNoteAnchors.isEmpty {
            responseLines.append("From your notes:")
            for anchor in matchingNoteAnchors.prefix(3) {
                responseLines.append("- **\(anchor)**")
            }
        }
        if !topTranscriptMatches.isEmpty {
            if !responseLines.isEmpty { responseLines.append("") }
            for line in topTranscriptMatches {
                responseLines.append("- **\(line.speakerLabel)** \(line.formattedTimestamp): \(line.text)")
            }
        }
        if !topScreenMatches.isEmpty {
            if !responseLines.isEmpty { responseLines.append("") }
            responseLines.append("Shared screens:")
            for scene in topScreenMatches {
                let tag = scene.presenter ?? scene.kind.displayLabel
                let ts = "[\(MeetingScreenContextAnalyzer.formatTimestamp(scene.startedAtSeconds))]"
                let detail: String
                if let vis = scene.visualSummary, !vis.isEmpty {
                    detail = vis
                } else if let kp = scene.keyPoints.first, !kp.isEmpty {
                    detail = kp
                } else {
                    detail = scene.title
                }
                responseLines.append("- **Screen · \(tag)** \(ts): \(scene.title) — \(String(detail.prefix(160)))")
            }
        }
        var citations = topTranscriptMatches.map {
            MeetingTimestampCitation(
                timestampSeconds: $0.offsetSeconds,
                speakerLabel: $0.speakerLabel,
                excerpt: $0.text
            )
        }
        for scene in topScreenMatches {
            let tag = scene.presenter ?? scene.kind.displayLabel
            citations.append(
                MeetingTimestampCitation(
                    timestampSeconds: scene.startedAtSeconds,
                    speakerLabel: "Screen · \(tag)",
                    excerpt: scene.visualSummary ?? scene.title
                )
            )
        }
        return (responseLines.joined(separator: "\n"), citations)
    }

    // MARK: - Specialized Recipe Builders

    private static func buildFollowUpEmail(context: Context) -> (answer: String, citations: [MeetingTimestampCitation]) {
        let anchors = LocalMeetingNoteSynthesizer.extractHumanAnchors(from: context.humanNotes)
        let actions = LocalMeetingNoteSynthesizer.extractActionItems(
            humanAnchors: anchors,
            lines: context.transcriptLines,
            attendees: context.attendees
        )
        let synthesis = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: context.title,
                startedAt: context.startedAt,
                durationSeconds: context.durationSeconds,
                attendees: context.attendees,
                humanNotes: context.humanNotes,
                transcriptLines: context.transcriptLines,
                bookmarks: context.bookmarks
            )
        )

        let greetingTarget = context.attendees.isEmpty
            ? "team"
            : context.attendees.prefix(3).compactMap { $0.split(separator: " ").first.map(String.init) }.joined(separator: ", ")

        var lines: [String] = [
            "**Subject:** Recap & Next Steps — \(context.title)",
            "",
            "Hi \(greetingTarget),",
            "",
            "Thanks for joining **\(context.title)**. Here is a quick summary:",
            "- \(synthesis.summaryLine)",
        ]

        for anchor in anchors.prefix(3) {
            lines.append("- \(anchor)")
        }

        if !actions.isEmpty {
            lines.append("")
            lines.append("**Next steps:**")
            for action in actions.prefix(6) {
                let ownerTag = action.owner.map { " (\($0))" } ?? ""
                let dueTag = action.dueDate.map { " — by \($0)" } ?? ""
                lines.append("- \(action.text)\(ownerTag)\(dueTag)")
            }
        }

        lines.append("")
        lines.append("Let me know if I missed anything.")

        let citations = context.transcriptLines.prefix(3).map {
            MeetingTimestampCitation(timestampSeconds: $0.offsetSeconds, speakerLabel: $0.speakerLabel, excerpt: $0.text)
        }
        return (lines.joined(separator: "\n"), Array(citations))
    }

    private static func buildActionItemsAnswer(context: Context) -> (answer: String, citations: [MeetingTimestampCitation]) {
        let anchors = LocalMeetingNoteSynthesizer.extractHumanAnchors(from: context.humanNotes)
        let actions = LocalMeetingNoteSynthesizer.extractActionItems(
            humanAnchors: anchors,
            lines: context.transcriptLines,
            attendees: context.attendees
        )
        guard !actions.isEmpty else {
            return ("No explicit action items were detected in the transcript or notes.", [])
        }
        let body = actions.map { action in
            var suffix: [String] = []
            if let owner = action.owner { suffix.append(owner) }
            if let due = action.dueDate { suffix.append(due) }
            let meta = suffix.isEmpty ? "" : " *(\(suffix.joined(separator: " · ")))*"
            let stamp = action.sourceTimestamp.map { " \(MeetingEnhancedNotes.formatCitation($0))" } ?? ""
            return "- [ ] \(action.text)\(meta)\(stamp)"
        }.joined(separator: "\n")

        let citations = actions.compactMap { action -> MeetingTimestampCitation? in
            guard let offset = action.sourceTimestamp else { return nil }
            return MeetingTimestampCitation(
                timestampSeconds: offset,
                speakerLabel: action.owner ?? "Speaker",
                excerpt: action.text
            )
        }
        return ("Here are the action items extracted from **\(context.title)**:\n\n\(body)", citations)
    }

    private static func buildDecisionsAnswer(context: Context) -> (answer: String, citations: [MeetingTimestampCitation]) {
        let decisionWords = ["decided", "agreed", "approved", "confirmed", "chosen", "go with", "finalized", "ship", "moving forward"]
        let matched = context.transcriptLines.filter { line in
            let lower = line.text.lowercased()
            return decisionWords.contains(where: { lower.contains($0) })
        }.prefix(6)

        guard !matched.isEmpty else {
            return ("No explicit decision statements were flagged in the transcript.", [])
        }
        let bullets = matched.map { "- **\($0.speakerLabel)** \($0.formattedTimestamp): \($0.text)" }.joined(separator: "\n")
        let citations = matched.map {
            MeetingTimestampCitation(timestampSeconds: $0.offsetSeconds, speakerLabel: $0.speakerLabel, excerpt: $0.text)
        }
        return ("Key decisions recorded during the conversation:\n\n\(bullets)", citations)
    }

    private static func buildRisksAnswer(context: Context) -> (answer: String, citations: [MeetingTimestampCitation]) {
        let riskWords = ["blocked", "blocker", "risk", "concern", "issue", "problem", "delay", "waiting", "dependency", "worried"]
        let matched = context.transcriptLines.filter { line in
            let lower = line.text.lowercased()
            return riskWords.contains(where: { lower.contains($0) }) || line.text.contains("?")
        }.prefix(6)

        guard !matched.isEmpty else {
            return ("No blockers, objections, or risks stood out in the transcript.", [])
        }
        let bullets = matched.map { "- **\($0.speakerLabel)** \($0.formattedTimestamp): \($0.text)" }.joined(separator: "\n")
        let citations = matched.map {
            MeetingTimestampCitation(timestampSeconds: $0.offsetSeconds, speakerLabel: $0.speakerLabel, excerpt: $0.text)
        }
        return ("Risks, blockers, and open questions surfaced:\n\n\(bullets)", citations)
    }

    private static func buildRecapAnswer(context: Context) -> (answer: String, citations: [MeetingTimestampCitation]) {
        let synthesis = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: context.title,
                startedAt: context.startedAt,
                durationSeconds: context.durationSeconds,
                attendees: context.attendees,
                humanNotes: context.humanNotes,
                transcriptLines: context.transcriptLines,
                bookmarks: context.bookmarks,
                screenScenes: context.screenScenes
            )
        )
        var citations = context.transcriptLines.prefix(3).map {
            MeetingTimestampCitation(timestampSeconds: $0.offsetSeconds, speakerLabel: $0.speakerLabel, excerpt: $0.text)
        }
        if citations.isEmpty, let firstScreen = context.screenScenes.first {
            let tag = firstScreen.presenter ?? firstScreen.kind.displayLabel
            citations.append(
                MeetingTimestampCitation(
                    timestampSeconds: firstScreen.startedAtSeconds,
                    speakerLabel: "Screen · \(tag)",
                    excerpt: firstScreen.title
                )
            )
        }
        return (synthesis.markdown, Array(citations))
    }

    private static func inferredRecipe(from question: String) -> MeetingAskRecipe? {
        let lower = question.lowercased()
        if lower.contains("follow-up email") || lower.contains("follow up email") || lower.contains("draft an email") {
            return .draftFollowUpEmail
        }
        if lower.contains("action item") || lower.contains("todo") || lower.contains("next step") {
            return .extractActionItems
        }
        if lower.contains("decision") || lower.contains("agreed") {
            return .summarizeKeyDecisions
        }
        if lower.contains("risk") || lower.contains("blocker") || lower.contains("objection") {
            return .objectionsAndRisks
        }
        return nil
    }
}
