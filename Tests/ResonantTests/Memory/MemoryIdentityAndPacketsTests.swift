import Foundation
import SQLite3
import XCTest
@testable import Resonant

final class MemoryIdentityAndPacketsTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantMemorySlice1B-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    // MARK: - 1. Email-First Normalization, Conservative Merging & key_origin Preservation

    func testEmailFirstNormalizationConservativeMergingAndKeyOriginPreservation() async throws {
        let paths = makeIsolatedPaths(name: "EmailFirst")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let meeting1ID = UUID()
        let meeting2ID = UUID()
        let dict1ID = UUID()
        let dict2ID = UUID()

        // Meeting 1 has ALEX@ACME.COM ("Alex Chen") -> email origin
        let snap1 = MemorySourceSnapshot.MeetingSnapshot(
            id: meeting1ID,
            displayTitle: "Acme Platform Kickoff",
            startedAt: now.addingTimeInterval(-7200),
            endedAt: now.addingTimeInterval(-3600),
            detectedApp: "Zoom",
            organizerName: "ALEX@ACME.COM",
            attendeeNames: ["Alex Chen"],
            attendeeEmails: ["ALEX@ACME.COM"],
            speakerAliases: [:],
            userNotes: "Kickoff notes for Acme.",
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:05)\nWelcome to the Acme Platform kickoff.",
            sourceUpdatedAt: now.addingTimeInterval(-3600)
        )
        // Meeting 2 has calendar name-only "Alex Chen" (no email) -> calendar_name origin
        let snap2 = MemorySourceSnapshot.MeetingSnapshot(
            id: meeting2ID,
            displayTitle: "Design Sync",
            startedAt: now.addingTimeInterval(-1800),
            endedAt: now.addingTimeInterval(-900),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: ["Alex Chen"],
            attendeeEmails: [],
            speakerAliases: ["participant:SPEAKER_0": "Alex Chen"],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Alex Chen** (00:00:10)\nLet us finalize the onboarding flow.",
            sourceUpdatedAt: now.addingTimeInterval(-900)
        )
        // Dictation 1 to Slack full name "Alex Chen" -> slack_recipient origin (unambiguously matches unique full name)
        let dict1 = MemorySourceSnapshot.DictationSnapshot(
            id: dict1ID,
            text: "Following up on the onboarding flow doc.",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            slackRecipient: "Alex Chen",
            date: now.addingTimeInterval(-600)
        )
        // Dictation 2 to first-name-only "@Alex" -> MUST NOT be promoted to email-grade identity!
        let dict2 = MemorySourceSnapshot.DictationSnapshot(
            id: dict2ID,
            text: "Quick coffee ping for Alex.",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            slackRecipient: "@Alex",
            date: now.addingTimeInterval(-300)
        )

        let snapshots: [MemorySourceSnapshot] = [
            .meeting(snap1),
            .meeting(snap2),
            .dictation(dict1),
            .dictation(dict2),
        ]
        _ = try await store.upsertSourcesBatch(snapshots.map { $0.buildIndexedPayload() })
        try await store.markReconciled(at: now)

        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: snapshots)
        // Use limit: 1 so verified evidence leaves headroom within the strict 2,000-byte proven
        // token budget to inspect all 4 preserved key_origin aliases + related_ambiguous_mentions.
        let brief = await query.getPersonBrief(query: "alex@acme.com", limit: 1, citationResolver: resolver)

        XCTAssertEqual(brief.status, .ready)
        XCTAssertEqual(brief.resolutionStatus, .resolved)
        let person = try XCTUnwrap(brief.person)
        XCTAssertEqual(person.entityID, "person:email:alex@acme.com")
        XCTAssertEqual(person.email, "alex@acme.com")
        XCTAssertEqual(person.domain, "acme.com")
        XCTAssertEqual(person.displayName, "Alex Chen")
        XCTAssertEqual(person.sourceCount, 3, "Meeting 1, Meeting 2, and Dictation 1 should attach; first-name-only @Alex must stay separate")

        // Verify exact key_origin preservation: calendar_name, slack_recipient, extracted_name MUST NOT be rewritten to email!
        let origins = Set(person.aliases.map(\.keyOrigin))
        XCTAssertTrue(origins.contains(MemoryKeyOrigin.email), "Got origins: \(origins)")
        XCTAssertTrue(origins.contains(MemoryKeyOrigin.calendarName), "Got origins: \(origins)")
        XCTAssertTrue(origins.contains(MemoryKeyOrigin.slackRecipient), "Got origins: \(origins)")
        XCTAssertTrue(origins.contains(MemoryKeyOrigin.extractedName), "Got origins: \(origins)")

        // First-name-only "@Alex" stayed unmerged as person:name:alex and is surfaced in related_ambiguous_mentions.
        XCTAssertTrue(
            brief.relatedAmbiguousMentions.contains(where: { $0.entityID == "person:name:alex" }),
            "Expected unmerged person:name:alex in relatedAmbiguousMentions: \(brief.relatedAmbiguousMentions)"
        )

        // Verify schema indexes exist in memory.sqlite.
        let roDB = try MemorySQLiteDatabase(url: paths.databaseURL, mode: .readOnly, paths: paths)
        let indexNames = try roDB.query(
            "SELECT name FROM sqlite_master WHERE type = 'index';"
        ) { stmt in
            MemorySQLiteDatabase.columnText(stmt, 0) ?? ""
        }
        roDB.close()
        XCTAssertTrue(indexNames.contains("idx_resolved_entities_kind_canonical"))
        XCTAssertTrue(indexNames.contains("idx_resolved_aliases_normalized"))
        XCTAssertTrue(indexNames.contains("idx_claim_observations_owner_entity"))

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 2. Self & Unknown Entity Isolation

    func testSelfAndUnknownEntityIsolation() async throws {
        let paths = makeIsolatedPaths(name: "SelfUnknown")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let meetingID = UUID()
        let myAction = MeetingActionItem(id: UUID(), text: "Ship release notes", owner: "me", dueDate: "2026-01-01", isCompleted: false)
        let unknownAction = MeetingActionItem(id: UUID(), text: "Investigate staging alert", owner: "Unknown", dueDate: nil, isCompleted: false)
        let otherAction = MeetingActionItem(id: UUID(), text: "Audit billing webhooks", owner: "dana@acme.com", dueDate: nil, isCompleted: false)

        let snap = MemorySourceSnapshot.MeetingSnapshot(
            id: meetingID,
            displayTitle: "Release Triage",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: ["Dana Park"],
            attendeeEmails: ["dana@acme.com"],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [myAction, unknownAction, otherAction],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:05)\nI will ship the release notes.\n\n**Them** (00:00:15)\nSomeone should check staging.",
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )

        let sourceSnap = MemorySourceSnapshot.meeting(snap)
        _ = try await store.upsertSource(sourceSnap.buildIndexedPayload())
        try await store.markReconciled(at: now)

        // Attempt to merge external person into self or unknown via overrides -> MUST be ignored!
        try await store.addMergeOverride(aliasKey: "email:dana@acme.com", canonicalKey: "person:self", now: now)
        try await store.addMergeOverride(aliasKey: "email:dana@acme.com", canonicalKey: "person:unknown", now: now)

        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: [sourceSnap])
        let selfBrief = await query.getPersonBrief(query: "self", citationResolver: resolver)
        let unknownBrief = await query.getPersonBrief(query: "unknown", citationResolver: resolver)
        let danaBrief = await query.getPersonBrief(query: "dana@acme.com", citationResolver: resolver)

        XCTAssertEqual(selfBrief.resolutionStatus, .resolved)
        XCTAssertEqual(selfBrief.person?.entityID, MemoryCanonicalEntityID.selfPerson)
        XCTAssertEqual(selfBrief.commitments.map(\.text), ["Ship release notes"])

        XCTAssertEqual(unknownBrief.resolutionStatus, .resolved)
        XCTAssertEqual(unknownBrief.person?.entityID, MemoryCanonicalEntityID.unknownPerson)
        XCTAssertEqual(unknownBrief.commitments.map(\.text), ["Investigate staging alert"])

        XCTAssertEqual(danaBrief.resolutionStatus, .resolved)
        XCTAssertEqual(danaBrief.person?.entityID, "person:email:dana@acme.com")
        XCTAssertEqual(danaBrief.commitments.map(\.text), ["Audit billing webhooks"])

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 3. Homonym Non-Merge & Ambiguous Output

    func testHomonymNonMergeAndAmbiguousPersonBriefOutput() async throws {
        let paths = makeIsolatedPaths(name: "Homonyms")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let acmeMeeting = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Acme Security Review",
            startedAt: now.addingTimeInterval(-7200),
            endedAt: now.addingTimeInterval(-6000),
            detectedApp: "Zoom",
            organizerName: "Alex Chen",
            attendeeNames: ["Alex Chen"],
            attendeeEmails: ["alex@acme.com"],
            speakerAliases: ["participant:SPEAKER_0": "Alex Chen"],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(id: UUID(), text: "Send Acme Q4 security review", owner: "Alex Chen", dueDate: nil, isCompleted: false)
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Alex Chen** (00:01:00)\nAcme security milestone is ready for signoff.",
            sourceUpdatedAt: now.addingTimeInterval(-6000)
        )

        let betaMeeting = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Beta SDK Migration",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-2400),
            detectedApp: "Google Meet",
            organizerName: "Alex Rivera",
            attendeeNames: ["Alex Rivera"],
            attendeeEmails: ["alex@beta.io"],
            speakerAliases: ["participant:SPEAKER_0": "Alex Rivera"],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(id: UUID(), text: "Deliver Beta SDK migration guide", owner: "Alex Rivera", dueDate: nil, isCompleted: false)
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Alex Rivera** (00:02:00)\nBeta SDK contract and migration guide are finalized.",
            sourceUpdatedAt: now.addingTimeInterval(-2400)
        )

        let ambiguousSlack = MemorySourceSnapshot.DictationSnapshot(
            id: UUID(),
            text: "Hey Alex, let us grab lunch tomorrow.",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            slackRecipient: "Alex",
            date: now.addingTimeInterval(-600)
        )

        let snapshots: [MemorySourceSnapshot] = [
            .meeting(acmeMeeting),
            .meeting(betaMeeting),
            .dictation(ambiguousSlack),
        ]
        _ = try await store.upsertSourcesBatch(snapshots.map { $0.buildIndexedPayload() })
        try await store.markReconciled(at: now)

        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: snapshots)

        // Querying "Alex" MUST return ambiguous with both email candidates + unmerged name:alex, and ZERO mixed commitments/excerpts!
        let ambiguousBrief = await query.getPersonBrief(query: "Alex", citationResolver: resolver)
        XCTAssertEqual(ambiguousBrief.status, .ready)
        XCTAssertEqual(ambiguousBrief.resolutionStatus, .ambiguous)
        XCTAssertNil(ambiguousBrief.person)
        XCTAssertTrue(ambiguousBrief.commitments.isEmpty, "Ambiguous brief MUST NOT mix commitments")
        XCTAssertTrue(ambiguousBrief.excerpts.isEmpty, "Ambiguous brief MUST NOT mix excerpts")
        let candidateIDs = Set(ambiguousBrief.ambiguityCandidates.map(\.entityID))
        XCTAssertTrue(candidateIDs.contains("person:email:alex@acme.com"))
        XCTAssertTrue(candidateIDs.contains("person:email:alex@beta.io"))
        XCTAssertTrue(candidateIDs.contains("person:name:alex"))

        // Disambiguate by exact entity_id -> returns ONLY Acme Alex's dossier
        let acmeBrief = await query.getPersonBrief(query: "Alex", entityId: "person:email:alex@acme.com", citationResolver: resolver)
        XCTAssertEqual(acmeBrief.resolutionStatus, .resolved)
        XCTAssertEqual(acmeBrief.person?.email, "alex@acme.com")
        XCTAssertEqual(acmeBrief.commitments.map(\.text), ["Send Acme Q4 security review"])
        XCTAssertTrue(acmeBrief.excerpts.allSatisfy { !$0.quote.contains("Beta SDK") })
        XCTAssertTrue(acmeBrief.excerpts.contains { $0.quote.contains("Acme security milestone") })

        // Disambiguate by email -> returns ONLY Beta Alex's dossier
        let betaBrief = await query.getPersonBrief(query: "alex@beta.io", citationResolver: resolver)
        XCTAssertEqual(betaBrief.resolutionStatus, .resolved)
        XCTAssertEqual(betaBrief.person?.email, "alex@beta.io")
        XCTAssertEqual(betaBrief.commitments.map(\.text), ["Deliver Beta SDK migration guide"])
        XCTAssertTrue(betaBrief.excerpts.allSatisfy { !$0.quote.contains("Acme security") })
        XCTAssertTrue(betaBrief.excerpts.contains { $0.quote.contains("Beta SDK contract") })

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 4. Durable Merge & Do-Not-Merge Overrides, Precedence, Rebuild & Clear

    func testDurableMergeAndDoNotMergeOverridesPrecedenceRebuildAndWorkspaceWipe() async throws {
        let paths = makeIsolatedPaths(name: "Overrides")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let emailMeeting = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Priya Sync",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: ["Priya Nair", "Sam Patel"],
            attendeeEmails: ["priya@acme.com", "sam@acme.com"],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:05)\nThanks Priya and Sam.",
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )
        let nameOnlyMeeting = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "External Advisor Chat",
            startedAt: now.addingTimeInterval(-1200),
            endedAt: now.addingTimeInterval(-600),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: ["Priya Nair"],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:05)\nGreat catching up with advisor Priya Nair.",
            sourceUpdatedAt: now.addingTimeInterval(-600)
        )
        let slackSammy = MemorySourceSnapshot.DictationSnapshot(
            id: UUID(),
            text: "Hey Sammy, sending the deploy checklist now.",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            slackRecipient: "sammy",
            date: now.addingTimeInterval(-300)
        )

        let snapshots: [MemorySourceSnapshot] = [
            .meeting(emailMeeting),
            .meeting(nameOnlyMeeting),
            .dictation(slackSammy),
        ]
        let payloads = snapshots.map { $0.buildIndexedPayload() }
        _ = try await store.upsertSourcesBatch(payloads)
        try await store.markReconciled(at: now)

        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: snapshots)

        // Initially: unique full name "Priya Nair" auto-attaches to priya@acme.com (2 sources).
        let beforeBlock = await query.getPersonBrief(query: "priya@acme.com", citationResolver: resolver)
        XCTAssertEqual(beforeBlock.person?.sourceCount, 2)

        // Add doNotMerge -> immediately splits name-only "Priya Nair" off from priya@acme.com!
        try await store.addDoNotMergeOverride(keyA: "name:priya nair", keyB: "email:priya@acme.com", now: now)
        let afterBlock = await query.getPersonBrief(query: "priya@acme.com", citationResolver: resolver)
        XCTAssertEqual(afterBlock.person?.sourceCount, 1)
        let splitAmbiguous = await query.getPersonBrief(query: "Priya Nair", citationResolver: resolver)
        XCTAssertEqual(splitAmbiguous.resolutionStatus, .ambiguous)
        XCTAssertEqual(Set(splitAmbiguous.ambiguityCandidates.map(\.entityID)), ["person:email:priya@acme.com", "person:name:priya nair"])

        // Conflicting merge override MUST lose to doNotMerge!
        try await store.addMergeOverride(aliasKey: "name:priya nair", canonicalKey: "email:priya@acme.com", now: now)
        let stillBlocked = await query.getPersonBrief(query: "priya@acme.com", citationResolver: resolver)
        XCTAssertEqual(stillBlocked.person?.sourceCount, 1, "doNotMerge MUST take strict precedence over conflicting merge")

        // Non-conflicting merge override ("slack:sammy" -> "email:sam@acme.com") merges cleanly preserving slack_recipient origin.
        try await store.addMergeOverride(aliasKey: "slack:sammy", canonicalKey: "email:sam@acme.com", now: now)
        let mergedSam = await query.getPersonBrief(query: "sam@acme.com", citationResolver: resolver)
        XCTAssertEqual(mergedSam.resolutionStatus, .resolved)
        XCTAssertEqual(mergedSam.person?.sourceCount, 2)
        XCTAssertTrue(mergedSam.person?.aliases.contains(where: { $0.keyOrigin == MemoryKeyOrigin.slackRecipient && $0.rawKey == "slack:sammy" }) == true)

        // Rebuild Memory Index -> overrides MUST survive and remain enforced!
        try await store.rebuild(with: payloads, now: now.addingTimeInterval(60))
        let postRebuildPriya = await query.getPersonBrief(query: "priya@acme.com", citationResolver: resolver)
        XCTAssertEqual(postRebuildPriya.person?.sourceCount, 1, "doNotMerge must survive Rebuild Memory Index")
        let postRebuildSam = await query.getPersonBrief(query: "sam@acme.com", citationResolver: resolver)
        XCTAssertEqual(postRebuildSam.person?.sourceCount, 2, "merge override must survive Rebuild Memory Index")

        // Removing doNotMerge lets the previously-conflicting merge take effect.
        try await store.removeDoNotMergeOverride(keyA: "name:priya nair", keyB: "email:priya@acme.com", now: now)
        let unblockedPriya = await query.getPersonBrief(query: "priya@acme.com", citationResolver: resolver)
        XCTAssertEqual(unblockedPriya.person?.sourceCount, 2)

        // Full workspace clear -> MUST wipe memory_overrides.json completely!
        let quiesced = await store.quiesceForWorkspaceClear(now: now.addingTimeInterval(120))
        XCTAssertTrue(quiesced)
        let wiped = await store.clearForWorkspaceWipe(now: now.addingTimeInterval(121))
        XCTAssertTrue(wiped)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.overridesURL.path))
        let reloadedOverrides = store.overridesStore.load()
        XCTAssertTrue(reloadedOverrides.mergeOverrides.isEmpty)
        XCTAssertTrue(reloadedOverrides.doNotMergePairs.isEmpty)

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 5. Voiceprint Vault Integration, Fallback Non-Promotion & Revocation

    func testVoiceprintVaultIntegrationFallbackAndRevocation() async throws {
        let paths = makeIsolatedPaths(name: "Voiceprint")
        let vaultRoot = tempRoot.appendingPathComponent("VoiceprintVault", isDirectory: true)
        let vault = MeetingVoiceprintVault(rootURL: vaultRoot)
        let store = MemoryStore(paths: paths, voiceprintVault: vault)
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let meeting1ID = UUID()
        let meeting2ID = UUID()
        let meeting3ID = UUID()

        // Enroll verified voiceprint WITH email for meeting1, and name-only fallback WITHOUT email for meeting2.
        var emb1 = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        emb1[0] = 1.0
        var emb2 = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        emb2[1] = 1.0

        _ = try vault.enrollOrUpdate(
            displayName: "Nadia",
            email: "nadia@acme.com",
            embedding: emb1,
            speechSeconds: 12.0,
            sourceMeetingID: meeting1ID,
            now: now
        )
        _ = try vault.enrollOrUpdate(
            displayName: "Ghost Speaker",
            email: nil,
            embedding: emb2,
            speechSeconds: 10.0,
            sourceMeetingID: meeting2ID,
            now: now
        )

        // Meeting 1: transcript speaker aliased to "Nadia" with NO calendar email in meeting metadata.
        let meeting1 = MemorySourceSnapshot.MeetingSnapshot(
            id: meeting1ID,
            displayTitle: "Architecture Deep Dive",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-2400),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: ["participant:SPEAKER_0": "Nadia"],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Nadia** (00:00:30)\nWe should shard the telemetry ingestion queue.",
            sourceUpdatedAt: now.addingTimeInterval(-2400)
        )
        // Meeting 2: speaker matches name-only fallback voiceprint "Ghost Speaker".
        let meeting2 = MemorySourceSnapshot.MeetingSnapshot(
            id: meeting2ID,
            displayTitle: "Ad-hoc Review",
            startedAt: now.addingTimeInterval(-2000),
            endedAt: now.addingTimeInterval(-1500),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: ["participant:SPEAKER_1": "Ghost Speaker"],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Ghost Speaker** (00:00:20)\nFallback voiceprint quote stays unpromoted.",
            sourceUpdatedAt: now.addingTimeInterval(-1500)
        )
        // Meeting 3: email entity also named "Ghost Speaker" to prove voiceprint_name_fallback is NEVER promoted!
        let meeting3 = MemorySourceSnapshot.MeetingSnapshot(
            id: meeting3ID,
            displayTitle: "Vendor Call",
            startedAt: now.addingTimeInterval(-1000),
            endedAt: now.addingTimeInterval(-500),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: ["Ghost Speaker"],
            attendeeEmails: ["ghost@vendor.io"],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:05)\nVendor email meeting.",
            sourceUpdatedAt: now.addingTimeInterval(-500)
        )

        let snapshots: [MemorySourceSnapshot] = [
            .meeting(meeting1),
            .meeting(meeting2),
            .meeting(meeting3),
        ]
        _ = try await store.upsertSourcesBatch(snapshots.map { $0.buildIndexedPayload() })
        try await store.markReconciled(at: now)

        let reconciler = MemoryReconciler(
            store: store,
            inventory: StaticMemoryInventoryProvider(snapshots: snapshots),
            clock: { now }
        )
        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: snapshots)

        // 1. Verified email voiceprint linked speaker with `voiceprint_verified`!
        let nadiaBrief = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(nadiaBrief.resolutionStatus, .resolved)
        XCTAssertEqual(nadiaBrief.person?.entityID, "person:email:nadia@acme.com")
        XCTAssertTrue(nadiaBrief.person?.aliases.contains(where: { $0.keyOrigin == MemoryKeyOrigin.voiceprintVerified }) == true)
        XCTAssertTrue(nadiaBrief.excerpts.contains(where: { $0.quote.contains("telemetry ingestion queue") }))

        // 2. Name-only fallback voiceprint stayed `voiceprint_name_fallback` and was NEVER promoted to ghost@vendor.io!
        let vendorGhost = await query.getPersonBrief(query: "ghost@vendor.io", citationResolver: resolver)
        XCTAssertEqual(vendorGhost.resolutionStatus, .resolved)
        XCTAssertEqual(vendorGhost.person?.sourceCount, 1, "voiceprint_name_fallback MUST NOT auto-promote to email-grade entity")
        XCTAssertFalse(vendorGhost.excerpts.contains(where: { $0.quote.contains("Fallback voiceprint quote") }))

        let fallbackGhost = await query.getPersonBrief(query: "", entityId: "person:name:ghost speaker", citationResolver: resolver)
        XCTAssertEqual(fallbackGhost.resolutionStatus, .resolved)
        XCTAssertTrue(fallbackGhost.person?.aliases.contains(where: { $0.keyOrigin == MemoryKeyOrigin.voiceprintNameFallback }) == true)

        // 3. Delete single voiceprint through production reconciler path (WITHOUT manual refreshResolvedEntities)!
        let deleted = try await reconciler.deleteVoiceprint(personKey: "nadia@acme.com", vault: vault)
        XCTAssertTrue(deleted)

        let nadiaAfterDelete = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(nadiaAfterDelete.resolutionStatus, .noMatches, "Deleted voiceprint must revoke email link from resolved_entities")
        XCTAssertNil(nadiaAfterDelete.person)

        // 4. Reset all voiceprints through production reconciler path (WITHOUT manual refreshResolvedEntities)!
        _ = try await reconciler.resetVoiceprints(vault: vault)
        let fallbackAfterClear = await query.getPersonBrief(query: "", entityId: "person:name:ghost speaker", citationResolver: resolver)
        XCTAssertFalse(
            fallbackAfterClear.person?.aliases.contains(where: { $0.keyOrigin == MemoryKeyOrigin.voiceprintNameFallback }) == true,
            "resetVoiceprints() must revoke voiceprint_name_fallback metadata too"
        )

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    func testVoiceprintMergedAliasesResolveThroughMemoryQueryService() async throws {
        let paths = makeIsolatedPaths(name: "VoiceprintMergedAliases")
        let vaultRoot = tempRoot.appendingPathComponent("VoiceprintMergedAliasesVault", isDirectory: true)
        let vault = MeetingVoiceprintVault(rootURL: vaultRoot)
        let store = MemoryStore(paths: paths, voiceprintVault: vault)
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        var embA = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        embA[2] = 1.0
        var embB = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        embB[2] = 0.99
        embB[3] = 0.14

        let meeting1ID = UUID()
        let meeting2ID = UUID()
        _ = try vault.enrollOrUpdate(displayName: "Alex Chen", email: "alex@acme.com", embedding: embA, speechSeconds: 30, sourceMeetingID: meeting1ID, now: now)
        _ = try vault.enrollOrUpdate(displayName: "Alex C.", email: "alex@newco.com", embedding: embB, speechSeconds: 20, sourceMeetingID: meeting2ID, now: now)
        _ = try vault.mergeVoiceprints(primaryKey: "alex@acme.com", sourceKeys: ["alex@newco.com"], preferredDisplayName: "Alex Chen", now: now)

        let m1 = MemorySourceSnapshot.MeetingSnapshot(
            id: meeting1ID,
            displayTitle: "Acme Sync",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-3000),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: ["Alex Chen"],
            attendeeEmails: ["alex@acme.com"],
            speakerAliases: ["participant:SPEAKER_0": "Alex Chen"],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Alex Chen** (00:00:10)\nRollout looks solid.",
            sourceUpdatedAt: now.addingTimeInterval(-3000)
        )
        let m2 = MemorySourceSnapshot.MeetingSnapshot(
            id: meeting2ID,
            displayTitle: "NewCo Check-in",
            startedAt: now.addingTimeInterval(-1800),
            endedAt: now.addingTimeInterval(-1200),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: ["participant:SPEAKER_0": "Alex C."],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Alex C.** (00:00:10)\nLet's review pricing.",
            sourceUpdatedAt: now.addingTimeInterval(-1200)
        )

        let snapshots: [MemorySourceSnapshot] = [.meeting(m1), .meeting(m2)]
        _ = try await store.upsertSourcesBatch(snapshots.map { $0.buildIndexedPayload() })
        try await store.markReconciled(at: now)

        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: snapshots)
        let brief = await query.getPersonBrief(query: "alex@acme.com", citationResolver: resolver)
        XCTAssertEqual(brief.resolutionStatus, .resolved)
        XCTAssertEqual(brief.person?.entityID, "person:email:alex@acme.com")
        XCTAssertEqual(brief.person?.sourceCount, 2)

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 6. Single-Source Retraction Invariant

    func testSingleSourceRetractionRemovesOnlyDeletedSourcesAliasesAndAttributions() async throws {
        let paths = makeIsolatedPaths(name: "Retraction")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let meeting1ID = UUID()
        let meeting2ID = UUID()

        let m1 = MemorySourceSnapshot.MeetingSnapshot(
            id: meeting1ID,
            displayTitle: "API Spec Review",
            startedAt: now.addingTimeInterval(-7200),
            endedAt: now.addingTimeInterval(-6000),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: ["Maya Lin"],
            attendeeEmails: ["maya@acme.com"],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(id: UUID(), text: "Finalize API spec", owner: "maya@acme.com", dueDate: nil, isCompleted: false)
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:10)\nMaya will finalize the API spec.",
            sourceUpdatedAt: now.addingTimeInterval(-6000)
        )
        let m2 = MemorySourceSnapshot.MeetingSnapshot(
            id: meeting2ID,
            displayTitle: "Telemetry Review",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-2400),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: ["Maya L."],
            attendeeEmails: ["maya@acme.com"],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(id: UUID(), text: "Review telemetry dashboard", owner: "maya@acme.com", dueDate: nil, isCompleted: false)
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:10)\nMaya L. will review the telemetry dashboard.",
            sourceUpdatedAt: now.addingTimeInterval(-2400)
        )

        let snapshots: [MemorySourceSnapshot] = [.meeting(m1), .meeting(m2)]
        _ = try await store.upsertSourcesBatch(snapshots.map { $0.buildIndexedPayload() })
        try await store.markReconciled(at: now)

        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: snapshots)
        let before = await query.getPersonBrief(query: "maya@acme.com", citationResolver: resolver)
        XCTAssertEqual(before.person?.sourceCount, 2)
        XCTAssertEqual(before.person?.mentionCount, 2)
        XCTAssertEqual(Set(before.person?.aliases.map(\.aliasNormalized) ?? []), ["maya lin", "maya l."])
        XCTAssertEqual(Set(before.commitments.map(\.text)), ["Finalize API spec", "Review telemetry dashboard"])

        // Delete ONLY Meeting 1 -> Meeting 1's alias, mention count, and commitment retract; Meeting 2 stays intact!
        try await store.deleteSource(type: .meeting, id: meeting1ID.uuidString.lowercased())

        let afterOneDelete = await query.getPersonBrief(query: "maya@acme.com", citationResolver: resolver)
        XCTAssertEqual(afterOneDelete.resolutionStatus, .resolved)
        XCTAssertEqual(afterOneDelete.person?.sourceCount, 1)
        XCTAssertEqual(afterOneDelete.person?.mentionCount, 1)
        XCTAssertEqual(afterOneDelete.person?.aliases.map(\.aliasNormalized), ["maya l."])
        XCTAssertEqual(afterOneDelete.commitments.map(\.text), ["Review telemetry dashboard"])

        // Delete Meeting 2 -> entity disappears completely!
        try await store.deleteSource(type: .meeting, id: meeting2ID.uuidString.lowercased())
        let afterBothDeleted = await query.getPersonBrief(query: "maya@acme.com", citationResolver: resolver)
        XCTAssertEqual(afterBothDeleted.resolutionStatus, .noMatches)
        XCTAssertNil(afterBothDeleted.person)

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 7. Strict Serialized Budget Enforcement & Full Verified Citations

    func testStrictSerializedBudgetEnforcementPreservesFullCitationsOnPersonBriefAndTopicContext() async throws {
        let paths = makeIsolatedPaths(name: "Budget")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let meetingID = UUID()
        var transcriptLines: [String] = ["## Transcript", ""]
        for i in 0..<28 {
            let mm = String(format: "%02d", i)
            transcriptLines.append("**Elena Vance** (00:\(mm):05)")
            transcriptLines.append("Project Helios architecture discussion segment \(i): we must verify deterministic replication checkpoints, WAL truncation latency, and zero-downtime migration invariants across cluster node \(i) before shipping.")
            transcriptLines.append("")
        }
        let transcriptBody = transcriptLines.joined(separator: "\n")

        var actions: [MeetingActionItem] = []
        for i in 0..<25 {
            actions.append(MeetingActionItem(
                id: UUID(),
                text: "Helios deliverable \(i): complete benchmark verification and publish architecture signoff memo for cluster stage \(i)",
                owner: "elena@acme.com",
                dueDate: i < 5 ? "2024-01-01" : nil,
                isCompleted: false
            ))
        }

        let meetingSnap = MemorySourceSnapshot.MeetingSnapshot(
            id: meetingID,
            displayTitle: "Project Helios Architecture Review",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: "Elena Vance",
            attendeeNames: ["Elena Vance"],
            attendeeEmails: ["elena@acme.com"],
            speakerAliases: ["participant:SPEAKER_0": "Elena Vance"],
            userNotes: "Tracking #project-helios milestones.",
            postMeetingNotes: nil,
            actionItems: actions,
            activeTranscriptKind: "refined",
            activeTranscriptContent: transcriptBody,
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )
        let sourceSnapshot = MemorySourceSnapshot.meeting(meetingSnap)
        _ = try await store.upsertSource(sourceSnapshot.buildIndexedPayload())
        try await store.markReconciled(at: now)

        let citationResolver = MemoryCitationResolver { sourceType, sourceID in
            guard sourceType == .meeting, sourceID.lowercased() == meetingID.uuidString.lowercased() else {
                return nil
            }
            return sourceSnapshot
        }

        let query = MemoryQueryService(paths: paths, clock: { now })

        // 1. Tight budget on get_person_brief (maxTokens: 1500 -> proven upper bound budgetBytes = 1500)
        let tightPerson = await query.getPersonBrief(
            query: "elena@acme.com",
            maxTokens: 1500,
            limit: 50,
            citationResolver: citationResolver
        )
        let tightPersonJSON = MemoryContextPacketSerializer.jsonValue(for: tightPerson)
        let tightPersonBytes = MemoryContextPacketSerializer.encodeCompactJSON(tightPersonJSON).count

        XCTAssertEqual(tightPerson.status, .ready)
        XCTAssertEqual(tightPerson.resolutionStatus, .resolved)
        XCTAssertEqual(tightPerson.budget.budgetTokens, 1500)
        XCTAssertEqual(tightPerson.budget.budgetBytes, 1500)
        XCTAssertEqual(tightPerson.budget.serializedBytes, tightPersonBytes, "serialized_bytes MUST match actual serialized JSON byte length")
        XCTAssertLessThanOrEqual(tightPersonBytes, tightPerson.budget.budgetBytes)
        XCTAssertTrue(tightPerson.budget.truncated)
        XCTAssertGreaterThan(tightPerson.budget.omittedCount, 0)
        XCTAssertFalse(tightPerson.commitments.isEmpty)

        // EVERY included commitment & excerpt MUST keep a valid, live-verifiable MemoryCitation!
        for item in tightPerson.commitments {
            let result = await citationResolver.verify(item.citation)
            if case .valid = result {
                // OK
            } else {
                XCTFail("Included commitment citation failed verification: \(result)")
            }
        }
        for excerpt in tightPerson.excerpts {
            let result = await citationResolver.verify(excerpt.citation)
            if case .valid = result {
                // OK
            } else {
                XCTFail("Included excerpt citation failed verification: \(result)")
            }
        }

        // 2. Oversized maxTokens request (5000) MUST clamp to hard cap 2000 tokens (2000 UTF-8 bytes)!
        let clampedPerson = await query.getPersonBrief(
            query: "elena@acme.com",
            maxTokens: 5000,
            limit: 50,
            citationResolver: citationResolver
        )
        let clampedPersonBytes = MemoryContextPacketSerializer.encodeCompactJSON(
            MemoryContextPacketSerializer.jsonValue(for: clampedPerson)
        ).count
        XCTAssertEqual(clampedPerson.budget.budgetTokens, 2000)
        XCTAssertEqual(clampedPerson.budget.budgetBytes, 2000)
        XCTAssertEqual(clampedPerson.budget.serializedBytes, clampedPersonBytes)
        XCTAssertLessThanOrEqual(clampedPersonBytes, 2000)
        XCTAssertTrue(clampedPerson.budget.truncated)
        XCTAssertGreaterThan(clampedPerson.budget.omittedCount, 0)

        // 3. Tight budget on get_topic_context (maxTokens: 1600 -> budgetBytes = 1600)
        let topicCtx = await query.getTopicContext(
            query: "Helios",
            maxTokens: 1600,
            limit: 50,
            citationResolver: citationResolver
        )
        let topicJSON = MemoryContextPacketSerializer.jsonValue(for: topicCtx)
        let topicBytes = MemoryContextPacketSerializer.encodeCompactJSON(topicJSON).count

        XCTAssertEqual(topicCtx.status, .ready)
        XCTAssertEqual(topicCtx.resolutionStatus, .resolved)
        XCTAssertEqual(topicCtx.budget.budgetTokens, 1600)
        XCTAssertEqual(topicCtx.budget.budgetBytes, 1600)
        XCTAssertEqual(topicCtx.budget.serializedBytes, topicBytes)
        XCTAssertLessThanOrEqual(topicBytes, topicCtx.budget.budgetBytes)
        XCTAssertTrue(topicCtx.budget.truncated)
        XCTAssertGreaterThan(topicCtx.budget.omittedCount, 0)
        XCTAssertFalse(topicCtx.commitments.isEmpty)
        XCTAssertFalse(topicCtx.excerpts.isEmpty)
        for item in topicCtx.commitments {
            if case .valid = await citationResolver.verify(item.citation) {} else {
                XCTFail("Topic commitment citation invalid")
            }
        }
        for excerpt in topicCtx.excerpts {
            if case .valid = await citationResolver.verify(excerpt.citation) {} else {
                XCTFail("Topic excerpt citation invalid")
            }
        }

        // When verified evidence leaves headroom (limit: 1, maxTokens: 2000), optional metadata
        // (`matched_entities` and `related_people`) is admitted cleanly.
        let topicWithMetadata = await query.getTopicContext(
            query: "project-helios",
            maxTokens: 2000,
            limit: 1,
            citationResolver: citationResolver
        )
        XCTAssertFalse(topicWithMetadata.matchedEntities.isEmpty)

        // Domain query on get_topic_context also resolves acme.com cleanly!
        let domainCtx = await query.getTopicContext(
            query: "acme.com",
            maxTokens: 2000,
            limit: 1,
            citationResolver: citationResolver
        )
        XCTAssertEqual(domainCtx.resolutionStatus, .resolved)
        XCTAssertTrue(domainCtx.matchedEntities.contains(where: { $0.entityID == "domain:acme.com" }))

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 8. Coverage Honesty, Untrusted-Quote Framing, Non-Fallback, HIPAA & LocalAPI/MCP Parity

    @MainActor
    func testCoverageModesNonFallbackHIPAAAndLocalAPIMCPParity() async throws {
        let storeURL = tempRoot.appendingPathComponent("Parity.store")
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let memoryPaths = MemoryStoragePaths.resolve(
            forStoreURL: storeURL,
            directoryOverride: tempRoot.appendingPathComponent("ParityMem", isDirectory: true)
        )

        let origHIPAA = WorkspaceTools.isHIPAAModeEnabled
        let origPaths = WorkspaceTools.memoryPathsResolver
        let origClock = WorkspaceTools.memoryClock
        let origResolverFactory = WorkspaceTools.memoryCitationResolverFactory
        defer {
            WorkspaceTools.isHIPAAModeEnabled = origHIPAA
            WorkspaceTools.memoryPathsResolver = origPaths
            WorkspaceTools.memoryClock = origClock
            WorkspaceTools.memoryCitationResolverFactory = origResolverFactory
            MemoryQueryService.evictCachedReader(for: memoryPaths)
        }

        let now = Date(timeIntervalSince1970: 1_760_000_000)
        WorkspaceTools.isHIPAAModeEnabled = { false }
        WorkspaceTools.memoryPathsResolver = { _ in memoryPaths }
        WorkspaceTools.memoryClock = { now }
        WorkspaceTools.memoryCitationResolverFactory = { ds in
            ds.container.map { MemoryCitationResolver(container: $0, appSupportRoot: self.tempRoot) }
        }

        // Seed SwiftData with a Dictation + Memo (so legacy search would find them if it ever fell back).
        let dictation = DictationEntry(
            id: UUID(),
            text: "Following up on #aurora-launch milestones with cobalt_parity_token.",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            slackRecipient: "claire@acme.com",
            wordCount: 8,
            duration: 2.0,
            mode: .dictation,
            date: now.addingTimeInterval(-600)
        )
        _ = await dataStore.save(dictation)

        // 1. Index not built yet -> MUST return status=unavailable and NEVER fall back to legacy search!
        let unavailPerson = await WorkspaceTools.handle(
            tool: "get_person_brief",
            arguments: ["query": .string("claire@acme.com")],
            dataStore: dataStore
        )
        XCTAssertFalse(unavailPerson.isError)
        XCTAssertEqual(unavailPerson.payload.objectValue?["status"]?.stringValue, "unavailable")
        XCTAssertEqual(unavailPerson.payload.objectValue?["resolution_status"]?.stringValue, "unavailable")
        XCTAssertEqual(unavailPerson.payload.objectValue?["excerpts"]?.arrayValue?.count, 0)

        let unavailTopic = await WorkspaceTools.handle(
            tool: "get_topic_context",
            arguments: ["query": .string("cobalt_parity_token")],
            dataStore: dataStore
        )
        XCTAssertEqual(unavailTopic.payload.objectValue?["status"]?.stringValue, "unavailable")
        XCTAssertEqual(unavailTopic.payload.objectValue?["excerpts"]?.arrayValue?.count, 0)

        // 2. Reconcile index from SwiftData -> ready!
        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(
            store: store,
            inventory: SwiftDataMemoryInventoryProvider(
                containerProvider: { await MainActor.run { dataStore.container } },
                appSupportRoot: tempRoot
            ),
            clock: { now }
        )
        _ = try await reconciler.reconcileNow()

        // 3. Explicit coverage_mode & untrusted-quote framing on resolved & no_matches responses.
        let resolvedPerson = await WorkspaceTools.handle(
            tool: "get_person_brief",
            arguments: ["query": .string("claire@acme.com")],
            dataStore: dataStore
        )
        XCTAssertFalse(resolvedPerson.isError)
        let pObj = try XCTUnwrap(resolvedPerson.payload.objectValue)
        XCTAssertEqual(pObj["status"]?.stringValue, "ready")
        XCTAssertEqual(pObj["resolution_status"]?.stringValue, "resolved")
        XCTAssertEqual(pObj["coverage_mode"]?.stringValue, "deterministic_only")
        XCTAssertTrue(pObj["coverage_note"]?.stringValue?.contains("deterministic_only_coverage") == true)
        XCTAssertEqual(pObj["untrusted_source_data"]?.boolValue, true)
        XCTAssertEqual(pObj["content_safety"]?.stringValue, "untrusted_quoted_source_text")
        XCTAssertEqual(pObj["excerpts"]?.arrayValue?.count, 1)

        let noMatchTopic = await WorkspaceTools.handle(
            tool: "get_topic_context",
            arguments: ["query": .string("nonexistent_zephyr_999")],
            dataStore: dataStore
        )
        let nmObj = try XCTUnwrap(noMatchTopic.payload.objectValue)
        XCTAssertEqual(nmObj["status"]?.stringValue, "ready")
        XCTAssertEqual(nmObj["resolution_status"]?.stringValue, "no_matches")
        XCTAssertEqual(nmObj["coverage_mode"]?.stringValue, "deterministic_only")
        XCTAssertTrue(nmObj["coverage_note"]?.stringValue?.contains("no_matches") == true)

        // 4. LocalAPI authenticated endpoints (/v1/memory/person-brief, /v1/memory/topic-context, /v1/tools/call) + 401 unauthenticated.
        let server = LocalAPIServer(queryEngine: WorkspaceQueryEngine(dataStore: dataStore))
        server.start(port: 0)
        let deadline = Date().addingTimeInterval(5)
        while !server.isRunning && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(server.isRunning)
        defer { server.stop() }

        let port = server.port
        let tokenURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".resonant/api.token")
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)

        // Unauthenticated -> 401
        let (_, unauthResp) = try await URLSession.shared.data(
            from: URL(string: "http://127.0.0.1:\(port)/v1/memory/person-brief?query=claire@acme.com")!
        )
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

        // Authenticated GET /v1/memory/person-brief -> 200
        var personReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/memory/person-brief?query=claire@acme.com")!)
        personReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (pData, pResp) = try await URLSession.shared.data(for: personReq)
        XCTAssertEqual((pResp as? HTTPURLResponse)?.statusCode, 200)
        let pBody = try JSONSerialization.jsonObject(with: pData) as? [String: Any]
        let pPayload = pBody?["payload"] as? [String: Any]
        XCTAssertEqual(pPayload?["resolution_status"] as? String, "resolved")
        XCTAssertEqual(pPayload?["entity_id"] as? String, "person:email:claire@acme.com")

        // Authenticated GET /v1/memory/topic-context -> 200
        var topicReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/memory/topic-context?query=aurora-launch")!)
        topicReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (tData, tResp) = try await URLSession.shared.data(for: topicReq)
        XCTAssertEqual((tResp as? HTTPURLResponse)?.statusCode, 200)
        let tBody = try JSONSerialization.jsonObject(with: tData) as? [String: Any]
        let tPayload = tBody?["payload"] as? [String: Any]
        XCTAssertEqual(tPayload?["resolution_status"] as? String, "resolved")

        // 5. HIPAA mode denies BOTH tools across WorkspaceTools, MCPTools, AND LocalAPIServer!
        WorkspaceTools.isHIPAAModeEnabled = { true }

        let hipaaPersonMCP = await MCPTools.handle(
            tool: "get_person_brief",
            arguments: ["query": .string("claire@acme.com")],
            dataStore: dataStore
        )
        XCTAssertEqual(hipaaPersonMCP.isError, true)
        XCTAssertTrue(hipaaPersonMCP.content.first?.text?.contains("HIPAA") == true)

        let hipaaTopicMCP = await MCPTools.handle(
            tool: "get_topic_context",
            arguments: ["query": .string("aurora-launch")],
            dataStore: dataStore
        )
        XCTAssertEqual(hipaaTopicMCP.isError, true)
        XCTAssertTrue(hipaaTopicMCP.content.first?.text?.contains("HIPAA") == true)

        let (hipaaAPIData, hipaaAPIResp) = try await URLSession.shared.data(for: personReq)
        XCTAssertEqual((hipaaAPIResp as? HTTPURLResponse)?.statusCode, 400)
        let hipaaAPIBody = try JSONSerialization.jsonObject(with: hipaaAPIData) as? [String: Any]
        XCTAssertEqual(hipaaAPIBody?["isError"] as? Bool, true)

        WorkspaceTools.isHIPAAModeEnabled = { false }

        // 6. External invalidation -> stale (never serves silently as ready!)
        try memoryPaths.recordExternalInvalidation(
            sourceType: .dictation,
            sourceID: dictation.id.uuidString.lowercased(),
            at: now.addingTimeInterval(30)
        )
        let staleTopic = await WorkspaceTools.handle(
            tool: "get_topic_context",
            arguments: ["query": .string("aurora-launch")],
            dataStore: dataStore
        )
        XCTAssertEqual(staleTopic.payload.objectValue?["status"]?.stringValue, "stale")
        XCTAssertEqual(staleTopic.payload.objectValue?["excerpts"]?.arrayValue?.count, 0)

        // 7. clearAndPause -> paused (never falls back!)
        try await reconciler.clearAndPause()
        let pausedPerson = await WorkspaceTools.handle(
            tool: "get_person_brief",
            arguments: ["query": .string("claire@acme.com")],
            dataStore: dataStore
        )
        XCTAssertEqual(pausedPerson.payload.objectValue?["status"]?.stringValue, "paused")
        XCTAssertEqual(pausedPerson.payload.objectValue?["excerpts"]?.arrayValue?.count, 0)

        await reconciler.shutdown()
    }

    // MARK: - 9. Real Multi-Process `Resonant --mcp` Invocation

    func testRealMultiProcessMCPSubprocessPersonBriefAndTopicContext() async throws {
        let binaryURL = try locateBuiltResonantBinary()
        let storeURL = tempRoot.appendingPathComponent("MultiProc1B.store")
        let paths = MemoryStoragePaths.resolve(forStoreURL: storeURL)
        defer {
            try? FileManager.default.removeItem(at: paths.workspaceDirectory)
        }

        // Seed real SwiftData store AND reconcile into memory.sqlite so live citation
        // verification inside the child `Resonant --mcp` process succeeds end-to-end!
        let dataStore = await MainActor.run { DataStore(storeURLOverride: storeURL) }
        await dataStore.setup()
        let isReady = await MainActor.run { dataStore.isReady }
        XCTAssertTrue(isReady)

        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let transcript1URL = tempRoot.appendingPathComponent("meeting-acme.refined.md")
        try """
        ## Transcript

        **Alex Chen** (00:00:15)
        Project Orion deployment readiness checklist is approved for acme.com production rollout.
        """.write(to: transcript1URL, atomically: true, encoding: .utf8)

        let transcript2URL = tempRoot.appendingPathComponent("meeting-beta.refined.md")
        try """
        ## Transcript

        **Alex Rivera** (00:00:25)
        Beta quarterly billing sync is scheduled for next Tuesday.
        """.write(to: transcript2URL, atomically: true, encoding: .utf8)

        let m1 = MeetingEntry(
            id: UUID(),
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-2400),
            detectedApp: "Zoom",
            customTitle: "Project Orion Rollout",
            organizerName: "Alex Chen",
            attendeeNamesJSON: encodeJSONStringArray(["Alex Chen"]),
            attendeeEmailsJSON: encodeJSONStringArray(["alex@acme.com"]),
            refinedTranscriptPath: transcript1URL.path,
            refinedTranscriptUpdatedAt: now.addingTimeInterval(-2400)
        )
        m1.speakerAliases = ["participant:SPEAKER_0": "Alex Chen"]
        m1.actionItems = [
            MeetingActionItem(id: UUID(), text: "Publish Orion rollout runbook", owner: "alex@acme.com", dueDate: nil, isCompleted: false)
        ]

        let m2 = MeetingEntry(
            id: UUID(),
            startedAt: now.addingTimeInterval(-1800),
            endedAt: now.addingTimeInterval(-1200),
            detectedApp: "Zoom",
            customTitle: "Beta Billing Sync",
            organizerName: "Alex Rivera",
            attendeeNamesJSON: encodeJSONStringArray(["Alex Rivera"]),
            attendeeEmailsJSON: encodeJSONStringArray(["alex@beta.io"]),
            refinedTranscriptPath: transcript2URL.path,
            refinedTranscriptUpdatedAt: now.addingTimeInterval(-1200)
        )
        m2.speakerAliases = ["participant:SPEAKER_0": "Alex Rivera"]
        m2.actionItems = [
            MeetingActionItem(id: UUID(), text: "Send Beta invoice summary", owner: "alex@beta.io", dueDate: nil, isCompleted: false)
        ]

        let saved1 = await dataStore.save(m1)
        let saved2 = await dataStore.save(m2)
        XCTAssertTrue(saved1)
        XCTAssertTrue(saved2)

        let writer = MemoryStore(paths: paths)
        let reconciler = MemoryReconciler(
            store: writer,
            inventory: SwiftDataMemoryInventoryProvider(
                containerProvider: { await MainActor.run { dataStore.container } },
                appSupportRoot: tempRoot
            ),
            clock: { now }
        )
        let report = try await reconciler.reconcileNow()
        XCTAssertEqual(report.upsertedCount, 2)

        // Spawn real `Resonant --mcp` subprocess pointing at the same store.
        let process = Process()
        process.executableURL = binaryURL
        process.arguments = ["--mcp"]
        var env = ProcessInfo.processInfo.environment
        env["RESONANT_DEVELOPMENT_STORE_PATH"] = storeURL.path
        process.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        defer {
            stdinPipe.fileHandleForWriting.closeFile()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }

        let lineReader = SubprocessLineReader(fileHandle: stdoutPipe.fileHandleForReading)

        func sendRPC(_ payload: [String: Any]) throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: payload)
            stdinPipe.fileHandleForWriting.write(data)
            stdinPipe.fileHandleForWriting.write(Data("\n".utf8))
            guard let line = lineReader.readLine(timeoutSeconds: 15),
                  let obj = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                let errData = stderrPipe.fileHandleForReading.availableData
                let errText = String(data: errData, encoding: .utf8) ?? ""
                XCTFail("No valid JSON-RPC response from Resonant --mcp. stderr=\(errText)")
                return [:]
            }
            return obj
        }

        // 1. Initialize MCP session
        let initResp = try sendRPC([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": "2024-11-05",
                "capabilities": [:],
                "clientInfo": ["name": "Slice1BTest", "version": "1.0"]
            ]
        ])
        XCTAssertNotNil(initResp["result"])

        // 2. Call get_person_brief(query: "Alex") -> ambiguous with both Alexes
        let ambigText = try extractMCPText(sendRPC([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": ["name": "get_person_brief", "arguments": ["query": "Alex"]]
        ]))
        let ambigJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(ambigText.utf8)) as? [String: Any])
        XCTAssertEqual(ambigJSON["status"] as? String, "ready")
        XCTAssertEqual(ambigJSON["resolution_status"] as? String, "ambiguous")
        let candidates = ambigJSON["ambiguity_candidates"] as? [[String: Any]] ?? []
        let candidateEmails = Set(candidates.compactMap { $0["email"] as? String })
        XCTAssertEqual(candidateEmails, ["alex@acme.com", "alex@beta.io"])
        XCTAssertEqual((ambigJSON["commitments"] as? [Any])?.count, 0)
        XCTAssertEqual((ambigJSON["excerpts"] as? [Any])?.count, 0)

        // 3. Call get_person_brief(entity_id: "person:email:alex@acme.com") -> resolved dossier with live-verified citation!
        let acmeText = try extractMCPText(sendRPC([
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": ["name": "get_person_brief", "arguments": ["entity_id": "person:email:alex@acme.com", "max_tokens": 2000]]
        ]))
        let acmeJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(acmeText.utf8)) as? [String: Any])
        XCTAssertEqual(acmeJSON["status"] as? String, "ready")
        XCTAssertEqual(acmeJSON["resolution_status"] as? String, "resolved")
        XCTAssertEqual(acmeJSON["untrusted_source_data"] as? Bool, true)
        XCTAssertEqual(acmeJSON["content_safety"] as? String, "untrusted_quoted_source_text")
        XCTAssertEqual(acmeJSON["serialized_bytes"] as? Int, acmeText.utf8.count)
        XCTAssertLessThanOrEqual(acmeText.utf8.count, 2000)
        let acmeCommitments = acmeJSON["commitments"] as? [[String: Any]] ?? []
        XCTAssertEqual(acmeCommitments.count, 1)
        XCTAssertEqual(acmeCommitments[0]["text"] as? String, "Publish Orion rollout runbook")
        XCTAssertNotNil(acmeCommitments[0]["citation"] as? [String: Any])
        let acmeExcerpts = acmeJSON["excerpts"] as? [[String: Any]] ?? []
        XCTAssertEqual(acmeExcerpts.count, 1)
        XCTAssertTrue((acmeExcerpts[0]["quote"] as? String)?.contains("Project Orion deployment readiness") == true)

        // 4. Call get_topic_context(query: "Orion") -> resolved with related person, commitment, and verified excerpt!
        let topicText = try extractMCPText(sendRPC([
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": ["name": "get_topic_context", "arguments": ["query": "Orion", "max_tokens": 2000, "limit": 1]]
        ]))
        let topicJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(topicText.utf8)) as? [String: Any])
        XCTAssertEqual(topicJSON["status"] as? String, "ready")
        XCTAssertEqual(topicJSON["resolution_status"] as? String, "resolved")
        XCTAssertEqual(topicJSON["coverage_mode"] as? String, "deterministic_only")
        XCTAssertEqual(topicJSON["serialized_bytes"] as? Int, topicText.utf8.count)
        XCTAssertLessThanOrEqual(topicText.utf8.count, 2000)
        let topicPeople = topicJSON["related_people"] as? [[String: Any]] ?? []
        XCTAssertTrue(topicPeople.contains(where: { $0["entity_id"] as? String == "person:email:alex@acme.com" }))
        let topicCommitments = topicJSON["commitments"] as? [[String: Any]] ?? []
        XCTAssertEqual(topicCommitments.count, 1)
        let topicExcerpts = topicJSON["excerpts"] as? [[String: Any]] ?? []
        XCTAssertFalse(topicExcerpts.isEmpty)

        // 5. Parent clears & pauses -> long-lived --mcp immediately reports paused!
        try await reconciler.clearAndPause()
        let pausedText = try extractMCPText(sendRPC([
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": ["name": "get_topic_context", "arguments": ["query": "Orion"]]
        ]))
        let pausedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(pausedText.utf8)) as? [String: Any])
        XCTAssertEqual(pausedJSON["status"] as? String, "paused")
        XCTAssertEqual((pausedJSON["excerpts"] as? [Any])?.count, 0)

        await reconciler.shutdown()
    }

    // MARK: - 10. P1-1: Voiceprint Matching Requires Specific Speaker-to-Vault Evidence

    func testVoiceprintMatchingRequiresSpecificSpeakerEvidence() async throws {
        let paths = makeIsolatedPaths(name: "P1VoiceprintSpecific")
        let vaultRoot = tempRoot.appendingPathComponent("P1VoiceprintSpecificVault", isDirectory: true)
        let vault = MeetingVoiceprintVault(rootURL: vaultRoot)
        let store = MemoryStore(paths: paths, voiceprintVault: vault)
        let now = Date(timeIntervalSince1970: 1_760_100_000)

        var emb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        emb[0] = 1.0

        // (a) Meeting with TWO generic speakers (Speaker 1, Speaker 2) and ONE enrolled contributor ->
        // NEITHER generic speaker may be attributed to the enrolled email!
        let genericMeetingID = UUID()
        _ = try vault.enrollOrUpdate(
            displayName: "Nadia Vance",
            email: "nadia@acme.com",
            embedding: emb,
            speechSeconds: 15.0,
            sourceMeetingID: genericMeetingID,
            now: now
        )
        let genericMeeting = MemorySourceSnapshot.MeetingSnapshot(
            id: genericMeetingID,
            displayTitle: "Unlabeled Speaker Review",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-3000),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: """
            **Speaker 1** (00:00:05)
            First generic speaker statement.

            **Speaker 2** (00:00:20)
            Second generic speaker statement.
            """,
            sourceUpdatedAt: now.addingTimeInterval(-3000)
        )

        // (b) Two unrelated people sharing the same display name ("Jordan Lee") across two meetings
        // where ONLY Meeting 1's Jordan is enrolled in the vault -> Meeting 2's plain display-name
        // mention MUST NOT receive `voiceprint_verified` or merge into Meeting 1's enrolled email!
        let enrolledMeetingID = UUID()
        let otherMeetingID = UUID()
        var emb2 = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        emb2[1] = 1.0
        _ = try vault.enrollOrUpdate(
            displayName: "Jordan Lee",
            email: "jordan.acme@acme.com",
            embedding: emb2,
            speechSeconds: 14.0,
            sourceMeetingID: enrolledMeetingID,
            now: now
        )

        let enrolledMeeting = MemorySourceSnapshot.MeetingSnapshot(
            id: enrolledMeetingID,
            displayTitle: "Acme Infra Kickoff",
            startedAt: now.addingTimeInterval(-2400),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: ["participant:SPEAKER_0": "Jordan Lee"],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Jordan Lee** (00:00:10)\nAcme infra cluster deployment is green.",
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )
        let unrelatedMeeting = MemorySourceSnapshot.MeetingSnapshot(
            id: otherMeetingID,
            displayTitle: "External Contractor Intro",
            startedAt: now.addingTimeInterval(-1200),
            endedAt: now.addingTimeInterval(-600),
            detectedApp: "Google Meet",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: ["participant:SPEAKER_0": "Jordan Lee"],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Jordan Lee** (00:00:10)\nUnrelated external contractor intro notes.",
            sourceUpdatedAt: now.addingTimeInterval(-600)
        )

        let snapshots: [MemorySourceSnapshot] = [
            .meeting(genericMeeting),
            .meeting(enrolledMeeting),
            .meeting(unrelatedMeeting),
        ]
        _ = try await store.upsertSourcesBatch(snapshots.map { $0.buildIndexedPayload() })
        try await store.markReconciled(at: now)

        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: snapshots)

        // (a) Generic speakers were NEVER attributed to nadia@acme.com!
        let nadiaBrief = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(nadiaBrief.resolutionStatus, .noMatches, "Generic Speaker 1 / Speaker 2 must NEVER match enrolled vault contributor")
        XCTAssertNil(nadiaBrief.person)

        // (b) Enrolled Jordan ONLY has Meeting 1 (voiceprint_verified); Meeting 2's Jordan stays separate!
        let enrolledJordan = await query.getPersonBrief(query: "jordan.acme@acme.com", citationResolver: resolver)
        XCTAssertEqual(enrolledJordan.resolutionStatus, .resolved)
        XCTAssertEqual(enrolledJordan.person?.sourceCount, 1, "Second meeting's plain display name must NOT merge into enrolled vault person")
        XCTAssertTrue(enrolledJordan.excerpts.contains { $0.quote.contains("Acme infra cluster") })
        XCTAssertFalse(enrolledJordan.excerpts.contains { $0.quote.contains("Unrelated external contractor") })

        let unrelatedJordan = await query.getPersonBrief(query: "", entityId: "person:name:jordan lee", citationResolver: resolver)
        XCTAssertEqual(unrelatedJordan.resolutionStatus, .resolved)
        XCTAssertEqual(unrelatedJordan.person?.sourceCount, 1)
        XCTAssertFalse(
            unrelatedJordan.person?.aliases.contains(where: { $0.keyOrigin == MemoryKeyOrigin.voiceprintVerified }) == true,
            "Unrelated meeting speaker must NEVER receive voiceprint_verified"
        )
        XCTAssertTrue(unrelatedJordan.excerpts.contains { $0.quote.contains("Unrelated external contractor") })

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 11. P1-2: Production Voiceprint Revocation Refreshes Automatically & Fences Stale on Failure

    @MainActor
    func testProductionVoiceprintRevocationPathsRefreshAndFenceStaleOnFailure() async throws {
        let paths = makeIsolatedPaths(name: "P1VoiceprintRevocation")
        let vaultRoot = tempRoot.appendingPathComponent("P1RevocationVault", isDirectory: true)
        let vault = MeetingVoiceprintVault(rootURL: vaultRoot)
        let store = MemoryStore(paths: paths, voiceprintVault: vault)
        let now = Date(timeIntervalSince1970: 1_760_200_000)

        let meetingID = UUID()
        var emb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        emb[0] = 1.0
        try vault.saveMeetingClusterEmbeddings(
            [
                MeetingVoiceprintVault.MeetingClusterEmbedding(
                    storageKey: "participant:SPEAKER_0",
                    embedding: emb,
                    cleanSpeechSeconds: 15.0
                )
            ],
            meetingID: meetingID,
            now: now
        )
        _ = try vault.enrollOrUpdate(
            displayName: "Nadia",
            email: "nadia@acme.com",
            embedding: emb,
            speechSeconds: 15.0,
            sourceMeetingID: meetingID,
            now: now
        )

        let meeting = MemorySourceSnapshot.MeetingSnapshot(
            id: meetingID,
            displayTitle: "Telemetry Planning",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: ["participant:SPEAKER_0": "Nadia"],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Nadia** (00:00:10)\nLet us finalize the telemetry partitioning.",
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )
        let snapshots: [MemorySourceSnapshot] = [.meeting(meeting)]
        _ = try await store.upsertSourcesBatch(snapshots.map { $0.buildIndexedPayload() })
        try await store.markReconciled(at: now)

        let reconciler = MemoryReconciler(
            store: store,
            inventory: StaticMemoryInventoryProvider(snapshots: snapshots),
            clock: { now }
        )
        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: snapshots)

        // Initially nadia@acme.com is voiceprint_verified.
        let initialBrief = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(initialBrief.resolutionStatus, .resolved)
        XCTAssertEqual(initialBrief.person?.entityID, "person:email:nadia@acme.com")

        // (a) Production speaker-alias CLEAR path via MeetingVoiceprintEnrollmentHelper
        //     (WITHOUT manually calling refreshResolvedEntities()!)
        let prevHook = MeetingVoiceprintEnrollmentHelper.defaultPostMutationRefresh
        defer { MeetingVoiceprintEnrollmentHelper.defaultPostMutationRefresh = prevHook }
        MeetingVoiceprintEnrollmentHelper.defaultPostMutationRefresh = { _, _ in
            try? await reconciler.refreshResolvedEntities(fenceStaleOnFailure: true)
        }

        let clearTask = MeetingVoiceprintEnrollmentHelper.enrollVoiceprintsFromRenamedAliases(
            meetingID: meetingID,
            previousAliases: ["participant:SPEAKER_0": "Nadia"],
            newAliases: [:],
            attendeeNames: ["Nadia"],
            attendeeEmails: ["nadia@acme.com"],
            vault: vault,
            learningEnabled: true
        )
        XCTAssertNotNil(clearTask)
        await clearTask?.value

        // Without any manual refresh call, nadia@acme.com MUST already be revoked!
        let afterAliasClear = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(afterAliasClear.resolutionStatus, .noMatches, "Clearing speaker alias must refresh resolved_entities after vault update completes")
        XCTAssertNil(afterAliasClear.person)

        // (b) Re-enroll via speaker-alias RENAME path, then inject a refresh failure during resetVoiceprints
        //     -> MUST throw AND fence reads `.stale` immediately so revoked voiceprint links cannot be served!
        let enrollTask = MeetingVoiceprintEnrollmentHelper.enrollVoiceprintsFromRenamedAliases(
            meetingID: meetingID,
            previousAliases: [:],
            newAliases: ["participant:SPEAKER_0": "Nadia"],
            attendeeNames: ["Nadia"],
            attendeeEmails: ["nadia@acme.com"],
            vault: vault,
            learningEnabled: true
        )
        await enrollTask?.value

        let afterReEnroll = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(afterReEnroll.resolutionStatus, .resolved)

        await store.setBeforeRefreshResolvedEntitiesForTesting {
            throw MemoryDatabaseError.sqliteError(code: 5, message: "Injected refresh failure after voiceprint reset")
        }
        defer {
            Task { await store.setBeforeRefreshResolvedEntitiesForTesting(nil) }
        }

        var didThrowOnReset = false
        do {
            _ = try await reconciler.resetVoiceprints(vault: vault)
        } catch {
            didThrowOnReset = true
        }
        XCTAssertTrue(didThrowOnReset, "resetVoiceprints MUST fail loudly when identity refresh fails after vault clear")

        // Reads MUST now be fenced `.stale` rather than serving revoked nadia@acme.com!
        let afterFailedRefresh = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(afterFailedRefresh.status, .stale, "Failed identity refresh after voiceprint revocation MUST fence readers `.stale`")
        XCTAssertEqual(afterFailedRefresh.resolutionStatus, .unavailable)
        XCTAssertNil(afterFailedRefresh.person)
        XCTAssertTrue(afterFailedRefresh.excerpts.isEmpty)
        XCTAssertTrue(afterFailedRefresh.commitments.isEmpty)

        // (c) Round 3 P1-1: Routine unchanged `reconcileNow()` while refresh is STILL failing MUST NOT
        //     clear the `.stale` fence or serve revoked `nadia@acme.com`!
        var didThrowOnStaleReconcile = false
        do {
            _ = try await reconciler.reconcileNow()
        } catch {
            didThrowOnStaleReconcile = true
        }
        XCTAssertTrue(didThrowOnStaleReconcile, "Unchanged reconcileNow() MUST fail and keep store .stale when identity re-materialization fails")

        let afterFailedUnchangedReconcile = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(afterFailedUnchangedReconcile.status, .stale, "Unchanged reconcileNow() failure MUST preserve `.stale` fence")
        XCTAssertEqual(afterFailedUnchangedReconcile.resolutionStatus, .unavailable)
        XCTAssertNil(afterFailedUnchangedReconcile.person)

        // (d) Once the transient refresh failure resolves, a subsequent unchanged `reconcileNow()`
        //     re-materializes identities BEFORE flipping `.stale` -> `.ready`, so revoked email is GONE
        //     and only the clean post-revocation identity (`person:name:nadia`) is served!
        await store.setBeforeRefreshResolvedEntitiesForTesting(nil)
        let recoveredReport = try await reconciler.reconcileNow()
        XCTAssertNil(recoveredReport.skippedReason)
        XCTAssertEqual(recoveredReport.upsertedCount, 0, "Inventory was unchanged; recovery must re-materialize identities inside markReconciled")

        let afterRecoveryRevokedEmail = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(afterRecoveryRevokedEmail.status, .ready)
        XCTAssertEqual(afterRecoveryRevokedEmail.resolutionStatus, .noMatches, "Revoked voiceprint email MUST NOT survive recovery reconcile")
        XCTAssertNil(afterRecoveryRevokedEmail.person)

        let afterRecoveryCleanName = await query.getPersonBrief(query: "Nadia", citationResolver: resolver)
        XCTAssertEqual(afterRecoveryCleanName.status, .ready)
        XCTAssertEqual(afterRecoveryCleanName.resolutionStatus, .resolved)
        XCTAssertEqual(afterRecoveryCleanName.person?.entityID, "person:name:nadia")
        XCTAssertNil(afterRecoveryCleanName.person?.email)

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 12. P1-3: Durable Merges Cover People Known Only Through Commitments

    func testDurableMergeCoversCommitmentOnlyPeopleAndSurvivesRebuild() async throws {
        let paths = makeIsolatedPaths(name: "P1CommitmentOnlyMerge")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_760_300_000)

        // Two meetings with ZERO attendee/speaker mentions for these people — they exist ONLY as action-item owners!
        let m1 = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Sprint 14 Triage",
            startedAt: now.addingTimeInterval(-7200),
            endedAt: now.addingTimeInterval(-6000),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(id: UUID(), text: "Audit API rate limits", owner: "R. Chen", dueDate: nil, isCompleted: false),
                MeetingActionItem(id: UUID(), text: "Prepare mobile QA checklist", owner: "Sammy K", dueDate: nil, isCompleted: false),
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:05)\nAssigned triage items for Sprint 14.",
            sourceUpdatedAt: now.addingTimeInterval(-6000)
        )
        let m2 = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Sprint 15 Followup",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-2400),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(id: UUID(), text: "Ship rate-limit dashboard alerts", owner: "rachel@acme.com", dueDate: nil, isCompleted: false),
                MeetingActionItem(id: UUID(), text: "Run iOS release smoke tests", owner: "Sammy Kim", dueDate: nil, isCompleted: false),
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:05)\nFollowup actions for Sprint 15.",
            sourceUpdatedAt: now.addingTimeInterval(-2400)
        )

        let snapshots: [MemorySourceSnapshot] = [.meeting(m1), .meeting(m2)]
        let payloads = snapshots.map { $0.buildIndexedPayload() }
        _ = try await store.upsertSourcesBatch(payloads)
        try await store.markReconciled(at: now)

        // Add durable merge overrides for commitment-only people (both name->email and name->name)!
        try await store.addMergeOverride(aliasKey: "name:r. chen", canonicalKey: "email:rachel@acme.com", now: now)
        try await store.addMergeOverride(aliasKey: "name:sammy k", canonicalKey: "name:sammy kim", now: now)

        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: snapshots)

        let rachelBrief = await query.getPersonBrief(query: "rachel@acme.com", citationResolver: resolver)
        XCTAssertEqual(rachelBrief.resolutionStatus, .resolved)
        XCTAssertEqual(rachelBrief.person?.entityID, "person:email:rachel@acme.com")
        XCTAssertEqual(
            Set(rachelBrief.commitments.map(\.text)),
            ["Audit API rate limits", "Ship rate-limit dashboard alerts"],
            "Merged commitment-only people MUST consolidate both commitments under one resolved entity"
        )

        let sammyBrief = await query.getPersonBrief(query: "Sammy Kim", citationResolver: resolver)
        XCTAssertEqual(sammyBrief.resolutionStatus, .resolved)
        XCTAssertEqual(sammyBrief.person?.entityID, "person:name:sammy kim")
        XCTAssertEqual(
            Set(sammyBrief.commitments.map(\.text)),
            ["Prepare mobile QA checklist", "Run iOS release smoke tests"]
        )

        // Rebuild Memory Index -> commitment-only merges MUST survive!
        try await store.rebuild(with: payloads, now: now.addingTimeInterval(60))

        let rachelAfterRebuild = await query.getPersonBrief(query: "rachel@acme.com", citationResolver: resolver)
        XCTAssertEqual(rachelAfterRebuild.resolutionStatus, .resolved)
        XCTAssertEqual(
            Set(rachelAfterRebuild.commitments.map(\.text)),
            ["Audit API rate limits", "Ship rate-limit dashboard alerts"]
        )
        let sammyAfterRebuild = await query.getPersonBrief(query: "Sammy Kim", citationResolver: resolver)
        XCTAssertEqual(
            Set(sammyAfterRebuild.commitments.map(\.text)),
            ["Prepare mobile QA checklist", "Run iOS release smoke tests"]
        )

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 13. P1-4: Atomic v1 -> v2 Schema Migration & Automatic Extractor v2 Re-Projection

    func testAtomicV1ToV2MigrationAndAutomaticExtractorV2Reprojection() async throws {
        let paths = makeIsolatedPaths(name: "P1AtomicV1V2")
        try paths.ensureWorkspaceDirectory()
        let now = Date(timeIntervalSince1970: 1_760_400_000)

        let meetingID = UUID()
        let actionID = UUID()
        let meetingSnap = MemorySourceSnapshot.MeetingSnapshot(
            id: meetingID,
            displayTitle: "Project Zephyr Launch Sync",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: "Clara Wu",
            attendeeNames: ["Clara Wu"],
            attendeeEmails: ["clara@zephyr.dev"],
            speakerAliases: [:],
            userNotes: "Tracking #zephyr-rollout timeline.",
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(id: actionID, text: "Verify Zephyr staging canary", owner: "Clara Wu", dueDate: nil, isCompleted: false)
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:05)\nClara will verify the Zephyr staging canary.",
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )
        let snapshot = MemorySourceSnapshot.meeting(meetingSnap)
        let exactRevHash = snapshot.revisionHash()

        // 1. Construct a REAL v1 SQLite database on disk (schema_version=1, extractor_version=1,
        //    NO resolved_entities/resolved_aliases tables, NO topic_label/domain mentions yet,
        //    and v1 owner_raw_key without v2 re-projection).
        try createLegacyV1SQLiteDatabase(
            at: paths.databaseURL,
            meetingID: meetingID.uuidString.lowercased(),
            revisionHash: exactRevHash,
            startedAt: meetingSnap.startedAt,
            updatedAt: meetingSnap.sourceUpdatedAt,
            title: meetingSnap.displayTitle,
            actionID: actionID.uuidString.lowercased()
        )
        let v1Control = MemoryControlState(
            workspaceGeneration: 1,
            state: .ready,
            schemaVersion: 1,
            extractorVersion: 1,
            lastReconciledAt: now.addingTimeInterval(-600),
            lastReconciledInventoryStartedAt: now.addingTimeInterval(-610),
            updatedAt: now.addingTimeInterval(-600)
        )
        try paths.writeControlState(v1Control)

        // 2. Poll continuously from a concurrent read-only SQLite reader while MemoryStore opens & migrates.
        //    It MUST NEVER observe `schema_version == 2 && state == ready && resolved_entities == 0`!
        let dbURL = paths.databaseURL
        let stopFlag = AtomicBoolBox()
        let anomalyBox = AtomicStringBox()

        let readerTask = Task.detached(priority: .userInitiated) {
            while !stopFlag.get() {
                if let roDB = try? MemorySQLiteDatabase(url: dbURL, mode: .readOnly, paths: paths) {
                    _ = try? roDB.inReadTransaction {
                        let meta = try roDB.readAllMeta()
                        if meta["schema_version"] == "2",
                           meta["state"] == MemoryIndexState.ready.rawValue {
                            let count = try roDB.querySingle("SELECT COUNT(*) FROM resolved_entities;") {
                                Int(MemorySQLiteDatabase.columnInt64($0, 0) ?? 0)
                            } ?? 0
                            if count == 0 {
                                anomalyBox.set("Observed schema_version=2 & state=ready with EMPTY resolved_entities!")
                            }
                        }
                    }
                    roDB.close()
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }

        let store = MemoryStore(paths: paths)
        try await store.openForWritesIfAllowed()

        // Immediately after open (BEFORE reconciliation), migration MUST have atomically populated
        // `resolved_entities` AND kept reads fenced `.stale` (without prematurely stamping
        // `identity_resolver_version` or `extractor_version` current while the v1 source remains)!
        let roAfterOpen = try MemorySQLiteDatabase(url: paths.databaseURL, mode: .readOnly, paths: paths)
        let schemaAfterOpen = try roAfterOpen.readMetaValue(forKey: "schema_version")
        let stateAfterOpen = try roAfterOpen.readMetaValue(forKey: "state")
        let extractorMetaAfterOpen = try roAfterOpen.readMetaValue(forKey: "extractor_version")
        let identityVerAfterOpen = try roAfterOpen.readMetaValue(forKey: "identity_resolver_version")
        let resolvedAfterOpen = try roAfterOpen.querySingle("SELECT COUNT(*) FROM resolved_entities;") {
            Int(MemorySQLiteDatabase.columnInt64($0, 0) ?? 0)
        } ?? 0
        roAfterOpen.close()

        stopFlag.set(true)
        await readerTask.value

        XCTAssertNil(anomalyBox.get(), "Concurrent reader observed non-atomic v1->v2 migration window!")
        XCTAssertEqual(schemaAfterOpen, "2")
        XCTAssertEqual(stateAfterOpen, MemoryIndexState.stale.rawValue, "Legacy v1 source must keep DB fenced .stale until re-projected")
        XCTAssertEqual(extractorMetaAfterOpen, "1", "meta.extractor_version must not advance while legacy sources remain")
        XCTAssertNotEqual(
            identityVerAfterOpen,
            "\(MemorySchemaConstants.identityResolverVersion)",
            "identity_resolver_version must not be stamped current while legacy extractor sources remain"
        )
        XCTAssertGreaterThan(resolvedAfterOpen, 0, "v1->v2 migration must atomically backfill resolved_entities in the same transaction")

        let queryBeforeReconcile = MemoryQueryService(paths: paths, clock: { now })
        XCTAssertEqual(queryBeforeReconcile.status().state, .stale, "Reads must stay fenced .stale until legacy source is re-projected")

        // 3. Run ordinary reconciliation with the EXACT same unchanged meeting snapshot (same revision_hash) ->
        //    Because stored extractor_version (1) < MemorySchemaConstants.extractorVersion (3),
        //    reconciler MUST automatically re-project it with topic_label & domain mentions!
        let reconciler = MemoryReconciler(
            store: store,
            inventory: StaticMemoryInventoryProvider(snapshots: [snapshot]),
            clock: { now }
        )
        let report = try await reconciler.reconcileNow()
        XCTAssertEqual(report.upsertedCount, 1, "Unchanged v1 source MUST be re-projected when extractor_version < current")

        let roAfterReconcile = try MemorySQLiteDatabase(url: paths.databaseURL, mode: .readOnly, paths: paths)
        let storedExtractorVer = try roAfterReconcile.querySingle(
            "SELECT extractor_version FROM sources WHERE source_id = ?;",
            bindings: [.text(meetingID.uuidString.lowercased())]
        ) { Int(MemorySQLiteDatabase.columnInt64($0, 0) ?? 0) }
        let metaExtractorAfterReconcile = try roAfterReconcile.readMetaValue(forKey: "extractor_version")
        let metaIdentityAfterReconcile = try roAfterReconcile.readMetaValue(forKey: "identity_resolver_version")
        let metaStateAfterReconcile = try roAfterReconcile.readMetaValue(forKey: "state")
        let mentionOrigins = try roAfterReconcile.query(
            "SELECT DISTINCT key_origin FROM source_mentions WHERE source_id = ?;",
            bindings: [.text(meetingID.uuidString.lowercased())]
        ) { MemorySQLiteDatabase.columnText($0, 0) ?? "" }
        let updatedOwnerKey = try roAfterReconcile.querySingle(
            "SELECT owner_raw_key FROM claim_observations WHERE source_id = ?;",
            bindings: [.text(meetingID.uuidString.lowercased())]
        ) { MemorySQLiteDatabase.columnText($0, 0) ?? "" }
        roAfterReconcile.close()

        XCTAssertEqual(storedExtractorVer, MemorySchemaConstants.extractorVersion)
        XCTAssertEqual(MemorySchemaConstants.extractorVersion, 3)
        XCTAssertEqual(metaExtractorAfterReconcile, "\(MemorySchemaConstants.extractorVersion)")
        XCTAssertEqual(metaIdentityAfterReconcile, "\(MemorySchemaConstants.identityResolverVersion)")
        XCTAssertEqual(metaStateAfterReconcile, MemoryIndexState.ready.rawValue)
        XCTAssertEqual(queryBeforeReconcile.status().state, .ready)
        XCTAssertTrue(mentionOrigins.contains(MemoryKeyOrigin.topicLabel), "Re-projected v2 source must include topic_label mentions: \(mentionOrigins)")
        XCTAssertTrue(mentionOrigins.contains(MemoryKeyOrigin.domain), "Re-projected v2 source must include domain mentions: \(mentionOrigins)")
        XCTAssertEqual(updatedOwnerKey, "email:clara@zephyr.dev", "Re-projected v2 source must update owner_raw_key to email:clara@zephyr.dev")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 14. P1-5: Live Citation Verification Fails Closed When citationResolver == nil

    @MainActor
    func testCitationResolverNilFailsClosedAcrossQueryServiceAndWorkspaceTools() async throws {
        let storeURL = tempRoot.appendingPathComponent("FailClosed.store")
        let paths = MemoryStoragePaths.resolve(
            forStoreURL: storeURL,
            directoryOverride: tempRoot.appendingPathComponent("FailClosedMem", isDirectory: true)
        )
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_760_500_000)

        let meeting = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Project Cobalt Review",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: "Elena Vance",
            attendeeNames: ["Elena Vance"],
            attendeeEmails: ["elena@acme.com"],
            speakerAliases: ["participant:SPEAKER_0": "Elena Vance"],
            userNotes: "Tracking #cobalt milestones.",
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(id: UUID(), text: "Sign off Cobalt launch", owner: "elena@acme.com", dueDate: nil, isCompleted: false)
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Elena Vance** (00:00:10)\nCobalt rollout is ready.",
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )
        _ = try await store.upsertSource(MemorySourceSnapshot.meeting(meeting).buildIndexedPayload())
        try await store.markReconciled(at: now)

        // 1. Direct MemoryQueryService with citationResolver == nil -> MUST fail closed!
        let query = MemoryQueryService(paths: paths, clock: { now })
        let personNil = await query.getPersonBrief(query: "elena@acme.com", citationResolver: nil)
        XCTAssertEqual(personNil.status, .unavailable)
        XCTAssertEqual(personNil.resolutionStatus, .unavailable)
        XCTAssertNil(personNil.person)
        XCTAssertTrue(personNil.commitments.isEmpty, "Must return ZERO unverified commitments when citationResolver == nil")
        XCTAssertTrue(personNil.excerpts.isEmpty, "Must return ZERO unverified excerpts when citationResolver == nil")
        XCTAssertTrue(personNil.message?.lowercased().contains("citation") == true)

        let topicNil = await query.getTopicContext(query: "Cobalt", citationResolver: nil)
        XCTAssertEqual(topicNil.status, .unavailable)
        XCTAssertEqual(topicNil.resolutionStatus, .unavailable)
        XCTAssertTrue(topicNil.matchedEntities.isEmpty)
        XCTAssertTrue(topicNil.commitments.isEmpty, "Must return ZERO unverified commitments when citationResolver == nil")
        XCTAssertTrue(topicNil.excerpts.isEmpty, "Must return ZERO unverified excerpts when citationResolver == nil")
        XCTAssertTrue(topicNil.message?.lowercased().contains("citation") == true)

        // 2. Through WorkspaceTools with an unavailable SwiftData container (setup() NOT called -> container == nil) -> MUST fail closed!
        let uninitializedDataStore = DataStore(storeURLOverride: storeURL)
        XCTAssertNil(uninitializedDataStore.container)

        let origHIPAA = WorkspaceTools.isHIPAAModeEnabled
        let origPaths = WorkspaceTools.memoryPathsResolver
        let origClock = WorkspaceTools.memoryClock
        defer {
            WorkspaceTools.isHIPAAModeEnabled = origHIPAA
            WorkspaceTools.memoryPathsResolver = origPaths
            WorkspaceTools.memoryClock = origClock
        }
        WorkspaceTools.isHIPAAModeEnabled = { false }
        WorkspaceTools.memoryPathsResolver = { _ in paths }
        WorkspaceTools.memoryClock = { now }

        let wsPerson = await WorkspaceTools.handle(
            tool: "get_person_brief",
            arguments: ["query": .string("elena@acme.com")],
            dataStore: uninitializedDataStore
        )
        XCTAssertFalse(wsPerson.isError)
        XCTAssertEqual(wsPerson.payload.objectValue?["status"]?.stringValue, "unavailable")
        XCTAssertEqual(wsPerson.payload.objectValue?["resolution_status"]?.stringValue, "unavailable")
        XCTAssertEqual(wsPerson.payload.objectValue?["commitments"]?.arrayValue?.count, 0)
        XCTAssertEqual(wsPerson.payload.objectValue?["excerpts"]?.arrayValue?.count, 0)

        let wsTopic = await WorkspaceTools.handle(
            tool: "get_topic_context",
            arguments: ["query": .string("Cobalt")],
            dataStore: uninitializedDataStore
        )
        XCTAssertFalse(wsTopic.isError)
        XCTAssertEqual(wsTopic.payload.objectValue?["status"]?.stringValue, "unavailable")
        XCTAssertEqual(wsTopic.payload.objectValue?["resolution_status"]?.stringValue, "unavailable")
        XCTAssertEqual(wsTopic.payload.objectValue?["commitments"]?.arrayValue?.count, 0)
        XCTAssertEqual(wsTopic.payload.objectValue?["excerpts"]?.arrayValue?.count, 0)

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 15. P1-5: Envelope Bounding & Mathematically Proven Token Caps (`utf8Bytes <= maxTokens`)

    /// Independent `cl100k_base`-style pre-tokenizer + byte-level worst-case token counter.
    /// Intentionally does NOT reuse production code. Splits letter/digit transitions (`"a1b2"`
    /// counts 1 token per character), splits digits into 1..3-digit chunks (`\p{N}{1,3}`),
    /// counts each ASCII punctuation/symbol as 1 token, and charges `scalar.utf8.count` for
    /// non-ASCII scalars (byte-level BPE upper bound).
    private static func independentCL100KTokenCount(_ text: String) -> Int {
        let scalars = Array(text.unicodeScalars)
        var tokens = 0
        var i = 0

        @inline(__always) func isASCIILetter(_ v: UInt32) -> Bool {
            (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
        }
        @inline(__always) func isASCIIDigit(_ v: UInt32) -> Bool {
            v >= 0x30 && v <= 0x39
        }
        @inline(__always) func isASCIIWhitespace(_ v: UInt32) -> Bool {
            v == 0x20 || v == 0x09 || v == 0x0A || v == 0x0D
        }

        while i < scalars.count {
            let v = scalars[i].value
            if v >= 0x80 {
                tokens += scalars[i].utf8.count
                i += 1
            } else if isASCIILetter(v) {
                var len = 0
                while i < scalars.count && isASCIILetter(scalars[i].value) {
                    len += 1
                    i += 1
                }
                // Short alpha words are 1 token (even 1-char runs like `"a"` in `"a1b2"`),
                // longer/uncommon runs split conservatively at <= ceil(len / 3) (never > len).
                tokens += min(len, max(1, (len + 2) / 3))
            } else if isASCIIDigit(v) {
                var len = 0
                while i < scalars.count && isASCIIDigit(scalars[i].value) {
                    len += 1
                    i += 1
                }
                // cl100k_base splits numeric runs into chunks of at most 3 digits (`\p{N}{1,3}`).
                tokens += (len + 2) / 3
            } else if isASCIIWhitespace(v) {
                tokens += 1
                i += 1
            } else {
                // Every ASCII punctuation / structural JSON delimiter counts as 1 token.
                tokens += 1
                i += 1
            }
        }
        return tokens
    }

    func testEnvelopeBoundingAndConservativeTokenCapsOnOversizedAndAdversarialPayloads() async throws {
        // Sanity check that our independent counter catches alternating letter/digit BPE blowup (`"a1b2"` = 1 token/char).
        XCTAssertEqual(Self.independentCL100KTokenCount("a1b2a1b2"), 8)
        XCTAssertEqual(Self.independentCL100KTokenCount("0x9f8a7b6c"), 10)

        let paths = makeIsolatedPaths(name: "P1EnvelopeAndTokens")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_760_600_000)

        // Adversarial alternating letter/digit ("a1b2..."), dense-punctuation, and CJK/emoji content
        let mixedAlnum = String(repeating: "a1b2c3d4", count: 80)
        let densePunct = String(repeating: "!@#$%^&*()[]{}:;,.<>?/", count: 40)
        let cjkText = String(repeating: "日本語の会議議事録確認🚀🔥", count: 40)
        let meeting = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Adversarial a1b2 CJK Sync \(String(repeating: "a1b2日本語!?", count: 8))",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: "Kenji Sato",
            attendeeNames: ["Kenji Sato"],
            attendeeEmails: ["kenji@acme.jp"],
            speakerAliases: ["participant:SPEAKER_0": "Kenji Sato"],
            userNotes: "Tracking #cjk-stress #a1b2-stress \(mixedAlnum.prefix(200)) \(cjkText)",
            postMeetingNotes: nil,
            actionItems: (0..<12).map { i in
                MeetingActionItem(
                    id: UUID(),
                    text: "Action \(i) \(mixedAlnum.prefix(120)) \(densePunct.prefix(120)) \(cjkText.prefix(80))",
                    owner: "kenji@acme.jp",
                    dueDate: nil,
                    isCompleted: false
                )
            },
            activeTranscriptKind: "refined",
            activeTranscriptContent: """
            **Kenji Sato** (00:00:10)
            \(mixedAlnum)

            **Kenji Sato** (00:00:35)
            \(densePunct)

            **Kenji Sato** (00:01:00)
            \(cjkText)
            """,
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )
        let snap = MemorySourceSnapshot.meeting(meeting)
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)

        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: [snap])

        func assertProvenTokenAndByteBounds(
            data: Data,
            budget: MemoryPacketBudget,
            context: String
        ) {
            let jsonText = String(decoding: data, as: UTF8.self)
            let independentTokens = Self.independentCL100KTokenCount(jsonText)
            XCTAssertEqual(budget.budgetBytes, budget.budgetTokens, "Proven bound requires budget_bytes == budget_tokens (\(context))")
            XCTAssertEqual(budget.serializedBytes, data.count, "serialized_bytes must equal exact UTF-8 byte length (\(context))")
            XCTAssertLessThanOrEqual(data.count, budget.budgetTokens, "emitted UTF-8 bytes MUST be <= effectiveMaxTokens (\(context))")
            XCTAssertLessThanOrEqual(independentTokens, data.count, "independent token count MUST be <= UTF-8 byte count (\(context))")
            XCTAssertLessThanOrEqual(independentTokens, budget.budgetTokens, "independent token count MUST be <= effectiveMaxTokens (\(context))")
        }

        // 1. 7,000-character adversarial "a1b2..." query on BOTH get_person_brief and get_topic_context
        //    at max (2000), min (512), and below-min (100 -> clamped to 512)!
        let hugeAdversarialQuery = String(repeating: "a1b2", count: 1_750)
        for requestedBudget in [2000, 512, 100] {
            let expectedClamped = max(MemorySchemaConstants.minPacketMaxTokens, min(requestedBudget, MemorySchemaConstants.hardPacketMaxTokens))

            let pResp = await query.getPersonBrief(query: hugeAdversarialQuery, maxTokens: requestedBudget, citationResolver: resolver)
            let pData = MemoryContextPacketSerializer.encodeCompactJSON(MemoryContextPacketSerializer.jsonValue(for: pResp))
            XCTAssertEqual(pResp.budget.budgetTokens, expectedClamped)
            assertProvenTokenAndByteBounds(data: pData, budget: pResp.budget, context: "huge a1b2 person budget=\(requestedBudget)")
            XCTAssertTrue(pResp.budget.truncated, "7,000-char query MUST mark truncated == true on get_person_brief")

            let tResp = await query.getTopicContext(query: hugeAdversarialQuery, maxTokens: requestedBudget, citationResolver: resolver)
            let tData = MemoryContextPacketSerializer.encodeCompactJSON(MemoryContextPacketSerializer.jsonValue(for: tResp))
            XCTAssertEqual(tResp.budget.budgetTokens, expectedClamped)
            assertProvenTokenAndByteBounds(data: tData, budget: tResp.budget, context: "huge a1b2 topic budget=\(requestedBudget)")
            XCTAssertTrue(tResp.budget.truncated, "7,000-char query MUST mark truncated == true on get_topic_context")
        }

        // 2. Adversarial "a1b2...", dense-punctuation, and CJK/emoji payloads under tight budgets
        for budget in [2000, 1200, 512] {
            let pAdv = await query.getPersonBrief(query: "kenji@acme.jp", maxTokens: budget, citationResolver: resolver)
            let pData = MemoryContextPacketSerializer.encodeCompactJSON(MemoryContextPacketSerializer.jsonValue(for: pAdv))
            assertProvenTokenAndByteBounds(data: pData, budget: pAdv.budget, context: "adversarial person budget=\(budget)")
            XCTAssertTrue(pAdv.budget.truncated)

            let tAdv = await query.getTopicContext(query: "a1b2-stress", maxTokens: budget, citationResolver: resolver)
            let tData = MemoryContextPacketSerializer.encodeCompactJSON(MemoryContextPacketSerializer.jsonValue(for: tAdv))
            assertProvenTokenAndByteBounds(data: tData, budget: tAdv.budget, context: "adversarial a1b2 topic budget=\(budget)")
            XCTAssertTrue(tAdv.budget.truncated)

            let tCJK = await query.getTopicContext(query: "cjk-stress", maxTokens: budget, citationResolver: resolver)
            let tCJKData = MemoryContextPacketSerializer.encodeCompactJSON(MemoryContextPacketSerializer.jsonValue(for: tCJK))
            assertProvenTokenAndByteBounds(data: tCJKData, budget: tCJK.budget, context: "adversarial CJK topic budget=\(budget)")
            XCTAssertTrue(tCJK.budget.truncated)
        }

        // 3. Dense punctuation query itself (350 chars of punctuation at min budget 512)
        let punctQuery = String(repeating: "!@#$%^&*()[]{}", count: 25)
        let tPunct = await query.getTopicContext(query: punctQuery, maxTokens: 512, citationResolver: resolver)
        let tPunctData = MemoryContextPacketSerializer.encodeCompactJSON(MemoryContextPacketSerializer.jsonValue(for: tPunct))
        assertProvenTokenAndByteBounds(data: tPunctData, budget: tPunct.budget, context: "dense punctuation query min budget")
        XCTAssertTrue(tPunct.budget.truncated)

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 16. P1-7: Verified Cited Evidence Admitted BEFORE Optional Metadata

    func testVerifiedCitedEvidenceAdmittedBeforeOptionalMetadataUnderTightBudget() async throws {
        let paths = makeIsolatedPaths(name: "P1EvidenceFirst")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_760_700_000)

        // (a) Person with 20 long aliases + verified cited commitment + verified cited excerpt
        var snapshots: [MemorySourceSnapshot] = []
        let mainMeeting = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Project Atlas Architecture",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: "Elena Vance",
            attendeeNames: ["Elena Vance"],
            attendeeEmails: ["elena@atlas.io"],
            speakerAliases: ["participant:SPEAKER_0": "Elena Vance"],
            userNotes: (0..<15).map { "#atlas-subsystem-long-identifier-component-number-\($0)-architecture" }.joined(separator: " "),
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(
                    id: UUID(),
                    text: "Deliver Project Atlas migration checklist",
                    owner: "elena@atlas.io",
                    dueDate: nil,
                    isCompleted: false
                )
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Elena Vance** (00:00:15)\nProject Atlas migration checklist is verified for production cutover.",
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )
        snapshots.append(.meeting(mainMeeting))

        // Add 20 distinct long Slack recipient aliases and merge them onto elena@atlas.io
        for i in 0..<20 {
            let longAlias = "elena_vance_long_organizational_alias_identifier_number_\(String(format: "%02d", i))_enterprise"
            let d = MemorySourceSnapshot.DictationSnapshot(
                id: UUID(),
                text: "Quick note \(i).",
                appName: "Slack",
                bundleId: "com.tinyspeck.slackmacgap",
                slackRecipient: longAlias,
                date: now.addingTimeInterval(-Double(4000 + i * 60))
            )
            snapshots.append(.dictation(d))
        }

        _ = try await store.upsertSourcesBatch(snapshots.map { $0.buildIndexedPayload() })
        for i in 0..<20 {
            let longAlias = "elena_vance_long_organizational_alias_identifier_number_\(String(format: "%02d", i))_enterprise"
            try await store.addMergeOverride(aliasKey: "slack:\(longAlias)", canonicalKey: "email:elena@atlas.io", now: now)
        }
        try await store.markReconciled(at: now)

        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: snapshots)

        // Tight budget for get_person_brief (maxTokens: 1850 -> budgetBytes = 1850): 20 long aliases would easily fill > 3,000 bytes alone!
        // Evidence-first packing MUST admit verified cited commitment & excerpt FIRST and omit excess aliases!
        let personTight = await query.getPersonBrief(
            query: "elena@atlas.io",
            maxTokens: 1850,
            citationResolver: resolver
        )
        let personData = MemoryContextPacketSerializer.encodeCompactJSON(MemoryContextPacketSerializer.jsonValue(for: personTight))
        XCTAssertEqual(personTight.resolutionStatus, .resolved)
        XCTAssertLessThanOrEqual(personData.count, personTight.budget.budgetBytes)
        XCTAssertLessThanOrEqual(MemoryContextPacketSerializer.provenUpperBoundTokenCount(for: personData), personTight.budget.budgetTokens)
        XCTAssertFalse(personTight.commitments.isEmpty, "Verified cited commitment MUST be admitted before optional aliases")
        XCTAssertFalse(personTight.excerpts.isEmpty, "Verified cited excerpt MUST be admitted before optional aliases")
        XCTAssertLessThan(personTight.person?.aliases.count ?? 99, 20, "Excess optional aliases should be omitted under tight budget")
        for c in personTight.commitments {
            if case .valid = await resolver.verify(c.citation) {} else {
                XCTFail("Commitment citation must remain live-verifiable")
            }
        }
        for e in personTight.excerpts {
            if case .valid = await resolver.verify(e.citation) {} else {
                XCTFail("Excerpt citation must remain live-verifiable")
            }
        }

        // Tight budget for get_topic_context (maxTokens: 1650 -> budgetBytes = 1650): 15 long topic entities match "atlas"!
        // Evidence-first packing MUST admit verified cited commitment & excerpt FIRST and omit excess topic entities!
        let topicTight = await query.getTopicContext(
            query: "atlas",
            maxTokens: 1650,
            citationResolver: resolver
        )
        let topicData = MemoryContextPacketSerializer.encodeCompactJSON(MemoryContextPacketSerializer.jsonValue(for: topicTight))
        XCTAssertEqual(topicTight.resolutionStatus, .resolved)
        XCTAssertLessThanOrEqual(topicData.count, topicTight.budget.budgetBytes)
        XCTAssertLessThanOrEqual(MemoryContextPacketSerializer.provenUpperBoundTokenCount(for: topicData), topicTight.budget.budgetTokens)
        XCTAssertFalse(topicTight.commitments.isEmpty, "Verified cited commitment MUST be admitted before 15 optional topic entities")
        XCTAssertFalse(topicTight.excerpts.isEmpty, "Verified cited excerpt MUST be admitted before 15 optional topic entities")
        XCTAssertLessThan(topicTight.matchedEntities.count, 15, "Excess optional topic entities should be omitted under tight budget")
        for c in topicTight.commitments {
            if case .valid = await resolver.verify(c.citation) {} else {
                XCTFail("Topic commitment citation must remain live-verifiable")
            }
        }
        for e in topicTight.excerpts {
            if case .valid = await resolver.verify(e.citation) {} else {
                XCTFail("Topic excerpt citation must remain live-verifiable")
            }
        }

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 17. P1-8: Identical Compact JSON Encoding Across MCP and LocalAPI

    @MainActor
    func testLocalAPIAndMCPCompactJSONByteParityOnNearLimitPacket() async throws {
        let storeURL = tempRoot.appendingPathComponent("CompactParity.store")
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let memoryPaths = MemoryStoragePaths.resolve(
            forStoreURL: storeURL,
            directoryOverride: tempRoot.appendingPathComponent("CompactParityMem", isDirectory: true)
        )
        let origHIPAA = WorkspaceTools.isHIPAAModeEnabled
        let origPaths = WorkspaceTools.memoryPathsResolver
        let origClock = WorkspaceTools.memoryClock
        let origResolverFactory = WorkspaceTools.memoryCitationResolverFactory
        defer {
            WorkspaceTools.isHIPAAModeEnabled = origHIPAA
            WorkspaceTools.memoryPathsResolver = origPaths
            WorkspaceTools.memoryClock = origClock
            WorkspaceTools.memoryCitationResolverFactory = origResolverFactory
            MemoryQueryService.evictCachedReader(for: memoryPaths)
        }

        let now = Date(timeIntervalSince1970: 1_760_800_000)
        WorkspaceTools.isHIPAAModeEnabled = { false }
        WorkspaceTools.memoryPathsResolver = { _ in memoryPaths }
        WorkspaceTools.memoryClock = { now }
        WorkspaceTools.memoryCitationResolverFactory = { ds in
            ds.container.map { MemoryCitationResolver(container: $0, appSupportRoot: self.tempRoot) }
        }

        let transcriptURL = tempRoot.appendingPathComponent("compact-parity.refined.md")
        var lines: [String] = ["## Transcript", ""]
        for i in 0..<15 {
            lines.append("**Mina Patel** (00:\(String(format: "%02d", i)):05)")
            lines.append("Project Meridian compact JSON serialization test segment \(i) with enough detail to push right up to a tight packet budget limit.")
            lines.append("")
        }
        try lines.joined(separator: "\n").write(to: transcriptURL, atomically: true, encoding: .utf8)

        let meeting = MeetingEntry(
            id: UUID(),
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            customTitle: "Project Meridian Compact Parity",
            organizerName: "Mina Patel",
            attendeeNamesJSON: encodeJSONStringArray(["Mina Patel"]),
            attendeeEmailsJSON: encodeJSONStringArray(["mina@meridian.io"]),
            refinedTranscriptPath: transcriptURL.path,
            refinedTranscriptUpdatedAt: now.addingTimeInterval(-1800)
        )
        meeting.speakerAliases = ["participant:SPEAKER_0": "Mina Patel"]
        meeting.actionItems = (0..<10).map { i in
            MeetingActionItem(
                id: UUID(),
                text: "Meridian verification task \(i): confirm compact JSON wire parity",
                owner: "mina@meridian.io",
                dueDate: nil,
                isCompleted: false
            )
        }
        _ = await dataStore.save(meeting)

        let store = MemoryStore(paths: memoryPaths)
        let reconciler = MemoryReconciler(
            store: store,
            inventory: SwiftDataMemoryInventoryProvider(
                containerProvider: { await MainActor.run { dataStore.container } },
                appSupportRoot: tempRoot
            ),
            clock: { now }
        )
        _ = try await reconciler.reconcileNow()

        let server = LocalAPIServer(queryEngine: WorkspaceQueryEngine(dataStore: dataStore))
        server.start(port: 0)
        let deadline = Date().addingTimeInterval(5)
        while !server.isRunning && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(server.isRunning)
        defer { server.stop() }

        let port = server.port
        let tokenURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".resonant/api.token")
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Person brief: compare MCPTools output vs GET /v1/memory/person-brief vs POST /v1/tools/call
        let mcpPerson = await MCPTools.handle(
            tool: "get_person_brief",
            arguments: ["query": .string("mina@meridian.io"), "max_tokens": .int(1500)],
            dataStore: dataStore
        )
        let mcpPersonRaw = try XCTUnwrap(mcpPerson.content.first?.text)
        let mcpPersonObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(mcpPersonRaw.utf8)) as? [String: Any])
        let expectedPersonBytes = try XCTUnwrap(mcpPersonObj["serialized_bytes"] as? Int)
        XCTAssertEqual(mcpPersonRaw.utf8.count, expectedPersonBytes)
        XCTAssertLessThanOrEqual(expectedPersonBytes, 1500)
        XCTAssertFalse(mcpPersonRaw.contains("\n"))

        var personGetReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/memory/person-brief?query=mina@meridian.io&max_tokens=1500")!)
        personGetReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (pGetData, pGetResp) = try await URLSession.shared.data(for: personGetReq)
        XCTAssertEqual((pGetResp as? HTTPURLResponse)?.statusCode, 200)
        let pGetRaw = String(decoding: pGetData, as: UTF8.self)
        XCTAssertFalse(pGetRaw.contains("\n"), "LocalAPI /v1/memory/person-brief MUST NOT pretty-print")
        XCTAssertTrue(
            pGetRaw.contains("\"payload\":\(mcpPersonRaw)"),
            "Raw HTTP response body MUST embed exact byte-for-byte compact packet matching MCP & serialized_bytes"
        )

        var personCallReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/tools/call")!)
        personCallReq.httpMethod = "POST"
        personCallReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        personCallReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        personCallReq.httpBody = Data("{\"name\":\"get_person_brief\",\"arguments\":{\"query\":\"mina@meridian.io\",\"max_tokens\":1500}}".utf8)
        let (pCallData, pCallResp) = try await URLSession.shared.data(for: personCallReq)
        XCTAssertEqual((pCallResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(pCallData, pGetData, "POST /v1/tools/call and GET /v1/memory/person-brief MUST emit identical compact bytes")

        // 2. Topic context: compare MCPTools output vs GET /v1/memory/topic-context vs POST /v1/tools/call
        let mcpTopic = await MCPTools.handle(
            tool: "get_topic_context",
            arguments: ["query": .string("Meridian"), "max_tokens": .int(1500)],
            dataStore: dataStore
        )
        let mcpTopicRaw = try XCTUnwrap(mcpTopic.content.first?.text)
        let mcpTopicObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(mcpTopicRaw.utf8)) as? [String: Any])
        let expectedTopicBytes = try XCTUnwrap(mcpTopicObj["serialized_bytes"] as? Int)
        XCTAssertEqual(mcpTopicRaw.utf8.count, expectedTopicBytes)
        XCTAssertLessThanOrEqual(expectedTopicBytes, 1500)
        XCTAssertFalse(mcpTopicRaw.contains("\n"))

        var topicGetReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/memory/topic-context?query=Meridian&max_tokens=1500")!)
        topicGetReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (tGetData, tGetResp) = try await URLSession.shared.data(for: topicGetReq)
        XCTAssertEqual((tGetResp as? HTTPURLResponse)?.statusCode, 200)
        let tGetRaw = String(decoding: tGetData, as: UTF8.self)
        XCTAssertFalse(tGetRaw.contains("\n"), "LocalAPI /v1/memory/topic-context MUST NOT pretty-print")
        XCTAssertTrue(
            tGetRaw.contains("\"payload\":\(mcpTopicRaw)"),
            "Raw HTTP response body MUST embed exact byte-for-byte compact topic packet matching MCP & serialized_bytes"
        )

        var topicCallReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/tools/call")!)
        topicCallReq.httpMethod = "POST"
        topicCallReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        topicCallReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        topicCallReq.httpBody = Data("{\"name\":\"get_topic_context\",\"arguments\":{\"query\":\"Meridian\",\"max_tokens\":1500}}".utf8)
        let (tCallData, tCallResp) = try await URLSession.shared.data(for: topicCallReq)
        XCTAssertEqual((tCallResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(tCallData, tGetData, "POST /v1/tools/call and GET /v1/memory/topic-context MUST emit identical compact bytes")

        await reconciler.shutdown()
    }

    // MARK: - 18. Round 3 P1-2: Partial deleteAll() Failure Still Refreshes or Fences Memory

    func testPartialDeleteAllFailureStillRefreshesAndRevokesVaultEmail() async throws {
        let paths = makeIsolatedPaths(name: "P1PartialDeleteAll")
        let vaultRoot = tempRoot.appendingPathComponent("PartialDeleteAllVault", isDirectory: true)
        let vault = MeetingVoiceprintVault(rootURL: vaultRoot)
        let store = MemoryStore(paths: paths, voiceprintVault: vault)
        let now = Date(timeIntervalSince1970: 1_760_900_000)
        let meetingID = UUID()

        var emb = Array(repeating: Float(0), count: MeetingVoiceprintVault.embeddingDimension)
        emb[5] = 1.0
        try vault.saveMeetingClusterEmbeddings(
            [
                MeetingVoiceprintVault.MeetingClusterEmbedding(
                    storageKey: "participant:SPEAKER_0",
                    embedding: emb,
                    cleanSpeechSeconds: 18.0
                )
            ],
            meetingID: meetingID,
            now: now
        )
        _ = try vault.enrollOrUpdate(
            displayName: "Nadia",
            email: "nadia@acme.com",
            embedding: emb,
            speechSeconds: 18.0,
            sourceMeetingID: meetingID,
            now: now
        )

        let meeting = MemorySourceSnapshot.MeetingSnapshot(
            id: meetingID,
            displayTitle: "Partial Reset Security Check",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: ["participant:SPEAKER_0": "Nadia"],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Nadia** (00:00:10)\nConfirmed partial vault deletion safety.",
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )
        let snapshots: [MemorySourceSnapshot] = [.meeting(meeting)]
        _ = try await store.upsertSourcesBatch(snapshots.map { $0.buildIndexedPayload() })
        try await store.markReconciled(at: now)

        let reconciler = MemoryReconciler(
            store: store,
            inventory: StaticMemoryInventoryProvider(snapshots: snapshots),
            clock: { now }
        )
        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: snapshots)

        // Initially nadia@acme.com resolves via voiceprint_verified.
        let beforeReset = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(beforeReset.status, .ready)
        XCTAssertEqual(beforeReset.resolutionStatus, .resolved)
        XCTAssertEqual(beforeReset.person?.entityID, "person:email:nadia@acme.com")

        // Make `meeting-clusters/` unwritable (0o500) so `deleteAll()` succeeds removing
        // `speaker-voiceprints.json` FIRST and then THROWS while deleting `meeting-clusters/<id>.json`!
        let clustersDir = vaultRoot.appendingPathComponent("meeting-clusters", isDirectory: true)
        let vaultFile = vaultRoot.appendingPathComponent("speaker-voiceprints.json", isDirectory: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: vaultFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: clustersDir.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: clustersDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: clustersDir.path)
        }

        var didThrow = false
        do {
            _ = try await reconciler.resetVoiceprints(vault: vault)
        } catch {
            didThrow = true
        }
        XCTAssertTrue(didThrow, "resetVoiceprints MUST propagate the partial deleteAll() error")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: vaultFile.path),
            "Test precondition: speaker-voiceprints.json must have been deleted before cluster deletion threw"
        )

        // Even though deleteAll() threw, memory MUST have refreshed and MUST NOT serve nadia@acme.com!
        let afterPartialFailure = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(afterPartialFailure.resolutionStatus, .noMatches, "Deleted vault email link MUST NOT remain readable after partial deleteAll() throw")
        XCTAssertNil(afterPartialFailure.person)

        // Restore permissions and also verify the double-fault case (partial deleteAll() throw + refresh failure -> fenced .stale!).
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: clustersDir.path)
        _ = try vault.enrollOrUpdate(
            displayName: "Nadia",
            email: "nadia@acme.com",
            embedding: emb,
            speechSeconds: 18.0,
            sourceMeetingID: meetingID,
            now: now
        )
        try await reconciler.refreshResolvedEntities(fenceStaleOnFailure: true)
        let reEnrolled = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(reEnrolled.resolutionStatus, .resolved)

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: clustersDir.path)
        await store.setBeforeRefreshResolvedEntitiesForTesting {
            throw MemoryDatabaseError.sqliteError(code: 5, message: "Injected double-fault refresh error")
        }
        defer {
            Task { await store.setBeforeRefreshResolvedEntitiesForTesting(nil) }
        }
        var didThrowDoubleFault = false
        do {
            _ = try await reconciler.resetVoiceprints(vault: vault)
        } catch {
            didThrowDoubleFault = true
        }
        XCTAssertTrue(didThrowDoubleFault)

        let afterDoubleFault = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(afterDoubleFault.status, .stale, "Double-fault partial deleteAll() + failed refresh MUST fence readers .stale")
        XCTAssertNil(afterDoubleFault.person)

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 19. Round 3 P1-3: Same-Meeting Homonym Speakers Never Receive voiceprint_verified Email

    func testSameMeetingHomonymSpeakersDoNotReceiveVoiceprintVerifiedEmail() async throws {
        let paths = makeIsolatedPaths(name: "P1SameMeetingHomonyms")
        let vaultRoot = tempRoot.appendingPathComponent("SameMeetingHomonymsVault", isDirectory: true)
        let vault = MeetingVoiceprintVault(rootURL: vaultRoot)
        let store = MemoryStore(paths: paths, voiceprintVault: vault)
        let now = Date(timeIntervalSince1970: 1_760_910_000)
        let meetingID = UUID()

        var emb = Array(repeating: Float(0), count: MeetingVoiceprintVault.embeddingDimension)
        emb[9] = 1.0
        _ = try vault.enrollOrUpdate(
            displayName: "Jordan Lee",
            email: "jordan@acme.com",
            embedding: emb,
            speechSeconds: 20.0,
            sourceMeetingID: meetingID,
            now: now
        )

        // Single meeting with TWO distinct speaker keys (`participant:SPEAKER_1` and `participant:SPEAKER_2`)
        // BOTH labeled "Jordan Lee", and ONE enrolled vault contributor "Jordan Lee" (jordan@acme.com).
        let transcript = """
        ## Transcript

        **Jordan Lee** (00:00:05) <!-- speaker:participant:SPEAKER_1 -->
        First Jordan speaking about backend migration.

        **Jordan Lee** (00:00:25) <!-- speaker:participant:SPEAKER_2 -->
        Second Jordan speaking about frontend rollout.
        """
        let meeting = MemorySourceSnapshot.MeetingSnapshot(
            id: meetingID,
            displayTitle: "Two Jordans Sync",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [
                "participant:SPEAKER_1": "Jordan Lee",
                "participant:SPEAKER_2": "Jordan Lee",
            ],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: transcript,
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )
        let snapshot = MemorySourceSnapshot.meeting(meeting)
        let payload = snapshot.buildIndexedPayload()

        // Confirm payload emitted two distinct speaker mentions with the same display name.
        let speakerMentions = payload.mentions.filter { $0.role == "speaker" }
        XCTAssertEqual(Set(speakerMentions.map(\.rawKey)), ["participant:SPEAKER_1", "participant:SPEAKER_2"])
        XCTAssertEqual(speakerMentions.map(\.displayName), ["Jordan Lee", "Jordan Lee"])

        // 1. Direct resolver assertion: NEITHER speaker gets voiceprint_verified or merges into jordan@acme.com!
        let directMentions = speakerMentions.enumerated().map { idx, m in
            MemoryIdentityResolver.MentionInput(
                mentionID: Int64(idx + 1),
                sourceType: .meeting,
                sourceID: meetingID.uuidString.lowercased(),
                entityKind: m.entityKind,
                rawKey: m.rawKey,
                keyOrigin: m.keyOrigin,
                displayName: m.displayName,
                email: m.email,
                domain: m.domain,
                role: m.role,
                seenAt: now
            )
        }
        let resolved = MemoryIdentityResolver.resolve(
            mentions: directMentions,
            claims: [],
            voiceprints: vault.loadAllVoiceprints(),
            overrides: MemoryOverrides()
        )
        XCTAssertFalse(
            resolved.entities.contains(where: { $0.entityID == "person:email:jordan@acme.com" || $0.email == "jordan@acme.com" }),
            "Same-meeting homonym speakers MUST NOT merge into jordan@acme.com"
        )
        for entity in resolved.entities {
            XCTAssertNotEqual(entity.primaryKeyOrigin, MemoryKeyOrigin.voiceprintVerified)
            XCTAssertFalse(
                entity.aliases.contains(where: { $0.keyOrigin == MemoryKeyOrigin.voiceprintVerified }),
                "Neither same-meeting homonym speaker may receive voiceprint_verified"
            )
        }

        // 2. End-to-end MemoryStore + MemoryQueryService assertion:
        _ = try await store.upsertSource(payload)
        try await store.markReconciled(at: now)
        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: [snapshot])

        let emailBrief = await query.getPersonBrief(query: "jordan@acme.com", citationResolver: resolver)
        XCTAssertEqual(emailBrief.resolutionStatus, .noMatches, "jordan@acme.com MUST NOT be assigned to same-meeting homonym speakers")
        XCTAssertNil(emailBrief.person)

        let nameBrief = await query.getPersonBrief(query: "Jordan Lee", citationResolver: resolver)
        XCTAssertEqual(nameBrief.resolutionStatus, .resolved)
        XCTAssertEqual(nameBrief.person?.entityID, "person:name:jordan lee")
        XCTAssertNil(nameBrief.person?.email)
        XCTAssertNotEqual(nameBrief.person?.primaryKeyOrigin, MemoryKeyOrigin.voiceprintVerified)

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()

        // 3. Round 4 P1-1: Legacy marker-less transcript (NO `<!-- speaker:... -->` markers) where
        //    `speakerAliases` maps TWO distinct speaker keys to "Jordan Lee":
        //    Reverse lookup drops the duplicate alias so both turns parse as `named:jordan lee`.
        //    Projection MUST preserve that ambiguity explicitly so `get_person_brief("jordan@acme.com")`
        //    STILL returns `.noMatches` and never auto-attaches to an email entity!
        let markerlessPaths = makeIsolatedPaths(name: "P1MarkerlessHomonyms")
        let markerlessVaultRoot = tempRoot.appendingPathComponent("MarkerlessHomonymsVault", isDirectory: true)
        let markerlessVault = MeetingVoiceprintVault(rootURL: markerlessVaultRoot)
        let markerlessStore = MemoryStore(paths: markerlessPaths, voiceprintVault: markerlessVault)
        let markerlessMeetingID = UUID()

        _ = try markerlessVault.enrollOrUpdate(
            displayName: "Jordan Lee",
            email: "jordan@acme.com",
            embedding: emb,
            speechSeconds: 20.0,
            sourceMeetingID: markerlessMeetingID,
            now: now
        )

        let markerlessTranscript = """
        ## Transcript

        **Jordan Lee** (00:00:05)
        First Jordan speaking without explicit HTML speaker marker.

        **Jordan Lee** (00:00:25)
        Second Jordan speaking without explicit HTML speaker marker.
        """
        let markerlessMeeting = MemorySourceSnapshot.MeetingSnapshot(
            id: markerlessMeetingID,
            displayTitle: "Legacy Markerless Two Jordans Sync",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [
                "participant:SPEAKER_1": "Jordan Lee",
                "participant:SPEAKER_2": "Jordan Lee",
            ],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: markerlessTranscript,
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )
        let markerlessSnapshot = MemorySourceSnapshot.meeting(markerlessMeeting)
        let markerlessPayload = markerlessSnapshot.buildIndexedPayload()

        let markerlessSpeakerMentions = markerlessPayload.mentions.filter { $0.role == "speaker" }
        XCTAssertEqual(markerlessSpeakerMentions.count, 1)
        XCTAssertEqual(markerlessSpeakerMentions[0].rawKey, "named:jordan lee")
        XCTAssertEqual(
            markerlessSpeakerMentions[0].keyOrigin,
            MemorySourceSnapshotBuilder.ambiguousSpeakerNameKeyOrigin,
            "Duplicate speakerAliases on marker-less transcript MUST emit ambiguous_speaker_name origin"
        )

        _ = try await markerlessStore.upsertSource(markerlessPayload)
        try await markerlessStore.markReconciled(at: now)
        let markerlessQuery = MemoryQueryService(paths: markerlessPaths, clock: { now })
        let markerlessResolver = makeCitationResolver(for: [markerlessSnapshot])

        let markerlessEmailBrief = await markerlessQuery.getPersonBrief(
            query: "jordan@acme.com",
            citationResolver: markerlessResolver
        )
        XCTAssertEqual(markerlessEmailBrief.status, .ready)
        XCTAssertEqual(
            markerlessEmailBrief.resolutionStatus,
            .noMatches,
            "Marker-less transcript with duplicate speakerAliases MUST NOT match vault email jordan@acme.com"
        )
        XCTAssertNil(markerlessEmailBrief.person)

        // Also confirm the ambiguous marker-less speaker does NOT auto-attach to an email attendee from another meeting!
        let emailMeeting = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "One-on-One with Jordan",
            startedAt: now.addingTimeInterval(-900),
            endedAt: now.addingTimeInterval(-300),
            detectedApp: "Zoom",
            organizerName: "Jordan Lee",
            attendeeNames: ["Jordan Lee"],
            attendeeEmails: ["jordan@acme.com"],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:05)\nDiscussed Q4 milestones with Jordan.",
            sourceUpdatedAt: now.addingTimeInterval(-300)
        )
        let emailMeetingSnap = MemorySourceSnapshot.meeting(emailMeeting)
        _ = try await markerlessStore.upsertSource(emailMeetingSnap.buildIndexedPayload())
        try await markerlessStore.markReconciled(at: now)

        let combinedResolver = makeCitationResolver(for: [markerlessSnapshot, emailMeetingSnap])
        let emailBriefWithOtherMeeting = await markerlessQuery.getPersonBrief(
            query: "jordan@acme.com",
            citationResolver: combinedResolver
        )
        XCTAssertEqual(emailBriefWithOtherMeeting.resolutionStatus, .resolved)
        XCTAssertEqual(
            emailBriefWithOtherMeeting.person?.sourceCount,
            1,
            "Ambiguous marker-less speaker MUST NOT auto-attach to person:email:jordan@acme.com"
        )
        XCTAssertFalse(
            emailBriefWithOtherMeeting.excerpts.contains(where: { $0.quote.contains("without explicit HTML speaker marker") }),
            "Ambiguous marker-less meeting excerpts MUST NOT leak into jordan@acme.com"
        )

        MemoryQueryService.evictCachedReader(for: markerlessPaths)
        await markerlessStore.checkpointAndClose()
    }

    // MARK: - 20. Round 3 P1-4: Email-Derived Fallback Display Names Excluded From Stage 2 Auto-Attachment

    func testEmailFallbackDisplayNameDoesNotAutoAttachNameOnlyOwner() async throws {
        let paths = makeIsolatedPaths(name: "P1NoFallbackAutoAttach")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_760_920_000)

        // Commitment 1 owned by bare email `alex.lee@example.com` (NO explicit human display name in any source)
        // Commitment 2 owned by bare name `"Alex Lee"`
        let m1 = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Vendor Review",
            startedAt: now.addingTimeInterval(-7200),
            endedAt: now.addingTimeInterval(-6000),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(
                    id: UUID(),
                    text: "Send security questionnaire to external vendor",
                    owner: "alex.lee@example.com",
                    dueDate: nil,
                    isCompleted: false
                )
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:05)\nExternal vendor follow-up logged.",
            sourceUpdatedAt: now.addingTimeInterval(-6000)
        )
        let m2 = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Internal Design Sync",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-2400),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(
                    id: UUID(),
                    text: "Finalize design token specs",
                    owner: "Alex Lee",
                    dueDate: nil,
                    isCompleted: false
                )
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:05)\nDesign token specs assigned.",
            sourceUpdatedAt: now.addingTimeInterval(-2400)
        )

        let snapshots: [MemorySourceSnapshot] = [.meeting(m1), .meeting(m2)]
        _ = try await store.upsertSourcesBatch(snapshots.map { $0.buildIndexedPayload() })
        try await store.markReconciled(at: now)

        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: snapshots)

        // Before any durable merge override: MUST remain TWO separate entities!
        let emailBriefBefore = await query.getPersonBrief(
            query: "",
            entityId: "person:email:alex.lee@example.com",
            citationResolver: resolver
        )
        XCTAssertEqual(emailBriefBefore.resolutionStatus, .resolved)
        XCTAssertEqual(emailBriefBefore.person?.entityID, "person:email:alex.lee@example.com")
        XCTAssertEqual(
            Set(emailBriefBefore.commitments.map(\.text)),
            ["Send security questionnaire to external vendor"],
            "Email-derived fallback display name 'Alex Lee' MUST NOT auto-attach unrelated name-only 'Alex Lee'"
        )

        let nameBriefBefore = await query.getPersonBrief(
            query: "",
            entityId: "person:name:alex lee",
            citationResolver: resolver
        )
        XCTAssertEqual(nameBriefBefore.resolutionStatus, .resolved)
        XCTAssertEqual(nameBriefBefore.person?.entityID, "person:name:alex lee")
        XCTAssertNil(nameBriefBefore.person?.email)
        XCTAssertEqual(
            Set(nameBriefBefore.commitments.map(\.text)),
            ["Finalize design token specs"]
        )

        // After adding an explicit durable merge override -> NOW they consolidate cleanly!
        try await store.addMergeOverride(
            aliasKey: "name:alex lee",
            canonicalKey: "email:alex.lee@example.com",
            now: now
        )
        let emailBriefAfter = await query.getPersonBrief(
            query: "",
            entityId: "person:email:alex.lee@example.com",
            citationResolver: resolver
        )
        XCTAssertEqual(emailBriefAfter.resolutionStatus, .resolved)
        XCTAssertEqual(
            Set(emailBriefAfter.commitments.map(\.text)),
            [
                "Send security questionnaire to external vendor",
                "Finalize design token specs",
            ],
            "Explicit durable merge override must consolidate both commitments"
        )

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 21. Round 3 P1-6: Topic Packer Finishes Both Verified Evidence Loops Before Optional Metadata

    func testTopicPackerAdmitsSecondVerifiedCitationBeforeOptionalRelatedPeople() async throws {
        let paths = makeIsolatedPaths(name: "P1TopicSecondCitationFirst")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_760_930_000)

        let meeting = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Quantum Cutover",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: "Elena Vance",
            attendeeNames: ["Elena Vance"],
            attendeeEmails: ["elena@quantum.io"],
            speakerAliases: ["participant:SPEAKER_0": "Elena Vance"],
            userNotes: "Tracking #quantum-cutover readiness.",
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(
                    id: UUID(),
                    text: "Quantum cutover step 1: validate primary database replication lag",
                    owner: "elena@quantum.io",
                    dueDate: nil,
                    isCompleted: false
                ),
                MeetingActionItem(
                    id: UUID(),
                    text: "Quantum cutover step 2: flip edge traffic routing rules",
                    owner: "elena@quantum.io",
                    dueDate: nil,
                    isCompleted: false
                ),
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Elena Vance** (00:00:10)\nQuantum cutover rehearsal passed.",
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )
        let snapshot = MemorySourceSnapshot.meeting(meeting)
        _ = try await store.upsertSource(snapshot.buildIndexedPayload())
        try await store.markReconciled(at: now)

        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: [snapshot])

        // Sweep budgets in 25-byte increments to find the exact tight budget window where
        // 2+ verified cited items fit ONLY when optional `related_people` is omitted!
        // Under the old buggy packer (which admitted `matched_entities` + `related_people`
        // after only 1 commitment & 1 excerpt), `related_people` displaced the 2nd verified citation.
        var verifiedWindowBudget: Int?
        var verifiedWindowResponse: MemoryTopicContextResponse?
        for candidateBudget in stride(from: 1200, through: 2000, by: 25) {
            let resp = await query.getTopicContext(
                query: "quantum-cutover",
                maxTokens: candidateBudget,
                citationResolver: resolver
            )
            if resp.commitments.count >= 2 && resp.relatedPeople.isEmpty {
                verifiedWindowBudget = candidateBudget
                verifiedWindowResponse = resp
                break
            }
        }

        let tightBudget = try XCTUnwrap(
            verifiedWindowBudget,
            "Expected a tight budget where BOTH verified cited commitments fit while optional related_people is omitted"
        )
        let tightResp = try XCTUnwrap(verifiedWindowResponse)
        let tightData = MemoryContextPacketSerializer.encodeCompactJSON(MemoryContextPacketSerializer.jsonValue(for: tightResp))

        XCTAssertEqual(tightResp.resolutionStatus, .resolved)
        XCTAssertEqual(tightResp.commitments.count, 2, "BOTH verified cited commitments MUST be admitted before optional related_people at budget=\(tightBudget)")
        XCTAssertTrue(tightResp.relatedPeople.isEmpty, "Optional related_people MUST be omitted when budget is consumed by verified cited evidence")
        XCTAssertLessThanOrEqual(tightData.count, tightResp.budget.budgetBytes)
        XCTAssertEqual(tightResp.budget.serializedBytes, tightData.count)
        for item in tightResp.commitments {
            if case .valid = await resolver.verify(item.citation) {} else {
                XCTFail("Both verified commitments MUST keep intact live-verifiable citations")
            }
        }
        for excerpt in tightResp.excerpts {
            if case .valid = await resolver.verify(excerpt.citation) {} else {
                XCTFail("Verified excerpts MUST keep intact live-verifiable citations")
            }
        }

        // Also confirm that with plenty of headroom (e.g. limit: 1, maxTokens: 2000), related_people IS present
        // (proving the fixture actually has a related_people entry that was legitimately deferred!).
        let spaciousResp = await query.getTopicContext(
            query: "quantum-cutover",
            maxTokens: 2000,
            limit: 1,
            citationResolver: resolver
        )
        XCTAssertTrue(
            spaciousResp.relatedPeople.contains(where: { $0.entityID == "person:email:elena@quantum.io" }),
            "Fixture precondition: topic must have a related_people entry when budget headroom remains"
        )

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    // MARK: - 22. Round 4 P1-2: Identity Resolver Versioning Fences Older Ready v2 Databases Until Refreshed

    func testLegacyV2DatabaseWithoutIdentityResolverVersionFencesStaleAndRefreshesOnUnchangedReconcile() async throws {
        let paths = makeIsolatedPaths(name: "P1IdentityResolverVersion")
        let vaultRoot = tempRoot.appendingPathComponent("IdentityResolverVersionVault", isDirectory: true)
        let vault = MeetingVoiceprintVault(rootURL: vaultRoot)
        let now = Date(timeIntervalSince1970: 1_760_940_000)

        let meeting1ID = UUID()
        let meeting2ID = UUID()
        let m1 = MemorySourceSnapshot.MeetingSnapshot(
            id: meeting1ID,
            displayTitle: "Vendor Review",
            startedAt: now.addingTimeInterval(-7200),
            endedAt: now.addingTimeInterval(-6000),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(
                    id: UUID(),
                    text: "Send security questionnaire to vendor",
                    owner: "alex.lee@example.com",
                    dueDate: nil,
                    isCompleted: false
                )
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:05)\nExternal vendor follow-up logged.",
            sourceUpdatedAt: now.addingTimeInterval(-6000)
        )
        let m2 = MemorySourceSnapshot.MeetingSnapshot(
            id: meeting2ID,
            displayTitle: "Internal Design Sync",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-2400),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(
                    id: UUID(),
                    text: "Finalize design token specs",
                    owner: "Alex Lee",
                    dueDate: nil,
                    isCompleted: false
                )
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**You** (00:00:05)\nDesign token specs assigned.",
            sourceUpdatedAt: now.addingTimeInterval(-2400)
        )
        let snapshots: [MemorySourceSnapshot] = [.meeting(m1), .meeting(m2)]

        // 1. Seed a real ready v2 database using current extractorVersion, then simulate a pre-Round-3
        //    ready v2 database on disk: delete `identity_resolver_version`, omit `identity_refresh_required`,
        //    and inject a false pre-Round-3 fallback-name merge linking `"Alex Lee"` into `alex.lee@example.com`!
        let seedStore = MemoryStore(paths: paths, voiceprintVault: vault)
        _ = try await seedStore.upsertSourcesBatch(snapshots.map { $0.buildIndexedPayload() })
        try await seedStore.markReconciled(at: now)
        await seedStore.checkpointAndClose()

        do {
            let rawDB = try MemorySQLiteDatabase(url: paths.databaseURL, mode: .readWrite, paths: paths)
            try rawDB.inWriteTransaction {
                try rawDB.execute("DELETE FROM meta WHERE key IN ('identity_resolver_version', 'identity_refresh_required');")
                try rawDB.writeMetaValue(MemoryIndexState.ready.rawValue, forKey: "state")
                try rawDB.execute("DELETE FROM resolved_entities WHERE entity_id = 'person:name:alex lee';")
                try rawDB.execute(
                    "UPDATE claim_observations SET owner_entity_id = 'person:email:alex.lee@example.com' WHERE owner_raw_key = 'name:alex lee';"
                )
            }
            _ = try? rawDB.walCheckpointTruncate()
            rawDB.close()
        }

        let resolver = makeCitationResolver(for: snapshots)
        let query = MemoryQueryService(paths: paths, clock: { now })

        // 2. BEFORE reconciliation: read-only `get_person_brief` MUST see `.stale` (NEVER `.ready` with the false merge!).
        let staleBeforeReconcile = await query.getPersonBrief(
            query: "alex.lee@example.com",
            citationResolver: resolver
        )
        XCTAssertEqual(staleBeforeReconcile.status, .stale, "Ready v2 DB lacking identity_resolver_version MUST be fenced .stale")
        XCTAssertEqual(staleBeforeReconcile.resolutionStatus, .unavailable)
        XCTAssertNil(staleBeforeReconcile.person)
        XCTAssertTrue(staleBeforeReconcile.commitments.isEmpty)

        // 3. Reopen writer & run an UNCHANGED `reconcileNow()` (0 upserts, 0 deletes).
        //    First verify that if identity re-materialization throws, state stays `.stale`!
        let upgradedStore = MemoryStore(paths: paths, voiceprintVault: vault)
        let reconciler = MemoryReconciler(
            store: upgradedStore,
            inventory: StaticMemoryInventoryProvider(snapshots: snapshots),
            clock: { now.addingTimeInterval(60) }
        )

        await upgradedStore.setBeforeRefreshResolvedEntitiesForTesting {
            throw MemoryDatabaseError.sqliteError(code: 5, message: "Injected upgrade materialization failure")
        }
        var didThrowUpgrade = false
        do {
            _ = try await reconciler.reconcileNow()
        } catch {
            didThrowUpgrade = true
        }
        XCTAssertTrue(didThrowUpgrade, "Unchanged reconcileNow() MUST fail if identity materialization fails on outdated identity_resolver_version")
        let stillStaleAfterFailedUpgrade = await query.getPersonBrief(
            query: "alex.lee@example.com",
            citationResolver: resolver
        )
        XCTAssertEqual(stillStaleAfterFailedUpgrade.status, .stale)
        XCTAssertNil(stillStaleAfterFailedUpgrade.person)

        // Now allow materialization to succeed on an unchanged reconcile!
        await upgradedStore.setBeforeRefreshResolvedEntitiesForTesting(nil)
        let report = try await reconciler.reconcileNow()
        XCTAssertNil(report.skippedReason)
        XCTAssertEqual(report.upsertedCount, 0, "Inventory was unchanged; upgrade must materialize inside markReconciled")
        XCTAssertEqual(report.deletedCount, 0)

        // 4. Verify `identity_resolver_version == 2`, state is `.ready`, and the false merge is GONE!
        let roCheck = try MemorySQLiteDatabase(url: paths.databaseURL, mode: .readOnly, paths: paths)
        let storedIdentityVer = try roCheck.readMetaValue(forKey: "identity_resolver_version")
        roCheck.close()
        XCTAssertEqual(storedIdentityVer, "\(MemorySchemaConstants.identityResolverVersion)")
        XCTAssertEqual(MemorySchemaConstants.identityResolverVersion, 2)

        let readyEmailBrief = await query.getPersonBrief(
            query: "",
            entityId: "person:email:alex.lee@example.com",
            citationResolver: resolver
        )
        XCTAssertEqual(readyEmailBrief.status, .ready)
        XCTAssertEqual(readyEmailBrief.resolutionStatus, .resolved)
        XCTAssertEqual(
            Set(readyEmailBrief.commitments.map(\.text)),
            ["Send security questionnaire to vendor"],
            "False fallback-name link MUST be purged by unchanged reconcile upgrade"
        )

        let readyNameBrief = await query.getPersonBrief(
            query: "",
            entityId: "person:name:alex lee",
            citationResolver: resolver
        )
        XCTAssertEqual(readyNameBrief.status, .ready)
        XCTAssertEqual(readyNameBrief.resolutionStatus, .resolved)
        XCTAssertEqual(Set(readyNameBrief.commitments.map(\.text)), ["Finalize design token specs"])

        // 5. Also verify `identity_resolver_version = 1` (older numeric version) is similarly fenced `.stale` until refreshed!
        await upgradedStore.checkpointAndClose()
        do {
            let rawDB = try MemorySQLiteDatabase(url: paths.databaseURL, mode: .readWrite, paths: paths)
            try rawDB.inWriteTransaction {
                try rawDB.writeMetaValue("1", forKey: "identity_resolver_version")
                try rawDB.writeMetaValue(MemoryIndexState.ready.rawValue, forKey: "state")
            }
            _ = try? rawDB.walCheckpointTruncate()
            rawDB.close()
        }
        let staleV1 = await query.getPersonBrief(query: "alex.lee@example.com", citationResolver: resolver)
        XCTAssertEqual(staleV1.status, .stale, "identity_resolver_version=1 MUST also be fenced .stale")

        let reportV1 = try await reconciler.reconcileNow()
        XCTAssertNil(reportV1.skippedReason)
        XCTAssertEqual(reportV1.upsertedCount, 0)
        let readyAfterV1 = await query.getPersonBrief(query: "alex.lee@example.com", citationResolver: resolver)
        XCTAssertEqual(readyAfterV1.status, .ready)
        XCTAssertEqual(readyAfterV1.resolutionStatus, .resolved)

        MemoryQueryService.evictCachedReader(for: paths)
        await upgradedStore.checkpointAndClose()
    }

    // MARK: - 23. Round 4 P1-3: Quiesce -> Voiceprint Reset -> Aborted Workspace Clear Never Re-Exposes Revoked Voiceprint

    func testQuiesceVoiceprintResetAndAbortedWorkspaceClearNeverReexposeRevokedVoiceprint() async throws {
        let paths = makeIsolatedPaths(name: "P1QuiesceAbortVoiceprint")
        let vaultRoot = tempRoot.appendingPathComponent("QuiesceAbortVault", isDirectory: true)
        let vault = MeetingVoiceprintVault(rootURL: vaultRoot)
        let store = MemoryStore(paths: paths, voiceprintVault: vault)
        let now = Date(timeIntervalSince1970: 1_760_950_000)

        let meetingID = UUID()
        var emb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        emb[4] = 1.0
        _ = try vault.enrollOrUpdate(
            displayName: "Nadia",
            email: "nadia@acme.com",
            embedding: emb,
            speechSeconds: 16.0,
            sourceMeetingID: meetingID,
            now: now
        )

        let meeting = MemorySourceSnapshot.MeetingSnapshot(
            id: meetingID,
            displayTitle: "Quiesce Safety Review",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: ["participant:SPEAKER_0": "Nadia"],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "**Nadia** (00:00:10)\nVerifying quiesce abort voiceprint revocation safety.",
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )
        let snapshots: [MemorySourceSnapshot] = [.meeting(meeting)]
        _ = try await store.upsertSourcesBatch(snapshots.map { $0.buildIndexedPayload() })
        try await store.markReconciled(at: now)

        let reconciler = MemoryReconciler(
            store: store,
            inventory: StaticMemoryInventoryProvider(snapshots: snapshots),
            clock: { now }
        )
        let query = MemoryQueryService(paths: paths, clock: { now })
        let resolver = makeCitationResolver(for: snapshots)

        // Precondition: nadia@acme.com resolves via voiceprint_verified.
        let initialBrief = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(initialBrief.status, .ready)
        XCTAssertEqual(initialBrief.resolutionStatus, .resolved)
        XCTAssertEqual(initialBrief.person?.entityID, "person:email:nadia@acme.com")

        // (a) Belt: Enter quiescence -> production resetVoiceprints & deleteVoiceprint MUST be rejected
        //     BEFORE mutating the vault!
        let quiesced1 = await reconciler.quiesceForWorkspaceClear()
        XCTAssertTrue(quiesced1)

        do {
            _ = try await reconciler.resetVoiceprints(vault: vault)
            XCTFail("resetVoiceprints MUST throw while workspace-clear quiescence is active")
        } catch let error as MemoryDatabaseError {
            XCTAssertEqual(error, .workspaceClearInProgress)
        }
        do {
            _ = try await reconciler.deleteVoiceprint(personKey: "nadia@acme.com", vault: vault)
            XCTFail("deleteVoiceprint MUST throw while workspace-clear quiescence is active")
        } catch let error as MemoryDatabaseError {
            XCTAssertEqual(error, .workspaceClearInProgress)
        }
        XCTAssertEqual(vault.voiceprintCount, 1, "Rejected voiceprint reset/delete MUST NOT mutate the vault")

        await reconciler.resumeAfterAbortedWorkspaceClear()
        let afterCleanAbort = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(afterCleanAbort.status, .ready)
        XCTAssertEqual(afterCleanAbort.resolutionStatus, .resolved)

        // (b) Suspenders: Even if the vault is mutated/deleted directly while quiesced and clear then ABORTS,
        //     abort recovery MUST detect the vault change and refresh identities BEFORE republishing `.ready`!
        let quiesced2 = await reconciler.quiesceForWorkspaceClear()
        XCTAssertTrue(quiesced2)

        try vault.deleteAll()
        XCTAssertEqual(vault.voiceprintCount, 0)

        await reconciler.resumeAfterAbortedWorkspaceClear()

        let afterDirectDeleteAbort = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(afterDirectDeleteAbort.status, .ready)
        XCTAssertEqual(
            afterDirectDeleteAbort.resolutionStatus,
            .noMatches,
            "Aborted workspace clear MUST refresh identities when vault changed during quiescence and NEVER re-expose revoked voiceprint"
        )
        XCTAssertNil(afterDirectDeleteAbort.person)

        // (c) Double-fault: Vault deleted directly while quiesced AND identity refresh fails during abort ->
        //     abort recovery MUST fence readers `.stale` (NEVER republishing `.ready` with revoked voiceprint)!
        _ = try vault.enrollOrUpdate(
            displayName: "Nadia",
            email: "nadia@acme.com",
            embedding: emb,
            speechSeconds: 16.0,
            sourceMeetingID: meetingID,
            now: now
        )
        try await reconciler.refreshResolvedEntities(fenceStaleOnFailure: true)
        let reEnrolled = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(reEnrolled.resolutionStatus, .resolved)

        let quiesced3 = await reconciler.quiesceForWorkspaceClear()
        XCTAssertTrue(quiesced3)

        try vault.deleteAll()
        await store.setBeforeRefreshResolvedEntitiesForTesting {
            throw MemoryDatabaseError.sqliteError(code: 5, message: "Injected abort-recovery refresh failure")
        }
        defer {
            Task { await store.setBeforeRefreshResolvedEntitiesForTesting(nil) }
        }

        await reconciler.resumeAfterAbortedWorkspaceClear()

        let afterFailedAbortRefresh = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(
            afterFailedAbortRefresh.status,
            .stale,
            "Aborted workspace clear MUST fence readers `.stale` when post-quiesce identity refresh fails"
        )
        XCTAssertEqual(afterFailedAbortRefresh.resolutionStatus, .unavailable)
        XCTAssertNil(afterFailedAbortRefresh.person)

        // Once the transient failure clears, unchanged reconcile refreshes and restores clean `.ready` (.noMatches)!
        await store.setBeforeRefreshResolvedEntitiesForTesting(nil)
        _ = try await reconciler.reconcileNow()
        let afterRecovery = await query.getPersonBrief(query: "nadia@acme.com", citationResolver: resolver)
        XCTAssertEqual(afterRecovery.status, .ready)
        XCTAssertEqual(afterRecovery.resolutionStatus, .noMatches)
        XCTAssertNil(afterRecovery.person)

        MemoryQueryService.evictCachedReader(for: paths)
        await reconciler.shutdown()
    }

    // MARK: - 24. Round 4 P1: Multi-Batch Legacy Extractor Upgrade Fences Marker-Less Homonym Until All Batches Complete

    #if DEBUG
    func testMultiBatchLegacyExtractorUpgradeFencesMarkerlessHomonymUntilAllBatchesComplete() async throws {
        let paths = makeIsolatedPaths(name: "P1MultiBatchLegacyUpgrade")
        let vaultRoot = tempRoot.appendingPathComponent("MultiBatchLegacyUpgradeVault", isDirectory: true)
        let vault = MeetingVoiceprintVault(rootURL: vaultRoot)
        let now = Date(timeIntervalSince1970: 1_760_960_000)

        // 1. Build 51 meetings:
        //    - Meetings 0..<50 sit in Batch 1 (batchSize = 50).
        //    - Meeting #51 (index 50) sits in Batch 2: a marker-less meeting with TWO distinct
        //      speaker keys both mapped to "Jordan Lee" in `speakerAliases`, and ONE sole vault
        //      contributor `jordan@acme.com` enrolled for that meeting.
        var snapshots: [MemorySourceSnapshot] = []
        snapshots.reserveCapacity(51)
        for i in 0..<50 {
            let started = now.addingTimeInterval(-Double((60 - i) * 3600))
            let ended = started.addingTimeInterval(1800)
            let fillerMeeting = MemorySourceSnapshot.MeetingSnapshot(
                id: UUID(),
                displayTitle: "Weekly Standup \(i)",
                startedAt: started,
                endedAt: ended,
                detectedApp: "Zoom",
                organizerName: nil,
                attendeeNames: [],
                attendeeEmails: [],
                speakerAliases: [:],
                userNotes: nil,
                postMeetingNotes: nil,
                actionItems: [],
                activeTranscriptKind: "refined",
                activeTranscriptContent: "**You** (00:00:05)\nRoutine standup checkpoint \(i).",
                sourceUpdatedAt: ended
            )
            snapshots.append(.meeting(fillerMeeting))
        }

        let homonymMeetingID = UUID()
        var emb = Array(repeating: Float(0), count: MeetingVoiceprintVault.embeddingDimension)
        emb[11] = 1.0
        _ = try vault.enrollOrUpdate(
            displayName: "Jordan Lee",
            email: "jordan@acme.com",
            embedding: emb,
            speechSeconds: 22.0,
            sourceMeetingID: homonymMeetingID,
            now: now
        )

        let markerlessTranscript = """
        ## Transcript

        **Jordan Lee** (00:00:05)
        First Jordan speaking about storage migration without HTML speaker marker.

        **Jordan Lee** (00:00:25)
        Second Jordan speaking about billing cutover without HTML speaker marker.
        """
        let homonymMeeting = MemorySourceSnapshot.MeetingSnapshot(
            id: homonymMeetingID,
            displayTitle: "Batch 2 Markerless Two Jordans Sync",
            startedAt: now.addingTimeInterval(-3600),
            endedAt: now.addingTimeInterval(-1800),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [
                "participant:SPEAKER_1": "Jordan Lee",
                "participant:SPEAKER_2": "Jordan Lee",
            ],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: markerlessTranscript,
            sourceUpdatedAt: now.addingTimeInterval(-1800)
        )
        let homonymSnapshot = MemorySourceSnapshot.meeting(homonymMeeting)
        snapshots.append(homonymSnapshot)
        XCTAssertEqual(snapshots.count, 51)

        // 2. Seed all 51 meetings on disk, then rewrite SQLite + sidecar to simulate a pre-upgrade
        //    extractor_version = 2 database where Meeting #51 still has its extractor-v2 `named:`
        //    mention WITHOUT the v3 `ambiguous_speaker_name` marker!
        let seedStore = MemoryStore(paths: paths, voiceprintVault: vault)
        _ = try await seedStore.upsertSourcesBatch(snapshots.map { $0.buildIndexedPayload() })
        try await seedStore.markReconciled(at: now)
        await seedStore.checkpointAndClose()

        let homonymIDString = homonymMeetingID.uuidString.lowercased()
        do {
            let rawDB = try MemorySQLiteDatabase(url: paths.databaseURL, mode: .readWrite, paths: paths)
            try rawDB.inWriteTransaction {
                try rawDB.execute("UPDATE sources SET extractor_version = 2;")
                try rawDB.execute(
                    """
                    UPDATE source_mentions
                    SET key_origin = ?
                    WHERE source_type = 'meeting'
                      AND source_id = ?
                      AND role = 'speaker'
                      AND raw_key = 'named:jordan lee';
                    """,
                    bindings: [.text(MemoryKeyOrigin.extractedName), .text(homonymIDString)]
                )
                try rawDB.execute("DELETE FROM meta WHERE key = 'identity_refresh_required';")
                try rawDB.writeMetaValue("2", forKey: "extractor_version")
                try rawDB.writeMetaValue("1", forKey: "identity_resolver_version")
                try rawDB.writeMetaValue(MemoryIndexState.ready.rawValue, forKey: "state")
            }
            _ = try? rawDB.walCheckpointTruncate()
            rawDB.close()
        }
        try paths.writeControlState(
            MemoryControlState(
                workspaceGeneration: 1,
                state: .ready,
                schemaVersion: MemorySchemaConstants.schemaVersion,
                extractorVersion: 2,
                lastReconciledAt: now.addingTimeInterval(-600),
                lastReconciledInventoryStartedAt: now.addingTimeInterval(-610),
                updatedAt: now.addingTimeInterval(-600)
            )
        )

        let resolver = makeCitationResolver(for: snapshots)
        let query = MemoryQueryService(paths: paths, clock: { now.addingTimeInterval(60) })

        // Precondition: BEFORE reconciliation starts, reads MUST already be fenced `.stale`.
        let preReconcileBrief = await query.getPersonBrief(
            query: "jordan@acme.com",
            citationResolver: resolver
        )
        XCTAssertEqual(preReconcileBrief.status, .stale)
        XCTAssertEqual(preReconcileBrief.resolutionStatus, .unavailable)
        XCTAssertNil(preReconcileBrief.person)
        XCTAssertEqual(query.status().state, .stale)

        // 3. Start multi-batch reconciliation and inspect state RIGHT AFTER Batch 1 commits
        //    (50 meetings upgraded to v3, Meeting #51 STILL at extractor_version = 2 with its
        //    legacy marker-less `named:jordan lee` mention), then stop between Batch 1 and Batch 2!
        let upgradeStore = MemoryStore(paths: paths, voiceprintVault: vault)
        let reconciler = MemoryReconciler(
            store: upgradeStore,
            inventory: StaticMemoryInventoryProvider(snapshots: snapshots),
            clock: { now.addingTimeInterval(60) }
        )

        let sawBatch1Hook = AtomicBoolBox()
        let batch1Anomaly = AtomicStringBox()
        await reconciler.setAfterUpsertBatchForTesting { batchIndex, upsertedSoFar, totalToUpsert in
            guard batchIndex == 0 else { return }
            sawBatch1Hook.set(true)
            if upsertedSoFar != 50 || totalToUpsert != 51 {
                batch1Anomaly.set("Unexpected batch-1 progress: \(upsertedSoFar)/\(totalToUpsert)")
            }

            // Confirm SQLite has 50 upgraded v3 rows and 1 remaining legacy v2 row (Meeting #51).
            let roMid = try MemorySQLiteDatabase(url: paths.databaseURL, mode: .readOnly, paths: paths)
            defer { roMid.close() }
            let remainingLegacy = try roMid.querySingle(
                "SELECT COUNT(*) FROM sources WHERE extractor_version < ?;",
                bindings: [.int(Int64(MemorySchemaConstants.extractorVersion))]
            ) { Int(MemorySQLiteDatabase.columnInt64($0, 0) ?? 0) } ?? -1
            if remainingLegacy != 1 {
                batch1Anomaly.set("Expected 1 legacy source after batch 1, found \(remainingLegacy)")
            }
            let midMetaState = try roMid.readMetaValue(forKey: "state")
            if midMetaState != MemoryIndexState.stale.rawValue {
                batch1Anomaly.set("Expected meta.state == stale after batch 1, got \(midMetaState ?? "nil")")
            }
            let midMetaExtractor = try roMid.readMetaValue(forKey: "extractor_version")
            if midMetaExtractor == "\(MemorySchemaConstants.extractorVersion)" {
                batch1Anomaly.set("meta.extractor_version was stamped current after batch 1 while legacy sources remain!")
            }
            let midMetaIdentity = try roMid.readMetaValue(forKey: "identity_resolver_version")
            if midMetaIdentity == "\(MemorySchemaConstants.identityResolverVersion)" {
                batch1Anomaly.set("meta.identity_resolver_version was stamped current after batch 1 while legacy sources remain!")
            }

            // Live read right after Batch 1 commits MUST return `.stale` (NEVER `.ready` with false match!).
            let midStatus = query.status()
            if midStatus.state != .stale {
                batch1Anomaly.set("memory_status() returned \(midStatus.state.rawValue) after batch 1 instead of stale")
            }
            let midBrief = await query.getPersonBrief(
                query: "jordan@acme.com",
                citationResolver: resolver
            )
            if midBrief.status != .stale || midBrief.resolutionStatus != .unavailable || midBrief.person != nil || !midBrief.excerpts.isEmpty {
                batch1Anomaly.set("get_person_brief exposed status=\(midBrief.status.rawValue) resolution=\(midBrief.resolutionStatus.rawValue) person=\(midBrief.person?.entityID ?? "nil") after batch 1!")
            }

            // Simulate reconciliation stopping/aborting right between Batch 1 and Batch 2.
            throw MemoryDatabaseError.sqliteError(code: SQLITE_INTERRUPT, message: "Simulated stop between batch 1 and batch 2")
        }

        var didInterruptBetweenBatches = false
        do {
            _ = try await reconciler.reconcileNow()
        } catch {
            didInterruptBetweenBatches = true
        }
        XCTAssertTrue(didInterruptBetweenBatches, "Reconciliation should stop at simulated batch-1 interruption")
        XCTAssertTrue(sawBatch1Hook.get(), "Expected batch-1 boundary hook to fire")
        XCTAssertNil(batch1Anomaly.get(), "Mid-upgrade batch-1 invariant violated: \(batch1Anomaly.get() ?? "")")

        // 4. Even after reconciliation stops between Batch 1 and Batch 2 and a brand-new reader
        //    connects (simulating a separate `--mcp` process), reads MUST stay `.stale`!
        MemoryQueryService.evictCachedReader(for: paths)
        let freshQuery = MemoryQueryService(paths: paths, clock: { now.addingTimeInterval(60) })
        XCTAssertEqual(freshQuery.status().state, .stale, "memory_status MUST stay .stale after incomplete multi-batch upgrade")

        let interruptedBrief = await freshQuery.getPersonBrief(
            query: "jordan@acme.com",
            citationResolver: resolver
        )
        XCTAssertEqual(interruptedBrief.status, .stale, "Stopped upgrade between batches MUST keep jordan@acme.com fenced .stale")
        XCTAssertEqual(interruptedBrief.resolutionStatus, .unavailable)
        XCTAssertNil(interruptedBrief.person)
        XCTAssertTrue(interruptedBrief.excerpts.isEmpty)
        XCTAssertTrue(interruptedBrief.commitments.isEmpty)

        // 5. Resume and let Batch 2 complete -> Meeting #51 is re-projected to extractor_version = 3
        //    with `ambiguous_speaker_name`, all 51 sources are current, and `get_person_brief("jordan@acme.com")`
        //    now returns `.ready` with `.noMatches`!
        await reconciler.setAfterUpsertBatchForTesting(nil)
        let completedReport = try await reconciler.reconcileNow()
        XCTAssertNil(completedReport.skippedReason)
        XCTAssertEqual(completedReport.upsertedCount, 1, "Only Meeting #51 (Batch 2) should remain to be upgraded")
        XCTAssertEqual(completedReport.deletedCount, 0)

        let roFinal = try MemorySQLiteDatabase(url: paths.databaseURL, mode: .readOnly, paths: paths)
        let legacyCountFinal = try roFinal.querySingle(
            "SELECT COUNT(*) FROM sources WHERE extractor_version < ?;",
            bindings: [.int(Int64(MemorySchemaConstants.extractorVersion))]
        ) { Int(MemorySQLiteDatabase.columnInt64($0, 0) ?? 0) } ?? -1
        let finalMetaState = try roFinal.readMetaValue(forKey: "state")
        let finalMetaExtractor = try roFinal.readMetaValue(forKey: "extractor_version")
        let finalMetaIdentity = try roFinal.readMetaValue(forKey: "identity_resolver_version")
        roFinal.close()

        XCTAssertEqual(legacyCountFinal, 0)
        XCTAssertEqual(finalMetaState, MemoryIndexState.ready.rawValue)
        XCTAssertEqual(finalMetaExtractor, "\(MemorySchemaConstants.extractorVersion)")
        XCTAssertEqual(finalMetaIdentity, "\(MemorySchemaConstants.identityResolverVersion)")

        let finalStatus = freshQuery.status()
        XCTAssertEqual(finalStatus.state, .ready)
        XCTAssertEqual(finalStatus.countsBySourceType.meeting, 51)

        let finalVaultEmailBrief = await freshQuery.getPersonBrief(
            query: "jordan@acme.com",
            citationResolver: resolver
        )
        XCTAssertEqual(finalVaultEmailBrief.status, .ready)
        XCTAssertEqual(
            finalVaultEmailBrief.resolutionStatus,
            .noMatches,
            "After Batch 2 completes, marker-less homonym MUST NOT match vault email jordan@acme.com"
        )
        XCTAssertNil(finalVaultEmailBrief.person)
        XCTAssertTrue(finalVaultEmailBrief.excerpts.isEmpty)

        let finalNameBrief = await freshQuery.getPersonBrief(
            query: "Jordan Lee",
            citationResolver: resolver
        )
        XCTAssertEqual(finalNameBrief.status, .ready)
        XCTAssertEqual(finalNameBrief.resolutionStatus, .resolved)
        XCTAssertEqual(finalNameBrief.person?.entityID, "person:name:jordan lee")
        XCTAssertNil(finalNameBrief.person?.email)
        XCTAssertNotEqual(finalNameBrief.person?.primaryKeyOrigin, MemoryKeyOrigin.voiceprintVerified)

        MemoryQueryService.evictCachedReader(for: paths)
        await reconciler.shutdown()
    }
    #endif

    // MARK: - Helpers

    private func makeCitationResolver(for snapshots: [MemorySourceSnapshot]) -> MemoryCitationResolver {
        let lookup: [String: MemorySourceSnapshot] = Dictionary(
            uniqueKeysWithValues: snapshots.map { ("\($0.sourceType.rawValue)|\($0.sourceID.lowercased())", $0) }
        )
        return MemoryCitationResolver { sourceType, sourceID in
            lookup["\(sourceType.rawValue)|\(sourceID.lowercased())"]
        }
    }

    private func createLegacyV1SQLiteDatabase(
        at url: URL,
        meetingID: String,
        revisionHash: String,
        startedAt: Date,
        updatedAt: Date,
        title: String,
        actionID: String
    ) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard rc == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw NSError(domain: "V1MigrationTest", code: Int(rc))
        }
        defer { sqlite3_close_v2(db) }

        func exec(_ sql: String) throws {
            var errMsg: UnsafeMutablePointer<CChar>?
            let code = sqlite3_exec(db, sql, nil, nil, &errMsg)
            if code != SQLITE_OK {
                let msg = errMsg.map { String(cString: $0) } ?? "sqlite3_exec failed"
                if let errMsg { sqlite3_free(errMsg) }
                throw NSError(domain: "V1MigrationTest", code: Int(code), userInfo: [NSLocalizedDescriptionKey: msg])
            }
        }

        let startSec = startedAt.timeIntervalSince1970
        let updateSec = updatedAt.timeIntervalSince1970
        let safeTitle = title.replacingOccurrences(of: "'", with: "''")

        try exec("""
        PRAGMA journal_mode = WAL;
        PRAGMA foreign_keys = ON;
        BEGIN IMMEDIATE;

        CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        INSERT INTO meta(key, value) VALUES ('schema_version', '1');
        INSERT INTO meta(key, value) VALUES ('extractor_version', '1');
        INSERT INTO meta(key, value) VALUES ('workspace_generation', '1');
        INSERT INTO meta(key, value) VALUES ('state', 'ready');

        CREATE TABLE sources (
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

        CREATE TABLE chunks (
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

        CREATE TABLE source_mentions (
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
            FOREIGN KEY(source_type, source_id) REFERENCES sources(source_type, source_id) ON DELETE CASCADE
        );

        CREATE TABLE claim_observations (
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
            FOREIGN KEY(source_type, source_id) REFERENCES sources(source_type, source_id) ON DELETE CASCADE
        );

        CREATE VIRTUAL TABLE chunks_fts USING fts5(
            text,
            speaker_label,
            content='chunks',
            content_rowid='chunk_id',
            tokenize='porter unicode61'
        );

        CREATE TRIGGER chunks_ai AFTER INSERT ON chunks BEGIN
            INSERT INTO chunks_fts(rowid, text, speaker_label)
            VALUES (new.chunk_id, new.text, COALESCE(new.speaker_label, ''));
        END;
        CREATE TRIGGER chunks_ad AFTER DELETE ON chunks BEGIN
            INSERT INTO chunks_fts(chunks_fts, rowid, text, speaker_label)
            VALUES ('delete', old.chunk_id, old.text, COALESCE(old.speaker_label, ''));
        END;
        CREATE TRIGGER chunks_au AFTER UPDATE ON chunks BEGIN
            INSERT INTO chunks_fts(chunks_fts, rowid, text, speaker_label)
            VALUES ('delete', old.chunk_id, old.text, COALESCE(old.speaker_label, ''));
            INSERT INTO chunks_fts(rowid, text, speaker_label)
            VALUES (new.chunk_id, new.text, COALESCE(new.speaker_label, ''));
        END;

        INSERT INTO sources(
            source_type, source_id, revision_hash, source_updated_at,
            started_at, ended_at, title, app_name, extraction_status, extractor_version
        ) VALUES (
            'meeting', '\(meetingID)', '\(revisionHash)', \(updateSec),
            \(startSec), \(updateSec), '\(safeTitle)', 'Zoom', 'deterministic', 1
        );

        INSERT INTO chunks(
            source_type, source_id, revision_hash, field_variant, chunk_index,
            byte_start, byte_end, speaker_key, speaker_label, timestamp_sec, text
        ) VALUES (
            'meeting', '\(meetingID)', '\(revisionHash)', 'transcript', 0,
            0, 45, 'you', 'You', 5.0, 'Clara will verify the Zephyr staging canary.'
        );

        INSERT INTO source_mentions(
            source_type, source_id, revision_hash, entity_kind, raw_key,
            key_origin, display_name, email, domain, role
        ) VALUES (
            'meeting', '\(meetingID)', '\(revisionHash)', 'person', 'email:clara@zephyr.dev',
            'email', 'Clara Wu', 'clara@zephyr.dev', 'zephyr.dev', 'attendee'
        );

        INSERT INTO claim_observations(
            source_type, source_id, revision_hash, stable_item_id, kind, origin,
            text, owner_raw_key, owner_role, explicit_completed, field_variant,
            byte_start, byte_end, quote, confidence, observed_at
        ) VALUES (
            'meeting', '\(meetingID)', '\(revisionHash)', 'meeting:\(meetingID):action:\(actionID)',
            'commitment', 'meeting_action_item', 'Verify Zephyr staging canary',
            'name:clara wu', 'other', 0, 'action_item', 0, 28,
            'Verify Zephyr staging canary', 1.0, \(updateSec)
        );

        COMMIT;
        """)
    }

    private func makeIsolatedPaths(name: String) -> MemoryStoragePaths {
        MemoryStoragePaths.resolve(
            forStoreURL: tempRoot.appendingPathComponent("\(name).store"),
            directoryOverride: tempRoot.appendingPathComponent("\(name)Mem", isDirectory: true)
        )
    }

    private func locateBuiltResonantBinary() throws -> URL {
        let bundleURL = Bundle(for: Self.self).bundleURL
        let buildDir = bundleURL.deletingLastPathComponent()
        let candidate = buildDir.appendingPathComponent("Resonant")
        if FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let debugCandidate = repoRoot.appendingPathComponent(".build/debug/Resonant")
        if FileManager.default.isExecutableFile(atPath: debugCandidate.path) {
            return debugCandidate
        }
        throw NSError(domain: "MemoryIdentityAndPacketsTests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Could not locate built Resonant executable near \(buildDir.path)"
        ])
    }

    private func extractMCPText(_ rpcResponse: [String: Any]) throws -> String {
        let result = try XCTUnwrap(rpcResponse["result"] as? [String: Any], "Missing result: \(rpcResponse)")
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        return try XCTUnwrap(content.first?["text"] as? String)
    }
}

