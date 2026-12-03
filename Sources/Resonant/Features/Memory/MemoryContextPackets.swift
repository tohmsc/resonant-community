import Foundation

/// Canonical JSON serialization and strict citation-first UTF-8 byte budget enforcement
/// for bounded Unified Memory context packets (`get_person_brief`, `get_topic_context`).
enum MemoryContextPacketSerializer {

    static let maxEchoedQueryBytes = 200
    static let maxEchoedEntityIDBytes = 200

    static func clampBudget(requestedMaxTokens: Int?) -> (tokens: Int, bytes: Int) {
        let raw = requestedMaxTokens ?? MemorySchemaConstants.defaultPacketMaxTokens
        let tokens = max(
            MemorySchemaConstants.minPacketMaxTokens,
            min(raw, MemorySchemaConstants.hardPacketMaxTokens)
        )
        return (tokens: tokens, bytes: tokens * MemorySchemaConstants.conservativeBytesPerToken)
    }

    static func encodeCompactJSON(_ value: JSONValue) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    static func serializedByteCount(_ value: JSONValue) -> Int {
        encodeCompactJSON(value).count
    }

    /// Mathematically proven upper bound on byte-level BPE token count for arbitrary UTF-8 text.
    ///
    /// For every byte-level BPE tokenizer (`cl100k_base`, `o200k_base`, Claude, Gemini, Llama 3,
    /// Apple), every UTF-8 byte produces at most one token (`actualBPETokens(s) <= s.utf8.count`),
    /// including adversarial mixed letter/digit runs (`"a1b2..."`), dense punctuation, CJK, and emoji.
    static func provenUpperBoundTokenCount(forUTF8String string: String) -> Int {
        string.utf8.count
    }

    static func provenUpperBoundTokenCount(for data: Data) -> Int {
        data.count
    }

    static func conservativeTokenCount(forUTF8String string: String) -> Int {
        provenUpperBoundTokenCount(forUTF8String: string)
    }

    static func conservativeTokenCount(for data: Data) -> Int {
        provenUpperBoundTokenCount(for: data)
    }

    static func measureSerialized(_ value: JSONValue) -> (bytes: Int, tokens: Int) {
        let data = encodeCompactJSON(value)
        let count = data.count
        return (bytes: count, tokens: count)
    }

    /// Truncates `value` strictly to `<= maxBytes` UTF-8 bytes on a valid scalar boundary,
    /// appending `"…"` when trimmed (when `maxBytes >= 3`).
    static func truncateUTF8(_ value: String, maxBytes: Int) -> (text: String, wasTruncated: Bool) {
        guard value.utf8.count > maxBytes else {
            return (value, false)
        }
        guard maxBytes >= 3 else {
            return ("", true)
        }
        let ellipsis = "…" // 3 UTF-8 bytes
        let budget = maxBytes - ellipsis.utf8.count
        var result = ""
        var used = 0
        for scalar in value.unicodeScalars {
            let scalarLen = scalar.utf8.count
            if used + scalarLen > budget {
                break
            }
            result.unicodeScalars.append(scalar)
            used += scalarLen
        }
        return (result + ellipsis, true)
    }

    static func jsonValue(for response: MemoryPersonBriefResponse) -> JSONValue {
        let iso = ISO8601DateFormatter()
        var payload: [String: JSONValue] = [
            "status": .string(response.status.rawValue),
            "workspace_generation": .int(Int(response.workspaceGeneration)),
            "resolution_status": .string(response.resolutionStatus.rawValue),
            "query": .string(response.query),
            "entity_id": optionalString(response.person?.entityID ?? response.requestedEntityID),
            "coverage_mode": .string(response.coverageMode),
            "coverage_note": .string(response.coverageNote),
            "untrusted_source_data": .bool(true),
            "content_safety": .string(MemorySchemaConstants.untrustedQuoteContentSafety),
            "person": response.person.map { resolvedEntityJSON($0, iso: iso) } ?? .null,
            "ambiguity_candidates": .array(response.ambiguityCandidates.map { personCandidateJSON($0, iso: iso) }),
            "commitments": .array(response.commitments.map { commitmentJSON($0, iso: iso) }),
            "excerpts": .array(response.excerpts.map { excerptJSON($0, iso: iso) }),
            "related_ambiguous_mentions": .array(response.relatedAmbiguousMentions.map { personCandidateJSON($0, iso: iso) }),
            "budget_tokens": .int(response.budget.budgetTokens),
            "budget_bytes": .int(response.budget.budgetBytes),
            "serialized_bytes": .int(response.budget.serializedBytes),
            "truncated": .bool(response.budget.truncated),
            "omitted_count": .int(response.budget.omittedCount),
        ]
        if let message = response.message {
            payload["message"] = .string(message)
        }
        return .object(payload)
    }

    static func jsonValue(for response: MemoryTopicContextResponse) -> JSONValue {
        let iso = ISO8601DateFormatter()
        var payload: [String: JSONValue] = [
            "status": .string(response.status.rawValue),
            "workspace_generation": .int(Int(response.workspaceGeneration)),
            "resolution_status": .string(response.resolutionStatus.rawValue),
            "query": .string(response.query),
            "coverage_mode": .string(response.coverageMode),
            "coverage_note": .string(response.coverageNote),
            "untrusted_source_data": .bool(true),
            "content_safety": .string(MemorySchemaConstants.untrustedQuoteContentSafety),
            "matched_entities": .array(response.matchedEntities.map { topicEntityJSON($0, iso: iso) }),
            "related_people": .array(response.relatedPeople.map { personCandidateJSON($0, iso: iso) }),
            "commitments": .array(response.commitments.map { commitmentJSON($0, iso: iso) }),
            "excerpts": .array(response.excerpts.map { excerptJSON($0, iso: iso) }),
            "budget_tokens": .int(response.budget.budgetTokens),
            "budget_bytes": .int(response.budget.budgetBytes),
            "serialized_bytes": .int(response.budget.serializedBytes),
            "truncated": .bool(response.budget.truncated),
            "omitted_count": .int(response.budget.omittedCount),
        ]
        if let message = response.message {
            payload["message"] = .string(message)
        }
        return .object(payload)
    }

    static func citationJSON(_ citation: MemoryCitation) -> JSONValue {
        var obj: [String: JSONValue] = [
            "source_type": .string(citation.sourceType.rawValue),
            "source_id": .string(citation.sourceID),
            "field_variant": .string(citation.fieldVariant),
            "revision_hash": .string(citation.revisionHash),
            "byte_start": .int(citation.byteStart),
            "byte_end": .int(citation.byteEnd),
        ]
        if let speakerKey = citation.speakerKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !speakerKey.isEmpty {
            obj["speaker_key"] = .string(speakerKey)
        }
        if let ts = citation.timestampSec {
            obj["timestamp_sec"] = .double(ts)
        }
        return .object(obj)
    }

    private static func resolvedEntityJSON(_ entity: MemoryResolvedEntity, iso: ISO8601DateFormatter) -> JSONValue {
        var obj: [String: JSONValue] = [
            "entity_id": .string(entity.entityID),
            "entity_kind": .string(entity.entityKind),
            "display_name": .string(entity.displayName),
            "primary_key_origin": .string(entity.primaryKeyOrigin),
            "roles": .array(entity.roles.map(JSONValue.string)),
            "mention_count": .int(entity.mentionCount),
            "source_count": .int(entity.sourceCount),
            "aliases": .array(entity.aliases.map { alias in
                var aliasObj: [String: JSONValue] = [
                    "alias_text": .string(alias.aliasText),
                    "key_origin": .string(alias.keyOrigin),
                    "mention_count": .int(alias.mentionCount),
                    "source_count": .int(alias.sourceCount),
                ]
                if alias.rawKey != entity.canonicalKey {
                    aliasObj["raw_key"] = .string(alias.rawKey)
                }
                if alias.aliasNormalized != alias.aliasText.lowercased() {
                    aliasObj["alias_normalized"] = .string(alias.aliasNormalized)
                }
                if let email = alias.email?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !email.isEmpty,
                   email != entity.email {
                    aliasObj["email"] = .string(email)
                }
                if let domain = alias.domain?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !domain.isEmpty,
                   domain != entity.domain {
                    aliasObj["domain"] = .string(domain)
                }
                return .object(aliasObj)
            }),
        ]
        if "\(entity.entityKind):\(entity.canonicalKey)" != entity.entityID {
            obj["canonical_key"] = .string(entity.canonicalKey)
        }
        if entity.keyOrigins.count > 1 || entity.keyOrigins.first != entity.primaryKeyOrigin {
            obj["key_origins"] = .array(entity.keyOrigins.map(JSONValue.string))
        }
        if let email = entity.email?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
            obj["email"] = .string(email)
        }
        if let domain = entity.domain?.trimmingCharacters(in: .whitespacesAndNewlines), !domain.isEmpty {
            obj["domain"] = .string(domain)
        }
        if let seen = entity.lastSeenAt {
            obj["last_seen_at"] = .string(iso.string(from: seen))
        }
        return .object(obj)
    }

    private static func personCandidateJSON(_ candidate: MemoryPersonCandidate, iso: ISO8601DateFormatter) -> JSONValue {
        var obj: [String: JSONValue] = [
            "entity_id": .string(candidate.entityID),
            "display_name": .string(candidate.displayName),
            "key_origins": .array(candidate.keyOrigins.map(JSONValue.string)),
            "mention_count": .int(candidate.mentionCount),
            "source_count": .int(candidate.sourceCount),
        ]
        if let email = candidate.email?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
            obj["email"] = .string(email)
        } else if let domain = candidate.domain?.trimmingCharacters(in: .whitespacesAndNewlines), !domain.isEmpty {
            obj["domain"] = .string(domain)
        }
        if let seen = candidate.lastSeenAt {
            obj["last_seen_at"] = .string(iso.string(from: seen))
        }
        return .object(obj)
    }

    private static func topicEntityJSON(_ entity: MemoryTopicEntitySummary, iso: ISO8601DateFormatter) -> JSONValue {
        var obj: [String: JSONValue] = [
            "entity_id": .string(entity.entityID),
            "entity_kind": .string(entity.entityKind),
            "display_name": .string(entity.displayName),
            "key_origins": .array(entity.keyOrigins.map(JSONValue.string)),
            "mention_count": .int(entity.mentionCount),
            "source_count": .int(entity.sourceCount),
        ]
        if let seen = entity.lastSeenAt {
            obj["last_seen_at"] = .string(iso.string(from: seen))
        }
        return .object(obj)
    }

    private static func commitmentJSON(_ item: MemoryCommitmentItem, iso: ISO8601DateFormatter) -> JSONValue {
        var obj: [String: JSONValue] = [
            "stable_item_id": .string(item.stableItemID),
            "text": .string(item.text),
            "status": .string(item.status.rawValue),
            "owner_role": .string(item.ownerRole),
            "observed_at": .string(iso.string(from: item.observedAt)),
            "age_days": .int(item.ageDays),
            "source_title": .string(item.sourceTitle),
            "citation": citationJSON(item.citation),
        ]
        if item.quote != item.text, !item.quote.isEmpty {
            obj["quote"] = .string(item.quote)
        }
        if let ownerDisplay = item.ownerDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines), !ownerDisplay.isEmpty {
            obj["owner_display_name"] = .string(ownerDisplay)
        } else if let ownerRawKey = item.ownerRawKey?.trimmingCharacters(in: .whitespacesAndNewlines), !ownerRawKey.isEmpty {
            obj["owner_raw_key"] = .string(ownerRawKey)
        }
        if let dueText = item.dueText?.trimmingCharacters(in: .whitespacesAndNewlines), !dueText.isEmpty {
            obj["due_text"] = .string(dueText)
        }
        if let dueAt = item.dueAt {
            obj["due_at"] = .string(iso.string(from: dueAt))
        }
        return .object(obj)
    }

    private static func excerptJSON(_ excerpt: MemoryCitedExcerpt, iso: ISO8601DateFormatter) -> JSONValue {
        var obj: [String: JSONValue] = [
            "title": .string(excerpt.title),
            "quote": .string(excerpt.quote),
            "citation": citationJSON(excerpt.citation),
        ]
        if let appName = excerpt.appName?.trimmingCharacters(in: .whitespacesAndNewlines), !appName.isEmpty {
            obj["app_name"] = .string(appName)
        }
        if let speaker = excerpt.speakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !speaker.isEmpty {
            obj["speaker_label"] = .string(speaker)
        }
        if let startedAt = excerpt.startedAt {
            obj["started_at"] = .string(iso.string(from: startedAt))
        }
        return .object(obj)
    }

    private static func optionalString(_ value: String?) -> JSONValue {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return .null
        }
        return .string(trimmed)
    }
}

