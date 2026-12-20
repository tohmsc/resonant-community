import Foundation
import ObjCExceptionCatcher
import SQLite3
import SwiftData

typealias MeetingDeletionCommit = @Sendable ([UUID], () throws -> Void) throws -> Void

/// Single ModelContainer for all persistent data.
@MainActor
final class DataStore {
    private struct StoreUnavailableError: LocalizedError {
        var errorDescription: String? { "Persistence store is not ready" }
    }

    private struct BackgroundFetchResolutionError: LocalizedError {
        let expectedCount: Int
        let resolvedCount: Int

        var errorDescription: String? {
            "Background fetch resolved \(resolvedCount) of \(expectedCount) persisted models"
        }
    }

    private struct PersistenceObjectiveCException: LocalizedError, Sendable {
        let operation: String
        let name: String
        let reason: String?

        var errorDescription: String? {
            if let reason, !reason.isEmpty {
                return "Objective-C exception during \(operation): \(name) (\(reason))"
            }
            return "Objective-C exception during \(operation): \(name)"
        }
    }

    private(set) var container: ModelContainer?

    /// `true` after `setup()` completes successfully.
    private(set) var isReady = false

    /// Non-nil when setup failed — callers can surface this to the user.
    private(set) var setupError: Error?

    /// Where this launch moved an unopenable store. History looks empty after
    /// a quarantine, so launch tells the user instead of leaving it a mystery.
    private(set) var quarantinedStoreBackupURL: URL?

    private var inFlightSetupTask: Task<Void, Never>?

    /// Tests inject an isolated URL so persistence behavior can be exercised
    /// without sharing the user's application-support store.
    private let storeURLOverride: URL?
    /// Test seam executed after obsolete rows are staged for deletion but
    /// before the transaction saves. Throwing proves rollback/retry behavior.
    private let obsoletePunctuationRetirementPreSaveHook: (() throws -> Void)?
    private let containerOpener: @Sendable (URL) async throws -> ModelContainer
    /// Test seam executed before `delete` / `performBackgroundWrite` commits.
    var preSaveHookForTesting: (@Sendable (_ operation: String) throws -> Void)?
    /// Test seam executed before `fetchChecked` reads from the main context.
    var preFetchHookForTesting: (@Sendable (_ operation: String) throws -> Void)?
    /// Test seam to isolate meeting file/overlay cleanup to a temporary app-support root.
    var appSupportRootOverrideForTesting: URL?
    /// Test seam executed before removing each refined meeting overlay file.
    var beforeRemoveMeetingOverlayHookForTesting: (@Sendable (_ url: URL) throws -> Void)?
    /// Test seam returning `true` to simulate an abrupt process exit immediately after
    /// SwiftData `context.save()` commits and BEFORE `StagedFileRemoval.finalize()` /
    /// `markCommitted()` executes (leaving `manifest.json` in `.staging` on disk).
    var simulatePostCommitCrashBeforeFinalizeForTesting: (@Sendable (_ operation: String) -> Bool)?

    private(set) var obsoletePunctuationRetirementCompleted = false
    private(set) var retiredObsoletePunctuationRowCount = 0
    /// Records whether the most recent `purgeOldEntries` deleted at least one feed-visible entry
    /// (`MeetingEntry`, `DictationEntry`, or `MemoEntry`) so callers can skip redundant feed reloads.
    private(set) var lastPurgeDeletedFeedEntries = false

    init(
        storeURLOverride: URL? = nil,
        obsoletePunctuationRetirementPreSaveHook: (() throws -> Void)? = nil,
        containerOpener: (@Sendable (URL) async throws -> ModelContainer)? = nil
    ) {
        self.storeURLOverride = storeURLOverride
        self.obsoletePunctuationRetirementPreSaveHook = obsoletePunctuationRetirementPreSaveHook
        self.containerOpener = containerOpener ?? { url in
            try await Self.openContainerOffMain(at: url)
        }
    }

    private nonisolated static func makeStoreSchema() -> Schema {
        Schema([
            DictationEntry.self,
            MemoEntry.self,
            DictionaryWord.self,
            LearnedContextEntity.self,
            LearnedStyleProfile.self,
            LearnedFormatPreference.self,
            DictationCorrectionEvent.self,
            PersonalizationOutcome.self,
            JournalDay.self,
            MeetingEntry.self,
            AmbientContextSnapshot.self,
        ])
    }

    nonisolated static func storeFamilyURLs(for storeURL: URL) -> [URL] {
        [
            storeURL,
            URL(fileURLWithPath: storeURL.path + "-shm"),
            URL(fileURLWithPath: storeURL.path + "-wal"),
        ]
    }

    /// SQLite needs headroom for its journal; below this an open fails for
    /// reasons that have nothing to do with the store's integrity.
    nonisolated static let minimumFreeBytesForStoreOpen: Int64 = 20 * 1024 * 1024

