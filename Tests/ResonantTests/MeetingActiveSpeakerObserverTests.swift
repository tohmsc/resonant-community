import XCTest
@testable import Resonant

final class MeetingActiveSpeakerObserverTests: XCTestCase {

    func testParserExtractsNamesAcrossPlatformsAndRejectsLocalChromeAndEditableFields() {
        let candidates: [MeetingActiveSpeakerParser.AXTextCandidate] = [
            .init(role: "AXStaticText", title: nil, value: "Talking: Sarah Chen (Host)", description: nil, help: nil),
            .init(role: "AXGroup", title: nil, value: nil, description: "Marcus Lee is speaking", help: nil),
            .init(role: "AXStaticText", title: "Priya Patel is talking", value: nil, description: nil, help: nil),
            .init(role: "AXStaticText", title: "Bob is presenting", value: nil, description: nil, help: nil),
            .init(role: "AXStaticText", title: "You are speaking", value: nil, description: nil, help: nil),
            .init(role: "AXStaticText", title: "Talking: Thomas (Unmuted)", value: nil, description: nil, help: nil),
            .init(role: "AXTextArea", title: nil, value: "Speaking: Eve", description: nil, help: nil),
            .init(role: "AXTextField", title: nil, value: "Frank is speaking", description: nil, help: nil),
            .init(role: "AXWebArea", title: "Mallory is talking", value: nil, description: nil, help: nil),
        ]

        let names = MeetingActiveSpeakerParser.extractSpeakingNames(
            from: candidates,
            platform: .zoom,
            excludedLocalNames: ["Thomas"]
        )

        XCTAssertEqual(names, ["Sarah Chen", "Marcus Lee", "Priya Patel"])
    }

    func testVerifiedCallWindowRejectsIdleChatAndUnrelatedTabs() {
        XCTAssertFalse(MeetingActiveSpeakerParser.isVerifiedCallWindow(
            title: "Slack - general",
            bundleID: "com.tinyspeck.slackmacgap",
            platform: .slack,
            browserURL: nil
        ))
        XCTAssertTrue(MeetingActiveSpeakerParser.isVerifiedCallWindow(
            title: "Huddle with Design - Slack",
            bundleID: "com.tinyspeck.slackmacgap",
            platform: .slack,
            browserURL: nil
        ))
        XCTAssertFalse(MeetingActiveSpeakerParser.isVerifiedCallWindow(
            title: "GitHub - Pull Request #42",
            bundleID: "com.google.Chrome",
            platform: .googleMeet,
            browserURL: "https://meet.google.com/abc-defg-hij"
        ))
        XCTAssertTrue(MeetingActiveSpeakerParser.isVerifiedCallWindow(
            title: "Meet - abc-defg-hij",
            bundleID: "com.google.Chrome",
            platform: .googleMeet,
            browserURL: "https://meet.google.com/abc-defg-hij"
        ))
        XCTAssertFalse(MeetingActiveSpeakerParser.isVerifiedCallWindow(
            title: "Calendar | Microsoft Teams",
            bundleID: "com.microsoft.teams2",
            platform: .teams,
            browserURL: nil
        ))
        XCTAssertFalse(MeetingActiveSpeakerParser.isVerifiedCallWindow(
            title: "Microsoft Teams",
            bundleID: "com.microsoft.teams2",
            platform: .teams,
            browserURL: nil
        ))
        XCTAssertTrue(MeetingActiveSpeakerParser.isVerifiedCallWindow(
            title: "Weekly Standup Meeting | Microsoft Teams",
            bundleID: "com.microsoft.teams2",
            platform: .teams,
            browserURL: nil
        ))
        XCTAssertFalse(MeetingActiveSpeakerParser.isVerifiedCallWindow(
            title: "Zoom Workplace",
            bundleID: "us.zoom.xos",
            platform: .zoom,
            browserURL: nil
        ))
        XCTAssertFalse(MeetingActiveSpeakerParser.isVerifiedCallWindow(
            title: "Zoom",
            bundleID: "us.zoom.xos",
            platform: .zoom,
            browserURL: nil
        ))
        XCTAssertTrue(MeetingActiveSpeakerParser.isVerifiedCallWindow(
            title: "Zoom Meeting",
            bundleID: "us.zoom.xos",
            platform: .zoom,
            browserURL: nil
        ))
        XCTAssertTrue(MeetingActiveSpeakerParser.isEditableControlRole("AXTextField"))
        XCTAssertTrue(MeetingActiveSpeakerParser.isEditableControlRole("AXTextArea"))
        XCTAssertFalse(MeetingActiveSpeakerParser.isEditableControlRole("AXStaticText"))
    }

