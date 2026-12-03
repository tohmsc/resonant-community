import CryptoKit
import Foundation

/// Thread-safe snapshot of a meeting used to render and hash its Apple Notes backup.
struct MeetingAppleNotesSnapshot: Sendable, Equatable {
    let id: UUID
    let title: String
    let startedAt: Date
    let endedAt: Date?
    let durationSeconds: TimeInterval
    let wordCount: Int
    let detectedApp: String?
    let folderName: String?
    let organizerName: String?
    let attendeeNames: [String]
    let conferencingURL: String?
    let summary: String?
    let enhancedNotes: String?
    let userNotes: String?
    let postMeetingNotes: String?
    let actionItems: [MeetingActionItem]
    let bookmarks: [MeetingBookmark]
    let transcript: String?

    init(
        id: UUID,
        title: String,
        startedAt: Date,
        endedAt: Date? = nil,
        durationSeconds: TimeInterval = 0,
        wordCount: Int = 0,
        detectedApp: String? = nil,
        folderName: String? = nil,
        organizerName: String? = nil,
        attendeeNames: [String] = [],
        conferencingURL: String? = nil,
        summary: String? = nil,
        enhancedNotes: String? = nil,
        userNotes: String? = nil,
        postMeetingNotes: String? = nil,
        actionItems: [MeetingActionItem] = [],
        bookmarks: [MeetingBookmark] = [],
        transcript: String? = nil
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.wordCount = wordCount
        self.detectedApp = detectedApp
        self.folderName = folderName
        self.organizerName = organizerName
        self.attendeeNames = attendeeNames
        self.conferencingURL = conferencingURL
        self.summary = summary
        self.enhancedNotes = enhancedNotes
        self.userNotes = userNotes
        self.postMeetingNotes = postMeetingNotes
        self.actionItems = actionItems
        self.bookmarks = bookmarks
        self.transcript = transcript
    }
}

/// Renders meetings into clean, dark-mode-safe Apple Notes HTML and computes a
/// deterministic SHA-256 fingerprint for idempotent incremental syncing.
enum MeetingAppleNotesFormatter {

    struct Options: Sendable, Equatable {
        let folderName: String
        let accountName: String?
        let includeTranscript: Bool
        let locale: Locale
        let timeZone: TimeZone

        init(
            folderName: String = SettingsManager.defaultAppleNotesFolderName,
            accountName: String? = nil,
            includeTranscript: Bool = true,
            locale: Locale = .current,
            timeZone: TimeZone = .current
        ) {
            self.folderName = Self.sanitizedFolderName(folderName)
            let trimmedAccount = accountName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.accountName = trimmedAccount.isEmpty ? nil : trimmedAccount
            self.includeTranscript = includeTranscript
            self.locale = locale
            self.timeZone = timeZone
        }

        static func sanitizedFolderName(_ raw: String) -> String {
            let singleLine = raw
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if singleLine.isEmpty || singleLine.caseInsensitiveCompare("Recently Deleted") == .orderedSame {
                return SettingsManager.defaultAppleNotesFolderName
            }
            return singleLine
        }
    }

    struct FormattedNote: Sendable, Equatable {
        let meetingID: UUID
        let title: String
        let htmlBody: String
        let contentHash: String
    }

    /// Stable token placed in the backup footer so sync can relink existing notes
    /// without duplicating them if local sync state is cleared or synced on another Mac.
    static func backupMarker(for meetingID: UUID) -> String {
        "Resonant ID: \(meetingID.uuidString)"
    }

    static func format(
        _ snapshot: MeetingAppleNotesSnapshot,
        options: Options = Options()
    ) -> FormattedNote {
        let resolvedTitle = resolvedMeetingTitle(from: snapshot.title)
        let htmlBody = renderHTML(snapshot, title: resolvedTitle, options: options)
        let hash = computeContentHash(
            folderName: options.folderName,
            accountName: options.accountName ?? "",
            htmlBody: htmlBody
        )
        return FormattedNote(
            meetingID: snapshot.id,
            title: resolvedTitle,
            htmlBody: htmlBody,
            contentHash: hash
        )
    }

