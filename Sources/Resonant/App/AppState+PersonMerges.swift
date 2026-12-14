import Foundation
import SwiftData

extension AppState {

    struct MemoryOverridesDelta: Sendable {
        let previousMergeValues: [String: String?]
        let addedDoNotMergePairs: [String]
        let removedDoNotMergePairs: [String]
    }

    struct PersonMergeUndoSnapshot: Sendable {
        let undoToken: String
        let sequence: UInt64
        let vaultUndo: MeetingVoiceprintVault.VaultMergeUndoSnapshot?
        let orgUndoDelta: OrganizationStore.PersonMergeUndoDelta?
        let previousPeopleOrder: [String]
        let previousHiddenPeople: [String]
        let postMergePeopleOrder: [String]
        let postMergeHiddenPeople: [String]
        let memoryDelta: MemoryOverridesDelta
        let primaryKey: String
        let mergedKeys: [String]
        let affectedMeetingIDs: Set<UUID>
    }

    struct MergePeopleOutcome: Sendable {
        let primaryKey: String
        let mergedKeys: [String]
        let consumedKeys: [String]
        let undoToken: String
    }

    struct UndoMergePeopleOutcome: Sendable {
        let restored: Bool
        let primaryKey: String?
    }

    private struct MeetingSnapshotForIdentity: Sendable {
        let id: UUID
        let title: String
        let startedAt: Date
        let durationSeconds: Double
        let organizerName: String?
        let attendeeNames: [String]
        let attendeeEmails: [String]
        let speakerAliases: [String: String]
        let isActive: Bool
    }

    func invalidatePersonMergeUndos(forMeetingID meetingID: UUID? = nil, touchingKeys: Set<String> = []) {
        if meetingID == nil && touchingKeys.isEmpty {
            personMergeUndoHistory.removeAll()
            return
        }
        let normalizedTouch = Set(touchingKeys.flatMap { OrganizationStore.personKeyVariants(for: $0) })
        personMergeUndoHistory = personMergeUndoHistory.filter { _, snap in
            if let meetingID, snap.affectedMeetingIDs.contains(meetingID) {
                return false
            }
            if !normalizedTouch.isEmpty {
                let snapKeys = Set(snap.mergedKeys.flatMap { OrganizationStore.personKeyVariants(for: $0) })
                if !normalizedTouch.isDisjoint(with: snapKeys) {
                    return false
                }
            }
            return true
        }
    }

    func cachedVoiceMergeSuggestionsByKey() -> [String: VoiceMergeSuggestionDTO] {
        voiceprintSuggestionService.cachedSuggestionsByPersonKey()
    }

