import AVFoundation
import XCTest
@testable import Resonant

/// APPLE-IOS-XB: the transcriber reads capture buffers through their audio
/// buffer list, with every read bounded by it.
final class MeetingAudioBufferReaderTests: XCTestCase {

    func testMonoBufferIsCopiedSampleForSample() throws {
        let buffer = try makeFloatBuffer(channels: [[0.1, -0.2, 0.3, -0.4]], sampleRate: 16_000)

        XCTAssertEqual(MeetingAudioBufferReader.monoSamples(from: buffer), [0.1, -0.2, 0.3, -0.4])
    }

    func testPlanarStereoIsAveragedPerFrame() throws {
        let buffer = try makeFloatBuffer(channels: [[1, 2, 3], [3, 4, 5]], interleaved: false)

        XCTAssertEqual(MeetingAudioBufferReader.monoSamples(from: buffer), [2, 3, 4])
    }

    func testInterleavedStereoIsAveragedPerFrame() throws {
        // Reading interleaved data with a stride of one mixed neighbouring frames.
        let buffer = try makeFloatBuffer(channels: [[1, 2, 3], [3, 4, 5]], interleaved: true)

        XCTAssertEqual(MeetingAudioBufferReader.monoSamples(from: buffer), [2, 3, 4])
    }

    func testOnlyFrameLengthFramesAreRead() throws {
        let buffer = try makeFloatBuffer(channels: [[1, 2, 3, 4, 5, 6]], sampleRate: 16_000)
        buffer.frameLength = 2

        XCTAssertEqual(MeetingAudioBufferReader.monoSamples(from: buffer), [1, 2])
    }

    func testEmptyBufferIsRejected() throws {
        let buffer = try makeFloatBuffer(channels: [[1, 2]], sampleRate: 16_000)
        buffer.frameLength = 0

        XCTAssertFalse(MeetingAudioBufferReader.hasReadableStorage(buffer))
        XCTAssertNil(MeetingAudioBufferReader.monoSamples(from: buffer))
    }

    func testZeroHertzBufferIsRejectedBeforeResampling() throws {
        // A 0 Hz format would make the resampler's frame estimate infinite.
        var description = AudioStreamBasicDescription(
            mSampleRate: 0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let format = try XCTUnwrap(AVAudioFormat(streamDescription: &description))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4

        XCTAssertFalse(MeetingAudioBufferReader.hasReadableStorage(buffer))
        XCTAssertNil(MeetingAudioBufferReader.monoSamples(from: buffer))
    }

    func testIntegerBufferIsReadableButLeftToTheConverter() throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4

        XCTAssertTrue(MeetingAudioBufferReader.hasReadableStorage(buffer))
        XCTAssertNil(MeetingAudioBufferReader.monoSamples(from: buffer))
    }

    func testMonoBufferRoundTripsSamplesAtTheirSampleRate() throws {
        let buffer = try XCTUnwrap(MeetingAudioBufferReader.makeMonoBuffer([0.25, -0.5, 0.75], sampleRate: 48_000))

        XCTAssertEqual(buffer.format.sampleRate, 48_000)
        XCTAssertEqual(buffer.format.channelCount, 1)
        XCTAssertEqual(buffer.frameLength, 3)
        XCTAssertEqual(MeetingAudioBufferReader.monoSamples(from: buffer), [0.25, -0.5, 0.75])
        XCTAssertNil(MeetingAudioBufferReader.makeMonoBuffer([], sampleRate: 48_000))
    }

    // MARK: - Helpers

    /// `channels[c][f]` is frame `f` of channel `c`. Written through the audio
    /// buffer list so the layout under test is explicit.
    private func makeFloatBuffer(
        channels: [[Float]],
        sampleRate: Double = 48_000,
        interleaved: Bool = false
    ) throws -> AVAudioPCMBuffer {
        let channelCount = channels.count
        let frameCount = try XCTUnwrap(channels.first).count
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channelCount),
            interleaved: interleaved
        ))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
        buffer.frameLength = AVAudioFrameCount(frameCount)

        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        for (channel, samples) in channels.enumerated() {
            for (frame, sample) in samples.enumerated() {
                if interleaved {
                    let data = try XCTUnwrap(list[0].mData).assumingMemoryBound(to: Float.self)
                    data[frame * channelCount + channel] = sample
                } else {
                    let data = try XCTUnwrap(list[channel].mData).assumingMemoryBound(to: Float.self)
                    data[frame] = sample
                }
            }
        }
        return buffer
    }
}
