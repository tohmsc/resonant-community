import AVFoundation
import CoreMedia
import XCTest
@testable import Resonant

final class DictationPreviewBufferTests: XCTestCase {
    func testKeepsLatestSamplesInOrderAcrossWrapsAndOversizedBatches() throws {
        let buffer = DictationPreviewBuffer(capacity: 4)
        buffer.activate()
        buffer.append([1, 2, 3])
        XCTAssertEqual(buffer.snapshot(after: 0, minimumSamples: 1)?.samples, [1, 2, 3])
        buffer.append([4, 5, 6])
        let snapshot = try XCTUnwrap(buffer.snapshot(after: 0, minimumSamples: 1))
        XCTAssertEqual(snapshot.samples, [3, 4, 5, 6])
        XCTAssertNil(buffer.snapshot(after: snapshot.revision, minimumSamples: 1))
        buffer.append([7, 8, 9, 10, 11, 12])
        XCTAssertEqual(buffer.snapshot(after: 0, minimumSamples: 1)?.samples, [9, 10, 11, 12])
        // A consumer's snapshot must remain immutable as the producer wraps.
        XCTAssertEqual(snapshot.samples, [3, 4, 5, 6])
    }

    func testInactiveBufferRetainsNoAudioAndNewCaptureStartsEmpty() {
        let buffer = DictationPreviewBuffer(capacity: 4)
        buffer.append([1, 2])
        XCTAssertNil(buffer.snapshot(after: 0, minimumSamples: 1))
        buffer.activate()
        buffer.append([3, 4])
        buffer.deactivate()
        buffer.append([5, 6])
        XCTAssertFalse(buffer.isEnabled)
        XCTAssertNil(buffer.snapshot(after: 0, minimumSamples: 1))
        buffer.activate()
        XCTAssertNil(buffer.snapshot(after: 0, minimumSamples: 1))
        buffer.append([7])
        XCTAssertEqual(buffer.snapshot(after: 0, minimumSamples: 1)?.samples, [7])
    }

    func testSlowConsumerNeverAccumulatesMoreThanOneWindow() throws {
        let buffer = DictationPreviewBuffer(capacity: 128_000)
        buffer.activate()
        for i in 0..<2_000 { buffer.append([Float](repeating: Float(i), count: 1_600)) }
        let snapshot = try XCTUnwrap(buffer.snapshot(after: 0))
        XCTAssertEqual(snapshot.samples.count, 128_000)
        XCTAssertEqual(snapshot.revision, 3_200_000)
        XCTAssertEqual(snapshot.samples.last, 1_999)
    }
}

final class DictationPreviewAudioSourceTests: XCTestCase {
    func testCapturePCMIsNormalizedAndIgnoredWhenInactive() throws {
        let sink = DictationCaptureSink()
        let source = DictationPreviewAudioSource(sink: sink)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        pcm.frameLength = 4
        let values: [Int16] = [.min, 0, 16_384, .max]
        let channel = try XCTUnwrap(pcm.int16ChannelData?[0])
        for (index, value) in values.enumerated() { channel[index] = value }
        var description: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: format.streamDescription,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &description
        ), noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 16_000), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: try XCTUnwrap(description),
            sampleCount: 4, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sampleBuffer
        ), noErr)
        let sample = try XCTUnwrap(sampleBuffer)
        XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(
            sample, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, bufferList: pcm.audioBufferList
        ), noErr)
        source.consume(sample)
        XCTAssertNil(source.buffer.snapshot(after: 0, minimumSamples: 1))
        // An idle microphone still proves it is delivering, without keeping audio.
        XCTAssertNotNil(sink.lastDeliveryUptime)
        XCTAssertFalse(sink.hasAudio)
        sink.arm()
        source.consume(sample)
        XCTAssertTrue(sink.hasAudio)
        XCTAssertEqual(sink.keptSeconds, 4.0 / 16_000, accuracy: 1e-9)
        sink.disarm()
        source.buffer.activate()
        source.consume(sample)
        XCTAssertEqual(source.buffer.snapshot(after: 0, minimumSamples: 1)?.samples, [-1, 0, 0.5, Float(Int16.max) / 32_768])
        source.buffer.deactivate()
    }
}

