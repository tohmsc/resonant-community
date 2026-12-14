import XCTest
@testable import Resonant

final class VoiceprintIdentityMatcherTests: XCTestCase {

    private func unitVector(primary: Int, secondary: Int = 1, secondaryWeight: Float = 0) -> [Float] {
        var v = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        v[primary] = 1.0
        if secondaryWeight != 0 {
            v[secondary] += secondaryWeight
        }
        if let normalized = MeetingVoiceprintVault.l2Normalize(v) {
            return normalized
        }
        v[0] = 1.0
        return v
    }

    private func makeVoiceprint(
        personKey: String,
        displayName: String,
        email: String?,
        embedding: [Float],
        speechSeconds: Double = 45,
        sampleCount: Int = 5,
        meetingIDs: [UUID] = []
    ) -> MeetingVoiceprintVault.SpeakerVoiceprint {
        let effectiveMeetings = meetingIDs.isEmpty ? [UUID()] : meetingIDs
        let perMeetingSpeech = speechSeconds / Double(effectiveMeetings.count)
        let contributions = effectiveMeetings.map { mid in
            MeetingVoiceprintVault.MeetingContribution(
                meetingID: mid,
                embedding: embedding,
                speechSeconds: perMeetingSpeech,
                recordedAt: Date(),
                sourcePersonKey: personKey,
                sourceDisplayName: displayName,
                sourceEmail: email
            )
        }
        return MeetingVoiceprintVault.SpeakerVoiceprint(
            personKey: personKey,
            displayName: displayName,
            email: email,
            centroid: embedding,
            exemplars: Array(repeating: embedding, count: max(1, min(5, sampleCount))),
            totalSpeechSeconds: speechSeconds,
            sampleCount: sampleCount,
            lastUpdatedAt: Date(),
            contributions: contributions
        )
    }

    private func distractorProfiles(startDim: Int, count: Int) -> [VoiceprintIdentityMatcher.ProfileInput] {
        (0..<count).map { offset in
            let dim = startDim + offset
            let key = "distractor\(offset)@cohort\(offset).org"
            let vec = unitVector(primary: dim)
            return VoiceprintIdentityMatcher.ProfileInput(
                personKey: key,
                displayName: "Distractor \(offset)",
                email: key,
                voiceprint: makeVoiceprint(personKey: key, displayName: "Distractor \(offset)", email: key, embedding: vec, speechSeconds: 40, sampleCount: 4),
                meetingIDs: [UUID()],
                totalMeetingDurationSeconds: 1800
            )
        }
    }