// MARK: - MemoryQueryService Context Packet Methods

extension MemoryQueryService {

    struct PersonBriefParams: Sendable {
        var query: String = ""
        var entityID: String? = nil
        var maxTokens: Int? = nil
        var limit: Int = 20
        var days: Int? = nil
        var from: Date? = nil
        var to: Date? = nil
    }

    struct TopicContextParams: Sendable {
        var query: String
        var maxTokens: Int? = nil
        var limit: Int = 20
        var days: Int? = nil
        var from: Date? = nil
        var to: Date? = nil
    }

    func getPersonBrief(
        query: String,
        entityId: String? = nil,
        maxTokens: Int? = nil,
        limit: Int? = nil,
        citationResolver: MemoryCitationResolver? = nil
    ) async -> MemoryPersonBriefResponse {
        await getPersonBrief(
            PersonBriefParams(
                query: query,
                entityID: entityId,
                maxTokens: maxTokens,
                limit: limit ?? 20
            ),
            citationResolver: citationResolver
        )
    }

    func getTopicContext(
        query: String,
        maxTokens: Int? = nil,
        limit: Int? = nil,
        citationResolver: MemoryCitationResolver? = nil
    ) async -> MemoryTopicContextResponse {
        await getTopicContext(
            TopicContextParams(
                query: query,
                maxTokens: maxTokens,
                limit: limit ?? 20
            ),
            citationResolver: citationResolver
        )
    }

    // MARK: - get_person_brief

    func getPersonBrief(
        _ params: PersonBriefParams,
        citationResolver: MemoryCitationResolver? = nil
    ) async -> MemoryPersonBriefResponse {
        let trimmedQuery = params.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let (echoedQuery, queryTruncated) = MemoryContextPacketSerializer.truncateUTF8(
            trimmedQuery,
            maxBytes: MemoryContextPacketSerializer.maxEchoedQueryBytes
        )
        let trimmedEntityID = params.entityID?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyPacketString
        let echoedEntityResult: (text: String?, wasTruncated: Bool) = {
            guard let id = trimmedEntityID else { return (nil, false) }
            let clipped = MemoryContextPacketSerializer.truncateUTF8(
                id,
                maxBytes: MemoryContextPacketSerializer.maxEchoedEntityIDBytes
            )
            return (clipped.text, clipped.wasTruncated)
        }()
        let initialEnvelopeTrimmed = queryTruncated || echoedEntityResult.wasTruncated
        let boundedLimit = max(1, min(params.limit, 100))
        let (budgetTokens, budgetBytes) = MemoryContextPacketSerializer.clampBudget(requestedMaxTokens: params.maxTokens)

        // Fail closed when live source citation verification is unavailable: never serve
        // unverified commitments, excerpts, or person dossiers.
        guard let citationResolver else {
            let detail = "Live source citation verification is unavailable."
            return finalizePersonBrief(
                status: .unavailable,
                generation: 0,
                resolutionStatus: .unavailable,
                query: echoedQuery,
                requestedEntityID: echoedEntityResult.text,
                coverageMode: MemorySchemaConstants.coverageModeDeterministicOnly,
                coverageNote: "citation_verification_unavailable",
                person: nil,
                ambiguityCandidates: [],
                commitments: [],
                excerpts: [],
                relatedAmbiguousMentions: [],
                budgetTokens: budgetTokens,
                budgetBytes: budgetBytes,
                message: detail,
                initialTrimmed: initialEnvelopeTrimmed
            )
        }

        let now = clock()
        let dismissedKeys = overridesStore.load().dismissedCommitmentKeys

        let fromEpoch: Double? = {
            if let from = params.from { return from.timeIntervalSince1970 }
            if let days = params.days, days > 0 {
                return now.addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970
            }
            return nil
        }()
        let toEpoch = params.to?.timeIntervalSince1970

        struct PersonDBRead: Sendable {
            let coverageMode: String
            let sourceExtractionStatus: [SourceIdentifier: String]
            let entitySources: Set<SourceIdentifier>
            let resolutionStatus: MemoryResolutionStatus
            let person: MemoryResolvedEntity?
            let ambiguityCandidates: [MemoryPersonCandidate]
            let rawCommitments: [MemoryCommitmentItem]
            let rawExcerpts: [MemoryCitedExcerpt]
            let relatedAmbiguousMentions: [MemoryPersonCandidate]
        }

        let outcome = readClient.withReadConnection { db, _ -> PersonDBRead in
            let coverageMode = try Self.detectCoverageMode(in: db)
            guard try Self.hasTable("resolved_entities", in: db) else {
                throw MemoryDatabaseError.sqliteError(
                    code: 1,
                    message: "Memory index schema requires migration/rebuild before identity resolution."
                )
            }

            let allPeople = try Self.loadResolvedEntities(kind: MemoryEntityKind.person.rawValue, in: db)

            let matchedPeople: [MemoryResolvedEntity]
            if let requestedID = trimmedEntityID {
                let lowerID = requestedID.lowercased()
                matchedPeople = allPeople.filter { $0.entityID.lowercased() == lowerID }
            } else if trimmedQuery.isEmpty {
                matchedPeople = []
            } else {
                matchedPeople = Self.matchPersonEntities(query: trimmedQuery, among: allPeople)
            }

            if matchedPeople.isEmpty {
                return PersonDBRead(
                    coverageMode: coverageMode,
                    sourceExtractionStatus: [:],
                    entitySources: [],
                    resolutionStatus: .noMatches,
                    person: nil,
                    ambiguityCandidates: [],
                    rawCommitments: [],
                    rawExcerpts: [],
                    relatedAmbiguousMentions: []
                )
            }

            if matchedPeople.count > 1 {
                let candidates = Self.rankPersonCandidates(matchedPeople)
                let candidateIDs = matchedPeople.map(\.entityID)
                let candidateSourceStatuses = try Self.fetchSourceExtractionStatuses(
                    forResolvedEntityIDs: candidateIDs,
                    in: db
                )
                let candidateCoverage = Self.computeCoverageMode(
                    forSources: Set(candidateSourceStatuses.keys),
                    statusBySource: candidateSourceStatuses,
                    fallback: coverageMode
                )
                return PersonDBRead(
                    coverageMode: candidateCoverage,
                    sourceExtractionStatus: candidateSourceStatuses,
                    entitySources: Set(candidateSourceStatuses.keys),
                    resolutionStatus: .ambiguous,
                    person: nil,
                    ambiguityCandidates: candidates,
                    rawCommitments: [],
                    rawExcerpts: [],
                    relatedAmbiguousMentions: []
                )
            }

            let target = matchedPeople[0]
            let commitments = try Self.fetchCommitmentsForEntity(
                entityID: target.entityID,
                dismissedKeys: dismissedKeys,
                fromEpoch: fromEpoch,
                toEpoch: toEpoch,
                limit: max(boundedLimit * 2, 40),
                now: now,
                in: db
            )
            let excerpts = try Self.fetchExcerptsForPerson(
                entity: target,
                fromEpoch: fromEpoch,
                toEpoch: toEpoch,
                limit: max(boundedLimit * 2, 40),
                in: db
            )
            let relatedAmbiguous = Self.findRelatedAmbiguousMentions(for: target, among: allPeople)

            var statusBySource = try Self.fetchSourceExtractionStatuses(
                forResolvedEntityIDs: [target.entityID],
                in: db
            )
            var entitySources = Set(statusBySource.keys)
            var citedCandidates = Set<SourceIdentifier>()
            for c in commitments {
                citedCandidates.insert(SourceIdentifier(type: c.citation.sourceType, id: c.citation.sourceID))
            }
            for ex in excerpts {
                citedCandidates.insert(SourceIdentifier(type: ex.sourceType, id: ex.sourceID))
            }
            let missingSources = citedCandidates.subtracting(entitySources)
            if !missingSources.isEmpty {
                let extra = try Self.fetchSourceExtractionStatuses(forSources: missingSources, in: db)
                statusBySource.merge(extra) { current, _ in current }
                entitySources.formUnion(extra.keys)
            }

            return PersonDBRead(
                coverageMode: coverageMode,
                sourceExtractionStatus: statusBySource,
                entitySources: entitySources,
                resolutionStatus: .resolved,
                person: target,
                ambiguityCandidates: [],
                rawCommitments: commitments,
                rawExcerpts: excerpts,
                relatedAmbiguousMentions: relatedAmbiguous
            )
        }

        switch outcome {
        case .nonReady(let state, let generation, let message):
            let coverageNote = "index_\(state.rawValue): \(message)"
            return finalizePersonBrief(
                status: state,
                generation: generation,
                resolutionStatus: .unavailable,
                query: echoedQuery,
                requestedEntityID: echoedEntityResult.text,
                coverageMode: MemorySchemaConstants.coverageModeDeterministicOnly,
                coverageNote: coverageNote,
                person: nil,
                ambiguityCandidates: [],
                commitments: [],
                excerpts: [],
                relatedAmbiguousMentions: [],
                budgetTokens: budgetTokens,
                budgetBytes: budgetBytes,
                message: message,
                initialTrimmed: initialEnvelopeTrimmed
            )

        case .ready(let read, let generation):
            let (verifiedCommitments, verifiedExcerpts) = await Self.verifyCommitmentsAndExcerpts(
                commitments: read.rawCommitments,
                excerpts: read.rawExcerpts,
                resolver: citationResolver
            )
            var verifiedSources = Set<SourceIdentifier>()
            for c in verifiedCommitments {
                verifiedSources.insert(SourceIdentifier(type: c.citation.sourceType, id: c.citation.sourceID))
            }
            for ex in verifiedExcerpts {
                verifiedSources.insert(SourceIdentifier(type: ex.sourceType, id: ex.sourceID))
            }
            let coverageSources = verifiedSources.isEmpty ? read.entitySources : verifiedSources
            let effectiveCoverageMode = Self.computeCoverageMode(
                forSources: coverageSources,
                statusBySource: read.sourceExtractionStatus,
                fallback: read.coverageMode
            )
            let coverageNote = Self.coverageNote(
                resolutionStatus: read.resolutionStatus,
                coverageMode: effectiveCoverageMode,
                query: echoedQuery
            )
            return finalizePersonBrief(
                status: .ready,
                generation: generation,
                resolutionStatus: read.resolutionStatus,
                query: echoedQuery,
                requestedEntityID: echoedEntityResult.text,
                coverageMode: effectiveCoverageMode,
                coverageNote: coverageNote,
                person: read.person,
                ambiguityCandidates: read.ambiguityCandidates,
                commitments: Array(verifiedCommitments.prefix(boundedLimit)),
                excerpts: Array(verifiedExcerpts.prefix(boundedLimit)),
                relatedAmbiguousMentions: read.relatedAmbiguousMentions,
                budgetTokens: budgetTokens,
                budgetBytes: budgetBytes,
                message: nil,
                initialTrimmed: initialEnvelopeTrimmed
            )
        }
    }

    // MARK: - get_topic_context

