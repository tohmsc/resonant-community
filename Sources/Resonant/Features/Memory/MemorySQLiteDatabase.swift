import Darwin
import Foundation
import SQLite3

/// Low-level SQLite3 + FTS5 wrapper for Unified Memory (`memory.sqlite`).
/// Never uses `immutable=1` for readers so WAL snapshots stay live across processes.
final class MemorySQLiteDatabase: @unchecked Sendable {

    enum OpenMode: Sendable {
        case readWrite
        case readOnly
    }

    enum BindValue: Sendable {
        case null
        case int(Int64)
        case double(Double)
        case text(String)
    }

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let maxCachedStatements = 64

    let databaseURL: URL
    let mode: OpenMode
    private var db: OpaquePointer?
    private let statementCacheLock = NSLock()
    private var statementCache: [String: OpaquePointer] = [:]

    init(
        url: URL,
        mode: OpenMode,
        paths: MemoryStoragePaths? = nil,
        checkOutOfSpace: ((URL) -> Bool) = { DataStore.volumeIsOutOfSpace(for: $0) },
        onSchemaMigrationInTransaction: ((MemorySQLiteDatabase) throws -> Void)? = nil
    ) throws {
        self.databaseURL = url
        self.mode = mode

        switch mode {
        case .readWrite:
            if checkOutOfSpace(url) {
                throw MemoryDatabaseError.outOfSpace
            }
            if let paths {
                try paths.ensureWorkspaceDirectory()
            } else {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            var handle: OpaquePointer?
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
            let rc = sqlite3_open_v2(url.path, &handle, flags, nil)
            guard rc == SQLITE_OK, let handle else {
                let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
                if let handle { sqlite3_close_v2(handle) }
                throw Self.classifyError(code: rc, message: msg, url: url, checkOutOfSpace: checkOutOfSpace)
            }
            self.db = handle

            do {
                try execute("PRAGMA busy_timeout = 5000;")
                try execute("PRAGMA foreign_keys = ON;")
                try execute("PRAGMA journal_mode = WAL;")
                try execute("PRAGMA synchronous = NORMAL;")
                try execute("PRAGMA temp_store = MEMORY;")
                try execute("PRAGMA cache_size = -16384;")
                try execute("PRAGMA mmap_size = 134217728;")
                try execute("PRAGMA journal_size_limit = 67108864;")
                try validateExistingSchemaVersion()
                try ensureSchemaAndVerifyFTS5(onMigrationInTransaction: onSchemaMigrationInTransaction)
                if let paths {
                    paths.applySecurityToFamily()
                }
            } catch {
                close()
                throw error
            }

        case .readOnly:
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw MemoryDatabaseError.databaseNotFound
            }
            var handle: OpaquePointer?
            // Explicitly NOT using SQLITE_OPEN_URI / immutable=1 so WAL commits from
            // the GUI writer are immediately visible to long-lived --mcp readers.
            let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
            let rc = sqlite3_open_v2(url.path, &handle, flags, nil)
            guard rc == SQLITE_OK, let handle else {
                let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
                if let handle { sqlite3_close_v2(handle) }
                throw Self.classifyError(code: rc, message: msg, url: url, checkOutOfSpace: checkOutOfSpace)
            }
            self.db = handle

            do {
                try execute("PRAGMA busy_timeout = 5000;")
                try execute("PRAGMA query_only = ON;")
                try execute("PRAGMA temp_store = MEMORY;")
                try execute("PRAGMA cache_size = -16384;")
                try execute("PRAGMA mmap_size = 134217728;")
                try validateExistingSchemaVersion()
            } catch {
                close()
                throw error
            }
        }
    }

    deinit {
        close()
    }

    func close() {
        statementCacheLock.lock()
        let cachedStatements = Array(statementCache.values)
        statementCache.removeAll()
        statementCacheLock.unlock()

        for stmt in cachedStatements {
            sqlite3_finalize(stmt)
        }

        guard let handle = db else { return }
        sqlite3_close_v2(handle)
        db = nil
    }

    // MARK: - Transactions & Execution