    func testThreeWayMultiEmailClusterFormsSingleGroupWithCohortExclusion() {
        let m1 = UUID(), m2 = UUID(), m3 = UUID()
        let vBase = unitVector(primary: 0, secondary: 1, secondaryWeight: 0.10)
        let vSecond = unitVector(primary: 0, secondary: 2, secondaryWeight: 0.14)
        let vThird = unitVector(primary: 0, secondary: 3, secondaryWeight: 0.18)

        let p1 = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "alex@acme.com",
            displayName: "Alex Chen",
            email: "alex@acme.com",
            voiceprint: makeVoiceprint(personKey: "alex@acme.com", displayName: "Alex Chen", email: "alex@acme.com", embedding: vBase, speechSeconds: 120, sampleCount: 6, meetingIDs: [m1]),
            meetingIDs: [m1],
            totalMeetingDurationSeconds: 1800
        )
        let p2 = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "alex@newco.com",
            displayName: "Alex C.",
            email: "alex@newco.com",
            voiceprint: makeVoiceprint(personKey: "alex@newco.com", displayName: "Alex C.", email: "alex@newco.com", embedding: vSecond, speechSeconds: 60, sampleCount: 3, meetingIDs: [m2]),
            meetingIDs: [m2],
            totalMeetingDurationSeconds: 1500
        )
        let p3 = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "alex.chen@gmail.com",
            displayName: "Alex Chen",
            email: "alex.chen@gmail.com",
            voiceprint: makeVoiceprint(personKey: "alex.chen@gmail.com", displayName: "Alex Chen", email: "alex.chen@gmail.com", embedding: vThird, speechSeconds: 40, sampleCount: 2, meetingIDs: [m3]),
            meetingIDs: [m3],
            totalMeetingDurationSeconds: 1200
        )

        let groups = VoiceprintIdentityMatcher.findSuggestions(
            profiles: [p1, p2, p3] + distractorProfiles(startDim: 20, count: 6)
        )

        XCTAssertEqual(groups.count, 1)
        let group = groups[0]
        XCTAssertEqual(group.recommendedPrimaryKey, "alex@acme.com")
        XCTAssertEqual(Set(group.members.map(\.personKey)), ["alex@acme.com", "alex@newco.com", "alex.chen@gmail.com"])
        XCTAssertEqual(group.pairwise.count, 3)
        XCTAssertNotNil(group.acousticSimilarity)

        let primaryMember = group.members.first { $0.personKey == "alex@acme.com" }
        let secondaryMember = group.members.first { $0.personKey == "alex@newco.com" }
        XCTAssertEqual(primaryMember?.isPrimaryRecommended, true)
        XCTAssertNil(primaryMember?.similarityToPrimary)
        XCTAssertEqual(primaryMember?.sampleCount, 6)
        XCTAssertNotNil(secondaryMember?.similarityToPrimary)
        XCTAssertGreaterThan(secondaryMember?.similarityToPrimary ?? 0, 0.90)
    }

    func testLexicalMatcherGmailAliasesDiacriticsNicknamesAndGenericLocals() {
        XCTAssertEqual(
            VoiceprintLexicalMatcher.classifyLexicalRelation(
                displayNameA: "alex.chen+work@gmail.com",
                emailA: "alex.chen+work@gmail.com",
                displayNameB: "alexchen@googlemail.com",
                emailB: "alexchen@googlemail.com"
            ),
            .exactEmailAlias
        )

        XCTAssertEqual(
            VoiceprintLexicalMatcher.classifyLexicalRelation(
                displayNameA: "José Martínez",
                emailA: "jose@alpha.com",
                displayNameB: "Jose Martinez",
                emailB: "j.martinez@beta.com"
            ),
            .exactFullName
        )

        XCTAssertEqual(
            VoiceprintLexicalMatcher.classifyLexicalRelation(
                displayNameA: "Bob Smith",
                emailA: "bob@one.com",
                displayNameB: "Robert Smith",
                emailB: "robert@two.com"
            ),
            .nicknameFullName
        )

        XCTAssertEqual(
            VoiceprintLexicalMatcher.classifyLexicalRelation(
                displayNameA: "team@alpha.com",
                emailA: "team@alpha.com",
                displayNameB: "team@beta.com",
                emailB: "team@beta.com"
            ),
            .neutral,
            "Generic shared local parts like team@ must not match across companies"
        )

        XCTAssertEqual(
            VoiceprintLexicalMatcher.classifyLexicalRelation(
                displayNameA: "Sara Kim",
                emailA: "sara@speedinvest.com",
                displayNameB: "Sara Lindqvist",
                emailB: "sara@linear.app"
            ),
            .partialNameOrHandle
        )

        XCTAssertEqual(
            VoiceprintLexicalMatcher.classifyLexicalRelation(
                displayNameA: "Sara Kim",
                emailA: "sara@speedinvest.com",
                displayNameB: "Paula Chen",
                emailB: "paula@stripe.com"
            ),
            .conflictingFullNames
        )
    }

    func testSameMeetingCoSpeakerAndDoNotMergePrefixVetoesBlockIdenticalVoices() {
        let sharedMeeting = UUID()
        let sharedVec = unitVector(primary: 4)

        let pA = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "sara@speedinvest.com",
            displayName: "Sara Kim",
            email: "sara@speedinvest.com",
            voiceprint: makeVoiceprint(personKey: "sara@speedinvest.com", displayName: "Sara Kim", email: "sara@speedinvest.com", embedding: sharedVec, meetingIDs: [sharedMeeting]),
            meetingIDs: [sharedMeeting],
            totalMeetingDurationSeconds: 1800
        )
        let pB = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "sara@linear.app",
            displayName: "Sara Lindqvist",
            email: "sara@linear.app",
            voiceprint: makeVoiceprint(personKey: "sara@linear.app", displayName: "Sara Lindqvist", email: "sara@linear.app", embedding: sharedVec, meetingIDs: [sharedMeeting]),
            meetingIDs: [sharedMeeting],
            totalMeetingDurationSeconds: 1800
        )
        let meetingCtx = VoiceprintIdentityMatcher.MeetingContext(
            meetingID: sharedMeeting,
            attendeeKeys: ["sara@speedinvest.com", "sara@linear.app"]
        )

        let coSpeakerResult = VoiceprintIdentityMatcher.findSuggestions(
            profiles: [pA, pB] + distractorProfiles(startDim: 30, count: 4),
            meetings: [meetingCtx]
        )
        XCTAssertTrue(coSpeakerResult.isEmpty, "Co-speakers in the same meeting must never be suggested for merge")

        let m1 = UUID(), m2 = UUID()
        let pSepA = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "dana@one.com",
            displayName: "Dana Park",
            email: "dana@one.com",
            voiceprint: makeVoiceprint(personKey: "dana@one.com", displayName: "Dana Park", email: "dana@one.com", embedding: unitVector(primary: 7), meetingIDs: [m1]),
            meetingIDs: [m1]
        )
        let pSepB = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "dana@two.com",
            displayName: "Dana Park",
            email: "dana@two.com",
            voiceprint: makeVoiceprint(personKey: "dana@two.com", displayName: "Dana Park", email: "dana@two.com", embedding: unitVector(primary: 7), meetingIDs: [m2]),
            meetingIDs: [m2]
        )

        let forbiddenVariants: Set<String> = ["person:email:dana@one.com|email:dana@two.com"]
        let blockedResult = VoiceprintIdentityMatcher.findSuggestions(
            profiles: [pSepA, pSepB] + distractorProfiles(startDim: 40, count: 4),
            doNotMergePairs: forbiddenVariants
        )
        XCTAssertTrue(blockedResult.isEmpty, "Normalized doNotMerge pair must block suggestion")
    }

    func testContactsCardHandlesNilAcousticsAndVetoesAcousticContradiction() {
        let m1 = UUID(), m2 = UUID()
        let noVoiceA = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "taylor@work.com",
            displayName: "Taylor Reed",
            email: "taylor@work.com",
            meetingIDs: [m1]
        )
        let noVoiceB = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "taylor.reed@gmail.com",
            displayName: "Taylor Reed",
            email: "taylor.reed@gmail.com",
            meetingIDs: [m2]
        )
        let card = [VoiceprintIdentityMatcher.ContactEmailGroup(
            displayName: "Taylor Reed",
            emails: ["taylor@work.com", "taylor.reed@gmail.com"]
        )]

        let contactOnlyGroups = VoiceprintIdentityMatcher.findSuggestions(
            profiles: [noVoiceA, noVoiceB],
            contactGroups: card
        )
        XCTAssertEqual(contactOnlyGroups.count, 1)
        XCTAssertNil(contactOnlyGroups[0].acousticSimilarity, "Contact-only match must report nil acousticSimilarity")
        XCTAssertNil(contactOnlyGroups[0].members.first?.similarityToPrimary)

        let contradictedA = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "taylor@work.com",
            displayName: "Taylor Reed",
            email: "taylor@work.com",
            voiceprint: makeVoiceprint(personKey: "taylor@work.com", displayName: "Taylor Reed", email: "taylor@work.com", embedding: unitVector(primary: 10), meetingIDs: [m1]),
            meetingIDs: [m1]
        )
        let contradictedB = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "taylor.reed@gmail.com",
            displayName: "Taylor Reed",
            email: "taylor.reed@gmail.com",
            voiceprint: makeVoiceprint(personKey: "taylor.reed@gmail.com", displayName: "Taylor Reed", email: "taylor.reed@gmail.com", embedding: unitVector(primary: 11), meetingIDs: [m2]),
            meetingIDs: [m2]
        )

        let contradicted = VoiceprintIdentityMatcher.findSuggestions(
            profiles: [contradictedA, contradictedB] + distractorProfiles(startDim: 50, count: 4),
            contactGroups: card
        )
        XCTAssertTrue(contradicted.isEmpty, "Orthogonal voiceprints (< 0.58) must veto same-Contacts-card merge")
    }

    func testCompleteLinkagePreventsChainingAndBoundsClusterSize() {
        let baseVec = unitVector(primary: 5, secondary: 6, secondaryWeight: 0.0)
        // A and C share low cosine similarity (< threshold), while B sits close to both.
        var vecA = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        vecA[5] = 0.80
        vecA[6] = 0.60
        var vecB = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        vecB[5] = 1.0
        var vecC = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        vecC[5] = 0.80
        vecC[6] = -0.60

        let mA = UUID(), mB = UUID(), mC = UUID()
        let pA = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "chris@alpha.com",
            displayName: "Chris Lee",
            email: "chris@alpha.com",
            voiceprint: makeVoiceprint(personKey: "chris@alpha.com", displayName: "Chris Lee", email: "chris@alpha.com", embedding: vecA, meetingIDs: [mA]),
            meetingIDs: [mA]
        )
        let pB = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "chris@beta.com",
            displayName: "Chris Lee",
            email: "chris@beta.com",
            voiceprint: makeVoiceprint(personKey: "chris@beta.com", displayName: "Chris Lee", email: "chris@beta.com", embedding: vecB, meetingIDs: [mB]),
            meetingIDs: [mB]
        )
        let pC = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "chris@gamma.com",
            displayName: "Chris Lee",
            email: "chris@gamma.com",
            voiceprint: makeVoiceprint(personKey: "chris@gamma.com", displayName: "Chris Lee", email: "chris@gamma.com", embedding: vecC, meetingIDs: [mC]),
            meetingIDs: [mC]
        )

        let antiChainGroups = VoiceprintIdentityMatcher.findSuggestions(
            profiles: [pA, pB, pC] + distractorProfiles(startDim: 70, count: 6)
        )
        for g in antiChainGroups {
            XCTAssertLessThanOrEqual(g.members.count, 2, "Complete linkage must prevent chaining A~B~C when A!~C")
        }

        // Verify maxClusterSize cap (6).
        let sameIdentityProfiles: [VoiceprintIdentityMatcher.ProfileInput] = (0..<8).map { idx in
            let mid = UUID()
            let email = "morgan@co\(idx).com"
            return VoiceprintIdentityMatcher.ProfileInput(
                personKey: email,
                displayName: "Morgan Shaw",
                email: email,
                voiceprint: makeVoiceprint(personKey: email, displayName: "Morgan Shaw", email: email, embedding: baseVec, speechSeconds: Double(60 - idx), sampleCount: 8 - idx, meetingIDs: [mid]),
                meetingIDs: [mid]
            )
        }
        let cappedGroups = VoiceprintIdentityMatcher.findSuggestions(
            profiles: sameIdentityProfiles + distractorProfiles(startDim: 90, count: 6)
        )
        XCTAssertTrue(cappedGroups.allSatisfy { $0.members.count <= VoiceprintIdentityMatcher.maxClusterSize })
    }

    func testShortSpeechExcludedAndUnenrolledMeetingClusterBridgesIntoSuggestion() {
        let enrolledID = UUID()
        let bridgeMeetingID = UUID()
        let shortID = UUID()
        let targetVec = unitVector(primary: 12)

        let enrolled = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "jordan@acme.com",
            displayName: "Jordan Blake",
            email: "jordan@acme.com",
            voiceprint: makeVoiceprint(personKey: "jordan@acme.com", displayName: "Jordan Blake", email: "jordan@acme.com", embedding: targetVec, speechSeconds: 90, sampleCount: 6, meetingIDs: [enrolledID]),
            meetingIDs: [enrolledID]
        )
        let tooShort = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "short@other.com",
            displayName: "Jordan Blake",
            email: "short@other.com",
            voiceprint: makeVoiceprint(personKey: "short@other.com", displayName: "Jordan Blake", email: "short@other.com", embedding: targetVec, speechSeconds: 3.0, sampleCount: 1, meetingIDs: [shortID]),
            meetingIDs: [shortID]
        )
        let unenrolledBridge = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "jordan.blake@gmail.com",
            displayName: "Jordan Blake",
            email: "jordan.blake@gmail.com",
            meetingIDs: [bridgeMeetingID]
        )
        let bridgeContext = VoiceprintIdentityMatcher.MeetingContext(
            meetingID: bridgeMeetingID,
            attendeeKeys: ["jordan.blake@gmail.com"],
            attendeeNamesByKey: ["jordan.blake@gmail.com": "Jordan Blake"],
            clusters: [
                MeetingVoiceprintVault.MeetingClusterEmbedding(
                    storageKey: "participant:SPEAKER_0",
                    embedding: targetVec,
                    cleanSpeechSeconds: 24.0
                )
            ]
        )

        let bridged = VoiceprintIdentityMatcher.findSuggestions(
            profiles: [enrolled, tooShort, unenrolledBridge] + distractorProfiles(startDim: 110, count: 5),
            meetings: [bridgeContext]
        )

        XCTAssertEqual(bridged.count, 1)
        let memberKeys = Set(bridged[0].members.map(\.personKey))
        XCTAssertEqual(memberKeys, ["jordan@acme.com", "jordan.blake@gmail.com"])
        XCTAssertFalse(memberKeys.contains("short@other.com"))
    }

    func testContactsCardChainingRejectedWithoutCrossPairSupport() {
        // A and B share card 1, B and C share card 2, while A and C share neither card, voice, nor lexical link.
        let pA = VoiceprintIdentityMatcher.ProfileInput(personKey: "a@one.com", displayName: "Sam Alpha", email: "a@one.com", meetingIDs: [UUID()])
        let pB = VoiceprintIdentityMatcher.ProfileInput(personKey: "b@two.com", displayName: "Sam Beta", email: "b@two.com", meetingIDs: [UUID()])
        let pC = VoiceprintIdentityMatcher.ProfileInput(personKey: "c@three.com", displayName: "Jordan Gamma", email: "c@three.com", meetingIDs: [UUID()])
        let groups = VoiceprintIdentityMatcher.findSuggestions(
            profiles: [pA, pB, pC],
            contactGroups: [
                VoiceprintIdentityMatcher.ContactEmailGroup(emails: ["a@one.com", "b@two.com"]),
                VoiceprintIdentityMatcher.ContactEmailGroup(emails: ["b@two.com", "c@three.com"]),
            ]
        )
        XCTAssertTrue(groups.allSatisfy { $0.members.count <= 2 }, "Contacts cards must never chain across an unsupported A-C pair")
    }

    func testKnownDifferentTwinRemainsInCohortAndContactsPairUsesNilAcoustics() {
        // Index 0 decoy tests sparse pairHashKey lo >= 1 handling for indices 1 & 2.
        let decoy = VoiceprintIdentityMatcher.ProfileInput(personKey: "decoy@z.org", displayName: "Decoy Z", email: "decoy@z.org", meetingIDs: [UUID()])
        let c1 = VoiceprintIdentityMatcher.ProfileInput(personKey: "casey@work.com", displayName: "Casey Reid", email: "casey@work.com", meetingIDs: [UUID()])
        let c2 = VoiceprintIdentityMatcher.ProfileInput(personKey: "casey@home.org", displayName: "Casey Reid", email: "casey@home.org", meetingIDs: [UUID()])
        let contactsGroups = VoiceprintIdentityMatcher.findSuggestions(
            profiles: [decoy, c1, c2],
            contactGroups: [VoiceprintIdentityMatcher.ContactEmailGroup(emails: ["casey@work.com", "casey@home.org"])]
        )
        XCTAssertEqual(contactsGroups.count, 1)
        XCTAssertNil(contactsGroups[0].acousticSimilarity)
        XCTAssertEqual(contactsGroups[0].pairwise.count, 1)
        XCTAssertNil(contactsGroups[0].pairwise[0].acousticSimilarity)
        XCTAssertNil(contactsGroups[0].pairwise[0].lowerQuartileSimilarity)
        XCTAssertNil(contactsGroups[0].pairwise[0].asNormZScore)
        XCTAssertNil(contactsGroups[0].pairwise[0].impostorMargin)

        // Known-different speaker sharing a meeting must remain in the AS-Norm impostor cohort.
        let twinVec = unitVector(primary: 50, secondary: 51, secondaryWeight: 0.05)
        let mShared = UUID()
        let alexA = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "alex@a.com",
            displayName: "Alex Mercer",
            email: "alex@a.com",
            voiceprint: makeVoiceprint(personKey: "alex@a.com", displayName: "Alex Mercer", email: "alex@a.com", embedding: twinVec, speechSeconds: 60, sampleCount: 5, meetingIDs: [mShared]),
            meetingIDs: [mShared]
        )
        let alexB = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "alex@b.com",
            displayName: "Alex Mercer",
            email: "alex@b.com",
            voiceprint: makeVoiceprint(personKey: "alex@b.com", displayName: "Alex Mercer", email: "alex@b.com", embedding: twinVec, speechSeconds: 60, sampleCount: 5, meetingIDs: [UUID()]),
            meetingIDs: [UUID()]
        )
        let knownDifferentTwin = VoiceprintIdentityMatcher.ProfileInput(
            personKey: "riley@other.com",
            displayName: "Riley Twin",
            email: "riley@other.com",
            voiceprint: makeVoiceprint(personKey: "riley@other.com", displayName: "Riley Twin", email: "riley@other.com", embedding: twinVec, speechSeconds: 60, sampleCount: 5, meetingIDs: [mShared]),
            meetingIDs: [mShared]
        )
        let poisoned = VoiceprintIdentityMatcher.findSuggestions(
            profiles: [alexA, alexB, knownDifferentTwin] + distractorProfiles(startDim: 150, count: 6)
        )
        XCTAssertTrue(poisoned.isEmpty, "Co-speaking twin in cohort must keep margin ~0 and block suggestion")
    }

    @MainActor
    func testSuggestionServiceGrantWithFailedEnumerationClearsPreGrantCache() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("SuggestionGrantCacheTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let vault = MeetingVoiceprintVault(rootURL: tempRoot)
        let targetVec = unitVector(primary: 80)
        for idx in 0..<3 {
            XCTAssertTrue(try vault.enrollOrUpdate(
                displayName: "Alex Mercer",
                email: "alex@a.com",
                embedding: targetVec,
                speechSeconds: 20,
                sourceMeetingID: UUID()
            ))
            XCTAssertTrue(try vault.enrollOrUpdate(
                displayName: "Alex Mercer",
                email: "alex@b.com",
                embedding: targetVec,
                speechSeconds: 20,
                sourceMeetingID: UUID()
            ))
            let distractorVec = unitVector(primary: 120 + idx)
            XCTAssertTrue(try vault.enrollOrUpdate(
                displayName: "Distractor \(idx)",
                email: "dist\(idx)@other.org",
                embedding: distractorVec,
                speechSeconds: 60,
                sourceMeetingID: UUID()
            ))
        }
        for idx in 3..<6 {
            XCTAssertTrue(try vault.enrollOrUpdate(
                displayName: "Distractor \(idx)",
                email: "dist\(idx)@other.org",
                embedding: unitVector(primary: 120 + idx),
                speechSeconds: 60,
                sourceMeetingID: UUID()
            ))
        }

        final class AuthBox: @unchecked Sendable {
            private let lock = NSLock()
            private var authorized = false
            func get() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return authorized
            }
            func set(_ next: Bool) {
                lock.lock()
                defer { lock.unlock() }
                authorized = next
            }
        }

        let authBox = AuthBox()
        let service = VoiceprintSuggestionService(
            vault: vault,
            contactsAuthorizationProvider: { authBox.get() },
            contactsGroupLoader: { .failed }
        )
        let orgStore = OrganizationStore(fileURL: nil)

        // 1. Seed acoustic suggestion cache while Contacts access is denied.
        let deniedOverview = await service.computeOverview(
            meetings: [],
            directoryPeople: [],
            orgStore: orgStore,
            doNotMergePairs: [],
            selfEmails: [],
            vault: vault
        )
        XCTAssertFalse(deniedOverview.contactsAuthorized)
        XCTAssertEqual(deniedOverview.suggestions.count, 1)
        XCTAssertFalse(service.cachedSuggestionsByPersonKey().isEmpty)

        // 2. Grant Contacts access before any activation observer runs, while enumeration fails twice.
        authBox.set(true)
        let grantedFailedOverview = await service.computeOverview(
            meetings: [],
            directoryPeople: [],
            orgStore: orgStore,
            doNotMergePairs: [],
            selfEmails: [],
            vault: vault
        )
        XCTAssertTrue(grantedFailedOverview.contactsAuthorized)
        XCTAssertTrue(grantedFailedOverview.suggestions.isEmpty)
        XCTAssertTrue(service.cachedSuggestionsByPersonKey().isEmpty)
    }

    @MainActor
    func testSuggestionOverviewPreservesExplicitAliasesWhenNameOnlyProfileBorrowsEmail() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceprint-settings-alias-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        struct SeedPayload: Encodable {
            let version = 1
            let voiceprints: [String: MeetingVoiceprintVault.SpeakerVoiceprint]
        }
        let vec = unitVector(primary: 95)
        let borrowedVP = MeetingVoiceprintVault.SpeakerVoiceprint(
            personKey: "alex chen",
            displayName: "Alex Chen",
            email: "alex@acme.com",
            centroid: vec,
            exemplars: [vec],
            totalSpeechSeconds: 40,
            sampleCount: 2,
            lastUpdatedAt: Date(),
            contributions: nil,
            aliasKeys: ["alex@acme.com"],
            aliasEmails: ["alex@acme.com"]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(SeedPayload(voiceprints: ["alex chen": borrowedVP]))
        try data.write(to: tempDir.appendingPathComponent("speaker-voiceprints.json"))

        let vault = MeetingVoiceprintVault(rootURL: tempDir)
        let service = VoiceprintSuggestionService(
            vault: vault,
            contactsAuthorizationProvider: { true },
            contactsGroupLoader: { .loaded([]) }
        )
        let orgStore = OrganizationStore(fileURL: nil)

        let overview = await service.computeOverview(
            meetings: [],
            directoryPeople: [],
            orgStore: orgStore,
            doNotMergePairs: [],
            selfEmails: [],
            vault: vault
        )

        let dto = try XCTUnwrap(overview.voiceprints.first)
        XCTAssertEqual(dto.personKey, "alex chen")
        XCTAssertTrue(dto.aliasEmails.contains("alex@acme.com"))
        XCTAssertTrue(dto.aliasKeys.contains("alex@acme.com"))
    }
}
