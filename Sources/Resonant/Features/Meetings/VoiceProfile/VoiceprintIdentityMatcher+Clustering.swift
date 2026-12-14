import Foundation

extension VoiceprintIdentityMatcher {

    // MARK: - Complete-Linkage Clustering & Group Construction

    static func hasAffirmativeCrossSupport(
        _ pair: PairAnalysis,
        digestA: ProfileDigest,
        digestB: ProfileDigest
    ) -> Bool {
        if pair.isHardVeto || pair.contact == .differentCards {
            return false
        }
        if pair.lexical == .conflictingFullNames && pair.coAttendedCount >= 2 {
            return false
        }
        if digestA.isVoiceprintEligible && digestB.isVoiceprintEligible {
            guard let ac = pair.acoustic else { return false }
            if ac.centroidSim < 0.66 || ac.effectiveAcoustic < 0.64 || ac.lowerQuartileSim < 0.58 {
                return false
            }
            if pair.lexical == .conflictingFullNames && !pair.qualifies {
                return false
            }
            return true
        }
        // Any cross-pair where a member lacks an eligible voiceprint MUST qualify on its own merits.
        return pair.qualifies
    }

    static func canMergeClusters(
        _ lhsMembers: [Int],
        _ rhsMembers: [Int],
        digests: [ProfileDigest],
        pairTable: inout [Int: PairAnalysis],
        evaluatePair: (Int, Int) -> PairAnalysis
    ) -> Bool {
        for idxA in lhsMembers {
            for idxB in rhsMembers {
                let key = pairHashKey(idxA, idxB)
                let pair: PairAnalysis
                if let cached = pairTable[key] {
                    pair = cached
                } else {
                    let computed = evaluatePair(idxA, idxB)
                    pairTable[key] = computed
                    pair = computed
                }
                if !hasAffirmativeCrossSupport(pair, digestA: digests[idxA], digestB: digests[idxB]) {
                    return false
                }
            }
        }
        return true
    }

