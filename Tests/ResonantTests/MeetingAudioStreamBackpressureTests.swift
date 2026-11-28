import AVFoundation
import XCTest
@testable import Resonant

final class MeetingAudioStreamBackpressureTests: XCTestCase {

    func testStreamKeepsNewestBuffersAndCountsDropsWhenConsumerStalls() async {
        let limit = MeetingAudioStreamBackpressure.maxBufferedAudioBuffers
        let overflow = 5
        let (stream, continuation) = AsyncStream<AVAudioPCMBuffer>.makeStream(
            bufferingPolicy: MeetingAudioStreamBackpressure.bufferingPolicy
        )
        let counter = MeetingAudioDropCounter(channelLabel: "test")

        // Nothing is consuming, so everything past the limit must be dropped.
        for index in 0..<(limit + overflow) {
            counter.record(continuation.yield(makeBuffer(marker: Float(index))))
        }
        continuation.finish()

        XCTAssertEqual(counter.droppedBufferCount, overflow)

        var markers: [Float] = []
        for await buffer in stream {
            markers.append(buffer.floatChannelData![0][0])
        }
        XCTAssertEqual(markers.count, limit)
        XCTAssertEqual(markers.first, Float(overflow))
        XCTAssertEqual(markers.last, Float(limit + overflow - 1))
    }

    func testDropCounterIgnoresDeliveredBuffers() {
        let (_, continuation) = AsyncStream<AVAudioPCMBuffer>.makeStream(
            bufferingPolicy: MeetingAudioStreamBackpressure.bufferingPolicy
        )
        let counter = MeetingAudioDropCounter(channelLabel: "test")

        counter.record(continuation.yield(makeBuffer(marker: 1)))

        XCTAssertEqual(counter.droppedBufferCount, 0)
    }

    private func makeBuffer(marker: Float) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
        buffer.frameLength = 1
        buffer.floatChannelData![0][0] = marker
        return buffer
    }
}