    func execute(_ sql: String) throws {
        guard let db else {
            throw MemoryDatabaseError.sqliteError(code: SQLITE_MISUSE, message: "Database is closed")
        }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let errMsg { sqlite3_free(errMsg) }
            throw Self.classifyError(code: rc, message: msg, url: databaseURL)
        }
    }

    func execute(_ sql: String, bindings: [BindValue]) throws {
        let stmt = try checkoutStatement(sql)
        defer { returnStatement(stmt, for: sql) }
        try bind(bindings, to: stmt)
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE && rc != SQLITE_ROW {
            throw currentError(code: rc)
        }
    }

    func query<T>(
        _ sql: String,
        bindings: [BindValue] = [],
        mapRow: (OpaquePointer) throws -> T
    ) throws -> [T] {
        let stmt = try checkoutStatement(sql)
        defer { returnStatement(stmt, for: sql) }
        try bind(bindings, to: stmt)

        var rows: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                rows.append(try mapRow(stmt))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw currentError(code: rc)
            }
        }
        return rows
    }

    func querySingle<T>(
        _ sql: String,
        bindings: [BindValue] = [],
        mapRow: (OpaquePointer) throws -> T
    ) throws -> T? {
        try query(sql, bindings: bindings, mapRow: mapRow).first
    }

    func inWriteTransaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE;")
        do {
            let result = try body()
            try execute("COMMIT;")
            return result
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    func inReadTransaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN DEFERRED;")
        do {
            let result = try body()
            try execute("COMMIT;")
            return result
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    /// Writer-owned WAL checkpoint.
    @discardableResult
    func walCheckpointTruncate() throws -> (logFrames: Int32, checkpointedFrames: Int32) {
        guard let db else {
            throw MemoryDatabaseError.sqliteError(code: SQLITE_MISUSE, message: "Database is closed")
        }
        var logFrames: Int32 = 0
        var checkpointedFrames: Int32 = 0
        let rc = sqlite3_wal_checkpoint_v2(
            db,
            nil,
            SQLITE_CHECKPOINT_TRUNCATE,
            &logFrames,
            &checkpointedFrames
        )
        if rc != SQLITE_OK {
            throw currentError(code: rc)
        }
        return (logFrames, checkpointedFrames)
    }

    /// Runs FTS5's external-content integrity check (`rank = 1`) verifying FTS5 entries
    /// directly against the external `chunks` content table.
    func verifyFTS5Integrity() throws {
        try execute("INSERT INTO chunks_fts(chunks_fts, rank) VALUES('integrity-check', 1);")
    }

    /// Runs `PRAGMA quick_check` to surface page-level corruption.
    func quickCheck() throws {
        let rows = try query("PRAGMA quick_check;") { stmt in
            Self.columnText(stmt, 0) ?? ""
        }
        guard rows == ["ok"] else {
            throw MemoryDatabaseError.corrupt(
                code: SQLITE_CORRUPT,
                message: "PRAGMA quick_check failed: \(rows.joined(separator: "; "))"
            )
        }
    }

    // MARK: - Meta helpers

    func readMetaValue(forKey key: String) throws -> String? {
        try querySingle("SELECT value FROM meta WHERE key = ?;", bindings: [.text(key)]) { stmt in
            Self.columnText(stmt, 0) ?? ""
        }
    }

    func readAllMeta() throws -> [String: String] {
        let pairs = try query("SELECT key, value FROM meta;") { stmt in
            (Self.columnText(stmt, 0) ?? "", Self.columnText(stmt, 1) ?? "")
        }
        return Dictionary(uniqueKeysWithValues: pairs)
    }

    func writeMetaValue(_ value: String, forKey key: String) throws {
        try execute(
            "INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
            bindings: [.text(key), .text(value)]
        )
    }

    /// Returns `true` if ANY indexed row in `sources` was projected by an extractor version
    /// older than `requiredVersion`. Readers and writers use this to keep the index fenced
    /// `.stale` until every legacy source has been re-projected or pruned.
    func hasLegacyExtractorSources(
        requiredVersion: Int = MemorySchemaConstants.extractorVersion
    ) throws -> Bool {
        let exists = try querySingle(
            "SELECT EXISTS(SELECT 1 FROM sources WHERE extractor_version < ?);",
            bindings: [.int(Int64(requiredVersion))]
        ) { stmt in
            (Self.columnInt64(stmt, 0) ?? 0) != 0
        }
        return exists ?? false
    }

    /// Returns `true` if `sources` contains at least one indexed source row.
    func hasAnySources() throws -> Bool {
        let exists = try querySingle(
            "SELECT EXISTS(SELECT 1 FROM sources);"
        ) { stmt in
            (Self.columnInt64(stmt, 0) ?? 0) != 0
        }
        return exists ?? false
    }

    /// Returns the lowest `extractor_version` stored among legacy rows in `sources`
    /// (clamped strictly below `requiredVersion`).
    func minimumLegacyExtractorVersion(
        requiredVersion: Int = MemorySchemaConstants.extractorVersion
    ) throws -> Int {
        let minVersion = try querySingle(
            "SELECT MIN(extractor_version) FROM sources WHERE extractor_version < ?;",
            bindings: [.int(Int64(requiredVersion))]
        ) { stmt in
            Int(Self.columnInt64(stmt, 0) ?? 0)
        } ?? 0
        return min(minVersion, requiredVersion - 1)
    }

    // MARK: - Schema & FTS5 Verification

    private func validateExistingSchemaVersion() throws {
        let hasMetaTable = try querySingle(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'meta';"
        ) { stmt in
            Self.columnText(stmt, 0)
        } != nil

        guard hasMetaTable else { return }

        if let rawVersion = try readMetaValue(forKey: "schema_version"),
           let parsedVersion = Int(rawVersion),
           parsedVersion > MemorySchemaConstants.schemaVersion {
            throw MemoryDatabaseError.newerSchema(
                found: parsedVersion,
                supported: MemorySchemaConstants.schemaVersion
            )
        }
    }

    private func ensureSchemaAndVerifyFTS5(
        onMigrationInTransaction: ((MemorySQLiteDatabase) throws -> Void)? = nil
    ) throws {
        try inWriteTransaction {
            try execute("""
            CREATE TABLE IF NOT EXISTS meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS sources (
                source_type TEXT NOT NULL,
                source_id TEXT NOT NULL,
                revision_hash TEXT NOT NULL,
                source_updated_at REAL NOT NULL,
                started_at REAL,
                ended_at REAL,
                title TEXT NOT NULL,
                app_name TEXT,
                extraction_status TEXT NOT NULL,
                extractor_version INT NOT NULL,
                PRIMARY KEY(source_type, source_id)
            );

            CREATE INDEX IF NOT EXISTS idx_sources_extractor_version ON sources(extractor_version);

            CREATE TABLE IF NOT EXISTS chunks (
                chunk_id INTEGER PRIMARY KEY,
                source_type TEXT NOT NULL,
                source_id TEXT NOT NULL,
                revision_hash TEXT NOT NULL,
                field_variant TEXT NOT NULL,
                chunk_index INT NOT NULL,
                byte_start INT NOT NULL,
                byte_end INT NOT NULL,
                speaker_key TEXT,
                speaker_label TEXT,
                timestamp_sec REAL,
                text TEXT NOT NULL,
                UNIQUE(source_type, source_id, revision_hash, field_variant, chunk_index),
                FOREIGN KEY(source_type, source_id) REFERENCES sources(source_type, source_id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_chunks_source ON chunks(source_type, source_id);

            CREATE TABLE IF NOT EXISTS source_mentions (
                mention_id INTEGER PRIMARY KEY,
                source_type TEXT NOT NULL,
                source_id TEXT NOT NULL,
                revision_hash TEXT NOT NULL,
                entity_kind TEXT NOT NULL,
                raw_key TEXT NOT NULL,
                key_origin TEXT NOT NULL,
                display_name TEXT NOT NULL,
                email TEXT,
                domain TEXT,
                role TEXT NOT NULL,
                byte_start INT,
                byte_end INT,
                timestamp_sec REAL,
                resolved_entity_id TEXT,
                FOREIGN KEY(source_type, source_id) REFERENCES sources(source_type, source_id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_source_mentions_source ON source_mentions(source_type, source_id);
            CREATE INDEX IF NOT EXISTS idx_source_mentions_raw_key ON source_mentions(raw_key);

            CREATE TABLE IF NOT EXISTS claim_observations (
                obs_id INTEGER PRIMARY KEY,
                source_type TEXT NOT NULL,
                source_id TEXT NOT NULL,
                revision_hash TEXT NOT NULL,
                stable_item_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                origin TEXT NOT NULL,
                text TEXT NOT NULL,
                owner_raw_key TEXT,
                owner_role TEXT NOT NULL,
                counterparty_raw_key TEXT,
                topic_raw_key TEXT,
                due_text TEXT,
                due_at REAL,
                explicit_completed INT NOT NULL,
                field_variant TEXT NOT NULL,
                byte_start INT NOT NULL,
                byte_end INT NOT NULL,
                speaker_key TEXT,
                timestamp_sec REAL,
                quote TEXT NOT NULL,
                confidence REAL NOT NULL,
                observed_at REAL NOT NULL,
                owner_entity_id TEXT,
                FOREIGN KEY(source_type, source_id) REFERENCES sources(source_type, source_id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_claim_observations_source ON claim_observations(source_type, source_id);
            CREATE INDEX IF NOT EXISTS idx_claim_observations_kind_status_observed
                ON claim_observations(kind, explicit_completed, observed_at DESC);
            CREATE INDEX IF NOT EXISTS idx_claim_observations_owner ON claim_observations(owner_raw_key);

            CREATE TABLE IF NOT EXISTS resolved_entities (
                entity_id TEXT PRIMARY KEY,
                entity_kind TEXT NOT NULL,
                canonical_key TEXT NOT NULL,
                display_name TEXT NOT NULL,
                email TEXT,
                domain TEXT,
                primary_key_origin TEXT NOT NULL,
                roles_json TEXT NOT NULL,
                mention_count INT NOT NULL,
                source_count INT NOT NULL,
                last_seen_at REAL
            );

            CREATE INDEX IF NOT EXISTS idx_resolved_entities_kind_canonical
                ON resolved_entities(entity_kind, canonical_key);
            CREATE INDEX IF NOT EXISTS idx_resolved_entities_email
                ON resolved_entities(email);
            CREATE INDEX IF NOT EXISTS idx_resolved_entities_domain
                ON resolved_entities(domain);

            CREATE TABLE IF NOT EXISTS resolved_aliases (
                alias_id INTEGER PRIMARY KEY,
                entity_id TEXT NOT NULL,
                entity_kind TEXT NOT NULL,
                raw_key TEXT NOT NULL,
                alias_text TEXT NOT NULL,
                alias_normalized TEXT NOT NULL,
                key_origin TEXT NOT NULL,
                email TEXT,
                domain TEXT,
                mention_count INT NOT NULL,
                source_count INT NOT NULL,
                last_seen_at REAL,
                FOREIGN KEY(entity_id) REFERENCES resolved_entities(entity_id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_resolved_aliases_entity_id
                ON resolved_aliases(entity_id);
            CREATE INDEX IF NOT EXISTS idx_resolved_aliases_normalized
                ON resolved_aliases(alias_normalized);
            CREATE INDEX IF NOT EXISTS idx_resolved_aliases_raw_key
                ON resolved_aliases(raw_key);
            """)

            // Seamless v1 -> v2 column migrations when opening an existing Slice 1A database.
            if try !tableHasColumn("source_mentions", column: "resolved_entity_id") {
                try execute("ALTER TABLE source_mentions ADD COLUMN resolved_entity_id TEXT;")
            }
            if try !tableHasColumn("claim_observations", column: "owner_entity_id") {
                try execute("ALTER TABLE claim_observations ADD COLUMN owner_entity_id TEXT;")
            }
            try execute("""
            CREATE INDEX IF NOT EXISTS idx_source_mentions_resolved_entity
                ON source_mentions(resolved_entity_id);
            CREATE INDEX IF NOT EXISTS idx_source_mentions_resolved_entity_source
                ON source_mentions(resolved_entity_id, source_type, source_id);
            CREATE INDEX IF NOT EXISTS idx_claim_observations_owner_entity
                ON claim_observations(owner_entity_id);
            CREATE INDEX IF NOT EXISTS idx_claim_observations_owner_entity_source
                ON claim_observations(owner_entity_id, source_type, source_id);
            """)

            do {
                try execute("""
                CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
                    text,
                    speaker_label,
                    content='chunks',
                    content_rowid='chunk_id',
                    tokenize='porter unicode61'
                );

                CREATE TRIGGER IF NOT EXISTS chunks_ai AFTER INSERT ON chunks BEGIN
                    INSERT INTO chunks_fts(rowid, text, speaker_label)
                    VALUES (new.chunk_id, new.text, COALESCE(new.speaker_label, ''));
                END;

                CREATE TRIGGER IF NOT EXISTS chunks_ad AFTER DELETE ON chunks BEGIN
                    INSERT INTO chunks_fts(chunks_fts, rowid, text, speaker_label)
                    VALUES ('delete', old.chunk_id, old.text, COALESCE(old.speaker_label, ''));
                END;

                CREATE TRIGGER IF NOT EXISTS chunks_au AFTER UPDATE ON chunks BEGIN
                    INSERT INTO chunks_fts(chunks_fts, rowid, text, speaker_label)
                    VALUES ('delete', old.chunk_id, old.text, COALESCE(old.speaker_label, ''));
                    INSERT INTO chunks_fts(rowid, text, speaker_label)
                    VALUES (new.chunk_id, new.text, COALESCE(new.speaker_label, ''));
                END;
                """)
            } catch {
                if case MemoryDatabaseError.sqliteError(_, let message) = error,
                   message.lowercased().contains("no such module: fts5") {
                    throw MemoryDatabaseError.fts5Unavailable(message: message)
                }
                throw error
            }

            let existingSchemaVersion = try readMetaValue(forKey: "schema_version").flatMap(Int.init)
            let isUpgradingSchema = existingSchemaVersion != nil && existingSchemaVersion! < MemorySchemaConstants.schemaVersion

            // Verify FTS5 virtual table works on this SQLite build (at creation/upgrade or every 24h).
            let nowEpoch = Date().timeIntervalSince1970
            let lastFTSCheck = try readMetaValue(forKey: "last_fts5_check_at").flatMap(Double.init)
            let needsFTS5Check = existingSchemaVersion == nil
                || isUpgradingSchema
                || lastFTSCheck == nil
                || (nowEpoch - lastFTSCheck!) >= 86_400
            if needsFTS5Check {
                try verifyFTS5Integrity()
                try writeMetaValue("\(nowEpoch)", forKey: "last_fts5_check_at")
            }

            // Atomically backfill `resolved_entities` / `resolved_aliases` INSIDE this same
            // write transaction BEFORE committing `schema_version = 2` so no concurrent `--mcp`
            // reader can ever observe `schema_version = 2` with empty identity tables while `ready`.
            let hasResolvedEntities = (try querySingle("SELECT EXISTS(SELECT 1 FROM resolved_entities LIMIT 1);") {
                (Self.columnInt64($0, 0) ?? 0) != 0
            }) ?? false
            let hasMentions = (try querySingle("SELECT EXISTS(SELECT 1 FROM source_mentions LIMIT 1);") {
                (Self.columnInt64($0, 0) ?? 0) != 0
            }) ?? false
            let hasClaims = (try querySingle("SELECT EXISTS(SELECT 1 FROM claim_observations LIMIT 1);") {
                (Self.columnInt64($0, 0) ?? 0) != 0
            }) ?? false

            let hasLegacySources = try hasLegacyExtractorSources()

            if (isUpgradingSchema || !hasResolvedEntities) && (hasMentions || hasClaims) {
                if let onMigrationInTransaction {
                    try onMigrationInTransaction(self)
                } else {
                    try MemoryIdentityResolver.materializeUnlocked(
                        into: self,
                        voiceprints: [],
                        overrides: MemoryOverrides(),
                        selfEmail: nil
                    )
                }
            } else if (existingSchemaVersion == nil || isUpgradingSchema) && !hasMentions && !hasClaims && !hasLegacySources {
                // Brand-new or empty upgraded database has no pre-existing mentions/claims or legacy sources to resolve.
                try writeMetaValue("\(MemorySchemaConstants.identityResolverVersion)", forKey: "identity_resolver_version")
            }

            if existingSchemaVersion == nil || existingSchemaVersion! < MemorySchemaConstants.schemaVersion {
                try writeMetaValue("\(MemorySchemaConstants.schemaVersion)", forKey: "schema_version")
            }
            let existingExtractorVersion = try readMetaValue(forKey: "extractor_version").flatMap(Int.init)
            if hasLegacySources {
                // Keep `extractor_version` below current and fence `state = stale` until every
                // legacy-extractor source row has been re-projected or pruned.
                if existingExtractorVersion == nil || existingExtractorVersion! >= MemorySchemaConstants.extractorVersion {
                    let legacyVersion = try minimumLegacyExtractorVersion()
                    try writeMetaValue("\(legacyVersion)", forKey: "extractor_version")
                }
                let currentState = try readMetaValue(forKey: "state")
                if currentState == nil || currentState == MemoryIndexState.ready.rawValue {
                    try writeMetaValue(MemoryIndexState.stale.rawValue, forKey: "state")
                }
            } else if existingExtractorVersion == nil || existingExtractorVersion! < MemorySchemaConstants.extractorVersion {
                try writeMetaValue("\(MemorySchemaConstants.extractorVersion)", forKey: "extractor_version")
            }
            if try readMetaValue(forKey: "workspace_generation") == nil {
                try writeMetaValue("1", forKey: "workspace_generation")
            }
            if try readMetaValue(forKey: "state") == nil {
                try writeMetaValue(
                    hasLegacySources ? MemoryIndexState.stale.rawValue : MemoryIndexState.ready.rawValue,
                    forKey: "state"
                )
            }
        }
    }

    private func tableHasColumn(_ table: String, column: String) throws -> Bool {
        let names = try query("PRAGMA table_info(\(table));") { stmt in
            Self.columnText(stmt, 1) ?? ""
        }
        return names.contains(column)
    }

    // MARK: - Prepared Statement Helpers

    private func checkoutStatement(_ sql: String) throws -> OpaquePointer {
        statementCacheLock.lock()
        let cached = statementCache.removeValue(forKey: sql)
        statementCacheLock.unlock()

        if let cached {
            sqlite3_reset(cached)
            sqlite3_clear_bindings(cached)
            return cached
        }
        return try prepare(sql)
    }

    private func returnStatement(_ stmt: OpaquePointer, for sql: String) {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        statementCacheLock.lock()
        let shouldCache = db != nil && statementCache[sql] == nil && statementCache.count < Self.maxCachedStatements
        if shouldCache {
            statementCache[sql] = stmt
        }
        statementCacheLock.unlock()
        if !shouldCache {
            sqlite3_finalize(stmt)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let db else {
            throw MemoryDatabaseError.sqliteError(code: SQLITE_MISUSE, message: "Database is closed")
        }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw currentError(code: rc)
        }
        return stmt
    }

    private func bind(_ values: [BindValue], to stmt: OpaquePointer) throws {
        for (index, value) in values.enumerated() {
            let paramIndex = Int32(index + 1)
            let rc: Int32
            switch value {
            case .null:
                rc = sqlite3_bind_null(stmt, paramIndex)
            case .int(let intVal):
                rc = sqlite3_bind_int64(stmt, paramIndex, intVal)
            case .double(let doubleVal):
                rc = sqlite3_bind_double(stmt, paramIndex, doubleVal)
            case .text(let stringVal):
                if stringVal.isEmpty {
                    rc = sqlite3_bind_text(stmt, paramIndex, "", 0, Self.sqliteTransient)
                } else {
                    var mutableString = stringVal
                    rc = mutableString.withUTF8 { utf8Buffer in
                        let ptr = UnsafeRawPointer(utf8Buffer.baseAddress)?.assumingMemoryBound(to: CChar.self)
                        return sqlite3_bind_text(stmt, paramIndex, ptr, Int32(utf8Buffer.count), Self.sqliteTransient)
                    }
                }
            }
            if rc != SQLITE_OK {
                throw currentError(code: rc)
            }
        }
    }

    private func currentError(code: Int32) -> MemoryDatabaseError {
        let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite error \(code)"
        return Self.classifyError(code: code, message: message, url: databaseURL)
    }

    static func classifyError(
        code: Int32,
        message: String,
        url: URL,
        checkOutOfSpace: ((URL) -> Bool) = { DataStore.volumeIsOutOfSpace(for: $0) }
    ) -> MemoryDatabaseError {
        let primaryCode = code & 0xFF
        let lowered = message.lowercased()

        if primaryCode == SQLITE_FULL || lowered.contains("database or disk is full") || checkOutOfSpace(url) {
            return .outOfSpace
        }
        if primaryCode == SQLITE_BUSY || primaryCode == SQLITE_LOCKED {
            return .busy(code: code, message: message)
        }
        if primaryCode == SQLITE_PERM || primaryCode == SQLITE_READONLY || primaryCode == SQLITE_AUTH {
            return .permissionDenied(message: message)
        }
        if primaryCode == SQLITE_CORRUPT
            || primaryCode == SQLITE_NOTADB
            || lowered.contains("database disk image is malformed")
            || lowered.contains("file is not a database")
            || lowered.contains("corrupt") {
            return .corrupt(code: code, message: message)
        }
        if primaryCode == SQLITE_CANTOPEN {
            if lowered.contains("permission") || errno == EACCES || errno == EPERM {
                return .permissionDenied(message: message)
            }
        }
        return .sqliteError(code: code, message: message)
    }

    // MARK: - Column Extractors

    static func columnText(_ stmt: OpaquePointer, _ col: Int32) -> String? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, col) else {
            return nil
        }
        let byteCount = Int(sqlite3_column_bytes(stmt, col))
        guard byteCount > 0 else { return "" }
        let buffer = UnsafeBufferPointer(start: ptr, count: byteCount)
        return String(decoding: buffer, as: UTF8.self)
    }

    static func columnInt64(_ stmt: OpaquePointer, _ col: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, col)
    }

    static func columnDouble(_ stmt: OpaquePointer, _ col: Int32) -> Double? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, col)
    }
}
