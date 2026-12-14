import Foundation
import NaturalLanguage

/// Full context payload needed to run on-device or cloud note enhancement and Q&A.
struct MeetingIntelligenceContext: Sendable {
    let title: String
    let startedAt: Date
    let durationSeconds: TimeInterval
    let appName: String?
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
        appName: String?,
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
        self.appName = appName
        self.attendees = attendees
        self.humanNotes = humanNotes
        self.enhancedNotes = enhancedNotes
        self.transcriptLines = transcriptLines
        self.bookmarks = bookmarks
        self.screenScenes = screenScenes
    }

    var plainTranscriptText: String {
        if screenScenes.isEmpty {
            return transcriptLines
                .map { "\($0.formattedTimestamp) \($0.speakerLabel): \($0.text)" }
                .joined(separator: "\n")
        }
        return MeetingScreenContextAnalyzer.formatInterleavedContext(
            lines: transcriptLines,
            scenes: screenScenes,
            maxChars: 24_000
        )
    }
}

/// Unified post-meeting intelligence and Ask-Meeting coordinator.
/// Always produces an instant local synthesis using `LocalMeetingNoteSynthesizer`,
/// optionally upgrading via macOS 26 Apple Intelligence or Cloud AI when permitted.
enum MeetingIntelligenceService {