    nonisolated static func volumeIsOutOfSpace(for storeURL: URL) -> Bool {
        let directory = storeURL.deletingLastPathComponent()
        guard let values = try? directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ), let available = values.volumeAvailableCapacityForImportantUsage else {
            return false
        }
        return available < minimumFreeBytesForStoreOpen
    }

    @discardableResult
    nonisolated static func quarantineCorruptStoreFamily(
        at storeURL: URL,
        fileManager: FileManager = .default,
        timestamp: Int = Int(Date().timeIntervalSince1970)
    ) -> URL? {
        let backupBaseURL = storeURL.deletingLastPathComponent()
            .appendingPathComponent("Resonant-corrupt-\(timestamp).store")

        var movedAnyFile = false
        for sourceURL in storeFamilyURLs(for: storeURL) {
            guard fileManager.fileExists(atPath: sourceURL.path) else { continue }
            let suffix = String(sourceURL.path.dropFirst(storeURL.path.count))
            let destinationURL = URL(fileURLWithPath: backupBaseURL.path + suffix)
            do {
                try fileManager.moveItem(at: sourceURL, to: destinationURL)
                movedAnyFile = true
            } catch {
                continue
            }
        }

        return movedAnyFile ? backupBaseURL : nil
    }

    nonisolated static func saveContext(
        _ context: ModelContext,
        operation: String
    ) throws {
        guard context.hasChanges else { return }

        var thrownError: Error?
        let exception = ObjCTryCatch {
            do {
                try context.save()
            } catch {
                thrownError = error
            }
        }

        if let thrownError {
            throw thrownError
        }

        guard let exception else { return }

        _ = ObjCTryCatch {
            context.rollback()
        }

        throw PersistenceObjectiveCException(
            operation: operation,
            name: exception.name.rawValue,
            reason: exception.reason
        )
    }

    private func reportPersistenceFailure(
        _ error: Error,
        breadcrumbMessage: String,
        logMessage: String,
        operation: String
    ) {
        let diagnosticContext: [String: Any]
        if let exception = error as? PersistenceObjectiveCException {
            diagnosticContext = [
                "operation": exception.operation,
                "exception_name": exception.name,
                "exception_reason": exception.reason ?? "",
            ]
            SentryManager.shared.captureException(error, context: diagnosticContext)
        } else {
            diagnosticContext = SentryManager.shared.diagnosticContext(
                for: error,
                extras: ["operation": operation]
            )
        }

        SentryManager.shared.addBreadcrumb(
            category: "persistence",
            message: breadcrumbMessage,
            level: .error,
            data: diagnosticContext
        )
        print("[DataStore] \(logMessage): \(error)")
    }

    nonisolated static func openContainerOffMain(at storeURL: URL) async throws -> ModelContainer {
        try await Task.detached(priority: .userInitiated) {
            do {
                try FileManager.default.createDirectory(
                    at: storeURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
            } catch {
                // Let ModelContainer surface the underlying directory/open failure.
            }
            let schema = Self.makeStoreSchema()
            let config = ModelConfiguration(
                schema: schema,
                url: storeURL,
                allowsSave: true
            )
            return try ModelContainer(for: schema, configurations: config)
        }.value
    }

    func setup() async {
        if let inFlightSetupTask {
            await inFlightSetupTask.value
            if isReady && !obsoletePunctuationRetirementCompleted {
                retireObsoletePunctuationPreferences()
            }
            return
        }
        guard !isReady else {
            if !obsoletePunctuationRetirementCompleted {
                retireObsoletePunctuationPreferences()
            }
            return
        }
        let task = Task { @MainActor [weak self] in
            defer { self?.inFlightSetupTask = nil }
            await self?.performSetup()
        }
        inFlightSetupTask = task
        await task.value
    }

    private func performSetup() async {
        setupError = nil
        container = nil
        let store = Self.resolvedStoreURL(override: storeURLOverride)

        do {
            container = try await containerOpener(store)
            isReady = true
            setupError = nil
            retireObsoletePunctuationPreferences()
            Self.scheduleSQLiteIndexCreation(at: store)
        } catch {
            isReady = false
            container = nil
            SentryManager.shared.captureException(error, context: ["source": "DataStore.setup"])
            print("[DataStore] Failed to create container: \(error)")
            setupError = error

            // Quarantine hides the user's whole history, so it is reserved for
            // a store that stays unopenable. A full disk or a momentary file
            // lock fails the same way and must leave the store where it is.
            let outOfSpace = await Task.detached(priority: .userInitiated) {
                Self.volumeIsOutOfSpace(for: store)
            }.value
            guard !outOfSpace else {
                print("[DataStore] Volume is out of space — leaving store in place")
                return
            }
            try? await Task.sleep(for: .milliseconds(300))
            do {
                container = try await containerOpener(store)
                isReady = true
                setupError = nil
                retireObsoletePunctuationPreferences()
                Self.scheduleSQLiteIndexCreation(at: store)
                return
            } catch {
                container = nil
            }

            // Attempt recovery: quarantine the main SQLite file plus WAL/SHM sidecars
            // before retrying with a fresh container.
            quarantinedStoreBackupURL = await Task.detached(priority: .userInitiated) {
                Self.quarantineCorruptStoreFamily(at: store)
            }.value

            do {
                container = try await containerOpener(store)
                isReady = true
                setupError = nil
                retireObsoletePunctuationPreferences()
                Self.scheduleSQLiteIndexCreation(at: store)
                print("[DataStore] Recovery succeeded — created fresh store (old data backed up)")
            } catch {
                isReady = false
                container = nil
                SentryManager.shared.captureException(error, context: ["source": "DataStore.setup.recovery"])
                print("[DataStore] Recovery also failed: \(error)")
                setupError = error
            }
        }
    }

    /// Retires only the inert legacy global punctuation category. The delete
    /// and in-memory ModelContext reconciliation are one save transaction; a
    /// failure rolls back and leaves completion false so the next setup retries.
    /// Re-running after success is harmless because the predicate finds zero
    /// rows and still completes normally.
    private func retireObsoletePunctuationPreferences() {
        guard let context else { return }
        let previousAutosave = context.autosaveEnabled
        context.autosaveEnabled = false
        defer { context.autosaveEnabled = previousAutosave }

        do {
            let descriptor = FetchDescriptor<LearnedFormatPreference>(
                predicate: #Predicate { $0.categoryRaw == "punctuation" }
            )
            let obsoleteRows = try context.fetch(descriptor)
            obsoleteRows.forEach(context.delete)
            try obsoletePunctuationRetirementPreSaveHook?()
            try Self.saveContext(
                context,
                operation: "retire_obsolete_punctuation_preferences"
            )
            retiredObsoletePunctuationRowCount = obsoleteRows.count
            obsoletePunctuationRetirementCompleted = true
        } catch {
            context.rollback()
            retiredObsoletePunctuationRowCount = 0
            obsoletePunctuationRetirementCompleted = false
            reportPersistenceFailure(
                error,
                breadcrumbMessage: "obsolete_punctuation_retirement_failed",
                logMessage: "Obsolete punctuation retirement failed; will retry",
                operation: "retire_obsolete_punctuation_preferences"
            )
        }
    }

    var context: ModelContext? { container?.mainContext }

    // MARK: - Generic CRUD

    @discardableResult
    func save<T: PersistentModel>(_ model: T) async -> Bool {
        guard let ctx = context else { return false }
        ctx.insert(model)
        do {
            try Self.saveContext(ctx, operation: "main_context_insert_save")
            return true
        } catch {
            reportPersistenceFailure(
                error,
                breadcrumbMessage: "save_failed",
                logMessage: "Save failed after insert",
                operation: "main_context_insert_save"
            )
            return false
        }
    }

    @discardableResult
    func delete<T: PersistentModel>(
        _ model: T,
        commit: (() throws -> Void) throws -> Void = { try $0() }
    ) async -> Bool {
        guard let ctx = context else { return false }
        do {
            try Self.saveContext(ctx, operation: "before_main_context_delete")
            try commit {
                ctx.delete(model)
                do {
                    try preSaveHookForTesting?("main_context_delete_save")
                    try Self.saveContext(ctx, operation: "main_context_delete_save")
                } catch {
                    ctx.rollback()
                    throw error
                }
            }
            return true
        } catch {
            ctx.rollback()
            reportPersistenceFailure(
                error,
                breadcrumbMessage: "delete_failed",
                logMessage: "Save failed after delete",
                operation: "main_context_delete_save"
            )
            return false
        }
    }

    func fetch<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) -> [T] {
        guard let ctx = context else { return [] }
        return (try? ctx.fetch(descriptor)) ?? []
    }

    /// Checked main-context fetch that distinguishes confirmed absence (`[]`) from an
    /// unavailable `ModelContext` or fetch failure (throws).
    func fetchChecked<T: PersistentModel>(
        _ descriptor: FetchDescriptor<T>,
        operation: String = "main_context_checked_fetch"
    ) throws -> [T] {
        guard let ctx = context else { throw StoreUnavailableError() }
        do {
            try preFetchHookForTesting?(operation)
            return try ctx.fetch(descriptor)
        } catch {
            reportPersistenceFailure(
                error,
                breadcrumbMessage: "checked_fetch_failed",
                logMessage: "Checked fetch failed",
                operation: operation
            )
            throw error
        }
    }

    /// Like `fetch(_:)`, but throws when the store is unavailable or the read fails
    /// so callers that mutate dependent stores never mistake a read failure for `[]`.
    func fetchThrowing<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) throws -> [T] {
        guard let ctx = context else { throw StoreUnavailableError() }
        return try ctx.fetch(descriptor)
    }

    /// Recovery must distinguish a confirmed absence from an unavailable or
    /// failed read; treating either error as `[]` can duplicate an entry whose
    /// transaction marker already carries a stable ID.
    func fetchForRecovery<T: PersistentModel>(
        _ descriptor: FetchDescriptor<T>
    ) throws -> [T] {
        guard let ctx = context else { throw StoreUnavailableError() }
        do {
            return try ctx.fetch(descriptor)
        } catch {
            reportPersistenceFailure(
                error,
                breadcrumbMessage: "recovery_fetch_failed",
                logMessage: "Recovery fetch failed",
                operation: "main_context_recovery_fetch"
            )
            throw error
        }
    }

    /// Fetch on a background context to avoid blocking the main thread.
    /// Returns persistent identifiers that can be resolved on the main context.
    func fetchInBackground<T: PersistentModel>(
        _ descriptor: FetchDescriptor<T>
    ) async -> [T] {
        guard let container else { return [] }
        let ids: [PersistentIdentifier] = await Task.detached {
            let bgContext = ModelContext(container)
            bgContext.autosaveEnabled = false
            return (try? bgContext.fetch(descriptor).map(\.persistentModelID)) ?? []
        }.value
        // Resolve on main context (cheap — models are already cached by SQLite)
        guard let ctx = context else { return [] }
        return ids.compactMap { ctx.model(for: $0) as? T }
    }

    func fetchInBackgroundChecked<T: PersistentModel>(
        _ descriptor: FetchDescriptor<T>
    ) async throws -> [T] {
        do {
            guard let container else { throw StoreUnavailableError() }
            let ids: [PersistentIdentifier] = try await Task.detached {
                let bgContext = ModelContext(container)
                bgContext.autosaveEnabled = false
                return try bgContext.fetch(descriptor).map(\.persistentModelID)
            }.value
            guard let ctx = context else { throw StoreUnavailableError() }
            let models = ids.compactMap { ctx.model(for: $0) as? T }
            guard models.count == ids.count else {
                throw BackgroundFetchResolutionError(
                    expectedCount: ids.count,
                    resolvedCount: models.count
                )
            }
            return models
        } catch {
            reportPersistenceFailure(
                error,
                breadcrumbMessage: "checked_background_fetch_failed",
                logMessage: "Checked background fetch failed",
                operation: "checked_background_fetch"
            )
            throw error
        }
    }

    /// Count rows on a background context without materializing models.
    func countInBackground<T: PersistentModel>(
        _ descriptor: FetchDescriptor<T>
    ) async -> Int {
        guard let container else { return 0 }
        return await Task.detached(priority: .userInitiated) {
            let bgContext = ModelContext(container)
            bgContext.autosaveEnabled = false
            return (try? bgContext.fetchCount(descriptor)) ?? 0
        }.value
    }

    /// Fetch on a background context and map directly into Sendable snapshots.
    /// This avoids resolving SwiftData models on the main context just to serialize them.
    func fetchMappedInBackground<T: PersistentModel, Result: Sendable>(
        _ descriptor: FetchDescriptor<T>,
        map: @escaping @Sendable (T) -> Result
    ) async -> [Result] {
        guard let container else { return [] }
        return await Task.detached(priority: .userInitiated) {
            let bgContext = ModelContext(container)
            bgContext.autosaveEnabled = false
            let models = (try? bgContext.fetch(descriptor)) ?? []
            return models.map(map)
        }.value
    }

    /// Checked background mapped fetch that distinguishes an empty table (`[]`) from
    /// an unavailable container or SwiftData fetch error (throws). Wired through
    /// `preFetchHookForTesting` for deterministic fault injection.
    func fetchMappedInBackgroundChecked<T: PersistentModel, Result: Sendable>(
        _ descriptor: FetchDescriptor<T>,
        operation: String = "background_checked_fetch",
        map: @escaping @Sendable (T) -> Result
    ) async throws -> [Result] {
        let preFetchHook = preFetchHookForTesting
        do {
            guard let container else { throw StoreUnavailableError() }
            return try await Task.detached(priority: .userInitiated) {
                try preFetchHook?(operation)
                let bgContext = ModelContext(container)
                bgContext.autosaveEnabled = false
                let models = try bgContext.fetch(descriptor)
                return models.map(map)
            }.value
        } catch {
            reportPersistenceFailure(
                error,
                breadcrumbMessage: "checked_background_mapped_fetch_failed",
                logMessage: "Checked background mapped fetch failed",
                operation: operation
            )
            throw error
        }
    }

    /// Runs a write transaction on a background ModelContext and saves it before returning.
    /// The closure must only capture Sendable values.
    func performBackgroundWrite<Result: Sendable>(
        priority: TaskPriority = .utility,
        _ body: @escaping @Sendable (ModelContext) throws -> Result
    ) async -> Result? {
        guard let container else { return nil }

        let preSaveHook = preSaveHookForTesting
        do {
            return try await Task.detached(priority: priority) {
                let bgContext = ModelContext(container)
                bgContext.autosaveEnabled = false
                let result = try body(bgContext)
                try preSaveHook?("background_write_save")
                try Self.saveContext(bgContext, operation: "background_write_save")
                return result
            }.value
        } catch {
            reportPersistenceFailure(
                error,
                breadcrumbMessage: "background_write_failed",
                logMessage: "performBackgroundWrite failed",
                operation: "background_write_save"
            )
            return nil
        }
    }

    @discardableResult
    func saveChanges() -> Bool {
        guard let ctx = context else { return false }
        do {
            try preSaveHookForTesting?("main_context_save_changes")
            try Self.saveContext(ctx, operation: "main_context_save_changes")
            return true
        } catch {
            reportPersistenceFailure(
                error,
                breadcrumbMessage: "save_changes_failed",
                logMessage: "saveChanges failed",
                operation: "main_context_save_changes"
            )
            return false
        }
    }

    func dictationEntry(id: UUID) -> DictationEntry? {
        var descriptor = FetchDescriptor<DictationEntry>(
            predicate: #Predicate { $0.id == id }
        )
        descriptor.fetchLimit = 1
        return fetch(descriptor).first
    }

    func memoEntry(id: UUID) -> MemoEntry? {
        var descriptor = FetchDescriptor<MemoEntry>(
            predicate: #Predicate { $0.id == id }
        )
        descriptor.fetchLimit = 1
        return fetch(descriptor).first
    }

    /// Checked memo lookup distinguishing confirmed absence (`nil`) from an unavailable
    /// `ModelContext` or SwiftData fetch error (throws).
    func memoEntryChecked(id: UUID) throws -> MemoEntry? {
        var descriptor = FetchDescriptor<MemoEntry>(
            predicate: #Predicate { $0.id == id }
        )
        descriptor.fetchLimit = 1
        return try fetchChecked(descriptor, operation: "main_context_memo_lookup").first
    }

    func meetingEntry(id: UUID) -> MeetingEntry? {
        var descriptor = FetchDescriptor<MeetingEntry>(
            predicate: #Predicate { $0.id == id }
        )
        descriptor.fetchLimit = 1
        return fetch(descriptor).first
    }

    func journalDay(on date: Date) -> JournalDay? {
        let start = Calendar.current.startOfDay(for: date)
        let end = Calendar.current.date(byAdding: .day, value: 1, to: start) ?? start
        var descriptor = FetchDescriptor<JournalDay>(
            predicate: #Predicate { $0.date >= start && $0.date < end }
        )
        descriptor.fetchLimit = 1
        return fetch(descriptor).first
    }

    func recentDictationTexts(bundleId: String?, appName: String?, limit: Int = 5) -> [String] {
        var descriptor = FetchDescriptor<DictationEntry>(
            sortBy: [SortDescriptor(\.date, order: .reverse)]
        )
        descriptor.fetchLimit = max(limit * 4, limit)

        let entries = fetch(descriptor)
        let normalizedBundleId = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedAppName = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var results: [String] = []
        var seen = Set<String>()

        for entry in entries {
            let entryBundleId = entry.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let entryAppName = entry.appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            let matchesContext = if let normalizedBundleId, !normalizedBundleId.isEmpty {
                entryBundleId == normalizedBundleId
            } else if let normalizedAppName, !normalizedAppName.isEmpty {
                entryAppName == normalizedAppName
            } else {
                true
            }

            guard matchesContext else { continue }

            let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            guard seen.insert(text).inserted else { continue }

            results.append(text)
            if results.count >= limit {
                break
            }
        }

        return results
    }

    // MARK: - Retention cleanup

    struct MeetingFileRemovalSnapshot: Sendable {
        let id: UUID
        let markdownPath: String?
        let originalTranscriptPath: String?
        let refinedTranscriptPath: String?
        let audioPath: String?
        let activeJSONLPath: String?
        let extraOverlayPaths: [String]

        init(
            id: UUID,
            markdownPath: String?,
            originalTranscriptPath: String?,
            refinedTranscriptPath: String?,
            audioPath: String?,
            activeJSONLPath: String?,
            extraOverlayPaths: [String] = []
        ) {
            self.id = id
            self.markdownPath = markdownPath
            self.originalTranscriptPath = originalTranscriptPath
            self.refinedTranscriptPath = refinedTranscriptPath
            self.audioPath = audioPath
            self.activeJSONLPath = activeJSONLPath
            self.extraOverlayPaths = extraOverlayPaths
        }

        var artifactOwnershipSnapshot: MeetingArtifactOwnershipSnapshot {
            MeetingArtifactOwnershipSnapshot(
                id: id,
                markdownPath: markdownPath,
                originalTranscriptPath: originalTranscriptPath,
                refinedTranscriptPath: refinedTranscriptPath,
                audioPath: audioPath,
                activeJSONLPath: activeJSONLPath
            )
        }
    }

    private struct StagedFinalizationError: LocalizedError, Sendable {
        let operation: String
        let failedPaths: [String]

        var errorDescription: String? {
            "Staged file finalization failed during \(operation) for \(failedPaths.count) path(s)"
        }
    }

    private struct StagedReconciliationBlockedError: LocalizedError, Sendable {
        let operation: String
        let report: ReconcileStagedRemovalsReport

        var errorDescription: String? {
            if let reason = report.failureReason {
                return "Staged artifact reconciliation failed before \(operation): \(reason)"
            }
            return "Staged artifact reconciliation left \(report.unresolvedStagingManifestCount) pending restore(s) and \(report.unresolvedCommittedManifestCount) pending commit(s) before \(operation)"
        }
    }

    private struct SimulatedPostCommitCrashError: LocalizedError, Sendable {
        let operation: String
        var errorDescription: String? {
            "Simulated post-commit crash before finalization during \(operation)"
        }
    }

    /// Checked fetch of fresh meeting file snapshots directly from SQLite via a background
    /// context, distinguishing an empty table (`[]`) from an unavailable store or fetch error
    /// (throws). Ensures cross-process edits committed immediately before acquiring
    /// `meeting_artifacts.lock` are observed and never mistaken for an empty ownership snapshot.
    func fetchFreshMeetingFileSnapshotsChecked(
        operation: String = "fetch_meeting_ownership_snapshots"
    ) async throws -> [MeetingFileRemovalSnapshot] {
        try await fetchMappedInBackgroundChecked(
            FetchDescriptor<MeetingEntry>(),
            operation: operation
        ) { entry in
            MeetingFileRemovalSnapshot(
                id: entry.id,
                markdownPath: entry.markdownPath,
                originalTranscriptPath: entry.originalTranscriptPath,
                refinedTranscriptPath: entry.refinedTranscriptPath,
                audioPath: entry.audioPath,
                activeJSONLPath: entry.activeJSONLPath
            )
        }
    }

    /// Checked fetch of the live SwiftData meeting ownership snapshot (live meeting IDs,
    /// normalized live refined paths, and all protected file paths) required by
    /// `MeetingArtifactCoordinator.reconcileStagedRemovals`. Throws on store unavailability
    /// or SwiftData fetch error so reconciliation aborts safely without modifying disk state.
    func fetchMeetingOwnershipSnapshotChecked(
        appSupportRoot: URL? = nil,
        operation: String = "fetch_meeting_ownership_snapshots"
    ) async throws -> MeetingArtifactOwnershipState {
        let snapshots = try await fetchFreshMeetingFileSnapshotsChecked(operation: operation)
        let root = appSupportRoot ?? resolvedAppSupportRoot()
        return MeetingArtifactOwnershipState(
            snapshots: snapshots.map(\.artifactOwnershipSnapshot),
            appSupportRoot: root
        )
    }

    @discardableResult
    func purgeOldEntries(
        olderThan days: Int,
        commitMeetingDeletions: @escaping MeetingDeletionCommit = { _, save in try save() }
    ) async -> Bool {
        lastPurgeDeletedFeedEntries = false
        guard let container else { return false }
        guard days > 0, days < 36500 else { return true }
        let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        let appSupportRoot = resolvedAppSupportRoot()
        let beforeRemoveOverlayHook = beforeRemoveMeetingOverlayHookForTesting
        let preFetchHook = preFetchHookForTesting
        let preSaveHook = preSaveHookForTesting
        let simulatePostCommitCrash = simulatePostCommitCrashBeforeFinalizeForTesting

        do {
            let deletedFeedEntries = try await MeetingArtifactCoordinator.withExclusiveLock(appSupportRoot: appSupportRoot) {
                try await Task.detached(priority: .utility) { () -> Bool in
                    let ctx = ModelContext(container)
                    ctx.autosaveEnabled = false
                    var purgedMemoAudioPaths: [String] = []

                    let allMeetings: [MeetingEntry]
                    let expiredDictations: [DictationEntry]
                    let expiredMemos: [MemoEntry]
                    let expiredAmbient: [AmbientContextSnapshot]
                    let expiredCorrectionEvents: [DictationCorrectionEvent]
                    let expiredOutcomes: [PersonalizationOutcome]

                    do {
                        try preFetchHook?("purge_old_entries_fetch_meetings")
                        allMeetings = try ctx.fetch(FetchDescriptor<MeetingEntry>())

                        let dictDescriptor = FetchDescriptor<DictationEntry>(
                            predicate: #Predicate { $0.date < cutoff }
                        )
                        try preFetchHook?("purge_old_entries_fetch_dictations")
                        expiredDictations = try ctx.fetch(dictDescriptor)

                        let memoDescriptor = FetchDescriptor<MemoEntry>(
                            predicate: #Predicate { $0.date < cutoff }
                        )
                        try preFetchHook?("purge_old_entries_fetch_memos")
                        expiredMemos = try ctx.fetch(memoDescriptor)
                        for memo in expiredMemos {
                            if let audioPath = memo.audioPath {
                                purgedMemoAudioPaths.append(audioPath)
                            }
                        }

                        let ambientDescriptor = FetchDescriptor<AmbientContextSnapshot>(
                            predicate: #Predicate { $0.timestamp < cutoff }
                        )
                        try preFetchHook?("purge_old_entries_fetch_ambient")
                        expiredAmbient = try ctx.fetch(ambientDescriptor)

                        let correctionEventDescriptor = FetchDescriptor<DictationCorrectionEvent>(
                            predicate: #Predicate { $0.timestamp < cutoff }
                        )
                        try preFetchHook?("purge_old_entries_fetch_correction_events")
                        expiredCorrectionEvents = try ctx.fetch(correctionEventDescriptor)

                        let personalizationOutcomeDescriptor = FetchDescriptor<PersonalizationOutcome>(
                            predicate: #Predicate { $0.createdAt < cutoff }
                        )
                        try preFetchHook?("purge_old_entries_fetch_personalization_outcomes")
                        expiredOutcomes = try ctx.fetch(personalizationOutcomeDescriptor)
                    } catch {
                        ctx.rollback()
                        throw error
                    }

                    let expiredMeetings = allMeetings.filter { $0.startedAt < cutoff }
                    let expiredMeetingIDs = Set(expiredMeetings.map(\.id))

                    // Reconcile any crash-interrupted staged directories and orphaned journal
                    // entries using the checked live SwiftData ownership snapshot before staging.
                    let ownershipSnapshots = allMeetings.map { entry in
                        MeetingArtifactOwnershipSnapshot(
                            id: entry.id,
                            markdownPath: entry.markdownPath,
                            originalTranscriptPath: entry.originalTranscriptPath,
                            refinedTranscriptPath: entry.refinedTranscriptPath,
                            audioPath: entry.audioPath,
                            activeJSONLPath: entry.activeJSONLPath
                        )
                    }
                    let ownershipState = MeetingArtifactOwnershipState(
                        snapshots: ownershipSnapshots,
                        appSupportRoot: appSupportRoot
                    )
                    let expiredTargetPaths = ownershipSnapshots
                        .filter { expiredMeetingIDs.contains($0.id) }
                        .reduce(into: Set<String>()) { result, snapshot in
                            result.formUnion(
                                MeetingArtifactOwnershipState.standardizedOwnedPaths(
                                    for: snapshot,
                                    appSupportRoot: appSupportRoot
                                )
                            )
                        }
                    let reconcileReport = MeetingArtifactCoordinator.reconcileStagedRemovalsLocked(
                        appSupportRoot: appSupportRoot,
                        ownershipState: ownershipState,
                        excludedMeetingIDs: expiredMeetingIDs
                    )
                    if reconcileReport.blocksOperation(targetingPaths: expiredTargetPaths) {
                        throw StagedReconciliationBlockedError(
                            operation: "purge_old_entries",
                            report: reconcileReport
                        )
                    }

                    let survivingProtectedFiles = ownershipState.protectedFiles(
                        excludingMeetingIDs: expiredMeetingIDs
                    )

                    let journalEntries = try PendingRefinedOverlayCleanupJournal.entries(
                        forMeetingIDs: expiredMeetingIDs,
                        appSupportRoot: appSupportRoot
                    )
                    let journalEntriesByMeetingID = Dictionary(grouping: journalEntries, by: \.meetingID)

                    // Phase 1: Stage all target meeting files transactionally before mutating SwiftData,
                    // skipping any file owned by a surviving meeting row (case-, symlink-, and inode-aware).
                    let staging = StagedFileRemoval(
                        appSupportRoot: appSupportRoot,
                        operation: .delete(meetingIDs: expiredMeetings.map(\.id))
                    )
                    do {
                        for entry in expiredMeetings {
                            try Self.stageMeetingFiles(
                                meetingID: entry.id,
                                markdownPath: entry.markdownPath,
                                originalTranscriptPath: entry.originalTranscriptPath,
                                refinedTranscriptPath: entry.refinedTranscriptPath,
                                audioPath: entry.audioPath,
                                activeJSONLPath: entry.activeJSONLPath,
                                pendingCleanupJournalEntries: journalEntriesByMeetingID[entry.id] ?? [],
                                survivingProtectedFiles: survivingProtectedFiles,
                                staging: staging,
                                appSupportRoot: appSupportRoot,
                                beforeRemoveOverlayHook: beforeRemoveOverlayHook
                            )
                        }

                        // Phase 2: Commit SwiftData deletions atomically (with sync tombstones for purged meetings).
                        let purgedMeetingIDs = expiredMeetings.map(\.id)
                        try commitMeetingDeletions(purgedMeetingIDs) {
                            expiredDictations.forEach(ctx.delete)
                            expiredMemos.forEach(ctx.delete)
                            expiredAmbient.forEach(ctx.delete)
                            expiredCorrectionEvents.forEach(ctx.delete)
                            expiredOutcomes.forEach(ctx.delete)
                            expiredMeetings.forEach(ctx.delete)

                            try preSaveHook?("purge_old_entries_save")
                            try Self.saveContext(ctx, operation: "purge_old_entries_save")
                        }
                    } catch {
                        ctx.rollback()
                        staging.rollback()
                        throw error
                    }

                    if simulatePostCommitCrash?("purge_old_entries") == true {
                        throw SimulatedPostCommitCrashError(operation: "purge_old_entries")
                    }

                    // Phase 3: Finalize staged deletion (marking manifest committed first and
                    // pruning confirmed-cleaned journal entries BEFORE removing the manifest),
                    // then remove memo audio.
                    let finalizeResult = staging.finalize(
                        protectedFiles: survivingProtectedFiles,
                        journalEntriesToPrune: journalEntries
                    )
                    for audioPath in purgedMemoAudioPaths {
                        Self.removeAppSupportFile(path: audioPath, appSupportRoot: appSupportRoot)
                    }
                    if !finalizeResult.succeeded {
                        throw StagedFinalizationError(
                            operation: "purge_old_entries_finalize",
                            failedPaths: Array(finalizeResult.failedOriginalPaths.union(finalizeResult.failedStagedPaths)).sorted()
                        )
                    }
                    return !expiredMeetings.isEmpty || !expiredDictations.isEmpty || !expiredMemos.isEmpty
                }.value
            }
            lastPurgeDeletedFeedEntries = deletedFeedEntries
            return true
        } catch {
            reportPersistenceFailure(
                error,
                breadcrumbMessage: "purge_old_entries_failed",
                logMessage: "purgeOldEntries save failed",
                operation: "purge_old_entries_save"
            )
            return false
        }
    }

    /// Delete meeting entries with zero duration and zero words, along with their files.
    /// Returns the IDs of deleted meetings so callers can clean up related state (e.g. feed).
    func purgeEmptyMeetings(
        commitMeetingDeletions: MeetingDeletionCommit = { _, save in try save() }
    ) async -> [UUID] {
        guard let ctx = context else { return [] }
        let appSupportRoot = resolvedAppSupportRoot()
        let beforeRemoveOverlayHook = beforeRemoveMeetingOverlayHookForTesting

        do {
            return try await MeetingArtifactCoordinator.withExclusiveLock(appSupportRoot: appSupportRoot) {
                try preFetchHookForTesting?("purge_empty_meetings_fetch_meetings")
                let allMeetings = try ctx.fetch(FetchDescriptor<MeetingEntry>())
                let empty = allMeetings.filter {
                    $0.durationSeconds == 0
                        && $0.wordCount == 0
                        && $0.activeJSONLPath == nil
                        && $0.needsRemoteTranscription != true
                }
                let emptyIDs = Set(empty.map(\.id))

                let freshSnapshots = try await fetchFreshMeetingFileSnapshotsChecked(
                    operation: "purge_empty_meetings_fetch_ownership"
                )
                let ownershipSnapshots = freshSnapshots.map(\.artifactOwnershipSnapshot)
                let ownershipState = MeetingArtifactOwnershipState(
                    snapshots: ownershipSnapshots,
                    appSupportRoot: appSupportRoot
                )
                let emptyTargetPaths = ownershipSnapshots
                    .filter { emptyIDs.contains($0.id) }
                    .reduce(into: Set<String>()) { result, snapshot in
                        result.formUnion(
                            MeetingArtifactOwnershipState.standardizedOwnedPaths(
                                for: snapshot,
                                appSupportRoot: appSupportRoot
                            )
                        )
                    }
                let reconcileReport = await Task.detached(priority: .utility) {
                    MeetingArtifactCoordinator.reconcileStagedRemovalsLocked(
                        appSupportRoot: appSupportRoot,
                        ownershipState: ownershipState,
                        excludedMeetingIDs: emptyIDs
                    )
                }.value
                if reconcileReport.blocksOperation(targetingPaths: emptyTargetPaths) {
                    reportPersistenceFailure(
                        StagedReconciliationBlockedError(
                            operation: "purge_empty_meetings",
                            report: reconcileReport
                        ),
                        breadcrumbMessage: "purge_empty_meetings_reconcile_blocked",
                        logMessage: "purgeEmptyMeetings aborted due to unresolved staged reconciliation",
                        operation: "purge_empty_meetings_reconcile"
                    )
                    return []
                }

                guard !empty.isEmpty else { return [] }

                let freshByID = Dictionary(
                    uniqueKeysWithValues: freshSnapshots.map { ($0.id, $0) }
                )
                // Build a combined ownership snapshot covering both fresh SQLite rows and any
                // main-context meeting paths so no surviving meeting's artifacts are ever staged.
                var mergedOwnershipSnapshots = ownershipSnapshots
                let freshIDs = Set(freshSnapshots.map(\.id))
                for meeting in allMeetings {
                    let mainSnapshot = MeetingArtifactOwnershipSnapshot(
                        id: meeting.id,
                        markdownPath: meeting.markdownPath,
                        originalTranscriptPath: meeting.originalTranscriptPath,
                        refinedTranscriptPath: meeting.refinedTranscriptPath,
                        audioPath: meeting.audioPath,
                        activeJSONLPath: meeting.activeJSONLPath
                    )
                    if !freshIDs.contains(meeting.id) || freshByID[meeting.id]?.artifactOwnershipSnapshot != mainSnapshot {
                        mergedOwnershipSnapshots.append(mainSnapshot)
                    }
                }
                let effectiveOwnershipState = MeetingArtifactOwnershipState(
                    snapshots: mergedOwnershipSnapshots,
                    appSupportRoot: appSupportRoot
                )
                let nonEmptyProtectedFiles = effectiveOwnershipState.protectedFiles(
                    excludingMeetingIDs: emptyIDs
                )

                let allJournalEntries: [PendingRefinedOverlayCleanupEntry]
                do {
                    allJournalEntries = try await Task.detached(priority: .utility) {
                        try PendingRefinedOverlayCleanupJournal.entries(
                            forMeetingIDs: emptyIDs,
                            appSupportRoot: appSupportRoot
                        )
                    }.value
                } catch {
                    reportPersistenceFailure(
                        error,
                        breadcrumbMessage: "purge_empty_meetings_journal_read_failed",
                        logMessage: "purgeEmptyMeetings failed to read pending cleanup journal",
                        operation: "purge_empty_meetings_journal_read"
                    )
                    return []
                }
                let journalEntriesByID = Dictionary(grouping: allJournalEntries, by: \.meetingID)

                struct StagedEmptyMeeting {
                    let meeting: MeetingEntry
                    let staging: StagedFileRemoval
                    let journalEntries: [PendingRefinedOverlayCleanupEntry]
                }

                // Phase 1: Stage each empty meeting's files off-main, skipping any file owned by
                // any surviving non-empty meeting (case-, symlink-, and inode-aware). A failure on
                // one meeting rolls back only that meeting's staging and preserves its DB row.
                var stagedMeetings: [StagedEmptyMeeting] = []
                for meeting in empty {
                    let fresh = freshByID[meeting.id]
                    let meetingJournalEntries = journalEntriesByID[meeting.id] ?? []
                    let activeRefinedPath = fresh?.refinedTranscriptPath ?? meeting.refinedTranscriptPath
                    var extraActivePaths: [String] = []
                    if let localRefined = meeting.refinedTranscriptPath,
                       localRefined != activeRefinedPath {
                        extraActivePaths.append(localRefined)
                    }
                    let snapshot = MeetingFileRemovalSnapshot(
                        id: meeting.id,
                        markdownPath: fresh?.markdownPath ?? meeting.markdownPath,
                        originalTranscriptPath: fresh?.originalTranscriptPath ?? meeting.originalTranscriptPath,
                        refinedTranscriptPath: activeRefinedPath,
                        audioPath: fresh?.audioPath ?? meeting.audioPath,
                        activeJSONLPath: fresh?.activeJSONLPath ?? meeting.activeJSONLPath,
                        extraOverlayPaths: extraActivePaths
                    )
                    let staging = StagedFileRemoval(
                        appSupportRoot: appSupportRoot,
                        operation: .delete(meetingIDs: [meeting.id])
                    )
                    let stageError: Error? = await Task.detached(priority: .utility) {
                        do {
                            try Self.stageMeetingFiles(
                                meetingID: meeting.id,
                                markdownPath: snapshot.markdownPath,
                                originalTranscriptPath: snapshot.originalTranscriptPath,
                                refinedTranscriptPath: snapshot.refinedTranscriptPath,
                                audioPath: snapshot.audioPath,
                                activeJSONLPath: snapshot.activeJSONLPath,
                                extraActiveOverlayPaths: snapshot.extraOverlayPaths,
                                pendingCleanupJournalEntries: meetingJournalEntries,
                                survivingProtectedFiles: nonEmptyProtectedFiles,
                                staging: staging,
                                appSupportRoot: appSupportRoot,
                                beforeRemoveOverlayHook: beforeRemoveOverlayHook
                            )
                            return nil
                        } catch {
                            staging.rollback()
                            return error
                        }
                    }.value

                    if let stageError {
                        reportPersistenceFailure(
                            stageError,
                            breadcrumbMessage: "purge_empty_meetings_file_removal_failed",
                            logMessage: "purgeEmptyMeetings file removal failed",
                            operation: "purge_empty_meetings_file_removal"
                        )
                    } else {
                        stagedMeetings.append(
                            StagedEmptyMeeting(
                                meeting: meeting,
                                staging: staging,
                                journalEntries: meetingJournalEntries
                            )
                        )
                    }
                }

                // If any empty meeting failed staging, it will survive the Phase 2 DB commit.
                // Roll back any staged empty meeting that staged a file shared with a surviving
                // meeting (repeating to fixed point) so no surviving row loses a shared artifact.
                while !stagedMeetings.isEmpty {
                    let candidatePurgeIDs = Set(stagedMeetings.map(\.meeting.id))
                    let survivingWithFailed = effectiveOwnershipState.protectedFiles(
                        excludingMeetingIDs: candidatePurgeIDs
                    )
                    let conflictingIndices = stagedMeetings.indices.filter { idx in
                        stagedMeetings[idx].staging.stagedFileSet.intersects(survivingWithFailed)
                    }
                    guard !conflictingIndices.isEmpty else { break }
                    var toRollback: [StagedFileRemoval] = []
                    for idx in conflictingIndices.reversed() {
                        toRollback.append(stagedMeetings.remove(at: idx).staging)
                    }
                    let stagingsToRollback = toRollback
                    await Task.detached(priority: .utility) {
                        for staging in stagingsToRollback {
                            _ = staging.rollback()
                        }
                    }.value
                }

                guard !stagedMeetings.isEmpty else { return [] }

                // Phase 2: Commit SwiftData deletion for all staged empty meetings (with sync tombstones).
                let purgedIDs = stagedMeetings.map(\.meeting.id)
                do {
                    try Self.saveContext(ctx, operation: "before_empty_meeting_purge")
                    try commitMeetingDeletions(purgedIDs) {
                        for item in stagedMeetings {
                            ctx.delete(item.meeting)
                        }
                        do {
                            try preSaveHookForTesting?("purge_empty_meetings_save")
                            try Self.saveContext(ctx, operation: "purge_empty_meetings_save")
                        } catch {
                            ctx.rollback()
                            throw error
                        }
                    }
                } catch {
                    ctx.rollback()
                    let stagingsToRollback = stagedMeetings.map(\.staging)
                    await Task.detached(priority: .utility) {
                        for staging in stagingsToRollback.reversed() {
                            staging.rollback()
                        }
                    }.value
                    reportPersistenceFailure(
                        error,
                        breadcrumbMessage: "purge_empty_meetings_failed",
                        logMessage: "purgeEmptyMeetings save failed",
                        operation: "purge_empty_meetings_save"
                    )
                    return []
                }

                if simulatePostCommitCrashBeforeFinalizeForTesting?("purge_empty_meetings") == true {
                    return []
                }

                // Phase 3: Finalize staged removals and prune ONLY confirmed-cleaned journal entries
                // BEFORE removing committed manifests.
                let survivingProtectedFiles = effectiveOwnershipState.protectedFiles(
                    excludingMeetingIDs: Set(purgedIDs)
                )
                let finalizationItems = stagedMeetings.map { ($0.staging, $0.journalEntries) }
                let failedFinalizations = await Task.detached(priority: .utility) { () -> [String] in
                    var failedPaths: [String] = []
                    for (staging, entries) in finalizationItems {
                        let result = staging.finalize(
                            protectedFiles: survivingProtectedFiles,
                            journalEntriesToPrune: entries
                        )
                        if !result.succeeded {
                            failedPaths.append(contentsOf: result.failedOriginalPaths)
                            failedPaths.append(contentsOf: result.failedStagedPaths)
                        }
                    }
                    return failedPaths
                }.value
                if !failedFinalizations.isEmpty {
                    reportPersistenceFailure(
                        StagedFinalizationError(
                            operation: "purge_empty_meetings_finalize",
                            failedPaths: failedFinalizations.sorted()
                        ),
                        breadcrumbMessage: "purge_empty_meetings_finalize_failed",
                        logMessage: "purgeEmptyMeetings staged finalization left pending items",
                        operation: "purge_empty_meetings_finalize"
                    )
                }

                print("[DataStore] Purged \(purgedIDs.count) empty meeting(s)")
                return purgedIDs
            }
        } catch {
            reportPersistenceFailure(
                error,
                breadcrumbMessage: "purge_empty_meetings_lock_failed",
                logMessage: "purgeEmptyMeetings lock failed",
                operation: "purge_empty_meetings_lock"
            )
            return []
        }
    }

    @discardableResult
    func clearWorkspaceData(
        commitDeletions: ([UUID], [UUID], () throws -> Void) throws -> Void = { _, _, save in try save() }
    ) async -> Bool {
        guard let ctx = context else { return false }
        let root = resolvedAppSupportRoot()
        let beforeRemoveOverlayHook = beforeRemoveMeetingOverlayHookForTesting

        do {
            return try await MeetingArtifactCoordinator.withExclusiveLock(appSupportRoot: root) {
                let dictations = try ctx.fetch(FetchDescriptor<DictationEntry>())
                let memos = try ctx.fetch(FetchDescriptor<MemoEntry>())
                let journals = try ctx.fetch(FetchDescriptor<JournalDay>())
                let dictionaryWords = try ctx.fetch(FetchDescriptor<DictionaryWord>())
                let entities = try ctx.fetch(FetchDescriptor<LearnedContextEntity>())
                let profiles = try ctx.fetch(FetchDescriptor<LearnedStyleProfile>())
                let formatPreferences = try ctx.fetch(FetchDescriptor<LearnedFormatPreference>())
                let events = try ctx.fetch(FetchDescriptor<DictationCorrectionEvent>())
                let personalizationOutcomes = try ctx.fetch(FetchDescriptor<PersonalizationOutcome>())
                let meetings = try ctx.fetch(FetchDescriptor<MeetingEntry>())

                let freshSnapshots = try await fetchFreshMeetingFileSnapshotsChecked(
                    operation: "clear_workspace_data_fetch_ownership"
                )
                let ownershipSnapshots = freshSnapshots.map(\.artifactOwnershipSnapshot)
                let ownershipState = MeetingArtifactOwnershipState(
                    snapshots: ownershipSnapshots,
                    appSupportRoot: root
                )
                let targetMeetingIDs = Set(meetings.map(\.id))
                let reconcileReport = await Task.detached(priority: .utility) {
                    MeetingArtifactCoordinator.reconcileStagedRemovalsLocked(
                        appSupportRoot: root,
                        ownershipState: ownershipState,
                        excludedMeetingIDs: targetMeetingIDs
                    )
                }.value
                if reconcileReport.blocksOperation(requireAllCommittedResolved: true) {
                    reportPersistenceFailure(
                        StagedReconciliationBlockedError(
                            operation: "clear_workspace_data",
                            report: reconcileReport
                        ),
                        breadcrumbMessage: "clear_workspace_data_reconcile_blocked",
                        logMessage: "clearWorkspaceData aborted due to unresolved staged reconciliation",
                        operation: "clear_workspace_data_reconcile"
                    )
                    return false
                }

                let freshByID = Dictionary(
                    uniqueKeysWithValues: freshSnapshots.map { ($0.id, $0) }
                )
                let meetingSnapshots: [MeetingFileRemovalSnapshot] = meetings.map { meeting in
                    let fresh = freshByID[meeting.id]
                    let activeRefinedPath = fresh?.refinedTranscriptPath ?? meeting.refinedTranscriptPath
                    var extras: [String] = []
                    if let localRefined = meeting.refinedTranscriptPath,
                       localRefined != activeRefinedPath {
                        extras.append(localRefined)
                    }
                    return MeetingFileRemovalSnapshot(
                        id: meeting.id,
                        markdownPath: fresh?.markdownPath ?? meeting.markdownPath,
                        originalTranscriptPath: fresh?.originalTranscriptPath ?? meeting.originalTranscriptPath,
                        refinedTranscriptPath: activeRefinedPath,
                        audioPath: fresh?.audioPath ?? meeting.audioPath,
                        activeJSONLPath: fresh?.activeJSONLPath ?? meeting.activeJSONLPath,
                        extraOverlayPaths: extras
                    )
                }

                // Phase 1: Stage all meeting files, exact-stem overlays, and all journaled
                // pending-cleanup overlays transactionally BEFORE mutating SwiftData. If ANY
                // file fails staging or SwiftData save fails, rollback restores every staged
                // file (audio, `.original.md`, `.md`, `.refined.md`) to its exact original path.
                let staging = StagedFileRemoval(
                    appSupportRoot: root,
                    operation: .delete(meetingIDs: meetings.map(\.id))
                )
                let journalEntries: [PendingRefinedOverlayCleanupEntry] = try await Task.detached(priority: .utility) {
                    do {
                        let allJournalEntries = try PendingRefinedOverlayCleanupJournal.readEntries(
                            appSupportRoot: root
                        )
                        let journalEntriesByMeetingID = Dictionary(grouping: allJournalEntries, by: \.meetingID)
                        var handledMeetingIDs = Set<UUID>()

                        for snapshot in meetingSnapshots {
                            handledMeetingIDs.insert(snapshot.id)
                            try Self.stageMeetingFiles(
                                meetingID: snapshot.id,
                                markdownPath: snapshot.markdownPath,
                                originalTranscriptPath: snapshot.originalTranscriptPath,
                                refinedTranscriptPath: snapshot.refinedTranscriptPath,
                                audioPath: snapshot.audioPath,
                                activeJSONLPath: snapshot.activeJSONLPath,
                                extraActiveOverlayPaths: snapshot.extraOverlayPaths,
                                pendingCleanupJournalEntries: journalEntriesByMeetingID[snapshot.id] ?? [],
                                survivingProtectedFiles: .empty,
                                staging: staging,
                                appSupportRoot: root,
                                beforeRemoveOverlayHook: beforeRemoveOverlayHook
                            )
                        }

                        // Also handle any remaining journaled external overlays whose meeting rows
                        // are no longer present in SwiftData via identity-verified staging.
                        for entry in allJournalEntries where !handledMeetingIDs.contains(entry.meetingID) {
                            try staging.stageVerifiedJournalEntry(
                                entry,
                                protectedFiles: .empty,
                                beforeRemoveOverlayHook: beforeRemoveOverlayHook
                            )
                        }

                        return allJournalEntries
                    } catch {
                        staging.rollback()
                        throw error
                    }
                }.value

                // Phase 2: Commit SwiftData deletions atomically (with sync tombstones); rollback
                // BOTH SwiftData and every staged file on any error.
                do {
                    try commitDeletions(meetings.map(\.id), dictionaryWords.map(\.id)) {
                        dictations.forEach(ctx.delete)
                        memos.forEach(ctx.delete)
                        journals.forEach(ctx.delete)
                        dictionaryWords.forEach(ctx.delete)
                        try ctx.delete(model: AmbientContextSnapshot.self)
                        entities.forEach(ctx.delete)
                        profiles.forEach(ctx.delete)
                        formatPreferences.forEach(ctx.delete)
                        events.forEach(ctx.delete)
                        personalizationOutcomes.forEach(ctx.delete)
                        meetings.forEach(ctx.delete)

                        try preSaveHookForTesting?("clear_workspace_data_save")
                        try Self.saveContext(ctx, operation: "clear_workspace_data_save")
                    }
                } catch {
                    ctx.rollback()
                    await Task.detached(priority: .utility) {
                        _ = staging.rollback()
                    }.value
                    throw error
                }

                if simulatePostCommitCrashBeforeFinalizeForTesting?("clear_workspace_data") == true {
                    return false
                }

                // Phase 3: Finalize staged deletion and prune ONLY confirmed-cleaned journal entries
                // BEFORE removing the committed manifest.
                let finalizeResult = await Task.detached(priority: .utility) {
                    staging.finalize(
                        protectedFiles: .empty,
                        journalEntriesToPrune: journalEntries
                    )
                }.value

                if !finalizeResult.succeeded {
                    reportPersistenceFailure(
                        StagedFinalizationError(
                            operation: "clear_workspace_data_finalize",
                            failedPaths: Array(finalizeResult.failedOriginalPaths.union(finalizeResult.failedStagedPaths)).sorted()
                        ),
                        breadcrumbMessage: "clear_workspace_data_finalize_failed",
                        logMessage: "clearWorkspaceData staged finalization failed",
                        operation: "clear_workspace_data_finalize"
                    )
                    return false
                }

                return true
            }
        } catch {
            ctx.rollback()
            reportPersistenceFailure(
                error,
                breadcrumbMessage: "clear_workspace_data_failed",
                logMessage: "clearWorkspaceData save failed",
                operation: "clear_workspace_data_save"
            )
            return false
        }
    }

    func clearAmbientSnapshots() async {
        guard let ctx = context else { return }
        do {
            try ctx.delete(model: AmbientContextSnapshot.self)
            try Self.saveContext(ctx, operation: "clear_ambient_snapshots_save")
        } catch {
            ctx.rollback()
            reportPersistenceFailure(
                error,
                breadcrumbMessage: "clear_ambient_snapshots_failed",
                logMessage: "clearAmbientSnapshots save failed",
                operation: "clear_ambient_snapshots_save"
            )
        }
    }

    private nonisolated static func scheduleSQLiteIndexCreation(at storeURL: URL) {
        Task.detached(priority: .utility) {
            ensureSQLiteIndexes(at: storeURL)
        }
    }

    nonisolated static func ensureSQLiteIndexes(at storeURL: URL) {
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return }
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(storeURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            return
        }
        defer { sqlite3_close_v2(db) }

        sqlite3_exec(db, "PRAGMA busy_timeout = 5000;", nil, nil, nil)

        var tables = Set<String>()
        var tablesStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type = 'table';", -1, &tablesStmt, nil) == SQLITE_OK,
           let tablesStmt {
            while sqlite3_step(tablesStmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(tablesStmt, 0) {
                    tables.insert(String(cString: cStr).uppercased())
                }
            }
            sqlite3_finalize(tablesStmt)
        }

        func columns(for table: String) -> Set<String> {
            var cols = Set<String>()
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK,
               let stmt {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let cStr = sqlite3_column_text(stmt, 1) {
                        cols.insert(String(cString: cStr).uppercased())
                    }
                }
                sqlite3_finalize(stmt)
            }
            return cols
        }

        let specs: [(name: String, table: String, cols: [String])] = [
            ("idx_resonant_ambient_timestamp", "ZAMBIENTCONTEXTSNAPSHOT", ["ZTIMESTAMP"]),
            ("idx_resonant_dictation_date", "ZDICTATIONENTRY", ["ZDATE"]),
            ("idx_resonant_dictation_id", "ZDICTATIONENTRY", ["ZID"]),
            ("idx_resonant_dictation_mode_date", "ZDICTATIONENTRY", ["ZMODE", "ZDATE"]),
            ("idx_resonant_meeting_started", "ZMEETINGENTRY", ["ZSTARTEDAT"]),
            ("idx_resonant_meeting_id", "ZMEETINGENTRY", ["ZID"]),
            ("idx_resonant_meeting_folder", "ZMEETINGENTRY", ["ZFOLDERID"]),
            ("idx_resonant_meeting_active_jsonl_started", "ZMEETINGENTRY", ["ZACTIVEJSONLPATH", "ZSTARTEDAT"]),
            ("idx_resonant_memo_date", "ZMEMOENTRY", ["ZDATE"]),
            ("idx_resonant_memo_id", "ZMEMOENTRY", ["ZID"]),
            ("idx_resonant_journal_date", "ZJOURNALDAY", ["ZDATE"]),
            ("idx_resonant_outcome_status_finalized", "ZPERSONALIZATIONOUTCOME", ["ZSTATUSRAW", "ZFINALIZEDAT"]),
            ("idx_resonant_outcome_created", "ZPERSONALIZATIONOUTCOME", ["ZCREATEDAT"]),
            ("idx_resonant_outcome_attempt", "ZPERSONALIZATIONOUTCOME", ["ZDELIVERYATTEMPTID"]),
        ]

        var columnsByTable: [String: Set<String>] = [:]
        for spec in specs {
            guard tables.contains(spec.table) else { continue }
            let tableCols = columnsByTable[spec.table] ?? {
                let fetched = columns(for: spec.table)
                columnsByTable[spec.table] = fetched
                return fetched
            }()
            guard spec.cols.allSatisfy({ tableCols.contains($0) }) else { continue }
            let colList = spec.cols.joined(separator: ", ")
            sqlite3_exec(
                db,
                "CREATE INDEX IF NOT EXISTS \(spec.name) ON \(spec.table)(\(colList));",
                nil,
                nil,
                nil
            )
        }
    }

    // MARK: - Path

    /// Resolved file URL of the active SwiftData store (respecting `storeURLOverride`).
    func resolvedStoreURL() -> URL {
        storeURL()
    }

    nonisolated static func resolvedStoreURL(
        override storeURLOverride: URL?,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> URL {
        if let storeURLOverride { return storeURLOverride }
        let folderName = AppSupportPaths.directoryName(infoDictionary: infoDictionary)
        guard let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first
        else {
            // Fallback to temp directory — should never happen on macOS
            return FileManager.default.temporaryDirectory
                .appendingPathComponent(folderName, isDirectory: true)
                .appendingPathComponent("Resonant.store")
        }
        return support
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent("Resonant.store")
    }

    private func storeURL() -> URL {
        let url = Self.resolvedStoreURL(override: storeURLOverride)
        if storeURLOverride == nil {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        return url
    }

    func resolvedAppSupportRoot() -> URL {
        appSupportRootOverrideForTesting ?? AppSupportPaths.resonantRoot()
    }

    /// Stages all files belonging to a meeting (exact-stem refined overlays, explicit refined
    /// overlay, journaled superseded external overlays, markdown, immutable `.original.md`,
    /// audio, and active JSONL) into `staging`, skipping ANY file matched by
    /// `survivingProtectedFiles` (case-, symlink-, and inode-aware).
    ///
    /// Journal-only artifacts (`pendingCleanupJournalEntries` not actively referenced by the
    /// meeting's current fields) are NEVER staged by pathname alone — they go through
    /// `StagedFileRemoval.stageVerifiedJournalEntry` so `fileIdentity` is strictly enforced.
    /// Throws on any non-ENOENT directory-listing or staging error without finalizing deletion
    /// so the caller can roll back cleanly.
    nonisolated static func stageMeetingFiles(
        meetingID: UUID? = nil,
        markdownPath: String?,
        originalTranscriptPath: String? = nil,
        refinedTranscriptPath: String? = nil,
        audioPath: String?,
        activeJSONLPath: String?,
        extraActiveOverlayPaths: [String] = [],
        pendingCleanupJournalEntries: [PendingRefinedOverlayCleanupEntry] = [],
        survivingRefinedPaths: Set<String> = [],
        survivingProtectedFiles: ProtectedFileSet = .empty,
        staging: StagedFileRemoval,
        appSupportRoot: URL = AppSupportPaths.resonantRoot(),
        fileManager: FileManager = .default,
        beforeRemoveOverlayHook: (@Sendable (_ url: URL) throws -> Void)? = nil
    ) throws {
        var protectedFiles = survivingProtectedFiles
        if !survivingRefinedPaths.isEmpty {
            protectedFiles.formUnion(ProtectedFileSet(paths: survivingRefinedPaths, appSupportRoot: appSupportRoot))
        }

        let derivedOriginal = markdownPath
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : ArchiveWriter.originalTranscriptRelativePath(for: $0) }
        let explicitPaths: [String?] = [
            markdownPath,
            originalTranscriptPath,
            derivedOriginal,
            refinedTranscriptPath,
            audioPath,
            activeJSONLPath,
        ]
        var activeExplicitFiles = DirectoryEntrySet()
        for rawPath in explicitPaths {
            guard let trimmed = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { continue }
            activeExplicitFiles.insert(path: trimmed, appSupportRoot: appSupportRoot)
        }

        // Any directory entry represented by a journal entry that is NOT currently one of the
        // meeting's active persisted fields MUST be handled through identity-verified journal
        // staging, never blindly staged by pathname (case- and symlinked-parent-aware directory
        // entry matching so case-variant aliases on case-insensitive volumes cannot bypass journal
        // verification, while keeping distinct hard links distinct).
        var journalOnlyFiles = DirectoryEntrySet()
        for entry in pendingCleanupJournalEntries {
            let trimmed = entry.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let entryURL = ArchiveWriter.resolveAppSupportPath(trimmed, appSupportRoot: appSupportRoot)
            if !activeExplicitFiles.contains(entryURL) {
                journalOnlyFiles.insert(entryURL)
            }
        }

        // 1. Enumerate and stage active refined transcript overlays matching this exact meeting
        //    stem plus any explicit non-journal active overlay paths.
        var overlayURLsByPath: [String: URL] = [:]
        let discoveredOverlays = try ArchiveWriter.refinedOverlayURLs(
            archivePath: markdownPath,
            refinedTranscriptPath: refinedTranscriptPath,
            originalTranscriptPath: originalTranscriptPath,
            survivingRefinedPaths: protectedFiles.standardizedPaths,
            protectedFiles: protectedFiles,
            appSupportRoot: appSupportRoot,
            fileManager: fileManager
        )
        for url in discoveredOverlays {
            let standardized = url.standardizedFileURL.path
            if !protectedFiles.contains(url), !journalOnlyFiles.contains(url) {
                overlayURLsByPath[standardized] = url
            }
        }
        for rawExtraPath in extraActiveOverlayPaths {
            let trimmed = rawExtraPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let url = ArchiveWriter.resolveAppSupportPath(trimmed, appSupportRoot: appSupportRoot)
            let standardized = url.standardizedFileURL.path
            if !protectedFiles.contains(url), !journalOnlyFiles.contains(url) {
                overlayURLsByPath[standardized] = url
            }
        }
        for url in overlayURLsByPath.values.sorted(by: { $0.path < $1.path }) {
            try beforeRemoveOverlayHook?(url)
            try staging.stageFile(at: url)
        }

        // 2. Stage the meeting's remaining active persisted files (markdown, immutable original,
        //    audio, active JSONL, and any non-`.refined.md` explicit refined path), ALWAYS
        //    skipping any file owned by a surviving meeting row (case-, symlink-, and inode-aware).
        var seenStandardizedPaths = Set<String>()
        for rawPath in explicitPaths {
            guard let trimmed = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { continue }
            let url = ArchiveWriter.resolveAppSupportPath(trimmed, appSupportRoot: appSupportRoot)
            let standardized = url.standardizedFileURL.path
            if protectedFiles.contains(url) {
                continue
            }
            guard seenStandardizedPaths.insert(standardized).inserted else { continue }
            try staging.stageFile(at: url)
        }

        if let meetingID {
            let recoveredAudioDir = appSupportRoot.appendingPathComponent("meetings-recovered/audio", isDirectory: true)
            if fileManager.fileExists(atPath: recoveredAudioDir.path) {
                let recoveredEntries = try fileManager.contentsOfDirectory(
                    at: recoveredAudioDir,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                )
                let prefix = "\(meetingID.uuidString.lowercased())-"
                for url in recoveredEntries.sorted(by: { $0.path < $1.path }) {
                    guard url.lastPathComponent.lowercased().hasPrefix(prefix) else { continue }
                    let standardized = url.standardizedFileURL.path
                    if protectedFiles.contains(url) { continue }
                    guard seenStandardizedPaths.insert(standardized).inserted else { continue }
                    try staging.stageFile(at: url)
                }
            }
        }

        // 3. Handle journaled superseded overlays via identity-verified staging (preserving
        //    replacements and never deleting unverified occupants when `fileIdentity == nil`).
        for entry in pendingCleanupJournalEntries {
            try staging.stageVerifiedJournalEntry(
                entry,
                protectedFiles: protectedFiles,
                beforeRemoveOverlayHook: beforeRemoveOverlayHook
            )
        }
    }

    nonisolated static func pruneFinalizedJournalEntries(
        _ entries: [PendingRefinedOverlayCleanupEntry],
        confirmedCleanedPaths: Set<String>,
        appSupportRoot: URL,
        fileManager: FileManager = .default
    ) {
        guard !entries.isEmpty, !confirmedCleanedPaths.isEmpty else { return }
        let prunable = Set(entries.filter { entry in
            let standardized = ArchiveWriter.resolveAppSupportPath(entry.path, appSupportRoot: appSupportRoot)
                .standardizedFileURL.path
            return confirmedCleanedPaths.contains(standardized)
        })
        guard !prunable.isEmpty else { return }
        try? PendingRefinedOverlayCleanupJournal.prune(
            entriesToRemove: prunable,
            appSupportRoot: appSupportRoot,
            fileManager: fileManager
        )
    }

    nonisolated static func removeMeetingFiles(
        meetingID: UUID? = nil,
        markdownPath: String?,
        originalTranscriptPath: String? = nil,
        refinedTranscriptPath: String? = nil,
        audioPath: String?,
        activeJSONLPath: String?,
        survivingRefinedPaths: Set<String> = [],
        survivingProtectedPaths: Set<String> = [],
        survivingProtectedFiles: ProtectedFileSet = .empty,
        appSupportRoot: URL = AppSupportPaths.resonantRoot(),
        fileManager: FileManager = .default,
        beforeRemoveOverlayHook: (@Sendable (_ url: URL) throws -> Void)? = nil
    ) throws {
        let journalEntries: [PendingRefinedOverlayCleanupEntry]
        if let meetingID {
            journalEntries = try PendingRefinedOverlayCleanupJournal.entries(
                forMeetingIDs: [meetingID],
                appSupportRoot: appSupportRoot,
                fileManager: fileManager
            )
        } else {
            journalEntries = []
        }

        var protectedFiles = survivingProtectedFiles
        let extraProtectedPaths = survivingProtectedPaths.union(survivingRefinedPaths)
        if !extraProtectedPaths.isEmpty {
            protectedFiles.formUnion(ProtectedFileSet(paths: extraProtectedPaths, appSupportRoot: appSupportRoot))
        }

        let staging = StagedFileRemoval(
            appSupportRoot: appSupportRoot,
            operation: .delete(meetingIDs: meetingID.map { [$0] } ?? []),
            fileManager: fileManager
        )
        do {
            try stageMeetingFiles(
                meetingID: meetingID,
                markdownPath: markdownPath,
                originalTranscriptPath: originalTranscriptPath,
                refinedTranscriptPath: refinedTranscriptPath,
                audioPath: audioPath,
                activeJSONLPath: activeJSONLPath,
                pendingCleanupJournalEntries: journalEntries,
                survivingProtectedFiles: protectedFiles,
                staging: staging,
                appSupportRoot: appSupportRoot,
                fileManager: fileManager,
                beforeRemoveOverlayHook: beforeRemoveOverlayHook
            )
        } catch {
            staging.rollback()
            throw error
        }
        let finalizeResult = staging.finalize(
            protectedFiles: protectedFiles,
            journalEntriesToPrune: journalEntries
        )
        if !finalizeResult.succeeded {
            throw StagedFinalizationError(
                operation: "remove_meeting_files_finalize",
                failedPaths: Array(finalizeResult.failedOriginalPaths.union(finalizeResult.failedStagedPaths)).sorted()
            )
        }
    }

    private nonisolated static func removeAppSupportFile(
        path: String?,
        appSupportRoot: URL = AppSupportPaths.resonantRoot()
    ) {
        guard let path = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return }
        let url = ArchiveWriter.resolveAppSupportPath(path, appSupportRoot: appSupportRoot)
        try? FileManager.default.removeItem(at: url)
    }
}
