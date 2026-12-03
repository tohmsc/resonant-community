import Foundation
import SQLite3
import XCTest
@testable import Resonant

final class MemorySQLiteAndFTS5Tests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantMemorySQLiteTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testStoragePathsIsolatePerStoreURLAndApplySecurityAndBackupExclusion() async throws {
        let baseRoot = tempRoot.appendingPathComponent("Support", isDirectory: true)
        let prodStore = tempRoot.appendingPathComponent("Prod/Resonant.store")
        let devStore = tempRoot.appendingPathComponent("Dev/Resonant.store")

        let prodPaths = MemoryStoragePaths.resolve(forStoreURL: prodStore, baseRoot: baseRoot)
        let devPaths = MemoryStoragePaths.resolve(forStoreURL: devStore, baseRoot: baseRoot)
        let prodPathsAgain = MemoryStoragePaths.resolve(forStoreURL: prodStore, baseRoot: baseRoot)

        XCTAssertNotEqual(prodPaths.workspaceDirectory, devPaths.workspaceDirectory)
        XCTAssertEqual(prodPaths.workspaceDirectory, prodPathsAgain.workspaceDirectory)
        XCTAssertFalse(prodPaths.workspaceDirectory.lastPathComponent.isEmpty)

        let store = MemoryStore(paths: prodPaths)
        try await store.openForWritesIfAllowed()

