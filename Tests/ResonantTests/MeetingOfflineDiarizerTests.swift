@preconcurrency import AVFoundation
import FluidAudio
import XCTest
@testable import Resonant

final class MeetingOfflineDiarizerTests: XCTestCase {

    func testCalendarConfigSetsGenerousMaxSpeakersAndReducedBatchSize() {
        let singleRemote = MeetingOfflineDiarizer.makeConfig(remoteAttendeeCount: 1)
        XCTAssertEqual(singleRemote.segmentation.batchSize, 8)
        XCTAssertNil(singleRemote.clustering.numSpeakers)
        XCTAssertEqual(singleRemote.clustering.maxSpeakers, 4)

        let largeCall = MeetingOfflineDiarizer.makeConfig(remoteAttendeeCount: 6)
        XCTAssertNil(largeCall.clustering.numSpeakers)
        XCTAssertEqual(largeCall.clustering.maxSpeakers, 8)

        let unknownCall = MeetingOfflineDiarizer.makeConfig(remoteAttendeeCount: nil)
        XCTAssertNil(unknownCall.clustering.numSpeakers)
        XCTAssertNil(unknownCall.clustering.maxSpeakers)
    }

    func testTimelineShiftsQueriesByLeadingSilenceAndComputesCleanDurations() {
        let segments = [
            TimedSpeakerSegment(speakerId: "S1", embedding: [], startTimeSeconds: 5.0, endTimeSeconds: 10.0, qualityScore: 0.9),
            TimedSpeakerSegment(speakerId: "S2", embedding: [], startTimeSeconds: 9.0, endTimeSeconds: 14.0, qualityScore: 0.8),
        ]
        let timeline = MeetingOfflineDiarizer.Timeline(
            segments: segments,
            speakerEmbeddings: [:],
            leadingSilenceOffset: 2.0
        )

        // Channel time 6.0..7.5 => WAV time 8.0..9.5 => S1 overlaps 1.5s, S2 overlaps 0.5s.
        XCTAssertEqual(timeline.dominantSpeakerID(from: 6.0, to: 7.5), "S1")
        // Channel time 9.0..11.5 => WAV time 11.0..13.5 => only S2.
        XCTAssertEqual(timeline.dominantSpeakerID(from: 9.0, to: 11.5), "S2")

        // S1: 5..10 minus 9..10 overlap = 4.0s. S2: 9..14 minus 9..10 = 4.0s.
        XCTAssertEqual(timeline.cleanSpeechDuration(for: "S1"), 4.0, accuracy: 0.001)
        XCTAssertEqual(timeline.cleanSpeechDuration(for: "S2"), 4.0, accuracy: 0.001)
    }

    func testIsDownloadedReturnsFalseForEmptyTempDirectory() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-diarizer-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertFalse(MeetingOfflineDiarizer.isDownloaded(directory: dir))
        XCTAssertFalse(MeetingOfflineDiarizer.hasValidModelFiles(in: dir))
    }

    func testMappedFloat32WavSampleSourceReadsFloat32WavWithoutTempFiles() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mapped-float32-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let wavURL = dir.appendingPathComponent("test.wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let expected: [Float] = (0..<512).map { Float($0) / 512.0 - 0.5 }
        do {
            let file = try AVAudioFile(
                forWriting: wavURL,
                settings: format.settings,
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved
            )
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
            buffer.frameLength = 512
            expected.withUnsafeBufferPointer { ptr in
                buffer.floatChannelData![0].update(from: ptr.baseAddress!, count: 512)
            }
            try file.write(from: buffer)
        }

        let source = try XCTUnwrap(MeetingOfflineDiarizer.MappedFloat32WavSampleSource(url: wavURL))
        XCTAssertEqual(source.sampleCount, 512)
        var actual = [Float](repeating: 0, count: 128)
        try actual.withUnsafeMutableBufferPointer { dest in
            try source.copySamples(into: dest.baseAddress!, offset: 100, count: 128)
        }
        for i in 0..<128 {
            XCTAssertEqual(actual[i], expected[100 + i], accuracy: 1e-6)
        }
    }

    func testSweepStaleFluidAudioTempFilesRemovesOnlyMatchingRawFiles() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sweep-raw-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let staleRaw = dir.appendingPathComponent("fluidaudio-streaming-\(UUID().uuidString).raw")
        let keepFile = dir.appendingPathComponent("unrelated.txt")
        try Data([1, 2, 3, 4]).write(to: staleRaw)
        try Data("keep".utf8).write(to: keepFile)

        MeetingOfflineDiarizer.sweepStaleFluidAudioTempFiles(temporaryDirectory: dir)

        XCTAssertFalse(FileManager.default.fileExists(atPath: staleRaw.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepFile.path))
    }

    func testMakeAudioSampleSourceDecodesMultiChunk48kHzStereoAnd44kHzMonoWithoutTruncation() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("decode-multichunk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func writeWav(name: String, sampleRate: Double, channels: AVAudioChannelCount, frameCount: Int) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: channels,
                interleaved: false
            )!
            let file = try AVAudioFile(
                forWriting: url,
                settings: format.settings,
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved
            )
            let chunk: AVAudioFrameCount = 16_384
            var remaining = frameCount
            while remaining > 0 {
                let count = AVAudioFrameCount(min(remaining, Int(chunk)))
                let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
                buf.frameLength = count
                for ch in 0..<Int(channels) {
                    if let ptr = buf.floatChannelData?[ch] {
                        for i in 0..<Int(count) {
                            ptr[i] = sinf(Float(i) * 0.05) * 0.25
                        }
                    }
                }
                try file.write(from: buf)
                remaining -= Int(count)
            }
            return url
        }

        // 2.0 seconds at 48 kHz stereo (96,000 source frames -> ~32,000 samples at 16 kHz mono).
        let stereo48kURL = try writeWav(name: "stereo48.wav", sampleRate: 48_000, channels: 2, frameCount: 96_000)
        let stereoSource = try MeetingOfflineDiarizer.makeAudioSampleSource(url: stereo48kURL)
        XCTAssertEqual(stereoSource.sampleCount, 32_000, accuracy: 256)

        // 2.0 seconds at 44.1 kHz mono (88,200 source frames -> ~32,000 samples at 16 kHz mono).
        let mono44kURL = try writeWav(name: "mono44.wav", sampleRate: 44_100, channels: 1, frameCount: 88_200)
        let monoSource = try MeetingOfflineDiarizer.makeAudioSampleSource(url: mono44kURL)
        XCTAssertEqual(monoSource.sampleCount, 32_000, accuracy: 256)
    }

    /// Opt-in smoke test running the real Pyannote + WeSpeaker VBx pipeline.
    func testOfflineDiarizerRunsRealAudioWhenOptedIn() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let audioPath = env["RESONANT_OFFLINE_DIARIZER_SMOKE_AUDIO"], !audioPath.isEmpty else {
            throw XCTSkip("Set RESONANT_OFFLINE_DIARIZER_SMOKE_AUDIO to run offline VBx diarizer smoke test.")
        }
        guard MeetingOfflineDiarizer.isDownloaded() else {
            throw XCTSkip("Enhanced offline diarizer model is not downloaded.")
        }

        let diarizer = MeetingOfflineDiarizer()
        let timeline = try await diarizer.diarize(audioURL: URL(fileURLWithPath: audioPath))
        XCTAssertGreaterThanOrEqual(timeline.speakerCount, 2)
        XCTAssertFalse(timeline.speakerEmbeddings.isEmpty)
    }
}
