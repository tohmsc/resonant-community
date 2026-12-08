import AppKit
import Foundation
import Observation
import os
import SwiftData

/// Coordinates incremental, idempotent backup syncing of Resonant meetings to Apple Notes.
///
/// - Skips active recordings (`activeJSONLPath != nil`) until finalized.
/// - Computes a deterministic SHA-256 content hash per meeting + destination settings so
///   unchanged meetings are skipped with zero AppleScript overhead.
/// - Updates existing notes in place (or relinks via the footer Resonant ID marker if
///   local state was cleared) so backups never duplicate.
/// - Never deletes notes in Apple Notes when meetings are removed from Resonant.
@MainActor
@Observable
final class AppleNotesSyncManager {

    nonisolated private static let logger = Logger(
        subsystem: "com.resonance.resonant",
        category: "AppleNotesSyncManager"
    )

    struct SyncReport: Sendable, Equatable {
        let created: Int
        let updated: Int
        let relinked: Int
        let skipped: Int
        let failed: Int
        let total: Int
        let permissionDenied: Bool
        let firstError: String?

        var syncedCount: Int { created + updated + relinked }

        var summaryText: String {
            if permissionDenied {
                return "Apple Notes permission needed"
            }
            if total == 0 {
                return "No meetings to back up yet"
            }
            if syncedCount == 0 && failed == 0 {
                return "All \(total) \(total == 1 ? "meeting" : "meetings") up to date"
            }
            if failed == 0 {
                let syncedLabel = "\(syncedCount) \(syncedCount == 1 ? "meeting" : "meetings")"
                if skipped > 0 {
                    return "Synced \(syncedLabel) · \(skipped) unchanged"
                }
                return "Synced \(syncedLabel)"
            }
            return "Synced \(syncedCount), \(failed) failed"
        }
    }

    struct SingleSyncResult: Sendable, Equatable {
        let synced: Bool
        let skipped: Bool
        let action: AppleNotesUpsertResult.Action?
        let noteID: String?
        let errorMessage: String?
    }

    // MARK: - Observable State

    private(set) var isSyncing: Bool = false
    private(set) var progressCompleted: Int = 0
    private(set) var progressTotal: Int = 0
    private(set) var syncedMeetingCount: Int = 0
    private(set) var totalEligibleMeetingCount: Int = 0
    private(set) var lastSyncedAt: Date?
    private(set) var lastSyncSummary: String?
    private(set) var lastError: String?
    private(set) var permissionStatus: AppleNotesPermissionStatus = .notDetermined
    private(set) var availableAccounts: [String] = []
    private(set) var syncedMeetingIDs: Set<UUID> = []

    /// Notifies observers (such as `WebUIBridge`) whenever sync status changes.
    @ObservationIgnored var onStateChanged: (() -> Void)?

    // MARK: - Dependencies

    @ObservationIgnored private let settingsManager: SettingsManager
    @ObservationIgnored private let store: AppleNotesSyncStore
    @ObservationIgnored private let transport: any AppleNotesTransport
    @ObservationIgnored private let loadAllSnapshots: @MainActor (Bool) async -> [MeetingAppleNotesSnapshot]
    @ObservationIgnored private let loadSingleSnapshot: @MainActor (UUID, Bool) async -> MeetingAppleNotesSnapshot?

    // MARK: - Concurrency & Debounce

    @ObservationIgnored private var activeFullSyncTask: Task<SyncReport, Never>?
    @ObservationIgnored private var pendingFullSyncForce: Bool?
    @ObservationIgnored private var pendingMeetingTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingAutoSyncAllTask: Task<Void, Never>?
    @ObservationIgnored private var singleSyncInFlight: Set<UUID> = []
    @ObservationIgnored private var hydrated = false

    // MARK: - Init

    convenience init(
        dataStore: DataStore,
        settingsManager: SettingsManager,
        folderStore: MeetingFolderStore,
        store: AppleNotesSyncStore = AppleNotesSyncStore(),
        transport: any AppleNotesTransport = LiveAppleNotesAutomationClient()
    ) {
        self.init(
            settingsManager: settingsManager,
            store: store,
            transport: transport,
            loadAllSnapshots: { includeTranscript in
                await Self.fetchAllMeetingSnapshots(
                    dataStore: dataStore,
                    folderStore: folderStore,
                    includeTranscript: includeTranscript
                )
            },
            loadSingleSnapshot: { id, includeTranscript in
                await Self.fetchSingleMeetingSnapshot(
                    id: id,
                    dataStore: dataStore,
                    folderStore: folderStore,
                    includeTranscript: includeTranscript
                )
            }
        )
    }

