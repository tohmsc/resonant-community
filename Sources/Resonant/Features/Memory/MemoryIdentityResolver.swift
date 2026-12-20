import Foundation

/// Pure, deterministic, conservative identity resolver for Unified Memory.
///
/// Design invariants:
/// - **Email-first normalization:** Normalized email addresses form canonical person keys
///   (`person:email:<email>`).
/// - **Strict `key_origin` preservation:** Every alias retains its exact origin
///   (`email`, `voiceprint_verified`, `voiceprint_name_fallback`, `calendar_name`,
///   `slack_recipient`, `extracted_name`, `domain`, `topic_label`, `self`, `unknown`).
/// - **Zero false homonym merges:** Two distinct email entities sharing a display/first name
///   never merge; ambiguous name-only mentions stay unmerged (`person:name:<name>`).
/// - **Voiceprint discipline:** Only vault entries with a verified non-empty email link via
///   `voiceprint_verified`; entries without email stay `voiceprint_name_fallback` and are
///   NEVER auto-promoted to email-grade identity. Clearing/deleting vault entries revokes
///   vault-derived links immediately on re-resolution.
/// - **Strict `self` & `unknown` isolation:** `person:self` and `person:unknown` never merge
///   with external people.
/// - **Durable overrides with `doNotMerge` precedence:** `doNotMerge` overrides block both
///   automatic attachment and conflicting `merge` overrides, including transitive merges.
/// - **Single-source retraction:** All aggregates are derived purely from live `source_mentions`
///   and `claim_observations` rows inside the SQLite write transaction.
enum MemoryIdentityResolver {

    struct MentionInput: Sendable, Equatable {
        let mentionID: Int64
        let sourceType: MemorySourceType
        let sourceID: String
        let entityKind: String
        let rawKey: String
        let keyOrigin: String
        let displayName: String
        let email: String?
        let domain: String?
        let role: String
        let seenAt: Date?
    }

    struct ClaimInput: Sendable, Equatable {
        let obsID: Int64
        let sourceType: MemorySourceType
        let sourceID: String
        let ownerRawKey: String?
        let ownerRole: String
        let counterpartyRawKey: String?
        let topicRawKey: String?
        let observedAt: Date
    }

    struct ResolutionOutput: Sendable, Equatable {
        let entities: [MemoryResolvedEntity]
        let mentionEntityIDByMentionID: [Int64: String]
        let claimOwnerEntityIDByObsID: [Int64: String]
    }

    // MARK: - Transactional SQLite Materialization