    func testIdentityFusionCombinesUIObservationsAndCalendarForNewSpeakers() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("fusion-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let vault = MeetingVoiceprintVault(rootURL: tempRoot)

        let captureContext = MeetingCaptureContext(
            calendarEventID: "evt-1",
            scheduledStartAt: Date(),
            scheduledEndAt: Date().addingTimeInterval(1800),
            organizerName: "Thomas",
            attendeeNames: ["Thomas", "Sarah Chen", "Marcus Lee"],
            attendeeEmails: ["thomas@acme.com", "sarah@acme.com", "marcus@acme.com"],
            conferencingURL: "https://zoom.us/j/123456",
            calendarName: "Work",
            title: "Design Review",
            recordingOrigin: .automatic
        )

        var sarahEmb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        sarahEmb[1] = 1
        var marcusEmb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        marcusEmb[2] = 1

        let observations: [MeetingActiveSpeakerObserver.Observation] = [
            .init(speakerName: "Sarah", mediaOffsetSeconds: 2.4, platform: .zoom),
            .init(speakerName: "Sarah", mediaOffsetSeconds: 3.1, platform: .zoom),
            .init(speakerName: "Sarah", mediaOffsetSeconds: 10.5, platform: .zoom),
            .init(speakerName: "Sarah", mediaOffsetSeconds: 11.2, platform: .zoom),
            .init(speakerName: "Sarah", mediaOffsetSeconds: 20.5, platform: .zoom),
            .init(speakerName: "Marcus Lee", mediaOffsetSeconds: 6.2, platform: .zoom),
            .init(speakerName: "Marcus Lee", mediaOffsetSeconds: 7.0, platform: .zoom),
            .init(speakerName: "Marcus Lee", mediaOffsetSeconds: 14.3, platform: .zoom),
            .init(speakerName: "Marcus Lee", mediaOffsetSeconds: 15.0, platform: .zoom),
            .init(speakerName: "Marcus Lee", mediaOffsetSeconds: 24.4, platform: .zoom),
        ]

        let result = MeetingSpeakerIdentityFusion.fuse(
            remoteClusterKeys: ["participant:SPEAKER_0", "participant:SPEAKER_1"],
            clusterEmbeddings: [
                "participant:SPEAKER_0": sarahEmb,
                "participant:SPEAKER_1": marcusEmb,
            ],
            cleanSpeechDurations: [
                "participant:SPEAKER_0": 18.0,
                "participant:SPEAKER_1": 15.0,
            ],
            mediaSpansByCluster: [
                "participant:SPEAKER_0": [(start: 2.0, end: 4.5), (start: 10.0, end: 12.0), (start: 20.0, end: 22.0)],
                "participant:SPEAKER_1": [(start: 6.0, end: 8.0), (start: 14.0, end: 16.5), (start: 24.0, end: 26.0)],
            ],
            uiObservations: observations,
            captureContext: captureContext,
            userDisplayName: "Thomas",
            userEmail: "thomas@acme.com",
            vault: vault
        )

        XCTAssertEqual(result.resolvedAliases["participant:SPEAKER_0"], "Sarah Chen")
        XCTAssertEqual(result.resolvedAliases["participant:SPEAKER_1"], "Marcus Lee")
        XCTAssertEqual(result.autoEnrollments.count, 2)

        // With voiceprint learning disabled, aliases still resolve but nothing enrolls.
        let noEnrollResult = MeetingSpeakerIdentityFusion.fuse(
            remoteClusterKeys: ["participant:SPEAKER_0", "participant:SPEAKER_1"],
            clusterEmbeddings: [
                "participant:SPEAKER_0": sarahEmb,
                "participant:SPEAKER_1": marcusEmb,
            ],
            cleanSpeechDurations: [
                "participant:SPEAKER_0": 18.0,
                "participant:SPEAKER_1": 15.0,
            ],
            mediaSpansByCluster: [
                "participant:SPEAKER_0": [(start: 2.0, end: 4.5), (start: 10.0, end: 12.0), (start: 20.0, end: 22.0)],
                "participant:SPEAKER_1": [(start: 6.0, end: 8.0), (start: 14.0, end: 16.5), (start: 24.0, end: 26.0)],
            ],
            uiObservations: observations,
            captureContext: captureContext,
            userDisplayName: "Thomas",
            userEmail: "thomas@acme.com",
            vault: vault,
            allowAutoEnrollment: false
        )
        XCTAssertEqual(noEnrollResult.resolvedAliases["participant:SPEAKER_0"], "Sarah Chen")
        XCTAssertTrue(noEnrollResult.autoEnrollments.isEmpty)
    }

