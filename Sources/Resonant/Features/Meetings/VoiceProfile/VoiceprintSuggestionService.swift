import Contacts
import Foundation
import os

extension Notification.Name {
    static let voiceMergeSuggestionsInvalidated = Notification.Name("ResonantVoiceMergeSuggestionsInvalidated")
}

struct VoiceMergeMemberDTO: Codable, Equatable, Sendable {
    let key: String
    let displayName: String
    let email: String?
    let hasVoiceprint: Bool
    let speechSeconds: Double
    let meetingCount: Int
    let isPrimaryRecommended: Bool
    let similarityToPrimary: Double?
    let aliasEmails: [String]
    let sampleCount: Int
}

struct VoiceMergePairEvidenceDTO: Codable, Equatable, Sendable {
    let leftKey: String
    let rightKey: String
    let similarity: Double?
    let lowerQuartileSimilarity: Double?
    let zScore: Double?
    let margin: Double?
    let confidence: Double
    let rule: String
    let reasons: [String]
}

struct VoiceMergeSuggestionDTO: Codable, Equatable, Sendable {
    let id: String
    let recommendedPrimaryKey: String
    let confidence: Double
    let confidenceTier: String
    let acousticSimilarity: Double?
    let reasons: [String]
    let members: [VoiceMergeMemberDTO]
    let pairwise: [VoiceMergePairEvidenceDTO]
}

struct LearnedVoiceprintDTO: Codable, Equatable, Sendable {
    let personKey: String
    let displayName: String
    let email: String?
    let aliasEmails: [String]
    let aliasKeys: [String]
    let speechSeconds: Double
    let sampleCount: Int
    let meetingCount: Int
    let lastUpdatedAt: String
}

struct VoiceMergeOverviewDTO: Codable, Equatable, Sendable {
    let suggestions: [VoiceMergeSuggestionDTO]
    let voiceprints: [LearnedVoiceprintDTO]
    let contactsAuthorized: Bool
}

/// Coordinates Contacts email-group caching, meeting-cluster preloading, and
/// `VoiceprintIdentityMatcher` invocation off the main thread.
@MainActor
final class VoiceprintSuggestionService {
    private nonisolated static let log = Logger.resonant("VoiceprintSuggestionService")

    enum ContactsLoadOutcome: Sendable {
        case loaded([VoiceprintIdentityMatcher.ContactEmailGroup])
        case unauthorized
        case failed
    }

    private struct CacheKey: Equatable {
        let vaultClearGeneration: UInt64
        let vaultMutationRevision: UInt64
        let orgRevision: Int
        let dismissedMerges: [String]
        let overridesRevision: UInt64?
        let doNotMergePairs: [String]?
        let meetingCount: Int
        let latestMeetingID: UUID?
        let selfEmails: [String]
        let contactsGeneration: UInt64
        let contactsAuthorized: Bool
    }

    private let vault: MeetingVoiceprintVault
    private let contactsAuthorizationProvider: @Sendable () -> Bool
    private let contactsGroupLoader: @Sendable () -> ContactsLoadOutcome
    private var cachedContacts: [VoiceprintIdentityMatcher.ContactEmailGroup] = []
    private var contactsInvalidationGeneration: UInt64 = 0
    private var contactsCacheVersion: UInt64 = 0
    private var contactsLoadTask: Task<Void, Never>?
    private var contactsLoadTaskID: UUID?
    private var hasLoadedContacts = false
    private var cachedSuggestionsUsedContacts = false
    private(set) var invalidationVersion: UInt64 = 0
    private var lastKnownContactsAuthorized: Bool
    nonisolated(unsafe) private var contactsObserver: NSObjectProtocol?
    private var lastCacheKey: CacheKey?
    private var cachedOverview = VoiceMergeOverviewDTO(suggestions: [], voiceprints: [], contactsAuthorized: false)
    private var cachedByPersonKey: [String: VoiceMergeSuggestionDTO] = [:]

