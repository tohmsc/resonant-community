import AppKit
import Foundation
import Security
import SQLite3
import XCTest
@testable import Resonant

final class SystemLoadOptimizationTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantSystemLoadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testMemorySQLitePreparedStatementCacheBindingsEvictionReentrancyAndClose() throws {
        let dbURL = tempRoot.appendingPathComponent("stmt-cache.sqlite")
        let db = try MemorySQLiteDatabase(url: dbURL, mode: .readWrite)

        try db.execute("CREATE TABLE stmt_test (id INTEGER PRIMARY KEY, label TEXT, parent_id INTEGER);")

        let insertSQL = "INSERT INTO stmt_test (id, label, parent_id) VALUES (?, ?, ?);"
        try db.execute(insertSQL, bindings: [.int(1), .text("root"), .null])
        try db.execute(insertSQL, bindings: [.int(2), .text("child-a"), .int(1)])
        try db.execute(insertSQL, bindings: [.int(3), .text("child-b"), .int(1)])
        try db.execute(insertSQL, bindings: [.int(4), .text("grandchild"), .int(2)])
        // Ensure NULL binding resets prior non-null slot values cleanly when reusing the cached statement.
        try db.execute(insertSQL, bindings: [.int(5), .null, .null])

        let fetchedNullLabel: String? = try db.querySingle(
            "SELECT label FROM stmt_test WHERE id = ?;",
            bindings: [.int(5)]
        ) { stmt in
            guard sqlite3_column_type(stmt, 0) != SQLITE_NULL,
                  let cStr = sqlite3_column_text(stmt, 0) else {
                return Optional<String>.none
            }
            return String(cString: cStr)
        } ?? nil
        XCTAssertNil(fetchedNullLabel, "Reused cached statement must clear non-null bindings when bound to .null")

        // Exceed statement cache capacity (64) with distinct SQL queries to verify eviction finalization.
        for idx in 1...80 {
            let val: Int64? = try db.querySingle("SELECT \(idx) AS n;") { stmt in
                sqlite3_column_int64(stmt, 0)
            }
            XCTAssertEqual(val, Int64(idx))
        }

        // Verify re-entrant/nested queries using the exact same SQL string inside mapRow do not collide.
        let nestedSQL = "SELECT id, label FROM stmt_test WHERE parent_id = ? ORDER BY id;"
        let nestedTree = try db.query(nestedSQL, bindings: [.int(1)]) { outerStmt -> (Int64, String, [Int64]) in
            let id = sqlite3_column_int64(outerStmt, 0)
            let label = String(cString: sqlite3_column_text(outerStmt, 1))
            let grandchildIDs = try db.query(nestedSQL, bindings: [.int(id)]) { innerStmt in
                sqlite3_column_int64(innerStmt, 0)
            }
            return (id, label, grandchildIDs)
        }

        XCTAssertEqual(nestedTree.count, 2)
        XCTAssertEqual(nestedTree[0].0, 2)
        XCTAssertEqual(nestedTree[0].1, "child-a")
        XCTAssertEqual(nestedTree[0].2, [4])
        XCTAssertEqual(nestedTree[1].0, 3)
        XCTAssertEqual(nestedTree[1].1, "child-b")
        XCTAssertEqual(nestedTree[1].2, [])

