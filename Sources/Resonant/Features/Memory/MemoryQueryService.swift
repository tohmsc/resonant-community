import Foundation

/// Read-only query service for Unified Memory (`memory_search`, `list_commitments`,
/// `memory_status`). Uses `MemoryReadOnlyClient` with per-read generation/inode fencing
/// and NEVER falls back to `WorkspaceQueryEngine.search` when the memory index is
/// unavailable, paused, corrupt, or mid-rebuild.
final class MemoryQueryService: @unchecked Sendable {

    /// Registry of long-lived read-only clients keyed by canonical workspace directory so
    /// headless `--mcp` and in-app reads reuse connections cleanly while still reopening
    /// on generation or inode rotation.
    private final class ReadClientRegistry: @unchecked Sendable {
        static let shared = ReadClientRegistry()
        private let lock = NSLock()
        private var clients: [String: MemoryReadOnlyClient] = [:]

        func client(for paths: MemoryStoragePaths) -> MemoryReadOnlyClient {
            let key = paths.workspaceDirectory.standardizedFileURL.path
            lock.lock()
            defer { lock.unlock() }
            if let existing = clients[key] {
                return existing
            }
            let created = MemoryReadOnlyClient(paths: paths)
            clients[key] = created
            return created
        }

        func evict(paths: MemoryStoragePaths) {
            let key = paths.workspaceDirectory.standardizedFileURL.path
            lock.lock()
            let existing = clients.removeValue(forKey: key)
            lock.unlock()
            existing?.close()
        }
    }

    struct SearchParams: Sendable {
        var query: String
        var sourceTypes: [MemorySourceType]? = nil
        var app: String? = nil
        var speaker: String? = nil
        var from: Date? = nil
        var to: Date? = nil
        var days: Int? = nil
        var limit: Int = 20
    }

    struct CommitmentsParams: Sendable {
        var status: String = "all" // open | drifting | completed | all
        var owner: String = "all"  // me | others | all
        var person: String? = nil
        var days: Int? = nil
        var limit: Int = 50
    }

    let paths: MemoryStoragePaths
    let readClient: MemoryReadOnlyClient
    let overridesStore: MemoryOverridesStore
    let clock: @Sendable () -> Date

    init(
        paths: MemoryStoragePaths,
        readClient: MemoryReadOnlyClient? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.paths = paths
        self.readClient = readClient ?? ReadClientRegistry.shared.client(for: paths)
        self.overridesStore = MemoryOverridesStore(paths: paths)
        self.clock = clock
    }

    static func evictCachedReader(for paths: MemoryStoragePaths) {
        ReadClientRegistry.shared.evict(paths: paths)
    }

    // MARK: - FTS5 Query Literalization

    /// Converts arbitrary user input into a safe FTS5 MATCH expression by splitting into
    /// literal tokens and wrapping each in double quotes (with internal quotes escaped).
    /// Prevents FTS5 syntax characters (`"`, `*`, `-`, `+`, `:`, `^`, `(`, `)`) and
    /// operators (`OR`, `AND`, `NOT`, `NEAR`) from injecting syntax or crashing `MATCH`.
    static func literalizeFTS5Query(_ raw: String) -> (matchExpression: String, tokens: [String])? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var tokens: [String] = []
        var current = ""

        for scalar in trimmed.unicodeScalars {
            let isWordChar = CharacterSet.alphanumerics.contains(scalar)
                || scalar == "_"
                || (scalar == "'" && !current.isEmpty)
            if isWordChar {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                let cleaned = current.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                if !cleaned.isEmpty {
                    tokens.append(cleaned)
                }
                current = ""
            }
        }
        if !current.isEmpty {
            let cleaned = current.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            if !cleaned.isEmpty {
                tokens.append(cleaned)
            }
        }

        // Deduplicate while preserving order, bounded to keep FTS5 query plans fast.
        var seen = Set<String>()
        let uniqueTokens = tokens.filter { token in
            seen.insert(token.lowercased()).inserted
        }.prefix(24)

