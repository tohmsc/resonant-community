import SwiftData
import XCTest
@testable import Resonant

/// The dwell-time update finds the previous ambient snapshot by its permanent
/// store ID instead of scanning the unindexed `id` column.
@MainActor
final class AmbientSnapshotReferenceTests: XCTestCase {
    private var dataStore: Resonant.DataStore!
    private var storeURL: URL!

    override func setUp() async throws {
        storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AmbientSnapshotReferenceTests-\(UUID().uuidString).store")
        dataStore = Resonant.DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
    }

    override func tearDown() async throws {
        dataStore = nil
        for url in Resonant.DataStore.storeFamilyURLs(for: storeURL) {
            try? FileManager.default.removeItem(at: url)
        }
        storeURL = nil
    }

    private func makeSnapshot(id: UUID = UUID()) -> AmbientContextSnapshot {
        AmbientContextSnapshot(id: id, timestamp: Date(), appName: "Notes", bundleId: "com.apple.Notes")
    }

    private func insert(_ snapshot: AmbientContextSnapshot) async -> AmbientContextCollector.SnapshotReference? {
        await dataStore.performBackgroundWrite { context in
            try AmbientContextCollector.insertSnapshot(snapshot, in: context)
        }
    }

    func testInsertReturnsPermanentStoreID() async throws {
        let id = UUID()
        let inserted = await insert(makeSnapshot(id: id))
        let reference = try XCTUnwrap(inserted)

        XCTAssertEqual(reference.id, id)
        // A temporary ID has no store identifier and is invalid in a predicate.
        XCTAssertNotNil(reference.persistentID?.storeIdentifier)
    }

    func testDwellUpdateFindsSnapshotByStoreID() async throws {
        for _ in 0..<20 { _ = await insert(makeSnapshot()) }
        let target = await insert(makeSnapshot())
        let reference = try XCTUnwrap(target)
        for _ in 0..<20 { _ = await insert(makeSnapshot()) }

        let updatedID = await dataStore.performBackgroundWrite { context -> UUID? in
            guard let snapshot = AmbientContextCollector.persistedSnapshot(for: reference, in: context) else {
                return nil
            }
            snapshot.dwellDurationSeconds = 42
            return snapshot.id
        }
        XCTAssertEqual(updatedID ?? nil, reference.id)

        let snapshotID = reference.id
        let stored = dataStore.fetch(FetchDescriptor<AmbientContextSnapshot>(
            predicate: #Predicate { $0.id == snapshotID }
        ))
        XCTAssertEqual(stored.first?.dwellDurationSeconds, 42)
    }

    func testReferenceWithoutStoreIDFallsBackToSnapshotID() async throws {
        let written = await insert(makeSnapshot())
        let inserted = try XCTUnwrap(written)
        let reference = AmbientContextCollector.SnapshotReference(id: inserted.id, persistentID: nil)

        let foundID = await dataStore.performBackgroundWrite { context in
            AmbientContextCollector.persistedSnapshot(for: reference, in: context)?.id
        }
        XCTAssertEqual(foundID ?? nil, inserted.id)
    }

    func testDeletedSnapshotIsNotFound() async throws {
        let written = await insert(makeSnapshot())
        let reference = try XCTUnwrap(written)
        await dataStore.clearAmbientSnapshots()

        let foundID = await dataStore.performBackgroundWrite { context in
            AmbientContextCollector.persistedSnapshot(for: reference, in: context)?.id
        }
        XCTAssertNil(foundID ?? nil)
    }
}