@MainActor
final class DictationLivePreviewTests: XCTestCase {
    func testRetiredInferenceCannotPublishOrOverlapNextCapture() async {
        let firstStarted = expectation(description: "first inference started")
        let secondStarted = expectation(description: "second inference started")
        let gate = PreviewTestGate()
        let controller = DictationLivePreviewController(interval: .milliseconds(1), initialInterval: .milliseconds(1), minimumSamples: 1, shouldRun: { true })
        let first = DictationPreviewBuffer(capacity: 4)
        let second = DictationPreviewBuffer(capacity: 4)
        var displayed: [String] = []
        controller.onPreviewText = { displayed.append($0) }
        controller.begin(buffer: first) { _ in
            firstStarted.fulfill()
            await gate.wait()
            return [TranscriptTokenTiming(token: "stale", startTime: 0, endTime: 1)]
        }
        first.append([1])
        await fulfillment(of: [firstStarted], timeout: 2)
        controller.begin(buffer: second) { _ in
            let wasReleased = await gate.hasOpened
            XCTAssertTrue(wasReleased, "New inference must join the retired decoder")
            secondStarted.fulfill()
            return [TranscriptTokenTiming(token: "current", startTime: 0, endTime: 1)]
        }
        second.append([2])
        XCTAssertFalse(first.isEnabled)
        XCTAssertTrue(second.isEnabled)
        try? await Task.sleep(for: .milliseconds(20))
        await gate.open()
        await fulfillment(of: [secondStarted], timeout: 2)
        await controller.unload()
        XCTAssertFalse(displayed.contains("stale"))
        XCTAssertFalse(second.isEnabled)
    }
}

private actor PreviewTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false
    var hasOpened: Bool { isOpen }
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

final class DictationPreviewTranscriptTests: XCTestCase {
    private func token(_ text: String, _ start: Double, _ end: Double) -> TranscriptTokenTiming {
        .init(token: text, startTime: start, endTime: end)
    }

    func testEarlierSpeechSurvivesMultipleRollingWindowsWithoutOverlapDuplication() {
        var transcript = DictationPreviewTranscript()
        XCTAssertEqual(transcript.update(tokens: [token(" Opening.", 0, 1), token(" Middle", 10, 11)], windowStart: 0), "Opening. Middle")
        XCTAssertEqual(transcript.update(tokens: [token(" Middle", 1, 2), token(" later.", 12, 13)], windowStart: 9), "Opening. Middle later.")
        XCTAssertEqual(transcript.update(tokens: [token(" later.", 1, 2), token(" Ending.", 10, 11)], windowStart: 20), "Opening. Middle later. Ending.")
        XCTAssertEqual(transcript.update(tokens: [], windowStart: 31), "Opening. Middle later. Ending.")
    }

    func testOverlapCanRevisePendingSpeechWithoutRemovingConfirmedPrefix() {
        var transcript = DictationPreviewTranscript()
        _ = transcript.update(tokens: [token(" Opening.", 0, 1), token(" rough", 10, 11)], windowStart: 0)
        XCTAssertEqual(transcript.update(tokens: [token(" corrected.", 1, 2)], windowStart: 9), "Opening. corrected.")
    }

    func testWordCutByWindowRetainsWholeWordAndRealLaterRepetition() {
        var transcript = DictationPreviewTranscript()
        _ = transcript.update(tokens: [token(" A", 0, 1), token(" begin", 8, 9), token("ning", 9, 9.5), token(" again.", 10, 11)], windowStart: 0)
        XCTAssertEqual(transcript.update(tokens: [token(" ning", 0, 0.5), token(" again.", 1, 2), token(" again.", 4, 5)], windowStart: 9), "A beginning again. again.")
    }

    func testNewTranscriptStartsWithNoEarlierCaptureHistory() {
        var first = DictationPreviewTranscript()
        _ = first.update(tokens: [token(" Previous capture.", 0, 1)], windowStart: 0)
        var next = DictationPreviewTranscript()
        XCTAssertEqual(next.update(tokens: [token(" New capture.", 0, 1)], windowStart: 0), "New capture.")
    }
}