    /// Recomputes `resolved_entities`, `resolved_aliases`, `source_mentions.resolved_entity_id`,
    /// and `claim_observations.owner_entity_id` purely from live rows in `db`.
    /// Must be invoked inside an active write transaction on `db`.
    static func materializeUnlocked(
        into db: MemorySQLiteDatabase,
        voiceprints: [MeetingVoiceprintVault.SpeakerVoiceprint],
        overrides: MemoryOverrides,
        selfEmail: String? = nil
    ) throws {
        let mentionsWithExisting: [(mention: MentionInput, existingEntityID: String?)] = try db.query(
            """
            SELECT
                m.mention_id,
                m.source_type,
                m.source_id,
                m.entity_kind,
                m.raw_key,
                m.key_origin,
                m.display_name,
                m.email,
                m.domain,
                m.role,
                COALESCE(s.started_at, s.source_updated_at) AS seen_at,
                m.resolved_entity_id
            FROM source_mentions m
            JOIN sources s ON s.source_type = m.source_type AND s.source_id = m.source_id
            ORDER BY m.mention_id ASC;
            """
        ) { stmt in
            let rawType = MemorySQLiteDatabase.columnText(stmt, 1) ?? "meeting"
            let mention = MentionInput(
                mentionID: MemorySQLiteDatabase.columnInt64(stmt, 0) ?? 0,
                sourceType: MemorySourceType(rawValue: rawType) ?? .meeting,
                sourceID: MemorySQLiteDatabase.columnText(stmt, 2) ?? "",
                entityKind: MemorySQLiteDatabase.columnText(stmt, 3) ?? MemoryEntityKind.person.rawValue,
                rawKey: MemorySQLiteDatabase.columnText(stmt, 4) ?? "",
                keyOrigin: MemorySQLiteDatabase.columnText(stmt, 5) ?? MemoryKeyOrigin.extractedName,
                displayName: MemorySQLiteDatabase.columnText(stmt, 6) ?? "",
                email: MemorySQLiteDatabase.columnText(stmt, 7),
                domain: MemorySQLiteDatabase.columnText(stmt, 8),
                role: MemorySQLiteDatabase.columnText(stmt, 9) ?? "mention",
                seenAt: MemorySQLiteDatabase.columnDouble(stmt, 10).map(Date.init(timeIntervalSince1970:))
            )
            let existingEntityID = MemorySQLiteDatabase.columnText(stmt, 11)
            return (mention, existingEntityID)
        }
        let mentions = mentionsWithExisting.map(\.mention)
        let existingMentionEntityIDByID: [Int64: String?] = Dictionary(
            mentionsWithExisting.map { ($0.mention.mentionID, $0.existingEntityID) },
            uniquingKeysWith: { first, _ in first }
        )

        let claimsWithExisting: [(claim: ClaimInput, existingOwnerEntityID: String?)] = try db.query(
            """
            SELECT
                c.obs_id,
                c.source_type,
                c.source_id,
                c.owner_raw_key,
                c.owner_role,
                c.counterparty_raw_key,
                c.topic_raw_key,
                c.observed_at,
                c.owner_entity_id
            FROM claim_observations c
            ORDER BY c.obs_id ASC;
            """
        ) { stmt in
            let rawType = MemorySQLiteDatabase.columnText(stmt, 1) ?? "meeting"
            let claim = ClaimInput(
                obsID: MemorySQLiteDatabase.columnInt64(stmt, 0) ?? 0,
                sourceType: MemorySourceType(rawValue: rawType) ?? .meeting,
                sourceID: MemorySQLiteDatabase.columnText(stmt, 2) ?? "",
                ownerRawKey: MemorySQLiteDatabase.columnText(stmt, 3),
                ownerRole: MemorySQLiteDatabase.columnText(stmt, 4) ?? "me",
                counterpartyRawKey: MemorySQLiteDatabase.columnText(stmt, 5),
                topicRawKey: MemorySQLiteDatabase.columnText(stmt, 6),
                observedAt: Date(timeIntervalSince1970: MemorySQLiteDatabase.columnDouble(stmt, 7) ?? 0)
            )
            let existingOwnerEntityID = MemorySQLiteDatabase.columnText(stmt, 8)
            return (claim, existingOwnerEntityID)
        }
        let claims = claimsWithExisting.map(\.claim)
        let existingClaimOwnerEntityIDByID: [Int64: String?] = Dictionary(
            claimsWithExisting.map { ($0.claim.obsID, $0.existingOwnerEntityID) },
            uniquingKeysWith: { first, _ in first }
        )

        let hasLegacySources = try db.hasLegacyExtractorSources()

        try db.execute("DELETE FROM resolved_aliases;")
        try db.execute("DELETE FROM resolved_entities;")

        guard !mentions.isEmpty || !claims.isEmpty else {
            try finalizeMaterializationMetaUnlocked(into: db, hasLegacySources: hasLegacySources)
            return
        }

        let output = resolve(
            mentions: mentions,
            claims: claims,
            voiceprints: voiceprints,
            overrides: overrides,
            selfEmail: selfEmail
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        for entity in output.entities {
            let rolesJSON: String
            if let data = try? encoder.encode(entity.roles),
               let str = String(data: data, encoding: .utf8) {
                rolesJSON = str
            } else {
                rolesJSON = "[]"
            }

            try db.execute(
                """
                INSERT INTO resolved_entities(
                    entity_id, entity_kind, canonical_key, display_name,
                    email, domain, primary_key_origin, roles_json,
                    mention_count, source_count, last_seen_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                bindings: [
                    .text(entity.entityID),
                    .text(entity.entityKind),
                    .text(entity.canonicalKey),
                    .text(entity.displayName),
                    entity.email.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                    entity.domain.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                    .text(entity.primaryKeyOrigin),
                    .text(rolesJSON),
                    .int(Int64(entity.mentionCount)),
                    .int(Int64(entity.sourceCount)),
                    entity.lastSeenAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                ]
            )

            for alias in entity.aliases {
                try db.execute(
                    """
                    INSERT INTO resolved_aliases(
                        entity_id, entity_kind, raw_key, alias_text, alias_normalized,
                        key_origin, email, domain, mention_count, source_count, last_seen_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """,
                    bindings: [
                        .text(entity.entityID),
                        .text(entity.entityKind),
                        .text(alias.rawKey),
                        .text(alias.aliasText),
                        .text(alias.aliasNormalized),
                        .text(alias.keyOrigin),
                        alias.email.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                        alias.domain.map(MemorySQLiteDatabase.BindValue.text) ?? .null,
                        .int(Int64(alias.mentionCount)),
                        .int(Int64(alias.sourceCount)),
                        alias.lastSeenAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                    ]
                )
            }
        }

        for (mentionID, entityID) in output.mentionEntityIDByMentionID.sorted(by: { $0.key < $1.key }) {
            if existingMentionEntityIDByID[mentionID] != entityID {
                try db.execute(
                    "UPDATE source_mentions SET resolved_entity_id = ? WHERE mention_id = ?;",
                    bindings: [.text(entityID), .int(mentionID)]
                )
            }
        }

        for (obsID, ownerEntityID) in output.claimOwnerEntityIDByObsID.sorted(by: { $0.key < $1.key }) {
            if existingClaimOwnerEntityIDByID[obsID] != ownerEntityID {
                try db.execute(
                    "UPDATE claim_observations SET owner_entity_id = ? WHERE obs_id = ?;",
                    bindings: [.text(ownerEntityID), .int(obsID)]
                )
            }
        }

        try finalizeMaterializationMetaUnlocked(into: db, hasLegacySources: hasLegacySources)
    }

    /// Stamps `identity_resolver_version` current ONLY when ZERO legacy-extractor sources remain.
    /// While any source in `sources` still has `extractor_version < MemorySchemaConstants.extractorVersion`,
    /// keeps `identity_refresh_required = "1"` and fences `meta["state"] = "stale"` (never emitting `.ready`)
    /// so intermediate batches of a multi-batch upgrade can never expose false attributions.
    private static func finalizeMaterializationMetaUnlocked(
        into db: MemorySQLiteDatabase,
        hasLegacySources: Bool
    ) throws {
        if hasLegacySources {
            try db.writeMetaValue("1", forKey: "identity_refresh_required")
            let existingExtractor = try db.readMetaValue(forKey: "extractor_version").flatMap(Int.init)
            if existingExtractor == nil || existingExtractor! >= MemorySchemaConstants.extractorVersion {
                let legacyVersion = try db.minimumLegacyExtractorVersion()
                try db.writeMetaValue("\(legacyVersion)", forKey: "extractor_version")
            }
            let currentState = try db.readMetaValue(forKey: "state")
            if currentState == nil || currentState == MemoryIndexState.ready.rawValue {
                try db.writeMetaValue(MemoryIndexState.stale.rawValue, forKey: "state")
            }
        } else {
            try db.writeMetaValue(
                "\(MemorySchemaConstants.identityResolverVersion)",
                forKey: "identity_resolver_version"
            )
        }
    }

    // MARK: - Pure Conservative Resolution Engine

    private struct SourceRef: Hashable {
        let type: MemorySourceType
        let id: String
    }

    private struct ClassifiedAtom {
        let mentionID: Int64?
        let sourceRef: SourceRef
        let entityKind: String
        let rawKey: String
        let displayName: String
        /// Normalized explicit human display name supplied directly with an `email` source
        /// (never derived from `PeopleDirectoryBuilder.fallbackDisplayName(fromEmail:)` or
        /// bare email local-parts). Used exclusively for Stage 2 auto-attachment.
        let explicitDisplayName: String?
        let aliasNormalized: String
        let effectiveKeyOrigin: String
        let email: String?
        let domain: String?
        let role: String
        let seenAt: Date?
        let initialEntityID: String
        let canonicalKey: String
        let allowAutoEmailAttachment: Bool
        let isProtectedSentinel: Bool
        let overrideKeys: Set<String>
    }

    private struct MutableCluster {
        var entityID: String
        var entityKind: String
        var canonicalKey: String
        var email: String?
        var domain: String?
        var isProtectedSentinel: Bool
        var allowAutoEmailAttachment: Bool
        var explicitDisplayNames: Set<String>
        var atoms: [ClassifiedAtom]
        var componentKeys: Set<String>
    }

    private struct DoNotMergePair: Hashable {
        let lhs: String
        let rhs: String

        init?(_ a: String, _ b: String) {
            let normA = MemoryIdentityResolver.normalizeOverrideKey(a)
            let normB = MemoryIdentityResolver.normalizeOverrideKey(b)
            guard !normA.isEmpty, !normB.isEmpty, normA != normB else { return nil }
            if normA <= normB {
                self.lhs = normA
                self.rhs = normB
            } else {
                self.lhs = normB
                self.rhs = normA
            }
        }
    }

    private struct VoiceprintIndex {
        struct MeetingContributorEntry {
            let voiceprint: MeetingVoiceprintVault.SpeakerVoiceprint
            let names: Set<String>
        }

        let all: [MeetingVoiceprintVault.SpeakerVoiceprint]
        let byPersonKey: [String: MeetingVoiceprintVault.SpeakerVoiceprint]
        let byEmail: [String: MeetingVoiceprintVault.SpeakerVoiceprint]
        let byMeetingID: [String: [MeetingContributorEntry]]

        init(voiceprints: [MeetingVoiceprintVault.SpeakerVoiceprint]) {
            self.all = voiceprints
            var byKey: [String: MeetingVoiceprintVault.SpeakerVoiceprint] = [:]
            var byEmailMap: [String: MeetingVoiceprintVault.SpeakerVoiceprint] = [:]
            var byMeeting: [String: [MeetingContributorEntry]] = [:]

            for vp in voiceprints {
                let normKey = vp.personKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !normKey.isEmpty {
                    byKey[normKey] = vp
                }
                for aliasKey in vp.allPersonKeys {
                    byKey[aliasKey] = byKey[aliasKey] ?? vp
                }
                if let email = MemoryIdentityResolver.normalizeEmail(vp.email) {
                    byEmailMap[email] = vp
                    byKey[email] = byKey[email] ?? vp
                }
                for aliasEmailRaw in vp.allEmails {
                    if let aliasEmail = MemoryIdentityResolver.normalizeEmail(aliasEmailRaw) {
                        byEmailMap[aliasEmail] = byEmailMap[aliasEmail] ?? vp
                        byKey[aliasEmail] = byKey[aliasEmail] ?? vp
                    }
                }
                var namesByMeetingID: [String: Set<String>] = [:]
                let vpNormName = MemoryIdentityResolver.normalizeName(vp.displayName)
                let recordName = { (meetingUUID: UUID, rawName: String?) in
                    let norm = MemoryIdentityResolver.normalizeName(rawName ?? "")
                    guard !norm.isEmpty else { return }
                    namesByMeetingID[meetingUUID.uuidString.lowercased(), default: []].insert(norm)
                }
                for contrib in vp.contributions ?? [] {
                    recordName(contrib.meetingID, vpNormName.isEmpty ? nil : vp.displayName)
                    recordName(contrib.meetingID, contrib.sourceDisplayName)
                }
                for src in vp.mergedSources ?? [] {
                    for srcContrib in src.contributions ?? [] {
                        recordName(srcContrib.meetingID, vpNormName.isEmpty ? nil : vp.displayName)
                        recordName(srcContrib.meetingID, src.displayName)
                        recordName(srcContrib.meetingID, srcContrib.sourceDisplayName)
                    }
                }
                for (meetingID, names) in namesByMeetingID where !names.isEmpty {
                    byMeeting[meetingID, default: []].append(
                        MeetingContributorEntry(voiceprint: vp, names: names)
                    )
                }
            }
            self.byPersonKey = byKey
            self.byEmail = byEmailMap
            self.byMeetingID = byMeeting
        }

        func match(
            mention: MentionInput,
            meetingSpeakerKeysByName: [String: [String: Set<String>]],
            ambiguousSpeakerNamesByMeeting: [String: Set<String>]
        ) -> MeetingVoiceprintVault.SpeakerVoiceprint? {
            guard !all.isEmpty else { return nil }

            let rawOrigin = mention.keyOrigin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let normName = MemoryIdentityResolver.normalizeName(mention.displayName)
            if rawOrigin == MemorySourceSnapshotBuilder.ambiguousSpeakerNameKeyOrigin
                || (mention.sourceType == .meeting
                    && !normName.isEmpty
                    && ambiguousSpeakerNamesByMeeting[mention.sourceID.lowercased()]?.contains(normName) == true) {
                return nil
            }

            let rawLower = mention.rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let strippedRaw: String = {
                for prefix in ["email:", "voiceprint:", "person:email:", "person:"] {
                    if rawLower.hasPrefix(prefix) {
                        return String(rawLower.dropFirst(prefix.count))
                    }
                }
                return rawLower
            }()

            // 1. Explicit vault-key / verified-email evidence on this specific speaker mention.
            if let direct = byPersonKey[rawLower] ?? byPersonKey[strippedRaw] {
                return direct
            }
            if let mentionEmail = MemoryIdentityResolver.normalizeEmail(mention.email),
               let directByEmail = byEmail[mentionEmail] {
                return directByEmail
            }
            if let displayEmail = MemoryIdentityResolver.normalizeEmail(mention.displayName),
               let directByDisplayEmail = byEmail[displayEmail] {
                return directByDisplayEmail
            }

            // 2. Same-meeting contribution match ONLY when BOTH:
            //    (a) exactly one vault contributor for that meeting has that normalized display name, AND
            //    (b) exactly one distinct speaker key in that meeting has that normalized display name
            //        (and the speaker label was not flagged ambiguous by duplicate `speakerAliases`).
            //    Never matches generic labels (`Speaker 1`, `Speaker 2`, etc.), never matches across
            //    meetings on plain display name alone, and never assigns `voiceprint_verified` when
            //    2+ distinct speaker keys in the same meeting share that display name.
            let isGeneric = MemoryIdentityResolver.isGenericSpeakerLabel(normName)
            if mention.sourceType == .meeting,
               !isGeneric,
               !normName.isEmpty,
               let meetingContribs = byMeetingID[mention.sourceID.lowercased()],
               !meetingContribs.isEmpty {
                let distinctSpeakerKeys = meetingSpeakerKeysByName[mention.sourceID.lowercased()]?[normName]?.count ?? 0
                if distinctSpeakerKeys == 1 {
                    let nameMatches = meetingContribs.filter { $0.names.contains(normName) }
                    let uniqueContributors = Dictionary(grouping: nameMatches, by: { $0.voiceprint.personKey.lowercased() })
                    if uniqueContributors.count == 1, let matched = nameMatches.first {
                        return matched.voiceprint
                    }
                }
            }

            return nil
        }

        func hasVerifiedEmail(_ email: String) -> Bool {
            byEmail[email] != nil
        }
    }

    static func resolve(
        mentions: [MentionInput],
        claims: [ClaimInput],
        voiceprints: [MeetingVoiceprintVault.SpeakerVoiceprint],
        overrides: MemoryOverrides,
        selfEmail: String? = nil
    ) -> ResolutionOutput {
        let normalizedSelfEmail = normalizeEmail(selfEmail)
        let vpIndex = VoiceprintIndex(voiceprints: voiceprints)
        let forbiddenPairs = parseDoNotMergePairs(overrides.doNotMergePairs)

        // Pre-index distinct speaker keys AND explicitly ambiguous speaker names per
        // (meetingID, normalizedDisplayName) so same-meeting homonyms (including marker-less
        // transcripts where duplicate `speakerAliases` collapse to `named:<label>`) are NEVER
        // matched to a single voiceprint contributor or auto-attached to a single email cluster.
        var meetingSpeakerKeysByName: [String: [String: Set<String>]] = [:]
        var ambiguousSpeakerNamesByMeeting: [String: Set<String>] = [:]
        for mention in mentions {
            guard mention.sourceType == .meeting,
                  mention.entityKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == MemoryEntityKind.person.rawValue else {
                continue
            }
            let rawOrigin = mention.keyOrigin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isSpeakerLike = mention.role == "speaker"
                || rawOrigin == "speaker_alias"
                || rawOrigin == "speaker_key"
                || rawOrigin == MemorySourceSnapshotBuilder.ambiguousSpeakerNameKeyOrigin
                || rawOrigin == MemoryKeyOrigin.voiceprintVerified
                || rawOrigin == MemoryKeyOrigin.voiceprintNameFallback
            guard isSpeakerLike else { continue }
            let normName = normalizeName(mention.displayName)
            guard !normName.isEmpty, !isGenericSpeakerLabel(normName) else { continue }
            let meetingKey = mention.sourceID.lowercased()
            if rawOrigin == MemorySourceSnapshotBuilder.ambiguousSpeakerNameKeyOrigin {
                ambiguousSpeakerNamesByMeeting[meetingKey, default: []].insert(normName)
            }
            let rawKeyNorm = mention.rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let speakerIdentity = rawKeyNorm.isEmpty ? "mention:\(mention.mentionID)" : rawKeyNorm
            meetingSpeakerKeysByName[meetingKey, default: [:]][normName, default: []].insert(speakerIdentity)
        }

        // Stage 1: Classify every `source_mention` AND every `claim_observation` owner/counterparty
        // into initial conservative clusters BEFORE auto-attachment and durable overrides.
        var clustersByID: [String: MutableCluster] = [:]
        var mentionInitialCluster: [Int64: String] = [:]
        var initialEntityBySourceAndRawKey: [String: String] = [:]

        func appendAtom(_ atom: ClassifiedAtom) {
            if var existing = clustersByID[atom.initialEntityID] {
                existing.atoms.append(atom)
                existing.componentKeys.formUnion(atom.overrideKeys)
                if !atom.allowAutoEmailAttachment {
                    existing.allowAutoEmailAttachment = false
                }
                if existing.email == nil, let email = atom.email {
                    existing.email = email
                }
                if existing.domain == nil, let domain = atom.domain {
                    existing.domain = domain
                }
                if atom.effectiveKeyOrigin == MemoryKeyOrigin.email,
                   let explicitName = atom.explicitDisplayName {
                    existing.explicitDisplayNames.insert(explicitName)
                }
                clustersByID[atom.initialEntityID] = existing
            } else {
                var explicitNames = Set<String>()
                if atom.effectiveKeyOrigin == MemoryKeyOrigin.email,
                   let explicitName = atom.explicitDisplayName {
                    explicitNames.insert(explicitName)
                }
                clustersByID[atom.initialEntityID] = MutableCluster(
                    entityID: atom.initialEntityID,
                    entityKind: atom.entityKind,
                    canonicalKey: atom.canonicalKey,
                    email: atom.email,
                    domain: atom.domain,
                    isProtectedSentinel: atom.isProtectedSentinel,
                    allowAutoEmailAttachment: atom.allowAutoEmailAttachment,
                    explicitDisplayNames: explicitNames,
                    atoms: [atom],
                    componentKeys: atom.overrideKeys
                )
            }
        }

        for mention in mentions {
            guard let atom = classifyMention(
                mention,
                vpIndex: vpIndex,
                meetingSpeakerKeysByName: meetingSpeakerKeysByName,
                ambiguousSpeakerNamesByMeeting: ambiguousSpeakerNamesByMeeting,
                forbiddenPairs: forbiddenPairs,
                normalizedSelfEmail: normalizedSelfEmail
            ) else {
                continue
            }
            appendAtom(atom)
            mentionInitialCluster[mention.mentionID] = atom.initialEntityID
            let lookupKey = "\(mention.sourceType.rawValue)|\(mention.sourceID.lowercased())|\(mention.rawKey.lowercased())"
            initialEntityBySourceAndRawKey[lookupKey] = atom.initialEntityID
        }

        func ensureClaimPersonCluster(
            rawKey: String,
            role: String,
            sourceRef: SourceRef,
            observedAt: Date
        ) -> String {
            let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()

            if lower.isEmpty || isSelfKey(lower) {
                ensureSentinelCluster(
                    id: MemoryCanonicalEntityID.selfPerson,
                    canonicalKey: "self",
                    displayName: "You",
                    origin: MemoryKeyOrigin.selfOrigin,
                    sourceRef: sourceRef,
                    seenAt: observedAt,
                    in: &clustersByID
                )
                return MemoryCanonicalEntityID.selfPerson
            }
            if isUnknownKey(lower) {
                ensureSentinelCluster(
                    id: MemoryCanonicalEntityID.unknownPerson,
                    canonicalKey: "unknown",
                    displayName: "Unknown",
                    origin: MemoryKeyOrigin.unknownOrigin,
                    sourceRef: sourceRef,
                    seenAt: observedAt,
                    in: &clustersByID
                )
                return MemoryCanonicalEntityID.unknownPerson
            }
            let sameSourceKey = "\(sourceRef.type.rawValue)|\(sourceRef.id)|\(lower)"
            if let sameSourceInitial = initialEntityBySourceAndRawKey[sameSourceKey] {
                return sameSourceInitial
            }
            if let directEmail = extractEmail(fromRawKey: trimmed) {
                if let normalizedSelfEmail, directEmail == normalizedSelfEmail {
                    ensureSentinelCluster(
                        id: MemoryCanonicalEntityID.selfPerson,
                        canonicalKey: "self",
                        displayName: "You",
                        origin: MemoryKeyOrigin.selfOrigin,
                        sourceRef: sourceRef,
                        seenAt: observedAt,
                        in: &clustersByID
                    )
                    return MemoryCanonicalEntityID.selfPerson
                }
                let candidateID = "person:email:\(directEmail)"
                let existing = clustersByID[candidateID]
                let hasMentionBackedAtoms = existing?.atoms.contains(where: { $0.mentionID != nil }) ?? false
                if existing == nil || !hasMentionBackedAtoms {
                    let domain = extractDomain(fromEmail: directEmail)
                    let displayName = PeopleDirectoryBuilder.fallbackDisplayName(fromEmail: directEmail)
                    let atom = ClassifiedAtom(
                        mentionID: nil,
                        sourceRef: sourceRef,
                        entityKind: MemoryEntityKind.person.rawValue,
                        rawKey: "email:\(directEmail)",
                        displayName: displayName,
                        explicitDisplayName: nil,
                        aliasNormalized: directEmail,
                        effectiveKeyOrigin: MemoryKeyOrigin.email,
                        email: directEmail,
                        domain: domain,
                        role: role,
                        seenAt: observedAt,
                        initialEntityID: candidateID,
                        canonicalKey: "email:\(directEmail)",
                        allowAutoEmailAttachment: true,
                        isProtectedSentinel: false,
                        overrideKeys: buildOverrideKeys(
                            entityID: candidateID,
                            rawKey: "email:\(directEmail)",
                            email: directEmail,
                            normalizedName: nil
                        )
                    )
                    appendAtom(atom)
                }
                return candidateID
            }

            let normName = normalizeName(stripNamePrefix(trimmed))
            guard !normName.isEmpty, !isGenericSpeakerLabel(normName) else {
                ensureSentinelCluster(
                    id: MemoryCanonicalEntityID.unknownPerson,
                    canonicalKey: "unknown",
                    displayName: "Unknown",
                    origin: MemoryKeyOrigin.unknownOrigin,
                    sourceRef: sourceRef,
                    seenAt: observedAt,
                    in: &clustersByID
                )
                return MemoryCanonicalEntityID.unknownPerson
            }

            let candidateID = "person:name:\(normName)"
            let existing = clustersByID[candidateID]
            let hasMentionBackedAtoms = existing?.atoms.contains(where: { $0.mentionID != nil }) ?? false
            if existing == nil || !hasMentionBackedAtoms {
                let displayName = readableOwnerDisplayName(trimmed)
                let candidateKeys = buildOverrideKeys(
                    entityID: candidateID,
                    rawKey: lower,
                    email: nil,
                    normalizedName: normName
                )
                let atom = ClassifiedAtom(
                    mentionID: nil,
                    sourceRef: sourceRef,
                    entityKind: MemoryEntityKind.person.rawValue,
                    rawKey: lower.isEmpty ? "name:\(normName)" : lower,
                    displayName: displayName,
                    explicitDisplayName: nil,
                    aliasNormalized: normName,
                    effectiveKeyOrigin: MemoryKeyOrigin.extractedName,
                    email: nil,
                    domain: nil,
                    role: role,
                    seenAt: observedAt,
                    initialEntityID: candidateID,
                    canonicalKey: "name:\(normName)",
                    allowAutoEmailAttachment: true,
                    isProtectedSentinel: false,
                    overrideKeys: candidateKeys
                )
                appendAtom(atom)
            }
            return candidateID
        }

        var claimInitialOwnerCluster: [Int64: String] = [:]
        for claim in claims {
            let sourceRef = SourceRef(type: claim.sourceType, id: claim.sourceID.lowercased())
            let ownerRaw = claim.ownerRawKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if claim.ownerRole == MemoryClaimOwnerRole.me.rawValue || ownerRaw.isEmpty {
                ensureSentinelCluster(
                    id: MemoryCanonicalEntityID.selfPerson,
                    canonicalKey: "self",
                    displayName: "You",
                    origin: MemoryKeyOrigin.selfOrigin,
                    sourceRef: sourceRef,
                    seenAt: claim.observedAt,
                    in: &clustersByID
                )
                claimInitialOwnerCluster[claim.obsID] = MemoryCanonicalEntityID.selfPerson
            } else {
                claimInitialOwnerCluster[claim.obsID] = ensureClaimPersonCluster(
                    rawKey: ownerRaw,
                    role: "commitment_owner",
                    sourceRef: sourceRef,
                    observedAt: claim.observedAt
                )
            }

            if let counterpartyRaw = claim.counterpartyRawKey?.trimmingCharacters(in: .whitespacesAndNewlines),
               !counterpartyRaw.isEmpty,
               !isSelfKey(counterpartyRaw.lowercased()),
               !isUnknownKey(counterpartyRaw.lowercased()) {
                _ = ensureClaimPersonCluster(
                    rawKey: counterpartyRaw,
                    role: "commitment_counterparty",
                    sourceRef: sourceRef,
                    observedAt: claim.observedAt
                )
            }
        }

        // Stage 2: Conservative auto-attachment of multi-token name-only person clusters to
        // unambiguously unique email-backed person clusters (built strictly from EXPLICIT
        // human display names paired with verified `email` atoms — NEVER from email-derived
        // fallback display names or voiceprint-only aliases).
        var emailClustersByFullName: [String: Set<String>] = [:]

        for (entityID, cluster) in clustersByID {
            guard cluster.entityKind == MemoryEntityKind.person.rawValue,
                  !cluster.isProtectedSentinel,
                  cluster.email != nil else {
                continue
            }
            for normName in cluster.explicitDisplayNames {
                guard !normName.isEmpty,
                      !normName.contains("@"),
                      !isGenericSpeakerLabel(normName) else {
                    continue
                }
                emailClustersByFullName[normName, default: []].insert(entityID)
            }
        }

        // Track cluster redirects (union-find mapping from initialEntityID -> currentEntityID).
        var clusterRedirect: [String: String] = [:]
        func resolveClusterID(_ id: String) -> String {
            var current = id
            var visited = Set<String>()
            while let next = clusterRedirect[current], next != current, visited.insert(current).inserted {
                current = next
            }
            return current
        }

        func canMerge(_ source: MutableCluster, into target: MutableCluster) -> Bool {
            guard source.entityID != target.entityID else { return false }
            guard source.entityKind == target.entityKind else { return false }
            guard !source.isProtectedSentinel, !target.isProtectedSentinel else { return false }
            return !isForbiddenByDoNotMerge(source.componentKeys, target.componentKeys, forbiddenPairs: forbiddenPairs)
        }

        func performMerge(sourceID: String, into targetID: String) {
            let resolvedSource = resolveClusterID(sourceID)
            let resolvedTarget = resolveClusterID(targetID)
            guard resolvedSource != resolvedTarget,
                  let source = clustersByID[resolvedSource],
                  var target = clustersByID[resolvedTarget],
                  canMerge(source, into: target) else {
                return
            }
            target.atoms.append(contentsOf: source.atoms)
            target.componentKeys.formUnion(source.componentKeys)
            target.explicitDisplayNames.formUnion(source.explicitDisplayNames)
            if target.email == nil, let email = source.email {
                target.email = email
            }
            if target.domain == nil, let domain = source.domain {
                target.domain = domain
            }
            clustersByID[resolvedTarget] = target
            clustersByID.removeValue(forKey: resolvedSource)
            clusterRedirect[resolvedSource] = resolvedTarget
        }

        let candidateNameClusterIDs = clustersByID.keys.sorted().filter { id in
            guard let cluster = clustersByID[id] else { return false }
            return cluster.entityKind == MemoryEntityKind.person.rawValue
                && !cluster.isProtectedSentinel
                && cluster.email == nil
                && cluster.allowAutoEmailAttachment
                && cluster.canonicalKey.hasPrefix("name:")
        }

        for nameClusterID in candidateNameClusterIDs {
            guard let nameCluster = clustersByID[nameClusterID] else { continue }
            let normName = String(nameCluster.canonicalKey.dropFirst("name:".count))
            guard !normName.isEmpty else { continue }

            // Require at least two name tokens so single first-name mentions never auto-attach.
            let tokens = nameTokens(normName)
            guard tokens.count >= 2 else { continue }

            let matchingEmails = emailClustersByFullName[normName] ?? []
            guard matchingEmails.count == 1, let targetEmailID = matchingEmails.first else {
                continue
            }

            performMerge(sourceID: nameClusterID, into: targetEmailID)
        }

        // Stage 3: Apply durable user `mergeOverrides` in deterministic order across ALL clusters
        // (including people known solely through `claim_observations`), strictly enforcing
        // `self`/`unknown` isolation and `doNotMerge` precedence.
        let sortedMerges = overrides.mergeOverrides.sorted { lhs, rhs in
            if lhs.key != rhs.key { return lhs.key < rhs.key }
            return lhs.value < rhs.value
        }
        for (rawAliasKey, rawCanonicalKey) in sortedMerges {
            let aliasNorm = normalizeOverrideKey(rawAliasKey)
            let canonicalNorm = normalizeOverrideKey(rawCanonicalKey)
            guard !aliasNorm.isEmpty, !canonicalNorm.isEmpty, aliasNorm != canonicalNorm else { continue }

            guard let sourceID = findUniqueClusterID(matchingOverrideKey: aliasNorm, in: clustersByID),
                  let targetID = findUniqueClusterID(matchingOverrideKey: canonicalNorm, in: clustersByID) else {
                continue
            }
            performMerge(sourceID: sourceID, into: targetID)
        }

        // Stage 4: Finalize mention links, claim owner links, and deterministic materialized entities/aliases.
        var finalMentionLinks: [Int64: String] = [:]
        for (mentionID, initialID) in mentionInitialCluster {
            finalMentionLinks[mentionID] = resolveClusterID(initialID)
        }

        var claimOwnerEntityIDByObsID: [Int64: String] = [:]
        for (obsID, initialOwnerID) in claimInitialOwnerCluster {
            claimOwnerEntityIDByObsID[obsID] = resolveClusterID(initialOwnerID)
        }

        let finalizedEntities: [MemoryResolvedEntity] = clustersByID.values
            .map { buildResolvedEntity(from: $0) }
            .sorted { lhs, rhs in
                if lhs.entityKind != rhs.entityKind { return lhs.entityKind < rhs.entityKind }
                if lhs.mentionCount != rhs.mentionCount { return lhs.mentionCount > rhs.mentionCount }
                return lhs.entityID < rhs.entityID
            }

        return ResolutionOutput(
            entities: finalizedEntities,
            mentionEntityIDByMentionID: finalMentionLinks,
            claimOwnerEntityIDByObsID: claimOwnerEntityIDByObsID
        )
    }

    // MARK: - Mention Classification

    private static func classifyMention(
        _ mention: MentionInput,
        vpIndex: VoiceprintIndex,
        meetingSpeakerKeysByName: [String: [String: Set<String>]],
        ambiguousSpeakerNamesByMeeting: [String: Set<String>],
        forbiddenPairs: Set<DoNotMergePair>,
        normalizedSelfEmail: String?
    ) -> ClassifiedAtom? {
        let sourceRef = SourceRef(type: mention.sourceType, id: mention.sourceID.lowercased())
        let kind = mention.entityKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if kind == MemoryEntityKind.domain.rawValue {
            let rawDomain = (mention.domain ?? stripPrefix(mention.rawKey, prefix: "domain:"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !rawDomain.isEmpty else { return nil }
            let entityID = "domain:\(rawDomain)"
            return ClassifiedAtom(
                mentionID: mention.mentionID,
                sourceRef: sourceRef,
                entityKind: MemoryEntityKind.domain.rawValue,
                rawKey: "domain:\(rawDomain)",
                displayName: mention.displayName.isEmpty ? rawDomain : mention.displayName,
                explicitDisplayName: nil,
                aliasNormalized: rawDomain,
                effectiveKeyOrigin: MemoryKeyOrigin.domain,
                email: nil,
                domain: rawDomain,
                role: mention.role,
                seenAt: mention.seenAt,
                initialEntityID: entityID,
                canonicalKey: entityID,
                allowAutoEmailAttachment: false,
                isProtectedSentinel: false,
                overrideKeys: [entityID, rawDomain]
            )
        }

        if kind == MemoryEntityKind.topic.rawValue {
            let normTopic = MemorySourceSnapshotBuilder.normalizeTopicLabel(
                stripPrefix(mention.rawKey, prefix: "topic:").isEmpty ? mention.displayName : stripPrefix(mention.rawKey, prefix: "topic:")
            )
            guard !normTopic.isEmpty else { return nil }
            let entityID = "topic:\(normTopic)"
            let display = mention.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            return ClassifiedAtom(
                mentionID: mention.mentionID,
                sourceRef: sourceRef,
                entityKind: MemoryEntityKind.topic.rawValue,
                rawKey: "topic:\(normTopic)",
                displayName: display.isEmpty ? normTopic : display,
                explicitDisplayName: nil,
                aliasNormalized: normTopic,
                effectiveKeyOrigin: MemoryKeyOrigin.topicLabel,
                email: nil,
                domain: nil,
                role: mention.role,
                seenAt: mention.seenAt,
                initialEntityID: entityID,
                canonicalKey: entityID,
                allowAutoEmailAttachment: false,
                isProtectedSentinel: false,
                overrideKeys: [entityID, normTopic]
            )
        }

        // Person mention classification
        let rawLower = mention.rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rawOrigin = mention.keyOrigin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let explicitEmail = normalizeEmail(mention.email) ?? extractEmail(fromRawKey: mention.rawKey)

        // 1. Explicit self isolation
        if rawOrigin == MemoryKeyOrigin.selfOrigin
            || isSelfKey(rawLower)
            || (normalizedSelfEmail != nil && explicitEmail == normalizedSelfEmail) {
            return ClassifiedAtom(
                mentionID: mention.mentionID,
                sourceRef: sourceRef,
                entityKind: MemoryEntityKind.person.rawValue,
                rawKey: mention.rawKey.isEmpty ? "self" : mention.rawKey,
                displayName: "You",
                explicitDisplayName: nil,
                aliasNormalized: "self",
                effectiveKeyOrigin: MemoryKeyOrigin.selfOrigin,
                email: normalizedSelfEmail,
                domain: normalizedSelfEmail.flatMap(extractDomain(fromEmail:)),
                role: mention.role,
                seenAt: mention.seenAt,
                initialEntityID: MemoryCanonicalEntityID.selfPerson,
                canonicalKey: "self",
                allowAutoEmailAttachment: false,
                isProtectedSentinel: true,
                overrideKeys: ["self", MemoryCanonicalEntityID.selfPerson]
            )
        }

        // 2. Explicit unknown sentinel (unless speaker can be matched via voiceprint vault)
        let isSpeakerLike = mention.role == "speaker"
            || rawOrigin == "speaker_alias"
            || rawOrigin == "speaker_key"
            || rawOrigin == MemorySourceSnapshotBuilder.ambiguousSpeakerNameKeyOrigin
            || rawOrigin == MemoryKeyOrigin.voiceprintVerified
            || rawOrigin == MemoryKeyOrigin.voiceprintNameFallback

        if isSpeakerLike {
            if let matchedVP = vpIndex.match(
                mention: mention,
                meetingSpeakerKeysByName: meetingSpeakerKeysByName,
                ambiguousSpeakerNamesByMeeting: ambiguousSpeakerNamesByMeeting
            ) {
                if let vpEmail = normalizeEmail(matchedVP.email) {
                    let normName = normalizeName(mention.displayName.isEmpty ? matchedVP.displayName : mention.displayName)
                    let mentionKeys = buildOverrideKeys(
                        entityID: "person:name:\(normName)",
                        rawKey: mention.rawKey,
                        email: nil,
                        normalizedName: normName
                    )
                    let emailKeys = buildOverrideKeys(
                        entityID: "person:email:\(vpEmail)",
                        rawKey: "email:\(vpEmail)",
                        email: vpEmail,
                        normalizedName: nil
                    )
                    if !isForbiddenByDoNotMerge(mentionKeys, emailKeys, forbiddenPairs: forbiddenPairs) {
                        let domain = extractDomain(fromEmail: vpEmail)
                        let entityID = "person:email:\(vpEmail)"
                        let cleanDisplay = mention.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let effectiveDisplay = (!cleanDisplay.isEmpty && !isGenericSpeakerLabel(normalizeName(cleanDisplay)))
                            ? cleanDisplay
                            : matchedVP.displayName
                        let aliasNorm = normalizeName(effectiveDisplay)
                        return ClassifiedAtom(
                            mentionID: mention.mentionID,
                            sourceRef: sourceRef,
                            entityKind: MemoryEntityKind.person.rawValue,
                            rawKey: mention.rawKey,
                            displayName: effectiveDisplay,
                            explicitDisplayName: nil,
                            aliasNormalized: aliasNorm.isEmpty ? vpEmail : aliasNorm,
                            effectiveKeyOrigin: MemoryKeyOrigin.voiceprintVerified,
                            email: vpEmail,
                            domain: domain,
                            role: mention.role,
                            seenAt: mention.seenAt,
                            initialEntityID: entityID,
                            canonicalKey: "email:\(vpEmail)",
                            allowAutoEmailAttachment: true,
                            isProtectedSentinel: false,
                            overrideKeys: buildOverrideKeys(
                                entityID: entityID,
                                rawKey: mention.rawKey,
                                email: vpEmail,
                                normalizedName: nil
                            )
                        )
                    }
                }

                // Voiceprint matched WITHOUT verified email (or blocked by doNotMerge):
                // MUST remain `voiceprint_name_fallback` and NEVER auto-promote to email-grade!
                let fallbackDisplay = matchedVP.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? mention.displayName
                    : matchedVP.displayName
                let normFallback = normalizeName(fallbackDisplay)
                guard !normFallback.isEmpty, !isGenericSpeakerLabel(normFallback) else {
                    return makeUnknownAtom(mention: mention, sourceRef: sourceRef)
                }
                let entityID = "person:name:\(normFallback)"
                return ClassifiedAtom(
                    mentionID: mention.mentionID,
                    sourceRef: sourceRef,
                    entityKind: MemoryEntityKind.person.rawValue,
                    rawKey: mention.rawKey,
                    displayName: fallbackDisplay,
                    explicitDisplayName: nil,
                    aliasNormalized: normFallback,
                    effectiveKeyOrigin: MemoryKeyOrigin.voiceprintNameFallback,
                    email: nil,
                    domain: nil,
                    role: mention.role,
                    seenAt: mention.seenAt,
                    initialEntityID: entityID,
                    canonicalKey: "name:\(normFallback)",
                    allowAutoEmailAttachment: false,
                    isProtectedSentinel: false,
                    overrideKeys: buildOverrideKeys(
                        entityID: entityID,
                        rawKey: mention.rawKey,
                        email: nil,
                        normalizedName: normFallback
                    )
                )
            }

            // If mention previously claimed `voiceprint_verified` but vault no longer backs it, revoke!
            if rawOrigin == MemoryKeyOrigin.voiceprintVerified {
                let cleanDisplay = mention.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                let normName = normalizeName(cleanDisplay)
                if normName.isEmpty || isGenericSpeakerLabel(normName) || normName.contains("@") {
                    return makeUnknownAtom(mention: mention, sourceRef: sourceRef)
                }
                let entityID = "person:name:\(normName)"
                return ClassifiedAtom(
                    mentionID: mention.mentionID,
                    sourceRef: sourceRef,
                    entityKind: MemoryEntityKind.person.rawValue,
                    rawKey: "name:\(normName)",
                    displayName: cleanDisplay,
                    explicitDisplayName: nil,
                    aliasNormalized: normName,
                    effectiveKeyOrigin: MemoryKeyOrigin.voiceprintNameFallback,
                    email: nil,
                    domain: nil,
                    role: mention.role,
                    seenAt: mention.seenAt,
                    initialEntityID: entityID,
                    canonicalKey: "name:\(normName)",
                    allowAutoEmailAttachment: false,
                    isProtectedSentinel: false,
                    overrideKeys: buildOverrideKeys(
                        entityID: entityID,
                        rawKey: "name:\(normName)",
                        email: nil,
                        normalizedName: normName
                    )
                )
            }
        }

        // 3. Unknown / generic unlabeled speaker without voiceprint match
        let cleanDisplay = mention.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let normDisplay = normalizeName(cleanDisplay)
        if rawOrigin == MemoryKeyOrigin.unknownOrigin
            || isUnknownKey(rawLower)
            || (explicitEmail == nil && isGenericSpeakerLabel(normDisplay)) {
            return makeUnknownAtom(mention: mention, sourceRef: sourceRef)
        }

        // 4. Email-backed person mention
        if rawOrigin != MemorySourceSnapshotBuilder.ambiguousSpeakerNameKeyOrigin, let email = explicitEmail {
            let domain = normalizeDomain(mention.domain) ?? extractDomain(fromEmail: email)
            let entityID = "person:email:\(email)"
            let effectiveOrigin = canonicalPersonOrigin(rawOrigin, fallback: MemoryKeyOrigin.email)
            let display = cleanDisplay.isEmpty ? PeopleDirectoryBuilder.fallbackDisplayName(fromEmail: email) : cleanDisplay
            let aliasNorm = (!normDisplay.isEmpty && !normDisplay.contains("@")) ? normDisplay : email
            let emailLocalPart = email.split(separator: "@").first.map { String($0).lowercased() }
            let explicitHumanName: String? = {
                guard effectiveOrigin == MemoryKeyOrigin.email else { return nil }
                guard !cleanDisplay.isEmpty,
                      !cleanDisplay.contains("@"),
                      !normDisplay.isEmpty,
                      !isGenericSpeakerLabel(normDisplay) else {
                    return nil
                }
                if let emailLocalPart, cleanDisplay.lowercased() == emailLocalPart {
                    return nil
                }
                return normDisplay
            }()
            return ClassifiedAtom(
                mentionID: mention.mentionID,
                sourceRef: sourceRef,
                entityKind: MemoryEntityKind.person.rawValue,
                rawKey: mention.rawKey.isEmpty ? "email:\(email)" : mention.rawKey,
                displayName: display,
                explicitDisplayName: explicitHumanName,
                aliasNormalized: aliasNorm,
                effectiveKeyOrigin: effectiveOrigin,
                email: email,
                domain: domain,
                role: mention.role,
                seenAt: mention.seenAt,
                initialEntityID: entityID,
                canonicalKey: "email:\(email)",
                allowAutoEmailAttachment: true,
                isProtectedSentinel: false,
                overrideKeys: buildOverrideKeys(
                    entityID: entityID,
                    rawKey: mention.rawKey,
                    email: email,
                    normalizedName: nil
                )
            )
        }

        // 5. Name-only / Slack-only person mention (strictly preserves key_origin)
        let effectiveOrigin = canonicalPersonOrigin(rawOrigin, fallback: MemoryKeyOrigin.extractedName)
        let nameBase: String = {
            if effectiveOrigin == MemoryKeyOrigin.slackRecipient {
                let fromDisplay = cleanDisplay.trimmingCharacters(in: CharacterSet(charactersIn: "@# "))
                if !fromDisplay.isEmpty {
                    return normalizeName(fromDisplay)
                }
                return normalizeName(stripPrefix(rawLower, prefix: "slack:"))
            }
            if !normDisplay.isEmpty {
                return normDisplay
            }
            return normalizeName(stripNamePrefix(rawLower))
        }()

        guard !nameBase.isEmpty, !isGenericSpeakerLabel(nameBase) else {
            return makeUnknownAtom(mention: mention, sourceRef: sourceRef)
        }

        let isSameMeetingHomonymSpeaker: Bool = {
            if rawOrigin == MemorySourceSnapshotBuilder.ambiguousSpeakerNameKeyOrigin {
                return true
            }
            guard isSpeakerLike, mention.sourceType == .meeting else { return false }
            let meetingKey = mention.sourceID.lowercased()
            if ambiguousSpeakerNamesByMeeting[meetingKey]?.contains(nameBase) == true {
                return true
            }
            let distinctSpeakerKeys = meetingSpeakerKeysByName[meetingKey]?[nameBase]?.count ?? 0
            return distinctSpeakerKeys > 1
        }()

        let entityID = "person:name:\(nameBase)"
        let allowAuto = effectiveOrigin != MemoryKeyOrigin.voiceprintNameFallback && !isSameMeetingHomonymSpeaker
        return ClassifiedAtom(
            mentionID: mention.mentionID,
            sourceRef: sourceRef,
            entityKind: MemoryEntityKind.person.rawValue,
            rawKey: mention.rawKey,
            displayName: cleanDisplay.isEmpty ? nameBase : cleanDisplay,
            explicitDisplayName: nil,
            aliasNormalized: nameBase,
            effectiveKeyOrigin: effectiveOrigin,
            email: nil,
            domain: nil,
            role: mention.role,
            seenAt: mention.seenAt,
            initialEntityID: entityID,
            canonicalKey: "name:\(nameBase)",
            allowAutoEmailAttachment: allowAuto,
            isProtectedSentinel: false,
            overrideKeys: buildOverrideKeys(
                entityID: entityID,
                rawKey: mention.rawKey,
                email: nil,
                normalizedName: nameBase
            )
        )
    }

    private static func makeUnknownAtom(mention: MentionInput, sourceRef: SourceRef) -> ClassifiedAtom {
        ClassifiedAtom(
            mentionID: mention.mentionID,
            sourceRef: sourceRef,
            entityKind: MemoryEntityKind.person.rawValue,
            rawKey: mention.rawKey.isEmpty ? "unknown" : mention.rawKey,
            displayName: "Unknown",
            explicitDisplayName: nil,
            aliasNormalized: "unknown",
            effectiveKeyOrigin: MemoryKeyOrigin.unknownOrigin,
            email: nil,
            domain: nil,
            role: mention.role,
            seenAt: mention.seenAt,
            initialEntityID: MemoryCanonicalEntityID.unknownPerson,
            canonicalKey: "unknown",
            allowAutoEmailAttachment: false,
            isProtectedSentinel: true,
            overrideKeys: ["unknown", MemoryCanonicalEntityID.unknownPerson]
        )
    }

    private static func ensureSentinelCluster(
        id: String,
        canonicalKey: String,
        displayName: String,
        origin: String,
        sourceRef: SourceRef,
        seenAt: Date,
        in clustersByID: inout [String: MutableCluster]
    ) {
        let atom = ClassifiedAtom(
            mentionID: nil,
            sourceRef: sourceRef,
            entityKind: MemoryEntityKind.person.rawValue,
            rawKey: canonicalKey,
            displayName: displayName,
            explicitDisplayName: nil,
            aliasNormalized: canonicalKey,
            effectiveKeyOrigin: origin,
            email: nil,
            domain: nil,
            role: "commitment_owner",
            seenAt: seenAt,
            initialEntityID: id,
            canonicalKey: canonicalKey,
            allowAutoEmailAttachment: false,
            isProtectedSentinel: true,
            overrideKeys: [canonicalKey, id]
        )
        if var existing = clustersByID[id] {
            existing.atoms.append(atom)
            clustersByID[id] = existing
        } else {
            clustersByID[id] = MutableCluster(
                entityID: id,
                entityKind: MemoryEntityKind.person.rawValue,
                canonicalKey: canonicalKey,
                email: nil,
                domain: nil,
                isProtectedSentinel: true,
                allowAutoEmailAttachment: false,
                explicitDisplayNames: [],
                atoms: [atom],
                componentKeys: [canonicalKey, id]
            )
        }
    }

    // MARK: - Final Cluster Materialization

    private static func buildResolvedEntity(from cluster: MutableCluster) -> MemoryResolvedEntity {
        struct AliasGroupKey: Hashable {
            let rawKey: String
            let aliasNormalized: String
            let keyOrigin: String
        }

        var aliasGroups: [AliasGroupKey: [ClassifiedAtom]] = [:]
        var allSources = Set<SourceRef>()
        var allRoles = Set<String>()
        var lastSeen: Date?

        for atom in cluster.atoms {
            allSources.insert(atom.sourceRef)
            allRoles.insert(atom.role)
            if let seenAt = atom.seenAt {
                if let current = lastSeen {
                    if seenAt > current { lastSeen = seenAt }
                } else {
                    lastSeen = seenAt
                }
            }
            let groupKey = AliasGroupKey(
                rawKey: atom.rawKey.lowercased(),
                aliasNormalized: atom.aliasNormalized,
                keyOrigin: atom.effectiveKeyOrigin
            )
            aliasGroups[groupKey, default: []].append(atom)
        }

        let aliases: [MemoryResolvedAlias] = aliasGroups.map { key, groupAtoms in
            let sources = Set(groupAtoms.map(\.sourceRef))
            let groupLastSeen = groupAtoms.compactMap(\.seenAt).max()
            let preferredDisplay = selectBestDisplayName(
                from: groupAtoms.map(\.displayName),
                fallbackEmail: groupAtoms.compactMap(\.email).first
            )
            return MemoryResolvedAlias(
                rawKey: key.rawKey,
                aliasText: preferredDisplay.isEmpty ? key.aliasNormalized : preferredDisplay,
                aliasNormalized: key.aliasNormalized,
                keyOrigin: key.keyOrigin,
                email: groupAtoms.compactMap(\.email).first,
                domain: groupAtoms.compactMap(\.domain).first,
                mentionCount: groupAtoms.count,
                sourceCount: sources.count,
                lastSeenAt: groupLastSeen
            )
        }.sorted { lhs, rhs in
            let lhsRank = originPriority(lhs.keyOrigin)
            let rhsRank = originPriority(rhs.keyOrigin)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            if lhs.mentionCount != rhs.mentionCount { return lhs.mentionCount > rhs.mentionCount }
            if lhs.aliasNormalized != rhs.aliasNormalized { return lhs.aliasNormalized < rhs.aliasNormalized }
            return lhs.rawKey < rhs.rawKey
        }

        let primaryOrigin: String = {
            if cluster.entityID == MemoryCanonicalEntityID.selfPerson {
                return MemoryKeyOrigin.selfOrigin
            }
            if cluster.entityID == MemoryCanonicalEntityID.unknownPerson {
                return MemoryKeyOrigin.unknownOrigin
            }
            return aliases.first?.keyOrigin ?? MemoryKeyOrigin.extractedName
        }()

        let displayName: String = {
            if cluster.entityID == MemoryCanonicalEntityID.selfPerson {
                return "You"
            }
            if cluster.entityID == MemoryCanonicalEntityID.unknownPerson {
                return "Unknown"
            }
            let selected = selectBestDisplayName(
                from: cluster.atoms.map(\.displayName),
                fallbackEmail: cluster.email
            )
            if !selected.isEmpty {
                return selected
            }
            if let email = cluster.email {
                return PeopleDirectoryBuilder.fallbackDisplayName(fromEmail: email)
            }
            return cluster.canonicalKey
        }()

        return MemoryResolvedEntity(
            entityID: cluster.entityID,
            entityKind: cluster.entityKind,
            canonicalKey: cluster.canonicalKey,
            displayName: displayName,
            email: cluster.email,
            domain: cluster.domain,
            primaryKeyOrigin: primaryOrigin,
            roles: Array(allRoles).sorted(),
            mentionCount: cluster.atoms.count,
            sourceCount: allSources.count,
            lastSeenAt: lastSeen,
            aliases: aliases
        )
    }

    private static func selectBestDisplayName(from candidates: [String], fallbackEmail: String?) -> String {
        let cleaned = candidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else {
            return fallbackEmail.map(PeopleDirectoryBuilder.fallbackDisplayName(fromEmail:)) ?? ""
        }

        let emailFallback = fallbackEmail.map(PeopleDirectoryBuilder.fallbackDisplayName(fromEmail:))?.lowercased()
        let emailLocal = fallbackEmail?.split(separator: "@").first.map { String($0).lowercased() }

        var counts: [String: (sample: String, count: Int)] = [:]
        for name in cleaned {
            let lower = name.lowercased()
            if var existing = counts[lower] {
                existing.count += 1
                // Prefer mixed-case human capitalization over all-lowercase.
                if existing.sample == existing.sample.lowercased() && name != lower {
                    existing.sample = name
                }
                counts[lower] = existing
            } else {
                counts[lower] = (name, 1)
            }
        }

        func qualityScore(_ sample: String) -> Int {
            let lower = sample.lowercased()
            if sample.contains("@") { return 0 }
            if sample.hasPrefix("@") || sample.hasPrefix("#") { return 1 }
            if let emailLocal, lower == emailLocal { return 2 }
            if let emailFallback, lower == emailFallback && !sample.contains(" ") { return 2 }
            return sample.contains(" ") ? 4 : 3
        }

        return counts.values.sorted { lhs, rhs in
            let lq = qualityScore(lhs.sample)
            let rq = qualityScore(rhs.sample)
            if lq != rq { return lq > rq }
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs.sample.localizedCaseInsensitiveCompare(rhs.sample) == .orderedAscending
        }.first?.sample ?? cleaned[0]
    }

    private static func originPriority(_ origin: String) -> Int {
        switch origin {
        case MemoryKeyOrigin.selfOrigin: return 0
        case MemoryKeyOrigin.email: return 1
        case MemoryKeyOrigin.voiceprintVerified: return 2
        case MemoryKeyOrigin.calendarName: return 3
        case MemoryKeyOrigin.slackRecipient: return 4
        case MemoryKeyOrigin.extractedName: return 5
        case MemoryKeyOrigin.voiceprintNameFallback: return 6
        case MemoryKeyOrigin.domain: return 7
        case MemoryKeyOrigin.topicLabel: return 8
        case MemoryKeyOrigin.unknownOrigin: return 9
        default: return 10
        }
    }

    // MARK: - Normalization & Override Matching Helpers

    static func normalizeEmail(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty,
              trimmed.contains("@"),
              !trimmed.hasPrefix("@"),
              !trimmed.hasSuffix("@") else {
            return nil
        }
        return trimmed
    }

    static func extractDomain(fromEmail email: String) -> String? {
        guard let at = email.lastIndex(of: "@") else { return nil }
        let domain = email[email.index(after: at)...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return domain.isEmpty ? nil : domain
    }

    static func normalizeDomain(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func normalizeName(_ raw: String) -> String {
        let stripped = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let parts = stripped.split(whereSeparator: \.isWhitespace)
        return parts.joined(separator: " ")
    }

    static func nameTokens(_ normalizedName: String) -> [String] {
        normalizedName
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    static func normalizeOverrideKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }

        if trimmed == "self" || trimmed == "person:self" { return "self" }
        if trimmed == "unknown" || trimmed == "person:unknown" { return "unknown" }

        if trimmed.hasPrefix("person:email:") {
            return "email:\(trimmed.dropFirst("person:email:".count))"
        }
        if trimmed.hasPrefix("email:") {
            return trimmed
        }
        if trimmed.hasPrefix("person:name:") {
            return "name:\(normalizeName(String(trimmed.dropFirst("person:name:".count))))"
        }
        if trimmed.hasPrefix("name:") {
            return "name:\(normalizeName(String(trimmed.dropFirst("name:".count))))"
        }
        if trimmed.hasPrefix("slack:") {
            return "slack:\(normalizeName(String(trimmed.dropFirst("slack:".count)).trimmingCharacters(in: CharacterSet(charactersIn: "@# "))))"
        }
        if trimmed.hasPrefix("domain:") || trimmed.hasPrefix("topic:") {
            return trimmed
        }
        if trimmed.contains("@"), !trimmed.hasPrefix("@"), !trimmed.hasSuffix("@") {
            return "email:\(trimmed)"
        }
        return "name:\(normalizeName(trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "@# "))))"
    }

    private static func buildOverrideKeys(
        entityID: String,
        rawKey: String,
        email: String?,
        normalizedName: String?
    ) -> Set<String> {
        var keys = Set<String>()
        let normEntity = normalizeOverrideKey(entityID)
        if !normEntity.isEmpty { keys.insert(normEntity) }
        keys.insert(entityID.lowercased())

        let rawLower = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !rawLower.isEmpty {
            keys.insert(rawLower)
            let normRaw = normalizeOverrideKey(rawLower)
            if !normRaw.isEmpty { keys.insert(normRaw) }
        }
        if let email {
            keys.insert("email:\(email)")
            keys.insert("person:email:\(email)")
        }
        if let normalizedName, !normalizedName.isEmpty {
            keys.insert("name:\(normalizedName)")
            keys.insert("person:name:\(normalizedName)")
        }
        return keys
    }

    private static func parseDoNotMergePairs(_ rawPairs: Set<String>) -> Set<DoNotMergePair> {
        var parsed = Set<DoNotMergePair>()
        for entry in rawPairs {
            let parts = entry.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            if let pair = DoNotMergePair(parts[0], parts[1]) {
                parsed.insert(pair)
            }
        }
        return parsed
    }

    private static func isForbiddenByDoNotMerge(
        _ lhsKeys: Set<String>,
        _ rhsKeys: Set<String>,
        forbiddenPairs: Set<DoNotMergePair>
    ) -> Bool {
        guard !forbiddenPairs.isEmpty else { return false }
        let normLHS = Set(lhsKeys.map(normalizeOverrideKey))
        let normRHS = Set(rhsKeys.map(normalizeOverrideKey))
        for pair in forbiddenPairs {
            if (normLHS.contains(pair.lhs) && normRHS.contains(pair.rhs))
                || (normLHS.contains(pair.rhs) && normRHS.contains(pair.lhs)) {
                return true
            }
        }
        return false
    }

    private static func findUniqueClusterID(
        matchingOverrideKey key: String,
        in clustersByID: [String: MutableCluster]
    ) -> String? {
        // Prefer exact canonical entity_id match first.
        for (entityID, cluster) in clustersByID {
            if normalizeOverrideKey(entityID) == key || cluster.canonicalKey.lowercased() == key {
                return entityID
            }
        }
        let matches = clustersByID.compactMap { entityID, cluster -> String? in
            if cluster.componentKeys.contains(key) {
                return entityID
            }
            return nil
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func canonicalPersonOrigin(_ rawOrigin: String, fallback: String) -> String {
        switch rawOrigin {
        case MemoryKeyOrigin.email,
             MemoryKeyOrigin.voiceprintVerified,
             MemoryKeyOrigin.voiceprintNameFallback,
             MemoryKeyOrigin.calendarName,
             MemoryKeyOrigin.slackRecipient,
             MemoryKeyOrigin.extractedName,
             MemoryKeyOrigin.selfOrigin,
             MemoryKeyOrigin.unknownOrigin:
            return rawOrigin
        case "speaker_alias", "speaker_key", MemorySourceSnapshotBuilder.ambiguousSpeakerNameKeyOrigin:
            return MemoryKeyOrigin.extractedName
        default:
            return fallback
        }
    }

    private static func isSelfKey(_ lower: String) -> Bool {
        lower == "self" || lower == "you" || lower == "me" || lower == "person:self"
    }

    private static func isUnknownKey(_ lower: String) -> Bool {
        lower == "unknown"
            || lower == "person:unknown"
            || lower == "name:unknown"
            || lower == "unassigned"
            || lower == "name:unassigned"
            || lower == "tbd"
            || lower == "name:tbd"
            || lower == "them"
    }

    private static func isGenericSpeakerLabel(_ normalized: String) -> Bool {
        guard !normalized.isEmpty else { return true }
        if normalized == "them"
            || normalized == "unknown"
            || normalized == "unassigned"
            || normalized == "tbd"
            || normalized == "speaker"
            || normalized == "participant"
            || normalized == "transcript" {
            return true
        }
        let parts = normalized.split(whereSeparator: { $0 == " " || $0 == "_" || $0 == ":" || $0 == "-" })
        if parts.count == 2,
           (parts[0] == "speaker" || parts[0] == "participant"),
           parts[1].allSatisfy(\.isNumber) {
            return true
        }
        if parts.count == 3,
           parts[0] == "participant",
           parts[1] == "speaker",
           parts[2].allSatisfy(\.isNumber) {
            return true
        }
        return false
    }

    private static func extractEmail(fromRawKey rawKey: String) -> String? {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("email:") {
            return normalizeEmail(String(trimmed.dropFirst("email:".count)))
        }
        if trimmed.hasPrefix("person:email:") {
            return normalizeEmail(String(trimmed.dropFirst("person:email:".count)))
        }
        return normalizeEmail(trimmed)
    }

    private static func stripPrefix(_ raw: String, prefix: String) -> String {
        let lower = raw.lowercased()
        if lower.hasPrefix(prefix) {
            return String(raw.dropFirst(prefix.count))
        }
        return raw
    }

    private static func stripNamePrefix(_ raw: String) -> String {
        let lower = raw.lowercased()
        for prefix in ["person:name:", "name:", "slack:"] {
            if lower.hasPrefix(prefix) {
                return String(raw.dropFirst(prefix.count))
            }
        }
        return raw
    }

    private static func readableOwnerDisplayName(_ rawKey: String) -> String {
        let stripped = stripNamePrefix(rawKey).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return "Unknown" }
        if stripped == stripped.lowercased() {
            return stripped
                .split(whereSeparator: \.isWhitespace)
                .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                .joined(separator: " ")
        }
        return stripped
    }
}
