@preconcurrency import AVFoundation
import Foundation
import os
import ResonantSync
import SwiftData
import XCTest
@testable import Resonant

final class MeetingContinuationTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingContinuationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        InterruptedMeetingMarkerStore.clear()
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testMatcherTiersAndExclusions() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let lastWeek = now.addingTimeInterval(-7 * 24 * 3600)

        let olderSameSeries = MeetingContinuationMatcher.Candidate(
            id: UUID(),
            title: "Weekly Sync (Last Week)",
            startedAt: lastWeek,
            endedAt: lastWeek.addingTimeInterval(1800),
            scheduledStartAt: lastWeek,
            scheduledEndAt: lastWeek.addingTimeInterval(1800),
            calendarEventID: "cal-weekly",
            conferencingURL: "https://meet.google.com/abc-defg-hij",
            detectedApp: "Google Meet"
        )
        let todayCalCandidate = MeetingContinuationMatcher.Candidate(
            id: UUID(),
            title: "Weekly Sync (Today)",
            startedAt: now.addingTimeInterval(-1200),
            endedAt: now.addingTimeInterval(-600),
            scheduledStartAt: now.addingTimeInterval(-1200),
            scheduledEndAt: now.addingTimeInterval(600),
            calendarEventID: "cal-weekly",
            conferencingURL: "https://meet.google.com/abc-defg-hij?authuser=0",
            detectedApp: "Google Meet"
        )
        let zoomURLCandidate = MeetingContinuationMatcher.Candidate(
            id: UUID(),
            title: "Zoom Architecture",
            startedAt: now.addingTimeInterval(-2400),
            endedAt: now.addingTimeInterval(-1800),
            conferencingURL: "https://zoom.us/j/99887766?pwd=secret",
            detectedApp: "Zoom"
        )
        let interruptedCandidate = MeetingContinuationMatcher.Candidate(
            id: UUID(),
            title: "Interrupted Teams Call",
            startedAt: now.addingTimeInterval(-900),
            endedAt: now.addingTimeInterval(-300),
            detectedApp: "Microsoft Teams"
        )
        let autoStoppedCandidate = MeetingContinuationMatcher.Candidate(
            id: UUID(),
            title: "Quick Chat",
            startedAt: now.addingTimeInterval(-400),
            endedAt: now.addingTimeInterval(-120),
            detectedApp: "Zoom"
        )
        let activeCandidate = MeetingContinuationMatcher.Candidate(
            id: UUID(),
            title: "Currently Active",
            startedAt: now.addingTimeInterval(-100),
            endedAt: now.addingTimeInterval(-10),
            calendarEventID: "cal-active",
            activeJSONLPath: "meetings-active/live.jsonl"
        )
        let deletedCandidate = MeetingContinuationMatcher.Candidate(
            id: UUID(),
            title: "Deleted",
            startedAt: now.addingTimeInterval(-100),
            endedAt: now.addingTimeInterval(-10),
            calendarEventID: "cal-deleted",
            syncDeletedAt: now
        )
        let prepCandidate = MeetingContinuationMatcher.Candidate(
            id: UUID(),
            title: "Prep Note",
            startedAt: now.addingTimeInterval(-100),
            endedAt: now.addingTimeInterval(-10),
            calendarEventID: "cal-prep",
            isPrepEligible: true
        )
        let remotePendingCandidate = MeetingContinuationMatcher.Candidate(
            id: UUID(),
            title: "iPhone Sync Pending",
            startedAt: now.addingTimeInterval(-100),
            endedAt: now.addingTimeInterval(-10),
            calendarEventID: "cal-remote",
            needsRemoteTranscription: true
        )

        let all = [
            olderSameSeries,
            todayCalCandidate,
            zoomURLCandidate,
            interruptedCandidate,
            autoStoppedCandidate,
            activeCandidate,
            deletedCandidate,
            prepCandidate,
            remotePendingCandidate,
        ]

        // Exclusions never match
        XCTAssertNil(MeetingContinuationMatcher.match(
            target: .init(calendarEventID: "cal-active", now: now),
            in: all
        ))
        XCTAssertNil(MeetingContinuationMatcher.match(
            target: .init(calendarEventID: "cal-deleted", now: now),
            in: all
        ))
        XCTAssertNil(MeetingContinuationMatcher.match(
            target: .init(calendarEventID: "cal-prep", now: now),
            in: all
        ))
        XCTAssertNil(MeetingContinuationMatcher.match(
            target: .init(calendarEventID: "cal-remote", now: now),
            in: all
        ))

        // Tier 1: Matches today's occurrence (not last week's) strongly
        let tier1 = MeetingContinuationMatcher.match(
            target: .init(calendarEventID: "cal-weekly", scheduledStartAt: now.addingTimeInterval(-1100), now: now),
            in: [olderSameSeries, todayCalCandidate]
        )
        XCTAssertEqual(tier1?.entryID, todayCalCandidate.id)
        XCTAssertEqual(tier1?.strength, .strong)

        // Different recurring occurrence with no recent match should not continue last week's entry via Tier 1
        XCTAssertNil(MeetingContinuationMatcher.match(
            target: .init(calendarEventID: "cal-weekly", scheduledStartAt: now, now: now),
            in: [olderSameSeries]
        ))

        // Tier 2: Normalized conferencing URL match (ignores query parameters & trailing slash)
        let tier2 = MeetingContinuationMatcher.match(
            target: .init(conferencingURL: "https://zoom.us/j/99887766/", detectedAppName: "Zoom", now: now),
            in: all
        )
        XCTAssertEqual(tier2?.entryID, zoomURLCandidate.id)
        XCTAssertEqual(tier2?.strength, .strong)

        // Tier 3: Interrupted marker yields strong interrupted match
        let tier3 = MeetingContinuationMatcher.match(
            target: .init(detectedAppName: "Microsoft Teams", interruptedMeetingID: interruptedCandidate.id, now: now),
            in: all
        )
        XCTAssertEqual(tier3?.entryID, interruptedCandidate.id)
        XCTAssertEqual(tier3?.strength, .strong)
        XCTAssertEqual(tier3?.isInterrupted, true)

        // Expired interrupted marker (>30m) falls back to nil for Tier 3
        let later = now.addingTimeInterval(InterruptedMeetingMarkerStore.maxAgeSeconds + 60)
        XCTAssertNil(MeetingContinuationMatcher.match(
            target: .init(
                conferencingURL: "https://other.example.com/room",
                detectedAppName: "Different App",
                interruptedMeetingID: interruptedCandidate.id,
                now: later
            ),
            in: all
        ))

        // Tier 4: Same app within 15m -> .rejoin normally, or .strong if matches lastAutoStoppedMeetingID within 5m
        let tier4Rejoin = MeetingContinuationMatcher.match(
            target: .init(detectedAppName: "Zoom", now: now),
            in: [autoStoppedCandidate]
        )
        XCTAssertEqual(tier4Rejoin?.entryID, autoStoppedCandidate.id)
        XCTAssertEqual(tier4Rejoin?.strength, .rejoin)

        let tier4AutoStop = MeetingContinuationMatcher.match(
            target: .init(detectedAppName: "Zoom", lastAutoStoppedMeetingID: autoStoppedCandidate.id, now: now),
            in: [autoStoppedCandidate]
        )
        XCTAssertEqual(tier4AutoStop?.entryID, autoStoppedCandidate.id)
        XCTAssertEqual(tier4AutoStop?.strength, .strong)

        // mostRecentContinuable prioritizes interrupted candidate
        let recent = MeetingContinuationMatcher.mostRecentContinuable(
            in: all,
            interruptedMeetingID: interruptedCandidate.id,
            now: now
        )
        XCTAssertEqual(recent?.entryID, interruptedCandidate.id)
        XCTAssertEqual(recent?.isInterrupted, true)
    }

    func testReconstructPriorUtterancesSkipsEmptyAndNoSpeechPlaceholder() {
        let startedAt = Date(timeIntervalSince1970: 1_765_000_000)
        let markdown = """
        # Architecture Call

        ## Transcript

        **You** (0:05) <!-- speaker:you -->
        Let's review the rollout plan.

        **Sara** (0:18) <!-- speaker:participant:SPEAKER_0 -->
        Sounds good to me.

        **Transcript** (0:20)
        *No speech detected.*
        """

        let utterances = MeetingContinuationMatcher.reconstructPriorUtterances(
            fromMarkdown: markdown,
            startedAt: startedAt,
            speakerAliases: ["participant:SPEAKER_0": "Sara"]
        )
        XCTAssertEqual(utterances.count, 2)
        XCTAssertEqual(utterances[0].speaker, .you)
        XCTAssertEqual(utterances[0].text, "Let's review the rollout plan.")
        XCTAssertEqual(utterances[0].mediaOffsetSeconds, 5)
        XCTAssertEqual(utterances[1].speaker, .participant(id: "SPEAKER_0"))
        XCTAssertEqual(utterances[1].text, "Sounds good to me.")
        XCTAssertEqual(utterances[1].mediaOffsetSeconds, 18)

        let emptyMarkdown = """
        # Empty Call

        ## Transcript

        *No speech detected.*
        """
        let emptyUtterances = MeetingContinuationMatcher.reconstructPriorUtterances(
            fromMarkdown: emptyMarkdown,
            startedAt: startedAt,
            speakerAliases: [:]
        )
        XCTAssertTrue(emptyUtterances.isEmpty)
    }

    func testSpeakerMergerMatchesAliasesMaintainsOnlineContinuityAndAvoidsCollisions() {
        let baseDate = Date(timeIntervalSince1970: 1_765_000_000)

        // 1. Alias match + collision avoidance + preserving prior alias
        let prior: [MeetingUtterance] = [
            MeetingUtterance(text: "Hi", speaker: .you, timestamp: baseDate, mediaOffsetSeconds: 1),
            MeetingUtterance(text: "Hello from Alice", speaker: .participant(id: "SPEAKER_0"), timestamp: baseDate.addingTimeInterval(2), mediaOffsetSeconds: 2),
            MeetingUtterance(text: "Hello from Bob", speaker: .participant(id: "SPEAKER_1"), timestamp: baseDate.addingTimeInterval(5), mediaOffsetSeconds: 5),
        ]
        let part2: [MeetingUtterance] = [
            MeetingUtterance(text: "Alice back again", speaker: .participant(id: "SPEAKER_1"), timestamp: baseDate.addingTimeInterval(100), mediaOffsetSeconds: 100),
            MeetingUtterance(text: "New Guest joined", speaker: .participant(id: "SPEAKER_0"), timestamp: baseDate.addingTimeInterval(105), mediaOffsetSeconds: 105),
        ]
        let merged = MeetingContinuationSpeakerMerger.merge(
            priorUtterances: prior,
            priorAliases: ["participant:SPEAKER_0": "Alice", "participant:SPEAKER_1": "Bob"],
            newUtterances: part2,
            newAliases: ["participant:SPEAKER_1": "Alice", "participant:SPEAKER_0": "Charlie"],
            captureMode: .room
        )
        XCTAssertEqual(merged.utterances.count, 5)
        // Part 2's SPEAKER_1 ("Alice") remaps to SPEAKER_0
        XCTAssertEqual(merged.utterances[3].speaker, .participant(id: "SPEAKER_0"))
        // Part 2's SPEAKER_0 ("Charlie") collides with Part 1's SPEAKER_0 -> remaps to SPEAKER_2
        XCTAssertEqual(merged.utterances[4].speaker, .participant(id: "SPEAKER_2"))
        XCTAssertEqual(merged.speakerAliases["participant:SPEAKER_0"], "Alice")
        XCTAssertEqual(merged.speakerAliases["participant:SPEAKER_1"], "Bob")
        XCTAssertEqual(merged.speakerAliases["participant:SPEAKER_2"], "Charlie")

        // 2. Online call single-remote-speaker continuity when unnamed
        let singlePrior = [MeetingUtterance(text: "Part 1", speaker: .participant(id: "SPEAKER_0"), timestamp: baseDate, mediaOffsetSeconds: 1)]
        let singleNew = [MeetingUtterance(text: "Part 2", speaker: .participant(id: "SPEAKER_1"), timestamp: baseDate.addingTimeInterval(20), mediaOffsetSeconds: 20)]
        let onlineMerged = MeetingContinuationSpeakerMerger.merge(
            priorUtterances: singlePrior,
            priorAliases: [:],
            newUtterances: singleNew,
            newAliases: [:],
            captureMode: .onlineCall
        )
        XCTAssertEqual(onlineMerged.utterances[1].speaker, .participant(id: "SPEAKER_0"))
    }

    func testConcatenateAudioResamplesAndPreservesTotalDuration() throws {
        let part1URL = tempDir.appendingPathComponent("part1-16k-mono.wav")
        let part2URL = tempDir.appendingPathComponent("part2-48k-stereo.wav")
        let combinedURL = tempDir.appendingPathComponent("combined.wav")

        // Part 1: 0.5s at 16 kHz mono Float32
        let format1 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        try writeWAVFixture(at: part1URL, format: format1, frameCount: 8_000) { buffer in
            for i in 0..<8_000 {
                buffer.floatChannelData![0][i] = 0.25
            }
        }

        // Part 2: 0.5s at 48 kHz stereo Float32 (requires resampling + downmix)
        let format2 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        try writeWAVFixture(at: part2URL, format: format2, frameCount: 24_000) { buffer in
            for i in 0..<24_000 {
                buffer.floatChannelData![0][i] = -0.35
                buffer.floatChannelData![1][i] = -0.35
            }
        }

        try MeetingAudioRecorder.concatenateAudio(
            existingURL: part1URL,
            appendingURL: part2URL,
            outputURL: combinedURL
        )

        let combined = try AVAudioFile(forReading: combinedURL)
        XCTAssertEqual(combined.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(combined.processingFormat.channelCount, 1)
        let duration = try XCTUnwrap(MeetingAudioRecorder.audioDurationSeconds(at: combinedURL))
        XCTAssertEqual(duration, 1.0, accuracy: 0.05)

        let readBuf = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: combined.processingFormat,
            frameCapacity: AVAudioFrameCount(combined.length)
        ))
        try combined.read(into: readBuf)
        XCTAssertEqual(readBuf.floatChannelData![0][100], 0.25, accuracy: 0.05)
        XCTAssertEqual(readBuf.floatChannelData![0][Int(readBuf.frameLength) - 100], -0.35, accuracy: 0.1)
    }

    func testSessionWriterSeedsInitialUtterancesImmediatelyAndAppendsAfterward() async throws {
        let sessionID = UUID()
        let start = Date(timeIntervalSince1970: 1_765_000_000)
        let prior = [
            MeetingUtterance(text: "First part line", speaker: .you, timestamp: start, mediaOffsetSeconds: 2),
        ]
        let writer = try MeetingSessionWriter(sessionID: sessionID, initialUtterances: prior)
        let relPath = await writer.relativePath
        let jsonlURL = AppSupportPaths.resonantRoot().appendingPathComponent(relPath)

        // Prior utterances must already be durable in JSONL before any new utterance arrives.
        let immediateReconstruct = MeetingSessionWriter.reconstruct(from: jsonlURL)
        XCTAssertEqual(immediateReconstruct.map(\.text), ["First part line"])

        let appended = MeetingUtterance(
            text: "Continued part line",
            speaker: .them,
            timestamp: start.addingTimeInterval(65),
            mediaOffsetSeconds: 65
        )
        await writer.append(appended)
        let closed = await writer.close()
        await writer.deleteFile()

        XCTAssertEqual(closed.map(\.text), ["First part line", "Continued part line"])
        XCTAssertEqual(closed.map(\.mediaOffsetSeconds), [2, 65])
    }

    @MainActor
    func testAppStateLoadContinuationSeedReconstructsTranscriptAudioAndNotes() async throws {
        let root = tempDir.appendingPathComponent("isolated-continuation", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let meetingID = UUID()
        let startedAt = Date().addingTimeInterval(-900)
        let endedAt = Date().addingTimeInterval(-840)

        let sourceAudio = tempDir.appendingPathComponent("seed.wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        try writeWAVFixture(at: sourceAudio, format: format, frameCount: 16_000) { buffer in
            for i in 0..<16_000 {
                buffer.floatChannelData![0][i] = 0.1
            }
        }

        let completed = CompletedMeetingSession(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            detectedApp: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            suggestedTitle: "Design Sync",
            captureContext: MeetingCaptureContext(
                calendarEventID: "cal-design-1",
                scheduledStartAt: startedAt,
                scheduledEndAt: startedAt.addingTimeInterval(1800),
                organizerName: "Sara",
                attendeeNames: ["Sara", "Nik"],
                attendeeEmails: ["sara@example.com"],
                conferencingURL: "https://zoom.us/j/112233",
                calendarName: "Work",
                title: "Design Sync",
                recordingOrigin: .manual
            ),
            speakerAliases: ["you": "You", "participant:SPEAKER_0": "Sara"],
            utterances: [
                MeetingUtterance(
                    text: "Kickoff discussion on nav bar",
                    speaker: .participant(id: "SPEAKER_0"),
                    timestamp: startedAt.addingTimeInterval(15),
                    mediaOffsetSeconds: 15
                )
            ],
            liveNotes: "Keep nav minimal",
            postMeetingNotes: "Follow up on spacing",
            recordingURL: sourceAudio,
            shouldDeleteRecordingAfterSave: false,
            bookmarks: [MeetingBookmark(timestampSeconds: 12, label: "Nav decision")],
            selectedTemplateID: "engineering"
        )

        let entry = MeetingEntry(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            detectedApp: "Zoom",
            customTitle: "Design Sync",
            durationSeconds: 60,
            wordCount: 6,
            userNotes: "Keep nav minimal",
            postMeetingNotes: "Follow up on spacing",
            calendarEventID: "cal-design-1",
            scheduledStartAt: startedAt,
            scheduledEndAt: startedAt.addingTimeInterval(1800),
            organizerName: "Sara",
            conferencingURL: "https://zoom.us/j/112233",
            calendarName: "Work",
            recordingOriginRaw: MeetingRecordingOrigin.manual.rawValue,
            templateID: "engineering",
            folderID: "eng-folder",
            isPinned: true
        )
        entry.speakerAliases = ["you": "You", "participant:SPEAKER_0": "Sara"]
        entry.bookmarks = [MeetingBookmark(timestampSeconds: 12, label: "Nav decision")]

        await archiveWriter.writeMeeting(session: completed, entry: entry)
        let savedMarkdown = entry.markdownPath
        let savedOriginal = entry.originalTranscriptPath
        let savedAudio = entry.audioPath

        let inserted = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: startedAt,
                endedAt: endedAt,
                detectedApp: "Zoom",
                customTitle: "Design Sync",
                durationSeconds: 60,
                wordCount: 6,
                markdownPath: savedMarkdown,
                audioPath: savedAudio,
                userNotes: "Keep nav minimal",
                postMeetingNotes: "Follow up on spacing",
                calendarEventID: "cal-design-1",
                scheduledStartAt: startedAt,
                scheduledEndAt: startedAt.addingTimeInterval(1800),
                organizerName: "Sara",
                conferencingURL: "https://zoom.us/j/112233",
                calendarName: "Work",
                recordingOriginRaw: MeetingRecordingOrigin.manual.rawValue,
                templateID: "engineering",
                folderID: "eng-folder",
                isPinned: true
            )
            row.originalTranscriptPath = savedOriginal
            row.speakerAliases = ["you": "You", "participant:SPEAKER_0": "Sara"]
            row.bookmarks = [MeetingBookmark(timestampSeconds: 12, label: "Nav decision")]
            context.insert(row)
        }
        XCTAssertNotNil(inserted)

        let loadedSeed = await appState.loadContinuationSeed(for: meetingID)
        let seed = try XCTUnwrap(loadedSeed)
        XCTAssertEqual(seed.meetingID, meetingID)
        XCTAssertEqual(seed.originalStartedAt.timeIntervalSince1970, startedAt.timeIntervalSince1970, accuracy: 0.01)
        XCTAssertEqual(seed.priorRecordedSeconds, 60, accuracy: 0.1)
        XCTAssertEqual(seed.priorUtterances.map(\.text), ["Kickoff discussion on nav bar"])
        XCTAssertEqual(seed.priorUtterances.first?.speaker, .participant(id: "SPEAKER_0"))
        XCTAssertEqual(seed.priorUserNotes, "Keep nav minimal")
        XCTAssertEqual(seed.priorPostMeetingNotes, "Follow up on spacing")
        XCTAssertEqual(seed.priorBookmarks.map(\.label), ["Nav decision"])
        XCTAssertEqual(seed.priorFolderID, "eng-folder")
        XCTAssertEqual(seed.priorIsPinned, true)
        XCTAssertNotNil(seed.priorAudioURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: seed.priorAudioURL!.path))

        // Verify refreshing original transcript on Part 2 completion succeeds even when Part 1 locked .original.md.
        let part2 = CompletedMeetingSession(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt.addingTimeInterval(300),
            detectedApp: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            suggestedTitle: "Design Sync",
            captureContext: completed.captureContext,
            speakerAliases: seed.priorSpeakerAliases,
            utterances: seed.priorUtterances + [
                MeetingUtterance(
                    text: "Second part added cleanly",
                    speaker: .you,
                    timestamp: startedAt.addingTimeInterval(200),
                    mediaOffsetSeconds: 75
                )
            ],
            liveNotes: seed.priorUserNotes,
            postMeetingNotes: seed.priorPostMeetingNotes,
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            isContinuation: true,
            priorUtteranceCount: 1
        )
        await archiveWriter.writeMeeting(session: part2, entry: entry, refreshOriginalTranscript: true)
        let origURL = ArchiveWriter.resolveAppSupportPath(try XCTUnwrap(entry.originalTranscriptPath), appSupportRoot: root)
        let origContents = try String(contentsOf: origURL, encoding: .utf8)
        XCTAssertTrue(origContents.contains("Second part added cleanly"))
    }

    @MainActor
    func testContinuingCompletedOfflineSyncMeetingSavesWithoutDeletingPriorArchiveFiles() async throws {
        let root = tempDir.appendingPathComponent("offline-continuation", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let meetingID = UUID()
        let startedAt = Date().addingTimeInterval(-600)
        let endedAt = Date().addingTimeInterval(-540)

        let sourceAudio = tempDir.appendingPathComponent("iphone-sync.wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        try writeWAVFixture(at: sourceAudio, format: format, frameCount: 16_000) { buffer in
            for i in 0..<16_000 { buffer.floatChannelData![0][i] = 0.05 }
        }

        let importedContext = MeetingCaptureContext(
            calendarEventID: nil,
            scheduledStartAt: nil,
            scheduledEndAt: nil,
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: nil,
            calendarName: nil,
            title: "Offline iPhone Sync",
            recordingOrigin: .importedAudio
        )
        let part1 = CompletedMeetingSession(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            detectedApp: nil,
            suggestedTitle: "Offline iPhone Sync",
            captureContext: importedContext,
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(
                    text: "Synced from iPhone offline",
                    speaker: .you,
                    timestamp: startedAt.addingTimeInterval(2),
                    mediaOffsetSeconds: 2
                )
            ],
            liveNotes: "Initial mobile note",
            postMeetingNotes: "",
            recordingURL: sourceAudio,
            shouldDeleteRecordingAfterSave: false,
            isOfflineSyncOnly: true
        )

        let entry = MeetingEntry(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            customTitle: "Offline iPhone Sync",
            durationSeconds: 60,
            wordCount: 4,
            userNotes: "Initial mobile note",
            recordingOriginRaw: MeetingRecordingOrigin.importedAudio.rawValue,
            needsRemoteTranscription: false,
            offlineSyncOnly: true
        )
        await archiveWriter.writeMeeting(session: part1, entry: entry)
        let savedMarkdown = try XCTUnwrap(entry.markdownPath)
        let savedOriginal = try XCTUnwrap(entry.originalTranscriptPath)
        let savedAudio = try XCTUnwrap(entry.audioPath)

        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: startedAt,
                endedAt: endedAt,
                customTitle: "Offline iPhone Sync",
                durationSeconds: 60,
                wordCount: 4,
                markdownPath: savedMarkdown,
                audioPath: savedAudio,
                userNotes: "Initial mobile note",
                recordingOriginRaw: MeetingRecordingOrigin.importedAudio.rawValue,
                needsRemoteTranscription: false,
                offlineSyncOnly: true
            )
            row.originalTranscriptPath = savedOriginal
            context.insert(row)
        }

        let loadedSeed = await appState.loadContinuationSeed(for: meetingID)
        let seed = try XCTUnwrap(loadedSeed)
        XCTAssertEqual(seed.priorCaptureContext?.recordingOrigin, .manual, "Imported-audio continuation must sanitize origin to manual")

        let prevAutoOpen = appState.settingsManager.meetingAutoOpenEnhancedNotes
        let prevAutoOpenLive = appState.settingsManager.meetingAutoOpenLiveNotes
        let prevSummarization = appState.settingsManager.meetingSummarizationEnabled
        appState.settingsManager.meetingAutoOpenEnhancedNotes = false
        appState.settingsManager.meetingAutoOpenLiveNotes = false
        appState.settingsManager.meetingSummarizationEnabled = false
        defer {
            appState.settingsManager.meetingAutoOpenEnhancedNotes = prevAutoOpen
            appState.settingsManager.meetingAutoOpenLiveNotes = prevAutoOpenLive
            appState.settingsManager.meetingSummarizationEnabled = prevSummarization
        }
        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        let part2 = CompletedMeetingSession(
            id: meetingID,
            startedAt: startedAt,
            endedAt: Date(),
            detectedApp: nil,
            suggestedTitle: "Offline iPhone Sync",
            captureContext: seed.priorCaptureContext,
            speakerAliases: seed.priorSpeakerAliases,
            utterances: seed.priorUtterances + [
                MeetingUtterance(
                    text: "Follow up recorded on Mac",
                    speaker: .you,
                    timestamp: Date().addingTimeInterval(-10),
                    mediaOffsetSeconds: 70
                )
            ],
            liveNotes: seed.priorUserNotes,
            postMeetingNotes: seed.priorPostMeetingNotes,
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            isContinuation: true,
            priorUtteranceCount: seed.priorUtterances.count
        )

        let saved = await manager.onImportSessionEnded?(part2) ?? false
        XCTAssertTrue(saved, "Continuing a completed offline-synced meeting must succeed")

        let updated = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        XCTAssertEqual(updated.audioPath, savedAudio)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ArchiveWriter.resolveAppSupportPath(savedAudio, appSupportRoot: root).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ArchiveWriter.resolveAppSupportPath(savedMarkdown, appSupportRoot: root).path))
    }

    func testAdHocBrowserCallsWithDifferentURLsDoNotAutoMerge() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let candidateID = UUID()

        let withSavedURL = MeetingContinuationMatcher.Candidate(
            id: candidateID,
            title: "Meet Call 1",
            startedAt: now.addingTimeInterval(-300),
            endedAt: now.addingTimeInterval(-60),
            conferencingURL: "https://meet.google.com/aaa-bbbb-ccc",
            detectedApp: "Google Chrome"
        )
        let noSavedURL = MeetingContinuationMatcher.Candidate(
            id: candidateID,
            title: "Ad Hoc Chrome Call",
            startedAt: now.addingTimeInterval(-300),
            endedAt: now.addingTimeInterval(-60),
            conferencingURL: nil,
            detectedApp: "Google Chrome"
        )

        let targetWithDifferentURL = MeetingContinuationMatcher.Target(
            conferencingURL: "https://meet.google.com/xxx-yyyy-zzz",
            detectedAppName: "Google Chrome",
            lastAutoStoppedMeetingID: candidateID,
            now: now
        )

        XCTAssertNil(
            MeetingContinuationMatcher.match(target: targetWithDifferentURL, in: [withSavedURL]),
            "Different conferencing URL must never auto-merge with earlier ad hoc browser call"
        )
        let matchWithoutPriorURL = MeetingContinuationMatcher.match(target: targetWithDifferentURL, in: [noSavedURL])
        XCTAssertNotEqual(
            matchWithoutPriorURL?.strength,
            .strong,
            "Auto-stop same-app match must not promote to .strong when target has an explicit conferencing URL that differs or lacks prior URL proof"
        )

        // Same unscheduled URL after 90 minutes should not auto-merge either (60m ad-hoc window).
        let staleTarget = MeetingContinuationMatcher.Target(
            conferencingURL: "https://meet.google.com/aaa-bbbb-ccc",
            detectedAppName: "Google Chrome",
            now: now.addingTimeInterval(90 * 60)
        )
        XCTAssertNil(MeetingContinuationMatcher.match(target: staleTarget, in: [withSavedURL]))
    }

    func testBackToBackCleanExitAndConflictingURLsDoNotAutoMerge() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let priorID = UUID()

        // Tier 1: matching calendarEventID with conflicting conferencing URLs must never merge.
        let calCandidate = MeetingContinuationMatcher.Candidate(
            id: priorID,
            title: "Morning Meet",
            startedAt: now.addingTimeInterval(-1_800),
            endedAt: now.addingTimeInterval(-60),
            scheduledStartAt: now.addingTimeInterval(-1_800),
            scheduledEndAt: now,
            calendarEventID: "cal-evt-shared",
            conferencingURL: "https://meet.google.com/aaa-bbbb-ccc",
            detectedApp: "Google Chrome"
        )
        let conflictingURLTarget = MeetingContinuationMatcher.Target(
            calendarEventID: "cal-evt-shared",
            scheduledStartAt: now.addingTimeInterval(-1_800),
            conferencingURL: "https://meet.google.com/xyz-uvwx-rst",
            detectedAppName: "Google Chrome",
            now: now
        )
        XCTAssertNil(
            MeetingContinuationMatcher.match(target: conflictingURLTarget, in: [calCandidate]),
            "Distinct room URLs must never auto-merge through Tier 1 calendar matching"
        )

        // Tier 4: back-to-back native Zoom call within 5 minutes after a clean farewell stop
        // stays a .rejoin suggestion instead of promoting to .strong auto-merge.
        let zoomCandidate = MeetingContinuationMatcher.Candidate(
            id: priorID,
            title: "10am Zoom",
            startedAt: now.addingTimeInterval(-1_800),
            endedAt: now.addingTimeInterval(-90),
            conferencingURL: nil,
            detectedApp: "Zoom"
        )
        let cleanExitTarget = MeetingContinuationMatcher.Target(
            detectedAppName: "Zoom",
            lastAutoStoppedMeetingID: priorID,
            lastAutoStopWasCleanExit: true,
            now: now
        )
        let cleanExitMatch = MeetingContinuationMatcher.match(target: cleanExitTarget, in: [zoomCandidate])
        XCTAssertEqual(cleanExitMatch?.strength, .rejoin)

        let crashOrAmbiguousTarget = MeetingContinuationMatcher.Target(
            detectedAppName: "Zoom",
            lastAutoStoppedMeetingID: priorID,
            lastAutoStopWasCleanExit: false,
            now: now
        )
        let crashMatch = MeetingContinuationMatcher.match(target: crashOrAmbiguousTarget, in: [zoomCandidate])
        XCTAssertEqual(crashMatch?.strength, .strong)
    }

    @MainActor
    func testArchiveWriterAtomicallyPreservesAudioAndRelocksOriginalOnFailure() async throws {
        let root = tempDir.appendingPathComponent("archive-atomic", isDirectory: true)
        let writer = ArchiveWriter(appSupportRoot: root)
        let start = Date(timeIntervalSince1970: 1_765_000_000)

        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let firstAudio = tempDir.appendingPathComponent("first.wav")
        let replacementAudio = tempDir.appendingPathComponent("second.wav")
        try writeWAVFixture(at: firstAudio, format: format, frameCount: 8_000) { buf in
            for i in 0..<8_000 { buf.floatChannelData![0][i] = 0.1 }
        }
        try writeWAVFixture(at: replacementAudio, format: format, frameCount: 24_000) { buf in
            for i in 0..<24_000 { buf.floatChannelData![0][i] = 0.2 }
        }

        let meetingID = UUID()
        let session1 = CompletedMeetingSession(
            id: meetingID,
            startedAt: start,
            endedAt: start.addingTimeInterval(10),
            detectedApp: nil,
            suggestedTitle: "Atomic Test",
            captureContext: nil,
            speakerAliases: [:],
            utterances: [MeetingUtterance(text: "Part 1", speaker: .you, timestamp: start, mediaOffsetSeconds: 1)],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: firstAudio,
            shouldDeleteRecordingAfterSave: false
        )
        let entry = MeetingEntry(id: meetingID, startedAt: start, endedAt: start.addingTimeInterval(10), durationSeconds: 10, wordCount: 2)
        let write1 = await writer.writeMeeting(session: session1, entry: entry)
        XCTAssertTrue(write1.didCopyRecordingToArchive)
        let mdPath = try XCTUnwrap(entry.markdownPath)
        let origPath = try XCTUnwrap(entry.originalTranscriptPath)
        let origURL = ArchiveWriter.resolveAppSupportPath(origPath, appSupportRoot: root)
        let archivedWAVURL = ArchiveWriter.resolveAppSupportPath(try XCTUnwrap(entry.audioPath), appSupportRoot: root)

        // Removing/corrupting source before replace leaves destination intact and original locked.
        let missingAudio = tempDir.appendingPathComponent("does-not-exist.wav")
        let sessionMissing = CompletedMeetingSession(
            id: meetingID,
            startedAt: start,
            endedAt: start.addingTimeInterval(20),
            detectedApp: nil,
            suggestedTitle: "Atomic Test",
            captureContext: nil,
            speakerAliases: [:],
            utterances: session1.utterances,
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: missingAudio,
            shouldDeleteRecordingAfterSave: false,
            isContinuation: true,
            priorUtteranceCount: 1
        )
        let writeMissing = await writer.writeMeeting(session: sessionMissing, entry: entry, refreshOriginalTranscript: false)
        XCTAssertFalse(writeMissing.didCopyRecordingToArchive)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archivedWAVURL.path), "Existing archived WAV must stay intact when new source is missing")

        // Valid replacement atomically updates WAV duration.
        let session2 = CompletedMeetingSession(
            id: meetingID,
            startedAt: start,
            endedAt: start.addingTimeInterval(30),
            detectedApp: nil,
            suggestedTitle: "Atomic Test",
            captureContext: nil,
            speakerAliases: [:],
            utterances: session1.utterances,
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: replacementAudio,
            shouldDeleteRecordingAfterSave: false,
            isContinuation: true,
            priorUtteranceCount: 1
        )
        let write2 = await writer.writeMeeting(session: session2, entry: entry, refreshOriginalTranscript: true)
        XCTAssertTrue(write2.didCopyRecordingToArchive)
        XCTAssertEqual(MeetingAudioRecorder.audioDurationSeconds(at: archivedWAVURL) ?? 0, 1.5, accuracy: 0.1)

        // Failed overwrite with empty content leaves existing .original.md locked/immutable.
        let failedRefresh = await writer.ensureImmutableOriginalTranscript(
            markdownPath: mdPath,
            originalMarkdown: "",
            overwriteExisting: true
        )
        XCTAssertNil(failedRefresh)
        let attrs = try FileManager.default.attributesOfItem(atPath: origURL.path)
        XCTAssertEqual(attrs[.immutable] as? Bool, true)
        ArchiveWriter.restoreWritePermissionsIfNeeded(at: origURL)
    }

    @MainActor
    func testFailedContinuationStartPreservesInterruptedMarkerAndCancelsRefinement() async throws {
        InterruptedMeetingMarkerStore.clear()
        defer { InterruptedMeetingMarkerStore.clear() }

        let root = tempDir.appendingPathComponent("failed-start-marker", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let meetingID = UUID()
        let startedAt = Date().addingTimeInterval(-300)
        let endedAt = Date().addingTimeInterval(-120)
        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: startedAt,
                endedAt: endedAt,
                customTitle: "Interrupted Meeting",
                durationSeconds: 180,
                wordCount: 5
            )
            context.insert(row)
        }
        InterruptedMeetingMarkerStore.save(meetingID: meetingID, endedAt: endedAt)

        // Cancel continuation startup deterministically at startSession entry without touching live audio hardware;
        // aborts cleanly, preserves the interrupted marker, and cancels any pending Part 1 refinement.
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        appState.wireMeetingRecorderForTesting()
        let taskBox = OSAllocatedUnfairLock<Task<Bool, Never>?>(initialState: nil)
        manager.debugOnStartSessionEntered = {
            while taskBox.withLock({ $0 }) == nil {
                try? await Task.sleep(for: .milliseconds(1))
            }
            taskBox.withLock { $0 }?.cancel()
        }
        defer { manager.debugOnStartSessionEntered = nil }

        let continuationTask = Task { @MainActor in
            await appState.continueMeetingRecording(meetingID: meetingID, startOrigin: .app)
        }
        taskBox.withLock { $0 = continuationTask }
        let continued = await continuationTask.value
        XCTAssertFalse(continued)
        XCTAssertEqual(InterruptedMeetingMarkerStore.loadValid()?.meetingID, meetingID)
        XCTAssertTrue(appState.cancelledMeetingRefinementIDs.contains(meetingID))
    }

    @MainActor
    func testPart2OrphanCrashPreservesAudioAlignedOffsetsForPart3() async throws {
        let root = tempDir.appendingPathComponent("part2-orphan-crash", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let manager = MeetingRecorderManager()
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let meetingID = UUID()
        let part1Start = Date(timeIntervalSince1970: 1_765_000_000)
        let part1End = part1Start.addingTimeInterval(600) // 10 min

        let wavURL = tempDir.appendingPathComponent("part1.wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        try writeWAVFixture(at: wavURL, format: format, frameCount: 32_000) { buffer in // 2s fixture WAV
            for i in 0..<32_000 { buffer.floatChannelData![0][i] = 0.05 }
        }

        let part1 = CompletedMeetingSession(
            id: meetingID,
            startedAt: part1Start,
            endedAt: part1End,
            detectedApp: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            suggestedTitle: "Long Gap Multi-Part",
            captureContext: nil,
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(
                    text: "Part one note",
                    speaker: .you,
                    timestamp: part1Start.addingTimeInterval(5),
                    mediaOffsetSeconds: 1.5
                )
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: wavURL,
            shouldDeleteRecordingAfterSave: false
        )
        let entry = MeetingEntry(
            id: meetingID,
            startedAt: part1Start,
            endedAt: part1End,
            detectedApp: "Zoom",
            customTitle: "Long Gap Multi-Part",
            durationSeconds: 600,
            wordCount: 3
        )
        await archiveWriter.writeMeeting(session: part1, entry: entry)

        // Simulate crash 2 minutes into Part 2 after a 30-minute gap (42 minutes after part1Start).
        let jsonlRelative = "meetings-active/\(meetingID.uuidString).jsonl"
        let jsonlURL = root.appendingPathComponent(jsonlRelative)
        try FileManager.default.createDirectory(at: jsonlURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let records = [
            MeetingSessionRecord(speaker: .you, text: "Part one note", timestamp: part1Start.addingTimeInterval(5), mediaOffsetSeconds: 1.5),
            MeetingSessionRecord(speaker: .you, text: "Part two before crash", timestamp: part1Start.addingTimeInterval(2460), mediaOffsetSeconds: 720),
        ]
        var payload = Data()
        for r in records {
            payload.append(try enc.encode(r))
            payload.append(Data("\n".utf8))
        }
        try payload.write(to: jsonlURL)
        try FileManager.default.setAttributes(
            [.modificationDate: part1Start.addingTimeInterval(2520)], // 42 min after Part 1 start
            ofItemAtPath: jsonlURL.path
        )

        let savedAudioPath = entry.audioPath
        let savedMarkdownPath = entry.markdownPath
        let savedOriginalPath = entry.originalTranscriptPath
        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: part1Start,
                endedAt: nil,
                detectedApp: "Zoom",
                customTitle: "Long Gap Multi-Part",
                durationSeconds: 600,
                wordCount: 3,
                markdownPath: savedMarkdownPath,
                audioPath: savedAudioPath,
                activeJSONLPath: jsonlRelative
            )
            row.originalTranscriptPath = savedOriginalPath
            context.insert(row)
        }

        let recovery = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            onlySessionIDs: [meetingID],
            appSupportRoot: root
        )
        XCTAssertEqual(recovery.recoveredCount, 1)

        let recoveredRow = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        // Recovered duration uses max(prior duration=600, maxOffset=720) == 720s, NOT 2520s (42m gap inflation).
        XCTAssertEqual(recoveredRow.durationSeconds, 720, accuracy: 0.5)

        let loadedPart3Seed = await appState.loadContinuationSeed(for: meetingID)
        let part3Seed = try XCTUnwrap(loadedPart3Seed)
        XCTAssertEqual(part3Seed.priorRecordedSeconds, 720, accuracy: 0.5)
        XCTAssertEqual(part3Seed.effectiveBaseMediaOffsetSeconds, 2.0, accuracy: 0.25, "Audio offsets for Part 3 must align to the actual Part 1 WAV duration rather than the 42m wall-clock delta")
    }

    @MainActor
    func testContinuingOfflineSyncMeetingSuppressesStartAndCompletionWebhooks() async throws {
        let root = tempDir.appendingPathComponent("offline-webhook-suppression", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let outbox = MeetingWebhookOutbox(fileURL: root.appendingPathComponent("webhook-outbox.json"))
        let webhookSender = MeetingWebhookSender(
            outbox: outbox,
            urlSession: URLSession(configuration: .ephemeral)
        )
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root),
            meetingWebhookSender: webhookSender
        )
        appState.authManager.onActiveSessionChanged = nil
        webhookSender.configure(
            secretProvider: { .unavailable("test stub") },
            activeSessionProvider: { [weak appState] in
                appState?.authManager.activeSessionID
            }
        )

        let settings = appState.settingsManager
        let prevWebhookEnabled = settings.meetingWebhookEnabled
        let prevWebhookURL = settings.meetingWebhookURL
        let prevAutoOpen = settings.meetingAutoOpenEnhancedNotes
        let prevAutoOpenLive = settings.meetingAutoOpenLiveNotes
        let prevSummarization = settings.meetingSummarizationEnabled
        let prevHotMic = settings.hotMicEnabled
        let prevPauseMedia = settings.pauseMediaWhileRecording
        let prevAuthToken = settings.authToken
        let prevCloudAuthToken = settings.cloudAuthToken
        let prevRefreshToken = settings.refreshToken
        let prevUserId = settings.userId
        let prevUserEmail = settings.userEmail
        let prevUserDisplayName = settings.userDisplayName
        let prevUserAvatarURL = settings.userAvatarURL
        let prevTier = appState.convexClient.subscriptionTier
        let prevCloudAccess = appState.convexClient.hasCloudAccess
        let defaultsKeys = [
            "cachedSubscriptionUserID",
            "cachedSubscriptionTier",
            "cachedSubscriptionHasCloudAccess",
            "cachedSubscriptionIsTrial",
            "cachedSubscriptionHasUsedTrial",
            "cachedSubscriptionTrialDaysRemaining",
            "cachedSubscriptionWeeklyUsageCount",
            "cachedSubscriptionWeeklyUsageLimit",
            "cachedSubscriptionWeeklyWordCount",
            "cachedSubscriptionLastSyncedAt",
            AuthManager.persistedSessionIDDefaultsKey,
            AuthManager.persistedSessionUserIDDefaultsKey,
        ]
        var prevDefaults: [String: Any] = [:]
        for key in defaultsKeys {
            if let value = AppDefaults.suite.object(forKey: key) {
                prevDefaults[key] = value
            }
        }
        defer {
            settings.meetingWebhookEnabled = prevWebhookEnabled
            settings.meetingWebhookURL = prevWebhookURL
            settings.meetingAutoOpenEnhancedNotes = prevAutoOpen
            settings.meetingAutoOpenLiveNotes = prevAutoOpenLive
            settings.meetingSummarizationEnabled = prevSummarization
            settings.hotMicEnabled = prevHotMic
            settings.pauseMediaWhileRecording = prevPauseMedia
            settings.authToken = prevAuthToken
            settings.cloudAuthToken = prevCloudAuthToken
            settings.refreshToken = prevRefreshToken
            settings.userId = prevUserId
            settings.userEmail = prevUserEmail
            settings.userDisplayName = prevUserDisplayName
            settings.userAvatarURL = prevUserAvatarURL
            appState.convexClient.subscriptionTier = prevTier
            appState.convexClient.hasCloudAccess = prevCloudAccess
            for key in defaultsKeys {
                AppDefaults.suite.set(prevDefaults[key], forKey: key)
            }
            appState.refreshPremiumFeatureAccess()
        }

        try await appState.authManager.applyAuthenticatedSession(
            ConvexAuthTokens(
                token: "header-offline.payload-offline.signature-offline",
                refreshToken: "refresh-offline"
            )
        ) { _ in
            ConvexAuthUser(_id: "user-offline", email: "offline@example.com", name: "Offline Tester")
        }
        appState.convexClient.subscriptionTier = "pro"
        appState.convexClient.hasCloudAccess = true
        appState.refreshPremiumFeatureAccess()
        settings.meetingWebhookEnabled = true
        settings.meetingWebhookURL = "http://localhost:9/webhook"
        settings.meetingAutoOpenEnhancedNotes = false
        settings.meetingAutoOpenLiveNotes = false
        settings.meetingSummarizationEnabled = false
        settings.hotMicEnabled = false
        settings.pauseMediaWhileRecording = false

        XCTAssertTrue(appState.canFireMeetingWebhooks)
        XCTAssertNotNil(appState.authManager.activeSessionID)

        let meetingID = UUID()
        let startedAt = Date().addingTimeInterval(-600)
        let endedAt = Date().addingTimeInterval(-540)
        let importedContext = MeetingCaptureContext(
            calendarEventID: nil,
            scheduledStartAt: nil,
            scheduledEndAt: nil,
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: nil,
            calendarName: nil,
            title: "Offline Sync Webhook Test",
            recordingOrigin: .importedAudio
        )
        let part1 = CompletedMeetingSession(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            detectedApp: nil,
            suggestedTitle: "Offline Sync Webhook Test",
            captureContext: importedContext,
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(
                    text: "Offline part one secret",
                    speaker: .you,
                    timestamp: startedAt.addingTimeInterval(2),
                    mediaOffsetSeconds: 2
                )
            ],
            liveNotes: "Private mobile note",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            isOfflineSyncOnly: true
        )
        let entry = MeetingEntry(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            customTitle: "Offline Sync Webhook Test",
            durationSeconds: 60,
            wordCount: 4,
            userNotes: "Private mobile note",
            summary: "Prior confidential summary",
            recordingOriginRaw: MeetingRecordingOrigin.importedAudio.rawValue,
            needsRemoteTranscription: false,
            offlineSyncOnly: true
        )
        await archiveWriter.writeMeeting(session: part1, entry: entry)
        let savedMarkdown = try XCTUnwrap(entry.markdownPath)
        let savedOriginal = try XCTUnwrap(entry.originalTranscriptPath)

        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: startedAt,
                endedAt: endedAt,
                customTitle: "Offline Sync Webhook Test",
                durationSeconds: 60,
                wordCount: 4,
                markdownPath: savedMarkdown,
                userNotes: "Private mobile note",
                summary: "Prior confidential summary",
                recordingOriginRaw: MeetingRecordingOrigin.importedAudio.rawValue,
                needsRemoteTranscription: false,
                offlineSyncOnly: true
            )
            row.originalTranscriptPath = savedOriginal
            context.insert(row)
        }

        let loadedSeed = await appState.loadContinuationSeed(for: meetingID)
        let seed = try XCTUnwrap(loadedSeed)

        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)

        let offlineStartInfo = MeetingSessionInfo(
            id: meetingID,
            startedAt: startedAt,
            detectedApp: nil,
            suggestedTitle: "Offline Sync Webhook Test",
            captureContext: seed.priorCaptureContext,
            captureMode: .onlineCall,
            transcriptionBackendAtStart: "parakeet",
            jsonlRelativePath: "meetings-active/\(meetingID.uuidString).jsonl",
            jsonlURL: tempDir.appendingPathComponent("\(meetingID.uuidString).jsonl"),
            selectedTemplateID: nil,
            isContinuation: true
        )
        manager.debugInstallActiveSession(offlineStartInfo)
        manager.onSessionAccepted?(meetingID)
        await manager.onSessionStarted?(offlineStartInfo)

        let part2 = CompletedMeetingSession(
            id: meetingID,
            startedAt: startedAt,
            endedAt: Date(),
            detectedApp: nil,
            suggestedTitle: "Offline Sync Webhook Test",
            captureContext: seed.priorCaptureContext,
            speakerAliases: seed.priorSpeakerAliases,
            utterances: seed.priorUtterances + [
                MeetingUtterance(
                    text: "Offline part two secret",
                    speaker: .you,
                    timestamp: Date().addingTimeInterval(-5),
                    mediaOffsetSeconds: 70
                )
            ],
            liveNotes: seed.priorUserNotes,
            postMeetingNotes: seed.priorPostMeetingNotes,
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            isContinuation: true,
            priorUtteranceCount: seed.priorUtterances.count
        )
        let savedOffline = await manager.onSessionEndedDidPersist?(part2) ?? false
        XCTAssertTrue(savedOffline)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(dataStore.meetingEntry(id: meetingID)?.offlineSyncOnly, true)
        let offlineEnvelopes = await outbox.recent()
        XCTAssertTrue(offlineEnvelopes.isEmpty, "Offline-only continued meeting must suppress start and completion webhooks")

        // Positive control: a standard non-offline meeting fires both start and completion webhooks.
        let controlID = UUID()
        let controlStart = Date()
        let controlInfo = MeetingSessionInfo(
            id: controlID,
            startedAt: controlStart,
            detectedApp: nil,
            suggestedTitle: "Online Webhook Control",
            captureContext: .adHoc(title: "Online Webhook Control", recordingOrigin: .manual),
            captureMode: .onlineCall,
            transcriptionBackendAtStart: "parakeet",
            jsonlRelativePath: "meetings-active/\(controlID.uuidString).jsonl",
            jsonlURL: tempDir.appendingPathComponent("\(controlID.uuidString).jsonl"),
            selectedTemplateID: nil,
            isContinuation: false
        )
        manager.debugInstallActiveSession(controlInfo)
        manager.onSessionAccepted?(controlID)
        await manager.onSessionStarted?(controlInfo)
        let controlCompleted = CompletedMeetingSession(
            id: controlID,
            startedAt: controlStart,
            endedAt: controlStart.addingTimeInterval(30),
            detectedApp: nil,
            suggestedTitle: "Online Webhook Control",
            captureContext: .adHoc(title: "Online Webhook Control", recordingOrigin: .manual),
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(
                    text: "Standard meeting line",
                    speaker: .you,
                    timestamp: controlStart.addingTimeInterval(5),
                    mediaOffsetSeconds: 5
                )
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )
        let savedControl = await manager.onSessionEndedDidPersist?(controlCompleted) ?? false
        XCTAssertTrue(savedControl)

        var controlEnvelopes: [MeetingWebhookOutbox.Envelope] = []
        for _ in 0..<50 {
            controlEnvelopes = await outbox.recent()
            if controlEnvelopes.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(Set(controlEnvelopes.map(\.event)), Set(["meeting.started", "meeting.completed"]))
        await webhookSender.reconcileDestination(currentURL: "", isEnabled: false)
    }

    @MainActor
    func testEndSessionPreservesJSONLWhenPersistenceFailsAndDeletesOnSuccess() async throws {
        let initialUtterance = MeetingUtterance(
            text: "Preserve until persisted",
            speaker: .you,
            timestamp: Date(),
            mediaOffsetSeconds: 1
        )

        let failWriter = try MeetingSessionWriter(sessionID: UUID(), initialUtterances: [initialUtterance])
        let failRelPath = await failWriter.relativePath
        let failJSONLURL = AppSupportPaths.resonantRoot().appendingPathComponent(failRelPath)
        defer { try? FileManager.default.removeItem(at: failJSONLURL) }

        let failManager = MeetingRecorderManager()
        let failEngine = MeetingTranscriptionEngine()
        XCTAssertTrue(failManager.configureForStopTesting(writer: failWriter, engine: failEngine))
        failManager.onSessionEndedDidPersist = { _ in false }
        await failManager.endSession()
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: failJSONLURL.path),
            "Active JSONL must remain on disk when onSessionEndedDidPersist returns false"
        )

        let okWriter = try MeetingSessionWriter(sessionID: UUID(), initialUtterances: [initialUtterance])
        let okRelPath = await okWriter.relativePath
        let okJSONLURL = AppSupportPaths.resonantRoot().appendingPathComponent(okRelPath)
        defer { try? FileManager.default.removeItem(at: okJSONLURL) }

        let okManager = MeetingRecorderManager()
        let okEngine = MeetingTranscriptionEngine()
        XCTAssertTrue(okManager.configureForStopTesting(writer: okWriter, engine: okEngine))
        okManager.onSessionEndedDidPersist = { _ in true }
        await okManager.endSession()
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: okJSONLURL.path),
            "Active JSONL must be deleted after onSessionEndedDidPersist returns true"
        )
    }

    @MainActor
    func testSweepOrphanedMeetingAudioDirectoryPreservesRecoveredPartAudio() throws {
        let root = tempDir.appendingPathComponent("sweep-recovered-audio", isDirectory: true)
        let activeAudioDir = root.appendingPathComponent("meetings-active/audio", isDirectory: true)
        let recoveredAudioDir = root.appendingPathComponent("meetings-recovered/audio", isDirectory: true)
        try FileManager.default.createDirectory(at: activeAudioDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: recoveredAudioDir, withIntermediateDirectories: true)

        let strayURL = activeAudioDir.appendingPathComponent("stray.wav")
        let recoveredPartURL = recoveredAudioDir.appendingPathComponent("\(UUID().uuidString.lowercased())-part-12345.wav")
        try Data("stray".utf8).write(to: strayURL)
        try Data("part2".utf8).write(to: recoveredPartURL)

        MeetingRecorderManager.sweepOrphanedMeetingAudioDirectory(appSupportRoot: root)

        XCTAssertFalse(FileManager.default.fileExists(atPath: strayURL.path), "Stray file in meetings-active/audio should be removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: recoveredPartURL.path), "Preserved segment in meetings-recovered/audio must survive orphan sweep")
    }

    @MainActor
    func testContinuationMarkdownFailurePreservesRecoveryAndFailedOriginalRefreshFallsBackToMarkdown() async throws {
        let root = tempDir.appendingPathComponent("continuation-durability", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let settings = appState.settingsManager
        let prevAutoOpen = settings.meetingAutoOpenEnhancedNotes
        let prevAutoOpenLive = settings.meetingAutoOpenLiveNotes
        let prevSummarization = settings.meetingSummarizationEnabled
        let prevHotMic = settings.hotMicEnabled
        let prevPauseMedia = settings.pauseMediaWhileRecording
        defer {
            settings.meetingAutoOpenEnhancedNotes = prevAutoOpen
            settings.meetingAutoOpenLiveNotes = prevAutoOpenLive
            settings.meetingSummarizationEnabled = prevSummarization
            settings.hotMicEnabled = prevHotMic
            settings.pauseMediaWhileRecording = prevPauseMedia
        }
        settings.meetingAutoOpenEnhancedNotes = false
        settings.meetingAutoOpenLiveNotes = false
        settings.meetingSummarizationEnabled = false
        settings.hotMicEnabled = false
        settings.pauseMediaWhileRecording = false

        let meetingID = UUID()
        let part1Start = Date(timeIntervalSince1970: 1_765_000_000)
        let part1End = part1Start.addingTimeInterval(300)
        let part1Utterance = MeetingUtterance(
            text: "Part one durable text",
            speaker: .you,
            timestamp: part1Start.addingTimeInterval(5),
            mediaOffsetSeconds: 5
        )
        let part1 = CompletedMeetingSession(
            id: meetingID,
            startedAt: part1Start,
            endedAt: part1End,
            detectedApp: nil,
            suggestedTitle: "Durability Regression",
            captureContext: .adHoc(title: "Durability Regression", recordingOrigin: .manual),
            speakerAliases: [:],
            utterances: [part1Utterance],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )
        let part1Entry = MeetingEntry(
            id: meetingID,
            startedAt: part1Start,
            endedAt: part1End,
            customTitle: "Durability Regression",
            durationSeconds: 300,
            wordCount: 4
        )
        await archiveWriter.writeMeeting(session: part1, entry: part1Entry)
        let savedMarkdown = try XCTUnwrap(part1Entry.markdownPath)
        let savedOriginal = try XCTUnwrap(part1Entry.originalTranscriptPath)
        let markdownURL = ArchiveWriter.resolveAppSupportPath(savedMarkdown, appSupportRoot: root)
        let dayDirURL = markdownURL.deletingLastPathComponent()
        let origURL = ArchiveWriter.resolveAppSupportPath(savedOriginal, appSupportRoot: root)

        let activeJSONLRelative = "meetings-active/\(meetingID.uuidString).jsonl"
        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: part1Start,
                endedAt: part1End,
                customTitle: "Durability Regression",
                durationSeconds: 300,
                wordCount: 4,
                markdownPath: savedMarkdown,
                activeJSONLPath: activeJSONLRelative
            )
            row.originalTranscriptPath = savedOriginal
            context.insert(row)
        }

        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dayDirURL.path)
            ArchiveWriter.restoreWritePermissionsIfNeeded(at: origURL)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: origURL.path)
        }

        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)

        let part2 = CompletedMeetingSession(
            id: meetingID,
            startedAt: part1Start,
            endedAt: part1End.addingTimeInterval(120),
            detectedApp: nil,
            suggestedTitle: "Durability Regression",
            captureContext: .adHoc(title: "Durability Regression", recordingOrigin: .manual),
            speakerAliases: [:],
            utterances: [
                part1Utterance,
                MeetingUtterance(
                    text: "Part two survives failure",
                    speaker: .them,
                    timestamp: part1End.addingTimeInterval(30),
                    mediaOffsetSeconds: 310
                )
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            isContinuation: true,
            priorUtteranceCount: 1
        )

        // Phase A: Make the archive directory read-only so Markdown write fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dayDirURL.path)
        let failedSave = await manager.onSessionEndedDidPersist?(part2) ?? true
        XCTAssertFalse(failedSave, "Continuation save must fail when Markdown archive write fails")
        XCTAssertEqual(
            dataStore.meetingEntry(id: meetingID)?.activeJSONLPath,
            activeJSONLRelative,
            "Active JSONL recovery marker must stay intact when continuation save fails"
        )

        // Phase B: Restore archive directory write access, but block .original.md overwrite with a read-only directory.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dayDirURL.path)
        ArchiveWriter.restoreWritePermissionsIfNeeded(at: origURL)
        try FileManager.default.removeItem(at: origURL)
        try FileManager.default.createDirectory(at: origURL, withIntermediateDirectories: true)
        try Data("lock".utf8).write(to: origURL.appendingPathComponent("child.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: origURL.path)

        let savedPhaseB = await manager.onSessionEndedDidPersist?(part2) ?? false
        ArchiveWriter.restoreWritePermissionsIfNeeded(at: origURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: origURL.path)

        XCTAssertTrue(savedPhaseB)
        let updatedRow = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        XCTAssertNil(updatedRow.originalTranscriptPath, "Failed .original.md refresh must clear stale originalTranscriptPath")

        let nextSeed = await appState.loadContinuationSeed(for: meetingID)
        let unwrappedNextSeed = try XCTUnwrap(nextSeed)
        XCTAssertEqual(unwrappedNextSeed.priorUtterances.count, 2)
        XCTAssertTrue(
            unwrappedNextSeed.priorUtterances.contains(where: { $0.text.contains("survives failure") }),
            "Part 3 continuation seed must fall back to updated markdownPath containing Part 2 utterances (got: \(unwrappedNextSeed.priorUtterances.map(\.text)))"
        )
    }

    @MainActor
    func testPeerTombstoneDuringOfflineContinuationDoesNotResurrectOrEmitWebhooks() async throws {
        let root = tempDir.appendingPathComponent("peer-tombstone-offline-continuation", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let outbox = MeetingWebhookOutbox(fileURL: root.appendingPathComponent("webhook-outbox.json"))
        let webhookSender = MeetingWebhookSender(
            outbox: outbox,
            urlSession: URLSession(configuration: .ephemeral)
        )
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root),
            meetingWebhookSender: webhookSender
        )
        appState.authManager.onActiveSessionChanged = nil
        webhookSender.configure(
            secretProvider: { .unavailable("test stub") },
            activeSessionProvider: { [weak appState] in
                appState?.authManager.activeSessionID
            }
        )

        let settings = appState.settingsManager
        let prevWebhookEnabled = settings.meetingWebhookEnabled
        let prevWebhookURL = settings.meetingWebhookURL
        let prevAutoOpen = settings.meetingAutoOpenEnhancedNotes
        let prevAutoOpenLive = settings.meetingAutoOpenLiveNotes
        let prevSummarization = settings.meetingSummarizationEnabled
        let prevHotMic = settings.hotMicEnabled
        let prevPauseMedia = settings.pauseMediaWhileRecording
        let prevAuthToken = settings.authToken
        let prevCloudAuthToken = settings.cloudAuthToken
        let prevRefreshToken = settings.refreshToken
        let prevUserId = settings.userId
        let prevUserEmail = settings.userEmail
        let prevUserDisplayName = settings.userDisplayName
        let prevUserAvatarURL = settings.userAvatarURL
        let prevTier = appState.convexClient.subscriptionTier
        let prevCloudAccess = appState.convexClient.hasCloudAccess
        let defaultsKeys = [
            "cachedSubscriptionUserID",
            "cachedSubscriptionTier",
            "cachedSubscriptionHasCloudAccess",
            "cachedSubscriptionIsTrial",
            "cachedSubscriptionHasUsedTrial",
            "cachedSubscriptionTrialDaysRemaining",
            "cachedSubscriptionWeeklyUsageCount",
            "cachedSubscriptionWeeklyUsageLimit",
            "cachedSubscriptionWeeklyWordCount",
            "cachedSubscriptionLastSyncedAt",
            AuthManager.persistedSessionIDDefaultsKey,
            AuthManager.persistedSessionUserIDDefaultsKey,
        ]
        var prevDefaults: [String: Any] = [:]
        for key in defaultsKeys {
            if let value = AppDefaults.suite.object(forKey: key) {
                prevDefaults[key] = value
            }
        }
        defer {
            settings.meetingWebhookEnabled = prevWebhookEnabled
            settings.meetingWebhookURL = prevWebhookURL
            settings.meetingAutoOpenEnhancedNotes = prevAutoOpen
            settings.meetingAutoOpenLiveNotes = prevAutoOpenLive
            settings.meetingSummarizationEnabled = prevSummarization
            settings.hotMicEnabled = prevHotMic
            settings.pauseMediaWhileRecording = prevPauseMedia
            settings.authToken = prevAuthToken
            settings.cloudAuthToken = prevCloudAuthToken
            settings.refreshToken = prevRefreshToken
            settings.userId = prevUserId
            settings.userEmail = prevUserEmail
            settings.userDisplayName = prevUserDisplayName
            settings.userAvatarURL = prevUserAvatarURL
            appState.convexClient.subscriptionTier = prevTier
            appState.convexClient.hasCloudAccess = prevCloudAccess
            for key in defaultsKeys {
                AppDefaults.suite.set(prevDefaults[key], forKey: key)
            }
            appState.refreshPremiumFeatureAccess()
        }

        try await appState.authManager.applyAuthenticatedSession(
            ConvexAuthTokens(
                token: "header-tombstone.payload-tombstone.signature-tombstone",
                refreshToken: "refresh-tombstone"
            )
        ) { _ in
            ConvexAuthUser(_id: "user-tombstone", email: "tombstone@example.com", name: "Tombstone Tester")
        }
        appState.convexClient.subscriptionTier = "pro"
        appState.convexClient.hasCloudAccess = true
        appState.refreshPremiumFeatureAccess()
        settings.meetingWebhookEnabled = true
        settings.meetingWebhookURL = "http://localhost:9/webhook"
        settings.meetingAutoOpenEnhancedNotes = false
        settings.meetingAutoOpenLiveNotes = false
        settings.meetingSummarizationEnabled = false
        settings.hotMicEnabled = false
        settings.pauseMediaWhileRecording = false

        let meetingID = UUID()
        let startedAt = Date().addingTimeInterval(-600)
        let endedAt = Date().addingTimeInterval(-540)
        let importedContext = MeetingCaptureContext(
            calendarEventID: nil,
            scheduledStartAt: nil,
            scheduledEndAt: nil,
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: nil,
            calendarName: nil,
            title: "Peer Deleted Offline Sync",
            recordingOrigin: .importedAudio
        )
        let part1 = CompletedMeetingSession(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            detectedApp: nil,
            suggestedTitle: "Peer Deleted Offline Sync",
            captureContext: importedContext,
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(
                    text: "Confidential offline line",
                    speaker: .you,
                    timestamp: startedAt.addingTimeInterval(2),
                    mediaOffsetSeconds: 2
                )
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            isOfflineSyncOnly: true
        )
        let entry = MeetingEntry(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            customTitle: "Peer Deleted Offline Sync",
            durationSeconds: 60,
            wordCount: 3,
            recordingOriginRaw: MeetingRecordingOrigin.importedAudio.rawValue,
            needsRemoteTranscription: false,
            offlineSyncOnly: true
        )
        await archiveWriter.writeMeeting(session: part1, entry: entry)
        let savedMarkdown = try XCTUnwrap(entry.markdownPath)
        let savedOriginal = try XCTUnwrap(entry.originalTranscriptPath)

        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: startedAt,
                endedAt: endedAt,
                customTitle: "Peer Deleted Offline Sync",
                durationSeconds: 60,
                wordCount: 3,
                markdownPath: savedMarkdown,
                recordingOriginRaw: MeetingRecordingOrigin.importedAudio.rawValue,
                needsRemoteTranscription: false,
                offlineSyncOnly: true
            )
            row.originalTranscriptPath = savedOriginal
            context.insert(row)
        }

        let loadedSeed = await appState.loadContinuationSeed(for: meetingID)
        let seed = try XCTUnwrap(loadedSeed)
        XCTAssertTrue(seed.isOfflineSyncOnly)

        // Simulate peer deletion + tombstone removing the active SwiftData row before Part 2 finalizes.
        try appState.localMeetingSyncManager.commitMeetingDeletions([meetingID]) {
            guard let ctx = dataStore.context else { return }
            let targetID = meetingID
            let descriptor = FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == targetID })
            for victim in (try? ctx.fetch(descriptor)) ?? [] {
                ctx.delete(victim)
            }
            _ = dataStore.saveChanges()
        }
        ArchiveWriter.restoreWritePermissionsIfNeeded(
            at: ArchiveWriter.resolveAppSupportPath(savedOriginal, appSupportRoot: root)
        )
        try? DataStore.removeMeetingFiles(
            markdownPath: savedMarkdown,
            originalTranscriptPath: savedOriginal,
            refinedTranscriptPath: nil,
            audioPath: nil,
            activeJSONLPath: nil,
            appSupportRoot: root
        )
        XCTAssertTrue(appState.localMeetingSyncManager.hasMeetingTombstone(id: meetingID))
        XCTAssertNil(dataStore.meetingEntry(id: meetingID))

        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        manager.onSessionAccepted?(meetingID)

        let offlineStartInfo = MeetingSessionInfo(
            id: meetingID,
            startedAt: startedAt,
            detectedApp: nil,
            suggestedTitle: "Peer Deleted Offline Sync",
            captureContext: seed.priorCaptureContext,
            captureMode: .onlineCall,
            transcriptionBackendAtStart: "parakeet",
            jsonlRelativePath: "meetings-active/\(meetingID.uuidString).jsonl",
            jsonlURL: tempDir.appendingPathComponent("\(meetingID.uuidString).jsonl"),
            selectedTemplateID: nil,
            isContinuation: true,
            isOfflineSyncOnly: seed.isOfflineSyncOnly
        )
        manager.debugInstallActiveSession(offlineStartInfo)
        await manager.onSessionStarted?(offlineStartInfo)
        XCTAssertNil(dataStore.meetingEntry(id: meetingID), "Peer-deleted continuation must not recreate a SwiftData row in onSessionStarted")

        let part2 = CompletedMeetingSession(
            id: meetingID,
            startedAt: startedAt,
            endedAt: Date(),
            detectedApp: nil,
            suggestedTitle: "Peer Deleted Offline Sync",
            captureContext: seed.priorCaptureContext,
            speakerAliases: seed.priorSpeakerAliases,
            utterances: seed.priorUtterances + [
                MeetingUtterance(
                    text: "Second part recorded before peer deletion settled",
                    speaker: .you,
                    timestamp: Date().addingTimeInterval(-5),
                    mediaOffsetSeconds: 70
                )
            ],
            liveNotes: seed.priorUserNotes,
            postMeetingNotes: seed.priorPostMeetingNotes,
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            isOfflineSyncOnly: seed.isOfflineSyncOnly,
            isContinuation: true,
            priorUtteranceCount: seed.priorUtterances.count
        )

        let didHandleEnd = await manager.onSessionEndedDidPersist?(part2) ?? false
        XCTAssertTrue(didHandleEnd, "Tombstoned continuation must clean up active JSONL without failing forever")
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertNil(dataStore.meetingEntry(id: meetingID), "Peer-deleted offline meeting must not be resurrected by continuation save")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: ArchiveWriter.resolveAppSupportPath(savedMarkdown, appSupportRoot: root).path),
            "Tombstoned continuation must not rewrite archive markdown"
        )
        let envelopes = await outbox.recent()
        XCTAssertTrue(envelopes.isEmpty, "Tombstoned offline continuation must suppress all outbound webhooks")
        await webhookSender.reconcileDestination(currentURL: "", isEnabled: false)
    }

    @MainActor
    func testContinuationArchiveAudioFailureMovesCombinedWAVToRecoveredDirectoryAndSurvivesSweep() async throws {
        let root = tempDir.appendingPathComponent("combined-audio-archive-fail", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let settings = appState.settingsManager
        let prevAutoOpen = settings.meetingAutoOpenEnhancedNotes
        let prevAutoOpenLive = settings.meetingAutoOpenLiveNotes
        let prevSummarization = settings.meetingSummarizationEnabled
        let prevHotMic = settings.hotMicEnabled
        let prevPauseMedia = settings.pauseMediaWhileRecording
        defer {
            settings.meetingAutoOpenEnhancedNotes = prevAutoOpen
            settings.meetingAutoOpenLiveNotes = prevAutoOpenLive
            settings.meetingSummarizationEnabled = prevSummarization
            settings.hotMicEnabled = prevHotMic
            settings.pauseMediaWhileRecording = prevPauseMedia
        }
        settings.meetingAutoOpenEnhancedNotes = false
        settings.meetingAutoOpenLiveNotes = false
        settings.meetingSummarizationEnabled = false
        settings.hotMicEnabled = false
        settings.pauseMediaWhileRecording = false

        let meetingID = UUID()
        let part1Start = Date(timeIntervalSince1970: 1_765_000_000)
        let part1End = part1Start.addingTimeInterval(120)
        let part1Utterance = MeetingUtterance(
            text: "Part one audio note",
            speaker: .you,
            timestamp: part1Start.addingTimeInterval(2),
            mediaOffsetSeconds: 2
        )
        let part1 = CompletedMeetingSession(
            id: meetingID,
            startedAt: part1Start,
            endedAt: part1End,
            detectedApp: nil,
            suggestedTitle: "Combined Audio Fallback",
            captureContext: .adHoc(title: "Combined Audio Fallback", recordingOrigin: .manual),
            speakerAliases: [:],
            utterances: [part1Utterance],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )
        let part1Entry = MeetingEntry(
            id: meetingID,
            startedAt: part1Start,
            endedAt: part1End,
            customTitle: "Combined Audio Fallback",
            durationSeconds: 120,
            wordCount: 4
        )
        await archiveWriter.writeMeeting(session: part1, entry: part1Entry)
        let savedMarkdown = try XCTUnwrap(part1Entry.markdownPath)
        let savedOriginal = try XCTUnwrap(part1Entry.originalTranscriptPath)
        let markdownURL = ArchiveWriter.resolveAppSupportPath(savedMarkdown, appSupportRoot: root)
        let dayDirURL = markdownURL.deletingLastPathComponent()
        let markdownStem = markdownURL.deletingPathExtension().lastPathComponent
        let destWAVURL = dayDirURL.appendingPathComponent("\(markdownStem).wav")

        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: part1Start,
                endedAt: part1End,
                customTitle: "Combined Audio Fallback",
                durationSeconds: 120,
                wordCount: 4,
                markdownPath: savedMarkdown
            )
            row.originalTranscriptPath = savedOriginal
            context.insert(row)
        }

        // Block copying the combined WAV into the archive while allowing Markdown to save.
        try FileManager.default.createDirectory(at: destWAVURL, withIntermediateDirectories: true)
        try Data("block".utf8).write(to: destWAVURL.appendingPathComponent("child.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: destWAVURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destWAVURL.path)
            ArchiveWriter.restoreWritePermissionsIfNeeded(
                at: ArchiveWriter.resolveAppSupportPath(savedOriginal, appSupportRoot: root)
            )
        }

        let activeAudioDir = root.appendingPathComponent("meetings-active/audio", isDirectory: true)
        try FileManager.default.createDirectory(at: activeAudioDir, withIntermediateDirectories: true)
        let combinedURL = activeAudioDir.appendingPathComponent("\(meetingID.uuidString.lowercased())-combined.wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        try writeWAVFixture(at: combinedURL, format: format, frameCount: 16_000) { buffer in
            for i in 0..<16_000 { buffer.floatChannelData![0][i] = 0.05 }
        }

        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        let part2 = CompletedMeetingSession(
            id: meetingID,
            startedAt: part1Start,
            endedAt: part1End.addingTimeInterval(60),
            detectedApp: nil,
            suggestedTitle: "Combined Audio Fallback",
            captureContext: .adHoc(title: "Combined Audio Fallback", recordingOrigin: .manual),
            speakerAliases: [:],
            utterances: [
                part1Utterance,
                MeetingUtterance(
                    text: "Part two recorded audio",
                    speaker: .you,
                    timestamp: part1End.addingTimeInterval(10),
                    mediaOffsetSeconds: 130
                )
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: combinedURL,
            shouldDeleteRecordingAfterSave: true,
            isContinuation: true,
            priorUtteranceCount: 1
        )

        let saved = await manager.onSessionEndedDidPersist?(part2) ?? false
        XCTAssertTrue(saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: combinedURL.path), "Combined WAV must be moved out of meetings-active/audio on archive copy failure")

        let recoveredAudioDir = root.appendingPathComponent("meetings-recovered/audio", isDirectory: true)
        let recoveredFiles = try FileManager.default.contentsOfDirectory(at: recoveredAudioDir, includingPropertiesForKeys: nil)
        let preserved = recoveredFiles.first {
            $0.lastPathComponent.hasPrefix("\(meetingID.uuidString.lowercased())-combined-")
                && $0.pathExtension.lowercased() == "wav"
        }
        let preservedURL = try XCTUnwrap(preserved, "Combined WAV must be moved into meetings-recovered/audio")

        MeetingRecorderManager.sweepOrphanedMeetingAudioDirectory(appSupportRoot: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: preservedURL.path), "Preserved combined WAV must survive routine orphan sweeps")

        // Explicit deletion and Clear Workspace must remove recovered combined audio for this meeting.
        try DataStore.removeMeetingFiles(
            meetingID: meetingID,
            markdownPath: nil,
            originalTranscriptPath: nil,
            refinedTranscriptPath: nil,
            audioPath: nil,
            activeJSONLPath: nil,
            appSupportRoot: root
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: preservedURL.path), "Explicit meeting deletion must remove recovered combined WAV")

        let clearTargetURL = recoveredAudioDir.appendingPathComponent("\(UUID().uuidString.lowercased())-part-999.wav")
        try Data("clear".utf8).write(to: clearTargetURL)
        XCTAssertTrue(MeetingRecorderManager.clearRecoveredMeetingAudioDirectory(appSupportRoot: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: clearTargetURL.path), "Clear Workspace directory wipe must remove recovered WAVs")
    }

    @MainActor
    func testOrphanRecoveryOfContinuedMeetingClearsStalePart1RefinedTranscript() async throws {
        let root = tempDir.appendingPathComponent("orphan-clears-refined", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let manager = MeetingRecorderManager()

        let meetingID = UUID()
        let part1Start = Date(timeIntervalSince1970: 1_765_000_000)
        let part1End = part1Start.addingTimeInterval(300)
        let part1Utterance = MeetingUtterance(
            text: "Part one baseline text",
            speaker: .you,
            timestamp: part1Start.addingTimeInterval(5),
            mediaOffsetSeconds: 5
        )
        let part1 = CompletedMeetingSession(
            id: meetingID,
            startedAt: part1Start,
            endedAt: part1End,
            detectedApp: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            suggestedTitle: "Refined Continuation Orphan",
            captureContext: nil,
            speakerAliases: [:],
            utterances: [part1Utterance],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )
        let part1Entry = MeetingEntry(
            id: meetingID,
            startedAt: part1Start,
            endedAt: part1End,
            detectedApp: "Zoom",
            customTitle: "Refined Continuation Orphan",
            durationSeconds: 300,
            wordCount: 4
        )
        await archiveWriter.writeMeeting(session: part1, entry: part1Entry)
        let savedMarkdown = try XCTUnwrap(part1Entry.markdownPath)
        let savedOriginal = try XCTUnwrap(part1Entry.originalTranscriptPath)
        let markdownURL = ArchiveWriter.resolveAppSupportPath(savedMarkdown, appSupportRoot: root)
        let stem = markdownURL.deletingPathExtension().lastPathComponent
        let dayDirRel = (savedMarkdown as NSString).deletingLastPathComponent
        let refinedRelPath = "\(dayDirRel)/\(stem).\(UUID().uuidString.lowercased()).refined.md"
        let refinedURL = ArchiveWriter.resolveAppSupportPath(refinedRelPath, appSupportRoot: root)
        try Data("Stale Part one refined overlay only".utf8).write(to: refinedURL)

        let jsonlRelative = "meetings-active/\(meetingID.uuidString).jsonl"
        let jsonlURL = root.appendingPathComponent(jsonlRelative)
        try FileManager.default.createDirectory(at: jsonlURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let records = [
            MeetingSessionRecord(speaker: .you, text: "Part one baseline text", timestamp: part1Start.addingTimeInterval(5), mediaOffsetSeconds: 5),
            MeetingSessionRecord(speaker: .them, text: "Part two orphan recovery text", timestamp: part1End.addingTimeInterval(45), mediaOffsetSeconds: 345),
        ]
        var payload = Data()
        for r in records {
            payload.append(try enc.encode(r))
            payload.append(Data("\n".utf8))
        }
        try payload.write(to: jsonlURL)

        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: part1Start,
                endedAt: nil,
                detectedApp: "Zoom",
                customTitle: "Refined Continuation Orphan",
                durationSeconds: 300,
                wordCount: 4,
                markdownPath: savedMarkdown,
                activeJSONLPath: jsonlRelative
            )
            row.originalTranscriptPath = savedOriginal
            row.refinedTranscriptPath = refinedRelPath
            row.refinedTranscriptModel = "test-model"
            row.refinedTranscriptUpdatedAt = part1End
            row.preRefinementSummary = "Old summary"
            row.hasPreRefinementSummaryBackup = true
            context.insert(row)
        }
        defer {
            ArchiveWriter.restoreWritePermissionsIfNeeded(
                at: ArchiveWriter.resolveAppSupportPath(savedOriginal, appSupportRoot: root)
            )
        }

        let recovery = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            onlySessionIDs: [meetingID],
            appSupportRoot: root
        )
        XCTAssertEqual(recovery.recoveredCount, 1)

        let updated = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        XCTAssertNil(updated.refinedTranscriptPath, "Orphan recovery must clear stale Part 1 refinedTranscriptPath")
        XCTAssertNil(updated.refinedTranscriptModel)
        XCTAssertNil(updated.refinedTranscriptUpdatedAt)
        XCTAssertNil(updated.preRefinementSummary)
        XCTAssertNil(updated.hasPreRefinementSummaryBackup)
        XCTAssertFalse(FileManager.default.fileExists(atPath: refinedURL.path), "Stale Part 1 refined overlay must be removed from disk")

        let updatedMarkdownPath = try XCTUnwrap(updated.markdownPath)
        let markdownContents = try String(
            contentsOf: ArchiveWriter.resolveAppSupportPath(updatedMarkdownPath, appSupportRoot: root),
            encoding: .utf8
        )
        XCTAssertTrue(markdownContents.contains("Part two orphan recovery text"))
    }

    @MainActor
    func testQueuedSummaryRewriteSkipsDiskWriteWhenInvalidatedBeforeCoordinatorTurn() async throws {
        let root = tempDir.appendingPathComponent("queued-summary-cancellation", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let archiveWriter = ArchiveWriter(appSupportRoot: root)

        let start = Date(timeIntervalSince1970: 1_765_000_000)
        let meetingID = UUID()
        let entry = MeetingEntry(
            id: meetingID,
            startedAt: start,
            endedAt: start.addingTimeInterval(600),
            customTitle: "Queued Cancellation Test",
            durationSeconds: 600,
            wordCount: 5,
            summary: "Current Part 2 summary"
        )
        entry.enhancedNotes = "Current Part 2 enhanced notes"
        let session = CompletedMeetingSession(
            id: meetingID,
            startedAt: start,
            endedAt: start.addingTimeInterval(600),
            detectedApp: nil,
            suggestedTitle: "Queued Cancellation Test",
            captureContext: nil,
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(text: "Part two transcript text", speaker: .you, timestamp: start.addingTimeInterval(5), mediaOffsetSeconds: 5)
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )
        await archiveWriter.writeMeeting(session: session, entry: entry, summary: "Current Part 2 summary")
        let relPath = try XCTUnwrap(entry.markdownPath)
        let originalPath = try XCTUnwrap(entry.originalTranscriptPath)
        let url = ArchiveWriter.resolveAppSupportPath(relPath, appSupportRoot: root)
        defer {
            ArchiveWriter.restoreWritePermissionsIfNeeded(
                at: ArchiveWriter.resolveAppSupportPath(originalPath, appSupportRoot: root)
            )
        }
        let initialContents = try String(contentsOf: url, encoding: .utf8)

        let (blockerStream, blockerContinuation) = AsyncStream<Void>.makeStream()
        let coordinatorEntered = OSAllocatedUnfairLock(initialState: false)
        let holderTask = Task {
            await ArchiveWriter.fileCoordinator.runAsync(for: url) {
                coordinatorEntered.withLock { $0 = true }
                for await _ in blockerStream {
                    break
                }
            }
        }
        while !coordinatorEntered.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(2))
        }

        let shouldProceedLock = OSAllocatedUnfairLock(initialState: true)
        let summaryTask = Task {
            await archiveWriter.rewriteMeetingSummary(
                markdownPath: relPath,
                newSummary: "Stale Part 1 summary",
                shouldProceed: { shouldProceedLock.withLock { $0 } }
            )
        }
        let sectionTask = Task {
            await archiveWriter.rewriteMeetingSection(
                markdownPath: relPath,
                heading: "Enhanced Notes",
                body: "Stale Part 1 enhanced notes",
                shouldProceed: { shouldProceedLock.withLock { $0 } }
            )
        }
        try await Task.sleep(for: .milliseconds(15))

        // Invalidate while queued behind holderTask before releasing the coordinator turn.
        shouldProceedLock.withLock { $0 = false }
        blockerContinuation.finish()

        await holderTask.value
        let didRewriteSummary = await summaryTask.value
        let didRewriteSection = await sectionTask.value
        XCTAssertFalse(didRewriteSummary)
        XCTAssertFalse(didRewriteSection)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), initialContents, "Invalidated queued operations must not overwrite archive markdown")

        // Control: when valid, coordinator rewrites normally.
        let controlOK = await archiveWriter.rewriteMeetingSummary(
            markdownPath: relPath,
            newSummary: "Fresh valid summary",
            shouldProceed: { true }
        )
        XCTAssertTrue(controlOK)
        XCTAssertTrue((try String(contentsOf: url, encoding: .utf8)).contains("Fresh valid summary"))

        // Cancelled full-archive fallback must not overwrite disk inside dayMutationLock.
        let staleEntry = MeetingEntry(
            id: meetingID,
            startedAt: start,
            endedAt: start.addingTimeInterval(600),
            customTitle: "Stale Fallback",
            durationSeconds: 600,
            wordCount: 5,
            summary: "Stale fallback summary"
        )
        let fallbackWrite = await archiveWriter.writeMeeting(
            session: session,
            entry: staleEntry,
            summary: "Stale fallback summary",
            shouldProceed: { false }
        )
        XCTAssertFalse(fallbackWrite.didCopyRecordingToArchive)
        XCTAssertNil(staleEntry.markdownPath)
        let finalContents = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(finalContents.contains("Fresh valid summary"))
        XCTAssertFalse(finalContents.contains("Stale fallback summary"))
    }

    @MainActor
    func testTombstonedContinuationCleanupDoesNotDeleteNewerPeerRevision() async throws {
        let root = tempDir.appendingPathComponent("tombstone-cleanup-vs-peer-revision", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        defer { appState.beforeTombstonedContinuationCleanupForTesting = nil }

        let settings = appState.settingsManager
        let prevAutoOpen = settings.meetingAutoOpenEnhancedNotes
        let prevAutoOpenLive = settings.meetingAutoOpenLiveNotes
        let prevSummarization = settings.meetingSummarizationEnabled
        let prevHotMic = settings.hotMicEnabled
        let prevPauseMedia = settings.pauseMediaWhileRecording
        defer {
            settings.meetingAutoOpenEnhancedNotes = prevAutoOpen
            settings.meetingAutoOpenLiveNotes = prevAutoOpenLive
            settings.meetingSummarizationEnabled = prevSummarization
            settings.hotMicEnabled = prevHotMic
            settings.pauseMediaWhileRecording = prevPauseMedia
        }
        settings.meetingAutoOpenEnhancedNotes = false
        settings.meetingAutoOpenLiveNotes = false
        settings.meetingSummarizationEnabled = false
        settings.hotMicEnabled = false
        settings.pauseMediaWhileRecording = false

        let meetingID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_765_000_000)
        let part1End = t0.addingTimeInterval(120)
        let part1 = CompletedMeetingSession(
            id: meetingID,
            startedAt: t0,
            endedAt: part1End,
            detectedApp: nil,
            suggestedTitle: "Part One Meeting",
            captureContext: .adHoc(title: "Part One Meeting", recordingOrigin: .manual),
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(
                    text: "Initial discussion before peer delete",
                    speaker: .you,
                    timestamp: t0.addingTimeInterval(2),
                    mediaOffsetSeconds: 2
                )
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )
        let initialArchiveEntry = MeetingEntry(
            id: meetingID,
            startedAt: t0,
            endedAt: part1End,
            customTitle: "Part One Meeting",
            durationSeconds: 120,
            wordCount: 5
        )
        await archiveWriter.writeMeeting(session: part1, entry: initialArchiveEntry)
        let savedMarkdown = try XCTUnwrap(initialArchiveEntry.markdownPath)
        let savedOriginal = try XCTUnwrap(initialArchiveEntry.originalTranscriptPath)
        let initialOriginalURL = ArchiveWriter.resolveAppSupportPath(savedOriginal, appSupportRoot: root)
        defer { ArchiveWriter.restoreWritePermissionsIfNeeded(at: initialOriginalURL) }

        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: t0,
                endedAt: part1End,
                customTitle: "Part One Meeting",
                durationSeconds: 120,
                wordCount: 5,
                markdownPath: savedMarkdown
            )
            row.originalTranscriptPath = savedOriginal
            context.insert(row)
        }
        let initialRow = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        appState.feedManager.record(initialRow)

        let loadedSeed = await appState.loadContinuationSeed(for: meetingID)
        let seed = try XCTUnwrap(loadedSeed)
        let adapter = appState.localMeetingSyncManager.makeStorageAdapter(
            onRemoteAudioNeedingTranscription: { _ in }
        )

        let t1 = t0.addingTimeInterval(300)
        let peerDeletion = SyncMeetingRecord(
            id: meetingID,
            title: nil,
            startedAt: t0,
            syncUpdatedAt: t1,
            syncDeletedAt: t1,
            sourceDeviceID: "iphone-peer"
        )
        try await adapter.upsertSyncRecords([peerDeletion])
        let observedT1 = try XCTUnwrap(appState.localMeetingSyncManager.meetingTombstone(for: meetingID))
        XCTAssertNil(dataStore.meetingEntry(id: meetingID))

        let cleanupEntered = OSAllocatedUnfairLock(initialState: false)
        var resumeContinuation: AsyncStream<Void>.Continuation!
        let resumeStream = AsyncStream<Void> { continuation in
            resumeContinuation = continuation
        }
        let resumeStreamBox = OSAllocatedUnfairLock(initialState: resumeStream)
        appState.beforeTombstonedContinuationCleanupForTesting = {
            cleanupEntered.withLock { $0 = true }
            let stream = resumeStreamBox.withLock { $0 }
            for await _ in stream {
                break
            }
        }

        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        let part2 = CompletedMeetingSession(
            id: meetingID,
            startedAt: t0,
            endedAt: t1.addingTimeInterval(30),
            detectedApp: nil,
            suggestedTitle: "Part Two Stale Continuation",
            captureContext: seed.priorCaptureContext,
            speakerAliases: seed.priorSpeakerAliases,
            utterances: seed.priorUtterances + [
                MeetingUtterance(
                    text: "Trailing utterance before abort",
                    speaker: .you,
                    timestamp: t1.addingTimeInterval(10),
                    mediaOffsetSeconds: 130
                )
            ],
            liveNotes: seed.priorUserNotes,
            postMeetingNotes: seed.priorPostMeetingNotes,
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            isContinuation: true,
            priorUtteranceCount: seed.priorUtterances.count
        )

        let endTask = Task { @MainActor in
            await manager.onSessionEndedDidPersist?(part2) ?? false
        }
        while !cleanupEntered.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(2))
        }

        let t2 = t1.addingTimeInterval(60)
        let newerLiveRecord = SyncMeetingRecord(
            id: meetingID,
            title: "Newer Peer Live Revision",
            startedAt: t0,
            endedAt: t0.addingTimeInterval(900),
            durationSeconds: 900,
            wordCount: 42,
            transcriptMarkdown: "Newer peer live revision transcript",
            syncUpdatedAt: t2,
            syncDeletedAt: nil,
            sourceDeviceID: "iphone-peer"
        )
        let peerCompleted = OSAllocatedUnfairLock(initialState: false)
        let peerTask = Task {
            try await adapter.upsertSyncRecords([newerLiveRecord])
            peerCompleted.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(
            peerCompleted.withLock { $0 },
            "Newer peer revision must wait behind serialized tombstoned continuation cleanup"
        )

        resumeContinuation.finish()
        let endHandled = await endTask.value
        try await peerTask.value

        XCTAssertTrue(endHandled)
        XCTAssertFalse(appState.localMeetingSyncManager.hasMeetingTombstone(id: meetingID))
        XCTAssertNil(
            appState.localMeetingSyncManager.withLockedMatchingTombstone(id: meetingID, expected: observedT1) { true }
        )

        let surviving = try XCTUnwrap(
            dataStore.meetingEntry(id: meetingID),
            "Tombstoned continuation cleanup must never delete a newer live peer revision"
        )
        XCTAssertEqual(surviving.customTitle, "Newer Peer Live Revision")
        XCTAssertTrue(appState.feedManager.items.contains(where: { $0.id == meetingID }))
        let survivingMD = try XCTUnwrap(surviving.markdownPath)
        let survivingMDURL = ArchiveWriter.resolveAppSupportPath(survivingMD, appSupportRoot: root)
        if let survivingOrig = surviving.originalTranscriptPath {
            ArchiveWriter.restoreWritePermissionsIfNeeded(
                at: ArchiveWriter.resolveAppSupportPath(survivingOrig, appSupportRoot: root)
            )
        }
        XCTAssertEqual(try String(contentsOf: survivingMDURL, encoding: .utf8), "Newer peer live revision transcript")
    }

    @MainActor
    func testPeerDeletionStagesRecoveredAudioAtomicallyAndSucceedsOnReplay() async throws {
        let root = tempDir.appendingPathComponent("peer-delete-recovered-audio-atomic", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let meetingID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_765_000_000)
        let endedAt = startedAt.addingTimeInterval(120)
        let session = CompletedMeetingSession(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            detectedApp: nil,
            suggestedTitle: "Recovered Audio Delete",
            captureContext: .adHoc(title: "Recovered Audio Delete", recordingOrigin: .manual),
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(
                    text: "Note with unarchived recovered mix",
                    speaker: .you,
                    timestamp: startedAt.addingTimeInterval(2),
                    mediaOffsetSeconds: 2
                )
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )
        let archiveEntry = MeetingEntry(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            customTitle: "Recovered Audio Delete",
            durationSeconds: 120,
            wordCount: 5
        )
        await archiveWriter.writeMeeting(session: session, entry: archiveEntry)
        let savedMarkdown = try XCTUnwrap(archiveEntry.markdownPath)
        let savedOriginal = try XCTUnwrap(archiveEntry.originalTranscriptPath)
        let markdownURL = ArchiveWriter.resolveAppSupportPath(savedMarkdown, appSupportRoot: root)
        let originalURL = ArchiveWriter.resolveAppSupportPath(savedOriginal, appSupportRoot: root)
        defer { ArchiveWriter.restoreWritePermissionsIfNeeded(at: originalURL) }

        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: startedAt,
                endedAt: endedAt,
                customTitle: "Recovered Audio Delete",
                durationSeconds: 120,
                wordCount: 5,
                markdownPath: savedMarkdown
            )
            row.originalTranscriptPath = savedOriginal
            context.insert(row)
        }
        let row = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        appState.feedManager.record(row)

        let recoveredAudioDir = root.appendingPathComponent("meetings-recovered/audio", isDirectory: true)
        try FileManager.default.createDirectory(at: recoveredAudioDir, withIntermediateDirectories: true)
        let recoveredWAVURL = recoveredAudioDir.appendingPathComponent("\(meetingID.uuidString)-combined-retry.wav")
        try Data("RIFFtest".utf8).write(to: recoveredWAVURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: recoveredAudioDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: recoveredAudioDir.path)
        }

        let adapter = appState.localMeetingSyncManager.makeStorageAdapter(
            onRemoteAudioNeedingTranscription: { _ in }
        )
        let peerDeletion = SyncMeetingRecord(
            id: meetingID,
            title: nil,
            startedAt: startedAt,
            syncUpdatedAt: startedAt.addingTimeInterval(300),
            syncDeletedAt: startedAt.addingTimeInterval(300),
            sourceDeviceID: "iphone-peer"
        )

        do {
            try await adapter.upsertSyncRecords([peerDeletion])
            XCTFail("Peer deletion must throw when recovered audio staging fails")
        } catch {
            // Expected staging failure before tombstone commit.
        }

        XCTAssertFalse(
            appState.localMeetingSyncManager.hasMeetingTombstone(id: meetingID),
            "Failed file staging must not record a tombstone that would short-circuit replay"
        )
        XCTAssertNotNil(dataStore.meetingEntry(id: meetingID))
        XCTAssertTrue(appState.feedManager.items.contains(where: { $0.id == meetingID }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: markdownURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recoveredWAVURL.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: recoveredAudioDir.path)
        try await adapter.upsertSyncRecords([peerDeletion])

        XCTAssertTrue(appState.localMeetingSyncManager.hasMeetingTombstone(id: meetingID))
        XCTAssertNil(dataStore.meetingEntry(id: meetingID))
        XCTAssertFalse(appState.feedManager.items.contains(where: { $0.id == meetingID }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: markdownURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recoveredWAVURL.path))
    }

    @MainActor
    func testQueuedFullArchiveSummaryFallbackSkipsWriteWhenPeerDeletesWhileWaitingOnDayLock() async throws {
        let root = tempDir.appendingPathComponent("fallback-daylock-peer-delete", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let meetingID = UUID()
        let existingPeerDeleteHandler = appState.localMeetingSyncManager.onMeetingDeletedByPeer
        let peerDeleteHookFired = OSAllocatedUnfairLock(initialState: false)
        appState.localMeetingSyncManager.onMeetingDeletedByPeer = { deletedID in
            if deletedID == meetingID {
                peerDeleteHookFired.withLock { $0 = true }
            }
            existingPeerDeleteHandler?(deletedID)
        }
        defer {
            appState.localMeetingSyncManager.onMeetingDeletedByPeer = existingPeerDeleteHandler
        }

        let startedAt = Date(timeIntervalSince1970: 1_765_000_000)
        let endedAt = startedAt.addingTimeInterval(120)
        let session = CompletedMeetingSession(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            detectedApp: nil,
            suggestedTitle: "Fallback Race Meeting",
            captureContext: .adHoc(title: "Fallback Race Meeting", recordingOrigin: .manual),
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(
                    text: "Initial meeting content",
                    speaker: .you,
                    timestamp: startedAt.addingTimeInterval(2),
                    mediaOffsetSeconds: 2
                )
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )
        let initialEntry = MeetingEntry(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            customTitle: "Fallback Race Meeting",
            durationSeconds: 120,
            wordCount: 3
        )
        await archiveWriter.writeMeeting(session: session, entry: initialEntry)
        let savedMarkdown = try XCTUnwrap(initialEntry.markdownPath)
        let savedOriginal = try XCTUnwrap(initialEntry.originalTranscriptPath)
        let markdownURL = ArchiveWriter.resolveAppSupportPath(savedMarkdown, appSupportRoot: root)
        let originalURL = ArchiveWriter.resolveAppSupportPath(savedOriginal, appSupportRoot: root)
        defer { ArchiveWriter.restoreWritePermissionsIfNeeded(at: originalURL) }

        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: startedAt,
                endedAt: endedAt,
                customTitle: "Fallback Race Meeting",
                durationSeconds: 120,
                wordCount: 3,
                markdownPath: savedMarkdown
            )
            row.originalTranscriptPath = savedOriginal
            context.insert(row)
        }

        let dayLockAcquired = OSAllocatedUnfairLock(initialState: false)
        let lockerCompleted = OSAllocatedUnfairLock(initialState: false)
        let releaseDayLock = DispatchSemaphore(value: 0)
        let releasedDayLock = OSAllocatedUnfairLock(initialState: false)
        let releaseOnce: @Sendable () -> Void = {
            let shouldSignal = releasedDayLock.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            if shouldSignal {
                releaseDayLock.signal()
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            ArchiveWriter.withDayMutationLockForTesting {
                dayLockAcquired.withLock { $0 = true }
                releaseDayLock.wait()
            }
            lockerCompleted.withLock { $0 = true }
        }
        while !dayLockAcquired.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(2))
        }
        defer { releaseOnce() }

        let reachedBeforeDayLock = OSAllocatedUnfairLock(initialState: false)
        ArchiveWriter.setBeforeWriteArchiveDayLockHookForTesting {
            reachedBeforeDayLock.withLock { $0 = true }
        }
        defer {
            ArchiveWriter.setBeforeWriteArchiveDayLockHookForTesting(nil)
        }

        let hasMeetingTombstone = appState.localMeetingSyncManager.meetingTombstonePredicate(for: meetingID)
        let staleEntry = MeetingEntry(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            customTitle: "Stale Fallback",
            durationSeconds: 120,
            wordCount: 3,
            summary: "Stale fallback summary"
        )
        let fallbackTask = Task { @MainActor in
            await archiveWriter.writeMeeting(
                session: session,
                entry: staleEntry,
                summary: "Stale fallback summary",
                shouldProceed: { !hasMeetingTombstone() }
            )
        }

        while !reachedBeforeDayLock.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(2))
        }
        // Let the detached worker reach dayMutationLock.withLock after firing the hook.
        try await Task.sleep(for: .milliseconds(15))

        let adapter = appState.localMeetingSyncManager.makeStorageAdapter(
            onRemoteAudioNeedingTranscription: { _ in }
        )
        let peerDeletion = SyncMeetingRecord(
            id: meetingID,
            title: nil,
            startedAt: startedAt,
            syncUpdatedAt: startedAt.addingTimeInterval(300),
            syncDeletedAt: startedAt.addingTimeInterval(300),
            sourceDeviceID: "iphone-peer"
        )
        try await adapter.upsertSyncRecords([peerDeletion])

        XCTAssertTrue(peerDeleteHookFired.withLock { $0 })
        XCTAssertTrue(appState.localMeetingSyncManager.hasMeetingTombstone(id: meetingID))
        XCTAssertNil(dataStore.meetingEntry(id: meetingID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: markdownURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalURL.path))

        releaseOnce()
        while !lockerCompleted.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(2))
        }
        let fallbackWrite = await fallbackTask.value
        XCTAssertFalse(fallbackWrite.didCopyRecordingToArchive)
        XCTAssertNil(staleEntry.markdownPath)
        XCTAssertNil(staleEntry.originalTranscriptPath)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: markdownURL.path),
            "Queued full-archive fallback must not recreate peer-deleted markdown"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: originalURL.path),
            "Queued full-archive fallback must not recreate peer-deleted original transcript"
        )
    }

    @MainActor
    func testPeerDeletionReplayFinishesDeletingCrashStrandedRowWhenTombstoneAlreadyDurable() async throws {
        let root = tempDir.appendingPathComponent("crash-stranded-peer-delete", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let t0 = Date(timeIntervalSince1970: 1_765_000_000)
        let t1 = t0.addingTimeInterval(300)
        let meeting1ID = UUID()
        let meeting2ID = UUID()

        // Simulate prior run crashing right after persisting durable tombstones and before deleting SwiftData rows.
        try LocalMeetingSyncTombstoneStore(rootDirectory: root).recordBatchDeletions(
            meetingIDs: [meeting1ID, meeting2ID],
            dictionaryIDs: [],
            deletedAt: t1,
            sourceDeviceID: "iphone-peer"
        )

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let recoveredAudioDir = root.appendingPathComponent("meetings-recovered/audio", isDirectory: true)
        try FileManager.default.createDirectory(at: recoveredAudioDir, withIntermediateDirectories: true)

        func seedStrandedMeeting(id: UUID, title: String) async throws -> (mdURL: URL, origURL: URL, recoveredURL: URL) {
            let endedAt = t0.addingTimeInterval(120)
            let session = CompletedMeetingSession(
                id: id,
                startedAt: t0,
                endedAt: endedAt,
                detectedApp: nil,
                suggestedTitle: title,
                captureContext: .adHoc(title: title, recordingOrigin: .manual),
                speakerAliases: [:],
                utterances: [
                    MeetingUtterance(
                        text: "Stranded meeting utterance",
                        speaker: .you,
                        timestamp: t0.addingTimeInterval(2),
                        mediaOffsetSeconds: 2
                    )
                ],
                liveNotes: "",
                postMeetingNotes: "",
                recordingURL: nil,
                shouldDeleteRecordingAfterSave: false
            )
            let archiveEntry = MeetingEntry(
                id: id,
                startedAt: t0,
                endedAt: endedAt,
                customTitle: title,
                durationSeconds: 120,
                wordCount: 3
            )
            await archiveWriter.writeMeeting(session: session, entry: archiveEntry)
            let savedMD = try XCTUnwrap(archiveEntry.markdownPath)
            let savedOrig = try XCTUnwrap(archiveEntry.originalTranscriptPath)
            let mdURL = ArchiveWriter.resolveAppSupportPath(savedMD, appSupportRoot: root)
            let origURL = ArchiveWriter.resolveAppSupportPath(savedOrig, appSupportRoot: root)

            _ = await dataStore.performBackgroundWrite { context in
                let row = MeetingEntry(
                    id: id,
                    startedAt: t0,
                    endedAt: endedAt,
                    customTitle: title,
                    durationSeconds: 120,
                    wordCount: 3,
                    markdownPath: savedMD
                )
                row.originalTranscriptPath = savedOrig
                row.syncUpdatedAt = t0
                row.sourceDeviceID = "mac-local"
                context.insert(row)
            }
            let row = try XCTUnwrap(dataStore.meetingEntry(id: id))
            appState.feedManager.record(row)

            let recoveredURL = recoveredAudioDir.appendingPathComponent("\(id.uuidString)-combined-crash.wav")
            try Data("RIFFcrash".utf8).write(to: recoveredURL)
            return (mdURL, origURL, recoveredURL)
        }

        let m1Files = try await seedStrandedMeeting(id: meeting1ID, title: "Stranded Replay Meeting")
        let m2Files = try await seedStrandedMeeting(id: meeting2ID, title: "Stranded Startup Reconcile Meeting")
        defer {
            ArchiveWriter.restoreWritePermissionsIfNeeded(at: m1Files.origURL)
            ArchiveWriter.restoreWritePermissionsIfNeeded(at: m2Files.origURL)
        }

        XCTAssertTrue(appState.localMeetingSyncManager.hasMeetingTombstone(id: meeting1ID))
        XCTAssertTrue(appState.localMeetingSyncManager.hasMeetingTombstone(id: meeting2ID))
        XCTAssertNotNil(dataStore.meetingEntry(id: meeting1ID))
        XCTAssertNotNil(dataStore.meetingEntry(id: meeting2ID))

        let adapter = appState.localMeetingSyncManager.makeStorageAdapter(
            onRemoteAudioNeedingTranscription: { _ in }
        )

        // 1. Replaying the exact same peer deletion revision must finish deleting M1's surviving row and files.
        let replayDeletion = SyncMeetingRecord(
            id: meeting1ID,
            title: nil,
            startedAt: t0,
            syncUpdatedAt: t1,
            syncDeletedAt: t1,
            sourceDeviceID: "iphone-peer"
        )
        try await adapter.upsertSyncRecords([replayDeletion])

        XCTAssertTrue(appState.localMeetingSyncManager.hasMeetingTombstone(id: meeting1ID))
        XCTAssertNil(dataStore.meetingEntry(id: meeting1ID), "Replaying peer deletion must delete crash-stranded row even when tombstone already matches")
        XCTAssertFalse(appState.feedManager.items.contains(where: { $0.id == meeting1ID }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: m1Files.mdURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: m1Files.origURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: m1Files.recoveredURL.path))

        // 2. Startup reconciliation must also clean M2 without requiring another peer replay.
        _ = try await adapter.reconcileStrandedTombstonedMeetings()

        XCTAssertTrue(appState.localMeetingSyncManager.hasMeetingTombstone(id: meeting2ID))
        XCTAssertNil(dataStore.meetingEntry(id: meeting2ID))
        XCTAssertFalse(appState.feedManager.items.contains(where: { $0.id == meeting2ID }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: m2Files.mdURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: m2Files.origURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: m2Files.recoveredURL.path))
    }

    @MainActor
    func testOldContinuationDoesNotOverwriteNewerPeerRevisionAfterDeleteAndRecreate() async throws {
        let root = tempDir.appendingPathComponent("old-continuation-vs-recreate", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let settings = appState.settingsManager
        let prevAutoOpen = settings.meetingAutoOpenEnhancedNotes
        let prevAutoOpenLive = settings.meetingAutoOpenLiveNotes
        let prevSummarization = settings.meetingSummarizationEnabled
        let prevHotMic = settings.hotMicEnabled
        let prevPauseMedia = settings.pauseMediaWhileRecording
        defer {
            settings.meetingAutoOpenEnhancedNotes = prevAutoOpen
            settings.meetingAutoOpenLiveNotes = prevAutoOpenLive
            settings.meetingSummarizationEnabled = prevSummarization
            settings.hotMicEnabled = prevHotMic
            settings.pauseMediaWhileRecording = prevPauseMedia
        }
        settings.meetingAutoOpenEnhancedNotes = false
        settings.meetingAutoOpenLiveNotes = false
        settings.meetingSummarizationEnabled = false
        settings.hotMicEnabled = false
        settings.pauseMediaWhileRecording = false

        let meetingID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_765_000_000)
        let part1End = t0.addingTimeInterval(120)
        let part1 = CompletedMeetingSession(
            id: meetingID,
            startedAt: t0,
            endedAt: part1End,
            detectedApp: nil,
            suggestedTitle: "Original Before Delete",
            captureContext: .adHoc(title: "Original Before Delete", recordingOrigin: .manual),
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(
                    text: "Original discussion line",
                    speaker: .you,
                    timestamp: t0.addingTimeInterval(2),
                    mediaOffsetSeconds: 2
                )
            ],
            liveNotes: "Old continuation notes",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )
        let initialArchive = MeetingEntry(
            id: meetingID,
            startedAt: t0,
            endedAt: part1End,
            customTitle: "Original Before Delete",
            durationSeconds: 120,
            wordCount: 3
        )
        await archiveWriter.writeMeeting(session: part1, entry: initialArchive)
        let savedMD = try XCTUnwrap(initialArchive.markdownPath)
        let savedOrig = try XCTUnwrap(initialArchive.originalTranscriptPath)
        let initialOrigURL = ArchiveWriter.resolveAppSupportPath(savedOrig, appSupportRoot: root)
        defer { ArchiveWriter.restoreWritePermissionsIfNeeded(at: initialOrigURL) }

        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: t0,
                endedAt: part1End,
                customTitle: "Original Before Delete",
                durationSeconds: 120,
                wordCount: 3,
                markdownPath: savedMD
            )
            row.originalTranscriptPath = savedOrig
            row.syncUpdatedAt = t0
            context.insert(row)
        }
        let initialRow = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        appState.feedManager.record(initialRow)

        let loadedSeed1 = await appState.loadContinuationSeed(for: meetingID)
        let seed1 = try XCTUnwrap(loadedSeed1)
        let epoch1 = try XCTUnwrap(seed1.priorDeletionEpoch)

        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        let startInfo = MeetingSessionInfo(
            id: meetingID,
            startedAt: t0,
            detectedApp: nil,
            suggestedTitle: "Original Before Delete",
            captureContext: seed1.priorCaptureContext,
            captureMode: .onlineCall,
            transcriptionBackendAtStart: "parakeet",
            jsonlRelativePath: "meetings-active/\(meetingID.uuidString).jsonl",
            jsonlURL: tempDir.appendingPathComponent("\(meetingID.uuidString).jsonl"),
            selectedTemplateID: nil,
            isContinuation: true,
            priorDeletionEpoch: epoch1
        )
        manager.debugInstallActiveSession(startInfo)
        manager.onSessionAccepted?(meetingID)
        await manager.onSessionStarted?(startInfo)

        let adapter = appState.localMeetingSyncManager.makeStorageAdapter(
            onRemoteAudioNeedingTranscription: { _ in }
        )
        let t1 = t0.addingTimeInterval(300)
        try await adapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: meetingID,
                title: nil,
                startedAt: t0,
                syncUpdatedAt: t1,
                syncDeletedAt: t1,
                sourceDeviceID: "iphone-peer"
            )
        ])
        XCTAssertTrue(appState.localMeetingSyncManager.hasMeetingTombstone(id: meetingID))

        let t2 = t1.addingTimeInterval(60)
        try await adapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: meetingID,
                title: "Recreated Peer Revision",
                startedAt: t0,
                endedAt: t2,
                durationSeconds: 600,
                wordCount: 5,
                userNotes: "Peer recreated notes",
                transcriptMarkdown: "Fresh peer transcript after delete",
                syncUpdatedAt: t2,
                syncDeletedAt: nil,
                sourceDeviceID: "iphone-peer"
            )
        ])
        XCTAssertFalse(appState.localMeetingSyncManager.hasMeetingTombstone(id: meetingID))

        let recreatedBeforeFinalize = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        let recreatedMDPath = try XCTUnwrap(recreatedBeforeFinalize.markdownPath)
        let recreatedMDURL = ArchiveWriter.resolveAppSupportPath(recreatedMDPath, appSupportRoot: root)
        if let recreatedOrigPath = recreatedBeforeFinalize.originalTranscriptPath {
            let recreatedOrigURL = ArchiveWriter.resolveAppSupportPath(recreatedOrigPath, appSupportRoot: root)
            ArchiveWriter.restoreWritePermissionsIfNeeded(at: recreatedOrigURL)
        }

        // Old continuation finalizes AFTER peer delete + live recreate cleared the tombstone.
        let stalePart2 = CompletedMeetingSession(
            id: meetingID,
            startedAt: t0,
            endedAt: t2.addingTimeInterval(30),
            detectedApp: nil,
            suggestedTitle: "Stale Old Continuation",
            captureContext: seed1.priorCaptureContext,
            speakerAliases: seed1.priorSpeakerAliases,
            utterances: seed1.priorUtterances + [
                MeetingUtterance(
                    text: "Stale continuation speech",
                    speaker: .you,
                    timestamp: t2.addingTimeInterval(10),
                    mediaOffsetSeconds: 130
                )
            ],
            liveNotes: "Stale continuation notes",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            isContinuation: true,
            priorUtteranceCount: seed1.priorUtterances.count,
            priorDeletionEpoch: seed1.priorDeletionEpoch
        )
        let staleHandled = await manager.onSessionEndedDidPersist?(stalePart2) ?? false
        XCTAssertTrue(staleHandled)

        let surviving = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        XCTAssertEqual(surviving.customTitle, "Recreated Peer Revision")
        XCTAssertEqual(surviving.userNotes, "Peer recreated notes")
        XCTAssertTrue(appState.feedManager.items.contains(where: { $0.id == meetingID }))
        XCTAssertEqual(try String(contentsOf: recreatedMDURL, encoding: .utf8), "Fresh peer transcript after delete")

        // Control: loading a fresh seed from the recreated meeting carries the new epoch and saves cleanly.
        let loadedSeed2 = await appState.loadContinuationSeed(for: meetingID)
        let seed2 = try XCTUnwrap(loadedSeed2)
        let epoch2 = try XCTUnwrap(seed2.priorDeletionEpoch)
        XCTAssertGreaterThan(epoch2, epoch1)

        manager.onSessionAccepted?(meetingID)
        let freshPart2 = CompletedMeetingSession(
            id: meetingID,
            startedAt: t0,
            endedAt: t2.addingTimeInterval(90),
            detectedApp: nil,
            suggestedTitle: "Recreated Peer Revision",
            captureContext: seed2.priorCaptureContext,
            speakerAliases: seed2.priorSpeakerAliases,
            utterances: seed2.priorUtterances + [
                MeetingUtterance(
                    text: "Follow up after recreate",
                    speaker: .you,
                    timestamp: t2.addingTimeInterval(50),
                    mediaOffsetSeconds: 610
                )
            ],
            liveNotes: seed2.priorUserNotes,
            postMeetingNotes: seed2.priorPostMeetingNotes,
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            isContinuation: true,
            priorUtteranceCount: seed2.priorUtterances.count,
            priorDeletionEpoch: seed2.priorDeletionEpoch
        )
        let freshHandled = await manager.onSessionEndedDidPersist?(freshPart2) ?? false
        XCTAssertTrue(freshHandled)
        let updatedRow = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        let updatedMDURL = ArchiveWriter.resolveAppSupportPath(try XCTUnwrap(updatedRow.markdownPath), appSupportRoot: root)
        if let updatedOrig = updatedRow.originalTranscriptPath {
            ArchiveWriter.restoreWritePermissionsIfNeeded(
                at: ArchiveWriter.resolveAppSupportPath(updatedOrig, appSupportRoot: root)
            )
        }
        let updatedMDContents = try String(contentsOf: updatedMDURL, encoding: .utf8)
        XCTAssertTrue(updatedMDContents.contains("Follow up after recreate"))
    }

    @MainActor
    func testProductionSummaryPersistenceDoesNotDefeatPeerDeletionArrivingDuringDayLockWait() async throws {
        let root = tempDir.appendingPathComponent("prod-summary-vs-peer-delete-daylock", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let settings = appState.settingsManager
        let prevAutoOpen = settings.meetingAutoOpenEnhancedNotes
        let prevAutoOpenLive = settings.meetingAutoOpenLiveNotes
        let prevSummarization = settings.meetingSummarizationEnabled
        let prevHotMic = settings.hotMicEnabled
        let prevPauseMedia = settings.pauseMediaWhileRecording
        defer {
            settings.meetingAutoOpenEnhancedNotes = prevAutoOpen
            settings.meetingAutoOpenLiveNotes = prevAutoOpenLive
            settings.meetingSummarizationEnabled = prevSummarization
            settings.hotMicEnabled = prevHotMic
            settings.pauseMediaWhileRecording = prevPauseMedia
        }
        settings.meetingAutoOpenEnhancedNotes = false
        settings.meetingAutoOpenLiveNotes = false
        settings.meetingSummarizationEnabled = false
        settings.hotMicEnabled = false
        settings.pauseMediaWhileRecording = false

        let meetingID = UUID()
        let startedAt = Date().addingTimeInterval(-300)
        let endedAt = Date().addingTimeInterval(-120)
        _ = await dataStore.performBackgroundWrite { context in
            // Leave markdownPath == nil so production persistMeetingSummary enters its full-archive fallback path.
            let row = MeetingEntry(
                id: meetingID,
                startedAt: startedAt,
                endedAt: endedAt,
                customTitle: "Summary Lock Race",
                durationSeconds: 180,
                wordCount: 4,
                markdownPath: nil
            )
            row.syncUpdatedAt = endedAt
            row.sourceDeviceID = "mac-local"
            context.insert(row)
        }
        let initialRow = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        appState.feedManager.record(initialRow)

        let session = CompletedMeetingSession(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            detectedApp: nil,
            suggestedTitle: "Summary Lock Race",
            captureContext: .adHoc(title: "Summary Lock Race", recordingOrigin: .manual),
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(
                    text: "Summary race utterance",
                    speaker: .you,
                    timestamp: startedAt.addingTimeInterval(2),
                    mediaOffsetSeconds: 2
                )
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )

        let dayLockAcquired = OSAllocatedUnfairLock(initialState: false)
        let lockerCompleted = OSAllocatedUnfairLock(initialState: false)
        let releaseDayLock = DispatchSemaphore(value: 0)
        let releasedDayLock = OSAllocatedUnfairLock(initialState: false)
        let releaseOnce: @Sendable () -> Void = {
            let shouldSignal = releasedDayLock.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            if shouldSignal {
                releaseDayLock.signal()
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            ArchiveWriter.withDayMutationLockForTesting {
                dayLockAcquired.withLock { $0 = true }
                releaseDayLock.wait()
            }
            lockerCompleted.withLock { $0 = true }
        }
        while !dayLockAcquired.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(2))
        }
        defer { releaseOnce() }

        let reachedBeforeDayLock = OSAllocatedUnfairLock(initialState: false)
        ArchiveWriter.setBeforeWriteArchiveDayLockHookForTesting {
            reachedBeforeDayLock.withLock { $0 = true }
        }
        defer { ArchiveWriter.setBeforeWriteArchiveDayLockHookForTesting(nil) }

        let summaryTask = Task { @MainActor in
            try await appState.persistMeetingSummaryForTesting(
                for: session,
                summary: "Auto summary after lock wait",
                enhancedNotes: "Auto enhanced notes after lock wait"
            )
        }

        while !reachedBeforeDayLock.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(2))
        }
        try await Task.sleep(for: .milliseconds(15))

        // Peer deletion is timestamped while summary persistence is blocked waiting on dayMutationLock.
        let deletionTimestamp = Date()
        let adapter = appState.localMeetingSyncManager.makeStorageAdapter(
            onRemoteAudioNeedingTranscription: { _ in }
        )
        let peerDeletion = SyncMeetingRecord(
            id: meetingID,
            title: nil,
            startedAt: startedAt,
            syncUpdatedAt: deletionTimestamp,
            syncDeletedAt: deletionTimestamp,
            sourceDeviceID: "iphone-peer"
        )
        let deleteTask = Task {
            try await adapter.upsertSyncRecords([peerDeletion])
        }
        // Let upsertSyncRecords register in PendingPeerDeletionTracker, queue behind serializeMeetingMutation,
        // and advance wall-clock time past deletionTimestamp before unlocking dayMutationLock.
        try await Task.sleep(for: .milliseconds(40))

        releaseOnce()
        while !lockerCompleted.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(2))
        }

        try await summaryTask.value
        try await deleteTask.value

        XCTAssertTrue(
            appState.localMeetingSyncManager.hasMeetingTombstone(id: meetingID),
            "Peer deletion arriving while summary waits on dayMutationLock must not lose LWW"
        )
        XCTAssertNil(dataStore.meetingEntry(id: meetingID))
        XCTAssertFalse(appState.feedManager.items.contains(where: { $0.id == meetingID }))

        let archiveDir = root.appendingPathComponent("archive", isDirectory: true)
        if let enumerator = FileManager.default.enumerator(at: archiveDir, includingPropertiesForKeys: nil) {
            var remainingArchiveFiles: [String] = []
            while let fileURL = enumerator.nextObject() as? URL {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue {
                    remainingArchiveFiles.append(fileURL.lastPathComponent)
                }
            }
            XCTAssertTrue(remainingArchiveFiles.isEmpty, "Unexpected archive files written after peer deletion: \(remainingArchiveFiles)")
        }
    }

    @MainActor
    func testOldContinuationNoteAutosaveAndShutdownFlushDoNotOverwriteRecreatedPeerMeeting() async throws {
        let root = tempDir.appendingPathComponent("old-continuation-autosave-vs-recreate", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let meetingID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_766_000_000)
        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: t0,
                endedAt: t0.addingTimeInterval(60),
                customTitle: "Before Peer Delete",
                durationSeconds: 60,
                wordCount: 5,
                userNotes: "Initial user note",
                postMeetingNotes: "Initial post note"
            )
            row.syncUpdatedAt = t0
            row.sourceDeviceID = "mac-local"
            context.insert(row)
        }
        let loadedSeed1 = await appState.loadContinuationSeed(for: meetingID)
        let seed1 = try XCTUnwrap(loadedSeed1)
        let epoch1 = try XCTUnwrap(seed1.priorDeletionEpoch)

        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        let staleJSONLRel = "meetings-active/\(meetingID.uuidString).jsonl"
        let staleSession = MeetingSessionInfo(
            id: meetingID,
            startedAt: t0,
            detectedApp: nil,
            suggestedTitle: "Before Peer Delete",
            captureContext: seed1.priorCaptureContext,
            captureMode: .onlineCall,
            transcriptionBackendAtStart: "parakeet",
            jsonlRelativePath: staleJSONLRel,
            jsonlURL: root.appendingPathComponent(staleJSONLRel),
            selectedTemplateID: nil,
            isContinuation: true,
            priorDeletionEpoch: epoch1
        )
        manager.debugInstallActiveSession(staleSession)
        manager.onSessionAccepted?(meetingID)
        await manager.onSessionStarted?(staleSession)

        let shortAutosaver = MeetingNoteAutosaver(dataStore: dataStore, debounceDuration: .milliseconds(15))
        let staleNotepad = MeetingNotepad()
        let hasTombstone = appState.localMeetingSyncManager.meetingTombstonePredicate(for: meetingID)
        let epochMatches = appState.localMeetingSyncManager.meetingDeletionEpochMatchesPredicate(
            for: meetingID,
            expected: epoch1
        )
        let syncManager = appState.localMeetingSyncManager
        shortAutosaver.configure(
            sessionID: meetingID,
            notepad: staleNotepad,
            expectedActiveJSONLPath: staleJSONLRel,
            canPersist: { !hasTombstone() && epochMatches() },
            serializeMutation: { id, op in
                await syncManager.serializeMeetingMutation(for: id, op)
            }
        )

        let adapter = appState.localMeetingSyncManager.makeStorageAdapter(
            onRemoteAudioNeedingTranscription: { _ in }
        )
        let t1 = t0.addingTimeInterval(120)
        try await adapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: meetingID,
                title: nil,
                startedAt: t0,
                syncUpdatedAt: t1,
                syncDeletedAt: t1,
                sourceDeviceID: "iphone-peer"
            )
        ])

        let t2 = t1.addingTimeInterval(60)
        let peerBookmark = MeetingBookmark(timestampSeconds: 99, label: "Peer Bookmark", createdAt: t2)
        try await adapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: meetingID,
                title: "Peer Recreated Meeting",
                startedAt: t0,
                endedAt: t2,
                durationSeconds: 300,
                wordCount: 12,
                userNotes: "Peer recreated live notes",
                postMeetingNotes: "Peer recreated post notes",
                transcriptMarkdown: "Peer recreated transcript",
                bookmarksJSON: encodeJSONCodable([peerBookmark]),
                syncUpdatedAt: t2,
                syncDeletedAt: nil,
                sourceDeviceID: "iphone-peer"
            )
        ])
        let recreatedBeforeNotes = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        if let recreatedOrig = recreatedBeforeNotes.originalTranscriptPath {
            ArchiveWriter.restoreWritePermissionsIfNeeded(
                at: ArchiveWriter.resolveAppSupportPath(recreatedOrig, appSupportRoot: root)
            )
        }
        XCTAssertFalse(appState.localMeetingSyncManager.hasMeetingTombstone(id: meetingID))

        // Typing into the stale continuation autosaver (after tombstone was cleared by recreate!)
        // must not overwrite the recreated peer row's notes or bookmarks.
        staleNotepad.liveNotes = "STALE AUTOSAVE LIVE"
        staleNotepad.postMeetingNotes = "STALE AUTOSAVE POST"
        staleNotepad.bookmarks = [MeetingBookmark(timestampSeconds: 7, label: "Stale Bookmark", createdAt: t2)]
        try await Task.sleep(for: .milliseconds(35))
        await shortAutosaver.flushForTesting()

        // Synchronous shutdown flush from the old continuation must likewise be rejected.
        let shutdownNotepad = MeetingNotepad()
        shutdownNotepad.liveNotes = "STALE SHUTDOWN LIVE"
        shutdownNotepad.postMeetingNotes = "STALE SHUTDOWN POST"
        shutdownNotepad.bookmarks = [MeetingBookmark(timestampSeconds: 8, label: "Stale Shutdown Bookmark", createdAt: t2)]
        appState.flushActiveMeetingNotesForShutdownForTesting(
            session: staleSession,
            notepad: shutdownNotepad
        )

        let surviving = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        XCTAssertEqual(surviving.userNotes, "Peer recreated live notes")
        XCTAssertEqual(surviving.postMeetingNotes, "Peer recreated post notes")
        XCTAssertEqual(surviving.bookmarks.map(\.label), ["Peer Bookmark"])
    }

    @MainActor
    func testCrashStrandedRowHonorsWinningTombstoneAcrossManifestFetchUpsertAndOfflineReconcile() async throws {
        let root = tempDir.appendingPathComponent("crash-stranded-tombstone-precedence", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)

        let meetingID = UUID()
        let t1 = Date(timeIntervalSince1970: 1_767_000_000)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t1.addingTimeInterval(180)

        // Persist durable tombstone at rev 3 BEFORE AppState/LocalMeetingSyncManager starts
        // and leave stranded live row rev 1 + audio file in SwiftData/disk (exact crash window).
        let seedTombstoneStore = LocalMeetingSyncTombstoneStore(rootDirectory: root)
        try seedTombstoneStore.recordBatchDeletions(
            meetingIDs: [meetingID],
            dictionaryIDs: [],
            deletedAt: t3,
            sourceDeviceID: "iphone-peer"
        )
        let audioDir = root.appendingPathComponent("archive/2025/12/01", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let audioRelPath = "archive/2025/12/01/stranded-\(meetingID.uuidString.lowercased()).m4a"
        let audioURL = root.appendingPathComponent(audioRelPath)
        try Data("stranded-audio-bytes".utf8).write(to: audioURL)

        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: t1,
                endedAt: t1.addingTimeInterval(30),
                customTitle: "Stranded Rev 1 Row",
                durationSeconds: 30,
                wordCount: 4,
                audioPath: audioRelPath
            )
            row.syncUpdatedAt = t1
            row.sourceDeviceID = "mac-local"
            context.insert(row)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        let prevPhoneSync = appState.settingsManager.localPhoneSyncEnabled
        defer { appState.settingsManager.localPhoneSyncEnabled = prevPhoneSync }
        appState.settingsManager.localPhoneSyncEnabled = false

        let adapter = appState.localMeetingSyncManager.makeStorageAdapter(
            onRemoteAudioNeedingTranscription: { _ in }
        )

        // 1. Manifest and record fetches must advertise winning tombstone rev 3, NOT stranded row rev 1.
        let manifest = try await adapter.fetchSyncManifest(deviceID: "mac-local", deviceName: "Mac")
        let manifestMatches = manifest.entries.filter { $0.id == meetingID }
        XCTAssertEqual(manifestMatches.count, 1)
        let manifestEntry = try XCTUnwrap(manifestMatches.first)
        XCTAssertNotNil(manifestEntry.syncDeletedAt)
        XCTAssertNil(manifestEntry.audioSHA256)
        XCTAssertNil(manifestEntry.audioFileName)

        let fetchedRecords = try await adapter.fetchSyncRecords(ids: [meetingID])
        XCTAssertEqual(fetchedRecords.count, 1)
        XCTAssertNotNil(fetchedRecords.first?.syncDeletedAt)
        XCTAssertEqual(fetchedRecords.first?.sourceDeviceID, "iphone-peer")

        let fetchedAudioURL = try await adapter.audioFileURL(forMeetingID: meetingID)
        XCTAssertNil(fetchedAudioURL)

        // 2. Incoming live rev 2 (t1 < t2 < t3) must NOT beat tombstone rev 3 or clear the tombstone.
        try await adapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: meetingID,
                title: "Stale Live Rev 2",
                startedAt: t1,
                endedAt: t2,
                durationSeconds: 90,
                wordCount: 20,
                syncUpdatedAt: t2,
                syncDeletedAt: nil,
                sourceDeviceID: "iphone-peer-b"
            )
        ])
        XCTAssertTrue(appState.localMeetingSyncManager.hasMeetingTombstone(id: meetingID))
        XCTAssertEqual(dataStore.meetingEntry(id: meetingID)?.customTitle, "Stranded Rev 1 Row")

        // 3. Uninitialized DataStore (nil context) must throw when tombstones exist rather than silently succeeding.
        let uninitializedStore = DataStore(storeURLOverride: root.appendingPathComponent("Uninitialized.store"))
        let brokenSyncManager = LocalMeetingSyncManager(
            settingsManager: appState.settingsManager,
            dataStore: uninitializedStore,
            archiveWriter: archiveWriter,
            feedManager: FeedManager(),
            dictionaryStore: nil,
            tombstoneStore: LocalMeetingSyncTombstoneStore(rootDirectory: root)
        )
        do {
            _ = try await brokenSyncManager.reconcileStrandedTombstonedMeetings()
            XCTFail("Expected stranded tombstone reconciliation to throw when store context is unavailable")
        } catch {
            // Expected failure
        }

        // 4. Reconciliation cleans up the stranded row + files even while localPhoneSyncEnabled is false.
        let reconciledCount = try await appState.localMeetingSyncManager.reconcileStrandedTombstonedMeetings()
        XCTAssertEqual(reconciledCount, 1)
        XCTAssertNil(dataStore.meetingEntry(id: meetingID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
        XCTAssertTrue(appState.localMeetingSyncManager.hasMeetingTombstone(id: meetingID))
    }

    @MainActor
    func testProductionSummaryFallbackRollsBackNewlyCreatedArchiveFilesWhenPeerDeletesMidWrite() async throws {
        let root = tempDir.appendingPathComponent("prod-summary-rollback-mid-write", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil

        let meetingID = UUID()
        let startedAt = Date().addingTimeInterval(-300)
        let endedAt = Date().addingTimeInterval(-120)
        _ = await dataStore.performBackgroundWrite { context in
            let row = MeetingEntry(
                id: meetingID,
                startedAt: startedAt,
                endedAt: endedAt,
                customTitle: "Summary Mid-Write Delete",
                durationSeconds: 180,
                wordCount: 4,
                markdownPath: nil
            )
            row.syncUpdatedAt = endedAt
            row.sourceDeviceID = "mac-local"
            context.insert(row)
        }
        let initialRow = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        appState.feedManager.record(initialRow)

        let session = CompletedMeetingSession(
            id: meetingID,
            startedAt: startedAt,
            endedAt: endedAt,
            detectedApp: nil,
            suggestedTitle: "Summary Mid-Write Delete",
            captureContext: .adHoc(title: "Summary Mid-Write Delete", recordingOrigin: .manual),
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(
                    text: "Summary mid-write utterance",
                    speaker: .you,
                    timestamp: startedAt.addingTimeInterval(2),
                    mediaOffsetSeconds: 2
                )
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )

        let reachedPostWriteHook = OSAllocatedUnfairLock(initialState: false)
        let releasePostWrite = DispatchSemaphore(value: 0)
        let releasedOnce = OSAllocatedUnfairLock(initialState: false)
        let signalRelease: @Sendable () -> Void = {
            let shouldSignal = releasedOnce.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            if shouldSignal {
                releasePostWrite.signal()
            }
        }
        ArchiveWriter.setAfterWriteArchiveFilesBeforePostCheckHookForTesting {
            reachedPostWriteHook.withLock { $0 = true }
            releasePostWrite.wait()
        }
        defer {
            signalRelease()
            ArchiveWriter.setAfterWriteArchiveFilesBeforePostCheckHookForTesting(nil)
        }

        let summaryTask = Task { @MainActor in
            try await appState.persistMeetingSummaryForTesting(
                for: session,
                summary: "Summary that must roll back",
                enhancedNotes: "Enhanced notes that must roll back"
            )
        }

        while !reachedPostWriteHook.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(2))
        }

        // At this point writeArchiveFilesOffMain has already written the new .md file to disk
        // and released dayMutationLock, before the post-write validity check runs.
        let deletionTimestamp = Date()
        let adapter = appState.localMeetingSyncManager.makeStorageAdapter(
            onRemoteAudioNeedingTranscription: { _ in }
        )
        let deleteTask = Task {
            try await adapter.upsertSyncRecords([
                SyncMeetingRecord(
                    id: meetingID,
                    title: nil,
                    startedAt: startedAt,
                    syncUpdatedAt: deletionTimestamp,
                    syncDeletedAt: deletionTimestamp,
                    sourceDeviceID: "iphone-peer"
                )
            ])
        }
        try await Task.sleep(for: .milliseconds(35))

        signalRelease()
        try await summaryTask.value
        try await deleteTask.value

        XCTAssertTrue(appState.localMeetingSyncManager.hasMeetingTombstone(id: meetingID))
        XCTAssertNil(dataStore.meetingEntry(id: meetingID))
        XCTAssertFalse(appState.feedManager.items.contains(where: { $0.id == meetingID }))

        let archiveDir = root.appendingPathComponent("archive", isDirectory: true)
        if let enumerator = FileManager.default.enumerator(at: archiveDir, includingPropertiesForKeys: nil) {
            var remainingArchiveFiles: [String] = []
            while let fileURL = enumerator.nextObject() as? URL {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue {
                    remainingArchiveFiles.append(fileURL.lastPathComponent)
                }
            }
            XCTAssertTrue(remainingArchiveFiles.isEmpty, "Orphaned archive files remained after mid-write peer deletion: \(remainingArchiveFiles)")
        }
    }

    @MainActor
    func testPeerRecreationKeepsTombstoneDurableUntilRowCommitsAndRecoversFromMidCommitCrash() async throws {
        let root = tempDir.appendingPathComponent("peer-recreate-tombstone-crash", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storeURL = root.appendingPathComponent("Resonant.store")
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let settingsManager = SettingsManager()
        let feedManager = FeedManager()

        let meetingID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_769_000_000)
        let t2 = t0.addingTimeInterval(60)
        let t3 = t0.addingTimeInterval(120)
        let t4 = t0.addingTimeInterval(180)
        let t5 = t0.addingTimeInterval(240)

        // Persist durable deletion rev 3 before testing live recreation rev 5.
        let seedTombstones = LocalMeetingSyncTombstoneStore(rootDirectory: root)
        try seedTombstones.recordBatchDeletions(
            meetingIDs: [meetingID],
            dictionaryIDs: [],
            deletedAt: t3,
            sourceDeviceID: "iphone-peer"
        )

        enum SimulatedCrash: Error { case saveRowFailed, exitedBeforeTombstonePrune }

        let liveRev5 = SyncMeetingRecord(
            id: meetingID,
            title: "Winning Rev 5 Recreation",
            startedAt: t0,
            endedAt: t5,
            durationSeconds: 320,
            wordCount: 42,
            transcriptMarkdown: "Winning rev 5 transcript",
            syncUpdatedAt: t5,
            syncDeletedAt: nil,
            sourceDeviceID: "iphone-peer"
        )

        // Phase 1: Replacement row save fails — tombstone rev 3 must remain durable across fresh DataStore restart
        // and still reject stale live rev 2 (t2 < t3).
        do {
            let dataStore1 = DataStore(storeURLOverride: storeURL)
            await dataStore1.setup()
            let manager1 = LocalMeetingSyncManager(
                settingsManager: settingsManager,
                dataStore: dataStore1,
                archiveWriter: archiveWriter,
                feedManager: feedManager,
                dictionaryStore: nil,
                tombstoneStore: LocalMeetingSyncTombstoneStore(rootDirectory: root)
            )
            let adapter1 = manager1.makeStorageAdapter(onRemoteAudioNeedingTranscription: { _ in })
            dataStore1.preSaveHookForTesting = { operation in
                if operation == "main_context_save_changes" {
                    throw SimulatedCrash.saveRowFailed
                }
            }
            defer { dataStore1.preSaveHookForTesting = nil }
            do {
                try await adapter1.upsertSyncRecords([liveRev5])
                XCTFail("Expected upsertSyncRecords to fail when row save throws")
            } catch {}
            XCTAssertNil(dataStore1.meetingEntry(id: meetingID))
        }

        // Fresh DataStore restart after Phase 1 failure + Phase 2 crash right before tombstone pruning on disk.
        var mdRel: String = ""
        var origRel: String = ""
        do {
            let dataStore2 = DataStore(storeURLOverride: storeURL)
            await dataStore2.setup()
            let reloadedAfterRowFailure = LocalMeetingSyncManager(
                settingsManager: settingsManager,
                dataStore: dataStore2,
                archiveWriter: archiveWriter,
                feedManager: feedManager,
                dictionaryStore: nil,
                tombstoneStore: LocalMeetingSyncTombstoneStore(rootDirectory: root)
            )
            XCTAssertNil(dataStore2.meetingEntry(id: meetingID))
            XCTAssertTrue(reloadedAfterRowFailure.hasMeetingTombstone(id: meetingID))
            let adapterAfterRowFailure = reloadedAfterRowFailure.makeStorageAdapter(
                onRemoteAudioNeedingTranscription: { _ in }
            )
            let staleRev2 = SyncMeetingRecord(
                id: meetingID,
                title: "Stale Rev 2 After Failure",
                startedAt: t0,
                endedAt: t2,
                durationSeconds: 90,
                wordCount: 10,
                transcriptMarkdown: "Stale rev 2 transcript",
                syncUpdatedAt: t2,
                syncDeletedAt: nil,
                sourceDeviceID: "iphone-peer-old"
            )
            try await adapterAfterRowFailure.upsertSyncRecords([staleRev2])
            XCTAssertNil(dataStore2.meetingEntry(id: meetingID))
            XCTAssertTrue(reloadedAfterRowFailure.hasMeetingTombstone(id: meetingID))

            // Phase 2: Replacement row rev 5 commits, then process exits before tombstone rev 3 is pruned from disk.
            reloadedAfterRowFailure.setBeforeTombstoneRemovalAfterRowSaveHookForTesting {
                throw SimulatedCrash.exitedBeforeTombstonePrune
            }
            defer { reloadedAfterRowFailure.setBeforeTombstoneRemovalAfterRowSaveHookForTesting(nil) }
            do {
                try await adapterAfterRowFailure.upsertSyncRecords([liveRev5])
                XCTFail("Expected simulated crash right before tombstone removal on disk")
            } catch {}

            let committedEntry = try XCTUnwrap(dataStore2.meetingEntry(id: meetingID))
            mdRel = try XCTUnwrap(committedEntry.markdownPath)
            origRel = try XCTUnwrap(committedEntry.originalTranscriptPath)
        }
        defer {
            if !origRel.isEmpty {
                ArchiveWriter.restoreWritePermissionsIfNeeded(
                    at: ArchiveWriter.resolveAppSupportPath(origRel, appSupportRoot: root)
                )
            }
        }

        // Fresh DataStore + LocalMeetingSyncManager restart: reopened SQLite has live rev 5, tombstone file still has rev 3.
        let restartedDataStore = DataStore(storeURLOverride: storeURL)
        await restartedDataStore.setup()
        let restartedManager = LocalMeetingSyncManager(
            settingsManager: settingsManager,
            dataStore: restartedDataStore,
            archiveWriter: archiveWriter,
            feedManager: feedManager,
            dictionaryStore: nil,
            tombstoneStore: LocalMeetingSyncTombstoneStore(rootDirectory: root)
        )
        let restartedAdapter = restartedManager.makeStorageAdapter(
            onRemoteAudioNeedingTranscription: { _ in }
        )

        // Before reconciliation finishes: manifest and record fetch must serve live rev 5 (not obsolete rev 3),
        // and stale live rev 4 (t3 < t4 < t5) must still be rejected.
        let manifest = try await restartedAdapter.fetchSyncManifest(deviceID: "mac-local", deviceName: "Mac")
        let manifestEntry = try XCTUnwrap(manifest.entries.first { $0.id == meetingID })
        XCTAssertNil(manifestEntry.syncDeletedAt)
        XCTAssertEqual(
            Int64((manifestEntry.syncUpdatedAt.timeIntervalSince1970 * 1000.0).rounded()),
            Int64((t5.timeIntervalSince1970 * 1000.0).rounded())
        )
        let fetched = try await restartedAdapter.fetchSyncRecords(ids: [meetingID])
        XCTAssertNil(fetched.first?.syncDeletedAt)
        XCTAssertEqual(fetched.first?.title, "Winning Rev 5 Recreation")

        let staleRev4 = SyncMeetingRecord(
            id: meetingID,
            title: "Stale Rev 4",
            startedAt: t0,
            endedAt: t4,
            durationSeconds: 180,
            wordCount: 20,
            syncUpdatedAt: t4,
            syncDeletedAt: nil,
            sourceDeviceID: "iphone-peer-old"
        )
        try await restartedAdapter.upsertSyncRecords([staleRev4])
        XCTAssertEqual(restartedDataStore.meetingEntry(id: meetingID)?.customTitle, "Winning Rev 5 Recreation")

        // Startup reconciliation prunes obsolete tombstone rev 3 while keeping live rev 5 intact.
        let reconciledCount = try await restartedManager.reconcileStrandedTombstonedMeetings()
        XCTAssertEqual(reconciledCount, 1)
        XCTAssertFalse(restartedManager.hasMeetingTombstone(id: meetingID))
        XCTAssertNil(LocalMeetingSyncTombstoneStore(rootDirectory: root).tombstone(for: meetingID))
        let surviving = try XCTUnwrap(restartedDataStore.meetingEntry(id: meetingID))
        XCTAssertEqual(surviving.customTitle, "Winning Rev 5 Recreation")
        XCTAssertEqual(
            try String(contentsOf: ArchiveWriter.resolveAppSupportPath(mdRel, appSupportRoot: root), encoding: .utf8),
            "Winning rev 5 transcript"
        )
    }

    @MainActor
    func testAbandonedSyncOriginalTranscriptIsReplacedWhenLaterPeerRecreationCommits() async throws {
        let root = tempDir.appendingPathComponent("abandoned-sync-original-transcript", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let manager = LocalMeetingSyncManager(
            settingsManager: SettingsManager(),
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            feedManager: FeedManager(),
            dictionaryStore: nil,
            tombstoneStore: LocalMeetingSyncTombstoneStore(rootDirectory: root)
        )
        let adapter = manager.makeStorageAdapter(onRemoteAudioNeedingTranscription: { _ in })

        let meetingID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_769_100_000)
        let t3 = t0.addingTimeInterval(60)
        let t5 = t0.addingTimeInterval(180)
        let t6 = t0.addingTimeInterval(300)

        // Seed durable tombstone rev 3 (no live row yet) and simulate an abandoned archive + locked .original.md
        // left behind if a previous commit crashed right after commitSyncMarkdown copied .original.md and before saveRow().
        let seedTombstones = LocalMeetingSyncTombstoneStore(rootDirectory: root)
        try seedTombstones.recordBatchDeletions(
            meetingIDs: [meetingID],
            dictionaryIDs: [],
            deletedAt: t3,
            sourceDeviceID: "iphone-peer"
        )
        let restartedManager = LocalMeetingSyncManager(
            settingsManager: SettingsManager(),
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            feedManager: FeedManager(),
            dictionaryStore: nil,
            tombstoneStore: LocalMeetingSyncTombstoneStore(rootDirectory: root)
        )
        let restartedAdapter = restartedManager.makeStorageAdapter(onRemoteAudioNeedingTranscription: { _ in })

        let crashedStaged = try await archiveWriter.stageSyncMarkdown(
            meetingID: meetingID,
            startedAt: t0,
            markdown: "Uncommitted crashed recreation text"
        )
        enum SimulatedCrash: Error { case crashedAfterCopy }
        XCTAssertThrowsError(try archiveWriter.commitSyncMarkdown(crashedStaged) {
            // Re-plant the abandoned .md and immutable .original.md explicitly, matching SIGKILL after copy before saveRow rollback.
            let dest = ArchiveWriter.resolveAppSupportPath(crashedStaged.relativePath, appSupportRoot: root)
            let orig = ArchiveWriter.resolveAppSupportPath(
                ArchiveWriter.originalTranscriptRelativePath(for: crashedStaged.relativePath),
                appSupportRoot: root
            )
            try? Data("Uncommitted crashed recreation text".utf8).write(to: dest)
            try? Data("Uncommitted crashed recreation text".utf8).write(to: orig)
            ArchiveWriter.restoreWritePermissionsIfNeeded(at: orig)
            _ = try? FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: orig.path)
            throw SimulatedCrash.crashedAfterCopy
        })
        let abandonedMDURL = ArchiveWriter.resolveAppSupportPath(crashedStaged.relativePath, appSupportRoot: root)
        let abandonedOrigURL = ArchiveWriter.resolveAppSupportPath(
            ArchiveWriter.originalTranscriptRelativePath(for: crashedStaged.relativePath),
            appSupportRoot: root
        )
        try FileManager.default.createDirectory(at: abandonedMDURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Uncommitted crashed recreation text".utf8).write(to: abandonedMDURL)
        try Data("Uncommitted crashed recreation text".utf8).write(to: abandonedOrigURL)
        ArchiveWriter.restoreWritePermissionsIfNeeded(at: abandonedOrigURL)
        let lockedOrig = abandonedOrigURL.withUnsafeFileSystemRepresentation { Darwin.chflags($0!, UInt32(UF_IMMUTABLE)) }
        XCTAssertEqual(lockedOrig, 0)
        defer {
            ArchiveWriter.restoreWritePermissionsIfNeeded(at: abandonedOrigURL)
            _ = manager
            _ = adapter
        }

        // Now committed peer recreation rev 5 arrives with the same (startedAt, meetingID).
        // Because existing == nil (logical recreation), it must overwrite the abandoned .original.md.
        try await restartedAdapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: meetingID,
                title: "Committed Recreation",
                startedAt: t0,
                endedAt: t5,
                durationSeconds: 180,
                wordCount: 4,
                transcriptMarkdown: "Committed winning recreation text",
                syncUpdatedAt: t5,
                syncDeletedAt: nil,
                sourceDeviceID: "iphone-peer"
            )
        ])

        let savedRow = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        let mdPath = try XCTUnwrap(savedRow.markdownPath)
        let origPath = try XCTUnwrap(savedRow.originalTranscriptPath)
        let mdURL = ArchiveWriter.resolveAppSupportPath(mdPath, appSupportRoot: root)
        let origURL = ArchiveWriter.resolveAppSupportPath(origPath, appSupportRoot: root)
        ArchiveWriter.restoreWritePermissionsIfNeeded(at: origURL)
        XCTAssertEqual(try String(contentsOf: mdURL, encoding: .utf8), "Committed winning recreation text")
        XCTAssertEqual(try String(contentsOf: origURL, encoding: .utf8), "Committed winning recreation text")

        // Subsequent live edit rev 6 on the same committed meeting keeps the winning rev 5 .original.md immutable.
        let lockAgain = origURL.withUnsafeFileSystemRepresentation { Darwin.chflags($0!, UInt32(UF_IMMUTABLE)) }
        XCTAssertEqual(lockAgain, 0)
        try await restartedAdapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: meetingID,
                title: "Edited Rev 6",
                startedAt: t0,
                endedAt: t6,
                durationSeconds: 190,
                wordCount: 5,
                transcriptMarkdown: "Updated rev 6 text",
                syncUpdatedAt: t6,
                syncDeletedAt: nil,
                sourceDeviceID: "iphone-peer"
            )
        ])
        XCTAssertEqual(try String(contentsOf: mdURL, encoding: .utf8), "Updated rev 6 text")
        XCTAssertEqual(try String(contentsOf: origURL, encoding: .utf8), "Committed winning recreation text")
    }

    @MainActor
    func testOfflineMobileTranscriptionCompletesWhenWinningLiveRowOutranksObsoleteTombstone() async throws {
        let root = tempDir.appendingPathComponent("offline-mobile-obsolete-tombstone", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let winningID = UUID()
        let deletedID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_769_200_000)
        let t3 = t0.addingTimeInterval(60)
        let t5 = t0.addingTimeInterval(180)
        let t6 = t0.addingTimeInterval(240)

        // Seed tombstones BEFORE instantiating AppState so both remain present in tombstoneStore:
        // - winningID: obsolete tombstone rev 3 (t3) behind live row rev 5 (t5 > t3)
        // - deletedID: winning tombstone rev 6 (t6) ahead of live row rev 5 (t5 < t6)
        let seedTombstones = LocalMeetingSyncTombstoneStore(rootDirectory: root)
        try seedTombstones.recordBatchDeletions(
            meetingIDs: [winningID],
            dictionaryIDs: [],
            deletedAt: t3,
            sourceDeviceID: "iphone-peer"
        )
        try seedTombstones.recordBatchDeletions(
            meetingIDs: [deletedID],
            dictionaryIDs: [],
            deletedAt: t6,
            sourceDeviceID: "iphone-peer"
        )

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.settingsManager.meetingEnhancementMode = .local
        appState.settingsManager.meetingSummarizationEnabled = false
        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)

        let syncAudioDir = root.appendingPathComponent("local-sync-audio", isDirectory: true)
        try FileManager.default.createDirectory(at: syncAudioDir, withIntermediateDirectories: true)
        let winAudioRel = "local-sync-audio/\(winningID.uuidString).m4a"
        let winAudioURL = root.appendingPathComponent(winAudioRel)
        try Data("winning-mobile-audio".utf8).write(to: winAudioURL)
        let winSHA = try SyncMeetingRecord.sha256Hex(fileAt: winAudioURL).sha256

        let delAudioRel = "local-sync-audio/\(deletedID.uuidString).m4a"
        let delAudioURL = root.appendingPathComponent(delAudioRel)
        try Data("deleted-mobile-audio".utf8).write(to: delAudioURL)
        let delSHA = try SyncMeetingRecord.sha256Hex(fileAt: delAudioURL).sha256

        _ = await dataStore.performBackgroundWrite { context in
            let winRow = MeetingEntry(
                id: winningID,
                startedAt: t0,
                endedAt: t5,
                customTitle: "Mobile Winning Row",
                durationSeconds: 120,
                wordCount: 0,
                audioPath: winAudioRel,
                recordingOriginRaw: MeetingRecordingOrigin.importedAudio.rawValue,
                syncUpdatedAt: t5,
                sourceDeviceID: "iphone-peer",
                needsRemoteTranscription: true,
                offlineSyncOnly: true
            )
            winRow.expectedAudioSHA256 = winSHA
            context.insert(winRow)

            let delRow = MeetingEntry(
                id: deletedID,
                startedAt: t0,
                endedAt: t5,
                customTitle: "Mobile Superseded By Deletion",
                durationSeconds: 120,
                wordCount: 0,
                audioPath: delAudioRel,
                recordingOriginRaw: MeetingRecordingOrigin.importedAudio.rawValue,
                syncUpdatedAt: t5,
                sourceDeviceID: "iphone-peer",
                needsRemoteTranscription: true,
                offlineSyncOnly: true
            )
            delRow.expectedAudioSHA256 = delSHA
            context.insert(delRow)
        }

        let winningSession = CompletedMeetingSession(
            id: winningID,
            startedAt: t0,
            endedAt: t5,
            detectedApp: nil,
            suggestedTitle: "Mobile Winning Row",
            captureContext: .adHoc(title: "Mobile Winning Row", recordingOrigin: .importedAudio),
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(
                    text: "Offline transcription over obsolete tombstone",
                    speaker: .you,
                    timestamp: t0.addingTimeInterval(5),
                    mediaOffsetSeconds: 5
                )
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: winAudioURL,
            shouldDeleteRecordingAfterSave: false,
            isOfflineSyncOnly: true,
            mobileInput: MobileTranscriptionInput(
                updatedAt: t5,
                sourceDeviceID: "iphone-peer",
                audioPath: winAudioRel,
                expectedSHA256: winSHA
            )
        )
        let winSaved = await manager.onSessionEndedDidPersist?(winningSession) ?? false
        XCTAssertTrue(winSaved)
        let persistedWin = try XCTUnwrap(dataStore.meetingEntry(id: winningID))
        if let origWin = persistedWin.originalTranscriptPath {
            ArchiveWriter.restoreWritePermissionsIfNeeded(
                at: ArchiveWriter.resolveAppSupportPath(origWin, appSupportRoot: root)
            )
        }
        XCTAssertEqual(persistedWin.needsRemoteTranscription, false)
        XCTAssertNotNil(persistedWin.markdownPath)

        // Negative control: deletedID has winning tombstone t6 > t5 and must still abort without committing or leaking archive files.
        let deletedSession = CompletedMeetingSession(
            id: deletedID,
            startedAt: t0.addingTimeInterval(3600),
            endedAt: t5.addingTimeInterval(3600),
            detectedApp: nil,
            suggestedTitle: "Mobile Superseded By Deletion",
            captureContext: .adHoc(title: "Mobile Superseded By Deletion", recordingOrigin: .importedAudio),
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(
                    text: "Deleted offline transcription must fail cleanly",
                    speaker: .you,
                    timestamp: t0.addingTimeInterval(3605),
                    mediaOffsetSeconds: 5
                )
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: delAudioURL,
            shouldDeleteRecordingAfterSave: false,
            isOfflineSyncOnly: true,
            mobileInput: MobileTranscriptionInput(
                updatedAt: t5,
                sourceDeviceID: "iphone-peer",
                audioPath: delAudioRel,
                expectedSHA256: delSHA
            )
        )
        let delSaved = await manager.onSessionEndedDidPersist?(deletedSession) ?? false
        XCTAssertFalse(delSaved)
        let stillUntranscribed = try XCTUnwrap(dataStore.meetingEntry(id: deletedID))
        XCTAssertEqual(stillUntranscribed.needsRemoteTranscription, true)
        XCTAssertNil(stillUntranscribed.markdownPath)
    }

    @MainActor
    func testMetadataOnlyPeerRecreationFollowedByFirstTranscriptReplacesAbandonedOriginal() async throws {
        let root = tempDir.appendingPathComponent("metadata-only-peer-recreate-original", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let manager = LocalMeetingSyncManager(
            settingsManager: SettingsManager(),
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            feedManager: FeedManager(),
            dictionaryStore: nil,
            tombstoneStore: LocalMeetingSyncTombstoneStore(rootDirectory: root)
        )
        let adapter = manager.makeStorageAdapter(onRemoteAudioNeedingTranscription: { _ in })

        let meetingID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_769_300_000)
        let t3 = t0.addingTimeInterval(60)
        let t5 = t0.addingTimeInterval(180)
        let t6 = t0.addingTimeInterval(300)
        let t7 = t0.addingTimeInterval(420)

        let seedTombstones = LocalMeetingSyncTombstoneStore(rootDirectory: root)
        try seedTombstones.recordBatchDeletions(
            meetingIDs: [meetingID],
            dictionaryIDs: [],
            deletedAt: t3,
            sourceDeviceID: "iphone-peer"
        )
        let restartedManager = LocalMeetingSyncManager(
            settingsManager: SettingsManager(),
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            feedManager: FeedManager(),
            dictionaryStore: nil,
            tombstoneStore: LocalMeetingSyncTombstoneStore(rootDirectory: root)
        )
        let restartedAdapter = restartedManager.makeStorageAdapter(onRemoteAudioNeedingTranscription: { _ in })

        let abandonedStaged = try await archiveWriter.stageSyncMarkdown(
            meetingID: meetingID,
            startedAt: t0,
            markdown: "Uncommitted crashed recreation text"
        )
        let abandonedMDURL = ArchiveWriter.resolveAppSupportPath(abandonedStaged.relativePath, appSupportRoot: root)
        let abandonedOrigURL = ArchiveWriter.resolveAppSupportPath(
            ArchiveWriter.originalTranscriptRelativePath(for: abandonedStaged.relativePath),
            appSupportRoot: root
        )
        try? FileManager.default.removeItem(at: abandonedStaged.temporaryURL)
        try FileManager.default.createDirectory(at: abandonedMDURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Uncommitted crashed recreation text".utf8).write(to: abandonedMDURL)
        try Data("Uncommitted crashed recreation text".utf8).write(to: abandonedOrigURL)
        ArchiveWriter.restoreWritePermissionsIfNeeded(at: abandonedOrigURL)
        let lockedAbandoned = abandonedOrigURL.withUnsafeFileSystemRepresentation { Darwin.chflags($0!, UInt32(UF_IMMUTABLE)) }
        XCTAssertEqual(lockedAbandoned, 0)
        defer {
            ArchiveWriter.restoreWritePermissionsIfNeeded(at: abandonedOrigURL)
            if let origRel = dataStore.meetingEntry(id: meetingID)?.originalTranscriptPath {
                ArchiveWriter.restoreWritePermissionsIfNeeded(
                    at: ArchiveWriter.resolveAppSupportPath(origRel, appSupportRoot: root)
                )
            }
            _ = manager
            _ = adapter
        }

        // Rev 5 recreates the meeting metadata-only (`transcriptMarkdown == nil`), clearing tombstone rev 3 without writing an archive.
        try await restartedAdapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: meetingID,
                title: "Metadata Only Recreation",
                startedAt: t0,
                endedAt: t5,
                durationSeconds: 120,
                wordCount: 0,
                transcriptMarkdown: nil,
                syncUpdatedAt: t5,
                syncDeletedAt: nil,
                sourceDeviceID: "iphone-peer"
            )
        ])
        XCTAssertFalse(restartedManager.hasMeetingTombstone(id: meetingID))
        let afterRev5 = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        XCTAssertNil(afterRev5.markdownPath)
        XCTAssertNil(afterRev5.originalTranscriptPath)

        // Rev 6 delivers the first committed transcript. Because originalTranscriptPath is still nil, it must replace the abandoned .original.md.
        try await restartedAdapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: meetingID,
                title: "First Committed Transcript",
                startedAt: t0,
                endedAt: t6,
                durationSeconds: 180,
                wordCount: 4,
                transcriptMarkdown: "First committed rev 6 text",
                syncUpdatedAt: t6,
                syncDeletedAt: nil,
                sourceDeviceID: "iphone-peer"
            )
        ])
        let afterRev6 = try XCTUnwrap(dataStore.meetingEntry(id: meetingID))
        let mdURL = ArchiveWriter.resolveAppSupportPath(try XCTUnwrap(afterRev6.markdownPath), appSupportRoot: root)
        let origURL = ArchiveWriter.resolveAppSupportPath(try XCTUnwrap(afterRev6.originalTranscriptPath), appSupportRoot: root)
        XCTAssertEqual(try String(contentsOf: mdURL, encoding: .utf8), "First committed rev 6 text")
        XCTAssertEqual(try String(contentsOf: origURL, encoding: .utf8), "First committed rev 6 text")

        // Rev 7 edits the transcript on the same committed meeting: .original.md must stay locked at rev 6's first committed transcript.
        try await restartedAdapter.upsertSyncRecords([
            SyncMeetingRecord(
                id: meetingID,
                title: "Edited Rev 7",
                startedAt: t0,
                endedAt: t7,
                durationSeconds: 190,
                wordCount: 3,
                transcriptMarkdown: "Edited rev 7 text",
                syncUpdatedAt: t7,
                syncDeletedAt: nil,
                sourceDeviceID: "iphone-peer"
            )
        ])
        XCTAssertEqual(try String(contentsOf: mdURL, encoding: .utf8), "Edited rev 7 text")
        XCTAssertEqual(try String(contentsOf: origURL, encoding: .utf8), "First committed rev 6 text")
    }

    @MainActor
    func testLoadContinuationSeedAndContinuationFlowHonorWinningLiveRowOverObsoleteTombstone() async throws {
        let root = tempDir.appendingPathComponent("continuation-obsolete-tombstone", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let winningID = UUID()
        let deletedID = UUID()
        let now = Date()
        let t0 = now.addingTimeInterval(-900)
        let t3 = now.addingTimeInterval(-600)
        let t5 = now.addingTimeInterval(-120)
        let t6 = now.addingTimeInterval(-60)

        let seedTombstones = LocalMeetingSyncTombstoneStore(rootDirectory: root)
        try seedTombstones.recordBatchDeletions(
            meetingIDs: [winningID],
            dictionaryIDs: [],
            deletedAt: t3,
            sourceDeviceID: "iphone-peer"
        )
        try seedTombstones.recordBatchDeletions(
            meetingIDs: [deletedID],
            dictionaryIDs: [],
            deletedAt: t6,
            sourceDeviceID: "iphone-peer"
        )

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let archiveWriter = ArchiveWriter(appSupportRoot: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.settingsManager.meetingEnhancementMode = .local
        appState.settingsManager.meetingSummarizationEnabled = false
        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)

        let part1Session = CompletedMeetingSession(
            id: winningID,
            startedAt: t0,
            endedAt: t5,
            detectedApp: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            suggestedTitle: "Winning Recreated Call",
            captureContext: .adHoc(title: "Winning Recreated Call", recordingOrigin: .manual),
            speakerAliases: ["you": "You"],
            utterances: [
                MeetingUtterance(
                    text: "Part one recreated discussion",
                    speaker: .you,
                    timestamp: t0.addingTimeInterval(15),
                    mediaOffsetSeconds: 15
                )
            ],
            liveNotes: "Keep note across continuation",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )
        let archiveEntry = MeetingEntry(
            id: winningID,
            startedAt: t0,
            endedAt: t5,
            detectedApp: "Zoom",
            customTitle: "Winning Recreated Call",
            durationSeconds: 120,
            wordCount: 4
        )
        _ = await archiveWriter.writeMeeting(session: part1Session, entry: archiveEntry)
        let winMD = archiveEntry.markdownPath
        let winOrig = archiveEntry.originalTranscriptPath
        defer {
            if let winOrig {
                ArchiveWriter.restoreWritePermissionsIfNeeded(
                    at: ArchiveWriter.resolveAppSupportPath(winOrig, appSupportRoot: root)
                )
            }
            if let currentOrig = dataStore.meetingEntry(id: winningID)?.originalTranscriptPath {
                ArchiveWriter.restoreWritePermissionsIfNeeded(
                    at: ArchiveWriter.resolveAppSupportPath(currentOrig, appSupportRoot: root)
                )
            }
        }

        _ = await dataStore.performBackgroundWrite { context in
            let winRow = MeetingEntry(
                id: winningID,
                startedAt: t0,
                endedAt: t5,
                detectedApp: "Zoom",
                customTitle: "Winning Recreated Call",
                durationSeconds: 120,
                wordCount: 4,
                markdownPath: winMD
            )
            winRow.originalTranscriptPath = winOrig
            winRow.userNotes = "Keep note across continuation"
            winRow.syncUpdatedAt = t5
            winRow.sourceDeviceID = "iphone-peer"
            context.insert(winRow)

            let delRow = MeetingEntry(
                id: deletedID,
                startedAt: t0.addingTimeInterval(30),
                endedAt: t5,
                detectedApp: "Zoom",
                customTitle: "Superseded By Newer Deletion",
                durationSeconds: 90,
                wordCount: 3
            )
            delRow.syncUpdatedAt = t5
            delRow.sourceDeviceID = "iphone-peer"
            context.insert(delRow)
        }

        let candidates = await appState.recentMeetingContinuationCandidates()
        XCTAssertTrue(candidates.contains(where: { $0.id == winningID }))
        XCTAssertFalse(candidates.contains(where: { $0.id == deletedID }))

        let seed = await appState.loadContinuationSeed(for: winningID)
        let loadedSeed = try XCTUnwrap(seed, "Winning live row rev 5 must load continuation seed despite obsolete rev 3 tombstone")
        XCTAssertEqual(loadedSeed.meetingID, winningID)
        XCTAssertEqual(loadedSeed.priorSyncUpdatedAt, t5)
        XCTAssertEqual(loadedSeed.priorSourceDeviceID, "iphone-peer")
        XCTAssertEqual(loadedSeed.priorUserNotes, "Keep note across continuation")
        XCTAssertEqual(loadedSeed.priorUtterances.count, 1)

        let blockedSeed = await appState.loadContinuationSeed(for: deletedID)
        XCTAssertNil(blockedSeed, "Winning tombstone rev 6 must block continuation seed for deletedID")

        // Continuing from loadedSeed must save Part 2 even though obsolete tombstone t3 is still present in tombstoneStore.
        let part2Session = CompletedMeetingSession(
            id: winningID,
            startedAt: t0,
            endedAt: now,
            detectedApp: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            suggestedTitle: loadedSeed.priorTitle,
            captureContext: loadedSeed.priorCaptureContext,
            speakerAliases: loadedSeed.priorSpeakerAliases,
            utterances: loadedSeed.priorUtterances + [
                MeetingUtterance(
                    text: "Follow up continued cleanly",
                    speaker: .you,
                    timestamp: now.addingTimeInterval(-10),
                    mediaOffsetSeconds: 130
                )
            ],
            liveNotes: loadedSeed.priorUserNotes,
            postMeetingNotes: loadedSeed.priorPostMeetingNotes,
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            isContinuation: true,
            priorUtteranceCount: loadedSeed.priorUtterances.count,
            priorDeletionEpoch: loadedSeed.priorDeletionEpoch,
            priorSyncUpdatedAt: loadedSeed.priorSyncUpdatedAt,
            priorSourceDeviceID: loadedSeed.priorSourceDeviceID
        )
        let saved = await manager.onSessionEndedDidPersist?(part2Session) ?? false
        XCTAssertTrue(saved, "Finalizing continuation of winning live row must succeed over obsolete tombstone")
        let updatedRow = try XCTUnwrap(dataStore.meetingEntry(id: winningID))
        let updatedMDURL = ArchiveWriter.resolveAppSupportPath(try XCTUnwrap(updatedRow.markdownPath), appSupportRoot: root)
        let updatedMD = try String(contentsOf: updatedMDURL, encoding: .utf8)
        XCTAssertTrue(updatedMD.contains("Follow up continued cleanly"))
        XCTAssertGreaterThan(updatedRow.wordCount, 4)
        XCTAssertEqual(updatedRow.sourceDeviceID, appState.localMeetingSyncManager.localDeviceID)
    }

    private func writeWAVFixture(
        at url: URL,
        format: AVAudioFormat,
        frameCount: AVAudioFrameCount,
        fill: (AVAudioPCMBuffer) -> Void
    ) throws {
        var file: AVAudioFile? = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        )
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        fill(buffer)
        try file?.write(from: buffer)
        // Ensure WAV header closes cleanly before reading.
        file = nil
    }
}