        // Directory should be 0o700 and excluded from Time Machine backup.
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: prodPaths.workspaceDirectory.path)
        let dirPerms = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(dirPerms, 0o700)

        let dirValues = try prodPaths.workspaceDirectory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(dirValues.isExcludedFromBackup, true)

        // Family files should be 0o600 and excluded from backup.
        for fileURL in [prodPaths.databaseURL, prodPaths.stateURL, prodPaths.writerLockURL] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path), "Expected \(fileURL.lastPathComponent)")
            let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
            XCTAssertEqual(perms, 0o600, "Expected 0o600 on \(fileURL.lastPathComponent)")
            let rv = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
            XCTAssertEqual(rv.isExcludedFromBackup, true, "Expected backup exclusion on \(fileURL.lastPathComponent)")
        }

        await store.checkpointAndClose()
    }

    func testSingleWriterAdvisoryFlockPreventsConcurrentWriters() throws {
        let paths = MemoryStoragePaths.resolve(
            forStoreURL: tempRoot.appendingPathComponent("Lock.store"),
            directoryOverride: tempRoot.appendingPathComponent("LockMem", isDirectory: true)
        )
        let lock1 = try MemoryWriterFileLock.acquire(paths: paths)
        XCTAssertThrowsError(try MemoryWriterFileLock.acquire(paths: paths)) { error in
            XCTAssertEqual(error as? MemoryDatabaseError, .writerLockHeld)
        }
        lock1.unlock()

        let lock2 = try MemoryWriterFileLock.acquire(paths: paths)
        lock2.unlock()
    }

    func testFTS5BM25OrderingSpecialCharLiteralizationAndIntegrityCheckAcrossMutations() async throws {
        let paths = MemoryStoragePaths.resolve(
            forStoreURL: tempRoot.appendingPathComponent("FTS.store"),
            directoryOverride: tempRoot.appendingPathComponent("FTSMem", isDirectory: true)
        )
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        let strongPayload = MemoryIndexedSourcePayload(
            sourceType: .meeting,
            sourceID: UUID().uuidString.lowercased(),
            revisionHash: "rev-strong",
            sourceUpdatedAt: now,
            startedAt: now,
            endedAt: now,
            title: "Telemetry Architecture Review",
            appName: "Zoom",
            extractionStatus: "deterministic",
            extractorVersion: MemorySchemaConstants.extractorVersion,
            chunks: [
                MemoryIndexedChunk(
                    fieldVariant: MemoryFieldVariant.transcript,
                    chunkIndex: 0,
                    byteStart: 0,
                    byteEnd: 92,
                    speakerKey: "you",
                    speakerLabel: "You",
                    timestampSec: 12,
                    text: "Telemetry pipeline telemetry metrics telemetry latency budget must stay below fifty ms."
                )
            ],
            mentions: [],
            claims: []
        )

        let weakPayload = MemoryIndexedSourcePayload(
            sourceType: .dictation,
            sourceID: UUID().uuidString.lowercased(),
            revisionHash: "rev-weak",
            sourceUpdatedAt: now,
            startedAt: now,
            endedAt: now,
            title: "Dictation (Slack)",
            appName: "Slack",
            extractionStatus: "deterministic",
            extractorVersion: MemorySchemaConstants.extractorVersion,
            chunks: [
                MemoryIndexedChunk(
                    fieldVariant: MemoryFieldVariant.dictationText,
                    chunkIndex: 0,
                    byteStart: 0,
                    byteEnd: 74,
                    speakerKey: "you",
                    speakerLabel: "You",
                    timestampSec: nil,
                    text: "Quick note about dinner plans and one small telemetry checkbox for later."
                )
            ],
            mentions: [],
            claims: []
        )

        _ = try await store.upsertSource(strongPayload)
        _ = try await store.upsertSource(weakPayload)
        try await store.verifyFTS5Integrity()

        let queryService = MemoryQueryService(paths: paths, clock: { now })

        // BM25 ordering: denser match with title match should rank first.
        let searchResp = queryService.search(.init(query: "telemetry"))
        XCTAssertEqual(searchResp.status, .ready)
        XCTAssertEqual(searchResp.hits.count, 2)
        XCTAssertEqual(searchResp.hits.first?.sourceID, strongPayload.sourceID)
        XCTAssertLessThan(searchResp.hits[0].bm25Score, searchResp.hits[1].bm25Score)

        // Special characters & FTS5 operator injection safety.
        let adversarialQueries = [
            "\"telemetry\" OR (NOT *NEAR/3)",
            "telemetry* -dinner +metrics:title^2",
            "\"\"\"\" **** ---- ::::",
            "NEAR(telemetry, 5) AND \"unclosed",
            "C++ / objective-c? [brackets] {braces}",
        ]
        for query in adversarialQueries {
            let response = queryService.search(.init(query: query))
            XCTAssertEqual(response.status, .ready, "Query should never crash or fail: \(query)")
        }

        // Update -> verify FTS5 integrity check.
        let updatedStrong = MemoryIndexedSourcePayload(
            sourceType: .meeting,
            sourceID: strongPayload.sourceID,
            revisionHash: "rev-strong-v2",
            sourceUpdatedAt: now.addingTimeInterval(60),
            startedAt: now,
            endedAt: now,
            title: "Telemetry Architecture Review",
            appName: "Zoom",
            extractionStatus: "deterministic",
            extractorVersion: MemorySchemaConstants.extractorVersion,
            chunks: [
                MemoryIndexedChunk(
                    fieldVariant: MemoryFieldVariant.transcript,
                    chunkIndex: 0,
                    byteStart: 0,
                    byteEnd: 46,
                    speakerKey: "you",
                    speakerLabel: "You",
                    timestampSec: 12,
                    text: "Updated observability budget stays under 20ms."
                )
            ],
            mentions: [],
            claims: []
        )
        _ = try await store.upsertSource(updatedStrong)
        try await store.verifyFTS5Integrity()
        XCTAssertEqual(queryService.search(.init(query: "observability")).hits.count, 1)

        // Delete -> verify FTS5 integrity check.
        try await store.deleteSource(type: .dictation, id: weakPayload.sourceID)
        try await store.verifyFTS5Integrity()
        XCTAssertEqual(queryService.search(.init(query: "dinner")).hits.count, 0)

        // Rollback test on raw database -> verify FTS5 integrity check stays clean.
        await store.checkpointAndClose()
        let rawDB = try MemorySQLiteDatabase(url: paths.databaseURL, mode: .readWrite, paths: paths)
        XCTAssertThrowsError(try rawDB.inWriteTransaction {
            try rawDB.execute(
                """
                INSERT INTO sources(source_type, source_id, revision_hash, source_updated_at, title, extraction_status, extractor_version)
                VALUES ('memo', 'rollback-id', 'rev', 1.0, 'Rollback', 'deterministic', 1);
                """
            )
            try rawDB.execute(
                """
                INSERT INTO chunks(source_type, source_id, revision_hash, field_variant, chunk_index, byte_start, byte_end, text)
                VALUES ('memo', 'rollback-id', 'rev', 'memo_text', 0, 0, 12, 'rollbackterm');
                """
            )
            throw MemoryDatabaseError.sqliteError(code: SQLITE_ABORT, message: "forced rollback")
        })
        try rawDB.verifyFTS5Integrity()
        rawDB.close()

        // Rebuild -> verify FTS5 integrity check.
        try await store.rebuild(with: [updatedStrong], now: now)
        try await store.verifyFTS5Integrity()
        XCTAssertEqual(queryService.search(.init(query: "rollbackterm")).hits.count, 0)
        XCTAssertEqual(queryService.search(.init(query: "observability")).hits.count, 1)

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    func testErrorClassificationDistinguishesCorruptFromBusyOutOfSpacePermissionsAndNewerSchema() async throws {
        let fakeURL = tempRoot.appendingPathComponent("classify.sqlite")
        XCTAssertEqual(
            MemorySQLiteDatabase.classifyError(code: SQLITE_CORRUPT, message: "database disk image is malformed", url: fakeURL, checkOutOfSpace: { _ in false }),
            .corrupt(code: SQLITE_CORRUPT, message: "database disk image is malformed")
        )
        XCTAssertEqual(
            MemorySQLiteDatabase.classifyError(code: SQLITE_NOTADB, message: "file is not a database", url: fakeURL, checkOutOfSpace: { _ in false }),
            .corrupt(code: SQLITE_NOTADB, message: "file is not a database")
        )
        XCTAssertEqual(
            MemorySQLiteDatabase.classifyError(code: SQLITE_BUSY, message: "database is locked", url: fakeURL, checkOutOfSpace: { _ in false }),
            .busy(code: SQLITE_BUSY, message: "database is locked")
        )
        XCTAssertEqual(
            MemorySQLiteDatabase.classifyError(code: SQLITE_FULL, message: "database or disk is full", url: fakeURL, checkOutOfSpace: { _ in false }),
            .outOfSpace
        )
        XCTAssertEqual(
            MemorySQLiteDatabase.classifyError(code: SQLITE_PERM, message: "access permission denied", url: fakeURL, checkOutOfSpace: { _ in false }),
            .permissionDenied(message: "access permission denied")
        )

        // Newer schema version should throw .newerSchema and NOT quarantine the DB.
        let paths = MemoryStoragePaths.resolve(
            forStoreURL: tempRoot.appendingPathComponent("NewerSchema.store"),
            directoryOverride: tempRoot.appendingPathComponent("NewerSchemaMem", isDirectory: true)
        )
        let db = try MemorySQLiteDatabase(url: paths.databaseURL, mode: .readWrite, paths: paths)
        try db.inWriteTransaction {
            try db.writeMetaValue("99", forKey: "schema_version")
        }
        db.close()

        let store = MemoryStore(paths: paths)
        do {
            try await store.openForWritesIfAllowed()
            XCTFail("Expected newerSchema error")
        } catch let error as MemoryDatabaseError {
            XCTAssertEqual(error, .newerSchema(found: 99, supported: MemorySchemaConstants.schemaVersion))
        }
        let quarantined = await store.lastQuarantinedBackupDirectory
        XCTAssertNil(quarantined, "Newer schema must NOT be quarantined as corrupt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.databaseURL.path))
        await store.checkpointAndClose()
    }

    func testEmbeddedNulByteRoundTripsWithoutTruncationOrCitationDrift() async throws {
        let paths = MemoryStoragePaths.resolve(
            forStoreURL: tempRoot.appendingPathComponent("NulByte.store"),
            directoryOverride: tempRoot.appendingPathComponent("NulByteMem", isDirectory: true)
        )
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let textWithNul = "alpha_before_nul\u{0}omega_after_nul_token"
        let expectedByteCount = textWithNul.utf8.count

        let payload = MemoryIndexedSourcePayload(
            sourceType: .dictation,
            sourceID: UUID().uuidString.lowercased(),
            revisionHash: "rev-nul-test",
            sourceUpdatedAt: now,
            startedAt: now,
            endedAt: now,
            title: "Dictation (Notes)",
            appName: "Notes",
            extractionStatus: "deterministic",
            extractorVersion: MemorySchemaConstants.extractorVersion,
            chunks: [
                MemoryIndexedChunk(
                    fieldVariant: MemoryFieldVariant.dictationText,
                    chunkIndex: 0,
                    byteStart: 0,
                    byteEnd: expectedByteCount,
                    speakerKey: "you",
                    speakerLabel: "You",
                    timestampSec: nil,
                    text: textWithNul
                )
            ],
            mentions: [],
            claims: []
        )

        _ = try await store.upsertSource(payload)
        try await store.verifyFTS5Integrity()

        let query = MemoryQueryService(paths: paths, clock: { now })
        let hit = try XCTUnwrap(query.search(.init(query: "alpha_before_nul")).hits.first)
        XCTAssertEqual(hit.quote, textWithNul)
        XCTAssertTrue(hit.quote.contains("omega_after_nul_token"))
        XCTAssertEqual(hit.citation.byteEnd, expectedByteCount)

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    func testEqualBM25TieBreakingSurfacesNewestResultBeyondSmallWindow() async throws {
        let paths = MemoryStoragePaths.resolve(
            forStoreURL: tempRoot.appendingPathComponent("TieBreak.store"),
            directoryOverride: tempRoot.appendingPathComponent("TieBreakMem", isDirectory: true)
        )
        let store = MemoryStore(paths: paths)
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)

        var payloads: [MemoryIndexedSourcePayload] = []
        var newestID = ""
        for i in 0..<250 {
            let id = UUID().uuidString.lowercased()
            let timestamp = baseDate.addingTimeInterval(Double(i * 3600))
            if i == 249 { newestID = id }
            let text = "Identical lexical tiebreak_quartz_token sentence."
            payloads.append(MemoryIndexedSourcePayload(
                sourceType: .dictation,
                sourceID: id,
                revisionHash: "rev-\(i)",
                sourceUpdatedAt: timestamp,
                startedAt: timestamp,
                endedAt: timestamp,
                title: "Dictation",
                appName: "Notes",
                extractionStatus: "deterministic",
                extractorVersion: MemorySchemaConstants.extractorVersion,
                chunks: [
                    MemoryIndexedChunk(
                        fieldVariant: MemoryFieldVariant.dictationText,
                        chunkIndex: 0,
                        byteStart: 0,
                        byteEnd: text.utf8.count,
                        speakerKey: "you",
                        speakerLabel: "You",
                        timestampSec: nil,
                        text: text
                    )
                ],
                mentions: [],
                claims: []
            ))
        }
        try await store.rebuild(with: payloads, now: baseDate.addingTimeInterval(250 * 3600))

        let query = MemoryQueryService(paths: paths, clock: { baseDate.addingTimeInterval(250 * 3600) })
        let resp = query.search(.init(query: "tiebreak_quartz_token", limit: 5))
        XCTAssertEqual(resp.status, .ready)
        XCTAssertEqual(resp.hits.count, 5)
        XCTAssertEqual(resp.hits.first?.sourceID, newestID, "Newest equal-BM25 match must rank #1 and not be dropped by SQL window")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }
}
