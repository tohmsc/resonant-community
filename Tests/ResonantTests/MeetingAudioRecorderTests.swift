@preconcurrency import AVFoundation
import os
import XCTest
@testable import Resonant

final class MeetingAudioRecorderTests: XCTestCase {
    func testMixesTracksOfDifferentLengths() async throws {
        // This fixture starts at frame zero; sample before initialization so
        // elapsed setup time cannot add leading silence to either track.
        let started = ProcessInfo.processInfo.systemUptime
        let recorder = try MeetingAudioRecorder(sessionID: UUID())
        let failures = OSAllocatedUnfairLock(initialState: [String]())
        recorder.onCaptureFailed = { message in failures.withLock { $0.append(message) } }
        recorder.append([Float](repeating: 0.4, count: 20_000), channel: .mic, uptime: started)
        recorder.append([Float](repeating: 0.2, count: 9_000), channel: .system, uptime: started)

        let finishedURL = await recorder.finish()
        let recordingURL = try XCTUnwrap(finishedURL)
        defer { try? FileManager.default.removeItem(at: recordingURL) }
        XCTAssertEqual(failures.withLock { $0 }, [])

        let mix = try AVAudioFile(forReading: recordingURL)
        XCTAssertEqual(mix.length, 20_000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: mix.processingFormat, frameCapacity: 20_000))
        try mix.read(into: buffer)
        let samples = buffer.floatChannelData![0]
        XCTAssertEqual(samples[0], 0.3, accuracy: 0.001)       // both tracks
        XCTAssertEqual(samples[15_000], 0.2, accuracy: 0.001)  // mic only, halved
    }

    func testFinishWithStemsRetainMixFalseSkipsMixAndDeletesEphemeralStems() async throws {
        let started = ProcessInfo.processInfo.systemUptime
        let recorder = try MeetingAudioRecorder(
            sessionID: UUID(),
            startedUptime: started,
            channelsToRecord: [.system]
        )
        recorder.append([Float](repeating: 0.25, count: 8_000), channel: .system, uptime: started)

        let finished = await recorder.finishWithStems(retainMix: false)
        XCTAssertNil(finished.mixURL)
        XCTAssertNil(finished.micStemURL)
        let systemStem = try XCTUnwrap(finished.systemStemURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: systemStem.path))

        finished.cleanupStems()
        XCTAssertFalse(FileManager.default.fileExists(atPath: systemStem.path))
    }

    func testFinishWithStemsRetainMixTruePreservesMixAfterStemCleanup() async throws {
        let started = ProcessInfo.processInfo.systemUptime
        let recorder = try MeetingAudioRecorder(
            sessionID: UUID(),
            startedUptime: started,
            channelsToRecord: [.mic, .system]
        )
        recorder.append([Float](repeating: 0.3, count: 8_000), channel: .mic, uptime: started)
        recorder.append([Float](repeating: 0.1, count: 8_000), channel: .system, uptime: started)

        let finished = await recorder.finishWithStems(retainMix: true)
        let mixURL = try XCTUnwrap(finished.mixURL)
        defer { try? FileManager.default.removeItem(at: mixURL) }
        let micStem = try XCTUnwrap(finished.micStemURL)
        let systemStem = try XCTUnwrap(finished.systemStemURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: mixURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: micStem.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: systemStem.path))
        XCTAssertTrue(finished.droppedWriteChannels.isEmpty)

        finished.cleanupStems()
        XCTAssertFalse(FileManager.default.fileExists(atPath: micStem.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: systemStem.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mixURL.path))
    }

    func testRecordedLeadingSilenceReturnsNilForUnrecordedChannel() throws {
        let started = ProcessInfo.processInfo.systemUptime
        let recorder = try MeetingAudioRecorder(
            sessionID: UUID(),
            startedUptime: started,
            channelsToRecord: [.system]
        )

        XCTAssertNil(recorder.recordedLeadingSilenceSeconds(for: .mic))
        XCTAssertNil(recorder.recordedLeadingSilenceSeconds(for: .system))

        recorder.append([Float](repeating: 0.1, count: 1_600), channel: .mic, uptime: started + 1.0)
        XCTAssertNil(recorder.recordedLeadingSilenceSeconds(for: .mic))

        recorder.append([Float](repeating: 0.1, count: 1_600), channel: .system, uptime: started + 0.5)
        let recorded = try XCTUnwrap(recorder.recordedLeadingSilenceSeconds(for: .system))
        XCTAssertGreaterThanOrEqual(recorded, 0.49)
        Task { await recorder.discard() }
    }

    @MainActor
    func testSweepOrphanedMeetingAudioDirectoryRemovesOrphansAndPreservesActiveSession() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("audio-sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let activeID = UUID()
        let orphanID = UUID()
        let activeStem = dir.appendingPathComponent("\(activeID.uuidString.lowercased())-system.wav")
        let orphanStem = dir.appendingPathComponent("\(orphanID.uuidString.lowercased())-mic.wav")
        try Data("active".utf8).write(to: activeStem)
        try Data("orphan".utf8).write(to: orphanStem)

        MeetingRecorderManager.sweepOrphanedMeetingAudioDirectory(
            excludingActiveSessionID: activeID,
            audioRootDirectory: dir
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: activeStem.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanStem.path))
    }
}