    func getTopicContext(
        _ params: TopicContextParams,
        citationResolver: MemoryCitationResolver? = nil
    ) async -> MemoryTopicContextResponse {
        let trimmedQuery = params.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let (echoedQuery, queryTruncated) = MemoryContextPacketSerializer.truncateUTF8(
            trimmedQuery,
            maxBytes: MemoryContextPacketSerializer.maxEchoedQueryBytes
        )
        let boundedLimit = max(1, min(params.limit, 100))
        let (budgetTokens, budgetBytes) = MemoryContextPacketSerializer.clampBudget(requestedMaxTokens: params.maxTokens)

        // Fail closed when live source citation verification is unavailable: never serve
        // unverified commitments or excerpts.
        guard let citationResolver else {
            let detail = "Live source citation verification is unavailable."
            return finalizeTopicContext(
                status: .unavailable,
                generation: 0,
                resolutionStatus: .unavailable,
                query: echoedQuery,
                coverageMode: MemorySchemaConstants.coverageModeDeterministicOnly,
                coverageNote: "citation_verification_unavailable",
                matchedEntities: [],
                relatedPeople: [],
                commitments: [],
                excerpts: [],
                budgetTokens: budgetTokens,
                budgetBytes: budgetBytes,
                message: detail,
                initialTrimmed: queryTruncated
            )
        }

        let now = clock()
        let dismissedKeys = overridesStore.load().dismissedCommitmentKeys

        let fromEpoch: Double? = {
            if let from = params.from { return from.timeIntervalSince1970 }
            if let days = params.days, days > 0 {
                return now.addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970
            }
            return nil
        }()
        let toEpoch = params.to?.timeIntervalSince1970

        struct TopicDBRead: Sendable {
            let coverageMode: String
            let sourceExtractionStatus: [SourceIdentifier: String]
            let matchedSources: Set<SourceIdentifier>
            let resolutionStatus: MemoryResolutionStatus
            let matchedEntities: [MemoryTopicEntitySummary]
            let relatedPeople: [MemoryPersonCandidate]
            let rawCommitments: [MemoryCommitmentItem]
            let rawExcerpts: [MemoryCitedExcerpt]
        }

        let outcome = readClient.withReadConnection { db, _ -> TopicDBRead in
            let coverageMode = try Self.detectCoverageMode(in: db)
            guard !trimmedQuery.isEmpty else {
                return TopicDBRead(
                    coverageMode: coverageMode,
                    sourceExtractionStatus: [:],
                    matchedSources: [],
                    resolutionStatus: .noMatches,
                    matchedEntities: [],
                    relatedPeople: [],
                    rawCommitments: [],
                    rawExcerpts: []
                )
            }

            let hasResolvedTables = try Self.hasTable("resolved_entities", in: db)

            // 1. Match resolved topic & domain entities
            var matchedEntityRecords: [MemoryResolvedEntity] = []
            if hasResolvedTables {
                let topics = try Self.loadResolvedEntities(kind: MemoryEntityKind.topic.rawValue, in: db)
                let domains = try Self.loadResolvedEntities(kind: MemoryEntityKind.domain.rawValue, in: db)
                matchedEntityRecords = Self.matchTopicOrDomainEntities(
                    query: trimmedQuery,
                    among: topics + domains
                )
            }

            var matchingSources = Set<SourceIdentifier>()
            let entitySourceIDs: [String] = matchedEntityRecords.map(\.entityID)
            if hasResolvedTables && !entitySourceIDs.isEmpty {
                let placeholders = Array(repeating: "?", count: entitySourceIDs.count).joined(separator: ", ")
                let bindings: [MemorySQLiteDatabase.BindValue] = entitySourceIDs.map(MemorySQLiteDatabase.BindValue.text)
                let rows = try db.query(
                    """
                    SELECT DISTINCT m.source_type, m.source_id
                    FROM source_mentions m
                    JOIN sources s ON s.source_type = m.source_type AND s.source_id = m.source_id
                    WHERE m.resolved_entity_id IN (\(placeholders));
                    """,
                    bindings: bindings
                ) { stmt -> SourceIdentifier in
                    let rawType = MemorySQLiteDatabase.columnText(stmt, 0) ?? "meeting"
                    return SourceIdentifier(
                        type: MemorySourceType(rawValue: rawType) ?? .meeting,
                        id: MemorySQLiteDatabase.columnText(stmt, 1) ?? ""
                    )
                }
                matchingSources.formUnion(rows)
            }

            // 2. Run FTS5 BM25 search with literalized query, ascending bm25(), title/alias boost, candidate cap
            var ftsExcerpts: [MemoryCitedExcerpt] = []
            if let literalized = Self.literalizeFTS5Query(trimmedQuery) {
                let lowerTokens = literalized.tokens.map { $0.lowercased() }
                var whereClauses: [String] = ["chunks_fts MATCH ?"]
                var bindings: [MemorySQLiteDatabase.BindValue] = [.text(literalized.matchExpression)]
                if let fromEpoch {
                    whereClauses.append("COALESCE(sources.started_at, sources.source_updated_at) >= ?")
                    bindings.append(.double(fromEpoch))
                }
                if let toEpoch {
                    whereClauses.append("COALESCE(sources.started_at, sources.source_updated_at) <= ?")
                    bindings.append(.double(toEpoch))
                }
                let candidateCap = min(max(boundedLimit * 8, 120), 400)
                bindings.append(.int(Int64(candidateCap)))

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

                struct ScoredExcerpt {
                    let chunkID: Int64
                    let score: Double
                    let bm25: Double
                    let excerpt: MemoryCitedExcerpt
                }

                let entitySourceSet = matchingSources
                let scored: [ScoredExcerpt] = try db.query(sql, bindings: bindings) { stmt in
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

                    let baseScore = bm25Score < 0 ? -bm25Score : (1.0 / (1.0 + bm25Score))
                    let lowerTitle = title.lowercased()
                    let titleBoost: Double = (fieldVariant == MemoryFieldVariant.title
                        || lowerTokens.contains(where: { lowerTitle.contains($0) })) ? 0.35 : 0.0
                    let entityBoost: Double = entitySourceSet.contains(SourceIdentifier(type: sourceType, id: sourceID)) ? 0.30 : 0.0
                    let recencyBoost: Double = {
                        guard let eventTime else { return 0.0 }
                        let ageDays = max(0.0, now.timeIntervalSince(eventTime) / 86_400.0)
                        return 0.25 / (1.0 + ageDays / 30.0)
                    }()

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
                    let excerpt = MemoryCitedExcerpt(
                        sourceType: sourceType,
                        sourceID: sourceID,
                        title: title,
                        appName: appName,
                        speakerLabel: speakerLabel,
                        startedAt: eventTime,
                        quote: Self.boundedQuote(text, maxChars: 240),
                        citation: citation
                    )
                    return ScoredExcerpt(
                        chunkID: chunkID,
                        score: baseScore + titleBoost + entityBoost + recencyBoost,
                        bm25: bm25Score,
                        excerpt: excerpt
                    )
                }

                let ranked = scored.sorted { lhs, rhs in
                    if abs(lhs.score - rhs.score) > 1e-9 { return lhs.score > rhs.score }
                    if abs(lhs.bm25 - rhs.bm25) > 1e-9 { return lhs.bm25 < rhs.bm25 }
                    let lTime = lhs.excerpt.startedAt?.timeIntervalSince1970 ?? 0
                    let rTime = rhs.excerpt.startedAt?.timeIntervalSince1970 ?? 0
                    if lTime != rTime { return lTime > rTime }
                    return lhs.chunkID < rhs.chunkID
                }

                ftsExcerpts = Array(ranked.prefix(max(boundedLimit * 2, 40)).map(\.excerpt))
                for ex in ftsExcerpts {
                    matchingSources.insert(SourceIdentifier(type: ex.sourceType, id: ex.sourceID))
                }
            }

            // 3. Supplement excerpts from topic/domain-matched sources if FTS5 had fewer hits
            var combinedExcerpts = ftsExcerpts
            var seenCitations = Set(ftsExcerpts.map(\.citation))
            if !matchingSources.isEmpty && combinedExcerpts.count < max(boundedLimit * 2, 30) {
                let supplemental = try Self.fetchTopExcerptsForSources(
                    sources: Array(matchingSources),
                    fromEpoch: fromEpoch,
                    toEpoch: toEpoch,
                    limit: max(boundedLimit * 2, 30),
                    in: db
                )
                for ex in supplemental where seenCitations.insert(ex.citation).inserted {
                    combinedExcerpts.append(ex)
                }
            }

            guard !matchedEntityRecords.isEmpty || !combinedExcerpts.isEmpty else {
                return TopicDBRead(
                    coverageMode: coverageMode,
                    sourceExtractionStatus: [:],
                    matchedSources: [],
                    resolutionStatus: .noMatches,
                    matchedEntities: [],
                    relatedPeople: [],
                    rawCommitments: [],
                    rawExcerpts: []
                )
            }

            // 4. Related resolved people across matching sources
            let relatedPeople: [MemoryPersonCandidate]
            if hasResolvedTables && !matchingSources.isEmpty {
                relatedPeople = try Self.fetchRelatedPeople(forSources: Array(matchingSources), in: db)
            } else {
                relatedPeople = []
            }

            // 5. Related commitments across matching sources & matched topic keys
            let matchedTopicRawKeys = Set(matchedEntityRecords.flatMap { $0.aliases.map(\.rawKey) } + matchedEntityRecords.map(\.canonicalKey))
            let commitments = try Self.fetchCommitmentsForSourcesAndTopics(
                sources: Array(matchingSources),
                topicRawKeys: matchedTopicRawKeys,
                dismissedKeys: dismissedKeys,
                fromEpoch: fromEpoch,
                toEpoch: toEpoch,
                limit: max(boundedLimit * 2, 40),
                now: now,
                in: db
            )

            var allRelevantSources = matchingSources
            for c in commitments {
                allRelevantSources.insert(SourceIdentifier(type: c.citation.sourceType, id: c.citation.sourceID))
            }
            for ex in combinedExcerpts {
                allRelevantSources.insert(SourceIdentifier(type: ex.sourceType, id: ex.sourceID))
            }
            let statusBySource = try Self.fetchSourceExtractionStatuses(forSources: allRelevantSources, in: db)

            let summaries = matchedEntityRecords.map { entity in
                MemoryTopicEntitySummary(
                    entityID: entity.entityID,
                    entityKind: entity.entityKind,
                    displayName: entity.displayName,
                    keyOrigins: entity.keyOrigins,
                    mentionCount: entity.mentionCount,
                    sourceCount: entity.sourceCount,
                    lastSeenAt: entity.lastSeenAt
                )
            }

            return TopicDBRead(
                coverageMode: coverageMode,
                sourceExtractionStatus: statusBySource,
                matchedSources: allRelevantSources,
                resolutionStatus: .resolved,
                matchedEntities: summaries,
                relatedPeople: relatedPeople,
                rawCommitments: commitments,
                rawExcerpts: combinedExcerpts
            )
        }

        switch outcome {
        case .nonReady(let state, let generation, let message):
            let coverageNote = "index_\(state.rawValue): \(message)"
            return finalizeTopicContext(
                status: state,
                generation: generation,
                resolutionStatus: .unavailable,
                query: echoedQuery,
                coverageMode: MemorySchemaConstants.coverageModeDeterministicOnly,
                coverageNote: coverageNote,
                matchedEntities: [],
                relatedPeople: [],
                commitments: [],
                excerpts: [],
                budgetTokens: budgetTokens,
                budgetBytes: budgetBytes,
                message: message,
                initialTrimmed: queryTruncated
            )

        case .ready(let read, let generation):
            let (verifiedCommitments, verifiedExcerpts) = await Self.verifyCommitmentsAndExcerpts(
                commitments: read.rawCommitments,
                excerpts: read.rawExcerpts,
                resolver: citationResolver
            )
            let effectiveResolution: MemoryResolutionStatus = {
                if read.resolutionStatus == .resolved
                    && read.matchedEntities.isEmpty
                    && verifiedCommitments.isEmpty
                    && verifiedExcerpts.isEmpty {
                    return .noMatches
                }
                return read.resolutionStatus
            }()
            var verifiedSources = Set<SourceIdentifier>()
            for c in verifiedCommitments {
                verifiedSources.insert(SourceIdentifier(type: c.citation.sourceType, id: c.citation.sourceID))
            }
            for ex in verifiedExcerpts {
                verifiedSources.insert(SourceIdentifier(type: ex.sourceType, id: ex.sourceID))
            }
            let coverageSources = verifiedSources.isEmpty ? read.matchedSources : verifiedSources
            let effectiveCoverageMode = Self.computeCoverageMode(
                forSources: coverageSources,
                statusBySource: read.sourceExtractionStatus,
                fallback: read.coverageMode
            )
            let coverageNote = Self.coverageNote(
                resolutionStatus: effectiveResolution,
                coverageMode: effectiveCoverageMode,
                query: echoedQuery
            )
            return finalizeTopicContext(
                status: .ready,
                generation: generation,
                resolutionStatus: effectiveResolution,
                query: echoedQuery,
                coverageMode: effectiveCoverageMode,
                coverageNote: coverageNote,
                matchedEntities: read.matchedEntities,
                relatedPeople: read.relatedPeople,
                commitments: Array(verifiedCommitments.prefix(boundedLimit)),
                excerpts: Array(verifiedExcerpts.prefix(boundedLimit)),
                budgetTokens: budgetTokens,
                budgetBytes: budgetBytes,
                message: nil,
                initialTrimmed: queryTruncated
            )
        }
    }

    // MARK: - Strict Citation-First Budget Packing (Hard Byte + Conservative Token Caps)

