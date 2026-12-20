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

    func testMakeDownmixedMonoBufferCachesFormatReallocatesSafelyAndMatchesMonoSamples() throws {
        var cachedFormat: AVAudioFormat?

        let nonInterleaved = try makeFloatBuffer(
            channels: [[0.2, 0.4, -0.6], [0.6, 0.0, -0.2]],
            sampleRate: 48_000,
            interleaved: false
        )
        let first = try XCTUnwrap(
            MeetingAudioBufferReader.makeDownmixedMonoBuffer(from: nonInterleaved, monoFormat: &cachedFormat)
        )
        let cachedFirstFormat = try XCTUnwrap(cachedFormat)
        XCTAssertTrue(first.format === cachedFirstFormat)
        XCTAssertEqual(first.format.sampleRate, 48_000)
        XCTAssertEqual(first.format.channelCount, 1)
        XCTAssertEqual(
            MeetingAudioBufferReader.monoSamples(from: first) ?? [],
            MeetingAudioBufferReader.monoSamples(from: nonInterleaved) ?? []
        )

        // Same sample rate reuses the cached format while allocating a distinct PCM buffer
        // so AVAudioConverter never sees aliased input memory across calls.
        let interleaved = try makeFloatBuffer(
            channels: [[0.5, -0.5], [0.1, 0.3]],
            sampleRate: 48_000,
            interleaved: true
        )
        let second = try XCTUnwrap(
            MeetingAudioBufferReader.makeDownmixedMonoBuffer(from: interleaved, monoFormat: &cachedFormat)
        )
        XCTAssertFalse(second === first)
        XCTAssertTrue(second.format === cachedFirstFormat)
        XCTAssertEqual(second.frameLength, 2)
        let secondExpected = try XCTUnwrap(MeetingAudioBufferReader.monoSamples(from: interleaved))
        let secondActual = try XCTUnwrap(MeetingAudioBufferReader.monoSamples(from: second))
        for (a, b) in zip(secondActual, secondExpected) {
            XCTAssertEqual(a, b, accuracy: 1e-6)
        }

        // Sample-rate change updates the cached format cleanly and matches monoSamples.
        let resampled = try makeFloatBuffer(
            channels: [[0.1, 0.2, 0.3, 0.4, 0.5], [0.3, 0.4, 0.5, 0.6, 0.7]],
            sampleRate: 44_100,
            interleaved: false
        )
        let third = try XCTUnwrap(
            MeetingAudioBufferReader.makeDownmixedMonoBuffer(from: resampled, monoFormat: &cachedFormat)
        )
        XCTAssertEqual(third.format.sampleRate, 44_100)
        XCTAssertEqual(third.frameLength, 5)
        let thirdExpected = try XCTUnwrap(MeetingAudioBufferReader.monoSamples(from: resampled))
        let thirdActual = try XCTUnwrap(MeetingAudioBufferReader.monoSamples(from: third))
        for (a, b) in zip(thirdActual, thirdExpected) {
            XCTAssertEqual(a, b, accuracy: 1e-6)
        }

        // Unreadable storage must be rejected safely.
        let emptyFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )
        let zeroFrame = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: emptyFormat, frameCapacity: 4))
        zeroFrame.frameLength = 0
        XCTAssertNil(
            MeetingAudioBufferReader.makeDownmixedMonoBuffer(from: zeroFrame, monoFormat: &cachedFormat)
        )
    }

    func testMakeDownmixedMonoBufferMultiBufferResamplingMatchesMonoSamplesBitExactly() throws {
        let targetFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        )
        let baselineInputFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        let baselineConverter = try XCTUnwrap(AVAudioConverter(from: baselineInputFormat, to: targetFormat))
        var cachedFormat: AVAudioFormat?
        var candidateConverter: AVAudioConverter?
        var reusableOutput: AVAudioPCMBuffer?

        var expected: [Float] = []
        var actual: [Float] = []
        for chunkIndex in 0..<16 {
            var left = [Float](repeating: 0, count: 960)
            var right = [Float](repeating: 0, count: 960)
            for i in 0..<960 {
                let phase = Float(chunkIndex * 960 + i)
                left[i] = sinf(phase * 0.031) * 0.6
                right[i] = cosf(phase * 0.017) * 0.4
            }
            let stereo = try makeFloatBuffer(
                channels: [left, right],
                sampleRate: 48_000,
                interleaved: chunkIndex.isMultiple(of: 2)
            )

            // Baseline reference: monoSamples + fresh makeMonoBuffer + fresh outputBuffer.
            let mono = try XCTUnwrap(MeetingAudioBufferReader.monoSamples(from: stereo))
            let baseIn = try XCTUnwrap(MeetingAudioBufferReader.makeMonoBuffer(mono, sampleRate: 48_000))
            let baseOut = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 320))
            var baseFed = false
            var baseError: NSError?
            baselineConverter.convert(to: baseOut, error: &baseError) { _, status in
                if baseFed {
                    status.pointee = .noDataNow
                    return nil
                }
                baseFed = true
                status.pointee = .haveData
                return baseIn
            }
            XCTAssertNil(baseError)
            expected.append(contentsOf: try XCTUnwrap(MeetingAudioBufferReader.monoSamples(from: baseOut)))

            // Candidate fast path: makeDownmixedMonoBuffer (cached format, fresh input) + reused outputBuffer.
            let candIn = try XCTUnwrap(
                MeetingAudioBufferReader.makeDownmixedMonoBuffer(from: stereo, monoFormat: &cachedFormat)
            )
            if candidateConverter == nil {
                candidateConverter = try XCTUnwrap(AVAudioConverter(from: candIn.format, to: targetFormat))
            }
            let candOut: AVAudioPCMBuffer
            if let existing = reusableOutput {
                candOut = existing
            } else {
                let created = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 320))
                reusableOutput = created
                candOut = created
            }
            candOut.frameLength = 0
            var candFed = false
            var candError: NSError?
            try XCTUnwrap(candidateConverter).convert(to: candOut, error: &candError) { _, status in
                if candFed {
                    status.pointee = .noDataNow
                    return nil
                }
                candFed = true
                status.pointee = .haveData
                return candIn
            }
            XCTAssertNil(candError)
            let channel = try XCTUnwrap(candOut.floatChannelData?[0])
            actual.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(candOut.frameLength)))
        }

        XCTAssertEqual(actual.count, expected.count)
        XCTAssertEqual(actual, expected)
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