    static func synthesizeInstantLocal(
        context: MeetingIntelligenceContext,
        template: MeetingTemplate
    ) -> MeetingEnhancedNotes {
        LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: context.title,
                startedAt: context.startedAt,
                durationSeconds: context.durationSeconds,
                attendees: context.attendees,
                humanNotes: context.humanNotes,
                transcriptLines: context.transcriptLines,
                bookmarks: context.bookmarks,
                screenScenes: context.screenScenes,
                template: template
            )
        )
    }

    static func enhance(
        context: MeetingIntelligenceContext,
        template: MeetingTemplate,
        mode: MeetingEnhancementMode,
        allowCloud: Bool,
        allowAppleIntelligence: Bool = true,
        convexClient: ConvexClient? = nil,
        expectedSessionID: UUID? = nil,
        directAIEnhancer: (@Sendable (_ system: String, _ user: String) async -> (text: String, engineLabel: String)?)? = nil
    ) async -> MeetingEnhancedNotes {
        let localBaseline = synthesizeInstantLocal(context: context, template: template)

        // Direct BYOK / Local AI / Subscription CLI / Apple Intelligence pass.
        if let directAIEnhancer {
            let promptInput = buildCloudEnhancementTranscript(context: context, template: template, localBaseline: localBaseline)
            let instructions = """
            You write crisp, scannable meeting notes.
            Output ONLY raw Markdown starting immediately with the first '##' heading; never add conversational preambles or closing follow-up questions.
            Use strictly '##' level-2 headings (never '#' or '###').
            Start discussion bullets with a 1-4 word **bold lead-in:** followed by concise detail, with at most one nested sub-bullet level.
            In action-item sections (such as Next Steps / Action Items / Follow-Ups): extract ONLY concrete future commitments or tasks with an actual deliverable; skip small talk, pleasantries, status updates, and hypotheticals. Start each task with an imperative verb, keep it self-contained (6-20 words), deduplicate across notes and transcript, and format as `- [ ] Owner — Task (due timing) [MM:SS]` (omit `Owner — ` if unknown and `(due ...)` if unstated; never wrap the task in a bold topic lead-in). If no concrete action items exist, write `*No action items.*`.
            Cite real [MM:SS] timestamps from the transcript on key bullets; never invent facts, people, decisions, or timestamps absent from the notes or transcript.
            """
            if let enhanced = await directAIEnhancer(instructions, promptInput),
               let validated = validatedRefinedNotes(
                   enhanced.text,
                   humanNotes: context.humanNotes,
                   transcriptLines: context.transcriptLines,
                   template: template
               ) {
                return MeetingEnhancedNotes(
                    markdown: validated,
                    actionItems: resolvedActionItems(
                        fromValidatedMarkdown: validated,
                        template: template,
                        context: context,
                        localBaseline: localBaseline
                    ),
                    summaryLine: firstSummarySentence(from: validated) ?? localBaseline.summaryLine,
                    engineName: enhanced.engineLabel,
                    templateID: template.id,
                    templateName: template.name,
                    generatedAt: Date()
                )
            }
        }

        // Mode .local or cloud blocked: optionally refine with on-device Apple Intelligence.
        if mode == .local || !allowCloud {
            if allowAppleIntelligence,
               let rawRefined = await AppleFoundationModelProvider.enhanceNotes(
                title: context.title,
                humanNotes: context.humanNotes,
                localDraft: localBaseline.markdown,
                template: template,
                transcriptExcerpt: context.plainTranscriptText
            ),
               let refined = validatedRefinedNotes(
                   rawRefined,
                   humanNotes: context.humanNotes,
                   transcriptLines: context.transcriptLines,
                   template: template
               ) {
                return MeetingEnhancedNotes(
                    markdown: refined,
                    actionItems: resolvedActionItems(
                        fromValidatedMarkdown: refined,
                        template: template,
                        context: context,
                        localBaseline: localBaseline
                    ),
                    summaryLine: localBaseline.summaryLine,
                    engineName: "Apple Intelligence (On-Device)",
                    templateID: template.id,
                    templateName: template.name,
                    generatedAt: Date()
                )
            }
            return localBaseline
        }

        // Mode .automatic or .cloud with cloud permission allowed.
        if let convexClient {
            let promptInput = buildCloudEnhancementTranscript(context: context, template: template, localBaseline: localBaseline)
            if let rawCloudText = await convexClient.summarizeMeeting(
                transcript: promptInput,
                appName: context.appName,
                durationSeconds: context.durationSeconds,
                style: .standard,
                expectedSessionID: expectedSessionID
            ),
               let cloudText = validatedRefinedNotes(
                   rawCloudText,
                   humanNotes: context.humanNotes,
                   transcriptLines: context.transcriptLines,
                   template: template
               ) {
                return MeetingEnhancedNotes(
                    markdown: cloudText,
                    actionItems: resolvedActionItems(
                        fromValidatedMarkdown: cloudText,
                        template: template,
                        context: context,
                        localBaseline: localBaseline
                    ),
                    summaryLine: firstSummarySentence(from: cloudText) ?? localBaseline.summaryLine,
                    engineName: "Cloud AI",
                    templateID: template.id,
                    templateName: template.name,
                    generatedAt: Date()
                )
            }
        }

        // Cloud unavailable / offline fallback: try Apple Intelligence before local baseline.
        if let rawRefined = await AppleFoundationModelProvider.enhanceNotes(
            title: context.title,
            humanNotes: context.humanNotes,
            localDraft: localBaseline.markdown,
            template: template,
            transcriptExcerpt: context.plainTranscriptText
        ),
           let refined = validatedRefinedNotes(
               rawRefined,
               humanNotes: context.humanNotes,
               transcriptLines: context.transcriptLines,
               template: template
           ) {
            return MeetingEnhancedNotes(
                markdown: refined,
                actionItems: resolvedActionItems(
                    fromValidatedMarkdown: refined,
                    template: template,
                    context: context,
                    localBaseline: localBaseline
                ),
                summaryLine: localBaseline.summaryLine,
                engineName: "Apple Intelligence (On-Device)",
                templateID: template.id,
                templateName: template.name,
                generatedAt: Date()
            )
        }

        return localBaseline
    }

    static func answer(
        question: String,
        recipe: MeetingAskRecipe? = nil,
        context: MeetingIntelligenceContext,
        mode: MeetingEnhancementMode,
        allowCloud: Bool,
        allowAppleIntelligence: Bool = true,
        convexClient: ConvexClient? = nil
    ) async -> MeetingChatMessage {
        let resolvedQuestion = (recipe?.prompt ?? question).trimmingCharacters(in: .whitespacesAndNewlines)
        let qaContext = LocalMeetingQAEngine.Context(
            title: context.title,
            startedAt: context.startedAt,
            durationSeconds: context.durationSeconds,
            attendees: context.attendees,
            humanNotes: context.humanNotes,
            enhancedNotes: context.enhancedNotes,
            transcriptLines: context.transcriptLines,
            bookmarks: context.bookmarks,
            screenScenes: context.screenScenes
        )
        let localResult = LocalMeetingQAEngine.answer(
            question: resolvedQuestion,
            recipe: recipe,
            context: qaContext
        )

        let relevantExcerpt = localResult.citations
            .map { "[\($0.formattedTimestamp)] \($0.speakerLabel): \($0.excerpt)" }
            .joined(separator: "\n")

        if allowAppleIntelligence, mode != .cloud, AppleFoundationModelProvider.isAvailable, !relevantExcerpt.isEmpty {
            if let appleReply = await AppleFoundationModelProvider.answerQuestion(
                question: resolvedQuestion,
                title: context.title,
                humanNotes: context.humanNotes,
                relevantExcerpt: relevantExcerpt
            ) {
                return MeetingChatMessage(
                    role: .assistant,
                    content: appleReply,
                    citations: localResult.citations,
                    recipeID: recipe?.rawValue
                )
            }
        }

        if mode != .local, allowCloud, let convexClient, !context.transcriptLines.isEmpty {
            let qaPrompt = """
            Question about "\(context.title)": \(resolvedQuestion)
            Human notes: \(context.humanNotes)
            Transcript:
            \(context.plainTranscriptText)
            """
            if let cloudAnswer = await convexClient.summarizeMeeting(
                transcript: qaPrompt,
                appName: context.appName,
                durationSeconds: context.durationSeconds,
                style: .standard
            ), !cloudAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return MeetingChatMessage(
                    role: .assistant,
                    content: cloudAnswer.trimmingCharacters(in: .whitespacesAndNewlines),
                    citations: localResult.citations,
                    recipeID: recipe?.rawValue
                )
            }
        }

        return MeetingChatMessage(
            role: .assistant,
            content: localResult.answer,
            citations: localResult.citations,
            recipeID: recipe?.rawValue
        )
    }

    static func validatedRefinedNotes(
        _ refined: String,
        humanNotes: String,
        transcriptLines: [MeetingTranscriptLine],
        template: MeetingTemplate? = nil
    ) -> String? {
        let trimmed = refined.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()
        let forbiddenReferences = [
            "covered under your anchored notes",
            "anchored notes above",
            "covered above",
        ]
        if forbiddenReferences.contains(where: { lower.contains($0) }) {
            return nil
        }

        if let template, hasDisallowedTemplateHeadingOrDuplicateAction(in: trimmed, template: template, transcriptLines: transcriptLines) {
            return nil
        }

        let lines = trimmed.components(separatedBy: .newlines)
        if template != nil,
           let firstNonEmpty = lines.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
           !isLevelTwoHeadingLine(firstNonEmpty.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return nil
        }
        let assistantChatterPhrases = [
            "here are the refined",
            "here is the refined",
            "here are your refined",
            "in markdown format",
            "is there anything else",
            "anything else you'd like",
            "anything else you would like",
            "let me know if you'd like",
            "let me know if you would like",
            "would you like me to adjust",
            "would you like to adjust",
            "feel free to ask",
            "hope this helps",
        ]
        let normalizedOutput = normalizedForChatterComparison(trimmed)
        let transcriptNormalized = normalizedForChatterComparison(
            transcriptLines.map(\.text).joined(separator: "\n")
        )
        let humanNormalized = normalizedForChatterComparison(humanNotes)
        if assistantChatterPhrases.contains(where: { phrase in
            normalizedOutput.contains(phrase) && !humanNormalized.contains(phrase) && !transcriptNormalized.contains(phrase)
        }) {
            return nil
        }

        let substantiveLines = lines.compactMap(normalizedSubstantiveLine)
        let humanAnchors = LocalMeetingNoteSynthesizer.extractHumanAnchors(from: humanNotes)

        if !humanAnchors.isEmpty || !transcriptLines.isEmpty {
            guard !substantiveLines.isEmpty else { return nil }
        }
        guard !humanAnchors.isEmpty else {
            return transcriptLines.isEmpty
                ? trimmed
                : sanitizeOutOfRangeTimestamps(in: trimmed, transcriptLines: transcriptLines)
        }

        let candidateLines = substantiveLines.map { line -> (lower: String, tokens: Set<String>, details: Set<String>) in
            (line.lowercased(), LocalMeetingNoteSynthesizer.normalizedTokens(line), detailWordSet(in: line))
        }

        for anchor in humanAnchors {
            let coreAnchor = normalizedAnchorText(anchor)
            guard !coreAnchor.isEmpty else { continue }
            let timeCovered = extractTimeMeridiemTokens(in: coreAnchor).coveredWords
            let coreTokens = LocalMeetingNoteSynthesizer.normalizedTokens(coreAnchor)
                .subtracting(timeCovered)
            let requiredDetails = distinguishingDetailTokens(in: coreAnchor)

            let matchesSinglePassage = candidateLines.contains { line in
                guard requiredDetails.isSubset(of: line.details) else { return false }
                if coreTokens.isEmpty {
                    if isStandaloneTimeMeridiemAnchor(coreAnchor) {
                        return !requiredDetails.isEmpty
                    }
                    return line.lower.contains(coreAnchor.lowercased())
                }
                let matchedCount = coreTokens.intersection(line.tokens).count
                return matchedCount * 3 >= coreTokens.count * 2
            }
            if !matchesSinglePassage {
                return nil
            }
        }
        return transcriptLines.isEmpty
            ? trimmed
            : sanitizeOutOfRangeTimestamps(in: trimmed, transcriptLines: transcriptLines)
    }

    static func sanitizeOutOfRangeTimestamps(
        in markdown: String,
        transcriptLines: [MeetingTranscriptLine]
    ) -> String {
        guard !transcriptLines.isEmpty else { return markdown }
        let maxSeconds = (transcriptLines.map(\.offsetSeconds).max() ?? 0) + 15
        guard let regex = try? NSRegularExpression(
            pattern: #"[ \t]*\[(\d{1,3}:\d{2}(?::\d{2})?)\]"#
        ) else {
            return markdown
        }

        let lines = markdown.components(separatedBy: "\n")
        let sanitizedLines = lines.map { line -> String in
            let nsLine = line as NSString
            let matches = regex.matches(in: line, range: NSRange(location: 0, length: nsLine.length))
            guard !matches.isEmpty else { return line }
            var mutable = line
            for match in matches.reversed() where match.numberOfRanges >= 2 {
                let rawStamp = nsLine.substring(with: match.range(at: 1))
                let isValid: Bool
                if let seconds = parsedCitationSeconds(rawStamp), seconds <= maxSeconds {
                    isValid = true
                } else {
                    isValid = false
                }
                if !isValid, let swiftRange = Range(match.range, in: mutable) {
                    mutable.removeSubrange(swiftRange)
                }
            }
            return mutable
        }
        return sanitizedLines.joined(separator: "\n")
    }

    private static func parsedCitationSeconds(_ value: String) -> TimeInterval? {
        let parts = value.split(separator: ":").compactMap { Int($0) }
        switch parts.count {
        case 2:
            guard parts[1] < 60 else { return nil }
            return TimeInterval(parts[0] * 60 + parts[1])
        case 3:
            guard parts[1] < 60, parts[2] < 60 else { return nil }
            return TimeInterval(parts[0] * 3600 + parts[1] * 60 + parts[2])
        default:
            return nil
        }
    }

    private static func isStandaloneTimeMeridiemAnchor(_ anchor: String) -> Bool {
        let trimmed = anchor.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return trimmed.range(
            of: #"^(?:(?:before|after|until|since)\s+)?\d{1,2}(?::\d{2})?\s*(?:a\.?m\.?|p\.?m\.?)$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func normalizedForChatterComparison(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{02BC}", with: "'")
    }

    private static func isLevelTwoHeadingLine(_ trimmed: String) -> Bool {
        trimmed.hasPrefix("## ") || trimmed.hasPrefix("##\t")
    }

    private static func hasDisallowedTemplateHeadingOrDuplicateAction(
        in markdown: String,
        template: MeetingTemplate,
        transcriptLines: [MeetingTranscriptLine]
    ) -> Bool {
        var allowedHeadings = Set(template.sections.map { normalizedHeadingTitle($0.title) })
        allowedHeadings.insert("bookmarked moments")
        // Topic templates name their headings after what was discussed.
        let anyHeadingAllowed = template.usesTopicHeadings
        if !transcriptLines.isEmpty {
            allowedHeadings.insert("your notes, expanded")
        }

        var currentHeading: String?
        var seenExpandedBulletKeys = Set<String>()
        var seenTemplateBulletKeys = Set<String>()

        for rawLine in markdown.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            if isMarkdownHeadingLine(trimmed) {
                guard isLevelTwoHeadingLine(trimmed) else {
                    return true
                }
                let headingTitle = normalizedHeadingTitle(trimmed)
                if !anyHeadingAllowed && !allowedHeadings.contains(headingTitle) {
                    return true
                }
                currentHeading = headingTitle
                continue
            }

            if let body = extractMarkdownListItemBody(from: trimmed) {
                let key = normalizedDuplicateComparisonKey(body)
                guard !key.isEmpty else { continue }
                if currentHeading == "your notes, expanded" {
                    if !seenExpandedBulletKeys.insert(key).inserted {
                        return true
                    }
                } else {
                    if !seenTemplateBulletKeys.insert(key).inserted {
                        return true
                    }
                }
            }
        }

        return false
    }

    private static func isMarkdownHeadingLine(_ trimmed: String) -> Bool {
        var hashes = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex, trimmed[idx] == "#" {
            hashes += 1
            if hashes > 6 { return false }
            idx = trimmed.index(after: idx)
        }
        guard hashes >= 1 else { return false }
        return idx < trimmed.endIndex && trimmed[idx].isWhitespace
    }

    private static func extractMarkdownListItemBody(from trimmed: String) -> String? {
        guard let prefix = trimmed.range(
            of: #"^(?:[-*+•][ \t]+(?:\[[ xX]\][ \t]+)?|\d+[\.\)][ \t]+)"#,
            options: .regularExpression
        ) else {
            return nil
        }
        return String(trimmed[prefix.upperBound...])
    }

    private static func normalizedHeadingTitle(_ headingLine: String) -> String {
        var text = headingLine.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix("#") {
            text.removeFirst()
        }
        return text
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "*_`")))
            .lowercased()
    }

    private static func normalizedDuplicateComparisonKey(_ lineBody: String) -> String {
        var cleaned = lineBody
            .replacingOccurrences(of: #"\s*\[\d{1,3}:\d{2}(?::\d{2})?\]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*\*?\([^)]*\)\*?\s*$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "*_`")))
        cleaned = normalizedAnchorText(cleaned)
        return cleaned
            .lowercased()
            .components(separatedBy: .alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func alphanumericWords(in text: String) -> Set<String> {
        Set(
            text.lowercased()
                .components(separatedBy: .alphanumerics.inverted)
                .filter { !$0.isEmpty }
        )
    }

    private static let temporalDetailTokens: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri", "sat", "sun",
        "today", "tomorrow", "yesterday", "eod", "eow", "q1", "q2", "q3", "q4",
        "january", "february", "march", "april", "may", "june",
        "july", "august", "september", "october", "november", "december",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
    ]

    static func detailWordSet(in text: String) -> Set<String> {
        alphanumericWords(in: text).union(extractTimeMeridiemTokens(in: text).composite)
    }

    private static func extractTimeMeridiemTokens(in text: String) -> (composite: Set<String>, coveredWords: Set<String>) {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?:\b(before|after|until|since)\s+)?\b(\d{1,2}(?::\d{2})?)\s*(a\.?m\.?|p\.?m\.?)\b"#,
            options: [.caseInsensitive]
        ) else {
            return ([], [])
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var composite = Set<String>()
        var coveredWords = Set<String>()
        for match in matches where match.numberOfRanges >= 4 {
            let timeRange = match.range(at: 2)
            let meridiemRange = match.range(at: 3)
            let time = nsText.substring(with: timeRange).lowercased()
            let meridiem = nsText.substring(with: meridiemRange)
                .lowercased()
                .replacingOccurrences(of: ".", with: "")
            composite.insert("time:\(time)\(meridiem)")

            let qualifierRange = match.range(at: 1)
            if qualifierRange.location != NSNotFound {
                let qualifier = nsText.substring(with: qualifierRange).lowercased()
                composite.insert("time:\(qualifier):\(time)\(meridiem)")
            }

            let timeSpanRange = NSRange(
                location: timeRange.location,
                length: NSMaxRange(meridiemRange) - timeRange.location
            )
            let timeSpan = nsText.substring(with: timeSpanRange).lowercased()
            for word in timeSpan.components(separatedBy: .alphanumerics.inverted) where !word.isEmpty {
                coveredWords.insert(word)
            }
        }
        return (composite, coveredWords)
    }

    static func distinguishingDetailTokens(in anchor: String) -> Set<String> {
        var details = Set<String>()
        let timeMeridiem = extractTimeMeridiemTokens(in: anchor)
        details.formUnion(timeMeridiem.composite)

        for rawWord in anchor.components(separatedBy: .alphanumerics.inverted) where !rawWord.isEmpty {
            let lower = rawWord.lowercased()
            if temporalDetailTokens.contains(lower)
                || (lower.contains(where: \.isNumber) && !timeMeridiem.coveredWords.contains(lower)) {
                details.insert(lower)
            }
        }

        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = anchor
        tagger.enumerateTags(
            in: anchor.startIndex..<anchor.endIndex,
            unit: .word,
            scheme: .nameType,
            options: [.omitPunctuation, .omitWhitespace, .joinNames]
        ) { tag, range in
            if let tag, tag == .personalName || tag == .organizationName || tag == .placeName {
                for word in anchor[range].lowercased().components(separatedBy: .alphanumerics.inverted) where word.count >= 2 {
                    details.insert(word)
                }
            }
            return true
        }

        // Also treat non-initial capitalized multi-letter proper words as distinguishing details.
        let tokens = anchor.split(whereSeparator: { $0.isWhitespace })
        for (index, token) in tokens.enumerated() where index > 0 {
            let clean = String(token).trimmingCharacters(in: .punctuationCharacters)
            guard clean.count >= 2,
                  let first = clean.first,
                  first.isUppercase,
                  clean.lowercased() != clean.uppercased(),
                  clean.dropFirst().contains(where: \.isLowercase) else {
                continue
            }
            for word in clean.lowercased().components(separatedBy: .alphanumerics.inverted) where word.count >= 2 {
                if !["the", "and", "for", "with", "this", "that"].contains(word) {
                    details.insert(word)
                }
            }
        }
        return details
    }

    private static func normalizedSubstantiveLine(_ rawLine: String) -> String? {
        var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !line.hasPrefix("#") else { return nil }

        if let listPrefix = line.range(
            of: #"^(?:[-*+•—–][ \t]+(?:\[[ xX]\][ \t]+)?|\d+[\.\)][ \t]+)"#,
            options: .regularExpression
        ) {
            line.removeSubrange(listPrefix)
        }

        let cleaned = line
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "*_`")))
        guard !cleaned.isEmpty else { return nil }

        let lower = cleaned.lowercased()
        if lower.hasPrefix("no ")
            || lower == "none"
            || lower == "none."
            || lower == "n/a"
            || lower == "n/a." {
            return nil
        }
        return cleaned
    }

    private static func normalizedAnchorText(_ anchor: String) -> String {
        var text = anchor
            .replacingOccurrences(of: "[ ]", with: "")
            .replacingOccurrences(of: "[x]", with: "")
            .replacingOccurrences(of: "[X]", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let labelPrefixes = [
            "decision:", "decided:", "action:", "action item:", "blocker:",
            "risk:", "todo:", "to-do:", "question:", "note:", "update:",
            "follow up:", "follow-up:",
        ]
        let lower = text.lowercased()
        for prefix in labelPrefixes where lower.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        return text
    }

    private static func resolvedActionItems(
        fromValidatedMarkdown markdown: String,
        template: MeetingTemplate,
        context: MeetingIntelligenceContext,
        localBaseline: MeetingEnhancedNotes
    ) -> [MeetingActionItem] {
        let parsed = MeetingActionItemExtractor.extractFromMarkdown(
            markdown,
            template: template,
            transcriptLines: context.transcriptLines,
            attendees: context.attendees
        )
        let templateHasActionSection = template.sections.contains { $0.kind == .actionItems }
        if parsed.isEmpty && !templateHasActionSection {
            return localBaseline.actionItems
        }
        return parsed
    }

    private static func buildCloudEnhancementTranscript(
        context: MeetingIntelligenceContext,
        template: MeetingTemplate,
        localBaseline: MeetingEnhancedNotes
    ) -> String {
        let templateSections = template.promptSectionList
        let attendeesLine = context.attendees.isEmpty
            ? ""
            : "\nAttendees: \(context.attendees.joined(separator: ", "))"
        return """
        Enhance these meeting notes using the "\(template.name)" template.
        Rules:
        - Preserve human-written jottings as primary bold anchors and cite [MM:SS] timestamps.
        - Include every decision, update, blocker, question, and action item from Human notes directly inside the matching template section; never omit them.
        - When the template starts with an Overview/Summary section, write 2-3 concise sentences (max ~60 words, no bullets).
        - Make discussion bullets easy to scan: open each top-level bullet with a 1-4 word **bold lead-in:** followed by concise detail (<= 22 words), with at most one nested sub-bullet level (`  - `) for brief context.
        - Cite at most one real `[MM:SS]` timestamp at the end of key bullets and action items, using only timestamps present in the transcript.
        - Action items quality rules: extract ONLY genuine, concrete future commitments or tasks with an actual deliverable; ignore conversational pleasantries, hypotheticals, negated statements, and completed past updates. Start each task with a clear imperative verb, keep it self-contained (6-20 words), merge duplicate mentions across notes and transcript, and never add a bold topic lead-in on action items. Format strictly as `- [ ] Owner — Task (due timing) [MM:SS]`, omitting `Owner — ` when unknown (never guess behind generic `Speaker N`) and omitting `(due ...)` when no deadline was stated. If no concrete action items were agreed, write `*No action items.*`.
        - Use strictly `## ` level-2 headings (never `#` or `###`).
        \(template.promptHeadingRule)
        - Never write dangling cross-references to omitted or unrendered sections (such as "covered above" or "anchored notes above"). Every section must be self-contained.
        Sections:
        \(templateSections)

        Meeting title: \(context.title)\(attendeesLine)

        Human notes:
        \(context.humanNotes.isEmpty ? "(None)" : context.humanNotes)

        Local summary reference:
        \(localBaseline.summaryLine)

        Transcript:
        \(context.plainTranscriptText)
        """
    }

    private static func firstSummarySentence(from markdown: String) -> String? {
        for rawLine in markdown.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !trimmed.hasPrefix("#") && !trimmed.hasPrefix("- ") {
                return trimmed
            }
        }
        return nil
    }
}
