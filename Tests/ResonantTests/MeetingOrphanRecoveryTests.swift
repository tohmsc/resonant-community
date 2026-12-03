import Foundation
import SwiftData
import XCTest
@testable import Resonant

@MainActor
final class MeetingOrphanRecoveryTests: XCTestCase {

    private var tempDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-orphan-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        try await super.tearDown()
    }

    @discardableResult
    private func writeFile(at url: URL, contents: String = "test") throws -> URL {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func writeAudioStem(
        sessionID: UUID,
        appSupportRoot: URL,
        suffix: String = "-mic.wav",
        contents: String = "audio"
    ) throws -> URL {
        let url = appSupportRoot
            .appendingPathComponent("meetings-active/audio", isDirectory: true)
            .appendingPathComponent("\(sessionID.uuidString.lowercased())\(suffix)")
        return try writeFile(at: url, contents: contents)
    }

    private func writeSessionJSONL(
        relativePath: String,
        utteranceText: String,
        appSupportRoot: URL? = nil
    ) throws -> URL {
        let baseRoot = appSupportRoot ?? tempDirectory!
        let url = baseRoot.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let record = MeetingSessionRecord(
            speaker: .you,
            text: utteranceText,
            timestamp: Date()
        )
        var line = try encoder.encode(record)
        line.append(contentsOf: "\n".utf8)
        try line.write(to: url)
        return url
    }

    func testRecoverOrphanedSessionsIgnoresLiveSessionStartedAfterLaunchSnapshot() async throws {
        let dataStore = DataStore(storeURLOverride: tempDirectory.appendingPathComponent("Meetings.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: tempDirectory)
        let manager = MeetingRecorderManager()

        let orphanID = UUID()
        let orphanPath = "meetings-active/\(orphanID.uuidString).jsonl"
        let orphanURL = try writeSessionJSONL(relativePath: orphanPath, utteranceText: "Prior crashed meeting words")
        let orphanAudioURL = try writeAudioStem(sessionID: orphanID, appSupportRoot: tempDirectory)

        let savedOrphan = await dataStore.performBackgroundWrite { context in
            let entry = MeetingEntry(
                id: orphanID,
                startedAt: Date().addingTimeInterval(-300),
                detectedApp: "Zoom",
                customTitle: "Prior Orphan",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: orphanPath
            )
            context.insert(entry)
        }
        XCTAssertNotNil(savedOrphan)

        let priorOrphanIDs = await manager.snapshotOrphanedSessionIDs(dataStore: dataStore)
        XCTAssertEqual(priorOrphanIDs, [orphanID])

        // Simulate a brand-new live meeting starting while launch authorizations await.
        let liveID = UUID()
        let livePath = "meetings-active/\(liveID.uuidString).jsonl"
        let liveURL = try writeSessionJSONL(relativePath: livePath, utteranceText: "Active live session words")
        let liveAudioURL = try writeAudioStem(sessionID: liveID, appSupportRoot: tempDirectory)

        let savedLive = await dataStore.performBackgroundWrite { context in
            let entry = MeetingEntry(
                id: liveID,
                startedAt: Date(),
                detectedApp: "Meet",
                customTitle: "Live Meeting",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: livePath
            )
            context.insert(entry)
        }
        XCTAssertNotNil(savedLive)

        let recovery = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            onlySessionIDs: priorOrphanIDs,
            appSupportRoot: tempDirectory
        )

        XCTAssertEqual(recovery.recoveredCount, 1)
        XCTAssertEqual(recovery.missingCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanAudioURL.path))
        XCTAssertNil(dataStore.meetingEntry(id: orphanID)?.activeJSONLPath)

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: liveURL.path),
            "Live session JSONL started after launch snapshot must never be deleted by orphan recovery"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: liveAudioURL.path),
            "Live session audio stems started after launch snapshot must never be deleted by orphan recovery sweep"
        )
        XCTAssertEqual(
            dataStore.meetingEntry(id: liveID)?.activeJSONLPath,
            livePath,
            "Live session DB row must keep its activeJSONLPath"
        )
    }

    func testRecoverOrphanedSessionsHonorsCancellationBeforeRecovering() async throws {
        let dataStore = DataStore(storeURLOverride: tempDirectory.appendingPathComponent("Cancelled.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: tempDirectory)
        let manager = MeetingRecorderManager()

        let orphanID = UUID()
        let orphanPath = "meetings-active/\(orphanID.uuidString).jsonl"
        let orphanURL = try writeSessionJSONL(relativePath: orphanPath, utteranceText: "Should stay untouched when cancelled")
        let orphanAudioURL = try writeAudioStem(sessionID: orphanID, appSupportRoot: tempDirectory)

        let saved = await dataStore.performBackgroundWrite { context in
            let entry = MeetingEntry(
                id: orphanID,
                startedAt: Date().addingTimeInterval(-120),
                detectedApp: "Zoom",
                customTitle: "Cancelled Recovery Orphan",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: orphanPath
            )
            context.insert(entry)
        }
        XCTAssertNotNil(saved)

        let task = Task { @MainActor in
            await manager.recoverOrphanedSessions(
                dataStore: dataStore,
                archiveWriter: archiveWriter,
                onlySessionIDs: [orphanID],
                appSupportRoot: self.tempDirectory
            )
        }
        task.cancel()
        let recovery = await task.value

        XCTAssertEqual(recovery, .init())
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanAudioURL.path))
        XCTAssertEqual(dataStore.meetingEntry(id: orphanID)?.activeJSONLPath, orphanPath)
    }

    func testRecoverOrphanedSessionsScopesSweepAndAuxiliaryCleanupToInjectedLocations() async throws {
        let dataStore = DataStore(storeURLOverride: tempDirectory.appendingPathComponent("ScopedSweep.store"))
        await dataStore.setup()
        let manager = MeetingRecorderManager()

        let targetRoot = tempDirectory.appendingPathComponent("target-root", isDirectory: true)
        let unrelatedRoot = tempDirectory.appendingPathComponent("unrelated-root", isDirectory: true)
        let targetTempDir = tempDirectory.appendingPathComponent("target-temp", isDirectory: true)
        let unrelatedTempDir = tempDirectory.appendingPathComponent("unrelated-temp", isDirectory: true)

        let targetAudio = try writeAudioStem(sessionID: UUID(), appSupportRoot: targetRoot)
        let unrelatedAudio = try writeAudioStem(sessionID: UUID(), appSupportRoot: unrelatedRoot)

        let targetVaultTemp = try writeFile(
            at: targetRoot.appendingPathComponent("VoiceProfile/.speaker-voiceprints.json.tmp-stale")
        )
        let targetClusterTemp = try writeFile(
            at: targetRoot.appendingPathComponent("VoiceProfile/meeting-clusters/.cluster.tmp-stale")
        )
        let targetVaultValid = try writeFile(
            at: targetRoot.appendingPathComponent("VoiceProfile/speaker-voiceprints.json"),
            contents: "{}"
        )

        let unrelatedVaultTemp = try writeFile(
            at: unrelatedRoot.appendingPathComponent("VoiceProfile/.speaker-voiceprints.json.tmp-stale")
        )
        let unrelatedClusterTemp = try writeFile(
            at: unrelatedRoot.appendingPathComponent("VoiceProfile/meeting-clusters/.cluster.tmp-stale")
        )
        let unrelatedVaultValid = try writeFile(
            at: unrelatedRoot.appendingPathComponent("VoiceProfile/speaker-voiceprints.json"),
            contents: "{}"
        )

        let targetFluidTemp = try writeFile(
            at: targetTempDir.appendingPathComponent("fluidaudio-streaming-stale.raw")
        )
        let unrelatedFluidTemp = try writeFile(
            at: unrelatedTempDir.appendingPathComponent("fluidaudio-streaming-stale.raw")
        )

        let recovery = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: ArchiveWriter(appSupportRoot: targetRoot),
            onlySessionIDs: [],
            appSupportRoot: targetRoot,
            temporaryDirectory: targetTempDir
        )

        XCTAssertEqual(recovery, .init())
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetAudio.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetVaultTemp.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetClusterTemp.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetFluidTemp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: targetVaultValid.path))

        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedAudio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedVaultTemp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedClusterTemp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedVaultValid.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedFluidTemp.path))

        // Omitting `temporaryDirectory` still scopes audio and voiceprint cleanup to
        // `appSupportRoot` and leaves unrelated roots/temp dirs untouched.
        let targetRoot2 = tempDirectory.appendingPathComponent("target-root-2", isDirectory: true)
        let targetRoot2Audio = try writeAudioStem(sessionID: UUID(), appSupportRoot: targetRoot2)
        let targetRoot2VaultTemp = try writeFile(
            at: targetRoot2.appendingPathComponent("VoiceProfile/.speaker-voiceprints.json.tmp-stale")
        )

        let recoveryWithoutTempDir = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: ArchiveWriter(appSupportRoot: targetRoot2),
            onlySessionIDs: [],
            appSupportRoot: targetRoot2
        )

        XCTAssertEqual(recoveryWithoutTempDir, .init())
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetRoot2Audio.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetRoot2VaultTemp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedAudio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedVaultTemp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedClusterTemp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedFluidTemp.path))
    }

    func testRecoverOrphanedSessionsSweepsOrphanAudioWithoutDatabaseMarkers() async throws {
        // Case 1: Empty launch snapshot (`onlySessionIDs: []`) still sweeps unattached
        // orphan WAVs while preserving any live session that already has a DB marker.
        let root1 = tempDirectory.appendingPathComponent("empty-snapshot", isDirectory: true)
        let dataStore1 = DataStore(storeURLOverride: root1.appendingPathComponent("Store.store"))
        await dataStore1.setup()
        let manager1 = MeetingRecorderManager()

        let unattachedOrphan1 = try writeAudioStem(sessionID: UUID(), appSupportRoot: root1)
        let liveDBSessionID = UUID()
        let liveDBAudio = try writeAudioStem(sessionID: liveDBSessionID, appSupportRoot: root1)
        let savedLive = await dataStore1.performBackgroundWrite { context in
            let entry = MeetingEntry(
                id: liveDBSessionID,
                startedAt: Date(),
                detectedApp: "Zoom",
                customTitle: "Live DB Session",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: "meetings-active/\(liveDBSessionID.uuidString).jsonl"
            )
            context.insert(entry)
        }
        XCTAssertNotNil(savedLive)

        let result1 = await manager1.recoverOrphanedSessions(
            dataStore: dataStore1,
            archiveWriter: ArchiveWriter(appSupportRoot: root1),
            onlySessionIDs: [],
            appSupportRoot: root1
        )
        XCTAssertEqual(result1, .init())
        XCTAssertFalse(FileManager.default.fileExists(atPath: unattachedOrphan1.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveDBAudio.path))

        // Case 2: Unfiltered call (`onlySessionIDs: nil`) with zero DB markers
        // (`eligibleOrphans.isEmpty`) still sweeps crash-leftover orphan WAVs.
        let root2 = tempDirectory.appendingPathComponent("empty-eligible", isDirectory: true)
        let dataStore2 = DataStore(storeURLOverride: root2.appendingPathComponent("Store.store"))
        await dataStore2.setup()
        let manager2 = MeetingRecorderManager()
        let unattachedOrphan2 = try writeAudioStem(sessionID: UUID(), appSupportRoot: root2, suffix: "-system.wav")

        let result2 = await manager2.recoverOrphanedSessions(
            dataStore: dataStore2,
            archiveWriter: ArchiveWriter(appSupportRoot: root2),
            onlySessionIDs: nil,
            appSupportRoot: root2
        )
        XCTAssertEqual(result2, .init())
        XCTAssertFalse(FileManager.default.fileExists(atPath: unattachedOrphan2.path))

        // Case 3: Active in-memory recording with empty snapshot (`onlySessionIDs: []`)
        // sweeps unattached orphan WAVs while preserving the active session's WAV.
        let root3 = tempDirectory.appendingPathComponent("active-session", isDirectory: true)
        let dataStore3 = DataStore(storeURLOverride: root3.appendingPathComponent("Store.store"))
        await dataStore3.setup()
        let manager3 = MeetingRecorderManager()
        let activeID = UUID()
        manager3.beginRecordingForTesting(sessionID: activeID)
        let activeAudio = try writeAudioStem(sessionID: activeID, appSupportRoot: root3)
        let unattachedOrphan3 = try writeAudioStem(sessionID: UUID(), appSupportRoot: root3)

        let result3 = await manager3.recoverOrphanedSessions(
            dataStore: dataStore3,
            archiveWriter: ArchiveWriter(appSupportRoot: root3),
            onlySessionIDs: [],
            appSupportRoot: root3
        )
        XCTAssertEqual(result3, .init())
        XCTAssertFalse(FileManager.default.fileExists(atPath: unattachedOrphan3.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeAudio.path))
    }

    func testRecoverOrphanedSessionsSkipsSweepWhenActiveMarkerLookupFails() async throws {
        let root = tempDirectory.appendingPathComponent("failed-lookup-root", isDirectory: true)
        let tempDir = tempDirectory.appendingPathComponent("failed-lookup-temp", isDirectory: true)
        // Intentionally omit `setup()` so `fetchInBackgroundChecked` fails closed.
        let unavailableStore = DataStore(storeURLOverride: root.appendingPathComponent("UnsetStore.store"))
        let manager = MeetingRecorderManager()

        let orphanWAV = try writeAudioStem(sessionID: UUID(), appSupportRoot: root)
        let fluidTemp = try writeFile(
            at: tempDir.appendingPathComponent("fluidaudio-streaming-stale.raw")
        )

        let emptyRecovery = await manager.recoverOrphanedSessions(
            dataStore: unavailableStore,
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            onlySessionIDs: [],
            appSupportRoot: root,
            temporaryDirectory: tempDir
        )
        XCTAssertEqual(emptyRecovery, .init())
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanWAV.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fluidTemp.path))

        let unfilteredRecovery = await manager.recoverOrphanedSessions(
            dataStore: unavailableStore,
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            onlySessionIDs: nil,
            appSupportRoot: root,
            temporaryDirectory: tempDir
        )
        XCTAssertEqual(unfilteredRecovery, .init())
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanWAV.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fluidTemp.path))
    }

    func testRecoverOrphanedSessionsPreservesTranscriptAndAudioWhenArchiveWriteFails() async throws {
        let root = tempDirectory.appendingPathComponent("archive-fail-root", isDirectory: true)
        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Store.store"))
        await dataStore.setup()
        let manager = MeetingRecorderManager()

        // Block archive directory creation with a regular file so `writeMeeting`
        // cannot persist Markdown (`markdownPath` becomes nil).
        try writeFile(at: root.appendingPathComponent("archive"), contents: "not-a-directory")

        let orphanID = UUID()
        let orphanPath = "meetings-active/\(orphanID.uuidString).jsonl"
        let orphanJSONL = try writeSessionJSONL(
            relativePath: orphanPath,
            utteranceText: "Must survive archive failure",
            appSupportRoot: root
        )
        let orphanWAV = try writeAudioStem(sessionID: orphanID, appSupportRoot: root)

        let saved = await dataStore.performBackgroundWrite { context in
            let entry = MeetingEntry(
                id: orphanID,
                startedAt: Date().addingTimeInterval(-300),
                detectedApp: "Zoom",
                customTitle: "Archive Fail Meeting",
                durationSeconds: 0,
                wordCount: 0,
                markdownPath: "stale/should-not-count.md",
                activeJSONLPath: orphanPath
            )
            context.insert(entry)
        }
        XCTAssertNotNil(saved)

        let recovery = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            onlySessionIDs: [orphanID],
            appSupportRoot: root
        )

        XCTAssertEqual(recovery, .init())
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanJSONL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanWAV.path))
        XCTAssertEqual(dataStore.meetingEntry(id: orphanID)?.activeJSONLPath, orphanPath)
    }

    func testRecoverOrphanedSessionsPreservesTranscriptAndAudioWhenDatabaseUpdateFails() async throws {
        // Case A: JSONL present, but DB update fails after archive write.
        let rootA = tempDirectory.appendingPathComponent("db-fail-jsonl-root", isDirectory: true)
        let dataStoreA = DataStore(storeURLOverride: rootA.appendingPathComponent("Store.store"))
        await dataStoreA.setup()
        let managerA = MeetingRecorderManager()

        let orphanIDA = UUID()
        let orphanPathA = "meetings-active/\(orphanIDA.uuidString).jsonl"
        let orphanJSONLA = try writeSessionJSONL(
            relativePath: orphanPathA,
            utteranceText: "Must survive DB write failure",
            appSupportRoot: rootA
        )
        let orphanWAVA = try writeAudioStem(sessionID: orphanIDA, appSupportRoot: rootA)

        let savedA = await dataStoreA.performBackgroundWrite { context in
            let entry = MeetingEntry(
                id: orphanIDA,
                startedAt: Date().addingTimeInterval(-300),
                detectedApp: "Zoom",
                customTitle: "DB Write Fail Meeting",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: orphanPathA
            )
            context.insert(entry)
        }
        XCTAssertNotNil(savedA)

        managerA.beforeOrphanRecoveryDatabaseWriteForTesting = { targetID in
            let idToDelete = targetID
            _ = await dataStoreA.performBackgroundWrite { context in
                var descriptor = FetchDescriptor<MeetingEntry>(
                    predicate: #Predicate { $0.id == idToDelete }
                )
                descriptor.fetchLimit = 1
                if let row = try context.fetch(descriptor).first {
                    context.delete(row)
                }
            }
        }

        let recoveryA = await managerA.recoverOrphanedSessions(
            dataStore: dataStoreA,
            archiveWriter: ArchiveWriter(appSupportRoot: rootA),
            onlySessionIDs: [orphanIDA],
            appSupportRoot: rootA
        )

        XCTAssertEqual(recoveryA, .init())
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanJSONLA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanWAVA.path))

        // Case B: JSONL missing, but DB stub write fails — stems must survive.
        let rootB = tempDirectory.appendingPathComponent("db-fail-missing-root", isDirectory: true)
        let dataStoreB = DataStore(storeURLOverride: rootB.appendingPathComponent("Store.store"))
        await dataStoreB.setup()
        let managerB = MeetingRecorderManager()

        let orphanIDB = UUID()
        let orphanWAVB = try writeAudioStem(sessionID: orphanIDB, appSupportRoot: rootB)
        let savedB = await dataStoreB.performBackgroundWrite { context in
            let entry = MeetingEntry(
                id: orphanIDB,
                startedAt: Date().addingTimeInterval(-300),
                detectedApp: "Meet",
                customTitle: "DB Stub Fail Meeting",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: "meetings-active/\(orphanIDB.uuidString).jsonl"
            )
            context.insert(entry)
        }
        XCTAssertNotNil(savedB)

        managerB.beforeOrphanRecoveryDatabaseWriteForTesting = { targetID in
            let idToDelete = targetID
            _ = await dataStoreB.performBackgroundWrite { context in
                var descriptor = FetchDescriptor<MeetingEntry>(
                    predicate: #Predicate { $0.id == idToDelete }
                )
                descriptor.fetchLimit = 1
                if let row = try context.fetch(descriptor).first {
                    context.delete(row)
                }
            }
        }

        let recoveryB = await managerB.recoverOrphanedSessions(
            dataStore: dataStoreB,
            archiveWriter: ArchiveWriter(appSupportRoot: rootB),
            onlySessionIDs: [orphanIDB],
            appSupportRoot: rootB
        )

        XCTAssertEqual(recoveryB, .init())
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanWAVB.path))
    }

    func testRecoverOrphanedSessionsTempDirectoryOnlySkipsPerSessionRecoveryAndSweepsOnlyTempDir() async throws {
        let unrelatedRoot = tempDirectory.appendingPathComponent("temp-only-unrelated-root", isDirectory: true)
        let targetTempDir = tempDirectory.appendingPathComponent("temp-only-target-temp", isDirectory: true)
        let unrelatedTempDir = tempDirectory.appendingPathComponent("temp-only-unrelated-temp", isDirectory: true)

        let dataStore = DataStore(storeURLOverride: tempDirectory.appendingPathComponent("TempOnly.store"))
        await dataStore.setup()
        let manager = MeetingRecorderManager()

        let orphanID = UUID()
        let orphanPath = "meetings-active/\(orphanID.uuidString).jsonl"
        let saved = await dataStore.performBackgroundWrite { context in
            let entry = MeetingEntry(
                id: orphanID,
                startedAt: Date().addingTimeInterval(-300),
                detectedApp: "Zoom",
                customTitle: "Temp-Only Skip Target",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: orphanPath
            )
            context.insert(entry)
        }
        XCTAssertNotNil(saved)

        let unrelatedAudio = try writeAudioStem(sessionID: orphanID, appSupportRoot: unrelatedRoot)
        let targetFluidTemp = try writeFile(
            at: targetTempDir.appendingPathComponent("fluidaudio-streaming-stale.raw")
        )
        let unrelatedFluidTemp = try writeFile(
            at: unrelatedTempDir.appendingPathComponent("fluidaudio-streaming-stale.raw")
        )

        let recovery = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: ArchiveWriter(appSupportRoot: unrelatedRoot),
            onlySessionIDs: [orphanID],
            appSupportRoot: nil,
            temporaryDirectory: targetTempDir
        )

        XCTAssertEqual(recovery, .init())
        XCTAssertEqual(dataStore.meetingEntry(id: orphanID)?.activeJSONLPath, orphanPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetFluidTemp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedFluidTemp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedAudio.path))
    }
}
