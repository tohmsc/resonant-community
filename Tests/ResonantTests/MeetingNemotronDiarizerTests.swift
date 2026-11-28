@preconcurrency import AVFoundation
import XCTest
@testable import Resonant

final class MeetingNemotronDiarizerTests: XCTestCase {
    private typealias Span = MeetingNemotronDiarizer.SpeakerSpan

    func testDominantSpeakerPicksLargestOverlap() {
        let spans = [
            Span(speakerIndex: 0, start: 0, end: 4),
            Span(speakerIndex: 1, start: 3, end: 10),
        ]
        XCTAssertEqual(MeetingNemotronDiarizer.dominantSpeaker(in: spans, from: 0, to: 3.5), 0)
        XCTAssertEqual(MeetingNemotronDiarizer.dominantSpeaker(in: spans, from: 3, to: 8), 1)
    }

    func testDominantSpeakerSumsSpansPerSpeaker() {
        // Speaker 2 talks in two short bursts that together outweigh speaker 0's one turn.
        let spans = [
            Span(speakerIndex: 2, start: 0, end: 1.5),
            Span(speakerIndex: 0, start: 1.5, end: 3.5),
            Span(speakerIndex: 2, start: 3.5, end: 5),
        ]
        XCTAssertEqual(MeetingNemotronDiarizer.dominantSpeaker(in: spans, from: 0, to: 5), 2)
    }

    func testDominantSpeakerReturnsNilWithoutOverlap() {
        let spans = [Span(speakerIndex: 0, start: 0, end: 1)]
        XCTAssertNil(MeetingNemotronDiarizer.dominantSpeaker(in: spans, from: 1, to: 2))
        XCTAssertNil(MeetingNemotronDiarizer.dominantSpeaker(in: [], from: 0, to: 2))
    }

    func testDominantSpeakerBreaksTiesTowardEarlierSlot() {
        let spans = [
            Span(speakerIndex: 3, start: 0, end: 1),
            Span(speakerIndex: 1, start: 1, end: 2),
        ]
        XCTAssertEqual(MeetingNemotronDiarizer.dominantSpeaker(in: spans, from: 0, to: 2), 1)
    }

    // MARK: - Segmenter

    private func makeSegmenter() -> MeetingNemotronDiarizer.Segmenter {
        MeetingNemotronDiarizer.Segmenter(numSpeakers: 2, frameSeconds: 0.1, threshold: 0.5, minimumSeconds: 0.2)
    }

    /// Frame-major probabilities for two speakers.
    private func frames(_ activity: [(Float, Float)]) -> [Float] {
        activity.flatMap { [$0.0, $0.1] }
    }

    func testSegmenterJoinsSpansAcrossChunks() {
        var segmenter = makeSegmenter()
        segmenter.append(probabilities: frames([(0.9, 0), (0.9, 0)]), frames: 2)
        segmenter.append(probabilities: frames([(0.9, 0), (0.1, 0.8), (0.1, 0.8)]), frames: 3)
        segmenter.closeOpenSpans()
        XCTAssertEqual(segmenter.spans.map(\.speakerIndex), [0, 1])
        XCTAssertEqual(segmenter.spans[0].start, 0, accuracy: 0.001)
        XCTAssertEqual(segmenter.spans[0].end, 0.3, accuracy: 0.001)
        XCTAssertEqual(segmenter.spans[1].start, 0.3, accuracy: 0.001)
        XCTAssertEqual(segmenter.spans[1].end, 0.5, accuracy: 0.001)
        XCTAssertEqual(segmenter.speakerCount, 2)
    }

    func testSegmenterDropsBlipsShorterThanMinimum() {
        var segmenter = makeSegmenter()
        segmenter.append(probabilities: frames([(0.9, 0), (0, 0), (0, 0)]), frames: 3)
        segmenter.closeOpenSpans()
        XCTAssertTrue(segmenter.spans.isEmpty)
    }

    func testSegmenterExposesOpenSpansForLiveQueries() {
        var segmenter = makeSegmenter()
        segmenter.append(probabilities: frames([(0, 0.9), (0, 0.9), (0, 0.9)]), frames: 3)
        XCTAssertTrue(segmenter.spans.isEmpty)
        XCTAssertEqual(segmenter.spansIncludingOpen.count, 1)
        XCTAssertEqual(segmenter.spansIncludingOpen[0].speakerIndex, 1)
        XCTAssertEqual(segmenter.spansIncludingOpen[0].end, 0.3, accuracy: 0.001)
    }

