import Darwin
import Foundation
import SwiftData

enum ReconcileInventoryEntry: Sendable {
    case snapshot(MemorySourceSnapshot)
    case unchanged(type: MemorySourceType, id: String)

    var sourceType: MemorySourceType {
        switch self {
        case .snapshot(let snapshot): return snapshot.sourceType
        case .unchanged(let type, _): return type
        }
    }

    var sourceID: String {
        switch self {
        case .snapshot(let snapshot): return snapshot.sourceID
        case .unchanged(_, let id): return id
        }
    }
}

/// Checked inventory source for Unified Memory reconciliation.
/// Implementations MUST throw on any read error rather than returning an empty array,
/// so a failed SwiftData fetch can NEVER trigger mass deletion in `memory.sqlite`.
protocol MemoryInventoryProvider: Sendable {
    func fetchAllSnapshotsChecked() async throws -> [MemorySourceSnapshot]
    func fetchSnapshotChecked(type: MemorySourceType, id: UUID) async throws -> MemorySourceSnapshot?
    func fetchInventoryForReconcileChecked(
        existingRevisions: [MemorySourceType: [String: MemoryStore.IndexedSourceRevision]]
    ) async throws -> [ReconcileInventoryEntry]
}

extension MemoryInventoryProvider {
    func fetchInventoryForReconcileChecked(
        existingRevisions _: [MemorySourceType: [String: MemoryStore.IndexedSourceRevision]]
    ) async throws -> [ReconcileInventoryEntry] {
        try await fetchAllSnapshotsChecked().map(ReconcileInventoryEntry.snapshot)
    }
}

struct MemoryInventoryUnavailableError: LocalizedError, Sendable {
    let reason: String
    var errorDescription: String? { reason }
}

/// Paged, checked SwiftData inventory reader that creates its own background `ModelContext`
/// and maps directly to `Sendable` canonical snapshots without blocking `@MainActor`.
final class SwiftDataMemoryInventoryProvider: MemoryInventoryProvider, @unchecked Sendable {
    private struct CachedMeetingTranscriptDigest: Sendable {
        let metadataHash: String
        let path: String
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let revisionHash: String
    }

    private let containerProvider: @Sendable () async -> ModelContainer?
    private let appSupportRoot: URL
    private let pageSize: Int
    private let cacheLock = NSLock()
    private var meetingTranscriptDigestCache: [UUID: CachedMeetingTranscriptDigest] = [:]

    init(
        containerProvider: @escaping @Sendable () async -> ModelContainer?,
        appSupportRoot: URL = AppSupportPaths.resonantRoot(),
        pageSize: Int = 200
    ) {
        self.containerProvider = containerProvider
        self.appSupportRoot = appSupportRoot
        self.pageSize = max(1, pageSize)
    }

    func fetchAllSnapshotsChecked() async throws -> [MemorySourceSnapshot] {
        let entries = try await fetchInventory(existingRevisions: nil)
        return entries.compactMap { entry in
            if case .snapshot(let snapshot) = entry { return snapshot }
            return nil
        }
    }

    func fetchInventoryForReconcileChecked(
        existingRevisions: [MemorySourceType: [String: MemoryStore.IndexedSourceRevision]]
    ) async throws -> [ReconcileInventoryEntry] {
        try await fetchInventory(existingRevisions: existingRevisions)
    }

