import Foundation

/// Dedicated writer actor owning all mutations, WAL checkpointing, corruption quarantine,
/// monotonic deletion barriers, and generation fencing for `memory.sqlite`. Never blocks `@MainActor`.
actor MemoryStore {

    struct IndexedSourceRevision: Sendable, Equatable {
        let revisionHash: String
        let extractorVersion: Int
    }

    struct SourceKey: Hashable, Sendable {
        let type: MemorySourceType
        let id: String

        init(type: MemorySourceType, id: String) {
            self.type = type
            self.id = id.lowercased()
        }
    }

    struct RebuildAdmission: Sendable, Equatable {
        let controlEpoch: UInt64
        let mutationSequence: UInt64
    }

    enum ExtractedClaimsCommitResult: Sendable, Equatable {
        case committed
        case fenced(MemoryExtractionFenceReason)
    }

    nonisolated let paths: MemoryStoragePaths
    nonisolated let overridesStore: MemoryOverridesStore
    private let fileManager: FileManager
    private let checkOutOfSpace: @Sendable (URL) -> Bool
    private let voiceprintVault: MeetingVoiceprintVault?
    private let selfEmailProvider: @Sendable () -> String?

    private var writerLock: MemoryWriterFileLock?
    private var database: MemorySQLiteDatabase?
    private var isSuspendedForWorkspaceClear = false
    private var ownsWorkspaceClearFence = false
    private var preClearControlReadResult: MemoryStoragePaths.ControlStateReadResult?
    private var preQuiesceVaultFingerprint: MeetingVoiceprintVault.VaultStateFingerprint?
    private var pendingIdentityRefreshAfterQuiesce = false
    private var controlEpoch: UInt64 = 0
    private var mutationSequence: UInt64 = 0
    private var sourceDeletionBarrier: [SourceKey: UInt64] = [:]
    private var sourceLastUpsertSequence: [SourceKey: UInt64] = [:]
    private var globalRetentionCutoffBarrier: (cutoffEpoch: Double, sequence: UInt64)?

    private(set) var lastQuarantinedBackupDirectory: URL?
    private(set) var needsRebuildAfterQuarantine = false
    private var beforeRefreshResolvedEntitiesForTesting: (@Sendable () throws -> Void)?

    func setBeforeRefreshResolvedEntitiesForTesting(_ hook: (@Sendable () throws -> Void)?) {
        beforeRefreshResolvedEntitiesForTesting = hook
    }

    init(
        paths: MemoryStoragePaths,
        fileManager: FileManager = .default,
        voiceprintVault: MeetingVoiceprintVault? = nil,
        selfEmailProvider: @escaping @Sendable () -> String? = { nil },
        checkOutOfSpace: @escaping @Sendable (URL) -> Bool = { DataStore.volumeIsOutOfSpace(for: $0) }
    ) {
        self.paths = paths
        self.overridesStore = MemoryOverridesStore(paths: paths, fileManager: fileManager)
        self.fileManager = fileManager
        self.voiceprintVault = voiceprintVault
        self.selfEmailProvider = selfEmailProvider
        self.checkOutOfSpace = checkOutOfSpace
    }

    // MARK: - Control State (Fail-Closed)

    func readControlStateChecked() -> MemoryStoragePaths.ControlStateReadResult {
        paths.readControlStateChecked(fileManager: fileManager)
    }

    /// Reads control state strictly:
    /// - `.valid(state)` returns the sidecar state.
    /// - `.missing` inspects an existing `memory.sqlite` `meta` table FIRST (preserving
    ///   `.paused`/`.stale`/`.unavailable` and `workspace_generation`, failing closed to
    ///   `.unavailable` if SQLite cannot be read) and only synthesizes fresh `.ready` when
    ///   no `memory.sqlite` exists yet on disk.
    /// - `.corrupt` fails closed with `.corruptControlState`.
    private func requireControlStateForMutation() throws -> MemoryControlState {
        switch paths.readControlStateChecked(fileManager: fileManager) {
        case .missing:
            return try controlStateFromExistingSQLiteIfPresentThrowingSchema() ?? MemoryControlState()
        case .valid(let state):
            return state
        case .corrupt(let message):
            throw MemoryDatabaseError.corruptControlState(message: message)
        }
    }

    /// Inspects `meta` inside an already-existing `memory.sqlite` when `memory_state.json`
    /// is missing on disk. Returns `nil` only when no `memory.sqlite` file exists yet.
    /// Propagates `.newerSchema` so callers surface forward-compatibility errors accurately;
    /// fails closed to `.unavailable` on any other unreadable DB or missing/invalid `meta.state`.
    private func controlStateFromExistingSQLiteIfPresentThrowingSchema() throws -> MemoryControlState? {
        guard fileManager.fileExists(atPath: paths.databaseURL.path) else {
            return nil
        }
        do {
            let meta: [String: String]
            let hasLegacySources: Bool
            let minLegacyVersion: Int?
            if let openDB = database {
                meta = try openDB.readAllMeta()
                hasLegacySources = try openDB.hasLegacyExtractorSources()
                minLegacyVersion = hasLegacySources ? try openDB.minimumLegacyExtractorVersion() : nil
            } else {
                let roDB = try MemorySQLiteDatabase(url: paths.databaseURL, mode: .readOnly, paths: paths)
                defer { roDB.close() }
                meta = try roDB.readAllMeta()
                hasLegacySources = try roDB.hasLegacyExtractorSources()
                minLegacyVersion = hasLegacySources ? try roDB.minimumLegacyExtractorVersion() : nil
            }
            guard let rawState = meta["state"],
                  let parsedState = MemoryIndexState(rawValue: rawState) else {
                return MemoryControlState(
                    workspaceGeneration: meta["workspace_generation"].flatMap(UInt64.init) ?? 1,
                    state: .unavailable,
                    schemaVersion: meta["schema_version"].flatMap(Int.init) ?? MemorySchemaConstants.schemaVersion,
                    extractorVersion: meta["extractor_version"].flatMap(Int.init) ?? MemorySchemaConstants.extractorVersion,
                    lastReconciledAt: nil,
                    lastReconciledInventoryStartedAt: nil,
                    updatedAt: Date()
                )
            }
            let generation = meta["workspace_generation"].flatMap(UInt64.init) ?? 1
            let schemaVer = meta["schema_version"].flatMap(Int.init) ?? MemorySchemaConstants.schemaVersion
            let rawExtractorVer = meta["extractor_version"].flatMap(Int.init) ?? MemorySchemaConstants.extractorVersion
            let effectiveState: MemoryIndexState = (hasLegacySources && parsedState == .ready) ? .stale : parsedState
            let effectiveExtractorVer: Int = {
                guard hasLegacySources else { return rawExtractorVer }
                if rawExtractorVer < MemorySchemaConstants.extractorVersion {
                    return rawExtractorVer
                }
                return minLegacyVersion ?? (MemorySchemaConstants.extractorVersion - 1)
            }()
            let lastReconciled = meta["last_reconciled_at"].flatMap(Self.parseISOString)
            return MemoryControlState(
                workspaceGeneration: generation,
                state: effectiveState,
                schemaVersion: schemaVer,
                extractorVersion: effectiveExtractorVer,
                lastReconciledAt: lastReconciled,
                lastReconciledInventoryStartedAt: nil,
                updatedAt: Date()
            )
        } catch let error as MemoryDatabaseError {
            if case .newerSchema = error {
                throw error
            }
            return MemoryControlState(
                workspaceGeneration: 1,
                state: .unavailable,
                schemaVersion: MemorySchemaConstants.schemaVersion,
                extractorVersion: MemorySchemaConstants.extractorVersion,
                lastReconciledAt: nil,
                lastReconciledInventoryStartedAt: nil,
                updatedAt: Date()
            )
        } catch {
            return MemoryControlState(
                workspaceGeneration: 1,
                state: .unavailable,
                schemaVersion: MemorySchemaConstants.schemaVersion,
                extractorVersion: MemorySchemaConstants.extractorVersion,
                lastReconciledAt: nil,
                lastReconciledInventoryStartedAt: nil,
                updatedAt: Date()
            )
        }
    }

    private func controlStateFromExistingSQLiteIfPresent() -> MemoryControlState? {
        do {
            return try controlStateFromExistingSQLiteIfPresentThrowingSchema()
        } catch {
            return MemoryControlState(
                workspaceGeneration: 1,
                state: .unavailable,
                schemaVersion: MemorySchemaConstants.schemaVersion,
                extractorVersion: MemorySchemaConstants.extractorVersion,
                lastReconciledAt: nil,
                lastReconciledInventoryStartedAt: nil,
                updatedAt: Date()
            )
        }
    }

    private static func parseISOString(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }

    func controlState() throws -> MemoryControlState {
        try requireControlStateForMutation()
    }

    /// Returns `true` if background reconciliation is blocked (paused, clearing, rebuilding,
    /// unavailable, or unreadable/corrupt control state). Note: `.stale` is intentionally
    /// allowed to run a full checked reconciliation so a clean pass can recover `.stale` -> `.ready`.
    func isPausedOrUnreadable() -> Bool {
        let effectiveState: MemoryIndexState
        switch paths.readControlStateChecked(fileManager: fileManager) {
        case .missing:
            guard let sqliteControl = controlStateFromExistingSQLiteIfPresent() else {
                return false
            }
            effectiveState = sqliteControl.state
        case .valid(let state):
            effectiveState = state.state
        case .corrupt:
            return true
        }
        switch effectiveState {
        case .ready, .stale:
            return false
        case .paused, .clearing, .rebuilding, .unavailable:
            return true
        }
    }

    func isPaused() -> Bool {
        switch paths.readControlStateChecked(fileManager: fileManager) {
        case .valid(let state):
            return state.state == .paused
        case .missing:
            return controlStateFromExistingSQLiteIfPresent()?.state == .paused
        case .corrupt:
            return false
        }
    }

    func isSuspended() -> Bool {
        isSuspendedForWorkspaceClear
    }

    func currentMutationSequence() -> UInt64 {
        mutationSequence
    }

    func currentControlEpoch() -> UInt64 {
        controlEpoch
    }

    // MARK: - Open & Corruption Recovery

    /// Ensures the writer lock is held and `memory.sqlite` is open and healthy.
    /// Quarantines the DB family ONLY on confirmed corruption (`SQLITE_CORRUPT` / `SQLITE_NOTADB`),
    /// never on busy, disk-full, permissions, newer-schema, or corrupt control-state errors.
    func openForWritesIfAllowed(allowWhenPaused: Bool = false) throws {
        guard !isSuspendedForWorkspaceClear else { return }
        let currentControl = try requireControlStateForMutation()
        if currentControl.state == .paused && !allowWhenPaused {
            return
        }
        if currentControl.state == .clearing || currentControl.state == .unavailable {
            return
        }
        try ensureWriterLock()
        if database != nil {
            return
        }

        do {
            let voiceprints = voiceprintVault?.loadAllVoiceprints() ?? []
            let overrides = overridesStore.load()
            let selfEmail = selfEmailProvider()
            let db = try MemorySQLiteDatabase(
                url: paths.databaseURL,
                mode: .readWrite,
                paths: paths,
                checkOutOfSpace: checkOutOfSpace,
                onSchemaMigrationInTransaction: { migratedDB in
                    try MemoryIdentityResolver.materializeUnlocked(
                        into: migratedDB,
                        voiceprints: voiceprints,
                        overrides: overrides,
                        selfEmail: selfEmail
                    )
                }
            )
            do {
                try db.quickCheck()
            } catch {
                db.close()
                throw error
            }
            self.database = db
            _ = try syncControlStateIntoDatabase(db, control: currentControl)
        } catch let error as MemoryDatabaseError {
            guard case .corrupt = error else {
                // Do not hold the writer flock if opening failed before a DB handle existed.
                writerLock?.unlock()
                writerLock = nil
                throw error
            }
            try quarantineCorruptDatabaseAndReopen(previousControl: currentControl)
        } catch {
            writerLock?.unlock()
            writerLock = nil
            throw error
        }
    }

    private func quarantineCorruptDatabaseAndReopen(previousControl: MemoryControlState) throws {
        database?.close()
        database = nil

        let timestamp = Int(Date().timeIntervalSince1970)
        let backupDir = paths.quarantineDirectoryURL
            .appendingPathComponent("corrupt-\(timestamp)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try paths.ensureSecureDirectory(paths.quarantineDirectoryURL, fileManager: fileManager)
        try paths.ensureSecureDirectory(backupDir, fileManager: fileManager)

        var movedAny = false
        for sourceURL in paths.databaseFamilyURLs {
            guard fileManager.fileExists(atPath: sourceURL.path) else { continue }
            let destination = backupDir.appendingPathComponent(sourceURL.lastPathComponent)
            try fileManager.moveItem(at: sourceURL, to: destination)
            paths.applyFileSecurity(to: destination, fileManager: fileManager)
            movedAny = true
        }
        if movedAny {
            lastQuarantinedBackupDirectory = backupDir
        } else {
            try? fileManager.removeItem(at: backupDir)
        }

        var nextControl = previousControl
        nextControl.workspaceGeneration &+= 1
        nextControl.state = .ready
        nextControl.schemaVersion = MemorySchemaConstants.schemaVersion
        nextControl.extractorVersion = MemorySchemaConstants.extractorVersion
        nextControl.lastReconciledAt = nil
        nextControl.updatedAt = Date()

        let freshDB = try MemorySQLiteDatabase(
            url: paths.databaseURL,
            mode: .readWrite,
            paths: paths,
            checkOutOfSpace: checkOutOfSpace
        )
        try syncControlStateIntoDatabase(freshDB, control: nextControl)
        try paths.writeControlState(nextControl, fileManager: fileManager)
        self.database = freshDB
        self.needsRebuildAfterQuarantine = true
        paths.applySecurityToFamily(fileManager: fileManager)
    }

    // MARK: - Indexed Inventory Inspection

    func indexedRevisions() throws -> [MemorySourceType: [String: IndexedSourceRevision]] {
        try openForWritesIfAllowed()
        guard let db = database else { return [:] }
        var result: [MemorySourceType: [String: IndexedSourceRevision]] = [
            .meeting: [:],
            .dictation: [:],
            .memo: [:],
        ]
        let rows = try db.query(
            "SELECT source_type, source_id, revision_hash, extractor_version FROM sources;"
        ) { stmt -> (String, String, String, Int) in
            let type = MemorySQLiteDatabase.columnText(stmt, 0) ?? ""
            let id = MemorySQLiteDatabase.columnText(stmt, 1) ?? ""
            let hash = MemorySQLiteDatabase.columnText(stmt, 2) ?? ""
            let version = Int(MemorySQLiteDatabase.columnInt64(stmt, 3) ?? 0)
            return (type, id, hash, version)
        }
        for (rawType, sourceID, hash, version) in rows {
            guard let sourceType = MemorySourceType(rawValue: rawType) else { continue }
            result[sourceType, default: [:]][sourceID] = IndexedSourceRevision(
                revisionHash: hash,
                extractorVersion: version
            )
        }
        return result
    }

    // MARK: - Incremental Mutations (Tombstone-Fenced)

    enum UpsertSourceResult: Sendable, Equatable {
        case insertedOrUpdated
        case unchanged
        case rejected
    }

    enum LiveSourceGateStatus: Sendable, Equatable {
        case valid
        case suspendedForWorkspaceClear
        case storeNotReady
        case workspaceGenerationMismatch
        case sourceMissing
        case revisionMismatch
    }

    @discardableResult
    func upsertSource(
        _ payload: MemoryIndexedSourcePayload,
        capturedAtSequence: UInt64? = nil,
        capturedAt: Date? = nil,
        allowDuringRebuild: Bool = false
    ) throws -> UpsertSourceResult {
        guard !isSuspendedForWorkspaceClear else { return .rejected }
        let currentControl = try requireControlStateForMutation()
        if currentControl.state == .paused || currentControl.state == .clearing || currentControl.state == .unavailable {
            return .rejected
        }
        if currentControl.state == .rebuilding && !allowDuringRebuild {
            return .rejected
        }
        if isPayloadFencedByDeletionBarrier(payload, capturedAtSequence: capturedAtSequence)
            || isPayloadSupersededByNewerUpsert(payload, capturedAtSequence: capturedAtSequence) {
            return .rejected
        }
        try openForWritesIfAllowed(allowWhenPaused: false)
        guard let db = database else { return .rejected }

        let voiceprints = voiceprintVault?.loadAllVoiceprints() ?? []
        let overrides = overridesStore.load()
        let selfEmail = selfEmailProvider()

        let (didMutate, legacyExtractorVersion) = try db.inWriteTransaction { () -> (Bool, Int?) in
            let outcome = try Self.upsertSourceUnlocked(payload, into: db)
            if outcome.mutated && outcome.identityAffected {
                try MemoryIdentityResolver.materializeUnlocked(
                    into: db,
                    voiceprints: voiceprints,
                    overrides: overrides,
                    selfEmail: selfEmail
                )
            }
            let legacyVer = try Self.fenceLegacyExtractorStateIfNeededUnlocked(into: db)
            return (outcome.mutated, legacyVer)
        }
        if let legacyExtractorVersion {
            try fenceSidecarAsStaleForLegacySourcesIfNeeded(
                currentControl: currentControl,
                legacyExtractorVersion: legacyExtractorVersion
            )
        }
        mutationSequence &+= 1
        sourceLastUpsertSequence[SourceKey(type: payload.sourceType, id: payload.sourceID)] = mutationSequence
        paths.removeSourceFromExternalInvalidation(
            sourceType: payload.sourceType,
            sourceID: payload.sourceID,
            capturedAt: capturedAt,
            fileManager: fileManager
        )
        paths.applySecurityToFamily(fileManager: fileManager)
        return didMutate ? .insertedOrUpdated : .unchanged
    }

    /// Verifies that the store is `.ready` at `expectedWorkspaceGeneration` AND that
    /// `(sourceType, sourceID)` currently exists in `sources` with exact
    /// `revision_hash == expectedRevisionHash`.
    /// Called before provider admission, before every chunk/HTTP dispatch, and before every retry
    /// so a deleted, refined, or fenced source is NEVER disclosed to a provider.
    func verifyLiveSourceState(
        sourceType: MemorySourceType,
        sourceID: String,
        expectedRevisionHash: String,
        expectedWorkspaceGeneration: UInt64
    ) -> LiveSourceGateStatus {
        guard !isSuspendedForWorkspaceClear else {
            return .suspendedForWorkspaceClear
        }
        guard !isPausedOrUnreadable() else {
            return .storeNotReady
        }
        guard let control = try? controlState() else {
            return .storeNotReady
        }
        guard control.workspaceGeneration == expectedWorkspaceGeneration else {
            return .workspaceGenerationMismatch
        }
        guard control.state == .ready else {
            return .storeNotReady
        }
        guard fileManager.fileExists(atPath: paths.databaseURL.path) else {
            return .sourceMissing
        }
        switch paths.readInvalidationMarkerLocked(fileManager: fileManager) {
        case .missing:
            break
        case .corrupt, .unavailable:
            return .storeNotReady
        case .valid(let marker):
            let freshnessAnchor = control.lastReconciledInventoryStartedAt ?? control.lastReconciledAt
            if freshnessAnchor == nil || marker.invalidatedAt >= freshnessAnchor! {
                return .storeNotReady
            }
        }
        if database == nil {
            try? openForWritesIfAllowed(allowWhenPaused: false)
        }
        guard let db = database else {
            return .storeNotReady
        }
        let normalizedID = sourceID.lowercased()
        let storedRev: String?
        do {
            storedRev = try db.querySingle(
                "SELECT revision_hash FROM sources WHERE source_type = ? AND source_id = ?;",
                bindings: [.text(sourceType.rawValue), .text(normalizedID)]
            ) { stmt in
                MemorySQLiteDatabase.columnText(stmt, 0) ?? ""
            }
        } catch {
            return .storeNotReady
        }
        guard let storedRev else {
            return .sourceMissing
        }
        guard storedRev == expectedRevisionHash else {
            return .revisionMismatch
        }
        return .valid
    }

    /// Returns the stored `extraction_status` for `(sourceType, sourceID)` if currently indexed.
    func sourceExtractionStatus(type: MemorySourceType, id: String) -> String? {
        guard let db = database else { return nil }
        return try? db.querySingle(
            "SELECT extraction_status FROM sources WHERE source_type = ? AND source_id = ?;",
            bindings: [.text(type.rawValue), .text(id.lowercased())]
        ) { stmt in
            MemorySQLiteDatabase.columnText(stmt, 0) ?? ""
        }
    }

    func upsertSourcesBatch(
        _ payloads: [MemoryIndexedSourcePayload],
        capturedAtSequence: UInt64? = nil,
        capturedAt: Date? = nil,
        allowDuringRebuild: Bool = false,
        deferIdentityMaterialization: Bool = false
    ) throws -> Int {
        guard !isSuspendedForWorkspaceClear else { return 0 }
        let currentControl = try requireControlStateForMutation()
        if currentControl.state == .paused || currentControl.state == .clearing || currentControl.state == .unavailable {
            return 0
        }
        if currentControl.state == .rebuilding && !allowDuringRebuild {
            return 0
        }
        let eligible = payloads.filter {
            !isPayloadFencedByDeletionBarrier($0, capturedAtSequence: capturedAtSequence)
                && !isPayloadSupersededByNewerUpsert($0, capturedAtSequence: capturedAtSequence)
        }
        guard !eligible.isEmpty else { return 0 }

        try openForWritesIfAllowed(allowWhenPaused: false)
        guard let db = database else { return 0 }

        let voiceprints = voiceprintVault?.loadAllVoiceprints() ?? []
        let overrides = overridesStore.load()
        let selfEmail = selfEmailProvider()

        let (count, legacyExtractorVersion) = try db.inWriteTransaction { () -> (Int, Int?) in
            var updated = 0
            var anyIdentityAffected = false
            for payload in eligible {
                let outcome = try Self.upsertSourceUnlocked(payload, into: db)
                if outcome.mutated {
                    updated += 1
                    if outcome.identityAffected {
                        anyIdentityAffected = true
                    }
                }
            }
            if anyIdentityAffected {
                if deferIdentityMaterialization {
                    try db.writeMetaValue("1", forKey: "identity_refresh_required")
                    let currentState = try db.readMetaValue(forKey: "state")
                    if currentState == nil || currentState == MemoryIndexState.ready.rawValue {
                        try db.writeMetaValue(MemoryIndexState.stale.rawValue, forKey: "state")
                    }
                } else {
                    try MemoryIdentityResolver.materializeUnlocked(
                        into: db,
                        voiceprints: voiceprints,
                        overrides: overrides,
                        selfEmail: selfEmail
                    )
                }
            }
            let legacyVer = try Self.fenceLegacyExtractorStateIfNeededUnlocked(into: db)
            return (updated, legacyVer)
        }
        if let legacyExtractorVersion {
            try fenceSidecarAsStaleForLegacySourcesIfNeeded(
                currentControl: currentControl,
                legacyExtractorVersion: legacyExtractorVersion
            )
        }
        mutationSequence &+= 1
        let batchSeq = mutationSequence
        for payload in eligible {
            sourceLastUpsertSequence[SourceKey(type: payload.sourceType, id: payload.sourceID)] = batchSeq
            paths.removeSourceFromExternalInvalidation(
                sourceType: payload.sourceType,
                sourceID: payload.sourceID,
                capturedAt: capturedAt,
                fileManager: fileManager
            )
        }
        paths.applySecurityToFamily(fileManager: fileManager)
        return count
    }

    /// Atomically commits provenance-verified LLM-extracted claims and mentions inside a single
    /// SQLite write transaction, strictly fenced on:
    /// 1. `workspace_generation == expectedWorkspaceGeneration`
    /// 2. `state == .ready` (never `.paused`, `.clearing`, `.stale`, `.rebuilding`, or `.unavailable`)
    /// 3. Source `(sourceType, sourceID)` still exists in `sources` with exact `revision_hash == revisionHash`.
    ///
    /// If ANY check fails (source deleted, refined, paused, or workspace cleared while in flight),
    /// discards cleanly with 0 rows written and 0 resurrection.
    /// On success, replaces ONLY `origin = 'extracted_llm'` claims and `role LIKE 'extracted_llm%'`
    /// mentions (preserving all deterministic rows untouched), marks `sources.extraction_status = 'enriched'`,
    /// and atomically rematerializes `resolved_entities` / `resolved_aliases`.
    func commitExtractedClaims(
        sourceType: MemorySourceType,
        sourceID: String,
        revisionHash: String,
        expectedWorkspaceGeneration: UInt64,
        claims: [MemoryClaimObservation],
        mentions: [MemorySourceMention]
    ) throws -> ExtractedClaimsCommitResult {
        guard !isSuspendedForWorkspaceClear else {
            return .fenced(.suspendedForWorkspaceClear)
        }
        let normalizedID = sourceID.lowercased()
        let currentControl: MemoryControlState
        do {
            currentControl = try requireControlStateForMutation()
        } catch {
            return .fenced(.storeNotReady)
        }
        guard currentControl.workspaceGeneration == expectedWorkspaceGeneration else {
            return .fenced(.workspaceGenerationMismatch)
        }
        guard currentControl.state == .ready else {
            return .fenced(.storeNotReady)
        }
        guard fileManager.fileExists(atPath: paths.databaseURL.path) else {
            return .fenced(.sourceMissing)
        }

        // Reject if an external headless invalidation marker exists for this source/index.
        switch paths.readInvalidationMarkerLocked(fileManager: fileManager) {
        case .missing:
            break
        case .corrupt, .unavailable:
            return .fenced(.storeNotReady)
        case .valid(let marker):
            let freshnessAnchor = currentControl.lastReconciledInventoryStartedAt ?? currentControl.lastReconciledAt
            if freshnessAnchor == nil || marker.invalidatedAt >= freshnessAnchor! {
                return .fenced(.storeNotReady)
            }
        }

        try openForWritesIfAllowed(allowWhenPaused: false)
        guard let db = database else {
            return .fenced(.storeNotReady)
        }

        let voiceprints = voiceprintVault?.loadAllVoiceprints() ?? []
        let overrides = overridesStore.load()
        let selfEmail = selfEmailProvider()

        let result: ExtractedClaimsCommitResult = try db.inWriteTransaction {
            let dbMeta = try db.readAllMeta()
            let dbGen = dbMeta["workspace_generation"].flatMap(UInt64.init)
            if dbGen != expectedWorkspaceGeneration {
                return .fenced(.workspaceGenerationMismatch)
            }
            let dbState = dbMeta["state"].flatMap(MemoryIndexState.init(rawValue:))
            if dbState != .ready {
                return .fenced(.storeNotReady)
            }

            let storedRev = try db.querySingle(
                "SELECT revision_hash FROM sources WHERE source_type = ? AND source_id = ?;",
                bindings: [.text(sourceType.rawValue), .text(normalizedID)]
            ) { stmt in
                MemorySQLiteDatabase.columnText(stmt, 0) ?? ""
            }

            guard let storedRev else {
                return .fenced(.sourceMissing)
            }
            guard storedRev == revisionHash else {
                return .fenced(.revisionMismatch)
            }

            // Replace ONLY LLM-extracted rows; deterministic action items and mentions stay intact.
            try db.execute(
                """
                DELETE FROM claim_observations
                WHERE source_type = ? AND source_id = ? AND origin = 'extracted_llm';
                """,
                bindings: [.text(sourceType.rawValue), .text(normalizedID)]
            )
            try db.execute(
                """
                DELETE FROM source_mentions
                WHERE source_type = ? AND source_id = ? AND role LIKE 'extracted_llm%';
                """,
                bindings: [.text(sourceType.rawValue), .text(normalizedID)]
            )

            for mention in mentions {
                try db.execute(
                    """
                    INSERT INTO source_mentions(
                        source_type, source_id, revision_hash, entity_kind, raw_key,
                        key_origin, display_name, email, domain, role,
                        byte_start, byte_end, timestamp_sec
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """,
                    bindings: [
                        .text(sourceType.rawValue),
                        .text(normalizedID),
                        .text(revisionHash),
                        .text(mention.entityKind),
                        .text(mention.rawKey),
                        .text(mention.keyOrigin),
                        .text(mention.displayName),
                        mention.email.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                        mention.domain.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                        .text(mention.role),
                        mention.byteStart.map { .int(Int64($0)) } ?? .null,
                        mention.byteEnd.map { .int(Int64($0)) } ?? .null,
                        mention.timestampSec.map(MemorySQLiteDatabase.BindValue.double) ?? .null,
                    ]
                )
            }

            for claim in claims {
                try db.execute(
                    """
                    INSERT INTO claim_observations(
                        source_type, source_id, revision_hash, stable_item_id, kind, origin,
                        text, owner_raw_key, owner_role, counterparty_raw_key, topic_raw_key,
                        due_text, due_at, explicit_completed, field_variant,
                        byte_start, byte_end, speaker_key, timestamp_sec, quote,
                        confidence, observed_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """,
                    bindings: [
                        .text(sourceType.rawValue),
                        .text(normalizedID),
                        .text(revisionHash),
                        .text(claim.stableItemID),
                        .text(claim.kind),
                        .text("extracted_llm"),
                        .text(claim.text),
                        claim.ownerRawKey.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                        .text(claim.ownerRole),
                        claim.counterpartyRawKey.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                        claim.topicRawKey.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                        claim.dueText.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                        claim.dueAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                        .int(claim.explicitCompleted ? 1 : 0),
                        .text(claim.fieldVariant),
                        .int(Int64(claim.byteStart)),
                        .int(Int64(claim.byteEnd)),
                        claim.speakerKey.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                        claim.timestampSec.map(MemorySQLiteDatabase.BindValue.double) ?? .null,
                        .text(claim.quote),
                        .double(claim.confidence),
                        .double(claim.observedAt.timeIntervalSince1970),
                    ]
                )
            }

            try db.execute(
                """
                UPDATE sources
                SET extraction_status = 'enriched'
                WHERE source_type = ? AND source_id = ? AND revision_hash = ?;
                """,
                bindings: [.text(sourceType.rawValue), .text(normalizedID), .text(revisionHash)]
            )

            try MemoryIdentityResolver.materializeUnlocked(
                into: db,
                voiceprints: voiceprints,
                overrides: overrides,
                selfEmail: selfEmail
            )

            return .committed
        }

        if result == .committed {
            paths.applySecurityToFamily(fileManager: fileManager)
        }
        return result
    }

    /// Records a monotonic tombstone barrier for `(type, id)` BEFORE executing SQLite deletion
    /// so any concurrent/in-flight inventory or incremental fetch captured prior to deletion
    /// can never resurrect the deleted source. Propagates deletion failures and fences readers
    /// as `.stale` if SQLite retraction fails.
    func deleteSource(type: MemorySourceType, id: String) throws {
        let normalizedID = id.lowercased()
        mutationSequence &+= 1
        sourceDeletionBarrier[SourceKey(type: type, id: normalizedID)] = mutationSequence
        paths.removeSourceFromExternalInvalidation(
            sourceType: type,
            sourceID: normalizedID,
            fileManager: fileManager
        )

        guard !isSuspendedForWorkspaceClear else { return }
        let currentControl = try requireControlStateForMutation()
        if currentControl.state == .paused || currentControl.state == .clearing {
            return
        }
        guard fileManager.fileExists(atPath: paths.databaseURL.path) else {
            return
        }

        do {
            try openForWritesIfAllowed()
            guard let db = database else { return }
            let voiceprints = voiceprintVault?.loadAllVoiceprints() ?? []
            let overrides = overridesStore.load()
            let selfEmail = selfEmailProvider()
            try db.inWriteTransaction {
                try db.execute(
                    "DELETE FROM sources WHERE source_type = ? AND source_id = ?;",
                    bindings: [.text(type.rawValue), .text(normalizedID)]
                )
                try MemoryIdentityResolver.materializeUnlocked(
                    into: db,
                    voiceprints: voiceprints,
                    overrides: overrides,
                    selfEmail: selfEmail
                )
            }
        } catch {
            // Fence readers if deletion failed so retracted data is never served as ready.
            fenceReadersAsStaleBestEffort()
            throw error
        }
    }

    /// Immediately retracts all sources older than `cutoff` (for retention purges) and sets a
    /// monotonic retention barrier so stale in-flight fetches cannot re-insert purged rows.
    @discardableResult
    func retractSourcesOlderThan(cutoff: Date) throws -> Int {
        mutationSequence &+= 1
        let cutoffEpoch = cutoff.timeIntervalSince1970
        if let existing = globalRetentionCutoffBarrier {
            globalRetentionCutoffBarrier = (max(existing.cutoffEpoch, cutoffEpoch), mutationSequence)
        } else {
            globalRetentionCutoffBarrier = (cutoffEpoch, mutationSequence)
        }

        guard !isSuspendedForWorkspaceClear else { return 0 }
        let currentControl = try requireControlStateForMutation()
        if currentControl.state == .paused || currentControl.state == .clearing {
            return 0
        }
        guard fileManager.fileExists(atPath: paths.databaseURL.path) else {
            return 0
        }

        do {
            try openForWritesIfAllowed()
            guard let db = database else { return 0 }
            let voiceprints = voiceprintVault?.loadAllVoiceprints() ?? []
            let overrides = overridesStore.load()
            let selfEmail = selfEmailProvider()
            return try db.inWriteTransaction {
                let toDelete = try db.query(
                    "SELECT source_type, source_id FROM sources WHERE COALESCE(started_at, source_updated_at) < ?;",
                    bindings: [.double(cutoffEpoch)]
                ) { stmt -> (String, String) in
                    (
                        MemorySQLiteDatabase.columnText(stmt, 0) ?? "",
                        MemorySQLiteDatabase.columnText(stmt, 1) ?? ""
                    )
                }
                guard !toDelete.isEmpty else { return 0 }
                try db.execute(
                    "DELETE FROM sources WHERE COALESCE(started_at, source_updated_at) < ?;",
                    bindings: [.double(cutoffEpoch)]
                )
                try MemoryIdentityResolver.materializeUnlocked(
                    into: db,
                    voiceprints: voiceprints,
                    overrides: overrides,
                    selfEmail: selfEmail
                )
                return toDelete.count
            }
        } catch {
            fenceReadersAsStaleBestEffort()
            throw error
        }
    }

    /// Deletes indexed sources that no longer exist in SwiftData.
    /// Callers MUST ONLY invoke this after a complete, error-free inventory pass.
    /// When `olderThanOrEqualTo` is provided, any source incrementally upserted *after*
    /// `inventoryStartSequence` is protected from stale pruning.
    @discardableResult
    func pruneMissingSources(
        presentIDsByType: [MemorySourceType: Set<String>],
        olderThanOrEqualTo inventoryStartSequence: UInt64? = nil
    ) throws -> Int {
        guard !isSuspendedForWorkspaceClear else { return 0 }
        let currentControl = try requireControlStateForMutation()
        guard currentControl.state == .ready || currentControl.state == .stale else { return 0 }
        try openForWritesIfAllowed()
        guard let db = database else { return 0 }

        let existing = try indexedRevisions()
        var toDelete: [(MemorySourceType, String)] = []
        for sourceType in MemorySourceType.allCases {
            let present = presentIDsByType[sourceType] ?? []
            for indexedID in existing[sourceType, default: [:]].keys where !present.contains(indexedID) {
                if let startSeq = inventoryStartSequence {
                    let key = SourceKey(type: sourceType, id: indexedID)
                    if let lastUpsert = sourceLastUpsertSequence[key], lastUpsert > startSeq {
                        continue
                    }
                }
                toDelete.append((sourceType, indexedID))
            }
        }
        guard !toDelete.isEmpty else { return 0 }

        let voiceprints = voiceprintVault?.loadAllVoiceprints() ?? []
        let overrides = overridesStore.load()
        let selfEmail = selfEmailProvider()
        try db.inWriteTransaction {
            for (sourceType, sourceID) in toDelete {
                try db.execute(
                    "DELETE FROM sources WHERE source_type = ? AND source_id = ?;",
                    bindings: [.text(sourceType.rawValue), .text(sourceID)]
                )
            }
            try MemoryIdentityResolver.materializeUnlocked(
                into: db,
                voiceprints: voiceprints,
                overrides: overrides,
                selfEmail: selfEmail
            )
        }
        return toDelete.count
    }

    /// Marks the index reconciled after a complete, error-free inventory pass.
    /// Recovers `.stale` -> `.ready` ONLY when `inventoryStartedAt` is strictly newer than
    /// any external invalidation marker and no control transition occurred since the pass started;
    /// if a refinement landed mid-inventory, keeps `.stale`.
    func markReconciled(
        at date: Date = Date(),
        inventoryStartedAt: Date? = nil,
        expectedControlEpoch: UInt64? = nil
    ) throws {
        guard !isSuspendedForWorkspaceClear else { return }
        if let expectedControlEpoch, expectedControlEpoch != controlEpoch {
            return
        }
        var current = try requireControlStateForMutation()
        guard current.state == .ready || current.state == .stale else { return }
        try openForWritesIfAllowed()
        guard let db = database else { return }

        let dbMeta = try db.readAllMeta()
        let hasLegacySources = try db.hasLegacyExtractorSources()
        let dbIsStale = dbMeta["state"] == MemoryIndexState.stale.rawValue
        let identityRefreshRequired = dbMeta["identity_refresh_required"] == "1"
        let storedIdentityVersion = dbMeta["identity_resolver_version"].flatMap(Int.init) ?? 0
        let identityVersionOutdated = storedIdentityVersion < MemorySchemaConstants.identityResolverVersion
        let storedExtractorVersion = dbMeta["extractor_version"].flatMap(Int.init) ?? 0
        let extractorVersionOutdated = storedExtractorVersion < MemorySchemaConstants.extractorVersion
        let needsIdentityMaterialization = (current.state == .stale)
            || dbIsStale
            || identityRefreshRequired
            || identityVersionOutdated
            || extractorVersionOutdated

        do {
            if needsIdentityMaterialization, !hasLegacySources, let hook = beforeRefreshResolvedEntitiesForTesting {
                try hook()
            }

            let passStartedAt = inventoryStartedAt ?? date
            let hasNewerExternalInvalidation = try paths.acknowledgeExternalInvalidationIfCovered(
                passStartedAt: passStartedAt,
                fileManager: fileManager
            )

            if hasLegacySources {
                let legacyExtractorVersion = try db.inWriteTransaction { () -> Int in
                    let legacyVer = try Self.fenceLegacyExtractorStateIfNeededUnlocked(into: db)
                        ?? (MemorySchemaConstants.extractorVersion - 1)
                    try db.writeMetaValue("\(MemorySchemaConstants.schemaVersion)", forKey: "schema_version")
                    try db.writeMetaValue(Self.isoString(date), forKey: "last_reconciled_at")
                    try db.writeMetaValue("\(current.workspaceGeneration)", forKey: "workspace_generation")
                    try db.writeMetaValue(MemoryIndexState.stale.rawValue, forKey: "state")
                    return legacyVer
                }
                current.state = .stale
                current.schemaVersion = MemorySchemaConstants.schemaVersion
                current.extractorVersion = legacyExtractorVersion
                current.lastReconciledAt = date
                current.lastReconciledInventoryStartedAt = passStartedAt
                current.updatedAt = date
                try paths.writeControlState(current, fileManager: fileManager)
                return
            }

            let nextState: MemoryIndexState = hasNewerExternalInvalidation ? .stale : .ready
            current.state = nextState
            current.schemaVersion = MemorySchemaConstants.schemaVersion
            current.extractorVersion = MemorySchemaConstants.extractorVersion
            current.lastReconciledAt = date
            current.lastReconciledInventoryStartedAt = passStartedAt
            current.updatedAt = date

            if needsIdentityMaterialization {
                let voiceprints = voiceprintVault?.loadAllVoiceprints() ?? []
                let overrides = overridesStore.load()
                let selfEmail = selfEmailProvider()
                try db.inWriteTransaction {
                    try MemoryIdentityResolver.materializeUnlocked(
                        into: db,
                        voiceprints: voiceprints,
                        overrides: overrides,
                        selfEmail: selfEmail
                    )
                    try db.writeMetaValue("0", forKey: "identity_refresh_required")
                    try db.writeMetaValue("\(MemorySchemaConstants.schemaVersion)", forKey: "schema_version")
                    try db.writeMetaValue("\(MemorySchemaConstants.extractorVersion)", forKey: "extractor_version")
                    try db.writeMetaValue(Self.isoString(date), forKey: "last_reconciled_at")
                    try db.writeMetaValue("\(current.workspaceGeneration)", forKey: "workspace_generation")
                    try db.writeMetaValue(nextState.rawValue, forKey: "state")
                }
            } else {
                try db.inWriteTransaction {
                    try db.writeMetaValue("0", forKey: "identity_refresh_required")
                    try db.writeMetaValue("\(MemorySchemaConstants.schemaVersion)", forKey: "schema_version")
                    try db.writeMetaValue("\(MemorySchemaConstants.extractorVersion)", forKey: "extractor_version")
                    try db.writeMetaValue(Self.isoString(date), forKey: "last_reconciled_at")
                    try db.writeMetaValue("\(current.workspaceGeneration)", forKey: "workspace_generation")
                    try db.writeMetaValue(nextState.rawValue, forKey: "state")
                }
            }
            try paths.writeControlState(current, fileManager: fileManager)
            needsRebuildAfterQuarantine = false
        } catch {
            if needsIdentityMaterialization {
                fenceReadersAsStaleBestEffort(now: date)
            }
            throw error
        }
    }

    // MARK: - Rebuild, Clear & Pause (Epoch-Fenced)

    /// Admits a rebuild BEFORE async SwiftData inventory runs, capturing the current
    /// `controlEpoch` and `mutationSequence` so a concurrent `clearAndPause()` or
    /// `clearWorkspace()` cleanly fences the rebuild commit.
    func admitRebuild() throws -> RebuildAdmission {
        guard !isSuspendedForWorkspaceClear else {
            throw MemoryDatabaseError.staleMutationFence
        }
        try ensureWriterLock()
        return RebuildAdmission(
            controlEpoch: controlEpoch,
            mutationSequence: mutationSequence
        )
    }

    /// Full deterministic rebuild from a complete, verified set of source payloads.
    /// Preserves `memory_overrides.json` and atomically bumps `workspace_generation`.
    /// Returns `false` (without mutating disk state) if fenced by a newer control transition.
    @discardableResult
    func rebuild(
        with payloads: [MemoryIndexedSourcePayload],
        expectedControlEpoch: UInt64? = nil,
        capturedAtSequence: UInt64? = nil,
        inventoryStartedAt: Date? = nil,
        now: Date = Date()
    ) throws -> Bool {
        guard !isSuspendedForWorkspaceClear else { return false }
        if let expectedControlEpoch, expectedControlEpoch != controlEpoch {
            return false
        }
        try ensureWriterLock()

        // Explicit user rebuild is allowed to recover from corrupt control state by bumping generation.
        let previousGen: UInt64
        let previousLastReconciled: Date?
        let previousInventoryStartedAt: Date?
        switch paths.readControlStateChecked(fileManager: fileManager) {
        case .valid(let state):
            previousGen = state.workspaceGeneration
            previousLastReconciled = state.lastReconciledAt
            previousInventoryStartedAt = state.lastReconciledInventoryStartedAt
        case .missing, .corrupt:
            previousGen = 0
            previousLastReconciled = nil
            previousInventoryStartedAt = nil
        }

        controlEpoch &+= 1
        let nextGeneration = max(1, previousGen &+ 1)
        let passStartedAt = inventoryStartedAt ?? now

        let filteredPayloads = payloads.filter {
            !isPayloadFencedByDeletionBarrier($0, capturedAtSequence: capturedAtSequence)
        }

        // Fence readers while rebuilding.
        let rebuildingControl = MemoryControlState(
            workspaceGeneration: nextGeneration,
            state: .rebuilding,
            schemaVersion: MemorySchemaConstants.schemaVersion,
            extractorVersion: MemorySchemaConstants.extractorVersion,
            lastReconciledAt: previousLastReconciled,
            lastReconciledInventoryStartedAt: previousInventoryStartedAt,
            updatedAt: now
        )
        try paths.writeControlState(rebuildingControl, fileManager: fileManager)

        checkpointAndCloseDatabaseOnly()
        try removeDatabaseFamilyFilesStrict()

        let freshDB = try MemorySQLiteDatabase(
            url: paths.databaseURL,
            mode: .readWrite,
            paths: paths,
            checkOutOfSpace: checkOutOfSpace
        )
        self.database = freshDB

        let hasNewerExternalInvalidation = try paths.acknowledgeExternalInvalidationIfCovered(
            passStartedAt: passStartedAt,
            fileManager: fileManager
        )

        let finalState: MemoryIndexState = hasNewerExternalInvalidation ? .stale : .ready
        let finalControl = MemoryControlState(
            workspaceGeneration: nextGeneration,
            state: finalState,
            schemaVersion: MemorySchemaConstants.schemaVersion,
            extractorVersion: MemorySchemaConstants.extractorVersion,
            lastReconciledAt: now,
            lastReconciledInventoryStartedAt: passStartedAt,
            updatedAt: now
        )

        let voiceprints = voiceprintVault?.loadAllVoiceprints() ?? []
        let overrides = overridesStore.load()
        let selfEmail = selfEmailProvider()

        let legacyExtractorVersion = try freshDB.inWriteTransaction { () -> Int? in
            try freshDB.writeMetaValue("\(MemorySchemaConstants.schemaVersion)", forKey: "schema_version")
            try freshDB.writeMetaValue("\(nextGeneration)", forKey: "workspace_generation")
            try freshDB.writeMetaValue(MemoryIndexState.rebuilding.rawValue, forKey: "state")

            for payload in filteredPayloads {
                _ = try Self.upsertSourceUnlocked(payload, into: freshDB)
            }

            try MemoryIdentityResolver.materializeUnlocked(
                into: freshDB,
                voiceprints: voiceprints,
                overrides: overrides,
                selfEmail: selfEmail
            )

            if let legacyVer = try Self.fenceLegacyExtractorStateIfNeededUnlocked(into: freshDB) {
                try freshDB.writeMetaValue(MemoryIndexState.stale.rawValue, forKey: "state")
                try freshDB.writeMetaValue(Self.isoString(now), forKey: "last_reconciled_at")
                return legacyVer
            }

            try freshDB.writeMetaValue("\(MemorySchemaConstants.extractorVersion)", forKey: "extractor_version")
            try freshDB.writeMetaValue("0", forKey: "identity_refresh_required")
            try freshDB.writeMetaValue(finalState.rawValue, forKey: "state")
            try freshDB.writeMetaValue(Self.isoString(now), forKey: "last_reconciled_at")
            return nil
        }

        let effectiveFinalControl: MemoryControlState
        if let legacyExtractorVersion {
            effectiveFinalControl = MemoryControlState(
                workspaceGeneration: nextGeneration,
                state: .stale,
                schemaVersion: MemorySchemaConstants.schemaVersion,
                extractorVersion: legacyExtractorVersion,
                lastReconciledAt: now,
                lastReconciledInventoryStartedAt: passStartedAt,
                updatedAt: now
            )
        } else {
            effectiveFinalControl = finalControl
        }

        mutationSequence &+= 1
        let rebuildSeq = mutationSequence
        sourceLastUpsertSequence.removeAll()
        for payload in filteredPayloads {
            sourceLastUpsertSequence[SourceKey(type: payload.sourceType, id: payload.sourceID)] = rebuildSeq
        }

        _ = try? freshDB.walCheckpointTruncate()
        try paths.writeControlState(effectiveFinalControl, fileManager: fileManager)
        paths.applySecurityToFamily(fileManager: fileManager)
        needsRebuildAfterQuarantine = false
        return true
    }

    /// Wipes `memory.sqlite` (+ WAL/SHM), bumps `workspace_generation` and `controlEpoch`,
    /// and sets `state = paused` so background reconciliation and any in-flight `rebuild()`
    /// CANNOT undo the user's clear until explicitly resumed/rebuilt. Preserves `memory_overrides.json`.
    func clearAndPause(now: Date = Date()) throws {
        try ensureWriterLock()
        controlEpoch &+= 1
        mutationSequence &+= 1

        let previousGen: UInt64
        if case .valid(let state) = paths.readControlStateChecked(fileManager: fileManager) {
            previousGen = state.workspaceGeneration
        } else {
            previousGen = 0
        }
        let nextGeneration = max(1, previousGen &+ 1)

        let pausedControl = MemoryControlState(
            workspaceGeneration: nextGeneration,
            state: .paused,
            schemaVersion: MemorySchemaConstants.schemaVersion,
            extractorVersion: MemorySchemaConstants.extractorVersion,
            lastReconciledAt: nil,
            updatedAt: now
        )
        // Write sidecar fence FIRST so concurrent readers immediately stop seeing old data.
        try paths.writeControlState(pausedControl, fileManager: fileManager)

        checkpointAndCloseDatabaseOnly()
        try removeDatabaseFamilyFilesStrict()
        try? paths.clearExternalInvalidation(fileManager: fileManager)
        needsRebuildAfterQuarantine = false
    }

    /// Clears the `paused` flag and returns a fresh `RebuildAdmission` so a subsequent
    /// `clearAndPause()` can still fence an in-flight `resume()`.
    @discardableResult
    func resumeFromPause(now: Date = Date()) throws -> RebuildAdmission {
        try ensureWriterLock()
        controlEpoch &+= 1
        let previous = try requireControlStateForMutation()
        if previous.state == .paused {
            var next = previous
            next.state = .ready
            next.updatedAt = now
            try paths.writeControlState(next, fileManager: fileManager)
        }
        return RebuildAdmission(
            controlEpoch: controlEpoch,
            mutationSequence: mutationSequence
        )
    }

    // MARK: - Full Workspace Clear Integration (Pre-Clear Fence + Strict Wipe)

    /// Acquires writer ownership (`flock`), bumps `workspace_generation`, and writes durable
    /// `state = clearing` to `memory_state.json` BEFORE SwiftData's `clearWorkspaceData()` runs.
    /// Returns `false` if writer ownership or the pre-clear fence could not be established;
    /// in that case `ownsWorkspaceClearFence` remains `false` so `resumeAfterAbortedWorkspaceClear()`
    /// is a strict no-op and never overwrites another process's control state.
    @discardableResult
    func quiesceForWorkspaceClear(now: Date = Date()) -> Bool {
        let hadLockBefore = writerLock != nil
        do {
            try ensureWriterLock()
        } catch {
            ownsWorkspaceClearFence = false
            return false
        }

        let priorResult = paths.readControlStateChecked(fileManager: fileManager)
        let priorGen: UInt64
        let priorLastReconciled: Date?
        let priorInventoryStarted: Date?
        switch priorResult {
        case .valid(let state):
            priorGen = state.workspaceGeneration
            priorLastReconciled = state.lastReconciledAt
            priorInventoryStarted = state.lastReconciledInventoryStartedAt
        case .missing, .corrupt:
            priorGen = 0
            priorLastReconciled = nil
            priorInventoryStarted = nil
        }

        let nextGen = max(1, priorGen &+ 1)
        let clearingControl = MemoryControlState(
            workspaceGeneration: nextGen,
            state: .clearing,
            schemaVersion: MemorySchemaConstants.schemaVersion,
            extractorVersion: MemorySchemaConstants.extractorVersion,
            lastReconciledAt: priorLastReconciled,
            lastReconciledInventoryStartedAt: priorInventoryStarted,
            updatedAt: now
        )

        do {
            try paths.writeControlState(clearingControl, fileManager: fileManager)
        } catch {
            if !hadLockBefore, database == nil {
                writerLock?.unlock()
                writerLock = nil
            }
            ownsWorkspaceClearFence = false
            return false
        }

        preClearControlReadResult = priorResult
        preQuiesceVaultFingerprint = voiceprintVault?.stateFingerprint()
        pendingIdentityRefreshAfterQuiesce = false
        ownsWorkspaceClearFence = true
        controlEpoch &+= 1
        isSuspendedForWorkspaceClear = true
        checkpointAndCloseDatabaseOnly()
        return true
    }

    /// Called ONLY after SwiftData `clearWorkspaceData()` succeeds.
    /// Enforces writer `flock`, removes `memory.sqlite`, `-wal`, `-shm`, quarantine, staging,
    /// orphaned `.tmp-*` atomic-write files, invalidation marker, AND `memory_overrides.json`,
    /// verifying every removal succeeds.
    /// On ANY failure, keeps readers fenced (`state = unavailable`) and returns `false`.
    @discardableResult
    func clearForWorkspaceWipe(now: Date = Date()) -> Bool {
        controlEpoch &+= 1
        mutationSequence &+= 1

        let priorGen: UInt64
        if case .valid(let state) = paths.readControlStateChecked(fileManager: fileManager) {
            priorGen = state.workspaceGeneration
        } else if case .valid(let prior) = preClearControlReadResult {
            priorGen = prior.workspaceGeneration
        } else {
            priorGen = 0
        }
        let nextGeneration = max(1, priorGen &+ 1)

        do {
            try ensureWriterLock()
        } catch {
            // Do NOT overwrite another lock holder's control state if we never acquired ownership.
            if ownsWorkspaceClearFence {
                fenceReadersUnavailableOnClearFailure(generation: nextGeneration, now: now)
            }
            return false
        }

        checkpointAndCloseDatabaseOnly()

        var allRemoved = true
        do {
            try removeDatabaseFamilyFilesStrict()
        } catch {
            allRemoved = false
        }
        do {
            try removeDirectoryStrict(at: paths.quarantineDirectoryURL)
        } catch {
            allRemoved = false
        }
        do {
            try removeDirectoryStrict(at: paths.stagingDirectoryURL)
        } catch {
            allRemoved = false
        }
        do {
            try overridesStore.wipeAll()
        } catch {
            allRemoved = false
        }
        do {
            if fileManager.fileExists(atPath: paths.extractionBudgetURL.path) {
                try fileManager.removeItem(at: paths.extractionBudgetURL)
            }
        } catch {
            allRemoved = false
        }
        do {
            try paths.wipeExternalInvalidationAndLock(fileManager: fileManager)
        } catch {
            allRemoved = false
        }
        do {
            let orphanedTemps = try paths.orphanedTempFileURLs(fileManager: fileManager)
            for tempURL in orphanedTemps {
                do {
                    try fileManager.removeItem(at: tempURL)
                } catch {
                    allRemoved = false
                }
            }
        } catch {
            allRemoved = false
        }

        // Verify no private file or orphaned temp file remains on disk.
        let targetsToVerify = paths.databaseFamilyURLs + [
            paths.quarantineDirectoryURL,
            paths.stagingDirectoryURL,
            paths.overridesURL,
            paths.extractionBudgetURL,
            paths.invalidationURL,
            paths.invalidationLockURL,
        ]
        for url in targetsToVerify where fileManager.fileExists(atPath: url.path) {
            allRemoved = false
        }
        do {
            let remainingTemps = try paths.orphanedTempFileURLs(fileManager: fileManager)
            if !remainingTemps.isEmpty {
                allRemoved = false
            }
        } catch {
            allRemoved = false
        }

        guard allRemoved else {
            fenceReadersUnavailableOnClearFailure(generation: nextGeneration, now: now)
            return false
        }

        let cleanControl = MemoryControlState(
            workspaceGeneration: nextGeneration,
            state: .ready,
            schemaVersion: MemorySchemaConstants.schemaVersion,
            extractorVersion: MemorySchemaConstants.extractorVersion,
            lastReconciledAt: nil,
            lastReconciledInventoryStartedAt: nil,
            updatedAt: now
        )
        do {
            try paths.writeControlState(cleanControl, fileManager: fileManager)
        } catch {
            fenceReadersUnavailableOnClearFailure(generation: nextGeneration, now: now)
            return false
        }

        sourceDeletionBarrier.removeAll()
        sourceLastUpsertSequence.removeAll()
        globalRetentionCutoffBarrier = nil
        lastQuarantinedBackupDirectory = nil
        preClearControlReadResult = nil
        preQuiesceVaultFingerprint = nil
        pendingIdentityRefreshAfterQuiesce = false
        ownsWorkspaceClearFence = false
        needsRebuildAfterQuarantine = false
        isSuspendedForWorkspaceClear = false
        return true
    }

    /// Called when `clearWorkspace()` aborts BEFORE SwiftData was cleared.
    /// Strict no-op if this process did NOT take clear ownership (`quiesceForWorkspaceClear` failed).
    /// Otherwise restores the EXACT pre-clear durable state (never coercing `.stale`, `.unavailable`,
    /// or corrupt control state to `.ready`).
    func resumeAfterAbortedWorkspaceClear(now: Date = Date()) {
        guard ownsWorkspaceClearFence else {
            // Did not acquire writer lock / clear fence — never touch disk or another owner's state!
            return
        }
        controlEpoch &+= 1
        let currentGen: UInt64
        if case .valid(let state) = paths.readControlStateChecked(fileManager: fileManager) {
            currentGen = state.workspaceGeneration
        } else if case .valid(let prior) = preClearControlReadResult {
            currentGen = prior.workspaceGeneration
        } else {
            currentGen = 0
        }

        let nextGen = max(1, currentGen &+ 1)
        let currentVaultFingerprint = voiceprintVault?.stateFingerprint()
        let vaultChangedDuringQuiesce = preQuiesceVaultFingerprint != currentVaultFingerprint
        let needsPostAbortIdentityRefresh = pendingIdentityRefreshAfterQuiesce || vaultChangedDuringQuiesce

        switch preClearControlReadResult {
        case .valid(let prior):
            let restored = MemoryControlState(
                workspaceGeneration: nextGen,
                state: prior.state,
                schemaVersion: prior.schemaVersion,
                extractorVersion: prior.extractorVersion,
                lastReconciledAt: prior.lastReconciledAt,
                lastReconciledInventoryStartedAt: prior.lastReconciledInventoryStartedAt,
                updatedAt: now
            )
            // Only open SQLite and sync `meta` when restoring `.ready` (never touch DB when restoring
            // `.paused`, `.stale`, `.unavailable`, or `.rebuilding`).
            if prior.state == .ready, fileManager.fileExists(atPath: paths.databaseURL.path) {
                if needsPostAbortIdentityRefresh {
                    do {
                        try materializeIdentitiesForAbortedClear(restoredControl: restored, now: now)
                    } catch {
                        // NEVER republish `.ready` with stale/revoked identity rows when refresh fails.
                        fenceReadersAsStaleBestEffort(now: now)
                    }
                } else {
                    var controlToWrite = restored
                    if let db = try? MemorySQLiteDatabase(
                        url: paths.databaseURL,
                        mode: .readWrite,
                        paths: paths,
                        checkOutOfSpace: checkOutOfSpace
                    ) {
                        if let synced = try? syncControlStateIntoDatabase(db, control: restored) {
                            controlToWrite = synced
                        }
                        self.database = db
                    }
                    try? paths.writeControlState(controlToWrite, fileManager: fileManager)
                }
            } else {
                try? paths.writeControlState(restored, fileManager: fileManager)
            }

        case .missing, .none:
            // Sidecar did not exist prior to quiesce. Simply remove the temporary `.clearing`
            // sidecar without opening SQLite or synthesizing a `.ready` sidecar, EXCEPT when
            // voiceprint state changed during quiescence and SQLite's own `meta.state` would
            // otherwise expose `.ready` with stale/revoked identity rows.
            if needsPostAbortIdentityRefresh, fileManager.fileExists(atPath: paths.databaseURL.path) {
                let sqliteIsReady: Bool = {
                    guard let roDB = try? MemorySQLiteDatabase(url: paths.databaseURL, mode: .readOnly, paths: paths) else {
                        return true
                    }
                    defer { roDB.close() }
                    let meta = try? roDB.readAllMeta()
                    guard let rawState = meta?["state"] else { return true }
                    return rawState == MemoryIndexState.ready.rawValue
                }()
                if sqliteIsReady {
                    do {
                        try materializeIdentitiesForAbortedClear(restoredControl: nil, now: now)
                        if fileManager.fileExists(atPath: paths.stateURL.path) {
                            try? fileManager.removeItem(at: paths.stateURL)
                        }
                    } catch {
                        fenceReadersAsStaleBestEffort(now: now)
                    }
                } else if fileManager.fileExists(atPath: paths.stateURL.path) {
                    try? fileManager.removeItem(at: paths.stateURL)
                }
            } else if fileManager.fileExists(atPath: paths.stateURL.path) {
                try? fileManager.removeItem(at: paths.stateURL)
            }

        case .corrupt:
            // Fail closed: never coerce corrupt pre-clear state into `.ready`.
            let fenced = MemoryControlState(
                workspaceGeneration: nextGen,
                state: .unavailable,
                schemaVersion: MemorySchemaConstants.schemaVersion,
                extractorVersion: MemorySchemaConstants.extractorVersion,
                lastReconciledAt: nil,
                lastReconciledInventoryStartedAt: nil,
                updatedAt: now
            )
            try? paths.writeControlState(fenced, fileManager: fileManager)
        }

        preClearControlReadResult = nil
        preQuiesceVaultFingerprint = nil
        pendingIdentityRefreshAfterQuiesce = false
        ownsWorkspaceClearFence = false
        isSuspendedForWorkspaceClear = false
    }

    private func materializeIdentitiesForAbortedClear(
        restoredControl: MemoryControlState?,
        now: Date
    ) throws {
        _ = now
        if let hook = beforeRefreshResolvedEntitiesForTesting {
            try hook()
        }
        let voiceprints = voiceprintVault?.loadAllVoiceprints() ?? []
        let overrides = overridesStore.load()
        let selfEmail = selfEmailProvider()
        let db = try MemorySQLiteDatabase(
            url: paths.databaseURL,
            mode: .readWrite,
            paths: paths,
            checkOutOfSpace: checkOutOfSpace
        )
        let legacyExtractorVersion: Int?
        do {
            legacyExtractorVersion = try db.inWriteTransaction { () -> Int? in
                try MemoryIdentityResolver.materializeUnlocked(
                    into: db,
                    voiceprints: voiceprints,
                    overrides: overrides,
                    selfEmail: selfEmail
                )
                if let legacyVer = try Self.fenceLegacyExtractorStateIfNeededUnlocked(into: db) {
                    if let restoredControl {
                        try db.writeMetaValue("\(MemorySchemaConstants.schemaVersion)", forKey: "schema_version")
                        try db.writeMetaValue("\(restoredControl.workspaceGeneration)", forKey: "workspace_generation")
                        if let lastReconciledAt = restoredControl.lastReconciledAt {
                            try db.writeMetaValue(Self.isoString(lastReconciledAt), forKey: "last_reconciled_at")
                        }
                    }
                    return legacyVer
                }
                try db.writeMetaValue("0", forKey: "identity_refresh_required")
                if let restoredControl {
                    try db.writeMetaValue("\(MemorySchemaConstants.schemaVersion)", forKey: "schema_version")
                    try db.writeMetaValue("\(MemorySchemaConstants.extractorVersion)", forKey: "extractor_version")
                    try db.writeMetaValue("\(restoredControl.workspaceGeneration)", forKey: "workspace_generation")
                    try db.writeMetaValue(restoredControl.state.rawValue, forKey: "state")
                    if let lastReconciledAt = restoredControl.lastReconciledAt {
                        try db.writeMetaValue(Self.isoString(lastReconciledAt), forKey: "last_reconciled_at")
                    }
                }
                return nil
            }
        } catch {
            db.close()
            throw error
        }
        self.database = db
        if var restoredControl {
            if let legacyExtractorVersion {
                if restoredControl.state == .ready {
                    restoredControl.state = .stale
                }
                restoredControl.extractorVersion = legacyExtractorVersion
            }
            try paths.writeControlState(restoredControl, fileManager: fileManager)
        }
        paths.applySecurityToFamily(fileManager: fileManager)
    }

    func markPendingIdentityRefreshAfterQuiesce() {
        if isSuspendedForWorkspaceClear {
            pendingIdentityRefreshAfterQuiesce = true
        }
    }

    // MARK: - Identity Resolution & Override Mutations

    /// Atomically recomputes `resolved_entities`, `resolved_aliases`, and mention/claim entity links
    /// from live `source_mentions`, `claim_observations`, the current voiceprint vault snapshot,
    /// and `memory_overrides.json`. Call whenever voiceprints or identity overrides change.
    /// When `fenceStaleOnFailure` is `true` (default), any failure fences readers `.stale`
    /// immediately before rethrowing so revoked identities cannot remain readable.
    func refreshResolvedEntities(fenceStaleOnFailure: Bool = true) throws {
        do {
            if isSuspendedForWorkspaceClear {
                pendingIdentityRefreshAfterQuiesce = true
                return
            }
            let currentControl = try requireControlStateForMutation()
            guard currentControl.state == .ready || currentControl.state == .stale else { return }
            guard fileManager.fileExists(atPath: paths.databaseURL.path) else { return }

            if let hook = beforeRefreshResolvedEntitiesForTesting {
                try hook()
            }

            try openForWritesIfAllowed()
            guard let db = database else { return }

            let voiceprints = voiceprintVault?.loadAllVoiceprints() ?? []
            let overrides = overridesStore.load()
            let selfEmail = selfEmailProvider()

            let legacyExtractorVersion = try db.inWriteTransaction { () -> Int? in
                try MemoryIdentityResolver.materializeUnlocked(
                    into: db,
                    voiceprints: voiceprints,
                    overrides: overrides,
                    selfEmail: selfEmail
                )
                if let legacyVer = try Self.fenceLegacyExtractorStateIfNeededUnlocked(into: db) {
                    return legacyVer
                }
                try db.writeMetaValue("0", forKey: "identity_refresh_required")
                return nil
            }
            if let legacyExtractorVersion {
                try fenceSidecarAsStaleForLegacySourcesIfNeeded(
                    currentControl: currentControl,
                    legacyExtractorVersion: legacyExtractorVersion
                )
            }
            paths.applySecurityToFamily(fileManager: fileManager)
        } catch {
            if fenceStaleOnFailure {
                fenceReadersAsStaleBestEffort()
            }
            throw error
        }
    }

    func addMergeOverride(aliasKey: String, canonicalKey: String, now: Date = Date()) throws {
        try overridesStore.setMergeOverride(aliasKey: aliasKey, canonicalKey: canonicalKey, now: now)
        try refreshResolvedEntities()
    }

    func removeMergeOverride(aliasKey: String, now: Date = Date()) throws {
        try overridesStore.removeMergeOverride(aliasKey: aliasKey, now: now)
        try refreshResolvedEntities()
    }

    func addDoNotMergeOverride(keyA: String, keyB: String, now: Date = Date()) throws {
        try overridesStore.setDoNotMerge(keyA: keyA, keyB: keyB, now: now)
        try refreshResolvedEntities()
    }

    func removeDoNotMergeOverride(keyA: String, keyB: String, now: Date = Date()) throws {
        try overridesStore.removeDoNotMerge(keyA: keyA, keyB: keyB, now: now)
        try refreshResolvedEntities()
    }

    // MARK: - Maintenance & Shutdown

    func checkpointIdle() {
        guard let db = database else { return }
        _ = try? db.walCheckpointTruncate()
        paths.applySecurityToFamily(fileManager: fileManager)
    }

    func verifyFTS5Integrity() throws {
        try openForWritesIfAllowed()
        guard let db = database else {
            throw MemoryDatabaseError.databaseNotFound
        }
        try db.verifyFTS5Integrity()
    }

    func checkpointAndClose() {
        checkpointAndCloseDatabaseOnly()
        writerLock?.unlock()
        writerLock = nil
    }

    // MARK: - Internals

    private func isPayloadFencedByDeletionBarrier(
        _ payload: MemoryIndexedSourcePayload,
        capturedAtSequence: UInt64?
    ) -> Bool {
        guard let capturedSeq = capturedAtSequence else { return false }
        let key = SourceKey(type: payload.sourceType, id: payload.sourceID)
        if let barrier = sourceDeletionBarrier[key], capturedSeq < barrier {
            return true
        }
        if let retention = globalRetentionCutoffBarrier,
           capturedSeq < retention.sequence {
            let sourceEpoch = (payload.startedAt ?? payload.sourceUpdatedAt).timeIntervalSince1970
            if sourceEpoch < retention.cutoffEpoch {
                return true
            }
        }
        return false
    }

    /// Returns `true` if a newer incremental upsert for `(sourceType, sourceID)` already
    /// committed after `capturedAtSequence`, preventing a stale full-inventory batch or
    /// older incremental fetch from overwriting a newer revision.
    private func isPayloadSupersededByNewerUpsert(
        _ payload: MemoryIndexedSourcePayload,
        capturedAtSequence: UInt64?
    ) -> Bool {
        guard let capturedSeq = capturedAtSequence else { return false }
        let key = SourceKey(type: payload.sourceType, id: payload.sourceID)
        if let lastUpsert = sourceLastUpsertSequence[key], lastUpsert > capturedSeq {
            return true
        }
        return false
    }

    private func fenceReadersAsStaleBestEffort(now: Date = Date()) {
        let priorGen: UInt64
        let lastReconciled: Date?
        let lastInventoryStarted: Date?
        if case .valid(let state) = paths.readControlStateChecked(fileManager: fileManager) {
            priorGen = state.workspaceGeneration
            lastReconciled = state.lastReconciledAt
            lastInventoryStarted = state.lastReconciledInventoryStartedAt
        } else {
            priorGen = 0
            lastReconciled = nil
            lastInventoryStarted = nil
        }
        let nextGen = max(1, priorGen &+ 1)
        let staleControl = MemoryControlState(
            workspaceGeneration: nextGen,
            state: .stale,
            schemaVersion: MemorySchemaConstants.schemaVersion,
            extractorVersion: MemorySchemaConstants.extractorVersion,
            lastReconciledAt: lastReconciled,
            lastReconciledInventoryStartedAt: lastInventoryStarted,
            updatedAt: now
        )
        var didFenceControlState = false
        do {
            try paths.writeControlState(staleControl, fileManager: fileManager)
            didFenceControlState = true
        } catch {
            didFenceControlState = false
        }
        if let db = database {
            try? db.inWriteTransaction {
                try db.writeMetaValue("\(nextGen)", forKey: "workspace_generation")
                try db.writeMetaValue(MemoryIndexState.stale.rawValue, forKey: "state")
                try db.writeMetaValue("1", forKey: "identity_refresh_required")
            }
        }
        if !didFenceControlState {
            try? paths.recordExternalInvalidation(
                sourceType: .meeting,
                sourceID: "identity_refresh_stale_fence",
                at: now,
                fileManager: fileManager
            )
        }
    }

    private func fenceReadersUnavailableOnClearFailure(generation: UInt64, now: Date) {
        let fenced = MemoryControlState(
            workspaceGeneration: generation,
            state: .unavailable,
            schemaVersion: MemorySchemaConstants.schemaVersion,
            extractorVersion: MemorySchemaConstants.extractorVersion,
            lastReconciledAt: nil,
            updatedAt: now
        )
        try? paths.writeControlState(fenced, fileManager: fileManager)
        isSuspendedForWorkspaceClear = true
    }

    private func ensureWriterLock() throws {
        if writerLock != nil { return }
        writerLock = try MemoryWriterFileLock.acquire(paths: paths, fileManager: fileManager)
    }

    private func checkpointAndCloseDatabaseOnly() {
        if let db = database {
            _ = try? db.walCheckpointTruncate()
            db.close()
            database = nil
        }
    }

    private func removeDatabaseFamilyFilesStrict() throws {
        var firstError: Error?
        for url in paths.databaseFamilyURLs {
            guard fileManager.fileExists(atPath: url.path) else { continue }
            do {
                try fileManager.removeItem(at: url)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError {
            throw firstError
        }
    }

    private func removeDirectoryStrict(at url: URL) throws {
        guard fileManager.fileExists(atPath: url.path) else { return }
        try fileManager.removeItem(at: url)
    }

    /// When ANY row in `sources` still has `extractor_version < MemorySchemaConstants.extractorVersion`,
    /// ensures SQLite `meta` stays fenced `.stale`, keeps `meta["extractor_version"]` strictly below
    /// current, and keeps `identity_refresh_required = "1"`. Returns the legacy extractor version when
    /// fenced, or `nil` when zero legacy sources remain.
    /// Must be invoked inside an active write transaction on `db`.
    private static func fenceLegacyExtractorStateIfNeededUnlocked(
        into db: MemorySQLiteDatabase
    ) throws -> Int? {
        guard try db.hasLegacyExtractorSources() else {
            return nil
        }
        let existingExtractor = try db.readMetaValue(forKey: "extractor_version").flatMap(Int.init)
        let legacyVersion: Int
        if let existingExtractor, existingExtractor < MemorySchemaConstants.extractorVersion {
            legacyVersion = existingExtractor
        } else {
            legacyVersion = try db.minimumLegacyExtractorVersion()
            try db.writeMetaValue("\(legacyVersion)", forKey: "extractor_version")
        }
        try db.writeMetaValue("1", forKey: "identity_refresh_required")
        let currentState = try db.readMetaValue(forKey: "state")
        if currentState == nil || currentState == MemoryIndexState.ready.rawValue {
            try db.writeMetaValue(MemoryIndexState.stale.rawValue, forKey: "state")
        }
        return legacyVersion
    }

    private func fenceSidecarAsStaleForLegacySourcesIfNeeded(
        currentControl: MemoryControlState,
        legacyExtractorVersion: Int
    ) throws {
        guard currentControl.state == .ready
            || (currentControl.state == .stale && currentControl.extractorVersion >= MemorySchemaConstants.extractorVersion) else {
            return
        }
        var fenced = currentControl
        fenced.state = .stale
        fenced.extractorVersion = min(legacyExtractorVersion, MemorySchemaConstants.extractorVersion - 1)
        fenced.updatedAt = Date()
        try paths.writeControlState(fenced, fileManager: fileManager)
    }

    @discardableResult
    private func syncControlStateIntoDatabase(
        _ db: MemorySQLiteDatabase,
        control: MemoryControlState
    ) throws -> MemoryControlState {
        var effectiveControl = control
        let legacyExtractorVersion = try db.inWriteTransaction { () -> Int? in
            try db.writeMetaValue("\(MemorySchemaConstants.schemaVersion)", forKey: "schema_version")
            try db.writeMetaValue("\(control.workspaceGeneration)", forKey: "workspace_generation")
            if let lastReconciledAt = control.lastReconciledAt {
                try db.writeMetaValue(Self.isoString(lastReconciledAt), forKey: "last_reconciled_at")
            }
            if let legacyVer = try Self.fenceLegacyExtractorStateIfNeededUnlocked(into: db) {
                let fencedState: MemoryIndexState = (control.state == .ready) ? .stale : control.state
                try db.writeMetaValue(fencedState.rawValue, forKey: "state")
                return legacyVer
            }
            try db.writeMetaValue("\(MemorySchemaConstants.extractorVersion)", forKey: "extractor_version")
            try db.writeMetaValue(control.state.rawValue, forKey: "state")
            return nil
        }
        if let legacyExtractorVersion {
            if effectiveControl.state == .ready {
                effectiveControl.state = .stale
            }
            effectiveControl.extractorVersion = min(legacyExtractorVersion, MemorySchemaConstants.extractorVersion - 1)
            effectiveControl.updatedAt = Date()
            if control.state == .ready
                || (control.state == .stale && control.extractorVersion >= MemorySchemaConstants.extractorVersion)
                || !fileManager.fileExists(atPath: paths.stateURL.path) {
                try paths.writeControlState(effectiveControl, fileManager: fileManager)
            }
        } else if !fileManager.fileExists(atPath: paths.stateURL.path) {
            try paths.writeControlState(effectiveControl, fileManager: fileManager)
        }
        return effectiveControl
    }

    private static func upsertSourceUnlocked(
        _ payload: MemoryIndexedSourcePayload,
        into db: MemorySQLiteDatabase
    ) throws -> (mutated: Bool, identityAffected: Bool) {
        let existing = try db.querySingle(
            "SELECT revision_hash, extractor_version FROM sources WHERE source_type = ? AND source_id = ?;",
            bindings: [.text(payload.sourceType.rawValue), .text(payload.sourceID)]
        ) { stmt -> (String, Int) in
            (
                MemorySQLiteDatabase.columnText(stmt, 0) ?? "",
                Int(MemorySQLiteDatabase.columnInt64(stmt, 1) ?? 0)
            )
        }

        if let existing,
           existing.0 == payload.revisionHash,
           existing.1 == payload.extractorVersion {
            return (false, false)
        }

        let existingHadIdentityRows: Bool
        if existing != nil {
            let hadMention = (try db.querySingle(
                "SELECT EXISTS(SELECT 1 FROM source_mentions WHERE source_type = ? AND source_id = ? LIMIT 1);",
                bindings: [.text(payload.sourceType.rawValue), .text(payload.sourceID)]
            ) { MemorySQLiteDatabase.columnInt64($0, 0) != 0 && MemorySQLiteDatabase.columnInt64($0, 0) != nil }) == true
            if hadMention {
                existingHadIdentityRows = true
            } else {
                existingHadIdentityRows = (try db.querySingle(
                    "SELECT EXISTS(SELECT 1 FROM claim_observations WHERE source_type = ? AND source_id = ? LIMIT 1);",
                    bindings: [.text(payload.sourceType.rawValue), .text(payload.sourceID)]
                ) { MemorySQLiteDatabase.columnInt64($0, 0) != 0 && MemorySQLiteDatabase.columnInt64($0, 0) != nil }) == true
            }
            try db.execute(
                "DELETE FROM sources WHERE source_type = ? AND source_id = ?;",
                bindings: [.text(payload.sourceType.rawValue), .text(payload.sourceID)]
            )
        } else {
            existingHadIdentityRows = false
        }

        try db.execute(
            """
            INSERT INTO sources(
                source_type, source_id, revision_hash, source_updated_at,
                started_at, ended_at, title, app_name, extraction_status, extractor_version
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            bindings: [
                .text(payload.sourceType.rawValue),
                .text(payload.sourceID),
                .text(payload.revisionHash),
                .double(payload.sourceUpdatedAt.timeIntervalSince1970),
                payload.startedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                payload.endedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                .text(payload.title),
                payload.appName.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                .text(payload.extractionStatus),
                .int(Int64(payload.extractorVersion)),
            ]
        )

        for chunk in payload.chunks {
            try db.execute(
                """
                INSERT INTO chunks(
                    source_type, source_id, revision_hash, field_variant, chunk_index,
                    byte_start, byte_end, speaker_key, speaker_label, timestamp_sec, text
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                bindings: [
                    .text(payload.sourceType.rawValue),
                    .text(payload.sourceID),
                    .text(payload.revisionHash),
                    .text(chunk.fieldVariant),
                    .int(Int64(chunk.chunkIndex)),
                    .int(Int64(chunk.byteStart)),
                    .int(Int64(chunk.byteEnd)),
                    chunk.speakerKey.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                    chunk.speakerLabel.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                    chunk.timestampSec.map(MemorySQLiteDatabase.BindValue.double) ?? .null,
                    .text(chunk.text),
                ]
            )
        }

        for mention in payload.mentions {
            try db.execute(
                """
                INSERT INTO source_mentions(
                    source_type, source_id, revision_hash, entity_kind, raw_key,
                    key_origin, display_name, email, domain, role,
                    byte_start, byte_end, timestamp_sec
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                bindings: [
                    .text(payload.sourceType.rawValue),
                    .text(payload.sourceID),
                    .text(payload.revisionHash),
                    .text(mention.entityKind),
                    .text(mention.rawKey),
                    .text(mention.keyOrigin),
                    .text(mention.displayName),
                    mention.email.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                    mention.domain.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                    .text(mention.role),
                    mention.byteStart.map { .int(Int64($0)) } ?? .null,
                    mention.byteEnd.map { .int(Int64($0)) } ?? .null,
                    mention.timestampSec.map(MemorySQLiteDatabase.BindValue.double) ?? .null,
                ]
            )
        }

        for claim in payload.claims {
            try db.execute(
                """
                INSERT INTO claim_observations(
                    source_type, source_id, revision_hash, stable_item_id, kind, origin,
                    text, owner_raw_key, owner_role, counterparty_raw_key, topic_raw_key,
                    due_text, due_at, explicit_completed, field_variant,
                    byte_start, byte_end, speaker_key, timestamp_sec, quote,
                    confidence, observed_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                bindings: [
                    .text(payload.sourceType.rawValue),
                    .text(payload.sourceID),
                    .text(payload.revisionHash),
                    .text(claim.stableItemID),
                    .text(claim.kind),
                    .text(claim.origin),
                    .text(claim.text),
                    claim.ownerRawKey.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                    .text(claim.ownerRole),
                    claim.counterpartyRawKey.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                    claim.topicRawKey.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                    claim.dueText.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                    claim.dueAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                    .int(claim.explicitCompleted ? 1 : 0),
                    .text(claim.fieldVariant),
                    .int(Int64(claim.byteStart)),
                    .int(Int64(claim.byteEnd)),
                    claim.speakerKey.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                    claim.timestampSec.map(MemorySQLiteDatabase.BindValue.double) ?? .null,
                    .text(claim.quote),
                    .double(claim.confidence),
                    .double(claim.observedAt.timeIntervalSince1970),
                ]
            )
        }

        let identityAffected = existingHadIdentityRows || !payload.mentions.isEmpty || !payload.claims.isEmpty
        return (true, identityAffected)
    }

    private static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

/// Long-lived read-only SQLite client (used by both headless `--mcp` and in-app reads).
/// Performs fail-closed control-state, invalidation-sidecar, generation, and inode fencing
/// on EVERY read and reopens automatically if the writer rotated, rebuilt, paused, or cleared.
final class MemoryReadOnlyClient: @unchecked Sendable {

    enum ReadOutcome<T: Sendable>: Sendable {
        case ready(value: T, generation: UInt64)
        case nonReady(state: MemoryIndexState, generation: UInt64, message: String)
    }

    let paths: MemoryStoragePaths
    private let fileManager: FileManager
    private let lock = NSLock()
    private var database: MemorySQLiteDatabase?
    private var observedGeneration: UInt64?
    private var observedInode: UInt64?

    init(paths: MemoryStoragePaths, fileManager: FileManager = .default) {
        self.paths = paths
        self.fileManager = fileManager
    }

    deinit {
        close()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        closeUnlocked()
    }

    func withReadConnection<T: Sendable>(
        _ body: (MemorySQLiteDatabase, [String: String]) throws -> T
    ) -> ReadOutcome<T> {
        lock.lock()
        defer { lock.unlock() }

        let control: MemoryControlState?
        switch paths.readControlStateChecked(fileManager: fileManager) {
        case .missing:
            control = nil
        case .valid(let state):
            control = state
        case .corrupt(let reason):
            closeUnlocked()
            return .nonReady(
                state: .unavailable,
                generation: 0,
                message: "Unified memory control state is unreadable or corrupt: \(reason)"
            )
        }

        let currentGeneration = control?.workspaceGeneration ?? 0

        if let control {
            switch control.state {
            case .paused:
                closeUnlocked()
                return .nonReady(
                    state: .paused,
                    generation: control.workspaceGeneration,
                    message: "Unified memory index is paused. Resume or rebuild it in Privacy settings."
                )
            case .rebuilding:
                closeUnlocked()
                return .nonReady(
                    state: .rebuilding,
                    generation: control.workspaceGeneration,
                    message: "Unified memory index is currently rebuilding. Try again shortly."
                )
            case .clearing:
                closeUnlocked()
                return .nonReady(
                    state: .clearing,
                    generation: control.workspaceGeneration,
                    message: "Unified memory index is being cleared."
                )
            case .unavailable:
                closeUnlocked()
                return .nonReady(
                    state: .unavailable,
                    generation: control.workspaceGeneration,
                    message: "Unified memory index is unavailable."
                )
            case .stale:
                closeUnlocked()
                return .nonReady(
                    state: .stale,
                    generation: control.workspaceGeneration,
                    message: "Unified memory index is stale and requires reconciliation or rebuild."
                )
            case .ready:
                break
            }
        }

        // Check headless external invalidation sidecar (e.g., save_meeting_refinement when GUI was closed)
        // under the shared inode-verified flock (`LOCK_SH`).
        // Compare against `lastReconciledInventoryStartedAt` (never completion time) so a refinement
        // landing mid-inventory stays `.stale` until a pass that STARTED after the refinement completes.
        switch paths.readInvalidationMarkerLocked(fileManager: fileManager) {
        case .missing:
            break
        case .corrupt(let reason):
            closeUnlocked()
            return .nonReady(
                state: .stale,
                generation: currentGeneration,
                message: "Unified memory invalidation marker is unreadable: \(reason)"
            )
        case .unavailable(let reason):
            closeUnlocked()
            return .nonReady(
                state: .unavailable,
                generation: currentGeneration,
                message: "Unified memory invalidation lock is unavailable: \(reason)"
            )
        case .valid(let marker):
            let freshnessAnchor = control?.lastReconciledInventoryStartedAt ?? control?.lastReconciledAt
            if freshnessAnchor == nil || marker.invalidatedAt >= freshnessAnchor! {
                closeUnlocked()
                return .nonReady(
                    state: .stale,
                    generation: currentGeneration,
                    message: "Unified memory index is stale after an external update; awaiting reconciliation."
                )
            }
        }

        guard let currentInode = paths.databaseInode(fileManager: fileManager) else {
            closeUnlocked()
            return .nonReady(
                state: .unavailable,
                generation: currentGeneration,
                message: "Unified memory index has not been built yet for this store."
            )
        }

        if database == nil
            || observedInode != currentInode
            || (control != nil && observedGeneration != control?.workspaceGeneration) {
            closeUnlocked()
            do {
                let opened = try MemorySQLiteDatabase(url: paths.databaseURL, mode: .readOnly, paths: paths)
                self.database = opened
                self.observedInode = currentInode
                self.observedGeneration = control?.workspaceGeneration
            } catch let error as MemoryDatabaseError {
                return .nonReady(
                    state: .unavailable,
                    generation: currentGeneration,
                    message: error.localizedDescription
                )
            } catch {
                return .nonReady(
                    state: .unavailable,
                    generation: currentGeneration,
                    message: error.localizedDescription
                )
            }
        }

        guard let db = database else {
            return .nonReady(
                state: .unavailable,
                generation: currentGeneration,
                message: "Unified memory index is unavailable."
            )
        }

        do {
            var shouldCloseAfterTransaction = false
            let outcome: ReadOutcome<T> = try db.inReadTransaction {
                let meta = try db.readAllMeta()
                let dbGen = meta["workspace_generation"].flatMap(UInt64.init) ?? currentGeneration
                let dbState = meta["state"].flatMap(MemoryIndexState.init(rawValue:)) ?? .ready

                if let control, dbGen != control.workspaceGeneration {
                    shouldCloseAfterTransaction = true
                    return .nonReady(
                        state: .stale,
                        generation: control.workspaceGeneration,
                        message: "Unified memory index generation rotated; retry read."
                    )
                }
                if dbState != .ready {
                    return .nonReady(
                        state: dbState,
                        generation: dbGen,
                        message: "Unified memory index is \(dbState.rawValue)."
                    )
                }
                if meta["identity_refresh_required"] == "1" {
                    return .nonReady(
                        state: .stale,
                        generation: dbGen,
                        message: "Unified memory identity index requires refresh before reads."
                    )
                }
                let dbIdentityVersion = meta["identity_resolver_version"].flatMap(Int.init) ?? 0
                if dbIdentityVersion < MemorySchemaConstants.identityResolverVersion {
                    return .nonReady(
                        state: .stale,
                        generation: dbGen,
                        message: "Unified memory identity index version \(dbIdentityVersion) is older than required version \(MemorySchemaConstants.identityResolverVersion); awaiting reconciliation."
                    )
                }
                if try db.hasLegacyExtractorSources() {
                    return .nonReady(
                        state: .stale,
                        generation: dbGen,
                        message: "Unified memory index contains sources projected by an older extractor version than \(MemorySchemaConstants.extractorVersion); awaiting reconciliation."
                    )
                }
                let dbExtractorVersion = meta["extractor_version"].flatMap(Int.init) ?? 0
                if dbExtractorVersion < MemorySchemaConstants.extractorVersion, try db.hasAnySources() {
                    return .nonReady(
                        state: .stale,
                        generation: dbGen,
                        message: "Unified memory extractor version \(dbExtractorVersion) is older than required version \(MemorySchemaConstants.extractorVersion); awaiting reconciliation."
                    )
                }
                let value = try body(db, meta)
                return .ready(value: value, generation: dbGen)
            }
            if shouldCloseAfterTransaction {
                closeUnlocked()
            }
            return outcome
        } catch let error as MemoryDatabaseError {
            if case .corrupt = error {
                closeUnlocked()
            }
            return .nonReady(
                state: .unavailable,
                generation: currentGeneration,
                message: error.localizedDescription
            )
        } catch {
            return .nonReady(
                state: .unavailable,
                generation: currentGeneration,
                message: error.localizedDescription
            )
        }
    }

    private func closeUnlocked() {
        database?.close()
        database = nil
        observedInode = nil
        observedGeneration = nil
    }
}
