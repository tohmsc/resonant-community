import AppKit
import Foundation
import SwiftData

/// The meeting page in the web UI: notes, transcript, people, when and where,
/// and a way back to the event in your calendar.
extension WebUIBridge {

    struct MeetingDetail: Encodable, Equatable {
        let id: String
        let title: String
        let startedAt: String
        let endedAt: String?
        let scheduledStart: String?
        let scheduledEnd: String?
        let durationSeconds: Int
        let wordCount: Int
        /// The app it was recorded from (Zoom, Google Meet, …).
        let appName: String?
        let conferencingURL: String?
        let organizer: String?
        let people: [MeetingPerson]
        let calendarName: String?
        /// Where the event says it was: a room or an address.
        var location: String? = nil
        /// The calendar account (Google, iCloud, Exchange).
        var calendarAccount: String? = nil
        var isRecurring: Bool = false
        /// The event can be opened in macOS Calendar / Google Calendar.
        var canOpenInCalendar: Bool = false
        var canOpenInGoogle: Bool = false
        let summary: String?
        let enhancedNotes: String?
        let userNotes: String?
        let postMeetingNotes: String?
        let actionItems: [ActionItem]
        let bookmarks: [Bookmark]
        /// The transcript markdown ("**Speaker** (m:ss)\ntext" blocks).
        let transcript: String?
        let hasRefinedTranscript: Bool
        let hasAudio: Bool
        let folderId: String?
    }

    struct ActionItem: Encodable, Equatable {
        let text: String
        let owner: String?
        let due: String?
        let done: Bool
        let seconds: Double?
    }

    struct Bookmark: Encodable, Equatable {
        let label: String
        let seconds: Double
    }

    /// Everything the page needs from one saved meeting, read off the main thread.
    private struct MeetingRow: Sendable {
        let id: UUID
        let title: String
        let startedAt: Date
        let endedAt: Date?
        let scheduledStartAt: Date?
        let scheduledEndAt: Date?
        let durationSeconds: Double
        let wordCount: Int
        let detectedApp: String?
        let conferencingURL: String?
        let organizerName: String?
        let attendeeNames: [String]
        let attendeeEmails: [String]
        let calendarName: String?
        let calendarEventID: String?
        let summary: String?
        let enhancedNotes: String?
        let userNotes: String?
        let postMeetingNotes: String?
        let actionItems: [MeetingActionItem]
        let bookmarks: [MeetingBookmark]
        let markdownPath: String?
        let refinedTranscriptPath: String?
        let audioPath: String?
        let folderID: String?
        let isActive: Bool
    }

    private struct MeetingParams: Decodable {
        var id: String?
        var target: String?
    }

    /// The meeting a request names, as a UUID; nil when missing or malformed.
    private func meetingID(in params: [String: Any]) throws -> UUID? {
        let p = try BridgeParams.decode(MeetingParams.self, from: params)
        return p.id.flatMap(UUID.init(uuidString:))
    }