    private func cachedDigest(for meetingID: UUID) -> CachedMeetingTranscriptDigest? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return meetingTranscriptDigestCache[meetingID]
    }

    private func storeCachedDigest(_ digest: CachedMeetingTranscriptDigest, for meetingID: UUID) {
        cacheLock.lock()
        if meetingTranscriptDigestCache.count >= 2048 && meetingTranscriptDigestCache[meetingID] == nil {
            meetingTranscriptDigestCache.removeAll(keepingCapacity: true)
        }
        meetingTranscriptDigestCache[meetingID] = digest
        cacheLock.unlock()
    }

    private func fetchInventory(
        existingRevisions: [MemorySourceType: [String: MemoryStore.IndexedSourceRevision]]?
    ) async throws -> [ReconcileInventoryEntry] {
        guard let container = await containerProvider() else {
            throw MemoryInventoryUnavailableError(reason: "SwiftData container is not ready.")
        }
        let appSupportRoot = self.appSupportRoot
        let pageSize = self.pageSize

        return try await Task.detached(priority: .utility) { [weak self] in
            let bgContext = ModelContext(container)
            bgContext.autosaveEnabled = false

            var entries: [ReconcileInventoryEntry] = []

            // 1. Meetings (paged, finalized only)
            var offset = 0
            while true {
                var descriptor = FetchDescriptor<MeetingEntry>(
                    sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
                )
                descriptor.fetchLimit = pageSize
                descriptor.fetchOffset = offset
                let page = try bgContext.fetch(descriptor)
                for meeting in page {
                    if let activePath = meeting.activeJSONLPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !activePath.isEmpty {
                        continue
                    }

                    let meetingIDString = meeting.id.uuidString.lowercased()
                    var preStat: stat?
                    var resolvedFile: (kind: String, url: URL)?
                    var metadataHash: String?

                    if let self, let existingRevisions {
                        if let resolved = MemorySourceSnapshotBuilder.resolveActiveTranscriptFile(
                            refinedPath: meeting.refinedTranscriptPath,
                            originalPath: meeting.originalTranscriptPath,
                            markdownPath: meeting.markdownPath,
                            appSupportRoot: appSupportRoot
                        ) {
                            var st = stat()
                            if stat(resolved.url.path, &st) == 0 {
                                let metaHash = MemorySourceSnapshotBuilder.meetingMetadataHash(
                                    for: meeting,
                                    activeTranscriptKind: resolved.kind
                                )
                                if let cached = self.cachedDigest(for: meeting.id),
                                   cached.metadataHash == metaHash,
                                   cached.path == resolved.url.path,
                                   cached.inode == UInt64(st.st_ino),
                                   cached.size == Int64(st.st_size),
                                   cached.mtimeSec == Int(st.st_mtimespec.tv_sec),
                                   cached.mtimeNsec == Int(st.st_mtimespec.tv_nsec),
                                   let existing = existingRevisions[.meeting]?[meetingIDString],
                                   existing.extractorVersion == MemorySchemaConstants.extractorVersion,
                                   existing.revisionHash == cached.revisionHash {
                                    entries.append(.unchanged(type: .meeting, id: meetingIDString))
                                    continue
                                }
                                preStat = st
                                resolvedFile = resolved
                                metadataHash = metaHash
                            }
                        }
                    }

                    if let snap = MemorySourceSnapshotBuilder.snapshot(
                        from: meeting,
                        appSupportRoot: appSupportRoot
                    ) {
                        if let self,
                           let preStat,
                           let resolvedFile,
                           let metadataHash,
                           snap.activeTranscriptKind == resolvedFile.kind,
                           snap.activeTranscriptContent != nil {
                            var postStat = stat()
                            if stat(resolvedFile.url.path, &postStat) == 0,
                               UInt64(postStat.st_ino) == UInt64(preStat.st_ino),
                               Int64(postStat.st_size) == Int64(preStat.st_size),
                               Int(postStat.st_mtimespec.tv_sec) == Int(preStat.st_mtimespec.tv_sec),
                               Int(postStat.st_mtimespec.tv_nsec) == Int(preStat.st_mtimespec.tv_nsec) {
                                let fullHash = MemorySourceSnapshotBuilder.revisionHash(for: snap)
                                self.storeCachedDigest(
                                    CachedMeetingTranscriptDigest(
                                        metadataHash: metadataHash,
                                        path: resolvedFile.url.path,
                                        inode: UInt64(postStat.st_ino),
                                        size: Int64(postStat.st_size),
                                        mtimeSec: Int(postStat.st_mtimespec.tv_sec),
                                        mtimeNsec: Int(postStat.st_mtimespec.tv_nsec),
                                        revisionHash: fullHash
                                    ),
                                    for: meeting.id
                                )
                            }
                        }
                        entries.append(.snapshot(.meeting(snap)))
                    }
                }
                if page.count < pageSize { break }
                offset += page.count
            }

            // 2. Dictations (paged, allowlisted fields only)
            offset = 0
            while true {
                var descriptor = FetchDescriptor<DictationEntry>(
                    sortBy: [SortDescriptor(\.date, order: .reverse)]
                )
                descriptor.fetchLimit = pageSize
                descriptor.fetchOffset = offset
                let page = try bgContext.fetch(descriptor)
                for dictation in page {
                    entries.append(.snapshot(.dictation(MemorySourceSnapshotBuilder.snapshot(from: dictation))))
                }
                if page.count < pageSize { break }
                offset += page.count
            }

            // 3. Memos (paged, text + distilledText)
            offset = 0
            while true {
                var descriptor = FetchDescriptor<MemoEntry>(
                    sortBy: [SortDescriptor(\.date, order: .reverse)]
                )
                descriptor.fetchLimit = pageSize
                descriptor.fetchOffset = offset
                let page = try bgContext.fetch(descriptor)
                for memo in page {
                    entries.append(.snapshot(.memo(MemorySourceSnapshotBuilder.snapshot(from: memo))))
                }
                if page.count < pageSize { break }
                offset += page.count
            }

            return entries
        }.value
    }

    func fetchSnapshotChecked(type: MemorySourceType, id: UUID) async throws -> MemorySourceSnapshot? {
        guard let container = await containerProvider() else {
            throw MemoryInventoryUnavailableError(reason: "SwiftData container is not ready.")
        }
        let appSupportRoot = self.appSupportRoot

        return try await Task.detached(priority: .utility) {
            let bgContext = ModelContext(container)
            bgContext.autosaveEnabled = false

            switch type {
            case .meeting:
                var descriptor = FetchDescriptor<MeetingEntry>(
                    predicate: #Predicate { $0.id == id }
                )
                descriptor.fetchLimit = 1
                guard let entry = try bgContext.fetch(descriptor).first,
                      let snap = MemorySourceSnapshotBuilder.snapshot(
                        from: entry,
                        appSupportRoot: appSupportRoot
                      ) else {
                    return nil
                }
                return .meeting(snap)

            case .dictation:
                var descriptor = FetchDescriptor<DictationEntry>(
                    predicate: #Predicate { $0.id == id }
                )
                descriptor.fetchLimit = 1
                guard let entry = try bgContext.fetch(descriptor).first else {
                    return nil
                }
                return .dictation(MemorySourceSnapshotBuilder.snapshot(from: entry))

            case .memo:
                var descriptor = FetchDescriptor<MemoEntry>(
                    predicate: #Predicate { $0.id == id }
                )
                descriptor.fetchLimit = 1
                guard let entry = try bgContext.fetch(descriptor).first else {
                    return nil
                }
                return .memo(MemorySourceSnapshotBuilder.snapshot(from: entry))
            }
        }.value
    }
}