    func scheduleVoiceMergeSuggestionsRefreshIfNeeded(
        orgStore: OrganizationStore = .shared,
        meetingCount: Int,
        onUpdated: @escaping @MainActor () -> Void
    ) {
        guard activeSuggestionRefreshTask == nil else { return }
        let overridesRevision = memoryStore.overridesStore.currentRevision
        guard !voiceprintSuggestionService.isCacheLikelyCurrent(
            orgStore: orgStore,
            overridesRevision: overridesRevision,
            meetingCount: meetingCount
        ) else {
            return
        }
        let before = voiceprintSuggestionService.cachedSuggestionsByPersonKey()
        activeSuggestionRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeSuggestionRefreshTask = nil }
            let after = await self.refreshVoiceMergeSuggestionsCache(orgStore: orgStore)
            if after != before {
                onUpdated()
            }
        }
    }

    func voiceMergeOverview(
        vault: MeetingVoiceprintVault = MeetingVoiceprintVault(),
        orgStore: OrganizationStore = .shared
    ) async -> VoiceMergeOverviewDTO {
        let detectedSelfEmails = await calendarHintSource.currentUserEmails()
        let selfEmails = orgStore.effectiveSelfEmails(
            userEmail: settingsManager.userEmail,
            detectedEmails: detectedSelfEmails
        )
        let descriptor = FetchDescriptor<MeetingEntry>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
        let snapshots = await dataStore.fetchMappedInBackground(
            descriptor
        ) { entry -> MeetingSnapshotForIdentity? in
            guard entry.syncDeletedAt == nil else { return nil }
            return MeetingSnapshotForIdentity(
                id: entry.id,
                title: entry.displayTitle,
                startedAt: entry.startedAt,
                durationSeconds: entry.durationSeconds,
                organizerName: entry.organizerName,
                attendeeNames: entry.attendeeNames,
                attendeeEmails: entry.attendeeEmails,
                speakerAliases: entry.speakerAliases,
                isActive: entry.activeJSONLPath != nil
            )
        }.compactMap { $0 }

        let directoryInputs = snapshots.map { snap in
            PeopleDirectoryBuilder.MeetingInput(
                id: snap.id,
                startedAt: snap.startedAt,
                durationSeconds: snap.durationSeconds,
                organizerName: snap.organizerName,
                attendeeNames: snap.attendeeNames,
                attendeeEmails: snap.attendeeEmails,
                isActive: snap.isActive
            )
        }
        let directoryPeople = PeopleDirectoryBuilder.build(
            from: directoryInputs,
            excludingEmail: settingsManager.userEmail,
            excludingDisplayName: settingsManager.resolvedEmailSignoffName
        ).filter { profile in
            if let email = profile.email?.lowercased(), selfEmails.contains(email) {
                return false
            }
            return true
        }
        let meetingContexts = Self.buildMatcherMeetingContexts(
            from: snapshots,
            userEmail: settingsManager.userEmail,
            selfEmails: selfEmails
        )
        let overridesRevision = memoryStore.overridesStore.currentRevision
        let doNotMergePairs = memoryStore.overridesStore.load().doNotMergePairs
        return await voiceprintSuggestionService.computeOverview(
            meetings: meetingContexts,
            directoryPeople: directoryPeople,
            orgStore: orgStore,
            doNotMergePairs: doNotMergePairs,
            selfEmails: selfEmails,
            overridesRevision: overridesRevision,
            vault: vault
        )
    }

    func refreshVoiceMergeSuggestionsCache(
        vault: MeetingVoiceprintVault = MeetingVoiceprintVault(),
        orgStore: OrganizationStore = .shared
    ) async -> [String: VoiceMergeSuggestionDTO] {
        _ = await voiceMergeOverview(vault: vault, orgStore: orgStore)
        return voiceprintSuggestionService.cachedSuggestionsByPersonKey()
    }

    @discardableResult
    func mergePersonIdentities(
        primaryKey rawPrimaryKey: String,
        sourceKeys rawSourceKeys: [String],
        displayName rawDisplayName: String? = nil,
        rejectedKeys rawRejectedKeys: [String] = [],
        vault: MeetingVoiceprintVault = MeetingVoiceprintVault(),
        orgStore: OrganizationStore = .shared,
        sidebarOrder: SidebarOrderStore = .shared
    ) async throws -> MergePeopleOutcome {
        guard !isClearingWorkspace else {
            throw MemoryDatabaseError.workspaceClearInProgress
        }
        guard !isPersonIdentityMutationInFlight else {
            throw OrganizationError.saveFailed
        }
        isPersonIdentityMutationInFlight = true
        defer { isPersonIdentityMutationInFlight = false }

        let primaryKey = OrganizationStore.normalizedPersonKey(rawPrimaryKey)
        let sourceKeys = rawSourceKeys
            .map { OrganizationStore.normalizedPersonKey($0) }
            .filter { !$0.isEmpty && $0 != primaryKey }
        let rejectedKeys = rawRejectedKeys
            .map { OrganizationStore.normalizedPersonKey($0) }
            .filter { !$0.isEmpty }

        guard !primaryKey.isEmpty, !sourceKeys.isEmpty else {
            throw OrganizationError.invalidRule
        }

        try orgStore.reloadIfLoadFailed()
        try sidebarOrder.reloadIfLoadFailed()

        let previousSidebarSnapshot = sidebarOrder.snapshot

        let primaryEmail = primaryKey.contains("@") ? primaryKey : nil
        var attachAliases: [(key: String, email: String?)] = []
        for rawSource in sourceKeys {
            let email = rawSource.contains("@") ? rawSource : nil
            for variant in OrganizationStore.personKeyVariants(for: rawSource) {
                attachAliases.append((key: variant, email: email))
            }
        }
        var vaultLookupSources: [String] = []
        for rawSource in sourceKeys {
            vaultLookupSources.append(contentsOf: OrganizationStore.personKeyVariants(for: rawSource))
        }

        // 1. Voiceprint vault merge.
        let vaultResult = try vault.mergeVoiceprints(
            primaryKey: primaryKey,
            sourceKeys: vaultLookupSources,
            preferredDisplayName: rawDisplayName,
            preferredEmail: primaryEmail,
            attachUnenrolledAliases: attachAliases
        )

        var rollbackSteps: [(String, () throws -> Void)] = []
        if let undo = vaultResult.undo {
            rollbackSteps.append(("voiceprint vault", {
                try Self.restoreVaultSnapshotOrThrow(vault, snapshot: undo)
            }))
        }

        // 2. OrganizationStore person merge + filing rule migration + partial rejections.
        let orgResult: OrganizationStore.PersonMergeResult
        do {
            orgResult = try orgStore.mergePeople(
                primaryKey: primaryKey,
                sourceKeys: sourceKeys,
                displayName: rawDisplayName,
                rejectedKeys: rejectedKeys,
                notify: false
            )
            if let orgDelta = orgResult.undoDelta {
                rollbackSteps.append(("organization state", {
                    try Self.ensureRollbackApplied(try orgStore.undoPersonMerge(orgDelta, notify: false))
                }))
            }
        } catch {
            try Self.executeRollbackSteps(rollbackSteps.reversed(), originalError: error)
        }

        // 3. Sidebar order rewrite.
        if !orgResult.consumedKeys.isEmpty {
            let expandedConsumed = orgResult.consumedKeys.flatMap { OrganizationStore.personKeyVariants(for: $0) }
            do {
                try sidebarOrder.replaceCustomItemOrThrow(
                    from: expandedConsumed,
                    to: primaryKey,
                    in: .people,
                    notify: false
                )
                let postStepSidebar = sidebarOrder.snapshot
                if postStepSidebar != previousSidebarSnapshot {
                    rollbackSteps.append(("sidebar order", {
                        try Self.ensureRollbackApplied(try sidebarOrder.restorePeopleSectionIfUnmodified(
                            previousOrder: previousSidebarSnapshot.customOrder[.people],
                            previousHidden: previousSidebarSnapshot.hidden.people,
                            expectedCurrentOrder: postStepSidebar.customOrder[.people],
                            expectedCurrentHidden: postStepSidebar.hidden.people,
                            notify: false
                        ))
                    }))
                }
            } catch {
                try Self.executeRollbackSteps(rollbackSteps.reversed(), originalError: error)
            }
        }
        let postMergeSidebar = sidebarOrder.snapshot

        // 4. Unified Memory overrides + resolved entities refresh (atomic locked delta).
        let delta: MemoryOverridesDelta
        do {
            let canonicalOverrideKey = Self.memoryOverrideKey(for: primaryKey)
            let allMergedNorm = Set(orgResult.mergedKeys.map(Self.memoryOverrideKey))
            let updatedDelta = try memoryStore.overridesStore.update { nextOverrides -> (delta: MemoryOverridesDelta, writtenMergeValues: [String: String]) in
                var previousMergeValues: [String: String?] = [:]
                var writtenMergeValues: [String: String] = [:]
                var addedDoNotMergePairs: [String] = []
                var removedDoNotMergePairs: [String] = []

                nextOverrides.doNotMergePairs = Set(nextOverrides.doNotMergePairs.filter { pair in
                    let parts = pair.split(separator: "|", maxSplits: 1).map {
                        MemoryIdentityResolver.normalizeOverrideKey(String($0))
                    }
                    guard parts.count == 2 else { return true }
                    let removePair = allMergedNorm.contains(parts[0]) && allMergedNorm.contains(parts[1])
                    if removePair { removedDoNotMergePairs.append(pair) }
                    return !removePair
                })
                for aliasKey in orgResult.consumedKeys {
                    let aliasOverrideKey = Self.memoryOverrideKey(for: aliasKey)
                    if !aliasOverrideKey.isEmpty && !canonicalOverrideKey.isEmpty && aliasOverrideKey != canonicalOverrideKey {
                        previousMergeValues[aliasOverrideKey] = nextOverrides.mergeOverrides[aliasOverrideKey]
                        nextOverrides.mergeOverrides[aliasOverrideKey] = canonicalOverrideKey
                        writtenMergeValues[aliasOverrideKey] = canonicalOverrideKey
                    }
                }
                for rejected in rejectedKeys {
                    for merged in orgResult.mergedKeys {
                        let pair = MemoryOverrides.canonicalPairKey(
                            Self.memoryOverrideKey(for: rejected),
                            Self.memoryOverrideKey(for: merged)
                        )
                        if !pair.hasPrefix("|") && !pair.hasSuffix("|") && nextOverrides.doNotMergePairs.insert(pair).inserted {
                            addedDoNotMergePairs.append(pair)
                        }
                    }
                }
                return (
                    MemoryOverridesDelta(
                        previousMergeValues: previousMergeValues,
                        addedDoNotMergePairs: addedDoNotMergePairs,
                        removedDoNotMergePairs: removedDoNotMergePairs
                    ),
                    writtenMergeValues
                )
            }
            delta = updatedDelta.delta
            let writtenMergeValues = updatedDelta.writtenMergeValues
            rollbackSteps.append(("memory overrides", {
                try self.memoryStore.overridesStore.update { current in
                    for (aliasKey, expectedWritten) in writtenMergeValues {
                        if current.mergeOverrides[aliasKey] == expectedWritten {
                            if let prevOpt = delta.previousMergeValues[aliasKey], let prev = prevOpt {
                                current.mergeOverrides[aliasKey] = prev
                            } else {
                                current.mergeOverrides.removeValue(forKey: aliasKey)
                            }
                        }
                    }
                    for addedPair in delta.addedDoNotMergePairs {
                        current.doNotMergePairs.remove(addedPair)
                    }
                    for removedPair in delta.removedDoNotMergePairs {
                        current.doNotMergePairs.insert(removedPair)
                    }
                }
            }))
            try await memoryReconciler.refreshResolvedEntities(fenceStaleOnFailure: true)
        } catch {
            try Self.executeRollbackSteps(rollbackSteps.reversed(), originalError: error)
        }

        var affectedMeetings = Set<UUID>()
        if let vUndo = vaultResult.undo {
            for vp in vUndo.previousEntriesByKey.values {
                for c in vp.contributions ?? [] { affectedMeetings.insert(c.meetingID) }
                for src in vp.mergedSources ?? [] {
                    for c in src.contributions ?? [] { affectedMeetings.insert(c.meetingID) }
                }
            }
        }
        if let mergedVP = vaultResult.merged {
            for c in mergedVP.contributions ?? [] { affectedMeetings.insert(c.meetingID) }
        }

        let undoToken = UUID().uuidString.lowercased()
        personMergeUndoSequence &+= 1
        personMergeUndoHistory[undoToken] = PersonMergeUndoSnapshot(
            undoToken: undoToken,
            sequence: personMergeUndoSequence,
            vaultUndo: vaultResult.undo,
            orgUndoDelta: orgResult.undoDelta,
            previousPeopleOrder: previousSidebarSnapshot.customOrder[.people],
            previousHiddenPeople: previousSidebarSnapshot.hidden.people,
            postMergePeopleOrder: postMergeSidebar.customOrder[.people],
            postMergeHiddenPeople: postMergeSidebar.hidden.people,
            memoryDelta: delta,
            primaryKey: primaryKey,
            mergedKeys: orgResult.mergedKeys,
            affectedMeetingIDs: affectedMeetings
        )
        if personMergeUndoHistory.count > 24,
           let oldest = personMergeUndoHistory.min(by: { $0.value.sequence < $1.value.sequence })?.key {
            personMergeUndoHistory.removeValue(forKey: oldest)
        }

        voiceprintSuggestionService.invalidateCache()
        NotificationCenter.default.post(name: .organizationChanged, object: nil)
        return MergePeopleOutcome(
            primaryKey: primaryKey,
            mergedKeys: orgResult.mergedKeys,
            consumedKeys: orgResult.consumedKeys,
            undoToken: undoToken
        )
    }

    @discardableResult
    func undoPersonMerge(
        undoToken: String,
        vault: MeetingVoiceprintVault = MeetingVoiceprintVault(),
        orgStore: OrganizationStore = .shared,
        sidebarOrder: SidebarOrderStore = .shared
    ) async throws -> UndoMergePeopleOutcome {
        guard !isClearingWorkspace else {
            throw MemoryDatabaseError.workspaceClearInProgress
        }
        guard !isPersonIdentityMutationInFlight else {
            throw OrganizationError.saveFailed
        }
        isPersonIdentityMutationInFlight = true
        defer { isPersonIdentityMutationInFlight = false }

        guard let snap = personMergeUndoHistory[undoToken] else {
            return UndoMergePeopleOutcome(restored: false, primaryKey: nil)
        }

        try orgStore.reloadIfLoadFailed()
        try sidebarOrder.reloadIfLoadFailed()

        if let vaultUndo = snap.vaultUndo, !vault.canRestoreMergeSnapshot(vaultUndo) {
            personMergeUndoHistory.removeValue(forKey: undoToken)
            return UndoMergePeopleOutcome(restored: false, primaryKey: nil)
        }
        if let orgDelta = snap.orgUndoDelta, !orgStore.canUndoPersonMerge(orgDelta) {
            personMergeUndoHistory.removeValue(forKey: undoToken)
            return UndoMergePeopleOutcome(restored: false, primaryKey: nil)
        }

        let preUndoVaultGen = vault.currentClearGeneration()
        var rollbackSteps: [(String, () throws -> Void)] = []
        if let vaultUndo = snap.vaultUndo {
            let restoredVault = try vault.restoreMergeSnapshot(vaultUndo, enforceUnmodified: true)
            guard restoredVault else {
                personMergeUndoHistory.removeValue(forKey: undoToken)
                return UndoMergePeopleOutcome(restored: false, primaryKey: nil)
            }
            if let currentVaultPost = vaultUndo.postMergeEntry {
                let reverseSecondary = Dictionary(
                    uniqueKeysWithValues: vaultUndo.previousEntriesByKey.filter { $0.key != vaultUndo.mergedPrimaryKey }
                )
                let reverseVaultUndo = MeetingVoiceprintVault.VaultMergeUndoSnapshot(
                    mergedPrimaryKey: vaultUndo.mergedPrimaryKey,
                    mergedSourceKeys: Array(vaultUndo.previousEntriesByKey.keys),
                    previousEntriesByKey: [vaultUndo.mergedPrimaryKey: currentVaultPost],
                    postMergeEntry: vaultUndo.previousEntriesByKey[vaultUndo.mergedPrimaryKey],
                    postMergeSecondaryEntries: reverseSecondary.isEmpty ? nil : reverseSecondary,
                    clearGeneration: preUndoVaultGen,
                    rootPath: vaultUndo.rootPath
                )
                rollbackSteps.append(("voiceprint vault", {
                    try Self.restoreVaultSnapshotOrThrow(vault, snapshot: reverseVaultUndo)
                }))
            }
        }

        do {
            if let orgDelta = snap.orgUndoDelta {
                _ = try orgStore.undoPersonMerge(orgDelta, notify: false)
                rollbackSteps.append(("organization state", {
                    try Self.ensureRollbackApplied(try orgStore.reapplyPersonMerge(orgDelta, notify: false))
                }))
            }

            let restoredSidebar = try sidebarOrder.restorePeopleSectionIfUnmodified(
                previousOrder: snap.previousPeopleOrder,
                previousHidden: snap.previousHiddenPeople,
                expectedCurrentOrder: snap.postMergePeopleOrder,
                expectedCurrentHidden: snap.postMergeHiddenPeople,
                notify: false
            )
            if restoredSidebar {
                let postUndoSidebar = sidebarOrder.snapshot
                rollbackSteps.append(("sidebar order", {
                    try Self.ensureRollbackApplied(try sidebarOrder.restorePeopleSectionIfUnmodified(
                        previousOrder: snap.postMergePeopleOrder,
                        previousHidden: snap.postMergeHiddenPeople,
                        expectedCurrentOrder: postUndoSidebar.customOrder[.people],
                        expectedCurrentHidden: postUndoSidebar.hidden.people,
                        notify: false
                    ))
                }))
            }

            let undoOverrideInverse = try memoryStore.overridesStore.update { nextOverrides -> (writtenValues: [String: String?], removedPairs: [String], addedPairs: [String]) in
                var writtenValues: [String: String?] = [:]
                var removedPairs: [String] = []
                var addedPairs: [String] = []
                for (aliasKey, prevVal) in snap.memoryDelta.previousMergeValues {
                    if let prevVal {
                        nextOverrides.mergeOverrides[aliasKey] = prevVal
                        writtenValues[aliasKey] = prevVal
                    } else {
                        nextOverrides.mergeOverrides.removeValue(forKey: aliasKey)
                        writtenValues.updateValue(nil, forKey: aliasKey)
                    }
                }
                for addedPair in snap.memoryDelta.addedDoNotMergePairs {
                    if nextOverrides.doNotMergePairs.remove(addedPair) != nil {
                        removedPairs.append(addedPair)
                    }
                }
                for removedPair in snap.memoryDelta.removedDoNotMergePairs {
                    if nextOverrides.doNotMergePairs.insert(removedPair).inserted {
                        addedPairs.append(removedPair)
                    }
                }
                return (writtenValues, removedPairs, addedPairs)
            }
            rollbackSteps.append(("memory overrides", {
                try self.memoryStore.overridesStore.update { current in
                    for (aliasKey, expectedWritten) in undoOverrideInverse.writtenValues {
                        if current.mergeOverrides[aliasKey] == expectedWritten {
                            let restoredTarget = Self.memoryOverrideKey(for: snap.primaryKey)
                            if !restoredTarget.isEmpty {
                                current.mergeOverrides[aliasKey] = restoredTarget
                            }
                        }
                    }
                    for pair in undoOverrideInverse.removedPairs {
                        current.doNotMergePairs.insert(pair)
                    }
                    for pair in undoOverrideInverse.addedPairs {
                        current.doNotMergePairs.remove(pair)
                    }
                }
            }))

            try await memoryReconciler.refreshResolvedEntities(fenceStaleOnFailure: true)
        } catch {
            try Self.executeRollbackSteps(rollbackSteps.reversed(), originalError: error)
        }

        personMergeUndoHistory.removeValue(forKey: undoToken)
        voiceprintSuggestionService.invalidateCache()
        NotificationCenter.default.post(name: .organizationChanged, object: nil)
        return UndoMergePeopleOutcome(restored: true, primaryKey: snap.primaryKey)
    }

    @discardableResult
    func unmergePersonAlias(
        primaryKey rawPrimaryKey: String,
        aliasKey rawAliasKey: String,
        vault: MeetingVoiceprintVault = MeetingVoiceprintVault(),
        orgStore: OrganizationStore = .shared
    ) async throws -> Bool {
        guard !isClearingWorkspace else {
            throw MemoryDatabaseError.workspaceClearInProgress
        }
        guard !isPersonIdentityMutationInFlight else {
            throw OrganizationError.saveFailed
        }
        isPersonIdentityMutationInFlight = true
        defer { isPersonIdentityMutationInFlight = false }

        let primaryKey = OrganizationStore.normalizedPersonKey(rawPrimaryKey)
        let aliasKey = OrganizationStore.normalizedPersonKey(rawAliasKey)
        guard !primaryKey.isEmpty, !aliasKey.isEmpty, primaryKey != aliasKey else { return false }

        try orgStore.reloadIfLoadFailed()

        let vaultOutcome = try vault.unmergeVoiceprintAliasWithUndo(primaryKey: primaryKey, aliasKey: aliasKey)
        var rollbackSteps: [(String, () throws -> Void)] = []
        if let vUndo = vaultOutcome.undo {
            rollbackSteps.append(("voiceprint vault", {
                try Self.restoreVaultSnapshotOrThrow(vault, snapshot: vUndo)
            }))
        }

        // If a name-only Org record ("name:sam") still owns `aliasKey` after Vault promoted
        // its voiceprint to a primary email ("sam@acme.com"), resolve the owning Org record key.
        let orgPrimaryKey = Self.resolvedOrgUnmergePrimaryKey(
            primaryKey: primaryKey,
            aliasKey: aliasKey,
            orgStore: orgStore
        )

        let orgOutcome: (changed: Bool, undoDelta: OrganizationStore.PersonUnmergeUndoDelta?)
        do {
            orgOutcome = try orgStore.unmergePersonAliasWithDelta(
                primaryKey: orgPrimaryKey,
                aliasKey: aliasKey,
                dismissPair: true,
                notify: false
            )
            if let orgDelta = orgOutcome.undoDelta {
                rollbackSteps.append(("organization state", {
                    try Self.ensureRollbackApplied(try orgStore.undoUnmergePersonAlias(orgDelta, notify: false))
                }))
            }
        } catch {
            try Self.executeRollbackSteps(rollbackSteps.reversed(), originalError: error)
        }

        guard vaultOutcome.changed || orgOutcome.changed else { return false }

        do {
            if orgPrimaryKey != primaryKey {
                let extraDismissed = try orgStore.dismissPersonMerge(keys: [primaryKey, aliasKey], notify: false)
                if !extraDismissed.isEmpty {
                    rollbackSteps.append(("organization dismissal", {
                        try orgStore.undoDismissPersonMerge(addedPairs: extraDismissed, notify: false)
                    }))
                }
            }

            let memPrimary = Self.memoryOverrideKey(for: primaryKey)
            let memOrgPrimary = Self.memoryOverrideKey(for: orgPrimaryKey)
            let memAlias = Self.memoryOverrideKey(for: aliasKey)
            let pairKey = MemoryOverrides.canonicalPairKey(memPrimary, memAlias)
            let orgPairKey = MemoryOverrides.canonicalPairKey(memOrgPrimary, memAlias)
            let pairKeysToAdd = Set([pairKey, orgPairKey].filter { !$0.isEmpty })
            let unmergeMemDelta = try memoryStore.overridesStore.update { nextOverrides -> (prevMemAlias: String?, prevRawAlias: String?, addedPairs: [String]) in
                let prevMemAlias = nextOverrides.mergeOverrides.removeValue(forKey: memAlias)
                let prevRawAlias = nextOverrides.mergeOverrides.removeValue(forKey: aliasKey)
                var addedPairs: [String] = []
                for pk in pairKeysToAdd where nextOverrides.doNotMergePairs.insert(pk).inserted {
                    addedPairs.append(pk)
                }
                return (prevMemAlias, prevRawAlias, addedPairs)
            }
            rollbackSteps.append(("memory overrides", {
                try self.memoryStore.overridesStore.update { current in
                    if current.mergeOverrides[memAlias] == nil, let prevMemAlias = unmergeMemDelta.prevMemAlias {
                        current.mergeOverrides[memAlias] = prevMemAlias
                    }
                    if current.mergeOverrides[aliasKey] == nil, let prevRawAlias = unmergeMemDelta.prevRawAlias {
                        current.mergeOverrides[aliasKey] = prevRawAlias
                    }
                    for pk in unmergeMemDelta.addedPairs {
                        current.doNotMergePairs.remove(pk)
                    }
                }
            }))
            try await memoryReconciler.refreshResolvedEntities(fenceStaleOnFailure: true)
        } catch {
            try Self.executeRollbackSteps(rollbackSteps.reversed(), originalError: error)
        }

        invalidatePersonMergeUndos(touchingKeys: Set([primaryKey, orgPrimaryKey, aliasKey]))
        voiceprintSuggestionService.invalidateCache()
        NotificationCenter.default.post(name: .organizationChanged, object: nil)
        return true
    }

    func dismissPersonMergeSuggestion(
        keys rawKeys: [String],
        orgStore: OrganizationStore = .shared
    ) async throws {
        guard !isClearingWorkspace else {
            throw MemoryDatabaseError.workspaceClearInProgress
        }
        guard !isPersonIdentityMutationInFlight else {
            throw OrganizationError.saveFailed
        }
        isPersonIdentityMutationInFlight = true
        defer { isPersonIdentityMutationInFlight = false }

        let cleaned = rawKeys
            .map { OrganizationStore.normalizedPersonKey($0) }
            .filter { !$0.isEmpty }
        guard cleaned.count >= 2 else { return }

        try orgStore.reloadIfLoadFailed()

        var rollbackSteps: [(String, () throws -> Void)] = []
        let addedOrgPairs = try orgStore.dismissPersonMerge(keys: cleaned, notify: false)
        if !addedOrgPairs.isEmpty {
            rollbackSteps.append(("organization state", {
                try orgStore.undoDismissPersonMerge(addedPairs: addedOrgPairs, notify: false)
            }))
        }
        do {
            let addedMemPairs = try memoryStore.overridesStore.update { nextOverrides -> [String] in
                var added: [String] = []
                for i in 0..<(cleaned.count - 1) {
                    for j in (i + 1)..<cleaned.count {
                        let pair = MemoryOverrides.canonicalPairKey(
                            Self.memoryOverrideKey(for: cleaned[i]),
                            Self.memoryOverrideKey(for: cleaned[j])
                        )
                        if !pair.hasPrefix("|") && !pair.hasSuffix("|") && nextOverrides.doNotMergePairs.insert(pair).inserted {
                            added.append(pair)
                        }
                    }
                }
                return added
            }
            rollbackSteps.append(("memory overrides", {
                try self.memoryStore.overridesStore.update { current in
                    for pair in addedMemPairs {
                        current.doNotMergePairs.remove(pair)
                    }
                }
            }))
            try await memoryReconciler.refreshResolvedEntities(fenceStaleOnFailure: true)
        } catch {
            try Self.executeRollbackSteps(rollbackSteps.reversed(), originalError: error)
        }

        voiceprintSuggestionService.invalidateCache()
        NotificationCenter.default.post(name: .organizationChanged, object: nil)
    }

    // MARK: - Helpers

    /// Resolves which `OrganizationStore` primary person key owns `aliasKey` during unmerge.
    /// Falls back from a promoted Vault key (e.g. `"sam@acme.com"`) to the Org record still
    /// holding `aliasKey` in `aliasKeys` (e.g. `"name:sam"`).
    static func resolvedOrgUnmergePrimaryKey(
        primaryKey rawPrimaryKey: String,
        aliasKey rawAliasKey: String,
        orgStore: OrganizationStore
    ) -> String {
        let primaryKey = OrganizationStore.normalizedPersonKey(rawPrimaryKey)
        let aliasKey = OrganizationStore.normalizedPersonKey(rawAliasKey)
        let aliasVariants = Set(OrganizationStore.personKeyVariants(for: aliasKey))
        if !primaryKey.isEmpty, let direct = orgStore.personRecord(for: primaryKey) {
            let directAliases = Set(direct.aliasKeys.flatMap { OrganizationStore.personKeyVariants(for: $0) })
            if !aliasVariants.isDisjoint(with: directAliases) {
                return OrganizationStore.normalizedPersonKey(direct.id)
            }
        }
        if !aliasKey.isEmpty, let owner = orgStore.personRecord(for: aliasKey) {
            let ownerID = OrganizationStore.normalizedPersonKey(owner.id)
            let ownerAliases = Set(owner.aliasKeys.flatMap { OrganizationStore.personKeyVariants(for: $0) })
            if !ownerID.isEmpty,
               aliasVariants.isDisjoint(with: Set(OrganizationStore.personKeyVariants(for: ownerID))),
               !aliasVariants.isDisjoint(with: ownerAliases) {
                return ownerID
            }
        }
        return primaryKey
    }

    private struct RollbackStepError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func ensureRollbackApplied(_ applied: Bool) throws {
        guard applied else {
            throw RollbackStepError(message: "modified concurrently before rollback")
        }
    }

    static func restoreVaultSnapshotOrThrow(
        _ vault: MeetingVoiceprintVault,
        snapshot: MeetingVoiceprintVault.VaultMergeUndoSnapshot
    ) throws {
        try ensureRollbackApplied(try vault.restoreMergeSnapshot(snapshot, enforceUnmodified: true))
    }

    static func executeRollbackSteps(
        _ steps: [(String, () throws -> Void)],
        originalError: Error
    ) throws -> Never {
        var rollbackFailures: [String] = []
        for (label, step) in steps {
            do {
                try step()
            } catch {
                rollbackFailures.append("\(label): \(error.localizedDescription)")
            }
        }
        if !rollbackFailures.isEmpty {
            throw OrganizationError.rollbackFailed(rollbackFailures.joined(separator: "; "))
        }
        throw originalError
    }

    private static func memoryOverrideKey(for rawKey: String) -> String {
        let norm = OrganizationStore.normalizedPersonKey(rawKey)
        if norm.isEmpty { return "" }
        if norm.contains("@") {
            return "email:\(norm)"
        }
        return "name:\(norm)"
    }

    private static func buildMatcherMeetingContexts(
        from snapshots: [MeetingSnapshotForIdentity],
        userEmail: String?,
        selfEmails: Set<String>
    ) -> [VoiceprintIdentityMatcher.MeetingContext] {
        let trimmedSelfEmail = userEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allSelf = selfEmails.union(trimmedSelfEmail.map { [$0] } ?? [])
        return snapshots.map { snap in
            var keys = Set<String>()
            var namesByKey: [String: String] = [:]
            let paired = MeetingPerson.pair(names: snap.attendeeNames, emails: snap.attendeeEmails)
            for person in paired {
                if let rawEmail = OrganizationStore.normalizeEmail(person.email) {
                    if allSelf.contains(rawEmail) { continue }
                    keys.insert(rawEmail)
                    if let cleanName = person.name?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanName.isEmpty {
                        namesByKey[rawEmail] = cleanName
                    }
                } else if let cleanName = person.name?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanName.isEmpty {
                    let key = OrganizationStore.normalizedPersonKey(cleanName)
                    if !key.isEmpty {
                        keys.insert(key)
                        namesByKey[key] = cleanName
                    }
                }
            }
            return VoiceprintIdentityMatcher.MeetingContext(
                meetingID: snap.id,
                title: snap.title,
                startedAt: snap.startedAt,
                attendeeKeys: keys,
                attendeeNamesByKey: namesByKey,
                speakerAliases: snap.speakerAliases
            )
        }
    }
}
