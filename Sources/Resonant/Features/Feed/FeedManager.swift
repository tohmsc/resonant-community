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
    private var cachedGrouped: (version: Int, dayStart: Date, timeZoneID: String, groups: [(date: Date, items: [FeedItem])])?
    private var searchTextByID: [UUID: String] = [:]

    // Day-grouped for the feed UI
    var grouped: [(date: Date, items: [FeedItem])] {
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: Date())
        let tzID = TimeZone.current.identifier
        if let cached = cachedGrouped,
           cached.version == version,
           cached.dayStart == todayStart,
           cached.timeZoneID == tzID {
            return cached.groups
        }
        let dict = Dictionary(grouping: items) { item in
            calendar.startOfDay(for: item.date)
        }
        let groups = dict.keys.sorted(by: >).map { date in
            (date: date, items: dict[date, default: []].sorted { $0.date > $1.date })
        }
        cachedGrouped = (version: version, dayStart: todayStart, timeZoneID: tzID, groups: groups)
        return groups
    }

    func load(from store: DataStore) async {
        dataStore = store
        await reload()
    }

    func reload() async {
        guard let dataStore else {
            items = []
            searchTextByID = [:]
            bumpVersion()
            return
        }

        isLoading = true
        defer { isLoading = false }

        var dictDescriptor = FetchDescriptor<DictationEntry>(
            sortBy: [SortDescriptor(\.date, order: .reverse)]
        )
        dictDescriptor.fetchLimit = 200

        var cmdDescriptor = FetchDescriptor<DictationEntry>(
            predicate: #Predicate<DictationEntry> { $0.mode == "command" },
            sortBy: [SortDescriptor(\.date, order: .reverse)]
        )
        cmdDescriptor.fetchLimit = 1_000

        var memoDescriptor = FetchDescriptor<MemoEntry>(
            sortBy: [SortDescriptor(\.date, order: .reverse)]
        )
        memoDescriptor.fetchLimit = 5_000

        var meetingDescriptor = FetchDescriptor<MeetingEntry>(
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        // Meetings are few next to dictations, and the new UI filters folders,
        // people and the Meetings view on the client, so load all of them;
        // otherwise older imported meetings (Granola, Fireflies) never show.
        meetingDescriptor.fetchLimit = 5_000

        async let dictationsTask = dataStore.fetchMappedInBackground(dictDescriptor) {
            Self.feedItem(from: $0)
        }
        async let commandsTask = dataStore.fetchMappedInBackground(cmdDescriptor) {
            Self.feedItem(from: $0)
        }
        async let memosTask = dataStore.fetchMappedInBackground(memoDescriptor) {
            Self.feedItem(from: $0)
        }
        async let meetingsTask = dataStore.fetchMappedInBackground(meetingDescriptor) { entry -> FeedItem? in
            entry.activeJSONLPath == nil ? Self.feedItem(from: entry) : nil
        }

        let (dictationItems, commandItems, memoItems, meetingItems) = await (
            dictationsTask,
            commandsTask,
            memosTask,
            meetingsTask
        )

        var result: [FeedItem] = []
        result.reserveCapacity(dictationItems.count + commandItems.count + memoItems.count + meetingItems.count)
        result.append(contentsOf: dictationItems)

        let seenDictationIDs = Set(dictationItems.map(\.id))
        for item in commandItems where !seenDictationIDs.contains(item.id) {
            result.append(item)
        }
        result.append(contentsOf: memoItems)
        for case let meeting? in meetingItems {
            result.append(meeting)
        }

        let sorted = result.sorted { $0.date > $1.date }
        items = sorted
        rebuildSearchIndex(for: sorted)
        bumpVersion()
    }

    func search(_ query: String) -> [FeedItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter { item in
            if let indexed = searchTextByID[item.id] {
                return indexed.contains(q)
            }
            return Self.makeSearchText(for: item).contains(q)
        }
    }

    /// Recovery reminders can point beyond the recent dictation window. Resolve
    /// those details without promoting an old transcript to "last dictation".
    func itemForDetail(id: UUID) -> FeedItem? {
        if let item = items.first(where: { $0.id == id }) {
            return item
        }
        guard let entry = dataStore?.dictationEntry(id: id) else { return nil }
        return Self.feedItem(from: entry)
    }

    func record(_ entry: DictationEntry) {
        upsert(Self.feedItem(from: entry))
    }

    func record(_ memo: MemoEntry) {
        upsert(Self.feedItem(from: memo))
    }

    func record(_ meeting: MeetingEntry) {
        upsert(Self.feedItem(from: meeting))
    }

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        searchTextByID.removeValue(forKey: id)
        bumpVersion()
    }

    func updateText(id: UUID, newText: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let old = items[index]
        let wordCount = newText.split(separator: " ").count
        var metadata = old.metadata
        metadata["wordCount"] = "\(wordCount)"
        let updated = FeedItem(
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
        items[index] = updated
        searchTextByID[updated.id] = Self.makeSearchText(for: updated)
        bumpVersion()
    }

    func updateMeetingTitle(id: UUID, title: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let old = items[index]
        guard old.kind == .meeting else { return }

        var metadata = old.metadata
        metadata["title"] = title

        let updated = FeedItem(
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
        items[index] = updated
        searchTextByID[updated.id] = Self.makeSearchText(for: updated)
        bumpVersion()
    }

    func refreshMeeting(_ meeting: MeetingEntry) {
        guard let index = items.firstIndex(where: { $0.id == meeting.id }) else { return }
        let updated = Self.feedItem(from: meeting)
        items[index] = updated
        searchTextByID[updated.id] = Self.makeSearchText(for: updated)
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
        searchTextByID = [:]
        isLoading = false
        bumpVersion()
    }

    private func upsert(_ item: FeedItem) {
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index] = item
            searchTextByID[item.id] = Self.makeSearchText(for: item)
            bumpVersion()
            return
        }
        prepend(item)
    }

    private func prepend(_ item: FeedItem) {
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index] = item
            searchTextByID[item.id] = Self.makeSearchText(for: item)
            bumpVersion()
            return
        }
        items.insert(item, at: 0)
        searchTextByID[item.id] = Self.makeSearchText(for: item)
        bumpVersion()
    }

    private func bumpVersion() {
        cachedGrouped = nil
        version += 1
    }

    private func rebuildSearchIndex(for items: [FeedItem]) {
        var map: [UUID: String] = [:]
        map.reserveCapacity(items.count)
        for item in items {
            map[item.id] = Self.makeSearchText(for: item)
        }
        searchTextByID = map
    }

    nonisolated private static func makeSearchText(for item: FeedItem) -> String {
        [item.text, item.appName, item.contextLabel, item.browserURL]
            .compactMap { $0?.lowercased() }
            .joined(separator: "\n")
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

    nonisolated private static func feedItem(from entry: DictationEntry) -> FeedItem {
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

    nonisolated private static func feedItem(from memo: MemoEntry) -> FeedItem {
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

    nonisolated private static func feedItem(from meeting: MeetingEntry) -> FeedItem {
        let durationSeconds = max(Int(meeting.durationSeconds.rounded()), 0)
        let notesPreview = MeetingSummaryGist.feedPreview(
            summary: meeting.summary,
            enhancedNotes: meeting.enhancedNotes,
            userNotes: meeting.userNotes,
            postMeetingNotes: meeting.postMeetingNotes,
            title: meeting.displayTitle
        )
        let hasBodyNotes = [meeting.enhancedNotes, meeting.userNotes, meeting.postMeetingNotes]
            .contains { !($0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
        let hasNotes = !notesPreview.isEmpty || hasBodyNotes || !meeting.actionItems.isEmpty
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

    nonisolated private static func contextLabel(for entry: DictationEntry) -> String? {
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