        db.close()
        XCTAssertThrowsError(try db.execute("SELECT 1;")) { error in
            guard case MemoryDatabaseError.sqliteError = error else {
                XCTFail("Expected MemoryDatabaseError.sqliteError after close(), got \(error)")
                return
            }
        }
    }

    @MainActor
    func testWebUIBridgeItemsPreFiltersDeterministicallyBeforeCutoff() {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        var feed: [FeedItem] = []

        for i in 0..<180 {
            feed.append(FeedItem(
                id: UUID(),
                kind: .dictation,
                text: "Dictation \(i)",
                date: baseDate.addingTimeInterval(Double(-i * 10)),
                appName: "Notes",
                bundleId: "com.apple.Notes",
                contextLabel: nil,
                windowTitle: nil,
                browserURL: nil,
                audioPath: nil,
                metadata: ["wordCount": "2", "durationSeconds": "3"]
            ))
        }
        let olderMeetingID = UUID()
        feed.append(FeedItem(
            id: olderMeetingID,
            kind: .meeting,
            text: "Older Meeting",
            date: baseDate.addingTimeInterval(-5_000),
            appName: "Zoom",
            bundleId: "us.zoom.xos",
            contextLabel: nil,
            windowTitle: nil,
            browserURL: nil,
            audioPath: nil,
            metadata: ["title": "Older Meeting", "wordCount": "120", "durationSeconds": "600"]
        ))
        // Non-visible kinds like .achievement must be skipped without consuming the dictation limit.
        feed.insert(FeedItem(
            id: UUID(),
            kind: .achievement,
            text: "Achievement",
            date: baseDate,
            appName: nil,
            bundleId: nil,
            contextLabel: nil,
            windowTitle: nil,
            browserURL: nil,
            audioPath: nil,
            metadata: [:]
        ), at: 0)

        let limited50 = WebUIBridge.items(from: feed, limit: 50)
        let limited200 = WebUIBridge.items(from: feed, limit: 200)

        XCTAssertEqual(limited50.filter { $0.kind == "dictation" }.count, 50)
        XCTAssertTrue(limited50.contains(where: { $0.id == olderMeetingID.uuidString }))
        XCTAssertFalse(limited50.contains(where: { $0.kind == "achievement" }))

        let dictationIDs50 = limited50.filter { $0.kind == "dictation" }.map(\.id)
        let dictationIDs200Prefix = Array(limited200.filter { $0.kind == "dictation" }.map(\.id).prefix(50))
        XCTAssertEqual(dictationIDs50, dictationIDs200Prefix)
    }

    @MainActor
    func testHiddenWebControllersTearDownIfHiddenIsSafeAndIdempotent() {
        let main = WebMainWindowController()
        main.tearDownIfHidden()
        main.tearDownIfHidden()

        let companion = WebMeetingCompanionController()
        companion.tearDownIfHidden()
        companion.tearDownIfHidden()
    }

    @MainActor
    func testWebMainWindowControllerPreservesOpenWindowAndTearsDownOnlyWhenClosed() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no screen available to host WebMainWindowController")
        let appState = AppState(audioInputDeviceManager: AudioInputDeviceManager(
            deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
        ))
        let controller = WebMainWindowController()
        controller.show(appState: appState, activate: false)
        defer { controller.tearDown() }

        XCTAssertTrue(controller.hasLiveWebSurfaceForTesting)
        // Visible/occluded/minimized windows must preserve their WebView (and unsaved editor state).
        controller.tearDownIfHidden()
        XCTAssertTrue(controller.hasLiveWebSurfaceForTesting)

        controller.close()
        controller.tearDownIfHidden()
        XCTAssertFalse(controller.hasLiveWebSurfaceForTesting)
    }

    @MainActor
    func testGranolaSyncPreservesConfiguredFlagOnTransientKeychainErrorAndClearsOnNotFound() async throws {
        let key = ExternalImporter.granolaConfiguredDefaultsKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved {
                UserDefaults.standard.set(saved, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let appState = AppState(audioInputDeviceManager: AudioInputDeviceManager(
            deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
        ))
        let importer = appState.externalImporter
        defer {
            importer.readGranolaKeyResult = {
                KeychainHelper.readResult(key: ExternalImporter.granolaKeychainKey)
            }
        }

        // 1. Transient Keychain error must NOT clear granolaSyncConfigured.v1.
        final class Counter: @unchecked Sendable {
            var count = 0
        }
        let errorReads = Counter()
        UserDefaults.standard.set(true, forKey: key)
        importer.readGranolaKeyResult = {
            errorReads.count += 1
            return .error(errSecInteractionNotAllowed)
        }
        let transientTask = importer.startGranolaSync(initialDelay: .milliseconds(5), interval: .seconds(60))
        for _ in 0..<40 where errorReads.count == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        transientTask.cancel()
        await transientTask.value
        XCTAssertGreaterThanOrEqual(errorReads.count, 1)
        XCTAssertEqual(UserDefaults.standard.object(forKey: key) as? Bool, true)

        // 2. Confirmed absence (.notFound) persists false and stops the sync loop.
        importer.readGranolaKeyResult = { .notFound }
        let notFoundTask = importer.startGranolaSync(initialDelay: .milliseconds(5), interval: .seconds(60))
        await notFoundTask.value
        XCTAssertEqual(UserDefaults.standard.object(forKey: key) as? Bool, false)
    }

    func testMemoryReconcilerRetriesCaptureInterruptedBatchAndRestoresReadyState() async throws {
        let storeURL = tempRoot.appendingPathComponent("Resonant.store")
        let paths = MemoryStoragePaths.resolve(
            forStoreURL: storeURL,
            directoryOverride: tempRoot.appendingPathComponent("MemoryRetry", isDirectory: true)
        )
        defer { MemoryQueryService.evictCachedReader(for: paths) }

        let snapshots: [MemorySourceSnapshot] = (0..<60).map { i in
            .meeting(MemorySourceSnapshot.MeetingSnapshot(
                id: UUID(),
                displayTitle: "Quarterly Planning \(i)",
                startedAt: Date(timeIntervalSince1970: 1_750_000_000 + Double(i * 10)),
                endedAt: Date(timeIntervalSince1970: 1_750_000_100 + Double(i * 10)),
                detectedApp: "Zoom",
                organizerName: "Dana",
                attendeeNames: ["Dana", "Eli"],
                attendeeEmails: ["dana@example.com"],
                speakerAliases: [:],
                userNotes: "Quarterly planning note \(i).",
                postMeetingNotes: nil,
                actionItems: [],
                activeTranscriptKind: "none",
                activeTranscriptContent: nil,
                sourceUpdatedAt: Date(timeIntervalSince1970: 1_750_000_100 + Double(i * 10))
            ))
        }

        final class StaticInventory: MemoryInventoryProvider, @unchecked Sendable {
            let items: [MemorySourceSnapshot]
            init(_ items: [MemorySourceSnapshot]) { self.items = items }
            func fetchAllSnapshotsChecked() async throws -> [MemorySourceSnapshot] { items }
            func fetchSnapshotChecked(type: MemorySourceType, id: UUID) async throws -> MemorySourceSnapshot? {
                items.first { $0.sourceType == type && $0.sourceID == id.uuidString.lowercased() }
            }
        }

        final class CaptureGate: @unchecked Sendable {
            private let lock = NSLock()
            private var checkCount = 0
            private var forceIdle = false

            func next() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if forceIdle { return false }
                checkCount += 1
                // Allow entry check (#1) and batch 0 (#2), then simulate capture starting before batch 1 (#3).
                return checkCount >= 3
            }

            func setIdle() {
                lock.lock()
                forceIdle = true
                lock.unlock()
            }
        }

        let gate = CaptureGate()
        let store = MemoryStore(paths: paths)
        let reconciler = MemoryReconciler(
            store: store,
            inventory: StaticInventory(snapshots),
            isCaptureOrClearActive: { gate.next() }
        )

        let interrupted = try await reconciler.reconcileNow()
        XCTAssertEqual(interrupted.skippedReason, "interrupted")
        XCTAssertEqual(interrupted.upsertedCount, 50)
        XCTAssertEqual(
            MemoryQueryService(paths: paths).search(.init(query: "planning")).status,
            .stale
        )

        gate.setIdle()
        await reconciler.reconcileIfNeededAfterCapture()
        let readySearch = MemoryQueryService(paths: paths).search(.init(query: "planning"))
        XCTAssertEqual(readySearch.status, .ready)
        let indexed = try await store.indexedRevisions()
        XCTAssertEqual(indexed[.meeting]?.count, 60)
    }

    @MainActor
    func testWebUIBridgeDefaultHideDoesNotCancelEnrollmentAndIncludesLocalSyncTopic() {
        let appState = AppState(audioInputDeviceManager: AudioInputDeviceManager(
            deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
        ))
        let bridge = WebUIBridge(appState: appState, surface: .main)
        bridge.setVisible(true)
        XCTAssertTrue(bridge.lifecycle.activeTopics.contains(.localSync))
        bridge.refreshAll()
        bridge.setVisible(false) // default cancelAuxiliaryCapture: false
        XCTAssertEqual(bridge.lifecycle.phase, .hidden)
        bridge.tearDown()
    }

    func testFirefliesMarkdownSingleReadPreservesTranscriptAndActionItems() throws {
        let mdURL = tempRoot.appendingPathComponent("fireflies-meeting.md")
        let markdown = """
        # Sprint Planning

        ## Action Items

        **Ada**
        - [ ] Ship Q4 checklist (01:15)
        - [x] Confirm launch date

        ## Transcript

        [00:10] **Ada:** Let's ship the checklist today.
        """
        try markdown.write(to: mdURL, atomically: true, encoding: .utf8)

        let loaded = WebUIBridge.loadMeetingTranscriptAndMarkdown(
            transcriptPath: mdURL.path,
            markdownPath: mdURL.path,
            needsActionItemsFromMarkdown: true
        )

        XCTAssertEqual(loaded.transcript, "[00:10] **Ada:** Let's ship the checklist today.")
        let rawMarkdown = try XCTUnwrap(loaded.markdown)
        let items = WebUIBridge.actionItems(fromMarkdown: rawMarkdown)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].text, "Ship Q4 checklist")
        XCTAssertEqual(items[0].owner, "Ada")
        XCTAssertEqual(items[0].done, false)
        XCTAssertEqual(items[0].seconds, 75)
        XCTAssertEqual(items[1].text, "Confirm launch date")
        XCTAssertEqual(items[1].done, true)
    }

    @MainActor
    func testGranolaSyncStopsWhenDisabledMidSleepEvenIfKeychainHasKey() async throws {
        let key = ExternalImporter.granolaConfiguredDefaultsKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved {
                UserDefaults.standard.set(saved, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let appState = AppState(audioInputDeviceManager: AudioInputDeviceManager(
            deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
        ))
        defer { appState.shutdown() }
        let importer = appState.externalImporter
        defer {
            importer.readGranolaKeyResult = {
                KeychainHelper.readResult(key: ExternalImporter.granolaKeychainKey)
            }
        }

        final class Counter: @unchecked Sendable {
            var count = 0
        }
        let readCounter = Counter()
        UserDefaults.standard.set(true, forKey: key)
        importer.readGranolaKeyResult = {
            readCounter.count += 1
            return .found("fake-granola-key")
        }

        let task = importer.startGranolaSync(initialDelay: .milliseconds(80), interval: .seconds(60))
        let finished = expectation(description: "Granola sync loop stops once disabled mid-sleep")
        let observer = Task { @MainActor in
            await task.value
            finished.fulfill()
        }
        defer {
            task.cancel()
            observer.cancel()
        }
        try await Task.sleep(for: .milliseconds(15))
        UserDefaults.standard.set(false, forKey: key)
        await fulfillment(of: [finished], timeout: 2.0)
        XCTAssertEqual(readCounter.count, 0)
    }

    @MainActor
    func testExternallyDrivenGlassCircleControllerTracksLearningWhisperAbsorptionClear() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no screen available to host GlassCircleController")
        let dataStore = DataStore(storeURLOverride: tempRoot.appendingPathComponent("GlassCircleTest.store"))
        await dataStore.setup()
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore
        )
        defer { appState.shutdown() }

        let settings = appState.settingsManager
        let savedStyle = settings.dictationIndicatorStyle
        let savedLayout = settings.bottomPillLayout
        let savedCircle = settings.glassCircleEnabled
        let savedHide = settings.glassCircleHideWhenIdle
        defer {
            settings.dictationIndicatorStyle = savedStyle
            settings.bottomPillLayout = savedLayout
            settings.glassCircleEnabled = savedCircle
            settings.glassCircleHideWhenIdle = savedHide
        }
        settings.dictationIndicatorStyle = .bottomPill
        settings.bottomPillLayout = .glass
        settings.glassCircleEnabled = true
        settings.glassCircleHideWhenIdle = true

        let controller = GlassCircleController(coordinator: appState.notchCoordinator, appState: appState)
        controller.setExternallyDriven(true)
        controller.setup()
        defer { controller.teardown() }

        let snapshot = IndicatorVisualizationSnapshot(
            activeDictationStyle: .bottomPill,
            activeMeetingStyle: .screenEdge,
            overlayState: .idle,
            isRecordingLocked: false,
            liveText: nil,
            micInfo: nil,
            isAudioInputSilent: false,
            isOverlayReadyForPresentation: true,
            modelTransfer: nil,
            learningPromptSurface: .glassCircle,
            isNotchHiddenSetting: false,
            isMeetingRecording: false,
            isHotMicActive: false
        )
        controller.render(snapshot: snapshot, isActiveForSelection: true)

        let prompt = WordLearningPrompt(
            kind: .confirmSuggestion(pair: WordLearningPair(spoken: "teh", written: "the"))
        )
        appState.notchCoordinator.presentLearningPrompt(
            prompt,
            on: .glassCircle,
            countdown: WordLearningCountdown(duration: 2.8)
        )
        appState.notchCoordinator.clearLearningPrompt(exit: .absorb)

        for _ in 0..<40 where !controller.presentationModelForTesting.isWhisperSettling {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(controller.presentationModelForTesting.isWhisperSettling)

        appState.notchCoordinator.endLearningWhisperAbsorption()
        for _ in 0..<40 where controller.presentationModelForTesting.isWhisperSettling {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertFalse(controller.presentationModelForTesting.isWhisperSettling)
    }

    @MainActor
    func testWebUIBridgeNavigatePreservesPendingNavigationWhenPushFails() {
        let appState = AppState(audioInputDeviceManager: AudioInputDeviceManager(
            deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
        ))
        defer { appState.shutdown() }
        let bridge = WebUIBridge(appState: appState, surface: .main)
        bridge.isWebReady = true
        bridge.setVisible(true)
        defer { bridge.tearDown() }

        let route = WebNavigationRoute(screen: "settings", section: "ai", anchor: "sec-notes-ask-engine")
        bridge.navigate(to: route)
        XCTAssertEqual(bridge.pendingNavigation, route)
    }
}