    private func finalizePersonBrief(
        status: MemoryIndexState,
        generation: UInt64,
        resolutionStatus: MemoryResolutionStatus,
        query: String,
        requestedEntityID: String?,
        coverageMode: String,
        coverageNote: String,
        person: MemoryResolvedEntity?,
        ambiguityCandidates: [MemoryPersonCandidate],
        commitments: [MemoryCommitmentItem],
        excerpts: [MemoryCitedExcerpt],
        relatedAmbiguousMentions: [MemoryPersonCandidate],
        budgetTokens: Int,
        budgetBytes: Int,
        message: String?,
        initialTrimmed: Bool = false
    ) -> MemoryPersonBriefResponse {
        var omittedCount = 0
        var anyTrimmed = initialTrimmed
        var currentQuery = query
        var currentRequestedEntityID = requestedEntityID
        var currentCoverageNote = coverageNote
        var currentMessage = message

        func makeCandidateResponse(
            person: MemoryResolvedEntity?,
            candidates: [MemoryPersonCandidate],
            commitments: [MemoryCommitmentItem],
            excerpts: [MemoryCitedExcerpt],
            related: [MemoryPersonCandidate],
            serializedBytes: Int,
            truncated: Bool,
            omitted: Int
        ) -> MemoryPersonBriefResponse {
            MemoryPersonBriefResponse(
                status: status,
                workspaceGeneration: generation,
                resolutionStatus: resolutionStatus,
                query: currentQuery,
                requestedEntityID: currentRequestedEntityID,
                coverageMode: coverageMode,
                coverageNote: currentCoverageNote,
                person: person,
                ambiguityCandidates: candidates,
                commitments: commitments,
                excerpts: excerpts,
                relatedAmbiguousMentions: related,
                budget: MemoryPacketBudget(
                    budgetTokens: budgetTokens,
                    budgetBytes: budgetBytes,
                    serializedBytes: serializedBytes,
                    truncated: truncated,
                    omittedCount: omitted
                ),
                message: currentMessage
            )
        }

        func fitsBudget(
            person: MemoryResolvedEntity?,
            candidates: [MemoryPersonCandidate],
            commitments: [MemoryCommitmentItem],
            excerpts: [MemoryCitedExcerpt],
            related: [MemoryPersonCandidate],
            omitted: Int,
            truncated: Bool
        ) -> Bool {
            // Reserve 6 digits for serialized_bytes during incremental packing so finalization never overflows.
            let probe = makeCandidateResponse(
                person: person,
                candidates: candidates,
                commitments: commitments,
                excerpts: excerpts,
                related: related,
                serializedBytes: 999_999,
                truncated: truncated,
                omitted: max(omitted, 999)
            )
            let measured = MemoryContextPacketSerializer.measureSerialized(
                MemoryContextPacketSerializer.jsonValue(for: probe)
            )
            return measured.bytes <= budgetBytes && measured.tokens <= budgetTokens
        }

        func entityWithAliases(_ base: MemoryResolvedEntity, aliases: [MemoryResolvedAlias]) -> MemoryResolvedEntity {
            MemoryResolvedEntity(
                entityID: base.entityID,
                entityKind: base.entityKind,
                canonicalKey: base.canonicalKey,
                displayName: base.displayName,
                email: base.email,
                domain: base.domain,
                primaryKeyOrigin: base.primaryKeyOrigin,
                roles: base.roles,
                mentionCount: base.mentionCount,
                sourceCount: base.sourceCount,
                lastSeenAt: base.lastSeenAt,
                aliases: aliases
            )
        }

        // 1. Minimal core envelope: start with ZERO optional aliases on `person` so
        // optional metadata can NEVER crowd out verified cited commitments & excerpts.
        var packedPerson: MemoryResolvedEntity? = person.map { entityWithAliases($0, aliases: []) }

        // 2. Pack ambiguity candidates (when resolutionStatus == .ambiguous; no evidence present)
        var packedCandidates: [MemoryPersonCandidate] = []
        for (idx, candidate) in ambiguityCandidates.enumerated() {
            if fitsBudget(
                person: packedPerson,
                candidates: packedCandidates + [candidate],
                commitments: [],
                excerpts: [],
                related: [],
                omitted: omittedCount,
                truncated: omittedCount > 0 || anyTrimmed
            ) {
                packedCandidates.append(candidate)
            } else {
                omittedCount += (ambiguityCandidates.count - idx)
                break
            }
        }

        // 3. Admit VERIFIED CITED EVIDENCE FIRST (full MemoryCitation preserved on every item!):
        //    3a. Top 2 verified commitments
        //    3b. Top 2 verified excerpts
        //    3c. Remaining verified commitments
        //    3d. Remaining verified excerpts
        var packedCommitments: [MemoryCommitmentItem] = []
        var packedExcerpts: [MemoryCitedExcerpt] = []

        func admitCommitment(_ item: MemoryCommitmentItem) {
            if fitsBudget(
                person: packedPerson,
                candidates: packedCandidates,
                commitments: packedCommitments + [item],
                excerpts: packedExcerpts,
                related: [],
                omitted: omittedCount,
                truncated: omittedCount > 0 || anyTrimmed
            ) {
                packedCommitments.append(item)
                return
            }
            if let clipped = Self.clipCommitmentToFit(item, fitsBudget: { candidateItem in
                fitsBudget(
                    person: packedPerson,
                    candidates: packedCandidates,
                    commitments: packedCommitments + [candidateItem],
                    excerpts: packedExcerpts,
                    related: [],
                    omitted: omittedCount,
                    truncated: true
                )
            }) {
                packedCommitments.append(clipped)
                anyTrimmed = true
            } else {
                omittedCount += 1
            }
        }

        func admitExcerpt(_ excerpt: MemoryCitedExcerpt) {
            if fitsBudget(
                person: packedPerson,
                candidates: packedCandidates,
                commitments: packedCommitments,
                excerpts: packedExcerpts + [excerpt],
                related: [],
                omitted: omittedCount,
                truncated: omittedCount > 0 || anyTrimmed
            ) {
                packedExcerpts.append(excerpt)
                return
            }
            if let clipped = Self.clipExcerptToFit(excerpt, fitsBudget: { candidateExcerpt in
                fitsBudget(
                    person: packedPerson,
                    candidates: packedCandidates,
                    commitments: packedCommitments,
                    excerpts: packedExcerpts + [candidateExcerpt],
                    related: [],
                    omitted: omittedCount,
                    truncated: true
                )
            }) {
                packedExcerpts.append(clipped)
                anyTrimmed = true
            } else {
                omittedCount += 1
            }
        }

        let initialCommitmentBatch = min(commitments.count, 2)
        for idx in 0..<initialCommitmentBatch {
            admitCommitment(commitments[idx])
        }

        let initialExcerptBatch = min(excerpts.count, 2)
        for idx in 0..<initialExcerptBatch {
            admitExcerpt(excerpts[idx])
        }

        if initialCommitmentBatch < commitments.count {
            for idx in initialCommitmentBatch..<commitments.count {
                admitCommitment(commitments[idx])
            }
        }

        if initialExcerptBatch < excerpts.count {
            for idx in initialExcerptBatch..<excerpts.count {
                admitExcerpt(excerpts[idx])
            }
        }

        // 4. Admit OPTIONAL METADATA strictly AFTER verified cited evidence:
        //    4a. Person aliases from remaining headroom
        if let person, let currentPerson = packedPerson, !person.aliases.isEmpty {
            var keptAliases: [MemoryResolvedAlias] = []
            for (idx, alias) in person.aliases.enumerated() {
                let candidatePerson = entityWithAliases(currentPerson, aliases: keptAliases + [alias])
                if fitsBudget(
                    person: candidatePerson,
                    candidates: packedCandidates,
                    commitments: packedCommitments,
                    excerpts: packedExcerpts,
                    related: [],
                    omitted: omittedCount,
                    truncated: omittedCount > 0 || anyTrimmed
                ) {
                    keptAliases.append(alias)
                } else {
                    omittedCount += (person.aliases.count - idx)
                    break
                }
            }
            packedPerson = entityWithAliases(currentPerson, aliases: keptAliases)
        }

        //    4b. related_ambiguous_mentions if headroom still remains
        var packedRelated: [MemoryPersonCandidate] = []
        for (idx, rel) in relatedAmbiguousMentions.enumerated() {
            if fitsBudget(
                person: packedPerson,
                candidates: packedCandidates,
                commitments: packedCommitments,
                excerpts: packedExcerpts,
                related: packedRelated + [rel],
                omitted: omittedCount,
                truncated: omittedCount > 0 || anyTrimmed
            ) {
                packedRelated.append(rel)
            } else {
                omittedCount += (relatedAmbiguousMentions.count - idx)
                break
            }
        }

        // 5. Exact fixed-point serialized byte & conservative token stabilization
        //    Guarantees BOTH `serializedBytes <= budgetBytes` AND `conservativeTokens <= budgetTokens`.
        while true {
            let truncated = omittedCount > 0 || anyTrimmed
            var currentBytes = 0
            var currentTokens = 0
            for _ in 0..<5 {
                let candidate = makeCandidateResponse(
                    person: packedPerson,
                    candidates: packedCandidates,
                    commitments: packedCommitments,
                    excerpts: packedExcerpts,
                    related: packedRelated,
                    serializedBytes: currentBytes,
                    truncated: truncated,
                    omitted: omittedCount
                )
                let measured = MemoryContextPacketSerializer.measureSerialized(
                    MemoryContextPacketSerializer.jsonValue(for: candidate)
                )
                currentTokens = measured.tokens
                if measured.bytes == currentBytes {
                    break
                }
                currentBytes = measured.bytes
            }

            if currentBytes <= budgetBytes && currentTokens <= budgetTokens {
                return makeCandidateResponse(
                    person: packedPerson,
                    candidates: packedCandidates,
                    commitments: packedCommitments,
                    excerpts: packedExcerpts,
                    related: packedRelated,
                    serializedBytes: currentBytes,
                    truncated: truncated,
                    omitted: omittedCount
                )
            }

            // Drop lowest-priority optional metadata first, then evidence, then trim envelope fields.
            if !packedRelated.isEmpty {
                packedRelated.removeLast()
                omittedCount += 1
            } else if let p = packedPerson, !p.aliases.isEmpty {
                var aliases = p.aliases
                aliases.removeLast()
                packedPerson = entityWithAliases(p, aliases: aliases)
                omittedCount += 1
            } else if !packedExcerpts.isEmpty {
                packedExcerpts.removeLast()
                omittedCount += 1
            } else if !packedCommitments.isEmpty {
                packedCommitments.removeLast()
                omittedCount += 1
            } else if !packedCandidates.isEmpty {
                packedCandidates.removeLast()
                omittedCount += 1
            } else if !currentQuery.isEmpty {
                let nextLimit = currentQuery.utf8.count > 64 ? 64 : (currentQuery.utf8.count > 16 ? 16 : 0)
                currentQuery = MemoryContextPacketSerializer.truncateUTF8(currentQuery, maxBytes: nextLimit).text
                anyTrimmed = true
            } else if currentCoverageNote != resolutionStatus.rawValue && !currentCoverageNote.isEmpty {
                currentCoverageNote = resolutionStatus.rawValue
                anyTrimmed = true
            } else if currentRequestedEntityID != nil {
                currentRequestedEntityID = nil
                anyTrimmed = true
            } else if let msg = currentMessage {
                if msg.utf8.count > 48 {
                    currentMessage = MemoryContextPacketSerializer.truncateUTF8(msg, maxBytes: 48).text
                } else {
                    currentMessage = nil
                }
                anyTrimmed = true
            } else if packedPerson != nil {
                packedPerson = nil
                omittedCount += 1
            } else {
                return makeCandidateResponse(
                    person: packedPerson,
                    candidates: packedCandidates,
                    commitments: packedCommitments,
                    excerpts: packedExcerpts,
                    related: packedRelated,
                    serializedBytes: currentBytes,
                    truncated: true,
                    omitted: omittedCount
                )
            }
        }
    }

