import AppKit
import Foundation

/// Builds clean, share-ready exports (Clean Notes Markdown, Slack mrkdwn, Plain Text, HTML, and RTF)
/// from meeting notes, enhanced synthesis, action items, bookmarks, and optional transcripts.
enum MeetingRichExportBuilder {

    struct Payload: Sendable {
        let title: String
        let startedAt: Date
        let durationSeconds: TimeInterval
        let attendees: [String]
        let organizerName: String?
        let enhancedNotes: String?
        let humanNotes: String?
        let postMeetingNotes: String?
        let actionItems: [MeetingActionItem]
        let bookmarks: [MeetingBookmark]
        let screenScenes: [MeetingScreenScene]
        let transcript: String?
        let speakerAliases: MeetingSpeakerAliasMap

        init(
            title: String,
            startedAt: Date,
            durationSeconds: TimeInterval,
            attendees: [String] = [],
            organizerName: String? = nil,
            enhancedNotes: String? = nil,
            humanNotes: String? = nil,
            postMeetingNotes: String? = nil,
            actionItems: [MeetingActionItem] = [],
            bookmarks: [MeetingBookmark] = [],
            screenScenes: [MeetingScreenScene] = [],
            transcript: String? = nil,
            speakerAliases: MeetingSpeakerAliasMap = [:]
        ) {
            self.title = title
            self.startedAt = startedAt
            self.durationSeconds = durationSeconds
            self.attendees = attendees
            self.organizerName = organizerName
            self.enhancedNotes = enhancedNotes
            self.humanNotes = humanNotes
            self.postMeetingNotes = postMeetingNotes
            self.actionItems = actionItems
            self.bookmarks = bookmarks
            self.screenScenes = screenScenes
            self.transcript = transcript
            self.speakerAliases = speakerAliases
        }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    /// Share-ready clean markdown ideal for pasting into Notion, Linear, Obsidian, or Docs.
    static func cleanNotesMarkdown(_ payload: Payload, includeTranscript: Bool = false) -> String {
        var sections: [String] = []
        sections.append("# \(payload.title)")

        var metaParts: [String] = [dateFormatter.string(from: payload.startedAt)]
        if payload.durationSeconds >= 1 {
            metaParts.append(formattedDuration(payload.durationSeconds))
        }
        if let org = payload.organizerName?.trimmingCharacters(in: .whitespacesAndNewlines), !org.isEmpty {
            metaParts.append("Host: \(org)")
        }
        if !payload.attendees.isEmpty {
            metaParts.append("Attendees: \(payload.attendees.prefix(8).joined(separator: ", "))")
        }
        sections.append("*\(metaParts.joined(separator: " · "))*")

        if let enhanced = payload.enhancedNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !enhanced.isEmpty {
            sections.append(enhanced)
        } else if let human = payload.humanNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !human.isEmpty {
            sections.append("## Notes\n\n\(human)")
        }

        if !payload.actionItems.isEmpty && !MeetingMarkdownExporter.containsChecklistItems(payload.enhancedNotes) {
            let itemsList = payload.actionItems.map { item in
                let box = item.isCompleted ? "[x]" : "[ ]"
                var tags: [String] = []
                if let owner = item.owner { tags.append(owner) }
                if let due = item.dueDate { tags.append(due) }
                let meta = tags.isEmpty ? "" : " *(\(tags.joined(separator: " · ")))*"
                return "- \(box) \(item.text)\(meta)"
            }.joined(separator: "\n")
            sections.append("## Action Items\n\n\(itemsList)")
        }

        if let post = payload.postMeetingNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !post.isEmpty {
            sections.append("## Follow-Up Notes\n\n\(post)")
        }

        if !payload.bookmarks.isEmpty && !MeetingMarkdownExporter.containsBookmarkedMomentsHeading(payload.enhancedNotes) {
            let marks = payload.bookmarks.map { "- [\($0.formattedTimestamp)] \($0.label)" }.joined(separator: "\n")
            sections.append("## Key Moments\n\n\(marks)")
        }

        if !payload.screenScenes.isEmpty {
            let body = MeetingScreenContextAnalyzer.formatSharedScreensMarkdown(payload.screenScenes)
            if !body.isEmpty {
                sections.append("## Shared Screens\n\n\(body)")
            }
        }

        if includeTranscript,
           let transcript = payload.transcript?.trimmingCharacters(in: .whitespacesAndNewlines),
           !transcript.isEmpty {
            sections.append("## Transcript\n\n\(transcript)")
        }

        return sections.joined(separator: "\n\n") + "\n"
    }

