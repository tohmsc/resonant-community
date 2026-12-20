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
        var folderPath: String? = nil
        var people: [MeetingPerson] = []
        var companyIds: [String] = []
        var folderIds: [String] = []
        var tags: [String] = []
        var suggestions: [OrganizationSuggester.Suggestion] = []
        var notesPreview: String? = nil
        var hasNotes: Bool = false
        var hasTranscript: Bool = false
        var calendarEventID: String? = nil
        var canContinue: Bool? = nil
        var filedReason: String? = nil
        var replyText: String? = nil
        var commandSteps: [String]? = nil
    }

    struct Counts: Encodable, Equatable {
        let dictation: Int
        let meeting: Int
        let memo: Int
        var command: Int = 0
    }

    struct HomeSnapshot: Encodable {
        let firstName: String?
        let wordsToday: Int
        let counts: Counts
        var items: [Item]
        var folders: [FolderSummary] = []
        var templates: [ProjectTemplateSummary] = []
        var rules: [FilingRuleDTO] = []
        var people: [PersonSummary] = []
        var companies: [CompanySummary] = []
        /// Hidden from the sidebar; listed so its right-click menu can show them again.
        var hiddenPeople: [PersonSummary] = []
        var hiddenCompanies: [CompanySummary] = []
        var tags: [TagSummary] = []
        var selfEmails: [String] = []
        var ownDomains: [String] = []
        var sidebarCollapsedSections: [String] = []
        var sidebarHiddenShortcuts: [String] = []
        var sidebarOrder: SidebarOrderSnapshot? = nil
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
        var dictationAtBottom: Bool = true
    }

    struct AppUpdateStateDTO: Encodable, Equatable {
        let available: Bool
        let version: String?
        let displayVersion: String?
        let phase: String?
        let title: String?
        let subtitle: String?
        let canRelaunch: Bool
    }

    // MARK: Params

    private struct SettingsSetParams: Decodable {
        let key: String
        let value: Bool
    }

    private struct ItemParams: Decodable {
        var id: String?
    }

    private struct ImportRunParams: Decodable {
        var source: String?
        var apiKey: String?
    }

    private struct DomainsParams: Decodable {
        var domains: [String]?
    }

    private struct PeopleEmailsParams: Decodable {
        var emails: [String]?
    }

    private struct BundleIDsParams: Decodable {
        var bundleIds: [String]?
    }

    private struct SidebarPrefsParams: Decodable {
        var collapsedSections: [String]?
        var hiddenShortcuts: [String]?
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
        case .uiSetSidebarPrefs:
            let p = try BridgeParams.decode(SidebarPrefsParams.self, from: params)
            if let collapsed = p.collapsedSections {
                appState.settingsManager.sidebarCollapsedSections = collapsed
            }
            if let hidden = p.hiddenShortcuts {
                appState.settingsManager.sidebarHiddenShortcuts = hidden.filter { $0 != "home" }
            }
            return OK(ok: true)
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
        case .appExportDiagnostics:
            return try await exportDiagnostics(appState: appState)
        case .appOpenCommunity:
            return OK(ok: NSWorkspace.shared.open(AppRuntime.communityURL))
        case .appReady:
            isWebReady = true
            deliverSurfaceVisibility(lifecycle.isVisible)
            onReady?()
            syncAudioFacts()
            flushPendingNavigation()
            return OK(ok: true)
        case .appUpdateState:
            return appUpdateState(appState: appState)
        case .appCheckForUpdates:
            let sent = NSApp.sendAction(#selector(AppDelegate.checkForUpdates), to: nil, from: nil)
            return OK(ok: sent)
        case .appRelaunchForUpdate:
            appState.onRelaunchForUpdate?()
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
            return await appState.externalImporter.statuses()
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
            let domains = (p.domains ?? []).prefix(48)
            return await DomainIconFetcher.shared.icons(for: Array(domains))
        case .iconsPeople:
            let p = try BridgeParams.decode(PeopleEmailsParams.self, from: params)
            let emails = (p.emails ?? []).prefix(64)
            return await appState.personAvatarManager.avatarDataURLs(
                for: Array(emails),
                allowGravatar: appState.settingsManager.peopleGravatarLookupEnabled
            )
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
    /// entries are left out; the new Home is dictations, commands, meetings and memos.
    /// The newest `limit` items are kept, plus every older meeting, memo and
    /// command, so folders, people, and the Meetings/Memos/Commands filters
    /// reach your full history even after hundreds of newer dictations.
    static func items(from feed: [FeedItem], limit: Int = 120) -> [Item] {
        var prefiltered: [FeedItem] = []
        prefiltered.reserveCapacity(min(feed.count, max(0, limit)))
        var visibleIndex = 0
        for item in feed {
            if item.kind == .achievement || item.kind == .journal { continue }
            if visibleIndex < limit
                || item.kind == .meeting
                || item.kind == .memo
                || item.kind == .command {
                prefiltered.append(item)
            }
            visibleIndex += 1
        }
        return mapped(prefiltered)
    }

    private static func mapped(_ feed: [FeedItem]) -> [Item] {
        feed.compactMap { item -> Item? in
            let kind: String
            switch item.kind {
            case .dictation: kind = "dictation"
            case .command: kind = "command"
            case .meeting: kind = "meeting"
            case .memo: kind = "memo"
            case .achievement, .journal: return nil
            }
            let words = item.wordCount
                ?? ((item.kind == .memo || item.kind == .command) ? item.text.split(whereSeparator: \.isWhitespace).count : nil)
            let decodedSteps: [String]? = {
                guard item.kind == .command,
                      let raw = item.metadata["commandStepsJSON"],
                      let data = raw.data(using: .utf8),
                      let parsed = try? JSONDecoder().decode([String].self, from: data),
                      !parsed.isEmpty else {
                    return nil
                }
                return parsed
            }()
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
                folderPath: item.kind == .command ? (item.metadata["folderPath"] ?? item.windowTitle) : nil,
                people: Self.people(of: item),
                folderIds: (item.metadata["folderID"]).flatMap { $0.isEmpty ? nil : [$0] } ?? [],
                notesPreview: item.kind == .meeting ? (item.metadata["notesPreview"]).flatMap { $0.isEmpty ? nil : $0 } : nil,
                hasNotes: item.kind == .meeting && item.metadata["hasNotes"] == "1",
                hasTranscript: item.kind == .meeting && item.metadata["hasTranscript"] == "1",
                calendarEventID: item.kind == .meeting ? (item.metadata["calendarEventID"]).flatMap { $0.isEmpty ? nil : $0 } : nil,
                canContinue: item.kind == .meeting ? item.metadata["canContinue"].map { $0 == "1" } : nil,
                replyText: item.kind == .command ? (item.metadata["commandReply"]).flatMap { $0.isEmpty ? nil : $0 } : nil,
                commandSteps: decodedSteps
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

    static func migrateLegacyBuiltInFoldersIfNeeded(
        dataStore: DataStore,
        folders: MeetingFolderStore,
        orgStore: OrganizationStore
    ) async {
        guard dataStore.isReady else { return }
        do {
            try orgStore.reloadIfLoadFailed()
            guard !orgStore.state.hasMigratedBuiltInFolders else { return }
            let entries = try await dataStore.fetchInBackgroundChecked(FetchDescriptor<MeetingEntry>())
            let used = Set(entries.compactMap(\.folderID))
            _ = try folders.pruneEmptyLegacyBuiltInsOrThrow(usedFolderIDs: used)
            try orgStore.markMigratedBuiltInFoldersOrThrow()
        } catch {
            // Keep migration pending if reading existing files, SwiftData, or persisting fails.
        }
    }

    @discardableResult
    static func finalizeHomeSnapshot(
        _ snapshot: inout HomeSnapshot,
        dataStore: DataStore,
        folders: MeetingFolderStore,
        tags: TagStore,
        userEmail: String?,
        detectedSelfEmails: Set<String> = [],
        orgStore: OrganizationStore,
        sidebarOrder: SidebarOrderStore,
        ledger: MeetingAutoFileLedger,
        allItemDates: [String: String] = [:],
        personMergeSuggestionsByKey: [String: VoiceMergeSuggestionDTO] = [:],
        assign: (_ itemID: String, _ folderID: String) -> Bool,
        commit: () -> Bool = { true },
        rollback: () -> Void = {}
    ) async -> Int {
        // One-time migration from legacy built-in folders: reconstruct referenced
        // defaults when migrating without a folder file and drop untouched empty ones.
        await migrateLegacyBuiltInFoldersIfNeeded(
            dataStore: dataStore,
            folders: folders,
            orgStore: orgStore
        )
        // Reload stores whose initial read failed so repaired files recover even
        // after built-in migration has completed.
        try? folders.reloadIfLoadFailed()
        try? orgStore.reloadIfLoadFailed()
        try? tags.reloadIfLoadFailed()
        try? sidebarOrder.reloadIfLoadFailed()

        let filed = autoFile(
            &snapshot,
            folders: folders.folders,
            userEmail: userEmail,
            detectedSelfEmails: detectedSelfEmails,
            orgStore: orgStore,
            ledger: ledger,
            assign: assign,
            commit: commit,
            rollback: rollback
        )
        organize(
            &snapshot,
            folders: folders.folders,
            tags: tags,
            userEmail: userEmail,
            detectedSelfEmails: detectedSelfEmails,
            orgStore: orgStore,
            sidebarOrder: sidebarOrder.snapshot,
            allItemDates: allItemDates,
            personMergeSuggestionsByKey: personMergeSuggestionsByKey
        )
        return filed
    }

    private func homeSnapshot(appState: AppState) async -> HomeSnapshot {
        let store = appState.dataStore
        let orgStore = OrganizationStore.shared

        let feed = appState.feedManager.items
        async let dictations = store.countInBackground(FetchDescriptor<DictationEntry>())
        async let commands = store.countInBackground(
            FetchDescriptor<DictationEntry>(predicate: #Predicate<DictationEntry> { $0.mode == "command" })
        )
        async let meetings = store.countInBackground(FetchDescriptor<MeetingEntry>())
        async let memos = store.countInBackground(FetchDescriptor<MemoEntry>())
        async let detectedSelfEmails = appState.calendarHintSource.currentUserEmails()
        let audio = activeAudioState(of: appState)
        let commandCount = await commands
        let dictationCount = max(0, (await dictations) - commandCount)
        let resolvedDetectedSelf = await detectedSelfEmails
        var snapshot = HomeSnapshot(
            firstName: Self.firstName(),
            wordsToday: Self.wordsToday(in: feed),
            counts: Counts(dictation: dictationCount, meeting: await meetings, memo: await memos, command: commandCount),
            items: Self.items(from: feed),
            sidebarCollapsedSections: appState.settingsManager.sidebarCollapsedSections,
            sidebarHiddenShortcuts: appState.settingsManager.sidebarHiddenShortcuts,
            isRecording: appState.isRecording,
            recordingStartedAt: appState.isRecording ? appState.recordingStartedAt.map { Self.iso.string(from: $0) } : nil,
            activeMicName: audio.micName,
            activeAudioSource: audio.source
        )
        var pending: [(meeting: MeetingEntry, previousUpdatedAt: Date?, previousSourceDeviceID: String?)] = []
        let autoFileTimestamp = Date()
        let autoFileSourceDeviceID = await appState.localMeetingSyncManager.resolvedLocalDeviceID()
        let personSuggestionsByKey = appState.cachedVoiceMergeSuggestionsByKey()
        appState.scheduleVoiceMergeSuggestionsRefreshIfNeeded(
            orgStore: orgStore,
            meetingCount: snapshot.counts.meeting
        ) { [weak self] in
            self?.push("feed.changed", payload: nil)
        }
        let filed = await Self.finalizeHomeSnapshot(
            &snapshot,
            dataStore: store,
            folders: appState.meetingFolderStore,
            tags: TagStore.shared,
            userEmail: appState.settingsManager.userEmail,
            detectedSelfEmails: resolvedDetectedSelf,
            orgStore: orgStore,
            sidebarOrder: SidebarOrderStore.shared,
            ledger: MeetingAutoFileLedger.shared,
            allItemDates: Self.itemDatesByID(from: feed),
            personMergeSuggestionsByKey: personSuggestionsByKey
        ) { itemID, folderID in
            guard let uuid = UUID(uuidString: itemID) else { return false }
            var descriptor = FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == uuid })
            descriptor.fetchLimit = 1
            guard let meeting = appState.dataStore.fetch(descriptor).first, meeting.folderID == nil else { return false }
            let previousUpdatedAt = meeting.syncUpdatedAt
            let previousSourceDeviceID = meeting.sourceDeviceID
            appState.meetingFolderStore.assign(folderID: folderID, to: meeting)
            meeting.syncUpdatedAt = autoFileTimestamp
            meeting.sourceDeviceID = autoFileSourceDeviceID
            pending.append((meeting, previousUpdatedAt, previousSourceDeviceID))
            return true
        } commit: {
            if appState.dataStore.saveChanges() { return true }
            for item in pending {
                item.meeting.folderID = nil
                item.meeting.syncUpdatedAt = item.previousUpdatedAt
                item.meeting.sourceDeviceID = item.previousSourceDeviceID
            } // don't leave unsaved changes in the context
            pending.removeAll()
            return false
        } rollback: {
            for item in pending {
                item.meeting.folderID = nil
                item.meeting.syncUpdatedAt = item.previousUpdatedAt
                item.meeting.sourceDeviceID = item.previousSourceDeviceID
            }
            pending.removeAll()
        }
        if filed > 0 {
            // Folder IDs travel in feed metadata: refresh it once for the batch.
            let feedManager = appState.feedManager
            Task { await feedManager.reload() }
        }
        return snapshot
    }

    static func planSavedMeetingAutoFile(
        entryID: String,
        title: String,
        date: String,
        calendarEventID: String?,
        people: [MeetingPerson],
        feedMeetings: [Item],
        userEmail: String?,
        detectedSelfEmails: Set<String>,
        folderStore: MeetingFolderStore,
        orgStore: OrganizationStore,
        ledger: MeetingAutoFileLedger
    ) -> MeetingAutoFiler.PlannedFile? {
        guard (try? orgStore.reloadIfLoadFailed()) != nil,
              (try? ledger.reloadIfLoadFailed()) != nil,
              (try? folderStore.reloadIfLoadFailed()) != nil else {
            return nil
        }
        let folders = folderStore.folders
        let liveIDs = Set(folders.map(\.id))
        guard !liveIDs.isEmpty else { return nil }
        let selfEmails = orgStore.effectiveSelfEmails(userEmail: userEmail, detectedEmails: detectedSelfEmails)
        let own = orgStore.effectiveOwnDomains(selfEmails: selfEmails, meetings: feedMeetings.map(\.people))
        let companyByEmail = resolvedCompanyByEmail(in: feedMeetings, selfEmails: selfEmails, ownDomains: own, orgStore: orgStore)
        let excluded = orgStore.excludedEmails()
        let rules = orgStore.state.rules.filter { liveIDs.contains($0.folderId) }.map {
            MeetingAutoFiler.Rule(id: $0.id, folderID: $0.folderId, kind: $0.kind, value: $0.value)
        }
        var candidates: [MeetingAutoFiler.Candidate] = [
            .init(itemID: entryID, title: title, date: date, calendarEventID: calendarEventID, people: people, folderID: nil)
        ]
        candidates += feedMeetings.filter { $0.id != entryID }.map {
            .init(itemID: $0.id, title: $0.title, date: $0.date, calendarEventID: $0.calendarEventID, people: $0.people, folderID: $0.folderIds.first(where: liveIDs.contains))
        }
        let plan = MeetingAutoFiler.plan(
            meetings: candidates,
            folders: folders.map { .init(id: $0.id, name: $0.name) },
            rules: rules,
            companyByEmail: companyByEmail,
            excludedCompanyEmails: excluded,
            ownDomains: own,
            handled: ledger.handled,
            canonicalPersonKey: { orgStore.canonicalPersonKey(for: $0) }
        )
        return plan.first(where: { $0.itemID == entryID })
    }

    static func hasSavedMeetingFilingSuggestion(
        entryID: String,
        folderID: String?,
        title: String,
        people: [MeetingPerson],
        feedMeetings: [Item],
        userEmail: String?,
        detectedSelfEmails: Set<String> = [],
        folderStore: MeetingFolderStore,
        orgStore: OrganizationStore
    ) -> Bool {
        guard (try? orgStore.reloadIfLoadFailed()) != nil,
              (try? folderStore.reloadIfLoadFailed()) != nil else {
            return false
        }
        let dismissed = Set(orgStore.state.dismissedFilingSuggestions)
        guard folderID == nil, !dismissed.contains(entryID) else {
            return false
        }
        let folders = folderStore.folders
        let selfEmails = orgStore.effectiveSelfEmails(userEmail: userEmail, detectedEmails: detectedSelfEmails)
        let own = orgStore.effectiveOwnDomains(selfEmails: selfEmails, meetings: feedMeetings.map(\.people))
        let companyByEmail = resolvedCompanyByEmail(in: feedMeetings, selfEmails: selfEmails, ownDomains: own, orgStore: orgStore)
        let excluded = orgStore.excludedEmails()
        let peopleByItem = Dictionary(feedMeetings.map { ($0.id, $0.people) }, uniquingKeysWith: { first, _ in first })
        let members = folders.enumerated().map { offset, folder in
            OrganizationSuggester.FolderMembers(
                id: folder.id, name: folder.name, order: offset,
                itemIDs: feedMeetings.filter { $0.folderIds.contains(folder.id) }.map(\.id),
                origin: folder.origin
            )
        }
        let suggestions = OrganizationSuggester.suggestions(
            forItem: entryID,
            title: title,
            people: people,
            folders: members,
            peopleByItem: peopleByItem,
            ownDomains: own,
            companyByEmail: companyByEmail,
            excludedCompanyEmails: excluded,
            selfEmails: selfEmails,
            templates: MeetingFolder.projectTemplates,
            dismissedItemIDs: dismissed,
            limit: 1
        )
        return !suggestions.isEmpty
    }

    /// Persists organization auto-file metadata, commits the meeting's folder
    /// assignment, and records the ledger entry last so interrupted or failed
    /// saves never mark an unfiled meeting as permanently handled.
    @discardableResult
    static func commitSavedMeetingAutoFile(
        entry: MeetingEntry,
        match: MeetingAutoFiler.PlannedFile,
        folderStore: MeetingFolderStore,
        dataStore: DataStore,
        orgStore: OrganizationStore,
        ledger: MeetingAutoFileLedger,
        save: (() -> Bool)? = nil
    ) -> Bool {
        guard (try? orgStore.reloadIfLoadFailed()) != nil,
              (try? ledger.reloadIfLoadFailed()) != nil else {
            return false
        }
        let itemID = entry.id.uuidString
        let previousOrgState = orgStore.state
        do {
            try orgStore.recordAutoFiledOrThrow([(itemID: itemID, reason: match.reason)])
        } catch {
            return false
        }
        let previousFolderID = entry.folderID
        folderStore.assign(folderID: match.folderID, to: entry)
        let saved = save?() ?? dataStore.saveChanges()
        guard saved else {
            entry.folderID = previousFolderID
            try? orgStore.restoreState(previousOrgState)
            return false
        }
        try? ledger.markHandledOrThrow([itemID])
        return true
    }

    /// Runs strict auto-filing for one just-saved meeting and returns whether a
    /// triage prompt has a concrete suggestion to show.
    @MainActor
    static func prepareSavedMeetingFiling(entry: MeetingEntry, appState: AppState) async -> Bool {
        let orgStore = OrganizationStore.shared
        let ledger = MeetingAutoFileLedger.shared
        let folderStore = appState.meetingFolderStore
        let detectedSelf = await appState.calendarHintSource.currentUserEmails()
        let feedMeetings = items(from: appState.feedManager.items).filter { $0.kind == "meeting" }
        let entryPeople = MeetingPerson.pair(names: entry.attendeeNames, emails: entry.attendeeEmails)

        if entry.folderID == nil,
           let match = planSavedMeetingAutoFile(
               entryID: entry.id.uuidString,
               title: entry.displayTitle,
               date: iso.string(from: entry.startedAt),
               calendarEventID: entry.calendarEventID,
               people: entryPeople,
               feedMeetings: feedMeetings,
               userEmail: appState.settingsManager.userEmail,
               detectedSelfEmails: detectedSelf,
               folderStore: folderStore,
               orgStore: orgStore,
               ledger: ledger
           ) {
            if commitSavedMeetingAutoFile(
                entry: entry,
                match: match,
                folderStore: folderStore,
                dataStore: appState.dataStore,
                orgStore: orgStore,
                ledger: ledger
            ) {
                appState.feedManager.refreshMeeting(entry)
                NotificationCenter.default.post(name: .organizationChanged, object: nil)
                return false
            }
        }

        return hasSavedMeetingFilingSuggestion(
            entryID: entry.id.uuidString,
            folderID: entry.folderID,
            title: entry.displayTitle,
            people: entryPeople,
            feedMeetings: feedMeetings,
            userEmail: appState.settingsManager.userEmail,
            detectedSelfEmails: detectedSelf,
            folderStore: folderStore,
            orgStore: orgStore
        )
    }

    /// The auto-filing step on a snapshot: reconciles any previously committed
    /// auto-filings missing from the ledger, plans remaining meetings, writes
    /// filing-reason metadata before `commit`ting assignments, and marks the ledger
    /// only after `commit` succeeds so failures stay retryable. Returns how many were filed.
    @discardableResult
    static func autoFile(
        _ snapshot: inout HomeSnapshot,
        folders: [MeetingFolder],
        userEmail: String?,
        detectedSelfEmails: Set<String> = [],
        orgStore: OrganizationStore? = nil,
        ledger: MeetingAutoFileLedger,
        assign: (_ itemID: String, _ folderID: String) -> Bool,
        commit: () -> Bool = { true },
        rollback: () -> Void = {}
    ) -> Int {
        let orgStore = orgStore ?? OrganizationStore(fileURL: nil)
        guard (try? ledger.reloadIfLoadFailed()) != nil,
              (try? orgStore.reloadIfLoadFailed()) != nil else {
            return 0
        }
        let live = Set(folders.map(\.id))
        let meetings = snapshot.items.filter { $0.kind == "meeting" }
        let handledKeys = Set(ledger.handled.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let missingFromLedger = meetings.compactMap { item -> String? in
            let key = item.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard item.folderIds.contains(where: live.contains),
                  orgStore.state.filedByRuleMeetings[item.id] != nil,
                  !handledKeys.contains(key) else {
                return nil
            }
            return item.id
        }
        if !missingFromLedger.isEmpty {
            try? ledger.markHandledOrThrow(missingFromLedger)
        }
        let selfEmails = orgStore.effectiveSelfEmails(userEmail: userEmail, detectedEmails: detectedSelfEmails)
        let own = orgStore.effectiveOwnDomains(selfEmails: selfEmails, meetings: meetings.map(\.people))
        let companyByEmail = resolvedCompanyByEmail(in: meetings, selfEmails: selfEmails, ownDomains: own, orgStore: orgStore)
        let excluded = orgStore.excludedEmails()
        let rules = orgStore.state.rules
            .filter { live.contains($0.folderId) }
            .map { MeetingAutoFiler.Rule(id: $0.id, folderID: $0.folderId, kind: $0.kind, value: $0.value) }
        let plan = MeetingAutoFiler.plan(
            meetings: meetings.map {
                .init(
                    itemID: $0.id,
                    title: $0.title,
                    date: $0.date,
                    calendarEventID: $0.calendarEventID,
                    people: $0.people,
                    folderID: $0.folderIds.first(where: live.contains)
                )
            },
            folders: folders.map { .init(id: $0.id, name: $0.name) },
            rules: rules,
            companyByEmail: companyByEmail,
            excludedCompanyEmails: excluded,
            ownDomains: own,
            handled: ledger.handled,
            canonicalPersonKey: { orgStore.canonicalPersonKey(for: $0) }
        )
        var filed: [String: (folderID: String, reason: String)] = [:]
        for entry in plan where assign(entry.itemID, entry.folderID) {
            filed[entry.itemID] = (entry.folderID, entry.reason)
        }
        guard !filed.isEmpty else { return 0 }
        let previousOrgState = orgStore.state
        do {
            try orgStore.recordAutoFiledOrThrow(filed.map { (itemID: $0.key, reason: $0.value.reason) })
        } catch {
            rollback()
            return 0
        }
        guard commit() else {
            try? orgStore.restoreState(previousOrgState)
            return 0
        }
        try? ledger.markHandledOrThrow(Array(filed.keys))
        for i in snapshot.items.indices {
            if let entry = filed[snapshot.items[i].id] {
                snapshot.items[i].folderIds = [entry.folderID]
                snapshot.items[i].filedReason = entry.reason
            }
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
                    guard await appState.deleteMeetings([meeting]) else {
                        return OK(ok: false)
                    }
                } else {
                    guard item.id != activeSessionID else { return OK(ok: false) }
                    appState.feedManager.remove(id: item.id)
                }
            } else {
                guard await appState.deleteFeedItem(item) else {
                    return OK(ok: false)
                }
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
                guard await appState.deleteMeetings([meeting]) else {
                    return OK(ok: false)
                }
                Self.clearTags(for: uuid.uuidString, alternateId: rawId, in: TagStore.shared)
                return OK(ok: true)
            }
            if let dictation = appState.feedManager.itemForDetail(id: uuid) {
                guard await appState.deleteFeedItem(dictation) else {
                    return OK(ok: false)
                }
                Self.clearTags(for: uuid.uuidString, alternateId: rawId, in: TagStore.shared)
                return OK(ok: true)
            }
            if let memo = appState.dataStore.memoEntry(id: uuid) {
                let feedItem = FeedItem(
                    id: memo.id, kind: .memo, text: memo.text, date: memo.date,
                    appName: nil, bundleId: nil, contextLabel: nil, windowTitle: nil,
                    browserURL: nil, audioPath: memo.audioPath, metadata: [:]
                )
                guard await appState.deleteFeedItem(feedItem) else {
                    return OK(ok: false)
                }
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

    // MARK: App Updates

    func appUpdateState(appState: AppState) -> AppUpdateStateDTO {
        guard let update = appState.availableUpdate else {
            return AppUpdateStateDTO(
                available: false,
                version: nil,
                displayVersion: nil,
                phase: nil,
                title: nil,
                subtitle: nil,
                canRelaunch: false
            )
        }
        let phaseString: String
        switch update.phase {
        case .available: phaseString = "available"
        case .downloading: phaseString = "downloading"
        case .preparingToInstall: phaseString = "preparingToInstall"
        case .readyToRestart: phaseString = "readyToRestart"
        }
        return AppUpdateStateDTO(
            available: true,
            version: update.version,
            displayVersion: update.displayVersion,
            phase: phaseString,
            title: update.sidebarTitle,
            subtitle: update.sidebarSubtitle,
            canRelaunch: update.phase == .readyToRestart && appState.onRelaunchForUpdate != nil
        )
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
        case "betaUpdates": appState.setBetaTesterEnabled(value)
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
            if !Self.sharedIconCache.keys.contains(id) {
                if Self.sharedIconCache.count >= 256 {
                    Self.sharedIconCache.removeAll(keepingCapacity: true)
                }
                Self.sharedIconCache.updateValue(Self.iconDataURL(bundleId: id), forKey: id)
            }
            if let url = Self.sharedIconCache[id] ?? nil { out[id] = url }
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