    static func buildGroup(
        memberIndices: [Int],
        digests: [ProfileDigest],
        pairTable: [Int: PairAnalysis]
    ) -> SuggestedMergeGroup? {
        guard memberIndices.count >= 2 else { return nil }

        let memberDigests = memberIndices.map { digests[$0] }
        let recommendedDigest = choosePrimaryDigest(memberDigests)

        var qualifyingPairs: [PairAnalysis] = []
        var allReasons: [String] = []
        var seenReasons = Set<String>()
        var minPairConf: Float = 1.0
        var sumAcousticSim: Float = 0
        var acousticCount = 0

        for posA in 0..<(memberIndices.count - 1) {
            for posB in (posA + 1)..<memberIndices.count {
                let idxA = memberIndices[posA]
                let idxB = memberIndices[posB]
                guard let pair = pairTable[pairHashKey(idxA, idxB)],
                      hasAffirmativeCrossSupport(pair, digestA: digests[idxA], digestB: digests[idxB]) else {
                    return nil
                }
                if pair.qualifies {
                    qualifyingPairs.append(pair)
                    minPairConf = min(minPairConf, pair.confidence)
                    for reason in pair.reasons where seenReasons.insert(reason).inserted {
                        allReasons.append(reason)
                    }
                } else if let ac = pair.acoustic {
                    let bridgeConf = computeAcousticConfidence(
                        acoustic: ac,
                        zScore: pair.zScore,
                        margin: pair.impostorMargin,
                        corroborationBoost: 0,
                        conflictPenalty: 0.04
                    )
                    minPairConf = min(minPairConf, bridgeConf)
                }
                if let ac = pair.acoustic {
                    sumAcousticSim += ac.centroidSim
                    acousticCount += 1
                } else if pair.bridgeSimilarity > 0 {
                    sumAcousticSim += pair.bridgeSimilarity
                    acousticCount += 1
                }
            }
        }

        guard !qualifyingPairs.isEmpty else { return nil }

        let avgConf = qualifyingPairs.map(\.confidence).reduce(0, +) / Float(qualifyingPairs.count)
        let groupConfidence = min(0.99, 0.55 * avgConf + 0.45 * minPairConf)
        let acousticSummary: Float? = acousticCount > 0 ? (sumAcousticSim / Float(acousticCount)) : nil
        let confidenceTier = groupConfidence >= 0.84 ? "high" : "likely"

        let sortedDigests = memberDigests.sorted { lhs, rhs in
            if lhs.input.personKey == recommendedDigest.input.personKey { return true }
            if rhs.input.personKey == recommendedDigest.input.personKey { return false }
            if lhs.meetingIDSet.count != rhs.meetingIDSet.count {
                return lhs.meetingIDSet.count > rhs.meetingIDSet.count
            }
            return lhs.input.personKey < rhs.input.personKey
        }

        let members = sortedDigests.map { d in
            let simToPrimary: Float? = {
                if d.index == recommendedDigest.index { return nil }
                if let pair = pairTable[pairHashKey(d.index, recommendedDigest.index)] {
                    if let ac = pair.acoustic { return ac.centroidSim }
                    if pair.bridgeSimilarity > 0 { return pair.bridgeSimilarity }
                }
                return nil
            }()
            let sortedAliases = d.allEmails.filter { $0 != d.input.email }.sorted()
            return SuggestedMember(
                personKey: d.input.personKey,
                displayName: d.effectiveName,
                email: d.input.email,
                hasVoiceprint: d.input.voiceprint != nil,
                speechSeconds: d.speechSeconds,
                meetingCount: d.meetingIDSet.count,
                isPrimaryRecommended: d.input.personKey == recommendedDigest.input.personKey,
                similarityToPrimary: simToPrimary,
                aliasEmails: sortedAliases,
                sampleCount: d.input.voiceprint?.sampleCount ?? d.evalSamples.count
            )
        }

        let pairwise = qualifyingPairs.map { pair in
            let leftDigest = digests[pair.leftIndex]
            let rightDigest = digests[pair.rightIndex]
            let sim: Float? = {
                if let ac = pair.acoustic { return ac.centroidSim }
                if pair.bridgeSimilarity > 0 { return pair.bridgeSimilarity }
                return nil
            }()
            let lowSim: Float? = {
                if let ac = pair.acoustic { return ac.lowerQuartileSim }
                if pair.bridgeSimilarity > 0 { return pair.bridgeSimilarity }
                return nil
            }()
            return PairwiseEvidence(
                leftKey: leftDigest.input.personKey,
                rightKey: rightDigest.input.personKey,
                acousticSimilarity: sim,
                centroidSimilarity: sim,
                lowerQuartileSimilarity: lowSim,
                asNormZScore: pair.acoustic != nil ? pair.zScore : nil,
                impostorMargin: pair.acoustic != nil ? pair.impostorMargin : nil,
                confidence: pair.confidence,
                ruleName: pair.ruleName,
                reasons: pair.reasons
            )
        }

        let groupID = sortedDigests.map(\.input.personKey).sorted().joined(separator: "|")
        return SuggestedMergeGroup(
            id: groupID,
            recommendedPrimaryKey: recommendedDigest.input.personKey,
            confidence: groupConfidence,
            confidenceTier: confidenceTier,
            acousticSimilarity: acousticSummary,
            reasons: Array(allReasons.prefix(3)),
            members: members,
            pairwise: pairwise
        )
    }

    static func choosePrimaryDigest(_ candidates: [ProfileDigest]) -> ProfileDigest {
        candidates.max { lhs, rhs in
            let lhsHasEmail = lhs.input.email != nil
            let rhsHasEmail = rhs.input.email != nil
            if lhsHasEmail != rhsHasEmail { return !lhsHasEmail }
            if lhs.hasExplicitHumanName != rhs.hasExplicitHumanName { return !lhs.hasExplicitHumanName }
            if lhs.meetingIDSet.count != rhs.meetingIDSet.count {
                return lhs.meetingIDSet.count < rhs.meetingIDSet.count
            }
            if lhs.speechSeconds != rhs.speechSeconds {
                return lhs.speechSeconds < rhs.speechSeconds
            }
            let lhsDate = lhs.input.lastMeetingDate ?? .distantPast
            let rhsDate = rhs.input.lastMeetingDate ?? .distantPast
            if lhsDate != rhsDate { return lhsDate < rhsDate }
            return lhs.input.personKey > rhs.input.personKey
        } ?? candidates[0]
    }
}