private final class SubprocessLineReader: @unchecked Sendable {
    private let fileHandle: FileHandle
    private var buffer = Data()

    init(fileHandle: FileHandle) {
        self.fileHandle = fileHandle
    }

    func readLine(timeoutSeconds: TimeInterval) -> Data? {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let newlineRange = buffer.range(of: Data("\n".utf8)) {
                let line = buffer.subdata(in: 0..<newlineRange.lowerBound)
                buffer.removeSubrange(0..<newlineRange.upperBound)
                if !line.isEmpty {
                    return line
                }
            }
            var pfd = pollfd(fd: fileHandle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let remainingMs = max(10, Int32(deadline.timeIntervalSinceNow * 1000))
            let rc = poll(&pfd, 1, min(remainingMs, 200))
            if rc > 0 {
                let chunk = fileHandle.availableData
                if chunk.isEmpty {
                    return buffer.isEmpty ? nil : buffer
                }
                buffer.append(chunk)
            }
        }
        return nil
    }
}

private final class StaticMemoryInventoryProvider: MemoryInventoryProvider, @unchecked Sendable {
    private let snapshots: [MemorySourceSnapshot]

    init(snapshots: [MemorySourceSnapshot]) {
        self.snapshots = snapshots
    }

    func fetchAllSnapshotsChecked() async throws -> [MemorySourceSnapshot] {
        snapshots
    }

    func fetchSnapshotChecked(type: MemorySourceType, id: UUID) async throws -> MemorySourceSnapshot? {
        let lower = id.uuidString.lowercased()
        return snapshots.first { $0.sourceType == type && $0.sourceID.lowercased() == lower }
    }
}

private final class AtomicBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }
}

private final class AtomicStringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    func get() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: String) {
        lock.lock()
        defer { lock.unlock() }
        if value == nil {
            value = newValue
        }
    }
}