    init(
        settingsManager: SettingsManager,
        store: AppleNotesSyncStore,
        transport: any AppleNotesTransport,
        loadAllSnapshots: @escaping @MainActor (Bool) async -> [MeetingAppleNotesSnapshot],
        loadSingleSnapshot: @escaping @MainActor (UUID, Bool) async -> MeetingAppleNotesSnapshot?
    ) {
        self.settingsManager = settingsManager
        self.store = store
        self.transport = transport
        self.loadAllSnapshots = loadAllSnapshots
        self.loadSingleSnapshot = loadSingleSnapshot
    }

    // MARK: - Public API

    func isMeetingSynced(_ id: UUID) -> Bool {
        syncedMeetingIDs.contains(id)
    }

    func isMeetingSyncedAsync(_ id: UUID) async -> Bool {
        if !hydrated {
            let storeSnapshot = await store.snapshot()
            syncedMeetingIDs = Set(storeSnapshot.records.keys)
            syncedMeetingCount = syncedMeetingIDs.count
            if lastSyncedAt == nil {
                lastSyncedAt = storeSnapshot.lastFullSyncAt
                    ?? storeSnapshot.records.values.map(\.syncedAt).max()
            }
            hydrated = true
        }
        return syncedMeetingIDs.contains(id)
    }

    func currentFormattingOptions() -> MeetingAppleNotesFormatter.Options {
        MeetingAppleNotesFormatter.Options(
            folderName: settingsManager.resolvedAppleNotesFolderName,
            accountName: settingsManager.resolvedAppleNotesAccountName,
            includeTranscript: settingsManager.appleNotesIncludeTranscript
        )
    }

    /// Loads persisted sync counts and checks Automation status without prompting macOS.
    func refreshStatus(queryAccountsIfAuthorized: Bool = true) async {
        let storeSnapshot = await store.snapshot()
        let eligibleSnapshots = await loadAllSnapshots(false)
        let eligibleIDs = Set(eligibleSnapshots.map(\.id))

        let matchedSyncedIDs = Set(storeSnapshot.records.keys).intersection(eligibleIDs)
        syncedMeetingIDs = matchedSyncedIDs
        syncedMeetingCount = matchedSyncedIDs.count
        totalEligibleMeetingCount = eligibleIDs.count
        if lastSyncedAt == nil {
            lastSyncedAt = storeSnapshot.lastFullSyncAt
                ?? storeSnapshot.records.values.map(\.syncedAt).max()
        }
        permissionStatus = await transport.checkPermissionAsync()
        hydrated = true

        if queryAccountsIfAuthorized && permissionStatus == .authorized {
            await refreshAccounts(allowPrompt: false)
        }
        notifyStateChanged()
    }

    func refreshAccounts(allowPrompt: Bool = false) async {
        if !allowPrompt {
            let status = await transport.checkPermissionAsync()
            permissionStatus = status
            guard status == .authorized else {
                notifyStateChanged()
                return
            }
        }
        do {
            let accounts = try await transport.listAccounts()
            availableAccounts = accounts
            permissionStatus = .authorized
            if lastError != nil && permissionStatus == .authorized {
                // Keep non-permission errors intact; only clear stale permission errors.
                if lastError?.contains("permission") == true {
                    lastError = nil
                }
            }
        } catch let error as AppleNotesError where error.isPermissionError {
            permissionStatus = .denied
            lastError = error.localizedDescription
        } catch {
            // Account discovery is best-effort; don't surface noisy errors on passive checks.
            Self.logger.debug("Apple Notes account discovery skipped: \(error.localizedDescription)")
        }
        notifyStateChanged()
    }