    /// Slack `mrkdwn` formatting (*bold*, _italic_, clean bullets).
    static func slackFormatted(_ payload: Payload) -> String {
        let md = cleanNotesMarkdown(payload, includeTranscript: false)
        let lines = md.components(separatedBy: .newlines).map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let heading = parsedATXHeading(from: trimmed) {
                return "*\(heading.title)*"
            }
            if let listItem = parsedHTMLListItem(from: trimmed) {
                switch listItem.isChecked {
                case .some(false): return "☐ \(listItem.body)"
                case .some(true): return "☑ \(listItem.body)"
                case .none: return "• \(listItem.body)"
                }
            }
            return convertDoubleAsterisksToSlackBold(line)
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func plainText(_ payload: Payload, includeTranscript: Bool = false) -> String {
        let md = cleanNotesMarkdown(payload, includeTranscript: includeTranscript)
        return stripMarkdownForPlainText(md)
    }

    static func stripMarkdownForPlainText(_ markdown: String) -> String {
        var outputLines: [String] = []
        for chunk in splitInlineCodeChunks(in: markdown) {
            switch chunk {
            case .blank:
                outputLines.append("")
            case .text(let textChunk):
                let codeExtraction = extractInlineCodeSpans(in: textChunk)
                for rawLine in codeExtraction.masked.components(separatedBy: .newlines) {
                    var line = rawLine.replacingOccurrences(
                        of: #"^\s{0,3}#{1,6}\s+"#,
                        with: "",
                        options: .regularExpression
                    )
                    line = line.replacingOccurrences(
                        of: #"^(\s*)[-*+][ \t]+"#,
                        with: "$1- ",
                        options: .regularExpression
                    )
                    line = replaceMarkdownLinksForPlainText(in: line)
                    line = line.replacingOccurrences(
                        of: #"\*\*\*([^\s*](?:[^*\n]*?[^\s*])?)\*\*\*"#,
                        with: "$1",
                        options: .regularExpression
                    )
                    line = line.replacingOccurrences(
                        of: #"\*\*([^\s*](?:[^*\n]*?[^\s*])?)\*\*"#,
                        with: "$1",
                        options: .regularExpression
                    )
                    line = line.replacingOccurrences(
                        of: #"__([^\s_](?:[^_\n]*?[^\s_])?)__"#,
                        with: "$1",
                        options: .regularExpression
                    )
                    line = line.replacingOccurrences(
                        of: #"\*([^\s*](?:[^*\n]*?[^\s*])?)\*"#,
                        with: "$1",
                        options: .regularExpression
                    )
                    line = line.replacingOccurrences(
                        of: #"(?<![\p{L}\p{N}_])_([^\s_](?:[^_\n]*?[^\s_])?)_(?![\p{L}\p{N}_])"#,
                        with: "$1",
                        options: .regularExpression
                    )
                    outputLines.append(
                        restoreInlineCodeSpans(in: line, spans: codeExtraction.spans, wrapInCodeTag: false)
                    )
                }
            }
        }
        return outputLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func htmlDocument(_ payload: Payload, includeTranscript: Bool = false) -> String {
        let md = cleanNotesMarkdown(payload, includeTranscript: includeTranscript)
        var bodyParts: [String] = []
        var inList = false

        func closeListIfNeeded() {
            if inList {
                bodyParts.append("</ul>")
                inList = false
            }
        }

        for chunk in splitInlineCodeChunks(in: md) {
            switch chunk {
            case .blank:
                closeListIfNeeded()
            case .text(let textChunk):
                let codeExtraction = extractInlineCodeSpans(in: textChunk)
                let spans = codeExtraction.spans
                for rawLine in codeExtraction.masked.components(separatedBy: .newlines) {
                    let line = rawLine.trimmingCharacters(in: .whitespaces)
                    if line.isEmpty {
                        closeListIfNeeded()
                        continue
                    }
                    if let heading = parsedATXHeading(from: line) {
                        closeListIfNeeded()
                        bodyParts.append("<h\(heading.level)>\(inlineHTML(heading.title, spans: spans))</h\(heading.level)>")
                    } else if let listItem = parsedHTMLListItem(from: line) {
                        if !inList { bodyParts.append("<ul>"); inList = true }
                        let checkboxPrefix = listItem.isChecked.map { $0 ? "&#9745; " : "&#9744; " } ?? ""
                        bodyParts.append("<li>\(checkboxPrefix)\(inlineHTML(listItem.body, spans: spans))</li>")
                    } else {
                        closeListIfNeeded()
                        bodyParts.append("<p>\(inlineHTML(line, spans: spans))</p>")
                    }
                }
            }
        }
        closeListIfNeeded()

        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8" />
        <style>
        body { font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif; line-height: 1.5; color: #1d1d1f; max-width: 740px; }
        h1 { font-size: 20px; margin-bottom: 4px; }
        h2 { font-size: 15px; margin-top: 18px; margin-bottom: 6px; color: #2c2c2e; }
        ul { margin-top: 4px; padding-left: 20px; }
        li { margin-bottom: 4px; }
        </style>
        </head>
        <body>
        \(bodyParts.joined(separator: "\n"))
        </body>
        </html>
        """
    }

    static func rtfData(_ payload: Payload, includeTranscript: Bool = false) -> Data? {
        let html = htmlDocument(payload, includeTranscript: includeTranscript)
        guard let data = html.data(using: .utf8),
              let attributed = try? NSAttributedString(
                  data: data,
                  options: [
                      .documentType: NSAttributedString.DocumentType.html,
                      .characterEncoding: String.Encoding.utf8.rawValue,
                  ],
                  documentAttributes: nil
              ) else {
            return nil
        }
        return try? attributed.data(
            from: NSRange(location: 0, length: attributed.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )
    }

    @MainActor
    static func copyRichNotesToPasteboard(_ payload: Payload, includeTranscript: Bool = false) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(cleanNotesMarkdown(payload, includeTranscript: includeTranscript), forType: .string)
        if let rtf = rtfData(payload, includeTranscript: includeTranscript) {
            item.setData(rtf, forType: .rtf)
        }
        if let htmlData = htmlDocument(payload, includeTranscript: includeTranscript).data(using: .utf8) {
            item.setData(htmlData, forType: .html)
        }
        pasteboard.writeObjects([item])
    }

    // MARK: - Helpers

    private static func convertDoubleAsterisksToSlackBold(_ text: String) -> String {
        text.replacingOccurrences(of: "**", with: "*")
    }

    private static func replaceMarkdownLinksForPlainText(in text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\(([^)\s]+)\)"#) else {
            return text
        }
        var result = text
        let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
        for match in matches.reversed() {
            guard match.numberOfRanges >= 3,
                  let fullRange = Range(match.range(at: 0), in: result),
                  let labelRange = Range(match.range(at: 1), in: result),
                  let urlRange = Range(match.range(at: 2), in: result) else {
                continue
            }
            let label = String(result[labelRange])
            let url = String(result[urlRange])
            let replacement = (label == url || url.isEmpty) ? label : "\(label) (\(url))"
            result.replaceSubrange(fullRange, with: replacement)
        }
        return result
    }

    private enum InlineCodeChunk {
        case blank
        case text(String)
    }

    private static func parsedATXHeading(from line: String) -> (level: Int, title: String)? {
        guard let range = line.range(of: #"^(#{1,6})[ \t]+"#, options: .regularExpression) else {
            return nil
        }
        let level = line[range].prefix(while: { $0 == "#" }).count
        return (level, String(line[range.upperBound...]))
    }

    private static func parsedHTMLListItem(from line: String) -> (isChecked: Bool?, body: String)? {
        if let range = line.range(of: #"^[-*+][ \t]+\[ \][ \t]+"#, options: .regularExpression) {
            return (false, String(line[range.upperBound...]))
        }
        if let range = line.range(of: #"^[-*+][ \t]+\[[xX]\][ \t]+"#, options: .regularExpression) {
            return (true, String(line[range.upperBound...]))
        }
        if let range = line.range(of: #"^[-*+][ \t]+"#, options: .regularExpression) {
            return (nil, String(line[range.upperBound...]))
        }
        return nil
    }

    private static func isListStartLine(_ trimmed: String) -> Bool {
        trimmed.range(
            of: #"^(?:[-*+•][ \t]+(?:\[[ xX]\][ \t]+)?|\d+[\.\)][ \t]+)"#,
            options: .regularExpression
        ) != nil
    }

    private static func isATXHeadingLine(_ trimmed: String) -> Bool {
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

    private static func splitInlineCodeChunks(in markdown: String) -> [InlineCodeChunk] {
        var chunks: [InlineCodeChunk] = []
        var currentLines: [String] = []

        func flushCurrent() {
            guard !currentLines.isEmpty else { return }
            chunks.append(.text(currentLines.joined(separator: "\n")))
            currentLines.removeAll(keepingCapacity: true)
        }

        for rawLine in markdown.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushCurrent()
                chunks.append(.blank)
            } else if isATXHeadingLine(trimmed) {
                flushCurrent()
                chunks.append(.text(rawLine))
            } else if isListStartLine(trimmed) {
                flushCurrent()
                currentLines.append(rawLine)
            } else {
                currentLines.append(rawLine)
            }
        }
        flushCurrent()
        return chunks
    }

    private static func extractInlineCodeSpans(in text: String) -> (masked: String, spans: [String]) {
        guard text.contains("`") else {
            return (text, [])
        }
        var masked = ""
        masked.reserveCapacity(text.count)
        var spans: [String] = []
        var index = text.startIndex

        while index < text.endIndex {
            if text[index] == "\\" {
                var runEnd = index
                while runEnd < text.endIndex, text[runEnd] == "\\" {
                    runEnd = text.index(after: runEnd)
                }
                if runEnd < text.endIndex, text[runEnd] == "`" {
                    let backslashCount = text.distance(from: index, to: runEnd)
                    if backslashCount >= 2 {
                        masked.append(String(repeating: "\\", count: backslashCount / 2))
                    }
                    if backslashCount % 2 == 1 {
                        masked.append("`")
                        index = text.index(after: runEnd)
                    } else {
                        index = runEnd
                    }
                    continue
                }
                masked.append(contentsOf: text[index..<runEnd])
                index = runEnd
                continue
            }

            guard text[index] == "`" else {
                masked.append(text[index])
                index = text.index(after: index)
                continue
            }

            var openEnd = index
            while openEnd < text.endIndex, text[openEnd] == "`" {
                openEnd = text.index(after: openEnd)
            }
            let delimiterCount = text.distance(from: index, to: openEnd)

            var cursor = openEnd
            var closingRange: Range<String.Index>?
            while cursor < text.endIndex {
                guard text[cursor] == "`" else {
                    cursor = text.index(after: cursor)
                    continue
                }
                var closeEnd = cursor
                while closeEnd < text.endIndex, text[closeEnd] == "`" {
                    closeEnd = text.index(after: closeEnd)
                }
                if text.distance(from: cursor, to: closeEnd) == delimiterCount {
                    closingRange = cursor..<closeEnd
                    break
                }
                cursor = closeEnd
            }

            if let closingRange {
                var code = String(text[openEnd..<closingRange.lowerBound])
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                if code.count >= 2,
                   code.first == " ",
                   code.last == " ",
                   code.contains(where: { $0 != " " }) {
                    code = String(code.dropFirst().dropLast())
                }
                let spanIndex = spans.count
                spans.append(code)
                masked.append("\u{E000}CODE\(spanIndex)\u{E001}")
                index = closingRange.upperBound
            } else {
                masked.append(contentsOf: text[index..<openEnd])
                index = openEnd
            }
        }
        return (masked, spans)
    }

    private static func escapeHTML(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func restoreInlineCodeSpans(
        in text: String,
        spans: [String],
        wrapInCodeTag: Bool
    ) -> String {
        guard !spans.isEmpty else { return text }
        var output = text
        for (idx, code) in spans.enumerated() {
            let replacement = wrapInCodeTag ? "<code>\(escapeHTML(code))</code>" : code
            output = output.replacingOccurrences(of: "\u{E000}CODE\(idx)\u{E001}", with: replacement)
        }
        return output
    }

    private static func inlineHTML(_ maskedRaw: String, spans: [String]) -> String {
        var formatted = escapeHTML(maskedRaw)
        // Convert **bold** inline segments cleanly.
        while let start = formatted.range(of: "**"),
              let end = formatted.range(of: "**", range: start.upperBound..<formatted.endIndex) {
            let content = String(formatted[start.upperBound..<end.lowerBound])
            formatted.replaceSubrange(start.lowerBound..<end.upperBound, with: "<strong>\(content)</strong>")
        }
        formatted = formatted.replacingOccurrences(
            of: #"\*([^\s*](?:[^*\n]*?[^\s*])?)\*"#,
            with: "<em>$1</em>",
            options: .regularExpression
        )
        return restoreInlineCodeSpans(in: formatted, spans: spans, wrapInCodeTag: true)
    }

    private static func formattedDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        if total < 60 { return "\(total)s" }
        let h = total / 3600
        let m = (total % 3600) / 60
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }
}
