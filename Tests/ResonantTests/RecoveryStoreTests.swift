import Foundation
import XCTest
@testable import Resonant

final class RecoveryStoreTests: XCTestCase {
    func testSaveActiveCaptureReportsMarkerWriteFailure() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try Data([0]).write(to: root)
        defer { try? FileManager.default.removeItem(at: root) }

        let recovery = ActiveCaptureRecovery(
            id: UUID(),
            kind: .dictation,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            audioPath: "/tmp/capture.m4a",
            targetAppName: nil,
            targetBundleId: nil,
            windowTitle: nil,
            browserURL: nil
        )

        let saved = await RecoveryStore(rootURL: root).saveActiveCapture(recovery)

        XCTAssertFalse(saved)
    }

    func testActiveCaptureRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = RecoveryStore(rootURL: root)
        let recovery = ActiveCaptureRecovery(
            id: UUID(),
            kind: .dictation,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            audioPath: root.appendingPathComponent("capture.m4a").path,
            targetAppName: "Notes",
            targetBundleId: "com.apple.Notes",
            windowTitle: "Draft",
            browserURL: nil
        )

        await store.saveActiveCapture(recovery)
        let loaded = await store.loadActiveCapture()

        XCTAssertEqual(loaded, recovery)
    }

    func testClearActiveCaptureHonorsID() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = RecoveryStore(rootURL: root)
        let recovery = ActiveCaptureRecovery(
            id: UUID(),
            kind: .memo,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            audioPath: root.appendingPathComponent("memo.m4a").path,
            targetAppName: nil,
            targetBundleId: nil,
            windowTitle: nil,
            browserURL: nil
        )

        await store.saveActiveCapture(recovery)
        await store.clearActiveCapture(id: UUID())
        let stillLoaded = await store.loadActiveCapture()
        XCTAssertEqual(stillLoaded, recovery)

        await store.clearActiveCapture(id: recovery.id)
        let cleared = await store.loadActiveCapture()
        XCTAssertNil(cleared)
    }

    func testPurgeOrphanedCaptureFilesKeepsOnlyMarkedAudio() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let captureDirectory = root
            .appendingPathComponent("recovery", isDirectory: true)
            .appendingPathComponent("captures", isDirectory: true)
        try FileManager.default.createDirectory(
            at: captureDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let kept = captureDirectory.appendingPathComponent("kept.caf")
        let orphan = captureDirectory.appendingPathComponent("orphan.caf")
        try Data([1]).write(to: kept)
        try Data([2]).write(to: orphan)

        await RecoveryStore(rootURL: root).purgeOrphanedCaptureFiles(
            keepingAudioPath: kept.path
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testPrepareActiveCaptureForPersistenceStoresDeduplicationIdentity() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = RecoveryStore(rootURL: root)
        let recovery = ActiveCaptureRecovery(
            id: UUID(),
            kind: .dictation,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            audioPath: root.appendingPathComponent("capture.m4a").path,
            targetAppName: "Notes",
            targetBundleId: "com.apple.Notes",
            windowTitle: "Draft",
            browserURL: nil
        )
        let entryID = UUID()
        let entryDate = Date(timeIntervalSince1970: 1_700_000_100)

        let saved = await store.saveActiveCapture(recovery)
        let wrongIDPrepared = await store.prepareActiveCaptureForPersistence(
            id: UUID(),
            entryID: entryID,
            entryDate: entryDate,
            shouldPersistAudio: true
        )
        let prepared = await store.prepareActiveCaptureForPersistence(
            id: recovery.id,
            entryID: entryID,
            entryDate: entryDate,
            shouldPersistAudio: true
        )

        XCTAssertTrue(saved)
        XCTAssertFalse(wrongIDPrepared)
        XCTAssertTrue(prepared)

        let loadedValue = await store.loadActiveCapture()
        let loaded = try XCTUnwrap(loadedValue)
        XCTAssertEqual(loaded.pendingEntryID, entryID)
        XCTAssertEqual(loaded.pendingEntryDate, entryDate)
        XCTAssertEqual(loaded.shouldPersistAudio, true)
        XCTAssertEqual(loaded.pendingDisposition, .persist)

        let markedForDiscard = await store.markActiveCaptureForDiscard(id: recovery.id)
        XCTAssertTrue(markedForDiscard)
        let discardedValue = await store.loadActiveCapture()
        XCTAssertEqual(discardedValue?.pendingDisposition, .discard)
    }

    func testLegacyRecoveryMarkerDecodesWithoutPersistenceMetadata() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let recoveryDirectory = root.appendingPathComponent("recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: recoveryDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let legacyJSON = """
        {
          "id": "\(id.uuidString)",
          "kind": "dictation",
          "startedAt": "2023-11-14T22:13:20Z",
          "audioPath": "/tmp/legacy.m4a"
        }
        """
        try Data(legacyJSON.utf8).write(
            to: recoveryDirectory.appendingPathComponent("active-capture.json"),
            options: .atomic
        )

        let loaded = await RecoveryStore(rootURL: root).loadActiveCapture()
        XCTAssertEqual(loaded?.id, id)
        XCTAssertNil(loaded?.pendingEntryID)
        XCTAssertNil(loaded?.pendingEntryDate)
        XCTAssertNil(loaded?.shouldPersistAudio)
        XCTAssertNil(loaded?.pendingDisposition)
        XCTAssertNil(loaded?.recoveryAttempts)
    }

    func testNoteRecoveryAttemptIncrementsAndPersists() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = RecoveryStore(rootURL: root)
        let recovery = ActiveCaptureRecovery(
            id: UUID(),
            kind: .dictation,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            audioPath: root.appendingPathComponent("capture.caf").path,
            targetAppName: nil,
            targetBundleId: nil,
            windowTitle: nil,
            browserURL: nil
        )
        await store.saveActiveCapture(recovery)

        let wrongID = await store.noteRecoveryAttempt(id: UUID())
        let first = await store.noteRecoveryAttempt(id: recovery.id)
        let second = await store.noteRecoveryAttempt(id: recovery.id)

        XCTAssertEqual(wrongID, 0)
        XCTAssertEqual(first, 1)
        XCTAssertEqual(second, 2)
        let loaded = await store.loadActiveCapture()
        XCTAssertEqual(loaded?.recoveryAttempts, 2)
    }

    func testQuarantineActiveCaptureMovesAudioAndClearsMarker() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let captureDirectory = root
            .appendingPathComponent("recovery", isDirectory: true)
            .appendingPathComponent("captures", isDirectory: true)
        try FileManager.default.createDirectory(
            at: captureDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let audioURL = captureDirectory.appendingPathComponent("interrupted.caf")
        try Data([1, 2, 3]).write(to: audioURL)

        let store = RecoveryStore(rootURL: root)
        let recovery = ActiveCaptureRecovery(
            id: UUID(),
            kind: .dictation,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            audioPath: audioURL.path,
            targetAppName: nil,
            targetBundleId: nil,
            windowTitle: nil,
            browserURL: nil
        )
        await store.saveActiveCapture(recovery)

        let wrongID = await store.quarantineActiveCapture(id: UUID())
        let quarantineDir = await store.quarantineActiveCapture(id: recovery.id)

        XCTAssertNil(wrongID)
        let unrecovered = try XCTUnwrap(quarantineDir)
        let loadResult = await store.loadActiveCaptureResult()
        XCTAssertEqual(loadResult, .missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))

        let movedAudio = unrecovered
            .appendingPathComponent("\(recovery.id.uuidString)-interrupted.caf")
        XCTAssertEqual(try Data(contentsOf: movedAudio), Data([1, 2, 3]))

        let markerData = try Data(
            contentsOf: unrecovered.appendingPathComponent("\(recovery.id.uuidString).json")
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let preserved = try decoder.decode(ActiveCaptureRecovery.self, from: markerData)
        XCTAssertEqual(preserved.id, recovery.id)
        XCTAssertEqual(preserved.audioPath, movedAudio.path)
    }

    func testQuarantineUnreadableActiveCapturePreservesMarkerAndCaptures() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let recoveryDirectory = root.appendingPathComponent("recovery", isDirectory: true)
        let captureDirectory = recoveryDirectory
            .appendingPathComponent("captures", isDirectory: true)
        try FileManager.default.createDirectory(
            at: captureDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let markerURL = recoveryDirectory.appendingPathComponent("active-capture.json")
        try Data("not-json".utf8).write(to: markerURL)
        let orphanA = captureDirectory.appendingPathComponent("a.caf")
        let orphanB = captureDirectory.appendingPathComponent("b.caf")
        try Data([1]).write(to: orphanA)
        try Data([2]).write(to: orphanB)

        let store = RecoveryStore(rootURL: root)
        let quarantineDir = await store.quarantineUnreadableActiveCapture()

        let unrecovered = try XCTUnwrap(quarantineDir)
        let loadResult = await store.loadActiveCaptureResult()
        XCTAssertEqual(loadResult, .missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanA.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanB.path))

        let preserved = try FileManager.default.contentsOfDirectory(
            at: unrecovered,
            includingPropertiesForKeys: nil
        )
        let names = Set(preserved.map(\.lastPathComponent))
        XCTAssertTrue(names.contains("a.caf"))
        XCTAssertTrue(names.contains("b.caf"))
        XCTAssertTrue(names.contains { $0.hasPrefix("corrupt-marker-") })

        let readableNothing = await store.quarantineUnreadableActiveCapture()
        XCTAssertNil(readableNothing)
    }

    func testPurgeUnrecoveredCapturesHonorsRetentionCutoff() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let unrecovered = root
            .appendingPathComponent("recovery", isDirectory: true)
            .appendingPathComponent("unrecovered", isDirectory: true)
        try FileManager.default.createDirectory(at: unrecovered, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stale = unrecovered.appendingPathComponent("stale.caf")
        let fresh = unrecovered.appendingPathComponent("fresh.caf")
        try Data([1]).write(to: stale)
        try Data([2]).write(to: fresh)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-40 * 86_400)],
            ofItemAtPath: stale.path
        )

        await RecoveryStore(rootURL: root).purgeUnrecoveredCaptures(olderThan: 30)

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testUnreadableMarkerIsPreservedAndScopedClearFailsClosed() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let recoveryDirectory = root.appendingPathComponent("recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: recoveryDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let markerURL = recoveryDirectory.appendingPathComponent("active-capture.json")
        try Data("not-json".utf8).write(to: markerURL)
        let store = RecoveryStore(rootURL: root)

        let loadResult = await store.loadActiveCaptureResult()
        let scopedClear = await store.clearActiveCapture(id: UUID())

        XCTAssertEqual(loadResult, .unreadable)
        XCTAssertFalse(scopedClear)
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path))

        let unscopedClear = await store.clearActiveCapture()
        XCTAssertTrue(unscopedClear)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerURL.path))
    }

    func testMarkerSnapshotRestoresUnreadableBytesExactly() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let recoveryDirectory = root.appendingPathComponent("recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: recoveryDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let markerURL = recoveryDirectory.appendingPathComponent("active-capture.json")
        let original = Data("{corrupt-but-important".utf8)
        try original.write(to: markerURL)
        let store = RecoveryStore(rootURL: root)

        let snapshotValue = await store.snapshotActiveCaptureMarker()
        let snapshot = try XCTUnwrap(snapshotValue)
        XCTAssertTrue(snapshot.markerExisted)
        let cleared = await store.clearActiveCapture()
        let restored = await store.restoreActiveCaptureMarker(snapshot)
        XCTAssertTrue(cleared)
        XCTAssertTrue(restored)

        XCTAssertEqual(try Data(contentsOf: markerURL), original)
        let loadResult = await store.loadActiveCaptureResult()
        XCTAssertEqual(loadResult, .unreadable)
    }

    func testMissingMarkerSnapshotRemovesLaterMarkerOnRestore() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecoveryStore(rootURL: root)
        let snapshotValue = await store.snapshotActiveCaptureMarker()
        let snapshot = try XCTUnwrap(snapshotValue)
        XCTAssertFalse(snapshot.markerExisted)

        let recovery = ActiveCaptureRecovery(
            id: UUID(),
            kind: .dictation,
            startedAt: .now,
            audioPath: "/tmp/later.caf",
            targetAppName: nil,
            targetBundleId: nil,
            windowTitle: nil,
            browserURL: nil
        )
        let saved = await store.saveActiveCapture(recovery)
        let restored = await store.restoreActiveCaptureMarker(snapshot)
        let loadResult = await store.loadActiveCaptureResult()
        XCTAssertTrue(saved)
        XCTAssertTrue(restored)
        XCTAssertEqual(loadResult, .missing)
    }

    // MARK: Owner session and pending discards

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func captureAudio(in root: URL, name: String) throws -> URL {
        let captures = root.appendingPathComponent("recovery/captures", isDirectory: true)
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        let url = captures.appendingPathComponent(name)
        try Data(repeating: 1, count: 16).write(to: url)
        return url
    }

    private func marker(
        id: UUID = UUID(),
        audioURL: URL,
        startedAt: Date = Date(timeIntervalSince1970: 1_700_000_000),
        ownerSessionID: UUID? = nil
    ) -> ActiveCaptureRecovery {
        ActiveCaptureRecovery(
            id: id,
            kind: .dictation,
            startedAt: startedAt,
            audioPath: audioURL.path,
            targetAppName: nil,
            targetBundleId: nil,
            windowTitle: nil,
            browserURL: nil,
            pendingEntryID: UUID(),
            pendingEntryDate: startedAt,
            shouldPersistAudio: false,
            pendingDisposition: .persist,
            ownerSessionID: ownerSessionID
        )
    }

    func testOwnerSessionIDRoundTripsAndLegacyMarkersDecodeWithoutIt() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecoveryStore(rootURL: root)
        let owner = UUID()
        let recovery = marker(audioURL: root.appendingPathComponent("a.caf"), ownerSessionID: owner)
        let saved = await store.saveActiveCapture(recovery)
        XCTAssertTrue(saved)
        let loaded = await store.loadActiveCapture()
        XCTAssertEqual(loaded, recovery)
        XCTAssertEqual(loaded?.ownerSessionID, owner)

        // A marker written before the field existed.
        let legacyID = UUID()
        let legacy = Data("""
        {"id":"\(legacyID.uuidString)","kind":"dictation","startedAt":"2023-11-14T22:13:20Z",
         "audioPath":"/tmp/legacy.caf","pendingDisposition":"persist"}
        """.utf8)
        try legacy.write(to: root.appendingPathComponent("recovery/active-capture.json"))
        let legacyLoaded = await store.loadActiveCapture()
        XCTAssertEqual(legacyLoaded?.id, legacyID)
        XCTAssertNil(legacyLoaded?.ownerSessionID)
        XCTAssertEqual(legacyLoaded?.pendingDisposition, .persist)
    }

    func testMarkForDiscardTestHookFailsTheWrite() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecoveryStore(rootURL: root)
        let recovery = marker(audioURL: root.appendingPathComponent("a.caf"))
        await store.saveActiveCapture(recovery)

        await store.setFailMarkForDiscardForTesting(true)
        let failed = await store.markActiveCaptureForDiscard(id: recovery.id)
        XCTAssertFalse(failed)
        let afterFailure = await store.loadActiveCapture()
        XCTAssertEqual(afterFailure?.pendingDisposition, .persist)

        await store.setFailMarkForDiscardForTesting(false)
        let marked = await store.markActiveCaptureForDiscard(id: recovery.id)
        XCTAssertTrue(marked)
        let afterSuccess = await store.loadActiveCapture()
        XCTAssertEqual(afterSuccess?.pendingDisposition, .discard)
    }

    func testTransferToPendingDiscardQueuesLoadsRemovesAndClears() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecoveryStore(rootURL: root)
        let pendingDirectory = root.appendingPathComponent("recovery/pending-discards", isDirectory: true)

        let audio1 = try captureAudio(in: root, name: "first.caf")
        let first = marker(audioURL: audio1, startedAt: Date(timeIntervalSince1970: 1_700_000_100), ownerSessionID: UUID())
        await store.saveActiveCapture(first)

        // Another capture's ID never moves the marker.
        let wrongID = await store.transferActiveCaptureToPendingDiscard(id: UUID())
        XCTAssertFalse(wrongID)
        let stillActive = await store.loadActiveCapture()
        XCTAssertEqual(stillActive?.id, first.id)

        let transferred = await store.transferActiveCaptureToPendingDiscard(id: first.id)
        XCTAssertTrue(transferred)
        let activeAfterTransfer = await store.loadActiveCaptureResult()
        XCTAssertEqual(activeAfterTransfer, .missing, "the marker no longer blocks new captures")
        let queued = await store.loadPendingDiscards()
        XCTAssertEqual(queued.map(\.id), [first.id])
        XCTAssertEqual(queued.first?.pendingDisposition, .discard)
        XCTAssertEqual(queued.first?.pendingEntryID, first.pendingEntryID)
        XCTAssertEqual(queued.first?.ownerSessionID, first.ownerSessionID)
        let attributes = try FileManager.default.attributesOfItem(
            atPath: pendingDirectory.appendingPathComponent("\(first.id.uuidString).json").path
        )
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // A second, older capture sorts first.
        let audio2 = try captureAudio(in: root, name: "second.caf")
        let second = marker(audioURL: audio2, startedAt: Date(timeIntervalSince1970: 1_700_000_000))
        await store.saveActiveCapture(second)
        let transferredSecond = await store.transferActiveCaptureToPendingDiscard(id: second.id)
        XCTAssertTrue(transferredSecond)
        let both = await store.loadPendingDiscards()
        XCTAssertEqual(both.map(\.id), [second.id, first.id])

        // Queued audio survives the orphan purge by default...
        let orphan = try captureAudio(in: root, name: "orphan.caf")
        let purged = await store.purgeOrphanedCaptureFiles(keepingAudioPath: nil)
        XCTAssertTrue(purged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path), "a true orphan is removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio1.path), "queued discard audio kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio2.path), "queued discard audio kept")

        // ...and one queue file can be removed (idempotently).
        let removed = await store.removePendingDiscard(id: second.id)
        XCTAssertTrue(removed)
        let removedAgain = await store.removePendingDiscard(id: second.id)
        XCTAssertTrue(removedAgain)
        let remaining = await store.loadPendingDiscards()
        XCTAssertEqual(remaining.map(\.id), [first.id])

        // Clearing the workspace purges queued audio and the queue itself.
        let purgedAll = await store.purgeOrphanedCaptureFiles(
            keepingAudioPath: nil,
            preservingPendingDiscardAudio: false
        )
        XCTAssertTrue(purgedAll)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio2.path))
        let cleared = await store.clearPendingDiscards()
        XCTAssertTrue(cleared)
        let none = await store.loadPendingDiscards()
        XCTAssertTrue(none.isEmpty)
        let clearedAgain = await store.clearPendingDiscards()
        XCTAssertTrue(clearedAgain, "an empty or absent queue clears trivially")
    }

    // MARK: Queued-discard audio when metadata is unreadable

    private func writeCorruptActiveMarker(in root: URL) throws {
        let recoveryDirectory = root.appendingPathComponent("recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: recoveryDirectory, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: recoveryDirectory.appendingPathComponent("active-capture.json"))
    }

    func testQuarantineUnreadableActiveCapturePreservesQueuedDiscardAudio() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecoveryStore(rootURL: root)
        let queuedAudio = try captureAudio(in: root, name: "queued.caf")
        let queued = marker(audioURL: queuedAudio)
        await store.saveActiveCapture(queued)
        let transferred = await store.transferActiveCaptureToPendingDiscard(id: queued.id)
        XCTAssertTrue(transferred)
        let orphan = try captureAudio(in: root, name: "orphan.caf")
        try writeCorruptActiveMarker(in: root)

        let quarantine = await store.quarantineUnreadableActiveCapture()

        let unrecovered = try XCTUnwrap(quarantine)
        let moved = try FileManager.default.contentsOfDirectory(atPath: unrecovered.path)
        XCTAssertTrue(moved.contains { $0.hasPrefix("corrupt-marker-") }, "corrupt marker preserved")
        XCTAssertTrue(moved.contains("orphan.caf"), "unrelated capture set aside")
        XCTAssertFalse(moved.contains("queued.caf"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: queuedAudio.path), "queued audio stays put")
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        let active = await store.loadActiveCaptureResult()
        XCTAssertEqual(active, .missing)
        let stillQueued = await store.loadPendingDiscards()
        XCTAssertEqual(stillQueued.map(\.id), [queued.id])
    }

    /// With the discard queue unreadable, the unreadable marker keeps its
    /// reservation and nothing moves. Once the queue reads, the marker's own
    /// recording is set aside, the queued audio stays, and a later orphan
    /// purge touches neither.
    func testQuarantineUnreadableActiveCaptureSkipsCaptureMovesWhenPendingDiscardUnreadable() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecoveryStore(rootURL: root)
        let queuedAudio = try captureAudio(in: root, name: "queued.caf")
        let markerAudio = try captureAudio(in: root, name: "unreadable-recording.caf")
        let pendingDirectory = root.appendingPathComponent("recovery/pending-discards", isDirectory: true)
        try FileManager.default.createDirectory(at: pendingDirectory, withIntermediateDirectories: true)
        let queued = marker(audioURL: queuedAudio)
        let queueFile = pendingDirectory.appendingPathComponent("\(queued.id.uuidString).json")
        try Data("garbage".utf8).write(to: queueFile)
        try writeCorruptActiveMarker(in: root)

        let blocked = await store.quarantineUnreadableActiveCapture()

        XCTAssertNil(blocked, "nothing is set aside while the queue is unreadable")
        let stillUnreadable = await store.loadActiveCaptureResult()
        XCTAssertEqual(stillUnreadable, .unreadable, "the marker keeps its reservation")
        XCTAssertTrue(FileManager.default.fileExists(atPath: queuedAudio.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerAudio.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("recovery/unrecovered").path))

        // The queue becomes readable.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var queuedDiscard = queued
        queuedDiscard.pendingDisposition = .discard
        try encoder.encode(queuedDiscard).write(to: queueFile)

        let quarantine = await store.quarantineUnreadableActiveCapture()

        let unrecovered = try XCTUnwrap(quarantine)
        let moved = try FileManager.default.contentsOfDirectory(atPath: unrecovered.path)
        XCTAssertTrue(moved.contains { $0.hasPrefix("corrupt-marker-") }, "corrupt marker preserved")
        XCTAssertTrue(moved.contains("unreadable-recording.caf"), "the marker's recording set aside")
        XCTAssertFalse(moved.contains("queued.caf"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: queuedAudio.path), "queued audio stays put")
        let cleared = await store.loadActiveCaptureResult()
        XCTAssertEqual(cleared, .missing)

        let purged = await store.purgeOrphanedCaptureFiles(keepingAudioPath: nil)
        XCTAssertTrue(purged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: queuedAudio.path), "the purge keeps queued audio")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: unrecovered.appendingPathComponent("unreadable-recording.caf").path),
            "the set-aside recording is outside the purge"
        )
    }

    func testPurgeOrphanedCaptureFilesRefusesDeleteWhenPendingDiscardUnreadable() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecoveryStore(rootURL: root)
        let queuedAudio = try captureAudio(in: root, name: "queued.caf")
        let pendingDirectory = root.appendingPathComponent("recovery/pending-discards", isDirectory: true)
        try FileManager.default.createDirectory(at: pendingDirectory, withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: pendingDirectory.appendingPathComponent("\(UUID().uuidString).json"))

        let purged = await store.purgeOrphanedCaptureFiles(keepingAudioPath: nil)

        XCTAssertFalse(purged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: queuedAudio.path))
        // Clear Workspace still purges everything.
        let purgedAll = await store.purgeOrphanedCaptureFiles(
            keepingAudioPath: nil,
            preservingPendingDiscardAudio: false
        )
        XCTAssertTrue(purgedAll)
        XCTAssertFalse(FileManager.default.fileExists(atPath: queuedAudio.path))
    }

    // MARK: Rollback after a time-zone change

    /// Written in Los Angeles on 12 May at 23:30, rolled back in Tokyo
    /// (where it is already 13 May): the archive and stream still find it in
    /// the 12 May files, and the day's summary and digest are rebuilt
    /// without it (or removed when it was the only entry).
    @MainActor
    func testArchiveAndActivityRollbackSucceedsAcrossTimeZoneChange() async throws {
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = losAngeles
        let lateEvening = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 5, day: 12, hour: 23, minute: 30
        )))
        let morning = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 5, day: 12, hour: 9, minute: 15
        )))

        for keepsAnotherEntry in [false, true] {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let archive = ArchiveWriter(appSupportRoot: root)
            let stream = ActivityStreamWriter(fileManager: .default, supportRoot: root)
            archive.timeZoneForTesting = losAngeles
            stream.timeZoneForTesting = losAngeles
            let dayDir = root.appendingPathComponent("archive/2026/05/12", isDirectory: true)
            let summary = dayDir.appendingPathComponent("_daily-summary.md")
            let jsonl = root.appendingPathComponent("stream/events/2026-05-12.jsonl")
            let digest = root.appendingPathComponent("stream/journal/2026-05-12.md")

            // The entry rolled back: a dictation with archived audio.
            let recording = root.appendingPathComponent("recording.caf")
            try Data(repeating: 3, count: 64).write(to: recording)
            let discarded = DictationEntry.make(
                id: UUID(), text: "Discarded late evening words",
                context: .empty,
                wordCount: 4, duration: 2, mode: .dictation, date: lateEvening
            )
            let archived = await archive.writeDictation(
                entry: discarded, rawTranscript: nil, deliveredText: nil, recordingURL: recording
            )
            XCTAssertTrue(archived.didCopyRecordingToArchive)
            let wroteEvent = await stream.writeRecoveredDictationEvent(entry: discarded, includeContextMetadata: false)
            XCTAssertTrue(wroteEvent)

            // Another entry the same day (a memo) that must survive.
            let kept = MemoEntry(
                id: UUID(), text: "Kept morning memo words", title: "Kept morning memo",
                duration: 3, date: morning
            )
            if keepsAnotherEntry {
                _ = await archive.writeMemo(memo: kept)
                let wroteMemo = await stream.writeMemoEvent(memo: kept)
                XCTAssertTrue(wroteMemo)
            }
            await archive.generateDailySummary(for: lateEvening)
            await stream.generateDailyMarkdown(for: lateEvening)
            let discardedToken = discarded.id.uuidString.lowercased()
            let dayFilesBefore = try FileManager.default.contentsOfDirectory(atPath: dayDir.path)
            XCTAssertTrue(dayFilesBefore.contains { $0.contains(discardedToken) && $0.hasSuffix(".md") })
            XCTAssertTrue(dayFilesBefore.contains { $0.contains(discardedToken) && $0.hasSuffix(".caf") })
            for url in [summary, jsonl, digest] {
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) written")
            }

            // The Mac moves to Tokyo, where the entry's date is 13 May.
            archive.timeZoneForTesting = tokyo
            stream.timeZoneForTesting = tokyo
            let archiveRemoved = await archive.removeDictation(id: discarded.id, date: lateEvening, audioRelativePath: nil)
            let eventRemoved = await stream.removeEvent(id: discarded.id, date: lateEvening)
            XCTAssertTrue(archiveRemoved)
            XCTAssertTrue(eventRemoved)

            let dayFilesAfter = (try? FileManager.default.contentsOfDirectory(atPath: dayDir.path)) ?? []
            XCTAssertFalse(dayFilesAfter.contains { $0.contains(discardedToken) }, "Markdown and audio removed: \(dayFilesAfter)")
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: root.appendingPathComponent("archive/2026/05/13").path),
                "nothing written to the shifted day"
            )
            if keepsAnotherEntry {
                let summaryText = try String(contentsOf: summary, encoding: .utf8)
                XCTAssertFalse(summaryText.contains(discardedToken), "summary rebuilt without it")
                XCTAssertTrue(summaryText.contains(kept.id.uuidString.lowercased()))
                let stream12 = try String(contentsOf: jsonl, encoding: .utf8)
                XCTAssertFalse(stream12.contains(discarded.id.uuidString))
                XCTAssertTrue(stream12.contains(kept.id.uuidString))
                let digestText = try String(contentsOf: digest, encoding: .utf8)
                XCTAssertFalse(digestText.contains("Discarded late evening"), "digest rebuilt without it")
                XCTAssertTrue(digestText.contains("Kept morning memo"))
            } else {
                for url in [summary, jsonl, digest] {
                    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) left behind")
                }
            }
            await stream.quiesceForWorkspaceClear()
        }
    }

    // MARK: Retries and pending refreshes on neighbouring days

    private func laDate(_ day: Int, _ hour: Int, _ minute: Int) throws -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        return try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 5, day: day, hour: hour, minute: minute
        )))
    }

    /// A first rollback (after the move to Tokyo) removed the entry's files
    /// and stream line, then crashed before refreshing the 12 May summary and
    /// digest. The retry still finds and refreshes them.
    @MainActor
    func testArchiveAndActivityRollbackRetryReconcilesStaleNeighborSummaryAfterTimeZoneChange() async throws {
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let lateEvening = try laDate(12, 23, 30)
        let morning = try laDate(12, 9, 15)

        for keepsAnotherEntry in [false, true] {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let archive = ArchiveWriter(appSupportRoot: root)
            let stream = ActivityStreamWriter(fileManager: .default, supportRoot: root)
            archive.timeZoneForTesting = losAngeles
            stream.timeZoneForTesting = losAngeles
            let dayDir = root.appendingPathComponent("archive/2026/05/12", isDirectory: true)
            let summary = dayDir.appendingPathComponent("_daily-summary.md")
            let jsonl = root.appendingPathComponent("stream/events/2026-05-12.jsonl")
            let digest = root.appendingPathComponent("stream/journal/2026-05-12.md")

            let recording = root.appendingPathComponent("recording.caf")
            try Data(repeating: 3, count: 64).write(to: recording)
            let discarded = DictationEntry.make(
                id: UUID(), text: "Discarded late evening words", context: .empty,
                wordCount: 4, duration: 2, mode: .dictation, date: lateEvening
            )
            _ = await archive.writeDictation(entry: discarded, rawTranscript: nil, deliveredText: nil, recordingURL: recording)
            _ = await stream.writeRecoveredDictationEvent(entry: discarded, includeContextMetadata: false)
            let kept = MemoEntry(
                id: UUID(), text: "Kept morning memo words", title: "Kept morning memo",
                duration: 3, date: morning
            )
            if keepsAnotherEntry {
                _ = await archive.writeMemo(memo: kept)
                _ = await stream.writeMemoEvent(memo: kept)
            }
            await archive.generateDailySummary(for: lateEvening)
            await stream.generateDailyMarkdown(for: lateEvening)
            let discardedToken = discarded.id.uuidString.lowercased()

            // The interrupted first attempt: files and line gone, summary
            // and digest still list the entry.
            for name in try FileManager.default.contentsOfDirectory(atPath: dayDir.path) where name.contains(discardedToken) {
                try FileManager.default.removeItem(at: dayDir.appendingPathComponent(name))
            }
            let lines = try String(contentsOf: jsonl, encoding: .utf8)
                .split(separator: "\n")
                .filter { !$0.contains(discarded.id.uuidString) }
            if lines.isEmpty {
                try FileManager.default.removeItem(at: jsonl)
            } else {
                try (lines.joined(separator: "\n") + "\n").write(to: jsonl, atomically: true, encoding: .utf8)
            }
            XCTAssertTrue(try String(contentsOf: summary, encoding: .utf8).contains(discardedToken), "summary is stale")
            XCTAssertTrue(try String(contentsOf: digest, encoding: .utf8).contains("Discarded late evening"), "digest is stale")

            // The retry, in Tokyo.
            archive.timeZoneForTesting = tokyo
            stream.timeZoneForTesting = tokyo
            let archiveRemoved = await archive.removeDictation(id: discarded.id, date: lateEvening, audioRelativePath: nil)
            let eventRemoved = await stream.removeEvent(id: discarded.id, date: lateEvening)
            XCTAssertTrue(archiveRemoved)
            XCTAssertTrue(eventRemoved)

            if keepsAnotherEntry {
                let summaryText = try String(contentsOf: summary, encoding: .utf8)
                XCTAssertFalse(summaryText.contains(discardedToken), "summary rebuilt without it")
                XCTAssertTrue(summaryText.contains(kept.id.uuidString.lowercased()))
                let digestText = try String(contentsOf: digest, encoding: .utf8)
                XCTAssertFalse(digestText.contains("Discarded late evening"), "digest rebuilt without it")
                XCTAssertTrue(digestText.contains("Kept morning memo"))
            } else {
                XCTAssertFalse(FileManager.default.fileExists(atPath: summary.path), "stale summary removed")
                XCTAssertFalse(FileManager.default.fileExists(atPath: digest.path), "stale digest removed")
            }
            await stream.quiesceForWorkspaceClear()
        }
    }

    /// Rolling back yesterday's entry must not drop the pending summary and
    /// digest refresh for today's memo (a neighbouring candidate day).
    @MainActor
    func testRollbackDoesNotDropPendingSummaryForUnrelatedNeighborDay() async throws {
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = ArchiveWriter(appSupportRoot: root)
        let stream = ActivityStreamWriter(fileManager: .default, supportRoot: root)
        archive.timeZoneForTesting = losAngeles
        stream.timeZoneForTesting = losAngeles

        let yesterday = try laDate(12, 23, 30)
        let today = try laDate(13, 10, 0)
        let discarded = DictationEntry.make(
            id: UUID(), text: "Yesterday discarded words", context: .empty,
            wordCount: 3, duration: 2, mode: .dictation, date: yesterday
        )
        _ = await archive.writeDictation(entry: discarded, rawTranscript: nil, deliveredText: nil, recordingURL: nil)
        _ = await stream.writeRecoveredDictationEvent(entry: discarded, includeContextMetadata: false)
        await archive.generateDailySummary(for: yesterday)
        await stream.generateDailyMarkdown(for: yesterday)

        // Today's memo: its summary and digest refreshes are only scheduled.
        let memo = MemoEntry(
            id: UUID(), text: "Today memo words", title: "Today memo", duration: 3, date: today
        )
        _ = await archive.writeMemo(memo: memo)
        let wroteMemo = await stream.writeMemoEvent(memo: memo)
        XCTAssertTrue(wroteMemo)
        let todaySummary = root.appendingPathComponent("archive/2026/05/13/_daily-summary.md")
        let todayDigest = root.appendingPathComponent("stream/journal/2026-05-13.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: todaySummary.path), "not rendered yet")
        XCTAssertFalse(FileManager.default.fileExists(atPath: todayDigest.path), "not rendered yet")

        let archiveRemoved = await archive.removeDictation(id: discarded.id, date: yesterday, audioRelativePath: nil)
        let eventRemoved = await stream.removeEvent(id: discarded.id, date: yesterday)
        XCTAssertTrue(archiveRemoved)
        XCTAssertTrue(eventRemoved)

        let summaryText = try String(contentsOf: todaySummary, encoding: .utf8)
        XCTAssertTrue(summaryText.contains(memo.id.uuidString.lowercased()), "today's summary rendered")
        let digestText = try String(contentsOf: todayDigest, encoding: .utf8)
        XCTAssertTrue(digestText.contains("Today memo"), "today's digest rendered")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: root.appendingPathComponent("archive/2026/05/12/_daily-summary.md").path),
            "yesterday's only entry is gone, and its summary with it"
        )
        await stream.quiesceForWorkspaceClear()
    }

    /// A memo written in Los Angeles late on 12 May leaves a pending summary
    /// and digest refresh for 12 May. After the move to Tokyo (where that
    /// moment is 13 May), rolling back an unrelated entry two days later
    /// takes the refresh over: it renders 12 May, the day it was scheduled
    /// for, not the day the memo's date falls on in Tokyo.
    @MainActor
    func testRollbackTakesOverOriginalDayOfPendingSummaryAcrossTimeZoneChange() async throws {
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = ArchiveWriter(appSupportRoot: root)
        let stream = ActivityStreamWriter(fileManager: .default, supportRoot: root)
        archive.timeZoneForTesting = losAngeles
        stream.timeZoneForTesting = losAngeles
        defer {
            archive.timeZoneForTesting = nil
            stream.timeZoneForTesting = nil
        }

        // Rolled back later: an entry on 14 May (LA), already rendered.
        let laterDay = try laDate(14, 0, 30)
        let discarded = DictationEntry.make(
            id: UUID(), text: "Later discarded words", context: .empty,
            wordCount: 3, duration: 2, mode: .dictation, date: laterDay
        )
        _ = await archive.writeDictation(entry: discarded, rawTranscript: nil, deliveredText: nil, recordingURL: nil)
        _ = await stream.writeRecoveredDictationEvent(entry: discarded, includeContextMetadata: false)
        await archive.generateDailySummary(for: laterDay)
        await stream.generateDailyMarkdown(for: laterDay)

        // The memo: its 12 May refreshes are only scheduled.
        let memo = MemoEntry(
            id: UUID(), text: "Late evening memo words", title: "Late evening memo",
            duration: 3, date: try laDate(12, 23, 30)
        )
        _ = await archive.writeMemo(memo: memo)
        let wroteMemo = await stream.writeMemoEvent(memo: memo)
        XCTAssertTrue(wroteMemo)
        let originalSummary = root.appendingPathComponent("archive/2026/05/12/_daily-summary.md")
        let originalDigest = root.appendingPathComponent("stream/journal/2026-05-12.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalSummary.path), "not rendered yet")
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalDigest.path), "not rendered yet")

        // In Tokyo the memo's moment is 13 May; the rollback's candidate
        // days (around 14 May 16:30 Tokyo) include both 12 and 13 May.
        archive.timeZoneForTesting = tokyo
        stream.timeZoneForTesting = tokyo
        let archiveRemoved = await archive.removeDictation(id: discarded.id, date: laterDay, audioRelativePath: nil)
        let eventRemoved = await stream.removeEvent(id: discarded.id, date: laterDay)
        XCTAssertTrue(archiveRemoved)
        XCTAssertTrue(eventRemoved)

        let summaryText = try String(contentsOf: originalSummary, encoding: .utf8)
        XCTAssertTrue(summaryText.contains(memo.id.uuidString.lowercased()), "12 May summary rendered")
        let digestText = try String(contentsOf: originalDigest, encoding: .utf8)
        XCTAssertTrue(digestText.contains("Late evening memo"), "12 May digest rendered")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: root.appendingPathComponent("archive/2026/05/13/_daily-summary.md").path),
            "nothing rendered for the shifted day"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: root.appendingPathComponent("stream/journal/2026-05-13.md").path),
            "nothing rendered for the shifted day"
        )
        await stream.quiesceForWorkspaceClear()
    }

    // MARK: Debounced refreshes: written day, every owed day

    /// Pauses a render (on any thread) until the test lets it go.
    private actor RenderPause {
        private var continuation: CheckedContinuation<Void, Never>?
        private var hasPaused = false
        private(set) var isPaused = false

        /// Pauses the first render only.
        func pauseFirst() async {
            guard !hasPaused else { return }
            hasPaused = true
            isPaused = true
            await withCheckedContinuation { self.continuation = $0 }
        }

        func resume() {
            isPaused = false
            continuation?.resume()
            continuation = nil
        }
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition never held", file: file, line: line)
    }

    private func fileContains(_ url: URL, _ text: String) -> Bool {
        (try? String(contentsOf: url, encoding: .utf8))?.contains(text) ?? false
    }

    /// The time zone changes between a write and the scheduling of its
    /// refresh. The refresh renders the day the entry was written to.
    @MainActor
    func testTimeZoneChangeDuringWriteSchedulesWrittenDayNotShiftedDay() async throws {
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = ArchiveWriter(appSupportRoot: root)
        let stream = ActivityStreamWriter(fileManager: .default, supportRoot: root)
        archive.timeZoneForTesting = losAngeles
        stream.timeZoneForTesting = losAngeles
        archive.summaryDebounceDelayForTesting = .milliseconds(20)
        stream.journalDebounceDelayForTesting = .milliseconds(20)
        archive.afterWriteArchiveFilesForTesting = { archive.timeZoneForTesting = tokyo }
        stream.afterAppendEventForTesting = { stream.timeZoneForTesting = tokyo }
        defer {
            archive.timeZoneForTesting = nil
            stream.timeZoneForTesting = nil
        }

        let memo = MemoEntry(
            id: UUID(), text: "Written late on the twelfth", title: "Late twelfth memo",
            duration: 2, date: try laDate(12, 23, 30)
        )
        _ = await archive.writeMemo(memo: memo)
        let wroteEvent = await stream.writeMemoEvent(memo: memo)
        XCTAssertTrue(wroteEvent)

        let writtenSummary = root.appendingPathComponent("archive/2026/05/12/_daily-summary.md")
        let writtenDigest = root.appendingPathComponent("stream/journal/2026-05-12.md")
        await waitUntil { self.fileContains(writtenSummary, memo.id.uuidString.lowercased()) }
        await waitUntil { self.fileContains(writtenDigest, "Late twelfth memo") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("archive/2026/05/13").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("stream/journal/2026-05-13.md").path))
        await stream.quiesceForWorkspaceClear()
    }

    /// Two writes either side of midnight inside one debounce render both
    /// days; a same-day write that lands while that day renders is rendered
    /// next, not dropped.
    @MainActor
    func testDebouncePreservesCrossMidnightDaysAndSameDayWriteDuringRender() async throws {
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = ArchiveWriter(appSupportRoot: root)
        let stream = ActivityStreamWriter(fileManager: .default, supportRoot: root)
        archive.timeZoneForTesting = losAngeles
        stream.timeZoneForTesting = losAngeles
        archive.summaryDebounceDelayForTesting = .milliseconds(50)
        stream.journalDebounceDelayForTesting = .milliseconds(50)
        defer {
            archive.timeZoneForTesting = nil
            stream.timeZoneForTesting = nil
        }
        func memo(_ title: String, _ date: Date) -> MemoEntry {
            MemoEntry(id: UUID(), text: "\(title) words", title: title, duration: 1, date: date)
        }
        func write(_ entry: MemoEntry) async {
            _ = await archive.writeMemo(memo: entry)
            _ = await stream.writeMemoEvent(memo: entry)
        }

        // 1. Across midnight.
        let beforeMidnight = memo("Before midnight", try laDate(12, 23, 59))
        let afterMidnight = memo("After midnight", try laDate(13, 0, 1))
        await write(beforeMidnight)
        await write(afterMidnight)
        await waitUntil { self.fileContains(root.appendingPathComponent("archive/2026/05/12/_daily-summary.md"), beforeMidnight.id.uuidString.lowercased()) }
        await waitUntil { self.fileContains(root.appendingPathComponent("archive/2026/05/13/_daily-summary.md"), afterMidnight.id.uuidString.lowercased()) }
        await waitUntil { self.fileContains(root.appendingPathComponent("stream/journal/2026-05-12.md"), "Before midnight") }
        await waitUntil { self.fileContains(root.appendingPathComponent("stream/journal/2026-05-13.md"), "After midnight") }

        // 2. A same-day write while that day's render is paused.
        let summaryPause = RenderPause()
        let digestPause = RenderPause()
        archive.afterDailySummaryLockedRenderForTesting = { await summaryPause.pauseFirst() }
        stream.afterDailyMarkdownLockedRenderForTesting = { await digestPause.pauseFirst() }
        let first = memo("First on the fourteenth", try laDate(14, 9, 0))
        await write(first)
        await waitUntil { await summaryPause.isPaused }
        await waitUntil { await digestPause.isPaused }
        let second = memo("Second on the fourteenth", try laDate(14, 9, 5))
        await write(second)
        await summaryPause.resume()
        await digestPause.resume()

        let summary14 = root.appendingPathComponent("archive/2026/05/14/_daily-summary.md")
        let digest14 = root.appendingPathComponent("stream/journal/2026-05-14.md")
        await waitUntil {
            self.fileContains(summary14, first.id.uuidString.lowercased())
                && self.fileContains(summary14, second.id.uuidString.lowercased())
        }
        await waitUntil {
            self.fileContains(digest14, "First on the fourteenth") && self.fileContains(digest14, "Second on the fourteenth")
        }
        archive.afterDailySummaryLockedRenderForTesting = nil
        stream.afterDailyMarkdownLockedRenderForTesting = nil
        await stream.quiesceForWorkspaceClear()
    }
}
