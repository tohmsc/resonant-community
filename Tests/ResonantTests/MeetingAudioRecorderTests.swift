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
}
