import Foundation

/// Multi-signal identity matching and complete-linkage clustering engine for suggesting
/// when two or more voice profiles or meeting participants represent the same person
/// across different emails.
///
/// Design invariants:
/// - Pure, deterministic, off-main-friendly value types with zero I/O or UI dependencies.
/// - Combines multi-view acoustic scoring (centroid, speech-weighted median, lower-quartile
///   consistency), Bayesian-shrunk symmetric AS-Norm + impostor margin (excluding mutual
///   cluster mates from the cohort so 3-way matches never poison each other), same-meeting
///   co-speaker hard vetoes, durable `doNotMerge` vetoes, Apple Contacts unification,
///   Gmail dot/plus-tag normalization, nickname/diacritic corroboration, calendar
///   co-attendance conflict checks, and unenrolled meeting-cluster bridging.
enum VoiceprintIdentityMatcher {

    static let minimumEligibleSpeechSeconds: Double = 5.0
    static let fullReliabilitySpeechSeconds: Double = 15.0
    static let minimumBridgeClusterSpeechSeconds: Double = 6.0
    static let maxClusterSize: Int = 6

    private static let asNormPriorMean: Float = 0.22
    private static let asNormPriorStd: Float = 0.13
    private static let asNormPriorCount: Float = 6.0
    private static let asNormMinStd: Float = 0.08
    private static let cohortMateExclusionThreshold: Float = 0.76

    struct ProfileInput: Sendable, Equatable {
        let personKey: String
        let displayName: String
        let email: String?
        let aliasKeys: [String]
        let aliasEmails: [String]
        let voiceprint: MeetingVoiceprintVault.SpeakerVoiceprint?
        let meetingIDs: [UUID]
        let totalMeetingDurationSeconds: Double
        let lastMeetingDate: Date?

        init(
            personKey: String,
            displayName: String,
            email: String? = nil,
            aliasKeys: [String] = [],
            aliasEmails: [String] = [],
            voiceprint: MeetingVoiceprintVault.SpeakerVoiceprint? = nil,
            meetingIDs: [UUID] = [],
            totalMeetingDurationSeconds: Double = 0,
            lastMeetingDate: Date? = nil
        ) {
            self.personKey = personKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            self.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanedEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            self.email = cleanedEmail.isEmpty ? nil : cleanedEmail
            self.aliasKeys = aliasKeys
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            self.aliasEmails = aliasEmails
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            self.voiceprint = voiceprint
            self.meetingIDs = meetingIDs
            self.totalMeetingDurationSeconds = totalMeetingDurationSeconds
            self.lastMeetingDate = lastMeetingDate
        }
    }

    struct MeetingContext: Sendable, Equatable {
        let meetingID: UUID
        let title: String
        let startedAt: Date
        let attendeeKeys: Set<String>
        let attendeeNamesByKey: [String: String]
        let speakerAliases: [String: String]
        let clusters: [MeetingVoiceprintVault.MeetingClusterEmbedding]

        init(
            meetingID: UUID,
            title: String = "",
            startedAt: Date = Date(),
            attendeeKeys: Set<String>,
            attendeeNamesByKey: [String: String] = [:],
            speakerAliases: [String: String] = [:],
            clusters: [MeetingVoiceprintVault.MeetingClusterEmbedding] = []
        ) {
            self.meetingID = meetingID
            self.title = title
            self.startedAt = startedAt
            self.attendeeKeys = Set(attendeeKeys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
            self.attendeeNamesByKey = attendeeNamesByKey
            self.speakerAliases = speakerAliases
            self.clusters = clusters
        }
    }

    struct ContactEmailGroup: Sendable, Equatable {
        let displayName: String
        let emails: Set<String>

        init(displayName: String = "", emails: Set<String>) {
            self.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            self.emails = Set(emails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        }
    }

    struct SuggestedMember: Sendable, Equatable {
        let personKey: String
        let displayName: String
        let email: String?
        let hasVoiceprint: Bool
        let speechSeconds: Double
        let meetingCount: Int
        let isPrimaryRecommended: Bool
        let similarityToPrimary: Float?
        let aliasEmails: [String]
        let sampleCount: Int
    }

    struct PairwiseEvidence: Sendable, Equatable {
        let leftKey: String
        let rightKey: String
        let acousticSimilarity: Float?
        let centroidSimilarity: Float?
        let lowerQuartileSimilarity: Float?
        let asNormZScore: Float?
        let impostorMargin: Float?
        let confidence: Float
        let ruleName: String
        let reasons: [String]
    }

    struct SuggestedMergeGroup: Sendable, Equatable {
        let id: String
        let recommendedPrimaryKey: String
        let confidence: Float
        let confidenceTier: String
        let acousticSimilarity: Float?
        let reasons: [String]
        let members: [SuggestedMember]
        let pairwise: [PairwiseEvidence]
    }

    // MARK: - Internal Analysis Types

    typealias LexicalRelation = VoiceprintLexicalMatcher.LexicalRelation
    typealias ContactRelation = VoiceprintLexicalMatcher.ContactRelation

    struct ProfileDigest {
        let index: Int
        let input: ProfileInput
        let allKeys: Set<String>
        let allEmails: Set<String>
        let effectiveName: String
        let nameTokens: [String]
        let canonicalGmailKeys: Set<String>
        let nonGenericLocalParts: Set<String>
        let hasExplicitHumanName: Bool
        let meetingIDSet: Set<UUID>
        let contributionMeetingIDs: Set<UUID>
        let centroid: [Float]?
        let evalSamples: [(vec: [Float], weight: Float)]
        let speechSeconds: Double
        let coherence: Float
        let isVoiceprintEligible: Bool
        let contactCardIDs: Set<Int>
    }

    struct AcousticMetrics {
        let centroidSim: Float
        let weightedMeanSim: Float
        let weightedMedianSim: Float
        let lowerQuartileSim: Float
        let maxCrossSim: Float
        let rawComposite: Float
        let effectiveAcoustic: Float
        let minSpeech: Double
        let minCoherence: Float
    }

