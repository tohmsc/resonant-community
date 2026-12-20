import Foundation

/// Converts a completed meeting session into a markdown string with YAML frontmatter.
/// Stateless — all methods are static.
enum MeetingMarkdownExporter {

    private static let iso8601Formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = .current
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func markdown(
        for session: CompletedMeetingSession,
        title: String? = nil,
        summary: String? = nil,
        speakerAliases: MeetingSpeakerAliasMap? = nil,
        enhancedNotes: String? = nil,
        actionItems: [MeetingActionItem] = [],
        bookmarks: [MeetingBookmark] = [],
        templateID: String? = nil,
        folderID: String? = nil,
        userNotes: String? = nil,
        postMeetingNotes: String? = nil
    ) -> String {
        let resolvedSpeakerAliases = speakerAliases ?? session.speakerAliases
        let resolvedBookmarks = bookmarks.isEmpty ? session.bookmarks : bookmarks
        let resolvedTemplateID = templateID ?? session.selectedTemplateID
        var md = frontmatter(
            for: session,
            title: title,
            speakerAliases: resolvedSpeakerAliases,
            templateID: resolvedTemplateID,
            folderID: folderID
        )
        md += heading(for: session, title: title)

        if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines),
           !summary.isEmpty {
            md += "## Summary\n\n"
            md += summary
            md += "\n\n"
        }

        if let enhanced = enhancedNotes?.trimmingCharacters(in: .whitespacesAndNewlines),
           !enhanced.isEmpty {
            let normalizedBody = normalizedEnhancedNotesBody(enhanced)
            md += "## Enhanced Notes\n\n"
            md += "\(enhancedNotesStartMarker)\n"
            md += normalizedBody
            md += "\n\(enhancedNotesEndMarker)\n\n"
        }

        if !actionItems.isEmpty && !containsChecklistItems(enhancedNotes) {
            md += "## Action Items\n\n"
            md += formattedActionItemsBody(actionItems)
            md += "\n\n"
        }

        if !resolvedBookmarks.isEmpty && !containsBookmarkedMomentsHeading(enhancedNotes) {
            md += "## Bookmarked Moments\n\n"
            md += formattedBookmarksBody(resolvedBookmarks)
            md += "\n\n"
        }

        if !session.screenScenes.isEmpty {
            let screensBody = MeetingScreenContextAnalyzer.formatSharedScreensMarkdown(session.screenScenes)
            if !screensBody.isEmpty {
                md += "## Shared Screens\n\n"
                md += screensBody
                md += "\n\n"
            }
        }

        md += transcript(for: session, speakerAliases: resolvedSpeakerAliases)

        let effectiveUserNotes = (userNotes ?? session.liveNotes).trimmingCharacters(in: .whitespacesAndNewlines)
        if !effectiveUserNotes.isEmpty {
            md += "\n## Notes\n\n"
            md += effectiveUserNotes
            md += "\n"
        }

        let effectivePostNotes = (postMeetingNotes ?? session.postMeetingNotes).trimmingCharacters(in: .whitespacesAndNewlines)
        if !effectivePostNotes.isEmpty {
            md += "\n## Post-Meeting Notes\n\n"
            md += effectivePostNotes
            md += "\n"
        }

