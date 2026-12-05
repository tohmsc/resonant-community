import Foundation
import Observation
import SwiftData

/// Merges dictation history, memos, and achievement events into a unified chronological feed.
@MainActor
@Observable
final class FeedManager {

    private(set) var items: [FeedItem] = []
    private(set) var version = 0
    private(set) var isLoading = false
    private var dataStore: DataStore?

    // Day-grouped for the feed UI
    var grouped: [(date: Date, items: [FeedItem])] {
        let calendar = Calendar.current
        let dict = Dictionary(grouping: items) { item in
            calendar.startOfDay(for: item.date)
        }
        return dict.keys.sorted(by: >).map { date in
            (date: date, items: dict[date, default: []].sorted { $0.date > $1.date })
        }
    }

    func load(from store: DataStore) async {
        dataStore = store
        await reload()
    }

    func reload() async {
        guard let dataStore else {
            items = []
            bumpVersion()
            return
        }

        isLoading = true
        defer { isLoading = false }

        var result: [FeedItem] = []

        // Dictation entries
        var dictDescriptor = FetchDescriptor<DictationEntry>(
            sortBy: [SortDescriptor(\.date, order: .reverse)]
        )
        dictDescriptor.fetchLimit = 200
        let dictations = await dataStore.fetchInBackground(dictDescriptor)
        result += dictations.map(feedItem(from:))

        // Commands (fetched separately so 200+ recent dictations don't starve older commands)
        var cmdDescriptor = FetchDescriptor<DictationEntry>(
            predicate: #Predicate<DictationEntry> { $0.mode == "command" },
            sortBy: [SortDescriptor(\.date, order: .reverse)]
        )
        cmdDescriptor.fetchLimit = 1_000
        let seenDictationIDs = Set(dictations.map(\.id))
        let extraCommands = await dataStore.fetchInBackground(cmdDescriptor)
            .filter { !seenDictationIDs.contains($0.id) }
        result += extraCommands.map(feedItem(from:))

        // Memos (client filters by kind, so load full history up to the meeting cap)
        var memoDescriptor = FetchDescriptor<MemoEntry>(
            sortBy: [SortDescriptor(\.date, order: .reverse)]
        )
        memoDescriptor.fetchLimit = 5_000
        let memos = await dataStore.fetchInBackground(memoDescriptor)
        result += memos.map(feedItem(from:))

        // Meetings
        var meetingDescriptor = FetchDescriptor<MeetingEntry>(
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        // Meetings are few next to dictations, and the new UI filters folders,
        // people and the Meetings view on the client, so load all of them;
        // otherwise older imported meetings (Granola, Fireflies) never show.
        meetingDescriptor.fetchLimit = 5_000
        let meetings = await dataStore.fetchInBackground(meetingDescriptor)
            .filter { $0.activeJSONLPath == nil }
        result += meetings.map(feedItem(from:))

        items = result.sorted { $0.date > $1.date }
        bumpVersion()
    }

    func search(_ query: String) -> [FeedItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.text.lowercased().contains(q) ||
            ($0.appName?.lowercased().contains(q) ?? false) ||
            ($0.contextLabel?.lowercased().contains(q) ?? false) ||
            ($0.browserURL?.lowercased().contains(q) ?? false)
        }
    }

    /// Recovery reminders can point beyond the recent dictation window. Resolve
    /// those details without promoting an old transcript to "last dictation".
    func itemForDetail(id: UUID) -> FeedItem? {
        if let item = items.first(where: { $0.id == id }) {
            return item
        }
        guard let entry = dataStore?.dictationEntry(id: id) else { return nil }
        return feedItem(from: entry)
    }

    func record(_ entry: DictationEntry) {
        upsert(feedItem(from: entry))
    }

    func record(_ memo: MemoEntry) {
        upsert(feedItem(from: memo))
    }

