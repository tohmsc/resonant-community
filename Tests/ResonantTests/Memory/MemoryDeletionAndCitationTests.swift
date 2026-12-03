import Foundation
import XCTest
@testable import Resonant

@MainActor
final class MemoryDeletionAndCitationTests: XCTestCase {
    private var tempRoot: URL!
    private var supportRoot: URL!
    private var dataStore: DataStore!
    private var memoryPaths: MemoryStoragePaths!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantMemoryCitationTests-\(UUID().uuidString)", isDirectory: true)
        supportRoot = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: supportRoot, withIntermediateDirectories: true)

        let storeURL = tempRoot.appendingPathComponent("Resonant.store")
        dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        memoryPaths = MemoryStoragePaths.resolve(
            forStoreURL: storeURL,
            directoryOverride: tempRoot.appendingPathComponent("Memory", isDirectory: true)
        )
    }

    override func tearDown() async throws {
        MemoryQueryService.evictCachedReader(for: memoryPaths)
        dataStore = nil
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    private func makeReconciler() -> (MemoryStore, MemoryReconciler) {
        let store = MemoryStore(paths: memoryPaths)
        let container = dataStore.container
        let provider = SwiftDataMemoryInventoryProvider(
            containerProvider: { container },
            appSupportRoot: supportRoot
        )
        let reconciler = MemoryReconciler(store: store, inventory: provider)
        return (store, reconciler)
    }

    func testAllowlistExcludesActiveMeetingsAndSensitiveDictationFieldsAndIndexesMemoVariants() async throws {
        // 1. Active meeting (activeJSONLPath != nil) MUST be excluded.
        let activeMeeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            customTitle: "Active Secret Capture",
            activeJSONLPath: "meetings/active-session.jsonl",
            userNotes: "active_capture_unique_token_999"
        )
        _ = await dataStore.save(activeMeeting)

        // 2. Dictation with sensitive fields that MUST NOT be indexed.
        let dictation = DictationEntry(
            id: UUID(),
            text: "Ship the quarterly roadmap update to engineering.",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "window_secret_token_alpha",
            browserURL: "https://secret-browser-url.example.com/private_token_beta",
            slackRecipient: "priya.patel",
            wordCount: 7,
            duration: 4.2,
            mode: .dictation,
            date: Date(),
            selectedText: "selected_secret_token_gamma",
            focusedFieldContent: "focused_secret_token_delta",
            visibleTextSnippetsJSON: encodeJSONStringArray(["visible_secret_token_epsilon"])
        )
        _ = await dataStore.save(dictation)

        // 3. Memo with both raw text and distilledText indexed separately.
        let memo = MemoEntry(
            id: UUID(),
            text: "Raw memo thought about café Espresso — multi-byte UTF-8 span test.",
            title: "Coffee Memo",
            duration: 12,
            date: Date(),
            distilledText: "Distilled memo action: buy dark roast beans."
        )
        _ = await dataStore.save(memo)

        let (store, reconciler) = makeReconciler()
        let report = try await reconciler.reconcileNow()
        XCTAssertNil(report.skippedReason)
        XCTAssertEqual(report.totalInventoryCount, 2) // active meeting excluded!

        let query = MemoryQueryService(paths: memoryPaths)
        // Active meeting excluded:
        XCTAssertEqual(query.search(.init(query: "active_capture_unique_token_999")).hits.count, 0)
        // Sensitive dictation fields excluded:
        for secret in [
            "window_secret_token_alpha",
            "private_token_beta",
            "selected_secret_token_gamma",
            "focused_secret_token_delta",
            "visible_secret_token_epsilon",
        ] {
            XCTAssertEqual(query.search(.init(query: secret)).hits.count, 0, "Secret field leaked: \(secret)")
        }

        // Canonical dictation text & slackRecipient mention indexed:
        let dictHits = query.search(.init(query: "quarterly roadmap")).hits
        XCTAssertEqual(dictHits.count, 1)
        XCTAssertEqual(dictHits[0].citation.fieldVariant, MemoryFieldVariant.dictationText)

        // Verify slack_recipient mention exists in DB.
        let roDB = try MemorySQLiteDatabase(url: memoryPaths.databaseURL, mode: .readOnly, paths: memoryPaths)
        let mentions = try roDB.query(
            "SELECT raw_key, key_origin, role FROM source_mentions WHERE source_type = 'dictation';"
        ) { stmt in
            (
                MemorySQLiteDatabase.columnText(stmt, 0) ?? "",
                MemorySQLiteDatabase.columnText(stmt, 1) ?? "",
                MemorySQLiteDatabase.columnText(stmt, 2) ?? ""
            )
        }
        roDB.close()
        XCTAssertEqual(mentions.count, 1)
        XCTAssertEqual(mentions[0].0, "slack:priya.patel")
        XCTAssertEqual(mentions[0].1, "slack_recipient")
        XCTAssertEqual(mentions[0].2, "recipient")

        // Memo text and distilledText indexed under separate field variants with exact citations.
        let rawMemoHit = try XCTUnwrap(query.search(.init(query: "Espresso")).hits.first)
        XCTAssertEqual(rawMemoHit.citation.fieldVariant, MemoryFieldVariant.memoText)

        let distilledHit = try XCTUnwrap(query.search(.init(query: "roast beans")).hits.first)
        XCTAssertEqual(distilledHit.citation.fieldVariant, MemoryFieldVariant.memoDistilled)

        let resolver = MemoryCitationResolver(container: try XCTUnwrap(dataStore.container), appSupportRoot: supportRoot)
        let rawVerified = await resolver.verify(rawMemoHit.citation)
        XCTAssertEqual(rawVerified, .valid(excerpt: memo.text))
        let distilledVerified = await resolver.verify(distilledHit.citation)
        XCTAssertEqual(distilledVerified, .valid(excerpt: try XCTUnwrap(memo.distilledText)))

        await store.checkpointAndClose()
    }

    func testDeletionRetractionAndMeetingRefinementRevertAndCitationVerification() async throws {
        // Write two finalized meetings with transcripts, attendees, and action items.
        let meetingsDir = supportRoot.appendingPathComponent("meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: meetingsDir, withIntermediateDirectories: true)

        let originalRelPath = "meetings/m1.original.md"
        let refinedRelPath = "meetings/m1.refined.md"
        let originalMarkdown = """
        # Launch Sync

        ## Transcript

        **You** (00:00:10) <!-- speaker:you -->
        Original transcript mentions zephyr_original_phrase for migration.

        **Alice** (00:00:25) <!-- speaker:participant:SPEAKER_0 -->
        I will review the release checklist.
        """
        let refinedMarkdown = """
        # Launch Sync

        ## Transcript

        **You** (00:00:10) <!-- speaker:you -->
        Refined transcript mentions zephyr_refined_phrase with café accuracy.

        **Alice** (00:00:25) <!-- speaker:participant:SPEAKER_0 -->
        I will review the release checklist.
        """
        try originalMarkdown.write(to: supportRoot.appendingPathComponent(originalRelPath), atomically: true, encoding: .utf8)
        try refinedMarkdown.write(to: supportRoot.appendingPathComponent(refinedRelPath), atomically: true, encoding: .utf8)

        let action1 = MeetingActionItem(text: "Prepare zephyr deployment guide", owner: "Alice", dueDate: "2026-12-10", isCompleted: false, sourceTimestamp: 25)
        let meeting1 = MeetingEntry(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 1_750_000_000),
            endedAt: Date(timeIntervalSince1970: 1_750_001_800),
            detectedApp: "Zoom",
            customTitle: "Launch Sync",
            markdownPath: originalRelPath,
            organizerName: "Alice Chen",
            attendeeNamesJSON: encodeJSONStringArray(["Alice Chen", "Bob Park"]),
            attendeeEmailsJSON: encodeJSONStringArray(["alice@acme.io"]),
            speakerAliasesJSON: encodeJSONStringDictionary(["participant:SPEAKER_0": "Alice Chen"]),
            originalTranscriptPath: originalRelPath,
            refinedTranscriptPath: refinedRelPath,
            actionItemsJSON: encodeJSONCodable([action1])
        )
        let meeting2 = MeetingEntry(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 1_750_010_000),
            endedAt: Date(timeIntervalSince1970: 1_750_011_800),
            detectedApp: "Meet",
            customTitle: "Second Zephyr Sync",
            userNotes: "Shared topic zephyr_shared_token across two meetings."
        )
        meeting1.userNotes = "Shared topic zephyr_shared_token in meeting one."

        _ = await dataStore.save(meeting1)
        _ = await dataStore.save(meeting2)

        let (store, reconciler) = makeReconciler()
        _ = try await reconciler.reconcileNow()

        let query = MemoryQueryService(paths: memoryPaths)
        let resolver = MemoryCitationResolver(container: try XCTUnwrap(dataStore.container), appSupportRoot: supportRoot)

        // Refined transcript should be indexed, NOT original.
        let refinedHit = try XCTUnwrap(query.search(.init(query: "zephyr_refined_phrase")).hits.first)
        XCTAssertEqual(refinedHit.citation.fieldVariant, MemoryFieldVariant.transcript)
        XCTAssertEqual(refinedHit.citation.speakerKey, "you")
        XCTAssertEqual(refinedHit.citation.timestampSec, 10)
        let refinedVerify = await resolver.verify(refinedHit.citation)
        XCTAssertEqual(
            refinedVerify,
            .valid(excerpt: "Refined transcript mentions zephyr_refined_phrase with café accuracy.")
        )
        XCTAssertEqual(query.search(.init(query: "zephyr_original_phrase")).hits.count, 0)

        // 2 supporting sources for zephyr_shared_token.
        XCTAssertEqual(query.search(.init(query: "zephyr_shared_token")).hits.count, 2)

        // Revert meeting1 refinement -> clears refinedTranscriptPath back to original.
        meeting1.refinedTranscriptPath = nil
        XCTAssertTrue(dataStore.saveChanges())
        _ = try await reconciler.reconcileNow()
        try await store.verifyFTS5Integrity()

        // Old refined citation MUST now return .sourceChanged!
        let staleRefinedVerify = await resolver.verify(refinedHit.citation)
        XCTAssertEqual(staleRefinedVerify, .sourceChanged)
        // Old refined phrase is gone from FTS5; original phrase is now indexed & valid!
        XCTAssertEqual(query.search(.init(query: "zephyr_refined_phrase")).hits.count, 0)
        let originalHit = try XCTUnwrap(query.search(.init(query: "zephyr_original_phrase")).hits.first)
        let originalVerify = await resolver.verify(originalHit.citation)
        XCTAssertEqual(
            originalVerify,
            .valid(excerpt: "Original transcript mentions zephyr_original_phrase for migration.")
        )

        // Delete 1 of 2 supporting sources (meeting2) -> meeting1 still resolves cleanly.
        let m2Hit = try XCTUnwrap(
            query.search(.init(query: "zephyr_shared_token")).hits.first { $0.sourceID == meeting2.id.uuidString.lowercased() }
        )
        _ = await dataStore.delete(meeting2)
        _ = try await reconciler.reconcileNow()
        try await store.verifyFTS5Integrity()

        XCTAssertEqual(query.search(.init(query: "zephyr_shared_token")).hits.count, 1)
        let m2Verify = await resolver.verify(m2Hit.citation)
        XCTAssertEqual(m2Verify, .unavailable)
        let originalStillValid = await resolver.verify(originalHit.citation)
        XCTAssertEqual(
            originalStillValid,
            .valid(excerpt: "Original transcript mentions zephyr_original_phrase for migration.")
        )

        // Delete sole remaining source (meeting1) -> 0 residual rows across all 5 tables!
        _ = await dataStore.delete(meeting1)
        _ = try await reconciler.reconcileNow()
        try await store.verifyFTS5Integrity()

        let deletedOriginalVerify = await resolver.verify(originalHit.citation)
        XCTAssertEqual(deletedOriginalVerify, .unavailable)
        XCTAssertEqual(query.search(.init(query: "zephyr_original_phrase")).hits.count, 0)
        XCTAssertEqual(query.listCommitments().commitments.count, 0)

        // Verify 0 residual rows directly in SQLite tables.
        let roDB = try MemorySQLiteDatabase(url: memoryPaths.databaseURL, mode: .readOnly, paths: memoryPaths)
        for table in ["sources", "chunks", "chunks_fts", "source_mentions", "claim_observations"] {
            let count = try roDB.querySingle("SELECT COUNT(*) FROM \(table);") {
                Int(MemorySQLiteDatabase.columnInt64($0, 0) ?? -1)
            }
            XCTAssertEqual(count, 0, "Expected 0 residual rows in \(table)")
        }
        roDB.close()

        await store.checkpointAndClose()
    }

    /// P1-1 & P1-2: `MemoManager.deleteAndWait` and `MemoManager.rollback` MUST delete the
    /// SwiftData row FIRST before awaiting memory retraction, so no inventory can re-read the
    /// memo after retraction and both delete and rollback leave 0 hits in Memory.
    func testMemoDeleteAndRollbackOrderSwiftDataBeforeMemoryRetraction() async throws {
        let memo1 = MemoEntry(
            id: UUID(),
            text: "Memo one contains ordered_delete_alpha_token",
            title: "Memo One",
            duration: 12,
            date: Date(timeIntervalSince1970: 1_750_000_000)
        )
        let memo2 = MemoEntry(
            id: UUID(),
            text: "Memo two contains rollback_retract_beta_token",
            title: "Memo Two",
            duration: 15,
            date: Date(timeIntervalSince1970: 1_750_000_100)
        )
        _ = await dataStore.save(memo1)
        _ = await dataStore.save(memo2)

        let (store, reconciler) = makeReconciler()
        _ = try await reconciler.reconcileNow()

        let query = MemoryQueryService(paths: memoryPaths)
        XCTAssertEqual(query.search(.init(query: "ordered_delete_alpha_token")).hits.count, 1)
        XCTAssertEqual(query.search(.init(query: "rollback_retract_beta_token")).hits.count, 1)

        let memoManager = MemoManager(dataStore: dataStore)
        memoManager.supportRootOverrideForTesting = supportRoot
        let loaded = await memoManager.load(from: dataStore)
        XCTAssertTrue(loaded)

        let inventoryProbe = SwiftDataMemoryInventoryProvider(
            containerProvider: { [dataStore] in await MainActor.run { dataStore?.container } },
            appSupportRoot: supportRoot
        )

        var sawMemo1GoneInSwiftDataBeforeRetraction = false
        var sawMemo2GoneInSwiftDataBeforeRetraction = false
        memoManager.onMemoDeletedAndWait = { [inventoryProbe, reconciler] memoID in
            let currentSources = (try? await inventoryProbe.fetchAllSnapshotsChecked()) ?? []
            let remainingMemoIDs = Set(currentSources.filter { $0.sourceType == .memo }.map(\.sourceID))
            if memoID == memo1.id {
                sawMemo1GoneInSwiftDataBeforeRetraction = !remainingMemoIDs.contains(memo1.id.uuidString.lowercased())
            } else if memoID == memo2.id {
                sawMemo2GoneInSwiftDataBeforeRetraction = !remainingMemoIDs.contains(memo2.id.uuidString.lowercased())
            }
            try? await reconciler.removeSource(type: .memo, id: memoID)
        }

        // P1-1: `deleteAndWait` deletes SwiftData row before invoking memory retraction.
        await memoManager.deleteAndWait(memo1)
        XCTAssertTrue(sawMemo1GoneInSwiftDataBeforeRetraction, "SwiftData delete MUST complete before memory retraction")
        XCTAssertEqual(query.search(.init(query: "ordered_delete_alpha_token")).hits.count, 0)

        // P1-2: `rollback` deletes SwiftData row and awaits memory retraction.
        let rolledBack = await memoManager.rollback(memo2)
        XCTAssertTrue(rolledBack)
        XCTAssertTrue(sawMemo2GoneInSwiftDataBeforeRetraction, "SwiftData delete MUST complete before rollback retraction")
        XCTAssertEqual(query.search(.init(query: "rollback_retract_beta_token")).hits.count, 0)

        // Reconciling afterward must not resurrect either memo.
        _ = try await reconciler.reconcileNow()
        XCTAssertEqual(query.search(.init(query: "ordered_delete_alpha_token")).hits.count, 0)
        XCTAssertEqual(query.search(.init(query: "rollback_retract_beta_token")).hits.count, 0)

        await store.checkpointAndClose()
    }

    /// Round 3 P1-3: When `dataStore.delete(memo)` returns `false`, `MemoManager.deleteAndWait`
    /// MUST return `false` and MUST NOT delete persisted audio, mutate `pendingDeletedExternalIDs`,
    /// or invoke memory retraction.
    func testMemoDeleteAndWaitPreservesAudioAndMemoryWhenSwiftDataDeleteFails() async throws {
        let audioDir = supportRoot.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let audioRelPath = "audio/keep-me-on-failed-delete.wav"
        let audioURL = supportRoot.appendingPathComponent(audioRelPath)
        try Data("fake-wav".utf8).write(to: audioURL)

        let memo = MemoEntry(
            id: UUID(),
            text: "Memo survives_failed_delete_token when SwiftData delete fails",
            title: "Protected Memo",
            duration: 9,
            date: Date(timeIntervalSince1970: 1_750_000_000),
            audioPath: audioRelPath
        )
        _ = await dataStore.save(memo)

        let (store, reconciler) = makeReconciler()
        _ = try await reconciler.reconcileNow()

        // Use an un-setup DataStore (`context == nil`) so `dataStore.delete(memo)` returns `false`.
        let failingStore = DataStore(storeURLOverride: tempRoot.appendingPathComponent("Unsetup.store"))
        let memoManager = MemoManager(dataStore: failingStore)
        memoManager.supportRootOverrideForTesting = supportRoot

        var retractionInvoked = false
        memoManager.onMemoDeletedAndWait = { _ in
            retractionInvoked = true
        }

        let deleted = await memoManager.deleteAndWait(memo)
        XCTAssertFalse(deleted, "deleteAndWait must return false when SwiftData delete fails")
        XCTAssertFalse(retractionInvoked, "Memory retraction must NOT run when SwiftData delete fails")
        XCTAssertTrue(memoManager.pendingDeletedExternalIDs.isEmpty, "pendingDeletedExternalIDs must stay untouched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path), "Persisted audio must NOT be deleted when SwiftData delete fails")

        let query = MemoryQueryService(paths: memoryPaths)
        XCTAssertEqual(query.search(.init(query: "survives_failed_delete_token")).hits.count, 1)

        await store.checkpointAndClose()
    }

    /// Round 4 P1-3: `AppState.deleteFeedItem` for `.memo` MUST check SwiftData deletion results
    /// in BOTH the `memoManager` branch and the fallback `dataStore.memoEntry` branch — returning
    /// `false` without removing the feed item or retracting memory when SwiftData delete fails.
    func testAppStateDeleteFeedMemoReturnsFalseAndPreservesFeedAndMemoryWhenSwiftDataDeleteFails() async throws {
        let storeDir = tempRoot.appendingPathComponent("ReadOnlyMemoDeleteStore", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        await isolatedStore.setup()

        let managedMemo = MemoEntry(
            id: UUID(),
            text: "Managed memo survives_appstate_managed_delete_token",
            title: "Managed Memo",
            duration: 5,
            date: Date(timeIntervalSince1970: 1_750_000_000)
        )
        let fallbackMemo = MemoEntry(
            id: UUID(),
            text: "Fallback memo survives_appstate_fallback_delete_token",
            title: "Fallback Memo",
            duration: 6,
            date: Date(timeIntervalSince1970: 1_750_000_100)
        )
        _ = await isolatedStore.save(managedMemo)
        _ = await isolatedStore.save(fallbackMemo)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? FileManager.default.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: tempRoot),
            archiveWriter: ArchiveWriter(appSupportRoot: tempRoot),
            recoveryStore: RecoveryStore(rootURL: tempRoot)
        )
        appState.memoManager.supportRootOverrideForTesting = tempRoot

        // Load memos into memoManager, then reconcile memory index.
        let loaded = await appState.memoManager.load(from: isolatedStore)
        XCTAssertTrue(loaded)
        _ = try await appState.memoryReconciler.reconcileNow()

        let managedFeedItem = FeedItem(
            id: managedMemo.id, kind: .memo, text: managedMemo.text, date: managedMemo.date,
            appName: nil, bundleId: nil, contextLabel: nil, windowTitle: nil, browserURL: nil,
            audioPath: nil, metadata: ["title": managedMemo.title]
        )
        let fallbackFeedItem = FeedItem(
            id: fallbackMemo.id, kind: .memo, text: fallbackMemo.text, date: fallbackMemo.date,
            appName: nil, bundleId: nil, contextLabel: nil, windowTitle: nil, browserURL: nil,
            audioPath: nil, metadata: ["title": fallbackMemo.title]
        )
        appState.feedManager.record(managedMemo)
        appState.feedManager.record(fallbackMemo)

        // Inject a deterministic SwiftData delete failure so `dataStore.delete(memo)` returns `false`.
        enum SimulatedDeleteFailure: Error { case diskWriteFailed }
        isolatedStore.preSaveHookForTesting = { operation in
            if operation == "main_context_delete_save" {
                throw SimulatedDeleteFailure.diskWriteFailed
            }
        }
        defer { isolatedStore.preSaveHookForTesting = nil }

        // 1. Managed memoManager branch fails cleanly and preserves feed + memory.
        let managedDeleted = await appState.deleteFeedItem(managedFeedItem)
        XCTAssertFalse(managedDeleted, "deleteFeedItem must return false when memoManager.deleteAndWait fails")
        XCTAssertTrue(appState.feedManager.items.contains(where: { $0.id == managedMemo.id }))

        // 2. Fallback branch (absent from memoManager, present in dataStore.memoEntry):
        // Create a second AppState whose memoManager hasn't loaded `fallbackMemo` so it takes the `else if` branch.
        let fallbackAppState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: tempRoot),
            archiveWriter: ArchiveWriter(appSupportRoot: tempRoot),
            recoveryStore: RecoveryStore(rootURL: tempRoot)
        )
        fallbackAppState.feedManager.record(fallbackMemo)
        XCTAssertNil(fallbackAppState.memoManager.memo(id: fallbackMemo.id))

        let fallbackDeleted = await fallbackAppState.deleteFeedItem(fallbackFeedItem)
        XCTAssertFalse(fallbackDeleted, "deleteFeedItem fallback branch must return false when dataStore.delete fails")
        XCTAssertTrue(fallbackAppState.feedManager.items.contains(where: { $0.id == fallbackMemo.id }))

        // Neither memo was retracted from Memory!
        let query = MemoryQueryService(paths: derivedPaths)
        XCTAssertEqual(query.search(.init(query: "survives_appstate_managed_delete_token")).hits.count, 1)
        XCTAssertEqual(query.search(.init(query: "survives_appstate_fallback_delete_token")).hits.count, 1)

        await appState.memoryReconciler.shutdown()
        await fallbackAppState.memoryReconciler.shutdown()
    }

    /// Round 5 P1-4: When a `.memo` feed item is absent from `memoManager.memos`,
    /// `AppState.deleteFeedItem` MUST use a checked SwiftData lookup (`memoEntryChecked`) so
    /// an unavailable `ModelContext` or fetch failure returns `false` and preserves the feed item
    /// (and memory index) instead of mistaking the error for "not found".
    func testAppStateDeleteFeedMemoFallbackReturnsFalseWhenSwiftDataLookupFailsOrUnavailable() async throws {
        // 1. Unavailable ModelContext (`DataStore` without `setup()`): MUST return `false` and preserve feed item.
        let uninitializedStoreDir = tempRoot.appendingPathComponent("UninitializedMemoLookupStore", isDirectory: true)
        try FileManager.default.createDirectory(at: uninitializedStoreDir, withIntermediateDirectories: true)
        let uninitializedStore = DataStore(
            storeURLOverride: uninitializedStoreDir.appendingPathComponent("Resonant.store")
        )
        let uninitializedAppState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: uninitializedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: tempRoot),
            archiveWriter: ArchiveWriter(appSupportRoot: tempRoot),
            recoveryStore: RecoveryStore(rootURL: tempRoot)
        )
        let uninitializedMemo = MemoEntry(
            id: UUID(),
            text: "Memo while SwiftData context unavailable",
            title: "Unavailable Store Memo",
            duration: 4,
            date: Date(timeIntervalSince1970: 1_750_000_000)
        )
        uninitializedAppState.feedManager.record(uninitializedMemo)
        let uninitializedFeedItem = try XCTUnwrap(
            uninitializedAppState.feedManager.items.first(where: { $0.id == uninitializedMemo.id })
        )

        let deletedWhenUnavailable = await uninitializedAppState.deleteFeedItem(uninitializedFeedItem)
        XCTAssertFalse(
            deletedWhenUnavailable,
            "deleteFeedItem must return false when SwiftData context is unavailable during fallback memo lookup"
        )
        XCTAssertTrue(
            uninitializedAppState.feedManager.items.contains(where: { $0.id == uninitializedFeedItem.id }),
            "Feed item must NOT be removed when SwiftData context is unavailable"
        )
        await uninitializedAppState.memoryReconciler.shutdown()

        // 2. Checked fetch error on an initialized store with a real persisted memo: MUST return `false`,
        //    preserve feed item, preserve SwiftData memo, and preserve Memory index row.
        let storeDir = tempRoot.appendingPathComponent("FailedMemoLookupStore", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        await isolatedStore.setup()

        let persistedMemo = MemoEntry(
            id: UUID(),
            text: "Memo survives_checked_lookup_failure_token",
            title: "Lookup Failure Memo",
            duration: 5,
            date: Date(timeIntervalSince1970: 1_750_000_200)
        )
        _ = await isolatedStore.save(persistedMemo)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? FileManager.default.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let fallbackAppState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: tempRoot),
            archiveWriter: ArchiveWriter(appSupportRoot: tempRoot),
            recoveryStore: RecoveryStore(rootURL: tempRoot)
        )
        _ = try await fallbackAppState.memoryReconciler.reconcileNow()
        fallbackAppState.feedManager.record(persistedMemo)
        XCTAssertNil(fallbackAppState.memoManager.memo(id: persistedMemo.id))

        let fallbackFeedItem = FeedItem(
            id: persistedMemo.id,
            kind: .memo,
            text: persistedMemo.text,
            date: persistedMemo.date,
            appName: nil,
            bundleId: nil,
            contextLabel: nil,
            windowTitle: nil,
            browserURL: nil,
            audioPath: nil,
            metadata: ["title": persistedMemo.title]
        )

        enum SimulatedFetchFailure: Error { case sqliteReadError }
        isolatedStore.preFetchHookForTesting = { operation in
            if operation == "main_context_memo_lookup" {
                throw SimulatedFetchFailure.sqliteReadError
            }
        }
        defer { isolatedStore.preFetchHookForTesting = nil }

        let deletedWhenFetchFails = await fallbackAppState.deleteFeedItem(fallbackFeedItem)
        XCTAssertFalse(
            deletedWhenFetchFails,
            "deleteFeedItem must return false when fallback SwiftData memo lookup throws"
        )
        XCTAssertTrue(
            fallbackAppState.feedManager.items.contains(where: { $0.id == persistedMemo.id }),
            "Feed item must NOT be removed when fallback SwiftData memo lookup throws"
        )

        // Clear fault: confirm SwiftData row & Memory row both survived, and confirmed absence still returns true.
        isolatedStore.preFetchHookForTesting = nil
        XCTAssertNotNil(try isolatedStore.memoEntryChecked(id: persistedMemo.id))
        let query = MemoryQueryService(paths: derivedPaths)
        XCTAssertEqual(query.search(.init(query: "survives_checked_lookup_failure_token")).hits.count, 1)

        let ghostMemo = MemoEntry(
            id: UUID(),
            text: "Ghost memo confirmed absent in SwiftData",
            title: "Ghost",
            duration: 3,
            date: Date(timeIntervalSince1970: 1_750_000_300)
        )
        fallbackAppState.feedManager.record(ghostMemo)
        let ghostFeedItem = try XCTUnwrap(
            fallbackAppState.feedManager.items.first(where: { $0.id == ghostMemo.id })
        )
        let deletedGhost = await fallbackAppState.deleteFeedItem(ghostFeedItem)
        XCTAssertTrue(deletedGhost, "Confirmed absence from SwiftData should still clean up stale feed item")
        XCTAssertFalse(fallbackAppState.feedManager.items.contains(where: { $0.id == ghostFeedItem.id }))

        await fallbackAppState.memoryReconciler.shutdown()
    }

    // MARK: - Round 5 Finding 3: Exact-Stem Orphaned Refined Overlay Sweep

    /// Helper creating all 4 exact-stem overlays (superseded, staged, active, legacy) plus
    /// 2 neighboring meetings' overlays (`<stem>-neighbor.<uuid>.refined.md` and
    /// `<stem>.extra.<uuid>.refined.md`) in `dir`, returning their URLs and relative paths.
    private struct OverlayFixture {
        let archiveRelPath: String
        let originalRelPath: String
        let supersededURL: URL
        let stagedURL: URL
        let activeRelPath: String
        let activeURL: URL
        let legacyURL: URL
        let neighborHyphenURL: URL
        let neighborDotURL: URL
        let externalOverlayRelPath: String?
        let externalOverlayURL: URL?
    }

    private func createOverlayFixture(
        under root: URL,
        subdirectory: String,
        stem: String,
        includeArchiveMarkdown: Bool = true,
        includeExternalOverlay: Bool = false
    ) throws -> OverlayFixture {
        let dir = root.appendingPathComponent(subdirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let archiveRelPath = "\(subdirectory)/\(stem).md"
        let originalRelPath = "\(subdirectory)/\(stem).original.md"
        if includeArchiveMarkdown {
            try "# Meeting\n\n## Transcript\n\n**You** (00:00:01)\nBase text.".write(
                to: root.appendingPathComponent(archiveRelPath),
                atomically: true,
                encoding: .utf8
            )
            try "# Meeting\n\n## Transcript\n\n**You** (00:00:01)\nImmutable original text.".write(
                to: root.appendingPathComponent(originalRelPath),
                atomically: true,
                encoding: .utf8
            )
        }

        let uuid1 = UUID().uuidString.lowercased()
        let uuid2 = UUID().uuidString.lowercased()
        let uuid3 = UUID().uuidString.lowercased()
        let uuid4 = UUID().uuidString.lowercased()
        let uuid5 = UUID().uuidString.lowercased()

        let supersededURL = dir.appendingPathComponent("\(stem).\(uuid1).refined.md")
        let stagedURL = dir.appendingPathComponent("\(stem).\(uuid2).refined.md")
        let activeRelPath = "\(subdirectory)/\(stem).\(uuid3).refined.md"
        let activeURL = root.appendingPathComponent(activeRelPath)
        let legacyURL = dir.appendingPathComponent("\(stem).refined.md")
        let neighborHyphenURL = dir.appendingPathComponent("\(stem)-neighbor.\(uuid4).refined.md")
        let neighborDotURL = dir.appendingPathComponent("\(stem).extra.\(uuid5).refined.md")

        try "superseded refinement".write(to: supersededURL, atomically: true, encoding: .utf8)
        try "staged refinement".write(to: stagedURL, atomically: true, encoding: .utf8)
        try "active refinement".write(to: activeURL, atomically: true, encoding: .utf8)
        try "legacy refinement".write(to: legacyURL, atomically: true, encoding: .utf8)
        try "neighbor hyphen overlay".write(to: neighborHyphenURL, atomically: true, encoding: .utf8)
        try "neighbor dot overlay".write(to: neighborDotURL, atomically: true, encoding: .utf8)

        var externalRel: String?
        var externalURL: URL?
        if includeExternalOverlay {
            let extDir = root.appendingPathComponent("external-overlays", isDirectory: true)
            try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
            let extPath = "external-overlays/\(stem).\(UUID().uuidString.lowercased()).refined.md"
            let url = root.appendingPathComponent(extPath)
            try "external explicit refinement".write(to: url, atomically: true, encoding: .utf8)
            externalRel = extPath
            externalURL = url
        }

        return OverlayFixture(
            archiveRelPath: archiveRelPath,
            originalRelPath: originalRelPath,
            supersededURL: supersededURL,
            stagedURL: stagedURL,
            activeRelPath: activeRelPath,
            activeURL: activeURL,
            legacyURL: legacyURL,
            neighborHyphenURL: neighborHyphenURL,
            neighborDotURL: neighborDotURL,
            externalOverlayRelPath: externalRel,
            externalOverlayURL: externalURL
        )
    }

    /// Round 5 P1-3: Single-meeting deletion (`AppState.deleteMeetings`) MUST remove ALL four
    /// exact-stem overlays (superseded UUID, staged UUID, active UUID, legacy `.refined.md`)
    /// plus any explicit external `refinedTranscriptPath`, while leaving both neighboring
    /// meetings' overlays (`<stem>-neighbor.<uuid>.refined.md` and `<stem>.extra.<uuid>.refined.md`)
    /// untouched. Also verifies end-to-end naming compatibility with `WorkspaceTools.saveMeetingRefinement`.
    func testSingleMeetingDeletionSweepsAllExactStemRefinedOverlaysAndPreservesNeighbors() async throws {
        let storeDir = tempRoot.appendingPathComponent("SingleDeleteOverlayStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("SingleDeleteOverlaySupport", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? FileManager.default.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let fixture = try createOverlayFixture(
            under: isolatedSupport,
            subdirectory: "archive/2026/03/18",
            stem: "09-15-32-meeting-alpha",
            includeArchiveMarkdown: true,
            includeExternalOverlay: true
        )

        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 1_750_000_000),
            endedAt: Date(timeIntervalSince1970: 1_750_001_800),
            customTitle: "Alpha Sync",
            markdownPath: fixture.archiveRelPath,
            originalTranscriptPath: fixture.originalRelPath,
            refinedTranscriptPath: fixture.activeRelPath
        )
        _ = await isolatedStore.save(meeting)

        // Also run a real `save_meeting_refinement` first to verify naming shares the exact same convention,
        // then recreate the superseded UUID overlay beside the committed one to simulate a crash/failed cleanup.
        let saveResult = await WorkspaceTools.saveMeetingRefinement(
            args: [
                "id": .string(meeting.id.uuidString),
                "refined_transcript": .string("**You** (00:00:01) <!-- speaker:you -->\nRefined via WorkspaceTools.")
            ],
            dataStore: isolatedStore,
            appSupportRoot: isolatedSupport
        )
        XCTAssertFalse(saveResult.isError)
        let savedToolRefinedPath = try XCTUnwrap(saveResult.payload.objectValue?["refinedTranscriptPath"]?.stringValue)
        let savedToolRefinedURL = isolatedSupport.appendingPathComponent(savedToolRefinedPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedToolRefinedURL.path))
        // Recreate fixture.activeURL (superseded by saveResult) to keep all 4 overlay types present simultaneously,
        // and point refinedTranscriptPath at the external overlay so external cleanup is also exercised.
        try "recreated superseded active".write(to: fixture.activeURL, atomically: true, encoding: .utf8)
        let refreshedMeeting = try XCTUnwrap(isolatedStore.meetingEntry(id: meeting.id))
        refreshedMeeting.refinedTranscriptPath = fixture.externalOverlayRelPath
        XCTAssertTrue(isolatedStore.saveChanges())

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        let deleted = await appState.deleteMeetings([refreshedMeeting])
        XCTAssertTrue(deleted)
        XCTAssertNil(isolatedStore.meetingEntry(id: meeting.id))

        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: fixture.supersededURL.path), "Superseded UUID overlay must be deleted")
        XCTAssertFalse(fm.fileExists(atPath: fixture.stagedURL.path), "Staged UUID overlay must be deleted")
        XCTAssertFalse(fm.fileExists(atPath: fixture.activeURL.path), "Active UUID overlay must be deleted")
        XCTAssertFalse(fm.fileExists(atPath: savedToolRefinedURL.path), "WorkspaceTools UUID overlay must be deleted")
        XCTAssertFalse(fm.fileExists(atPath: fixture.legacyURL.path), "Legacy .refined.md overlay must be deleted")
        if let externalURL = fixture.externalOverlayURL {
            XCTAssertFalse(fm.fileExists(atPath: externalURL.path), "Explicit external refined overlay must be deleted")
        }

        XCTAssertTrue(fm.fileExists(atPath: fixture.neighborHyphenURL.path), "Neighbor <stem>-neighbor overlay MUST survive")
        XCTAssertTrue(fm.fileExists(atPath: fixture.neighborDotURL.path), "Neighbor <stem>.extra overlay MUST survive")
        XCTAssertEqual(try String(contentsOf: fixture.neighborHyphenURL, encoding: .utf8), "neighbor hyphen overlay")
        XCTAssertEqual(try String(contentsOf: fixture.neighborDotURL, encoding: .utf8), "neighbor dot overlay")

        await appState.memoryReconciler.shutdown()
    }

    /// Round 5 P1-3: Retention purge (`DataStore.purgeOldEntries`) MUST remove ALL four
    /// exact-stem overlays (superseded, staged, active, legacy) for an expired meeting while
    /// preserving both neighboring meetings' overlays untouched.
    func testRetentionPurgeSweepsAllExactStemRefinedOverlaysAndPreservesNeighbors() async throws {
        let storeDir = tempRoot.appendingPathComponent("PurgeOverlayStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("PurgeOverlaySupport", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)

        let isolatedStore = DataStore(storeURLOverride: storeDir.appendingPathComponent("Resonant.store"))
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let fixture = try createOverlayFixture(
            under: isolatedSupport,
            subdirectory: "archive/2025/01/10",
            stem: "14-20-00-meeting-beta",
            includeArchiveMarkdown: true
        )

        let expiredDate = Date().addingTimeInterval(-60 * 24 * 60 * 60)
        let expiredMeeting = MeetingEntry(
            id: UUID(),
            startedAt: expiredDate,
            endedAt: expiredDate.addingTimeInterval(1800),
            customTitle: "Expired Beta Sync",
            markdownPath: fixture.archiveRelPath,
            originalTranscriptPath: fixture.originalRelPath,
            refinedTranscriptPath: fixture.activeRelPath
        )
        _ = await isolatedStore.save(expiredMeeting)

        let purged = await isolatedStore.purgeOldEntries(olderThan: 30)
        XCTAssertTrue(purged)
        XCTAssertNil(isolatedStore.meetingEntry(id: expiredMeeting.id))

        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: fixture.supersededURL.path), "Superseded UUID overlay must be purged")
        XCTAssertFalse(fm.fileExists(atPath: fixture.stagedURL.path), "Staged UUID overlay must be purged")
        XCTAssertFalse(fm.fileExists(atPath: fixture.activeURL.path), "Active UUID overlay must be purged")
        XCTAssertFalse(fm.fileExists(atPath: fixture.legacyURL.path), "Legacy .refined.md overlay must be purged")

        XCTAssertTrue(fm.fileExists(atPath: fixture.neighborHyphenURL.path), "Neighbor <stem>-neighbor overlay MUST survive purge")
        XCTAssertTrue(fm.fileExists(atPath: fixture.neighborDotURL.path), "Neighbor <stem>.extra overlay MUST survive purge")
    }

    /// Round 5 P1-3: Archive-less meeting (only `refinedTranscriptPath` set, `markdownPath == nil`)
    /// with a superseded UUID overlay in the same directory MUST have all exact-stem overlays removed
    /// on both single-meeting deletion and retention purge while neighboring overlays survive.
    func testArchiveLessMeetingSweepsSupersededOverlaysOnDeletionAndPurgeWhilePreservingNeighbors() async throws {
        let storeDir = tempRoot.appendingPathComponent("ArchiveLessOverlayStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("ArchiveLessOverlaySupport", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? FileManager.default.removeItem(at: derivedPaths.workspaceDirectory)
        }

        // 1. Single-meeting deletion of archive-less meeting
        let deleteFixture = try createOverlayFixture(
            under: isolatedSupport,
            subdirectory: "meetings-delete",
            stem: "archiveless-delete",
            includeArchiveMarkdown: false
        )
        let deleteMeeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Archive-less Delete",
            markdownPath: nil,
            refinedTranscriptPath: deleteFixture.activeRelPath
        )
        _ = await isolatedStore.save(deleteMeeting)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        let deleted = await appState.deleteMeetings([deleteMeeting])
        XCTAssertTrue(deleted)
        XCTAssertNil(isolatedStore.meetingEntry(id: deleteMeeting.id))

        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: deleteFixture.supersededURL.path))
        XCTAssertFalse(fm.fileExists(atPath: deleteFixture.stagedURL.path))
        XCTAssertFalse(fm.fileExists(atPath: deleteFixture.activeURL.path))
        XCTAssertFalse(fm.fileExists(atPath: deleteFixture.legacyURL.path))
        XCTAssertTrue(fm.fileExists(atPath: deleteFixture.neighborHyphenURL.path))
        XCTAssertTrue(fm.fileExists(atPath: deleteFixture.neighborDotURL.path))

        // 2. Retention purge of archive-less meeting
        let purgeFixture = try createOverlayFixture(
            under: isolatedSupport,
            subdirectory: "meetings-purge",
            stem: "archiveless-purge",
            includeArchiveMarkdown: false
        )
        let oldDate = Date().addingTimeInterval(-45 * 24 * 60 * 60)
        let purgeMeeting = MeetingEntry(
            id: UUID(),
            startedAt: oldDate,
            endedAt: oldDate.addingTimeInterval(600),
            customTitle: "Archive-less Purge",
            markdownPath: nil,
            refinedTranscriptPath: purgeFixture.activeRelPath
        )
        _ = await isolatedStore.save(purgeMeeting)

        let purged = await isolatedStore.purgeOldEntries(olderThan: 30)
        XCTAssertTrue(purged)
        XCTAssertNil(isolatedStore.meetingEntry(id: purgeMeeting.id))

        XCTAssertFalse(fm.fileExists(atPath: purgeFixture.supersededURL.path))
        XCTAssertFalse(fm.fileExists(atPath: purgeFixture.stagedURL.path))
        XCTAssertFalse(fm.fileExists(atPath: purgeFixture.activeURL.path))
        XCTAssertFalse(fm.fileExists(atPath: purgeFixture.legacyURL.path))
        XCTAssertTrue(fm.fileExists(atPath: purgeFixture.neighborHyphenURL.path))
        XCTAssertTrue(fm.fileExists(atPath: purgeFixture.neighborDotURL.path))

        // 3. Missing archive directory (ENOENT) is treated as already clean.
        let missingDirMeeting = MeetingEntry(
            id: UUID(),
            startedAt: oldDate,
            endedAt: oldDate.addingTimeInterval(300),
            customTitle: "Missing Dir Meeting",
            markdownPath: "archive/2020/01/01/nonexistent.md",
            refinedTranscriptPath: "archive/2020/01/01/nonexistent.\(UUID().uuidString.lowercased()).refined.md"
        )
        _ = await isolatedStore.save(missingDirMeeting)
        let purgedMissing = await isolatedStore.purgeOldEntries(olderThan: 30)
        XCTAssertTrue(purgedMissing, "Missing archive directory (ENOENT) must be treated as already clean")
        XCTAssertNil(isolatedStore.meetingEntry(id: missingDirMeeting.id))

        await appState.memoryReconciler.shutdown()
    }

    /// Round 5 P1-3: When removing an orphaned refined overlay or listing the archive directory
    /// fails, single-meeting deletion, retention purge, and workspace clear MUST fail and preserve
    /// the SwiftData meeting row instead of deleting the DB row while the overlay survives on disk.
    func testRefinedOverlayRemovalFailurePreservesMeetingRowOnDeletePurgeAndClear() async throws {
        let storeDir = tempRoot.appendingPathComponent("OverlayErrorPropStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("OverlayErrorPropSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? FileManager.default.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let fixture = try createOverlayFixture(
            under: isolatedSupport,
            subdirectory: "archive/2025/02/15",
            stem: "11-00-00-protected-meeting",
            includeArchiveMarkdown: true
        )
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2025/02/15", isDirectory: true)

        let oldDate = Date().addingTimeInterval(-50 * 24 * 60 * 60)
        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: oldDate,
            endedAt: oldDate.addingTimeInterval(900),
            customTitle: "Protected Overlay Meeting",
            markdownPath: fixture.archiveRelPath,
            originalTranscriptPath: fixture.originalRelPath,
            refinedTranscriptPath: fixture.activeRelPath
        )
        _ = await isolatedStore.save(meeting)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        // 1. Make directory non-writable (0o500): real FileManager.removeItem fails with EACCES.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: archiveDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: archiveDir.path)
        }

        let deleteFailed = await appState.deleteMeetings([meeting])
        XCTAssertFalse(deleteFailed, "deleteMeetings must return false when overlay removal fails")
        XCTAssertNotNil(isolatedStore.meetingEntry(id: meeting.id), "Meeting row MUST survive failed single deletion")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.supersededURL.path))

        let purgeFailed = await isolatedStore.purgeOldEntries(olderThan: 30)
        XCTAssertFalse(purgeFailed, "purgeOldEntries must return false when overlay removal fails")
        XCTAssertNotNil(isolatedStore.meetingEntry(id: meeting.id), "Meeting row MUST survive failed retention purge")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.supersededURL.path))

        let clearFailed = await isolatedStore.clearWorkspaceData()
        XCTAssertFalse(clearFailed, "clearWorkspaceData must return false when overlay removal fails")
        XCTAssertNotNil(isolatedStore.meetingEntry(id: meeting.id), "Meeting row MUST survive failed workspace clear")

        // 2. Make directory unreadable (0o300): contentsOfDirectory fails with EACCES (must NOT be mistaken for ENOENT).
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: archiveDir.path)
        let unreadablePurgeFailed = await isolatedStore.purgeOldEntries(olderThan: 30)
        XCTAssertFalse(unreadablePurgeFailed, "purgeOldEntries must fail when directory listing throws EACCES")
        XCTAssertNotNil(isolatedStore.meetingEntry(id: meeting.id), "Meeting row MUST survive failed directory listing")

        // Restore directory permissions and verify deterministic hook failure on just the orphaned overlay also preserves row.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: archiveDir.path)

        enum SimulatedOverlayRemovalError: Error { case busy }
        let targetSupersededName = fixture.supersededURL.lastPathComponent
        isolatedStore.beforeRemoveMeetingOverlayHookForTesting = { url in
            if url.lastPathComponent == targetSupersededName {
                throw SimulatedOverlayRemovalError.busy
            }
        }
        let hookPurgeFailed = await isolatedStore.purgeOldEntries(olderThan: 30)
        XCTAssertFalse(hookPurgeFailed, "purgeOldEntries must fail when deleting the orphaned overlay throws")
        XCTAssertNotNil(isolatedStore.meetingEntry(id: meeting.id), "Meeting row MUST survive when orphaned overlay cannot be deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.supersededURL.path))

        // Clear fault and verify retry now cleanly removes all overlays and deletes the meeting row.
        isolatedStore.beforeRemoveMeetingOverlayHookForTesting = nil
        let retryPurge = await isolatedStore.purgeOldEntries(olderThan: 30)
        XCTAssertTrue(retryPurge)
        XCTAssertNil(isolatedStore.meetingEntry(id: meeting.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.supersededURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.stagedURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.activeURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.legacyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.neighborHyphenURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.neighborDotURL.path))

        await appState.memoryReconciler.shutdown()
    }

    /// Round 5 P1-3: Reverting a meeting to its original transcript cleans up ALL exact-stem
    /// refined overlays (including superseded/staged UUID overlays) while keeping `.original.md`,
    /// `<stem>.md`, and neighboring meetings' overlays intact.
    func testRevertMeetingToOriginalTranscriptSweepsAllExactStemOverlaysAndPreservesOriginalAndNeighbors() async throws {
        let storeDir = tempRoot.appendingPathComponent("RevertOverlayStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("RevertOverlaySupport", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? FileManager.default.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let fixture = try createOverlayFixture(
            under: isolatedSupport,
            subdirectory: "archive/2026/04/01",
            stem: "10-00-00-revert-meeting",
            includeArchiveMarkdown: true
        )
        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Revert Test",
            markdownPath: fixture.archiveRelPath,
            originalTranscriptPath: fixture.originalRelPath,
            refinedTranscriptPath: fixture.activeRelPath
        )
        _ = await isolatedStore.save(meeting)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        await appState.revertMeetingToOriginalTranscript(for: meeting)

        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: fixture.supersededURL.path))
        XCTAssertFalse(fm.fileExists(atPath: fixture.stagedURL.path))
        XCTAssertFalse(fm.fileExists(atPath: fixture.activeURL.path))
        XCTAssertFalse(fm.fileExists(atPath: fixture.legacyURL.path))
        XCTAssertTrue(fm.fileExists(atPath: isolatedSupport.appendingPathComponent(fixture.originalRelPath).path))
        XCTAssertTrue(fm.fileExists(atPath: isolatedSupport.appendingPathComponent(fixture.archiveRelPath).path))
        XCTAssertTrue(fm.fileExists(atPath: fixture.neighborHyphenURL.path))
        XCTAssertTrue(fm.fileExists(atPath: fixture.neighborDotURL.path))

        let persisted = try XCTUnwrap(isolatedStore.meetingEntry(id: meeting.id))
        XCTAssertNil(persisted.refinedTranscriptPath)

        await appState.memoryReconciler.shutdown()
    }

    // MARK: - Round 6 P1 & Edge-Case Regression Tests

    /// Round 6 P1-1: If a meeting starts with `refinedTranscriptPath` pointing to an external file
    /// outside the archive directory, and a repeat `save_meeting_refinement` commits a new
    /// archive-local overlay while crashing/failing before unlinking the old external file, the
    /// durable pending-cleanup journal (`0o600`, Time Machine excluded) ensures deleting or
    /// purging the meeting removes BOTH the new archive-local overlay AND the superseded external file.
    func testSupersededExternalOverlaySurvivingUnlinkFailureIsDeletedOnMeetingDeleteAndPurge() async throws {
        let storeDir = tempRoot.appendingPathComponent("SupersededExternalStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("SupersededExternalSupport", isDirectory: true)
        let externalDir = tempRoot.appendingPathComponent("ExternalOverlaysOutsideArchive", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            WorkspaceTools.beforeRemoveSupersededRefinedOverlayForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? FileManager.default.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let fm = FileManager.default
        enum SimulatedCrashBeforeUnlink: Error { case crashedBeforeOldUnlink }

        // Sub-case A: Single-meeting deletion sweeps BOTH new archive-local overlay AND old external overlay.
        let archiveDirA = isolatedSupport.appendingPathComponent("archive/2026/05/01", isDirectory: true)
        try fm.createDirectory(at: archiveDirA, withIntermediateDirectories: true)
        let archiveRelPathA = "archive/2026/05/01/10-00-00-external-delete.md"
        try "# External Delete Test\n\n## Transcript\n\n**You** (00:00:01) <!-- speaker:you -->\nOriginal A."
            .write(to: isolatedSupport.appendingPathComponent(archiveRelPathA), atomically: true, encoding: .utf8)

        let externalOverlayA = externalDir.appendingPathComponent("legacy-external-a.refined.md")
        try "sensitive external overlay A".write(to: externalOverlayA, atomically: true, encoding: .utf8)

        let meetingA = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "External Delete Meeting",
            markdownPath: archiveRelPathA,
            refinedTranscriptPath: externalOverlayA.path
        )
        _ = await isolatedStore.save(meetingA)

        // Simulate crash/failure immediately before unlinking the superseded external file.
        WorkspaceTools.beforeRemoveSupersededRefinedOverlayForTesting = { _ in
            throw SimulatedCrashBeforeUnlink.crashedBeforeOldUnlink
        }
        let saveResultA = await WorkspaceTools.saveMeetingRefinement(
            args: [
                "id": .string(meetingA.id.uuidString),
                "refined_transcript": .string("**You** (00:00:01) <!-- speaker:you -->\nNew archive-local refinement A.")
            ],
            dataStore: isolatedStore,
            appSupportRoot: isolatedSupport
        )
        WorkspaceTools.beforeRemoveSupersededRefinedOverlayForTesting = nil

        XCTAssertFalse(saveResultA.isError)
        let newArchiveRefinedRelA = try XCTUnwrap(saveResultA.payload.objectValue?["refinedTranscriptPath"]?.stringValue)
        let newArchiveRefinedURLA = isolatedSupport.appendingPathComponent(newArchiveRefinedRelA)
        XCTAssertTrue(newArchiveRefinedRelA.hasPrefix("archive/2026/05/01/"))
        XCTAssertTrue(fm.fileExists(atPath: newArchiveRefinedURLA.path))
        XCTAssertTrue(
            fm.fileExists(atPath: externalOverlayA.path),
            "Simulated failure before unlink must leave old external file on disk while DB points to new overlay"
        )

        // Verify pending-cleanup journal file permissions (0o600) and Time Machine exclusion.
        let journalURL = MeetingArtifactCoordinator.pendingCleanupJournalURL(appSupportRoot: isolatedSupport)
        XCTAssertTrue(fm.fileExists(atPath: journalURL.path))
        let journalAttrs = try fm.attributesOfItem(atPath: journalURL.path)
        XCTAssertEqual((journalAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let journalResourceValues = try journalURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(journalResourceValues.isExcludedFromBackup, true)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        let deletedA = await appState.deleteMeetings([meetingA])
        XCTAssertTrue(deletedA)
        XCTAssertNil(isolatedStore.meetingEntry(id: meetingA.id))
        XCTAssertFalse(fm.fileExists(atPath: newArchiveRefinedURLA.path), "New archive-local overlay must be deleted")
        XCTAssertFalse(fm.fileExists(atPath: externalOverlayA.path), "Superseded external overlay must be deleted via journal")
        XCTAssertFalse(fm.fileExists(atPath: journalURL.path), "Journal file should be cleaned up once all entries are pruned")

        // Sub-case B: Retention purge (`purgeOldEntries`) also sweeps superseded external overlays.
        let archiveDirB = isolatedSupport.appendingPathComponent("archive/2025/01/05", isDirectory: true)
        try fm.createDirectory(at: archiveDirB, withIntermediateDirectories: true)
        let archiveRelPathB = "archive/2025/01/05/12-00-00-external-purge.md"
        try "# External Purge Test\n\n## Transcript\n\n**You** (00:00:01) <!-- speaker:you -->\nOriginal B."
            .write(to: isolatedSupport.appendingPathComponent(archiveRelPathB), atomically: true, encoding: .utf8)

        let externalOverlayB = externalDir.appendingPathComponent("legacy-external-b.refined.md")
        try "sensitive external overlay B".write(to: externalOverlayB, atomically: true, encoding: .utf8)

        let expiredDate = Date().addingTimeInterval(-60 * 24 * 60 * 60)
        let meetingB = MeetingEntry(
            id: UUID(),
            startedAt: expiredDate,
            endedAt: expiredDate.addingTimeInterval(600),
            customTitle: "External Purge Meeting",
            markdownPath: archiveRelPathB,
            refinedTranscriptPath: externalOverlayB.path
        )
        _ = await isolatedStore.save(meetingB)

        WorkspaceTools.beforeRemoveSupersededRefinedOverlayForTesting = { _ in
            throw SimulatedCrashBeforeUnlink.crashedBeforeOldUnlink
        }
        let saveResultB = await WorkspaceTools.saveMeetingRefinement(
            args: [
                "id": .string(meetingB.id.uuidString),
                "refined_transcript": .string("**You** (00:00:01) <!-- speaker:you -->\nNew archive-local refinement B.")
            ],
            dataStore: isolatedStore,
            appSupportRoot: isolatedSupport
        )
        WorkspaceTools.beforeRemoveSupersededRefinedOverlayForTesting = nil

        XCTAssertFalse(saveResultB.isError)
        let newArchiveRefinedRelB = try XCTUnwrap(saveResultB.payload.objectValue?["refinedTranscriptPath"]?.stringValue)
        let newArchiveRefinedURLB = isolatedSupport.appendingPathComponent(newArchiveRefinedRelB)
        XCTAssertTrue(fm.fileExists(atPath: newArchiveRefinedURLB.path))
        XCTAssertTrue(fm.fileExists(atPath: externalOverlayB.path))

        let purgedB = await isolatedStore.purgeOldEntries(olderThan: 30)
        XCTAssertTrue(purgedB)
        XCTAssertNil(isolatedStore.meetingEntry(id: meetingB.id))
        XCTAssertFalse(fm.fileExists(atPath: newArchiveRefinedURLB.path), "New archive-local overlay must be purged")
        XCTAssertFalse(fm.fileExists(atPath: externalOverlayB.path), "Superseded external overlay must be purged via journal")
        XCTAssertFalse(fm.fileExists(atPath: journalURL.path), "Journal should be empty/removed after purge")

        await appState.memoryReconciler.shutdown()
    }

    /// Round 6 P1-2: A concurrent `save_meeting_refinement` paused right after its initial unlocked
    /// lookup while deletion/purge runs MUST serialize on `meeting_artifacts.lock`, re-verify the
    /// meeting in SwiftData, fail cleanly with not-found, and leave ZERO orphaned overlay files.
    func testConcurrentSaveMeetingRefinementAfterInitialLookupCannotCreateOrphanOverlayAfterDeletion() async throws {
        let storeDir = tempRoot.appendingPathComponent("ConcurrentRefinementRaceStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("ConcurrentRefinementRaceSupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/05/10", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            WorkspaceTools.beforeAcquireRefinementArtifactLockForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? FileManager.default.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let relPath = "archive/2026/05/10/11-00-00-race-meeting.md"
        try "# Race Test\n\n## Transcript\n\n**You** (00:00:01) <!-- speaker:you -->\nBase race text."
            .write(to: isolatedSupport.appendingPathComponent(relPath), atomically: true, encoding: .utf8)

        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Concurrent Race Meeting",
            markdownPath: relPath
        )
        _ = await isolatedStore.save(meeting)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        actor RaceGate {
            private var pausedContinuation: CheckedContinuation<Void, Never>?
            private var resumeContinuation: CheckedContinuation<Void, Never>?
            private var hasPaused = false
            private var shouldResume = false

            func signalPausedAndWaitForResume() async {
                hasPaused = true
                pausedContinuation?.resume()
                pausedContinuation = nil
                if !shouldResume {
                    await withCheckedContinuation { continuation in
                        resumeContinuation = continuation
                    }
                }
            }

            func waitUntilPaused() async {
                if !hasPaused {
                    await withCheckedContinuation { continuation in
                        pausedContinuation = continuation
                    }
                }
            }

            func resume() {
                shouldResume = true
                resumeContinuation?.resume()
                resumeContinuation = nil
            }
        }

        let gate = RaceGate()
        WorkspaceTools.beforeAcquireRefinementArtifactLockForTesting = {
            await gate.signalPausedAndWaitForResume()
        }

        let meetingIDString = meeting.id.uuidString
        let refinementTask = Task { @MainActor in
            await WorkspaceTools.saveMeetingRefinement(
                args: [
                    "id": .string(meetingIDString),
                    "refined_transcript": .string("**You** (00:00:01) <!-- speaker:you -->\nPost-deletion orphan attempt.")
                ],
                dataStore: isolatedStore,
                appSupportRoot: isolatedSupport
            )
        }

        // Wait until `save_meeting_refinement` has completed its initial lookup and is paused.
        await gate.waitUntilPaused()

        // Delete the meeting completely while `save_meeting_refinement` is paused.
        let deleted = await appState.deleteMeetings([meeting])
        XCTAssertTrue(deleted)
        XCTAssertNil(isolatedStore.meetingEntry(id: meeting.id))

        // Resume `save_meeting_refinement` and verify it fails with not-found and writes ZERO files.
        await gate.resume()
        let refinementResult = await refinementTask.value
        WorkspaceTools.beforeAcquireRefinementArtifactLockForTesting = nil

        XCTAssertTrue(refinementResult.isError, "save_meeting_refinement must fail after concurrent deletion")
        let errorMessage = refinementResult.payload.objectValue?["message"]?.stringValue ?? ""
        XCTAssertTrue(
            errorMessage.contains("Meeting not found"),
            "Expected not-found error, got: \(errorMessage)"
        )

        let remainingFiles = try FileManager.default.contentsOfDirectory(atPath: archiveDir.path)
        XCTAssertEqual(
            remainingFiles,
            [],
            "Zero orphaned overlay or original transcript files may survive after concurrent deletion"
        )

        // Sub-case B: Same deterministic race against retention purge (`purgeOldEntries`).
        let expiredDir = isolatedSupport.appendingPathComponent("archive/2025/01/08", isDirectory: true)
        try FileManager.default.createDirectory(at: expiredDir, withIntermediateDirectories: true)
        let expiredRelPath = "archive/2025/01/08/11-00-00-race-purge-meeting.md"
        try "# Race Purge Test\n\n## Transcript\n\n**You** (00:00:01) <!-- speaker:you -->\nBase purge race text."
            .write(to: isolatedSupport.appendingPathComponent(expiredRelPath), atomically: true, encoding: .utf8)

        let expiredDate = Date().addingTimeInterval(-60 * 24 * 60 * 60)
        let expiredMeeting = MeetingEntry(
            id: UUID(),
            startedAt: expiredDate,
            endedAt: expiredDate.addingTimeInterval(600),
            customTitle: "Concurrent Purge Race Meeting",
            markdownPath: expiredRelPath
        )
        _ = await isolatedStore.save(expiredMeeting)

        let purgeGate = RaceGate()
        WorkspaceTools.beforeAcquireRefinementArtifactLockForTesting = {
            await purgeGate.signalPausedAndWaitForResume()
        }

        let expiredIDString = expiredMeeting.id.uuidString
        let purgeRefinementTask = Task { @MainActor in
            await WorkspaceTools.saveMeetingRefinement(
                args: [
                    "id": .string(expiredIDString),
                    "refined_transcript": .string("**You** (00:00:01) <!-- speaker:you -->\nPost-purge orphan attempt.")
                ],
                dataStore: isolatedStore,
                appSupportRoot: isolatedSupport
            )
        }

        await purgeGate.waitUntilPaused()
        let purged = await isolatedStore.purgeOldEntries(olderThan: 30)
        XCTAssertTrue(purged)
        XCTAssertNil(isolatedStore.meetingEntry(id: expiredMeeting.id))

        await purgeGate.resume()
        let purgeRefinementResult = await purgeRefinementTask.value
        WorkspaceTools.beforeAcquireRefinementArtifactLockForTesting = nil

        XCTAssertTrue(purgeRefinementResult.isError, "save_meeting_refinement must fail after concurrent retention purge")
        let purgeErrorMessage = purgeRefinementResult.payload.objectValue?["message"]?.stringValue ?? ""
        XCTAssertTrue(
            purgeErrorMessage.contains("Meeting not found"),
            "Expected not-found error after purge, got: \(purgeErrorMessage)"
        )
        let remainingExpiredFiles = try FileManager.default.contentsOfDirectory(atPath: expiredDir.path)
        XCTAssertEqual(
            remainingExpiredFiles,
            [],
            "Zero orphaned overlay or original transcript files may survive after concurrent retention purge"
        )

        await appState.memoryReconciler.shutdown()
    }

    /// Round 6 P1-3: When `purgeOldEntries` fails during launch history retention cleanup,
    /// `AppState.runLaunchHistoryRetentionCleanup` MUST NOT retract expired memory sources and
    /// MUST NOT run `ArchiveWriter.purgeOldArchive`, preserving SwiftData rows, expired day
    /// archive files, AND memory index entries intact until a subsequent purge succeeds.
    func testLaunchRetentionFailurePreservesSwiftDataArchiveFilesAndMemoryIndex() async throws {
        let storeDir = tempRoot.appendingPathComponent("LaunchRetentionFailStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("LaunchRetentionFailSupport", isDirectory: true)
        let expiredDayDir = isolatedSupport.appendingPathComponent("archive/2025/01/10", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: expiredDayDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            isolatedStore.beforeRemoveMeetingOverlayHookForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? FileManager.default.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let fixture = try createOverlayFixture(
            under: isolatedSupport,
            subdirectory: "archive/2025/01/10",
            stem: "09-30-00-launch-retention-expired",
            includeArchiveMarkdown: true
        )

        let expiredDate = Date().addingTimeInterval(-60 * 24 * 60 * 60)
        let uniqueToken = "launch_retention_preserved_token_\(UUID().uuidString.prefix(8))"
        let expiredMeeting = MeetingEntry(
            id: UUID(),
            startedAt: expiredDate,
            endedAt: expiredDate.addingTimeInterval(1200),
            customTitle: "Expired Launch Retention Meeting",
            markdownPath: fixture.archiveRelPath,
            userNotes: "Notes containing \(uniqueToken)",
            summary: "Summary containing \(uniqueToken)",
            originalTranscriptPath: fixture.originalRelPath,
            refinedTranscriptPath: fixture.activeRelPath
        )
        _ = await isolatedStore.save(expiredMeeting)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        // Index the expired meeting in Unified Memory first and verify it is searchable.
        let initialReport = try await appState.memoryReconciler.reconcileNow()
        XCTAssertNil(initialReport.skippedReason)
        let queryService = MemoryQueryService(paths: derivedPaths)
        XCTAssertEqual(
            queryService.search(.init(query: uniqueToken)).hits.count,
            1,
            "Expired meeting must be indexed in Unified Memory before launch retention runs"
        )

        // Inject a failure during `purgeOldEntries` overlay removal.
        enum SimulatedRetentionError: Error { case overlayRemovalFailed }
        isolatedStore.beforeRemoveMeetingOverlayHookForTesting = { _ in
            throw SimulatedRetentionError.overlayRemovalFailed
        }

        let didPurgeWhenFailed = await appState.runLaunchHistoryRetentionCleanup(retentionDays: 30)
        XCTAssertFalse(didPurgeWhenFailed, "Launch retention must report failure when purgeOldEntries fails")

        // 1. SwiftData row must still exist.
        XCTAssertNotNil(
            isolatedStore.meetingEntry(id: expiredMeeting.id),
            "SwiftData row must remain intact when launch purgeOldEntries fails"
        )
        // 2. Expired day archive directory and files must NOT be wiped by ArchiveWriter.purgeOldArchive.
        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: expiredDayDir.path), "Expired day directory must remain intact")
        XCTAssertTrue(
            fm.fileExists(atPath: isolatedSupport.appendingPathComponent(fixture.archiveRelPath).path),
            "Expired archive markdown must remain intact"
        )
        XCTAssertTrue(
            fm.fileExists(atPath: isolatedSupport.appendingPathComponent(fixture.originalRelPath).path),
            "Expired immutable original transcript must remain intact"
        )
        XCTAssertTrue(
            fm.fileExists(atPath: fixture.activeURL.path),
            "Expired active refined overlay must remain intact"
        )
        // 3. Unified Memory index entry must NOT be retracted.
        XCTAssertEqual(
            queryService.search(.init(query: uniqueToken)).hits.count,
            1,
            "Unified Memory must preserve the expired meeting when launch purgeOldEntries fails"
        )

        // Clear the fault and verify retry now cleanly purges SwiftData, day archive, AND memory index.
        isolatedStore.beforeRemoveMeetingOverlayHookForTesting = nil
        let didPurgeOnRetry = await appState.runLaunchHistoryRetentionCleanup(retentionDays: 30)
        XCTAssertTrue(didPurgeOnRetry)
        XCTAssertNil(isolatedStore.meetingEntry(id: expiredMeeting.id))
        XCTAssertFalse(fm.fileExists(atPath: expiredDayDir.path), "Expired day directory must be purged on retry")
        XCTAssertEqual(
            queryService.search(.init(query: uniqueToken)).hits.count,
            0,
            "Unified Memory entry must be retracted once launch purgeOldEntries succeeds"
        )

        await appState.memoryReconciler.shutdown()
    }

    /// Round 6 P1-4: Transactional `clearWorkspaceData` stages all files before DB commit and rolls
    /// back every staged file (audio, immutable `.original.md`, `.md`, `.refined.md`) with exact
    /// original bytes and flags if EITHER (a) a later meeting fails cleanup OR (b) `context.save()`
    /// fails via `preSaveHookForTesting`.
    func testFailedClearWorkspaceDataRollsBackAllMeetingFilesAndPreservesExactBytes() async throws {
        let storeDir = tempRoot.appendingPathComponent("TransactionalClearStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("TransactionalClearSupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/05/12", isDirectory: true)
        let audioDir = isolatedSupport.appendingPathComponent("meeting-audio", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)

        let isolatedStore = DataStore(storeURLOverride: storeDir.appendingPathComponent("Resonant.store"))
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)
        defer {
            isolatedStore.beforeRemoveMeetingOverlayHookForTesting = nil
            isolatedStore.preSaveHookForTesting = nil
        }

        struct MeetingAssetSet {
            let meeting: MeetingEntry
            let audioURL: URL
            let originalURL: URL
            let markdownURL: URL
            let refinedURL: URL
            let audioBytes: Data
            let originalBytes: Data
            let markdownBytes: Data
            let refinedBytes: Data
        }

        func makeMeetingAssets(tag: String) async throws -> MeetingAssetSet {
            let mdRel = "archive/2026/05/12/\(tag)-meeting.md"
            let origRel = "archive/2026/05/12/\(tag)-meeting.original.md"
            let refinedRel = "archive/2026/05/12/\(tag)-meeting.\(UUID().uuidString.lowercased()).refined.md"
            let audioRel = "meeting-audio/\(tag)-recording.caf"

            let mdURL = isolatedSupport.appendingPathComponent(mdRel)
            let origURL = isolatedSupport.appendingPathComponent(origRel)
            let refinedURL = isolatedSupport.appendingPathComponent(refinedRel)
            let audioURL = isolatedSupport.appendingPathComponent(audioRel)

            let audioBytes = Data("AUDIO_PAYLOAD_\(tag)_\(UUID().uuidString)".utf8)
            let originalBytes = Data("IMMUTABLE_ORIGINAL_\(tag)_\(UUID().uuidString)".utf8)
            let markdownBytes = Data("MARKDOWN_BODY_\(tag)_\(UUID().uuidString)".utf8)
            let refinedBytes = Data("REFINED_OVERLAY_\(tag)_\(UUID().uuidString)".utf8)

            try audioBytes.write(to: audioURL, options: .atomic)
            try originalBytes.write(to: origURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o444, .immutable: true], ofItemAtPath: origURL.path)
            try markdownBytes.write(to: mdURL, options: .atomic)
            try refinedBytes.write(to: refinedURL, options: .atomic)

            let entry = MeetingEntry(
                id: UUID(),
                startedAt: Date(),
                endedAt: Date().addingTimeInterval(900),
                customTitle: "Meeting \(tag)",
                markdownPath: mdRel,
                audioPath: audioRel,
                originalTranscriptPath: origRel,
                refinedTranscriptPath: refinedRel
            )
            _ = await isolatedStore.save(entry)
            return MeetingAssetSet(
                meeting: entry,
                audioURL: audioURL,
                originalURL: origURL,
                markdownURL: mdURL,
                refinedURL: refinedURL,
                audioBytes: audioBytes,
                originalBytes: originalBytes,
                markdownBytes: markdownBytes,
                refinedBytes: refinedBytes
            )
        }

        let meetingA = try await makeMeetingAssets(tag: "alpha")
        let meetingB = try await makeMeetingAssets(tag: "beta")

        func assertAllAssetsIntact(_ assets: MeetingAssetSet, label: String) throws {
            let fm = FileManager.default
            XCTAssertNotNil(isolatedStore.meetingEntry(id: assets.meeting.id), "\(label): DB row must survive")
            XCTAssertEqual(try Data(contentsOf: assets.audioURL), assets.audioBytes, "\(label): audio bytes must match verbatim")
            XCTAssertEqual(try Data(contentsOf: assets.originalURL), assets.originalBytes, "\(label): .original.md bytes must match verbatim")
            XCTAssertEqual(try Data(contentsOf: assets.markdownURL), assets.markdownBytes, "\(label): .md bytes must match verbatim")
            XCTAssertEqual(try Data(contentsOf: assets.refinedURL), assets.refinedBytes, "\(label): .refined.md bytes must match verbatim")
            let origAttrs = try fm.attributesOfItem(atPath: assets.originalURL.path)
            XCTAssertEqual(origAttrs[.immutable] as? Bool, true, "\(label): .original.md UF_IMMUTABLE flag must be restored")
            XCTAssertEqual((origAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o444, "\(label): .original.md 0o444 permissions must be restored")
        }

        func assertNoLeftoverStagingDirs() throws {
            let entries = try FileManager.default.contentsOfDirectory(atPath: isolatedSupport.path)
            let stagingDirs = entries.filter { $0.hasPrefix(".staged-delete-") }
            XCTAssertEqual(stagingDirs, [], "No temporary .staged-delete-* directories should remain after rollback/finalize")
        }

        // Case (a): Fail cleanup on Meeting B after Meeting A has already been staged.
        enum SimulatedClearFailure: Error { case meetingBFailure, dbSaveFailed }
        let targetBOverlayName = meetingB.refinedURL.lastPathComponent
        isolatedStore.beforeRemoveMeetingOverlayHookForTesting = { url in
            if url.lastPathComponent == targetBOverlayName {
                throw SimulatedClearFailure.meetingBFailure
            }
        }
        let clearFailedOnB = await isolatedStore.clearWorkspaceData()
        XCTAssertFalse(clearFailedOnB, "clearWorkspaceData must fail when Meeting B cleanup fails")
        try assertAllAssetsIntact(meetingA, label: "Case A - Meeting A")
        try assertAllAssetsIntact(meetingB, label: "Case A - Meeting B")
        try assertNoLeftoverStagingDirs()

        // Case (b): All files stage cleanly, then SwiftData `context.save()` fails via `preSaveHookForTesting`.
        isolatedStore.beforeRemoveMeetingOverlayHookForTesting = nil
        isolatedStore.preSaveHookForTesting = { operation in
            if operation == "clear_workspace_data_save" {
                throw SimulatedClearFailure.dbSaveFailed
            }
        }
        let clearFailedOnSave = await isolatedStore.clearWorkspaceData()
        XCTAssertFalse(clearFailedOnSave, "clearWorkspaceData must fail when context.save() fails")
        try assertAllAssetsIntact(meetingA, label: "Case B - Meeting A")
        try assertAllAssetsIntact(meetingB, label: "Case B - Meeting B")
        try assertNoLeftoverStagingDirs()

        // Case (c): Clear faults and verify `clearWorkspaceData` succeeds and deletes everything cleanly.
        isolatedStore.preSaveHookForTesting = nil
        let clearSucceeded = await isolatedStore.clearWorkspaceData()
        XCTAssertTrue(clearSucceeded)
        XCTAssertNil(isolatedStore.meetingEntry(id: meetingA.meeting.id))
        XCTAssertNil(isolatedStore.meetingEntry(id: meetingB.meeting.id))
        for url in [
            meetingA.audioURL, meetingA.originalURL, meetingA.markdownURL, meetingA.refinedURL,
            meetingB.audioURL, meetingB.originalURL, meetingB.markdownURL, meetingB.refinedURL,
        ] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "File should be deleted on successful clear: \(url.lastPathComponent)")
        }
        try assertNoLeftoverStagingDirs()
    }

    /// Round 6 Edge Case 5a: Direct regression test for `DataStore.purgeEmptyMeetings` verifying
    /// superseded, staged, active, and legacy overlays of empty meetings are swept while
    /// neighboring overlays and non-empty meetings survive untouched.
    func testPurgeEmptyMeetingsSweepsSupersededAndActiveOverlaysWhilePreservingNeighbors() async throws {
        let storeDir = tempRoot.appendingPathComponent("PurgeEmptyStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("PurgeEmptySupport", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)

        let isolatedStore = DataStore(storeURLOverride: storeDir.appendingPathComponent("Resonant.store"))
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let fixture = try createOverlayFixture(
            under: isolatedSupport,
            subdirectory: "archive/2026/05/15",
            stem: "15-00-00-empty-meeting",
            includeArchiveMarkdown: true
        )

        let emptyMeeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date(),
            customTitle: "Empty Meeting",
            durationSeconds: 0,
            wordCount: 0,
            markdownPath: fixture.archiveRelPath,
            originalTranscriptPath: fixture.originalRelPath,
            refinedTranscriptPath: fixture.activeRelPath
        )
        let nonEmptyMeeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Non-Empty Meeting",
            durationSeconds: 300,
            wordCount: 42
        )
        _ = await isolatedStore.save(emptyMeeting)
        _ = await isolatedStore.save(nonEmptyMeeting)

        let purgedIDs = await isolatedStore.purgeEmptyMeetings()
        XCTAssertEqual(purgedIDs, [emptyMeeting.id])
        XCTAssertNil(isolatedStore.meetingEntry(id: emptyMeeting.id))
        XCTAssertNotNil(isolatedStore.meetingEntry(id: nonEmptyMeeting.id))

        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: fixture.supersededURL.path), "Superseded overlay must be swept by purgeEmptyMeetings")
        XCTAssertFalse(fm.fileExists(atPath: fixture.stagedURL.path), "Staged overlay must be swept by purgeEmptyMeetings")
        XCTAssertFalse(fm.fileExists(atPath: fixture.activeURL.path), "Active overlay must be swept by purgeEmptyMeetings")
        XCTAssertFalse(fm.fileExists(atPath: fixture.legacyURL.path), "Legacy overlay must be swept by purgeEmptyMeetings")
        XCTAssertTrue(fm.fileExists(atPath: fixture.neighborHyphenURL.path), "Neighbor <stem>-neighbor overlay must survive")
        XCTAssertTrue(fm.fileExists(atPath: fixture.neighborDotURL.path), "Neighbor <stem>.extra overlay must survive")
    }

    /// Round 6 Edge Case 5b: Eliminates `<stem>.<UUID>.refined.md` vs literal-stem `<stem>.<UUID>`
    /// ambiguity: deleting meeting `a.md` MUST NOT delete sibling meeting `a.<UUID>.md`'s legacy
    /// overlay `a.<UUID>.refined.md` (nor another surviving meeting's active `refinedTranscriptPath`).
    func testDeletingMeetingPreservesSiblingLiteralUUIDStemLegacyOverlay() async throws {
        let storeDir = tempRoot.appendingPathComponent("UUIDStemAmbiguityStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("UUIDStemAmbiguitySupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/05/20", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? FileManager.default.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let fm = FileManager.default
        let ownOverlayUUID = UUID().uuidString.lowercased()
        let siblingLiteralUUID = UUID().uuidString.lowercased()
        let archiveLessSurvivingUUID = UUID().uuidString.lowercased()

        // Meeting 1: stem "a" (`a.md`, `a.<ownOverlayUUID>.refined.md`, `a.refined.md`)
        let meetingAMarkdownRel = "archive/2026/05/20/a.md"
        let meetingAOverlayRel = "archive/2026/05/20/a.\(ownOverlayUUID).refined.md"
        let meetingALegacyOverlayRel = "archive/2026/05/20/a.refined.md"
        try "meeting A body".write(to: isolatedSupport.appendingPathComponent(meetingAMarkdownRel), atomically: true, encoding: .utf8)
        try "meeting A uuid overlay".write(to: isolatedSupport.appendingPathComponent(meetingAOverlayRel), atomically: true, encoding: .utf8)
        try "meeting A legacy overlay".write(to: isolatedSupport.appendingPathComponent(meetingALegacyOverlayRel), atomically: true, encoding: .utf8)

        // Meeting 2: literal stem "a.<siblingLiteralUUID>" (`a.<UUID>.md` + legacy `a.<UUID>.refined.md`)
        let siblingMarkdownRel = "archive/2026/05/20/a.\(siblingLiteralUUID).md"
        let siblingLegacyOverlayRel = "archive/2026/05/20/a.\(siblingLiteralUUID).refined.md"
        let siblingMarkdownURL = isolatedSupport.appendingPathComponent(siblingMarkdownRel)
        let siblingLegacyOverlayURL = isolatedSupport.appendingPathComponent(siblingLegacyOverlayRel)
        try "sibling meeting body".write(to: siblingMarkdownURL, atomically: true, encoding: .utf8)
        try "sibling legacy overlay MUST SURVIVE".write(to: siblingLegacyOverlayURL, atomically: true, encoding: .utf8)

        // Meeting 3: archive-less surviving meeting whose active refinedTranscriptPath is `a.<UUID>.refined.md`
        let archiveLessOverlayRel = "archive/2026/05/20/a.\(archiveLessSurvivingUUID).refined.md"
        let archiveLessOverlayURL = isolatedSupport.appendingPathComponent(archiveLessOverlayRel)
        try "archive-less surviving overlay MUST SURVIVE".write(to: archiveLessOverlayURL, atomically: true, encoding: .utf8)

        let meetingA = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Meeting A",
            markdownPath: meetingAMarkdownRel,
            refinedTranscriptPath: meetingAOverlayRel
        )
        let meetingSibling = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Sibling Literal UUID Meeting",
            markdownPath: siblingMarkdownRel,
            refinedTranscriptPath: siblingLegacyOverlayRel
        )
        let meetingArchiveLess = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Archive-less Surviving Meeting",
            markdownPath: nil,
            refinedTranscriptPath: archiveLessOverlayRel
        )
        _ = await isolatedStore.save(meetingA)
        _ = await isolatedStore.save(meetingSibling)
        _ = await isolatedStore.save(meetingArchiveLess)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        // Verify directly at the ArchiveWriter level (even with empty survivingRefinedPaths)
        // that `a.<UUID>.refined.md` is excluded solely because sibling `a.<UUID>.md` exists.
        let discoveredForA = try ArchiveWriter.refinedOverlayURLs(
            archivePath: meetingAMarkdownRel,
            refinedTranscriptPath: meetingAOverlayRel,
            survivingRefinedPaths: [],
            appSupportRoot: isolatedSupport
        )
        XCTAssertFalse(
            discoveredForA.map(\.lastPathComponent).contains(siblingLegacyOverlayURL.lastPathComponent),
            "refinedOverlayURLs must skip a.<UUID>.refined.md when sibling a.<UUID>.md exists even without DB survivingRefinedPaths"
        )

        // Delete Meeting A (`a.md`)
        let deletedA = await appState.deleteMeetings([meetingA])
        XCTAssertTrue(deletedA)
        XCTAssertNil(isolatedStore.meetingEntry(id: meetingA.id))
        XCTAssertFalse(fm.fileExists(atPath: isolatedSupport.appendingPathComponent(meetingAMarkdownRel).path))
        XCTAssertFalse(fm.fileExists(atPath: isolatedSupport.appendingPathComponent(meetingAOverlayRel).path))
        XCTAssertFalse(fm.fileExists(atPath: isolatedSupport.appendingPathComponent(meetingALegacyOverlayRel).path))

        // Both sibling meeting `a.<UUID>.md`'s legacy overlay AND archive-less surviving meeting's overlay MUST survive!
        XCTAssertTrue(fm.fileExists(atPath: siblingMarkdownURL.path))
        XCTAssertTrue(
            fm.fileExists(atPath: siblingLegacyOverlayURL.path),
            "Sibling meeting a.<UUID>.md's legacy overlay a.<UUID>.refined.md MUST survive when a.md is deleted"
        )
        XCTAssertEqual(try String(contentsOf: siblingLegacyOverlayURL, encoding: .utf8), "sibling legacy overlay MUST SURVIVE")
        XCTAssertTrue(
            fm.fileExists(atPath: archiveLessOverlayURL.path),
            "Surviving meeting's active refinedTranscriptPath MUST survive when a.md is deleted"
        )
        XCTAssertEqual(try String(contentsOf: archiveLessOverlayURL, encoding: .utf8), "archive-less surviving overlay MUST SURVIVE")

        // Also verify deleting the sibling meeting itself cleanly deletes its own legacy overlay.
        let deletedSibling = await appState.deleteMeetings([meetingSibling])
        XCTAssertTrue(deletedSibling)
        XCTAssertFalse(fm.fileExists(atPath: siblingMarkdownURL.path))
        XCTAssertFalse(fm.fileExists(atPath: siblingLegacyOverlayURL.path))

        await appState.memoryReconciler.shutdown()
    }

    // MARK: - Round 7 P1 Regression Tests

    /// Round 7 P1-1: Pausing GUI refinement (`refineMeetingWithLocalAI`) between initial entry and
    /// acquiring the artifact lock to snapshot `.original.md`, letting deletion (or retention purge)
    /// commit, and resuming refinement MUST NOT recreate `.original.md` on disk.
    func testGUIRefinementPausedBeforeSnapshotLockCannotRecreateOriginalAfterDeletion() async throws {
        let storeDir = tempRoot.appendingPathComponent("GUIRefineRaceStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("GUIRefineRaceSupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/01", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? FileManager.default.removeItem(at: derivedPaths.workspaceDirectory)
        }

        actor SnapshotRaceGate {
            private var pausedContinuation: CheckedContinuation<Void, Never>?
            private var resumeContinuation: CheckedContinuation<Void, Never>?
            private var hasPaused = false
            private var shouldResume = false

            func signalPausedAndWaitForResume() async {
                hasPaused = true
                pausedContinuation?.resume()
                pausedContinuation = nil
                if !shouldResume {
                    await withCheckedContinuation { continuation in
                        resumeContinuation = continuation
                    }
                }
            }

            func waitUntilPaused() async {
                if !hasPaused {
                    await withCheckedContinuation { continuation in
                        pausedContinuation = continuation
                    }
                }
            }

            func resume() {
                shouldResume = true
                resumeContinuation?.resume()
                resumeContinuation = nil
            }
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        // Sub-case A: Deletion via `deleteMeetings` commits while GUI refinement is paused before lock.
        let relPathA = "archive/2026/06/01/10-00-00-gui-refine-delete.md"
        let originalRelPathA = ArchiveWriter.originalTranscriptRelativePath(for: relPathA)
        try "# GUI Refine Delete Test\n\n## Transcript\n\n**You** (00:00:01) <!-- speaker:you -->\nBase GUI transcript A."
            .write(to: isolatedSupport.appendingPathComponent(relPathA), atomically: true, encoding: .utf8)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: isolatedSupport.appendingPathComponent(originalRelPathA).path),
            ".original.md must not exist prior to refinement"
        )

        let meetingA = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "GUI Refine Delete Race",
            markdownPath: relPathA,
            originalTranscriptPath: nil
        )
        _ = await isolatedStore.save(meetingA)

        let gateA = SnapshotRaceGate()
        appState.beforeAcquireMeetingRefinementSnapshotLockForTesting = {
            await gateA.signalPausedAndWaitForResume()
        }

        let refineTaskA = Task { @MainActor in
            await appState.refineMeetingWithLocalAI(for: meetingA)
        }

        await gateA.waitUntilPaused()
        let deletedA = await appState.deleteMeetings([meetingA])
        XCTAssertTrue(deletedA)
        XCTAssertNil(isolatedStore.meetingEntry(id: meetingA.id))

        await gateA.resume()
        let refineResultA = await refineTaskA.value
        appState.beforeAcquireMeetingRefinementSnapshotLockForTesting = nil

        XCTAssertFalse(refineResultA, "GUI refinement must abort cleanly after concurrent deletion")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: isolatedSupport.appendingPathComponent(originalRelPathA).path),
            "GUI refinement MUST NOT recreate .original.md after deletion"
        )
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: archiveDir.path), [])

        // Sub-case B: Retention purge commits while GUI refinement is paused (tests fresh DB re-fetch
        // under lock without `cancelledMeetingRefinementIDs` being set).
        let expiredDir = isolatedSupport.appendingPathComponent("archive/2025/01/14", isDirectory: true)
        try FileManager.default.createDirectory(at: expiredDir, withIntermediateDirectories: true)
        let relPathB = "archive/2025/01/14/10-00-00-gui-refine-purge.md"
        let originalRelPathB = ArchiveWriter.originalTranscriptRelativePath(for: relPathB)
        try "# GUI Refine Purge Test\n\n## Transcript\n\n**You** (00:00:01) <!-- speaker:you -->\nBase GUI transcript B."
            .write(to: isolatedSupport.appendingPathComponent(relPathB), atomically: true, encoding: .utf8)

        let expiredDate = Date().addingTimeInterval(-60 * 24 * 60 * 60)
        let meetingB = MeetingEntry(
            id: UUID(),
            startedAt: expiredDate,
            endedAt: expiredDate.addingTimeInterval(600),
            customTitle: "GUI Refine Purge Race",
            markdownPath: relPathB,
            originalTranscriptPath: nil
        )
        _ = await isolatedStore.save(meetingB)

        let gateB = SnapshotRaceGate()
        appState.beforeAcquireMeetingRefinementSnapshotLockForTesting = {
            await gateB.signalPausedAndWaitForResume()
        }

        let refineTaskB = Task { @MainActor in
            await appState.refineMeetingWithLocalAI(for: meetingB)
        }

        await gateB.waitUntilPaused()
        let purgedB = await isolatedStore.purgeOldEntries(olderThan: 30)
        XCTAssertTrue(purgedB)
        XCTAssertNil(isolatedStore.meetingEntry(id: meetingB.id))

        await gateB.resume()
        let refineResultB = await refineTaskB.value
        appState.beforeAcquireMeetingRefinementSnapshotLockForTesting = nil

        XCTAssertFalse(refineResultB, "GUI refinement must abort cleanly after concurrent retention purge")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: isolatedSupport.appendingPathComponent(originalRelPathB).path),
            "GUI refinement MUST NOT recreate .original.md after retention purge"
        )
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: expiredDir.path), [])

        await appState.memoryReconciler.shutdown()
    }

    /// Round 7 P1-2: Process crash during staging (`state == "staging"`) restores files with exact
    /// bytes, POSIX permissions, and `UF_IMMUTABLE`, while process crash after DB commit
    /// (`state == "committed"`) removes leftover staged files and staging directory completely.
    func testStagedRemovalManifestCrashRecoveryBeforeAndAfterDBCommit() async throws {
        let isolatedSupport = tempRoot.appendingPathComponent("ManifestCrashRecoverySupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/02", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        // Case A: Crash before DB commit (`state == "staging"`).
        let originalURL = archiveDir.appendingPathComponent("12-00-00-crash.original.md")
        let markdownURL = archiveDir.appendingPathComponent("12-00-00-crash.md")
        let originalBytes = Data("IMMUTABLE_ORIGINAL_CRASH_RECOVERY_BYTES".utf8)
        let markdownBytes = Data("MARKDOWN_CRASH_RECOVERY_BYTES".utf8)
        try originalBytes.write(to: originalURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o444, .immutable: true], ofItemAtPath: originalURL.path)
        try markdownBytes.write(to: markdownURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: markdownURL.path)

        let stagingDirA: URL
        do {
            let staging = StagedFileRemoval(appSupportRoot: isolatedSupport)
            try staging.stageFile(at: originalURL)
            try staging.stageFile(at: markdownURL)
            stagingDirA = try XCTUnwrap(staging.currentStagingDirectoryURLForTesting)
            // Simulate abrupt process exit: drop `staging` without calling rollback or finalize.
        }

        XCTAssertFalse(fm.fileExists(atPath: originalURL.path))
        XCTAssertFalse(fm.fileExists(atPath: markdownURL.path))
        let manifestURLA = stagingDirA.appendingPathComponent(StagedFileRemoval.manifestFileName)
        XCTAssertTrue(fm.fileExists(atPath: manifestURLA.path))
        let manifestAttrsA = try fm.attributesOfItem(atPath: manifestURLA.path)
        XCTAssertEqual((manifestAttrsA[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let manifestResourceA = try manifestURLA.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(manifestResourceA.isExcludedFromBackup, true)
        let decodedManifestA = try JSONDecoder().decode(
            StagedRemovalManifest.self,
            from: Data(contentsOf: manifestURLA)
        )
        XCTAssertEqual(decodedManifestA.state, .staging)
        XCTAssertEqual(decodedManifestA.items.count, 2)

        let reportA = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertEqual(reportA.restoredStagingDirectories, 1)
        XCTAssertEqual(reportA.restoredItems, 2)
        XCTAssertEqual(reportA.pendingItems, 0)

        XCTAssertEqual(try Data(contentsOf: originalURL), originalBytes)
        XCTAssertEqual(try Data(contentsOf: markdownURL), markdownBytes)
        let restoredOrigAttrs = try fm.attributesOfItem(atPath: originalURL.path)
        XCTAssertEqual((restoredOrigAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o444)
        XCTAssertEqual(restoredOrigAttrs[.immutable] as? Bool, true)
        let restoredMDAttrs = try fm.attributesOfItem(atPath: markdownURL.path)
        XCTAssertEqual((restoredMDAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o640)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirA.path), "Staging dir must be cleaned up after full restore")

        // Case B: Crash after DB commit (`state == "committed"`) before finalization deletes staging dir.
        let committedTargetURL = archiveDir.appendingPathComponent("13-00-00-committed-crash.md")
        try Data("COMMITTED_MEETING_SECRET_CONTENT".utf8).write(to: committedTargetURL, options: .atomic)

        let stagingDirB: URL
        do {
            let staging = StagedFileRemoval(appSupportRoot: isolatedSupport)
            try staging.stageFile(at: committedTargetURL)
            try staging.markCommitted()
            stagingDirB = try XCTUnwrap(staging.currentStagingDirectoryURLForTesting)
            // Simulate process exit immediately after DB commit + manifest transition to committed.
        }

        let manifestURLB = stagingDirB.appendingPathComponent(StagedFileRemoval.manifestFileName)
        let decodedManifestB = try JSONDecoder().decode(
            StagedRemovalManifest.self,
            from: Data(contentsOf: manifestURLB)
        )
        XCTAssertEqual(decodedManifestB.state, .committed)
        XCTAssertTrue(fm.fileExists(atPath: stagingDirB.path))

        let reportB = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertEqual(reportB.finalizedStagingDirectories, 1)
        XCTAssertEqual(reportB.finalizedItems, 1)
        XCTAssertEqual(reportB.pendingItems, 0)
        XCTAssertFalse(fm.fileExists(atPath: committedTargetURL.path))
        XCTAssertFalse(
            fm.fileExists(atPath: stagingDirB.path),
            "Committed staging dir and staged files must be completely deleted on reconcile"
        )
    }

    /// Round 7 P1-3 + Round 8 P1-3: When the original parent directory becomes unwritable (`0o500`)
    /// after staging, `rollback()` MUST report failure AND preserve the staging dir, staged copy,
    /// and `manifest.json`; retrying `deleteMeetings` while the parent is still `0o500` MUST abort
    /// and return `false` while preserving the DB row and staged copy; once permissions are restored
    /// (`0o700`), retrying `deleteMeetings` restores and cleanly deletes the row and file with zero
    /// resurrection.
    func testRollbackPreservesStagedCopyWhenOriginalParentUnwritableAndReconcileRecoversIt() async throws {
        let storeDir = tempRoot.appendingPathComponent("RollbackPreserveStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("RollbackPreserveSupport", isDirectory: true)
        let parentDir = isolatedSupport.appendingPathComponent("archive/2026/06/03", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parentDir.path)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parentDir.path)
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        // Part 1: Direct staging + rollback preservation and reconciliation recovery.
        let originalURL = parentDir.appendingPathComponent("14-00-00-rollback-safe.original.md")
        let expectedBytes = Data("ONLY_SURVIVING_COPY_IMMUTABLE_PAYLOAD".utf8)
        try expectedBytes.write(to: originalURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o444, .immutable: true], ofItemAtPath: originalURL.path)

        let staging = StagedFileRemoval(appSupportRoot: isolatedSupport)
        try staging.stageFile(at: originalURL)
        let stagingDir = try XCTUnwrap(staging.currentStagingDirectoryURLForTesting)
        let manifestURL = stagingDir.appendingPathComponent(StagedFileRemoval.manifestFileName)
        let stagedCopyURL = stagingDir.appendingPathComponent("item-0")
        XCTAssertFalse(fm.fileExists(atPath: originalURL.path))
        XCTAssertTrue(fm.fileExists(atPath: stagedCopyURL.path))

        // Make original parent directory unwritable before rollback.
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parentDir.path)

        let rollbackResult = staging.rollback()
        XCTAssertFalse(rollbackResult.succeeded, "rollback() must report failure when original parent is unwritable")
        XCTAssertEqual(rollbackResult.unrecoveredItems.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: stagingDir.path), "Staging directory MUST be preserved")
        XCTAssertTrue(fm.fileExists(atPath: stagedCopyURL.path), "Staged copy (only surviving copy) MUST be preserved")
        XCTAssertTrue(fm.fileExists(atPath: manifestURL.path), "Manifest MUST be preserved for recovery")
        let preservedManifest = try JSONDecoder().decode(
            StagedRemovalManifest.self,
            from: Data(contentsOf: manifestURL)
        )
        XCTAssertEqual(preservedManifest.state, .staging)
        XCTAssertEqual(preservedManifest.items.count, 1)
        XCTAssertEqual(preservedManifest.items.first?.hadUserImmutableFlag, true)
        XCTAssertEqual(preservedManifest.items.first?.posixMode, 0o444)

        // Restore parent directory permissions and run reconcileStagedRemovals.
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parentDir.path)
        let report = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(report.succeeded)
        XCTAssertEqual(report.restoredStagingDirectories, 1)
        XCTAssertEqual(report.restoredItems, 1)
        XCTAssertEqual(report.pendingItems, 0)

        XCTAssertTrue(fm.fileExists(atPath: originalURL.path))
        XCTAssertEqual(try Data(contentsOf: originalURL), expectedBytes)
        let restoredAttrs = try fm.attributesOfItem(atPath: originalURL.path)
        XCTAssertEqual((restoredAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o444)
        XCTAssertEqual(restoredAttrs[.immutable] as? Bool, true)
        XCTAssertFalse(fm.fileExists(atPath: stagingDir.path), "Staging directory must be cleaned up once restored")

        // Part 2 (Round 8 P1-3): Retrying `deleteMeetings` while a rollback is still pending
        // on a `0o500` parent directory MUST abort and return `false` (preserving DB row and
        // staged copy), and once `0o700` returns, retrying `deleteMeetings` cleanly restores
        // and deletes both row and file with zero resurrection.
        let retryMDURL = parentDir.appendingPathComponent("15-00-00-retry-pending.md")
        let retryOrigURL = parentDir.appendingPathComponent("15-00-00-retry-pending.original.md")
        try "# Retry Meeting".write(to: retryMDURL, atomically: true, encoding: .utf8)
        try Data("RETRY_PENDING_IMMUTABLE_PAYLOAD".utf8).write(to: retryOrigURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o444, .immutable: true], ofItemAtPath: retryOrigURL.path)

        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Pending Rollback Retry Meeting",
            markdownPath: "archive/2026/06/03/15-00-00-retry-pending.md",
            originalTranscriptPath: "archive/2026/06/03/15-00-00-retry-pending.original.md"
        )
        _ = await isolatedStore.save(meeting)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        // Stage files as if a previous `deleteMeetings` failed DB save and couldn't roll back
        // because the parent directory became `0o500`.
        let pendingStaging = StagedFileRemoval(
            appSupportRoot: isolatedSupport,
            operation: .delete(meetingIDs: [meeting.id])
        )
        try pendingStaging.stageFile(at: retryMDURL)
        try pendingStaging.stageFile(at: retryOrigURL)
        let pendingDir = try XCTUnwrap(pendingStaging.currentStagingDirectoryURLForTesting)
        let pendingCopy0 = pendingDir.appendingPathComponent("item-0")
        let pendingCopy1 = pendingDir.appendingPathComponent("item-1")
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parentDir.path)
        let pendingRollback = pendingStaging.rollback()
        XCTAssertFalse(pendingRollback.succeeded)
        XCTAssertTrue(fm.fileExists(atPath: pendingCopy0.path))
        XCTAssertTrue(fm.fileExists(atPath: pendingCopy1.path))

        // Retry `deleteMeetings` while parent directory is STILL `0o500`: MUST abort and return false!
        let retryWhileBlocked = await appState.deleteMeetings([meeting])
        XCTAssertFalse(
            retryWhileBlocked,
            "deleteMeetings MUST return false while a pending .staging rollback remains unresolved"
        )
        XCTAssertNotNil(
            isolatedStore.meetingEntry(id: meeting.id),
            "DB row MUST be preserved when deleteMeetings aborts on pending rollback"
        )
        XCTAssertTrue(fm.fileExists(atPath: pendingDir.path), "Pending staging dir MUST be preserved")
        XCTAssertTrue(fm.fileExists(atPath: pendingCopy0.path), "Staged markdown copy MUST be preserved")
        XCTAssertTrue(fm.fileExists(atPath: pendingCopy1.path), "Staged original copy MUST be preserved")

        // Restore parent permissions to `0o700` and retry `deleteMeetings`: reconciliation restores
        // the pending staging dir and `deleteMeetings` cleanly deletes the row and files.
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parentDir.path)
        let retryAfterRestore = await appState.deleteMeetings([meeting])
        XCTAssertTrue(
            retryAfterRestore,
            "deleteMeetings MUST succeed cleanly once parent permissions recover"
        )
        XCTAssertNil(isolatedStore.meetingEntry(id: meeting.id), "DB row MUST be deleted")
        XCTAssertFalse(fm.fileExists(atPath: retryMDURL.path), "Markdown file MUST be deleted")
        XCTAssertFalse(fm.fileExists(atPath: retryOrigURL.path), "Original transcript MUST be deleted")
        let lingeringDirs = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(lingeringDirs, [], "No staging directories may remain after clean retry")

        // Re-running launch reconciliation MUST NOT resurrect any deleted file.
        let postDeleteReconcile = await appState.reconcileMeetingArtifactsOnLaunch()
        XCTAssertTrue(postDeleteReconcile.succeeded)
        XCTAssertFalse(fm.fileExists(atPath: retryMDURL.path))
        XCTAssertFalse(fm.fileExists(atPath: retryOrigURL.path))

        await appState.memoryReconciler.shutdown()
    }

    /// Round 7 P1-4: On deferred-unlink `EXDEV` with simulated unlink failure during finalization,
    /// `deleteMeetings` MUST return `false` (never report success while an external recording survives),
    /// persist the deferred path in the committed manifest independent of the deleted row, and allow
    /// `reconcileStagedRemovals` to unlink the file and clean up the manifest/staging dir once cleared.
    func testCrossDeviceDeferredUnlinkFailureDoesNotReportDeleteSuccessAndReconcileCleansUp() async throws {
        let storeDir = tempRoot.appendingPathComponent("EXDEVDeferredStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("EXDEVDeferredSupport", isDirectory: true)
        let externalVolumeDir = tempRoot.appendingPathComponent("SimulatedExternalVolume", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalVolumeDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            StagedFileRemoval.renameBehaviorForTesting = nil
            StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        // Verify sibling staging on normal EXDEV moves file out of original path before commit.
        let siblingTestFile = externalVolumeDir.appendingPathComponent("sibling-exdev-check.caf")
        try Data("SIBLING_EXDEV_BYTES".utf8).write(to: siblingTestFile, options: .atomic)
        StagedFileRemoval.renameBehaviorForTesting = { url, _ in
            url.lastPathComponent == "sibling-exdev-check.caf" ? .simulateEXDEV : .normal
        }
        let siblingStaging = StagedFileRemoval(appSupportRoot: isolatedSupport)
        try siblingStaging.stageFile(at: siblingTestFile)
        XCTAssertFalse(
            fm.fileExists(atPath: siblingTestFile.path),
            "EXDEV sibling staging must move file out of original path BEFORE DB commit"
        )
        let siblingRollback = siblingStaging.rollback()
        XCTAssertTrue(siblingRollback.succeeded)
        XCTAssertEqual(try Data(contentsOf: siblingTestFile), Data("SIBLING_EXDEV_BYTES".utf8))
        try fm.removeItem(at: siblingTestFile)

        // Now test forced deferred-unlink EXDEV + simulated unlink failure in `deleteMeetings`.
        let externalAudioURL = externalVolumeDir.appendingPathComponent("external-recording.caf")
        try Data("EXTERNAL_AUDIO_BYTES".utf8).write(to: externalAudioURL, options: .atomic)

        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/04", isDirectory: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        let mdRelPath = "archive/2026/06/04/15-00-00-exdev-meeting.md"
        try "# EXDEV Meeting".write(
            to: isolatedSupport.appendingPathComponent(mdRelPath),
            atomically: true,
            encoding: .utf8
        )

        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "External Recording EXDEV Meeting",
            markdownPath: mdRelPath,
            audioPath: externalAudioURL.path
        )
        _ = await isolatedStore.save(meeting)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        enum SimulatedDeferredUnlinkError: Error { case busy }
        StagedFileRemoval.renameBehaviorForTesting = { url, _ in
            url.lastPathComponent == "external-recording.caf" ? .simulateEXDEVForceDeferredUnlink : .normal
        }
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = { url in
            if url.lastPathComponent == "external-recording.caf" {
                throw SimulatedDeferredUnlinkError.busy
            }
        }

        let deleteReportedSuccess = await appState.deleteMeetings([meeting])
        XCTAssertFalse(
            deleteReportedSuccess,
            "deleteMeetings MUST return false while the deferred external recording still survives on disk"
        )
        XCTAssertNil(isolatedStore.meetingEntry(id: meeting.id), "DB row was already committed")
        XCTAssertTrue(
            fm.fileExists(atPath: externalAudioURL.path),
            "External recording survived simulated unlink failure"
        )

        // Verify the deferred path remains persisted in the committed manifest independent of the deleted row.
        let stagingDirs = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirs.count, 1, "Staging dir with committed manifest must survive for retry")
        let manifestURL = try XCTUnwrap(stagingDirs.first).appendingPathComponent(StagedFileRemoval.manifestFileName)
        let committedManifest = try JSONDecoder().decode(
            StagedRemovalManifest.self,
            from: Data(contentsOf: manifestURL)
        )
        XCTAssertEqual(committedManifest.state, .committed)
        XCTAssertEqual(committedManifest.items.count, 1)
        XCTAssertEqual(committedManifest.items.first?.isCrossDeviceDeferred, true)
        XCTAssertNotNil(committedManifest.items.first?.fileDevice)
        XCTAssertNotNil(committedManifest.items.first?.fileInode)
        XCTAssertEqual(committedManifest.items.first?.fileSize, Int64("EXTERNAL_AUDIO_BYTES".utf8.count))
        XCTAssertNotNil(committedManifest.items.first?.fileModTimeSec)
        XCTAssertNotNil(committedManifest.items.first?.fileModTimeNsec)
        XCTAssertEqual(committedManifest.items.first?.fileSHA256?.count, 64)
        XCTAssertEqual(
            URL(fileURLWithPath: committedManifest.items[0].originalPath).standardizedFileURL.path,
            externalAudioURL.standardizedFileURL.path
        )

        // Clear simulated unlink failure and run reconcileStagedRemovals (unmodified file MUST be unlinked).
        StagedFileRemoval.renameBehaviorForTesting = nil
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = nil

        let ownershipAfterDelete = try await isolatedStore.fetchMeetingOwnershipSnapshotChecked(
            appSupportRoot: isolatedSupport
        )
        let report = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownershipAfterDelete
        )
        XCTAssertTrue(report.succeeded)
        XCTAssertEqual(report.finalizedStagingDirectories, 1)
        XCTAssertEqual(report.finalizedItems, 1)
        XCTAssertEqual(report.retiredPreservedItems, 0)
        XCTAssertEqual(report.pendingItems, 0)
        XCTAssertFalse(
            fm.fileExists(atPath: externalAudioURL.path),
            "reconcileStagedRemovals must unlink the deferred external recording when identity matches"
        )
        let remainingStagingDirs = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(remainingStagingDirs, [], "Committed staging dir must be removed once clean")

        // Round 8 P1-4: If a replacement file is written at that exact pathname before recovery,
        // `reconcileStagedRemovals` MUST NOT unlink the replacement file — it must preserve the
        // replacement with its exact new bytes and cleanly retire the committed manifest.
        let replacedAudioURL = externalVolumeDir.appendingPathComponent("external-recording-replaced.caf")
        try Data("ORIGINAL_EXTERNAL_AUDIO_V1".utf8).write(to: replacedAudioURL, options: .atomic)
        let mdRelPath2 = "archive/2026/06/04/16-00-00-exdev-replaced.md"
        try "# EXDEV Replaced Meeting".write(
            to: isolatedSupport.appendingPathComponent(mdRelPath2),
            atomically: true,
            encoding: .utf8
        )
        let meeting2 = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "External Recording Replacement Protection Meeting",
            markdownPath: mdRelPath2,
            audioPath: replacedAudioURL.path
        )
        _ = await isolatedStore.save(meeting2)

        StagedFileRemoval.renameBehaviorForTesting = { url, _ in
            url.lastPathComponent == "external-recording-replaced.caf" ? .simulateEXDEVForceDeferredUnlink : .normal
        }
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = { url in
            if url.lastPathComponent == "external-recording-replaced.caf" {
                throw SimulatedDeferredUnlinkError.busy
            }
        }

        let delete2ReportedSuccess = await appState.deleteMeetings([meeting2])
        XCTAssertFalse(delete2ReportedSuccess)
        XCTAssertNil(isolatedStore.meetingEntry(id: meeting2.id))
        XCTAssertTrue(fm.fileExists(atPath: replacedAudioURL.path))

        // Replace the external file at the EXACT same pathname with a brand new file (new inode + bytes).
        let replacementBytes = Data("BRAND_NEW_REPLACEMENT_EXTERNAL_RECORDING_BYTES".utf8)
        try fm.removeItem(at: replacedAudioURL)
        try replacementBytes.write(to: replacedAudioURL, options: .atomic)

        StagedFileRemoval.renameBehaviorForTesting = nil
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = nil

        let ownershipForReplaced = try await isolatedStore.fetchMeetingOwnershipSnapshotChecked(
            appSupportRoot: isolatedSupport
        )
        let replacedReport = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownershipForReplaced
        )
        XCTAssertTrue(replacedReport.succeeded)
        XCTAssertEqual(replacedReport.finalizedStagingDirectories, 1)
        XCTAssertEqual(replacedReport.finalizedItems, 0)
        XCTAssertEqual(replacedReport.retiredPreservedItems, 1)
        XCTAssertEqual(replacedReport.pendingItems, 0)
        XCTAssertTrue(
            fm.fileExists(atPath: replacedAudioURL.path),
            "Replacement file placed at the deferred pathname MUST survive recovery untouched"
        )
        XCTAssertEqual(
            try Data(contentsOf: replacedAudioURL),
            replacementBytes,
            "Replacement file MUST retain its exact new bytes"
        )
        let remainingAfterReplaced = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(remainingAfterReplaced, [], "Committed manifest for retired replacement entry must be cleaned up")

        await appState.memoryReconciler.shutdown()
    }

    /// Round 7 P1-5: `revertMeetingToOriginalTranscript` MUST remove a legacy external
    /// `refinedTranscriptPath` lacking `.refined.md` suffix (e.g. `external-notes-copy.txt`), AND
    /// MUST NEVER prune any journal entry whose removal was skipped or failed during finalization.
    func testRevertRemovesLegacyNonSuffixExternalOverlayAndNeverPrunesSkippedOrFailedJournalEntry() async throws {
        let storeDir = tempRoot.appendingPathComponent("RevertLegacyExternalStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("RevertLegacyExternalSupport", isDirectory: true)
        let externalDir = tempRoot.appendingPathComponent("RevertLegacyExternalDir", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/05", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            StagedFileRemoval.renameBehaviorForTesting = nil
            StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let mdRel = "archive/2026/06/05/10-00-00-legacy-revert.md"
        let origRel = "archive/2026/06/05/10-00-00-legacy-revert.original.md"
        let mdURL = isolatedSupport.appendingPathComponent(mdRel)
        let origURL = isolatedSupport.appendingPathComponent(origRel)
        try "# Legacy Revert".write(to: mdURL, atomically: true, encoding: .utf8)
        try "# Immutable Original".write(to: origURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o444, .immutable: true], ofItemAtPath: origURL.path)

        // (a) Legacy external refinedTranscriptPath WITHOUT `.refined.md` suffix.
        let legacyExternalCopyURL = externalDir.appendingPathComponent("external-notes-copy.txt")
        try "legacy external refined content".write(to: legacyExternalCopyURL, atomically: true, encoding: .utf8)

        // (b1) Separate journal entry skipped because another surviving meeting actively references it.
        let skippedProtectedOverlayURL = externalDir.appendingPathComponent("shared-surviving-overlay.refined.md")
        try "still owned by surviving meeting B".write(to: skippedProtectedOverlayURL, atomically: true, encoding: .utf8)

        // (b2) Separate journal entry whose deferred unlink fails during finalize().
        let failedUnlinkOverlayURL = externalDir.appendingPathComponent("failed-unlink-copy.txt")
        try "deferred unlink fails on first attempt".write(to: failedUnlinkOverlayURL, atomically: true, encoding: .utf8)

        let meetingA = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Legacy External Revert Meeting",
            markdownPath: mdRel,
            originalTranscriptPath: origRel,
            refinedTranscriptPath: legacyExternalCopyURL.path
        )
        let meetingB = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Surviving Owner Meeting",
            markdownPath: nil,
            refinedTranscriptPath: skippedProtectedOverlayURL.path
        )
        _ = await isolatedStore.save(meetingA)
        _ = await isolatedStore.save(meetingB)

        // Seed both extra journal entries for meetingA.
        try PendingRefinedOverlayCleanupJournal.record(
            meetingID: meetingA.id,
            path: skippedProtectedOverlayURL.path,
            appSupportRoot: isolatedSupport
        )
        try PendingRefinedOverlayCleanupJournal.record(
            meetingID: meetingA.id,
            path: failedUnlinkOverlayURL.path,
            appSupportRoot: isolatedSupport
        )

        enum SimulatedRevertUnlinkError: Error { case busy }
        StagedFileRemoval.renameBehaviorForTesting = { url, _ in
            url.lastPathComponent == "failed-unlink-copy.txt" ? .simulateEXDEVForceDeferredUnlink : .normal
        }
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = { url in
            if url.lastPathComponent == "failed-unlink-copy.txt" {
                throw SimulatedRevertUnlinkError.busy
            }
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        await appState.revertMeetingToOriginalTranscript(for: meetingA)

        // (a) Legacy external non-.refined.md file MUST be removed, while primary files survive.
        XCTAssertFalse(
            fm.fileExists(atPath: legacyExternalCopyURL.path),
            "Legacy external refinedTranscriptPath without .refined.md suffix must be removed on revert"
        )
        XCTAssertTrue(fm.fileExists(atPath: mdURL.path))
        XCTAssertTrue(fm.fileExists(atPath: origURL.path))

        // (b) Neither the skipped protected journal entry NOR the failed-unlink journal entry may be pruned!
        XCTAssertTrue(fm.fileExists(atPath: skippedProtectedOverlayURL.path))
        XCTAssertTrue(fm.fileExists(atPath: failedUnlinkOverlayURL.path))

        let remainingJournalEntries = try PendingRefinedOverlayCleanupJournal.readEntries(
            appSupportRoot: isolatedSupport
        )
        let remainingPaths = Set(remainingJournalEntries.map { URL(fileURLWithPath: $0.path).standardizedFileURL.path })
        XCTAssertFalse(
            remainingPaths.contains(legacyExternalCopyURL.standardizedFileURL.path),
            "Confirmed removed legacy external file should be pruned from journal"
        )
        XCTAssertTrue(
            remainingPaths.contains(skippedProtectedOverlayURL.standardizedFileURL.path),
            "Skipped journal entry MUST NOT be pruned"
        )
        XCTAssertTrue(
            remainingPaths.contains(failedUnlinkOverlayURL.standardizedFileURL.path),
            "Failed-unlink journal entry MUST NOT be pruned"
        )

        // Clear fault and verify reconciliation cleans up the failed deferred file while preserving meetingB's overlay.
        StagedFileRemoval.renameBehaviorForTesting = nil
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = nil
        let ownershipAfterRevert = try await isolatedStore.fetchMeetingOwnershipSnapshotChecked(
            appSupportRoot: isolatedSupport
        )
        _ = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownershipAfterRevert
        )
        XCTAssertFalse(fm.fileExists(atPath: failedUnlinkOverlayURL.path))
        XCTAssertTrue(
            fm.fileExists(atPath: skippedProtectedOverlayURL.path),
            "Surviving meeting B's shared overlay MUST remain intact after reconciliation"
        )

        await appState.memoryReconciler.shutdown()
    }

    /// Round 7 P1-6: Injecting a fetch error on expired memos while expired meetings succeed during
    /// `runLaunchHistoryRetentionCleanup` MUST cause `purgeOldEntries` to abort, roll back, and
    /// return `false` while preserving SwiftData rows, archive day directories, and memory index rows.
    func testPartialRetentionFetchFailureAbortsPurgeAndPreservesRowsArchiveAndMemory() async throws {
        let storeDir = tempRoot.appendingPathComponent("PartialRetentionFetchStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("PartialRetentionFetchSupport", isDirectory: true)
        let expiredDayDir = isolatedSupport.appendingPathComponent("archive/2025/01/12", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: expiredDayDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            isolatedStore.preFetchHookForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let fixture = try createOverlayFixture(
            under: isolatedSupport,
            subdirectory: "archive/2025/01/12",
            stem: "10-00-00-partial-fetch-meeting",
            includeArchiveMarkdown: true
        )

        let expiredDate = Date().addingTimeInterval(-60 * 24 * 60 * 60)
        let meetingToken = "partial_fetch_meeting_token_\(UUID().uuidString.prefix(8))"
        let memoToken = "partial_fetch_memo_token_\(UUID().uuidString.prefix(8))"

        let expiredMeeting = MeetingEntry(
            id: UUID(),
            startedAt: expiredDate,
            endedAt: expiredDate.addingTimeInterval(600),
            customTitle: "Expired Partial Fetch Meeting",
            markdownPath: fixture.archiveRelPath,
            userNotes: "Notes \(meetingToken)",
            summary: "Summary \(meetingToken)",
            originalTranscriptPath: fixture.originalRelPath,
            refinedTranscriptPath: fixture.activeRelPath
        )
        let expiredMemo = MemoEntry(
            id: UUID(),
            text: "Expired memo transcript \(memoToken)",
            title: "Expired Partial Fetch Memo",
            duration: 12,
            date: expiredDate
        )
        _ = await isolatedStore.save(expiredMeeting)
        _ = await isolatedStore.save(expiredMemo)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        let initialReport = try await appState.memoryReconciler.reconcileNow()
        XCTAssertNil(initialReport.skippedReason)
        let queryService = MemoryQueryService(paths: derivedPaths)
        XCTAssertEqual(queryService.search(.init(query: meetingToken)).hits.count, 1)
        XCTAssertEqual(queryService.search(.init(query: memoToken)).hits.count, 1)

        // Inject a fetch failure specifically on expired memos while expired meetings fetch succeeds.
        enum SimulatedPartialFetchError: Error { case memoTableUnavailable }
        let fetchedMeetingsBeforeFailure = LockedFlag()
        isolatedStore.preFetchHookForTesting = { operation in
            if operation == "purge_old_entries_fetch_meetings" {
                fetchedMeetingsBeforeFailure.set()
            }
            if operation == "purge_old_entries_fetch_memos" {
                throw SimulatedPartialFetchError.memoTableUnavailable
            }
        }

        let didPurge = await appState.runLaunchHistoryRetentionCleanup(retentionDays: 30)
        XCTAssertTrue(fetchedMeetingsBeforeFailure.isSet, "Meetings fetch should have succeeded prior to memo fetch error")
        XCTAssertFalse(didPurge, "purgeOldEntries and launch retention MUST return false on partial fetch failure")

        // Verify SwiftData rows, archive day directory/files, AND Unified Memory rows are ALL intact.
        XCTAssertNotNil(isolatedStore.meetingEntry(id: expiredMeeting.id))
        XCTAssertNotNil(isolatedStore.memoEntry(id: expiredMemo.id))
        XCTAssertTrue(fm.fileExists(atPath: expiredDayDir.path))
        XCTAssertTrue(fm.fileExists(atPath: isolatedSupport.appendingPathComponent(fixture.archiveRelPath).path))
        XCTAssertTrue(fm.fileExists(atPath: isolatedSupport.appendingPathComponent(fixture.originalRelPath).path))
        XCTAssertTrue(fm.fileExists(atPath: fixture.activeURL.path))
        XCTAssertEqual(queryService.search(.init(query: meetingToken)).hits.count, 1)
        XCTAssertEqual(queryService.search(.init(query: memoToken)).hits.count, 1)

        // Clear fault and verify retry now cleanly purges everything.
        isolatedStore.preFetchHookForTesting = nil
        let didPurgeOnRetry = await appState.runLaunchHistoryRetentionCleanup(retentionDays: 30)
        XCTAssertTrue(didPurgeOnRetry)
        XCTAssertNil(isolatedStore.meetingEntry(id: expiredMeeting.id))
        XCTAssertNil(isolatedStore.memoEntry(id: expiredMemo.id))
        XCTAssertFalse(fm.fileExists(atPath: expiredDayDir.path))
        XCTAssertEqual(queryService.search(.init(query: meetingToken)).hits.count, 0)
        XCTAssertEqual(queryService.search(.init(query: memoToken)).hits.count, 0)

        await appState.memoryReconciler.shutdown()
    }

    /// Round 8 P1-1: Interrupting the real `deleteMeetings` (and `revertMeetingToOriginalTranscript`)
    /// immediately AFTER SwiftData `context.save()` commits and BEFORE `finalize()`/`markCommitted()`
    /// leaves `manifest.json` in `.staging` on disk while the DB mutation is already committed.
    /// `reconcileStagedRemovals` MUST recognize the committed DB state via operation verification
    /// metadata, promote and finalize the staging directory, and NEVER restore deleted/reverted files.
    func testCrashBetweenSwiftDataCommitAndMarkCommittedDoesNotRestoreDeletedTranscript() async throws {
        let storeDir = tempRoot.appendingPathComponent("PostCommitCrashStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("PostCommitCrashSupport", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            isolatedStore.simulatePostCommitCrashBeforeFinalizeForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        // Part A: Real `deleteMeetings` interrupted right after `context.save()` before `finalize()`.
        let deleteFixture = try createOverlayFixture(
            under: isolatedSupport,
            subdirectory: "archive/2026/06/06",
            stem: "10-00-00-delete-post-commit-crash",
            includeArchiveMarkdown: true
        )
        let deletedMeeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Post-Commit Crash Delete Meeting",
            markdownPath: deleteFixture.archiveRelPath,
            originalTranscriptPath: deleteFixture.originalRelPath,
            refinedTranscriptPath: deleteFixture.activeRelPath
        )
        _ = await isolatedStore.save(deletedMeeting)

        isolatedStore.simulatePostCommitCrashBeforeFinalizeForTesting = { operation in
            operation == "delete_meetings"
        }

        let deleteResult = await appState.deleteMeetings([deletedMeeting])
        XCTAssertFalse(deleteResult, "Interrupted deleteMeetings must not report success")
        XCTAssertNil(
            isolatedStore.meetingEntry(id: deletedMeeting.id),
            "SwiftData row must already be deleted before simulated post-commit crash"
        )

        let deleteStagingDirs = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(deleteStagingDirs.count, 1, "Staging dir must remain on disk after post-commit crash")
        let deleteManifestURL = try XCTUnwrap(deleteStagingDirs.first)
            .appendingPathComponent(StagedFileRemoval.manifestFileName)
        let deleteManifest = try JSONDecoder().decode(
            StagedRemovalManifest.self,
            from: Data(contentsOf: deleteManifestURL)
        )
        XCTAssertEqual(deleteManifest.state, .staging, "manifest.json MUST still be .staging when crash occurred before markCommitted()")
        XCTAssertEqual(deleteManifest.operationKind, .delete)
        XCTAssertEqual(deleteManifest.targetMeetingIDs, [deletedMeeting.id])

        isolatedStore.simulatePostCommitCrashBeforeFinalizeForTesting = nil
        let deleteReconcileReport = await appState.reconcileMeetingArtifactsOnLaunch()
        XCTAssertTrue(deleteReconcileReport.succeeded)
        XCTAssertEqual(deleteReconcileReport.finalizedStagingDirectories, 1)
        XCTAssertEqual(deleteReconcileReport.restoredStagingDirectories, 0)
        XCTAssertEqual(deleteReconcileReport.restoredItems, 0)
        XCTAssertFalse(
            fm.fileExists(atPath: isolatedSupport.appendingPathComponent(deleteFixture.archiveRelPath).path),
            "Deleted markdown transcript MUST NOT be restored after post-commit crash"
        )
        XCTAssertFalse(
            fm.fileExists(atPath: isolatedSupport.appendingPathComponent(deleteFixture.originalRelPath).path),
            "Deleted .original.md transcript MUST NOT be restored after post-commit crash"
        )
        XCTAssertFalse(
            fm.fileExists(atPath: deleteFixture.activeURL.path),
            "Deleted .refined.md overlay MUST NOT be restored after post-commit crash"
        )
        let lingeringAfterDeleteReconcile = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(lingeringAfterDeleteReconcile, [], "Staging dir must be completely cleaned up")

        // Part B: Real `revertMeetingToOriginalTranscript` interrupted right after DB commit before `finalize()`.
        let revertFixture = try createOverlayFixture(
            under: isolatedSupport,
            subdirectory: "archive/2026/06/06",
            stem: "11-00-00-revert-post-commit-crash",
            includeArchiveMarkdown: true
        )
        let revertedMeeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Post-Commit Crash Revert Meeting",
            markdownPath: revertFixture.archiveRelPath,
            originalTranscriptPath: revertFixture.originalRelPath,
            refinedTranscriptPath: revertFixture.activeRelPath
        )
        _ = await isolatedStore.save(revertedMeeting)

        isolatedStore.simulatePostCommitCrashBeforeFinalizeForTesting = { operation in
            operation == "revert_meeting"
        }

        let revertResult = await appState.revertMeetingToOriginalTranscript(for: revertedMeeting)
        XCTAssertFalse(revertResult)
        let ownershipAfterRevertCrash = try await isolatedStore.fetchMeetingOwnershipSnapshotChecked(
            appSupportRoot: isolatedSupport
        )
        XCTAssertNil(
            ownershipAfterRevertCrash.liveRefinedPathByMeetingID[revertedMeeting.id],
            "SwiftData refinedTranscriptPath must already be cleared before simulated crash"
        )

        let revertStagingDirs = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(revertStagingDirs.count, 1)
        let revertManifestURL = try XCTUnwrap(revertStagingDirs.first)
            .appendingPathComponent(StagedFileRemoval.manifestFileName)
        let revertManifest = try JSONDecoder().decode(
            StagedRemovalManifest.self,
            from: Data(contentsOf: revertManifestURL)
        )
        XCTAssertEqual(revertManifest.state, .staging)
        XCTAssertEqual(revertManifest.operationKind, .revert)
        XCTAssertEqual(
            revertManifest.targetReverts,
            [
                StagedRemovalManifest.RevertExpectation(
                    meetingID: revertedMeeting.id,
                    previousRefinedPath: revertFixture.activeURL.standardizedFileURL.path
                )
            ]
        )

        isolatedStore.simulatePostCommitCrashBeforeFinalizeForTesting = nil
        let revertReconcileReport = await appState.reconcileMeetingArtifactsOnLaunch()
        XCTAssertTrue(revertReconcileReport.succeeded)
        XCTAssertEqual(revertReconcileReport.finalizedStagingDirectories, 1)
        XCTAssertEqual(revertReconcileReport.restoredStagingDirectories, 0)
        XCTAssertFalse(
            fm.fileExists(atPath: revertFixture.activeURL.path),
            "Reverted refined overlay MUST NOT be restored after post-commit crash"
        )
        XCTAssertTrue(
            fm.fileExists(atPath: isolatedSupport.appendingPathComponent(revertFixture.originalRelPath).path),
            "Immutable .original.md MUST survive post-commit revert recovery"
        )
        XCTAssertTrue(
            fm.fileExists(atPath: isolatedSupport.appendingPathComponent(revertFixture.archiveRelPath).path),
            "Primary archive .md MUST survive post-commit revert recovery"
        )
        let lingeringAfterRevertReconcile = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(lingeringAfterRevertReconcile, [], "Revert staging dir must be completely cleaned up")

        await appState.memoryReconciler.shutdown()
    }

    /// Round 8 P1-2: When the checked SwiftData ownership fetch fails during
    /// `reconcileMeetingArtifactsOnLaunch()`, reconciliation MUST abort immediately without
    /// unlinking or modifying ANY staged files or journal entries, and MUST report failure
    /// (`succeeded == false`, `hasUnresolvedPendingState == true`). Meeting B's shared overlay
    /// MUST survive intact on disk and Meeting A's journal entry MUST NOT be dropped.
    func testLaunchReconciliationOwnershipFetchFailurePreservesSharedOverlayAndJournal() async throws {
        let storeDir = tempRoot.appendingPathComponent("OwnershipFetchFailureStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("OwnershipFetchFailureSupport", isDirectory: true)
        let externalDir = tempRoot.appendingPathComponent("OwnershipFetchFailureExternal", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            isolatedStore.preFetchHookForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        // Shared overlay fixture: Meeting A's journal references an overlay still owned by live Meeting B.
        let sharedOverlayURL = externalDir.appendingPathComponent("shared-live-owner-overlay.refined.md")
        let sharedOverlayBytes = Data("LIVE_MEETING_B_OWNED_OVERLAY_CONTENT".utf8)
        try sharedOverlayBytes.write(to: sharedOverlayURL, options: .atomic)

        let meetingAID = UUID()
        let meetingB = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Live Owner Meeting B",
            markdownPath: nil,
            refinedTranscriptPath: sharedOverlayURL.path
        )
        _ = await isolatedStore.save(meetingB)

        try PendingRefinedOverlayCleanupJournal.record(
            meetingID: meetingAID,
            path: sharedOverlayURL.path,
            appSupportRoot: isolatedSupport
        )

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        enum SimulatedOwnershipFetchError: Error { case sqliteBusy }
        isolatedStore.preFetchHookForTesting = { operation in
            if operation == "reconcile_launch_fetch_ownership" {
                throw SimulatedOwnershipFetchError.sqliteBusy
            }
        }

        let failedReport = await appState.reconcileMeetingArtifactsOnLaunch()
        XCTAssertFalse(
            failedReport.succeeded,
            "Launch reconciliation MUST report succeeded == false when ownership fetch fails"
        )
        XCTAssertTrue(
            failedReport.hasUnresolvedPendingState,
            "Launch reconciliation MUST report hasUnresolvedPendingState == true when ownership fetch fails"
        )
        XCTAssertNotNil(failedReport.failureReason)
        XCTAssertEqual(failedReport.prunedJournalEntries, 0)

        // Meeting B's shared overlay MUST survive intact on disk AND journal entry MUST NOT be dropped!
        XCTAssertTrue(
            fm.fileExists(atPath: sharedOverlayURL.path),
            "Meeting B's shared overlay MUST NOT be unlinked when ownership fetch throws"
        )
        XCTAssertEqual(try Data(contentsOf: sharedOverlayURL), sharedOverlayBytes)

        let journalAfterFailure = try PendingRefinedOverlayCleanupJournal.readEntries(
            appSupportRoot: isolatedSupport
        )
        XCTAssertEqual(
            journalAfterFailure,
            [PendingRefinedOverlayCleanupEntry(meetingID: meetingAID, path: sharedOverlayURL.path)],
            "Journal entry MUST NOT be dropped when ownership fetch throws"
        )

        // Clear fault and verify healthy launch reconciliation still preserves Meeting B's overlay.
        isolatedStore.preFetchHookForTesting = nil
        let healthyReport = await appState.reconcileMeetingArtifactsOnLaunch()
        XCTAssertTrue(healthyReport.succeeded)
        XCTAssertTrue(fm.fileExists(atPath: sharedOverlayURL.path))
        XCTAssertEqual(try Data(contentsOf: sharedOverlayURL), sharedOverlayBytes)

        await appState.memoryReconciler.shutdown()
    }

    /// Round 9 P1-1: Deferred cleanup MUST use atomic claim → verify → unlink so:
    /// (A) an external writer replacing `originalPath` DURING verification/before unlink survives
    ///     with its exact new bytes while only the claimed old file is unlinked;
    /// (B) an external writer replacing `originalPath` right before `renamex_np` is detected on
    ///     `claimedPath` and atomically restored via `RENAME_EXCL` without overwriting newer files;
    /// (C) a claim failure leaves cleanup pending and NEVER falls back to path-based `unlink`.
    func testDeferredCleanupAtomicClaimPreservesConcurrentReplacementDuringVerification() async throws {
        let storeDir = tempRoot.appendingPathComponent("AtomicClaimStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("AtomicClaimSupport", isDirectory: true)
        let externalDir = tempRoot.appendingPathComponent("AtomicClaimExternal", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            StagedFileRemoval.renameBehaviorForTesting = nil
            StagedFileRemoval.beforeClaimDeferredFileForTesting = nil
            StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        enum SimulatedAtomicClaimError: Error { case busy, claimDenied }

        // (A) External writer replaces `originalPath` DURING verification (after atomic claim +
        //     SHA-256 verification, right before unlink). Unlinking `claimedPath` MUST leave the
        //     replacement at `originalPath` completely untouched with its exact new bytes!
        let duringVerifyURL = externalDir.appendingPathComponent("concurrent-during-verify.caf")
        try Data("ORIGINAL_DEFERRED_BYTES_A".utf8).write(to: duringVerifyURL, options: .atomic)
        let meetingA = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Atomic Claim During Verify Meeting",
            audioPath: duringVerifyURL.path
        )
        _ = await isolatedStore.save(meetingA)

        StagedFileRemoval.renameBehaviorForTesting = { url, _ in
            url.lastPathComponent == "concurrent-during-verify.caf" ? .simulateEXDEVForceDeferredUnlink : .normal
        }
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = { url in
            if url.lastPathComponent == "concurrent-during-verify.caf" {
                throw SimulatedAtomicClaimError.busy
            }
        }
        let deleteA = await appState.deleteMeetings([meetingA])
        XCTAssertFalse(deleteA)
        XCTAssertTrue(fm.fileExists(atPath: duringVerifyURL.path))

        // Now reconcile with a hook that simulates an external writer placing a replacement file
        // at `originalPath` DURING verification (right before unlink).
        let replacementDuringVerifyBytes = Data("CONCURRENT_REPLACEMENT_BYTES_DURING_VERIFY".utf8)
        let replacementWrittenFlag = LockedFlag()
        StagedFileRemoval.renameBehaviorForTesting = nil
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = { url in
            if url.lastPathComponent == "concurrent-during-verify.caf" {
                try replacementDuringVerifyBytes.write(to: url, options: .atomic)
                replacementWrittenFlag.set()
            }
        }

        let ownershipA = try await isolatedStore.fetchMeetingOwnershipSnapshotChecked(
            appSupportRoot: isolatedSupport
        )
        let reportA = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownershipA
        )
        XCTAssertTrue(replacementWrittenFlag.isSet)
        XCTAssertTrue(reportA.succeeded)
        XCTAssertEqual(reportA.finalizedStagingDirectories, 1)
        XCTAssertEqual(reportA.finalizedItems, 1)
        XCTAssertTrue(
            fm.fileExists(atPath: duringVerifyURL.path),
            "Replacement written at originalPath during verification MUST survive untouched"
        )
        XCTAssertEqual(
            try Data(contentsOf: duringVerifyURL),
            replacementDuringVerifyBytes,
            "Replacement file MUST retain its exact new bytes"
        )
        let claimLeftoversA = try fm.contentsOfDirectory(at: externalDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.verifyClaimPrefix) }
        XCTAssertEqual(claimLeftoversA, [], "No temporary verify-claim sibling files may be left behind")

        // (B) External writer replaces `originalPath` right BEFORE `renamex_np` claims it.
        //     Verification on `claimedPath` MUST detect identity mismatch and atomically restore
        //     `claimedPath` back to `originalPath` via `RENAME_EXCL`.
        let preClaimSwapURL = externalDir.appendingPathComponent("concurrent-pre-claim-swap.caf")
        try Data("ORIGINAL_DEFERRED_BYTES_B".utf8).write(to: preClaimSwapURL, options: .atomic)
        let meetingB = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Atomic Claim Pre-Claim Swap Meeting",
            audioPath: preClaimSwapURL.path
        )
        _ = await isolatedStore.save(meetingB)

        StagedFileRemoval.renameBehaviorForTesting = { url, _ in
            url.lastPathComponent == "concurrent-pre-claim-swap.caf" ? .simulateEXDEVForceDeferredUnlink : .normal
        }
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = { url in
            if url.lastPathComponent == "concurrent-pre-claim-swap.caf" {
                throw SimulatedAtomicClaimError.busy
            }
        }
        let deleteB = await appState.deleteMeetings([meetingB])
        XCTAssertFalse(deleteB)

        let preClaimReplacementBytes = Data("PRE_CLAIM_REPLACEMENT_BYTES_MUST_BE_RESTORED".utf8)
        let swappedBeforeClaimFlag = LockedFlag()
        StagedFileRemoval.renameBehaviorForTesting = nil
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = nil
        StagedFileRemoval.beforeClaimDeferredFileForTesting = { origURL, _ in
            if origURL.lastPathComponent == "concurrent-pre-claim-swap.caf" {
                try fm.removeItem(at: origURL)
                try preClaimReplacementBytes.write(to: origURL, options: .atomic)
                swappedBeforeClaimFlag.set()
            }
        }

        let ownershipB = try await isolatedStore.fetchMeetingOwnershipSnapshotChecked(
            appSupportRoot: isolatedSupport
        )
        let reportB = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownershipB
        )
        XCTAssertTrue(swappedBeforeClaimFlag.isSet)
        XCTAssertTrue(reportB.succeeded)
        XCTAssertEqual(reportB.retiredPreservedItems, 1)
        XCTAssertEqual(reportB.finalizedItems, 0)
        XCTAssertEqual(
            try Data(contentsOf: preClaimSwapURL),
            preClaimReplacementBytes,
            "Replacement claimed by renamex_np MUST be atomically restored to originalPath untouched"
        )
        let claimLeftoversB = try fm.contentsOfDirectory(at: externalDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.verifyClaimPrefix) }
        XCTAssertEqual(claimLeftoversB, [])

        // (C) Claim failure MUST leave cleanup pending and NEVER fall back to path-based unlink.
        let claimFailURL = externalDir.appendingPathComponent("claim-failure-pending.caf")
        let claimFailBytes = Data("ORIGINAL_DEFERRED_BYTES_C".utf8)
        try claimFailBytes.write(to: claimFailURL, options: .atomic)
        let meetingC = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Atomic Claim Failure Pending Meeting",
            audioPath: claimFailURL.path
        )
        _ = await isolatedStore.save(meetingC)

        StagedFileRemoval.renameBehaviorForTesting = { url, _ in
            url.lastPathComponent == "claim-failure-pending.caf" ? .simulateEXDEVForceDeferredUnlink : .normal
        }
        StagedFileRemoval.beforeClaimDeferredFileForTesting = { origURL, _ in
            if origURL.lastPathComponent == "claim-failure-pending.caf" {
                throw SimulatedAtomicClaimError.claimDenied
            }
        }
        let deleteC = await appState.deleteMeetings([meetingC])
        XCTAssertFalse(deleteC)
        XCTAssertEqual(
            try Data(contentsOf: claimFailURL),
            claimFailBytes,
            "Failed claim MUST NEVER fall back to path-based unlink"
        )

        let ownershipC = try await isolatedStore.fetchMeetingOwnershipSnapshotChecked(
            appSupportRoot: isolatedSupport
        )
        let reportCFail = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownershipC
        )
        XCTAssertFalse(reportCFail.succeeded)
        XCTAssertEqual(reportCFail.unresolvedCommittedManifestCount, 1)
        XCTAssertEqual(reportCFail.pendingItems, 1)
        XCTAssertTrue(fm.fileExists(atPath: claimFailURL.path))

        // Clear claim failure and verify retry cleanly unlinks the unchanged file.
        StagedFileRemoval.renameBehaviorForTesting = nil
        StagedFileRemoval.beforeClaimDeferredFileForTesting = nil
        let reportCRetry = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownershipC
        )
        XCTAssertTrue(reportCRetry.succeeded)
        XCTAssertEqual(reportCRetry.finalizedItems, 1)
        XCTAssertFalse(fm.fileExists(atPath: claimFailURL.path))

        await appState.memoryReconciler.shutdown()
    }

    /// Round 9 P1-2: Strict manifest-vs-journal ordering + journal `fileIdentity` defense in depth.
    /// (A) When reconciliation detects a replacement via a committed manifest and journal pruning
    ///     fails (even with a legacy journal entry lacking `fileIdentity`), the committed manifest
    ///     MUST remain intact on disk so a second launch still preserves the replacement file;
    ///     once journal pruning succeeds, both journal and manifest retire cleanly and the
    ///     replacement retains its exact bytes across all launches.
    /// (B) Newly recorded journal entries store `fileIdentity`, so even standalone journal recovery
    ///     with NO manifest preserves replacement files untouched.
    func testReconcileJournalPruneFailurePreservesManifestAndReplacementAcrossLaunches() async throws {
        let storeDir = tempRoot.appendingPathComponent("JournalOrderStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("JournalOrderSupport", isDirectory: true)
        let externalDir = tempRoot.appendingPathComponent("JournalOrderExternal", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            StagedFileRemoval.renameBehaviorForTesting = nil
            StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = nil
            PendingRefinedOverlayCleanupJournal.beforePruneForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        enum SimulatedJournalOrderError: Error { case busy, journalDiskFull }

        // (A) Legacy journal entry (fileIdentity == nil) + committed manifest with identity.
        let externalOverlayURL = externalDir.appendingPathComponent("superseded-overlay-r9.refined.md")
        try Data("ORIGINAL_OVERLAY_V1".utf8).write(to: externalOverlayURL, options: .atomic)

        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Journal Order Protection Meeting",
            refinedTranscriptPath: externalOverlayURL.path
        )
        _ = await isolatedStore.save(meeting)

        // Record a legacy journal entry without fileIdentity to specifically test strict ordering.
        try PendingRefinedOverlayCleanupJournal.record(
            meetingID: meeting.id,
            path: externalOverlayURL.path,
            captureIdentityIfAvailable: false,
            appSupportRoot: isolatedSupport
        )
        let seededEntries = try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport)
        XCTAssertEqual(seededEntries.count, 1)
        XCTAssertNil(seededEntries[0].fileIdentity)

        StagedFileRemoval.renameBehaviorForTesting = { url, _ in
            url.lastPathComponent == "superseded-overlay-r9.refined.md" ? .simulateEXDEVForceDeferredUnlink : .normal
        }
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = { url in
            if url.lastPathComponent == "superseded-overlay-r9.refined.md" {
                throw SimulatedJournalOrderError.busy
            }
        }
        let deleted = await appState.deleteMeetings([meeting])
        XCTAssertFalse(deleted)
        XCTAssertNil(isolatedStore.meetingEntry(id: meeting.id))

        // External writer replaces the overlay path with new user data.
        let replacementBytes = Data("USER_REPLACEMENT_OVERLAY_V2_MUST_SURVIVE_ALL_LAUNCHES".utf8)
        try fm.removeItem(at: externalOverlayURL)
        try replacementBytes.write(to: externalOverlayURL, options: .atomic)

        // Inject journal prune failure during Launch 1 and Launch 2.
        StagedFileRemoval.renameBehaviorForTesting = nil
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = nil
        PendingRefinedOverlayCleanupJournal.beforePruneForTesting = { _ in
            throw SimulatedJournalOrderError.journalDiskFull
        }

        let ownership = try await isolatedStore.fetchMeetingOwnershipSnapshotChecked(
            appSupportRoot: isolatedSupport
        )

        // Launch 1: prune fails -> committed manifest MUST survive intact & replacement untouched!
        let launch1Report = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownership
        )
        XCTAssertFalse(launch1Report.succeeded)
        XCTAssertTrue(launch1Report.hasUnresolvedPendingState)
        XCTAssertEqual(launch1Report.unresolvedCommittedManifestCount, 1)
        XCTAssertEqual(launch1Report.prunedJournalEntries, 0)
        XCTAssertEqual(
            try Data(contentsOf: externalOverlayURL),
            replacementBytes,
            "Launch 1 MUST preserve replacement file untouched when journal pruning fails"
        )
        let stagingDirsAfterLaunch1 = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(
            stagingDirsAfterLaunch1.count,
            1,
            "Committed manifest MUST stay intact on disk when journal pruning fails"
        )
        let journalAfterLaunch1 = try PendingRefinedOverlayCleanupJournal.readEntries(
            appSupportRoot: isolatedSupport
        )
        XCTAssertEqual(journalAfterLaunch1.count, 1)

        // Launch 2 (still failing prune): replacement MUST STILL survive and manifest stay intact!
        let launch2Report = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownership
        )
        XCTAssertFalse(launch2Report.succeeded)
        XCTAssertEqual(launch2Report.unresolvedCommittedManifestCount, 1)
        XCTAssertEqual(
            try Data(contentsOf: externalOverlayURL),
            replacementBytes,
            "Launch 2 MUST STILL preserve replacement file untouched"
        )
        let stagingDirsAfterLaunch2 = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirsAfterLaunch2.count, 1)

        // Launch 3 (clear journal prune failure): journal prunes FIRST, manifest retires cleanly,
        // and replacement file retains its exact new bytes!
        PendingRefinedOverlayCleanupJournal.beforePruneForTesting = nil
        let launch3Report = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownership
        )
        XCTAssertTrue(launch3Report.succeeded)
        XCTAssertEqual(launch3Report.finalizedStagingDirectories, 1)
        XCTAssertEqual(launch3Report.retiredPreservedItems, 1)
        XCTAssertEqual(launch3Report.prunedJournalEntries, 1)
        XCTAssertEqual(
            try Data(contentsOf: externalOverlayURL),
            replacementBytes,
            "Replacement file MUST retain its exact bytes after manifest and journal retire"
        )
        let stagingDirsAfterLaunch3 = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirsAfterLaunch3, [], "Committed manifest must be removed once journal pruning succeeds")
        let journalAfterLaunch3 = try PendingRefinedOverlayCleanupJournal.readEntries(
            appSupportRoot: isolatedSupport
        )
        XCTAssertEqual(journalAfterLaunch3, [], "Stale journal entry must be pruned cleanly")

        // (B) Defense in depth: standalone journal entry with captured `fileIdentity` and NO
        //     manifest MUST ALSO preserve a replacement file untouched!
        let standaloneURL = externalDir.appendingPathComponent("standalone-journal-r9.refined.md")
        try Data("STANDALONE_ORIGINAL_V1".utf8).write(to: standaloneURL, options: .atomic)
        let insertedStandalone = try PendingRefinedOverlayCleanupJournal.record(
            meetingID: UUID(),
            path: standaloneURL.path,
            appSupportRoot: isolatedSupport
        )
        XCTAssertTrue(insertedStandalone)
        let standaloneEntries = try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport)
        XCTAssertEqual(standaloneEntries.count, 1)
        XCTAssertNotNil(standaloneEntries[0].fileIdentity)
        XCTAssertEqual(standaloneEntries[0].fileIdentity?.fileSHA256.count, 64)

        let standaloneReplacement = Data("STANDALONE_REPLACEMENT_V2".utf8)
        try fm.removeItem(at: standaloneURL)
        try standaloneReplacement.write(to: standaloneURL, options: .atomic)

        let standaloneReport = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownership
        )
        XCTAssertTrue(standaloneReport.succeeded)
        XCTAssertEqual(standaloneReport.retiredPreservedItems, 1)
        XCTAssertEqual(standaloneReport.prunedJournalEntries, 1)
        XCTAssertEqual(
            try Data(contentsOf: standaloneURL),
            standaloneReplacement,
            "Standalone journal recovery with fileIdentity MUST preserve replacement untouched"
        )
        let journalAfterStandalone = try PendingRefinedOverlayCleanupJournal.readEntries(
            appSupportRoot: isolatedSupport
        )
        XCTAssertEqual(journalAfterStandalone, [])

        await appState.memoryReconciler.shutdown()
    }

    /// Round 9 P1-3: Normal deletion (`deleteMeetings`), retention purge (`purgeOldEntries`), and
    /// empty-meeting purge (`purgeEmptyMeetings`) MUST compute `survivingProtectedPaths` BEFORE
    /// staging files so deleting one meeting NEVER removes a shared recording (or other artifact)
    /// referenced by a surviving meeting row on the staging volume.
    func testDeletingOrPurgingMeetingPreservesSurvivingMeetingsSharedRecording() async throws {
        let storeDir = tempRoot.appendingPathComponent("SharedRecordingStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("SharedRecordingSupport", isDirectory: true)
        let recordingsDir = isolatedSupport.appendingPathComponent("recordings", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/07", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        // (A) `deleteMeetings`: Meeting A and Meeting B share `audioPath` on the staging volume.
        let sharedDeleteAudioRel = "recordings/shared-delete-recording.caf"
        let sharedDeleteAudioURL = isolatedSupport.appendingPathComponent(sharedDeleteAudioRel)
        let sharedDeleteAudioBytes = Data("SHARED_AUDIO_DELETE_MEETINGS_ORIGINAL_BYTES".utf8)
        try sharedDeleteAudioBytes.write(to: sharedDeleteAudioURL, options: .atomic)

        let mdARel = "archive/2026/06/07/10-00-00-meeting-a.md"
        let mdBRel = "archive/2026/06/07/10-30-00-meeting-b.md"
        try "# Meeting A".write(to: isolatedSupport.appendingPathComponent(mdARel), atomically: true, encoding: .utf8)
        try "# Meeting B".write(to: isolatedSupport.appendingPathComponent(mdBRel), atomically: true, encoding: .utf8)

        let meetingA = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Shared Recording Meeting A",
            durationSeconds: 600,
            wordCount: 80,
            markdownPath: mdARel,
            audioPath: sharedDeleteAudioRel
        )
        let meetingB = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Shared Recording Meeting B",
            durationSeconds: 600,
            wordCount: 95,
            markdownPath: mdBRel,
            audioPath: sharedDeleteAudioRel
        )
        _ = await isolatedStore.save(meetingA)
        _ = await isolatedStore.save(meetingB)

        let deletedA = await appState.deleteMeetings([meetingA])
        XCTAssertTrue(deletedA)
        XCTAssertNil(isolatedStore.meetingEntry(id: meetingA.id))
        XCTAssertFalse(fm.fileExists(atPath: isolatedSupport.appendingPathComponent(mdARel).path))

        let survivingB = try XCTUnwrap(isolatedStore.meetingEntry(id: meetingB.id))
        let survivingBAudioPath = try XCTUnwrap(survivingB.audioPath)
        let survivingBAudioURL = ArchiveWriter.resolveAppSupportPath(survivingBAudioPath, appSupportRoot: isolatedSupport)
        XCTAssertTrue(
            fm.fileExists(atPath: survivingBAudioURL.path),
            "Shared recording MUST survive when deleting Meeting A while Meeting B still references it"
        )
        XCTAssertEqual(
            try Data(contentsOf: survivingBAudioURL),
            sharedDeleteAudioBytes,
            "Shared recording MUST remain readable through surviving Meeting B with exact original bytes"
        )

        // Deleting Meeting B (the last owner) MUST now cleanly remove the recording.
        let deletedB = await appState.deleteMeetings([meetingB])
        XCTAssertTrue(deletedB)
        XCTAssertNil(isolatedStore.meetingEntry(id: meetingB.id))
        XCTAssertFalse(fm.fileExists(atPath: sharedDeleteAudioURL.path))

        // (B) `purgeOldEntries`: Expired Meeting C shares `audioPath` with recent surviving Meeting D.
        let sharedPurgeAudioRel = "recordings/shared-purge-recording.caf"
        let sharedPurgeAudioURL = isolatedSupport.appendingPathComponent(sharedPurgeAudioRel)
        let sharedPurgeAudioBytes = Data("SHARED_AUDIO_PURGE_OLD_ENTRIES_ORIGINAL_BYTES".utf8)
        try sharedPurgeAudioBytes.write(to: sharedPurgeAudioURL, options: .atomic)

        let mdCRel = "archive/2026/06/07/11-00-00-expired-c.md"
        let mdDRel = "archive/2026/06/07/11-30-00-recent-d.md"
        try "# Expired C".write(to: isolatedSupport.appendingPathComponent(mdCRel), atomically: true, encoding: .utf8)
        try "# Recent D".write(to: isolatedSupport.appendingPathComponent(mdDRel), atomically: true, encoding: .utf8)

        let expiredDate = Date().addingTimeInterval(-60 * 24 * 60 * 60)
        let expiredMeetingC = MeetingEntry(
            id: UUID(),
            startedAt: expiredDate,
            endedAt: expiredDate.addingTimeInterval(600),
            customTitle: "Expired Shared Recording C",
            durationSeconds: 600,
            wordCount: 50,
            markdownPath: mdCRel,
            audioPath: sharedPurgeAudioRel
        )
        let survivingMeetingD = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Surviving Shared Recording D",
            durationSeconds: 600,
            wordCount: 75,
            markdownPath: mdDRel,
            audioPath: sharedPurgeAudioRel
        )
        _ = await isolatedStore.save(expiredMeetingC)
        _ = await isolatedStore.save(survivingMeetingD)

        let purgedOld = await isolatedStore.purgeOldEntries(olderThan: 30)
        XCTAssertTrue(purgedOld)
        XCTAssertNil(isolatedStore.meetingEntry(id: expiredMeetingC.id))
        XCTAssertFalse(fm.fileExists(atPath: isolatedSupport.appendingPathComponent(mdCRel).path))

        let survivingD = try XCTUnwrap(isolatedStore.meetingEntry(id: survivingMeetingD.id))
        let survivingDAudioURL = ArchiveWriter.resolveAppSupportPath(
            try XCTUnwrap(survivingD.audioPath),
            appSupportRoot: isolatedSupport
        )
        XCTAssertTrue(
            fm.fileExists(atPath: survivingDAudioURL.path),
            "Shared recording MUST survive purgeOldEntries while recent Meeting D still references it"
        )
        XCTAssertEqual(
            try Data(contentsOf: survivingDAudioURL),
            sharedPurgeAudioBytes,
            "Shared recording MUST remain readable through surviving Meeting D with exact original bytes"
        )

        // (C) `purgeEmptyMeetings`: Empty Meeting E shares `audioPath` with non-empty Meeting F.
        let sharedEmptyAudioRel = "recordings/shared-empty-purge-recording.caf"
        let sharedEmptyAudioURL = isolatedSupport.appendingPathComponent(sharedEmptyAudioRel)
        let sharedEmptyAudioBytes = Data("SHARED_AUDIO_PURGE_EMPTY_ORIGINAL_BYTES".utf8)
        try sharedEmptyAudioBytes.write(to: sharedEmptyAudioURL, options: .atomic)

        let emptyMeetingE = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date(),
            customTitle: "Empty Shared Recording E",
            durationSeconds: 0,
            wordCount: 0,
            audioPath: sharedEmptyAudioRel
        )
        let survivingMeetingF = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Non-Empty Shared Recording F",
            durationSeconds: 300,
            wordCount: 40,
            audioPath: sharedEmptyAudioRel
        )
        _ = await isolatedStore.save(emptyMeetingE)
        _ = await isolatedStore.save(survivingMeetingF)

        let purgedEmptyIDs = await isolatedStore.purgeEmptyMeetings()
        XCTAssertEqual(purgedEmptyIDs, [emptyMeetingE.id])
        XCTAssertNil(isolatedStore.meetingEntry(id: emptyMeetingE.id))
        let survivingF = try XCTUnwrap(isolatedStore.meetingEntry(id: survivingMeetingF.id))
        let survivingFAudioURL = ArchiveWriter.resolveAppSupportPath(
            try XCTUnwrap(survivingF.audioPath),
            appSupportRoot: isolatedSupport
        )
        XCTAssertEqual(
            try Data(contentsOf: survivingFAudioURL),
            sharedEmptyAudioBytes,
            "Shared recording MUST survive purgeEmptyMeetings while non-empty Meeting F still references it"
        )

        await appState.memoryReconciler.shutdown()
    }

    /// Round 10 P1-1: Crash immediately AFTER `renamex_np(originalPath, claimedPath, RENAME_EXCL)`
    /// MUST NOT strand the claimed file or hide a replacement. `claimedPath` is durably persisted
    /// BEFORE `renamex_np`, so next launch recovery:
    /// (A) unlinks `claimedPath` cleanly with zero stranded files when identity matches;
    /// (B) restores `claimedPath` back to `originalPath` with exact replacement bytes and retires
    ///     the manifest cleanly when `claimedPath` was a pre-claim replacement;
    /// (C) recovers standalone fingerprinted journal entries with persisted `claimedPath` identically.
    func testCrashImmediatelyAfterAtomicClaimRecoversBothMatchingAndReplacementFiles() async throws {
        let storeDir = tempRoot.appendingPathComponent("CrashAfterClaimStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("CrashAfterClaimSupport", isDirectory: true)
        let externalDir = tempRoot.appendingPathComponent("CrashAfterClaimExternal", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            StagedFileRemoval.renameBehaviorForTesting = nil
            StagedFileRemoval.beforeClaimDeferredFileForTesting = nil
            StagedFileRemoval.afterClaimDeferredFileForTesting = nil
            StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        enum SimulatedPostClaimCrash: Error { case processKilledAfterRename }

        // (A) Matching file: interrupt immediately AFTER `renamex_np(originalPath, claimedPath, RENAME_EXCL)`.
        let matchOriginalURL = externalDir.appendingPathComponent("crash-after-claim-match.caf")
        try Data("ORIGINAL_MATCHING_BYTES_FOR_POST_CLAIM_CRASH".utf8).write(to: matchOriginalURL, options: .atomic)
        let meetingA = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Crash After Claim Match Meeting",
            audioPath: matchOriginalURL.path
        )
        _ = await isolatedStore.save(meetingA)

        StagedFileRemoval.renameBehaviorForTesting = { url, _ in
            url.lastPathComponent == "crash-after-claim-match.caf" ? .simulateEXDEVForceDeferredUnlink : .normal
        }
        StagedFileRemoval.afterClaimDeferredFileForTesting = { origURL, _ in
            if origURL.lastPathComponent == "crash-after-claim-match.caf" {
                throw SimulatedPostClaimCrash.processKilledAfterRename
            }
        }
        let deleteA = await appState.deleteMeetings([meetingA])
        XCTAssertFalse(deleteA, "Simulated crash after atomic claim must leave finalize incomplete")
        XCTAssertFalse(
            fm.fileExists(atPath: matchOriginalURL.path),
            "originalPath must already be moved to claimedPath after renamex_np"
        )

        let stagingDirsA = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirsA.count, 1)
        let manifestA = try JSONDecoder().decode(
            StagedRemovalManifest.self,
            from: Data(contentsOf: try XCTUnwrap(stagingDirsA.first).appendingPathComponent(StagedFileRemoval.manifestFileName))
        )
        let persistedClaimPathA = try XCTUnwrap(
            manifestA.items.first?.claimedPath,
            "claimedPath MUST be durably persisted in manifest.json before renamex_np"
        )
        XCTAssertTrue(
            fm.fileExists(atPath: persistedClaimPathA),
            "Claimed matching file must exist at persisted claimedPath prior to recovery"
        )

        // Next launch: clear crash hook and reconcile -> MUST unlink claimedPath cleanly!
        StagedFileRemoval.renameBehaviorForTesting = nil
        StagedFileRemoval.afterClaimDeferredFileForTesting = nil
        let ownershipA = try await isolatedStore.fetchMeetingOwnershipSnapshotChecked(
            appSupportRoot: isolatedSupport
        )
        let reportA = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownershipA
        )
        XCTAssertTrue(reportA.succeeded)
        XCTAssertEqual(reportA.finalizedStagingDirectories, 1)
        XCTAssertEqual(reportA.finalizedItems, 1)
        XCTAssertFalse(fm.fileExists(atPath: matchOriginalURL.path))
        XCTAssertFalse(
            fm.fileExists(atPath: persistedClaimPathA),
            "Recovery MUST unlink claimedPath when identity matches"
        )
        let leftoversA = try fm.contentsOfDirectory(at: externalDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.verifyClaimPrefix) }
        XCTAssertEqual(leftoversA, [], "Zero stranded verify-claim files may remain after recovery")

        // (B) Pre-claim replacement file: external writer replaces `originalPath` right before
        //     `renamex_np`, and process crashes immediately AFTER `renamex_np`!
        let replaceOriginalURL = externalDir.appendingPathComponent("crash-after-claim-replace.caf")
        try Data("ORIGINAL_BYTES_TO_BE_REPLACED_PRE_CLAIM".utf8).write(to: replaceOriginalURL, options: .atomic)
        let meetingB = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Crash After Claim Replacement Meeting",
            audioPath: replaceOriginalURL.path
        )
        _ = await isolatedStore.save(meetingB)

        let replacementBytesB = Data("PRE_CLAIM_REPLACEMENT_MUST_BE_RESTORED_ON_NEXT_LAUNCH".utf8)
        StagedFileRemoval.renameBehaviorForTesting = { url, _ in
            url.lastPathComponent == "crash-after-claim-replace.caf" ? .simulateEXDEVForceDeferredUnlink : .normal
        }
        StagedFileRemoval.beforeClaimDeferredFileForTesting = { origURL, _ in
            if origURL.lastPathComponent == "crash-after-claim-replace.caf" {
                try fm.removeItem(at: origURL)
                try replacementBytesB.write(to: origURL, options: .atomic)
            }
        }
        StagedFileRemoval.afterClaimDeferredFileForTesting = { origURL, _ in
            if origURL.lastPathComponent == "crash-after-claim-replace.caf" {
                throw SimulatedPostClaimCrash.processKilledAfterRename
            }
        }
        let deleteB = await appState.deleteMeetings([meetingB])
        XCTAssertFalse(deleteB)
        XCTAssertFalse(
            fm.fileExists(atPath: replaceOriginalURL.path),
            "Replacement file is temporarily hidden at claimedPath immediately after simulated crash"
        )

        let stagingDirsB = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirsB.count, 1)
        let manifestB = try JSONDecoder().decode(
            StagedRemovalManifest.self,
            from: Data(contentsOf: try XCTUnwrap(stagingDirsB.first).appendingPathComponent(StagedFileRemoval.manifestFileName))
        )
        let persistedClaimPathB = try XCTUnwrap(manifestB.items.first?.claimedPath)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: persistedClaimPathB)), replacementBytesB)

        // Next launch: clear crash hooks and reconcile -> MUST restore claimedPath back to
        // originalPath with exact replacement bytes and retire manifest cleanly!
        StagedFileRemoval.renameBehaviorForTesting = nil
        StagedFileRemoval.beforeClaimDeferredFileForTesting = nil
        StagedFileRemoval.afterClaimDeferredFileForTesting = nil
        let ownershipB = try await isolatedStore.fetchMeetingOwnershipSnapshotChecked(
            appSupportRoot: isolatedSupport
        )
        let reportB = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownershipB
        )
        XCTAssertTrue(reportB.succeeded)
        XCTAssertEqual(reportB.finalizedStagingDirectories, 1)
        XCTAssertEqual(reportB.retiredPreservedItems, 1)
        XCTAssertEqual(reportB.finalizedItems, 0)
        XCTAssertTrue(
            fm.fileExists(atPath: replaceOriginalURL.path),
            "Recovery MUST restore claimed replacement back to originalPath"
        )
        XCTAssertEqual(
            try Data(contentsOf: replaceOriginalURL),
            replacementBytesB,
            "Restored replacement MUST have exact replacement bytes"
        )
        XCTAssertFalse(fm.fileExists(atPath: persistedClaimPathB))
        let leftoversB = try fm.contentsOfDirectory(at: externalDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.verifyClaimPrefix) }
        XCTAssertEqual(leftoversB, [])
        let stagingDirsAfterB = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirsAfterB, [])

        // (C) Standalone journal entry crash immediately after `renamex_np` (replacement case).
        let journalReplaceURL = externalDir.appendingPathComponent("journal-crash-after-claim.refined.md")
        try Data("JOURNAL_ORIGINAL_V1".utf8).write(to: journalReplaceURL, options: .atomic)
        try PendingRefinedOverlayCleanupJournal.record(
            meetingID: UUID(),
            path: journalReplaceURL.path,
            appSupportRoot: isolatedSupport
        )
        let journalReplacementBytes = Data("JOURNAL_PRE_CLAIM_REPLACEMENT_V2".utf8)
        StagedFileRemoval.beforeClaimDeferredFileForTesting = { origURL, _ in
            if origURL.lastPathComponent == "journal-crash-after-claim.refined.md" {
                try fm.removeItem(at: origURL)
                try journalReplacementBytes.write(to: origURL, options: .atomic)
            }
        }
        StagedFileRemoval.afterClaimDeferredFileForTesting = { origURL, _ in
            if origURL.lastPathComponent == "journal-crash-after-claim.refined.md" {
                throw SimulatedPostClaimCrash.processKilledAfterRename
            }
        }
        let journalCrashReport = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownershipB
        )
        XCTAssertFalse(journalCrashReport.succeeded)
        let journalEntriesMidCrash = try PendingRefinedOverlayCleanupJournal.readEntries(
            appSupportRoot: isolatedSupport
        )
        XCTAssertEqual(journalEntriesMidCrash.count, 1)
        let persistedJournalClaim = try XCTUnwrap(journalEntriesMidCrash.first?.claimedPath)
        XCTAssertTrue(fm.fileExists(atPath: persistedJournalClaim))
        XCTAssertFalse(fm.fileExists(atPath: journalReplaceURL.path))

        StagedFileRemoval.beforeClaimDeferredFileForTesting = nil
        StagedFileRemoval.afterClaimDeferredFileForTesting = nil
        let journalRecoveryReport = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: ownershipB
        )
        XCTAssertTrue(journalRecoveryReport.succeeded)
        XCTAssertEqual(journalRecoveryReport.retiredPreservedItems, 1)
        XCTAssertEqual(journalRecoveryReport.prunedJournalEntries, 1)
        XCTAssertEqual(try Data(contentsOf: journalReplaceURL), journalReplacementBytes)
        XCTAssertFalse(fm.fileExists(atPath: persistedJournalClaim))
        XCTAssertEqual(
            try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport),
            []
        )

        await appState.memoryReconciler.shutdown()
    }

    /// Round 10 P1-2: Normal deletion (`deleteMeetings`) and retention purge (`purgeOldEntries`)
    /// MUST preserve journal `fileIdentity` for superseded external overlays so a user replacement
    /// at that exact path survives untouched while the meeting is deleted and the stale journal
    /// entry is pruned. Also verifies that rolling back a DB commit restores a verified-matching
    /// journaled overlay back to its original path intact.
    func testNormalDeletionAndPurgePreserveJournalFileIdentityAndUserReplacements() async throws {
        let storeDir = tempRoot.appendingPathComponent("JournalIdentityDeleteStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("JournalIdentityDeleteSupport", isDirectory: true)
        let externalDir = tempRoot.appendingPathComponent("JournalIdentityDeleteExternal", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/08", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            isolatedStore.preSaveHookForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        // (A) `deleteMeetings`: meeting with a fingerprinted journal entry for a superseded
        //     external overlay whose path is then replaced by the user with new bytes.
        let deleteExternalURL = externalDir.appendingPathComponent("superseded-delete-overlay.refined.md")
        try Data("OLD_SUPERSEDED_OVERLAY_V1".utf8).write(to: deleteExternalURL, options: .atomic)
        let mdARel = "archive/2026/06/08/09-00-00-delete-test.md"
        try "# Meeting A".write(to: isolatedSupport.appendingPathComponent(mdARel), atomically: true, encoding: .utf8)

        let meetingA = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Delete With Replaced Journal Overlay",
            durationSeconds: 300,
            wordCount: 40,
            markdownPath: mdARel
        )
        _ = await isolatedStore.save(meetingA)

        let recordedA = try PendingRefinedOverlayCleanupJournal.record(
            meetingID: meetingA.id,
            path: deleteExternalURL.path,
            appSupportRoot: isolatedSupport
        )
        XCTAssertTrue(recordedA)

        let replacementBytesA = Data("USER_REPLACEMENT_FILE_MUST_SURVIVE_DELETE_MEETINGS".utf8)
        try fm.removeItem(at: deleteExternalURL)
        try replacementBytesA.write(to: deleteExternalURL, options: .atomic)

        let deletedA = await appState.deleteMeetings([meetingA])
        XCTAssertTrue(deletedA)
        XCTAssertNil(isolatedStore.meetingEntry(id: meetingA.id))
        XCTAssertFalse(fm.fileExists(atPath: isolatedSupport.appendingPathComponent(mdARel).path))
        XCTAssertTrue(
            fm.fileExists(atPath: deleteExternalURL.path),
            "Replacement file at superseded journaled path MUST survive normal deleteMeetings"
        )
        XCTAssertEqual(
            try Data(contentsOf: deleteExternalURL),
            replacementBytesA,
            "Replacement file MUST keep its exact bytes after deleteMeetings"
        )
        XCTAssertEqual(
            try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport),
            [],
            "Stale journal entry MUST be pruned after deleteMeetings commits"
        )

        // (B) `purgeOldEntries`: expired meeting with a fingerprinted journal entry whose path
        //     is replaced with new bytes.
        let purgeExternalURL = externalDir.appendingPathComponent("superseded-purge-overlay.refined.md")
        try Data("OLD_SUPERSEDED_PURGE_V1".utf8).write(to: purgeExternalURL, options: .atomic)
        let mdBRel = "archive/2026/06/08/10-00-00-purge-test.md"
        try "# Expired Meeting B".write(to: isolatedSupport.appendingPathComponent(mdBRel), atomically: true, encoding: .utf8)

        let expiredDate = Date().addingTimeInterval(-60 * 24 * 60 * 60)
        let meetingB = MeetingEntry(
            id: UUID(),
            startedAt: expiredDate,
            endedAt: expiredDate.addingTimeInterval(300),
            customTitle: "Purge With Replaced Journal Overlay",
            durationSeconds: 300,
            wordCount: 45,
            markdownPath: mdBRel
        )
        _ = await isolatedStore.save(meetingB)

        let recordedB = try PendingRefinedOverlayCleanupJournal.record(
            meetingID: meetingB.id,
            path: purgeExternalURL.path,
            appSupportRoot: isolatedSupport
        )
        XCTAssertTrue(recordedB)

        let replacementBytesB = Data("USER_REPLACEMENT_FILE_MUST_SURVIVE_PURGE_OLD_ENTRIES".utf8)
        try fm.removeItem(at: purgeExternalURL)
        try replacementBytesB.write(to: purgeExternalURL, options: .atomic)

        let purged = await isolatedStore.purgeOldEntries(olderThan: 30)
        XCTAssertTrue(purged)
        XCTAssertNil(isolatedStore.meetingEntry(id: meetingB.id))
        XCTAssertFalse(fm.fileExists(atPath: isolatedSupport.appendingPathComponent(mdBRel).path))
        XCTAssertTrue(
            fm.fileExists(atPath: purgeExternalURL.path),
            "Replacement file at superseded journaled path MUST survive purgeOldEntries"
        )
        XCTAssertEqual(try Data(contentsOf: purgeExternalURL), replacementBytesB)
        XCTAssertEqual(
            try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport),
            []
        )

        // (C) DB rollback safety: when a journaled overlay STILL matches `fileIdentity` and DB
        //     commit fails, rollback MUST restore the verified journaled file back to `originalPath`.
        let rollbackOverlayURL = externalDir.appendingPathComponent("matching-rollback-overlay.refined.md")
        let rollbackOverlayBytes = Data("VERIFIED_MATCHING_OVERLAY_MUST_RESTORE_ON_ROLLBACK".utf8)
        try rollbackOverlayBytes.write(to: rollbackOverlayURL, options: .atomic)

        let meetingC = MeetingEntry(
            id: UUID(),
            startedAt: expiredDate,
            endedAt: expiredDate.addingTimeInterval(300),
            customTitle: "Rollback Matching Journal Overlay",
            durationSeconds: 300,
            wordCount: 30
        )
        _ = await isolatedStore.save(meetingC)
        try PendingRefinedOverlayCleanupJournal.record(
            meetingID: meetingC.id,
            path: rollbackOverlayURL.path,
            appSupportRoot: isolatedSupport
        )

        enum SimulatedSaveFailure: Error { case diskFull }
        isolatedStore.preSaveHookForTesting = { operation in
            if operation == "purge_old_entries_save" {
                throw SimulatedSaveFailure.diskFull
            }
        }
        let failedPurge = await isolatedStore.purgeOldEntries(olderThan: 30)
        XCTAssertFalse(failedPurge)
        XCTAssertNotNil(isolatedStore.meetingEntry(id: meetingC.id))
        XCTAssertTrue(
            fm.fileExists(atPath: rollbackOverlayURL.path),
            "Verified-matching journaled overlay MUST be restored on DB rollback"
        )
        XCTAssertEqual(try Data(contentsOf: rollbackOverlayURL), rollbackOverlayBytes)
        XCTAssertEqual(
            try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport).count,
            1
        )

        // Now allow purge to succeed and verify the unmodified matching journaled file IS removed.
        isolatedStore.preSaveHookForTesting = nil
        let succeededPurge = await isolatedStore.purgeOldEntries(olderThan: 30)
        XCTAssertTrue(succeededPurge)
        XCTAssertNil(isolatedStore.meetingEntry(id: meetingC.id))
        XCTAssertFalse(fm.fileExists(atPath: rollbackOverlayURL.path))
        XCTAssertEqual(
            try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport),
            []
        )

        await appState.memoryReconciler.shutdown()
    }

    /// Round 10 P1-3: Missing `fileIdentity` MUST NEVER authorize path-only deletion:
    /// (A) `PendingRefinedOverlayCleanupJournal.record` on an already-absent (`ENOENT`) path returns
    ///     `false` without writing any journal entry, so a brand-new file created later at that path
    ///     survives reconciliation untouched;
    /// (B) a legacy on-disk journal JSON entry with `fileIdentity: null` while an occupant exists
    ///     at that path MUST NOT unlink the occupant — reconciliation preserves its exact bytes and
    ///     retires the unverified legacy entry cleanly;
    /// (C) attempting to record an unreadable file throws instead of writing `fileIdentity == nil`.
    func testMissingFileIdentityNeverAuthorizesPathOnlyDeletion() async throws {
        let isolatedSupport = tempRoot.appendingPathComponent("MissingIdentitySupport", isDirectory: true)
        let externalDir = tempRoot.appendingPathComponent("MissingIdentityExternal", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDir, withIntermediateDirectories: true)

        // (A) Record an already-absent path -> NO journal entry written -> new file later survives!
        let absentThenCreatedURL = externalDir.appendingPathComponent("absent-then-new.refined.md")
        XCTAssertFalse(fm.fileExists(atPath: absentThenCreatedURL.path))

        let insertedAbsent = try PendingRefinedOverlayCleanupJournal.record(
            meetingID: UUID(),
            path: absentThenCreatedURL.path,
            appSupportRoot: isolatedSupport
        )
        XCTAssertFalse(
            insertedAbsent,
            "Recording an already-absent path must return false without writing a journal entry"
        )
        XCTAssertEqual(
            try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport),
            []
        )

        let brandNewBytes = Data("BRAND_NEW_USER_FILE_CREATED_AT_PREVIOUSLY_ABSENT_PATH".utf8)
        try brandNewBytes.write(to: absentThenCreatedURL, options: .atomic)

        let reportA = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportA.succeeded)
        XCTAssertTrue(fm.fileExists(atPath: absentThenCreatedURL.path))
        XCTAssertEqual(try Data(contentsOf: absentThenCreatedURL), brandNewBytes)

        // (B) Legacy on-disk journal JSON with `fileIdentity: null` while an occupant exists.
        let legacyOccupantURL = externalDir.appendingPathComponent("legacy-null-identity.refined.md")
        let legacyOccupantBytes = Data("UNVERIFIED_OCCUPANT_MUST_SURVIVE_LEGACY_NULL_IDENTITY".utf8)
        try legacyOccupantBytes.write(to: legacyOccupantURL, options: .atomic)

        let legacyMeetingID = UUID()
        let legacyJSON: [String: Any] = [
            "version": 1,
            "entries": [
                [
                    "meetingID": legacyMeetingID.uuidString,
                    "path": legacyOccupantURL.path,
                    "fileIdentity": NSNull()
                ]
            ]
        ]
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON, options: [.sortedKeys])
        let journalURL = MeetingArtifactCoordinator.pendingCleanupJournalURL(appSupportRoot: isolatedSupport)
        try legacyData.write(to: journalURL, options: .atomic)

        let seededLegacyEntries = try PendingRefinedOverlayCleanupJournal.readEntries(
            appSupportRoot: isolatedSupport
        )
        XCTAssertEqual(seededLegacyEntries.count, 1)
        XCTAssertNil(seededLegacyEntries[0].fileIdentity)

        let reportB = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportB.succeeded)
        XCTAssertEqual(reportB.retiredPreservedItems, 1)
        XCTAssertEqual(reportB.prunedJournalEntries, 1)
        XCTAssertTrue(
            fm.fileExists(atPath: legacyOccupantURL.path),
            "Legacy journal entry with fileIdentity == nil MUST NOT unlink an occupant on disk"
        )
        XCTAssertEqual(
            try Data(contentsOf: legacyOccupantURL),
            legacyOccupantBytes,
            "Occupant MUST retain its exact bytes when legacy journal entry lacks fileIdentity"
        )
        XCTAssertEqual(
            try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport),
            []
        )

        // (C) Unreadable file must throw instead of writing a `fileIdentity == nil` entry.
        let unreadableURL = externalDir.appendingPathComponent("unreadable-overlay.refined.md")
        try Data("UNREADABLE".utf8).write(to: unreadableURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableURL.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadableURL.path) }

        if geteuid() != 0 {
            XCTAssertThrowsError(
                try PendingRefinedOverlayCleanupJournal.record(
                    meetingID: UUID(),
                    path: unreadableURL.path,
                    appSupportRoot: isolatedSupport
                ),
                "Capturing identity on an unreadable file must throw instead of writing fileIdentity == nil"
            )
            XCTAssertEqual(
                try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport),
                []
            )
        }
    }

    /// Round 10 P1-4: On macOS case-insensitive APFS/HFS+, two meeting rows referencing
    /// `Shared.m4a` and `shared.m4a` point to the exact same underlying file. Deleting Meeting A
    /// MUST protect the shared recording via `ProtectedFileSet` (canonical path + `(st_dev, st_ino)`)
    /// so Meeting B's recording survives with exact original bytes and remains readable.
    func testDeletingMeetingProtectsCaseVariantSharedRecordingOnCaseInsensitiveVolume() async throws {
        let storeDir = tempRoot.appendingPathComponent("CaseVariantSharedStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("CaseVariantSharedSupport", isDirectory: true)
        let recordingsDir = isolatedSupport.appendingPathComponent("recordings", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/09", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let supportsCaseSensitive = (try? isolatedSupport
            .resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames) ?? false
        try XCTSkipIf(
            supportsCaseSensitive,
            "Volume is case-sensitive; case-variant alias test requires a case-insensitive APFS/HFS+ volume"
        )

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        let upperRel = "recordings/Shared.m4a"
        let lowerRel = "recordings/shared.m4a"
        let sharedFileURL = isolatedSupport.appendingPathComponent(upperRel)
        let sharedBytes = Data("CASE_INSENSITIVE_SHARED_RECORDING_ORIGINAL_BYTES".utf8)
        try sharedBytes.write(to: sharedFileURL, options: .atomic)

        // Sanity-check that both case variants resolve to the same underlying file on disk.
        let lowerURL = isolatedSupport.appendingPathComponent(lowerRel)
        XCTAssertEqual(try Data(contentsOf: lowerURL), sharedBytes)

        let mdARel = "archive/2026/06/09/10-00-00-case-a.md"
        let mdBRel = "archive/2026/06/09/10-30-00-case-b.md"
        try "# Case A".write(to: isolatedSupport.appendingPathComponent(mdARel), atomically: true, encoding: .utf8)
        try "# Case B".write(to: isolatedSupport.appendingPathComponent(mdBRel), atomically: true, encoding: .utf8)

        let meetingA = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Case Variant Meeting A",
            durationSeconds: 600,
            wordCount: 50,
            markdownPath: mdARel,
            audioPath: upperRel
        )
        let meetingB = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(600),
            customTitle: "Case Variant Meeting B",
            durationSeconds: 600,
            wordCount: 60,
            markdownPath: mdBRel,
            audioPath: lowerRel
        )
        _ = await isolatedStore.save(meetingA)
        _ = await isolatedStore.save(meetingB)

        let deletedA = await appState.deleteMeetings([meetingA])
        XCTAssertTrue(deletedA)
        XCTAssertNil(isolatedStore.meetingEntry(id: meetingA.id))
        XCTAssertFalse(fm.fileExists(atPath: isolatedSupport.appendingPathComponent(mdARel).path))

        let survivingB = try XCTUnwrap(isolatedStore.meetingEntry(id: meetingB.id))
        let survivingBAudioURL = ArchiveWriter.resolveAppSupportPath(
            try XCTUnwrap(survivingB.audioPath),
            appSupportRoot: isolatedSupport
        )
        XCTAssertTrue(
            fm.fileExists(atPath: survivingBAudioURL.path),
            "Meeting B's shared recording MUST survive deleting Meeting A despite Shared.m4a vs shared.m4a case difference"
        )
        XCTAssertEqual(
            try Data(contentsOf: survivingBAudioURL),
            sharedBytes,
            "Meeting B's shared recording MUST retain exact original bytes and remain readable"
        )

        // Deleting Meeting B (now the sole remaining owner) MUST cleanly remove the recording.
        let deletedB = await appState.deleteMeetings([meetingB])
        XCTAssertTrue(deletedB)
        XCTAssertNil(isolatedStore.meetingEntry(id: meetingB.id))
        XCTAssertFalse(fm.fileExists(atPath: sharedFileURL.path))

        await appState.memoryReconciler.shutdown()
    }

    /// Round 11 P1-1: On a case-insensitive volume, a journal entry naming `MEETING.refined.md`
    /// while directory enumeration discovers exact-stem `meeting.refined.md` MUST STILL route
    /// `meeting.refined.md` through fingerprinted journal verification (and nil-identity protection)
    /// during both `revertMeetingToOriginalTranscript` and `deleteMeetings` so user replacement
    /// bytes at `meeting.refined.md` survive untouched.
    func testCaseVariantJournalAliasRoutesThroughVerificationOnRevertAndDelete() async throws {
        let storeDir = tempRoot.appendingPathComponent("CaseVariantJournalStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("CaseVariantJournalSupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/10", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let supportsCaseSensitive = (try? isolatedSupport
            .resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames) ?? false
        try XCTSkipIf(
            supportsCaseSensitive,
            "Volume is case-sensitive; case-variant alias test requires a case-insensitive APFS/HFS+ volume"
        )

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        // (A) `revertMeetingToOriginalTranscript`: superseded exact-stem overlay `meeting.refined.md`
        //     with a differently cased journal path `MEETING.refined.md`, overwritten with user
        //     replacement bytes before revert.
        let revertMDRel = "archive/2026/06/10/meeting.md"
        let revertOrigRel = "archive/2026/06/10/meeting.original.md"
        let revertActiveRefinedRel = "archive/2026/06/10/meeting-v2.refined.md"
        let revertSupersededLowerRel = "archive/2026/06/10/meeting.refined.md"
        let revertSupersededUpperRel = "archive/2026/06/10/MEETING.refined.md"

        let revertSupersededURL = isolatedSupport.appendingPathComponent(revertSupersededLowerRel)
        let revertActiveRefinedURL = isolatedSupport.appendingPathComponent(revertActiveRefinedRel)
        try "# Meeting".write(to: isolatedSupport.appendingPathComponent(revertMDRel), atomically: true, encoding: .utf8)
        try "# Original".write(to: isolatedSupport.appendingPathComponent(revertOrigRel), atomically: true, encoding: .utf8)
        try "# Active Refined V2".write(to: revertActiveRefinedURL, atomically: true, encoding: .utf8)
        try Data("OLD_SUPERSEDED_EXACT_STEM_V1".utf8).write(to: revertSupersededURL, options: .atomic)

        let revertMeeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Revert Case Variant Journal Meeting",
            durationSeconds: 300,
            wordCount: 40,
            markdownPath: revertMDRel,
            originalTranscriptPath: revertOrigRel,
            refinedTranscriptPath: revertActiveRefinedRel
        )
        _ = await isolatedStore.save(revertMeeting)

        let recordedRevert = try PendingRefinedOverlayCleanupJournal.record(
            meetingID: revertMeeting.id,
            path: revertSupersededUpperRel,
            appSupportRoot: isolatedSupport
        )
        XCTAssertTrue(recordedRevert)

        // User overwrites `meeting.refined.md` with replacement bytes.
        let revertReplacementBytes = Data("USER_REPLACEMENT_MUST_SURVIVE_CASE_VARIANT_REVERT".utf8)
        try fm.removeItem(at: revertSupersededURL)
        try revertReplacementBytes.write(to: revertSupersededURL, options: .atomic)

        let reverted = await appState.revertMeetingToOriginalTranscript(for: revertMeeting)
        XCTAssertTrue(reverted)
        XCTAssertFalse(
            fm.fileExists(atPath: revertActiveRefinedURL.path),
            "Active refined overlay MUST be removed on revert"
        )
        XCTAssertTrue(
            fm.fileExists(atPath: revertSupersededURL.path),
            "User replacement at meeting.refined.md MUST survive revert when journal names MEETING.refined.md"
        )
        XCTAssertEqual(
            try Data(contentsOf: revertSupersededURL),
            revertReplacementBytes,
            "User replacement bytes at meeting.refined.md MUST survive revert untouched"
        )
        XCTAssertEqual(
            try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport),
            []
        )

        // (B) `deleteMeetings`: superseded exact-stem overlay `delete-meeting.refined.md` with
        //     differently cased journal path `DELETE-MEETING.refined.md`, overwritten with user
        //     replacement bytes before delete.
        let deleteMDRel = "archive/2026/06/10/delete-meeting.md"
        let deleteSupersededLowerRel = "archive/2026/06/10/delete-meeting.refined.md"
        let deleteSupersededUpperRel = "archive/2026/06/10/DELETE-MEETING.refined.md"
        let deleteSupersededURL = isolatedSupport.appendingPathComponent(deleteSupersededLowerRel)

        try "# Delete Meeting".write(to: isolatedSupport.appendingPathComponent(deleteMDRel), atomically: true, encoding: .utf8)
        try Data("OLD_DELETE_EXACT_STEM_V1".utf8).write(to: deleteSupersededURL, options: .atomic)

        let deleteMeeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Delete Case Variant Journal Meeting",
            durationSeconds: 300,
            wordCount: 35,
            markdownPath: deleteMDRel
        )
        _ = await isolatedStore.save(deleteMeeting)

        let recordedDelete = try PendingRefinedOverlayCleanupJournal.record(
            meetingID: deleteMeeting.id,
            path: deleteSupersededUpperRel,
            appSupportRoot: isolatedSupport
        )
        XCTAssertTrue(recordedDelete)

        let deleteReplacementBytes = Data("USER_REPLACEMENT_MUST_SURVIVE_CASE_VARIANT_DELETE".utf8)
        try fm.removeItem(at: deleteSupersededURL)
        try deleteReplacementBytes.write(to: deleteSupersededURL, options: .atomic)

        let deleted = await appState.deleteMeetings([deleteMeeting])
        XCTAssertTrue(deleted)
        XCTAssertNil(isolatedStore.meetingEntry(id: deleteMeeting.id))
        XCTAssertFalse(fm.fileExists(atPath: isolatedSupport.appendingPathComponent(deleteMDRel).path))
        XCTAssertTrue(
            fm.fileExists(atPath: deleteSupersededURL.path),
            "User replacement at delete-meeting.refined.md MUST survive deleteMeetings when journal names DELETE-MEETING.refined.md"
        )
        XCTAssertEqual(
            try Data(contentsOf: deleteSupersededURL),
            deleteReplacementBytes,
            "User replacement bytes at delete-meeting.refined.md MUST survive deleteMeetings untouched"
        )
        XCTAssertEqual(
            try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport),
            []
        )

        // (C) Legacy `fileIdentity: null` case-variant journal entry during `deleteMeetings`
        //     MUST ALSO protect the occupant on disk instead of bypassing via ordinary staging.
        let legacyMDRel = "archive/2026/06/10/legacy-case-meeting.md"
        let legacyLowerRel = "archive/2026/06/10/legacy-case-meeting.refined.md"
        let legacyUpperRel = "archive/2026/06/10/LEGACY-CASE-MEETING.refined.md"
        let legacyURL = isolatedSupport.appendingPathComponent(legacyLowerRel)
        let legacyBytes = Data("LEGACY_NIL_IDENTITY_OCCUPANT_MUST_SURVIVE_CASE_VARIANT".utf8)

        try "# Legacy Case Meeting".write(to: isolatedSupport.appendingPathComponent(legacyMDRel), atomically: true, encoding: .utf8)
        try legacyBytes.write(to: legacyURL, options: .atomic)

        let legacyMeeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Legacy Nil Identity Case Variant Meeting",
            durationSeconds: 300,
            wordCount: 25,
            markdownPath: legacyMDRel
        )
        _ = await isolatedStore.save(legacyMeeting)

        let legacyJSON: [String: Any] = [
            "version": 1,
            "entries": [
                [
                    "meetingID": legacyMeeting.id.uuidString,
                    "path": legacyUpperRel,
                    "fileIdentity": NSNull()
                ]
            ]
        ]
        let legacyJournalData = try JSONSerialization.data(withJSONObject: legacyJSON, options: [.sortedKeys])
        try legacyJournalData.write(
            to: MeetingArtifactCoordinator.pendingCleanupJournalURL(appSupportRoot: isolatedSupport),
            options: .atomic
        )

        let deletedLegacy = await appState.deleteMeetings([legacyMeeting])
        XCTAssertTrue(deletedLegacy)
        XCTAssertNil(isolatedStore.meetingEntry(id: legacyMeeting.id))
        XCTAssertTrue(
            fm.fileExists(atPath: legacyURL.path),
            "Nil-identity case-variant journal entry MUST NOT be bypassed by exact-stem staging"
        )
        XCTAssertEqual(try Data(contentsOf: legacyURL), legacyBytes)
        XCTAssertEqual(
            try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport),
            []
        )

        await appState.memoryReconciler.shutdown()
    }

    /// Round 11 P1-2: If an external writer creates a replacement file at `originalPath` after
    /// staging moves the original out and before a DB save failure triggers rollback, rollback
    /// MUST use `renamex_np(..., RENAME_EXCL)` and fail cleanly on `EEXIST` without overwriting
    /// `originalPath`, while preserving BOTH the replacement file at `originalPath` (with exact
    /// replacement bytes) AND the staged copy + `.staging` manifest intact (including across
    /// subsequent startup reconciliation).
    func testRollbackNeverOverwritesUserReplacementAtOriginalPathAndPreservesStagedCopy() async throws {
        let storeDir = tempRoot.appendingPathComponent("RollbackReplacementStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("RollbackReplacementSupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/10", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            isolatedStore.preSaveHookForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        let mdRel = "archive/2026/06/10/11-00-00-rollback-collision.md"
        let mdURL = isolatedSupport.appendingPathComponent(mdRel)
        let originalBytes = Data("ORIGINAL_MEETING_MARKDOWN_STAGED_COPY_BYTES".utf8)
        let replacementBytes = Data("BRAND_NEW_USER_REPLACEMENT_WRITTEN_BEFORE_DB_SAVE_FAIL".utf8)
        try originalBytes.write(to: mdURL, options: .atomic)

        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Rollback Collision Protection Meeting",
            durationSeconds: 300,
            wordCount: 55,
            markdownPath: mdRel
        )
        _ = await isolatedStore.save(meeting)

        enum SimulatedSaveFailure: Error { case forcedCommitFailure }
        isolatedStore.preSaveHookForTesting = { operation in
            if operation == "main_context_delete_save" {
                // Staging has already moved `mdURL` into `.staged-delete-*`; an external writer
                // now creates a brand-new replacement file at `mdURL` right before DB save fails.
                XCTAssertFalse(FileManager.default.fileExists(atPath: mdURL.path))
                try replacementBytes.write(to: mdURL, options: .atomic)
                throw SimulatedSaveFailure.forcedCommitFailure
            }
        }

        let deleted = await appState.deleteMeetings([meeting])
        isolatedStore.preSaveHookForTesting = nil
        XCTAssertFalse(deleted, "deleteMeetings MUST return false when DB save fails")
        XCTAssertNotNil(
            isolatedStore.meetingEntry(id: meeting.id),
            "Meeting row MUST remain intact in SwiftData when DB save fails"
        )

        // 1. Replacement file at `originalPath` MUST survive with exact replacement bytes.
        XCTAssertTrue(fm.fileExists(atPath: mdURL.path))
        XCTAssertEqual(
            try Data(contentsOf: mdURL),
            replacementBytes,
            "Rollback MUST NOT overwrite user replacement bytes at originalPath"
        )

        // 2. Staged copy + `.staging` manifest MUST survive intact in `.staged-delete-*`.
        let stagingDirs = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirs.count, 1, "Unrecovered staging directory MUST be preserved")
        let stagingDir = try XCTUnwrap(stagingDirs.first)
        let manifestURL = stagingDir.appendingPathComponent(StagedFileRemoval.manifestFileName)
        XCTAssertTrue(fm.fileExists(atPath: manifestURL.path))
        let manifest = try JSONDecoder().decode(StagedRemovalManifest.self, from: Data(contentsOf: manifestURL))
        XCTAssertEqual(manifest.state, .staging)
        XCTAssertEqual(manifest.items.count, 1)
        let retainedItem = try XCTUnwrap(manifest.items.first)
        XCTAssertEqual(URL(fileURLWithPath: retainedItem.originalPath).standardizedFileURL.path, mdURL.standardizedFileURL.path)
        let stagedCopyURL = URL(fileURLWithPath: retainedItem.stagedPath)
        XCTAssertTrue(fm.fileExists(atPath: stagedCopyURL.path), "Staged copy MUST survive intact")
        XCTAssertEqual(try Data(contentsOf: stagedCopyURL), originalBytes, "Staged copy MUST retain original bytes")

        // 3. Startup reconciliation while the replacement still occupies `originalPath` MUST ALSO
        //    refuse to overwrite it and preserve both the replacement and staged copy + manifest.
        let blockedReconcile = await appState.reconcileMeetingArtifactsOnLaunch()
        XCTAssertFalse(blockedReconcile.succeeded)
        XCTAssertEqual(blockedReconcile.unresolvedStagingManifestCount, 1)
        XCTAssertEqual(blockedReconcile.pendingItems, 1)
        XCTAssertEqual(try Data(contentsOf: mdURL), replacementBytes)
        XCTAssertEqual(try Data(contentsOf: stagedCopyURL), originalBytes)
        XCTAssertTrue(fm.fileExists(atPath: manifestURL.path))

        // 4. Once the conflicting replacement is cleared from `originalPath`, reconciliation
        //    cleanly restores the original staged copy and removes the staging directory.
        try fm.removeItem(at: mdURL)
        let recoveredReconcile = await appState.reconcileMeetingArtifactsOnLaunch()
        XCTAssertTrue(recoveredReconcile.succeeded)
        XCTAssertEqual(recoveredReconcile.restoredStagingDirectories, 1)
        XCTAssertEqual(recoveredReconcile.restoredItems, 1)
        XCTAssertEqual(try Data(contentsOf: mdURL), originalBytes)
        XCTAssertFalse(fm.fileExists(atPath: stagingDir.path))

        await appState.memoryReconciler.shutdown()
    }

    /// Round 11 P1-3: A sole-owner meeting referencing two distinct hard-linked artifact paths
    /// (same `(st_dev, st_ino)`, different directory entries) MUST stage BOTH directory entries
    /// (deduplicating strictly by directory entry, NOT target inode) so rollback restores both
    /// hard links and committed `deleteMeetings` removes BOTH hard-linked names from disk.
    func testDeletingSoleOwnerMeetingRemovesBothDistinctHardLinkedArtifactPaths() async throws {
        let storeDir = tempRoot.appendingPathComponent("HardLinkSoleOwnerStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("HardLinkSoleOwnerSupport", isDirectory: true)
        let recordingsDir = isolatedSupport.appendingPathComponent("recordings", isDirectory: true)
        let externalDir = tempRoot.appendingPathComponent("HardLinkSoleOwnerExternal", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/10", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            isolatedStore.preSaveHookForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        let audioRel = "recordings/hardlink-link-a.m4a"
        let linkAURL = isolatedSupport.appendingPathComponent(audioRel)
        let linkBURL = externalDir.appendingPathComponent("hardlink-link-b.m4a")
        let payloadBytes = Data("SOLE_OWNER_HARD_LINKED_MEETING_CONTENTS_MUST_FULLY_DISAPPEAR".utf8)
        try payloadBytes.write(to: linkAURL, options: .atomic)
        try fm.linkItem(at: linkAURL, to: linkBURL)

        var statA = Darwin.stat()
        var statB = Darwin.stat()
        XCTAssertEqual(linkAURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &statA) }, 0)
        XCTAssertEqual(linkBURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &statB) }, 0)
        XCTAssertEqual(statA.st_dev, statB.st_dev)
        XCTAssertEqual(statA.st_ino, statB.st_ino)
        XCTAssertEqual(statA.st_nlink, 2)

        let mdRel = "archive/2026/06/10/12-00-00-hardlink-sole-owner.md"
        try "# Hard Link Meeting".write(
            to: isolatedSupport.appendingPathComponent(mdRel),
            atomically: true,
            encoding: .utf8
        )

        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Sole Owner Hard Link Meeting",
            durationSeconds: 300,
            wordCount: 40,
            markdownPath: mdRel,
            audioPath: audioRel,
            refinedTranscriptPath: linkBURL.path
        )
        _ = await isolatedStore.save(meeting)

        // First verify DB rollback restores BOTH hard links cleanly pointing to the same inode.
        enum SimulatedSaveFailure: Error { case forcedFailure }
        isolatedStore.preSaveHookForTesting = { operation in
            if operation == "main_context_delete_save" {
                throw SimulatedSaveFailure.forcedFailure
            }
        }
        let rolledBackDelete = await appState.deleteMeetings([meeting])
        isolatedStore.preSaveHookForTesting = nil
        XCTAssertFalse(rolledBackDelete)
        XCTAssertTrue(fm.fileExists(atPath: linkAURL.path))
        XCTAssertTrue(fm.fileExists(atPath: linkBURL.path))
        XCTAssertEqual(try Data(contentsOf: linkAURL), payloadBytes)
        XCTAssertEqual(try Data(contentsOf: linkBURL), payloadBytes)
        var restoredStatA = Darwin.stat()
        var restoredStatB = Darwin.stat()
        XCTAssertEqual(linkAURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &restoredStatA) }, 0)
        XCTAssertEqual(linkBURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &restoredStatB) }, 0)
        XCTAssertEqual(restoredStatA.st_ino, restoredStatB.st_ino)
        XCTAssertEqual(restoredStatA.st_nlink, 2)

        // Now allow deletion to commit: BOTH hard-linked names MUST disappear from disk.
        let committedDelete = await appState.deleteMeetings([meeting])
        XCTAssertTrue(committedDelete)
        XCTAssertNil(isolatedStore.meetingEntry(id: meeting.id))
        XCTAssertFalse(
            fm.fileExists(atPath: linkAURL.path),
            "First hard link (audioPath) MUST disappear after sole-owner deleteMeetings"
        )
        XCTAssertFalse(
            fm.fileExists(atPath: linkBURL.path),
            "Second hard link (external artifact path) MUST also disappear after sole-owner deleteMeetings"
        )
        XCTAssertFalse(fm.fileExists(atPath: isolatedSupport.appendingPathComponent(mdRel).path))

        await appState.memoryReconciler.shutdown()
    }

    /// Round 12 P1-1: If a user replaces a superseded exact-stem journaled overlay with a hard link
    /// to an active transcript file (`FileManager.linkItem`), `activeExplicitFiles` / `activeRefinedFiles`
    /// MUST match strictly by directory entry (`DirectoryEntrySet`), NOT inode (`ProtectedFileSet`).
    /// Otherwise the journaled name would be excluded from `journalOnlyFiles` and blindly deleted by
    /// ordinary exact-stem staging without journal verification. Both `deleteMeetings` and
    /// `revertMeetingToOriginalTranscript` MUST remove the active name while preserving the
    /// hard-linked replacement name with its exact bytes.
    func testHardLinkedReplacementOfSupersededJournalOverlaySurvivesDeleteAndRevert() async throws {
        let storeDir = tempRoot.appendingPathComponent("HardLinkJournalReplaceStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("HardLinkJournalReplaceSupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/10", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        // (A) deleteMeetings: user replaces superseded exact-stem journaled overlay with a hard
        //     link to the meeting's active markdown transcript.
        let deleteMDRel = "archive/2026/06/10/13-00-00-delete-hl-replace.md"
        let deleteSupersededRel = "archive/2026/06/10/13-00-00-delete-hl-replace.\(UUID().uuidString).refined.md"
        let deleteMDURL = isolatedSupport.appendingPathComponent(deleteMDRel)
        let deleteSupersededURL = isolatedSupport.appendingPathComponent(deleteSupersededRel)
        let activeTranscriptBytes = Data("# Active Transcript Whose Inode Is Hard-Linked By User Replacement".utf8)
        let oldSupersededBytes = Data("OLD_SUPERSEDED_OVERLAY_BEFORE_USER_HARDLINK_REPLACEMENT".utf8)

        try activeTranscriptBytes.write(to: deleteMDURL, options: .atomic)
        try oldSupersededBytes.write(to: deleteSupersededURL, options: .atomic)

        let deleteMeeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Delete Hard Link Journal Replacement Meeting",
            durationSeconds: 300,
            wordCount: 50,
            markdownPath: deleteMDRel
        )
        _ = await isolatedStore.save(deleteMeeting)

        // Journal the original superseded overlay with its authentic file identity.
        let recordedDelete = try PendingRefinedOverlayCleanupJournal.record(
            meetingID: deleteMeeting.id,
            path: deleteSupersededRel,
            appSupportRoot: isolatedSupport,
            fileManager: fm
        )
        XCTAssertTrue(recordedDelete)

        // User removes the old superseded overlay and places a hard link to the active transcript there.
        try fm.removeItem(at: deleteSupersededURL)
        try fm.linkItem(at: deleteMDURL, to: deleteSupersededURL)

        var mdStat = Darwin.stat()
        var hlStat = Darwin.stat()
        XCTAssertEqual(deleteMDURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &mdStat) }, 0)
        XCTAssertEqual(deleteSupersededURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &hlStat) }, 0)
        XCTAssertEqual(mdStat.st_dev, hlStat.st_dev)
        XCTAssertEqual(mdStat.st_ino, hlStat.st_ino)
        XCTAssertEqual(mdStat.st_nlink, 2)

        let deleted = await appState.deleteMeetings([deleteMeeting])
        XCTAssertTrue(deleted)
        XCTAssertNil(isolatedStore.meetingEntry(id: deleteMeeting.id))
        XCTAssertFalse(
            fm.fileExists(atPath: deleteMDURL.path),
            "Active transcript name MUST be removed by deleteMeetings"
        )
        XCTAssertTrue(
            fm.fileExists(atPath: deleteSupersededURL.path),
            "User hard-link replacement at superseded journaled exact-stem overlay MUST survive deleteMeetings"
        )
        XCTAssertEqual(
            try Data(contentsOf: deleteSupersededURL),
            activeTranscriptBytes,
            "User hard-link replacement MUST retain exact bytes after deleteMeetings"
        )
        XCTAssertEqual(
            try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport),
            []
        )

        // (B) revertMeetingToOriginalTranscript: user replaces superseded exact-stem journaled
        //     overlay with a hard link to the meeting's active refined transcript.
        let revertMDRel = "archive/2026/06/10/13-05-00-revert-hl-replace.md"
        let revertActiveRefinedRel = "archive/2026/06/10/13-05-00-revert-hl-replace.\(UUID().uuidString).refined.md"
        let revertSupersededRel = "archive/2026/06/10/13-05-00-revert-hl-replace.\(UUID().uuidString).refined.md"
        let revertMDURL = isolatedSupport.appendingPathComponent(revertMDRel)
        let revertActiveRefinedURL = isolatedSupport.appendingPathComponent(revertActiveRefinedRel)
        let revertSupersededURL = isolatedSupport.appendingPathComponent(revertSupersededRel)
        let revertActiveRefinedBytes = Data("# Active Refined Transcript Hard-Linked Into Superseded Slot".utf8)
        let revertOldSupersededBytes = Data("OLD_REVERT_SUPERSEDED_OVERLAY_CONTENT".utf8)

        try "# Original Revert Transcript".write(to: revertMDURL, atomically: true, encoding: .utf8)
        try revertActiveRefinedBytes.write(to: revertActiveRefinedURL, options: .atomic)
        try revertOldSupersededBytes.write(to: revertSupersededURL, options: .atomic)

        let revertMeeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Revert Hard Link Journal Replacement Meeting",
            durationSeconds: 300,
            wordCount: 50,
            markdownPath: revertMDRel,
            refinedTranscriptPath: revertActiveRefinedRel
        )
        _ = await isolatedStore.save(revertMeeting)

        let recordedRevert = try PendingRefinedOverlayCleanupJournal.record(
            meetingID: revertMeeting.id,
            path: revertSupersededRel,
            appSupportRoot: isolatedSupport,
            fileManager: fm
        )
        XCTAssertTrue(recordedRevert)

        try fm.removeItem(at: revertSupersededURL)
        try fm.linkItem(at: revertActiveRefinedURL, to: revertSupersededURL)

        var activeRefStat = Darwin.stat()
        var supRefStat = Darwin.stat()
        XCTAssertEqual(revertActiveRefinedURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &activeRefStat) }, 0)
        XCTAssertEqual(revertSupersededURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &supRefStat) }, 0)
        XCTAssertEqual(activeRefStat.st_dev, supRefStat.st_dev)
        XCTAssertEqual(activeRefStat.st_ino, supRefStat.st_ino)
        XCTAssertEqual(activeRefStat.st_nlink, 2)

        let reverted = await appState.revertMeetingToOriginalTranscript(for: revertMeeting)
        XCTAssertTrue(reverted)
        XCTAssertNil(isolatedStore.meetingEntry(id: revertMeeting.id)?.refinedTranscriptPath)
        XCTAssertTrue(fm.fileExists(atPath: revertMDURL.path))
        XCTAssertFalse(
            fm.fileExists(atPath: revertActiveRefinedURL.path),
            "Active refined overlay name MUST be removed by revertMeetingToOriginalTranscript"
        )
        XCTAssertTrue(
            fm.fileExists(atPath: revertSupersededURL.path),
            "User hard-link replacement at superseded journaled exact-stem overlay MUST survive revert"
        )
        XCTAssertEqual(
            try Data(contentsOf: revertSupersededURL),
            revertActiveRefinedBytes,
            "User hard-link replacement MUST retain exact bytes after revert"
        )
        XCTAssertEqual(
            try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport),
            []
        )

        await appState.memoryReconciler.shutdown()
    }

    /// Round 12 P1-2: If a valid journaled exact-stem overlay and a second discovery-only
    /// exact-stem overlay are distinct hard links to the same inode (neither active),
    /// `journalOnlyFiles` MUST match strictly by directory entry (`DirectoryEntrySet`), NOT inode
    /// (`ProtectedFileSet`). Otherwise `journalOnlyFiles.contains(url)` excludes BOTH from
    /// ordinary staging while verified staging only visits the journaled name, leaving the second
    /// hard link orphaned on disk. Both names MUST disappear after `deleteMeetings` commits.
    func testHardLinkedJournaledAndDiscoveryExactStemOverlaysBothDisappearOnDelete() async throws {
        let storeDir = tempRoot.appendingPathComponent("HardLinkJournalPairStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("HardLinkJournalPairSupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/10", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        let mdRel = "archive/2026/06/10/14-00-00-hardlink-pair.md"
        let journaledOverlayRel = "archive/2026/06/10/14-00-00-hardlink-pair.\(UUID().uuidString).refined.md"
        let discoveryOverlayRel = "archive/2026/06/10/14-00-00-hardlink-pair.\(UUID().uuidString).refined.md"
        let mdURL = isolatedSupport.appendingPathComponent(mdRel)
        let journaledURL = isolatedSupport.appendingPathComponent(journaledOverlayRel)
        let discoveryURL = isolatedSupport.appendingPathComponent(discoveryOverlayRel)

        try "# Hard Link Pair Meeting".write(to: mdURL, atomically: true, encoding: .utf8)
        try Data("HARD_LINKED_OVERLAY_SHARED_INODE_CONTENT".utf8).write(to: journaledURL, options: .atomic)
        try fm.linkItem(at: journaledURL, to: discoveryURL)

        var statA = Darwin.stat()
        var statB = Darwin.stat()
        XCTAssertEqual(journaledURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &statA) }, 0)
        XCTAssertEqual(discoveryURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &statB) }, 0)
        XCTAssertEqual(statA.st_dev, statB.st_dev)
        XCTAssertEqual(statA.st_ino, statB.st_ino)
        XCTAssertEqual(statA.st_nlink, 2)

        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Hard Linked Journaled + Discovery Overlays Meeting",
            durationSeconds: 300,
            wordCount: 35,
            markdownPath: mdRel,
            refinedTranscriptPath: nil
        )
        _ = await isolatedStore.save(meeting)

        // Only `journaledOverlayRel` is recorded in the cleanup journal; `discoveryOverlayRel`
        // is discovered strictly by exact-stem scanning.
        let recordedPair = try PendingRefinedOverlayCleanupJournal.record(
            meetingID: meeting.id,
            path: journaledOverlayRel,
            appSupportRoot: isolatedSupport,
            fileManager: fm
        )
        XCTAssertTrue(recordedPair)

        let deleted = await appState.deleteMeetings([meeting])
        XCTAssertTrue(deleted)
        XCTAssertNil(isolatedStore.meetingEntry(id: meeting.id))
        XCTAssertFalse(fm.fileExists(atPath: mdURL.path))
        XCTAssertFalse(
            fm.fileExists(atPath: journaledURL.path),
            "Valid journaled exact-stem overlay MUST disappear on deleteMeetings"
        )
        XCTAssertFalse(
            fm.fileExists(atPath: discoveryURL.path),
            "Discovery-only exact-stem hard link MUST ALSO disappear on deleteMeetings"
        )
        XCTAssertEqual(
            try PendingRefinedOverlayCleanupJournal.readEntries(appSupportRoot: isolatedSupport),
            []
        )

        await appState.memoryReconciler.shutdown()
    }

    /// Atomic single-syscall rollback via `renamex_np(..., RENAME_EXCL)` with a pinned `fd`:
    /// (a) Preserves a user replacement regular file at `originalPath` (`EEXIST`) while retaining
    ///     `stagedPath` + `.staging` manifest intact with zero temp siblings.
    /// (b) On unexpected `EXDEV` during rollback (simulated via `restoreRenameBehaviorForTesting`),
    ///     retains `stagedPath` + `.staging` manifest intact without creating any temp sibling files.
    /// (c) Once clear, atomic `renamex_np` restores exact bytes, `0o444` POSIX mode (applied via
    ///     `fchmod` before rename), and `UF_IMMUTABLE` (applied via `fchflags` on the pinned `fd`
    ///     after rename), then removes the staging directory cleanly.
    func testRollbackAtomicExclusiveRenamePreservesReplacementAndUnexpectedEXDEVRetainsStagedCopy() async throws {
        let storeDir = tempRoot.appendingPathComponent("AtomicRollbackEXDEVStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("AtomicRollbackEXDEVSupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/10", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        let mdRel = "archive/2026/06/10/15-00-00-atomic-rollback-exdev.md"
        let mdURL = isolatedSupport.appendingPathComponent(mdRel)
        defer {
            StagedFileRemoval.restoreRenameBehaviorForTesting = nil
            isolatedStore.preSaveHookForTesting = nil
            _ = mdURL.withUnsafeFileSystemRepresentation { ptr in
                ptr.map { Darwin.chflags($0, 0) }
            }
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        let originalBytes = Data("ORIGINAL_IMMUTABLE_MEETING_MARKDOWN_BYTES".utf8)
        let replacementBytes = Data("USER_REPLACEMENT_FILE_AT_ORIGINAL_PATH".utf8)
        try originalBytes.write(to: mdURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o444, .immutable: true], ofItemAtPath: mdURL.path)

        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Atomic Rollback & Unexpected EXDEV Meeting",
            durationSeconds: 300,
            wordCount: 45,
            markdownPath: mdRel
        )
        _ = await isolatedStore.save(meeting)

        enum SimulatedFailure: Error {
            case forcedCommitFailure
        }

        // (a) Concurrent user replacement at `originalPath` before DB save failure -> `RENAME_EXCL`
        //     gets `EEXIST`, preserves replacement untouched, and retains `stagedPath` + manifest.
        isolatedStore.preSaveHookForTesting = { operation in
            if operation == "main_context_delete_save" {
                XCTAssertFalse(FileManager.default.fileExists(atPath: mdURL.path))
                try replacementBytes.write(to: mdURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: mdURL.path)
                throw SimulatedFailure.forcedCommitFailure
            }
        }

        let deleted = await appState.deleteMeetings([meeting])
        isolatedStore.preSaveHookForTesting = nil
        XCTAssertFalse(deleted)
        XCTAssertNotNil(isolatedStore.meetingEntry(id: meeting.id))

        XCTAssertTrue(fm.fileExists(atPath: mdURL.path))
        XCTAssertEqual(try Data(contentsOf: mdURL), replacementBytes)
        var replacementStat = Darwin.stat()
        XCTAssertEqual(mdURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &replacementStat) }, 0)
        XCTAssertEqual(Int(replacementStat.st_mode & 0o7777), 0o644)
        XCTAssertEqual(replacementStat.st_flags & UInt32(UF_IMMUTABLE), 0)

        let stagingDirs = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirs.count, 1)
        let stagingDir = try XCTUnwrap(stagingDirs.first)
        let manifestURL = stagingDir.appendingPathComponent(StagedFileRemoval.manifestFileName)
        XCTAssertTrue(fm.fileExists(atPath: manifestURL.path))
        let manifest = try JSONDecoder().decode(StagedRemovalManifest.self, from: Data(contentsOf: manifestURL))
        XCTAssertEqual(manifest.state, .staging)
        XCTAssertEqual(manifest.items.count, 1)
        let stagedCopyURL = URL(fileURLWithPath: try XCTUnwrap(manifest.items.first).stagedPath)
        XCTAssertTrue(fm.fileExists(atPath: stagedCopyURL.path))
        XCTAssertEqual(try Data(contentsOf: stagedCopyURL), originalBytes)
        XCTAssertEqual(
            try fm.contentsOfDirectory(at: archiveDir, includingPropertiesForKeys: nil).map(\.lastPathComponent),
            [mdURL.lastPathComponent],
            "Zero temp sibling files may be created in archiveDir during RENAME_EXCL collision"
        )

        // (b) Remove the conflicting replacement and simulate unexpected `EXDEV` during rollback:
        //     reconciliation MUST retain `stagedPath` + manifest and create ZERO temp sibling files.
        try fm.removeItem(at: mdURL)
        StagedFileRemoval.restoreRenameBehaviorForTesting = { _, originalURL in
            originalURL.standardizedFileURL.path == mdURL.standardizedFileURL.path ? .simulateEXDEV : .normal
        }

        let exdevReconcile = await appState.reconcileMeetingArtifactsOnLaunch()
        StagedFileRemoval.restoreRenameBehaviorForTesting = nil
        XCTAssertFalse(exdevReconcile.succeeded)
        XCTAssertEqual(exdevReconcile.unresolvedStagingManifestCount, 1)
        XCTAssertEqual(exdevReconcile.pendingItems, 1)
        XCTAssertFalse(fm.fileExists(atPath: mdURL.path))
        XCTAssertEqual(
            try fm.contentsOfDirectory(at: archiveDir, includingPropertiesForKeys: nil),
            [],
            "Unexpected EXDEV during rollback MUST NOT create any temp sibling files"
        )
        XCTAssertTrue(fm.fileExists(atPath: stagedCopyURL.path))
        XCTAssertEqual(try Data(contentsOf: stagedCopyURL), originalBytes)
        XCTAssertTrue(fm.fileExists(atPath: manifestURL.path))

        // (c) Clear simulated EXDEV: atomic `renamex_np` restores exact bytes, `0o444`, and `UF_IMMUTABLE`.
        let recoveredReconcile = await appState.reconcileMeetingArtifactsOnLaunch()
        XCTAssertTrue(recoveredReconcile.succeeded)
        XCTAssertEqual(recoveredReconcile.restoredStagingDirectories, 1)
        XCTAssertEqual(recoveredReconcile.restoredItems, 1)
        XCTAssertEqual(recoveredReconcile.pendingItems, 0)
        XCTAssertTrue(fm.fileExists(atPath: mdURL.path))
        XCTAssertEqual(try Data(contentsOf: mdURL), originalBytes)
        var restoredStat = Darwin.stat()
        XCTAssertEqual(mdURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &restoredStat) }, 0)
        XCTAssertEqual(Int(restoredStat.st_mode & 0o7777), 0o444)
        XCTAssertNotEqual(
            restoredStat.st_flags & UInt32(UF_IMMUTABLE),
            0,
            "UF_IMMUTABLE MUST be restored via fchflags on the pinned open fd"
        )
        XCTAssertFalse(fm.fileExists(atPath: stagingDir.path))
        XCTAssertEqual(
            try fm.contentsOfDirectory(at: archiveDir, includingPropertiesForKeys: nil).map(\.lastPathComponent),
            [mdURL.lastPathComponent]
        )

        await appState.memoryReconciler.shutdown()
    }

    /// Placing a real POSIX `mkfifo` named pipe (with no writer) at `originalPath` MUST NEVER hang
    /// and MUST preserve the FIFO untouched during BOTH:
    /// (a) Rollback (`renamex_np(..., RENAME_EXCL)` returns `EEXIST`, preserving FIFO + staged copy),
    /// (b) Deferred-unlink recovery (both pre-claim `lstat` rejection AND mid-claim
    ///     `O_RDONLY | O_NOFOLLOW | O_NONBLOCK` + immediate `fstat` `S_IFREG` check in `verifyClaimedFile`).
    func testRollbackAndDeferredRecoveryWithFIFOOccupantDoesNotHangAndPreservesFIFO() async throws {
        let storeDir = tempRoot.appendingPathComponent("FIFORecoveryStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("FIFORecoverySupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/15", isDirectory: true)
        let externalDir = tempRoot.appendingPathComponent("FIFORecoveryExternal", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        let mdRel = "archive/2026/06/15/14-00-00-fifo-rollback.md"
        let mdURL = isolatedSupport.appendingPathComponent(mdRel)
        defer {
            StagedFileRemoval.renameBehaviorForTesting = nil
            StagedFileRemoval.beforeClaimDeferredFileForTesting = nil
            StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = nil
            isolatedStore.preSaveHookForTesting = nil
            _ = mdURL.withUnsafeFileSystemRepresentation { ptr in
                ptr.map { Darwin.chflags($0, 0) }
            }
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        enum SimulatedFailure: Error {
            case forcedCommitFailure
            case forcedFinalizeUnlinkFailure
        }

        // Part A: Real POSIX FIFO at `originalPath` during rollback (`RENAME_EXCL` -> `EEXIST`).
        let originalBytes = Data("ORIGINAL_MEETING_BYTES_FIFO_ROLLBACK_TEST".utf8)
        try originalBytes.write(to: mdURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o444, .immutable: true], ofItemAtPath: mdURL.path)

        let rollbackMeeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "FIFO Rollback Meeting",
            durationSeconds: 300,
            wordCount: 55,
            markdownPath: mdRel
        )
        _ = await isolatedStore.save(rollbackMeeting)

        isolatedStore.preSaveHookForTesting = { operation in
            if operation == "main_context_delete_save" {
                XCTAssertFalse(FileManager.default.fileExists(atPath: mdURL.path))
                let mkfifoRC = mdURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                    guard let ptr else { return -1 }
                    return Darwin.mkfifo(ptr, mode_t(0o644))
                }
                XCTAssertEqual(mkfifoRC, 0, "mkfifo at originalPath must succeed")
                throw SimulatedFailure.forcedCommitFailure
            }
        }

        let rollbackDelete = await appState.deleteMeetings([rollbackMeeting])
        isolatedStore.preSaveHookForTesting = nil
        XCTAssertFalse(rollbackDelete)
        XCTAssertNotNil(isolatedStore.meetingEntry(id: rollbackMeeting.id))

        var fifoStatA = Darwin.stat()
        XCTAssertEqual(mdURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &fifoStatA) }, 0)
        XCTAssertEqual(fifoStatA.st_mode & S_IFMT, S_IFIFO, "FIFO at originalPath must remain intact without hanging")

        let stagingDirA = try XCTUnwrap(
            try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        )
        let manifestURLA = stagingDirA.appendingPathComponent(StagedFileRemoval.manifestFileName)
        let manifestA = try JSONDecoder().decode(StagedRemovalManifest.self, from: Data(contentsOf: manifestURLA))
        XCTAssertEqual(manifestA.state, .staging)
        let stagedCopyA = URL(fileURLWithPath: try XCTUnwrap(manifestA.items.first).stagedPath)
        XCTAssertEqual(try Data(contentsOf: stagedCopyA), originalBytes)

        // Launch reconciliation while the FIFO still occupies `originalPath` must not hang and must preserve both.
        let blockedReconcileA = await appState.reconcileMeetingArtifactsOnLaunch()
        XCTAssertFalse(blockedReconcileA.succeeded)
        XCTAssertEqual(blockedReconcileA.unresolvedStagingManifestCount, 1)
        XCTAssertEqual(mdURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &fifoStatA) }, 0)
        XCTAssertEqual(fifoStatA.st_mode & S_IFMT, S_IFIFO)
        XCTAssertEqual(try Data(contentsOf: stagedCopyA), originalBytes)

        // Remove the FIFO and verify clean atomic recovery.
        try fm.removeItem(at: mdURL)
        let recoverA = await appState.reconcileMeetingArtifactsOnLaunch()
        XCTAssertTrue(recoverA.succeeded)
        XCTAssertEqual(recoverA.restoredItems, 1)
        XCTAssertEqual(try Data(contentsOf: mdURL), originalBytes)
        var restoredStatA = Darwin.stat()
        XCTAssertEqual(mdURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &restoredStatA) }, 0)
        XCTAssertEqual(Int(restoredStatA.st_mode & 0o7777), 0o444)
        XCTAssertNotEqual(restoredStatA.st_flags & UInt32(UF_IMMUTABLE), 0)

        // Part B1: Real POSIX FIFO replaces `originalPath` BEFORE deferred-unlink recovery.
        let externalURL1 = externalDir.appendingPathComponent("deferred-fifo-preclaim.m4a")
        try Data("DEFERRED_EXTERNAL_AUDIO_PRECLAIM".utf8).write(to: externalURL1, options: .atomic)
        let deferredMeeting1 = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Deferred FIFO Pre-Claim Meeting",
            durationSeconds: 300,
            wordCount: 30,
            audioPath: externalURL1.path
        )
        _ = await isolatedStore.save(deferredMeeting1)

        StagedFileRemoval.renameBehaviorForTesting = { originalURL, _ in
            originalURL.standardizedFileURL.path == externalURL1.standardizedFileURL.path
                ? .simulateEXDEVForceDeferredUnlink : .normal
        }
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = { url in
            if url.standardizedFileURL.path == externalURL1.standardizedFileURL.path {
                throw SimulatedFailure.forcedFinalizeUnlinkFailure
            }
        }

        let deleteDeferred1 = await appState.deleteMeetings([deferredMeeting1])
        StagedFileRemoval.renameBehaviorForTesting = nil
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = nil
        XCTAssertFalse(deleteDeferred1, "deleteMeetings must return false when deferred unlink fails")
        XCTAssertNil(isolatedStore.meetingEntry(id: deferredMeeting1.id))

        // Replace `externalURL1` with a real POSIX FIFO (no writer).
        try fm.removeItem(at: externalURL1)
        let mkfifoB1 = externalURL1.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.mkfifo(ptr, mode_t(0o644))
        }
        XCTAssertEqual(mkfifoB1, 0)

        let reportB1 = await appState.reconcileMeetingArtifactsOnLaunch()
        XCTAssertTrue(reportB1.succeeded)
        XCTAssertEqual(reportB1.retiredPreservedItems, 1)
        var fifoStatB1 = Darwin.stat()
        XCTAssertEqual(externalURL1.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &fifoStatB1) }, 0)
        XCTAssertEqual(fifoStatB1.st_mode & S_IFMT, S_IFIFO, "FIFO at deferred originalPath must be preserved untouched")

        // Part B2: Real POSIX FIFO swaps into `originalPath` AFTER pre-claim `lstat` right before
        // `renamex_np` -> exercises `verifyClaimedFile`'s `O_RDONLY | O_NOFOLLOW | O_NONBLOCK` +
        // `fstat` `S_IFREG` check directly on the claimed FIFO and restores it back to `originalPath`.
        let externalURL2 = externalDir.appendingPathComponent("deferred-fifo-midclaim.m4a")
        try Data("DEFERRED_EXTERNAL_AUDIO_MIDCLAIM".utf8).write(to: externalURL2, options: .atomic)
        let deferredMeeting2 = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Deferred FIFO Mid-Claim Meeting",
            durationSeconds: 300,
            wordCount: 30,
            audioPath: externalURL2.path
        )
        _ = await isolatedStore.save(deferredMeeting2)

        StagedFileRemoval.renameBehaviorForTesting = { originalURL, _ in
            originalURL.standardizedFileURL.path == externalURL2.standardizedFileURL.path
                ? .simulateEXDEVForceDeferredUnlink : .normal
        }
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = { url in
            if url.standardizedFileURL.path == externalURL2.standardizedFileURL.path {
                throw SimulatedFailure.forcedFinalizeUnlinkFailure
            }
        }

        let deleteDeferred2 = await appState.deleteMeetings([deferredMeeting2])
        StagedFileRemoval.renameBehaviorForTesting = nil
        StagedFileRemoval.beforeUnlinkOnFinalizeForTesting = nil
        XCTAssertFalse(deleteDeferred2)
        XCTAssertNil(isolatedStore.meetingEntry(id: deferredMeeting2.id))

        let swappedToFIFO = LockedFlag()
        StagedFileRemoval.beforeClaimDeferredFileForTesting = { originalURL, _ in
            guard originalURL.standardizedFileURL.path == externalURL2.standardizedFileURL.path else { return }
            try FileManager.default.removeItem(at: originalURL)
            let rc = originalURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return -1 }
                return Darwin.mkfifo(ptr, mode_t(0o644))
            }
            XCTAssertEqual(rc, 0)
            swappedToFIFO.set()
        }

        let reportB2 = await appState.reconcileMeetingArtifactsOnLaunch()
        StagedFileRemoval.beforeClaimDeferredFileForTesting = nil
        XCTAssertTrue(swappedToFIFO.isSet, "beforeClaimDeferredFileForTesting must have swapped originalPath to a FIFO")
        XCTAssertTrue(reportB2.succeeded)
        XCTAssertEqual(reportB2.retiredPreservedItems, 1)

        var fifoStatB2 = Darwin.stat()
        XCTAssertEqual(externalURL2.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &fifoStatB2) }, 0)
        XCTAssertEqual(fifoStatB2.st_mode & S_IFMT, S_IFIFO, "Claimed FIFO must be restored untouched without hanging")
        let lingeringClaims = try fm.contentsOfDirectory(at: externalDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.verifyClaimPrefix) }
        XCTAssertEqual(lingeringClaims, [], "No verify-claim sibling may remain after restoring FIFO")

        await appState.memoryReconciler.shutdown()
    }

    /// Round 16 P1-1: Missing-stage retry (`stagedPath` is `ENOENT`) MUST verify persisted
    /// `(originalDevice, originalInode)` BEFORE applying mode or `UF_IMMUTABLE`:
    /// (a) When an editor atomically replaces `originalPath` with a new inode after `renamex_np`
    ///     succeeded (manifest still `.staging`, `stagedPath` gone), reconciliation MUST NOT
    ///     apply `UF_IMMUTABLE` or `0o444` to the user's replacement and retires the item cleanly;
    /// (b) Legacy `.staging` items lacking `(originalDevice, originalInode)` MUST also leave
    ///     `originalPath` untouched and retire cleanly;
    /// (c) When `(originalDevice, originalInode)` DOES match on retry (e.g. crash right after
    ///     `renamex_np` before `fchflags`), reconciliation restores `0o444` and `UF_IMMUTABLE`;
    /// (d) When BOTH `stagedPath` and `originalPath` are `ENOENT`, reconciliation returns failure
    ///     and retains the manifest.
    func testRollbackMissingStageRetryVerifiesPersistedInodeAndNeverMutatesReplacement() async throws {
        let isolatedSupport = tempRoot.appendingPathComponent("MissingStageInodeSupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/16", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let replacementTargetURL = archiveDir.appendingPathComponent("10-00-00-replaced-retry.original.md")
        let legacyTargetURL = archiveDir.appendingPathComponent("10-05-00-legacy-retry.original.md")
        let matchingTargetURL = archiveDir.appendingPathComponent("10-10-00-matching-retry.original.md")
        defer {
            for url in [replacementTargetURL, legacyTargetURL, matchingTargetURL] {
                _ = url.withUnsafeFileSystemRepresentation { ptr in
                    ptr.map { Darwin.chflags($0, 0) }
                }
                _ = url.withUnsafeFileSystemRepresentation { ptr in
                    ptr.map { Darwin.chmod($0, mode_t(0o644)) }
                }
            }
        }

        // (a) Stage an immutable `0o444` file, verify `(originalDevice, originalInode)` is persisted,
        //     simulate `renamex_np` having moved `stagedPath` back to `originalPath`, then simulate
        //     an editor atomically replacing `originalPath` with a brand-new inode (`0o644`, non-immutable).
        let originalBytesA = Data("ORIGINAL_IMMUTABLE_TRANSCRIPT_V1".utf8)
        try originalBytesA.write(to: replacementTargetURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o444, .immutable: true], ofItemAtPath: replacementTargetURL.path)

        var preStageStatA = Darwin.stat()
        XCTAssertEqual(replacementTargetURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &preStageStatA) }, 0)

        let stagingDirA: URL
        do {
            let staging = StagedFileRemoval(appSupportRoot: isolatedSupport)
            try staging.stageFile(at: replacementTargetURL)
            stagingDirA = try XCTUnwrap(staging.currentStagingDirectoryURLForTesting)
        }

        let manifestURLA = stagingDirA.appendingPathComponent(StagedFileRemoval.manifestFileName)
        let manifestA = try JSONDecoder().decode(StagedRemovalManifest.self, from: Data(contentsOf: manifestURLA))
        XCTAssertEqual(manifestA.state, .staging)
        let itemA = try XCTUnwrap(manifestA.items.first)
        XCTAssertEqual(itemA.originalDevice, UInt64(UInt32(bitPattern: preStageStatA.st_dev)))
        XCTAssertEqual(itemA.originalInode, UInt64(preStageStatA.st_ino))

        // Simulate `renamex_np` already succeeded (`stagedPath` is gone) and user editor atomically
        // replaced `originalPath` with a new inode.
        try fm.removeItem(atPath: itemA.stagedPath)
        let replacementBytesA = Data("USER_EDITOR_ATOMIC_SAVED_REPLACEMENT_NEW_INODE".utf8)
        try replacementBytesA.write(to: replacementTargetURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: replacementTargetURL.path)

        var replacementStatBeforeA = Darwin.stat()
        XCTAssertEqual(replacementTargetURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &replacementStatBeforeA) }, 0)
        XCTAssertNotEqual(
            UInt64(replacementStatBeforeA.st_ino),
            UInt64(preStageStatA.st_ino),
            "Atomic replacement must occupy a distinct inode"
        )

        let reportA = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportA.succeeded)
        XCTAssertEqual(reportA.restoredStagingDirectories, 1)
        XCTAssertEqual(reportA.restoredItems, 1)
        XCTAssertEqual(reportA.pendingItems, 0)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirA.path))

        var replacementStatAfterA = Darwin.stat()
        XCTAssertEqual(replacementTargetURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &replacementStatAfterA) }, 0)
        XCTAssertEqual(
            Int(replacementStatAfterA.st_mode & 0o7777),
            0o644,
            "Reconciliation MUST NOT apply 0o444 to a replacement file with a different inode"
        )
        XCTAssertEqual(
            replacementStatAfterA.st_flags & UInt32(UF_IMMUTABLE),
            0,
            "Reconciliation MUST NOT apply UF_IMMUTABLE to a replacement file with a different inode"
        )
        XCTAssertEqual(try Data(contentsOf: replacementTargetURL), replacementBytesA)

        // (b) Legacy `.staging` manifest item without `originalDevice`/`originalInode` and missing `stagedPath`.
        let legacyBytes = Data("LEGACY_OCCUPANT_MUST_STAY_WRITABLE".utf8)
        try legacyBytes.write(to: legacyTargetURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: legacyTargetURL.path)

        let stagingDirB = isolatedSupport.appendingPathComponent("\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDirB, withIntermediateDirectories: true)
        let legacyManifest = StagedRemovalManifest(
            state: .staging,
            items: [
                StagedRemovalManifest.Item(
                    originalPath: legacyTargetURL.path,
                    stagedPath: stagingDirB.appendingPathComponent("item-0").path,
                    stagedName: "item-0",
                    posixMode: 0o444,
                    hadUserImmutableFlag: true,
                    isCrossDeviceDeferred: false,
                    originalDevice: nil,
                    originalInode: nil
                )
            ]
        )
        try JSONEncoder().encode(legacyManifest).write(
            to: stagingDirB.appendingPathComponent(StagedFileRemoval.manifestFileName),
            options: .atomic
        )

        let reportB = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportB.succeeded)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirB.path))
        var legacyStatAfter = Darwin.stat()
        XCTAssertEqual(legacyTargetURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &legacyStatAfter) }, 0)
        XCTAssertEqual(Int(legacyStatAfter.st_mode & 0o7777), 0o644)
        XCTAssertEqual(legacyStatAfter.st_flags & UInt32(UF_IMMUTABLE), 0)
        XCTAssertEqual(try Data(contentsOf: legacyTargetURL), legacyBytes)

        // (c) Matching `(originalDevice, originalInode)` when `stagedPath` is gone (crash after
        //     `renamex_np` before `fchflags`): MUST restore `0o444` and `UF_IMMUTABLE`.
        let matchingBytes = Data("MATCHING_INODE_NEEDS_METADATA_RESTORE".utf8)
        try matchingBytes.write(to: matchingTargetURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o444, .immutable: true], ofItemAtPath: matchingTargetURL.path)

        let stagingDirC: URL
        do {
            let staging = StagedFileRemoval(appSupportRoot: isolatedSupport)
            try staging.stageFile(at: matchingTargetURL)
            stagingDirC = try XCTUnwrap(staging.currentStagingDirectoryURLForTesting)
        }
        let manifestC = try JSONDecoder().decode(
            StagedRemovalManifest.self,
            from: Data(contentsOf: stagingDirC.appendingPathComponent(StagedFileRemoval.manifestFileName))
        )
        let itemC = try XCTUnwrap(manifestC.items.first)
        // Simulate `renamex_np` restoring the exact same inode back to `originalPath` before `fchflags`,
        // with mode still `0o600` and `UF_IMMUTABLE` still clear.
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: itemC.stagedPath)
        try fm.moveItem(atPath: itemC.stagedPath, toPath: matchingTargetURL.path)

        let reportC = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportC.succeeded)
        XCTAssertEqual(reportC.restoredStagingDirectories, 1)
        XCTAssertEqual(reportC.restoredItems, 1)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirC.path))

        var matchingStatAfter = Darwin.stat()
        XCTAssertEqual(matchingTargetURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &matchingStatAfter) }, 0)
        XCTAssertEqual(Int(matchingStatAfter.st_mode & 0o7777), 0o444)
        XCTAssertNotEqual(matchingStatAfter.st_flags & UInt32(UF_IMMUTABLE), 0)
        XCTAssertEqual(try Data(contentsOf: matchingTargetURL), matchingBytes)

        // (d) Both `stagedPath` and `originalPath` are `ENOENT`: MUST return failure and retain manifest.
        let missingTargetURL = archiveDir.appendingPathComponent("10-15-00-both-missing.md")
        let stagingDirD = isolatedSupport.appendingPathComponent("\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDirD, withIntermediateDirectories: true)
        let missingManifest = StagedRemovalManifest(
            state: .staging,
            items: [
                StagedRemovalManifest.Item(
                    originalPath: missingTargetURL.path,
                    stagedPath: stagingDirD.appendingPathComponent("item-0").path,
                    stagedName: "item-0",
                    posixMode: 0o644,
                    hadUserImmutableFlag: false,
                    isCrossDeviceDeferred: false,
                    originalDevice: 1,
                    originalInode: 2
                )
            ]
        )
        try JSONEncoder().encode(missingManifest).write(
            to: stagingDirD.appendingPathComponent(StagedFileRemoval.manifestFileName),
            options: .atomic
        )

        let reportD = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertFalse(reportD.succeeded)
        XCTAssertEqual(reportD.unresolvedStagingManifestCount, 1)
        XCTAssertEqual(reportD.pendingItems, 1)
        XCTAssertTrue(fm.fileExists(atPath: stagingDirD.path))
    }

    /// Round 16 P1-2: Owner write-only (`0o200`) regular files — both plain `0o200` and
    /// `0o200` + `UF_IMMUTABLE` — MUST roll back cleanly when SwiftData save fails, restoring
    /// exact `0o200` mode (and `UF_IMMUTABLE` when set), exact bytes, and zero staging remnants.
    func testRollbackRestoresWriteOnly0200RegularFilesWithAndWithoutImmutableFlag() async throws {
        let storeDir = tempRoot.appendingPathComponent("WriteOnly0200RollbackStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("WriteOnly0200RollbackSupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/17", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        let plainWriteOnlyRel = "archive/2026/06/17/11-00-00-writeonly-plain.md"
        let immutableWriteOnlyRel = "archive/2026/06/17/11-00-00-writeonly-immutable.original.md"
        let plainWriteOnlyURL = isolatedSupport.appendingPathComponent(plainWriteOnlyRel)
        let immutableWriteOnlyURL = isolatedSupport.appendingPathComponent(immutableWriteOnlyRel)
        defer {
            isolatedStore.preSaveHookForTesting = nil
            for url in [plainWriteOnlyURL, immutableWriteOnlyURL] {
                _ = url.withUnsafeFileSystemRepresentation { ptr in
                    ptr.map { Darwin.chflags($0, 0) }
                }
                _ = url.withUnsafeFileSystemRepresentation { ptr in
                    ptr.map { Darwin.chmod($0, mode_t(0o644)) }
                }
            }
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        let plainBytes = Data("WRITE_ONLY_0200_PLAIN_ARTIFACT_BYTES".utf8)
        let immutableBytes = Data("WRITE_ONLY_0200_IMMUTABLE_ARTIFACT_BYTES".utf8)
        try plainBytes.write(to: plainWriteOnlyURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o200], ofItemAtPath: plainWriteOnlyURL.path)

        try immutableBytes.write(to: immutableWriteOnlyURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o200, .immutable: true], ofItemAtPath: immutableWriteOnlyURL.path)

        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Write-Only 0o200 Rollback Meeting",
            durationSeconds: 300,
            wordCount: 40,
            markdownPath: plainWriteOnlyRel,
            originalTranscriptPath: immutableWriteOnlyRel
        )
        _ = await isolatedStore.save(meeting)

        enum SimulatedFailure: Error {
            case forcedCommitFailure
        }
        isolatedStore.preSaveHookForTesting = { operation in
            if operation == "main_context_delete_save" {
                throw SimulatedFailure.forcedCommitFailure
            }
        }

        let deleted = await appState.deleteMeetings([meeting])
        isolatedStore.preSaveHookForTesting = nil
        XCTAssertFalse(deleted, "deleteMeetings must return false when SwiftData save fails")
        XCTAssertNotNil(isolatedStore.meetingEntry(id: meeting.id), "Meeting row must survive rollback")

        // Verify zero leftover staging directories or manifests.
        let stagingDirs = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirs, [], "Staging directory and manifest MUST be cleaned up cleanly after 0o200 rollback")

        // Verify plain `0o200` file is restored with exact mode `0o200` and no `UF_IMMUTABLE`.
        var plainStat = Darwin.stat()
        XCTAssertEqual(plainWriteOnlyURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &plainStat) }, 0)
        XCTAssertEqual(plainStat.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(Int(plainStat.st_mode & 0o7777), 0o200, "Plain write-only file MUST keep exact 0o200 mode")
        XCTAssertEqual(plainStat.st_flags & UInt32(UF_IMMUTABLE), 0)

        // Verify `0o200` + `UF_IMMUTABLE` file is restored with exact mode `0o200` AND `UF_IMMUTABLE`.
        var immutableStat = Darwin.stat()
        XCTAssertEqual(immutableWriteOnlyURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &immutableStat) }, 0)
        XCTAssertEqual(immutableStat.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(Int(immutableStat.st_mode & 0o7777), 0o200, "Immutable write-only file MUST keep exact 0o200 mode")
        XCTAssertNotEqual(immutableStat.st_flags & UInt32(UF_IMMUTABLE), 0, "Immutable write-only file MUST keep UF_IMMUTABLE")

        // Temporarily make both readable to confirm exact original bytes survived intact.
        _ = immutableWriteOnlyURL.withUnsafeFileSystemRepresentation { Darwin.chflags($0!, 0) }
        _ = plainWriteOnlyURL.withUnsafeFileSystemRepresentation { Darwin.chmod($0!, mode_t(0o600)) }
        _ = immutableWriteOnlyURL.withUnsafeFileSystemRepresentation { Darwin.chmod($0!, mode_t(0o600)) }
        XCTAssertEqual(try Data(contentsOf: plainWriteOnlyURL), plainBytes)
        XCTAssertEqual(try Data(contentsOf: immutableWriteOnlyURL), immutableBytes)

        await appState.memoryReconciler.shutdown()
    }

    /// Round 16 P1-3:
    /// (a) `stageFile(at:)` MUST reject unsupported file types (directories, FIFOs, etc.) BEFORE
    ///     moving anything or writing any manifest entry, so `deleteMeetings` fails safely (`false`)
    ///     with directories + contents (and FIFOs) completely untouched at `originalPath` and zero
    ///     staging remnants;
    /// (b) `reconcileStagedRemovals` MUST cleanly restore any non-regular entry (such as a directory)
    ///     that was already staged in an earlier `.staging` manifest via `RENAME_EXCL`.
    func testStageFileRejectsUnsupportedTypesBeforeStagingAndRollbackRestoresAlreadyStagedDirectory() async throws {
        let storeDir = tempRoot.appendingPathComponent("UnsupportedTypeStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("UnsupportedTypeSupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/18", isDirectory: true)
        let recordingsDir = isolatedSupport.appendingPathComponent("recordings", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        // (a1) Meeting `audioPath` points at a directory containing a file, alongside a normal `markdownPath`.
        let mdDirRel = "archive/2026/06/18/12-00-00-dir-audio.md"
        let mdDirURL = isolatedSupport.appendingPathComponent(mdDirRel)
        let mdDirBytes = Data("NORMAL_MARKDOWN_ROLLED_BACK_WHEN_DIR_REJECTED".utf8)
        try mdDirBytes.write(to: mdDirURL, options: .atomic)

        let audioDirRel = "recordings/stale-audio-directory"
        let audioDirURL = isolatedSupport.appendingPathComponent(audioDirRel, isDirectory: true)
        let nestedFileURL = audioDirURL.appendingPathComponent("important-user-file.txt")
        let nestedFileBytes = Data("USER_DIRECTORY_CONTENTS_MUST_STAY_UNTOUCHED".utf8)
        try fm.createDirectory(at: audioDirURL, withIntermediateDirectories: true)
        try nestedFileBytes.write(to: nestedFileURL, options: .atomic)

        let dirMeeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "Directory Audio Path Meeting",
            durationSeconds: 300,
            wordCount: 30,
            markdownPath: mdDirRel,
            audioPath: audioDirRel
        )
        _ = await isolatedStore.save(dirMeeting)

        let deletedDir = await appState.deleteMeetings([dirMeeting])
        XCTAssertFalse(deletedDir, "deleteMeetings MUST fail safely when an artifact path is a directory")
        XCTAssertNotNil(isolatedStore.meetingEntry(id: dirMeeting.id))
        var isDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: audioDirURL.path, isDirectory: &isDir) && isDir.boolValue)
        XCTAssertEqual(try Data(contentsOf: nestedFileURL), nestedFileBytes)
        XCTAssertEqual(try Data(contentsOf: mdDirURL), mdDirBytes, "Previously staged markdown MUST roll back intact")
        let stagingDirsAfterDir = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirsAfterDir, [], "Zero staging remnants may remain after directory rejection")

        // Direct `stageFile` check confirms descriptive `StagedFileRemovalError.unsupportedArtifactFileType`.
        let directDirStaging = StagedFileRemoval(appSupportRoot: isolatedSupport)
        XCTAssertThrowsError(try directDirStaging.stageFile(at: audioDirURL)) { error in
            XCTAssertEqual(
                error as? StagedFileRemovalError,
                .unsupportedArtifactFileType(path: audioDirURL.path, fileTypeDescription: "directory")
            )
        }
        XCTAssertNil(directDirStaging.currentStagingDirectoryURLForTesting)

        // (a2) Meeting `audioPath` points at a real POSIX FIFO.
        let fifoRel = "recordings/stale-audio-fifo.pipe"
        let fifoURL = isolatedSupport.appendingPathComponent(fifoRel)
        let mkfifoRC = fifoURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.mkfifo(ptr, mode_t(0o644))
        }
        XCTAssertEqual(mkfifoRC, 0)

        let fifoMeeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "FIFO Audio Path Meeting",
            durationSeconds: 300,
            wordCount: 25,
            audioPath: fifoRel
        )
        _ = await isolatedStore.save(fifoMeeting)

        let deletedFIFO = await appState.deleteMeetings([fifoMeeting])
        XCTAssertFalse(deletedFIFO, "deleteMeetings MUST fail safely when an artifact path is a FIFO")
        XCTAssertNotNil(isolatedStore.meetingEntry(id: fifoMeeting.id))
        var fifoStat = Darwin.stat()
        XCTAssertEqual(fifoURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &fifoStat) }, 0)
        XCTAssertEqual(fifoStat.st_mode & S_IFMT, S_IFIFO, "FIFO MUST remain completely untouched at originalPath")
        let stagingDirsAfterFIFO = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirsAfterFIFO, [], "Zero staging remnants may remain after FIFO rejection")

        let directFIFOStaging = StagedFileRemoval(appSupportRoot: isolatedSupport)
        XCTAssertThrowsError(try directFIFOStaging.stageFile(at: fifoURL)) { error in
            XCTAssertEqual(
                error as? StagedFileRemovalError,
                .unsupportedArtifactFileType(path: fifoURL.path, fileTypeDescription: "FIFO")
            )
        }
        XCTAssertNil(directFIFOStaging.currentStagingDirectoryURLForTesting)

        // (b) Seed an earlier `.staging` manifest whose `stagedPath` is an already-staged directory
        //     containing a file, run `reconcileStagedRemovals`, and assert clean restoration via `RENAME_EXCL`.
        let seededStagingDir = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        let stagedDirURL = seededStagingDir.appendingPathComponent("item-0", isDirectory: true)
        let stagedInnerFileURL = stagedDirURL.appendingPathComponent("nested-payload.bin")
        let stagedInnerBytes = Data("ALREADY_STAGED_DIRECTORY_PAYLOAD_MUST_RESTORE".utf8)
        try fm.createDirectory(at: stagedDirURL, withIntermediateDirectories: true)
        try stagedInnerBytes.write(to: stagedInnerFileURL, options: .atomic)

        let restoredDirOriginalURL = recordingsDir.appendingPathComponent("restored-from-earlier-manifest")
        let seededManifest = StagedRemovalManifest(
            state: .staging,
            items: [
                StagedRemovalManifest.Item(
                    originalPath: restoredDirOriginalURL.path,
                    stagedPath: stagedDirURL.path,
                    stagedName: "item-0",
                    posixMode: 0o755,
                    hadUserImmutableFlag: false,
                    isCrossDeviceDeferred: false
                )
            ]
        )
        try JSONEncoder().encode(seededManifest).write(
            to: seededStagingDir.appendingPathComponent(StagedFileRemoval.manifestFileName),
            options: .atomic
        )

        let reconcileReport = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reconcileReport.succeeded, "Already-staged directory MUST roll back cleanly via RENAME_EXCL")
        XCTAssertEqual(reconcileReport.restoredStagingDirectories, 1)
        XCTAssertEqual(reconcileReport.restoredItems, 1)
        XCTAssertEqual(reconcileReport.pendingItems, 0)
        XCTAssertFalse(fm.fileExists(atPath: seededStagingDir.path))
        var restoredIsDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: restoredDirOriginalURL.path, isDirectory: &restoredIsDir) && restoredIsDir.boolValue)
        XCTAssertEqual(
            try Data(contentsOf: restoredDirOriginalURL.appendingPathComponent("nested-payload.bin")),
            stagedInnerBytes
        )

        await appState.memoryReconciler.shutdown()
    }

    /// Round 17 P1-1: Missing-stage retry (`stagedPath` is `ENOENT`) MUST restore `UF_IMMUTABLE`
    /// on a write-only (`0o200`) regular file whose `(originalDevice, originalInode)` matches the
    /// persisted manifest item — without failing with `EACCES` on `open(O_RDONLY)` and while
    /// keeping mode `0o200` intact (never making it readable). Also verifies a different-inode
    /// `0o200` replacement is retired cleanly untouched.
    func testMissingStageRetryRestoresImmutableFlagOnWriteOnly0200RegularFile() async throws {
        let isolatedSupport = tempRoot.appendingPathComponent("MissingStageWriteOnly0200Support", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/19", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let matchingURL = archiveDir.appendingPathComponent("09-00-00-writeonly-retry.original.md")
        let replacedURL = archiveDir.appendingPathComponent("09-05-00-writeonly-replaced.original.md")
        defer {
            for url in [matchingURL, replacedURL] {
                _ = url.withUnsafeFileSystemRepresentation { ptr in
                    ptr.map { Darwin.chflags($0, 0) }
                }
                _ = url.withUnsafeFileSystemRepresentation { ptr in
                    ptr.map { Darwin.chmod($0, mode_t(0o644)) }
                }
            }
        }

        // (a) Matching `(originalDevice, originalInode)` with mode `0o200` and `UF_IMMUTABLE` clear.
        let matchingBytes = Data("WRITE_ONLY_0200_MISSING_STAGE_RETRY_BYTES".utf8)
        try matchingBytes.write(to: matchingURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o200, .immutable: true], ofItemAtPath: matchingURL.path)

        var preStageStat = Darwin.stat()
        XCTAssertEqual(matchingURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &preStageStat) }, 0)

        let stagingDirA: URL
        do {
            let staging = StagedFileRemoval(appSupportRoot: isolatedSupport)
            try staging.stageFile(at: matchingURL)
            stagingDirA = try XCTUnwrap(staging.currentStagingDirectoryURLForTesting)
        }
        let manifestURLA = stagingDirA.appendingPathComponent(StagedFileRemoval.manifestFileName)
        let manifestA = try JSONDecoder().decode(StagedRemovalManifest.self, from: Data(contentsOf: manifestURLA))
        let itemA = try XCTUnwrap(manifestA.items.first)
        XCTAssertEqual(itemA.posixMode, 0o200)
        XCTAssertTrue(itemA.hadUserImmutableFlag)

        // Simulate crash right after `renamex_np` restored the exact inode back to `originalPath`
        // BEFORE `fchflags(fd, ... | UF_IMMUTABLE)`: `stagedPath` is gone, `originalPath` is the
        // exact same `(st_dev, st_ino)` with mode `0o200` and `UF_IMMUTABLE == 0`.
        let stagedURLA = URL(fileURLWithPath: itemA.stagedPath)
        let moveBackRC = stagedURLA.withUnsafeFileSystemRepresentation { src in
            matchingURL.withUnsafeFileSystemRepresentation { dst in
                Darwin.renamex_np(src!, dst!, UInt32(RENAME_EXCL))
            }
        }
        XCTAssertEqual(moveBackRC, 0)
        XCTAssertFalse(fm.fileExists(atPath: itemA.stagedPath))

        var preRetryStat = Darwin.stat()
        XCTAssertEqual(matchingURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &preRetryStat) }, 0)
        XCTAssertEqual(preRetryStat.st_dev, preStageStat.st_dev)
        XCTAssertEqual(preRetryStat.st_ino, preStageStat.st_ino)
        XCTAssertEqual(Int(preRetryStat.st_mode & 0o7777), 0o200)
        XCTAssertEqual(preRetryStat.st_flags & UInt32(UF_IMMUTABLE), 0)

        let reportA = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportA.succeeded, "Missing-stage retry on 0o200 regular file MUST succeed without EACCES")
        XCTAssertEqual(reportA.restoredStagingDirectories, 1)
        XCTAssertEqual(reportA.restoredItems, 1)
        XCTAssertEqual(reportA.pendingItems, 0)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirA.path))

        var postRetryStat = Darwin.stat()
        XCTAssertEqual(matchingURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &postRetryStat) }, 0)
        XCTAssertEqual(postRetryStat.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(postRetryStat.st_dev, preStageStat.st_dev)
        XCTAssertEqual(postRetryStat.st_ino, preStageStat.st_ino)
        XCTAssertEqual(Int(postRetryStat.st_mode & 0o7777), 0o200, "Mode MUST remain exact 0o200")
        XCTAssertNotEqual(
            postRetryStat.st_flags & UInt32(UF_IMMUTABLE),
            0,
            "UF_IMMUTABLE MUST be restored on 0o200 regular file during missing-stage retry"
        )

        // Confirm exact original bytes survived untouched.
        _ = matchingURL.withUnsafeFileSystemRepresentation { Darwin.chflags($0!, 0) }
        _ = matchingURL.withUnsafeFileSystemRepresentation { Darwin.chmod($0!, mode_t(0o600)) }
        XCTAssertEqual(try Data(contentsOf: matchingURL), matchingBytes)

        // (b) Replacement `0o200` file with a DIFFERENT inode MUST NOT receive `UF_IMMUTABLE`.
        let originalBytesB = Data("ORIGINAL_0200_REPLACED".utf8)
        let replacementBytesB = Data("REPLACEMENT_0200_NEW_INODE".utf8)
        try originalBytesB.write(to: replacedURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o200, .immutable: true], ofItemAtPath: replacedURL.path)

        let stagingDirB: URL
        do {
            let staging = StagedFileRemoval(appSupportRoot: isolatedSupport)
            try staging.stageFile(at: replacedURL)
            stagingDirB = try XCTUnwrap(staging.currentStagingDirectoryURLForTesting)
        }
        let manifestB = try JSONDecoder().decode(
            StagedRemovalManifest.self,
            from: Data(contentsOf: stagingDirB.appendingPathComponent(StagedFileRemoval.manifestFileName))
        )
        let itemB = try XCTUnwrap(manifestB.items.first)
        try fm.removeItem(atPath: itemB.stagedPath)
        try replacementBytesB.write(to: replacedURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o200], ofItemAtPath: replacedURL.path)

        let reportB = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportB.succeeded)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirB.path))
        var postReplacedStat = Darwin.stat()
        XCTAssertEqual(replacedURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &postReplacedStat) }, 0)
        XCTAssertEqual(Int(postReplacedStat.st_mode & 0o7777), 0o200)
        XCTAssertEqual(
            postReplacedStat.st_flags & UInt32(UF_IMMUTABLE),
            0,
            "Different-inode 0o200 replacement MUST NOT get UF_IMMUTABLE applied"
        )
    }

    /// Round 17 P1-2: A populated directory substituted at `originalPath` between pre-check `lstat`
    /// and staging `rename(2)` MUST NEVER be moved-and-retained as a regular staged deletion or
    /// recursively deleted during finalization:
    /// (a) Primary rename path with free slot: immediately reverts via `renamex_np(RENAME_EXCL)`,
    ///     aborts deletion cleanly, rolls back previously staged files, leaves zero staging remnants;
    /// (b) Sibling rename path (`simulateEXDEV`) with free slot: also enforces post-rename check,
    ///     immediately reverts via `renamex_np(RENAME_EXCL)`, leaves zero sibling/staging remnants;
    /// (c) `EEXIST` collision right after `rename`: retains the swapped directory in `.staging`
    ///     manifest with its actual `(st_dev, st_ino)` so recovery preserves both the colliding
    ///     occupant and the swapped directory, then restores the directory once the slot clears;
    /// (d) Defense-in-depth non-recursive finalization (`Darwin.unlink` + `Darwin.rmdir`): a
    ///     `.committed` manifest pointing at a directory MUST refuse to delete it and leave all
    ///     nested contents intact.
    func testDirectorySubstitutedBeforeStageRenameIsRevertedOrPreservedAndNeverRecursivelyDeleted() async throws {
        let storeDir = tempRoot.appendingPathComponent("DirSwapTOCTOUStore", isDirectory: true)
        let isolatedSupport = tempRoot.appendingPathComponent("DirSwapTOCTOUSupport", isDirectory: true)
        let archiveDir = isolatedSupport.appendingPathComponent("archive/2026/06/20", isDirectory: true)
        let recordingsDir = isolatedSupport.appendingPathComponent("recordings", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedStore.appSupportRootOverrideForTesting = isolatedSupport
        await isolatedStore.setup()
        XCTAssertTrue(isolatedStore.isReady)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            StagedFileRemoval.renameBehaviorForTesting = nil
            StagedFileRemoval.beforeStageRenameForTesting = nil
            StagedFileRemoval.afterStageRenameForTesting = nil
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? fm.removeItem(at: derivedPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedSupport),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedSupport),
            recoveryStore: RecoveryStore(rootURL: isolatedSupport)
        )

        // (a) Primary rename path: populated directory swapped in right before `rename(2)` with free slot.
        let mdRelA = "archive/2026/06/20/10-00-00-toctou-primary.md"
        let audioRelA = "recordings/10-00-00-toctou-primary.m4a"
        let mdURLA = isolatedSupport.appendingPathComponent(mdRelA)
        let audioURLA = isolatedSupport.appendingPathComponent(audioRelA)
        let mdBytesA = Data("VALID_MARKDOWN_BEFORE_DIR_SWAP_PRIMARY".utf8)
        let nestedBytesA = Data("POPULATED_DIR_CONTENT_PRIMARY_SWAP_MUST_SURVIVE".utf8)
        try mdBytesA.write(to: mdURLA, options: .atomic)
        try Data("ORIGINAL_AUDIO_BEFORE_SWAP".utf8).write(to: audioURLA, options: .atomic)

        let meetingA = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "TOCTOU Primary Dir Swap Meeting",
            durationSeconds: 300,
            wordCount: 30,
            markdownPath: mdRelA,
            audioPath: audioRelA
        )
        _ = await isolatedStore.save(meetingA)

        let swappedPrimary = LockedFlag()
        StagedFileRemoval.beforeStageRenameForTesting = { originalURL, _ in
            guard originalURL.standardizedFileURL.path == audioURLA.standardizedFileURL.path else { return }
            try FileManager.default.removeItem(at: originalURL)
            try FileManager.default.createDirectory(at: originalURL, withIntermediateDirectories: true)
            try nestedBytesA.write(
                to: originalURL.appendingPathComponent("precious-note.txt"),
                options: .atomic
            )
            swappedPrimary.set()
        }

        let deletedA = await appState.deleteMeetings([meetingA])
        StagedFileRemoval.beforeStageRenameForTesting = nil
        XCTAssertTrue(swappedPrimary.isSet, "beforeStageRenameForTesting must have swapped in directory")
        XCTAssertFalse(deletedA, "deleteMeetings MUST abort when a directory is substituted before primary rename")
        XCTAssertNotNil(isolatedStore.meetingEntry(id: meetingA.id))
        XCTAssertEqual(try Data(contentsOf: mdURLA), mdBytesA, "Previously staged markdown MUST roll back intact")
        var isDirA: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: audioURLA.path, isDirectory: &isDirA) && isDirA.boolValue)
        XCTAssertEqual(
            try Data(contentsOf: audioURLA.appendingPathComponent("precious-note.txt")),
            nestedBytesA,
            "Swapped directory and its contents MUST be immediately restored untouched at originalPath"
        )
        let stagingDirsAfterA = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirsAfterA, [], "Zero staging remnants may remain after clean immediate revert")

        // (b) Sibling rename path (`simulateEXDEV`): populated directory swapped in right before sibling `rename(2)`.
        let mdRelB = "archive/2026/06/20/10-05-00-toctou-sibling.md"
        let audioRelB = "recordings/10-05-00-toctou-sibling.m4a"
        let mdURLB = isolatedSupport.appendingPathComponent(mdRelB)
        let audioURLB = isolatedSupport.appendingPathComponent(audioRelB)
        let mdBytesB = Data("VALID_MARKDOWN_BEFORE_DIR_SWAP_SIBLING".utf8)
        let nestedBytesB = Data("POPULATED_DIR_CONTENT_SIBLING_SWAP_MUST_SURVIVE".utf8)
        try mdBytesB.write(to: mdURLB, options: .atomic)
        try Data("ORIGINAL_AUDIO_BEFORE_SIBLING_SWAP".utf8).write(to: audioURLB, options: .atomic)

        let meetingB = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "TOCTOU Sibling Dir Swap Meeting",
            durationSeconds: 300,
            wordCount: 30,
            markdownPath: mdRelB,
            audioPath: audioRelB
        )
        _ = await isolatedStore.save(meetingB)

        let swappedSibling = LockedFlag()
        StagedFileRemoval.renameBehaviorForTesting = { originalURL, _ in
            originalURL.standardizedFileURL.path == audioURLB.standardizedFileURL.path ? .simulateEXDEV : .normal
        }
        StagedFileRemoval.beforeStageRenameForTesting = { originalURL, _ in
            guard originalURL.standardizedFileURL.path == audioURLB.standardizedFileURL.path else { return }
            try FileManager.default.removeItem(at: originalURL)
            try FileManager.default.createDirectory(at: originalURL, withIntermediateDirectories: true)
            try nestedBytesB.write(
                to: originalURL.appendingPathComponent("sibling-precious.txt"),
                options: .atomic
            )
            swappedSibling.set()
        }

        let deletedB = await appState.deleteMeetings([meetingB])
        StagedFileRemoval.renameBehaviorForTesting = nil
        StagedFileRemoval.beforeStageRenameForTesting = nil
        XCTAssertTrue(swappedSibling.isSet)
        XCTAssertFalse(deletedB, "deleteMeetings MUST abort when a directory is substituted before sibling rename")
        XCTAssertNotNil(isolatedStore.meetingEntry(id: meetingB.id))
        XCTAssertEqual(try Data(contentsOf: mdURLB), mdBytesB)
        var isDirB: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: audioURLB.path, isDirectory: &isDirB) && isDirB.boolValue)
        XCTAssertEqual(
            try Data(contentsOf: audioURLB.appendingPathComponent("sibling-precious.txt")),
            nestedBytesB
        )
        let siblingRemnantsB = try fm.contentsOfDirectory(at: recordingsDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.siblingStagingPrefix) }
        XCTAssertEqual(siblingRemnantsB, [])
        let stagingDirsAfterB = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirsAfterB, [])

        // (c) `EEXIST` collision retention: populated directory swapped in before `rename(2)`, AND
        //     another process immediately places a new file at `originalPath` before revert `renamex_np`.
        let mdRelC = "archive/2026/06/20/10-10-00-toctou-eexist.md"
        let audioRelC = "recordings/10-10-00-toctou-eexist.m4a"
        let mdURLC = isolatedSupport.appendingPathComponent(mdRelC)
        let audioURLC = isolatedSupport.appendingPathComponent(audioRelC)
        let mdBytesC = Data("VALID_MARKDOWN_BEFORE_EEXIST_DIR_SWAP".utf8)
        let nestedBytesC = Data("POPULATED_DIR_EEXIST_MUST_BE_RETAINED_AND_RESTORED".utf8)
        let collidingFileBytesC = Data("CONCURRENT_OCCUPANT_CAUSING_EEXIST_ON_REVERT".utf8)
        try mdBytesC.write(to: mdURLC, options: .atomic)
        try Data("ORIGINAL_AUDIO_BEFORE_EEXIST_SWAP".utf8).write(to: audioURLC, options: .atomic)

        let meetingC = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            endedAt: Date().addingTimeInterval(300),
            customTitle: "TOCTOU EEXIST Dir Retention Meeting",
            durationSeconds: 300,
            wordCount: 30,
            markdownPath: mdRelC,
            audioPath: audioRelC
        )
        _ = await isolatedStore.save(meetingC)

        let swappedDirDeviceBox = LockedValue<UInt64>(0)
        let swappedDirInodeBox = LockedValue<UInt64>(0)
        StagedFileRemoval.beforeStageRenameForTesting = { originalURL, _ in
            guard originalURL.standardizedFileURL.path == audioURLC.standardizedFileURL.path else { return }
            try FileManager.default.removeItem(at: originalURL)
            try FileManager.default.createDirectory(at: originalURL, withIntermediateDirectories: true)
            try nestedBytesC.write(
                to: originalURL.appendingPathComponent("nested-eexist.txt"),
                options: .atomic
            )
            var swappedStat = Darwin.stat()
            XCTAssertEqual(originalURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &swappedStat) }, 0)
            swappedDirDeviceBox.set(UInt64(UInt32(bitPattern: swappedStat.st_dev)))
            swappedDirInodeBox.set(UInt64(swappedStat.st_ino))
        }
        StagedFileRemoval.afterStageRenameForTesting = { originalURL, _ in
            guard originalURL.standardizedFileURL.path == audioURLC.standardizedFileURL.path else { return }
            try? collidingFileBytesC.write(to: originalURL, options: .atomic)
        }

        let deletedC = await appState.deleteMeetings([meetingC])
        StagedFileRemoval.beforeStageRenameForTesting = nil
        StagedFileRemoval.afterStageRenameForTesting = nil
        XCTAssertFalse(deletedC, "deleteMeetings MUST abort cleanly on post-rename directory swap + EEXIST")
        XCTAssertNotNil(isolatedStore.meetingEntry(id: meetingC.id))
        XCTAssertEqual(try Data(contentsOf: mdURLC), mdBytesC, "Previously staged markdown MUST roll back intact")
        XCTAssertEqual(
            try Data(contentsOf: audioURLC),
            collidingFileBytesC,
            "Concurrent occupant at originalPath MUST remain untouched on EEXIST"
        )

        let stagingDirsAfterC = try fm.contentsOfDirectory(at: isolatedSupport, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(StagedFileRemoval.stagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirsAfterC.count, 1, "Staging manifest MUST be retained on EEXIST collision")
        let stagingDirC = try XCTUnwrap(stagingDirsAfterC.first)
        let manifestC = try JSONDecoder().decode(
            StagedRemovalManifest.self,
            from: Data(contentsOf: stagingDirC.appendingPathComponent(StagedFileRemoval.manifestFileName))
        )
        XCTAssertEqual(manifestC.state, .staging)
        XCTAssertEqual(manifestC.items.count, 1)
        let retainedItemC = try XCTUnwrap(manifestC.items.first)
        XCTAssertEqual(retainedItemC.originalDevice, swappedDirDeviceBox.get())
        XCTAssertEqual(retainedItemC.originalInode, swappedDirInodeBox.get())
        XCTAssertFalse(retainedItemC.hadUserImmutableFlag)
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: retainedItemC.stagedPath).appendingPathComponent("nested-eexist.txt")),
            nestedBytesC,
            "Swapped directory contents MUST remain safely preserved in staging until slot clears"
        )

        // Once the colliding file is removed, launch reconciliation restores the populated directory cleanly.
        try fm.removeItem(at: audioURLC)
        let recoveredC = await appState.reconcileMeetingArtifactsOnLaunch()
        XCTAssertTrue(recoveredC.succeeded)
        XCTAssertEqual(recoveredC.restoredStagingDirectories, 1)
        XCTAssertEqual(recoveredC.restoredItems, 1)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirC.path))
        var isDirC: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: audioURLC.path, isDirectory: &isDirC) && isDirC.boolValue)
        XCTAssertEqual(
            try Data(contentsOf: audioURLC.appendingPathComponent("nested-eexist.txt")),
            nestedBytesC
        )

        // (d) Defense-in-depth non-recursive finalization: a `.committed` manifest pointing at a
        //     directory MUST refuse to recursively delete it (`Darwin.unlink` / `Darwin.rmdir` only).
        let committedStagingDir = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        let stagedDirD = committedStagingDir.appendingPathComponent("item-0", isDirectory: true)
        let protectedNestedFileD = stagedDirD.appendingPathComponent("must-not-be-deleted.txt")
        let protectedNestedBytesD = Data("NON_RECURSIVE_FINALIZATION_MUST_NEVER_DELETE_DIR_CONTENTS".utf8)
        try fm.createDirectory(at: stagedDirD, withIntermediateDirectories: true)
        try protectedNestedBytesD.write(to: protectedNestedFileD, options: .atomic)

        let committedDirManifest = StagedRemovalManifest(
            state: .committed,
            items: [
                StagedRemovalManifest.Item(
                    originalPath: recordingsDir.appendingPathComponent("committed-dir-target").path,
                    stagedPath: stagedDirD.path,
                    stagedName: "item-0",
                    posixMode: 0o755,
                    hadUserImmutableFlag: false,
                    isCrossDeviceDeferred: false
                )
            ]
        )
        try JSONEncoder().encode(committedDirManifest).write(
            to: committedStagingDir.appendingPathComponent(StagedFileRemoval.manifestFileName),
            options: .atomic
        )

        let reportD = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertFalse(reportD.succeeded, "Non-recursive finalization MUST refuse to delete a staged directory")
        XCTAssertEqual(reportD.unresolvedCommittedManifestCount, 1)
        XCTAssertTrue(fm.fileExists(atPath: committedStagingDir.path))
        XCTAssertEqual(
            try Data(contentsOf: protectedNestedFileD),
            protectedNestedBytesD,
            "Populated directory inside committed staging MUST NEVER be recursively deleted"
        )

        await appState.memoryReconciler.shutdown()
    }

    /// Round 17 P1-3: Legacy immutable directories (`S_IFDIR` with `hadUserImmutableFlag == true`)
    /// MUST restore the directory, its nested contents, AND its `UF_IMMUTABLE` flag on BOTH:
    /// (a) Normal rollback (staged directory present -> pinned `dirFD` across `renamex_np` + `fchflags`);
    /// (b) Missing-stage retry (`stagedPath` is `ENOENT`, `originalPath` matches `(originalDevice, originalInode)`);
    /// (c) Missing-stage retry with mismatching `(originalDevice, originalInode)` leaves replacement
    ///     directory untouched without setting `UF_IMMUTABLE`.
    func testLegacyImmutableDirectoryRollbackAndMissingStageRetryRestoreImmutableFlag() async throws {
        let isolatedSupport = tempRoot.appendingPathComponent("LegacyImmutableDirSupport", isDirectory: true)
        let recordingsDir = isolatedSupport.appendingPathComponent("recordings", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)

        let normalDirURL = recordingsDir.appendingPathComponent("legacy-immutable-dir-normal")
        let retryDirURL = recordingsDir.appendingPathComponent("legacy-immutable-dir-retry")
        let mismatchDirURL = recordingsDir.appendingPathComponent("legacy-immutable-dir-mismatch")
        defer {
            for url in [normalDirURL, retryDirURL, mismatchDirURL] {
                _ = url.withUnsafeFileSystemRepresentation { ptr in
                    ptr.map { Darwin.chflags($0, 0) }
                }
                _ = url.withUnsafeFileSystemRepresentation { ptr in
                    ptr.map { Darwin.chmod($0, mode_t(0o755)) }
                }
            }
        }

        // (a) Normal rollback of a legacy staged directory with `hadUserImmutableFlag == true`
        //     and read-only `0o555` mode (verifying cross-parent rename + mode + UF_IMMUTABLE).
        let stagingDirA = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        let stagedDirA = stagingDirA.appendingPathComponent("item-0", isDirectory: true)
        let nestedFileBytesA = Data("LEGACY_IMMUTABLE_DIR_NORMAL_ROLLBACK_PAYLOAD".utf8)
        try fm.createDirectory(at: stagedDirA, withIntermediateDirectories: true)
        try nestedFileBytesA.write(
            to: stagedDirA.appendingPathComponent("legacy-secret.txt"),
            options: .atomic
        )
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stagedDirA.path)

        var stagedStatA = Darwin.stat()
        XCTAssertEqual(stagedDirA.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &stagedStatA) }, 0)

        let manifestA = StagedRemovalManifest(
            state: .staging,
            items: [
                StagedRemovalManifest.Item(
                    originalPath: normalDirURL.path,
                    stagedPath: stagedDirA.path,
                    stagedName: "item-0",
                    posixMode: 0o555,
                    hadUserImmutableFlag: true,
                    isCrossDeviceDeferred: false,
                    originalDevice: UInt64(UInt32(bitPattern: stagedStatA.st_dev)),
                    originalInode: UInt64(stagedStatA.st_ino)
                )
            ]
        )
        try JSONEncoder().encode(manifestA).write(
            to: stagingDirA.appendingPathComponent(StagedFileRemoval.manifestFileName),
            options: .atomic
        )

        let reportA = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportA.succeeded, "Legacy immutable directory rollback MUST succeed")
        XCTAssertEqual(reportA.restoredStagingDirectories, 1)
        XCTAssertEqual(reportA.restoredItems, 1)
        XCTAssertEqual(reportA.pendingItems, 0)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirA.path))

        var restoredStatA = Darwin.stat()
        XCTAssertEqual(normalDirURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &restoredStatA) }, 0)
        XCTAssertEqual(restoredStatA.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(restoredStatA.st_ino, stagedStatA.st_ino)
        XCTAssertEqual(Int(restoredStatA.st_mode & 0o7777), 0o555)
        XCTAssertNotEqual(
            restoredStatA.st_flags & UInt32(UF_IMMUTABLE),
            0,
            "Legacy immutable directory MUST have UF_IMMUTABLE restored after rollback"
        )
        XCTAssertEqual(
            try Data(contentsOf: normalDirURL.appendingPathComponent("legacy-secret.txt")),
            nestedFileBytesA
        )

        // (b) Missing-stage retry (`stagedPath` is `ENOENT`) for a legacy directory matching
        //     `(originalDevice, originalInode)` with `UF_IMMUTABLE` still cleared.
        let nestedFileBytesB = Data("LEGACY_IMMUTABLE_DIR_MISSING_STAGE_RETRY_PAYLOAD".utf8)
        try fm.createDirectory(at: retryDirURL, withIntermediateDirectories: true)
        try nestedFileBytesB.write(
            to: retryDirURL.appendingPathComponent("retry-secret.txt"),
            options: .atomic
        )
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: retryDirURL.path)

        var preRetryStatB = Darwin.stat()
        XCTAssertEqual(retryDirURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &preRetryStatB) }, 0)
        XCTAssertEqual(preRetryStatB.st_flags & UInt32(UF_IMMUTABLE), 0)

        let stagingDirB = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: stagingDirB, withIntermediateDirectories: true)
        let manifestB = StagedRemovalManifest(
            state: .staging,
            items: [
                StagedRemovalManifest.Item(
                    originalPath: retryDirURL.path,
                    stagedPath: stagingDirB.appendingPathComponent("item-0").path,
                    stagedName: "item-0",
                    posixMode: 0o755,
                    hadUserImmutableFlag: true,
                    isCrossDeviceDeferred: false,
                    originalDevice: UInt64(UInt32(bitPattern: preRetryStatB.st_dev)),
                    originalInode: UInt64(preRetryStatB.st_ino)
                )
            ]
        )
        try JSONEncoder().encode(manifestB).write(
            to: stagingDirB.appendingPathComponent(StagedFileRemoval.manifestFileName),
            options: .atomic
        )

        let reportB = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportB.succeeded, "Missing-stage retry on matching legacy directory MUST succeed")
        XCTAssertEqual(reportB.restoredStagingDirectories, 1)
        XCTAssertEqual(reportB.restoredItems, 1)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirB.path))

        var postRetryStatB = Darwin.stat()
        XCTAssertEqual(retryDirURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &postRetryStatB) }, 0)
        XCTAssertEqual(postRetryStatB.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(postRetryStatB.st_ino, preRetryStatB.st_ino)
        XCTAssertEqual(Int(postRetryStatB.st_mode & 0o7777), 0o755)
        XCTAssertNotEqual(
            postRetryStatB.st_flags & UInt32(UF_IMMUTABLE),
            0,
            "Missing-stage retry MUST restore UF_IMMUTABLE on matching legacy directory"
        )
        XCTAssertEqual(
            try Data(contentsOf: retryDirURL.appendingPathComponent("retry-secret.txt")),
            nestedFileBytesB
        )

        // (c) Missing-stage retry when `originalPath` is a directory with a DIFFERENT inode:
        //     MUST NOT apply `UF_IMMUTABLE` and MUST retire manifest cleanly.
        try fm.createDirectory(at: mismatchDirURL, withIntermediateDirectories: true)
        var mismatchStatBefore = Darwin.stat()
        XCTAssertEqual(mismatchDirURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &mismatchStatBefore) }, 0)

        let stagingDirC = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: stagingDirC, withIntermediateDirectories: true)
        let manifestC = StagedRemovalManifest(
            state: .staging,
            items: [
                StagedRemovalManifest.Item(
                    originalPath: mismatchDirURL.path,
                    stagedPath: stagingDirC.appendingPathComponent("item-0").path,
                    stagedName: "item-0",
                    posixMode: 0o555,
                    hadUserImmutableFlag: true,
                    isCrossDeviceDeferred: false,
                    originalDevice: UInt64(UInt32(bitPattern: mismatchStatBefore.st_dev)),
                    originalInode: UInt64(mismatchStatBefore.st_ino) &+ 1
                )
            ]
        )
        try JSONEncoder().encode(manifestC).write(
            to: stagingDirC.appendingPathComponent(StagedFileRemoval.manifestFileName),
            options: .atomic
        )

        let reportC = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportC.succeeded)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirC.path))
        var mismatchStatAfter = Darwin.stat()
        XCTAssertEqual(mismatchDirURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &mismatchStatAfter) }, 0)
        XCTAssertEqual(
            mismatchStatAfter.st_flags & UInt32(UF_IMMUTABLE),
            0,
            "Different-inode directory MUST NOT receive UF_IMMUTABLE on missing-stage retry"
        )
    }

    /// Round 18 P1-1: If the process crashes after staging `rename(2)` moved a substituted
    /// populated `0o755` non-immutable directory (before `verifyPostStageRenameOrRevert` ran),
    /// the manifest still carries the original `0o400` + `UF_IMMUTABLE` file's
    /// `(originalDevice, originalInode)` and metadata. Crash recovery MUST detect the
    /// `(st_dev, st_ino)` mismatch, restore the substituted directory via `renamex_np(RENAME_EXCL)`
    /// with its own untouched `0o755` non-immutable metadata, and retain it on `EEXIST` collision.
    func testCrashRecoverySubstitutedDirectoryDoesNotReceiveOriginalFileModeOrImmutableFlag() async throws {
        let isolatedSupport = tempRoot.appendingPathComponent("SubstitutedDirCrashRecoverySupport", isDirectory: true)
        let recordingsDir = isolatedSupport.appendingPathComponent("recordings", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)

        // (a) Free slot at `originalPath`: restore substituted directory untouched.
        let originalPathA = recordingsDir.appendingPathComponent("substituted-dir-free-slot")
        let sentinelFileA = recordingsDir.appendingPathComponent("original-file-sentinel-a.m4a")
        try Data("ORIGINAL_IMMUTABLE_FILE_SENTINEL_A".utf8).write(to: sentinelFileA, options: .atomic)
        var origFileStatA = Darwin.stat()
        XCTAssertEqual(sentinelFileA.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &origFileStatA) }, 0)
        try fm.removeItem(at: sentinelFileA)

        let stagingDirA = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        let stagedDirA = stagingDirA.appendingPathComponent("item-0", isDirectory: true)
        let childPayloadA = Data("SUBSTITUTED_POPULATED_DIR_CHILD_FREE_SLOT".utf8)
        try fm.createDirectory(at: stagedDirA, withIntermediateDirectories: true)
        try childPayloadA.write(to: stagedDirA.appendingPathComponent("child.txt"), options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stagedDirA.path)

        var stagedDirStatA = Darwin.stat()
        XCTAssertEqual(stagedDirA.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &stagedDirStatA) }, 0)
        XCTAssertNotEqual(stagedDirStatA.st_ino, origFileStatA.st_ino)
        XCTAssertEqual(Int(stagedDirStatA.st_mode & 0o7777), 0o755)
        XCTAssertEqual(stagedDirStatA.st_flags & UInt32(UF_IMMUTABLE), 0)

        defer {
            for url in [originalPathA, stagedDirA] {
                _ = url.withUnsafeFileSystemRepresentation { ptr in ptr.map { Darwin.chflags($0, 0) } }
                _ = url.withUnsafeFileSystemRepresentation { ptr in ptr.map { Darwin.chmod($0, mode_t(0o755)) } }
            }
        }

        let manifestA = StagedRemovalManifest(
            state: .staging,
            items: [
                StagedRemovalManifest.Item(
                    originalPath: originalPathA.path,
                    stagedPath: stagedDirA.path,
                    stagedName: "item-0",
                    posixMode: 0o400,
                    hadUserImmutableFlag: true,
                    isCrossDeviceDeferred: false,
                    originalDevice: UInt64(UInt32(bitPattern: origFileStatA.st_dev)),
                    originalInode: UInt64(origFileStatA.st_ino)
                )
            ]
        )
        try JSONEncoder().encode(manifestA).write(
            to: stagingDirA.appendingPathComponent(StagedFileRemoval.manifestFileName),
            options: .atomic
        )

        let reportA = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportA.succeeded, "Substituted directory crash recovery MUST succeed on free slot")
        XCTAssertEqual(reportA.restoredStagingDirectories, 1)
        XCTAssertEqual(reportA.restoredItems, 1)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirA.path))

        var restoredStatA = Darwin.stat()
        XCTAssertEqual(originalPathA.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &restoredStatA) }, 0)
        XCTAssertEqual(restoredStatA.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(restoredStatA.st_ino, stagedDirStatA.st_ino)
        XCTAssertEqual(
            Int(restoredStatA.st_mode & 0o7777),
            0o755,
            "Substituted directory MUST keep its exact 0o755 mode and NEVER receive the original file's 0o400 mode"
        )
        XCTAssertEqual(
            restoredStatA.st_flags & UInt32(UF_IMMUTABLE),
            0,
            "Substituted directory MUST NOT have UF_IMMUTABLE applied from the original file's manifest"
        )
        XCTAssertEqual(
            try Data(contentsOf: originalPathA.appendingPathComponent("child.txt")),
            childPayloadA,
            "Substituted directory child file MUST remain intact"
        )

        // (b) `EEXIST` collision at `originalPath`: retain substituted directory in manifest untouched,
        //     then restore cleanly once the colliding occupant is removed.
        let originalPathB = recordingsDir.appendingPathComponent("substituted-dir-eexist")
        let collidingPayloadB = Data("COLLIDING_OCCUPANT_MUST_STAY_UNTOUCHED".utf8)
        try collidingPayloadB.write(to: originalPathB, options: .atomic)

        let stagingDirB = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        let stagedDirB = stagingDirB.appendingPathComponent("item-0", isDirectory: true)
        let childPayloadB = Data("SUBSTITUTED_POPULATED_DIR_CHILD_EEXIST".utf8)
        try fm.createDirectory(at: stagedDirB, withIntermediateDirectories: true)
        try childPayloadB.write(to: stagedDirB.appendingPathComponent("child-eexist.txt"), options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stagedDirB.path)

        var stagedDirStatB = Darwin.stat()
        XCTAssertEqual(stagedDirB.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &stagedDirStatB) }, 0)

        defer {
            for url in [originalPathB, stagedDirB] {
                _ = url.withUnsafeFileSystemRepresentation { ptr in ptr.map { Darwin.chflags($0, 0) } }
                _ = url.withUnsafeFileSystemRepresentation { ptr in ptr.map { Darwin.chmod($0, mode_t(0o755)) } }
            }
        }

        let manifestB = StagedRemovalManifest(
            state: .staging,
            items: [
                StagedRemovalManifest.Item(
                    originalPath: originalPathB.path,
                    stagedPath: stagedDirB.path,
                    stagedName: "item-0",
                    posixMode: 0o400,
                    hadUserImmutableFlag: true,
                    isCrossDeviceDeferred: false,
                    originalDevice: UInt64(UInt32(bitPattern: stagedDirStatB.st_dev)),
                    originalInode: UInt64(stagedDirStatB.st_ino) &+ 1
                )
            ]
        )
        try JSONEncoder().encode(manifestB).write(
            to: stagingDirB.appendingPathComponent(StagedFileRemoval.manifestFileName),
            options: .atomic
        )

        let reportB1 = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertFalse(reportB1.succeeded, "Substituted directory MUST be retained in manifest on EEXIST")
        XCTAssertEqual(reportB1.pendingItems, 1)
        XCTAssertEqual(try Data(contentsOf: originalPathB), collidingPayloadB)
        XCTAssertTrue(fm.fileExists(atPath: stagingDirB.path))
        var stillStagedStatB = Darwin.stat()
        XCTAssertEqual(stagedDirB.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &stillStagedStatB) }, 0)
        XCTAssertEqual(Int(stillStagedStatB.st_mode & 0o7777), 0o755)
        XCTAssertEqual(stillStagedStatB.st_flags & UInt32(UF_IMMUTABLE), 0)
        XCTAssertEqual(try Data(contentsOf: stagedDirB.appendingPathComponent("child-eexist.txt")), childPayloadB)

        try fm.removeItem(at: originalPathB)
        let reportB2 = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportB2.succeeded)
        XCTAssertEqual(reportB2.restoredStagingDirectories, 1)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirB.path))
        var restoredStatB = Darwin.stat()
        XCTAssertEqual(originalPathB.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &restoredStatB) }, 0)
        XCTAssertEqual(restoredStatB.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(restoredStatB.st_ino, stagedDirStatB.st_ino)
        XCTAssertEqual(Int(restoredStatB.st_mode & 0o7777), 0o755)
        XCTAssertEqual(restoredStatB.st_flags & UInt32(UF_IMMUTABLE), 0)
        XCTAssertEqual(try Data(contentsOf: originalPathB.appendingPathComponent("child-eexist.txt")), childPayloadB)
    }

    /// Round 18 P1-2: Identity-less (`originalDevice == nil`, `originalInode == nil`) legacy
    /// `.staging` manifests MUST durably persist `(st_dev, st_ino)` to `manifest.json` BEFORE
    /// calling `renamex_np(RENAME_EXCL)`, so if the process is interrupted right after `renamex_np`
    /// and before `fchmod`/`fchflags`, the next `reconcileStagedRemovals` pass verifies the
    /// persisted identity, strips any temporary owner-write bit back to `posixMode`, restores
    /// `UF_IMMUTABLE`, and retires the staging directory cleanly.
    func testIdentityLessLegacyManifestPersistsIdentityBeforeRenameAndRecoversModeAndImmutableAfterInterrupt() async throws {
        let isolatedSupport = tempRoot.appendingPathComponent("IdentityLessLegacyPersistSupport", isDirectory: true)
        let recordingsDir = isolatedSupport.appendingPathComponent("recordings", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)

        let dirOriginalURL = recordingsDir.appendingPathComponent("legacy-identityless-dir-0555")
        let fileOriginalURL = recordingsDir.appendingPathComponent("legacy-identityless-file-0400.m4a")
        defer {
            StagedFileRemoval.afterRestoreRenameForTesting = nil
            for url in [dirOriginalURL, fileOriginalURL] {
                _ = url.withUnsafeFileSystemRepresentation { ptr in ptr.map { Darwin.chflags($0, 0) } }
                _ = url.withUnsafeFileSystemRepresentation { ptr in ptr.map { Darwin.chmod($0, mode_t(0o755)) } }
            }
        }

        // (a) Legacy identity-less 0o555 + UF_IMMUTABLE directory (needs temporary 0o755 write bit
        //     for cross-parent rename), interrupted right after `renamex_np` before `fchmod`/`fchflags`.
        let stagingDirA = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        let stagedDirA = stagingDirA.appendingPathComponent("item-0", isDirectory: true)
        let nestedPayloadA = Data("IDENTITYLESS_LEGACY_DIR_PAYLOAD_0555".utf8)
        try fm.createDirectory(at: stagedDirA, withIntermediateDirectories: true)
        try nestedPayloadA.write(to: stagedDirA.appendingPathComponent("inside.txt"), options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stagedDirA.path)

        var stagedDirStatA = Darwin.stat()
        XCTAssertEqual(stagedDirA.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &stagedDirStatA) }, 0)

        let manifestURLA = stagingDirA.appendingPathComponent(StagedFileRemoval.manifestFileName)
        let legacyDirManifest = StagedRemovalManifest(
            state: .staging,
            items: [
                StagedRemovalManifest.Item(
                    originalPath: dirOriginalURL.path,
                    stagedPath: stagedDirA.path,
                    stagedName: "item-0",
                    posixMode: 0o555,
                    hadUserImmutableFlag: true,
                    isCrossDeviceDeferred: false,
                    originalDevice: nil,
                    originalInode: nil
                )
            ]
        )
        try JSONEncoder().encode(legacyDirManifest).write(to: manifestURLA, options: .atomic)

        let interruptedDir = LockedFlag()
        StagedFileRemoval.afterRestoreRenameForTesting = { _, originalURL in
            guard originalURL.standardizedFileURL.path == dirOriginalURL.standardizedFileURL.path else { return }
            interruptedDir.set()
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINTR))
        }

        let reportA1 = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        StagedFileRemoval.afterRestoreRenameForTesting = nil
        XCTAssertTrue(interruptedDir.isSet, "Interrupt hook must fire right after renamex_np")
        XCTAssertFalse(reportA1.succeeded, "Interrupted restore must retain manifest for retry")
        XCTAssertEqual(reportA1.pendingItems, 1)

        // Verify post-interrupt state: directory is at `dirOriginalURL` with temporary `0o755` and
        // NO `UF_IMMUTABLE`, while `manifest.json` ALREADY has `(originalDevice, originalInode)` persisted.
        var midStatA = Darwin.stat()
        XCTAssertEqual(dirOriginalURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &midStatA) }, 0)
        XCTAssertEqual(midStatA.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(midStatA.st_ino, stagedDirStatA.st_ino)
        XCTAssertEqual(Int(midStatA.st_mode & 0o7777), 0o755, "Temporary owner-write bit should still be set right after simulated crash")
        XCTAssertEqual(midStatA.st_flags & UInt32(UF_IMMUTABLE), 0, "UF_IMMUTABLE should not yet be set right after simulated crash")

        let persistedManifestA = try JSONDecoder().decode(StagedRemovalManifest.self, from: Data(contentsOf: manifestURLA))
        let persistedItemA = try XCTUnwrap(persistedManifestA.items.first)
        XCTAssertEqual(persistedItemA.originalDevice, UInt64(UInt32(bitPattern: stagedDirStatA.st_dev)))
        XCTAssertEqual(persistedItemA.originalInode, UInt64(stagedDirStatA.st_ino))

        // Relaunch reconciliation: missing-stage retry MUST strip temporary 0o200 back to 0o555 AND restore UF_IMMUTABLE.
        let reportA2 = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportA2.succeeded, "Follow-up reconcile MUST finish mode & UF_IMMUTABLE restoration")
        XCTAssertEqual(reportA2.restoredStagingDirectories, 1)
        XCTAssertEqual(reportA2.restoredItems, 1)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirA.path))

        var finalStatA = Darwin.stat()
        XCTAssertEqual(dirOriginalURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &finalStatA) }, 0)
        XCTAssertEqual(finalStatA.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(finalStatA.st_ino, stagedDirStatA.st_ino)
        XCTAssertEqual(Int(finalStatA.st_mode & 0o7777), 0o555, "Directory mode MUST be restored to exact 0o555")
        XCTAssertNotEqual(
            finalStatA.st_flags & UInt32(UF_IMMUTABLE),
            0,
            "Directory UF_IMMUTABLE MUST be restored on follow-up reconcile"
        )
        XCTAssertEqual(try Data(contentsOf: dirOriginalURL.appendingPathComponent("inside.txt")), nestedPayloadA)

        // (b) Legacy identity-less 0o400 + UF_IMMUTABLE regular file interrupted right after `renamex_np`
        //     before `fchflags`: follow-up reconcile MUST restore `UF_IMMUTABLE` cleanly.
        let stagingDirB = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: stagingDirB, withIntermediateDirectories: true)
        let stagedFileB = stagingDirB.appendingPathComponent("item-0")
        let filePayloadB = Data("IDENTITYLESS_LEGACY_REG_FILE_PAYLOAD_0400".utf8)
        try filePayloadB.write(to: stagedFileB, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: stagedFileB.path)

        var stagedFileStatB = Darwin.stat()
        XCTAssertEqual(stagedFileB.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &stagedFileStatB) }, 0)

        let manifestURLB = stagingDirB.appendingPathComponent(StagedFileRemoval.manifestFileName)
        let legacyFileManifest = StagedRemovalManifest(
            state: .staging,
            items: [
                StagedRemovalManifest.Item(
                    originalPath: fileOriginalURL.path,
                    stagedPath: stagedFileB.path,
                    stagedName: "item-0",
                    posixMode: 0o400,
                    hadUserImmutableFlag: true,
                    isCrossDeviceDeferred: false,
                    originalDevice: nil,
                    originalInode: nil
                )
            ]
        )
        try JSONEncoder().encode(legacyFileManifest).write(to: manifestURLB, options: .atomic)

        let interruptedFile = LockedFlag()
        StagedFileRemoval.afterRestoreRenameForTesting = { _, originalURL in
            guard originalURL.standardizedFileURL.path == fileOriginalURL.standardizedFileURL.path else { return }
            interruptedFile.set()
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINTR))
        }

        let reportB1 = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        StagedFileRemoval.afterRestoreRenameForTesting = nil
        XCTAssertTrue(interruptedFile.isSet)
        XCTAssertFalse(reportB1.succeeded)
        let persistedManifestB = try JSONDecoder().decode(StagedRemovalManifest.self, from: Data(contentsOf: manifestURLB))
        let persistedItemB = try XCTUnwrap(persistedManifestB.items.first)
        XCTAssertEqual(persistedItemB.originalDevice, UInt64(UInt32(bitPattern: stagedFileStatB.st_dev)))
        XCTAssertEqual(persistedItemB.originalInode, UInt64(stagedFileStatB.st_ino))

        let reportB2 = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportB2.succeeded)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirB.path))
        var finalStatB = Darwin.stat()
        XCTAssertEqual(fileOriginalURL.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &finalStatB) }, 0)
        XCTAssertEqual(finalStatB.st_ino, stagedFileStatB.st_ino)
        XCTAssertEqual(Int(finalStatB.st_mode & 0o7777), 0o400)
        XCTAssertNotEqual(finalStatB.st_flags & UInt32(UF_IMMUTABLE), 0)
        XCTAssertEqual(try Data(contentsOf: fileOriginalURL), filePayloadB)
    }

    /// Round 18 P1-3: `removeStagingDirectoryCompletely` MUST pin the staging directory via
    /// `open(O_RDONLY | O_DIRECTORY | O_NOFOLLOW)` and use exclusively descriptor-pinned
    /// `fdopendir` / `fstatat(AT_SYMLINK_NOFOLLOW)` / `openat` / `unlinkat` syscalls:
    /// (a) If a symlink occupies `stagingDirPath` pointing to an external directory with a canary
    ///     file, `removeStagingDirectoryCompletely` returns `false` and the canary survives untouched.
    /// (b) If `stagingDirPath` is swapped with a symlink to an external directory right after
    ///     `open(stagingDirPath)`, cleanup ONLY unlinks inside the pinned directory FD, refuses
    ///     to remove the swapped symlink, and the external canary file survives 100% untouched.
    func testRemoveStagingDirectoryCompletelyPinsDirectoryFDAndRefusesSymlinkSwap() async throws {
        let isolatedSupport = tempRoot.appendingPathComponent("PinnedStagingCleanupSupport", isDirectory: true)
        let externalDirA = tempRoot.appendingPathComponent("ExternalCanaryDirA", isDirectory: true)
        let externalDirB = tempRoot.appendingPathComponent("ExternalCanaryDirB", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDirB, withIntermediateDirectories: true)

        defer {
            StagedFileRemoval.afterOpenStagingDirForCleanupForTesting = nil
        }

        // (a) Symlink occupies staging directory path directly.
        let canaryFileA = externalDirA.appendingPathComponent("canary-a.txt")
        let canaryPayloadA = Data("EXTERNAL_CANARY_A_MUST_SURVIVE_DIRECT_SYMLINK".utf8)
        try canaryPayloadA.write(to: canaryFileA, options: .atomic)

        let symlinkStagingDirA = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createSymbolicLink(atPath: symlinkStagingDirA.path, withDestinationPath: externalDirA.path)

        let removedA = StagedFileRemoval.removeStagingDirectoryCompletely(symlinkStagingDirA, fileManager: fm)
        XCTAssertFalse(removedA, "removeStagingDirectoryCompletely MUST return false when stagingDir is a symlink")
        var symlinkStatA = Darwin.stat()
        XCTAssertEqual(symlinkStagingDirA.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &symlinkStatA) }, 0)
        XCTAssertEqual(symlinkStatA.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(
            try Data(contentsOf: canaryFileA),
            canaryPayloadA,
            "External canary file behind symlinked staging dir MUST survive untouched"
        )

        // (b) TOCTOU swap right after `open(stagingDir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)`:
        //     move real staging dir aside and place a symlink pointing to `externalDirB`.
        let canaryFileB = externalDirB.appendingPathComponent("canary-b.txt")
        let canaryPayloadB = Data("EXTERNAL_CANARY_B_MUST_SURVIVE_TOCTOU_SYMLINK_SWAP".utf8)
        try canaryPayloadB.write(to: canaryFileB, options: .atomic)

        let realStagingDirB = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        let movedAsideDirB = tempRoot.appendingPathComponent("MovedAsideRealStagingDirB", isDirectory: true)
        try fm.createDirectory(at: realStagingDirB, withIntermediateDirectories: true)
        let stagedChildB = realStagingDirB.appendingPathComponent("item-0")
        let manifestFileB = realStagingDirB.appendingPathComponent(StagedFileRemoval.manifestFileName)
        try Data("STAGED_ITEM_TO_BE_UNLINKED_VIA_PINNED_FD".utf8).write(to: stagedChildB, options: .atomic)
        // Also mark `item-0` immutable + read-only `0o400` to exercise verified-FD `openat(O_RDONLY)` + `fchflags` on `dirFD`.
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: stagedChildB.path)
        XCTAssertEqual(stagedChildB.withUnsafeFileSystemRepresentation { Darwin.chflags($0!, UInt32(UF_IMMUTABLE)) }, 0)
        try Data("{}".utf8).write(to: manifestFileB, options: .atomic)

        defer {
            for url in [stagedChildB, movedAsideDirB.appendingPathComponent("item-0")] {
                _ = url.withUnsafeFileSystemRepresentation { ptr in ptr.map { Darwin.chflags($0, 0) } }
                _ = url.withUnsafeFileSystemRepresentation { ptr in ptr.map { Darwin.chmod($0, mode_t(0o600)) } }
            }
        }

        let swapHookFired = LockedFlag()
        StagedFileRemoval.afterOpenStagingDirForCleanupForTesting = { openedDir in
            guard openedDir.standardizedFileURL.path == realStagingDirB.standardizedFileURL.path else { return }
            do {
                try FileManager.default.moveItem(at: realStagingDirB, to: movedAsideDirB)
                try FileManager.default.createSymbolicLink(
                    atPath: realStagingDirB.path,
                    withDestinationPath: externalDirB.path
                )
                swapHookFired.set()
            } catch {
                XCTFail("Failed to perform TOCTOU symlink swap in test hook: \(error)")
            }
        }

        let removedB = StagedFileRemoval.removeStagingDirectoryCompletely(realStagingDirB, fileManager: fm)
        StagedFileRemoval.afterOpenStagingDirForCleanupForTesting = nil
        XCTAssertTrue(swapHookFired.isSet, "afterOpenStagingDirForCleanupForTesting hook MUST have fired")
        XCTAssertFalse(
            removedB,
            "removeStagingDirectoryCompletely MUST return false when stagingDir path was swapped with a symlink before final unlinkat(AT_REMOVEDIR)"
        )

        // Children inside the ORIGINAL pinned directory FD were unlinked via `dirFD`.
        XCTAssertFalse(
            fm.fileExists(atPath: movedAsideDirB.appendingPathComponent("item-0").path),
            "Immutable staged child inside pinned dirFD MUST have been unlinked via unlinkat(dirFD)"
        )
        XCTAssertFalse(
            fm.fileExists(atPath: movedAsideDirB.appendingPathComponent(StagedFileRemoval.manifestFileName).path),
            "manifest.json inside pinned dirFD MUST have been unlinked via unlinkat(dirFD)"
        )

        // Swapped symlink and external canary file MUST survive 100% untouched!
        var swappedStatB = Darwin.stat()
        XCTAssertEqual(realStagingDirB.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &swappedStatB) }, 0)
        XCTAssertEqual(swappedStatB.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(
            try Data(contentsOf: canaryFileB),
            canaryPayloadB,
            "External canary file behind TOCTOU-swapped symlink MUST survive 100% untouched"
        )
    }

    /// Round 19 P1-1: `restoreStagingItem` MUST durably persist `(st_dev, st_ino)` AND the
    /// original `posixMode` STRICTLY BEFORE executing ANY `chflags` / `chmod` / `fchmod` / `renamex_np`:
    /// (a) Legacy `0o555` + `UF_IMMUTABLE` directory with `posixMode: nil`, `originalDevice: nil`,
    ///     `originalInode: nil` interrupted right AFTER temporary `chmod` (`0o555` -> `0o755`) and
    ///     BEFORE `renamex_np` -> follow-up `reconcileStagedRemovals` MUST restore exact `0o555`
    ///     (NOT `0o755`) AND `UF_IMMUTABLE`.
    /// (b) Legacy `0o000` + `UF_IMMUTABLE` regular file with `posixMode: nil`, `originalDevice: nil`,
    ///     `originalInode: nil` interrupted right AFTER temporary `chmod` (`0o000` -> `0o400`) and
    ///     BEFORE `renamex_np` -> follow-up `reconcileStagedRemovals` MUST restore exact `0o000`
    ///     (NOT `0o400`) AND `UF_IMMUTABLE`.
    /// (c) If `persistItemIdentity` fails (e.g., staging directory is read-only `0o555`), rollback
    ///     MUST abort immediately BEFORE modifying permissions or `UF_IMMUTABLE` on disk.
    func testLegacyNilPOSIXModePersistsModeBeforeTemporaryChmodAndRecoversAfterInterrupt() async throws {
        let isolatedSupport = tempRoot.appendingPathComponent("PersistModeBeforeTempChmodSupport", isDirectory: true)
        let recordingsDir = isolatedSupport.appendingPathComponent("recordings", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: recordingsDir, withIntermediateDirectories: true)

        let dirOriginalA = recordingsDir.appendingPathComponent("legacy-nil-mode-dir-0555")
        let fileOriginalB = recordingsDir.appendingPathComponent("legacy-nil-mode-file-0000.m4a")
        let dirOriginalC = recordingsDir.appendingPathComponent("legacy-nil-mode-persist-fail-dir-0555")

        var cleanupURLs: [URL] = [dirOriginalA, fileOriginalB, dirOriginalC]
        defer {
            StagedFileRemoval.afterRestoreTempChmodForTesting = nil
            for url in cleanupURLs {
                _ = url.withUnsafeFileSystemRepresentation { ptr in ptr.map { Darwin.chflags($0, 0) } }
                _ = url.withUnsafeFileSystemRepresentation { ptr in ptr.map { Darwin.chmod($0, mode_t(0o755)) } }
            }
        }

        // (a) Legacy `0o555` + `UF_IMMUTABLE` directory with `posixMode: nil`, `originalDevice: nil`, `originalInode: nil`.
        let stagingDirA = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        let stagedDirA = stagingDirA.appendingPathComponent("item-0", isDirectory: true)
        cleanupURLs.append(stagedDirA)
        let nestedPayloadA = Data("LEGACY_NIL_MODE_DIR_0555_PAYLOAD".utf8)
        try fm.createDirectory(at: stagedDirA, withIntermediateDirectories: true)
        try nestedPayloadA.write(to: stagedDirA.appendingPathComponent("inside.txt"), options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stagedDirA.path)
        XCTAssertEqual(stagedDirA.withUnsafeFileSystemRepresentation { Darwin.chflags($0!, UInt32(UF_IMMUTABLE)) }, 0)

        var stagedDirStatA = Darwin.stat()
        XCTAssertEqual(stagedDirA.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &stagedDirStatA) }, 0)
        XCTAssertEqual(Int(stagedDirStatA.st_mode & 0o7777), 0o555)
        XCTAssertNotEqual(stagedDirStatA.st_flags & UInt32(UF_IMMUTABLE), 0)

        let manifestURLA = stagingDirA.appendingPathComponent(StagedFileRemoval.manifestFileName)
        let manifestA = StagedRemovalManifest(
            state: .staging,
            items: [
                StagedRemovalManifest.Item(
                    originalPath: dirOriginalA.path,
                    stagedPath: stagedDirA.path,
                    stagedName: "item-0",
                    posixMode: nil,
                    hadUserImmutableFlag: true,
                    isCrossDeviceDeferred: false,
                    originalDevice: nil,
                    originalInode: nil
                )
            ]
        )
        try JSONEncoder().encode(manifestA).write(to: manifestURLA, options: .atomic)

        let interruptedDirA = LockedFlag()
        StagedFileRemoval.afterRestoreTempChmodForTesting = { _, originalURL in
            guard originalURL.standardizedFileURL.path == dirOriginalA.standardizedFileURL.path else { return }
            interruptedDirA.set()
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINTR))
        }

        let reportA1 = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        StagedFileRemoval.afterRestoreTempChmodForTesting = nil
        XCTAssertTrue(interruptedDirA.isSet, "Interrupt hook MUST fire right after temporary chmod (before renamex_np)")
        XCTAssertFalse(reportA1.succeeded)
        XCTAssertEqual(reportA1.pendingItems, 1)

        // Confirm interrupt happened right after temporary chmod (0o755 on disk in staging, NOT renamed yet),
        // AND manifest ALREADY durably persisted exact original `posixMode == 0o555` + `(st_dev, st_ino)`.
        XCTAssertFalse(fm.fileExists(atPath: dirOriginalA.path))
        var midStatA = Darwin.stat()
        XCTAssertEqual(stagedDirA.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &midStatA) }, 0)
        XCTAssertEqual(Int(midStatA.st_mode & 0o7777), 0o755, "Staged directory should have temporary 0o755 mode right after simulated crash")
        let persistedManifestA = try JSONDecoder().decode(StagedRemovalManifest.self, from: Data(contentsOf: manifestURLA))
        let persistedItemA = try XCTUnwrap(persistedManifestA.items.first)
        XCTAssertEqual(persistedItemA.posixMode, 0o555, "Original 0o555 posixMode MUST be persisted strictly before temporary chmod")
        XCTAssertEqual(persistedItemA.originalDevice, UInt64(UInt32(bitPattern: stagedDirStatA.st_dev)))
        XCTAssertEqual(persistedItemA.originalInode, UInt64(stagedDirStatA.st_ino))

        // Follow-up reconcile MUST restore directory at `dirOriginalA` with exact `0o555` AND `UF_IMMUTABLE`.
        let reportA2 = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportA2.succeeded, "Follow-up reconcile MUST cleanly finish directory restoration")
        XCTAssertEqual(reportA2.restoredStagingDirectories, 1)
        XCTAssertEqual(reportA2.restoredItems, 1)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirA.path))

        var finalStatA = Darwin.stat()
        XCTAssertEqual(dirOriginalA.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &finalStatA) }, 0)
        XCTAssertEqual(finalStatA.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(finalStatA.st_ino, stagedDirStatA.st_ino)
        XCTAssertEqual(Int(finalStatA.st_mode & 0o7777), 0o555, "Restored directory MUST have exact 0o555 mode (NOT 0o755)")
        XCTAssertNotEqual(finalStatA.st_flags & UInt32(UF_IMMUTABLE), 0, "Restored directory MUST have UF_IMMUTABLE set")
        XCTAssertEqual(try Data(contentsOf: dirOriginalA.appendingPathComponent("inside.txt")), nestedPayloadA)

        // (b) Legacy `0o000` + `UF_IMMUTABLE` regular file with `posixMode: nil`, `originalDevice: nil`, `originalInode: nil`.
        let stagingDirB = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: stagingDirB, withIntermediateDirectories: true)
        let stagedFileB = stagingDirB.appendingPathComponent("item-0")
        cleanupURLs.append(stagedFileB)
        let payloadB = Data("LEGACY_NIL_MODE_FILE_0000_PAYLOAD".utf8)
        try payloadB.write(to: stagedFileB, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: stagedFileB.path)
        XCTAssertEqual(stagedFileB.withUnsafeFileSystemRepresentation { Darwin.chflags($0!, UInt32(UF_IMMUTABLE)) }, 0)

        var stagedFileStatB = Darwin.stat()
        XCTAssertEqual(stagedFileB.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &stagedFileStatB) }, 0)
        XCTAssertEqual(Int(stagedFileStatB.st_mode & 0o7777), 0o000)

        let manifestURLB = stagingDirB.appendingPathComponent(StagedFileRemoval.manifestFileName)
        let manifestB = StagedRemovalManifest(
            state: .staging,
            items: [
                StagedRemovalManifest.Item(
                    originalPath: fileOriginalB.path,
                    stagedPath: stagedFileB.path,
                    stagedName: "item-0",
                    posixMode: nil,
                    hadUserImmutableFlag: true,
                    isCrossDeviceDeferred: false,
                    originalDevice: nil,
                    originalInode: nil
                )
            ]
        )
        try JSONEncoder().encode(manifestB).write(to: manifestURLB, options: .atomic)

        let interruptedFileB = LockedFlag()
        StagedFileRemoval.afterRestoreTempChmodForTesting = { _, originalURL in
            guard originalURL.standardizedFileURL.path == fileOriginalB.standardizedFileURL.path else { return }
            interruptedFileB.set()
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINTR))
        }

        let reportB1 = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        StagedFileRemoval.afterRestoreTempChmodForTesting = nil
        XCTAssertTrue(interruptedFileB.isSet)
        XCTAssertFalse(reportB1.succeeded)

        var midStatB = Darwin.stat()
        XCTAssertEqual(stagedFileB.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &midStatB) }, 0)
        XCTAssertEqual(Int(midStatB.st_mode & 0o7777), 0o400, "Staged file should have temporary 0o400 mode right after simulated crash")
        let persistedManifestB = try JSONDecoder().decode(StagedRemovalManifest.self, from: Data(contentsOf: manifestURLB))
        let persistedItemB = try XCTUnwrap(persistedManifestB.items.first)
        XCTAssertEqual(persistedItemB.posixMode, 0o000, "Original 0o000 posixMode MUST be persisted strictly before temporary chmod")
        XCTAssertEqual(persistedItemB.originalDevice, UInt64(UInt32(bitPattern: stagedFileStatB.st_dev)))
        XCTAssertEqual(persistedItemB.originalInode, UInt64(stagedFileStatB.st_ino))

        let reportB2 = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertTrue(reportB2.succeeded)
        XCTAssertFalse(fm.fileExists(atPath: stagingDirB.path))

        var finalStatB = Darwin.stat()
        XCTAssertEqual(fileOriginalB.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &finalStatB) }, 0)
        XCTAssertEqual(finalStatB.st_ino, stagedFileStatB.st_ino)
        XCTAssertEqual(Int(finalStatB.st_mode & 0o7777), 0o000, "Restored regular file MUST have exact 0o000 mode (NOT 0o400)")
        XCTAssertNotEqual(finalStatB.st_flags & UInt32(UF_IMMUTABLE), 0, "Restored regular file MUST have UF_IMMUTABLE set")

        // (c) If `persistItemIdentity` fails (stagingDir read-only `0o555`), rollback MUST abort
        //     BEFORE mutating any flags or permissions on `stagedDirC`.
        let stagingDirC = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        let stagedDirC = stagingDirC.appendingPathComponent("item-0", isDirectory: true)
        cleanupURLs.append(stagingDirC)
        cleanupURLs.append(stagedDirC)
        try fm.createDirectory(at: stagedDirC, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stagedDirC.path)
        XCTAssertEqual(stagedDirC.withUnsafeFileSystemRepresentation { Darwin.chflags($0!, UInt32(UF_IMMUTABLE)) }, 0)
        let manifestURLC = stagingDirC.appendingPathComponent(StagedFileRemoval.manifestFileName)
        let manifestC = StagedRemovalManifest(
            state: .staging,
            items: [
                StagedRemovalManifest.Item(
                    originalPath: dirOriginalC.path,
                    stagedPath: stagedDirC.path,
                    stagedName: "item-0",
                    posixMode: nil,
                    hadUserImmutableFlag: true,
                    isCrossDeviceDeferred: false,
                    originalDevice: nil,
                    originalInode: nil
                )
            ]
        )
        try JSONEncoder().encode(manifestC).write(to: manifestURLC, options: .atomic)
        // Make `stagingDirC` read-only so atomic manifest write inside `persistItemIdentity` fails.
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stagingDirC.path)

        let reportC = try await MeetingArtifactCoordinator.reconcileStagedRemovals(
            appSupportRoot: isolatedSupport,
            ownershipState: .empty
        )
        XCTAssertFalse(reportC.succeeded, "Rollback MUST abort when persistItemIdentity fails")
        XCTAssertFalse(fm.fileExists(atPath: dirOriginalC.path))

        var untouchedStatC = Darwin.stat()
        XCTAssertEqual(stagedDirC.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &untouchedStatC) }, 0)
        XCTAssertEqual(Int(untouchedStatC.st_mode & 0o7777), 0o555, "Directory mode MUST remain exact 0o555 when persistItemIdentity fails")
        XCTAssertNotEqual(untouchedStatC.st_flags & UInt32(UF_IMMUTABLE), 0, "Directory UF_IMMUTABLE MUST remain untouched when persistItemIdentity fails")
    }

    /// Round 19 P1-2: `removeStagingDirectoryCompletely` MUST NEVER mutate flags by name
    /// (`setattrlistat` removed) and MUST only call `fchflags(childFD, ...)` on a verified child FD:
    /// (a) A `0o000` + `UF_IMMUTABLE` regular file inside staging cannot be opened via `O_RDONLY` /
    ///     `O_WRONLY` / `O_EVTONLY` -> `removeStagingDirectoryCompletely` returns `false`, and the
    ///     file's `UF_IMMUTABLE` flag and `0o000` mode remain 100% untouched.
    /// (b) Swapping a readable immutable child inside staging with an immutable directory right
    ///     before flag clearing -> `removeStagingDirectoryCompletely` returns `false`, and the
    ///     replacement directory's `UF_IMMUTABLE` flag AND contents remain 100% untouched.
    func testRemoveStagingDirectoryCompletelyRequiresVerifiedChildFDAndNeverMutatesFlagsByName() throws {
        let isolatedSupport = tempRoot.appendingPathComponent("VerifiedChildFDStagingCleanupSupport", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: isolatedSupport, withIntermediateDirectories: true)

        var cleanupURLs: [URL] = []
        defer {
            StagedFileRemoval.beforeClearStagingChildFlagsForTesting = nil
            for url in cleanupURLs {
                _ = url.withUnsafeFileSystemRepresentation { ptr in ptr.map { Darwin.chflags($0, 0) } }
                _ = url.withUnsafeFileSystemRepresentation { ptr in ptr.map { Darwin.chmod($0, mode_t(0o755)) } }
            }
        }

        // (a) `0o000` + `UF_IMMUTABLE` regular file inside staging.
        let stagingDirA = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: stagingDirA, withIntermediateDirectories: true)
        let unreadableImmutableFileA = stagingDirA.appendingPathComponent("item-0")
        cleanupURLs.append(unreadableImmutableFileA)
        try Data("UNREADABLE_IMMUTABLE_FILE_0000".utf8).write(to: unreadableImmutableFileA, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableImmutableFileA.path)
        XCTAssertEqual(unreadableImmutableFileA.withUnsafeFileSystemRepresentation { Darwin.chflags($0!, UInt32(UF_IMMUTABLE)) }, 0)
        try Data("{}".utf8).write(to: stagingDirA.appendingPathComponent(StagedFileRemoval.manifestFileName), options: .atomic)

        let removedA = StagedFileRemoval.removeStagingDirectoryCompletely(stagingDirA, fileManager: fm)
        XCTAssertFalse(
            removedA,
            "removeStagingDirectoryCompletely MUST return false for an unreadable 0o000 immutable file without name-based flag mutation"
        )
        var statA = Darwin.stat()
        XCTAssertEqual(unreadableImmutableFileA.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &statA) }, 0)
        XCTAssertEqual(statA.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(Int(statA.st_mode & 0o7777), 0o000, "0o000 file mode MUST remain untouched")
        XCTAssertNotEqual(
            statA.st_flags & UInt32(UF_IMMUTABLE),
            0,
            "0o000 immutable file's UF_IMMUTABLE flag MUST NOT be cleared by name-based calls"
        )
        XCTAssertTrue(
            fm.fileExists(atPath: stagingDirA.appendingPathComponent(StagedFileRemoval.manifestFileName).path),
            "manifest.json MUST remain intact when non-manifest child cleanup fails"
        )

        // (b) Swap a readable immutable regular child (`0o400` + `UF_IMMUTABLE`) with an immutable
        //     directory containing a canary file right before flag clearing.
        let stagingDirB = isolatedSupport.appendingPathComponent(
            "\(StagedFileRemoval.stagingDirectoryPrefix)\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: stagingDirB, withIntermediateDirectories: true)
        let stagedChildB = stagingDirB.appendingPathComponent("item-0")
        let movedAsideFileB = tempRoot.appendingPathComponent("MovedAsideImmutableFileB-\(UUID().uuidString)")
        let preparedReplacementDirB = tempRoot.appendingPathComponent("PreparedImmutableDirB-\(UUID().uuidString)", isDirectory: true)
        cleanupURLs.append(contentsOf: [stagedChildB, movedAsideFileB, preparedReplacementDirB])

        try Data("ORIGINAL_IMMUTABLE_STAGED_FILE".utf8).write(to: stagedChildB, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: stagedChildB.path)
        XCTAssertEqual(stagedChildB.withUnsafeFileSystemRepresentation { Darwin.chflags($0!, UInt32(UF_IMMUTABLE)) }, 0)
        try Data("{}".utf8).write(to: stagingDirB.appendingPathComponent(StagedFileRemoval.manifestFileName), options: .atomic)

        let canaryPayloadB = Data("REPLACEMENT_IMMUTABLE_DIR_CANARY_MUST_SURVIVE".utf8)
        try fm.createDirectory(at: preparedReplacementDirB, withIntermediateDirectories: true)
        try canaryPayloadB.write(to: preparedReplacementDirB.appendingPathComponent("canary.txt"), options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: preparedReplacementDirB.path)

        let swapHookFired = LockedFlag()
        StagedFileRemoval.beforeClearStagingChildFlagsForTesting = { dirURL, childName in
            guard dirURL.standardizedFileURL.path == stagingDirB.standardizedFileURL.path,
                  childName == "item-0" else { return }
            // Clear UF_IMMUTABLE on original file so we can swap it aside, move replacement dir
            // into place at `item-0`, and mark the replacement directory `UF_IMMUTABLE`.
            _ = stagedChildB.withUnsafeFileSystemRepresentation { ptr in ptr.map { Darwin.chflags($0, 0) } }
            do {
                try FileManager.default.moveItem(at: stagedChildB, to: movedAsideFileB)
                try FileManager.default.moveItem(at: preparedReplacementDirB, to: stagedChildB)
                XCTAssertEqual(
                    stagedChildB.withUnsafeFileSystemRepresentation { Darwin.chflags($0!, UInt32(UF_IMMUTABLE)) },
                    0
                )
                swapHookFired.set()
            } catch {
                XCTFail("Failed to swap staging child with immutable directory: \(error)")
            }
        }

        let removedB = StagedFileRemoval.removeStagingDirectoryCompletely(stagingDirB, fileManager: fm)
        StagedFileRemoval.beforeClearStagingChildFlagsForTesting = nil
        XCTAssertTrue(swapHookFired.isSet, "beforeClearStagingChildFlagsForTesting hook MUST have fired")
        XCTAssertFalse(
            removedB,
            "removeStagingDirectoryCompletely MUST return false when staging child is swapped with an immutable directory"
        )

        var swappedDirStatB = Darwin.stat()
        XCTAssertEqual(stagedChildB.withUnsafeFileSystemRepresentation { Darwin.lstat($0!, &swappedDirStatB) }, 0)
        XCTAssertEqual(swappedDirStatB.st_mode & S_IFMT, S_IFDIR, "Replacement directory MUST remain a directory")
        XCTAssertNotEqual(
            swappedDirStatB.st_flags & UInt32(UF_IMMUTABLE),
            0,
            "Replacement directory's UF_IMMUTABLE flag MUST remain 100% untouched"
        )
        XCTAssertEqual(
            try Data(contentsOf: stagedChildB.appendingPathComponent("canary.txt")),
            canaryPayloadB,
            "Replacement directory's contents MUST remain 100% untouched"
        )
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class LockedValue<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ initial: T) {
        self.value = initial
    }

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