    init(
        vault: MeetingVoiceprintVault = MeetingVoiceprintVault(),
        contactsAuthorizationProvider: @escaping @Sendable () -> Bool = {
            CNContactStore.authorizationStatus(for: .contacts) == .authorized
        },
        contactsGroupLoader: @escaping @Sendable () -> ContactsLoadOutcome = {
            VoiceprintSuggestionService.loadAuthorizedContactGroups()
        }
    ) {
        self.vault = vault
        self.contactsAuthorizationProvider = contactsAuthorizationProvider
        self.contactsGroupLoader = contactsGroupLoader
        self.lastKnownContactsAuthorized = contactsAuthorizationProvider()
        self.contactsObserver = NotificationCenter.default.addObserver(
            forName: .CNContactStoreDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.invalidateContactsAndCache()
                NotificationCenter.default.post(name: .organizationChanged, object: nil)
            }
        }
    }

    deinit {
        if let contactsObserver {
            NotificationCenter.default.removeObserver(contactsObserver)
        }
    }

    func invalidateCache() {
        lastCacheKey = nil
    }

    func invalidateContactsAndCache() {
        contactsLoadTask?.cancel()
        contactsLoadTask = nil
        contactsLoadTaskID = nil
        cachedContacts = []
        hasLoadedContacts = false
        cachedSuggestionsUsedContacts = false
        contactsInvalidationGeneration &+= 1
        contactsCacheVersion &+= 1
        lastCacheKey = nil
        cachedOverview = VoiceMergeOverviewDTO(
            suggestions: [],
            voiceprints: cachedOverview.voiceprints,
            contactsAuthorized: false
        )
        cachedByPersonKey = [:]
        invalidationVersion &+= 1
        NotificationCenter.default.post(name: .voiceMergeSuggestionsInvalidated, object: nil)
    }

    /// Detects Contacts authorization grants or revocations (e.g. from System Settings
    /// when `CNContactStoreDidChange` is not posted) and purges cached suggestions & evidence.
    @discardableResult
    func syncContactsAuthorization() -> Bool {
        let authorized = contactsAuthorizationProvider()
        let hasStaleUnauthorizedState = !authorized && (
            !cachedContacts.isEmpty ||
            hasLoadedContacts ||
            cachedOverview.contactsAuthorized ||
            cachedSuggestionsUsedContacts ||
            lastCacheKey?.contactsAuthorized == true
        )
        if authorized != lastKnownContactsAuthorized || hasStaleUnauthorizedState {
            invalidateContactsAndCache()
            lastKnownContactsAuthorized = authorized
            return true
        }
        return false
    }

    private func observeContactsAuthorization() -> Bool {
        _ = syncContactsAuthorization()
        return lastKnownContactsAuthorized
    }

    /// Returns cached suggestions keyed by every canonical personKey / aliasKey in each group
    /// without blocking the caller when Contacts haven't been loaded yet.
    func cachedSuggestionsByPersonKey() -> [String: VoiceMergeSuggestionDTO] {
        _ = syncContactsAuthorization()
        return cachedByPersonKey
    }

    /// Fast O(1) in-memory pre-check so callers can avoid kicking off redundant background refreshes
    /// or touching vault disk SHA-256 on the main actor when cached suggestions are still current.
    func isCacheLikelyCurrent(
        vault overrideVault: MeetingVoiceprintVault? = nil,
        orgStore: OrganizationStore,
        overridesRevision: UInt64,
        meetingCount: Int
    ) -> Bool {
        if syncContactsAuthorization() {
            return false
        }
        let authorizedNow = observeContactsAuthorization()
        guard let lastCacheKey,
              let cachedOverridesRev = lastCacheKey.overridesRevision,
              lastCacheKey.contactsAuthorized == authorizedNow,
              lastCacheKey.contactsGeneration == contactsCacheVersion else {
            return false
        }
        let activeVault = overrideVault ?? vault
        return lastCacheKey.vaultClearGeneration == activeVault.currentClearGeneration() &&
            lastCacheKey.vaultMutationRevision == activeVault.currentMutationRevision() &&
            lastCacheKey.orgRevision == orgStore.companyGraphRevision &&
            lastCacheKey.dismissedMerges == orgStore.state.dismissedPersonMerges.sorted() &&
            cachedOverridesRev == overridesRevision &&
            lastCacheKey.meetingCount == meetingCount
    }

    /// Computes or returns cached suggestions + learned voiceprint summaries.
    func computeOverview(
        meetings: [VoiceprintIdentityMatcher.MeetingContext],
        directoryPeople: [PersonProfile],
        orgStore: OrganizationStore,
        doNotMergePairs: Set<String>,
        selfEmails: Set<String>,
        overridesRevision: UInt64? = nil,
        vault overrideVault: MeetingVoiceprintVault? = nil
    ) async -> VoiceMergeOverviewDTO {
        let activeVault = overrideVault ?? vault

        for _ in 0..<2 {
            let contactsAuthorized = observeContactsAuthorization()
            if contactsAuthorized && !hasLoadedContacts {
                if let existingTask = contactsLoadTask {
                    await existingTask.value
                } else {
                    let invalidationBeforeLoad = contactsInvalidationGeneration
                    let taskID = UUID()
                    let loader = contactsGroupLoader
                    let task = Task { @MainActor [weak self] in
                        guard let self else { return }
                        let loadOutcome = await Task.detached(priority: .utility) {
                            loader()
                        }.value
                        if self.contactsLoadTaskID == taskID {
                            self.contactsLoadTask = nil
                            self.contactsLoadTaskID = nil
                        }
                        let authorizedAfterLoad = self.observeContactsAuthorization()
                        switch loadOutcome {
                        case .loaded(let loadedContacts):
                            guard authorizedAfterLoad,
                                  self.contactsInvalidationGeneration == invalidationBeforeLoad else {
                                return
                            }
                            self.cachedContacts = loadedContacts
                            self.hasLoadedContacts = true
                            self.contactsCacheVersion &+= 1
                        case .unauthorized, .failed:
                            // Unauthorized was already cleared above; `.failed` keeps `hasLoadedContacts` false so enumeration retries.
                            break
                        }
                    }
                    contactsLoadTask = task
                    contactsLoadTaskID = taskID
                    await task.value
                }
            }

            let effectiveAuthorized = observeContactsAuthorization()
            if effectiveAuthorized && !hasLoadedContacts {
                // Contacts were invalidated or enumeration failed while an in-flight load ran; retry before evaluating.
                continue
            }

            let key = CacheKey(
                vaultClearGeneration: activeVault.currentClearGeneration(),
                vaultMutationRevision: activeVault.currentMutationRevision(),
                orgRevision: orgStore.companyGraphRevision,
                dismissedMerges: orgStore.state.dismissedPersonMerges.sorted(),
                overridesRevision: overridesRevision,
                doNotMergePairs: overridesRevision == nil ? doNotMergePairs.sorted() : nil,
                meetingCount: meetings.count,
                latestMeetingID: meetings.max(by: { $0.startedAt < $1.startedAt })?.meetingID,
                selfEmails: selfEmails.sorted(),
                contactsGeneration: contactsCacheVersion,
                contactsAuthorized: effectiveAuthorized
            )
            if lastCacheKey == key {
                return cachedOverview
            }

            let evalInvalidationGen = contactsInvalidationGeneration
            let contactGroups = effectiveAuthorized ? cachedContacts : []
            let orgPeopleRecords = orgStore.state.people
            let orgDismissedPairs = orgStore.dismissedPersonMergePairs()
            let canonicalizer = makeCanonicalLookup(records: orgPeopleRecords)
            let combinedDoNotMerge = doNotMergePairs.union(orgDismissedPairs)

            let computed = await Task.detached(priority: .utility) {
                Self.evaluateOffMain(
                    vault: activeVault,
                    meetings: meetings,
                    directoryPeople: directoryPeople,
                    orgPeopleRecords: orgPeopleRecords,
                    canonicalizer: canonicalizer,
                    contactGroups: contactGroups,
                    doNotMergePairs: combinedDoNotMerge,
                    selfEmails: selfEmails,
                    contactsAuthorized: effectiveAuthorized
                )
            }.value

            let authAfterEval = observeContactsAuthorization()
            if contactsInvalidationGeneration == evalInvalidationGen && authAfterEval == effectiveAuthorized {
                lastCacheKey = key
                cachedSuggestionsUsedContacts = effectiveAuthorized
                cachedOverview = computed.overview
                cachedByPersonKey = computed.byKey
                return computed.overview
            }

            lastCacheKey = nil
        }

        // Bounded fallback if Contacts kept mutating or enumeration failed across both attempts.
        let fallbackInvalidationGen = contactsInvalidationGeneration
        let fallbackAuthorized = observeContactsAuthorization()
        let orgPeopleRecords = orgStore.state.people
        let combinedDoNotMerge = doNotMergePairs.union(orgStore.dismissedPersonMergePairs())
        let canonicalizer = makeCanonicalLookup(records: orgPeopleRecords)
        let safeComputed = await Task.detached(priority: .utility) {
            Self.evaluateOffMain(
                vault: activeVault,
                meetings: meetings,
                directoryPeople: directoryPeople,
                orgPeopleRecords: orgPeopleRecords,
                canonicalizer: canonicalizer,
                contactGroups: [],
                doNotMergePairs: combinedDoNotMerge,
                selfEmails: selfEmails,
                contactsAuthorized: fallbackAuthorized
            )
        }.value
        let authAfterFallback = observeContactsAuthorization()
        if !fallbackAuthorized && !authAfterFallback && contactsInvalidationGeneration == fallbackInvalidationGen {
            cachedSuggestionsUsedContacts = false
            cachedOverview = safeComputed.overview
            cachedByPersonKey = safeComputed.byKey
            return safeComputed.overview
        }
        return VoiceMergeOverviewDTO(
            suggestions: [],
            voiceprints: safeComputed.overview.voiceprints,
            contactsAuthorized: authAfterFallback
        )
    }

    func suggestionsByPersonKey(
        meetings: [VoiceprintIdentityMatcher.MeetingContext],
        directoryPeople: [PersonProfile],
        orgStore: OrganizationStore,
        doNotMergePairs: Set<String>,
        selfEmails: Set<String>,
        vault overrideVault: MeetingVoiceprintVault? = nil
    ) async -> [String: VoiceMergeSuggestionDTO] {
        _ = await computeOverview(
            meetings: meetings,
            directoryPeople: directoryPeople,
            orgStore: orgStore,
            doNotMergePairs: doNotMergePairs,
            selfEmails: selfEmails,
            vault: overrideVault
        )
        return cachedByPersonKey
    }

    // MARK: - Helpers

    private nonisolated func makeCanonicalLookup(records: [OrganizationStore.PersonRecord]) -> [String: OrganizationStore.PersonRecord] {
        var byAnyKey: [String: OrganizationStore.PersonRecord] = [:]
        for record in records {
            for variant in OrganizationStore.personKeyVariants(for: record.id) {
                byAnyKey[variant] = record
            }
            if let email = record.primaryEmail {
                for variant in OrganizationStore.personKeyVariants(for: email) {
                    byAnyKey[variant] = record
                }
            }
            for alias in record.aliasKeys {
                for variant in OrganizationStore.personKeyVariants(for: alias) {
                    byAnyKey[variant] = record
                }
            }
        }
        return byAnyKey
    }

    private nonisolated static func evaluateOffMain(
        vault: MeetingVoiceprintVault,
        meetings: [VoiceprintIdentityMatcher.MeetingContext],
        directoryPeople: [PersonProfile],
        orgPeopleRecords: [OrganizationStore.PersonRecord],
        canonicalizer: [String: OrganizationStore.PersonRecord],
        contactGroups: [VoiceprintIdentityMatcher.ContactEmailGroup],
        doNotMergePairs: Set<String>,
        selfEmails: Set<String>,
        contactsAuthorized: Bool
    ) -> (overview: VoiceMergeOverviewDTO, byKey: [String: VoiceMergeSuggestionDTO]) {
        let voiceprints = vault.loadAllVoiceprints()

        // Enrich recent meetings (newest first) with saved meeting-cluster embeddings for Rule 5 bridging.
        let recentMeetings = meetings
            .sorted { $0.startedAt > $1.startedAt }
            .prefix(40)
        let enrichedMeetings: [VoiceprintIdentityMatcher.MeetingContext] = recentMeetings.map { meeting in
            if !meeting.clusters.isEmpty { return meeting }
            let clusters = vault.loadMeetingClusterEmbeddings(meetingID: meeting.meetingID) ?? []
            return VoiceprintIdentityMatcher.MeetingContext(
                meetingID: meeting.meetingID,
                title: meeting.title,
                startedAt: meeting.startedAt,
                attendeeKeys: meeting.attendeeKeys,
                attendeeNamesByKey: meeting.attendeeNamesByKey,
                speakerAliases: meeting.speakerAliases,
                clusters: clusters
            )
        }

        // Index voiceprints by canonical person key (OrganizationStore merges override raw key).
        var vpByCanonicalKey: [String: MeetingVoiceprintVault.SpeakerVoiceprint] = [:]
        for vp in voiceprints {
            let resolvedCanonical: String = {
                for variant in OrganizationStore.personKeyVariants(for: vp.personKey) {
                    if let rec = canonicalizer[variant] {
                        return OrganizationStore.normalizedPersonKey(rec.id)
                    }
                }
                if let em = vp.email?.lowercased(), let rec = canonicalizer[em] {
                    return OrganizationStore.normalizedPersonKey(rec.id)
                }
                return OrganizationStore.normalizedPersonKey(vp.personKey)
            }()
            if vpByCanonicalKey[resolvedCanonical] == nil {
                vpByCanonicalKey[resolvedCanonical] = vp
            }
        }

        var profilesByCanonical: [String: VoiceprintIdentityMatcher.ProfileInput] = [:]
        func mergeIntoProfileMap(
            rawKey: String,
            displayName: String,
            email: String?,
            aliasKeys: [String],
            aliasEmails: [String],
            voiceprint: MeetingVoiceprintVault.SpeakerVoiceprint?,
            meetingIDs: [UUID],
            durationSeconds: Double,
            lastDate: Date?
        ) {
            let record: OrganizationStore.PersonRecord? = {
                for variant in OrganizationStore.personKeyVariants(for: rawKey) {
                    if let rec = canonicalizer[variant] { return rec }
                }
                if let emailNorm = email?.lowercased(), let rec = canonicalizer[emailNorm] {
                    return rec
                }
                return nil
            }()
            let canonicalKey = OrganizationStore.normalizedPersonKey(record?.id ?? rawKey)
            let resolvedEmail = record?.primaryEmail?.lowercased() ?? email?.lowercased()
            var mergedAliases = Set<String>()
            for rawVariant in OrganizationStore.personKeyVariants(for: rawKey) where rawVariant != canonicalKey {
                mergedAliases.insert(rawVariant)
            }
            for rawAlias in aliasKeys {
                for variant in OrganizationStore.personKeyVariants(for: rawAlias) {
                    mergedAliases.insert(variant)
                }
            }
            var mergedAliasEmails = Set(aliasEmails.map { $0.lowercased() })
            if let record {
                for alias in record.aliasKeys {
                    let norm = OrganizationStore.normalizedPersonKey(alias)
                    for variant in OrganizationStore.personKeyVariants(for: alias) where variant != canonicalKey {
                        mergedAliases.insert(variant)
                    }
                    if norm.contains("@") && norm != resolvedEmail {
                        mergedAliasEmails.insert(norm)
                    }
                }
            }
            if let rawEmail = email?.lowercased(), rawEmail != resolvedEmail {
                mergedAliasEmails.insert(rawEmail)
            }
            if let vp = voiceprint ?? vpByCanonicalKey[canonicalKey] {
                mergedAliases.formUnion(vp.allPersonKeys)
                mergedAliasEmails.formUnion(vp.allEmails)
            }
            mergedAliases.remove(canonicalKey)
            if let resolvedEmail {
                mergedAliasEmails.remove(resolvedEmail)
            }

            if let existing = profilesByCanonical[canonicalKey] {
                let preferredName: String = {
                    if let recName = record?.displayName, !recName.isEmpty { return recName }
                    if !existing.displayName.contains("@") && !existing.displayName.isEmpty { return existing.displayName }
                    return displayName
                }()
                let combinedMeetings = Array(Set(existing.meetingIDs).union(meetingIDs))
                let combinedAliasKeys = Array(Set(existing.aliasKeys).union(mergedAliases)).sorted()
                let combinedAliasEmails = Array(Set(existing.aliasEmails).union(mergedAliasEmails)).sorted()
                let bestDate: Date?
                switch (existing.lastMeetingDate, lastDate) {
                case (let a?, let b?): bestDate = max(a, b)
                case (let a?, nil): bestDate = a
                case (nil, let b?): bestDate = b
                case (nil, nil): bestDate = nil
                }
                let resolvedVP: MeetingVoiceprintVault.SpeakerVoiceprint?
                if let existingVP = existing.voiceprint {
                    resolvedVP = existingVP
                } else if let directVP = voiceprint {
                    resolvedVP = directVP
                } else {
                    resolvedVP = vpByCanonicalKey[canonicalKey]
                }
                profilesByCanonical[canonicalKey] = VoiceprintIdentityMatcher.ProfileInput(
                    personKey: canonicalKey,
                    displayName: preferredName,
                    email: existing.email ?? resolvedEmail,
                    aliasKeys: combinedAliasKeys,
                    aliasEmails: combinedAliasEmails,
                    voiceprint: resolvedVP,
                    meetingIDs: combinedMeetings,
                    totalMeetingDurationSeconds: existing.totalMeetingDurationSeconds + durationSeconds,
                    lastMeetingDate: bestDate
                )
            } else {
                let initialName = record?.displayName.flatMap { $0.isEmpty ? nil : $0 } ?? displayName
                profilesByCanonical[canonicalKey] = VoiceprintIdentityMatcher.ProfileInput(
                    personKey: canonicalKey,
                    displayName: initialName,
                    email: resolvedEmail,
                    aliasKeys: Array(mergedAliases).sorted(),
                    aliasEmails: Array(mergedAliasEmails).sorted(),
                    voiceprint: voiceprint ?? vpByCanonicalKey[canonicalKey],
                    meetingIDs: meetingIDs,
                    totalMeetingDurationSeconds: durationSeconds,
                    lastMeetingDate: lastDate
                )
            }
        }

        for person in directoryPeople {
            mergeIntoProfileMap(
                rawKey: person.id,
                displayName: person.displayName,
                email: person.email,
                aliasKeys: [],
                aliasEmails: [],
                voiceprint: nil,
                meetingIDs: person.meetingIDs,
                durationSeconds: person.totalDurationSeconds,
                lastDate: person.lastMeetingDate
            )
        }

        for vp in voiceprints {
            mergeIntoProfileMap(
                rawKey: vp.personKey,
                displayName: vp.displayName,
                email: vp.email,
                aliasKeys: Array(vp.allPersonKeys),
                aliasEmails: vp.allEmails,
                voiceprint: vp,
                meetingIDs: (vp.contributions ?? []).map(\.meetingID),
                durationSeconds: 0,
                lastDate: vp.lastUpdatedAt
            )
        }

        let groups = VoiceprintIdentityMatcher.findSuggestions(
            profiles: Array(profilesByCanonical.values),
            meetings: enrichedMeetings,
            contactGroups: contactGroups,
            doNotMergePairs: doNotMergePairs,
            selfEmails: selfEmails
        )

        let suggestionDTOs: [VoiceMergeSuggestionDTO] = groups.map { group in
            VoiceMergeSuggestionDTO(
                id: group.id,
                recommendedPrimaryKey: group.recommendedPrimaryKey,
                confidence: Double(group.confidence),
                confidenceTier: group.confidenceTier,
                acousticSimilarity: group.acousticSimilarity.map { Double($0) },
                reasons: group.reasons,
                members: group.members.map { member in
                    VoiceMergeMemberDTO(
                        key: member.personKey,
                        displayName: member.displayName,
                        email: member.email,
                        hasVoiceprint: member.hasVoiceprint,
                        speechSeconds: member.speechSeconds,
                        meetingCount: member.meetingCount,
                        isPrimaryRecommended: member.isPrimaryRecommended,
                        similarityToPrimary: member.similarityToPrimary.map { Double($0) },
                        aliasEmails: member.aliasEmails,
                        sampleCount: member.sampleCount
                    )
                },
                pairwise: group.pairwise.map { pair in
                    VoiceMergePairEvidenceDTO(
                        leftKey: pair.leftKey,
                        rightKey: pair.rightKey,
                        similarity: pair.acousticSimilarity.map { Double($0) },
                        lowerQuartileSimilarity: pair.lowerQuartileSimilarity.map { Double($0) },
                        zScore: pair.asNormZScore.map { Double($0) },
                        margin: pair.impostorMargin.map { Double($0) },
                        confidence: Double(pair.confidence),
                        rule: pair.ruleName,
                        reasons: pair.reasons
                    )
                }
            )
        }

        var byKey: [String: VoiceMergeSuggestionDTO] = [:]
        for dto in suggestionDTOs {
            for member in dto.members {
                for variant in OrganizationStore.personKeyVariants(for: member.key) where byKey[variant] == nil {
                    byKey[variant] = dto
                }
                if let email = member.email?.lowercased(), byKey[email] == nil {
                    byKey[email] = dto
                }
            }
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        let vpDTOs: [LearnedVoiceprintDTO] = voiceprints.map { vp in
            let meetingIDs = Set((vp.contributions ?? []).map(\.meetingID))
            let primaryEmail = OrganizationStore.normalizeEmail(vp.email)
            let primaryKeyVariants = Set(OrganizationStore.personKeyVariants(for: vp.personKey))
            let record = OrganizationStore.personKeyVariants(for: vp.personKey)
                .compactMap { canonicalizer[$0] }
                .first
                ?? primaryEmail.flatMap { canonicalizer[$0] }
            let explicitAliasVariants = Set(
                ((record?.aliasKeys ?? []) + (vp.aliasKeys ?? []))
                    .flatMap { OrganizationStore.personKeyVariants(for: $0) }
            )
            let nonAliasPrimaryEmail: String? = primaryEmail.flatMap { email in
                if primaryKeyVariants.contains(email) { return email }
                return explicitAliasVariants.contains(email) ? nil : email
            }
            let extraRecordAliases = (record?.aliasKeys ?? []).filter { rawAlias in
                let normVariants = OrganizationStore.personKeyVariants(for: rawAlias)
                return !normVariants.contains(where: { primaryKeyVariants.contains($0) || $0 == nonAliasPrimaryEmail })
            }
            let storedAliasEmails = (vp.aliasEmails ?? [])
                .compactMap { OrganizationStore.normalizeEmail($0) }
                .filter { $0 != nonAliasPrimaryEmail }
            let vpAliasKeyEmails = (vp.aliasKeys ?? [])
                .map { OrganizationStore.normalizedPersonKey($0) }
                .filter { $0.contains("@") && !$0.hasPrefix("name:") && $0 != nonAliasPrimaryEmail }
            let combinedEmails = Array(
                Set(
                    storedAliasEmails + vpAliasKeyEmails + extraRecordAliases
                        .map { OrganizationStore.normalizedPersonKey($0) }
                        .filter { $0.contains("@") && !$0.hasPrefix("name:") && $0 != nonAliasPrimaryEmail }
                )
            ).sorted()
            var rawAliasCandidates = extraRecordAliases
            if let vpAliasKeys = vp.aliasKeys {
                rawAliasCandidates.append(contentsOf: vpAliasKeys)
            }
            if let vpAliasEmails = vp.aliasEmails {
                rawAliasCandidates.append(contentsOf: vpAliasEmails)
            }
            let storedAliasKeys = rawAliasCandidates
                .map { OrganizationStore.normalizedPersonKey($0) }
                .filter { !$0.isEmpty }
                .filter { aliasNorm in
                    let aliasVariants = OrganizationStore.personKeyVariants(for: aliasNorm)
                    return !aliasVariants.contains(where: { primaryKeyVariants.contains($0) || $0 == nonAliasPrimaryEmail })
                }
            let combinedKeys = Array(Set(storedAliasKeys)).sorted()

            return LearnedVoiceprintDTO(
                personKey: vp.personKey,
                displayName: record?.displayName ?? vp.displayName,
                email: vp.email,
                aliasEmails: combinedEmails,
                aliasKeys: combinedKeys,
                speechSeconds: vp.totalSpeechSeconds,
                sampleCount: vp.sampleCount,
                meetingCount: meetingIDs.isEmpty ? vp.sampleCount : meetingIDs.count,
                lastUpdatedAt: isoFormatter.string(from: vp.lastUpdatedAt)
            )
        }

        let overview = VoiceMergeOverviewDTO(
            suggestions: suggestionDTOs,
            voiceprints: vpDTOs,
            contactsAuthorized: contactsAuthorized
        )
        return (overview, byKey)
    }

    private nonisolated static func loadAuthorizedContactGroups() -> ContactsLoadOutcome {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
            return .unauthorized
        }
        let store = CNContactStore()
        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactNicknameKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.unifyResults = true

        var groups: [VoiceprintIdentityMatcher.ContactEmailGroup] = []
        do {
            try store.enumerateContacts(with: request) { contact, _ in
                let emails = Set(contact.emailAddresses.compactMap { entry -> String? in
                    let raw = String(entry.value).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    return raw.contains("@") ? raw : nil
                })
                guard !emails.isEmpty else { return }
                let fullName = [contact.givenName, contact.familyName]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                groups.append(VoiceprintIdentityMatcher.ContactEmailGroup(
                    displayName: fullName,
                    emails: emails
                ))
            }
            return .loaded(groups)
        } catch {
            log.debug("Contacts fetch for voice profile suggestions failed: \(error.localizedDescription, privacy: .public)")
            return .failed
        }
    }
}