    struct PairAnalysis {
        let leftIndex: Int
        let rightIndex: Int
        let isHardVeto: Bool
        let acoustic: AcousticMetrics?
        let zScore: Float
        let impostorMargin: Float
        let lexical: LexicalRelation
        let contact: ContactRelation
        let coAttendedCount: Int
        let bridgeMatchCount: Int
        let bridgeSimilarity: Float
        let qualifies: Bool
        let confidence: Float
        let ruleName: String
        let reasons: [String]
    }

    // MARK: - Public Entry Point

    static func findSuggestions(
        profiles rawProfiles: [ProfileInput],
        meetings: [MeetingContext] = [],
        contactGroups: [ContactEmailGroup] = [],
        doNotMergePairs: Set<String> = [],
        selfEmails: Set<String> = []
    ) -> [SuggestedMergeGroup] {
        let normalizedSelfEmails = Set(selfEmails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        let activeInputs = deduplicatedProfiles(rawProfiles, excludingSelfEmails: normalizedSelfEmails)
        guard activeInputs.count >= 2 else { return [] }

        let digests = buildDigests(
            from: activeInputs,
            contactGroups: contactGroups,
            meetings: meetings
        )
        let forbiddenPairs = parsedForbiddenPairs(doNotMergePairs)
        let eligibleAcousticIndices = digests.indices.filter { digests[$0].isVoiceprintEligible }

        // Precompute lightweight pairwise raw composite scores across eligible voiceprints
        // sparsely so Bayesian-shrunk AS-Norm can score any pair in O(N) without O(D^2) arrays.
        let acousticPairCap = eligibleAcousticIndices.count * max(0, eligibleAcousticIndices.count - 1) / 2
        var rawCompositeByPair: [Int: Float] = [:]
        var acousticByPair: [Int: AcousticMetrics] = [:]
        rawCompositeByPair.reserveCapacity(acousticPairCap)
        acousticByPair.reserveCapacity(acousticPairCap)

        for posA in eligibleAcousticIndices.indices {
            let idxA = eligibleAcousticIndices[posA]
            for posB in (posA + 1)..<eligibleAcousticIndices.count {
                let idxB = eligibleAcousticIndices[posB]
                guard let metrics = computeAcousticMetrics(digests[idxA], digests[idxB], forceFull: true) else {
                    continue
                }
                let hashKey = pairHashKey(idxA, idxB)
                rawCompositeByPair[hashKey] = metrics.rawComposite
                acousticByPair[hashKey] = metrics
            }
        }

        // Precompute Rule 5 bridge matches from unenrolled meeting-cluster embeddings.
        let bridgeMatches = computeUnenrolledBridgeMatches(
            digests: digests,
            meetings: meetings,
            forbiddenPairs: forbiddenPairs,
            selfEmails: normalizedSelfEmails
        )

        // Generate ONLY sparse candidate pairs with acoustic, Contacts, or bridge evidence
        // instead of quadratic pairs over the entire directory.
        var candidateHashes = Set<Int>()
        for posA in eligibleAcousticIndices.indices {
            let idxA = eligibleAcousticIndices[posA]
            for posB in (posA + 1)..<eligibleAcousticIndices.count {
                candidateHashes.insert(pairHashKey(idxA, eligibleAcousticIndices[posB]))
            }
        }
        var indicesByCard: [Int: [Int]] = [:]
        for d in digests {
            for cardID in d.contactCardIDs {
                indicesByCard[cardID, default: []].append(d.index)
            }
        }
        for groupIndices in indicesByCard.values where groupIndices.count >= 2 {
            for posA in 0..<(groupIndices.count - 1) {
                for posB in (posA + 1)..<groupIndices.count {
                    candidateHashes.insert(pairHashKey(groupIndices[posA], groupIndices[posB]))
                }
            }
        }
        for hashKey in bridgeMatches.keys {
            candidateHashes.insert(hashKey)
        }

        let evaluatePair: (Int, Int) -> PairAnalysis = { rawA, rawB in
            let idxA = min(rawA, rawB)
            let idxB = max(rawA, rawB)
            let hashKey = pairHashKey(idxA, idxB)
            return analyzePair(
                digests[idxA],
                digests[idxB],
                allDigests: digests,
                eligibleAcousticIndices: eligibleAcousticIndices,
                rawCompositeByPair: rawCompositeByPair,
                acousticMetrics: acousticByPair[hashKey],
                forbiddenPairs: forbiddenPairs,
                contactGroups: contactGroups,
                bridgeMatch: bridgeMatches[hashKey]
            )
        }

        var pairTable: [Int: PairAnalysis] = [:]
        pairTable.reserveCapacity(candidateHashes.count)
        var qualifyingEdges: [PairAnalysis] = []

        for hashKey in candidateHashes.sorted() {
            let idxA = hashKey >> 24
            let idxB = hashKey & 0x00FF_FFFF
            guard idxA < idxB, idxB < digests.count else { continue }
            let analysis = evaluatePair(idxA, idxB)
            pairTable[hashKey] = analysis
            if analysis.qualifies {
                qualifyingEdges.append(analysis)
            }
        }

        guard !qualifyingEdges.isEmpty else { return [] }

        qualifyingEdges.sort { lhs, rhs in
            if lhs.confidence != rhs.confidence {
                return lhs.confidence > rhs.confidence
            }
            let lhsKey = digests[lhs.leftIndex].input.personKey
            let rhsKey = digests[rhs.leftIndex].input.personKey
            if lhsKey != rhsKey { return lhsKey < rhsKey }
            return digests[lhs.rightIndex].input.personKey < digests[rhs.rightIndex].input.personKey
        }

        // Complete-linkage clustering over qualifying edges with cross-pair affirmative
        // support and veto enforcement so transitive chaining is impossible.
        var clusters: [[Int]] = digests.indices.map { [$0] }
        var clusterOfIndex = Array(digests.indices)

        for edge in qualifyingEdges {
            let rootA = clusterOfIndex[edge.leftIndex]
            let rootB = clusterOfIndex[edge.rightIndex]
            guard rootA != rootB else { continue }
            let membersA = clusters[rootA]
            let membersB = clusters[rootB]
            guard membersA.count + membersB.count <= maxClusterSize else { continue }
            guard canMergeClusters(
                membersA,
                membersB,
                digests: digests,
                pairTable: &pairTable,
                evaluatePair: evaluatePair
            ) else {
                continue
            }

            let targetRoot = min(rootA, rootB)
            let consumedRoot = max(rootA, rootB)
            clusters[targetRoot].append(contentsOf: clusters[consumedRoot])
            for idx in clusters[consumedRoot] {
                clusterOfIndex[idx] = targetRoot
            }
            clusters[consumedRoot] = []
        }

        var groups: [SuggestedMergeGroup] = []
        for cluster in clusters where cluster.count >= 2 {
            if let group = buildGroup(
                memberIndices: cluster,
                digests: digests,
                pairTable: pairTable
            ) {
                groups.append(group)
            }
        }

        groups.sort { lhs, rhs in
            if lhs.confidence != rhs.confidence {
                return lhs.confidence > rhs.confidence
            }
            if lhs.members.count != rhs.members.count {
                return lhs.members.count > rhs.members.count
            }
            return lhs.id < rhs.id
        }
        return groups
    }

    // MARK: - Digest Construction

    private static func deduplicatedProfiles(
        _ rawProfiles: [ProfileInput],
        excludingSelfEmails selfEmails: Set<String>
    ) -> [ProfileInput] {
        var byKey: [String: ProfileInput] = [:]
        for item in rawProfiles {
            guard !item.personKey.isEmpty else { continue }
            if let email = item.email, selfEmails.contains(email) { continue }
            if item.aliasEmails.contains(where: { selfEmails.contains($0) }) { continue }
            if let existing = byKey[item.personKey] {
                let mergedVP = existing.voiceprint ?? item.voiceprint
                let mergedName = existing.displayName.contains("@") && !item.displayName.contains("@")
                    ? item.displayName
                    : existing.displayName
                let mergedMeetings = Array(Set(existing.meetingIDs).union(item.meetingIDs))
                byKey[item.personKey] = ProfileInput(
                    personKey: item.personKey,
                    displayName: mergedName,
                    email: existing.email ?? item.email,
                    aliasKeys: Array(Set(existing.aliasKeys).union(item.aliasKeys)).sorted(),
                    aliasEmails: Array(Set(existing.aliasEmails).union(item.aliasEmails)).sorted(),
                    voiceprint: mergedVP,
                    meetingIDs: mergedMeetings,
                    totalMeetingDurationSeconds: max(existing.totalMeetingDurationSeconds, item.totalMeetingDurationSeconds),
                    lastMeetingDate: maxDate(existing.lastMeetingDate, item.lastMeetingDate)
                )
            } else {
                byKey[item.personKey] = item
            }
        }
        return byKey.values.sorted { $0.personKey < $1.personKey }
    }

    private static func buildDigests(
        from inputs: [ProfileInput],
        contactGroups: [ContactEmailGroup],
        meetings: [MeetingContext]
    ) -> [ProfileDigest] {
        var contactCardsByEmail: [String: Set<Int>] = [:]
        for (cardIdx, group) in contactGroups.enumerated() {
            for email in group.emails {
                contactCardsByEmail[email, default: []].insert(cardIdx)
            }
        }

        var extraMeetingIDsByKey: [String: Set<UUID>] = [:]
        for meeting in meetings {
            for key in meeting.attendeeKeys {
                extraMeetingIDsByKey[key, default: []].insert(meeting.meetingID)
            }
        }

        return inputs.enumerated().map { idx, input in
            var allKeys = Set<String>([input.personKey])
            if let email = input.email { allKeys.insert(email) }
            allKeys.formUnion(input.aliasKeys)
            allKeys.formUnion(input.aliasEmails)
            if let vp = input.voiceprint {
                allKeys.formUnion(vp.allPersonKeys)
            }

            var allEmails = Set<String>()
            if let email = input.email { allEmails.insert(email) }
            allEmails.formUnion(input.aliasEmails)
            if let vp = input.voiceprint {
                allEmails.formUnion(vp.allEmails)
            }

            let effectiveName = selectDisplayName(
                rawDisplayName: input.displayName,
                voiceprintDisplayName: input.voiceprint?.displayName,
                email: input.email,
                personKey: input.personKey
            )

            let tokens = VoiceprintLexicalMatcher.normalizedHumanTokens(effectiveName, excludingEmails: allEmails)
            let hasExplicitHuman = tokens.count >= 2 && !effectiveName.contains("@")

            var canonicalGmails = Set<String>()
            var nonGenericLocals = Set<String>()
            var cardIDs = Set<Int>()
            for email in allEmails {
                if let gmail = VoiceprintLexicalMatcher.canonicalGmailAddress(email) {
                    canonicalGmails.insert(gmail)
                }
                if let local = VoiceprintLexicalMatcher.nonGenericEmailLocalPart(email) {
                    nonGenericLocals.insert(local)
                }
                if let ids = contactCardsByEmail[email] {
                    cardIDs.formUnion(ids)
                }
            }

            var meetingSet = Set(input.meetingIDs)
            for k in allKeys {
                if let extra = extraMeetingIDsByKey[k] {
                    meetingSet.formUnion(extra)
                }
            }

            var contribMeetings = Set<UUID>()
            var evalSamples: [(vec: [Float], weight: Float)] = []
            var speechSeconds = 0.0
            var centroid: [Float]?
            var coherence: Float = 1.0

            if let vp = input.voiceprint,
               let normCentroid = MeetingVoiceprintVault.l2Normalize(vp.centroid) {
                centroid = normCentroid
                let contribs = vp.contributions ?? []
                if !contribs.isEmpty {
                    var contribSpeech = 0.0
                    for item in contribs {
                        contribMeetings.insert(item.meetingID)
                        meetingSet.insert(item.meetingID)
                        if let norm = MeetingVoiceprintVault.l2Normalize(item.embedding) {
                            let w = Float(max(1.0, item.speechSeconds))
                            evalSamples.append((vec: norm, weight: w))
                        }
                        contribSpeech += max(0, item.speechSeconds)
                    }
                    speechSeconds = max(vp.totalSpeechSeconds, contribSpeech)
                } else {
                    speechSeconds = vp.totalSpeechSeconds
                }

                for source in vp.mergedSources ?? [] {
                    for item in source.contributions ?? [] {
                        contribMeetings.insert(item.meetingID)
                        meetingSet.insert(item.meetingID)
                    }
                }

                if evalSamples.isEmpty {
                    for ex in vp.exemplars {
                        if let norm = MeetingVoiceprintVault.l2Normalize(ex) {
                            evalSamples.append((vec: norm, weight: 1.0))
                        }
                    }
                }
                if evalSamples.isEmpty {
                    evalSamples = [(vec: normCentroid, weight: 1.0)]
                }

                if evalSamples.count >= 2 {
                    var sumWeightedSim: Float = 0
                    var sumWeights: Float = 0
                    for sample in evalSamples {
                        let s = MeetingVoiceprintVault.cosineSimilarity(sample.vec, normCentroid)
                        sumWeightedSim += s * sample.weight
                        sumWeights += sample.weight
                    }
                    coherence = sumWeights > 0 ? sumWeightedSim / sumWeights : 1.0
                }
            }

            let isEligible = centroid != nil && speechSeconds >= minimumEligibleSpeechSeconds

            return ProfileDigest(
                index: idx,
                input: input,
                allKeys: allKeys,
                allEmails: allEmails,
                effectiveName: effectiveName,
                nameTokens: tokens,
                canonicalGmailKeys: canonicalGmails,
                nonGenericLocalParts: nonGenericLocals,
                hasExplicitHumanName: hasExplicitHuman,
                meetingIDSet: meetingSet,
                contributionMeetingIDs: contribMeetings,
                centroid: centroid,
                evalSamples: evalSamples,
                speechSeconds: speechSeconds,
                coherence: coherence,
                isVoiceprintEligible: isEligible,
                contactCardIDs: cardIDs
            )
        }
    }

    // MARK: - Acoustic Multi-View Scoring & AS-Norm

    private static func selectDisplayName(
        rawDisplayName: String,
        voiceprintDisplayName: String?,
        email: String?,
        personKey: String
    ) -> String {
        if !rawDisplayName.isEmpty && !rawDisplayName.contains("@") {
            return rawDisplayName
        }
        if let vpName = voiceprintDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !vpName.isEmpty,
           !vpName.contains("@") {
            return vpName
        }
        if !rawDisplayName.isEmpty {
            return rawDisplayName
        }
        return email ?? personKey
    }

    private static func computeAcousticMetrics(
        _ lhs: ProfileDigest,
        _ rhs: ProfileDigest,
        forceFull: Bool
    ) -> AcousticMetrics? {
        guard let centroidA = lhs.centroid, let centroidB = rhs.centroid else { return nil }
        let centroidSim = MeetingVoiceprintVault.cosineSimilarity(centroidA, centroidB)
        if !forceFull && centroidSim < 0.55 {
            return nil
        }

        var pairs: [(sim: Float, weight: Float)] = []
        pairs.reserveCapacity(lhs.evalSamples.count * rhs.evalSamples.count)
        var maxCrossSim: Float = -1
        var weightedSum: Float = 0
        var totalWeight: Float = 0

        for sampleA in lhs.evalSamples {
            for sampleB in rhs.evalSamples {
                let sim = MeetingVoiceprintVault.cosineSimilarity(sampleA.vec, sampleB.vec)
                let w = sqrtf(max(0.1, sampleA.weight) * max(0.1, sampleB.weight))
                pairs.append((sim: sim, weight: w))
                weightedSum += sim * w
                totalWeight += w
                if sim > maxCrossSim {
                    maxCrossSim = sim
                }
            }
        }

        let weightedMean = totalWeight > 0 ? weightedSum / totalWeight : centroidSim
        pairs.sort { $0.sim < $1.sim }
        let q25 = weightedQuantile(pairs, totalWeight: totalWeight, quantile: 0.25) ?? centroidSim
        let median = weightedQuantile(pairs, totalWeight: totalWeight, quantile: 0.50) ?? weightedMean

        let rawComposite: Float
        if lhs.evalSamples.count >= 2 && rhs.evalSamples.count >= 2 {
            rawComposite = 0.45 * centroidSim + 0.35 * median + 0.20 * q25
        } else {
            rawComposite = 0.60 * centroidSim + 0.40 * weightedMean
        }

        let minSpeech = min(lhs.speechSeconds, rhs.speechSeconds)
        let shortSpan = fullReliabilitySpeechSeconds - minimumEligibleSpeechSeconds
        let shortProgress = max(0.0, min(1.0, (minSpeech - minimumEligibleSpeechSeconds) / max(1.0, shortSpan)))
        let shortPenalty = Float(1.0 - shortProgress) * 0.045

        let minCoherence = min(lhs.coherence, rhs.coherence)
        let coherencePenalty: Float = minCoherence < 0.72 ? (0.72 - minCoherence) * 0.35 : 0

        let effectiveAcoustic = rawComposite - shortPenalty - coherencePenalty

        return AcousticMetrics(
            centroidSim: centroidSim,
            weightedMeanSim: weightedMean,
            weightedMedianSim: median,
            lowerQuartileSim: q25,
            maxCrossSim: maxCrossSim,
            rawComposite: rawComposite,
            effectiveAcoustic: effectiveAcoustic,
            minSpeech: minSpeech,
            minCoherence: minCoherence
        )
    }

    private static func weightedQuantile(
        _ sortedPairs: [(sim: Float, weight: Float)],
        totalWeight: Float,
        quantile: Float
    ) -> Float? {
        guard !sortedPairs.isEmpty, totalWeight > 0 else { return nil }
        let target = totalWeight * quantile
        var cumulative: Float = 0
        for item in sortedPairs {
            cumulative += item.weight
            if cumulative >= target {
                return item.sim
            }
        }
        return sortedPairs.last?.sim
    }

    private static func hasHardIdentityConflict(
        _ lhs: ProfileDigest,
        _ rhs: ProfileDigest,
        forbiddenPairs: Set<CanonicalPair>
    ) -> Bool {
        if isPairForbidden(lhs.allKeys, rhs.allKeys, forbiddenPairs: forbiddenPairs) {
            return true
        }
        if !lhs.contributionMeetingIDs.isEmpty &&
           !rhs.contributionMeetingIDs.isEmpty &&
           !lhs.contributionMeetingIDs.isDisjoint(with: rhs.contributionMeetingIDs) {
            return true
        }
        return false
    }

    private static func computeASNormAndMargin(
        idxA: Int,
        idxB: Int,
        rawComposite: Float,
        eligibleIndices: [Int],
        allDigests: [ProfileDigest],
        forbiddenPairs: Set<CanonicalPair>,
        rawCompositeByPair: [Int: Float]
    ) -> (zScore: Float, margin: Float) {
        var cohortA: [Float] = []
        var cohortB: [Float] = []
        let digestA = allDigests[idxA]
        let digestB = allDigests[idxB]
        for k in eligibleIndices where k != idxA && k != idxB {
            guard let sAK = rawCompositeByPair[pairHashKey(idxA, k)],
                  let sBK = rawCompositeByPair[pairHashKey(idxB, k)] else {
                continue
            }
            let digestK = allDigests[k]
            let knownDifferentFromA = hasHardIdentityConflict(digestA, digestK, forbiddenPairs: forbiddenPairs)
            let knownDifferentFromB = hasHardIdentityConflict(digestB, digestK, forbiddenPairs: forbiddenPairs)
            let isMutualClusterMate = sAK >= cohortMateExclusionThreshold && sBK >= cohortMateExclusionThreshold
            if isMutualClusterMate && !knownDifferentFromA && !knownDifferentFromB {
                continue
            }
            if !isMutualClusterMate || knownDifferentFromA {
                cohortA.append(sAK)
            }
            if !isMutualClusterMate || knownDifferentFromB {
                cohortB.append(sBK)
            }
        }

        let (muA, sigmaA) = bayesianStats(cohortA)
        let (muB, sigmaB) = bayesianStats(cohortB)
        let zA = (rawComposite - muA) / sigmaA
        let zB = (rawComposite - muB) / sigmaB
        let symmetricZ = 0.5 * (zA + zB)

        let maxA = cohortA.max() ?? asNormPriorMean
        let maxB = cohortB.max() ?? asNormPriorMean
        let maxImpostor = max(maxA, maxB)
        let margin = rawComposite - maxImpostor
        return (symmetricZ, margin)
    }

    private static func bayesianStats(_ values: [Float]) -> (mean: Float, std: Float) {
        let n = Float(values.count)
        let denom = asNormPriorCount + n
        let sumVals = values.reduce(0, +)
        let mu = (asNormPriorCount * asNormPriorMean + sumVals) / denom
        var sumSqDiff = asNormPriorCount * asNormPriorStd * asNormPriorStd
        for v in values {
            let d = v - mu
            sumSqDiff += d * d
        }
        let variance = sumSqDiff / denom
        let std = max(asNormMinStd, sqrtf(max(0, variance)))
        return (mu, std)
    }

    // MARK: - Rule 5: Unenrolled Meeting-Cluster Bridge

    private struct BridgeEvidence {
        let matchCount: Int
        let maxSimilarity: Float
        let meanSimilarity: Float
    }

    private static func computeUnenrolledBridgeMatches(
        digests: [ProfileDigest],
        meetings: [MeetingContext],
        forbiddenPairs: Set<CanonicalPair>,
        selfEmails: Set<String>
    ) -> [Int: BridgeEvidence] {
        guard !meetings.isEmpty else { return [:] }

        let eligibleVoiceprints = digests.filter(\.isVoiceprintEligible)
        guard !eligibleVoiceprints.isEmpty else { return [:] }

        var digestIndicesByKey: [String: [Int]] = [:]
        for digest in digests {
            for k in digest.allKeys {
                digestIndicesByKey[k, default: []].append(digest.index)
            }
        }

        var hitsByPair: [Int: [Float]] = [:]

        for meeting in meetings {
            guard !meeting.clusters.isEmpty else { continue }
            let nonSelfAttendees = meeting.attendeeKeys.filter { !selfEmails.contains($0) }
            guard !nonSelfAttendees.isEmpty else { continue }

            let remoteClusters = meeting.clusters.filter { $0.storageKey.hasPrefix("participant:") }
            guard !remoteClusters.isEmpty else { continue }

            for cluster in remoteClusters where cluster.cleanSpeechSeconds >= minimumBridgeClusterSpeechSeconds {
                guard let normalizedEmb = MeetingVoiceprintVault.l2Normalize(cluster.embedding) else { continue }

                // Resolve which attendee this acoustic cluster belongs to in this meeting.
                let targetAttendeeKey: String? = {
                    if let rawAlias = meeting.speakerAliases[cluster.storageKey]?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                       !rawAlias.isEmpty {
                        let lowerAlias = rawAlias.lowercased()
                        if nonSelfAttendees.contains(lowerAlias) {
                            return lowerAlias
                        }
                        let matchingKeys = nonSelfAttendees.filter { attKey in
                            if let attName = meeting.attendeeNamesByKey[attKey],
                               attName.caseInsensitiveCompare(rawAlias) == .orderedSame {
                                return true
                            }
                            return attKey == lowerAlias
                        }
                        if matchingKeys.count == 1 {
                            return matchingKeys.first
                        }
                    } else if remoteClusters.count == 1 && nonSelfAttendees.count == 1 {
                        return nonSelfAttendees.first
                    }
                    return nil
                }()

                guard let attendeeKey = targetAttendeeKey,
                      let candidateIndices = digestIndicesByKey[attendeeKey],
                      candidateIndices.count == 1,
                      let unenrolledIdx = candidateIndices.first else {
                    continue
                }
                let unenrolledDigest = digests[unenrolledIdx]
                guard unenrolledDigest.input.voiceprint == nil else { continue }

                // Score this cluster embedding against all enrolled voiceprints.
                var rankedScores: [(digest: ProfileDigest, sim: Float)] = []
                rankedScores.reserveCapacity(eligibleVoiceprints.count)
                for vpDigest in eligibleVoiceprints {
                    guard let vp = vpDigest.input.voiceprint else { continue }
                    let sim = MeetingVoiceprintVault.similarity(embedding: normalizedEmb, to: vp)
                    rankedScores.append((vpDigest, sim))
                }
                rankedScores.sort { $0.sim > $1.sim }
                guard let best = rankedScores.first else { continue }
                let runnerUpSim = rankedScores.dropFirst().first?.sim ?? 0
                let margin = best.sim - runnerUpSim

                let enrolledDigest = best.digest
                guard enrolledDigest.index != unenrolledDigest.index,
                      !isPairForbidden(enrolledDigest.allKeys, unenrolledDigest.allKeys, forbiddenPairs: forbiddenPairs),
                      enrolledDigest.allKeys.isDisjoint(with: nonSelfAttendees) else {
                    continue
                }

                let lex = classifyLexicalRelation(enrolledDigest, unenrolledDigest)
                let requiredSim: Float = lex.isStrongCorroboration ? 0.74 : 0.80
                let requiredMargin: Float = rankedScores.count >= 2 ? 0.08 : 0.0
                guard best.sim >= requiredSim && margin >= requiredMargin else { continue }

                hitsByPair[pairHashKey(enrolledDigest.index, unenrolledDigest.index), default: []].append(best.sim)
            }
        }

        var result: [Int: BridgeEvidence] = [:]
        for (key, sims) in hitsByPair where !sims.isEmpty {
            let maxSim = sims.max() ?? 0
            let meanSim = sims.reduce(0, +) / Float(sims.count)
            result[key] = BridgeEvidence(matchCount: sims.count, maxSimilarity: maxSim, meanSimilarity: meanSim)
        }
        return result
    }

    // MARK: - Pairwise Qualification Logic

    private static func analyzePair(
        _ lhs: ProfileDigest,
        _ rhs: ProfileDigest,
        allDigests: [ProfileDigest],
        eligibleAcousticIndices: [Int],
        rawCompositeByPair: [Int: Float],
        acousticMetrics: AcousticMetrics?,
        forbiddenPairs: Set<CanonicalPair>,
        contactGroups: [ContactEmailGroup],
        bridgeMatch: BridgeEvidence?
    ) -> PairAnalysis {
        if hasHardIdentityConflict(lhs, rhs, forbiddenPairs: forbiddenPairs) {
            return vetoedAnalysis(lhs.index, rhs.index)
        }

        let lexical = classifyLexicalRelation(lhs, rhs)
        let contact = classifyContactRelation(lhs, rhs, contactGroups: contactGroups, lexical: lexical)
        let coAttendedCount = lhs.allEmails.isEmpty || rhs.allEmails.isEmpty
            ? 0
            : lhs.meetingIDSet.intersection(rhs.meetingIDSet).count

        // Contacts card protection: if two profiles sit on the same Contacts card
        // AND have voiceprints that acoustically disagree, block the merge.
        if contact == .sameCard, let acoustic = acousticMetrics {
            if acoustic.effectiveAcoustic < 0.58 || acoustic.centroidSim < 0.55 {
                return vetoedAnalysis(lhs.index, rhs.index)
            }
        }

        var zScore: Float = 0
        var impostorMargin: Float = 0
        if let acoustic = acousticMetrics {
            let normStats = computeASNormAndMargin(
                idxA: lhs.index,
                idxB: rhs.index,
                rawComposite: acoustic.rawComposite,
                eligibleIndices: eligibleAcousticIndices,
                allDigests: allDigests,
                forbiddenPairs: forbiddenPairs,
                rawCompositeByPair: rawCompositeByPair
            )
            zScore = normStats.zScore
            impostorMargin = normStats.margin

            // Rule 1: Corroborated voice match.
            let strongCorroboration = contact == .sameCard || lexical.isStrongCorroboration
            let differentCardConflict = contact == .differentCards && coAttendedCount >= 2 && lexical == .conflictingFullNames
            if strongCorroboration,
               !differentCardConflict,
               acoustic.effectiveAcoustic >= 0.70,
               acoustic.centroidSim >= 0.68,
               acoustic.lowerQuartileSim >= 0.62,
               zScore >= 2.2,
               impostorMargin >= 0.04 {
                let conf = computeAcousticConfidence(
                    acoustic: acoustic,
                    zScore: zScore,
                    margin: impostorMargin,
                    corroborationBoost: contact == .sameCard ? 0.06 : 0.05,
                    conflictPenalty: 0
                )
                return PairAnalysis(
                    leftIndex: lhs.index,
                    rightIndex: rhs.index,
                    isHardVeto: false,
                    acoustic: acoustic,
                    zScore: zScore,
                    impostorMargin: impostorMargin,
                    lexical: lexical,
                    contact: contact,
                    coAttendedCount: coAttendedCount,
                    bridgeMatchCount: 0,
                    bridgeSimilarity: 0,
                    qualifies: true,
                    confidence: conf,
                    ruleName: "corroborated_voice",
                    reasons: buildPairReasons(
                        acoustic: acoustic,
                        lexical: lexical,
                        contact: contact,
                        bridgeMatch: nil
                    )
                )
            }

            // Rule 2: Voice match + partial name / handle corroboration or neutral name.
            let coAttendPenalty: Float = (coAttendedCount >= 2 && lexical == .conflictingFullNames) ? 0.10 : 0
            if acoustic.minSpeech >= 6.0,
               (lexical == .partialNameOrHandle || lexical == .neutral),
               contact != .differentCards,
               (acoustic.effectiveAcoustic - coAttendPenalty) >= 0.76,
               acoustic.centroidSim >= 0.74,
               acoustic.lowerQuartileSim >= 0.68,
               zScore >= 2.6,
               impostorMargin >= 0.06 {
                let boost: Float = lexical == .partialNameOrHandle ? 0.02 : 0
                let conf = computeAcousticConfidence(
                    acoustic: acoustic,
                    zScore: zScore,
                    margin: impostorMargin,
                    corroborationBoost: boost,
                    conflictPenalty: coAttendPenalty
                )
                return PairAnalysis(
                    leftIndex: lhs.index,
                    rightIndex: rhs.index,
                    isHardVeto: false,
                    acoustic: acoustic,
                    zScore: zScore,
                    impostorMargin: impostorMargin,
                    lexical: lexical,
                    contact: contact,
                    coAttendedCount: coAttendedCount,
                    bridgeMatchCount: 0,
                    bridgeSimilarity: 0,
                    qualifies: true,
                    confidence: conf,
                    ruleName: "partial_voice",
                    reasons: buildPairReasons(
                        acoustic: acoustic,
                        lexical: lexical,
                        contact: contact,
                        bridgeMatch: nil
                    )
                )
            }

            // Rule 3: Pure acoustic certainty (no name corroboration required).
            if acoustic.minSpeech >= 10.0 && acoustic.minCoherence >= 0.70 {
                let isStrictConflict = lexical == .conflictingFullNames || contact == .differentCards
                let reqEff: Float = isStrictConflict ? 0.85 : 0.81
                let reqCentroid: Float = isStrictConflict ? 0.84 : 0.79
                let reqQ25: Float = isStrictConflict ? 0.78 : 0.74
                let reqZ: Float = isStrictConflict ? 3.2 : 2.8
                let reqMargin: Float = isStrictConflict ? 0.09 : 0.07
                let allowCoAttend = !isStrictConflict || coAttendedCount == 0

                if allowCoAttend,
                   acoustic.effectiveAcoustic >= reqEff,
                   acoustic.centroidSim >= reqCentroid,
                   acoustic.lowerQuartileSim >= reqQ25,
                   zScore >= reqZ,
                   impostorMargin >= reqMargin {
                    let conf = computeAcousticConfidence(
                        acoustic: acoustic,
                        zScore: zScore,
                        margin: impostorMargin,
                        corroborationBoost: 0,
                        conflictPenalty: isStrictConflict ? 0.03 : 0
                    )
                    return PairAnalysis(
                        leftIndex: lhs.index,
                        rightIndex: rhs.index,
                        isHardVeto: false,
                        acoustic: acoustic,
                        zScore: zScore,
                        impostorMargin: impostorMargin,
                        lexical: lexical,
                        contact: contact,
                        coAttendedCount: coAttendedCount,
                        bridgeMatchCount: 0,
                        bridgeSimilarity: 0,
                        qualifies: true,
                        confidence: conf,
                        ruleName: "pure_acoustic",
                        reasons: buildPairReasons(
                            acoustic: acoustic,
                            lexical: lexical,
                            contact: contact,
                            bridgeMatch: nil
                        )
                    )
                }
            }
        }

        // Rule 4: Deterministic Apple Contacts same-card match (not contradicted acoustically).
        if contact == .sameCard {
            let hasEvidence = !lhs.meetingIDSet.isEmpty
                || !rhs.meetingIDSet.isEmpty
                || lhs.input.voiceprint != nil
                || rhs.input.voiceprint != nil
            if hasEvidence {
                let simFloor = acousticMetrics?.centroidSim ?? 0.88
                let conf = min(0.95, max(0.84, simFloor * 0.5 + 0.44))
                return PairAnalysis(
                    leftIndex: lhs.index,
                    rightIndex: rhs.index,
                    isHardVeto: false,
                    acoustic: acousticMetrics,
                    zScore: zScore,
                    impostorMargin: impostorMargin,
                    lexical: lexical,
                    contact: contact,
                    coAttendedCount: coAttendedCount,
                    bridgeMatchCount: 0,
                    bridgeSimilarity: 0,
                    qualifies: true,
                    confidence: conf,
                    ruleName: "contacts_card",
                    reasons: buildPairReasons(
                        acoustic: acousticMetrics,
                        lexical: lexical,
                        contact: contact,
                        bridgeMatch: nil
                    )
                )
            }
        }

        // Rule 5: Unenrolled attendee acoustic bridge from recent meeting cluster embeddings.
        if let bridgeMatch {
            let coAttendBlock = coAttendedCount >= 2 && lexical == .conflictingFullNames
            if !coAttendBlock {
                let boost: Float = lexical.isStrongCorroboration ? 0.05 : 0
                let countBoost: Float = bridgeMatch.matchCount >= 2 ? 0.04 : 0
                let conf = min(0.93, max(0.72, bridgeMatch.maxSimilarity * 0.90 + boost + countBoost))
                return PairAnalysis(
                    leftIndex: lhs.index,
                    rightIndex: rhs.index,
                    isHardVeto: false,
                    acoustic: acousticMetrics,
                    zScore: zScore,
                    impostorMargin: impostorMargin,
                    lexical: lexical,
                    contact: contact,
                    coAttendedCount: coAttendedCount,
                    bridgeMatchCount: bridgeMatch.matchCount,
                    bridgeSimilarity: bridgeMatch.maxSimilarity,
                    qualifies: true,
                    confidence: conf,
                    ruleName: "meeting_cluster_bridge",
                    reasons: buildPairReasons(
                        acoustic: acousticMetrics,
                        lexical: lexical,
                        contact: contact,
                        bridgeMatch: bridgeMatch
                    )
                )
            }
        }

        return PairAnalysis(
            leftIndex: lhs.index,
            rightIndex: rhs.index,
            isHardVeto: false,
            acoustic: acousticMetrics,
            zScore: zScore,
            impostorMargin: impostorMargin,
            lexical: lexical,
            contact: contact,
            coAttendedCount: coAttendedCount,
            bridgeMatchCount: 0,
            bridgeSimilarity: 0,
            qualifies: false,
            confidence: 0,
            ruleName: "",
            reasons: []
        )
    }

    private static func vetoedAnalysis(_ leftIndex: Int, _ rightIndex: Int) -> PairAnalysis {
        PairAnalysis(
            leftIndex: leftIndex,
            rightIndex: rightIndex,
            isHardVeto: true,
            acoustic: nil,
            zScore: 0,
            impostorMargin: 0,
            lexical: .neutral,
            contact: .none,
            coAttendedCount: 0,
            bridgeMatchCount: 0,
            bridgeSimilarity: 0,
            qualifies: false,
            confidence: 0,
            ruleName: "veto",
            reasons: []
        )
    }

    static func computeAcousticConfidence(
        acoustic: AcousticMetrics,
        zScore: Float,
        margin: Float,
        corroborationBoost: Float,
        conflictPenalty: Float
    ) -> Float {
        let zNorm = min(1.0, max(0.0, (zScore - 1.5) / 3.5))
        let marginNorm = min(1.0, max(0.0, margin / 0.25))
        let base = 0.62 * acoustic.effectiveAcoustic + 0.18 * zNorm + 0.14 * marginNorm
        return min(0.99, max(0.0, base + corroborationBoost - conflictPenalty))
    }

    // MARK: - Lexical, Contact, and Reason Helpers

    static func classifyLexicalRelation(
        displayNameA: String,
        emailA: String?,
        displayNameB: String,
        emailB: String?
    ) -> LexicalRelation {
        VoiceprintLexicalMatcher.classifyLexicalRelation(
            displayNameA: displayNameA,
            emailA: emailA,
            displayNameB: displayNameB,
            emailB: emailB
        )
    }

    static func canonicalGmailAddress(_ rawEmail: String) -> String? {
        VoiceprintLexicalMatcher.canonicalGmailAddress(rawEmail)
    }

    private static func classifyLexicalRelation(_ lhs: ProfileDigest, _ rhs: ProfileDigest) -> LexicalRelation {
        VoiceprintLexicalMatcher.evaluateLexicalRelation(
            tokensA: lhs.nameTokens,
            hasHumanA: lhs.hasExplicitHumanName,
            gmailsA: lhs.canonicalGmailKeys,
            localsA: lhs.nonGenericLocalParts,
            tokensB: rhs.nameTokens,
            hasHumanB: rhs.hasExplicitHumanName,
            gmailsB: rhs.canonicalGmailKeys,
            localsB: rhs.nonGenericLocalParts
        )
    }

    private static func classifyContactRelation(
        _ lhs: ProfileDigest,
        _ rhs: ProfileDigest,
        contactGroups: [ContactEmailGroup],
        lexical: LexicalRelation
    ) -> ContactRelation {
        guard !lhs.contactCardIDs.isEmpty && !rhs.contactCardIDs.isEmpty else {
            return .none
        }
        if !lhs.contactCardIDs.isDisjoint(with: rhs.contactCardIDs) {
            return .sameCard
        }
        if lexical == .conflictingFullNames {
            return .differentCards
        }
        let namesA = lhs.contactCardIDs.compactMap { idx -> [String]? in
            guard idx < contactGroups.count else { return nil }
            let tokens = VoiceprintLexicalMatcher.normalizedHumanTokens(contactGroups[idx].displayName, excludingEmails: [])
            return tokens.isEmpty ? nil : tokens
        }
        let namesB = rhs.contactCardIDs.compactMap { idx -> [String]? in
            guard idx < contactGroups.count else { return nil }
            let tokens = VoiceprintLexicalMatcher.normalizedHumanTokens(contactGroups[idx].displayName, excludingEmails: [])
            return tokens.isEmpty ? nil : tokens
        }
        if let firstA = namesA.first, let firstB = namesB.first,
           firstA.count >= 2, firstB.count >= 2,
           Set(firstA).isDisjoint(with: Set(firstB)) {
            return .differentCards
        }
        return .none
    }

    private static func buildPairReasons(
        acoustic: AcousticMetrics?,
        lexical: LexicalRelation,
        contact: ContactRelation,
        bridgeMatch: BridgeEvidence?
    ) -> [String] {
        var reasons: [String] = []
        if let acoustic {
            let pct = Int((acoustic.centroidSim * 100).rounded())
            reasons.append("Voice match \(pct)% across \(Int(acoustic.minSpeech.rounded()))s+ speech")
        } else if let bridgeMatch {
            let pct = Int((bridgeMatch.maxSimilarity * 100).rounded())
            let suffix = bridgeMatch.matchCount == 1 ? "meeting" : "meetings"
            reasons.append("Voice matched \(pct)% in \(bridgeMatch.matchCount) \(suffix)")
        }
        if contact == .sameCard {
            reasons.append("Linked on the same Contacts card")
        }
        switch lexical {
        case .exactEmailAlias:
            reasons.append("Matching Gmail alias address")
        case .exactFullName:
            reasons.append("Same display name")
        case .nicknameFullName:
            reasons.append("Matching name / nickname")
        case .emailMatchesName:
            reasons.append("Email address matches name")
        case .partialNameOrHandle:
            reasons.append("Matching first name or handle")
        case .neutral, .conflictingFullNames:
            break
        }
        return reasons
    }

    // MARK: - Canonical Pair & Hash Utilities

    private struct CanonicalPair: Hashable {
        let lhs: String
        let rhs: String

        init?(_ rawA: String, _ rawB: String) {
            let a = Self.normalizePairEndpoint(rawA)
            let b = Self.normalizePairEndpoint(rawB)
            guard !a.isEmpty, !b.isEmpty, a != b else { return nil }
            if a <= b {
                self.lhs = a
                self.rhs = b
            } else {
                self.lhs = b
                self.rhs = a
            }
        }

        private static func normalizePairEndpoint(_ raw: String) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.hasPrefix("person:email:") {
                return String(trimmed.dropFirst("person:email:".count))
            }
            if trimmed.hasPrefix("email:") {
                return String(trimmed.dropFirst("email:".count))
            }
            if trimmed.hasPrefix("person:name:") {
                return "name:\(trimmed.dropFirst("person:name:".count))"
            }
            return trimmed
        }
    }

    private static func parsedForbiddenPairs(_ rawPairs: Set<String>) -> Set<CanonicalPair> {
        var out = Set<CanonicalPair>()
        for entry in rawPairs {
            let parts = entry.split(separator: "|", maxSplits: 1).map(String.init)
            if parts.count == 2, let pair = CanonicalPair(parts[0], parts[1]) {
                out.insert(pair)
            }
        }
        return out
    }

    private static func isPairForbidden(
        _ keysA: Set<String>,
        _ keysB: Set<String>,
        forbiddenPairs: Set<CanonicalPair>
    ) -> Bool {
        guard !forbiddenPairs.isEmpty else { return false }
        for a in keysA {
            for b in keysB {
                if let pair = CanonicalPair(a, b), forbiddenPairs.contains(pair) {
                    return true
                }
            }
        }
        return false
    }

    static func pairHashKey(_ a: Int, _ b: Int) -> Int {
        let lo = min(a, b)
        let hi = max(a, b)
        return (lo &<< 24) | hi
    }

    private static func maxDate(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case (let a?, let b?):
            return max(a, b)
        case (let a?, nil):
            return a
        case (nil, let b?):
            return b
        case (nil, nil):
            return nil
        }
    }
}