    func record(_ meeting: MeetingEntry) {
        upsert(feedItem(from: meeting))
    }

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        bumpVersion()
    }

    func updateText(id: UUID, newText: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let old = items[index]
        let wordCount = newText.split(separator: " ").count
        var metadata = old.metadata
        metadata["wordCount"] = "\(wordCount)"
        items[index] = FeedItem(
            id: old.id,
            kind: old.kind,
            text: newText,
            date: old.date,
            appName: old.appName,
            bundleId: old.bundleId,
            contextLabel: old.contextLabel,
            windowTitle: old.windowTitle,
            browserURL: old.browserURL,
            audioPath: old.audioPath,
            metadata: metadata
        )
        bumpVersion()
    }

    func updateMeetingTitle(id: UUID, title: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let old = items[index]
        guard old.kind == .meeting else { return }

        var metadata = old.metadata
        metadata["title"] = title

        items[index] = FeedItem(
            id: old.id,
            kind: old.kind,
            text: title,
            date: old.date,
            appName: old.appName,
            bundleId: old.bundleId,
            contextLabel: old.contextLabel,
            windowTitle: old.windowTitle,
            browserURL: old.browserURL,
            audioPath: old.audioPath,
            metadata: metadata
        )
        bumpVersion()
    }

    func refreshMeeting(_ meeting: MeetingEntry) {
        guard let index = items.firstIndex(where: { $0.id == meeting.id }) else { return }
        items[index] = feedItem(from: meeting)
        bumpVersion()
    }

    func updateCommandOutput(id: UUID, replyText: String?, steps: [String]) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let old = items[index]
        guard old.kind == .command else { return }
        var metadata = old.metadata
        if let cleanReply = replyText?.nilIfEmpty {
            metadata["commandReply"] = cleanReply
        }
        let cleanSteps = steps.compactMap(\.nilIfEmpty)
        if !cleanSteps.isEmpty,
           let data = try? JSONEncoder().encode(cleanSteps),
           let json = String(data: data, encoding: .utf8) {
            metadata["commandStepsJSON"] = json
        }
        items[index] = FeedItem(
            id: old.id,
            kind: old.kind,
            text: old.text,
            date: old.date,
            appName: old.appName,
            bundleId: old.bundleId,
            contextLabel: old.contextLabel,
            windowTitle: old.windowTitle,
            browserURL: old.browserURL,
            audioPath: old.audioPath,
            metadata: metadata
        )
        bumpVersion()
    }

    func clearWorkspaceData() {
        items = []
        isLoading = false
        bumpVersion()
    }

    private func upsert(_ item: FeedItem) {
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index] = item
            bumpVersion()
            return
        }
        prepend(item)
    }

    private func prepend(_ item: FeedItem) {
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index] = item
            bumpVersion()
            return
        }
        items.insert(item, at: 0)
        bumpVersion()
    }

    private func bumpVersion() {
        version += 1
    }

    /// Resolves a relative audio path (under App Support/Resonant/) to a full URL.
    func resolveAudioURL(_ audioPath: String?) -> URL? {
        guard let audioPath, !audioPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if audioPath.hasPrefix("/") {
            let url = URL(fileURLWithPath: audioPath)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        let support = AppSupportPaths.resonantRoot()
        let url = support.appendingPathComponent(audioPath)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func feedItem(from entry: DictationEntry) -> FeedItem {
        let durationSeconds = max(Int(entry.duration.rounded()), 0)
        var metadata: [String: String] = [
            "wordCount": "\(entry.wordCount)",
            "duration": "\(durationSeconds)s",
            "durationSeconds": "\(durationSeconds)"
        ]
        if entry.dictationMode == .command, let folder = entry.windowTitle?.nilIfEmpty {
            metadata["folderPath"] = folder
        }
        if entry.dictationMode == .command,
           let rawContext = entry.focusedFieldContent?.nilIfEmpty,
           let data = rawContext.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let reply = (obj["commandReply"] as? String)?.nilIfEmpty {
                metadata["commandReply"] = reply
            }
            if let steps = obj["commandSteps"] as? [String] {
                let cleanSteps = steps.compactMap(\.nilIfEmpty)
                if !cleanSteps.isEmpty,
                   let stepsData = try? JSONEncoder().encode(cleanSteps),
                   let stepsJSON = String(data: stepsData, encoding: .utf8) {
                    metadata["commandStepsJSON"] = stepsJSON
                }
            }
        }
        return FeedItem(
            id: entry.id,
            kind: entry.dictationMode == .command ? .command : .dictation,
            text: entry.text,
            date: entry.date,
            appName: entry.appName.nilIfEmpty,
            bundleId: entry.bundleId.nilIfEmpty,
            contextLabel: contextLabel(for: entry),
            windowTitle: entry.windowTitle?.nilIfEmpty,
            browserURL: entry.browserURL?.nilIfEmpty,
            audioPath: entry.audioPath,
            metadata: metadata
        )
    }

    private func feedItem(from memo: MemoEntry) -> FeedItem {
        let durationSeconds = max(Int(memo.duration.rounded()), 0)
        return FeedItem(
            id: memo.id,
            kind: .memo,
            text: memo.text,
            date: memo.date,
            appName: nil,
            bundleId: nil,
            contextLabel: "Voice memo",
            windowTitle: nil,
            browserURL: nil,
            audioPath: memo.audioPath,
            metadata: [
                "duration": "\(durationSeconds)s",
                "durationSeconds": "\(durationSeconds)",
                "title": memo.displayTitle
            ]
        )
    }

    private func feedItem(from meeting: MeetingEntry) -> FeedItem {
        let durationSeconds = max(Int(meeting.durationSeconds.rounded()), 0)
        let rawNotes = [meeting.summary, meeting.enhancedNotes, meeting.userNotes, meeting.postMeetingNotes]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let notesPreview = rawNotes.map(Self.cleanNotesPreview) ?? ""
        let hasNotes = rawNotes != nil || !meeting.actionItems.isEmpty
        let hasTranscript = meeting.wordCount > 0 || meeting.markdownPath?.isEmpty == false || meeting.refinedTranscriptPath?.isEmpty == false

        return FeedItem(
            id: meeting.id,
            kind: .meeting,
            text: meeting.displayTitle,
            date: meeting.startedAt,
            appName: meeting.detectedApp,
            bundleId: nil,
            contextLabel: "Meeting",
            windowTitle: nil,
            browserURL: meeting.conferencingURL,
            audioPath: meeting.audioPath,
            metadata: [
                "duration": "\(durationSeconds)s",
                "durationSeconds": "\(durationSeconds)",
                "title": meeting.displayTitle,
                "wordCount": "\(meeting.wordCount)",
                // One per line; used for People, folders and suggestions.
                "attendeeNames": meeting.attendeeNames.joined(separator: "\n"),
                "attendeeEmails": meeting.attendeeEmails.joined(separator: "\n"),
                "folderID": meeting.folderID ?? "",
                "notesPreview": notesPreview,
                "hasNotes": hasNotes ? "1" : "0",
                "hasTranscript": hasTranscript ? "1" : "0",
                "calendarEventID": meeting.calendarEventID ?? "",
                "canContinue": (!meeting.isPrepEligible && meeting.needsRemoteTranscription != true && meeting.activeJSONLPath == nil) ? "1" : "0",
            ]
        )
    }

    private static func cleanNotesPreview(_ raw: String) -> String {
        for line in raw.components(separatedBy: .newlines) {
            var cleaned = line.trimmingCharacters(in: .whitespaces)
            if cleaned.isEmpty || cleaned.hasPrefix("#") || cleaned == "---" {
                continue
            }
            if cleaned.hasPrefix("- [ ] ") || cleaned.hasPrefix("- [x] ") || cleaned.hasPrefix("- [X] ") {
                cleaned = String(cleaned.dropFirst(6))
            } else if cleaned.hasPrefix("- ") || cleaned.hasPrefix("* ") || cleaned.hasPrefix("• ") {
                cleaned = String(cleaned.dropFirst(2))
            }
            cleaned = cleaned.replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .replacingOccurrences(of: "`", with: "")
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            if !cleaned.isEmpty {
                return cleaned.count > 180 ? String(cleaned.prefix(177)).trimmingCharacters(in: .whitespaces) + "…" : cleaned
            }
        }
        return ""
    }

    private func contextLabel(for entry: DictationEntry) -> String? {
        if let fileName = entry.codeFileName?.nilIfEmpty {
            return fileName
        }
        if let recipient = entry.slackRecipient?.nilIfEmpty {
            return recipient
        }
        if let browserURL = entry.browserURL?.nilIfEmpty,
           let host = URL(string: browserURL)?.host?.nilIfEmpty {
            return host
        }
        if let windowTitle = entry.windowTitle?.nilIfEmpty {
            return windowTitle
        }
        return entry.appName.nilIfEmpty ?? "Resonant"
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