    /// Schedules a debounced incremental sync for a single meeting when auto-sync is enabled.
    func scheduleAutoSync(for meetingID: UUID, delay: Duration = .milliseconds(1500)) {
        guard settingsManager.appleNotesSyncEnabled else { return }
        pendingMeetingTasks[meetingID]?.cancel()
        pendingMeetingTasks[meetingID] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.pendingMeetingTasks.removeValue(forKey: meetingID)
            guard self.settingsManager.appleNotesSyncEnabled else { return }
            _ = await self.syncMeeting(id: meetingID, force: false)
        }
    }

    /// Schedules a debounced incremental full sync when auto-sync is enabled.
    func scheduleAutoSyncAll(delay: Duration = .seconds(1)) {
        guard settingsManager.appleNotesSyncEnabled else { return }
        pendingAutoSyncAllTask?.cancel()
        pendingAutoSyncAllTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.pendingAutoSyncAllTask = nil
            guard self.settingsManager.appleNotesSyncEnabled else { return }
            _ = await self.syncAllMeetings(force: false)
        }
    }

    /// Reconciles every completed meeting against Apple Notes.
    /// Concurrent callers coalesce cleanly into at most one follow-up pass.
    @discardableResult
    func syncAllMeetings(force: Bool = false) async -> SyncReport {
        if let active = activeFullSyncTask {
            pendingFullSyncForce = (pendingFullSyncForce ?? false) || force
            return await active.value
        }

        let task = Task<SyncReport, Never> { @MainActor [weak self] in
            guard let self else {
                return SyncReport(
                    created: 0, updated: 0, relinked: 0, skipped: 0,
                    failed: 0, total: 0, permissionDenied: false, firstError: nil
                )
            }
            var report = await self.performFullSync(force: force)
            while let nextForce = self.pendingFullSyncForce {
                self.pendingFullSyncForce = nil
                guard !Task.isCancelled else { break }
                report = await self.performFullSync(force: nextForce)
            }
            return report
        }

        activeFullSyncTask = task
        let result = await task.value
        activeFullSyncTask = nil
        return result
    }

    /// Syncs a single meeting to Apple Notes. Works on-demand even when auto-sync is off.
    @discardableResult
    func syncMeeting(id: UUID, force: Bool = false) async -> SingleSyncResult {
        if let active = activeFullSyncTask {
            _ = await active.value
        }
        guard !singleSyncInFlight.contains(id) else {
            return SingleSyncResult(synced: false, skipped: true, action: nil, noteID: nil, errorMessage: nil)
        }
        singleSyncInFlight.insert(id)
        defer { singleSyncInFlight.remove(id) }

        let options = currentFormattingOptions()
        guard let snapshot = await loadSingleSnapshot(id, options.includeTranscript) else {
            return SingleSyncResult(
                synced: false,
                skipped: true,
                action: nil,
                noteID: nil,
                errorMessage: "This meeting isn’t ready to sync yet."
            )
        }

        let formatted = MeetingAppleNotesFormatter.format(snapshot, options: options)
        let existingRecord = await store.record(for: id)
        let accountKey = options.accountName ?? ""

        if !force,
           let existingRecord,
           existingRecord.contentHash == formatted.contentHash,
           existingRecord.folderName == options.folderName,
           existingRecord.accountName == accountKey {
            syncedMeetingIDs.insert(id)
            syncedMeetingCount = max(syncedMeetingCount, syncedMeetingIDs.count)
            notifyStateChanged()
            return SingleSyncResult(
                synced: true,
                skipped: true,
                action: nil,
                noteID: existingRecord.appleNoteID,
                errorMessage: nil
            )
        }

        do {
            let upsert = try await transport.upsertNote(
                meetingID: id,
                folderName: options.folderName,
                accountName: options.accountName,
                existingNoteID: existingRecord?.appleNoteID,
                htmlBody: formatted.htmlBody
            )
            let now = Date()
            let updatedRecord = AppleNotesSyncStore.Record(
                meetingID: id,
                appleNoteID: upsert.noteID,
                folderName: options.folderName,
                accountName: accountKey,
                contentHash: formatted.contentHash,
                syncedAt: now
            )
            await store.upsert(updatedRecord)
            syncedMeetingIDs.insert(id)
            syncedMeetingCount = syncedMeetingIDs.count
            totalEligibleMeetingCount = max(totalEligibleMeetingCount, syncedMeetingCount)
            lastSyncedAt = now
            lastError = nil
            permissionStatus = .authorized
            notifyStateChanged()
            return SingleSyncResult(
                synced: true,
                skipped: false,
                action: upsert.action,
                noteID: upsert.noteID,
                errorMessage: nil
            )
        } catch let error as AppleNotesError {
            if error.isPermissionError {
                permissionStatus = .denied
            }
            lastError = error.localizedDescription
            notifyStateChanged()
            return SingleSyncResult(
                synced: false,
                skipped: false,
                action: nil,
                noteID: nil,
                errorMessage: error.localizedDescription
            )
        } catch {
            lastError = error.localizedDescription
            notifyStateChanged()
            return SingleSyncResult(
                synced: false,
                skipped: false,
                action: nil,
                noteID: nil,
                errorMessage: error.localizedDescription
            )
        }
    }

    /// Opens a meeting's backup note in Apple Notes, syncing it first if needed.
    func openMeetingInAppleNotes(id: UUID) async throws {
        let options = currentFormattingOptions()
        var existingRecord = await store.record(for: id)

        if existingRecord == nil
            || existingRecord?.folderName != options.folderName
            || existingRecord?.accountName != (options.accountName ?? "") {
            let syncResult = await syncMeeting(id: id, force: false)
            if !syncResult.synced {
                throw AppleNotesError.scriptFailed(
                    code: -1,
                    message: syncResult.errorMessage ?? "Could not sync meeting to Apple Notes."
                )
            }
            existingRecord = await store.record(for: id)
        }

        do {
            try await transport.openNote(
                noteID: existingRecord?.appleNoteID,
                meetingID: id,
                folderName: options.folderName,
                accountName: options.accountName
            )
            permissionStatus = .authorized
            notifyStateChanged()
        } catch let error as AppleNotesError where error == .noteNotFound {
            // The note was deleted in Apple Notes; recreate the backup and open it.
            let recreated = await syncMeeting(id: id, force: true)
            guard recreated.synced else {
                throw AppleNotesError.scriptFailed(
                    code: -1,
                    message: recreated.errorMessage ?? "Could not recreate note in Apple Notes."
                )
            }
            try await transport.openNote(
                noteID: recreated.noteID,
                meetingID: id,
                folderName: options.folderName,
                accountName: options.accountName
            )
            permissionStatus = .authorized
            notifyStateChanged()
        } catch let error as AppleNotesError {
            if error.isPermissionError {
                permissionStatus = .denied
                lastError = error.localizedDescription
                notifyStateChanged()
            }
            throw error
        }
    }

    /// Opens the configured backup folder in Apple Notes.
    func openBackupFolderInAppleNotes() async throws {
        let options = currentFormattingOptions()
        do {
            try await transport.openFolder(
                folderName: options.folderName,
                accountName: options.accountName
            )
            permissionStatus = .authorized
            notifyStateChanged()
        } catch let error as AppleNotesError {
            if error.isPermissionError {
                permissionStatus = .denied
                lastError = error.localizedDescription
                notifyStateChanged()
            }
            throw error
        }
    }

    func openAutomationPrivacySettings() {
        NSWorkspace.shared.open(LiveAppleNotesAutomationClient.automationSettingsURL)
    }

    /// Cancels pending syncs and clears the local sync index on Clear Workspace.
    /// Intentionally never deletes notes from Apple Notes since they serve as a backup.
    func resetForWorkspaceClear() async {
        pendingAutoSyncAllTask?.cancel()
        pendingAutoSyncAllTask = nil
        for (_, task) in pendingMeetingTasks {
            task.cancel()
        }
        pendingMeetingTasks.removeAll()
        pendingFullSyncForce = nil
        activeFullSyncTask?.cancel()
        _ = await activeFullSyncTask?.value
        activeFullSyncTask = nil

        await store.reset()
        isSyncing = false
        progressCompleted = 0
        progressTotal = 0
        syncedMeetingCount = 0
        totalEligibleMeetingCount = 0
        lastSyncedAt = nil
        lastSyncSummary = nil
        lastError = nil
        syncedMeetingIDs = []
        notifyStateChanged()
    }

    // MARK: - Private Full Sync Engine

    private func performFullSync(force: Bool) async -> SyncReport {
        isSyncing = true
        progressCompleted = 0
        progressTotal = 0
        lastError = nil
        notifyStateChanged()

        defer {
            isSyncing = false
            notifyStateChanged()
        }

        let options = currentFormattingOptions()
        let accountKey = options.accountName ?? ""
        let snapshots = await loadAllSnapshots(options.includeTranscript)
        let storeSnapshot = await store.snapshot()

        let eligibleIDs = Set(snapshots.map(\.id))
        totalEligibleMeetingCount = snapshots.count
        var syncedIDs = Set(storeSnapshot.records.keys).intersection(eligibleIDs)
        syncedMeetingIDs = syncedIDs
        syncedMeetingCount = syncedIDs.count

        struct PendingItem {
            let snapshot: MeetingAppleNotesSnapshot
            let formatted: MeetingAppleNotesFormatter.FormattedNote
            let existingNoteID: String?
        }

        var workItems: [PendingItem] = []
        var skipped = 0

        for snapshot in snapshots {
            let formatted = MeetingAppleNotesFormatter.format(snapshot, options: options)
            let existing = storeSnapshot.records[snapshot.id]
            let isUpToDate = !force
                && existing != nil
                && existing?.contentHash == formatted.contentHash
                && existing?.folderName == options.folderName
                && existing?.accountName == accountKey
            if isUpToDate {
                skipped += 1
            } else {
                workItems.append(
                    PendingItem(
                        snapshot: snapshot,
                        formatted: formatted,
                        existingNoteID: existing?.appleNoteID
                    )
                )
            }
        }

        progressTotal = workItems.count
        notifyStateChanged()

        if workItems.isEmpty {
            let now = Date()
            await store.setLastFullSyncAt(now)
            lastSyncedAt = now
            permissionStatus = await transport.checkPermissionAsync()
            let report = SyncReport(
                created: 0,
                updated: 0,
                relinked: 0,
                skipped: skipped,
                failed: 0,
                total: snapshots.count,
                permissionDenied: false,
                firstError: nil
            )
            lastSyncSummary = report.summaryText
            return report
        }

        var created = 0
        var updated = 0
        var relinked = 0
        var failed = 0
        var permissionDenied = false
        var firstError: String?

        for item in workItems {
            if Task.isCancelled { break }

            do {
                let result = try await transport.upsertNote(
                    meetingID: item.snapshot.id,
                    folderName: options.folderName,
                    accountName: options.accountName,
                    existingNoteID: item.existingNoteID,
                    htmlBody: item.formatted.htmlBody
                )
                let now = Date()
                let record = AppleNotesSyncStore.Record(
                    meetingID: item.snapshot.id,
                    appleNoteID: result.noteID,
                    folderName: options.folderName,
                    accountName: accountKey,
                    contentHash: item.formatted.contentHash,
                    syncedAt: now
                )
                await store.upsert(record)
                syncedIDs.insert(item.snapshot.id)
                syncedMeetingIDs = syncedIDs
                syncedMeetingCount = syncedIDs.count
                permissionStatus = .authorized

                switch result.action {
                case .created: created += 1
                case .updated: updated += 1
                case .relinked: relinked += 1
                }
            } catch let error as AppleNotesError where error.isPermissionError {
                permissionDenied = true
                permissionStatus = .denied
                firstError = error.localizedDescription
                lastError = error.localizedDescription
                failed += 1
                progressCompleted += 1
                notifyStateChanged()
                break
            } catch {
                failed += 1
                if firstError == nil {
                    firstError = error.localizedDescription
                }
                Self.logger.warning(
                    "Apple Notes backup failed for meeting \(item.snapshot.id.uuidString): \(error.localizedDescription)"
                )
            }

            progressCompleted += 1
            notifyStateChanged()
        }

        let now = Date()
        if !permissionDenied {
            await store.setLastFullSyncAt(now)
            lastSyncedAt = now
        }
        lastError = firstError

        if permissionStatus == .authorized && availableAccounts.isEmpty {
            await refreshAccounts(allowPrompt: false)
        }

        let report = SyncReport(
            created: created,
            updated: updated,
            relinked: relinked,
            skipped: skipped,
            failed: failed,
            total: snapshots.count,
            permissionDenied: permissionDenied,
            firstError: firstError
        )
        lastSyncSummary = report.summaryText
        return report
    }

    private func notifyStateChanged() {
        onStateChanged?()
        NotificationCenter.default.post(name: .appleNotesSyncStateChanged, object: nil)
    }

    // MARK: - SwiftData Snapshot Loaders

    private struct RawMeetingRow: Sendable {
        let id: UUID
        let title: String
        let startedAt: Date
        let endedAt: Date?
        let durationSeconds: TimeInterval
        let wordCount: Int
        let detectedApp: String?
        let folderID: String?
        let organizerName: String?
        let attendeeNames: [String]
        let conferencingURL: String?
        let summary: String?
        let enhancedNotes: String?
        let userNotes: String?
        let postMeetingNotes: String?
        let actionItems: [MeetingActionItem]
        let bookmarks: [MeetingBookmark]
        let markdownPath: String?
        let refinedTranscriptPath: String?
        let isActive: Bool
    }

    private static func fetchAllMeetingSnapshots(
        dataStore: DataStore,
        folderStore: MeetingFolderStore,
        includeTranscript: Bool
    ) async -> [MeetingAppleNotesSnapshot] {
        let folderNamesByID = Dictionary(
            uniqueKeysWithValues: folderStore.folders.map { ($0.id, $0.name) }
        )
        let descriptor = FetchDescriptor<MeetingEntry>(
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        let rows = await dataStore.fetchMappedInBackground(descriptor) { entry in
            RawMeetingRow(
                id: entry.id,
                title: entry.displayTitle,
                startedAt: entry.startedAt,
                endedAt: entry.endedAt,
                durationSeconds: entry.durationSeconds,
                wordCount: entry.wordCount,
                detectedApp: entry.detectedApp,
                folderID: entry.folderID,
                organizerName: entry.organizerName,
                attendeeNames: entry.attendeeNames,
                conferencingURL: entry.conferencingURL,
                summary: entry.summary,
                enhancedNotes: entry.enhancedNotes,
                userNotes: entry.userNotes,
                postMeetingNotes: entry.postMeetingNotes,
                actionItems: entry.actionItems,
                bookmarks: entry.bookmarks,
                markdownPath: entry.markdownPath,
                refinedTranscriptPath: entry.refinedTranscriptPath,
                isActive: entry.activeJSONLPath != nil || entry.offlineSyncOnly == true || entry.syncDeletedAt != nil
            )
        }

        let completedRows = rows.filter { !$0.isActive }
        return await Task.detached(priority: .utility) {
            completedRows.map { row in
                Self.makeSnapshot(
                    from: row,
                    folderNamesByID: folderNamesByID,
                    includeTranscript: includeTranscript
                )
            }
        }.value
    }

    private static func fetchSingleMeetingSnapshot(
        id: UUID,
        dataStore: DataStore,
        folderStore: MeetingFolderStore,
        includeTranscript: Bool
    ) async -> MeetingAppleNotesSnapshot? {
        let folderNamesByID = Dictionary(
            uniqueKeysWithValues: folderStore.folders.map { ($0.id, $0.name) }
        )
        let descriptor = FetchDescriptor<MeetingEntry>(
            predicate: #Predicate { $0.id == id }
        )
        let rows = await dataStore.fetchMappedInBackground(descriptor) { entry in
            RawMeetingRow(
                id: entry.id,
                title: entry.displayTitle,
                startedAt: entry.startedAt,
                endedAt: entry.endedAt,
                durationSeconds: entry.durationSeconds,
                wordCount: entry.wordCount,
                detectedApp: entry.detectedApp,
                folderID: entry.folderID,
                organizerName: entry.organizerName,
                attendeeNames: entry.attendeeNames,
                conferencingURL: entry.conferencingURL,
                summary: entry.summary,
                enhancedNotes: entry.enhancedNotes,
                userNotes: entry.userNotes,
                postMeetingNotes: entry.postMeetingNotes,
                actionItems: entry.actionItems,
                bookmarks: entry.bookmarks,
                markdownPath: entry.markdownPath,
                refinedTranscriptPath: entry.refinedTranscriptPath,
                isActive: entry.activeJSONLPath != nil || entry.offlineSyncOnly == true || entry.syncDeletedAt != nil
            )
        }
        guard let row = rows.first(where: { !$0.isActive }) else {
            return nil
        }
        return await Task.detached(priority: .utility) {
            Self.makeSnapshot(
                from: row,
                folderNamesByID: folderNamesByID,
                includeTranscript: includeTranscript
            )
        }.value
    }

    nonisolated private static func makeSnapshot(
        from row: RawMeetingRow,
        folderNamesByID: [String: String],
        includeTranscript: Bool
    ) -> MeetingAppleNotesSnapshot {
        let transcript: String?
        if includeTranscript {
            let path = row.refinedTranscriptPath ?? row.markdownPath
            transcript = WorkspaceQueryEngine.loadMeetingTranscript(markdownPath: path)
        } else {
            transcript = nil
        }

        let resolvedFolderName = row.folderID.flatMap { folderNamesByID[$0] }

        return MeetingAppleNotesSnapshot(
            id: row.id,
            title: row.title,
            startedAt: row.startedAt,
            endedAt: row.endedAt,
            durationSeconds: row.durationSeconds,
            wordCount: row.wordCount,
            detectedApp: row.detectedApp,
            folderName: resolvedFolderName,
            organizerName: row.organizerName,
            attendeeNames: row.attendeeNames,
            conferencingURL: row.conferencingURL,
            summary: row.summary,
            enhancedNotes: row.enhancedNotes,
            userNotes: row.userNotes,
            postMeetingNotes: row.postMeetingNotes,
            actionItems: row.actionItems,
            bookmarks: row.bookmarks,
            transcript: transcript
        )
    }
}