    func testIdentityFusionOneOnOneShortcutDoesNotBlindlyEnrollOrOverrideContradictions() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("fusion-1on1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let vault = MeetingVoiceprintVault(rootURL: tempRoot)

        let captureContext = MeetingCaptureContext(
            calendarEventID: "evt-2",
            scheduledStartAt: Date(),
            scheduledEndAt: Date().addingTimeInterval(1800),
            organizerName: "Thomas",
            attendeeNames: ["Thomas", "Priya Patel"],
            attendeeEmails: ["thomas@acme.com", "priya@acme.com"],
            conferencingURL: "https://meet.google.com/abc-defg-hij",
            calendarName: "Work",
            title: "1:1",
            recordingOrigin: .automatic
        )

        var priyaEmb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        priyaEmb[15] = 1
        var rogueEmb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        rogueEmb[88] = 1

        // 1. Uncorroborated 1:1 call can alias Priya for display, but NEVER auto-enrolls.
        let result = MeetingSpeakerIdentityFusion.fuse(
            remoteClusterKeys: ["participant:SPEAKER_0"],
            clusterEmbeddings: ["participant:SPEAKER_0": priyaEmb],
            cleanSpeechDurations: ["participant:SPEAKER_0": 24.0],
            mediaSpansByCluster: ["participant:SPEAKER_0": [(start: 1.0, end: 25.0)]],
            uiObservations: [],
            captureContext: captureContext,
            userDisplayName: "Thomas",
            userEmail: "thomas@acme.com",
            vault: vault
        )
        XCTAssertEqual(result.resolvedAliases["participant:SPEAKER_0"], "Priya Patel")
        XCTAssertTrue(result.autoEnrollments.isEmpty)

        // 2. Room Mode (allowSingleSpeakerCalendarFallback: false) must not blindly alias.
        let roomResult = MeetingSpeakerIdentityFusion.fuse(
            remoteClusterKeys: ["participant:SPEAKER_0"],
            clusterEmbeddings: ["participant:SPEAKER_0": priyaEmb],
            cleanSpeechDurations: ["participant:SPEAKER_0": 24.0],
            mediaSpansByCluster: ["participant:SPEAKER_0": [(start: 1.0, end: 25.0)]],
            uiObservations: [],
            captureContext: captureContext,
            userDisplayName: "Thomas",
            userEmail: "thomas@acme.com",
            vault: vault,
            allowSingleSpeakerCalendarFallback: false
        )
        XCTAssertTrue(roomResult.resolvedAliases.isEmpty)

        // 3. When Priya already has an enrolled voiceprint, a contradicting delegate voice is vetoed.
        XCTAssertTrue(try vault.enrollOrUpdate(
            displayName: "Priya Patel",
            email: "priya@acme.com",
            embedding: priyaEmb,
            speechSeconds: 20
        ))
        let delegateResult = MeetingSpeakerIdentityFusion.fuse(
            remoteClusterKeys: ["participant:SPEAKER_0"],
            clusterEmbeddings: ["participant:SPEAKER_0": rogueEmb],
            cleanSpeechDurations: ["participant:SPEAKER_0": 24.0],
            mediaSpansByCluster: ["participant:SPEAKER_0": [(start: 1.0, end: 25.0)]],
            uiObservations: [],
            captureContext: captureContext,
            userDisplayName: "Thomas",
            userEmail: "thomas@acme.com",
            vault: vault
        )
        XCTAssertNil(delegateResult.resolvedAliases["participant:SPEAKER_0"])
    }

