import Foundation
import SwiftData
import XCTest
@testable import Resonant

/// APPLE-IOS-10Q: `loadMeetings` resolves background-fetched IDs on the main
/// context, where a meeting deleted in between must never have a property read.
final class MeetingsTabLoadMeetingsTests: XCTestCase {

    @MainActor
    func testArchivedMeetingsDescriptorLeavesRecordingsInProgressToTheStore() async throws {
        let (store, root) = try await makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let older = MeetingEntry(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_000))
        let newer = MeetingEntry(id: UUID(), startedAt: Date(timeIntervalSince1970: 2_000))
        let recording = MeetingEntry(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 3_000),
            activeJSONLPath: "meetings-active/recording.jsonl"
        )
        for entry in [older, newer, recording] {
            let saved = await store.save(entry)
            XCTAssertTrue(saved)
        }

        let fetched = await store.fetchInBackground(MeetingListSupport.archivedMeetingsDescriptor)
        XCTAssertEqual(fetched.map(\.id), [newer.id, older.id])
    }

    @MainActor
    func testMeetingsDeletedAfterTheBackgroundFetchAreNotListed() async throws {
        let (store, root) = try await makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try XCTUnwrap(store.container)
        let main = try XCTUnwrap(store.context)

        let kept = MeetingEntry(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_000))
        let deletedOnMain = MeetingEntry(id: UUID(), startedAt: Date(timeIntervalSince1970: 2_000))
        let deletedInBackground = MeetingEntry(id: UUID(), startedAt: Date(timeIntervalSince1970: 3_000))
        for entry in [kept, deletedOnMain, deletedInBackground] {
            let saved = await store.save(entry)
            XCTAssertTrue(saved)
        }
        let keptID = kept.persistentModelID
        let backgroundID = deletedInBackground.persistentModelID

        // The background half of `DataStore.fetchInBackground`.
        let descriptor = MeetingListSupport.archivedMeetingsDescriptor
        let ids: [PersistentIdentifier] = try await Task.detached {
            try ModelContext(container).fetch(descriptor).map(\.persistentModelID)
        }.value
        XCTAssertEqual(ids.count, 3)

        // Deletions land before the main context resolves those IDs: one saved
        // on the main context (a purge or user delete), one from another
        // context (retention or sync).
        main.delete(deletedOnMain)
        XCTAssertTrue(store.saveChanges())
        try await Task.detached {
            let context = ModelContext(container)
            if let model = context.model(for: backgroundID) as? MeetingEntry {
                context.delete(model)
            }
            try context.save()
        }.value

        let resolved = ids.compactMap { main.model(for: $0) as? MeetingEntry }
        XCTAssertEqual(resolved.count, 3, "stale IDs still resolve to models that look live")

        let liveIDs = try XCTUnwrap(MeetingListSupport.archivedMeetingIDs(in: main))
        let listed = MeetingListSupport.listableMeetings(resolved, liveIDs: liveIDs)
        // persistentModelID is safe to read on a stale model; `id` is not.
        XCTAssertEqual(listed.map(\.persistentModelID), [keptID])
    }

    @MainActor
    func testPendingMainContextDeleteIsNotListed() async throws {
        let (store, root) = try await makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let main = try XCTUnwrap(store.context)

        let kept = MeetingEntry(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_000))
        let pending = MeetingEntry(id: UUID(), startedAt: Date(timeIntervalSince1970: 2_000))
        for entry in [kept, pending] {
            let saved = await store.save(entry)
            XCTAssertTrue(saved)
        }

        let fetched = await store.fetchInBackground(MeetingListSupport.archivedMeetingsDescriptor)
        main.delete(pending)

        // The identifier fetch must work with pending changes in the context.
        let liveIDs = try XCTUnwrap(MeetingListSupport.archivedMeetingIDs(in: main))
        for ids in [liveIDs, nil] {
            XCTAssertEqual(
                MeetingListSupport.listableMeetings(fetched, liveIDs: ids).map(\.persistentModelID),
                [kept.persistentModelID]
            )
        }
    }

    @MainActor
    private func makeStore() async throws -> (Resonant.DataStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = Resonant.DataStore(storeURLOverride: root.appendingPathComponent("Meetings.store"))
        await store.setup()
        XCTAssertTrue(store.isReady)
        return (store, root)
    }
}
