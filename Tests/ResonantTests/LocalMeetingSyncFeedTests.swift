import ResonantSync
import XCTest
@testable import Resonant

@MainActor
final class LocalMeetingSyncFeedTests: XCTestCase {
    func testFailedDeletionRestoresTombstonesOnDisk() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingSyncTombstoneStore(rootDirectory: root)
        try store.recordBatchDeletions(
            meetingIDs: [UUID()], dictionaryIDs: [],
            deletedAt: Date(timeIntervalSince1970: 1_750_000_000.125), sourceDeviceID: "mac"
        )
        let original = store.snapshot()
        XCTAssertThrowsError(try store.recordBatchDeletions(meetingIDs: [UUID()], dictionaryIDs: [UUID()], sourceDeviceID: "mac") {
            throw CocoaError(.fileWriteUnknown)
        })
        XCTAssertEqual(store.snapshot(), original)
        XCTAssertEqual(LocalMeetingSyncTombstoneStore(rootDirectory: root).snapshot(), original)
    }

    func testOlderDictionaryCollisionProducesTombstoneForPreviouslyUnseenID() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DataStore(storeURLOverride: root.appendingPathComponent("dictionary.store"))
        await store.setup()
        let adapter = MacMeetingSyncStorageAdapter(
            dataStore: store, archiveWriter: ArchiveWriter(appSupportRoot: root), feedManager: FeedManager(),
            dictionaryStore: nil, tombstoneStore: LocalMeetingSyncTombstoneStore(rootDirectory: root),
            localDeviceID: "mac", rootDirectory: root, onRemoteAudioNeedingTranscription: { _ in }
        )
        let date = Date()
        let winner = SyncDictionaryEntry(id: UUID(), spoken: "example", written: "A", updatedAt: date, sourceDeviceID: "peer-a")
        let losing = SyncDictionaryEntry(id: UUID(), spoken: "example", written: "B", updatedAt: date.addingTimeInterval(-1), sourceDeviceID: "peer-b")
        try await adapter.upsertSyncDictionaryEntries([winner, losing, losing])
        let entries = try await adapter.fetchSyncDictionaryEntries(ids: [winner.id, losing.id])
        XCTAssertEqual(entries.first { $0.id == winner.id }?.written, "A")
        XCTAssertEqual(entries.first { $0.id == losing.id }?.isDeleted, true)
    }

    func testFailedRowSaveRollsBackNewAndExistingArchiveFiles() async throws {
        struct SaveFailure: Error {}
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = ArchiveWriter(appSupportRoot: root)
        let id = UUID()
        let date = Date()
        let first = try await writer.stageSyncMarkdown(meetingID: id, startedAt: date, markdown: "First")
        let live = root.appendingPathComponent(first.relativePath)
        let original = root.appendingPathComponent(ArchiveWriter.originalTranscriptRelativePath(for: first.relativePath))
        defer { ArchiveWriter.restoreWritePermissionsIfNeeded(at: original) }
        XCTAssertThrowsError(try writer.commitSyncMarkdown(first) { throw SaveFailure() })
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))

        let retry = try await writer.stageSyncMarkdown(meetingID: id, startedAt: date, markdown: "First")
        try writer.commitSyncMarkdown(retry) {}
        let update = try await writer.stageSyncMarkdown(meetingID: id, startedAt: date, markdown: "Second")
        XCTAssertThrowsError(try writer.commitSyncMarkdown(update) { throw SaveFailure() })
        XCTAssertEqual(try String(contentsOf: live, encoding: .utf8), "First")
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "First")
    }

    func testStaleMeetingCannotReplaceOrRemoveArchivedTranscript() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DataStore(storeURLOverride: root.appendingPathComponent("meetings.store"))
        await store.setup()
        let writer = ArchiveWriter(appSupportRoot: root)
        let adapter = MacMeetingSyncStorageAdapter(
            dataStore: store, archiveWriter: writer, feedManager: FeedManager(), dictionaryStore: nil,
            tombstoneStore: LocalMeetingSyncTombstoneStore(rootDirectory: root), localDeviceID: "mac",
            rootDirectory: root, onRemoteAudioNeedingTranscription: { _ in }
        )
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        var record = SyncMeetingRecord(id: UUID(), startedAt: date, transcriptMarkdown: "Original",
                                       syncUpdatedAt: date, sourceDeviceID: "phone")
        try await adapter.upsertSyncRecords([record])
        let first = try XCTUnwrap(store.meetingEntry(id: record.id))
        let file = root.appendingPathComponent(try XCTUnwrap(first.markdownPath))
        let original = root.appendingPathComponent(try XCTUnwrap(first.originalTranscriptPath))
        defer { ArchiveWriter.restoreWritePermissionsIfNeeded(at: original) }
        record.syncUpdatedAt = date.addingTimeInterval(10)
        record.transcriptMarkdown = "Winning transcript"
        try await adapter.upsertSyncRecords([record])
        record.syncUpdatedAt = date
        record.transcriptMarkdown = "Stale transcript"
        try await adapter.upsertSyncRecords([record])

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Winning transcript")
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "Original")
    }

    func testRecordingSyncedMeetingAcrossMetadataAudioAndTranscriptionDeduplicatesInPlace() {
        let feedManager = FeedManager()
        let meetingID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_750_000_000)

        // 1. Metadata arrives from iPhone sync before audio finishes uploading.
        let meeting = MeetingEntry(
            id: meetingID,
            startedAt: startedAt,
            customTitle: "Design Sync",
            durationSeconds: 320,
            wordCount: 0,
            audioPath: nil,
            needsRemoteTranscription: true,
            offlineSyncOnly: true
        )
        feedManager.record(meeting)
        XCTAssertEqual(feedManager.items.count, 1)
        XCTAssertEqual(feedManager.items.first?.id, meetingID)
        XCTAssertNil(feedManager.items.first?.audioPath)

        // 2. Audio arrives and attaches to the same meeting row.
        meeting.audioPath = "local-sync-audio/\(meetingID.uuidString).m4a"
        feedManager.record(meeting)
        XCTAssertEqual(feedManager.items.count, 1, "Audio arrival must update the feed item in place without duplicating its ID.")
        XCTAssertEqual(feedManager.items.first?.audioPath, meeting.audioPath)

        // 3. Strictly local Mac transcription completes and populates transcript + word count + summary.
        meeting.wordCount = 612
        meeting.summary = "Aligned on offline iPhone sync architecture."
        meeting.needsRemoteTranscription = false
        feedManager.record(meeting)
        XCTAssertEqual(feedManager.items.count, 1, "Transcription completion must not produce duplicate feed IDs.")
        XCTAssertEqual(feedManager.items.first?.metadata["wordCount"], "612")
        XCTAssertEqual(feedManager.items.first?.metadata["notesPreview"], "Aligned on offline iPhone sync architecture.")
        XCTAssertEqual(feedManager.items.first?.metadata["hasNotes"], "1")
        XCTAssertEqual(feedManager.items.first?.metadata["hasTranscript"], "1")
    }

    func testManagerHydratesIdentityAndPairedPeersOffMainThread() async throws {
        final class SpySecretStorage: SyncSecretStorage, @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String: Data] = [:]
            private(set) var mainThreadCallCount = 0
            private(set) var offMainReadCount = 0
            private(set) var offMainWriteCount = 0
            private(set) var offMainDeleteCount = 0

            func seed(key: String, data: Data) {
                lock.withLock { values[key] = data }
            }

            func read(key: String) throws -> Data? {
                lock.withLock {
                    if Thread.isMainThread { mainThreadCallCount += 1 } else { offMainReadCount += 1 }
                    return values[key]
                }
            }

            func write(_ data: Data, forKey key: String) throws {
                lock.withLock {
                    if Thread.isMainThread { mainThreadCallCount += 1 } else { offMainWriteCount += 1 }
                    values[key] = data
                }
            }

            func delete(key: String) throws {
                lock.withLock {
                    if Thread.isMainThread { mainThreadCallCount += 1 } else { offMainDeleteCount += 1 }
                    values.removeValue(forKey: key)
                }
            }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-offmain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = DataStore(storeURLOverride: root.appendingPathComponent("sync.store"))
        await store.setup()

        let spy = SpySecretStorage()
        let seedStore = SyncIdentityStore(storage: spy)
        let seededIdentity = try await Task.detached {
            try seedStore.loadOrCreateIdentity(defaultDeviceName: "Test Mac")
        }.value
        let peer = PairedPeerRecord(
            deviceID: "iphone-123",
            deviceName: "Test iPhone",
            signingPublicKeyBase64: Data(repeating: 7, count: 32).base64EncodedString(),
            pairedAt: Date(timeIntervalSince1970: 1_750_000_000),
            lastSyncedAt: Date(timeIntervalSince1970: 1_750_000_500)
        )
        try await Task.detached {
            try seedStore.savePairedPeer(peer)
        }.value

        let readsAfterSeed = spy.offMainReadCount

        let manager = LocalMeetingSyncManager(
            settingsManager: SettingsManager.shared,
            dataStore: store,
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            feedManager: FeedManager(),
            identityStore: SyncIdentityStore(storage: spy),
            tombstoneStore: LocalMeetingSyncTombstoneStore(rootDirectory: root)
        )

        XCTAssertEqual(spy.mainThreadCallCount, 0)
        XCTAssertNil(manager.resolvedOrCachedLocalDeviceID)

        await manager.ensureIdentityHydrated()

        XCTAssertEqual(spy.mainThreadCallCount, 0)
        XCTAssertGreaterThan(spy.offMainReadCount, readsAfterSeed)
        XCTAssertEqual(manager.localDeviceID, seededIdentity.deviceID)
        let resolvedDeviceID = await manager.resolvedLocalDeviceID()
        XCTAssertEqual(resolvedDeviceID, seededIdentity.deviceID)
        XCTAssertEqual(manager.resolvedOrCachedLocalDeviceID, seededIdentity.deviceID)
        XCTAssertEqual(manager.pairedPeers.map(\.deviceID), ["iphone-123"])

        await manager.unpairDeviceAsync(deviceID: "iphone-123")
        XCTAssertEqual(spy.mainThreadCallCount, 0)
        XCTAssertTrue(manager.pairedPeers.isEmpty)
    }
}
