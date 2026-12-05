import Foundation
import os
import ResonantSync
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

    func testRecoverOrphanedContinuationPreservesExistingAudioRefreshesOriginalAndRecordsID() async throws {
        let root = tempDirectory.appendingPathComponent("continuation-recovery-root", isDirectory: true)
        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let manager = MeetingRecorderManager()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)

        let sessionID = UUID()
        let startedAt = Date().addingTimeInterval(-600)
        let priorCompleted = CompletedMeetingSession(
            id: sessionID,
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(120),
            detectedApp: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            suggestedTitle: "Continued Orphan Call",
            captureContext: .adHoc(title: "Continued Orphan Call", recordingOrigin: .manual),
            speakerAliases: ["you": "You", "participant:SPEAKER_0": "Alex"],
            utterances: [
                MeetingUtterance(
                    text: "Part one discussion",
                    speaker: .participant(id: "SPEAKER_0"),
                    timestamp: startedAt.addingTimeInterval(10),
                    mediaOffsetSeconds: 10
                )
            ],
            liveNotes: "Part 1 note",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )
        let part1Entry = MeetingEntry(
            id: sessionID,
            startedAt: startedAt,
            endedAt: priorCompleted.endedAt,
            detectedApp: "Zoom",
            customTitle: "Continued Orphan Call",
            durationSeconds: 120,
            wordCount: 3,
            speakerAliasesJSON: nil
        )
        part1Entry.speakerAliases = ["you": "You", "participant:SPEAKER_0": "Alex"]
        await archiveWriter.writeMeeting(session: priorCompleted, entry: part1Entry)
        let existingAudioRelPath = "2026-12-04/existing-\(sessionID.uuidString.lowercased()).wav"
        _ = try writeFile(at: root.appendingPathComponent(existingAudioRelPath))
        let originalMarkdownRel = try XCTUnwrap(part1Entry.markdownPath)
        let originalImmutableRel = try XCTUnwrap(part1Entry.originalTranscriptPath)

        // Simulate Part 2 crash recovery: JSONL now has Part 1 + Part 2 utterances, while existing audio must survive.
        let orphanPath = "meetings-active/\(sessionID.uuidString).jsonl"
        let jsonlURL = root.appendingPathComponent(orphanPath)
        try FileManager.default.createDirectory(at: jsonlURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let records = [
            MeetingSessionRecord(
                speaker: .participant(id: "SPEAKER_0"),
                text: "Part one discussion",
                timestamp: startedAt.addingTimeInterval(10),
                mediaOffsetSeconds: 10
            ),
            MeetingSessionRecord(
                speaker: .you,
                text: "Part two follow up after crash",
                timestamp: startedAt.addingTimeInterval(320),
                mediaOffsetSeconds: 130
            ),
        ]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let lines = try records.map { record -> String in
            let data = try encoder.encode(record)
            return String(decoding: data, as: UTF8.self)
        }.joined(separator: "\n") + "\n"
        try lines.write(to: jsonlURL, atomically: true, encoding: .utf8)

        let saved = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: sessionID,
                startedAt: startedAt,
                endedAt: nil,
                detectedApp: "Zoom",
                customTitle: "Continued Orphan Call",
                durationSeconds: 120,
                wordCount: 3,
                markdownPath: originalMarkdownRel,
                audioPath: existingAudioRelPath,
                activeJSONLPath: orphanPath
            )
            row.originalTranscriptPath = originalImmutableRel
            row.speakerAliases = ["you": "You", "participant:SPEAKER_0": "Alex"]
            context.insert(row)
        }
        XCTAssertNotNil(saved)

        let recovery = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            onlySessionIDs: [sessionID],
            appSupportRoot: root
        )

        XCTAssertEqual(recovery.recoveredCount, 1)
        XCTAssertEqual(recovery.recoveredSessionIDs, [sessionID])

        let recoveredRow = try XCTUnwrap(dataStore.meetingEntry(id: sessionID))
        XCTAssertNil(recoveredRow.activeJSONLPath)
        XCTAssertEqual(recoveredRow.audioPath, existingAudioRelPath)
        let originalURL = ArchiveWriter.resolveAppSupportPath(originalImmutableRel, appSupportRoot: root)
        let refreshedOriginal = try String(contentsOf: originalURL, encoding: .utf8)
        XCTAssertTrue(refreshedOriginal.contains("Part two follow up after crash"))
    }

    func testRecoverOrphanedSessionsSerializedAgainstPeerDeleteAndRecreateDoesNotOverwriteNewerPeerRow() async throws {
        let root = tempDirectory.appendingPathComponent("orphan-vs-peer-recreate-root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        let syncManager = appState.localMeetingSyncManager
        let adapter = syncManager.makeStorageAdapter(onRemoteAudioNeedingTranscription: { _ in })

        let t0 = Date(timeIntervalSince1970: 1_768_000_000)
        let t1 = t0.addingTimeInterval(180)
        let t2 = t0.addingTimeInterval(360)

        // Case A (JSONL exists) & Case B (JSONL missing): peer delete + recreate wins after
        // initial snapshot, right before recovery acquires each meeting's per-UUID lock.
        let orphanA = UUID()
        let jsonlRelA = "meetings-active/\(orphanA.uuidString).jsonl"
        _ = try writeSessionJSONL(
            relativePath: jsonlRelA,
            utteranceText: "Old local orphan A utterance",
            appSupportRoot: root
        )
        let orphanB = UUID()
        let jsonlRelB = "meetings-active/\(orphanB.uuidString).jsonl"
        _ = await dataStore.performBackgroundWrite { context in
            let rowA = MeetingEntry(
                id: orphanA,
                startedAt: t0,
                detectedApp: "Zoom",
                customTitle: "Local Orphan A",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: jsonlRelA
            )
            rowA.syncUpdatedAt = t0
            rowA.sourceDeviceID = "mac-local"
            context.insert(rowA)

            let rowB = MeetingEntry(
                id: orphanB,
                startedAt: t0,
                detectedApp: "Meet",
                customTitle: "Local Orphan B",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: jsonlRelB
            )
            rowB.syncUpdatedAt = t0
            rowB.sourceDeviceID = "mac-local"
            context.insert(rowB)
        }

        let replacedIDs = OSAllocatedUnfairLock(initialState: Set<UUID>())
        let recoveryAB = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            onlySessionIDs: [orphanA, orphanB],
            appSupportRoot: root,
            serializeMeetingMutation: { meetingID, operation in
                let shouldSimulatePeerReplace = replacedIDs.withLock { $0.insert(meetingID).inserted }
                if shouldSimulatePeerReplace {
                    if meetingID == orphanA {
                        try? await adapter.upsertSyncRecords([
                            SyncMeetingRecord(
                                id: orphanA,
                                title: nil,
                                startedAt: t0,
                                syncUpdatedAt: t1,
                                syncDeletedAt: t1,
                                sourceDeviceID: "iphone-peer"
                            ),
                            SyncMeetingRecord(
                                id: orphanA,
                                title: "Recreated Peer A",
                                startedAt: t0,
                                endedAt: t2,
                                durationSeconds: 900,
                                wordCount: 250,
                                transcriptMarkdown: "Peer A winning transcript",
                                syncUpdatedAt: t2,
                                syncDeletedAt: nil,
                                sourceDeviceID: "iphone-peer"
                            ),
                        ])
                        _ = await dataStore.performBackgroundWrite { context in
                            var d = FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == orphanA })
                            d.fetchLimit = 1
                            if let row = try? context.fetch(d).first {
                                row.refinedTranscriptPath = "archive/peer-a.refined.md"
                                row.refinedTranscriptModel = "peer-model"
                            }
                        }
                    } else if meetingID == orphanB {
                        try? await adapter.upsertSyncRecords([
                            SyncMeetingRecord(
                                id: orphanB,
                                title: nil,
                                startedAt: t0,
                                syncUpdatedAt: t1,
                                syncDeletedAt: t1,
                                sourceDeviceID: "iphone-peer"
                            ),
                            SyncMeetingRecord(
                                id: orphanB,
                                title: "Recreated Peer B",
                                startedAt: t0,
                                endedAt: t2,
                                durationSeconds: 450,
                                wordCount: 120,
                                transcriptMarkdown: "Peer B winning transcript",
                                syncUpdatedAt: t2,
                                syncDeletedAt: nil,
                                sourceDeviceID: "iphone-peer"
                            ),
                        ])
                    }
                }
                await syncManager.serializeMeetingMutation(for: meetingID, operation)
            },
            meetingSyncGuard: { meetingID, baselineUpdatedAt, baselineSourceDeviceID in
                let hasTombstone = syncManager.meetingTombstonePredicate(for: meetingID)
                let initialEpoch = syncManager.meetingDeletionEpoch(for: meetingID)
                let epochMatches = syncManager.meetingDeletionEpochMatchesPredicate(
                    for: meetingID,
                    expected: initialEpoch
                )
                let pendingDelete = syncManager.pendingPeerDeletionPredicate(
                    for: meetingID,
                    baselineUpdatedAt: baselineUpdatedAt,
                    baselineSourceDeviceID: baselineSourceDeviceID
                )
                return {
                    !hasTombstone() && epochMatches() && !pendingDelete()
                }
            }
        )

        XCTAssertEqual(recoveryAB, .init())
        let rowA = try XCTUnwrap(dataStore.meetingEntry(id: orphanA))
        let rowB = try XCTUnwrap(dataStore.meetingEntry(id: orphanB))
        if let origA = rowA.originalTranscriptPath {
            ArchiveWriter.restoreWritePermissionsIfNeeded(at: ArchiveWriter.resolveAppSupportPath(origA, appSupportRoot: root))
        }
        if let origB = rowB.originalTranscriptPath {
            ArchiveWriter.restoreWritePermissionsIfNeeded(at: ArchiveWriter.resolveAppSupportPath(origB, appSupportRoot: root))
        }
        XCTAssertEqual(rowA.customTitle, "Recreated Peer A")
        XCTAssertEqual(rowA.durationSeconds, 900)
        XCTAssertEqual(rowA.wordCount, 250)
        XCTAssertEqual(rowA.refinedTranscriptPath, "archive/peer-a.refined.md")
        XCTAssertEqual(rowA.refinedTranscriptModel, "peer-model")
        XCTAssertNil(rowA.activeJSONLPath)
        XCTAssertEqual(rowB.customTitle, "Recreated Peer B")
        XCTAssertEqual(rowB.durationSeconds, 450)
        XCTAssertEqual(rowB.wordCount, 120)
        XCTAssertNil(rowB.activeJSONLPath)

        // Case C (JSONL exists): peer deletion arrives mid-recovery during beforeOrphanRecoveryDatabaseWriteForTesting
        // after writeMeeting wrote .md/.original.md; recovery must abort DB update and roll back created archive files.
        let caseCRoot = tempDirectory.appendingPathComponent("orphan-mid-write-peer-delete", isDirectory: true)
        try FileManager.default.createDirectory(at: caseCRoot, withIntermediateDirectories: true)
        let dataStoreC = DataStore(storeURLOverride: caseCRoot.appendingPathComponent("Resonant.store"))
        await dataStoreC.setup()
        let archiveWriterC = ArchiveWriter(appSupportRoot: caseCRoot)
        let appStateC = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStoreC,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: caseCRoot),
            archiveWriter: archiveWriterC,
            recoveryStore: RecoveryStore(rootURL: caseCRoot)
        )
        appStateC.authManager.onActiveSessionChanged = nil
        appStateC.wireMeetingRecorderForTesting()
        let managerC = try XCTUnwrap(appStateC.meetingRecorderManager)
        let syncManagerC = appStateC.localMeetingSyncManager
        let adapterC = syncManagerC.makeStorageAdapter(onRemoteAudioNeedingTranscription: { _ in })

        let orphanC = UUID()
        let jsonlRelC = "meetings-active/\(orphanC.uuidString).jsonl"
        _ = try writeSessionJSONL(
            relativePath: jsonlRelC,
            utteranceText: "Mid-write peer deleted orphan",
            appSupportRoot: caseCRoot
        )
        _ = await dataStoreC.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: orphanC,
                startedAt: t0,
                detectedApp: "Zoom",
                customTitle: "Local Orphan C",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: jsonlRelC
            )
            row.syncUpdatedAt = t0
            row.sourceDeviceID = "mac-local"
            context.insert(row)
        }

        let deleteCTaskLock = OSAllocatedUnfairLock<Task<Void, Error>?>(initialState: nil)
        let isPendingDeletion = syncManagerC.pendingPeerDeletionPredicate(
            for: orphanC,
            baselineUpdatedAt: t0,
            baselineSourceDeviceID: "mac-local"
        )
        managerC.beforeOrphanRecoveryDatabaseWriteForTesting = { targetID in
            guard targetID == orphanC else { return }
            let task = Task {
                try await adapterC.upsertSyncRecords([
                    SyncMeetingRecord(
                        id: orphanC,
                        title: nil,
                        startedAt: t0,
                        syncUpdatedAt: t1,
                        syncDeletedAt: t1,
                        sourceDeviceID: "iphone-peer"
                    )
                ])
            }
            deleteCTaskLock.withLock { $0 = task }
            while !isPendingDeletion() {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        defer { managerC.beforeOrphanRecoveryDatabaseWriteForTesting = nil }

        let recoveryC = await managerC.recoverOrphanedSessions(
            dataStore: dataStoreC,
            archiveWriter: archiveWriterC,
            onlySessionIDs: [orphanC],
            appSupportRoot: caseCRoot,
            serializeMeetingMutation: { meetingID, operation in
                await syncManagerC.serializeMeetingMutation(for: meetingID, operation)
            },
            meetingSyncGuard: { meetingID, baselineUpdatedAt, baselineSourceDeviceID in
                let hasTombstone = syncManagerC.meetingTombstonePredicate(for: meetingID)
                let initialEpoch = syncManagerC.meetingDeletionEpoch(for: meetingID)
                let epochMatches = syncManagerC.meetingDeletionEpochMatchesPredicate(
                    for: meetingID,
                    expected: initialEpoch
                )
                let pendingDelete = syncManagerC.pendingPeerDeletionPredicate(
                    for: meetingID,
                    baselineUpdatedAt: baselineUpdatedAt,
                    baselineSourceDeviceID: baselineSourceDeviceID
                )
                return {
                    !hasTombstone() && epochMatches() && !pendingDelete()
                }
            }
        )
        let deleteCTask = deleteCTaskLock.withLock { $0 }
        try await deleteCTask?.value

        XCTAssertEqual(recoveryC, .init())
        XCTAssertTrue(syncManagerC.hasMeetingTombstone(id: orphanC))
        XCTAssertNil(dataStoreC.meetingEntry(id: orphanC))

        let archiveDirC = caseCRoot.appendingPathComponent("archive", isDirectory: true)
        if let enumerator = FileManager.default.enumerator(at: archiveDirC, includingPropertiesForKeys: nil) {
            var remainingArchiveFiles: [String] = []
            while let fileURL = enumerator.nextObject() as? URL {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue {
                    remainingArchiveFiles.append(fileURL.lastPathComponent)
                }
            }
            XCTAssertTrue(remainingArchiveFiles.isEmpty, "Orphan recovery archive files leaked after mid-write peer deletion: \(remainingArchiveFiles)")
        }
    }

    func testLaunchRecoveryDoesNotPublishInterruptedMarkerForRecreatedPeerMeeting() async throws {
        let suiteName = "MeetingOrphanRecoveryTests.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        testDefaults.removePersistentDomain(forName: suiteName)
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let root = tempDirectory.appendingPathComponent("orphan-interrupted-marker-root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        let syncManager = appState.localMeetingSyncManager
        let adapter = syncManager.makeStorageAdapter(onRemoteAudioNeedingTranscription: { _ in })

        let now = Date()
        let t0 = now.addingTimeInterval(-120)
        let t1 = now.addingTimeInterval(-60)
        let t2 = now.addingTimeInterval(-30)

        // Sub-case 1: Orphan1 recovers, then peer deletes + recreates Orphan1 during reload await.
        // Interrupted marker publication must revalidate revision/epoch and refuse to publish for the peer meeting.
        let orphan1 = UUID()
        let jsonlRel1 = "meetings-active/\(orphan1.uuidString).jsonl"
        _ = try writeSessionJSONL(
            relativePath: jsonlRel1,
            utteranceText: "Orphan1 interrupted utterance",
            appSupportRoot: root
        )
        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: orphan1,
                startedAt: t0,
                detectedApp: "Zoom",
                customTitle: "Local Orphan 1",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: jsonlRel1
            )
            row.syncUpdatedAt = t0
            row.sourceDeviceID = "mac-local"
            context.insert(row)
        }

        let recovery1 = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            onlySessionIDs: [orphan1],
            appSupportRoot: root,
            serializeMeetingMutation: { meetingID, operation in
                await syncManager.serializeMeetingMutation(for: meetingID, operation)
            },
            meetingSyncGuard: { meetingID, baselineUpdatedAt, baselineSourceDeviceID in
                let hasTombstone = syncManager.meetingTombstonePredicate(for: meetingID)
                let initialEpoch = syncManager.meetingDeletionEpoch(for: meetingID)
                let epochMatches = syncManager.meetingDeletionEpochMatchesPredicate(
                    for: meetingID,
                    expected: initialEpoch
                )
                let pendingDelete = syncManager.pendingPeerDeletionPredicate(
                    for: meetingID,
                    baselineUpdatedAt: baselineUpdatedAt,
                    baselineSourceDeviceID: baselineSourceDeviceID
                )
                return {
                    !hasTombstone() && epochMatches() && !pendingDelete()
                }
            },
            currentDeletionEpoch: { meetingID in
                syncManager.meetingDeletionEpoch(for: meetingID)
            }
        )
        XCTAssertEqual(recovery1.recoveredCount, 1)
        let recovered1Record = try XCTUnwrap(recovery1.recoveredSessions.last)
        if let recoveredOrig = dataStore.meetingEntry(id: orphan1)?.originalTranscriptPath {
            ArchiveWriter.restoreWritePermissionsIfNeeded(
                at: ArchiveWriter.resolveAppSupportPath(recoveredOrig, appSupportRoot: root)
            )
        }

        // Simulate peer delete + recreate arriving during feedManager.reload() before marker publication.
        try await adapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: orphan1,
                title: nil,
                startedAt: t0,
                syncUpdatedAt: t1,
                syncDeletedAt: t1,
                sourceDeviceID: "iphone-peer"
            ),
            SyncMeetingRecord(
                id: orphan1,
                title: "Recent Peer Recreated Meeting",
                startedAt: t0,
                endedAt: t2,
                durationSeconds: 240,
                wordCount: 30,
                transcriptMarkdown: "Fresh peer meeting",
                syncUpdatedAt: t2,
                syncDeletedAt: nil,
                sourceDeviceID: "iphone-peer"
            ),
        ])
        if let recreatedOrig = dataStore.meetingEntry(id: orphan1)?.originalTranscriptPath {
            ArchiveWriter.restoreWritePermissionsIfNeeded(
                at: ArchiveWriter.resolveAppSupportPath(recreatedOrig, appSupportRoot: root)
            )
        }

        let publishedRecreated = await appState.publishInterruptedMarkerIfStillValid(
            for: recovered1Record,
            now: now,
            defaults: testDefaults
        )
        XCTAssertFalse(publishedRecreated)
        XCTAssertNil(InterruptedMeetingMarkerStore.loadValid(now: now, defaults: testDefaults))

        // Sub-case 2: Control — valid recent orphan still publishes interrupted marker and clearIfMatching removes it.
        let orphan2 = UUID()
        let jsonlRel2 = "meetings-active/\(orphan2.uuidString).jsonl"
        _ = try writeSessionJSONL(
            relativePath: jsonlRel2,
            utteranceText: "Orphan2 valid interrupted utterance",
            appSupportRoot: root
        )
        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: orphan2,
                startedAt: t0,
                detectedApp: "Zoom",
                customTitle: "Local Orphan 2",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: jsonlRel2
            )
            row.syncUpdatedAt = t0
            row.sourceDeviceID = "mac-local"
            context.insert(row)
        }
        let recovery2 = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            onlySessionIDs: [orphan2],
            appSupportRoot: root,
            serializeMeetingMutation: { meetingID, operation in
                await syncManager.serializeMeetingMutation(for: meetingID, operation)
            },
            meetingSyncGuard: { meetingID, baselineUpdatedAt, baselineSourceDeviceID in
                let hasTombstone = syncManager.meetingTombstonePredicate(for: meetingID)
                let initialEpoch = syncManager.meetingDeletionEpoch(for: meetingID)
                let epochMatches = syncManager.meetingDeletionEpochMatchesPredicate(
                    for: meetingID,
                    expected: initialEpoch
                )
                let pendingDelete = syncManager.pendingPeerDeletionPredicate(
                    for: meetingID,
                    baselineUpdatedAt: baselineUpdatedAt,
                    baselineSourceDeviceID: baselineSourceDeviceID
                )
                return {
                    !hasTombstone() && epochMatches() && !pendingDelete()
                }
            },
            currentDeletionEpoch: { meetingID in
                syncManager.meetingDeletionEpoch(for: meetingID)
            }
        )
        let recovered2Record = try XCTUnwrap(recovery2.recoveredSessions.last)
        if let recovered2Orig = dataStore.meetingEntry(id: orphan2)?.originalTranscriptPath {
            ArchiveWriter.restoreWritePermissionsIfNeeded(
                at: ArchiveWriter.resolveAppSupportPath(recovered2Orig, appSupportRoot: root)
            )
        }
        let publishedControl = await appState.publishInterruptedMarkerIfStillValid(
            for: recovered2Record,
            now: now,
            defaults: testDefaults
        )
        XCTAssertTrue(publishedControl)
        XCTAssertEqual(InterruptedMeetingMarkerStore.loadValid(now: now, defaults: testDefaults)?.meetingID, orphan2)
        InterruptedMeetingMarkerStore.clearIfMatching(meetingID: orphan2, defaults: testDefaults)
        XCTAssertNil(InterruptedMeetingMarkerStore.loadValid(now: now, defaults: testDefaults))
    }

    func testInterruptedMarkerClearedOnPeerDeleteRowlessReconcileAndRejectedForRecreatedPeerMeeting() async throws {
        InterruptedMeetingMarkerStore.clear()
        defer { InterruptedMeetingMarkerStore.clear() }

        let suiteName = "MeetingOrphanRecoveryTests.Revalidate.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        isolatedDefaults.removePersistentDomain(forName: suiteName)
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let root = tempDirectory.appendingPathComponent("interrupted-marker-delete-recreate", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storeURL = root.appendingPathComponent("Resonant.store")

        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        let syncManager = appState.localMeetingSyncManager
        let adapter = syncManager.makeStorageAdapter(onRemoteAudioNeedingTranscription: { _ in })

        let now = Date()
        let t0 = now.addingTimeInterval(-120)
        let t1 = now.addingTimeInterval(-60)
        let t2 = now.addingTimeInterval(-30)

        // Sub-case A: Revision-bound marker already published, then peer deletes + recreates with compatible timing,
        // simulating crash before marker was cleared. `validatedInterruptedMeetingID` must reject & clear it.
        let orphanA = UUID()
        let jsonlRelA = "meetings-active/\(orphanA.uuidString).jsonl"
        _ = try writeSessionJSONL(relativePath: jsonlRelA, utteranceText: "Interrupted A utterance", appSupportRoot: root)
        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: orphanA,
                startedAt: t0,
                detectedApp: "Zoom",
                customTitle: "Local Interrupted A",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: jsonlRelA
            )
            row.syncUpdatedAt = t0
            row.sourceDeviceID = "mac-local"
            context.insert(row)
        }
        let recA = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            onlySessionIDs: [orphanA],
            appSupportRoot: root,
            serializeMeetingMutation: { id, op in await syncManager.serializeMeetingMutation(for: id, op) },
            meetingSyncGuard: { id, baselineUpdatedAt, sourceDeviceID in
                let hasTomb = syncManager.meetingTombstonePredicate(for: id)
                return { !hasTomb() }
            },
            currentDeletionEpoch: { id in syncManager.meetingDeletionEpoch(for: id) }
        )
        let recRecordA = try XCTUnwrap(recA.recoveredSessions.last)
        if let origA = dataStore.meetingEntry(id: orphanA)?.originalTranscriptPath {
            ArchiveWriter.restoreWritePermissionsIfNeeded(at: ArchiveWriter.resolveAppSupportPath(origA, appSupportRoot: root))
        }
        let publishedA = await appState.publishInterruptedMarkerIfStillValid(
            for: recRecordA,
            now: now,
            defaults: isolatedDefaults
        )
        XCTAssertTrue(publishedA)
        XCTAssertEqual(appState.validatedInterruptedMeetingID(now: now, defaults: isolatedDefaults), orphanA)

        // Peer deletes & recreates orphanA while leaving stale marker untouched in `isolatedDefaults`.
        try await adapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: orphanA,
                title: nil,
                startedAt: t0,
                syncUpdatedAt: t1,
                syncDeletedAt: t1,
                sourceDeviceID: "iphone-peer"
            ),
            SyncMeetingRecord(
                id: orphanA,
                title: "Peer Recreated Call A",
                startedAt: t0,
                endedAt: t2,
                durationSeconds: 150,
                wordCount: 25,
                detectedApp: "Zoom",
                transcriptMarkdown: "Peer recreated transcript",
                syncUpdatedAt: t2,
                syncDeletedAt: nil,
                sourceDeviceID: "iphone-peer"
            ),
        ])
        if let recreatedOrigA = dataStore.meetingEntry(id: orphanA)?.originalTranscriptPath {
            ArchiveWriter.restoreWritePermissionsIfNeeded(
                at: ArchiveWriter.resolveAppSupportPath(recreatedOrigA, appSupportRoot: root)
            )
        }
        // Raw store still holds orphanA in `isolatedDefaults` to simulate process exit before callback ran.
        XCTAssertEqual(InterruptedMeetingMarkerStore.loadValid(now: now, defaults: isolatedDefaults)?.meetingID, orphanA)
        XCTAssertNil(appState.validatedInterruptedMeetingID(now: now, defaults: isolatedDefaults))
        XCTAssertNil(InterruptedMeetingMarkerStore.loadValid(now: now, defaults: isolatedDefaults))

        // Sub-case B: Peer deletion via standalone adapter clears AppDefaults marker before/even without AppState callback.
        let orphanB = UUID()
        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: orphanB,
                startedAt: t0,
                endedAt: t1,
                customTitle: "To Be Deleted B",
                durationSeconds: 60,
                wordCount: 5
            )
            row.syncUpdatedAt = t0
            row.sourceDeviceID = "mac-local"
            context.insert(row)
        }
        InterruptedMeetingMarkerStore.save(meetingID: orphanB, endedAt: t1)
        XCTAssertEqual(InterruptedMeetingMarkerStore.loadValid()?.meetingID, orphanB)
        let standaloneAdapter = MacMeetingSyncStorageAdapter(
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            feedManager: FeedManager(),
            dictionaryStore: nil,
            tombstoneStore: LocalMeetingSyncTombstoneStore(rootDirectory: root),
            localDeviceID: "mac-local",
            rootDirectory: root,
            onRemoteAudioNeedingTranscription: { _ in }
        )
        try await standaloneAdapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: orphanB,
                title: nil,
                startedAt: t0,
                syncUpdatedAt: t2,
                syncDeletedAt: t2,
                sourceDeviceID: "iphone-peer"
            )
        ])
        XCTAssertNil(InterruptedMeetingMarkerStore.loadValid())

        // Sub-case C: Rowless tombstone on disk + surviving AppDefaults marker is cleared by reconcileStrandedTombstonedMeetings().
        let orphanC = UUID()
        let seedTombstonesC = LocalMeetingSyncTombstoneStore(rootDirectory: root)
        try seedTombstonesC.recordBatchDeletions(
            meetingIDs: [orphanC],
            dictionaryIDs: [],
            deletedAt: t1,
            sourceDeviceID: "iphone-peer"
        )
        let restartedManagerC = LocalMeetingSyncManager(
            settingsManager: SettingsManager(),
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            feedManager: FeedManager(),
            dictionaryStore: nil,
            tombstoneStore: LocalMeetingSyncTombstoneStore(rootDirectory: root)
        )
        InterruptedMeetingMarkerStore.save(meetingID: orphanC, endedAt: t1)
        XCTAssertEqual(InterruptedMeetingMarkerStore.loadValid()?.meetingID, orphanC)
        _ = try await restartedManagerC.reconcileStrandedTombstonedMeetings()
        XCTAssertNil(InterruptedMeetingMarkerStore.loadValid())
    }

    @MainActor
    func testAutoContinuationRevalidatesInterruptedMarkerAcrossCandidateFetchAndSeedLoad() async throws {
        InterruptedMeetingMarkerStore.clear()
        defer { InterruptedMeetingMarkerStore.clear() }

        let suiteName = "MeetingOrphanRecoveryTests.AutoContinuationRace.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        isolatedDefaults.removePersistentDomain(forName: suiteName)
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let root = tempDirectory.appendingPathComponent("auto-continuation-marker-race", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storeURL = root.appendingPathComponent("Resonant.store")

        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        let syncManager = appState.localMeetingSyncManager
        let adapter = syncManager.makeStorageAdapter(onRemoteAudioNeedingTranscription: { _ in })

        let now = Date()
        let t0 = now.addingTimeInterval(-180)
        let t1 = now.addingTimeInterval(-90)
        let t2 = now.addingTimeInterval(-30)

        func seedRecoveredOrphan(_ id: UUID, label: String) async throws -> MeetingRecorderManager.RecoveredSessionRecord {
            let jsonlRel = "meetings-active/\(id.uuidString).jsonl"
            _ = try writeSessionJSONL(relativePath: jsonlRel, utteranceText: "\(label) local transcript", appSupportRoot: root)
            _ = await dataStore.performBackgroundWrite { context in
                let row = MeetingEntry(
                    id: id,
                    startedAt: t0,
                    detectedApp: "Zoom",
                    customTitle: "\(label) Original",
                    durationSeconds: 0,
                    wordCount: 0,
                    activeJSONLPath: jsonlRel
                )
                row.syncUpdatedAt = t0
                row.sourceDeviceID = "mac-local"
                context.insert(row)
            }
            let rec = await manager.recoverOrphanedSessions(
                dataStore: dataStore,
                archiveWriter: archiveWriter,
                onlySessionIDs: [id],
                appSupportRoot: root,
                serializeMeetingMutation: { mid, op in await syncManager.serializeMeetingMutation(for: mid, op) },
                meetingSyncGuard: { mid, _, _ in
                    let hasTomb = syncManager.meetingTombstonePredicate(for: mid)
                    return { !hasTomb() }
                },
                currentDeletionEpoch: { mid in syncManager.meetingDeletionEpoch(for: mid) }
            )
            if let orig = dataStore.meetingEntry(id: id)?.originalTranscriptPath {
                ArchiveWriter.restoreWritePermissionsIfNeeded(
                    at: ArchiveWriter.resolveAppSupportPath(orig, appSupportRoot: root)
                )
            }
            return try XCTUnwrap(rec.recoveredSessions.last)
        }

        func peerDeleteAndRecreate(_ id: UUID, recreatedTitle: String) async throws {
            try await adapter.upsertSyncRecords([
                SyncMeetingRecord(
                    id: id,
                    title: nil,
                    startedAt: t0,
                    syncUpdatedAt: t1,
                    syncDeletedAt: t1,
                    sourceDeviceID: "iphone-peer"
                ),
                SyncMeetingRecord(
                    id: id,
                    title: recreatedTitle,
                    startedAt: t0,
                    endedAt: t2,
                    durationSeconds: 90,
                    wordCount: 10,
                    detectedApp: "Zoom",
                    transcriptMarkdown: "Recreated peer transcript",
                    syncUpdatedAt: t2,
                    syncDeletedAt: nil,
                    sourceDeviceID: "iphone-peer"
                ),
            ])
            if let orig = dataStore.meetingEntry(id: id)?.originalTranscriptPath {
                ArchiveWriter.restoreWritePermissionsIfNeeded(
                    at: ArchiveWriter.resolveAppSupportPath(orig, appSupportRoot: root)
                )
            }
        }

        // Case A: Peer delete+recreate happens DURING candidate fetch suspension after marker already passed initial check.
        let orphanA = UUID()
        let recordA = try await seedRecoveredOrphan(orphanA, label: "Case A")
        defer {
            for mid in [orphanA] {
                if let orig = dataStore.meetingEntry(id: mid)?.originalTranscriptPath {
                    ArchiveWriter.restoreWritePermissionsIfNeeded(
                        at: ArchiveWriter.resolveAppSupportPath(orig, appSupportRoot: root)
                    )
                }
            }
        }
        let pubA = await appState.publishInterruptedMarkerIfStillValid(for: recordA, now: now, defaults: isolatedDefaults)
        XCTAssertTrue(pubA)

        let resolvedA = await appState.resolveAutoContinuationSeed(
            targetConferencingURL: nil,
            initialCaptureContext: .adHoc(title: "New Meeting A", recordingOrigin: .manual),
            resolvedDetectedApp: nil,
            resolvedStartOrigin: .app,
            now: now,
            defaults: isolatedDefaults,
            fetchCandidates: {
                try? await peerDeleteAndRecreate(orphanA, recreatedTitle: "Recreated Peer A")
                return await appState.recentMeetingContinuationCandidates()
            }
        )
        XCTAssertNil(resolvedA, "Auto-continuation must revalidate interrupted marker after candidate fetch suspension")
        XCTAssertNil(InterruptedMeetingMarkerStore.loadValid(now: now, defaults: isolatedDefaults))

        // Case B: Peer delete+recreate happens BETWEEN match and `loadContinuationSeed`.
        let orphanB = UUID()
        let recordB = try await seedRecoveredOrphan(orphanB, label: "Case B")
        defer {
            if let orig = dataStore.meetingEntry(id: orphanB)?.originalTranscriptPath {
                ArchiveWriter.restoreWritePermissionsIfNeeded(
                    at: ArchiveWriter.resolveAppSupportPath(orig, appSupportRoot: root)
                )
            }
        }
        let pubB = await appState.publishInterruptedMarkerIfStillValid(for: recordB, now: now, defaults: isolatedDefaults)
        XCTAssertTrue(pubB)

        let resolvedB = await appState.resolveAutoContinuationSeed(
            targetConferencingURL: nil,
            initialCaptureContext: .adHoc(title: "New Meeting B", recordingOrigin: .manual),
            resolvedDetectedApp: nil,
            resolvedStartOrigin: .app,
            now: now,
            defaults: isolatedDefaults,
            beforeSeedLoadForTesting: { matchedID in
                XCTAssertEqual(matchedID, orphanB)
                try? await peerDeleteAndRecreate(orphanB, recreatedTitle: "Recreated Peer B")
            }
        )
        XCTAssertNil(resolvedB, "Auto-continuation must abort if peer delete+recreate occurs before seed load completes")
        XCTAssertNil(InterruptedMeetingMarkerStore.loadValid(now: now, defaults: isolatedDefaults))

        // Case C (positive control): Intact interrupted meeting still resolves and loads cleanly.
        let orphanC = UUID()
        let recordC = try await seedRecoveredOrphan(orphanC, label: "Case C")
        defer {
            if let orig = dataStore.meetingEntry(id: orphanC)?.originalTranscriptPath {
                ArchiveWriter.restoreWritePermissionsIfNeeded(
                    at: ArchiveWriter.resolveAppSupportPath(orig, appSupportRoot: root)
                )
            }
        }
        let pubC = await appState.publishInterruptedMarkerIfStillValid(for: recordC, now: now, defaults: isolatedDefaults)
        XCTAssertTrue(pubC)

        let resolvedC = await appState.resolveAutoContinuationSeed(
            targetConferencingURL: nil,
            initialCaptureContext: .adHoc(title: "New Meeting C", recordingOrigin: .manual),
            resolvedDetectedApp: nil,
            resolvedStartOrigin: .app,
            now: now,
            defaults: isolatedDefaults
        )
        XCTAssertEqual(resolvedC?.meetingID, orphanC)
    }

    @MainActor
    func testPostTeardownValidationRejectsInterruptedContinuationAfterLivePeerEdit() async throws {
        InterruptedMeetingMarkerStore.clear()
        defer { InterruptedMeetingMarkerStore.clear() }

        let suiteName = "MeetingOrphanRecoveryTests.PostTeardownEdit.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        isolatedDefaults.removePersistentDomain(forName: suiteName)
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let root = tempDirectory.appendingPathComponent("post-teardown-live-edit", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storeURL = root.appendingPathComponent("Resonant.store")

        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.settingsManager.meetingEnhancementMode = .local
        appState.settingsManager.meetingSummarizationEnabled = false
        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        let syncManager = appState.localMeetingSyncManager
        let adapter = syncManager.makeStorageAdapter(onRemoteAudioNeedingTranscription: { _ in })

        let now = Date()
        let t0 = now.addingTimeInterval(-180)
        let t1 = now.addingTimeInterval(-30)
        let orphanID = UUID()
        let jsonlRel = "meetings-active/\(orphanID.uuidString).jsonl"
        _ = try writeSessionJSONL(relativePath: jsonlRel, utteranceText: "Interrupted local discussion", appSupportRoot: root)
        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: orphanID,
                startedAt: t0,
                detectedApp: "Zoom",
                customTitle: "Local Interrupted Call",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: jsonlRel
            )
            row.syncUpdatedAt = t0
            row.sourceDeviceID = "mac-local"
            context.insert(row)
        }
        let rec = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            onlySessionIDs: [orphanID],
            appSupportRoot: root,
            serializeMeetingMutation: { mid, op in await syncManager.serializeMeetingMutation(for: mid, op) },
            meetingSyncGuard: { mid, _, _ in
                let hasTomb = syncManager.meetingTombstonePredicate(for: mid)
                return { !hasTomb() }
            },
            currentDeletionEpoch: { mid in syncManager.meetingDeletionEpoch(for: mid) }
        )
        defer {
            if let orig = dataStore.meetingEntry(id: orphanID)?.originalTranscriptPath {
                ArchiveWriter.restoreWritePermissionsIfNeeded(
                    at: ArchiveWriter.resolveAppSupportPath(orig, appSupportRoot: root)
                )
            }
        }
        let record = try XCTUnwrap(rec.recoveredSessions.last)
        let published = await appState.publishInterruptedMarkerIfStillValid(for: record, now: now, defaults: isolatedDefaults)
        XCTAssertTrue(published)

        let resolved = await appState.resolveAutoContinuationSeed(
            targetConferencingURL: nil,
            initialCaptureContext: .adHoc(title: "Ad-hoc Start", recordingOrigin: .manual),
            resolvedDetectedApp: nil,
            resolvedStartOrigin: .app,
            now: now,
            defaults: isolatedDefaults
        )
        let seed = try XCTUnwrap(resolved)
        XCTAssertTrue(seed.requiresInterruptedMarker)
        XCTAssertTrue(appState.validateContinuationSeedForStart(seed, now: now, defaults: isolatedDefaults))

        // Live peer edit during audio teardown: no deletion, same deletion epoch, no tombstone.
        let epochBeforeEdit = syncManager.meetingDeletionEpoch(for: orphanID)
        try await adapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: orphanID,
                title: "Peer Updated Title",
                startedAt: t0,
                endedAt: t1,
                durationSeconds: 120,
                wordCount: 8,
                detectedApp: "Zoom",
                userNotes: "Updated notes from peer",
                transcriptMarkdown: "Peer updated transcript",
                syncUpdatedAt: t1,
                syncDeletedAt: nil,
                sourceDeviceID: "iphone-peer"
            )
        ])
        XCTAssertEqual(syncManager.meetingDeletionEpoch(for: orphanID), epochBeforeEdit)
        XCTAssertFalse(syncManager.hasMeetingTombstone(id: orphanID))

        XCTAssertFalse(
            appState.validateContinuationSeedForStart(seed, now: now, defaults: isolatedDefaults),
            "Post-teardown validation must reject stale interrupted continuation seed after a live peer edit"
        )
        XCTAssertNil(InterruptedMeetingMarkerStore.loadValid(now: now, defaults: isolatedDefaults))
    }

    @MainActor
    func testFailedPeerSaveAndFailedPeerDeletePreserveValidInterruptedMarker() async throws {
        InterruptedMeetingMarkerStore.clear()
        defer { InterruptedMeetingMarkerStore.clear() }

        let root = tempDirectory.appendingPathComponent("failed-peer-preserves-marker", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storeURL = root.appendingPathComponent("Resonant.store")

        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.settingsManager.meetingEnhancementMode = .local
        appState.settingsManager.meetingSummarizationEnabled = false
        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        let syncManager = appState.localMeetingSyncManager
        let adapter = syncManager.makeStorageAdapter(onRemoteAudioNeedingTranscription: { _ in })

        let now = Date()
        let t0 = now.addingTimeInterval(-180)
        let t1 = now.addingTimeInterval(-30)
        let t2 = now.addingTimeInterval(-15)
        let orphanID = UUID()
        let jsonlRel = "meetings-active/\(orphanID.uuidString).jsonl"
        _ = try writeSessionJSONL(relativePath: jsonlRel, utteranceText: "Local interrupted call", appSupportRoot: root)
        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: orphanID,
                startedAt: t0,
                detectedApp: "Zoom",
                customTitle: "Original Local Title",
                durationSeconds: 0,
                wordCount: 0,
                activeJSONLPath: jsonlRel
            )
            row.syncUpdatedAt = t0
            row.sourceDeviceID = "mac-local"
            context.insert(row)
        }
        let rec = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            onlySessionIDs: [orphanID],
            appSupportRoot: root,
            serializeMeetingMutation: { mid, op in await syncManager.serializeMeetingMutation(for: mid, op) },
            meetingSyncGuard: { mid, _, _ in
                let hasTomb = syncManager.meetingTombstonePredicate(for: mid)
                return { !hasTomb() }
            },
            currentDeletionEpoch: { mid in syncManager.meetingDeletionEpoch(for: mid) }
        )
        defer {
            dataStore.preSaveHookForTesting = nil
            if let orig = dataStore.meetingEntry(id: orphanID)?.originalTranscriptPath {
                ArchiveWriter.restoreWritePermissionsIfNeeded(
                    at: ArchiveWriter.resolveAppSupportPath(orig, appSupportRoot: root)
                )
            }
        }
        let record = try XCTUnwrap(rec.recoveredSessions.last)
        let published = await appState.publishInterruptedMarkerIfStillValid(for: record, now: now)
        XCTAssertTrue(published)

        enum SimulatedSaveFailure: Error { case saveFailed, deleteSaveFailed }

        // 1. Live peer upsert fails during row save: rollback must keep original row AND valid interrupted marker.
        dataStore.preSaveHookForTesting = { operation in
            if operation == "main_context_save_changes" {
                throw SimulatedSaveFailure.saveFailed
            }
        }
        do {
            try await adapter.upsertSyncRecords([
                SyncMeetingRecord(
                    id: orphanID,
                    title: "Peer Edit That Fails Save",
                    startedAt: t0,
                    endedAt: t1,
                    durationSeconds: 120,
                    wordCount: 6,
                    detectedApp: "Zoom",
                    transcriptMarkdown: "Failed save peer transcript",
                    syncUpdatedAt: t1,
                    syncDeletedAt: nil,
                    sourceDeviceID: "iphone-peer"
                )
            ])
            XCTFail("Expected failed row save to throw")
        } catch {
            // Expected save failure.
        }
        XCTAssertEqual(dataStore.meetingEntry(id: orphanID)?.customTitle, "Original Local Title")
        XCTAssertEqual(InterruptedMeetingMarkerStore.loadValid(now: now)?.meetingID, orphanID)
        XCTAssertEqual(appState.validatedInterruptedMeetingID(now: now), orphanID)

        // 2. Peer deletion fails during SwiftData delete save: rollback must keep row AND valid interrupted marker.
        dataStore.preSaveHookForTesting = { operation in
            if operation == "sync_meeting_delete" {
                throw SimulatedSaveFailure.deleteSaveFailed
            }
        }
        do {
            try await adapter.upsertSyncRecords([
                SyncMeetingRecord(
                    id: orphanID,
                    title: nil,
                    startedAt: t0,
                    syncUpdatedAt: t1,
                    syncDeletedAt: t1,
                    sourceDeviceID: "iphone-peer"
                )
            ])
            XCTFail("Expected failed peer delete save to throw")
        } catch {
            // Expected delete save failure.
        }
        XCTAssertNotNil(dataStore.meetingEntry(id: orphanID))
        XCTAssertFalse(syncManager.hasMeetingTombstone(id: orphanID))
        XCTAssertEqual(InterruptedMeetingMarkerStore.loadValid(now: now)?.meetingID, orphanID)
        XCTAssertEqual(appState.validatedInterruptedMeetingID(now: now), orphanID)

        // 3. Clearing injected failure allows live peer update to commit and clear the now-superseded marker.
        dataStore.preSaveHookForTesting = nil
        try await adapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: orphanID,
                title: "Committed Peer Title",
                startedAt: t0,
                endedAt: t2,
                durationSeconds: 130,
                wordCount: 7,
                detectedApp: "Zoom",
                transcriptMarkdown: "Committed peer transcript",
                syncUpdatedAt: t2,
                syncDeletedAt: nil,
                sourceDeviceID: "iphone-peer"
            )
        ])
        XCTAssertEqual(dataStore.meetingEntry(id: orphanID)?.customTitle, "Committed Peer Title")
        XCTAssertNil(InterruptedMeetingMarkerStore.loadValid(now: now))
    }
}
