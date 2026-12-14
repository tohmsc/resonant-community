import XCTest
@testable import Resonant

final class MeetingVoiceprintVaultTests: XCTestCase {

    private func makeTempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceprint-vault-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func basisVector(primaryIndex: Int, secondaryIndex: Int = 0, secondaryWeight: Float = 0) -> [Float] {
        var v = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        v[primaryIndex] = 1.0
        if secondaryWeight != 0 {
            v[secondaryIndex] += secondaryWeight
        }
        return MeetingVoiceprintVault.l2Normalize(v)!
    }

    func testHungarianSolverMaximizesTotalRectangularScore() {
        let scores: [[Double]] = [
            [0.9, 0.2, 0.1],
            [0.85, 0.8, 0.1],
        ]
        let assignment = HungarianSolver.maxScoreAssignment(scores: scores)
        // Row 0 takes col 0 (0.9), Row 1 takes col 1 (0.8) => 1.7 > (0.2 + 0.85 = 1.05).
        XCTAssertEqual(assignment, [0, 1])
    }

    func testEnrollAndMatchCalendarScopedSpeakersOneToOne() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)

        let sarahVec = basisVector(primaryIndex: 10)
        let marcusVec = basisVector(primaryIndex: 42)
        let priyaVec = basisVector(primaryIndex: 99)

        XCTAssertTrue(try vault.enrollOrUpdate(
            displayName: "Sarah Chen",
            email: "sarah@acme.com",
            embedding: sarahVec,
            speechSeconds: 12
        ))
        XCTAssertTrue(try vault.enrollOrUpdate(
            displayName: "Marcus Lee",
            email: "marcus@acme.com",
            embedding: marcusVec,
            speechSeconds: 9
        ))
        XCTAssertTrue(try vault.enrollOrUpdate(
            displayName: "Priya Patel",
            email: "priya@acme.com",
            embedding: priyaVec,
            speechSeconds: 10
        ))

        // Short <3s segments must not enroll.
        XCTAssertFalse(try vault.enrollOrUpdate(
            displayName: "Too Short",
            email: "short@acme.com",
            embedding: basisVector(primaryIndex: 77),
            speechSeconds: 2.2
        ))
        XCTAssertEqual(vault.voiceprintCount, 3)

        let sarahQuery = basisVector(primaryIndex: 10, secondaryIndex: 11, secondaryWeight: 0.15)
        let marcusQuery = basisVector(primaryIndex: 42, secondaryIndex: 43, secondaryWeight: 0.18)

        let matches = vault.matchClusters(
            clusterEmbeddings: [
                "participant:SPEAKER_0": marcusQuery,
                "participant:SPEAKER_1": sarahQuery,
            ],
            calendarCandidates: [
                .init(displayName: "Sarah Chen", email: "sarah@acme.com"),
                .init(displayName: "Marcus Lee", email: "marcus@acme.com"),
            ]
        )

        XCTAssertEqual(matches["participant:SPEAKER_0"]?.candidate.displayName, "Marcus Lee")
        XCTAssertEqual(matches["participant:SPEAKER_0"]?.isAutoAssignable, true)
        XCTAssertEqual(matches["participant:SPEAKER_1"]?.candidate.displayName, "Sarah Chen")
        XCTAssertEqual(matches["participant:SPEAKER_1"]?.isAutoAssignable, true)
    }

    func testLowConfidenceMatchDoesNotAutoAssign() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)

        try vault.enrollOrUpdate(
            displayName: "Alex",
            email: "alex@acme.com",
            embedding: basisVector(primaryIndex: 5),
            speechSeconds: 10
        )

        // Orthogonal query has similarity ~0 -> must not match.
        let matches = vault.matchClusters(
            clusterEmbeddings: ["participant:SPEAKER_0": basisVector(primaryIndex: 80)],
            calendarCandidates: [.init(displayName: "Alex", email: "alex@acme.com")]
        )
        XCTAssertTrue(matches.isEmpty)
    }

    func testMeetingClusterRoundTripAndDeleteAll() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)
        let meetingID = UUID()

        try vault.saveMeetingClusterEmbeddings([
            .init(storageKey: "participant:SPEAKER_0", embedding: basisVector(primaryIndex: 3), cleanSpeechSeconds: 14.5)
        ], meetingID: meetingID)

        let loaded = try XCTUnwrap(vault.loadMeetingClusterEmbeddings(meetingID: meetingID))
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].storageKey, "participant:SPEAKER_0")
        XCTAssertEqual(loaded[0].cleanSpeechSeconds, 14.5, accuracy: 0.001)

        try vault.deleteAll()
        XCTAssertNil(vault.loadMeetingClusterEmbeddings(meetingID: meetingID))
        XCTAssertEqual(vault.voiceprintCount, 0)
    }

    func testVaultRejectsOutliersAndEvictsFarthestExemplar() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)

        let base = basisVector(primaryIndex: 12)
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Alice", email: "alice@acme.com", embedding: base, speechSeconds: 10))

        // Orthogonal embedding (cosine ~0 < 0.55) must be rejected without changing centroid.
        let rogue = basisVector(primaryIndex: 90)
        XCTAssertFalse(try vault.enrollOrUpdate(displayName: "Alice", email: "alice@acme.com", embedding: rogue, speechSeconds: 15))
        let afterOutlier = try XCTUnwrap(vault.voiceprint(forPersonKey: "alice@acme.com"))
        XCTAssertEqual(afterOutlier.sampleCount, 1)
        XCTAssertEqual(MeetingVoiceprintVault.cosineSimilarity(afterOutlier.centroid, base), 1.0, accuracy: 0.001)

        // Fill all 5 exemplar slots + a closer 6th exemplar; the farthest exemplar must be evicted.
        let mildNoisy = basisVector(primaryIndex: 12, secondaryIndex: 13, secondaryWeight: 0.90) // sim ~0.74
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Alice", email: "alice@acme.com", embedding: mildNoisy, speechSeconds: 8))
        let midA = basisVector(primaryIndex: 12, secondaryIndex: 14, secondaryWeight: 0.50)
        let midB = basisVector(primaryIndex: 12, secondaryIndex: 15, secondaryWeight: 0.48)
        let midC = basisVector(primaryIndex: 12, secondaryIndex: 16, secondaryWeight: 0.46)
        for vec in [midA, midB, midC] {
            XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Alice", email: "alice@acme.com", embedding: vec, speechSeconds: 8))
        }
        let closeVec = basisVector(primaryIndex: 12, secondaryIndex: 17, secondaryWeight: 0.44)
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Alice", email: "alice@acme.com", embedding: closeVec, speechSeconds: 8))

        let finalVP = try XCTUnwrap(vault.voiceprint(forPersonKey: "alice@acme.com"))
        XCTAssertEqual(finalVP.exemplars.count, MeetingVoiceprintVault.maxExemplarsPerSpeaker)
        let retainedFarthest = finalVP.exemplars.contains {
            MeetingVoiceprintVault.cosineSimilarity($0, mildNoisy) > 0.999
        }
        XCTAssertFalse(retainedFarthest, "Farthest outlier exemplar should have been evicted")
    }

    func testRemoveMeetingContributionUnenrollsMistakenAlias() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)

        let meetingID = UUID()
        let aliceVec = basisVector(primaryIndex: 21)
        XCTAssertTrue(try vault.enrollOrUpdate(
            displayName: "Alice",
            email: "alice@acme.com",
            embedding: aliceVec,
            speechSeconds: 12,
            sourceMeetingID: meetingID
        ))
        XCTAssertEqual(vault.voiceprintCount, 1)

        XCTAssertTrue(try vault.removeMeetingContribution(
            meetingID: meetingID,
            displayName: "Alice",
            email: "alice@acme.com"
        ))
        XCTAssertEqual(vault.voiceprintCount, 0)
    }

    func testStaleClearGenerationPreventsResurrectionAfterDeleteAll() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)

        let generationBeforeReset = vault.currentClearGeneration()
        try vault.deleteAll()

        let enrolledAfterReset = try vault.enrollOrUpdate(
            displayName: "Bob",
            embedding: basisVector(primaryIndex: 31),
            speechSeconds: 10,
            expectedClearGeneration: generationBeforeReset
        )
        XCTAssertFalse(enrolledAfterReset)
        XCTAssertEqual(vault.voiceprintCount, 0)
    }

    func testCorruptVaultRefusesWriteAndDoesNotOverwrite() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let vaultURL = root.appendingPathComponent("speaker-voiceprints.json")
        try Data("{corrupt json".utf8).write(to: vaultURL)

        let vault = MeetingVoiceprintVault(rootURL: root)
        XCTAssertTrue(vault.isVaultCorrupt)
        XCTAssertTrue(vault.loadAllVoiceprints().isEmpty)
        XCTAssertThrowsError(try vault.enrollOrUpdate(
            displayName: "Alice",
            embedding: basisVector(primaryIndex: 5),
            speechSeconds: 10
        ))
        // Damaged file must stay untouched rather than silently wiped.
        XCTAssertEqual(try String(contentsOf: vaultURL, encoding: .utf8), "{corrupt json")
    }

    func testDeleteAllSweepsHiddenTempCrashResidue() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)
        try vault.enrollOrUpdate(displayName: "Alice", email: "alice@acme.com", embedding: basisVector(primaryIndex: 1), speechSeconds: 10)

        let crashTemp = root.appendingPathComponent(".speaker-voiceprints.json.tmp-\(UUID().uuidString)")
        try Data("leftover".utf8).write(to: crashTemp)
        XCTAssertTrue(FileManager.default.fileExists(atPath: crashTemp.path))

        try vault.deleteAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: crashTemp.path))
    }

    /// Round 5 P1-5: `deleteAll()` MUST NOT gate removals or temp-sweeps on `fileExists`,
    /// which returns `false` on `EACCES`. An inaccessible vault directory (`0o000`) or
    /// untraversable parent directory (`0o000`) MUST throw rather than falsely reporting wipe success,
    /// while a genuinely absent vault directory (`ENOENT`) still succeeds cleanly.
    func testDeleteAllFailsClosedOnInaccessibleVaultAndParentDirectory() throws {
        let parent = try makeTempRoot()
        let root = parent.appendingPathComponent("VoiceProfile", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: parent)
        }

        let vault = MeetingVoiceprintVault(rootURL: root)
        try vault.enrollOrUpdate(
            displayName: "Alice",
            email: "alice@acme.com",
            embedding: basisVector(primaryIndex: 2),
            speechSeconds: 10
        )
        let vaultFileURL = root.appendingPathComponent("speaker-voiceprints.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: vaultFileURL.path))

        // 1. Inaccessible vault directory (`0o000` -> `fileExists(vaultURL)` returns `false`, `removeItem` gets `EACCES`).
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
        XCTAssertThrowsError(
            try vault.deleteAll(),
            "deleteAll must throw on EACCES when vault directory is 0o000 rather than reporting wipe success"
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: vaultFileURL.path))

        // 2. Untraversable parent directory (`0o000` -> `fileExists(root)` itself returns `false`, FS ops get `EACCES`).
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: parent.path)
        XCTAssertThrowsError(
            try vault.deleteAll(),
            "deleteAll must throw on EACCES when parent directory is untraversable"
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: vaultFileURL.path))

        // 3. Restored permissions wipe cleanly, and deleting a genuinely absent vault (`ENOENT`) succeeds.
        try vault.deleteAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: vaultFileURL.path))

        let absentVault = MeetingVoiceprintVault(
            rootURL: parent.appendingPathComponent("NeverCreatedVoiceProfile", isDirectory: true)
        )
        XCTAssertNoThrow(try absentVault.deleteAll())
    }

    func testReplaceMeetingContributionAndRemoveAllContributions() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)
        let meetingID = UUID()
        let vec = basisVector(primaryIndex: 18)

        try vault.saveMeetingClusterEmbeddings([
            .init(storageKey: "participant:SPEAKER_0", embedding: vec, cleanSpeechSeconds: 12)
        ], meetingID: meetingID)

        XCTAssertTrue(try vault.replaceMeetingContribution(
            meetingID: meetingID,
            previousDisplayName: nil,
            previousEmail: nil,
            newDisplayName: "Alice",
            newEmail: "alice@acme.com",
            embedding: vec,
            speechSeconds: 12
        ))
        XCTAssertTrue(try vault.replaceMeetingContribution(
            meetingID: meetingID,
            previousDisplayName: "Alice",
            previousEmail: "alice@acme.com",
            newDisplayName: "Bob",
            newEmail: "bob@acme.com",
            embedding: vec,
            speechSeconds: 12
        ))
        XCTAssertTrue(try vault.replaceMeetingContribution(
            meetingID: meetingID,
            previousDisplayName: "Bob",
            previousEmail: "bob@acme.com",
            newDisplayName: "Carol",
            newEmail: "carol@acme.com",
            embedding: vec,
            speechSeconds: 12
        ))

        XCTAssertNil(vault.voiceprint(forPersonKey: "alice@acme.com"))
        XCTAssertNil(vault.voiceprint(forPersonKey: "bob@acme.com"))
        XCTAssertNotNil(vault.voiceprint(forPersonKey: "carol@acme.com"))

        vault.removeAllContributions(forMeetingID: meetingID)
        XCTAssertEqual(vault.voiceprintCount, 0)
        XCTAssertNil(vault.loadMeetingClusterEmbeddings(meetingID: meetingID))
    }

    func testNameOnlyEnrollmentUpgradesToEmailKeyWithoutDuplicates() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)
        let vec = basisVector(primaryIndex: 63)

        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Dana", email: nil, embedding: vec, speechSeconds: 8))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Dana", email: "dana@acme.com", embedding: vec, speechSeconds: 9))

        XCTAssertEqual(vault.voiceprintCount, 1)
        XCTAssertNil(vault.voiceprint(forPersonKey: "name:dana"))
        XCTAssertNotNil(vault.voiceprint(forPersonKey: "dana@acme.com"))
    }

    func testHungarianSolverHandlesExtremeScoreDeltasWithoutOverflow() {
        let scores: [[Double]] = [
            [1e12, -1e12, 0, 0],
            [0, 1e12, -1e12, 0],
            [0, 0, 1e12, -1e12],
            [-1e12, 0, 0, 1e12],
        ]
        let assignment = HungarianSolver.maxScoreAssignment(scores: scores)
        XCTAssertEqual(assignment, [0, 1, 2, 3])
    }

    func testMergeVoiceprintsUnmergeAliasUndoAndMeetingRemovalScrub() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)
        let m1 = UUID(), m2 = UUID(), m3 = UUID()
        let v1 = basisVector(primaryIndex: 10, secondaryIndex: 11, secondaryWeight: 0.05)
        let v2 = basisVector(primaryIndex: 10, secondaryIndex: 12, secondaryWeight: 0.06)
        let v3 = basisVector(primaryIndex: 10, secondaryIndex: 13, secondaryWeight: 0.05)

        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Alex Chen", email: "alex@acme.com", embedding: v1, speechSeconds: 40, sourceMeetingID: m1))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Alex C.", email: "alex@newco.com", embedding: v2, speechSeconds: 25, sourceMeetingID: m2))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Alex Chen", email: "alex.chen@gmail.com", embedding: v3, speechSeconds: 18, sourceMeetingID: m3))

        let (merged, undoOpt) = try vault.mergeVoiceprints(
            primaryKey: "alex@acme.com",
            sourceKeys: ["alex@newco.com", "alex.chen@gmail.com"],
            preferredDisplayName: "Alex Chen",
            attachUnenrolledAliases: [(key: "alex+work@gmail.com", email: "alex+work@gmail.com")]
        )
        let mergedVP = try XCTUnwrap(merged)
        let undo = try XCTUnwrap(undoOpt)

        XCTAssertEqual(vault.voiceprintCount, 1)
        XCTAssertTrue(mergedVP.matches(keyOrEmail: "alex@acme.com"))
        XCTAssertTrue(mergedVP.matches(keyOrEmail: "alex@newco.com"))
        XCTAssertTrue(mergedVP.matches(keyOrEmail: "alex.chen@gmail.com"))
        XCTAssertTrue(mergedVP.matches(keyOrEmail: "alex+work@gmail.com"))
        XCTAssertNotNil(vault.voiceprint(forPersonKey: "alex@newco.com"))

        // Undo immediately after a fresh merge restores all 3 pre-merge profiles cleanly.
        XCTAssertTrue(try vault.restoreMergeSnapshot(undo))
        XCTAssertEqual(vault.voiceprintCount, 3)
        XCTAssertEqual(vault.voiceprint(forPersonKey: "alex@acme.com")?.aliasKeys ?? [], [])

        // Re-merge, unmerge alex@newco.com, and verify stale pre-unmerge Undo is rejected without overwriting split profiles.
        let (_, secondUndoOpt) = try vault.mergeVoiceprints(primaryKey: "alex@acme.com", sourceKeys: ["alex@newco.com", "alex.chen@gmail.com"], preferredDisplayName: "Alex Chen")
        let secondUndo = try XCTUnwrap(secondUndoOpt)
        XCTAssertTrue(try vault.unmergeVoiceprintAlias(primaryKey: "alex@acme.com", aliasKey: "alex@newco.com"))
        XCTAssertEqual(vault.voiceprintCount, 2)
        XCTAssertNotNil(vault.voiceprint(forPersonKey: "alex@newco.com"))
        XCTAssertEqual(vault.voiceprint(forPersonKey: "alex@acme.com")?.matches(keyOrEmail: "alex@newco.com"), false)
        XCTAssertFalse(try vault.restoreMergeSnapshot(secondUndo, enforceUnmodified: true))
        XCTAssertEqual(vault.voiceprintCount, 2)

        // Deleting meeting m2 must scrub mergedSources metadata for m2 too.
        _ = try vault.mergeVoiceprints(primaryKey: "alex@acme.com", sourceKeys: ["alex@newco.com"])
        vault.removeAllContributions(forMeetingID: m2)
        let afterScrub = try XCTUnwrap(vault.voiceprint(forPersonKey: "alex@acme.com"))
        XCTAssertFalse(afterScrub.contributions?.contains(where: { $0.meetingID == m2 }) ?? false)
    }

    func testVaultUndoRejectedAfterResetUnmergeEmptyPrimaryAndLegacyMixedMerge() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)

        let vA = basisVector(primaryIndex: 14, secondaryIndex: 15, secondaryWeight: 0.04)
        let vB = basisVector(primaryIndex: 14, secondaryIndex: 16, secondaryWeight: 0.04)
        let m1 = UUID(), m2 = UUID()
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Pat Lee", email: "pat@acme.com", embedding: vA, speechSeconds: 20, sourceMeetingID: m1))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Pat L.", email: "pat@newco.com", embedding: vB, speechSeconds: 20, sourceMeetingID: m2))
        let (_, mergeUndoOpt) = try vault.mergeVoiceprints(primaryKey: "pat@acme.com", sourceKeys: ["pat@newco.com"])
        let mergeUndo = try XCTUnwrap(mergeUndoOpt)
        XCTAssertTrue(vault.canRestoreMergeSnapshot(mergeUndo), "Unmodified vault must accept Undo right after merge")

        try vault.deleteAll()
        XCTAssertFalse(vault.canRestoreMergeSnapshot(mergeUndo))
        XCTAssertFalse(try vault.restoreMergeSnapshot(mergeUndo, enforceUnmodified: true))
        XCTAssertFalse(try vault.restoreMergeSnapshot(mergeUndo, enforceUnmodified: false))
        XCTAssertEqual(vault.voiceprintCount, 0)

        // Unmerging the only enrolled source from an unenrolled primary must delete the primary entry.
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Only Source", email: "only@source.com", embedding: vA, speechSeconds: 25, sourceMeetingID: m1))
        _ = try vault.mergeVoiceprints(primaryKey: "unenrolled@primary.com", sourceKeys: ["only@source.com"])
        XCTAssertTrue(try vault.unmergeVoiceprintAlias(primaryKey: "unenrolled@primary.com", aliasKey: "only@source.com"))
        XCTAssertNil(vault.voiceprint(forPersonKey: "unenrolled@primary.com"))
        XCTAssertNotNil(vault.voiceprint(forPersonKey: "only@source.com"))

        // 20-cap eviction: removeMeetingContribution must still scrub mergedSources.
        let mOld = UUID()
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Evict Source", email: "evict@src.com", embedding: vA, speechSeconds: 15, sourceMeetingID: mOld))
        for _ in 0..<22 {
            XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Evict Primary", email: "evict@primary.com", embedding: vB, speechSeconds: 10, sourceMeetingID: UUID()))
        }
        _ = try vault.mergeVoiceprints(primaryKey: "evict@primary.com", sourceKeys: ["evict@src.com"])
        XCTAssertTrue(try vault.removeMeetingContribution(meetingID: mOld, personKey: "evict@primary.com"))
        _ = try vault.unmergeVoiceprintAlias(primaryKey: "evict@primary.com", aliasKey: "evict@src.com")
        let evictSrcAfter = vault.voiceprint(forPersonKey: "evict@src.com")
        XCTAssertFalse(evictSrcAfter?.contributions?.contains(where: { $0.meetingID == mOld }) ?? false)

        // Unmerging an alias with 15 older meetings merged with 15 newer primary meetings retains all 15 samples.
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        for i in 0..<15 {
            XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Rich Alias", email: "rich@old.com", embedding: vA, speechSeconds: 10, sourceMeetingID: UUID(), now: t0.addingTimeInterval(Double(i * 60))))
        }
        for i in 0..<15 {
            XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Rich Primary", email: "rich@new.com", embedding: vB, speechSeconds: 10, sourceMeetingID: UUID(), now: t0.addingTimeInterval(Double((20 + i) * 60))))
        }
        _ = try vault.mergeVoiceprints(primaryKey: "rich@new.com", sourceKeys: ["rich@old.com"])
        XCTAssertTrue(try vault.unmergeVoiceprintAlias(primaryKey: "rich@new.com", aliasKey: "rich@old.com"))
        let splitRich = try XCTUnwrap(vault.voiceprint(forPersonKey: "rich@old.com"))
        XCTAssertEqual(splitRich.sampleCount, 15)
        XCTAssertEqual(splitRich.totalSpeechSeconds, 150, accuracy: 0.01)

        // Contacts-only canonical enrollment routes two aliases into one canonical voiceprint with separable provenance.
        let canonical = MeetingVoiceprintVault.CanonicalEnrollmentTarget(
            personKey: "jordan@acme.com",
            displayName: "Jordan Lee",
            email: "jordan@acme.com",
            aliasKeys: ["jordan@gmail.com"],
            aliasEmails: ["jordan@gmail.com"]
        )
        let jm1 = UUID(), jm2 = UUID()
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Jordan Lee", email: "jordan@acme.com", embedding: vA, speechSeconds: 20, sourceMeetingID: jm1, canonicalTarget: canonical))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Jordan L.", email: "jordan@gmail.com", embedding: vB, speechSeconds: 25, sourceMeetingID: jm2, canonicalTarget: canonical))
        XCTAssertEqual(vault.voiceprint(forPersonKey: "jordan@gmail.com")?.personKey, "jordan@acme.com")
        XCTAssertEqual(vault.voiceprint(forPersonKey: "jordan@acme.com")?.personKey, "jordan@acme.com")
        XCTAssertEqual(vault.voiceprint(forPersonKey: "jordan@acme.com")?.matches(keyOrEmail: "jordan@gmail.com"), true)
        XCTAssertTrue(try vault.unmergeVoiceprintAlias(primaryKey: "jordan@acme.com", aliasKey: "jordan@gmail.com"))
        let splitJordan = try XCTUnwrap(vault.voiceprint(forPersonKey: "jordan@gmail.com"))
        XCTAssertEqual(splitJordan.contributions?.map(\.meetingID), [jm2])

        // Mixed legacy (no contributions) + current preserves legacy voice across subsequent enrollment & deletion.
        let vLeg = basisVector(primaryIndex: 35)
        let vCur = basisVector(primaryIndex: 36)
        let mCur = UUID(), mExtra = UUID()
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Leg", email: "leg@old.com", embedding: vLeg, speechSeconds: 30, sourceMeetingID: nil))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Cur", email: "cur@new.com", embedding: vCur, speechSeconds: 30, sourceMeetingID: mCur))
        let (mixedOpt, _) = try vault.mergeVoiceprints(primaryKey: "cur@new.com", sourceKeys: ["leg@old.com"])
        let mixed = try XCTUnwrap(mixedOpt)
        XCTAssertEqual(mixed.totalSpeechSeconds, 60, accuracy: 0.01)
        XCTAssertGreaterThan(MeetingVoiceprintVault.cosineSimilarity(mixed.centroid, vLeg), 0.5)
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Cur", email: "cur@new.com", embedding: vCur, speechSeconds: 15, sourceMeetingID: mExtra, allowOutlierOverride: true))
        let afterEnroll = try XCTUnwrap(vault.voiceprint(forPersonKey: "cur@new.com"))
        XCTAssertEqual(afterEnroll.totalSpeechSeconds, 75, accuracy: 0.01)
        vault.removeAllContributions(forMeetingID: mExtra)
        let afterRemove = try XCTUnwrap(vault.voiceprint(forPersonKey: "cur@new.com"))
        XCTAssertEqual(afterRemove.totalSpeechSeconds, 60, accuracy: 0.01)
        XCTAssertGreaterThan(MeetingVoiceprintVault.cosineSimilarity(afterRemove.centroid, vLeg), 0.5)
    }

    func testReplaceMeetingContributionPreservesOtherMergedAliasFromSameMeeting() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)

        let mShared = UUID()
        let vA = basisVector(primaryIndex: 40)
        let vB = basisVector(primaryIndex: 41)
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Alias One", email: "a@acme.com", embedding: vA, speechSeconds: 20, sourceMeetingID: mShared))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Alias Two", email: "b@newco.com", embedding: vB, speechSeconds: 18, sourceMeetingID: mShared))

        _ = try vault.mergeVoiceprints(primaryKey: "a@acme.com", sourceKeys: ["b@newco.com"])
        let merged = try XCTUnwrap(vault.voiceprint(forPersonKey: "a@acme.com"))
        XCTAssertEqual(merged.contributions?.count, 2)

        let canonicalTarget = MeetingVoiceprintVault.CanonicalEnrollmentTarget(
            personKey: "a@acme.com",
            displayName: "Alias One",
            email: "a@acme.com",
            aliasKeys: ["b@newco.com", "c@other.com"],
            aliasEmails: ["b@newco.com", "c@other.com"]
        )

        // Clearing an unrelated alias that did not contribute in `mShared` must leave `a@acme.com` intact.
        XCTAssertFalse(try vault.replaceMeetingContribution(
            meetingID: mShared,
            previousDisplayName: "Alias Three",
            previousEmail: "c@other.com",
            newDisplayName: nil,
            newEmail: nil,
            embedding: nil,
            speechSeconds: 0,
            previousCanonicalTarget: canonicalTarget
        ))
        XCTAssertEqual(vault.voiceprint(forPersonKey: "a@acme.com")?.contributions?.count, 2)

        // Clearing `b@newco.com` must remove only `b@newco.com`'s sample from `mShared` and keep `a@acme.com`.
        XCTAssertTrue(try vault.replaceMeetingContribution(
            meetingID: mShared,
            previousDisplayName: "Alias Two",
            previousEmail: "b@newco.com",
            newDisplayName: nil,
            newEmail: nil,
            embedding: nil,
            speechSeconds: 0,
            previousCanonicalTarget: canonicalTarget
        ))
        let afterClearB = try XCTUnwrap(vault.voiceprint(forPersonKey: "a@acme.com"))
        XCTAssertEqual(afterClearB.contributions?.count, 1)
        XCTAssertEqual(afterClearB.contributions?.first?.sourcePersonKey, "a@acme.com")
        XCTAssertEqual(afterClearB.totalSpeechSeconds, 20, accuracy: 0.01)

        // Meeting-wide deletion still scrubs all remaining contributions from `mShared`.
        vault.removeAllContributions(forMeetingID: mShared)
        XCTAssertEqual(vault.voiceprintCount, 0)
    }

    func testUnmergePreservesLegacyAcousticHistoryWhenLiveContributionsExist() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)

        let vLeg = basisVector(primaryIndex: 50)
        let vPrim = basisVector(primaryIndex: 51)
        let vLive = basisVector(primaryIndex: 50, secondaryIndex: 52, secondaryWeight: 0.15)
        let mPrim = UUID(), mLive = UUID()

        for _ in 0..<4 {
            XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Legacy Alias", email: "leg@old.com", embedding: vLeg, speechSeconds: 30, sourceMeetingID: nil))
        }
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Primary Person", email: "primary@new.com", embedding: vPrim, speechSeconds: 20, sourceMeetingID: mPrim))

        _ = try vault.mergeVoiceprints(primaryKey: "primary@new.com", sourceKeys: ["leg@old.com"])
        XCTAssertTrue(try vault.enrollOrUpdate(
            displayName: "Legacy Alias",
            email: "leg@old.com",
            embedding: vLive,
            speechSeconds: 15,
            sourceMeetingID: mLive,
            allowOutlierOverride: true
        ))

        XCTAssertTrue(try vault.unmergeVoiceprintAlias(primaryKey: "primary@new.com", aliasKey: "leg@old.com"))
        let restored = try XCTUnwrap(vault.voiceprint(forPersonKey: "leg@old.com"))
        XCTAssertEqual(restored.sampleCount, 5)
        XCTAssertEqual(restored.totalSpeechSeconds, 135, accuracy: 0.01)
        XCTAssertEqual(restored.contributions?.map(\.meetingID), [mLive])
        XCTAssertGreaterThan(MeetingVoiceprintVault.cosineSimilarity(restored.centroid, vLeg), 0.95)

        // Deleting `mLive` leaves the 4 legacy samples (120s) intact rather than erasing the restored voiceprint.
        vault.removeAllContributions(forMeetingID: mLive)
        let afterLiveDelete = try XCTUnwrap(vault.voiceprint(forPersonKey: "leg@old.com"))
        XCTAssertEqual(afterLiveDelete.sampleCount, 4)
        XCTAssertEqual(afterLiveDelete.totalSpeechSeconds, 120, accuracy: 0.01)
    }

    func testMergeUnmergePreservesMixedLegacyAnd15LiveSamplesAt20Cap() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)

        let vAlias = basisVector(primaryIndex: 60)
        let vPrimary = basisVector(primaryIndex: 61)
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Rich Legacy", email: "rich@old.com", embedding: vAlias, speechSeconds: 30, sourceMeetingID: nil, now: t0))
        for i in 0..<15 {
            XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Rich Legacy", email: "rich@old.com", embedding: vAlias, speechSeconds: 10, sourceMeetingID: UUID(), now: t0.addingTimeInterval(Double((i + 1) * 60))))
        }
        for i in 0..<15 {
            XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Rich Primary", email: "rich@new.com", embedding: vPrimary, speechSeconds: 10, sourceMeetingID: UUID(), now: t0.addingTimeInterval(Double((20 + i) * 60))))
        }

        _ = try vault.mergeVoiceprints(primaryKey: "rich@new.com", sourceKeys: ["rich@old.com"])
        XCTAssertTrue(try vault.unmergeVoiceprintAlias(primaryKey: "rich@new.com", aliasKey: "rich@old.com"))

        let split = try XCTUnwrap(vault.voiceprint(forPersonKey: "rich@old.com"))
        XCTAssertEqual(split.sampleCount, 16)
        XCTAssertEqual(split.totalSpeechSeconds, 180, accuracy: 0.01)
        XCTAssertEqual(split.contributions?.count, 15)
    }

    func testReEnrollAfterUnmergeDoesNotResurrectSupersededSnapshotSample() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)

        let vPri = basisVector(primaryIndex: 70)
        let vPriUpdated = basisVector(primaryIndex: 70, secondaryIndex: 71, secondaryWeight: 0.1)
        let vAlias = basisVector(primaryIndex: 72)
        let m1 = UUID(), m2 = UUID()

        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Pri", email: "pri@acme.com", embedding: vPri, speechSeconds: 30, sourceMeetingID: m1))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Als", email: "als@acme.com", embedding: vAlias, speechSeconds: 20, sourceMeetingID: m2))

        _ = try vault.mergeVoiceprints(primaryKey: "pri@acme.com", sourceKeys: ["als@acme.com"])
        XCTAssertTrue(try vault.unmergeVoiceprintAlias(primaryKey: "pri@acme.com", aliasKey: "als@acme.com"))

        XCTAssertTrue(try vault.enrollOrUpdate(
            displayName: "Pri",
            email: "pri@acme.com",
            embedding: vPriUpdated,
            speechSeconds: 10,
            sourceMeetingID: m1,
            allowOutlierOverride: true
        ))

        _ = try vault.mergeVoiceprints(primaryKey: "pri@acme.com", sourceKeys: ["als@acme.com"])
        XCTAssertTrue(try vault.unmergeVoiceprintAlias(primaryKey: "pri@acme.com", aliasKey: "als@acme.com"))

        let afterSecondSplit = try XCTUnwrap(vault.voiceprint(forPersonKey: "pri@acme.com"))
        XCTAssertEqual(afterSecondSplit.sampleCount, 1)
        XCTAssertEqual(afterSecondSplit.totalSpeechSeconds, 10, accuracy: 0.01)
    }

    func testNameOnlyCanonicalEnrollmentKeepsNilEmailAndUnmergeClearsBorrowedEmail() throws {
        let rootA = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: rootA) }
        let vaultA = MeetingVoiceprintVault(rootURL: rootA)

        let vAlias = basisVector(primaryIndex: 80)
        let vName = basisVector(primaryIndex: 81)
        let mAlias = UUID(), mName = UUID()
        let canonical = MeetingVoiceprintVault.CanonicalEnrollmentTarget(
            personKey: "alex chen",
            displayName: "Alex Chen",
            email: nil,
            aliasKeys: ["alex@acme.com"],
            aliasEmails: ["alex@acme.com"]
        )

        XCTAssertTrue(try vaultA.enrollOrUpdate(displayName: "Alex", email: "alex@acme.com", embedding: vAlias, speechSeconds: 20, sourceMeetingID: mAlias, canonicalTarget: canonical))
        XCTAssertTrue(try vaultA.enrollOrUpdate(displayName: "Alex Chen", email: nil, embedding: vName, speechSeconds: 25, sourceMeetingID: mName, allowOutlierOverride: true, canonicalTarget: canonical))

        let mergedVP = try XCTUnwrap(vaultA.voiceprint(forPersonKey: "alex chen"))
        XCTAssertNil(mergedVP.email)
        XCTAssertTrue((mergedVP.aliasKeys ?? []).contains("alex@acme.com"))
        XCTAssertTrue((mergedVP.aliasEmails ?? []).contains("alex@acme.com"))

        XCTAssertTrue(try vaultA.unmergeVoiceprintAlias(primaryKey: "alex chen", aliasKey: "alex@acme.com"))
        let remainingA = try XCTUnwrap(vaultA.voiceprint(forPersonKey: "alex chen"))
        XCTAssertNil(remainingA.email)
        XCTAssertFalse(remainingA.matches(keyOrEmail: "alex@acme.com"))
        XCTAssertEqual(vaultA.voiceprint(forPersonKey: "alex@acme.com")?.contributions?.map(\.meetingID), [mAlias])

        // Legacy on-disk borrowed-email profile also clears the borrowed email on split.
        let rootB = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: rootB) }
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)
        struct SeedPayload: Encodable {
            let version = 1
            let voiceprints: [String: MeetingVoiceprintVault.SpeakerVoiceprint]
        }
        let borrowedVP = MeetingVoiceprintVault.SpeakerVoiceprint(
            personKey: "alex chen",
            displayName: "Alex Chen",
            email: "alex@acme.com",
            centroid: vName,
            exemplars: [vName],
            totalSpeechSeconds: 45,
            sampleCount: 2,
            lastUpdatedAt: Date(),
            contributions: [
                .init(meetingID: mName, embedding: vName, speechSeconds: 25, recordedAt: Date(), sourcePersonKey: "alex chen", sourceDisplayName: "Alex Chen", sourceEmail: nil),
                .init(meetingID: mAlias, embedding: vAlias, speechSeconds: 20, recordedAt: Date(), sourcePersonKey: "alex@acme.com", sourceDisplayName: "Alex", sourceEmail: "alex@acme.com"),
            ],
            aliasKeys: ["alex@acme.com"],
            aliasEmails: ["alex@acme.com"]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(SeedPayload(voiceprints: ["alex chen": borrowedVP]))
        try data.write(to: rootB.appendingPathComponent("speaker-voiceprints.json"))

        let vaultB = MeetingVoiceprintVault(rootURL: rootB)
        XCTAssertTrue(try vaultB.unmergeVoiceprintAlias(primaryKey: "alex chen", aliasKey: "alex@acme.com"))
        let remainingB = try XCTUnwrap(vaultB.voiceprint(forPersonKey: "alex chen"))
        XCTAssertNil(remainingB.email)
        XCTAssertFalse(remainingB.matches(keyOrEmail: "alex@acme.com"))
        XCTAssertEqual(vaultB.voiceprint(forPersonKey: "alex@acme.com")?.contributions?.map(\.meetingID), [mAlias])
    }

    func testBorrowedEmailMergedWithThirdIdentityStillSeparatesCleanlyOnUnmerge() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let vName = basisVector(primaryIndex: 90)
        let vAlias = basisVector(primaryIndex: 91)
        let vThird = basisVector(primaryIndex: 92)
        let mName = UUID(), mAlias = UUID(), mThird = UUID()

        struct SeedPayload: Encodable {
            let version = 1
            let voiceprints: [String: MeetingVoiceprintVault.SpeakerVoiceprint]
        }
        let borrowedVP = MeetingVoiceprintVault.SpeakerVoiceprint(
            personKey: "alex chen",
            displayName: "Alex Chen",
            email: "alex@acme.com",
            centroid: vName,
            exemplars: [vName],
            totalSpeechSeconds: 45,
            sampleCount: 2,
            lastUpdatedAt: Date(),
            contributions: [
                .init(meetingID: mName, embedding: vName, speechSeconds: 25, recordedAt: Date(), sourcePersonKey: "alex chen", sourceDisplayName: "Alex Chen", sourceEmail: nil),
                .init(meetingID: mAlias, embedding: vAlias, speechSeconds: 20, recordedAt: Date(), sourcePersonKey: "alex@acme.com", sourceDisplayName: "Alex", sourceEmail: "alex@acme.com"),
            ],
            aliasKeys: ["alex@acme.com"],
            aliasEmails: ["alex@acme.com"]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(SeedPayload(voiceprints: ["alex chen": borrowedVP]))
        try data.write(to: root.appendingPathComponent("speaker-voiceprints.json"))

        let vault = MeetingVoiceprintVault(rootURL: root)
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Alex Third", email: "third@other.com", embedding: vThird, speechSeconds: 15, sourceMeetingID: mThird))
        _ = try vault.mergeVoiceprints(primaryKey: "alex chen", sourceKeys: ["third@other.com"])

        XCTAssertTrue(try vault.unmergeVoiceprintAlias(primaryKey: "alex chen", aliasKey: "alex@acme.com"))
        let remaining = try XCTUnwrap(vault.voiceprint(forPersonKey: "alex chen"))
        XCTAssertNil(remaining.email)
        XCTAssertFalse(remaining.matches(keyOrEmail: "alex@acme.com"))
        XCTAssertEqual(Set(remaining.contributions?.map(\.meetingID) ?? []), [mName, mThird])

        let separatedAlias = try XCTUnwrap(vault.voiceprint(forPersonKey: "alex@acme.com"))
        XCTAssertEqual(separatedAlias.contributions?.map(\.meetingID), [mAlias])
        XCTAssertEqual(separatedAlias.sampleCount, 1)
    }

    func testPostMergeAlternatingEnrollmentsBeyond20CapSurviveUnmerge() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)

        let vA = basisVector(primaryIndex: 100)
        let vB = basisVector(primaryIndex: 101)
        let t0 = Date(timeIntervalSince1970: 1_760_100_000)

        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Speaker A", email: "a@acme.com", embedding: vA, speechSeconds: 10, sourceMeetingID: UUID(), now: t0))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Speaker B", email: "b@newco.com", embedding: vB, speechSeconds: 12, sourceMeetingID: UUID(), now: t0.addingTimeInterval(10)))

        _ = try vault.mergeVoiceprints(primaryKey: "a@acme.com", sourceKeys: ["b@newco.com"])

        for i in 1...11 {
            let baseOffset = Double(i * 60)
            XCTAssertTrue(try vault.enrollOrUpdate(
                displayName: "Speaker A",
                email: "a@acme.com",
                embedding: vA,
                speechSeconds: 10,
                sourceMeetingID: UUID(),
                allowOutlierOverride: true,
                now: t0.addingTimeInterval(baseOffset)
            ))
            XCTAssertTrue(try vault.enrollOrUpdate(
                displayName: "Speaker B",
                email: "b@newco.com",
                embedding: vB,
                speechSeconds: 12,
                sourceMeetingID: UUID(),
                allowOutlierOverride: true,
                now: t0.addingTimeInterval(baseOffset + 10)
            ))
        }

        XCTAssertTrue(try vault.unmergeVoiceprintAlias(primaryKey: "a@acme.com", aliasKey: "b@newco.com"))

        let profileA = try XCTUnwrap(vault.voiceprint(forPersonKey: "a@acme.com"))
        let profileB = try XCTUnwrap(vault.voiceprint(forPersonKey: "b@newco.com"))
        XCTAssertEqual(profileA.sampleCount, 12)
        XCTAssertEqual(profileA.totalSpeechSeconds, 120, accuracy: 0.01)
        XCTAssertEqual(profileA.contributions?.count, 12)
        XCTAssertEqual(profileB.sampleCount, 12)
        XCTAssertEqual(profileB.totalSpeechSeconds, 144, accuracy: 0.01)
        XCTAssertEqual(profileB.contributions?.count, 12)
    }

    func testNameOnlyPromotionRekeysPrimaryContributionsForCleanMergeAndSplit() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)

        let vDana = basisVector(primaryIndex: 112)
        let vOther = basisVector(primaryIndex: 113)
        let mName = UUID(), mEmail = UUID(), mOther = UUID()

        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Dana", email: nil, embedding: vDana, speechSeconds: 15, sourceMeetingID: mName))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Dana", email: "dana@acme.com", embedding: vDana, speechSeconds: 20, sourceMeetingID: mEmail))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Other Person", email: "other@acme.com", embedding: vOther, speechSeconds: 25, sourceMeetingID: mOther))

        _ = try vault.mergeVoiceprints(primaryKey: "other@acme.com", sourceKeys: ["dana@acme.com"])
        XCTAssertTrue(try vault.unmergeVoiceprintAlias(primaryKey: "other@acme.com", aliasKey: "dana@acme.com"))

        let danaAfter = try XCTUnwrap(vault.voiceprint(forPersonKey: "dana@acme.com"))
        let otherAfter = try XCTUnwrap(vault.voiceprint(forPersonKey: "other@acme.com"))
        XCTAssertEqual(Set(danaAfter.contributions?.map(\.meetingID) ?? []), [mName, mEmail])
        XCTAssertEqual(danaAfter.sampleCount, 2)
        XCTAssertEqual(danaAfter.totalSpeechSeconds, 35, accuracy: 0.01)
        XCTAssertEqual(otherAfter.contributions?.map(\.meetingID), [mOther])
        XCTAssertEqual(otherAfter.sampleCount, 1)
        XCTAssertEqual(otherAfter.totalSpeechSeconds, 25, accuracy: 0.01)
        XCTAssertFalse(otherAfter.matches(keyOrEmail: "dana@acme.com"))

        // Promoting a merged name-only profile rekeys old primary samples while preserving independent aliases.
        let vSam = basisVector(primaryIndex: 114)
        let vSamAlias = basisVector(primaryIndex: 114, secondaryIndex: 115, secondaryWeight: 0.1)
        let mSamName = UUID(), mSamOld = UUID(), mSamNew = UUID()
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Sam", email: nil, embedding: vSam, speechSeconds: 12, sourceMeetingID: mSamName))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Sam Old", email: "sam@old.com", embedding: vSamAlias, speechSeconds: 18, sourceMeetingID: mSamOld))
        _ = try vault.mergeVoiceprints(primaryKey: "name:sam", sourceKeys: ["sam@old.com"])

        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Sam", email: "sam@acme.com", embedding: vSam, speechSeconds: 22, sourceMeetingID: mSamNew))
        XCTAssertTrue(try vault.unmergeVoiceprintAlias(primaryKey: "sam@acme.com", aliasKey: "sam@old.com"))

        let samPrimary = try XCTUnwrap(vault.voiceprint(forPersonKey: "sam@acme.com"))
        let samAlias = try XCTUnwrap(vault.voiceprint(forPersonKey: "sam@old.com"))
        XCTAssertEqual(Set(samPrimary.contributions?.map(\.meetingID) ?? []), [mSamName, mSamNew])
        XCTAssertEqual(samAlias.contributions?.map(\.meetingID), [mSamOld])

        // Bare canonical name key ("sam", as stored by OrganizationStore) also promotes cleanly in place.
        let bareRoot = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: bareRoot) }
        let bareVault = MeetingVoiceprintVault(rootURL: bareRoot)
        let mBareName = UUID(), mBareOld = UUID(), mBareNew = UUID()
        let bareCanonical = MeetingVoiceprintVault.CanonicalEnrollmentTarget(
            personKey: "sam",
            displayName: "Sam",
            email: nil,
            aliasKeys: ["sam@old.com"],
            aliasEmails: ["sam@old.com"]
        )
        XCTAssertTrue(try bareVault.enrollOrUpdate(displayName: "Sam", email: nil, embedding: vSam, speechSeconds: 12, sourceMeetingID: mBareName, canonicalTarget: bareCanonical))
        XCTAssertTrue(try bareVault.enrollOrUpdate(displayName: "Sam Old", email: "sam@old.com", embedding: vSamAlias, speechSeconds: 18, sourceMeetingID: mBareOld, allowOutlierOverride: true, canonicalTarget: bareCanonical))
        XCTAssertNotNil(bareVault.loadAllVoiceprints().first(where: { $0.personKey == "sam" }))

        XCTAssertTrue(try bareVault.enrollOrUpdate(displayName: "Sam", email: "sam@acme.com", embedding: vSam, speechSeconds: 22, sourceMeetingID: mBareNew, allowOutlierOverride: true))
        XCTAssertEqual(bareVault.voiceprintCount, 1)
        XCTAssertNil(bareVault.loadAllVoiceprints().first(where: { $0.personKey == "sam" }))

        XCTAssertTrue(try bareVault.unmergeVoiceprintAlias(primaryKey: "sam@acme.com", aliasKey: "sam@old.com"))
        let barePrimary = try XCTUnwrap(bareVault.voiceprint(forPersonKey: "sam@acme.com"))
        let bareAlias = try XCTUnwrap(bareVault.voiceprint(forPersonKey: "sam@old.com"))
        XCTAssertEqual(Set(barePrimary.contributions?.map(\.meetingID) ?? []), [mBareName, mBareNew])
        XCTAssertEqual(bareAlias.contributions?.map(\.meetingID), [mBareOld])
    }

    func testMatchClustersDeduplicatesMergedAliasesAndAssignsAtMostOneSpeaker() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = MeetingVoiceprintVault(rootURL: root)

        let vAlex = basisVector(primaryIndex: 0)
        // Similarity 1 / sqrt(1 + 0.49) ≈ 0.819 — above both calendar and global auto thresholds.
        let vAlexWeak = basisVector(primaryIndex: 0, secondaryIndex: 1, secondaryWeight: 0.7)
        let vSam = basisVector(primaryIndex: 2)

        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Alex Chen", email: "alex@acme.com", embedding: vAlex, speechSeconds: 20, sourceMeetingID: UUID()))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Alex Old", email: "alex@old.com", embedding: basisVector(primaryIndex: 3), speechSeconds: 18, sourceMeetingID: UUID()))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Sam Smith", email: "sam@acme.com", embedding: vSam, speechSeconds: 20, sourceMeetingID: UUID()))
        _ = try vault.mergeVoiceprints(primaryKey: "alex@acme.com", sourceKeys: ["alex@old.com"])

        // Even when the alias candidate precedes the canonical primary, matchClusters keeps
        // one deduplicated entry per merged voiceprint and prefers the canonical primary.
        let candidates = [
            MeetingVoiceprintVault.CandidatePerson(displayName: "Alex Old", email: "alex@old.com"),
            MeetingVoiceprintVault.CandidatePerson(displayName: "Alex Chen", email: "alex@acme.com"),
            MeetingVoiceprintVault.CandidatePerson(displayName: "Sam Smith", email: "sam@acme.com"),
        ]
        let matches = vault.matchClusters(
            clusterEmbeddings: [
                "SPEAKER_0": vAlex,
                "SPEAKER_1": vAlexWeak,
            ],
            calendarCandidates: candidates,
            allowGlobalFallback: false
        )

        XCTAssertEqual(matches.count, 1)
        let bestMatch = try XCTUnwrap(matches["SPEAKER_0"])
        XCTAssertEqual(bestMatch.candidate.email, "alex@acme.com")
        XCTAssertTrue(bestMatch.isAutoAssignable, "Merged alias of the same voiceprint must not cancel auto-assign margin")
        XCTAssertNil(matches["SPEAKER_1"], "One merged voiceprint must not claim a second speaker cluster")

        // When only Alex is in the calendar invite with both merged identities, still match at most one cluster.
        let singlePersonMatches = vault.matchClusters(
            clusterEmbeddings: [
                "SPEAKER_0": vAlex,
                "SPEAKER_1": vAlexWeak,
            ],
            calendarCandidates: [
                MeetingVoiceprintVault.CandidatePerson(displayName: "Alex Old", email: "alex@old.com"),
                MeetingVoiceprintVault.CandidatePerson(displayName: "Alex Chen", email: "alex@acme.com"),
            ],
            allowGlobalFallback: false
        )
        XCTAssertEqual(singlePersonMatches.count, 1)
        XCTAssertEqual(singlePersonMatches["SPEAKER_0"]?.candidate.email, "alex@acme.com")
        XCTAssertTrue(singlePersonMatches["SPEAKER_0"]?.isAutoAssignable == true)
        XCTAssertNil(singlePersonMatches["SPEAKER_1"])
    }
}