    private func finalizeTopicContext(
        status: MemoryIndexState,
        generation: UInt64,
        resolutionStatus: MemoryResolutionStatus,
        query: String,
        coverageMode: String,
        coverageNote: String,
        matchedEntities: [MemoryTopicEntitySummary],
        relatedPeople: [MemoryPersonCandidate],
        commitments: [MemoryCommitmentItem],
        excerpts: [MemoryCitedExcerpt],
        budgetTokens: Int,
        budgetBytes: Int,
        message: String?,
        initialTrimmed: Bool = false
    ) -> MemoryTopicContextResponse {
        var omittedCount = 0
        var anyTrimmed = initialTrimmed
        var currentQuery = query
        var currentCoverageNote = coverageNote
        var currentMessage = message

        func makeCandidateResponse(
            entities: [MemoryTopicEntitySummary],
            people: [MemoryPersonCandidate],
            commitments: [MemoryCommitmentItem],
            excerpts: [MemoryCitedExcerpt],
            serializedBytes: Int,
            truncated: Bool,
            omitted: Int
        ) -> MemoryTopicContextResponse {
            MemoryTopicContextResponse(
                status: status,
                workspaceGeneration: generation,
                resolutionStatus: resolutionStatus,
                query: currentQuery,
                coverageMode: coverageMode,
                coverageNote: currentCoverageNote,
                matchedEntities: entities,
                relatedPeople: people,
                commitments: commitments,
                excerpts: excerpts,
                budget: MemoryPacketBudget(
                    budgetTokens: budgetTokens,
                    budgetBytes: budgetBytes,
                    serializedBytes: serializedBytes,
                    truncated: truncated,
                    omittedCount: omitted
                ),
                message: currentMessage
            )
        }

        func fitsBudget(
            entities: [MemoryTopicEntitySummary],
            people: [MemoryPersonCandidate],
            commitments: [MemoryCommitmentItem],
            excerpts: [MemoryCitedExcerpt],
            omitted: Int,
            truncated: Bool
        ) -> Bool {
            let probe = makeCandidateResponse(
                entities: entities,
                people: people,
                commitments: commitments,
                excerpts: excerpts,
                serializedBytes: 999_999,
                truncated: truncated,
                omitted: max(omitted, 999)
            )
            let measured = MemoryContextPacketSerializer.measureSerialized(
                MemoryContextPacketSerializer.jsonValue(for: probe)
            )
            return measured.bytes <= budgetBytes && measured.tokens <= budgetTokens
        }

        var packedEntities: [MemoryTopicEntitySummary] = []
        var packedPeople: [MemoryPersonCandidate] = []
        var packedCommitments: [MemoryCommitmentItem] = []
        var packedExcerpts: [MemoryCitedExcerpt] = []

        func admitCommitment(_ item: MemoryCommitmentItem) {
            if fitsBudget(
                entities: packedEntities,
                people: packedPeople,
                commitments: packedCommitments + [item],
                excerpts: packedExcerpts,
                omitted: omittedCount,
                truncated: omittedCount > 0 || anyTrimmed
            ) {
                packedCommitments.append(item)
                return
            }
            if let clipped = Self.clipCommitmentToFit(item, fitsBudget: { candidateItem in
                fitsBudget(
                    entities: packedEntities,
                    people: packedPeople,
                    commitments: packedCommitments + [candidateItem],
                    excerpts: packedExcerpts,
                    omitted: omittedCount,
                    truncated: true
                )
            }) {
                packedCommitments.append(clipped)
                anyTrimmed = true
            } else {
                omittedCount += 1
            }
        }

        func admitExcerpt(_ excerpt: MemoryCitedExcerpt) {
            if fitsBudget(
                entities: packedEntities,
                people: packedPeople,
                commitments: packedCommitments,
                excerpts: packedExcerpts + [excerpt],
                omitted: omittedCount,
                truncated: omittedCount > 0 || anyTrimmed
            ) {
                packedExcerpts.append(excerpt)
                return
            }
            if let clipped = Self.clipExcerptToFit(excerpt, fitsBudget: { candidateExcerpt in
                fitsBudget(
                    entities: packedEntities,
                    people: packedPeople,
                    commitments: packedCommitments,
                    excerpts: packedExcerpts + [candidateExcerpt],
                    omitted: omittedCount,
                    truncated: true
                )
            }) {
                packedExcerpts.append(clipped)
                anyTrimmed = true
            } else {
                omittedCount += 1
            }
        }

        // 1. Admit ALL VERIFIED CITED EVIDENCE FIRST (ZERO optional entities/people yet!):
        //    Finish BOTH the full verified commitments loop AND the full verified excerpts loop
        //    before admitting ANY optional metadata (`matched_entities` / `related_people`), so
        //    metadata can NEVER displace a second (or subsequent) intact verified citation!
        let initialCommitmentBatch = min(commitments.count, 1)
        for idx in 0..<initialCommitmentBatch {
            admitCommitment(commitments[idx])
        }
        let initialExcerptBatch = min(excerpts.count, 1)
        for idx in 0..<initialExcerptBatch {
            admitExcerpt(excerpts[idx])
        }
        if initialCommitmentBatch < commitments.count {
            for idx in initialCommitmentBatch..<commitments.count {
                admitCommitment(commitments[idx])
            }
        }
        if initialExcerptBatch < excerpts.count {
            for idx in initialExcerptBatch..<excerpts.count {
                admitExcerpt(excerpts[idx])
            }
        }

        // 2. Admit OPTIONAL METADATA (`matched_entities`, then `related_people`)
        //    strictly AFTER both verified evidence loops finish, using remaining headroom only.
        for (idx, entity) in matchedEntities.enumerated() {
            if fitsBudget(
                entities: packedEntities + [entity],
                people: packedPeople,
                commitments: packedCommitments,
                excerpts: packedExcerpts,
                omitted: omittedCount,
                truncated: omittedCount > 0 || anyTrimmed
            ) {
                packedEntities.append(entity)
            } else {
                omittedCount += (matchedEntities.count - idx)
                break
            }
        }

        for (idx, person) in relatedPeople.enumerated() {
            if fitsBudget(
                entities: packedEntities,
                people: packedPeople + [person],
                commitments: packedCommitments,
                excerpts: packedExcerpts,
                omitted: omittedCount,
                truncated: omittedCount > 0 || anyTrimmed
            ) {
                packedPeople.append(person)
            } else {
                omittedCount += (relatedPeople.count - idx)
                break
            }
        }

        // 5. Exact fixed-point serialized byte & conservative token stabilization
        while true {
            let truncated = omittedCount > 0 || anyTrimmed
            var currentBytes = 0
            var currentTokens = 0
            for _ in 0..<5 {
                let candidate = makeCandidateResponse(
                    entities: packedEntities,
                    people: packedPeople,
                    commitments: packedCommitments,
                    excerpts: packedExcerpts,
                    serializedBytes: currentBytes,
                    truncated: truncated,
                    omitted: omittedCount
                )
                let measured = MemoryContextPacketSerializer.measureSerialized(
                    MemoryContextPacketSerializer.jsonValue(for: candidate)
                )
                currentTokens = measured.tokens
                if measured.bytes == currentBytes {
                    break
                }
                currentBytes = measured.bytes
            }

            if currentBytes <= budgetBytes && currentTokens <= budgetTokens {
                return makeCandidateResponse(
                    entities: packedEntities,
                    people: packedPeople,
                    commitments: packedCommitments,
                    excerpts: packedExcerpts,
                    serializedBytes: currentBytes,
                    truncated: truncated,
                    omitted: omittedCount
                )
            }

            // Drop optional metadata FIRST before ever dropping verified evidence, then shrink envelope.
            if !packedPeople.isEmpty {
                packedPeople.removeLast()
                omittedCount += 1
            } else if !packedEntities.isEmpty {
                packedEntities.removeLast()
                omittedCount += 1
            } else if !packedExcerpts.isEmpty {
                packedExcerpts.removeLast()
                omittedCount += 1
            } else if !packedCommitments.isEmpty {
                packedCommitments.removeLast()
                omittedCount += 1
            } else if !currentQuery.isEmpty {
                let nextLimit = currentQuery.utf8.count > 64 ? 64 : (currentQuery.utf8.count > 16 ? 16 : 0)
                currentQuery = MemoryContextPacketSerializer.truncateUTF8(currentQuery, maxBytes: nextLimit).text
                anyTrimmed = true
            } else if currentCoverageNote != resolutionStatus.rawValue && !currentCoverageNote.isEmpty {
                currentCoverageNote = resolutionStatus.rawValue
                anyTrimmed = true
            } else if let msg = currentMessage {
                if msg.utf8.count > 48 {
                    currentMessage = MemoryContextPacketSerializer.truncateUTF8(msg, maxBytes: 48).text
                } else {
                    currentMessage = nil
                }
                anyTrimmed = true
            } else {
                return makeCandidateResponse(
                    entities: packedEntities,
                    people: packedPeople,
                    commitments: packedCommitments,
                    excerpts: packedExcerpts,
                    serializedBytes: currentBytes,
                    truncated: true,
                    omitted: omittedCount
                )
            }
        }
    }

    private static func clipCommitmentToFit(
        _ item: MemoryCommitmentItem,
        fitsBudget: (MemoryCommitmentItem) -> Bool
    ) -> MemoryCommitmentItem? {
        let minQuoteBytes = 24
        guard item.quote.utf8.count > minQuoteBytes || item.text.utf8.count > 48 else {
            return nil
        }
        func makeCandidate(quoteByteLimit: Int) -> MemoryCommitmentItem {
            let clippedQuote = MemoryContextPacketSerializer.truncateUTF8(item.quote, maxBytes: quoteByteLimit).text
            let textByteLimit = quoteByteLimit <= 48 ? 80 : 140
            let clippedText = item.text.utf8.count > textByteLimit
                ? MemoryContextPacketSerializer.truncateUTF8(item.text, maxBytes: textByteLimit).text
                : item.text
            return MemoryCommitmentItem(
                stableItemID: item.stableItemID,
                text: clippedText,
                status: item.status,
                ownerRole: item.ownerRole,
                ownerRawKey: item.ownerRawKey,
                ownerDisplayName: item.ownerDisplayName,
                dueText: item.dueText,
                dueAt: item.dueAt,
                observedAt: item.observedAt,
                ageDays: item.ageDays,
                sourceTitle: item.sourceTitle,
                quote: clippedQuote,
                citation: item.citation
            )
        }
        // Fast-fail: if even the tightest bound cannot fit, none of the wider bounds can fit.
        let minCandidate = makeCandidate(quoteByteLimit: minQuoteBytes)
        guard fitsBudget(minCandidate) else {
            return nil
        }
        // Try progressively shorter UTF-8-bounded preview quotes while ALWAYS keeping the full `citation` intact.
        for quoteByteLimit in [220, 140, 88, 48] {
            let candidate = makeCandidate(quoteByteLimit: quoteByteLimit)
            if fitsBudget(candidate) {
                return candidate
            }
        }
        return minCandidate
    }

    private static func clipExcerptToFit(
        _ excerpt: MemoryCitedExcerpt,
        fitsBudget: (MemoryCitedExcerpt) -> Bool
    ) -> MemoryCitedExcerpt? {
        let minQuoteBytes = 24
        guard excerpt.quote.utf8.count > minQuoteBytes else {
            return nil
        }
        func makeCandidate(quoteByteLimit: Int) -> MemoryCitedExcerpt {
            let clippedQuote = MemoryContextPacketSerializer.truncateUTF8(excerpt.quote, maxBytes: quoteByteLimit).text
            return MemoryCitedExcerpt(
                sourceType: excerpt.sourceType,
                sourceID: excerpt.sourceID,
                title: excerpt.title,
                appName: excerpt.appName,
                speakerLabel: excerpt.speakerLabel,
                startedAt: excerpt.startedAt,
                quote: clippedQuote,
                citation: excerpt.citation
            )
        }
        let minCandidate = makeCandidate(quoteByteLimit: minQuoteBytes)
        guard fitsBudget(minCandidate) else {
            return nil
        }
        for quoteByteLimit in [240, 140, 88, 48] {
            let candidate = makeCandidate(quoteByteLimit: quoteByteLimit)
            if fitsBudget(candidate) {
                return candidate
            }
        }
        return minCandidate
    }

    // MARK: - Live Citation Verification (Fail-Closed: Resolver Required)

