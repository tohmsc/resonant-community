import AppKit
import Foundation
import SwiftData

/// Home: the feed snapshot, copying and deleting items, quick settings,
/// app icons, imports, and the app/window actions the page calls.
extension WebUIBridge {

    // MARK: Payloads

    struct OK: Encodable { let ok: Bool }

    struct Item: Encodable, Equatable {
        let id: String
        let kind: String
        let title: String
        let text: String
        let date: String
        let appName: String?
        let bundleId: String?
        let url: String?
        let durationSeconds: Int?
        let wordCount: Int?
        var people: [MeetingPerson] = []
        var folderIds: [String] = []
        var tags: [String] = []
        var suggestions: [OrganizationSuggester.Suggestion] = []
    }

    struct Counts: Encodable, Equatable {
        let dictation: Int
        let meeting: Int
        let memo: Int
    }

    struct HomeSnapshot: Encodable {
        let firstName: String?
        let wordsToday: Int
        let counts: Counts
        var items: [Item]
        var folders: [FolderSummary] = []
        var people: [PersonSummary] = []
        var companies: [CompanySummary] = []
        var tags: [TagSummary] = []
        let isRecording: Bool
        let recordingStartedAt: String?
        var activeMicName: String? = nil
        var activeAudioSource: String? = nil
    }

    struct RecordingState: Encodable {
        let isRecording: Bool
        let startedAt: String?
        var source: String? = nil
        var micName: String? = nil

        private enum CodingKeys: String, CodingKey {
            case isRecording, startedAt, source, micName
        }

