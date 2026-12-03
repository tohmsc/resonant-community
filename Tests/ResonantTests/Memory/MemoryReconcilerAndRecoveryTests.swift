import Foundation
import XCTest
@testable import Resonant

final class MemoryReconcilerAndRecoveryTests: XCTestCase {
    private var tempRoot: URL!
    private var memoryPaths: MemoryStoragePaths!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantMemoryRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        memoryPaths = MemoryStoragePaths.resolve(
            forStoreURL: tempRoot.appendingPathComponent("Resonant.store"),
            directoryOverride: tempRoot.appendingPathComponent("Memory", isDirectory: true)
        )
    }

    override func tearDownWithError() throws {
        MemoryQueryService.evictCachedReader(for: memoryPaths)
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    private final class MockInventoryProvider: MemoryInventoryProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var snapshots: [MemorySourceSnapshot]
        private var shouldThrowOnFetchAll = false

        init(snapshots: [MemorySourceSnapshot]) {
            self.snapshots = snapshots
        }

        func setFailure(_ fail: Bool) {
            lock.lock()
            shouldThrowOnFetchAll = fail
            lock.unlock()
        }

        func setSnapshots(_ next: [MemorySourceSnapshot]) {
            lock.lock()
            snapshots = next
            lock.unlock()
        }

        func fetchAllSnapshotsChecked() async throws -> [MemorySourceSnapshot] {
            let (fail, current): (Bool, [MemorySourceSnapshot]) = lock.withLock {
                (shouldThrowOnFetchAll, snapshots)
            }
            if fail {
                throw MemoryInventoryUnavailableError(reason: "Injected SwiftData fetch failure")
            }
            return current
        }

        func fetchSnapshotChecked(type: MemorySourceType, id: UUID) async throws -> MemorySourceSnapshot? {
            let all = try await fetchAllSnapshotsChecked()
            return all.first { $0.sourceType == type && $0.sourceID == id.uuidString.lowercased() }
        }
    }

    private func sampleSnapshots() -> [MemorySourceSnapshot] {
        let mID = UUID()
        let actionID = UUID()
        let meeting = MemorySourceSnapshot.MeetingSnapshot(
            id: mID,
            displayTitle: "Quarterly Planning",
            startedAt: Date(timeIntervalSince1970: 1_750_000_000),
            endedAt: Date(timeIntervalSince1970: 1_750_003_600),
            detectedApp: "Zoom",
            organizerName: "Dana",
            attendeeNames: ["Dana", "Eli"],
            attendeeEmails: ["dana@example.com"],
            speakerAliases: [:],
            userNotes: "Ship billing v2 milestone cleanly.",
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(id: actionID, text: "Send billing v2 rollout plan", owner: "You", dueDate: "2026-12-20", isCompleted: false)
            ],
            activeTranscriptKind: "none",
            activeTranscriptContent: nil,
            sourceUpdatedAt: Date(timeIntervalSince1970: 1_750_003_600)
        )
        let dictation = MemorySourceSnapshot.DictationSnapshot(
            id: UUID(),
            text: "Remember to follow up on database migration runbook.",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            slackRecipient: "eli",
            date: Date(timeIntervalSince1970: 1_750_005_000)
        )
        return [.meeting(meeting), .dictation(dictation)]
    }

    func testInjectedFailedSwiftDataFetchNeverTriggersMassDeletion() async throws {
        let inventory = MockInventoryProvider(snapshots: sampleSnapshots())
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory)

        let first = try await reconciler.reconcileNow()
        XCTAssertEqual(first.upsertedCount, 2)
        XCTAssertEqual(first.deletedCount, 0)

        // Inject a fetch failure: reconcileNow MUST throw and leave all indexed rows intact!
        inventory.setFailure(true)
        do {
            _ = try await reconciler.reconcileNow()
            XCTFail("Expected reconcileNow to throw on injected inventory failure")
        } catch {
            // Expected.
        }

        let query = MemoryQueryService(paths: memoryPaths)
        let status = query.status()
        XCTAssertEqual(status.state, .ready)
        XCTAssertEqual(status.countsBySourceType.total, 2)
        XCTAssertEqual(query.search(.init(query: "billing")).hits.count, 2) // user_notes + action_item chunks
        XCTAssertEqual(query.search(.init(query: "runbook")).hits.count, 1)

        await store.checkpointAndClose()
    }

    func testCorruptDBQuarantineAndIdempotentRebuildPreservesOverridesWhileWorkspaceClearWipesAll() async throws {
        let snapshots = sampleSnapshots()
        let inventory = MockInventoryProvider(snapshots: snapshots)
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory)

        _ = try await reconciler.reconcileNow()
        let query = MemoryQueryService(paths: memoryPaths)

        // Save a user override (dismiss the commitment + pin a key).
        let commitmentID = try XCTUnwrap(query.listCommitments().commitments.first?.stableItemID)
        try store.overridesStore.dismissCommitment(key: commitmentID)
        try store.overridesStore.setPinned(key: "topic:billing", pinned: true)
        XCTAssertEqual(query.listCommitments().commitments.count, 0)

        // Close writer and corrupt memory.sqlite with garbage bytes.
        await store.checkpointAndClose()
        try Data("THIS IS NOT A VALID SQLITE DATABASE FILE!!!".utf8).write(to: memoryPaths.databaseURL)

        // Reconcile / open detects corruption, quarantines old DB, recreates fresh DB, and rebuilds cleanly!
        let recoveredStore = MemoryStore(paths: memoryPaths)
        let recoveredReconciler = MemoryReconciler(store: recoveredStore, inventory: inventory)
        let report = try await recoveredReconciler.reconcileNow()
        XCTAssertEqual(report.upsertedCount, 2)
        let quarantineDir = await recoveredStore.lastQuarantinedBackupDirectory
        XCTAssertNotNil(quarantineDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(quarantineDir).path))

        // Verify idempotent rebuild preserves overrides!
        _ = try await recoveredReconciler.rebuild()
        let afterRebuild = query.status()
        XCTAssertEqual(afterRebuild.state, .ready)
        XCTAssertEqual(afterRebuild.countsBySourceType.total, 2)
        XCTAssertEqual(afterRebuild.dismissedCommitmentCount, 1)
        XCTAssertEqual(query.listCommitments().commitments.count, 0) // override survived rebuild!
        XCTAssertTrue(recoveredStore.overridesStore.load().pinnedKeys.contains("topic:billing"))

        // Verify outOfSpace error does NOT quarantine the DB!
        await recoveredStore.checkpointAndClose()
        let outOfSpaceStore = MemoryStore(paths: memoryPaths, checkOutOfSpace: { _ in true })
        do {
            try await outOfSpaceStore.openForWritesIfAllowed()
            XCTFail("Expected outOfSpace error")
        } catch let err as MemoryDatabaseError {
            XCTAssertEqual(err, .outOfSpace)
        }
        let oosQuarantine = await outOfSpaceStore.lastQuarantinedBackupDirectory
        XCTAssertNil(oosQuarantine)
        XCTAssertTrue(FileManager.default.fileExists(atPath: memoryPaths.databaseURL.path))

        // Full workspace clear MUST wipe DB, quarantine copies, AND memory_overrides.json, and bump generation!
        let genBeforeClear = query.status().workspaceGeneration
        let quiesced = await recoveredReconciler.quiesceForWorkspaceClear()
        XCTAssertTrue(quiesced)
        let wiped = await recoveredReconciler.clearForWorkspaceWipe()
        XCTAssertTrue(wiped)

        XCTAssertFalse(FileManager.default.fileExists(atPath: memoryPaths.databaseURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: memoryPaths.quarantineDirectoryURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: memoryPaths.overridesURL.path))
        XCTAssertEqual(recoveredStore.overridesStore.load().dismissedCommitmentKeys.count, 0)

        let postClearControl = try XCTUnwrap(memoryPaths.readControlState())
        XCTAssertGreaterThan(postClearControl.workspaceGeneration, genBeforeClear)
    }

    func testClearAndPausePersistsAcrossReconcilerTicksUntilExplicitlyResumed() async throws {
        let inventory = MockInventoryProvider(snapshots: sampleSnapshots())
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory)

        _ = try await reconciler.reconcileNow()
        let query = MemoryQueryService(paths: memoryPaths)
        XCTAssertEqual(query.status().state, .ready)
        let initialGen = query.status().workspaceGeneration

        // Save an override and verify Clear & Pause keeps overrides intact.
        try store.overridesStore.setPinned(key: "person:dana", pinned: true)

        try await reconciler.clearAndPause()
        XCTAssertFalse(FileManager.default.fileExists(atPath: memoryPaths.databaseURL.path))

        let pausedStatus = query.status()
        XCTAssertEqual(pausedStatus.state, .paused)
        XCTAssertGreaterThan(pausedStatus.workspaceGeneration, initialGen)

        // Subsequent reconciler tick MUST stay paused and NOT repopulate!
        let tickReport = try await reconciler.reconcileNow()
        XCTAssertEqual(tickReport.skippedReason, "paused")
        XCTAssertEqual(tickReport.upsertedCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: memoryPaths.databaseURL.path))
        XCTAssertEqual(query.search(.init(query: "billing")).status, .paused)
        XCTAssertTrue(query.search(.init(query: "billing")).hits.isEmpty)

        // Explicit resume rebuilds cleanly and preserves overrides.
        let resumeReport = try await reconciler.resume()
        XCTAssertNil(resumeReport.skippedReason)
        XCTAssertEqual(resumeReport.upsertedCount, 2)
        XCTAssertEqual(query.status().state, .ready)
        XCTAssertEqual(query.search(.init(query: "billing")).hits.count, 2)
        XCTAssertTrue(store.overridesStore.load().pinnedKeys.contains("person:dana"))

        await store.checkpointAndClose()
    }

    func testActiveCaptureGuardDefersReconcilerWrites() async throws {
        let inventory = MockInventoryProvider(snapshots: sampleSnapshots())
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(
            store: store,
            inventory: inventory,
            isCaptureOrClearActive: { true }
        )

        let report = try await reconciler.reconcileNow()
        XCTAssertEqual(report.skippedReason, "active_capture")
        XCTAssertEqual(report.upsertedCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: memoryPaths.databaseURL.path))
    }

    // MARK: - P0 & P1 Concurrency, Fencing, and Fail-Closed Regression Tests

    /// Gated inventory provider that pauses inside `fetchAllSnapshotsChecked()` until released,
    /// allowing deterministic interleaving tests for P0-1 and P0-2.
    private final class GatedInventoryProvider: MemoryInventoryProvider, @unchecked Sendable {
        private let snapshots: [MemorySourceSnapshot]
        private let lock = NSLock()
        private var enteredContinuation: CheckedContinuation<Void, Never>?
        private var releaseContinuation: CheckedContinuation<Void, Never>?
        private var didEnter = false
        private var isReleased = false

        init(snapshots: [MemorySourceSnapshot]) {
            self.snapshots = snapshots
        }

        func waitUntilInventoryStarted() async {
            await withCheckedContinuation { cont in
                lock.lock()
                if didEnter {
                    lock.unlock()
                    cont.resume()
                } else {
                    enteredContinuation = cont
                    lock.unlock()
                }
            }
        }

        func releaseInventory() {
            lock.lock()
            isReleased = true
            let cont = releaseContinuation
            releaseContinuation = nil
            lock.unlock()
            cont?.resume()
        }

        func fetchAllSnapshotsChecked() async throws -> [MemorySourceSnapshot] {
            let entered: CheckedContinuation<Void, Never>? = lock.withLock {
                didEnter = true
                let c = enteredContinuation
                enteredContinuation = nil
                return c
            }
            entered?.resume()

            await withCheckedContinuation { cont in
                let shouldResumeNow: Bool = lock.withLock {
                    if isReleased {
                        return true
                    } else {
                        releaseContinuation = cont
                        return false
                    }
                }
                if shouldResumeNow {
                    cont.resume()
                }
            }
            return snapshots
        }

        func fetchSnapshotChecked(type: MemorySourceType, id: UUID) async throws -> MemorySourceSnapshot? {
            let all = try await fetchAllSnapshotsChecked()
            return all.first { $0.sourceType == type && $0.sourceID == id.uuidString.lowercased() }
        }
    }

    /// P0-1: A stale `reconcileNow()` inventory fetched BEFORE `removeSource()` MUST NOT
    /// resurrect the deleted source when it finishes writing (without any second reconcile).
    func testConcurrentReconcileCannotResurrectDeletedSource() async throws {
        let deletedID = UUID()
        let survivingID = UUID()
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        let deletedDict = MemorySourceSnapshot.dictation(.init(
            id: deletedID,
            text: "Sensitive resurrected_tombstone_token that was deleted mid-reconcile.",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            slackRecipient: nil,
            date: now
        ))
        let survivingDict = MemorySourceSnapshot.dictation(.init(
            id: survivingID,
            text: "Surviving sibling_keep_token that should still be indexed.",
            appName: "Notes",
            bundleId: "com.apple.Notes",
            slackRecipient: nil,
            date: now
        ))

        let gatedInventory = GatedInventoryProvider(snapshots: [deletedDict, survivingDict])
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: gatedInventory)

        // Start reconcileNow() in the background; wait until it has entered inventory fetch.
        let reconcileTask = Task {
            try await reconciler.reconcileNow()
        }
        await gatedInventory.waitUntilInventoryStarted()

        // Delete the source while reconcileNow() is holding its stale snapshot.
        try await reconciler.removeSource(type: .dictation, id: deletedID)

        // Release the in-flight reconcileNow() and await its completion (NO extra reconcile).
        gatedInventory.releaseInventory()
        _ = try await reconcileTask.value

        let query = MemoryQueryService(paths: memoryPaths, clock: { now })
        XCTAssertEqual(query.search(.init(query: "resurrected_tombstone_token")).hits.count, 0, "Deleted source MUST NOT be resurrected by stale in-flight reconcile")
        XCTAssertEqual(query.search(.init(query: "sibling_keep_token")).hits.count, 1)

        await store.checkpointAndClose()
    }

    /// P0-2: An in-flight `rebuild()` whose SwiftData inventory started BEFORE `clearAndPause()`
    /// MUST be fenced on commit and MUST NOT overwrite the `.paused` state or repopulate the DB.
    func testInFlightRebuildCannotOverwriteConcurrentClearAndPause() async throws {
        let snapshots = sampleSnapshots()
        let gatedInventory = GatedInventoryProvider(snapshots: snapshots)
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: gatedInventory)

        let rebuildTask = Task {
            try await reconciler.rebuild()
        }
        await gatedInventory.waitUntilInventoryStarted()

        // User triggers Clear & Pause while rebuild() is waiting on SwiftData inventory.
        try await reconciler.clearAndPause()

        // Now let rebuild()'s stale inventory finish and try to commit.
        gatedInventory.releaseInventory()
        let report = try await rebuildTask.value
        XCTAssertEqual(report.skippedReason, "fenced_by_control_transition")
        XCTAssertEqual(report.upsertedCount, 0)

        let query = MemoryQueryService(paths: memoryPaths)
        XCTAssertEqual(query.status().state, .paused, "Clear & Pause must remain authoritative")
        XCTAssertFalse(FileManager.default.fileExists(atPath: memoryPaths.databaseURL.path))

        await store.checkpointAndClose()
    }

    /// P0-3: `quiesceForWorkspaceClear()` fences readers BEFORE SwiftData clear runs,
    /// and `resumeAfterAbortedWorkspaceClear()` restores the prior durable state (`.ready` or `.paused`).
    func testQuiesceForWorkspaceClearFencesReadersBeforeSwiftDataClearAndRestoresOnAbort() async throws {
        let inventory = MockInventoryProvider(snapshots: sampleSnapshots())
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory)

        _ = try await reconciler.reconcileNow()
        let query = MemoryQueryService(paths: memoryPaths)
        XCTAssertEqual(query.status().state, .ready)
        XCTAssertEqual(query.search(.init(query: "billing")).hits.count, 2)

        // Quiesce BEFORE SwiftData clear -> readers immediately see `.clearing` with 0 results!
        let quiesced = await reconciler.quiesceForWorkspaceClear()
        XCTAssertTrue(quiesced)
        XCTAssertEqual(query.status().state, .clearing)
        let duringClearSearch = query.search(.init(query: "billing"))
        XCTAssertEqual(duringClearSearch.status, .clearing)
        XCTAssertTrue(duringClearSearch.hits.isEmpty)

        // Abort workspace clear -> restores `.ready` cleanly.
        await reconciler.resumeAfterAbortedWorkspaceClear()
        XCTAssertEqual(query.status().state, .ready)
        XCTAssertEqual(query.search(.init(query: "billing")).hits.count, 2)

        // Also verify aborting while previously `.paused` restores `.paused` (not `.ready`).
        try await reconciler.clearAndPause()
        XCTAssertEqual(query.status().state, .paused)
        let quiescedFromPaused = await reconciler.quiesceForWorkspaceClear()
        XCTAssertTrue(quiescedFromPaused)
        XCTAssertEqual(query.status().state, .clearing)
        await reconciler.resumeAfterAbortedWorkspaceClear()
        XCTAssertEqual(query.status().state, .paused)

        await store.checkpointAndClose()
    }

    /// P0-4: Workspace wipe enforces writer `flock` AND surfaces file removal failures
    /// while keeping readers fenced (`unavailable`).
    func testWorkspaceClearWipeFailsAndKeepsReadersFencedWhenLockHeldOrFileUnremovable() async throws {
        let inventory = MockInventoryProvider(snapshots: sampleSnapshots())
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory)

        _ = try await reconciler.reconcileNow()
        await store.checkpointAndClose()

        // Case 1: Another process holds the writer flock -> quiesce & wipe MUST fail cleanly.
        let externalLock = try MemoryWriterFileLock.acquire(paths: memoryPaths)
        let quiesceWhenLocked = await reconciler.quiesceForWorkspaceClear()
        XCTAssertFalse(quiesceWhenLocked)
        let wipeWhenLocked = await reconciler.clearForWorkspaceWipe()
        XCTAssertFalse(wipeWhenLocked)
        externalLock.unlock()

        // Case 2: A file inside `quarantine/` cannot be removed (read-only directory 0o500).
        // Create a nested unremovable file inside `quarantine/`.
        let qSub = memoryPaths.quarantineDirectoryURL.appendingPathComponent("stuck", isDirectory: true)
        try FileManager.default.createDirectory(at: qSub, withIntermediateDirectories: true)
        let stuckFile = qSub.appendingPathComponent("locked.sqlite")
        try Data("x".utf8).write(to: stuckFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: qSub.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: qSub.path)
        }

        let quiesce2 = await reconciler.quiesceForWorkspaceClear()
        XCTAssertTrue(quiesce2)
        let wipeResult = await reconciler.clearForWorkspaceWipe()
        XCTAssertFalse(wipeResult, "Workspace wipe MUST report failure when quarantine file cannot be removed")

        // Readers MUST remain fenced as `.unavailable`!
        let query = MemoryQueryService(paths: memoryPaths)
        XCTAssertEqual(query.status().state, .unavailable)
        XCTAssertEqual(query.search(.init(query: "billing")).status, .unavailable)

        await store.checkpointAndClose()
    }

    /// P1-6: Corrupt/malformed `memory_state.json` MUST fail closed (`.unavailable`) for readers
    /// and MUST prevent background reconciliation from treating a damaged `.paused` marker as `.ready`.
    func testCorruptControlStateFailsClosedForReadersAndReconciler() async throws {
        let inventory = MockInventoryProvider(snapshots: sampleSnapshots())
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory)

        _ = try await reconciler.reconcileNow()
        try await reconciler.clearAndPause()

        // Corrupt memory_state.json with malformed JSON.
        try Data("{not valid json!!!".utf8).write(to: memoryPaths.stateURL)

        let query = MemoryQueryService(paths: memoryPaths)
        XCTAssertEqual(query.status().state, .unavailable)
        XCTAssertEqual(query.search(.init(query: "billing")).status, .unavailable)
        XCTAssertEqual(query.listCommitments().status, .unavailable)

        // Background reconcile MUST refuse to treat corrupt control state as ready!
        let tick = try await reconciler.reconcileNow()
        XCTAssertEqual(tick.skippedReason, "paused")
        XCTAssertEqual(tick.upsertedCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: memoryPaths.databaseURL.path))

        await store.checkpointAndClose()
    }

    /// P1-5: Retention purge immediately retracts expired rows even when active capture
    /// would defer a full `reconcileNow()`.
    func testRetentionPurgeRetractsExpiredSourcesImmediately() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let expiredDate = now.addingTimeInterval(-40 * 86_400)
        let recentDate = now.addingTimeInterval(-2 * 86_400)

        let expiredDict = MemorySourceSnapshot.dictation(.init(
            id: UUID(),
            text: "Expired retention_expired_token from forty days ago.",
            appName: "Notes",
            bundleId: "com.apple.Notes",
            slackRecipient: nil,
            date: expiredDate
        ))
        let recentDict = MemorySourceSnapshot.dictation(.init(
            id: UUID(),
            text: "Recent retention_keep_token from two days ago.",
            appName: "Notes",
            bundleId: "com.apple.Notes",
            slackRecipient: nil,
            date: recentDate
        ))

        let inventory = MockInventoryProvider(snapshots: [expiredDict, recentDict])
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory, clock: { now })
        _ = try await reconciler.reconcileNow()

        let retracted = try await reconciler.retractSourcesOlderThan(days: 30)
        XCTAssertEqual(retracted, 1)

        let query = MemoryQueryService(paths: memoryPaths, clock: { now })
        XCTAssertEqual(query.search(.init(query: "retention_expired_token")).hits.count, 0)
        XCTAssertEqual(query.search(.init(query: "retention_keep_token")).hits.count, 1)

        await store.checkpointAndClose()
    }

    // MARK: - Follow-Up Review Regression Tests (P0-1, P1-3, P1-4, P1-5, P1-6, P1-7)

    /// P0-1a: If `quiesceForWorkspaceClear()` fails to acquire writer `flock`, calling
    /// `resumeAfterAbortedWorkspaceClear()` MUST be a strict no-op and MUST NOT overwrite
    /// another owner's `.clearing` state or open SQLite for writes.
    func testFailedLockAbortDoesNotAlterAnotherOwnersClearingState() async throws {
        let inventory = MockInventoryProvider(snapshots: sampleSnapshots())
        let ownerStore = MemoryStore(paths: memoryPaths)
        let ownerReconciler = MemoryReconciler(store: ownerStore, inventory: inventory)
        _ = try await ownerReconciler.reconcileNow()

        // Owner takes clear ownership and writes `.clearing`.
        let ownerQuiesced = await ownerReconciler.quiesceForWorkspaceClear()
        XCTAssertTrue(ownerQuiesced)
        let stateBefore = try XCTUnwrap(memoryPaths.readControlState())
        XCTAssertEqual(stateBefore.state, .clearing)

        // Second process fails to acquire writer flock on quiesce, then calls abort resume.
        let contenderStore = MemoryStore(paths: memoryPaths)
        let contenderReconciler = MemoryReconciler(store: contenderStore, inventory: inventory)
        let contenderQuiesced = await contenderReconciler.quiesceForWorkspaceClear()
        XCTAssertFalse(contenderQuiesced)
        await contenderReconciler.resumeAfterAbortedWorkspaceClear()

        // Owner's `.clearing` state and generation MUST be completely untouched!
        let stateAfter = try XCTUnwrap(memoryPaths.readControlState())
        XCTAssertEqual(stateAfter.state, .clearing)
        XCTAssertEqual(stateAfter.workspaceGeneration, stateBefore.workspaceGeneration)

        await ownerStore.checkpointAndClose()
    }

    /// P0-1b: Aborting workspace clear after taking ownership MUST restore the EXACT prior
    /// durable state (`.stale` -> `.stale`, `.unavailable` -> `.unavailable`), never coercing to `.ready`.
    func testAbortedClearPreservesExactPriorStateForStaleAndUnavailable() async throws {
        let inventory = MockInventoryProvider(snapshots: sampleSnapshots())
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory)
        _ = try await reconciler.reconcileNow()
        await store.checkpointAndClose()

        // 1. Prior state `.stale` must restore `.stale`.
        let staleControl = MemoryControlState(
            workspaceGeneration: 10,
            state: .stale,
            lastReconciledAt: nil,
            updatedAt: Date()
        )
        try memoryPaths.writeControlState(staleControl)

        let quiescedStale = await reconciler.quiesceForWorkspaceClear()
        XCTAssertTrue(quiescedStale)
        XCTAssertEqual(memoryPaths.readControlState()?.state, .clearing)
        await reconciler.resumeAfterAbortedWorkspaceClear()
        XCTAssertEqual(memoryPaths.readControlState()?.state, .stale, "Abort from .stale must restore .stale, never .ready")

        // 2. Prior state `.unavailable` must restore `.unavailable`.
        let unavailableControl = MemoryControlState(
            workspaceGeneration: 20,
            state: .unavailable,
            lastReconciledAt: nil,
            updatedAt: Date()
        )
        try memoryPaths.writeControlState(unavailableControl)

        let quiescedUnavailable = await reconciler.quiesceForWorkspaceClear()
        XCTAssertTrue(quiescedUnavailable)
        XCTAssertEqual(memoryPaths.readControlState()?.state, .clearing)
        await reconciler.resumeAfterAbortedWorkspaceClear()
        XCTAssertEqual(memoryPaths.readControlState()?.state, .unavailable, "Abort from .unavailable must restore .unavailable")

        await store.checkpointAndClose()
    }

    /// P1-3: An external invalidation marker written DURING an in-flight reconcile pass MUST
    /// keep readers `.stale` even when that earlier pass finishes after the marker, until a
    /// subsequent pass that STARTED after the marker completes.
    func testMidInventoryExternalInvalidationRemainsStaleUntilSubsequentPass() async throws {
        final class LockedDate: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Date
            init(_ value: Date) { self.value = value }
            func get() -> Date { lock.withLock { value } }
            func set(_ newValue: Date) { lock.withLock { value = newValue } }
        }

        let t1 = Date(timeIntervalSince1970: 1_750_000_100)
        let t2 = Date(timeIntervalSince1970: 1_750_000_200)
        let t3 = Date(timeIntervalSince1970: 1_750_000_300)
        let t4 = Date(timeIntervalSince1970: 1_750_000_400)

        let currentTime = LockedDate(t1)
        let clock: @Sendable () -> Date = { currentTime.get() }

        let snapshots = sampleSnapshots()
        let gatedInventory = GatedInventoryProvider(snapshots: snapshots)
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: gatedInventory, clock: clock)

        // Pass 1 starts at t1.
        let pass1 = Task { try await reconciler.reconcileNow() }
        await gatedInventory.waitUntilInventoryStarted()

        // While pass 1 is mid-inventory, headless refinement writes invalidation at t2 > t1.
        try memoryPaths.recordExternalInvalidation(
            sourceType: .meeting,
            sourceID: UUID().uuidString.lowercased(),
            at: t2
        )

        // Pass 1 completes at t3 > t2 (completion > t2, but inventoryStartedAt t1 < t2!).
        currentTime.set(t3)
        gatedInventory.releaseInventory()
        _ = try await pass1.value

        let query = MemoryQueryService(paths: memoryPaths, clock: clock)
        XCTAssertEqual(query.status().state, .stale, "Mid-inventory invalidation must keep index .stale")
        XCTAssertTrue(FileManager.default.fileExists(atPath: memoryPaths.invalidationURL.path))

        // Pass 2 starts at t4 > t2 and completes cleanly -> recovers `.ready` and clears marker!
        currentTime.set(t4)
        let pass2Reconciler = MemoryReconciler(
            store: store,
            inventory: MockInventoryProvider(snapshots: snapshots),
            clock: clock
        )
        _ = try await pass2Reconciler.reconcileNow()
        XCTAssertEqual(query.status().state, .ready)
        XCTAssertFalse(FileManager.default.fileExists(atPath: memoryPaths.invalidationURL.path))

        await store.checkpointAndClose()
    }

    /// P1-4: A newly created source incrementally upserted AFTER `reconcileNow()` started its
    /// SwiftData inventory MUST survive `pruneMissingSources` when that stale inventory finishes.
    func testNewlyIndexedSourceAfterInventoryStartSurvivesStalePruning() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let existingSnap = MemorySourceSnapshot.dictation(.init(
            id: UUID(),
            text: "Existing prune_baseline_token already in SwiftData.",
            appName: "Notes",
            bundleId: "com.apple.Notes",
            slackRecipient: nil,
            date: now
        ))
        let newlyCreatedSnap = MemorySourceSnapshot.dictation(.init(
            id: UUID(),
            text: "Brand new prune_protected_new_token created mid-reconcile.",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            slackRecipient: nil,
            date: now.addingTimeInterval(5)
        ))

        let gatedInventory = GatedInventoryProvider(snapshots: [existingSnap])
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: gatedInventory, clock: { now })

        // Start reconcileNow() whose inventory only contains `existingSnap`.
        let reconcileTask = Task { try await reconciler.reconcileNow() }
        await gatedInventory.waitUntilInventoryStarted()

        // Incrementally upsert `newlyCreatedSnap` AFTER inventory started.
        _ = try await store.upsertSource(newlyCreatedSnap.buildIndexedPayload())

        // Release stale reconcileNow() -> pruneMissingSources MUST NOT prune `newlyCreatedSnap`!
        gatedInventory.releaseInventory()
        let report = try await reconcileTask.value
        XCTAssertEqual(report.deletedCount, 0)

        let query = MemoryQueryService(paths: memoryPaths, clock: { now })
        XCTAssertEqual(query.search(.init(query: "prune_protected_new_token")).hits.count, 1, "Newly indexed source must survive stale pruning")
        XCTAssertEqual(query.search(.init(query: "prune_baseline_token")).hits.count, 1)

        await store.checkpointAndClose()
    }

    /// P1-5: A transient state transition to `.stale` (e.g., failed deletion leaving a residual row)
    /// MUST recover cleanly to `.ready` on the next error-free full `reconcileNow()` after pruning.
    func testTransientStaleStateRecoversToReadyAfterCleanFullReconcile() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let snapA = MemorySourceSnapshot.dictation(.init(
            id: UUID(),
            text: "Residual stale_retract_me_token that failed initial delete.",
            appName: "Notes",
            bundleId: "com.apple.Notes",
            slackRecipient: nil,
            date: now
        ))
        let snapB = MemorySourceSnapshot.dictation(.init(
            id: UUID(),
            text: "Healthy stale_keep_me_token that remains in SwiftData.",
            appName: "Notes",
            bundleId: "com.apple.Notes",
            slackRecipient: nil,
            date: now
        ))

        let inventory = MockInventoryProvider(snapshots: [snapA, snapB])
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory, clock: { now })
        _ = try await reconciler.reconcileNow()

        // Simulate canonical deletion of snapA + transient retraction failure leaving index `.stale`.
        inventory.setSnapshots([snapB])
        let currentControl = try XCTUnwrap(memoryPaths.readControlState())
        try memoryPaths.writeControlState(MemoryControlState(
            workspaceGeneration: currentControl.workspaceGeneration &+ 1,
            state: .stale,
            lastReconciledAt: currentControl.lastReconciledAt,
            lastReconciledInventoryStartedAt: currentControl.lastReconciledInventoryStartedAt,
            updatedAt: now
        ))

        let query = MemoryQueryService(paths: memoryPaths, clock: { now })
        XCTAssertEqual(query.status().state, .stale)

        // Clean full reconcile prunes residual snapA and recovers `.stale` -> `.ready`!
        let report = try await reconciler.reconcileNow()
        XCTAssertNil(report.skippedReason)
        XCTAssertEqual(report.deletedCount, 1)
        XCTAssertEqual(query.status().state, .ready)
        XCTAssertEqual(query.search(.init(query: "stale_retract_me_token")).hits.count, 0)
        XCTAssertEqual(query.search(.init(query: "stale_keep_me_token")).hits.count, 1)

        await store.checkpointAndClose()
    }

    /// P1-6: Non-ENOENT read errors on `memory_state.json` or `memory_invalidation.json`
    /// (e.g., unreadable `0o000` permissions) MUST fail closed as `.corrupt`, never `.missing`.
    func testUnreadableControlStateFailsClosedInsteadOfMissing() async throws {
        try memoryPaths.ensureWorkspaceDirectory()
        try Data("{\"state\":\"paused\"}".utf8).write(to: memoryPaths.stateURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: memoryPaths.stateURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: memoryPaths.stateURL.path)
        }

        if case .corrupt = memoryPaths.readControlStateChecked() {
            // Expected fail-closed result.
        } else {
            XCTFail("Unreadable memory_state.json must return .corrupt, not .missing")
        }

        let query = MemoryQueryService(paths: memoryPaths)
        XCTAssertEqual(query.status().state, .unavailable)
    }

    /// P1-7: Full workspace wipe MUST remove orphaned `.tmp-*` atomic-write residue files.
    func testWorkspaceWipeRemovesOrphanedTempFiles() async throws {
        let inventory = MockInventoryProvider(snapshots: sampleSnapshots())
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory)
        _ = try await reconciler.reconcileNow()

        let orphan1 = memoryPaths.workspaceDirectory.appendingPathComponent(".memory_overrides.json.tmp-stale")
        let orphan2 = memoryPaths.workspaceDirectory.appendingPathComponent("memory_state.json.tmp-crash")
        try Data("stale-temp".utf8).write(to: orphan1)
        try Data("crash-temp".utf8).write(to: orphan2)

        let quiesced = await reconciler.quiesceForWorkspaceClear()
        let wiped = await reconciler.clearForWorkspaceWipe()
        XCTAssertTrue(quiesced)
        XCTAssertTrue(wiped)

        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan2.path))
        await store.checkpointAndClose()
    }

    /// Round 3 P1-1: When `memory_state.json` was `.missing` prior to `quiesceForWorkspaceClear()`
    /// while `memory.sqlite` already existed with a fenced `meta.state` (`.stale`, `.paused`,
    /// or `.unavailable`), `resumeAfterAbortedWorkspaceClear()` MUST simply remove the temporary
    /// `.clearing` sidecar and preserve SQLite's exact `meta.state` — NEVER coercing to `.ready`.
    func testAbortedClearWithMissingSidecarPreservesSQLiteFencedState() async throws {
        let inventory = MockInventoryProvider(snapshots: sampleSnapshots())
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory)
        _ = try await reconciler.reconcileNow()
        await store.checkpointAndClose()

        let query = MemoryQueryService(paths: memoryPaths)

        for fencedState in [MemoryIndexState.stale, .paused, .unavailable] {
            // Mutate SQLite `meta.state` directly and remove `memory_state.json` sidecar.
            let rwDB = try MemorySQLiteDatabase(url: memoryPaths.databaseURL, mode: .readWrite, paths: memoryPaths)
            try rwDB.inWriteTransaction {
                try rwDB.writeMetaValue(fencedState.rawValue, forKey: "state")
            }
            _ = try? rwDB.walCheckpointTruncate()
            rwDB.close()
            try? FileManager.default.removeItem(at: memoryPaths.stateURL)
            MemoryQueryService.evictCachedReader(for: memoryPaths)

            XCTAssertFalse(FileManager.default.fileExists(atPath: memoryPaths.stateURL.path))
            XCTAssertEqual(query.status().state, fencedState, "Pre-clear reader must honor SQLite meta.state=\(fencedState.rawValue)")

            let quiesced = await reconciler.quiesceForWorkspaceClear()
            XCTAssertTrue(quiesced)
            XCTAssertEqual(memoryPaths.readControlState()?.state, .clearing)

            await reconciler.resumeAfterAbortedWorkspaceClear()

            XCTAssertFalse(
                FileManager.default.fileExists(atPath: memoryPaths.stateURL.path),
                "Abort from missing sidecar must remove temporary .clearing sidecar, not synthesize .ready"
            )
            XCTAssertEqual(
                query.status().state,
                fencedState,
                "Abort from missing sidecar must preserve SQLite meta.state=\(fencedState.rawValue), never .ready"
            )
        }

        await store.checkpointAndClose()
    }

    /// Round 3 P1-5: `memory_invalidation.lock` (`0o600`, backup-excluded) serializes concurrent
    /// invalidation read-modify-writes so no dirty source is lost, and workspace wipe removes both
    /// `memory_invalidation.json` and `memory_invalidation.lock`.
    func testInvalidationLockSerializesConcurrentInvalidationsAndIsRemovedOnWipe() async throws {
        let inventory = MockInventoryProvider(snapshots: sampleSnapshots())
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory)
        _ = try await reconciler.reconcileNow()

        let ids = (0..<12).map { _ in UUID().uuidString.lowercased() }
        let paths = self.memoryPaths!

        try await withThrowingTaskGroup(of: Void.self) { group in
            for (idx, id) in ids.enumerated() {
                group.addTask {
                    try paths.recordExternalInvalidation(
                        sourceType: .meeting,
                        sourceID: id,
                        at: Date(timeIntervalSince1970: 1_750_000_500 + Double(idx))
                    )
                }
            }
            try await group.waitForAll()
        }

        // Verify lock file exists with 0o600 permissions and all 12 dirty sources survived!
        XCTAssertTrue(FileManager.default.fileExists(atPath: memoryPaths.invalidationLockURL.path))
        let lockAttrs = try FileManager.default.attributesOfItem(atPath: memoryPaths.invalidationLockURL.path)
        let lockPerms = (lockAttrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(lockPerms, 0o600)

        if case .valid(let marker) = memoryPaths.readInvalidationMarkerChecked() {
            XCTAssertEqual(Set(marker.dirtySources).count, ids.count, "Concurrent locked writes must preserve all dirty sources")
            XCTAssertEqual(marker.invalidatedAt.timeIntervalSince1970, 1_750_000_511, accuracy: 0.01)
        } else {
            XCTFail("Expected valid invalidation marker after concurrent writes")
        }

        // Workspace wipe must remove BOTH memory_invalidation.json and memory_invalidation.lock.
        let quiesced = await reconciler.quiesceForWorkspaceClear()
        let wiped = await reconciler.clearForWorkspaceWipe()
        XCTAssertTrue(quiesced)
        XCTAssertTrue(wiped)
        XCTAssertFalse(FileManager.default.fileExists(atPath: memoryPaths.invalidationURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: memoryPaths.invalidationLockURL.path))

        await store.checkpointAndClose()
    }

    /// Round 3 P1-6: An older full-inventory `upsertSourcesBatch` captured at `fetchStartSequence`
    /// MUST NOT overwrite a newer incremental `upsertSource` revision that committed while the
    /// full inventory was in flight.
    func testStaleFullInventoryBatchDoesNotOverwriteNewerIncrementalRevision() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let meetingID = UUID()

        let revisionA = MemorySourceSnapshot.meeting(.init(
            id: meetingID,
            displayTitle: "Architecture Review",
            startedAt: now,
            endedAt: now.addingTimeInterval(600),
            detectedApp: "Zoom",
            organizerName: "Alex",
            attendeeNames: ["Alex"],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: "Old stale_revision_alpha_body from before incremental update.",
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "none",
            activeTranscriptContent: nil,
            sourceUpdatedAt: now
        ))
        let revisionB = MemorySourceSnapshot.meeting(.init(
            id: meetingID,
            displayTitle: "Architecture Review",
            startedAt: now,
            endedAt: now.addingTimeInterval(600),
            detectedApp: "Zoom",
            organizerName: "Alex",
            attendeeNames: ["Alex"],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: "New fresh_revision_beta_body committed incrementally mid-reconcile.",
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "none",
            activeTranscriptContent: nil,
            sourceUpdatedAt: now.addingTimeInterval(30)
        ))

        let gatedInventory = GatedInventoryProvider(snapshots: [revisionA])
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: gatedInventory, clock: { now })

        // Start full reconcile holding revision A at `fetchStartSequence`.
        let fullPass = Task { try await reconciler.reconcileNow() }
        await gatedInventory.waitUntilInventoryStarted()

        // While full reconcile is paused in flight, commit newer revision B incrementally!
        let upsertResultB = try await store.upsertSource(revisionB.buildIndexedPayload())
        XCTAssertEqual(upsertResultB, .insertedOrUpdated)

        // Release stale full reconcile -> its `upsertSourcesBatch` must skip revision A!
        gatedInventory.releaseInventory()
        _ = try await fullPass.value

        let query = MemoryQueryService(paths: memoryPaths, clock: { now })
        XCTAssertEqual(
            query.search(.init(query: "fresh_revision_beta_body")).hits.count,
            1,
            "Newer incremental revision B MUST survive stale full-pass batch"
        )
        XCTAssertEqual(
            query.search(.init(query: "stale_revision_alpha_body")).hits.count,
            0,
            "Stale revision A MUST NOT overwrite newer incremental revision B"
        )

        await store.checkpointAndClose()
    }

    /// Round 3 P1-7: If the workspace directory cannot be read during `clearForWorkspaceWipe`'s
    /// temp-file verification pass, wipe MUST fail closed (`false`) and never publish `.ready`.
    func testWorkspaceWipeFailsClosedWhenTempVerificationCannotReadDirectory() async throws {
        let inventory = MockInventoryProvider(snapshots: sampleSnapshots())
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory)
        _ = try await reconciler.reconcileNow()

        let quiesced = await reconciler.quiesceForWorkspaceClear()
        XCTAssertTrue(quiesced)

        // Remove read permission (`0o300`: write+execute only) on workspaceDirectory so
        // `contentsOfDirectory` inside `orphanedTempFileURLs` throws `EACCES`.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o300],
            ofItemAtPath: memoryPaths.workspaceDirectory.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: memoryPaths.workspaceDirectory.path
            )
        }

        let wiped = await reconciler.clearForWorkspaceWipe()
        XCTAssertFalse(wiped, "Workspace wipe must fail closed when temp-file verification throws")

        // Restore read permission to verify control state was fenced `.unavailable` (never `.ready`).
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: memoryPaths.workspaceDirectory.path
        )
        XCTAssertEqual(memoryPaths.readControlState()?.state, .unavailable)

        await store.checkpointAndClose()
    }

    /// Round 4 P1-1: When `memory_state.json` is `.missing` and `memory.sqlite` exists with
    /// `meta.state = 'paused'` and `workspace_generation = 42`, an aborted workspace clear
    /// followed by the next periodic `reconcileNow()` (and `openForWritesIfAllowed()`) MUST
    /// keep the DB paused and preserve SQLite `meta.state` & `workspace_generation` intact.
    func testAbortedClearAndSubsequentReconcileKeepsSQLitePausedDBPausedWhenSidecarMissing() async throws {
        let inventory = MockInventoryProvider(snapshots: sampleSnapshots())
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory)
        _ = try await reconciler.reconcileNow()
        await store.checkpointAndClose()

        // Directly set SQLite `meta.state = 'paused'` and `workspace_generation = '42'`
        // and remove `memory_state.json` so only SQLite holds the durable fence.
        let rwDB = try MemorySQLiteDatabase(url: memoryPaths.databaseURL, mode: .readWrite, paths: memoryPaths)
        try rwDB.inWriteTransaction {
            try rwDB.writeMetaValue(MemoryIndexState.paused.rawValue, forKey: "state")
            try rwDB.writeMetaValue("42", forKey: "workspace_generation")
        }
        _ = try? rwDB.walCheckpointTruncate()
        rwDB.close()
        try? FileManager.default.removeItem(at: memoryPaths.stateURL)
        MemoryQueryService.evictCachedReader(for: memoryPaths)

        let quiesced = await reconciler.quiesceForWorkspaceClear()
        XCTAssertTrue(quiesced)
        await reconciler.resumeAfterAbortedWorkspaceClear()

        // Next periodic reconcile tick & explicit open MUST honor SQLite `.paused`!
        let tick = try await reconciler.reconcileNow()
        XCTAssertEqual(tick.skippedReason, "paused", "Reconcile must honor SQLite meta.state=.paused when sidecar is missing")
        try await store.openForWritesIfAllowed()

        // Sidecar must remain absent, and SQLite meta.state + workspace_generation must be untouched!
        XCTAssertFalse(FileManager.default.fileExists(atPath: memoryPaths.stateURL.path))
        let roDB = try MemorySQLiteDatabase(url: memoryPaths.databaseURL, mode: .readOnly, paths: memoryPaths)
        let meta = try roDB.readAllMeta()
        roDB.close()
        XCTAssertEqual(meta["state"], MemoryIndexState.paused.rawValue)
        XCTAssertEqual(meta["workspace_generation"], "42")

        let query = MemoryQueryService(paths: memoryPaths)
        XCTAssertEqual(query.status().state, .paused)

        await reconciler.shutdown()
    }

    /// Round 4 P1-5: Inode-verified `withInvalidationLock` (`LOCK_EX` / `LOCK_SH`) blocks
    /// readers while an exclusive lock is held, survives a concurrent wipe unlinking
    /// `memory_invalidation.lock` under `LOCK_EX`, and retries cleanly on the fresh inode.
    func testInodeVerifiedInvalidationLockSurvivesConcurrentWipeAndBlocksSharedReaders() async throws {
        try memoryPaths.ensureWorkspaceDirectory()
        let paths = self.memoryPaths!
        let initialID = UUID().uuidString.lowercased()
        let freshID = UUID().uuidString.lowercased()
        let t1 = Date(timeIntervalSince1970: 1_750_001_000)
        let t2 = Date(timeIntervalSince1970: 1_750_002_000)

        try paths.recordExternalInvalidation(sourceType: .meeting, sourceID: initialID, at: t1)

        let enteredLock = DispatchSemaphore(value: 0)
        let allowRelease = DispatchSemaphore(value: 0)

        // Hold LOCK_EX and unlink BOTH invalidation json + lock file while holding LOCK_EX!
        let wipeTask = Task.detached {
            try paths.withInvalidationLock(shared: false) {
                enteredLock.signal()
                allowRelease.wait()
                if FileManager.default.fileExists(atPath: paths.invalidationURL.path) {
                    try FileManager.default.removeItem(at: paths.invalidationURL)
                }
                if FileManager.default.fileExists(atPath: paths.invalidationLockURL.path) {
                    try FileManager.default.removeItem(at: paths.invalidationLockURL)
                }
            }
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                enteredLock.wait()
                continuation.resume()
            }
        }

        // Launch concurrent LOCK_SH reader and LOCK_EX writer while old inode is locked & unlinked.
        let writerTask = Task.detached {
            try paths.recordExternalInvalidation(sourceType: .meeting, sourceID: freshID, at: t2)
        }
        let readerTask = Task.detached { () -> MemoryStoragePaths.InvalidationReadResult in
            paths.readInvalidationMarkerLocked()
        }

        // Release the exclusive wipe lock after brief overlap.
        try await Task.sleep(for: .milliseconds(30))
        allowRelease.signal()

        try await wipeTask.value
        try await writerTask.value
        let readerResult = await readerTask.value

        // Reader must never fail with .corrupt/.unavailable across inode rotation (sees either .missing or .valid).
        switch readerResult {
        case .missing, .valid:
            break
        case .corrupt(let reason), .unavailable(let reason):
            XCTFail("Shared inode-verified reader must not observe failure across wipe/replace: \(reason)")
        }

        // Final marker on disk must contain `freshID` cleanly (never lost across inode rotation).
        if case .valid(let finalMarker) = paths.readInvalidationMarkerLocked() {
            XCTAssertTrue(finalMarker.dirtySources.contains("meeting:\(freshID)"))
        } else {
            XCTFail("Expected fresh invalidation marker written after inode-verified retry")
        }
    }

    /// Round 4 P1-6: Serialized snapshot→commit passes in `MemoryReconciler` guarantee that
    /// an older full `reconcileNow()` or `rebuild()` holding revision A can NEVER suppress or
    /// overwrite a concurrent incremental `indexSource()` for newer revision B — revision B
    /// ALWAYS wins regardless of commit order.
    func testSerializedSnapshotPassesEnsureNewerIncrementalRevisionBAlwaysWinsOverFullReconcileAndRebuild() async throws {
        final class DualPhaseInventoryProvider: MemoryInventoryProvider, @unchecked Sendable {
            private let lock = NSLock()
            private var fullSnapshots: [MemorySourceSnapshot]
            private var liveSnapshot: MemorySourceSnapshot
            private var didEnterFull = false
            private var isFullReleased = false
            private var fullEnteredContinuation: CheckedContinuation<Void, Never>?
            private var fullReleaseContinuation: CheckedContinuation<Void, Never>?
            private var incrementalFetchedWhileFullActive = false

            init(fullSnapshots: [MemorySourceSnapshot], liveSnapshot: MemorySourceSnapshot) {
                self.fullSnapshots = fullSnapshots
                self.liveSnapshot = liveSnapshot
            }

            func resetGate(fullSnapshots: [MemorySourceSnapshot], liveSnapshot: MemorySourceSnapshot) {
                lock.withLock {
                    self.fullSnapshots = fullSnapshots
                    self.liveSnapshot = liveSnapshot
                    self.didEnterFull = false
                    self.isFullReleased = false
                    self.fullEnteredContinuation = nil
                    self.fullReleaseContinuation = nil
                    self.incrementalFetchedWhileFullActive = false
                }
            }

            func didIncrementalFetchWhileFullActive() -> Bool {
                lock.withLock { incrementalFetchedWhileFullActive }
            }

            func waitUntilFullInventoryStarted() async {
                await withCheckedContinuation { cont in
                    let alreadyEntered: Bool = lock.withLock {
                        if didEnterFull { return true }
                        fullEnteredContinuation = cont
                        return false
                    }
                    if alreadyEntered { cont.resume() }
                }
            }

            func releaseFullInventory() {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    isFullReleased = true
                    let c = fullReleaseContinuation
                    fullReleaseContinuation = nil
                    return c
                }
                cont?.resume()
            }

            func fetchAllSnapshotsChecked() async throws -> [MemorySourceSnapshot] {
                let entered: CheckedContinuation<Void, Never>? = lock.withLock {
                    didEnterFull = true
                    let c = fullEnteredContinuation
                    fullEnteredContinuation = nil
                    return c
                }
                entered?.resume()

                await withCheckedContinuation { cont in
                    let resumeNow: Bool = lock.withLock {
                        if isFullReleased { return true }
                        fullReleaseContinuation = cont
                        return false
                    }
                    if resumeNow { cont.resume() }
                }
                return lock.withLock { fullSnapshots }
            }

            func fetchSnapshotChecked(type: MemorySourceType, id: UUID) async throws -> MemorySourceSnapshot? {
                lock.withLock {
                    if didEnterFull && !isFullReleased {
                        incrementalFetchedWhileFullActive = true
                    }
                }
                let snap = lock.withLock { liveSnapshot }
                return (snap.sourceType == type && snap.sourceID == id.uuidString.lowercased()) ? snap : nil
            }
        }

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let meetingID = UUID()

        func makeMeeting(notes: String, updatedAt: Date) -> MemorySourceSnapshot {
            .meeting(.init(
                id: meetingID,
                displayTitle: "Design Review",
                startedAt: now,
                endedAt: now.addingTimeInterval(600),
                detectedApp: "Zoom",
                organizerName: "Alex",
                attendeeNames: ["Alex"],
                attendeeEmails: [],
                speakerAliases: [:],
                userNotes: notes,
                postMeetingNotes: nil,
                actionItems: [],
                activeTranscriptKind: "none",
                activeTranscriptContent: nil,
                sourceUpdatedAt: updatedAt
            ))
        }

        let revA = makeMeeting(notes: "Stale full_pass_rev_alpha_token before update.", updatedAt: now)
        let revB = makeMeeting(notes: "Fresh incremental_rev_beta_token after update.", updatedAt: now.addingTimeInterval(30))

        let provider = DualPhaseInventoryProvider(fullSnapshots: [revA], liveSnapshot: revB)
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: provider, clock: { now })

        // Case 1: Full `reconcileNow()` (rev A) vs concurrent `indexSource()` (rev B).
        let reconcileTask = Task { try await reconciler.reconcileNow() }
        await provider.waitUntilFullInventoryStarted()

        let incrementalTask = Task {
            await reconciler.indexSource(type: .meeting, id: meetingID)
        }
        // Let incrementalTask enqueue behind reconcileNow() in the FIFO serializer.
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(
            provider.didIncrementalFetchWhileFullActive(),
            "FIFO serializer must queue indexSource behind in-flight reconcileNow"
        )

        provider.releaseFullInventory()
        _ = try await reconcileTask.value
        await incrementalTask.value

        let query = MemoryQueryService(paths: memoryPaths, clock: { now })
        XCTAssertEqual(query.search(.init(query: "incremental_rev_beta_token")).hits.count, 1, "Revision B MUST win over full reconcile")
        XCTAssertEqual(query.search(.init(query: "full_pass_rev_alpha_token")).hits.count, 0, "Stale revision A MUST NOT win")

        // Case 2: Full `rebuild()` (rev C) vs concurrent `indexSource()` (rev D).
        let revC = makeMeeting(notes: "Stale rebuild_rev_gamma_token before update.", updatedAt: now.addingTimeInterval(60))
        let revD = makeMeeting(notes: "Fresh rebuild_incremental_rev_delta_token after update.", updatedAt: now.addingTimeInterval(90))
        provider.resetGate(fullSnapshots: [revC], liveSnapshot: revD)

        let rebuildTask = Task { try await reconciler.rebuild() }
        await provider.waitUntilFullInventoryStarted()

        let incrementalDuringRebuild = Task {
            await reconciler.indexSource(type: .meeting, id: meetingID)
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(
            provider.didIncrementalFetchWhileFullActive(),
            "FIFO serializer must queue indexSource behind in-flight rebuild"
        )

        provider.releaseFullInventory()
        _ = try await rebuildTask.value
        await incrementalDuringRebuild.value

        XCTAssertEqual(query.search(.init(query: "rebuild_incremental_rev_delta_token")).hits.count, 1, "Revision D MUST win over in-flight rebuild")
        XCTAssertEqual(query.search(.init(query: "rebuild_rev_gamma_token")).hits.count, 0, "Stale rebuild revision C MUST NOT win")

        await store.checkpointAndClose()
    }

    /// Round 5 P1-1: A `rebuild()` queued behind an active `reconcileNow()` in the FIFO
    /// snapshot-pass queue captures `controlEpoch` BEFORE awaiting the FIFO turn. If
    /// `clearAndPause()` runs while `rebuild()` is queued, `rebuild()` MUST abort immediately
    /// after acquiring the turn without reading SwiftData or repopulating `memory.sqlite`.
    func testQueuedRebuildBehindActiveReconcileIsAbortedByClearAndPause() async throws {
        final class CountingGatedInventoryProvider: MemoryInventoryProvider, @unchecked Sendable {
            private let lock = NSLock()
            private let snapshots: [MemorySourceSnapshot]
            private var fetchAllCalls = 0
            private var didEnterFirstFetch = false
            private var isFirstFetchReleased = false
            private var enteredContinuation: CheckedContinuation<Void, Never>?
            private var releaseContinuation: CheckedContinuation<Void, Never>?

            init(snapshots: [MemorySourceSnapshot]) {
                self.snapshots = snapshots
            }

            func totalFetchAllCalls() -> Int {
                lock.withLock { fetchAllCalls }
            }

            func waitUntilFirstFetchStarted() async {
                await withCheckedContinuation { cont in
                    let alreadyEntered: Bool = lock.withLock {
                        if didEnterFirstFetch { return true }
                        enteredContinuation = cont
                        return false
                    }
                    if alreadyEntered { cont.resume() }
                }
            }

            func releaseFirstFetch() {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    isFirstFetchReleased = true
                    let c = releaseContinuation
                    releaseContinuation = nil
                    return c
                }
                cont?.resume()
            }

            func fetchAllSnapshotsChecked() async throws -> [MemorySourceSnapshot] {
                let (callNum, entered): (Int, CheckedContinuation<Void, Never>?) = lock.withLock {
                    fetchAllCalls += 1
                    let num = fetchAllCalls
                    if num == 1 {
                        didEnterFirstFetch = true
                        let c = enteredContinuation
                        enteredContinuation = nil
                        return (num, c)
                    }
                    return (num, nil)
                }
                entered?.resume()

                if callNum == 1 {
                    await withCheckedContinuation { cont in
                        let resumeNow: Bool = lock.withLock {
                            if isFirstFetchReleased { return true }
                            releaseContinuation = cont
                            return false
                        }
                        if resumeNow { cont.resume() }
                    }
                }
                return snapshots
            }

            func fetchSnapshotChecked(type: MemorySourceType, id: UUID) async throws -> MemorySourceSnapshot? {
                snapshots.first { $0.sourceType == type && $0.sourceID == id.uuidString.lowercased() }
            }
        }

        let provider = CountingGatedInventoryProvider(snapshots: sampleSnapshots())
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: provider)

        // 1. Start active reconcileNow() and block it mid-inventory.
        let reconcileTask = Task { try await reconciler.reconcileNow() }
        await provider.waitUntilFirstFetchStarted()

        // 2. Enqueue rebuild() behind the active reconcileNow() in the FIFO queue.
        let rebuildTask = Task { try await reconciler.rebuild() }
        // Yield long enough for rebuild() to call admitRebuild() and suspend on acquireSnapshotPassTurn().
        try await Task.sleep(for: .milliseconds(40))

        // 3. Preempt with clearAndPause() while rebuild() is waiting in the FIFO queue.
        try await reconciler.clearAndPause()

        // 4. Release the active reconcileNow() so rebuild() wakes up and takes the FIFO turn.
        provider.releaseFirstFetch()
        let reconcileReport = try await reconcileTask.value
        let rebuildReport = try await rebuildTask.value

        XCTAssertEqual(reconcileReport.skippedReason, "fenced_after_inventory")
        XCTAssertEqual(
            rebuildReport.skippedReason,
            "fenced_by_control_transition",
            "Queued rebuild admitted before clearAndPause() must abort immediately without touching SQLite"
        )
        XCTAssertEqual(
            provider.totalFetchAllCalls(),
            1,
            "Aborted queued rebuild must not run SwiftData inventory after epoch mismatch"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: memoryPaths.databaseURL.path),
            "memory.sqlite must remain wiped/absent after clearAndPause()"
        )
        XCTAssertEqual(memoryPaths.readControlState()?.state, .paused)

        let query = MemoryQueryService(paths: memoryPaths)
        XCTAssertEqual(query.status().state, .paused)

        await reconciler.shutdown()
    }

    /// Round 5 P1-2: After an aborted workspace clear of a SQLite-only `.stale` DB (missing
    /// `memory_state.json`), readers MUST immediately see `.stale` (including empty queries),
    /// failed reconciles and `openForWritesIfAllowed()` MUST NOT lift `.stale` to `.ready`,
    /// and ONLY a complete, error-free full `reconcileNow()` cleanly prunes residual rows and
    /// recovers `.stale` -> `.ready` while preserving `workspace_generation`.
    func testAbortedClearWithMissingSidecarPreservesSQLiteStaleFenceUntilCleanReconcile() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let deletedResidual = MemorySourceSnapshot.dictation(.init(
            id: UUID(),
            text: "Residual stale_aborted_clear_residual_token pending pruning.",
            appName: "Notes",
            bundleId: "com.apple.Notes",
            slackRecipient: nil,
            date: now
        ))
        let healthySurviving = MemorySourceSnapshot.dictation(.init(
            id: UUID(),
            text: "Healthy stale_aborted_clear_healthy_token kept in SwiftData.",
            appName: "Notes",
            bundleId: "com.apple.Notes",
            slackRecipient: nil,
            date: now
        ))

        let inventory = MockInventoryProvider(snapshots: [deletedResidual, healthySurviving])
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory, clock: { now })
        _ = try await reconciler.reconcileNow()
        await store.checkpointAndClose()

        // Remove `deletedResidual` from SwiftData, mark SQLite `meta.state = 'stale'` with
        // `workspace_generation = 42`, and delete `memory_state.json` so only SQLite holds `.stale`.
        inventory.setSnapshots([healthySurviving])
        let rwDB = try MemorySQLiteDatabase(url: memoryPaths.databaseURL, mode: .readWrite, paths: memoryPaths)
        try rwDB.inWriteTransaction {
            try rwDB.writeMetaValue(MemoryIndexState.stale.rawValue, forKey: "state")
            try rwDB.writeMetaValue("42", forKey: "workspace_generation")
        }
        _ = try? rwDB.walCheckpointTruncate()
        rwDB.close()
        try? FileManager.default.removeItem(at: memoryPaths.stateURL)
        MemoryQueryService.evictCachedReader(for: memoryPaths)

        let quiesced = await reconciler.quiesceForWorkspaceClear()
        XCTAssertTrue(quiesced)
        await reconciler.resumeAfterAbortedWorkspaceClear()

        // 1. Immediately after aborted clear: sidecar stays absent, SQLite meta is intact,
        //    and EVERY reader entrypoint (status, search, empty search, commitments) sees `.stale`.
        XCTAssertFalse(FileManager.default.fileExists(atPath: memoryPaths.stateURL.path))
        let query = MemoryQueryService(paths: memoryPaths, clock: { now })
        XCTAssertEqual(query.status().state, .stale)
        XCTAssertEqual(query.status().workspaceGeneration, 42)
        let staleSearch = query.search(.init(query: "stale_aborted_clear_residual_token"))
        XCTAssertEqual(staleSearch.status, .stale)
        XCTAssertEqual(staleSearch.workspaceGeneration, 42)
        XCTAssertEqual(staleSearch.hits.count, 0)
        let emptyQuerySearch = query.search(.init(query: "   "))
        XCTAssertEqual(emptyQuerySearch.status, .stale, "Empty query must also honor SQLite-only .stale fence")
        XCTAssertEqual(emptyQuerySearch.workspaceGeneration, 42)
        XCTAssertEqual(query.listCommitments().status, .stale)

        // 2. A failing reconcile pass MUST NOT lift `.stale` -> `.ready`.
        inventory.setFailure(true)
        do {
            _ = try await reconciler.reconcileNow()
            XCTFail("Expected reconcileNow() to throw when inventory fetch fails")
        } catch {
            // Expected
        }
        XCTAssertEqual(query.status().state, .stale, "Failed reconcile must not lift SQLite .stale fence")
        XCTAssertEqual(query.status().workspaceGeneration, 42)

        // 3. Opening for writes alone MUST NOT lift `.stale` -> `.ready`.
        try await store.openForWritesIfAllowed()
        XCTAssertEqual(query.status().state, .stale, "openForWritesIfAllowed must preserve .stale")
        XCTAssertEqual(query.status().workspaceGeneration, 42)

        // 4. ONLY a complete, error-free full reconcile cleanly prunes residual rows and recovers `.ready`.
        inventory.setFailure(false)
        let cleanReport = try await reconciler.reconcileNow()
        XCTAssertNil(cleanReport.skippedReason)
        XCTAssertEqual(cleanReport.deletedCount, 1)
        XCTAssertEqual(query.status().state, .ready)
        XCTAssertEqual(query.status().workspaceGeneration, 42)
        XCTAssertEqual(query.search(.init(query: "stale_aborted_clear_residual_token")).hits.count, 0)
        XCTAssertEqual(query.search(.init(query: "stale_aborted_clear_healthy_token")).hits.count, 1)

        await reconciler.shutdown()
    }

    /// Round 5 P1-6: `withInvalidationLock(shared: true)` MUST NEVER execute its closure unlocked.
    /// When `workspaceDirectory` is confirmed absent (`ENOENT`), `readInvalidationMarkerLocked()`
    /// returns `.missing` directly without creating the directory or invoking an unlocked read;
    /// when locking fails for any permission/missing-lock reason, callers fail closed (`.unavailable`).
    func testInvalidationLockNeverRunsUnlockedOnMissingDirOrPermissionDenied() async throws {
        // 1. Confirmed absent workspace directory (`ENOENT`): closure never runs, locked read returns `.missing`.
        let absentDir = tempRoot.appendingPathComponent("AbsentMemoryWorkspace", isDirectory: true)
        let absentPaths = MemoryStoragePaths(workspaceDirectory: absentDir, storeIdentityHash: "absent-lock-test")
        var absentClosureRan = false
        XCTAssertThrowsError(
            try absentPaths.withInvalidationLock(shared: true) {
                absentClosureRan = true
            },
            "withInvalidationLock(shared: true) must never execute body unlocked when workspace dir is absent"
        )
        XCTAssertFalse(absentClosureRan)
        XCTAssertEqual(absentPaths.readInvalidationMarkerLocked(), .missing)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: absentDir.path),
            "Shared read on absent workspace must not create workspaceDirectory"
        )

        // 2. Read-only workspace directory (`0o500`) with `memory_invalidation.lock` absent:
        //    even if `memory.sqlite` + `memory_state.json` are `.ready`, readers MUST fail closed
        //    as `.unavailable` instead of reading `memory_invalidation.json` without `LOCK_SH`.
        let roDir = tempRoot.appendingPathComponent("ReadOnlyNoLockWorkspace", isDirectory: true)
        let roPaths = MemoryStoragePaths(workspaceDirectory: roDir, storeIdentityHash: "ro-no-lock-test")
        let inventory = MockInventoryProvider(snapshots: sampleSnapshots())
        let store = MemoryStore(paths: roPaths)
        let reconciler = MemoryReconciler(store: store, inventory: inventory)
        _ = try await reconciler.reconcileNow()
        await store.checkpointAndClose()
        try? FileManager.default.removeItem(at: roPaths.invalidationLockURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: roPaths.invalidationLockURL.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roDir.path)
            MemoryQueryService.evictCachedReader(for: roPaths)
        }

        var roClosureRan = false
        XCTAssertThrowsError(
            try roPaths.withInvalidationLock(shared: true) {
                roClosureRan = true
            },
            "withInvalidationLock(shared: true) must fail closed when lock file cannot be created or opened"
        )
        XCTAssertFalse(roClosureRan)

        if case .unavailable = roPaths.readInvalidationMarkerLocked() {
            // Expected fail-closed result.
        } else {
            XCTFail("readInvalidationMarkerLocked must return .unavailable when lock cannot be acquired")
        }

        let query = MemoryQueryService(paths: roPaths)
        XCTAssertEqual(
            query.status().state,
            .unavailable,
            "MemoryQueryService must fail closed as .unavailable when invalidation lock cannot be acquired"
        )

        // 3. Untraversable parent directory (`0o000` -> `EACCES`): must fail closed as `.unavailable`
        //    rather than mistaking `fileExists == false` for `.missing`.
        let blockedParent = tempRoot.appendingPathComponent("BlockedInvalidationParent", isDirectory: true)
        let nestedDir = blockedParent.appendingPathComponent("Workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let blockedPaths = MemoryStoragePaths(workspaceDirectory: nestedDir, storeIdentityHash: "blocked-parent-test")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blockedParent.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blockedParent.path)
        }

        var blockedClosureRan = false
        XCTAssertThrowsError(
            try blockedPaths.withInvalidationLock(shared: true) {
                blockedClosureRan = true
            }
        )
        XCTAssertFalse(blockedClosureRan)
        if case .unavailable = blockedPaths.readInvalidationMarkerLocked() {
            // Expected fail-closed result.
        } else {
            XCTFail("Untraversable parent directory must fail closed as .unavailable, never .missing")
        }
    }
}