        return md
    }

    static func extractTranscript(from markdown: String) -> String? {
        let content = stripFrontmatter(from: markdown)
        let transcript = extractSectionBody(heading: "Transcript", from: content)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let transcript, !transcript.isEmpty else { return nil }
        return transcript
    }

    // MARK: - Private

    static func effectiveTitle(
        appName: String?,
        customTitle: String?,
        recordingOrigin: MeetingRecordingOrigin? = nil
    ) -> String {
        if let customTitle = normalizedTitle(customTitle) {
            return customTitle
        }
        return fallbackMeetingTitle(detectedApp: appName, recordingOrigin: recordingOrigin)
    }

    static func headingTitle(startedAt: Date, customTitle: String?) -> String {
        if let customTitle = normalizedTitle(customTitle) {
            return customTitle
        }
        let time = timeFormatter.string(from: startedAt)
        let date = dateFormatter.string(from: startedAt)
        return "Meeting \u{2014} \(date) \(time)"
    }

    private static func frontmatter(
        for session: CompletedMeetingSession,
        title: String?,
        speakerAliases: MeetingSpeakerAliasMap,
        templateID: String? = nil,
        folderID: String? = nil
    ) -> String {
        let speakers = Array(Set(session.utterances.map { $0.speaker.resolvedDisplayLabel(using: speakerAliases) })).sorted()
        let speakersYAML = yamlStringArray(speakers)
        let attendeeNames = session.captureContext?.attendeeNames ?? []
        let attendeesYAML = yamlStringArray(attendeeNames)
        let effectiveMeetingTitle = effectiveTitle(
            appName: session.detectedApp?.name,
            customTitle: title,
            recordingOrigin: session.captureContext?.recordingOrigin
        )

        var yaml = "---\n"
        yaml += "type: meeting\n"
        yaml += "id: \(session.id.uuidString)\n"
        yaml += "title: \(yamlScalar(effectiveMeetingTitle))\n"
        yaml += "date: \(iso8601Formatter.string(from: session.startedAt))\n"
        yaml += "duration_seconds: \(Int(session.durationSeconds))\n"
        yaml += "word_count: \(session.wordCount)\n"
        if let app = session.detectedApp {
            yaml += "app: \(yamlScalar(app.name))\n"
        }
        if let templateID, !templateID.isEmpty {
            yaml += "template_id: \(yamlScalar(templateID))\n"
        }
        if let folderID, !folderID.isEmpty {
            yaml += "folder_id: \(yamlScalar(folderID))\n"
        }
        if let captureContext = session.captureContext {
            if let calendarEventID = captureContext.calendarEventID {
                yaml += "calendar_event_id: \(yamlScalar(calendarEventID))\n"
            }
            if let scheduledStartAt = captureContext.scheduledStartAt {
                yaml += "scheduled_start: \(iso8601Formatter.string(from: scheduledStartAt))\n"
            }
            if let scheduledEndAt = captureContext.scheduledEndAt {
                yaml += "scheduled_end: \(iso8601Formatter.string(from: scheduledEndAt))\n"
            }
            if let organizerName = captureContext.organizerName {
                yaml += "organizer: \(yamlScalar(organizerName))\n"
            }
            if !captureContext.attendeeNames.isEmpty {
                yaml += "attendees: \(attendeesYAML)\n"
            }
            if let conferencingURL = captureContext.conferencingURL {
                yaml += "conferencing_url: \(yamlScalar(conferencingURL))\n"
            }
            if let calendarName = captureContext.calendarName {
                yaml += "calendar_name: \(yamlScalar(calendarName))\n"
            }
            yaml += "recording_origin: \(yamlScalar(captureContext.recordingOrigin.rawValue))\n"
        }
        yaml += "speakers: \(speakersYAML)\n"
        yaml += "---\n\n"
        return yaml
    }

    private static func heading(for session: CompletedMeetingSession, title: String?) -> String {
        let duration = formatDuration(session.durationSeconds)
        let words = formatNumber(session.wordCount)
        let app = session.detectedApp?.name
        let organizerName = session.captureContext?.organizerName

        var line = "# \(headingTitle(startedAt: session.startedAt, customTitle: title))\n\n"
        line += "**Duration:** \(duration)"
        line += " \u{00B7} **Words:** \(words)"
        if let app {
            line += " \u{00B7} **App:** \(app)"
        }
        if let organizerName, !organizerName.isEmpty {
            line += " \u{00B7} **Organizer:** \(organizerName)"
        }
        line += "\n\n"
        return line
    }

    private static func transcript(
        for session: CompletedMeetingSession,
        speakerAliases: MeetingSpeakerAliasMap
    ) -> String {
        guard !session.utterances.isEmpty else {
            return "## Transcript\n\n*No speech detected.*\n"
        }

        var md = "## Transcript\n\n"
        let sessionStart = session.startedAt

        for utterance in session.utterances {
            let offset = utterance.resolvedMediaOffset(sessionStartedAt: sessionStart)
            let timestamp = formatTimestamp(offset)
            let speakerLabel = utterance.speaker.resolvedDisplayLabel(using: speakerAliases)
            md += "**\(speakerLabel)** (\(timestamp)) <!-- speaker:\(utterance.speaker.storageKey) -->\n"
            md += utterance.text + "\n\n"
        }

        return md
    }

    private static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }

    private static func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds)
        if total < 60 { return "\(total)s" }
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return s == 0 ? "\(h)h \(m)m" : "\(h)h \(m)m \(s)s"
        }
        return s == 0 ? "\(m)m" : "\(m)m \(s)s"
    }

    private static let numberFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()

    private static func formatNumber(_ n: Int) -> String {
        numberFormatter.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    static let enhancedNotesStartMarker = "<!-- resonant:enhanced-notes:start -->"
    static let enhancedNotesEndMarker = "<!-- resonant:enhanced-notes:end -->"

    static func containsChecklistItems(_ markdown: String?) -> Bool {
        guard let markdown else { return false }
        return markdown.components(separatedBy: .newlines).contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.range(
                of: #"^[-*+][ \t]+\[[ xX]\][ \t]+\S"#,
                options: .regularExpression
            ) != nil
        }
    }

    static func containsBookmarkedMomentsHeading(_ markdown: String?) -> Bool {
        guard let markdown else { return false }
        return markdown.components(separatedBy: "\n").contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed == "## Bookmarked Moments" || trimmed == "### Bookmarked Moments"
        }
    }

    static func formattedActionItemsBody(_ actionItems: [MeetingActionItem]) -> String {
        actionItems.map { item in
            let box = item.isCompleted ? "[x]" : "[ ]"
            var tags: [String] = []
            if let owner = item.owner { tags.append(owner) }
            if let due = item.dueDate { tags.append(due) }
            let meta = tags.isEmpty ? "" : " *(\(tags.joined(separator: " · ")))*"
            return "- \(box) \(item.text)\(meta)"
        }.joined(separator: "\n")
    }

    static func formattedBookmarksBody(_ bookmarks: [MeetingBookmark]) -> String {
        bookmarks.map { bookmark in
            "- [\(bookmark.formattedTimestamp)] **\(bookmark.label)**"
        }.joined(separator: "\n")
    }

    /// Demotes internal `# ` and `## ` headings inside Enhanced Notes to `### `
    /// so regenerating or patching the section cannot split top-level archive sections.
    static func normalizedEnhancedNotesBody(_ body: String) -> String {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let unwrapped = trimmed
            .replacingOccurrences(of: enhancedNotesStartMarker, with: "")
            .replacingOccurrences(of: enhancedNotesEndMarker, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return unwrapped
            .components(separatedBy: "\n")
            .map { line -> String in
                if line.hasPrefix("## ") {
                    return "### " + line.dropFirst(3)
                }
                if line.hasPrefix("# ") {
                    return "### " + line.dropFirst(2)
                }
                return line
            }
            .joined(separator: "\n")
    }

    static func yamlQuotedString(_ value: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(value.count + 8)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: // "
                escaped += "\\\""
            case 0x5C: // \
                escaped += "\\\\"
            case 0x0A: // \n
                escaped += "\\n"
            case 0x0D: // \r
                escaped += "\\r"
            case 0x09: // \t
                escaped += "\\t"
            case 0x00..<0x20, 0x7F, 0x80...0x9F, 0x2028, 0x2029:
                escaped += String(format: "\\u%04X", scalar.value)
            default:
                escaped.unicodeScalars.append(scalar)
            }
        }
        return "\"\(escaped)\""
    }

    static func yamlStringArray(_ values: [String]) -> String {
        "[" + values.map(yamlQuotedString).joined(separator: ", ") + "]"
    }

    static func yamlScalar(_ value: String) -> String {
        guard !value.isEmpty else { return "\"\"" }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == value else { return yamlQuotedString(value) }

        let lower = value.lowercased()
        let reservedWords: Set<String> = [
            "true", "false", "yes", "no", "on", "off", "y", "n",
            "null", "~", ".nan", ".inf", "-.inf", "+.inf"
        ]
        if reservedWords.contains(lower) {
            return yamlQuotedString(value)
        }

        if looksLikeYAMLMerchantNumberOrDate(value, lowercased: lower) {
            return yamlQuotedString(value)
        }

        let leadingIndicators = CharacterSet(charactersIn: "-?:,[]{}#&*!|>'\"%@`+.")
        if let firstScalar = value.unicodeScalars.first, leadingIndicators.contains(firstScalar) {
            return yamlQuotedString(value)
        }

        let unsafeScalars = CharacterSet(charactersIn: ":#\"'\\[]{},")
        for scalar in value.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) || v == 0x2028 || v == 0x2029
                || unsafeScalars.contains(scalar) {
                return yamlQuotedString(value)
            }
        }
        return value
    }

    private static func looksLikeYAMLMerchantNumberOrDate(_ value: String, lowercased lower: String) -> Bool {
        if Double(value) != nil {
            return true
        }
        let strippedUnderscores = lower.replacingOccurrences(of: "_", with: "")
        if strippedUnderscores != lower && Double(strippedUnderscores) != nil {
            return true
        }
        let numericBody = (lower.hasPrefix("-") || lower.hasPrefix("+")) ? String(lower.dropFirst()) : lower
        if numericBody.hasPrefix("0x") || numericBody.hasPrefix("0o") || numericBody.hasPrefix("0b") {
            return true
        }
        // Match ISO-8601-like date or timestamp strings (YYYY-MM-DD...) so YAML 1.1 parsers
        // never coerce bare string metadata into Date objects.
        if value.count >= 10 {
            let bytes = Array(value.utf8)
            let isDigit: (UInt8) -> Bool = { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
            if isDigit(bytes[0]) && isDigit(bytes[1]) && isDigit(bytes[2]) && isDigit(bytes[3])
                && bytes[4] == UInt8(ascii: "-")
                && isDigit(bytes[5]) && isDigit(bytes[6])
                && bytes[7] == UInt8(ascii: "-")
                && isDigit(bytes[8]) && isDigit(bytes[9]) {
                return true
            }
        }
        return false
    }

    private static func normalizedTitle(_ title: String?) -> String? {
        guard let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func stripFrontmatter(from markdown: String) -> String {
        guard markdown.hasPrefix("---\n"),
              let closingRange = markdown.range(of: "\n---\n") else {
            return markdown
        }
        return String(markdown[closingRange.upperBound...])
    }

    private static func extractSectionBody(heading: String, from markdown: String) -> String? {
        let marker = "## \(heading)\n"
        guard let markerRange = markdown.range(of: marker) else { return nil }
        let sectionStart = markerRange.upperBound
        let remaining = markdown[sectionStart...]
        let sectionEnd = remaining.range(of: "\n## ")?.lowerBound ?? markdown.endIndex
        return String(markdown[sectionStart..<sectionEnd])
    }
}