    static func computeContentHash(
        folderName: String,
        accountName: String,
        htmlBody: String
    ) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("v1\n".utf8))
        hasher.update(data: Data(folderName.utf8))
        hasher.update(data: Data("\n".utf8))
        hasher.update(data: Data(accountName.utf8))
        hasher.update(data: Data("\n".utf8))
        hasher.update(data: Data(htmlBody.utf8))
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - HTML Rendering

    private static func renderHTML(
        _ snapshot: MeetingAppleNotesSnapshot,
        title: String,
        options: Options
    ) -> String {
        var blocks: [String] = []

        // Apple Notes uses the first heading/line as the note's title. Never set `name`
        // separately in AppleScript or Notes will display the title twice.
        blocks.append("<h1>\(escapeHTML(title))</h1>")

        // Metadata summary block (uses neutral secondary color safe in both Light & Dark Mode)
        var metaLines: [String] = []
        var primaryMeta: [String] = [formattedDate(snapshot.startedAt, locale: options.locale, timeZone: options.timeZone)]
        if snapshot.durationSeconds >= 1 {
            primaryMeta.append(formattedDuration(snapshot.durationSeconds))
        }
        if snapshot.wordCount > 0 {
            primaryMeta.append("\(snapshot.wordCount.formatted(.number.locale(options.locale))) words")
        }
        if let app = nonEmpty(snapshot.detectedApp) {
            primaryMeta.append(app)
        }
        if let folder = nonEmpty(snapshot.folderName) {
            primaryMeta.append("Folder: \(folder)")
        }
        metaLines.append(escapeHTML(primaryMeta.joined(separator: " · ")))

        var peopleMeta: [String] = []
        if let organizer = nonEmpty(snapshot.organizerName) {
            peopleMeta.append("Organizer: \(organizer)")
        }
        let cleanedAttendees = snapshot.attendeeNames
            .compactMap(nonEmpty)
        if !cleanedAttendees.isEmpty {
            let shown = cleanedAttendees.prefix(12).joined(separator: ", ")
            let suffix = cleanedAttendees.count > 12 ? " (+\(cleanedAttendees.count - 12) more)" : ""
            peopleMeta.append("Attendees: \(shown)\(suffix)")
        }
        if !peopleMeta.isEmpty {
            metaLines.append(escapeHTML(peopleMeta.joined(separator: " · ")))
        }

        if let linkURL = validatedHTTPURL(snapshot.conferencingURL) {
            let escapedURL = escapeHTML(linkURL.absoluteString)
            metaLines.append("Meeting link: <a href=\"\(escapedURL)\">\(escapedURL)</a>")
        }

        if !metaLines.isEmpty {
            blocks.append("<p><span style=\"color:#8E8E93;\">\(metaLines.joined(separator: "<br>"))</span></p>")
        }

        let summaryText = nonEmpty(snapshot.summary)
        let enhancedText = nonEmpty(snapshot.enhancedNotes)
        let userNotesText = nonEmpty(snapshot.userNotes)
        let postNotesText = nonEmpty(snapshot.postMeetingNotes)

        if let summaryText, summaryText != enhancedText {
            blocks.append("<h2>Summary</h2>")
            blocks.append(renderMarkdownToAppleNotesHTML(summaryText))
        }

        if let enhancedText {
            if !startsWithHeading(enhancedText) {
                blocks.append("<h2>Notes</h2>")
            }
            blocks.append(renderMarkdownToAppleNotesHTML(enhancedText))
        }

        if !snapshot.actionItems.isEmpty && !MeetingMarkdownExporter.containsChecklistItems(enhancedText) {
            blocks.append("<h2>Action Items</h2>")
            let itemsHTML = snapshot.actionItems.map { item -> String in
                let box = item.isCompleted ? "&#9745;" : "&#9744;"
                var tags: [String] = []
                if let owner = nonEmpty(item.owner) { tags.append(owner) }
                if let due = nonEmpty(item.dueDate) { tags.append("due \(due)") }
                let metaHTML = tags.isEmpty
                    ? ""
                    : " <span style=\"color:#8E8E93;\">(\(escapeHTML(tags.joined(separator: " · "))))</span>"
                return "<li>\(box) \(inlineHTML(item.text))\(metaHTML)</li>"
            }.joined(separator: "\n")
            blocks.append("<ul>\n\(itemsHTML)\n</ul>")
        }

        if let userNotesText {
            blocks.append("<h2>Your Notes</h2>")
            blocks.append(renderMarkdownToAppleNotesHTML(userNotesText))
        }

        if let postNotesText {
            blocks.append("<h2>Follow-Up Notes</h2>")
            blocks.append(renderMarkdownToAppleNotesHTML(postNotesText))
        }

        if !snapshot.bookmarks.isEmpty && !MeetingMarkdownExporter.containsBookmarkedMomentsHeading(enhancedText) {
            blocks.append("<h2>Key Moments</h2>")
            let marksHTML = snapshot.bookmarks.map { bookmark -> String in
                "<li><b>[\(escapeHTML(bookmark.formattedTimestamp))]</b> \(escapeHTML(bookmark.label))</li>"
            }.joined(separator: "\n")
            blocks.append("<ul>\n\(marksHTML)\n</ul>")
        }

        if options.includeTranscript, let transcriptText = nonEmpty(snapshot.transcript) {
            blocks.append("<h2>Transcript</h2>")
            blocks.append(renderTranscriptHTML(transcriptText))
        }

        // Subtle backup marker footer for transparency and cross-device relinking.
        blocks.append("<hr><p><span style=\"color:#8E8E93;\">Synced from Resonant · \(escapeHTML(backupMarker(for: snapshot.id)))</span></p>")

        return blocks.joined(separator: "\n")
    }

    // MARK: - Markdown to Apple Notes HTML

    static func renderMarkdownToAppleNotesHTML(_ markdown: String) -> String {
        let lines = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var output: [String] = []
        var activeListTag: String? = nil
        var inCodeFence = false
        var codeFenceLines: [String] = []

        func closeListIfNeeded() {
            if let tag = activeListTag {
                output.append("</\(tag)>")
                activeListTag = nil
            }
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                closeListIfNeeded()
                if inCodeFence {
                    let codeContent = escapeHTML(codeFenceLines.joined(separator: "\n"))
                    output.append("<pre><code>\(codeContent)</code></pre>")
                    codeFenceLines.removeAll(keepingCapacity: true)
                    inCodeFence = false
                } else {
                    inCodeFence = true
                }
                continue
            }

            if inCodeFence {
                codeFenceLines.append(rawLine)
                continue
            }

            if trimmed.isEmpty {
                closeListIfNeeded()
                continue
            }

            // Skip HTML comment lines (e.g. Resonant archive markers)
            if trimmed.hasPrefix("<!--") && trimmed.hasSuffix("-->") {
                continue
            }

            if let heading = parseATXHeading(trimmed) {
                closeListIfNeeded()
                // Demote `#` to `<h2>` inside body since `<h1>` is reserved for the note title.
                let level = min(max(heading.level + 1, 2), 3)
                output.append("<h\(level)>\(inlineHTML(heading.title))</h\(level)>")
            } else if let checkbox = parseCheckboxItem(trimmed) {
                if activeListTag != "ul" {
                    closeListIfNeeded()
                    output.append("<ul>")
                    activeListTag = "ul"
                }
                let prefix = checkbox.checked ? "&#9745; " : "&#9744; "
                output.append("<li>\(prefix)\(inlineHTML(checkbox.body))</li>")
            } else if let bullet = parseUnorderedListItem(trimmed) {
                if activeListTag != "ul" {
                    closeListIfNeeded()
                    output.append("<ul>")
                    activeListTag = "ul"
                }
                output.append("<li>\(inlineHTML(bullet))</li>")
            } else if let ordered = parseOrderedListItem(trimmed) {
                if activeListTag != "ol" {
                    closeListIfNeeded()
                    output.append("<ol>")
                    activeListTag = "ol"
                }
                output.append("<li>\(inlineHTML(ordered))</li>")
            } else if trimmed == "---" || trimmed == "***" {
                closeListIfNeeded()
                output.append("<hr>")
            } else {
                closeListIfNeeded()
                output.append("<p>\(inlineHTML(trimmed))</p>")
            }
        }

        if inCodeFence && !codeFenceLines.isEmpty {
            let codeContent = escapeHTML(codeFenceLines.joined(separator: "\n"))
            output.append("<pre><code>\(codeContent)</code></pre>")
        }
        closeListIfNeeded()

        return output.joined(separator: "\n")
    }

    // MARK: - Transcript Formatting

    private struct TranscriptTurn {
        let speaker: String
        let timestamp: String?
        var text: String
    }

    private static func renderTranscriptHTML(_ transcript: String) -> String {
        let lines = transcript
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        let headerRegex = try? NSRegularExpression(
            pattern: #"^\*\*(.+?)\*\*\s*(?:\((\d+:\d{2}(?::\d{2})?)\))?\s*(?:<!--.*?-->)?\s*$"#
        )

        var turns: [TranscriptTurn] = []
        var current: TranscriptTurn? = nil

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if let regex = headerRegex,
               let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
               let speakerRange = Range(match.range(at: 1), in: trimmed) {
                if let existing = current, !existing.text.isEmpty {
                    turns.append(existing)
                }
                let speaker = String(trimmed[speakerRange]).trimmingCharacters(in: .whitespaces)
                let timestamp: String?
                if match.numberOfRanges > 2,
                   match.range(at: 2).location != NSNotFound,
                   let tsRange = Range(match.range(at: 2), in: trimmed) {
                    timestamp = String(trimmed[tsRange])
                } else {
                    timestamp = nil
                }
                current = TranscriptTurn(speaker: speaker, timestamp: timestamp, text: "")
                continue
            }

            if trimmed.isEmpty {
                if let existing = current, existing.speaker.isEmpty, !existing.text.isEmpty {
                    turns.append(existing)
                    current = nil
                }
                continue
            }

            if current == nil {
                current = TranscriptTurn(speaker: "", timestamp: nil, text: "")
            }
            if current?.text.isEmpty == false {
                current?.text.append(" ")
            }
            current?.text.append(trimmed)
        }

        if let existing = current, !existing.text.isEmpty {
            turns.append(existing)
        }

        guard !turns.isEmpty else {
            return "<p>\(escapeHTML(transcript))</p>"
        }

        return turns.map { turn in
            let escapedBody = escapeHTML(turn.text)
            if turn.speaker.isEmpty {
                return "<p>\(escapedBody)</p>"
            }
            let tsHTML = turn.timestamp.map { " <span style=\"color:#8E8E93;\">(\(escapeHTML($0)))</span>" } ?? ""
            return "<p><b>\(escapeHTML(turn.speaker))</b>\(tsHTML)<br>\(escapedBody)</p>"
        }.joined(separator: "\n")
    }

    // MARK: - Inline Markdown & Escaping

    private static func inlineHTML(_ raw: String) -> String {
        // Mask inline `code` spans before HTML escaping and bold/italic transforms.
        var spans: [String] = []
        var masked = ""
        var index = raw.startIndex

        while index < raw.endIndex {
            if raw[index] == "`" {
                let next = raw.index(after: index)
                if let closing = raw[next...].firstIndex(of: "`") {
                    let code = String(raw[next..<closing])
                    let token = "\u{E000}CODE\(spans.count)\u{E001}"
                    spans.append(code)
                    masked.append(token)
                    index = raw.index(after: closing)
                    continue
                }
            }
            masked.append(raw[index])
            index = raw.index(after: index)
        }

        // Convert markdown links [label](https://...) safely before escaping raw text.
        var linkTokens: [String] = []
        if let linkRegex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\(([^)\s]+)\)"#) {
            let matches = linkRegex.matches(in: masked, range: NSRange(masked.startIndex..., in: masked))
            for match in matches.reversed() {
                guard match.numberOfRanges >= 3,
                      let fullRange = Range(match.range(at: 0), in: masked),
                      let labelRange = Range(match.range(at: 1), in: masked),
                      let urlRange = Range(match.range(at: 2), in: masked) else {
                    continue
                }
                let label = String(masked[labelRange])
                let rawURL = String(masked[urlRange])
                if let safeURL = validatedHTTPURL(rawURL) {
                    let anchor = "<a href=\"\(escapeHTML(safeURL.absoluteString))\">\(escapeHTML(label))</a>"
                    let token = "\u{E000}LINK\(linkTokens.count)\u{E001}"
                    linkTokens.append(anchor)
                    masked.replaceSubrange(fullRange, with: token)
                }
            }
        }

        var formatted = escapeHTML(masked)

        // **bold**
        while let start = formatted.range(of: "**"),
              let end = formatted.range(of: "**", range: start.upperBound..<formatted.endIndex) {
            let inner = String(formatted[start.upperBound..<end.lowerBound])
            formatted.replaceSubrange(start.lowerBound..<end.upperBound, with: "<b>\(inner)</b>")
        }

        // *italic*
        formatted = formatted.replacingOccurrences(
            of: #"\*([^\s*](?:[^*\n]*?[^\s*])?)\*"#,
            with: "<i>$1</i>",
            options: .regularExpression
        )

        for (idx, anchor) in linkTokens.enumerated() {
            formatted = formatted.replacingOccurrences(of: "\u{E000}LINK\(idx)\u{E001}", with: anchor)
        }

        for (idx, code) in spans.enumerated() {
            formatted = formatted.replacingOccurrences(
                of: "\u{E000}CODE\(idx)\u{E001}",
                with: "<code>\(escapeHTML(code))</code>"
            )
        }

        return formatted
    }

    static func escapeHTML(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    // MARK: - Helpers

    private static func resolvedMeetingTitle(from raw: String) -> String {
        let singleLine = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return singleLine.isEmpty ? "Untitled Meeting" : singleLine
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func validatedHTTPURL(_ raw: String?) -> URL? {
        guard let trimmed = nonEmpty(raw),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    private static func startsWithHeading(_ markdown: String) -> Bool {
        guard let firstNonEmpty = markdown
            .components(separatedBy: .newlines)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { !$0.isEmpty }) else {
            return false
        }
        return parseATXHeading(firstNonEmpty) != nil
    }

    private static func parseATXHeading(_ line: String) -> (level: Int, title: String)? {
        guard let range = line.range(of: #"^(#{1,6})[ \t]+"#, options: .regularExpression) else {
            return nil
        }
        let level = line[range].prefix(while: { $0 == "#" }).count
        let title = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        return (level, title)
    }

    private static func parseCheckboxItem(_ line: String) -> (checked: Bool, body: String)? {
        if let range = line.range(of: #"^[-*+][ \t]+\[ \][ \t]+"#, options: .regularExpression) {
            return (false, String(line[range.upperBound...]))
        }
        if let range = line.range(of: #"^[-*+][ \t]+\[[xX]\][ \t]+"#, options: .regularExpression) {
            return (true, String(line[range.upperBound...]))
        }
        return nil
    }

    private static func parseUnorderedListItem(_ line: String) -> String? {
        guard let range = line.range(of: #"^[-*+•][ \t]+"#, options: .regularExpression) else {
            return nil
        }
        return String(line[range.upperBound...])
    }

    private static func parseOrderedListItem(_ line: String) -> String? {
        guard let range = line.range(of: #"^\d+[\.\)][ \t]+"#, options: .regularExpression) else {
            return nil
        }
        return String(line[range.upperBound...])
    }

    private static func formattedDate(_ date: Date, locale: Locale, timeZone: TimeZone) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        style.locale = locale
        style.timeZone = timeZone
        return date.formatted(style)
    }

    private static func formattedDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }
}
