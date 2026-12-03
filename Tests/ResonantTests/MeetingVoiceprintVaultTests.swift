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
}