    private static func verifyCommitmentsAndExcerpts(
        commitments: [MemoryCommitmentItem],
        excerpts: [MemoryCitedExcerpt],
        resolver: MemoryCitationResolver
    ) async -> ([MemoryCommitmentItem], [MemoryCitedExcerpt]) {
        var allCitations: [MemoryCitation] = []
        allCitations.reserveCapacity(commitments.count + excerpts.count)
        for item in commitments {
            allCitations.append(item.citation)
        }
        for excerpt in excerpts {
            allCitations.append(excerpt.citation)
        }
        let results = await resolver.verifyBatch(allCitations)

        var verifiedCommitments: [MemoryCommitmentItem] = []
        verifiedCommitments.reserveCapacity(commitments.count)
        for idx in commitments.indices {
            if case .valid(let liveExcerpt) = results[idx] {
                let item = commitments[idx]
                verifiedCommitments.append(MemoryCommitmentItem(
                    stableItemID: item.stableItemID,
                    text: item.text,
                    status: item.status,
                    ownerRole: item.ownerRole,
                    ownerRawKey: item.ownerRawKey,
                    ownerDisplayName: item.ownerDisplayName,
                    dueText: item.dueText,
                    dueAt: item.dueAt,
                    observedAt: item.observedAt,
                    ageDays: item.ageDays,
                    sourceTitle: item.sourceTitle,
                    quote: Self.boundedQuote(liveExcerpt, maxChars: 240),
                    citation: item.citation
                ))
            }
        }

        let excerptOffset = commitments.count
        var verifiedExcerpts: [MemoryCitedExcerpt] = []
        verifiedExcerpts.reserveCapacity(excerpts.count)
        for idx in excerpts.indices {
            if case .valid(let liveExcerpt) = results[excerptOffset + idx] {
                let excerpt = excerpts[idx]
                verifiedExcerpts.append(MemoryCitedExcerpt(
                    sourceType: excerpt.sourceType,
                    sourceID: excerpt.sourceID,
                    title: excerpt.title,
                    appName: excerpt.appName,
                    speakerLabel: excerpt.speakerLabel,
                    startedAt: excerpt.startedAt,
                    quote: Self.boundedQuote(liveExcerpt, maxChars: 240),
                    citation: excerpt.citation
                ))
            }
        }

        return (verifiedCommitments, verifiedExcerpts)
    }

    // MARK: - SQLite Entity & Evidence Lookup Helpers

    private struct SourceIdentifier: Hashable, Sendable {
        let type: MemorySourceType
        let id: String
    }

    private static func hasTable(_ name: String, in db: MemorySQLiteDatabase) throws -> Bool {
        try db.querySingle(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?;",
            bindings: [.text(name)]
        ) { stmt in
            MemorySQLiteDatabase.columnText(stmt, 0)
        } != nil
    }

    private static func detectCoverageMode(in db: MemorySQLiteDatabase) throws -> String {
        let statuses = try db.query("SELECT DISTINCT extraction_status FROM sources;") { stmt in
            (MemorySQLiteDatabase.columnText(stmt, 0) ?? "deterministic").lowercased()
        }
        return Self.classifyExtractionStatuses(statuses)
    }

    private static func classifyExtractionStatuses(_ statuses: [String]) -> String {
        let nonEmpty = Set(statuses.map { $0.lowercased() }.filter { !$0.isEmpty })
        if nonEmpty.isEmpty || nonEmpty == ["deterministic"] {
            return MemorySchemaConstants.coverageModeDeterministicOnly
        }
        if nonEmpty == ["enriched"] {
            return MemorySchemaConstants.coverageModeEnriched
        }
        return MemorySchemaConstants.coverageModeMixed
    }

    private static func computeCoverageMode(
        forSources sources: Set<SourceIdentifier>,
        statusBySource: [SourceIdentifier: String],
        fallback: String
    ) -> String {
        guard !sources.isEmpty else { return fallback }
        let matchedStatuses = sources.compactMap { statusBySource[$0] }
        guard !matchedStatuses.isEmpty else { return fallback }
        return classifyExtractionStatuses(matchedStatuses)
    }