    func testIdentityFusionFiltersLargeInviteListsBeforeSolver() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("fusion-large-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let vault = MeetingVoiceprintVault(rootURL: tempRoot)

        let attendees = (0..<1_000).map { "Person \($0)" }
        let emails = (0..<1_000).map { "person\($0)@acme.com" }
        let context = MeetingCaptureContext(
            calendarEventID: "evt-large",
            scheduledStartAt: Date(),
            scheduledEndAt: Date().addingTimeInterval(1800),
            organizerName: "Thomas",
            attendeeNames: attendees,
            attendeeEmails: emails,
            conferencingURL: "https://zoom.us/j/999",
            calendarName: "Work",
            title: "All Hands",
            recordingOrigin: .automatic
        )

        var emb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        emb[42] = 1
        try vault.enrollOrUpdate(displayName: "Person 777", email: "person777@acme.com", embedding: emb, speechSeconds: 10)

        let start = Date()
        let result = MeetingSpeakerIdentityFusion.fuse(
            remoteClusterKeys: ["participant:SPEAKER_0"],
            clusterEmbeddings: ["participant:SPEAKER_0": emb],
            cleanSpeechDurations: ["participant:SPEAKER_0": 15],
            mediaSpansByCluster: ["participant:SPEAKER_0": [(start: 0, end: 15)]],
            uiObservations: [],
            captureContext: context,
            userDisplayName: "Thomas",
            userEmail: "thomas@acme.com",
            vault: vault
        )
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        XCTAssertEqual(result.resolvedAliases["participant:SPEAKER_0"], "Person 777")
    }

    func testObserverRecordObservationsDeduplicatesWithinIntervalAndAccountsForPauseOffsets() {
        var observations: [MeetingActiveSpeakerObserver.Observation] = []
        var lastOffsets: [String: TimeInterval] = [:]

        let startUptime: TimeInterval = 100.0
        let startupPauses: [(start: TimeInterval, end: TimeInterval)] = [(102.0, 112.0)] // 10s paused
        let offset1 = MeetingChannelTimelineTracker.activeElapsed(
            at: 120.0,
            startedUptime: startUptime,
            completedPauses: startupPauses,
            activePauseStart: nil
        )
        XCTAssertEqual(offset1, 10.0, accuracy: 0.001)

        MeetingActiveSpeakerObserver.recordObservations(
            names: ["Alice"],
            atOffset: offset1,
            platform: .zoom,
            into: &observations,
            lastOffsetByLowerName: &lastOffsets
        )
        // Duplicate poll within 1.5s is deduplicated.
        MeetingActiveSpeakerObserver.recordObservations(
            names: ["Alice"],
            atOffset: offset1 + 0.75,
            platform: .zoom,
            into: &observations,
            lastOffsetByLowerName: &lastOffsets
        )
        // Poll >= 1.5s later is recorded.
        MeetingActiveSpeakerObserver.recordObservations(
            names: ["Alice"],
            atOffset: offset1 + 2.0,
            platform: .zoom,
            into: &observations,
            lastOffsetByLowerName: &lastOffsets
        )
        XCTAssertEqual(observations.count, 2)
    }