/// Coordinates checked full reconciliation, low-latency incremental updates,
/// epoch-fenced rebuilds, clear-and-pause, retention retractions, and workspace-clear quiescing.
actor MemoryReconciler {

    struct ReconcileReport: Sendable, Equatable {
        let skippedReason: String?
        let upsertedCount: Int
        let deletedCount: Int
        let totalInventoryCount: Int
    }

    let store: MemoryStore
    private let inventory: any MemoryInventoryProvider
    private var isCaptureOrClearActive: @Sendable () async -> Bool
    private let clock: @Sendable () -> Date

    private var periodicTask: Task<Void, Never>?
    private var isQuiescedForWorkspaceClear = false
    private var needsReconcileAfterCapture = false
    private var inFlightWorkCount = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    /// FIFO serializer for SwiftData snapshot→commit passes (`reconcileNow`, `rebuild`, `indexSource`).
    /// Control and retraction paths (`removeSource`, `retractSourcesOlderThan`, `clearAndPause`,
    /// `quiesceForWorkspaceClear`) intentionally bypass this queue so they preempt immediately.
    private var isSnapshotPassActive = false
    private var snapshotPassWaiters: [CheckedContinuation<Void, Never>] = []
    #if DEBUG
    private var afterUpsertBatchForTesting: (@Sendable (_ batchIndex: Int, _ upsertedSoFar: Int, _ totalToUpsert: Int) async throws -> Void)?

    func setAfterUpsertBatchForTesting(
        _ hook: (@Sendable (_ batchIndex: Int, _ upsertedSoFar: Int, _ totalToUpsert: Int) async throws -> Void)?
    ) {
        afterUpsertBatchForTesting = hook
    }
    #endif

    init(
        store: MemoryStore,
        inventory: any MemoryInventoryProvider,
        isCaptureOrClearActive: @escaping @Sendable () async -> Bool = { false },
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.inventory = inventory
        self.isCaptureOrClearActive = isCaptureOrClearActive
        self.clock = clock
    }

    func attachCaptureOrClearActiveProvider(_ provider: @escaping @Sendable () async -> Bool) {
        self.isCaptureOrClearActive = provider
    }

    // MARK: - Periodic Lifecycle

    func startPeriodicReconciliation(interval: Duration = .seconds(300)) {
        periodicTask?.cancel()
        periodicTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { break }
                _ = try? await self.reconcileNow()
            }
        }
    }

    func stopPeriodicReconciliation() {
        periodicTask?.cancel()
        periodicTask = nil
    }

    // MARK: - Full Checked Reconciliation

    /// Runs a complete, checked inventory pass against SwiftData.
    /// Captures the store's monotonic `mutationSequence` BEFORE inventory fetch so a
    /// concurrent `removeSource` can never be resurrected by a stale inventory snapshot.
    /// If ANY SwiftData fetch throws, aborts immediately without deleting or pruning any row.
    func reconcileIfNeededAfterCapture() async {
        guard needsReconcileAfterCapture else { return }
        _ = try? await reconcileNow()
    }

    @discardableResult
    func reconcileNow() async throws -> ReconcileReport {
        let storeSuspended = await store.isSuspended()
        if isQuiescedForWorkspaceClear || storeSuspended {
            return ReconcileReport(skippedReason: "workspace_clear", upsertedCount: 0, deletedCount: 0, totalInventoryCount: 0)
        }
        if await store.isPausedOrUnreadable() {
            return ReconcileReport(skippedReason: "paused", upsertedCount: 0, deletedCount: 0, totalInventoryCount: 0)
        }
        if await isCaptureOrClearActive() {
            needsReconcileAfterCapture = true
            return ReconcileReport(skippedReason: "active_capture", upsertedCount: 0, deletedCount: 0, totalInventoryCount: 0)
        }

        beginWork()
        defer { endWork() }

        await acquireSnapshotPassTurn()
        defer { releaseSnapshotPassTurn() }

        let suspendedBeforeOpen = await store.isSuspended()
        let pausedBeforeOpen = await store.isPausedOrUnreadable()
        if isQuiescedForWorkspaceClear || suspendedBeforeOpen || pausedBeforeOpen {
            return ReconcileReport(skippedReason: "paused_or_clearing", upsertedCount: 0, deletedCount: 0, totalInventoryCount: 0)
        }

        // Open store first (handles corruption quarantine if needed) and capture fence sequence.
        try await store.openForWritesIfAllowed()
        let inventoryStartedAt = clock()
        let fetchStartSequence = await store.currentMutationSequence()
        let fetchStartEpoch = await store.currentControlEpoch()

        let existingRevisions = try await store.indexedRevisions()

        // Complete checked inventory pass — throws on ANY error, preventing mass deletion!
        let entries = try await inventory.fetchInventoryForReconcileChecked(existingRevisions: existingRevisions)

        // Re-check pause/clear/epoch fences after async SwiftData inventory read.
        let suspendedAfterInventory = await store.isSuspended()
        let pausedAfterInventory = await store.isPausedOrUnreadable()
        let epochAfterInventory = await store.currentControlEpoch()
        if isQuiescedForWorkspaceClear
            || suspendedAfterInventory
            || pausedAfterInventory
            || epochAfterInventory != fetchStartEpoch {
            return ReconcileReport(skippedReason: "fenced_after_inventory", upsertedCount: 0, deletedCount: 0, totalInventoryCount: entries.count)
        }

        var presentIDsByType: [MemorySourceType: Set<String>] = [
            .meeting: [],
            .dictation: [],
            .memo: [],
        ]
        var payloadsToUpsert: [MemoryIndexedSourcePayload] = []

        for entry in entries {
            let type = entry.sourceType
            let id = entry.sourceID
            presentIDsByType[type, default: []].insert(id)

            guard case .snapshot(let snapshot) = entry else {
                continue
            }

            let currentHash = snapshot.revisionHash()
            let existing = existingRevisions[type]?[id]
            // Re-project if the source is missing, content changed, OR stored `extractor_version`
            // is older than `MemorySchemaConstants.extractorVersion` (e.g., v1 -> v2 upgrade).
            if existing == nil
                || existing?.revisionHash != currentHash
                || (existing?.extractorVersion ?? 0) < MemorySchemaConstants.extractorVersion
                || existing?.extractorVersion != MemorySchemaConstants.extractorVersion {
                payloadsToUpsert.append(snapshot.buildIndexedPayload())
            }
        }

        var upsertedCount = 0
        if !payloadsToUpsert.isEmpty {
            let batchSize = 50
            #if DEBUG
            let deferMaterialization = (afterUpsertBatchForTesting == nil)
            #else
            let deferMaterialization = true
            #endif
            var start = 0
            var batchIndex = 0
            while start < payloadsToUpsert.count {
                let pausedDuringBatch = await store.isPausedOrUnreadable()
                let epochDuringBatch = await store.currentControlEpoch()
                let captureDuringBatch = await isCaptureOrClearActive()
                if isQuiescedForWorkspaceClear || pausedDuringBatch || epochDuringBatch != fetchStartEpoch || captureDuringBatch {
                    if !isQuiescedForWorkspaceClear && !pausedDuringBatch && epochDuringBatch == fetchStartEpoch && captureDuringBatch {
                        needsReconcileAfterCapture = true
                    }
                    return ReconcileReport(
                        skippedReason: "interrupted",
                        upsertedCount: upsertedCount,
                        deletedCount: 0,
                        totalInventoryCount: entries.count
                    )
                }
                let end = min(start + batchSize, payloadsToUpsert.count)
                upsertedCount += try await store.upsertSourcesBatch(
                    Array(payloadsToUpsert[start..<end]),
                    capturedAtSequence: fetchStartSequence,
                    capturedAt: inventoryStartedAt,
                    deferIdentityMaterialization: deferMaterialization
                )
                #if DEBUG
                if let hook = afterUpsertBatchForTesting {
                    try await hook(batchIndex, upsertedCount, payloadsToUpsert.count)
                }
                #endif
                batchIndex += 1
                start = end
            }
        }

        // Only prune disappeared sources after the COMPLETE, error-free inventory pass succeeded,
        // protecting any source incrementally upserted AFTER `fetchStartSequence`.
        let deletedCount = try await store.pruneMissingSources(
            presentIDsByType: presentIDsByType,
            olderThanOrEqualTo: fetchStartSequence
        )
        try await store.markReconciled(
            at: clock(),
            inventoryStartedAt: inventoryStartedAt,
            expectedControlEpoch: fetchStartEpoch
        )
        needsReconcileAfterCapture = false
        if upsertedCount > 0 || deletedCount > 0 {
            await store.checkpointIdle()
        }

        return ReconcileReport(
            skippedReason: nil,
            upsertedCount: upsertedCount,
            deletedCount: deletedCount,
            totalInventoryCount: entries.count
        )
    }

    // MARK: - Low-Latency Incremental Updates & Retractions

    struct IndexedSourceResult: Sendable, Equatable {
        let snapshot: MemorySourceSnapshot
        let didMutate: Bool
        let needsEnrichment: Bool
        let workspaceGeneration: UInt64
    }

    enum IndexSourceOutcome: Sendable, Equatable {
        case indexed(IndexedSourceResult)
        case deferredCaptureActive
        case skippedOrRejected
    }

    func indexSource(type: MemorySourceType, id: UUID) async {
        _ = await indexSourceWithOutcome(type: type, id: id)
    }

    @discardableResult
    func indexSourceWithResult(type: MemorySourceType, id: UUID) async -> IndexedSourceResult? {
        guard case .indexed(let result) = await indexSourceWithOutcome(type: type, id: id) else {
            return nil
        }
        return result
    }

    @discardableResult
    func indexSourceWithOutcome(type: MemorySourceType, id: UUID) async -> IndexSourceOutcome {
        guard !isQuiescedForWorkspaceClear else { return .skippedOrRejected }
        let pausedOrUnreadable = await store.isPausedOrUnreadable()
        let suspended = await store.isSuspended()
        guard !pausedOrUnreadable, !suspended else { return .skippedOrRejected }
        if await isCaptureOrClearActive() {
            return .deferredCaptureActive
        }

        beginWork()
        defer { endWork() }

        await acquireSnapshotPassTurn()
        defer { releaseSnapshotPassTurn() }

        let suspendedNow = await store.isSuspended()
        let pausedNow = await store.isPausedOrUnreadable()
        guard !isQuiescedForWorkspaceClear, !suspendedNow, !pausedNow else { return .skippedOrRejected }
        if await isCaptureOrClearActive() {
            return .deferredCaptureActive
        }

        let fetchStartSequence = await store.currentMutationSequence()
        let fetchStartedAt = clock()

        do {
            if let snapshot = try await inventory.fetchSnapshotChecked(type: type, id: id) {
                let payload = snapshot.buildIndexedPayload()
                let upsertResult = try await store.upsertSource(
                    payload,
                    capturedAtSequence: fetchStartSequence,
                    capturedAt: fetchStartedAt
                )
                let didMutate: Bool
                switch upsertResult {
                case .rejected:
                    // Stale/fenced/deleted/paused upsert MUST NOT proceed to AI extraction!
                    return .skippedOrRejected
                case .insertedOrUpdated:
                    didMutate = true
                case .unchanged:
                    didMutate = false
                }
                guard let control = try? await store.controlState(), control.state == .ready else {
                    return .skippedOrRejected
                }
                guard let extractionStatus = await store.sourceExtractionStatus(
                    type: type,
                    id: snapshot.sourceID
                ) else {
                    // Source is absent from `sources` (e.g., concurrently deleted) — never treat nil as needsEnrichment.
                    return .skippedOrRejected
                }
                let needsEnrichment = didMutate || extractionStatus != MemorySchemaConstants.coverageModeEnriched
                return .indexed(IndexedSourceResult(
                    snapshot: snapshot,
                    didMutate: didMutate,
                    needsEnrichment: needsEnrichment,
                    workspaceGeneration: control.workspaceGeneration
                ))
            } else {
                // Confirmed absence (e.g., meeting deleted or still active capture).
                try await store.deleteSource(type: type, id: id.uuidString.lowercased())
                return .skippedOrRejected
            }
        } catch {
            // Checked fetch failed — leave existing indexed rows intact; next reconcile retries.
            return .skippedOrRejected
        }
    }

    /// Retracts a deleted source immediately and records a monotonic tombstone barrier so
    /// no concurrent/in-flight `reconcileNow()` or `indexSource()` can resurrect it.
    /// Throws on retraction failure rather than silently swallowing deletion errors.
    func removeSource(type: MemorySourceType, id: UUID) async throws {
        guard !isQuiescedForWorkspaceClear else { return }
        let suspended = await store.isSuspended()
        guard !suspended else { return }

        beginWork()
        defer { endWork() }

        try await store.deleteSource(type: type, id: id.uuidString.lowercased())
    }

    /// Immediately retracts sources older than `days` (retention purge), independent of
    /// whether a full `reconcileNow()` is deferred by active capture.
    @discardableResult
    func retractSourcesOlderThan(days: Int) async throws -> Int {
        guard days > 0, days < 36500 else { return 0 }
        guard !isQuiescedForWorkspaceClear else { return 0 }
        let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: clock()) ?? clock()
        beginWork()
        defer { endWork() }
        return try await store.retractSourcesOlderThan(cutoff: cutoff)
    }

    // MARK: - User Privacy Controls (Epoch-Fenced)

    /// Deterministically rebuilds the entire memory index from SwiftData at $0 cost,
    /// preserving `memory_overrides.json` and transitioning state to `.ready`.
    /// Fenced by `controlEpoch` captured BEFORE awaiting the FIFO snapshot-pass turn and
    /// BEFORE SwiftData inventory runs, so a concurrent `clearAndPause()` or `clearWorkspace()`
    /// while queued or mid-inventory can never be overwritten.
    @discardableResult
    func rebuild(admitted: MemoryStore.RebuildAdmission? = nil) async throws -> ReconcileReport {
        guard !isQuiescedForWorkspaceClear else {
            return ReconcileReport(skippedReason: "workspace_clear", upsertedCount: 0, deletedCount: 0, totalInventoryCount: 0)
        }

        beginWork()
        defer { endWork() }

        let admission: MemoryStore.RebuildAdmission
        if let admitted {
            admission = admitted
        } else {
            do {
                admission = try await store.admitRebuild()
            } catch MemoryDatabaseError.staleMutationFence {
                return ReconcileReport(skippedReason: "workspace_clear", upsertedCount: 0, deletedCount: 0, totalInventoryCount: 0)
            }
        }

        await acquireSnapshotPassTurn()
        defer { releaseSnapshotPassTurn() }

        guard !isQuiescedForWorkspaceClear else {
            return ReconcileReport(skippedReason: "workspace_clear", upsertedCount: 0, deletedCount: 0, totalInventoryCount: 0)
        }

        let suspendedAfterTurn = await store.isSuspended()
        let currentEpochAfterTurn = await store.currentControlEpoch()
        guard !suspendedAfterTurn, currentEpochAfterTurn == admission.controlEpoch else {
            return ReconcileReport(
                skippedReason: "fenced_by_control_transition",
                upsertedCount: 0,
                deletedCount: 0,
                totalInventoryCount: 0
            )
        }

        let passStartedAt = clock()
        let snapshots = try await inventory.fetchAllSnapshotsChecked()
        let payloads = snapshots.map { $0.buildIndexedPayload() }

        let committed = try await store.rebuild(
            with: payloads,
            expectedControlEpoch: admission.controlEpoch,
            capturedAtSequence: admission.mutationSequence,
            inventoryStartedAt: passStartedAt,
            now: clock()
        )
        guard committed else {
            return ReconcileReport(
                skippedReason: "fenced_by_control_transition",
                upsertedCount: 0,
                deletedCount: 0,
                totalInventoryCount: snapshots.count
            )
        }

        return ReconcileReport(
            skippedReason: nil,
            upsertedCount: payloads.count,
            deletedCount: 0,
            totalInventoryCount: snapshots.count
        )
    }

    /// Wipes `memory.sqlite` (+ WAL/SHM), bumps generation & controlEpoch, and sets
    /// `state = paused` so background reconciliation and any in-flight `rebuild()` stay fenced
    /// until explicitly resumed or rebuilt.
    func clearAndPause() async throws {
        needsReconcileAfterCapture = false
        try await store.clearAndPause(now: clock())
    }

    /// Resumes from `paused` state and runs an epoch-fenced deterministic rebuild from SwiftData.
    @discardableResult
    func resume() async throws -> ReconcileReport {
        let admission = try await store.resumeFromPause(now: clock())
        return try await rebuild(admitted: admission)
    }

    // MARK: - Identity Resolution & Overrides

    /// Refreshes materialized `resolved_entities` and `resolved_aliases` from live sources,
    /// voiceprint vault state, and durable overrides (e.g., after voiceprint revocation).
    /// When `fenceStaleOnFailure` is `true` (default), any failure fences readers `.stale`
    /// before rethrowing so revoked identities cannot remain readable.
    func refreshResolvedEntities(fenceStaleOnFailure: Bool = true) async throws {
        if isQuiescedForWorkspaceClear {
            await store.markPendingIdentityRefreshAfterQuiesce()
            return
        }
        beginWork()
        defer { endWork() }
        try await store.refreshResolvedEntities(fenceStaleOnFailure: fenceStaleOnFailure)
    }

    /// Revokes all learned participant voiceprints and refreshes resolved entities immediately.
    /// Rejects BEFORE mutating `vault` whenever workspace-clear quiescence is active.
    /// Even if `vault.deleteAll()` throws after partially deleting `speaker-voiceprints.json`
    /// (e.g., failing later while removing cluster or temp files), we STILL refresh resolved
    /// entities (fencing readers `.stale` if refresh fails) before propagating the error.
    @discardableResult
    func resetVoiceprints(vault: MeetingVoiceprintVault) async throws -> Bool {
        guard !isQuiescedForWorkspaceClear else {
            throw MemoryDatabaseError.workspaceClearInProgress
        }
        let storeSuspended = await store.isSuspended()
        guard !isQuiescedForWorkspaceClear && !storeSuspended else {
            throw MemoryDatabaseError.workspaceClearInProgress
        }

        beginWork()
        defer { endWork() }

        var vaultError: Error?
        do {
            try vault.deleteAll()
        } catch {
            vaultError = error
        }
        do {
            try await store.refreshResolvedEntities(fenceStaleOnFailure: true)
        } catch {
            throw vaultError ?? error
        }
        if let vaultError {
            throw vaultError
        }
        return true
    }

    /// Revokes a single learned participant voiceprint by `personKey` and refreshes resolved entities.
    /// Rejects BEFORE mutating `vault` whenever workspace-clear quiescence is active.
    /// Even if `vault.deleteVoiceprint(...)` throws after mutating vault state, we STILL refresh
    /// resolved entities (fencing readers `.stale` if refresh fails) before propagating the error.
    @discardableResult
    func deleteVoiceprint(personKey: String, vault: MeetingVoiceprintVault) async throws -> Bool {
        guard !isQuiescedForWorkspaceClear else {
            throw MemoryDatabaseError.workspaceClearInProgress
        }
        let storeSuspended = await store.isSuspended()
        guard !isQuiescedForWorkspaceClear && !storeSuspended else {
            throw MemoryDatabaseError.workspaceClearInProgress
        }

        beginWork()
        defer { endWork() }

        var vaultError: Error?
        var deleted = false
        do {
            deleted = try vault.deleteVoiceprint(personKey: personKey)
        } catch {
            vaultError = error
        }
        if deleted || vaultError != nil {
            do {
                try await store.refreshResolvedEntities(fenceStaleOnFailure: true)
            } catch {
                throw vaultError ?? error
            }
        }
        if let vaultError {
            throw vaultError
        }
        return deleted
    }

    func addMergeOverride(aliasKey: String, canonicalKey: String) async throws {
        guard !isQuiescedForWorkspaceClear else { return }
        beginWork()
        defer { endWork() }
        try await store.addMergeOverride(aliasKey: aliasKey, canonicalKey: canonicalKey, now: clock())
    }

    func removeMergeOverride(aliasKey: String) async throws {
        guard !isQuiescedForWorkspaceClear else { return }
        beginWork()
        defer { endWork() }
        try await store.removeMergeOverride(aliasKey: aliasKey, now: clock())
    }

    func addDoNotMergeOverride(keyA: String, keyB: String) async throws {
        guard !isQuiescedForWorkspaceClear else { return }
        beginWork()
        defer { endWork() }
        try await store.addDoNotMergeOverride(keyA: keyA, keyB: keyB, now: clock())
    }

    func removeDoNotMergeOverride(keyA: String, keyB: String) async throws {
        guard !isQuiescedForWorkspaceClear else { return }
        beginWork()
        defer { endWork() }
        try await store.removeDoNotMergeOverride(keyA: keyA, keyB: keyB, now: clock())
    }

    // MARK: - Workspace Clear Coordination

    @discardableResult
    func quiesceForWorkspaceClear() async -> Bool {
        isQuiescedForWorkspaceClear = true
        needsReconcileAfterCapture = false
        stopPeriodicReconciliation()
        // Fence readers FIRST (even before waiting for any slow background inventory) so
        // live --mcp/LocalAPI readers stop serving the old workspace immediately.
        let fenced = await store.quiesceForWorkspaceClear(now: clock())
        await waitForInFlightWork()
        if !fenced {
            isQuiescedForWorkspaceClear = false
        }
        return fenced
    }

    @discardableResult
    func clearForWorkspaceWipe() async -> Bool {
        let succeeded = await store.clearForWorkspaceWipe(now: clock())
        if succeeded {
            isQuiescedForWorkspaceClear = false
        }
        return succeeded
    }

    func resumeAfterAbortedWorkspaceClear() async {
        await store.resumeAfterAbortedWorkspaceClear(now: clock())
        isQuiescedForWorkspaceClear = false
        startPeriodicReconciliation()
    }

    func resumeAfterCompletedWorkspaceClear() async {
        isQuiescedForWorkspaceClear = false
        startPeriodicReconciliation()
    }

    func shutdown() async {
        stopPeriodicReconciliation()
        await waitForInFlightWork()
        await store.checkpointAndClose()
    }

    // MARK: - In-flight Work Accounting

    private func beginWork() {
        inFlightWorkCount += 1
    }

    private func endWork() {
        inFlightWorkCount = max(0, inFlightWorkCount - 1)
        if inFlightWorkCount == 0 {
            let waiters = idleWaiters
            idleWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    private func waitForInFlightWork() async {
        guard inFlightWorkCount > 0 else { return }
        await withCheckedContinuation { continuation in
            idleWaiters.append(continuation)
        }
    }

    private func acquireSnapshotPassTurn() async {
        if !isSnapshotPassActive {
            isSnapshotPassActive = true
            return
        }
        await withCheckedContinuation { continuation in
            snapshotPassWaiters.append(continuation)
        }
    }

    private func releaseSnapshotPassTurn() {
        if !snapshotPassWaiters.isEmpty {
            let next = snapshotPassWaiters.removeFirst()
            next.resume()
        } else {
            isSnapshotPassActive = false
        }
    }
}