    private static func fetchSourceExtractionStatuses(
        forResolvedEntityIDs entityIDs: [String],
        in db: MemorySQLiteDatabase
    ) throws -> [SourceIdentifier: String] {
        guard !entityIDs.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: entityIDs.count).joined(separator: ", ")
        let bindings = entityIDs.map(MemorySQLiteDatabase.BindValue.text)
        var result: [SourceIdentifier: String] = [:]
        let rows = try db.query(
            """
            SELECT DISTINCT s.source_type, s.source_id, s.extraction_status
            FROM source_mentions m
            JOIN sources s ON s.source_type = m.source_type AND s.source_id = m.source_id
            WHERE m.resolved_entity_id IN (\(placeholders));
            """,
            bindings: bindings
        ) { stmt -> (SourceIdentifier, String) in
            let rawType = MemorySQLiteDatabase.columnText(stmt, 0) ?? "meeting"
            let sourceID = MemorySQLiteDatabase.columnText(stmt, 1) ?? ""
            let status = (MemorySQLiteDatabase.columnText(stmt, 2) ?? "deterministic").lowercased()
            return (SourceIdentifier(type: MemorySourceType(rawValue: rawType) ?? .meeting, id: sourceID), status)
        }
        for (source, status) in rows {
            result[source] = status
        }
        return result
    }

    private static func fetchSourceExtractionStatuses(
        forSources sources: Set<SourceIdentifier>,
        in db: MemorySQLiteDatabase
    ) throws -> [SourceIdentifier: String] {
        guard !sources.isEmpty else { return [:] }
        var result: [SourceIdentifier: String] = [:]
        let list = Array(sources)
        let batchSize = 200
        var idx = 0
        while idx < list.count {
            let end = min(idx + batchSize, list.count)
            let batch = list[idx..<end]
            let predicates = Array(repeating: "(source_type = ? AND source_id = ?)", count: batch.count)
                .joined(separator: " OR ")
            var bindings: [MemorySQLiteDatabase.BindValue] = []
            bindings.reserveCapacity(batch.count * 2)
            for item in batch {
                bindings.append(.text(item.type.rawValue))
                bindings.append(.text(item.id))
            }
            let rows = try db.query(
                "SELECT source_type, source_id, extraction_status FROM sources WHERE \(predicates);",
                bindings: bindings
            ) { stmt -> (SourceIdentifier, String) in
                let rawType = MemorySQLiteDatabase.columnText(stmt, 0) ?? "meeting"
                let sourceID = MemorySQLiteDatabase.columnText(stmt, 1) ?? ""
                let status = (MemorySQLiteDatabase.columnText(stmt, 2) ?? "deterministic").lowercased()
                return (SourceIdentifier(type: MemorySourceType(rawValue: rawType) ?? .meeting, id: sourceID), status)
            }
            for (source, status) in rows {
                result[source] = status
            }
            idx = end
        }
        return result
    }

    private static func coverageNote(
        resolutionStatus: MemoryResolutionStatus,
        coverageMode: String,
        query: String
    ) -> String {
        switch resolutionStatus {
        case .noMatches:
            if coverageMode == MemorySchemaConstants.coverageModeDeterministicOnly {
                return "no_matches (deterministic_only_coverage)"
            }
            return "no_matches (coverage: \(coverageMode))"
        case .ambiguous:
            let preview = MemoryContextPacketSerializer.truncateUTF8(query, maxBytes: 48).text
            if coverageMode == MemorySchemaConstants.coverageModeDeterministicOnly {
                return "ambiguous_identity: multiple people matched '\(preview)' (deterministic_only_coverage)"
            }
            return "ambiguous_identity: multiple people matched '\(preview)' (coverage: \(coverageMode))"
        case .resolved:
            if coverageMode == MemorySchemaConstants.coverageModeDeterministicOnly {
                return "deterministic_only_coverage"
            }
            return "coverage: \(coverageMode)"
        case .unavailable:
            return "index_unavailable"
        }
    }

    private static func loadResolvedEntities(
        kind: String,
        in db: MemorySQLiteDatabase
    ) throws -> [MemoryResolvedEntity] {
        let aliasRows = try db.query(
            """
            SELECT
                entity_id, raw_key, alias_text, alias_normalized, key_origin,
                email, domain, mention_count, source_count, last_seen_at
            FROM resolved_aliases
            WHERE entity_kind = ?
            ORDER BY alias_id ASC;
            """,
            bindings: [.text(kind)]
        ) { stmt -> (String, MemoryResolvedAlias) in
            let entityID = MemorySQLiteDatabase.columnText(stmt, 0) ?? ""
            let alias = MemoryResolvedAlias(
                rawKey: MemorySQLiteDatabase.columnText(stmt, 1) ?? "",
                aliasText: MemorySQLiteDatabase.columnText(stmt, 2) ?? "",
                aliasNormalized: MemorySQLiteDatabase.columnText(stmt, 3) ?? "",
                keyOrigin: MemorySQLiteDatabase.columnText(stmt, 4) ?? "",
                email: MemorySQLiteDatabase.columnText(stmt, 5),
                domain: MemorySQLiteDatabase.columnText(stmt, 6),
                mentionCount: Int(MemorySQLiteDatabase.columnInt64(stmt, 7) ?? 0),
                sourceCount: Int(MemorySQLiteDatabase.columnInt64(stmt, 8) ?? 0),
                lastSeenAt: MemorySQLiteDatabase.columnDouble(stmt, 9).map(Date.init(timeIntervalSince1970:))
            )
            return (entityID, alias)
        }

        var aliasesByEntity: [String: [MemoryResolvedAlias]] = [:]
        for (entityID, alias) in aliasRows {
            aliasesByEntity[entityID, default: []].append(alias)
        }

        let decoder = JSONDecoder()
        return try db.query(
            """
            SELECT
                entity_id, entity_kind, canonical_key, display_name, email, domain,
                primary_key_origin, roles_json, mention_count, source_count, last_seen_at
            FROM resolved_entities
            WHERE entity_kind = ?
            ORDER BY mention_count DESC, COALESCE(last_seen_at, 0) DESC, entity_id ASC;
            """,
            bindings: [.text(kind)]
        ) { stmt in
            let entityID = MemorySQLiteDatabase.columnText(stmt, 0) ?? ""
            let rolesRaw = MemorySQLiteDatabase.columnText(stmt, 7) ?? "[]"
            let roles = (try? decoder.decode([String].self, from: Data(rolesRaw.utf8))) ?? []
            return MemoryResolvedEntity(
                entityID: entityID,
                entityKind: MemorySQLiteDatabase.columnText(stmt, 1) ?? kind,
                canonicalKey: MemorySQLiteDatabase.columnText(stmt, 2) ?? "",
                displayName: MemorySQLiteDatabase.columnText(stmt, 3) ?? "",
                email: MemorySQLiteDatabase.columnText(stmt, 4),
                domain: MemorySQLiteDatabase.columnText(stmt, 5),
                primaryKeyOrigin: MemorySQLiteDatabase.columnText(stmt, 6) ?? "",
                roles: roles,
                mentionCount: Int(MemorySQLiteDatabase.columnInt64(stmt, 8) ?? 0),
                sourceCount: Int(MemorySQLiteDatabase.columnInt64(stmt, 9) ?? 0),
                lastSeenAt: MemorySQLiteDatabase.columnDouble(stmt, 10).map(Date.init(timeIntervalSince1970:)),
                aliases: aliasesByEntity[entityID] ?? []
            )
        }
    }

    private static func matchPersonEntities(
        query: String,
        among people: [MemoryResolvedEntity]
    ) -> [MemoryResolvedEntity] {
        let qLower = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let qStripped = qLower.trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        guard !qStripped.isEmpty else { return [] }

        // 1. Exact entity_id or canonical_key match
        let exactIDMatches = people.filter {
            $0.entityID.lowercased() == qLower || $0.canonicalKey.lowercased() == qLower
        }
        if !exactIDMatches.isEmpty {
            return exactIDMatches
        }

        // 2. Exact email match (or alias email match)
        if qLower.contains("@"), !qLower.hasPrefix("@"), !qLower.hasSuffix("@") {
            let emailMatches = people.filter { entity in
                if entity.email?.lowercased() == qLower { return true }
                return entity.aliases.contains { $0.email?.lowercased() == qLower }
            }
            if !emailMatches.isEmpty {
                return emailMatches
            }
        }

        // 3. Explicit self / unknown queries
        if qStripped == "self" || qStripped == "me" || qStripped == "you" {
            return people.filter { $0.entityID == MemoryCanonicalEntityID.selfPerson }
        }
        if qStripped == "unknown" {
            return people.filter { $0.entityID == MemoryCanonicalEntityID.unknownPerson }
        }

        // 4. Conservative name / alias / token matching across all non-sentinel people.
        // Crucially, do NOT short-circuit on an unmerged name-only entity when email-backed
        // entities also share the queried token (e.g. querying "Alex" when alex@acme.com,
        // alex@beta.io, and person:name:alex exist MUST report all candidates as ambiguous!).
        let queryNorm = MemoryIdentityResolver.normalizeName(qStripped)
        let queryTokens = MemoryIdentityResolver.nameTokens(queryNorm)
        guard !queryTokens.isEmpty else { return [] }

        let searchablePeople = people.filter {
            $0.entityID != MemoryCanonicalEntityID.selfPerson
                && $0.entityID != MemoryCanonicalEntityID.unknownPerson
        }

        var matches: [MemoryResolvedEntity] = []
        for person in searchablePeople {
            if matchesPerson(person, queryNorm: queryNorm, queryTokens: queryTokens) {
                matches.append(person)
            }
        }
        return matches
    }

    private static func matchesPerson(
        _ person: MemoryResolvedEntity,
        queryNorm: String,
        queryTokens: [String]
    ) -> Bool {
        let displayNorm = MemoryIdentityResolver.normalizeName(person.displayName)
        if displayNorm == queryNorm {
            return true
        }
        for alias in person.aliases {
            if alias.aliasNormalized == queryNorm
                || MemoryIdentityResolver.normalizeName(alias.aliasText) == queryNorm
                || alias.rawKey.lowercased() == queryNorm
                || alias.rawKey.lowercased() == "slack:\(queryNorm)"
                || alias.rawKey.lowercased() == "name:\(queryNorm)" {
                return true
            }
        }

        // Collect all searchable tokens on this person (display name, aliases, email local-part)
        var candidateTokens = Set(MemoryIdentityResolver.nameTokens(displayNorm))
        for alias in person.aliases {
            candidateTokens.formUnion(MemoryIdentityResolver.nameTokens(alias.aliasNormalized))
            candidateTokens.formUnion(MemoryIdentityResolver.nameTokens(MemoryIdentityResolver.normalizeName(alias.aliasText)))
        }
        if let email = person.email,
           let local = email.split(separator: "@").first.map(String.init) {
            candidateTokens.formUnion(MemoryIdentityResolver.nameTokens(local))
        }

        // Every query token must match an exact token or a token prefix (length >= 2)
        return queryTokens.allSatisfy { qTok in
            candidateTokens.contains(qTok)
                || (qTok.count >= 2 && candidateTokens.contains { $0.hasPrefix(qTok) })
        }
    }

    private static func rankPersonCandidates(_ people: [MemoryResolvedEntity]) -> [MemoryPersonCandidate] {
        people.sorted { lhs, rhs in
            let lhsHasEmail = lhs.email != nil
            let rhsHasEmail = rhs.email != nil
            if lhsHasEmail != rhsHasEmail { return lhsHasEmail }
            if lhs.mentionCount != rhs.mentionCount { return lhs.mentionCount > rhs.mentionCount }
            let lhsTime = lhs.lastSeenAt?.timeIntervalSince1970 ?? 0
            let rhsTime = rhs.lastSeenAt?.timeIntervalSince1970 ?? 0
            if lhsTime != rhsTime { return lhsTime > rhsTime }
            return lhs.entityID < rhs.entityID
        }.map { entity in
            MemoryPersonCandidate(
                entityID: entity.entityID,
                displayName: entity.displayName,
                email: entity.email,
                domain: entity.domain,
                keyOrigins: entity.keyOrigins,
                mentionCount: entity.mentionCount,
                sourceCount: entity.sourceCount,
                lastSeenAt: entity.lastSeenAt
            )
        }
    }

    private static func findRelatedAmbiguousMentions(
        for target: MemoryResolvedEntity,
        among allPeople: [MemoryResolvedEntity]
    ) -> [MemoryPersonCandidate] {
        guard target.entityID != MemoryCanonicalEntityID.selfPerson,
              target.entityID != MemoryCanonicalEntityID.unknownPerson else {
            return []
        }
        let targetTokens = MemoryIdentityResolver.nameTokens(
            MemoryIdentityResolver.normalizeName(target.displayName)
        )
        guard let firstToken = targetTokens.first, firstToken.count >= 2 else { return [] }

        let unmergedRelated = allPeople.filter { other in
            guard other.entityID != target.entityID,
                  other.email == nil,
                  other.entityID != MemoryCanonicalEntityID.selfPerson,
                  other.entityID != MemoryCanonicalEntityID.unknownPerson else {
                return false
            }
            let otherNorm = MemoryIdentityResolver.normalizeName(other.displayName)
            let otherTokens = MemoryIdentityResolver.nameTokens(otherNorm)
            return otherTokens == [firstToken] || otherNorm == MemoryIdentityResolver.normalizeName(target.displayName)
        }
        return rankPersonCandidates(unmergedRelated)
    }

    private static func matchTopicOrDomainEntities(
        query: String,
        among entities: [MemoryResolvedEntity]
    ) -> [MemoryResolvedEntity] {
        let qNorm = MemorySourceSnapshotBuilder.normalizeTopicLabel(query)
        let qTokens = MemoryIdentityResolver.nameTokens(qNorm)
        guard !qNorm.isEmpty else { return [] }

        return entities.filter { entity in
            let canonical = entity.canonicalKey.lowercased()
            let displayNorm = MemorySourceSnapshotBuilder.normalizeTopicLabel(entity.displayName)
            if canonical == qNorm
                || canonical == "topic:\(qNorm)"
                || canonical == "domain:\(qNorm)"
                || displayNorm == qNorm
                || entity.domain?.lowercased() == qNorm {
                return true
            }
            if entity.aliases.contains(where: { $0.aliasNormalized == qNorm }) {
                return true
            }
            guard !qTokens.isEmpty else { return false }
            var entityTokens = Set(MemoryIdentityResolver.nameTokens(displayNorm))
            if let domain = entity.domain {
                entityTokens.formUnion(MemoryIdentityResolver.nameTokens(domain))
            }
            for alias in entity.aliases {
                entityTokens.formUnion(MemoryIdentityResolver.nameTokens(alias.aliasNormalized))
            }
            return qTokens.allSatisfy { qTok in
                entityTokens.contains(qTok)
                    || (qTok.count >= 3 && entityTokens.contains { $0.hasPrefix(qTok) })
            }
        }
    }

    private static func fetchCommitmentsForEntity(
        entityID: String,
        dismissedKeys: Set<String>,
        fromEpoch: Double?,
        toEpoch: Double?,
        limit: Int,
        now: Date,
        in db: MemorySQLiteDatabase
    ) throws -> [MemoryCommitmentItem] {
        var whereClauses = ["c.kind = 'commitment'", "c.owner_entity_id = ?"]
        var bindings: [MemorySQLiteDatabase.BindValue] = [.text(entityID)]
        if let fromEpoch {
            whereClauses.append("c.observed_at >= ?")
            bindings.append(.double(fromEpoch))
        }
        if let toEpoch {
            whereClauses.append("c.observed_at <= ?")
            bindings.append(.double(toEpoch))
        }
        bindings.append(.int(Int64(max(limit * 2, 100))))

        let sql = """
        SELECT
            c.source_type,
            c.source_id,
            c.revision_hash,
            c.stable_item_id,
            c.text,
            c.owner_raw_key,
            c.owner_role,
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
            e.display_name AS owner_display_name
        FROM claim_observations c
        JOIN sources s ON s.source_type = c.source_type AND s.source_id = c.source_id
        LEFT JOIN resolved_entities e ON e.entity_id = c.owner_entity_id
        WHERE \(whereClauses.joined(separator: " AND "))
        ORDER BY c.explicit_completed ASC, c.observed_at DESC, c.obs_id ASC
        LIMIT ?;
        """

        let rows = try mapCommitmentRows(sql: sql, bindings: bindings, now: now, in: db)
        let active = rows.filter { !dismissedKeys.contains($0.stableItemID) }
        return sortCommitmentsByPriority(active, limit: limit)
    }

    private static func fetchCommitmentsForSourcesAndTopics(
        sources: [SourceIdentifier],
        topicRawKeys: Set<String>,
        dismissedKeys: Set<String>,
        fromEpoch: Double?,
        toEpoch: Double?,
        limit: Int,
        now: Date,
        in db: MemorySQLiteDatabase
    ) throws -> [MemoryCommitmentItem] {
        guard !sources.isEmpty || !topicRawKeys.isEmpty else { return [] }

        var matchClauses: [String] = []
        var bindings: [MemorySQLiteDatabase.BindValue] = []

        if !sources.isEmpty {
            let cappedSources = Array(sources.prefix(80))
            let tupleClauses = cappedSources.map { _ in "(c.source_type = ? AND c.source_id = ?)" }
            matchClauses.append("(\(tupleClauses.joined(separator: " OR ")))")
            for src in cappedSources {
                bindings.append(.text(src.type.rawValue))
                bindings.append(.text(src.id))
            }
        }
        if !topicRawKeys.isEmpty {
            let sortedTopics = Array(topicRawKeys).sorted().prefix(20)
            let placeholders = Array(repeating: "?", count: sortedTopics.count).joined(separator: ", ")
            matchClauses.append("LOWER(COALESCE(c.topic_raw_key, '')) IN (\(placeholders))")
            for key in sortedTopics {
                bindings.append(.text(key.lowercased()))
            }
        }

        var whereClauses = ["c.kind = 'commitment'", "(\(matchClauses.joined(separator: " OR ")))"]
        if let fromEpoch {
            whereClauses.append("c.observed_at >= ?")
            bindings.append(.double(fromEpoch))
        }
        if let toEpoch {
            whereClauses.append("c.observed_at <= ?")
            bindings.append(.double(toEpoch))
        }
        bindings.append(.int(Int64(max(limit * 2, 100))))

        let sql = """
        SELECT
            c.source_type,
            c.source_id,
            c.revision_hash,
            c.stable_item_id,
            c.text,
            c.owner_raw_key,
            c.owner_role,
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
            e.display_name AS owner_display_name
        FROM claim_observations c
        JOIN sources s ON s.source_type = c.source_type AND s.source_id = c.source_id
        LEFT JOIN resolved_entities e ON e.entity_id = c.owner_entity_id
        WHERE \(whereClauses.joined(separator: " AND "))
        ORDER BY c.explicit_completed ASC, c.observed_at DESC, c.obs_id ASC
        LIMIT ?;
        """

        let rows = try mapCommitmentRows(sql: sql, bindings: bindings, now: now, in: db)
        let active = rows.filter { !dismissedKeys.contains($0.stableItemID) }
        return sortCommitmentsByPriority(active, limit: limit)
    }

    private static func mapCommitmentRows(
        sql: String,
        bindings: [MemorySQLiteDatabase.BindValue],
        now: Date,
        in db: MemorySQLiteDatabase
    ) throws -> [MemoryCommitmentItem] {
        try db.query(sql, bindings: bindings) { stmt in
            let rawType = MemorySQLiteDatabase.columnText(stmt, 0) ?? "meeting"
            let sourceType = MemorySourceType(rawValue: rawType) ?? .meeting
            let sourceID = MemorySQLiteDatabase.columnText(stmt, 1) ?? ""
            let revisionHash = MemorySQLiteDatabase.columnText(stmt, 2) ?? ""
            let stableItemID = MemorySQLiteDatabase.columnText(stmt, 3) ?? ""
            let text = MemorySQLiteDatabase.columnText(stmt, 4) ?? ""
            let ownerRawKey = MemorySQLiteDatabase.columnText(stmt, 5)
            let ownerRole = MemorySQLiteDatabase.columnText(stmt, 6) ?? "me"
            let dueText = MemorySQLiteDatabase.columnText(stmt, 7)
            let dueAt = MemorySQLiteDatabase.columnDouble(stmt, 8).map(Date.init(timeIntervalSince1970:))
            let explicitCompleted = (MemorySQLiteDatabase.columnInt64(stmt, 9) ?? 0) != 0
            let fieldVariant = MemorySQLiteDatabase.columnText(stmt, 10) ?? MemoryFieldVariant.actionItem
            let byteStart = Int(MemorySQLiteDatabase.columnInt64(stmt, 11) ?? 0)
            let byteEnd = Int(MemorySQLiteDatabase.columnInt64(stmt, 12) ?? 0)
            let speakerKey = MemorySQLiteDatabase.columnText(stmt, 13)
            let timestampSec = MemorySQLiteDatabase.columnDouble(stmt, 14)
            let quote = MemorySQLiteDatabase.columnText(stmt, 15) ?? text
            let observedAt = Date(timeIntervalSince1970: MemorySQLiteDatabase.columnDouble(stmt, 16) ?? 0)
            let sourceTitle = MemorySQLiteDatabase.columnText(stmt, 17) ?? ""
            let ownerDisplayName = MemorySQLiteDatabase.columnText(stmt, 18)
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
                quote: Self.boundedQuote(quote, maxChars: 240),
                citation: citation
            )
        }
    }

    private static func sortCommitmentsByPriority(_ items: [MemoryCommitmentItem], limit: Int) -> [MemoryCommitmentItem] {
        func statusRank(_ status: MemoryClaimStatus) -> Int {
            switch status {
            case .drifting: return 0
            case .open: return 1
            case .completed: return 2
            }
        }
        return Array(items.sorted { lhs, rhs in
            let lr = statusRank(lhs.status)
            let rr = statusRank(rhs.status)
            if lr != rr { return lr < rr }
            if lhs.observedAt != rhs.observedAt { return lhs.observedAt > rhs.observedAt }
            return lhs.stableItemID < rhs.stableItemID
        }.prefix(limit))
    }

    private static func fetchExcerptsForPerson(
        entity: MemoryResolvedEntity,
        fromEpoch: Double?,
        toEpoch: Double?,
        limit: Int,
        in db: MemorySQLiteDatabase
    ) throws -> [MemoryCitedExcerpt] {
        var whereClauses = [
            "c.field_variant NOT IN (?, ?)",
        ]
        var bindings: [MemorySQLiteDatabase.BindValue] = [
            .text(entity.entityID),
            .text(entity.entityID),
            .text(MemoryFieldVariant.title),
            .text(MemoryFieldVariant.actionItem),
        ]
        if let fromEpoch {
            whereClauses.append("COALESCE(s.started_at, s.source_updated_at) >= ?")
            bindings.append(.double(fromEpoch))
        }
        if let toEpoch {
            whereClauses.append("COALESCE(s.started_at, s.source_updated_at) <= ?")
            bindings.append(.double(toEpoch))
        }
        bindings.append(.int(Int64(max(limit * 4, 160))))

        let sql = """
        WITH person_sources AS (
            SELECT source_type, source_id
            FROM source_mentions
            WHERE resolved_entity_id = ?
            UNION
            SELECT source_type, source_id
            FROM claim_observations
            WHERE owner_entity_id = ?
        )
        SELECT
            c.source_type,
            c.source_id,
            c.revision_hash,
            c.field_variant,
            c.byte_start,
            c.byte_end,
            c.speaker_key,
            c.speaker_label,
            c.timestamp_sec,
            c.text,
            s.title,
            s.app_name,
            COALESCE(s.started_at, s.source_updated_at) AS event_time
        FROM person_sources ps
        JOIN sources s ON s.source_type = ps.source_type AND s.source_id = ps.source_id
        JOIN chunks c ON c.source_type = s.source_type AND c.source_id = s.source_id
        WHERE \(whereClauses.joined(separator: " AND "))
        ORDER BY COALESCE(s.started_at, s.source_updated_at) DESC, c.chunk_id ASC
        LIMIT ?;
        """

        // Collect this person's speaker raw keys and alias labels to prioritize direct utterances.
        let speakerRawKeys = Set(entity.aliases.map { $0.rawKey.lowercased() })
        let aliasNames = Set(
            [MemoryIdentityResolver.normalizeName(entity.displayName)]
                + entity.aliases.map(\.aliasNormalized)
        )

        struct RankedExcerpt {
            let priority: Int
            let excerpt: MemoryCitedExcerpt
        }

        let rows: [RankedExcerpt] = try db.query(sql, bindings: bindings) { stmt in
            let rawType = MemorySQLiteDatabase.columnText(stmt, 0) ?? "meeting"
            let sourceType = MemorySourceType(rawValue: rawType) ?? .meeting
            let sourceID = MemorySQLiteDatabase.columnText(stmt, 1) ?? ""
            let revisionHash = MemorySQLiteDatabase.columnText(stmt, 2) ?? ""
            let fieldVariant = MemorySQLiteDatabase.columnText(stmt, 3) ?? ""
            let byteStart = Int(MemorySQLiteDatabase.columnInt64(stmt, 4) ?? 0)
            let byteEnd = Int(MemorySQLiteDatabase.columnInt64(stmt, 5) ?? 0)
            let speakerKey = MemorySQLiteDatabase.columnText(stmt, 6)
            let speakerLabel = MemorySQLiteDatabase.columnText(stmt, 7)
            let timestampSec = MemorySQLiteDatabase.columnDouble(stmt, 8)
            let text = MemorySQLiteDatabase.columnText(stmt, 9) ?? ""
            let title = MemorySQLiteDatabase.columnText(stmt, 10) ?? ""
            let appName = MemorySQLiteDatabase.columnText(stmt, 11)
            let eventTime = MemorySQLiteDatabase.columnDouble(stmt, 12).map(Date.init(timeIntervalSince1970:))

            let isDirectSpeaker: Bool = {
                if let sk = speakerKey?.lowercased(), speakerRawKeys.contains(sk) {
                    return true
                }
                if let sl = speakerLabel.map(MemoryIdentityResolver.normalizeName), aliasNames.contains(sl) {
                    return true
                }
                return false
            }()

            let priority: Int
            if isDirectSpeaker {
                priority = 0
            } else if sourceType == .dictation {
                priority = 1
            } else if fieldVariant == MemoryFieldVariant.transcript || fieldVariant == MemoryFieldVariant.postMeetingNotes {
                priority = 2
            } else {
                priority = 3
            }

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
            return RankedExcerpt(
                priority: priority,
                excerpt: MemoryCitedExcerpt(
                    sourceType: sourceType,
                    sourceID: sourceID,
                    title: title,
                    appName: appName,
                    speakerLabel: speakerLabel,
                    startedAt: eventTime,
                    quote: Self.boundedQuote(text, maxChars: 240),
                    citation: citation
                )
            )
        }

        let sorted = rows.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            let lTime = lhs.excerpt.startedAt?.timeIntervalSince1970 ?? 0
            let rTime = rhs.excerpt.startedAt?.timeIntervalSince1970 ?? 0
            if lTime != rTime { return lTime > rTime }
            return lhs.excerpt.citation.byteStart < rhs.excerpt.citation.byteStart
        }

        return Array(sorted.prefix(limit).map(\.excerpt))
    }

    private static func fetchTopExcerptsForSources(
        sources: [SourceIdentifier],
        fromEpoch: Double?,
        toEpoch: Double?,
        limit: Int,
        in db: MemorySQLiteDatabase
    ) throws -> [MemoryCitedExcerpt] {
        guard !sources.isEmpty else { return [] }
        let cappedSources = Array(sources.prefix(60))
        let tupleClauses = cappedSources.map { _ in "(c.source_type = ? AND c.source_id = ?)" }
        var bindings: [MemorySQLiteDatabase.BindValue] = []
        for src in cappedSources {
            bindings.append(.text(src.type.rawValue))
            bindings.append(.text(src.id))
        }
        var whereClauses = [
            "(\(tupleClauses.joined(separator: " OR ")))",
            "c.field_variant NOT IN (?, ?)",
        ]
        bindings.append(.text(MemoryFieldVariant.title))
        bindings.append(.text(MemoryFieldVariant.actionItem))
        if let fromEpoch {
            whereClauses.append("COALESCE(s.started_at, s.source_updated_at) >= ?")
            bindings.append(.double(fromEpoch))
        }
        if let toEpoch {
            whereClauses.append("COALESCE(s.started_at, s.source_updated_at) <= ?")
            bindings.append(.double(toEpoch))
        }
        bindings.append(.int(Int64(limit)))

        let sql = """
        SELECT
            c.source_type,
            c.source_id,
            c.revision_hash,
            c.field_variant,
            c.byte_start,
            c.byte_end,
            c.speaker_key,
            c.speaker_label,
            c.timestamp_sec,
            c.text,
            s.title,
            s.app_name,
            COALESCE(s.started_at, s.source_updated_at) AS event_time
        FROM chunks c
        JOIN sources s ON s.source_type = c.source_type AND s.source_id = c.source_id
        WHERE \(whereClauses.joined(separator: " AND "))
        ORDER BY COALESCE(s.started_at, s.source_updated_at) DESC, c.chunk_id ASC
        LIMIT ?;
        """

        return try db.query(sql, bindings: bindings) { stmt in
            let rawType = MemorySQLiteDatabase.columnText(stmt, 0) ?? "meeting"
            let sourceType = MemorySourceType(rawValue: rawType) ?? .meeting
            let sourceID = MemorySQLiteDatabase.columnText(stmt, 1) ?? ""
            let revisionHash = MemorySQLiteDatabase.columnText(stmt, 2) ?? ""
            let fieldVariant = MemorySQLiteDatabase.columnText(stmt, 3) ?? ""
            let byteStart = Int(MemorySQLiteDatabase.columnInt64(stmt, 4) ?? 0)
            let byteEnd = Int(MemorySQLiteDatabase.columnInt64(stmt, 5) ?? 0)
            let speakerKey = MemorySQLiteDatabase.columnText(stmt, 6)
            let speakerLabel = MemorySQLiteDatabase.columnText(stmt, 7)
            let timestampSec = MemorySQLiteDatabase.columnDouble(stmt, 8)
            let text = MemorySQLiteDatabase.columnText(stmt, 9) ?? ""
            let title = MemorySQLiteDatabase.columnText(stmt, 10) ?? ""
            let appName = MemorySQLiteDatabase.columnText(stmt, 11)
            let eventTime = MemorySQLiteDatabase.columnDouble(stmt, 12).map(Date.init(timeIntervalSince1970:))

            return MemoryCitedExcerpt(
                sourceType: sourceType,
                sourceID: sourceID,
                title: title,
                appName: appName,
                speakerLabel: speakerLabel,
                startedAt: eventTime,
                quote: Self.boundedQuote(text, maxChars: 240),
                citation: MemoryCitation(
                    sourceType: sourceType,
                    sourceID: sourceID,
                    fieldVariant: fieldVariant,
                    revisionHash: revisionHash,
                    byteStart: byteStart,
                    byteEnd: byteEnd,
                    speakerKey: speakerKey,
                    timestampSec: timestampSec
                )
            )
        }
    }

    private static func fetchRelatedPeople(
        forSources sources: [SourceIdentifier],
        in db: MemorySQLiteDatabase
    ) throws -> [MemoryPersonCandidate] {
        guard !sources.isEmpty else { return [] }
        let cappedSources = Array(sources.prefix(80))
        let tupleClauses = cappedSources.map { _ in "(m.source_type = ? AND m.source_id = ?)" }
        var bindings: [MemorySQLiteDatabase.BindValue] = []
        for src in cappedSources {
            bindings.append(.text(src.type.rawValue))
            bindings.append(.text(src.id))
        }

        let entityIDs = try db.query(
            """
            SELECT m.resolved_entity_id, COUNT(*) AS overlap_count
            FROM source_mentions m
            JOIN resolved_entities e ON e.entity_id = m.resolved_entity_id
            WHERE e.entity_kind = 'person'
              AND e.entity_id != 'person:unknown'
              AND (\(tupleClauses.joined(separator: " OR ")))
            GROUP BY m.resolved_entity_id
            ORDER BY overlap_count DESC, m.resolved_entity_id ASC
            LIMIT 25;
            """,
            bindings: bindings
        ) { stmt -> (String, Int) in
            (
                MemorySQLiteDatabase.columnText(stmt, 0) ?? "",
                Int(MemorySQLiteDatabase.columnInt64(stmt, 1) ?? 0)
            )
        }

        let overlapByID = Dictionary(uniqueKeysWithValues: entityIDs)
        let idSet = Set(entityIDs.map(\.0))
        guard !idSet.isEmpty else { return [] }

        let allPeople = try loadResolvedEntities(kind: MemoryEntityKind.person.rawValue, in: db)
        let matched = allPeople.filter { idSet.contains($0.entityID) }
        return matched.sorted { lhs, rhs in
            let lOverlap = overlapByID[lhs.entityID] ?? 0
            let rOverlap = overlapByID[rhs.entityID] ?? 0
            if lOverlap != rOverlap { return lOverlap > rOverlap }
            let lhsHasEmail = lhs.email != nil
            let rhsHasEmail = rhs.email != nil
            if lhsHasEmail != rhsHasEmail { return lhsHasEmail }
            if lhs.mentionCount != rhs.mentionCount { return lhs.mentionCount > rhs.mentionCount }
            return lhs.entityID < rhs.entityID
        }.map { entity in
            MemoryPersonCandidate(
                entityID: entity.entityID,
                displayName: entity.displayName,
                email: entity.email,
                domain: entity.domain,
                keyOrigins: entity.keyOrigins,
                mentionCount: entity.mentionCount,
                sourceCount: entity.sourceCount,
                lastSeenAt: entity.lastSeenAt
            )
        }
    }
}

private extension String {
    var nonEmptyPacketString: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
