import Foundation
import XCTest
@testable import Resonant

@MainActor
final class MemoryToolsAndPrivacyTests: XCTestCase {
    private var tempRoot: URL!
    private var dataStore: DataStore!
    private var memoryPaths: MemoryStoragePaths!
    private var originalIsHIPAA: (() -> Bool)?
    private var originalPathsResolver: ((DataStore) -> MemoryStoragePaths)?
    private var originalClock: (@Sendable () -> Date)?

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantMemoryToolsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        let storeURL = tempRoot.appendingPathComponent("Resonant.store")
        dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        memoryPaths = MemoryStoragePaths.resolve(
            forStoreURL: storeURL,
            directoryOverride: tempRoot.appendingPathComponent("Memory", isDirectory: true)
        )

        originalIsHIPAA = WorkspaceTools.isHIPAAModeEnabled
        originalPathsResolver = WorkspaceTools.memoryPathsResolver
        originalClock = WorkspaceTools.memoryClock

        let capturedPaths = memoryPaths!
        WorkspaceTools.isHIPAAModeEnabled = { false }
        WorkspaceTools.memoryPathsResolver = { _ in capturedPaths }
    }

    override func tearDown() async throws {
        if let originalIsHIPAA { WorkspaceTools.isHIPAAModeEnabled = originalIsHIPAA }
        if let originalPathsResolver { WorkspaceTools.memoryPathsResolver = originalPathsResolver }
        if let originalClock { WorkspaceTools.memoryClock = originalClock }
        MemoryQueryService.evictCachedReader(for: memoryPaths)
        dataStore = nil
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testHIPAAGateAndUnavailableNonFallbackContract() async throws {
        // Seed SwiftData with a dictation so legacy `search` WOULD find it.
        let dictation = DictationEntry(
            id: UUID(),
            text: "Unique cobalt_nonfallback_token in SwiftData only.",
            appName: "Notes",
            bundleId: "com.apple.Notes",
            wordCount: 7,
            duration: 2.0,
            mode: .dictation,
            date: Date()
        )
        _ = await dataStore.save(dictation)

        // Legacy search finds it:
        let legacyResult = await WorkspaceTools.handle(
            tool: "search",
            arguments: ["query": .string("cobalt_nonfallback_token")],
            dataStore: dataStore
        )
        XCTAssertFalse(legacyResult.isError)
        XCTAssertEqual(legacyResult.payload.objectValue?["results"]?.arrayValue?.count, 1)

        // Memory DB not built yet -> memory_search MUST return status=unavailable and NEVER fall back!
        let unavailableSearch = await WorkspaceTools.handle(
            tool: "memory_search",
            arguments: ["query": .string("cobalt_nonfallback_token")],
            dataStore: dataStore
        )
        XCTAssertFalse(unavailableSearch.isError)
        XCTAssertEqual(unavailableSearch.payload.objectValue?["status"]?.stringValue, "unavailable")
        XCTAssertEqual(unavailableSearch.payload.objectValue?["results"]?.arrayValue?.count, 0)

        let unavailableCommitments = await WorkspaceTools.handle(
            tool: "list_commitments",
            arguments: [:],
            dataStore: dataStore
        )
        XCTAssertEqual(unavailableCommitments.payload.objectValue?["status"]?.stringValue, "unavailable")

        // Build index so data IS ready.
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(
            store: store,
            inventory: SwiftDataMemoryInventoryProvider(containerProvider: { [dataStore] in
                await MainActor.run { dataStore?.container }
            })
        )
        _ = try await reconciler.reconcileNow()

        let readySearch = await WorkspaceTools.handle(
            tool: "memory_search",
            arguments: ["query": .string("cobalt_nonfallback_token")],
            dataStore: dataStore
        )
        XCTAssertEqual(readySearch.payload.objectValue?["status"]?.stringValue, "ready")
        XCTAssertEqual(readySearch.payload.objectValue?["results"]?.arrayValue?.count, 1)

        // Enable HIPAA mode -> memory_search & list_commitments MUST refuse disclosure across both WorkspaceTools and MCPTools!
        WorkspaceTools.isHIPAAModeEnabled = { true }

        let hipaaSearchWS = await WorkspaceTools.handle(
            tool: "memory_search",
            arguments: ["query": .string("cobalt_nonfallback_token")],
            dataStore: dataStore
        )
        XCTAssertTrue(hipaaSearchWS.isError)
        XCTAssertTrue(hipaaSearchWS.errorMessage?.contains("HIPAA") == true)

        let hipaaSearchMCP = await MCPTools.handle(
            tool: "memory_search",
            arguments: ["query": .string("cobalt_nonfallback_token")],
            dataStore: dataStore
        )
        XCTAssertEqual(hipaaSearchMCP.isError, true)
        XCTAssertTrue(hipaaSearchMCP.content.first?.text?.contains("HIPAA") == true)

        let hipaaCommitmentsMCP = await MCPTools.handle(
            tool: "list_commitments",
            arguments: [:],
            dataStore: dataStore
        )
        XCTAssertEqual(hipaaCommitmentsMCP.isError, true)
        XCTAssertTrue(hipaaCommitmentsMCP.content.first?.text?.contains("HIPAA") == true)

        // Pause memory -> non-fallback returns paused even with HIPAA off.
        WorkspaceTools.isHIPAAModeEnabled = { false }
        try await reconciler.clearAndPause()
        let pausedSearch = await WorkspaceTools.handle(
            tool: "memory_search",
            arguments: ["query": .string("cobalt_nonfallback_token")],
            dataStore: dataStore
        )
        XCTAssertEqual(pausedSearch.payload.objectValue?["status"]?.stringValue, "paused")
        XCTAssertEqual(pausedSearch.payload.objectValue?["results"]?.arrayValue?.count, 0)

        let pausedMCP = await MCPTools.handle(
            tool: "memory_search",
            arguments: ["query": .string("cobalt_nonfallback_token")],
            dataStore: dataStore
        )
        XCTAssertNil(pausedMCP.isError)
        XCTAssertTrue(pausedMCP.content.first?.text?.contains("paused") == true)

        await store.checkpointAndClose()
    }

    func testReadTimeDriftingClockAndReindexDoesNotResetCommitmentAge() async throws {
        let day0 = Date(timeIntervalSince1970: 1_750_000_000)
        let day5 = day0.addingTimeInterval(5 * 86_400 + 3600)
        let day15 = day0.addingTimeInterval(15 * 86_400 + 3600)

        let openItem = MeetingActionItem(text: "Write migration spec", owner: "You", dueDate: nil, isCompleted: false)
        let pastDueItem = MeetingActionItem(text: "Approve vendor invoice", owner: "Alice", dueDate: "2025-06-16", isCompleted: false)
        let completedItem = MeetingActionItem(text: "Book venue", owner: "You", dueDate: nil, isCompleted: true)

        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: day0,
            endedAt: day0.addingTimeInterval(1800),
            customTitle: "Ops Sync",
            attendeeNamesJSON: encodeJSONStringArray(["Alice"]),
            attendeeEmailsJSON: encodeJSONStringArray(["alice@example.com"]),
            actionItemsJSON: encodeJSONCodable([openItem, pastDueItem, completedItem])
        )
        _ = await dataStore.save(meeting)

        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(
            store: store,
            inventory: SwiftDataMemoryInventoryProvider(containerProvider: { [dataStore] in
                await MainActor.run { dataStore?.container }
            })
        )
        _ = try await reconciler.reconcileNow()

        // On Day 5: openItem is open (5 days < 14), completedItem is completed.
        WorkspaceTools.memoryClock = { day5 }
        let day5Open = await WorkspaceTools.handle(
            tool: "list_commitments",
            arguments: ["status": .string("open"), "owner": .string("me")],
            dataStore: dataStore
        )
        let day5OpenItems = day5Open.payload.objectValue?["commitments"]?.arrayValue ?? []
        XCTAssertEqual(day5OpenItems.count, 1)
        XCTAssertEqual(day5OpenItems[0].objectValue?["text"]?.stringValue, "Write migration spec")
        XCTAssertEqual(day5OpenItems[0].objectValue?["status"]?.stringValue, "open")

        // On Day 15: openItem has aged > 14 days -> MUST compute as drifting at read time!
        WorkspaceTools.memoryClock = { day15 }
        let day15Drifting = await WorkspaceTools.handle(
            tool: "list_commitments",
            arguments: ["status": .string("drifting"), "owner": .string("me")],
            dataStore: dataStore
        )
        let driftingItems = day15Drifting.payload.objectValue?["commitments"]?.arrayValue ?? []
        XCTAssertEqual(driftingItems.count, 1)
        XCTAssertEqual(driftingItems[0].objectValue?["text"]?.stringValue, "Write migration spec")
        XCTAssertEqual(driftingItems[0].objectValue?["status"]?.stringValue, "drifting")
        XCTAssertEqual(driftingItems[0].objectValue?["age_days"]?.intValue, 15)

        // Rebuild the entire index on Day 15 -> commitment age MUST NOT reset!
        _ = try await reconciler.rebuild()
        let afterRebuildDrifting = await WorkspaceTools.handle(
            tool: "list_commitments",
            arguments: ["status": .string("drifting"), "owner": .string("me")],
            dataStore: dataStore
        )
        let postRebuildItems = afterRebuildDrifting.payload.objectValue?["commitments"]?.arrayValue ?? []
        XCTAssertEqual(postRebuildItems.count, 1)
        XCTAssertEqual(postRebuildItems[0].objectValue?["age_days"]?.intValue, 15)

        // Filter by owner=others and person=Alice
        let aliceResult = await WorkspaceTools.handle(
            tool: "list_commitments",
            arguments: ["owner": .string("others"), "person": .string("alice")],
            dataStore: dataStore
        )
        let aliceItems = aliceResult.payload.objectValue?["commitments"]?.arrayValue ?? []
        XCTAssertEqual(aliceItems.count, 1)
        XCTAssertEqual(aliceItems[0].objectValue?["text"]?.stringValue, "Approve vendor invoice")

        // Dismiss openItem via overrides -> excluded from list_commitments.
        let stableID = try XCTUnwrap(postRebuildItems[0].objectValue?["stable_item_id"]?.stringValue)
        try store.overridesStore.dismissCommitment(key: stableID)
        let afterDismiss = await WorkspaceTools.handle(
            tool: "list_commitments",
            arguments: ["status": .string("drifting"), "owner": .string("me")],
            dataStore: dataStore
        )
        XCTAssertEqual(afterDismiss.payload.objectValue?["commitments"]?.arrayValue?.count, 0)

        await store.checkpointAndClose()
    }

    func testLocalAPIServerExposesMemoryToolsBehindBearerAuthAndEnforcesHIPAA() async throws {
        let dictation = DictationEntry(
            id: UUID(),
            text: "Local API auth test for orchid_memory_token.",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            wordCount: 7,
            duration: 2.0,
            mode: .dictation,
            date: Date()
        )
        _ = await dataStore.save(dictation)

        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(
            store: store,
            inventory: SwiftDataMemoryInventoryProvider(containerProvider: { [dataStore] in
                await MainActor.run { dataStore?.container }
            })
        )
        _ = try await reconciler.reconcileNow()

        let server = LocalAPIServer(queryEngine: WorkspaceQueryEngine(dataStore: dataStore))
        server.start(port: 0)
        defer { server.stop() }

        // Wait briefly for NWListener to bind an ephemeral loopback port.
        for _ in 0..<50 where !server.isRunning {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(server.isRunning, "LocalAPIServer should start on an ephemeral port")
        let port = server.port
        XCTAssertGreaterThan(port, 0)

        let tokenURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".resonant/api.token")
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Public /status MUST NOT expose memory index status fields.
        let (publicData, publicResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/v1/status")!)
        XCTAssertEqual((publicResp as? HTTPURLResponse)?.statusCode, 200)
        let publicJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: publicData) as? [String: Any])
        XCTAssertNil(publicJSON["workspace_generation"])
        XCTAssertNil(publicJSON["counts_by_source_type"])

        // 2. Unauthenticated memory_status MUST return 401.
        let (_, unauthResp) = try await URLSession.shared.data(
            from: URL(string: "http://127.0.0.1:\(port)/v1/tools/call?name=memory_status")!
        )
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

        // 3. Authenticated POST /v1/tools/call memory_status returns 200 with deterministic_only.
        var statusReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/tools/call")!)
        statusReq.httpMethod = "POST"
        statusReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        statusReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        statusReq.httpBody = Data("{\"name\":\"memory_status\",\"arguments\":{}}".utf8)
        let (statusData, statusHTTP) = try await URLSession.shared.data(for: statusReq)
        XCTAssertEqual((statusHTTP as? HTTPURLResponse)?.statusCode, 200)
        let statusObj = try XCTUnwrap(JSONSerialization.jsonObject(with: statusData) as? [String: Any])
        let statusPayload = try XCTUnwrap(statusObj["payload"] as? [String: Any])
        XCTAssertEqual(statusPayload["state"] as? String, "ready")
        XCTAssertEqual(statusPayload["coverage_mode"] as? String, "deterministic_only")

        // 4. Authenticated memory_search returns hit with citation.
        var searchReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/tools/call")!)
        searchReq.httpMethod = "POST"
        searchReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        searchReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        searchReq.httpBody = Data("{\"name\":\"memory_search\",\"arguments\":{\"query\":\"orchid_memory_token\"}}".utf8)
        let (searchData, searchHTTP) = try await URLSession.shared.data(for: searchReq)
        XCTAssertEqual((searchHTTP as? HTTPURLResponse)?.statusCode, 200)
        let searchObj = try XCTUnwrap(JSONSerialization.jsonObject(with: searchData) as? [String: Any])
        let searchPayload = try XCTUnwrap(searchObj["payload"] as? [String: Any])
        XCTAssertEqual(searchPayload["count"] as? Int, 1)

        // 5. HIPAA mode denies memory_search over LocalAPI too (HTTP 400 + isError: true).
        WorkspaceTools.isHIPAAModeEnabled = { true }
        let (hipaaData, hipaaHTTP) = try await URLSession.shared.data(for: searchReq)
        XCTAssertEqual((hipaaHTTP as? HTTPURLResponse)?.statusCode, 400)
        let hipaaObj = try XCTUnwrap(JSONSerialization.jsonObject(with: hipaaData) as? [String: Any])
        XCTAssertEqual(hipaaObj["isError"] as? Bool, true)

        await store.checkpointAndClose()
    }

    /// P1-5: Headless `save_meeting_refinement` writes an external invalidation sidecar so
    /// subsequent reads report `.stale` rather than silently serving the pre-refinement transcript.
    func testHeadlessSaveMeetingRefinementMarksMemoryStaleUntilReconciled() async throws {
        let supportRoot = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        let meetingsDir = supportRoot.appendingPathComponent("meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: meetingsDir, withIntermediateDirectories: true)

        let relPath = "meetings/refine-stale.md"
        let originalMD = """
        # Architecture Sync

        ## Transcript

        **You** (00:00:05) <!-- speaker:you -->
        Pre-refinement transcript contains stale_before_refine_token.
        """
        try originalMD.write(to: supportRoot.appendingPathComponent(relPath), atomically: true, encoding: .utf8)

        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 1_750_000_000),
            endedAt: Date(timeIntervalSince1970: 1_750_001_000),
            customTitle: "Architecture Sync",
            markdownPath: relPath
        )
        _ = await dataStore.save(meeting)

        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(
            store: store,
            inventory: SwiftDataMemoryInventoryProvider(
                containerProvider: { [dataStore] in await MainActor.run { dataStore?.container } },
                appSupportRoot: supportRoot
            )
        )
        _ = try await reconciler.reconcileNow()

        let beforeRefine = await WorkspaceTools.handle(
            tool: "memory_search",
            arguments: ["query": .string("stale_before_refine_token")],
            dataStore: dataStore
        )
        XCTAssertEqual(beforeRefine.payload.objectValue?["status"]?.stringValue, "ready")
        XCTAssertEqual(beforeRefine.payload.objectValue?["count"]?.intValue, 1)

        // Simulate headless MCP `save_meeting_refinement` (GUI reconciler has not run yet).
        let refineResult = await WorkspaceTools.saveMeetingRefinement(
            args: [
                "id": .string(meeting.id.uuidString),
                "refined_transcript": .string("**You** (00:00:05) <!-- speaker:you -->\nPost-refinement transcript contains fresh_after_refine_token.")
            ],
            dataStore: dataStore,
            appSupportRoot: supportRoot
        )
        XCTAssertFalse(refineResult.isError)
        XCTAssertEqual(refineResult.payload.objectValue?["memoryInvalidationRecorded"]?.boolValue, true)

        // Round 3 P1-4: Invalidation marker timestamp MUST be sampled AFTER SwiftData commit
        // (i.e. >= `refinedTranscriptUpdatedAt`, never reusing the earlier pre-commit timestamp).
        if case .valid(let marker) = memoryPaths.readInvalidationMarkerChecked() {
            if let persistedUpdatedAt = meeting.refinedTranscriptUpdatedAt {
                XCTAssertGreaterThanOrEqual(
                    marker.invalidatedAt.timeIntervalSince1970,
                    persistedUpdatedAt.timeIntervalSince1970 - 0.001,
                    "Invalidation timestamp must be sampled at or after SwiftData commit"
                )
            }
        } else {
            XCTFail("Expected valid invalidation marker after save_meeting_refinement")
        }

        // Subsequent memory_search & memory_status MUST report `stale` rather than serving pre-refinement text!
        let staleSearch = await WorkspaceTools.handle(
            tool: "memory_search",
            arguments: ["query": .string("stale_before_refine_token")],
            dataStore: dataStore
        )
        XCTAssertEqual(staleSearch.payload.objectValue?["status"]?.stringValue, "stale")
        XCTAssertEqual(staleSearch.payload.objectValue?["count"]?.intValue, 0)

        let staleStatus = await WorkspaceTools.handle(
            tool: "memory_status",
            arguments: [:],
            dataStore: dataStore
        )
        XCTAssertEqual(staleStatus.payload.objectValue?["state"]?.stringValue, "stale")

        // Once the GUI reconciler runs, the invalidation clears and refined text is indexed!
        _ = try await reconciler.reconcileNow()
        let freshSearch = await WorkspaceTools.handle(
            tool: "memory_search",
            arguments: ["query": .string("fresh_after_refine_token")],
            dataStore: dataStore
        )
        XCTAssertEqual(freshSearch.payload.objectValue?["status"]?.stringValue, "ready")
        XCTAssertEqual(freshSearch.payload.objectValue?["count"]?.intValue, 1)

        await store.checkpointAndClose()
    }

    /// P1-7: MCP text output preserves full 64-char SHA-256 `revision_hash` and `stable_item_id`.
    func testMCPFormattingPreservesFullRevisionHashAndStableItemID() async throws {
        let actionID = UUID()
        let meetingID = UUID()
        let meeting = MeetingEntry(
            id: meetingID,
            startedAt: Date(timeIntervalSince1970: 1_750_000_000),
            endedAt: Date(timeIntervalSince1970: 1_750_001_000),
            customTitle: "Citation Parity Review",
            userNotes: "Verify full_hash_parity_token citation formatting.",
            actionItemsJSON: encodeJSONCodable([
                MeetingActionItem(id: actionID, text: "Verify full citation parity", owner: "You", isCompleted: false)
            ])
        )
        _ = await dataStore.save(meeting)

        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(
            store: store,
            inventory: SwiftDataMemoryInventoryProvider(containerProvider: { [dataStore] in
                await MainActor.run { dataStore?.container }
            })
        )
        _ = try await reconciler.reconcileNow()

        let structuredSearch = await WorkspaceTools.handle(
            tool: "memory_search",
            arguments: ["query": .string("full_hash_parity_token")],
            dataStore: dataStore
        )
        let fullHash = try XCTUnwrap(
            structuredSearch.payload.objectValue?["results"]?.arrayValue?.first?
                .objectValue?["citation"]?.objectValue?["revision_hash"]?.stringValue
        )
        XCTAssertEqual(fullHash.count, 64, "SHA-256 revision hash must be 64 hex chars")

        let mcpSearch = await MCPTools.handle(
            tool: "memory_search",
            arguments: ["query": .string("full_hash_parity_token")],
            dataStore: dataStore
        )
        let mcpSearchText = try XCTUnwrap(mcpSearch.content.first?.text)
        XCTAssertTrue(mcpSearchText.contains("rev=\(fullHash)"), "MCP search output must include full revision_hash")

        let expectedStableID = "meeting:\(meetingID.uuidString.lowercased()):action:\(actionID.uuidString.lowercased())"
        let mcpCommitments = await MCPTools.handle(
            tool: "list_commitments",
            arguments: [:],
            dataStore: dataStore
        )
        let mcpCommitmentsText = try XCTUnwrap(mcpCommitments.content.first?.text)
        XCTAssertTrue(mcpCommitmentsText.contains(expectedStableID), "MCP commitments output must include stable_item_id")
        XCTAssertTrue(mcpCommitmentsText.contains("rev=\(fullHash)"), "MCP commitments output must include full revision_hash")

        await store.checkpointAndClose()
    }

    /// P0-2: `WebUIBridge` `workspace.clear` MUST throw a `BridgeError` (never return `OK(ok: true)`)
    /// when `AppState.clearWorkspace()` returns `false`.
    func testPrivacyBridgeWorkspaceClearThrowsWhenClearFails() async throws {
        let isolatedRoot = tempRoot.appendingPathComponent("IsolatedBridgeApp", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedRoot, withIntermediateDirectories: true)
        let isolatedStoreURL = isolatedRoot.appendingPathComponent("BridgeClear.store")
        let isolatedDataStore = DataStore(storeURLOverride: isolatedStoreURL)
        await isolatedDataStore.setup()
        let derivedMemoryPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedMemoryPaths)
            try? FileManager.default.removeItem(at: derivedMemoryPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedDataStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedRoot),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedRoot),
            recoveryStore: RecoveryStore(rootURL: isolatedRoot)
        )
        let bridge = WebUIBridge(appState: appState, surface: .main)
        defer { bridge.tearDown() }

        // Enter clear-in-progress state via the existing test helper so `clearWorkspace()` returns
        // `false` cleanly without touching app-wide stores (Keychain, WorkspaceSync, Contacts).
        await appState.beginWorkspaceClearQuiescenceForTesting()
        defer { appState.endWorkspaceClearForTesting() }

        do {
            _ = try await bridge.handlePrivacy(method: "workspace.clear", params: [:])
            XCTFail("workspace.clear must throw BridgeError when clearWorkspace() fails")
        } catch let error as WebUIBridge.BridgeError {
            XCTAssertTrue(error.localizedDescription.contains("could not be fully cleared"))
        }
    }

    /// P2: `list_commitments` paginates cleanly past 1,000+ dismissed commitments so an active
    /// commitment at position #1,050 is still returned.
    func testListCommitmentsPaginatesPastOverOneThousandDismissedItems() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let store = MemoryStore(paths: memoryPaths)

        var payloads: [MemoryIndexedSourcePayload] = []
        var dismissedIDs = Set<String>()
        var activeTargetID = ""

        // Create 1,050 commitments: newest 1,049 dismissed, oldest (#0) still active!
        for i in 0..<1_050 {
            let meetingID = UUID().uuidString.lowercased()
            let itemID = UUID().uuidString.lowercased()
            let stableID = "meeting:\(meetingID):action:\(itemID)"
            let observedAt = baseDate.addingTimeInterval(Double(i * 60))
            let text = (i == 0) ? "Surviving deep_paginated_commitment_1050" : "Dismissed commitment \(i)"
            if i == 0 {
                activeTargetID = stableID
            } else {
                dismissedIDs.insert(stableID)
            }
            payloads.append(MemoryIndexedSourcePayload(
                sourceType: .meeting,
                sourceID: meetingID,
                revisionHash: "rev-\(i)",
                sourceUpdatedAt: observedAt,
                startedAt: observedAt,
                endedAt: observedAt,
                title: "Meeting \(i)",
                appName: "Zoom",
                extractionStatus: "deterministic",
                extractorVersion: MemorySchemaConstants.extractorVersion,
                chunks: [],
                mentions: [],
                claims: [
                    MemoryClaimObservation(
                        stableItemID: stableID,
                        kind: "commitment",
                        origin: "meeting_action_item",
                        text: text,
                        ownerRawKey: "self",
                        ownerRole: "me",
                        counterpartyRawKey: nil,
                        topicRawKey: nil,
                        dueText: nil,
                        dueAt: nil,
                        explicitCompleted: false,
                        fieldVariant: MemoryFieldVariant.actionItem,
                        byteStart: 0,
                        byteEnd: text.utf8.count,
                        speakerKey: nil,
                        timestampSec: nil,
                        quote: text,
                        confidence: 1.0,
                        observedAt: observedAt
                    )
                ]
            ))
        }

        try await store.rebuild(with: payloads, now: baseDate.addingTimeInterval(1_050 * 60))
        try store.overridesStore.save(MemoryOverrides(
            dismissedCommitmentKeys: dismissedIDs,
            updatedAt: baseDate
        ))

        let query = MemoryQueryService(paths: memoryPaths, clock: { baseDate.addingTimeInterval(2_000 * 60) })
        let response = query.listCommitments(.init(status: "all", owner: "me", limit: 5))
        XCTAssertEqual(response.status, .ready)
        XCTAssertEqual(response.commitments.count, 1)
        XCTAssertEqual(response.commitments.first?.stableItemID, activeTargetID)
        XCTAssertEqual(response.commitments.first?.text, "Surviving deep_paginated_commitment_1050")

        await store.checkpointAndClose()
    }

    /// Round 3 P1-2: `AppState.clearWorkspace()` MUST capture errors from both
    /// `MeetingVoiceProfileStore().deleteEnrollment()` and `MeetingVoiceprintVault().deleteAll()`
    /// and include them in `fullyCleared` (never swallowing them via `try?`).
    func testClearWorkspaceAccountsForVoiceEnrollmentAndVoiceprintVaultErrors() throws {
        // 1. Verify MeetingVoiceProfileStore.deleteEnrollment() throws when removal fails.
        let voiceDir = tempRoot.appendingPathComponent("VoiceEnrollmentReadOnly", isDirectory: true)
        try FileManager.default.createDirectory(at: voiceDir, withIntermediateDirectories: true)
        let profileStore = MeetingVoiceProfileStore(rootURL: voiceDir)
        try Data("fake-enrollment".utf8).write(to: profileStore.enrollmentURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: voiceDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: voiceDir.path)
        }
        XCTAssertThrowsError(try profileStore.deleteEnrollment())

        // 2. Round 4 P1-2: Verify MeetingVoiceprintVault.deleteAll() throws on temp-file removal
        //    AND directory listing errors (never swallowing with `try?`).
        let vaultDir = tempRoot.appendingPathComponent("VoiceprintVaultTempFailure", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)
        let stuckTemp = vaultDir.appendingPathComponent(".voiceprints.json.tmp-stuck")
        try Data("orphan-temp".utf8).write(to: stuckTemp)
        let vault = MeetingVoiceprintVault(rootURL: vaultDir)

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: vaultDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: vaultDir.path)
        }
        XCTAssertThrowsError(try vault.deleteAll(), "deleteAll must throw when an orphaned .tmp-* file cannot be removed")

        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: vaultDir.path)
        XCTAssertThrowsError(try vault.deleteAll(), "deleteAll must throw when directory listing fails")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: vaultDir.path)

        // 3. Verify AppState.clearWorkspace() does not swallow voiceprint errors with `try?`
        //    and gates `fullyCleared` on `voiceprintsCleared`.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Memory
            .deletingLastPathComponent() // ResonantTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let appStateSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/Resonant/App/AppState.swift"),
            encoding: .utf8
        )
        let start = try XCTUnwrap(appStateSource.range(of: "func clearWorkspace() async -> Bool"))
        let end = try XCTUnwrap(appStateSource.range(of: "private func resumeRuntimeAfterWorkspaceClear("))
        let clearBody = String(appStateSource[start.lowerBound..<end.lowerBound])

        XCTAssertFalse(clearBody.contains("try? MeetingVoiceProfileStore().deleteEnrollment()"))
        XCTAssertFalse(clearBody.contains("try? MeetingVoiceprintVault().deleteAll()"))
        XCTAssertTrue(clearBody.contains("voiceEnrollmentCleared = false"))
        XCTAssertTrue(clearBody.contains("voiceprintVaultCleared = false"))
        XCTAssertTrue(clearBody.contains("&& voiceprintsCleared"))
    }

    /// Round 4 P1-4: If `dataStore.performBackgroundWrite` fails during `save_meeting_refinement`
    /// (e.g., read-only SQLite store), the tool MUST return an explicit error, MUST NOT post
    /// `.meetingRefinementDidSave`, and MUST NOT write `memory_invalidation.json`.
    func testSaveMeetingRefinementReturnsErrorAndSkipsInvalidationWhenSwiftDataCommitFails() async throws {
        let storeDir = tempRoot.appendingPathComponent("ReadOnlySwiftDataStore", isDirectory: true)
        let supportRoot = tempRoot.appendingPathComponent("RefinementCommitFailSupport", isDirectory: true)
        let meetingsDir = supportRoot.appendingPathComponent("meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: meetingsDir, withIntermediateDirectories: true)

        let relPath = "meetings/commit-fail.md"
        try """
        # Commit Failure Test

        ## Transcript

        **You** (00:00:05) <!-- speaker:you -->
        Original text before failed refinement commit.
        """.write(to: supportRoot.appendingPathComponent(relPath), atomically: true, encoding: .utf8)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        await isolatedStore.setup()
        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 1_750_000_000),
            endedAt: Date(timeIntervalSince1970: 1_750_001_000),
            customTitle: "Commit Failure Test",
            markdownPath: relPath
        )
        _ = await isolatedStore.save(meeting)

        // Inject a deterministic SwiftData background save failure so `fetchMappedInBackground`
        // succeeds while `performBackgroundWrite`'s commit fails cleanly.
        enum SimulatedCommitFailure: Error { case backgroundWriteFailed }
        isolatedStore.preSaveHookForTesting = { operation in
            if operation == "background_write_save" {
                throw SimulatedCommitFailure.backgroundWriteFailed
            }
        }
        defer { isolatedStore.preSaveHookForTesting = nil }

        var didReceiveNotification = false
        let token = NotificationCenter.default.addObserver(
            forName: .meetingRefinementDidSave,
            object: meeting.id,
            queue: nil
        ) { _ in
            didReceiveNotification = true
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let result = await WorkspaceTools.saveMeetingRefinement(
            args: [
                "id": .string(meeting.id.uuidString),
                "refined_transcript": .string("**You** (00:00:05) <!-- speaker:you -->\nRefined text that failed to commit.")
            ],
            dataStore: isolatedStore,
            appSupportRoot: supportRoot
        )

        XCTAssertTrue(result.isError, "save_meeting_refinement must return an error when SwiftData commit fails")
        XCTAssertFalse(didReceiveNotification, "Notification must NOT be posted when SwiftData commit fails")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: memoryPaths.invalidationURL.path),
            "memory_invalidation.json must NOT be written when SwiftData commit fails"
        )
    }

    /// Round 5 P1-3: A failed repeat `save_meeting_refinement` MUST NOT clobber the previously
    /// committed refined transcript bytes on disk (writing to a distinct `.refined.md` path and
    /// cleaning up the prior overlay only AFTER SwiftData commits).
    func testFailedRepeatSaveMeetingRefinementPreservesPreviouslyCommittedRefinedBytesOnDisk() async throws {
        let storeDir = tempRoot.appendingPathComponent("RepeatRefinementAtomicityStore", isDirectory: true)
        let supportRoot = tempRoot.appendingPathComponent("RepeatRefinementAtomicitySupport", isDirectory: true)
        let meetingsDir = supportRoot.appendingPathComponent("meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: meetingsDir, withIntermediateDirectories: true)

        let relPath = "meetings/repeat-atomic.md"
        try """
        # Repeat Refinement Atomicity

        ## Transcript

        **You** (00:00:05) <!-- speaker:you -->
        Original base transcript text.
        """.write(to: supportRoot.appendingPathComponent(relPath), atomically: true, encoding: .utf8)

        let isolatedStoreURL = storeDir.appendingPathComponent("Resonant.store")
        let isolatedStore = DataStore(storeURLOverride: isolatedStoreURL)
        await isolatedStore.setup()
        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 1_750_000_000),
            endedAt: Date(timeIntervalSince1970: 1_750_001_000),
            customTitle: "Repeat Refinement Atomicity",
            markdownPath: relPath
        )
        _ = await isolatedStore.save(meeting)

        let derivedPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedPaths)
            try? FileManager.default.removeItem(at: derivedPaths.workspaceDirectory)
        }

        // 1. First refinement succeeds and commits v1 overlay.
        let firstResult = await WorkspaceTools.saveMeetingRefinement(
            args: [
                "id": .string(meeting.id.uuidString),
                "refined_transcript": .string("**You** (00:00:05) <!-- speaker:you -->\nCommitted v1 refined_v1_preserved_token."),
                "summary": .string("Committed v1 summary.")
            ],
            dataStore: isolatedStore,
            appSupportRoot: supportRoot
        )
        XCTAssertFalse(firstResult.isError)
        let firstRefinedPath = try XCTUnwrap(firstResult.payload.objectValue?["refinedTranscriptPath"]?.stringValue)
        XCTAssertTrue(firstRefinedPath.hasSuffix(".refined.md"))
        let firstRefinedURL = supportRoot.appendingPathComponent(firstRefinedPath)
        let firstRefinedBytes = try Data(contentsOf: firstRefinedURL)
        XCTAssertTrue(String(decoding: firstRefinedBytes, as: UTF8.self).contains("refined_v1_preserved_token"))

        // 2. Inject a deterministic SwiftData commit failure for the repeat refinement.
        enum SimulatedRepeatCommitFailure: Error { case backgroundWriteFailed }
        isolatedStore.preSaveHookForTesting = { operation in
            if operation == "background_write_save" {
                throw SimulatedRepeatCommitFailure.backgroundWriteFailed
            }
        }
        defer { isolatedStore.preSaveHookForTesting = nil }

        let failedRepeat = await WorkspaceTools.saveMeetingRefinement(
            args: [
                "id": .string(meeting.id.uuidString),
                "refined_transcript": .string("**You** (00:00:05) <!-- speaker:you -->\nUncommitted v2 refined_v2_should_not_clobber_token."),
                "summary": .string("Uncommitted v2 summary.")
            ],
            dataStore: isolatedStore,
            appSupportRoot: supportRoot
        )
        XCTAssertTrue(failedRepeat.isError, "Repeat refinement must return error when SwiftData commit fails")

        // Previously committed refined file bytes MUST be 100% preserved on disk, and no orphan staged overlay left behind.
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstRefinedURL.path))
        let bytesAfterFailedRepeat = try Data(contentsOf: firstRefinedURL)
        XCTAssertEqual(
            bytesAfterFailedRepeat,
            firstRefinedBytes,
            "Failed repeat refinement must preserve previously committed refined transcript bytes verbatim"
        )
        let refinedFilesAfterFailure = try FileManager.default.contentsOfDirectory(atPath: meetingsDir.path)
            .filter { $0.hasSuffix(".refined.md") }
        XCTAssertEqual(refinedFilesAfterFailure, [firstRefinedURL.lastPathComponent])

        // 3. Clear the fault and verify a succeeding repeat refinement commits a fresh overlay and cleans up v1.
        isolatedStore.preSaveHookForTesting = nil
        let thirdResult = await WorkspaceTools.saveMeetingRefinement(
            args: [
                "id": .string(meeting.id.uuidString),
                "refined_transcript": .string("**You** (00:00:05) <!-- speaker:you -->\nCommitted v3 refined_v3_success_token.")
            ],
            dataStore: isolatedStore,
            appSupportRoot: supportRoot
        )
        XCTAssertFalse(thirdResult.isError)
        let thirdRefinedPath = try XCTUnwrap(thirdResult.payload.objectValue?["refinedTranscriptPath"]?.stringValue)
        XCTAssertTrue(thirdRefinedPath.hasSuffix(".refined.md"))
        XCTAssertNotEqual(thirdRefinedPath, firstRefinedPath)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: firstRefinedURL.path),
            "Superseded refined overlay should be removed only AFTER the new refinement commits"
        )
        let thirdContents = try String(contentsOf: supportRoot.appendingPathComponent(thirdRefinedPath), encoding: .utf8)
        XCTAssertTrue(thirdContents.contains("refined_v3_success_token"))
    }
}