        guard !uniqueTokens.isEmpty else { return nil }

        let escaped = uniqueTokens.map { token -> String in
            let safe = token.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(safe)\""
        }
        return (escaped.joined(separator: " "), Array(uniqueTokens))
    }

    // MARK: - memory_search

    func search(_ params: SearchParams) -> MemorySearchResponse {
        let rawQuery = params.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundedLimit = max(1, min(params.limit, 100))

        guard let literalized = Self.literalizeFTS5Query(rawQuery) else {
            switch readClient.withReadConnection({ _, _ in () }) {
            case .ready(_, let generation):
                return MemorySearchResponse(
                    status: .ready,
                    workspaceGeneration: generation,
                    query: rawQuery,
                    hits: [],
                    message: "Query contains no searchable terms."
                )
            case .nonReady(let state, let generation, let message):
                return MemorySearchResponse(
                    status: state,
                    workspaceGeneration: generation,
                    query: rawQuery,
                    hits: [],
                    message: message
                )
            }
        }

        let now = clock()
        let lowerTokens = literalized.tokens.map { $0.lowercased() }

        let fromEpoch: Double? = {
            if let from = params.from {
                return from.timeIntervalSince1970
            }
            if let days = params.days, days > 0 {
                return now.addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970
            }
            return nil
        }()
        let toEpoch = params.to?.timeIntervalSince1970

        let outcome = readClient.withReadConnection { db, _ -> [MemorySearchHit] in
            var whereClauses: [String] = ["chunks_fts MATCH ?"]
            var bindings: [MemorySQLiteDatabase.BindValue] = [.text(literalized.matchExpression)]

            if let sourceTypes = params.sourceTypes, !sourceTypes.isEmpty {
                let placeholders = Array(repeating: "?", count: sourceTypes.count).joined(separator: ", ")
                whereClauses.append("chunks.source_type IN (\(placeholders))")
                for st in sourceTypes {
                    bindings.append(.text(st.rawValue))
                }
            }

            if let app = params.app?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
                whereClauses.append("LOWER(COALESCE(sources.app_name, '')) LIKE ?")
                bindings.append(.text("%\(app.lowercased())%"))
            }

            if let speaker = params.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !speaker.isEmpty {
                whereClauses.append("(LOWER(COALESCE(chunks.speaker_label, '')) LIKE ? OR LOWER(COALESCE(chunks.speaker_key, '')) LIKE ?)")
                let pattern = "%\(speaker.lowercased())%"
                bindings.append(.text(pattern))
                bindings.append(.text(pattern))
            }

            if let fromEpoch {
                whereClauses.append("COALESCE(sources.started_at, sources.source_updated_at) >= ?")
                bindings.append(.double(fromEpoch))
            }

            if let toEpoch {
                whereClauses.append("COALESCE(sources.started_at, sources.source_updated_at) <= ?")
                bindings.append(.double(toEpoch))
            }

            let candidateLimit = min(max(boundedLimit * 8, 120), 400)
            bindings.append(.int(Int64(candidateLimit)))

            let sql = """
            SELECT
                chunks.chunk_id,
                chunks.source_type,
                chunks.source_id,
                chunks.revision_hash,
                chunks.field_variant,
                chunks.byte_start,
                chunks.byte_end,
                chunks.speaker_key,
                chunks.speaker_label,
                chunks.timestamp_sec,
                chunks.text,
                sources.title,
                sources.app_name,
                COALESCE(sources.started_at, sources.source_updated_at) AS event_time,
                bm25(chunks_fts) AS rank
            FROM chunks_fts
            JOIN chunks ON chunks.chunk_id = chunks_fts.rowid
            JOIN sources ON sources.source_type = chunks.source_type AND sources.source_id = chunks.source_id
            WHERE \(whereClauses.joined(separator: " AND "))
            ORDER BY bm25(chunks_fts) ASC, COALESCE(sources.started_at, sources.source_updated_at) DESC, chunks.chunk_id ASC
            LIMIT ?;
            """

            struct Candidate {
                let chunkID: Int64
                let hit: MemorySearchHit
            }

            let candidates: [Candidate] = try db.query(sql, bindings: bindings) { stmt in
                let chunkID = MemorySQLiteDatabase.columnInt64(stmt, 0) ?? 0
                let rawType = MemorySQLiteDatabase.columnText(stmt, 1) ?? "dictation"
                let sourceType = MemorySourceType(rawValue: rawType) ?? .dictation
                let sourceID = MemorySQLiteDatabase.columnText(stmt, 2) ?? ""
                let revisionHash = MemorySQLiteDatabase.columnText(stmt, 3) ?? ""
                let fieldVariant = MemorySQLiteDatabase.columnText(stmt, 4) ?? ""
                let byteStart = Int(MemorySQLiteDatabase.columnInt64(stmt, 5) ?? 0)
                let byteEnd = Int(MemorySQLiteDatabase.columnInt64(stmt, 6) ?? 0)
                let speakerKey = MemorySQLiteDatabase.columnText(stmt, 7)
                let speakerLabel = MemorySQLiteDatabase.columnText(stmt, 8)
                let timestampSec = MemorySQLiteDatabase.columnDouble(stmt, 9)
                let text = MemorySQLiteDatabase.columnText(stmt, 10) ?? ""
                let title = MemorySQLiteDatabase.columnText(stmt, 11) ?? ""
                let appName = MemorySQLiteDatabase.columnText(stmt, 12)
                let eventTime = MemorySQLiteDatabase.columnDouble(stmt, 13).map(Date.init(timeIntervalSince1970:))
                let bm25Score = MemorySQLiteDatabase.columnDouble(stmt, 14) ?? 0.0

                // FTS5 bm25() is negative (more negative = stronger match).
                let baseScore = bm25Score < 0 ? -bm25Score : (1.0 / (1.0 + bm25Score))
                let lowerTitle = title.lowercased()
                let titleBoost: Double = (fieldVariant == MemoryFieldVariant.title
                    || lowerTokens.contains(where: { lowerTitle.contains($0) })) ? 0.35 : 0.0
                let recencyBoost: Double = {
                    guard let eventTime else { return 0.0 }
                    let ageDays = max(0.0, now.timeIntervalSince(eventTime) / 86_400.0)
                    return 0.25 / (1.0 + ageDays / 30.0)
                }()
                let combinedScore = baseScore + titleBoost + recencyBoost

                let citation = MemoryCitation(
                    sourceType: sourceType,
                    sourceID: sourceID,
                    fieldVariant: fieldVariant,
                    revisionHash: revisionHash,
                    byteStart: byteStart,
                    byteEnd: byteEnd,
                    speakerKey: speakerKey,
                    timestampSec: timestampSec
                )
                let quote = Self.boundedQuote(text, maxChars: 400)
                let hit = MemorySearchHit(
                    sourceType: sourceType,
                    sourceID: sourceID,
                    title: title,
                    appName: appName,
                    speakerLabel: speakerLabel,
                    startedAt: eventTime,
                    bm25Score: bm25Score,
                    combinedScore: combinedScore,
                    quote: quote,
                    citation: citation
                )
                return Candidate(chunkID: chunkID, hit: hit)
            }

            let ranked = candidates.sorted { lhs, rhs in
                if abs(lhs.hit.combinedScore - rhs.hit.combinedScore) > 1e-9 {
                    return lhs.hit.combinedScore > rhs.hit.combinedScore
                }
                if abs(lhs.hit.bm25Score - rhs.hit.bm25Score) > 1e-9 {
                    return lhs.hit.bm25Score < rhs.hit.bm25Score
                }
                let lhsTime = lhs.hit.startedAt?.timeIntervalSince1970 ?? 0
                let rhsTime = rhs.hit.startedAt?.timeIntervalSince1970 ?? 0
                if lhsTime != rhsTime {
                    return lhsTime > rhsTime
                }
                return lhs.chunkID < rhs.chunkID
            }

            return Array(ranked.prefix(boundedLimit).map(\.hit))
        }

        switch outcome {
        case .ready(let hits, let generation):
            return MemorySearchResponse(
                status: .ready,
                workspaceGeneration: generation,
                query: rawQuery,
                hits: hits,
                message: nil
            )
        case .nonReady(let state, let generation, let message):
            return MemorySearchResponse(
                status: state,
                workspaceGeneration: generation,
                query: rawQuery,
                hits: [],
                message: message
            )
        }
    }

    // MARK: - list_commitments

    func listCommitments(_ params: CommitmentsParams = CommitmentsParams()) -> MemoryCommitmentsResponse {
        let now = clock()
        let boundedLimit = max(1, min(params.limit, 200))
        let normalizedStatus = params.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedOwner = params.owner.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedPerson = params.person?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let dismissedKeys = overridesStore.load().dismissedCommitmentKeys

        let minObservedEpoch: Double? = {
            guard let days = params.days, days > 0 else { return nil }
            return now.addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970
        }()

        let nowEpoch = now.timeIntervalSince1970
        let driftCutoffEpoch = nowEpoch - MemorySchemaConstants.driftThresholdSeconds

        let outcome = readClient.withReadConnection { db, _ -> [MemoryCommitmentItem] in
            var whereClauses: [String] = ["c.kind = 'commitment'"]
            var bindings: [MemorySQLiteDatabase.BindValue] = []

            if normalizedStatus == "completed" {
                whereClauses.append("c.explicit_completed = 1")
            } else if normalizedStatus == "drifting" {
                whereClauses.append("c.explicit_completed = 0 AND ((c.due_at IS NOT NULL AND c.due_at < ?) OR c.observed_at < ?)")
                bindings.append(.double(nowEpoch))
                bindings.append(.double(driftCutoffEpoch))
            } else if normalizedStatus == "open" {
                whereClauses.append("c.explicit_completed = 0 AND (c.due_at IS NULL OR c.due_at >= ?) AND c.observed_at >= ?")
                bindings.append(.double(nowEpoch))
                bindings.append(.double(driftCutoffEpoch))
            }

            if normalizedOwner == "me" {
                whereClauses.append("c.owner_role = 'me'")
            } else if normalizedOwner == "others" || normalizedOwner == "other" {
                whereClauses.append("c.owner_role != 'me'")
            }

            if let minObservedEpoch {
                whereClauses.append("c.observed_at >= ?")
                bindings.append(.double(minObservedEpoch))
            }

            if let person = normalizedPerson, !person.isEmpty {
                let pattern = "%\(person)%"
                whereClauses.append("""
                (
                    LOWER(COALESCE(c.owner_raw_key, '')) LIKE ?
                    OR LOWER(COALESCE(c.counterparty_raw_key, '')) LIKE ?
                    OR EXISTS (
                        SELECT 1 FROM source_mentions m
                        WHERE m.source_type = c.source_type
                          AND m.source_id = c.source_id
                          AND (
                              LOWER(m.display_name) LIKE ?
                              OR LOWER(COALESCE(m.email, '')) LIKE ?
                              OR LOWER(m.raw_key) LIKE ?
                          )
                    )
                )
                """)
                bindings.append(contentsOf: Array(repeating: .text(pattern), count: 5))
            }

            // Paginate cleanly in bounded SQLite batches until `boundedLimit` non-dismissed
            // rows are collected or exhausted, so arbitrary numbers of dismissed commitments
            // (e.g., 1,000+) can never hide an active commitment further down the table.
            let pageSize = min(max(boundedLimit * 2, 100), 500)
            let sql = """
            SELECT
                c.source_type,
                c.source_id,
                c.revision_hash,
                c.stable_item_id,
                c.text,
                c.owner_raw_key,
                c.owner_role,
                c.counterparty_raw_key,
                c.due_text,
                c.due_at,
                c.explicit_completed,
                c.field_variant,
                c.byte_start,
                c.byte_end,
                c.speaker_key,
                c.timestamp_sec,
                c.quote,
                c.observed_at,
                COALESCE(s.title, '') AS source_title,
                (
                    SELECT m.display_name
                    FROM source_mentions m
                    WHERE m.source_type = c.source_type
                      AND m.source_id = c.source_id
                      AND m.raw_key = c.owner_raw_key
                    LIMIT 1
                ) AS owner_display_name
            FROM claim_observations c
            JOIN sources s ON s.source_type = c.source_type AND s.source_id = c.source_id
            WHERE \(whereClauses.joined(separator: " AND "))
            ORDER BY c.observed_at DESC, c.obs_id ASC
            LIMIT ? OFFSET ?;
            """

            var filtered: [MemoryCommitmentItem] = []
            filtered.reserveCapacity(boundedLimit)
            var offset = 0

            while filtered.count < boundedLimit {
                let pageBindings = bindings + [.int(Int64(pageSize)), .int(Int64(offset))]
                let pageRows: [MemoryCommitmentItem] = try db.query(sql, bindings: pageBindings) { stmt in
                    let rawType = MemorySQLiteDatabase.columnText(stmt, 0) ?? "meeting"
                    let sourceType = MemorySourceType(rawValue: rawType) ?? .meeting
                    let sourceID = MemorySQLiteDatabase.columnText(stmt, 1) ?? ""
                    let revisionHash = MemorySQLiteDatabase.columnText(stmt, 2) ?? ""
                    let stableItemID = MemorySQLiteDatabase.columnText(stmt, 3) ?? ""
                    let text = MemorySQLiteDatabase.columnText(stmt, 4) ?? ""
                    let ownerRawKey = MemorySQLiteDatabase.columnText(stmt, 5)
                    let ownerRole = MemorySQLiteDatabase.columnText(stmt, 6) ?? "me"
                    let dueText = MemorySQLiteDatabase.columnText(stmt, 8)
                    let dueAt = MemorySQLiteDatabase.columnDouble(stmt, 9).map(Date.init(timeIntervalSince1970:))
                    let explicitCompleted = (MemorySQLiteDatabase.columnInt64(stmt, 10) ?? 0) != 0
                    let fieldVariant = MemorySQLiteDatabase.columnText(stmt, 11) ?? MemoryFieldVariant.actionItem
                    let byteStart = Int(MemorySQLiteDatabase.columnInt64(stmt, 12) ?? 0)
                    let byteEnd = Int(MemorySQLiteDatabase.columnInt64(stmt, 13) ?? 0)
                    let speakerKey = MemorySQLiteDatabase.columnText(stmt, 14)
                    let timestampSec = MemorySQLiteDatabase.columnDouble(stmt, 15)
                    let quote = MemorySQLiteDatabase.columnText(stmt, 16) ?? text
                    let observedAt = Date(timeIntervalSince1970: MemorySQLiteDatabase.columnDouble(stmt, 17) ?? 0)
                    let sourceTitle = MemorySQLiteDatabase.columnText(stmt, 18) ?? ""
                    let ownerDisplayName = MemorySQLiteDatabase.columnText(stmt, 19)
                        ?? Self.readableName(fromRawKey: ownerRawKey)

                    let computedStatus = Self.computeClaimStatus(
                        explicitCompleted: explicitCompleted,
                        dueAt: dueAt,
                        observedAt: observedAt,
                        now: now
                    )
                    let ageDays = max(0, Int(floor(now.timeIntervalSince(observedAt) / 86_400.0)))

                    let citation = MemoryCitation(
                        sourceType: sourceType,
                        sourceID: sourceID,
                        fieldVariant: fieldVariant,
                        revisionHash: revisionHash,
                        byteStart: byteStart,
                        byteEnd: byteEnd,
                        speakerKey: speakerKey,
                        timestampSec: timestampSec
                    )

                    return MemoryCommitmentItem(
                        stableItemID: stableItemID,
                        text: text,
                        status: computedStatus,
                        ownerRole: ownerRole,
                        ownerRawKey: ownerRawKey,
                        ownerDisplayName: ownerDisplayName,
                        dueText: dueText,
                        dueAt: dueAt,
                        observedAt: observedAt,
                        ageDays: ageDays,
                        sourceTitle: sourceTitle,
                        quote: quote,
                        citation: citation
                    )
                }

                for item in pageRows {
                    if dismissedKeys.contains(item.stableItemID) {
                        continue
                    }
                    if normalizedStatus != "all" && !normalizedStatus.isEmpty {
                        guard item.status.rawValue == normalizedStatus else { continue }
                    }
                    filtered.append(item)
                    if filtered.count >= boundedLimit {
                        break
                    }
                }

                if pageRows.count < pageSize {
                    break
                }
                offset += pageRows.count
            }
            return filtered
        }

        switch outcome {
        case .ready(let items, let generation):
            return MemoryCommitmentsResponse(
                status: .ready,
                workspaceGeneration: generation,
                commitments: items,
                message: nil
            )
        case .nonReady(let state, let generation, let message):
            return MemoryCommitmentsResponse(
                status: state,
                workspaceGeneration: generation,
                commitments: [],
                message: message
            )
        }
    }

    // MARK: - memory_status

    func status() -> MemoryStatusSnapshot {
        let now = clock()
        let overrides = overridesStore.load()
        let control = paths.readControlState()

        let outcome = readClient.withReadConnection { db, meta -> MemoryStatusSnapshot in
            let schemaVersion = meta["schema_version"].flatMap(Int.init) ?? MemorySchemaConstants.schemaVersion
            let extractorVersion = meta["extractor_version"].flatMap(Int.init) ?? MemorySchemaConstants.extractorVersion
            let generation = meta["workspace_generation"].flatMap(UInt64.init) ?? (control?.workspaceGeneration ?? 0)
            let lastReconciled = meta["last_reconciled_at"].flatMap(Self.parseISO) ?? control?.lastReconciledAt

            var meetingCount = 0
            var dictationCount = 0
            var memoCount = 0
            let sourceRows = try db.query(
                "SELECT source_type, COUNT(*) FROM sources GROUP BY source_type;"
            ) { stmt -> (String, Int) in
                (
                    MemorySQLiteDatabase.columnText(stmt, 0) ?? "",
                    Int(MemorySQLiteDatabase.columnInt64(stmt, 1) ?? 0)
                )
            }
            for (type, count) in sourceRows {
                switch type {
                case MemorySourceType.meeting.rawValue: meetingCount = count
                case MemorySourceType.dictation.rawValue: dictationCount = count
                case MemorySourceType.memo.rawValue: memoCount = count
                default: break
                }
            }

            let chunkCount = try db.querySingle("SELECT COUNT(*) FROM chunks;") {
                Int(MemorySQLiteDatabase.columnInt64($0, 0) ?? 0)
            } ?? 0

            let mentionCount = try db.querySingle("SELECT COUNT(*) FROM source_mentions;") {
                Int(MemorySQLiteDatabase.columnInt64($0, 0) ?? 0)
            } ?? 0

            var openClaims = 0
            var driftingClaims = 0
            var completedClaims = 0
            let claimRows = try db.query(
                "SELECT stable_item_id, explicit_completed, due_at, observed_at FROM claim_observations WHERE kind = 'commitment';"
            ) { stmt -> (String, Bool, Date?, Date) in
                (
                    MemorySQLiteDatabase.columnText(stmt, 0) ?? "",
                    (MemorySQLiteDatabase.columnInt64(stmt, 1) ?? 0) != 0,
                    MemorySQLiteDatabase.columnDouble(stmt, 2).map(Date.init(timeIntervalSince1970:)),
                    Date(timeIntervalSince1970: MemorySQLiteDatabase.columnDouble(stmt, 3) ?? 0)
                )
            }
            for (stableID, completed, dueAt, observedAt) in claimRows {
                if overrides.dismissedCommitmentKeys.contains(stableID) { continue }
                switch Self.computeClaimStatus(
                    explicitCompleted: completed,
                    dueAt: dueAt,
                    observedAt: observedAt,
                    now: now
                ) {
                case .open: openClaims += 1
                case .drifting: driftingClaims += 1
                case .completed: completedClaims += 1
                }
            }

            let extractionStatuses = try db.query("SELECT DISTINCT extraction_status FROM sources;") { stmt in
                (MemorySQLiteDatabase.columnText(stmt, 0) ?? "deterministic").lowercased()
            }
            let nonEmptyStatuses = Set(extractionStatuses.filter { !$0.isEmpty })
            let detectedCoverageMode: String
            if nonEmptyStatuses.isEmpty || nonEmptyStatuses == ["deterministic"] {
                detectedCoverageMode = MemorySchemaConstants.coverageModeDeterministicOnly
            } else if nonEmptyStatuses == ["enriched"] {
                detectedCoverageMode = MemorySchemaConstants.coverageModeEnriched
            } else {
                detectedCoverageMode = MemorySchemaConstants.coverageModeMixed
            }

            return MemoryStatusSnapshot(
                state: .ready,
                workspaceGeneration: generation,
                schemaVersion: schemaVersion,
                extractorVersion: extractorVersion,
                countsBySourceType: .init(
                    meeting: meetingCount,
                    dictation: dictationCount,
                    memo: memoCount
                ),
                chunkCount: chunkCount,
                mentionCount: mentionCount,
                claimCounts: .init(
                    total: openClaims + driftingClaims + completedClaims,
                    open: openClaims,
                    drifting: driftingClaims,
                    completed: completedClaims
                ),
                lastReconciledAt: lastReconciled,
                coverageMode: detectedCoverageMode,
                dismissedCommitmentCount: overrides.dismissedCommitmentKeys.count,
                message: nil
            )
        }

        switch outcome {
        case .ready(let snapshot, _):
            return snapshot
        case .nonReady(let state, let generation, let message):
            return MemoryStatusSnapshot(
                state: state,
                workspaceGeneration: generation,
                schemaVersion: control?.schemaVersion ?? MemorySchemaConstants.schemaVersion,
                extractorVersion: control?.extractorVersion ?? MemorySchemaConstants.extractorVersion,
                countsBySourceType: .init(meeting: 0, dictation: 0, memo: 0),
                chunkCount: 0,
                mentionCount: 0,
                claimCounts: .init(total: 0, open: 0, drifting: 0, completed: 0),
                lastReconciledAt: control?.lastReconciledAt,
                coverageMode: MemorySchemaConstants.coverageModeDeterministicOnly,
                dismissedCommitmentCount: overrides.dismissedCommitmentKeys.count,
                message: message
            )
        }
    }

    // MARK: - Read-Time Drift Calculation

    static func computeClaimStatus(
        explicitCompleted: Bool,
        dueAt: Date?,
        observedAt: Date,
        now: Date
    ) -> MemoryClaimStatus {
        if explicitCompleted {
            return .completed
        }
        if let dueAt, dueAt < now {
            return .drifting
        }
        if now.timeIntervalSince(observedAt) > MemorySchemaConstants.driftThresholdSeconds {
            return .drifting
        }
        return .open
    }

    // MARK: - Helpers

    static func boundedQuote(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        return String(text.prefix(maxChars)) + "…"
    }

    static func readableName(fromRawKey rawKey: String?) -> String? {
        guard let rawKey, !rawKey.isEmpty else { return nil }
        if rawKey == "self" { return "You" }
        if rawKey == "unknown" { return "Unknown" }
        if rawKey.hasPrefix("email:") { return String(rawKey.dropFirst("email:".count)) }
        if rawKey.hasPrefix("name:") { return String(rawKey.dropFirst("name:".count)) }
        if rawKey.hasPrefix("slack:") { return String(rawKey.dropFirst("slack:".count)) }
        return rawKey
    }

    static func parseISO(_ raw: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = withFractional.date(from: raw) {
            return parsed
        }
        return ISO8601DateFormatter().date(from: raw)
    }
}