    private func meetingRow(id: UUID) async throws -> MeetingRow? {
        let appState = try requireAppState()
        let descriptor = FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == id })
        let rows = await appState.dataStore.fetchMappedInBackground(descriptor) { e in
            MeetingRow(
                id: e.id, title: e.displayTitle, startedAt: e.startedAt, endedAt: e.endedAt,
                scheduledStartAt: e.scheduledStartAt, scheduledEndAt: e.scheduledEndAt,
                durationSeconds: e.durationSeconds, wordCount: e.wordCount,
                detectedApp: e.detectedApp, conferencingURL: e.conferencingURL,
                organizerName: e.organizerName, attendeeNames: e.attendeeNames, attendeeEmails: e.attendeeEmails,
                calendarName: e.calendarName, calendarEventID: e.calendarEventID,
                summary: e.summary, enhancedNotes: e.enhancedNotes, userNotes: e.userNotes,
                postMeetingNotes: e.postMeetingNotes, actionItems: e.actionItems, bookmarks: e.bookmarks,
                markdownPath: e.markdownPath, refinedTranscriptPath: e.refinedTranscriptPath,
                audioPath: e.audioPath, folderID: e.folderID, isActive: e.activeJSONLPath != nil
            )
        }
        return rows.first { !$0.isActive } ?? rows.first
    }

    func meetingDetail(params: [String: Any]) async throws -> MeetingDetail {
        guard let id = try meetingID(in: params) else {
            throw BridgeError(errorDescription: "meetings.detail needs an id")
        }
        guard let row = try await meetingRow(id: id) else {
            throw BridgeError(errorDescription: "This meeting isn't in your library anymore.")
        }
        let transcriptPath = row.refinedTranscriptPath ?? row.markdownPath
        let markdownPath = row.markdownPath
        let (transcript, markdown) = await Task.detached(priority: .userInitiated) { () -> (String?, String?) in
            (WorkspaceQueryEngine.loadMeetingTranscript(markdownPath: transcriptPath), Self.readMeetingFile(markdownPath))
        }.value
        // Imported meetings (Fireflies) keep their action items only in the
        // file's "Action Items" section.
        let actionItems = row.actionItems.isEmpty
            ? markdown.map(Self.actionItems(fromMarkdown:)) ?? []
            : row.actionItems.map {
                ActionItem(text: $0.text, owner: Self.nonEmpty($0.owner), due: Self.nonEmpty($0.dueDate), done: $0.isCompleted, seconds: $0.sourceTimestamp)
            }
        let iso = ISO8601DateFormatter()
        var detail = MeetingDetail(
            id: row.id.uuidString,
            title: row.title,
            startedAt: iso.string(from: row.startedAt),
            endedAt: row.endedAt.map { iso.string(from: $0) },
            scheduledStart: row.scheduledStartAt.map { iso.string(from: $0) },
            scheduledEnd: row.scheduledEndAt.map { iso.string(from: $0) },
            durationSeconds: max(0, Int(row.durationSeconds.rounded())),
            wordCount: row.wordCount,
            appName: Self.nonEmpty(row.detectedApp),
            conferencingURL: Self.validatedMeetingURL(row.conferencingURL)?.absoluteString,
            organizer: Self.nonEmpty(row.organizerName),
            people: MeetingPerson.pair(names: row.attendeeNames, emails: row.attendeeEmails),
            calendarName: Self.nonEmpty(row.calendarName),
            summary: Self.nonEmpty(row.summary),
            enhancedNotes: Self.nonEmpty(row.enhancedNotes),
            userNotes: Self.nonEmpty(row.userNotes),
            postMeetingNotes: Self.nonEmpty(row.postMeetingNotes),
            actionItems: actionItems,
            bookmarks: row.bookmarks.map { Bookmark(label: $0.label, seconds: $0.timestampSeconds) },
            transcript: transcript,
            hasRefinedTranscript: Self.nonEmpty(row.refinedTranscriptPath) != nil,
            hasAudio: Self.nonEmpty(row.audioPath) != nil,
            folderId: Self.nonEmpty(row.folderID)
        )
        if let eventID = Self.nonEmpty(row.calendarEventID),
           let event = await MeetingCalendarEventDetails.lookup(eventIdentifier: eventID, near: row.scheduledStartAt ?? row.startedAt) {
            detail.location = Self.nonEmpty(event.location)
            detail.calendarAccount = Self.nonEmpty(event.accountTitle)
            detail.isRecurring = event.isRecurring
            detail.canOpenInCalendar = event.calendarAppURL != nil
            detail.canOpenInGoogle = event.googleCalendarURL != nil
        }
        return detail
    }

    nonisolated static func readMeetingFile(_ path: String?) -> String? {
        guard let path = nonEmpty(path) else { return nil }
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : AppSupportPaths.resonantRoot().appendingPathComponent(path)
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// Items under a markdown "Action Items" heading. A line that is only
    /// "**Name**" sets the owner for the lines after it (Fireflies' format);
    /// a trailing "(m:ss)" becomes the item's time.
    nonisolated static func actionItems(fromMarkdown markdown: String) -> [ActionItem] {
        let lines = markdown.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: {
            let t = $0.trimmingCharacters(in: .whitespaces).lowercased()
            return t.hasPrefix("#") && t.trimmingCharacters(in: CharacterSet(charactersIn: "# ")) == "action items"
        }) else { return [] }
        var items: [ActionItem] = []
        var owner: String?
        for raw in lines[(start + 1)...] {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") { break }
            if line.isEmpty { continue }
            if line.hasPrefix("**"), line.hasSuffix("**"), line.count > 4 {
                owner = String(line.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
                continue
            }
            var done = false
            if let m = line.range(of: #"^[-*+]\s+\[([ xX])\]\s+"#, options: .regularExpression) {
                done = !line[m].contains("[ ]")
                line = String(line[m.upperBound...])
            } else if let m = line.range(of: #"^(?:[-*+•]|\d+[.)])\s+"#, options: .regularExpression) {
                line = String(line[m.upperBound...])
            }
            var seconds: Double?
            if let m = line.range(of: #"\s*\((\d+):(\d{2})\)\s*$"#, options: .regularExpression) {
                let parts = line[m].trimmingCharacters(in: CharacterSet(charactersIn: " ()")).split(separator: ":")
                if parts.count == 2, let mm = Double(parts[0]), let ss = Double(parts[1]) { seconds = mm * 60 + ss }
                line = String(line[..<m.lowerBound])
            }
            guard let text = nonEmpty(line) else { continue }
            items.append(ActionItem(text: text, owner: owner, due: nil, done: done, seconds: seconds))
        }
        return items
    }

    /// Opens the meeting's event in macOS Calendar (`target: "calendar"`) or
    /// Google Calendar (`"google"`). Without an event, Calendar opens on the day.
    func openMeetingInCalendar(params: [String: Any]) async throws -> OK {
        guard let id = try meetingID(in: params),
              let row = try await meetingRow(id: id) else {
            throw BridgeError(errorDescription: "This meeting isn't in your library anymore.")
        }
        let target = try BridgeParams.decode(MeetingParams.self, from: params).target ?? "calendar"
        let when = row.scheduledStartAt ?? row.startedAt
        var url: URL?
        if let eventID = Self.nonEmpty(row.calendarEventID),
           let event = await MeetingCalendarEventDetails.lookup(eventIdentifier: eventID, near: when) {
            url = target == "google" ? event.googleCalendarURL : event.calendarAppURL
        }
        if url == nil, target == "calendar" {
            // No event (recorded ad hoc, or deleted from the calendar): open Calendar.
            return OK(ok: NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Calendar.app")))
        }
        guard let url else { throw BridgeError(errorDescription: "This meeting isn't in your calendar.") }
        return OK(ok: NSWorkspace.shared.open(url))
    }

    /// Opens the meeting's markdown file (transcript, notes) in Finder.
    func revealMeetingFile(params: [String: Any]) async throws -> OK {
        guard let id = try meetingID(in: params),
              let row = try await meetingRow(id: id),
              let path = Self.nonEmpty(row.refinedTranscriptPath ?? row.markdownPath) else {
            throw BridgeError(errorDescription: "This meeting has no transcript file.")
        }
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : AppSupportPaths.resonantRoot().appendingPathComponent(path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
        return OK(ok: true)
    }

    /// Plays the meeting's saved audio in the default player.
    func openMeetingAudio(params: [String: Any]) async throws -> OK {
        guard let id = try meetingID(in: params),
              let row = try await meetingRow(id: id),
              let path = Self.nonEmpty(row.audioPath) else {
            throw BridgeError(errorDescription: "No audio was saved for this meeting.")
        }
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path)
            : AppSupportPaths.resonantRoot().appendingPathComponent("audio").appendingPathComponent(path)
        let exists = FileManager.default.fileExists(atPath: url.path)
        let fallback = AppSupportPaths.resonantRoot().appendingPathComponent(path)
        return OK(ok: NSWorkspace.shared.open(exists ? url : fallback))
    }
}