    func testUnpreparedDiarizerFallsBackAndRefusesToDiarize() async {
        let diarizer = MeetingNemotronDiarizer()
        XCTAssertEqual(diarizer.dominantMeetingSpeaker(from: 0, to: 5, fallback: .them), .them)

        let (stream, continuation) = AsyncStream<AVAudioPCMBuffer>.makeStream()
        continuation.finish()
        do {
            try await diarizer.diarize(stream)
            XCTFail("Expected notPrepared")
        } catch MeetingNemotronDiarizerError.notPrepared {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    /// Opt-in: runs the real Nemotron 3 model over a multi-speaker file.
    func testNemotronDiarizerFindsMultipleSpeakersInSmokeFixture() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let audioPath = environment["RESONANT_DIARIZER_SMOKE_AUDIO"], !audioPath.isEmpty else {
            throw XCTSkip("Set RESONANT_DIARIZER_SMOKE_AUDIO to a multi-speaker audio file to run the diarizer smoke test.")
        }
        guard MeetingNemotronDiarizer.isDownloaded() else {
            throw XCTSkip("Nemotron 3 speaker model is not downloaded.")
        }

        let expectedSpeakers = Int(environment["RESONANT_DIARIZER_EXPECTED_SPEAKERS"] ?? "") ?? 3
        let audioURL = URL(fileURLWithPath: audioPath)
        let samples = try TranscriberAudioSupport.preparedInput(from: audioURL).preparedSamples

        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let (stream, continuation) = AsyncStream<AVAudioPCMBuffer>.makeStream()
        var offset = 0
        while offset < samples.count {
            let count = min(8_192, samples.count - offset)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
            buffer.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { source in
                buffer.floatChannelData![0].update(from: source.baseAddress! + offset, count: count)
            }
            continuation.yield(buffer)
            offset += count
        }
        continuation.finish()

        let diarizer = MeetingNemotronDiarizer()
        defer { diarizer.cleanup() }
        try await diarizer.prepare()
        let speakerCount = try await diarizer.diarize(stream)

        XCTAssertGreaterThanOrEqual(
            speakerCount,
            expectedSpeakers,
            "Expected at least \(expectedSpeakers) speakers in \(audioURL.lastPathComponent)"
        )
    }

    func testSegmenterHysteresisAndContinuousProbabilityMass() {
        var segmenter = MeetingNemotronDiarizer.Segmenter(
            numSpeakers: 2,
            frameSeconds: 0.1,
            onsetThreshold: 0.55,
            offsetThreshold: 0.35,
            minimumSeconds: 0.2
        )

        // Opens at 0.8 (> 0.55), stays open through 0.42 (> 0.35), closes at 0.20 (<= 0.35).
        segmenter.append(probabilities: frames([
            (0.80, 0.05),
            (0.42, 0.10),
            (0.75, 0.05),
            (0.20, 0.85),
            (0.05, 0.80),
        ]), frames: 5)
        segmenter.closeOpenSpans()

        XCTAssertEqual(segmenter.spans.count, 2)
        XCTAssertEqual(segmenter.spans[0].speakerIndex, 0)
        XCTAssertEqual(segmenter.spans[0].start, 0.0, accuracy: 0.001)
        XCTAssertEqual(segmenter.spans[0].end, 0.3, accuracy: 0.001)
        XCTAssertEqual(segmenter.spans[1].speakerIndex, 1)

        let earlyMass = segmenter.probabilityMassBySpeaker(from: 0.0, to: 0.3)
        XCTAssertGreaterThan(earlyMass[0] ?? 0, earlyMass[1] ?? 0)

        let lateMass = segmenter.probabilityMassBySpeaker(from: 0.3, to: 0.5)
        XCTAssertGreaterThan(lateMass[1] ?? 0, lateMass[0] ?? 0)

        // Query wholly beyond the processed timeline must return empty instead of clamping to final frame.
        XCTAssertTrue(segmenter.probabilityMassBySpeaker(from: 0.6, to: 1.2).isEmpty)
    }
}