        /// `startedAt` is always on the wire (`null` when not recording), as
        /// bridge.ts declares it; `source` and `micName` are optional there.
        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(isRecording, forKey: .isRecording)
            try container.encode(startedAt, forKey: .startedAt)
            try container.encodeIfPresent(source, forKey: .source)
            try container.encodeIfPresent(micName, forKey: .micName)
        }
    }

    /// `import.progress` as bridge.ts declares it: `total` is `null` (not
    /// missing) while the total isn't known yet.
    struct ImportProgressPayload: Encodable, Equatable {
        let progress: ExternalImportProgress

        init(_ progress: ExternalImportProgress) {
            self.progress = progress
        }

        private enum CodingKeys: String, CodingKey {
            case source, phase, done, total
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(progress.source, forKey: .source)
            try container.encode(progress.phase, forKey: .phase)
            try container.encode(progress.done, forKey: .done)
            try container.encode(progress.total, forKey: .total)
        }
    }

    struct Level: Encodable, Equatable {
        let level: Double
        let active: Bool
        let source: String?
        let micName: String?
    }

    struct QuickSettings: Encodable {
        let showInDock: Bool
        let launchAtLogin: Bool
        let betaUpdates: Bool
        var dictationAtBottom: Bool = false
    }

    // MARK: Params

    private struct SettingsSetParams: Decodable {
        let key: String
        let value: Bool
    }

    private struct ItemParams: Decodable {
        var id: String?
    }

    private struct LegacyTabParams: Decodable {
        var tab: String?
    }

    private struct ImportRunParams: Decodable {
        var source: String?
        var apiKey: String?
    }

    private struct DomainsParams: Decodable {
        var domains: [String]?
    }

    private struct BundleIDsParams: Decodable {
        var bundleIds: [String]?
    }

    // MARK: Dispatch

    func handleHomeAndFeed(_ rpc: RPCMethod, params: [String: Any]) async throws -> any Encodable {
        let appState = try requireAppState()
        switch rpc {
        case .homeSnapshot:
            return await homeSnapshot(appState: appState)
        case .settingsGet:
            return quickSettings(appState: appState)
        case .settingsSet:
            let p = try BridgeParams.decode(SettingsSetParams.self, from: params, errorDescription: "settings.set needs key and value")
            applySetting(key: p.key, value: p.value, appState: appState)
            return quickSettings(appState: appState)
        case .itemCopy:
            let p = try BridgeParams.decode(ItemParams.self, from: params)
            guard let id = p.id,
                  let item = appState.feedManager.items.first(where: { $0.id.uuidString == id })
            else { return OK(ok: false) }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.text, forType: .string)
            return OK(ok: true)
        case .itemDelete:
            let p = try BridgeParams.decode(ItemParams.self, from: params)
            return await deleteItem(rawId: p.id, appState: appState)
        case .appOpenLegacy:
            let p = try BridgeParams.decode(LegacyTabParams.self, from: params)
            guard let raw = p.tab, let tab = Self.legacyTab(raw) else {
                throw BridgeError(errorDescription: "Unknown tab")
            }
            openLegacyTab?(tab)
            return OK(ok: true)
        case .appExportDiagnostics:
            let sent = NSApp.sendAction(Selector(("exportDiagnosticReport")), to: nil, from: nil)
            return OK(ok: sent)
        case .appReady:
            onReady?()
            return OK(ok: true)
        case .windowDrag:
            // Called on mousedown in a [data-drag] region; the mousedown is still current.
            if let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .leftMouseDragged {
                webView?.window?.performDrag(with: event)
            }
            return OK(ok: true)
        case .windowZoom:
            webView?.window?.performZoom(nil)
            return OK(ok: true)
        case .importSources:
            return appState.externalImporter.statuses()
        case .importRun:
            let p = try BridgeParams.decode(ImportRunParams.self, from: params)
            guard let raw = p.source, let source = ExternalImportSource(rawValue: raw) else {
                throw BridgeError(errorDescription: "Unknown import source")
            }
            return try await appState.externalImporter.run(source, apiKey: p.apiKey) { [weak self] progress in
                self?.push("import.progress", payload: ImportProgressPayload(progress))
            }
        case .iconsDomains:
            let p = try BridgeParams.decode(DomainsParams.self, from: params)
            let domains = (p.domains ?? []).prefix(64)
            return await DomainIconFetcher.shared.icons(for: Array(domains))
        case .iconsNative:
            let p = try BridgeParams.decode(BundleIDsParams.self, from: params)
            let ids = (p.bundleIds ?? []).prefix(64)
            return nativeIcons(for: Array(ids))
        default:
            throw BridgeError(errorDescription: "Unknown method \(rpc.rawValue)")
        }
    }

    // MARK: Snapshot

    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Maps feed items to what the web UI shows. Achievements and journal
    /// entries are left out; the new Home is dictations, meetings and memos.
    /// The newest `limit` items are kept, plus every older meeting, so
    /// folders, people and the Meetings filter reach your whole meeting history.
    static func items(from feed: [FeedItem], limit: Int = 120) -> [Item] {
        mapped(feed).enumerated()
            .filter { $0.offset < limit || $0.element.kind == "meeting" }
            .map { $0.element }
    }

    private static func mapped(_ feed: [FeedItem]) -> [Item] {
        feed.compactMap { item -> Item? in
            let kind: String
            switch item.kind {
            case .dictation: kind = "dictation"
            case .meeting: kind = "meeting"
            case .memo: kind = "memo"
            case .achievement, .journal: return nil
            }
            let words = item.wordCount
                ?? (item.kind == .memo ? item.text.split(whereSeparator: \.isWhitespace).count : nil)
            return Item(
                id: item.id.uuidString,
                kind: kind,
                title: item.metadata["title"] ?? "",
                text: item.text,
                date: iso.string(from: item.date),
                appName: item.appName,
                bundleId: item.bundleId,
                url: item.browserURL,
                durationSeconds: item.durationSeconds,
                wordCount: words,
                people: Self.people(of: item),
                folderIds: (item.metadata["folderID"]).flatMap { $0.isEmpty ? nil : [$0] } ?? []
            )
        }
    }

    static func wordsToday(in feed: [FeedItem], now: Date = Date(), calendar: Calendar = .current) -> Int {
        feed.reduce(0) { sum, item in
            guard item.kind == .dictation, calendar.isDate(item.date, inSameDayAs: now) else { return sum }
            return sum + (item.wordCount ?? 0)
        }
    }

    static func firstName(fullName: String = NSFullUserName()) -> String? {
        fullName.split(separator: " ").first.map(String.init)
    }

    static func people(of item: FeedItem) -> [MeetingPerson] {
        guard item.kind == .meeting else { return [] }
        let split = { (key: String) in (item.metadata[key] ?? "").split(separator: "\n").map(String.init) }
        return MeetingPerson.pair(names: split("attendeeNames"), emails: split("attendeeEmails"))
    }

    private func homeSnapshot(appState: AppState) async -> HomeSnapshot {
        let feed = appState.feedManager.items
        let store = appState.dataStore
        async let dictations = store.countInBackground(FetchDescriptor<DictationEntry>())
        async let meetings = store.countInBackground(FetchDescriptor<MeetingEntry>())
        async let memos = store.countInBackground(FetchDescriptor<MemoEntry>())
        let audio = activeAudioState(of: appState)
        var snapshot = HomeSnapshot(
            firstName: Self.firstName(),
            wordsToday: Self.wordsToday(in: feed),
            counts: Counts(dictation: await dictations, meeting: await meetings, memo: await memos),
            items: Self.items(from: feed),
            isRecording: appState.isRecording,
            recordingStartedAt: appState.isRecording ? appState.recordingStartedAt.map { Self.iso.string(from: $0) } : nil,
            activeMicName: audio.micName,
            activeAudioSource: audio.source
        )
        autoFileMeetings(&snapshot, appState: appState)
        Self.organize(&snapshot, folders: appState.meetingFolderStore.folders, tags: TagStore.shared, userEmail: appState.settingsManager.userEmail)
        return snapshot
    }

    /// Puts unfiled meetings into the folder named after their company (see
    /// MeetingAutoFiler) through the data store, saving once for the batch.
    private func autoFileMeetings(_ snapshot: inout HomeSnapshot, appState: AppState) {
        var pending: [MeetingEntry] = []
        let filed = Self.autoFile(
            &snapshot, folders: appState.meetingFolderStore.folders,
            userEmail: appState.settingsManager.userEmail, ledger: .shared
        ) { itemID, folderID in
            guard let uuid = UUID(uuidString: itemID) else { return false }
            var descriptor = FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == uuid })
            descriptor.fetchLimit = 1
            guard let meeting = appState.dataStore.fetch(descriptor).first, meeting.folderID == nil else { return false }
            appState.meetingFolderStore.assign(folderID: folderID, to: meeting)
            pending.append(meeting)
            return true
        } commit: {
            if appState.dataStore.saveChanges() { return true }
            pending.forEach { $0.folderID = nil } // don't leave unsaved changes in the context
            return false
        }
        guard filed > 0 else { return }
        // Folder IDs travel in feed metadata: refresh it once for the batch.
        let feedManager = appState.feedManager
        Task { await feedManager.reload() }
    }

    /// The auto-filing step on a snapshot: plans, assigns each meeting with
    /// `assign`, then `commit`s once. On success the ledger remembers the
    /// meetings and the snapshot shows their folder. Returns how many were filed.
    @discardableResult
    static func autoFile(
        _ snapshot: inout HomeSnapshot,
        folders: [MeetingFolder],
        userEmail: String?,
        ledger: MeetingAutoFileLedger,
        assign: (_ itemID: String, _ folderID: String) -> Bool,
        commit: () -> Bool = { true }
    ) -> Int {
        let live = Set(folders.map(\.id))
        let meetings = snapshot.items.filter { $0.kind == "meeting" }
        let own = OrganizationSuggester.ownDomains(userEmail: userEmail, meetings: meetings.map(\.people))
        let plan = MeetingAutoFiler.plan(
            meetings: meetings.map { .init(itemID: $0.id, people: $0.people, folderID: $0.folderIds.first(where: live.contains)) },
            folders: folders.map { .init(id: $0.id, name: $0.name) },
            ownDomains: own,
            handled: ledger.handled
        )
        var filed: [String: String] = [:]
        for entry in plan where assign(entry.itemID, entry.folderID) { filed[entry.itemID] = entry.folderID }
        guard !filed.isEmpty, commit() else { return 0 }
        ledger.markHandled(Array(filed.keys))
        for i in snapshot.items.indices {
            if let folderID = filed[snapshot.items[i].id] { snapshot.items[i].folderIds = [folderID] }
        }
        return filed.count
    }

    // MARK: Items

    static func canDeleteMeeting(
        id: UUID,
        activeJSONLPath: String?,
        activeSessionID: UUID?
    ) -> Bool {
        activeJSONLPath == nil && id != activeSessionID
    }

    private func deleteItem(rawId: String?, appState: AppState) async -> OK {
        guard let rawId = rawId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawId.isEmpty
        else { return OK(ok: false) }

        let activeSessionID = appState.meetingRecorderManager?.activeSession?.id

        if let item = appState.feedManager.items.first(where: { $0.id.uuidString.caseInsensitiveCompare(rawId) == .orderedSame }) {
            if item.kind == .meeting {
                if let meeting = appState.dataStore.meetingEntry(id: item.id) {
                    guard Self.canDeleteMeeting(
                        id: meeting.id,
                        activeJSONLPath: meeting.activeJSONLPath,
                        activeSessionID: activeSessionID
                    ) else {
                        return OK(ok: false)
                    }
                    await appState.deleteMeetings([meeting])
                } else {
                    guard item.id != activeSessionID else { return OK(ok: false) }
                    appState.feedManager.remove(id: item.id)
                }
            } else {
                await appState.deleteFeedItem(item)
            }
            Self.clearTags(for: item.id.uuidString, alternateId: rawId, in: TagStore.shared)
            return OK(ok: true)
        }

        if let uuid = UUID(uuidString: rawId) {
            if let meeting = appState.dataStore.meetingEntry(id: uuid) {
                guard Self.canDeleteMeeting(
                    id: meeting.id,
                    activeJSONLPath: meeting.activeJSONLPath,
                    activeSessionID: activeSessionID
                ) else {
                    return OK(ok: false)
                }
                await appState.deleteMeetings([meeting])
                Self.clearTags(for: uuid.uuidString, alternateId: rawId, in: TagStore.shared)
                return OK(ok: true)
            }
            if let dictation = appState.feedManager.itemForDetail(id: uuid) {
                await appState.deleteFeedItem(dictation)
                Self.clearTags(for: uuid.uuidString, alternateId: rawId, in: TagStore.shared)
                return OK(ok: true)
            }
            if let memo = appState.dataStore.memoEntry(id: uuid) {
                let feedItem = FeedItem(
                    id: memo.id, kind: .memo, text: memo.text, date: memo.date,
                    appName: nil, bundleId: nil, contextLabel: nil, windowTitle: nil,
                    browserURL: nil, audioPath: memo.audioPath, metadata: [:]
                )
                await appState.deleteFeedItem(feedItem)
                Self.clearTags(for: uuid.uuidString, alternateId: rawId, in: TagStore.shared)
                return OK(ok: true)
            }
        }

        return OK(ok: false)
    }

    static func clearTags(for itemId: String, alternateId: String? = nil, in tags: TagStore) {
        if !tags.tags(for: itemId).isEmpty {
            tags.setTags([], for: itemId)
        }
        if let alternateId, alternateId != itemId, !tags.tags(for: alternateId).isEmpty {
            tags.setTags([], for: alternateId)
        }
    }

    static func legacyTab(_ raw: String) -> SettingsTab? {
        switch raw {
        case "settings": .dictation
        case "dictionary": .dictionary
        case "meetings": .meetings
        case "insights": .insights
        case "space", "vault": .space
        case "account": .account
        case "support": .support
        default: nil
        }
    }

    // MARK: Quick settings

    private func quickSettings(appState: AppState) -> QuickSettings {
        let settings = appState.settingsManager
        return QuickSettings(
            showInDock: settings.showInDock,
            launchAtLogin: settings.launchAtLogin,
            betaUpdates: settings.betaTesterEnabled,
            dictationAtBottom: settings.dictationIndicatorAtBottom
        )
    }

    private func applySetting(key: String, value: Bool, appState: AppState) {
        let settings = appState.settingsManager
        switch key {
        case "showInDock": settings.showInDock = value
        case "launchAtLogin": settings.launchAtLogin = value
        case "betaUpdates": settings.betaTesterEnabled = value
        case "dictationAtBottom": settings.dictationIndicatorAtBottom = value
        default: break
        }
    }

    // MARK: App icons

    /// The installed app's own icon, so every logo is the official, current one.
    /// Keyed by the requested bundle id; apps that aren't installed are omitted.
    private func nativeIcons(for bundleIds: [String]) -> [String: String] {
        var out: [String: String] = [:]
        for id in bundleIds {
            if iconCache[id] == nil {
                iconCache[id] = Self.iconDataURL(bundleId: id)
            }
            if let url = iconCache[id] ?? nil { out[id] = url }
        }
        return out
    }

    static func iconDataURL(bundleId: String, points: CGFloat = 32) -> String? {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        let pixels = Int(points * 2) // @2x
        guard pixels > 0, let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: pixels, height: pixels)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64," + png.base64EncodedString()
    }

    // MARK: Encoding

    static func perceptualMicLevel(_ raw: Float) -> Double {
        let clamped = max(0.0, min(1.0, Double(raw)))
        guard clamped > 0 else { return 0 }
        let curved = pow(clamped, 0.55)
        return (max(0.0, min(1.0, curved)) * 100).rounded() / 100
    }

    static func json(_ value: any Encodable) throws -> String {
        let data = try JSONEncoder().encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    static func jsString(_ s: String) -> String {
        (try? json(s)) ?? "\"\""
    }
}