    func testCalendarCandidatesDoesNotDuplicateOrganizerAlreadyListedInAttendees() {
        let context = MeetingCaptureContext(
            calendarEventID: "evt-org",
            scheduledStartAt: Date(),
            scheduledEndAt: Date().addingTimeInterval(1800),
            organizerName: "Priya Patel",
            attendeeNames: ["Thomas", "Priya Patel"],
            attendeeEmails: ["thomas@acme.com", "priya@acme.com"],
            conferencingURL: "https://zoom.us/j/123",
            calendarName: "Work",
            title: "1:1",
            recordingOrigin: .automatic
        )
        let candidates = MeetingSpeakerIdentityFusion.calendarCandidates(
            from: context,
            userDisplayName: "Thomas",
            userEmail: "thomas@acme.com"
        )
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates[0].displayName, "Priya Patel")
        XCTAssertEqual(candidates[0].email, "priya@acme.com")
    }

    func testContradictedVoiceprintBlocksAliasingEvenWithStrongUIEvidence() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("fusion-contradict-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let vault = MeetingVoiceprintVault(rootURL: tempRoot)

        var aliceEmb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        aliceEmb[10] = 1
        var delegateEmb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        delegateEmb[99] = 1
        try vault.enrollOrUpdate(displayName: "Alice", email: "alice@acme.com", embedding: aliceEmb, speechSeconds: 20)

        let context = MeetingCaptureContext(
            calendarEventID: "evt-contradict",
            scheduledStartAt: Date(),
            scheduledEndAt: Date().addingTimeInterval(1800),
            organizerName: "Thomas",
            attendeeNames: ["Thomas", "Alice", "Bob"],
            attendeeEmails: ["thomas@acme.com", "alice@acme.com", "bob@acme.com"],
            conferencingURL: "https://zoom.us/j/456",
            calendarName: "Work",
            title: "Sync",
            recordingOrigin: .automatic
        )

        // Delegate joins using Alice's meeting link/tile so UI says Alice across 5 spans,
        // but acoustic voiceprint strongly contradicts Alice's enrolled voiceprint.
        let observations: [MeetingActiveSpeakerObserver.Observation] = [
            .init(speakerName: "Alice", mediaOffsetSeconds: 2.0, platform: .zoom),
            .init(speakerName: "Alice", mediaOffsetSeconds: 4.0, platform: .zoom),
            .init(speakerName: "Alice", mediaOffsetSeconds: 6.0, platform: .zoom),
            .init(speakerName: "Alice", mediaOffsetSeconds: 8.0, platform: .zoom),
            .init(speakerName: "Alice", mediaOffsetSeconds: 10.0, platform: .zoom),
        ]

        let result = MeetingSpeakerIdentityFusion.fuse(
            remoteClusterKeys: ["participant:SPEAKER_0"],
            clusterEmbeddings: ["participant:SPEAKER_0": delegateEmb],
            cleanSpeechDurations: ["participant:SPEAKER_0": 15.0],
            mediaSpansByCluster: [
                "participant:SPEAKER_0": [
                    (1.5, 2.5), (3.5, 4.5), (5.5, 6.5), (7.5, 8.5), (9.5, 10.5),
                ]
            ],
            uiObservations: observations,
            captureContext: context,
            userDisplayName: "Thomas",
            userEmail: "thomas@acme.com",
            vault: vault
        )
        XCTAssertNil(result.resolvedAliases["participant:SPEAKER_0"])
        XCTAssertTrue(result.autoEnrollments.isEmpty)
    }
}
