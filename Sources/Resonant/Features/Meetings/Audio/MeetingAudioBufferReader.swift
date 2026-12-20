import Accelerate
@preconcurrency import AVFoundation

/// Reads samples from a capture `AVAudioPCMBuffer` through its audio buffer
/// list, never through `floatChannelData`.
///
/// `floatChannelData` builds the buffer's channel-pointer table on first use,
/// without a lock: it publishes a zeroed table, then fills it. The capture
/// thread and the transcriber could both make that first read, and the
/// transcriber then copied from a NULL channel (APPLE-IOS-XB). The audio buffer
/// list exists as soon as the buffer does, and its byte sizes bound every read.
enum MeetingAudioBufferReader {

    /// Whether `buffer` can be read: a frame length within capacity, a positive
    /// sample rate and channel count, and data for `frameLength` frames in every
    /// buffer of its list.
    static func hasReadableStorage(_ buffer: AVAudioPCMBuffer) -> Bool {
        withExtendedLifetime(buffer) { dataPointers(of: buffer) != nil }
    }

    /// Mono samples at the buffer's own sample rate: its only channel, or the
    /// mean of all channels. Nil unless the buffer is Float32 and readable.
    static func monoSamples(from buffer: AVAudioPCMBuffer) -> [Float]? {
        let format = buffer.format
        guard format.commonFormat == .pcmFormatFloat32 else { return nil }

        return withExtendedLifetime(buffer) {
            guard let pointers = dataPointers(of: buffer) else { return nil }
            let frameCount = Int(buffer.frameLength)
            let channelCount = Int(format.channelCount)
            let planes = pointers.map { UnsafePointer($0.assumingMemoryBound(to: Float.self)) }

            if channelCount == 1 {
                return Array(UnsafeBufferPointer(start: planes[0], count: frameCount))
            }

            return [Float](unsafeUninitializedCapacity: frameCount) { dstBuffer, initializedCount in
                guard let dst = dstBuffer.baseAddress else {
                    initializedCount = 0
                    return
                }
                downmix(
                    planes: planes,
                    channelCount: channelCount,
                    frameCount: frameCount,
                    isInterleaved: format.isInterleaved,
                    into: dst
                )
                initializedCount = frameCount
            }
        }
    }

    /// Downmixes a readable Float32 `buffer` directly into a fresh mono Float32 buffer
    /// (without an intermediate `[Float]` allocation) for feeding `AVAudioConverter`,
    /// reusing a cached mono `AVAudioFormat` when the sample rate matches.
    /// Returns a fresh `AVAudioPCMBuffer` on every call because `AVAudioConverter`
    /// may retain references to prior input buffers across `convert` calls.
    static func makeDownmixedMonoBuffer(
        from buffer: AVAudioPCMBuffer,
        monoFormat cachedFormat: inout AVAudioFormat?
    ) -> AVAudioPCMBuffer? {
        let format = buffer.format
        guard format.commonFormat == .pcmFormatFloat32 else { return nil }

        return withExtendedLifetime(buffer) {
            guard let pointers = dataPointers(of: buffer) else { return nil }
            let frameCount = Int(buffer.frameLength)
            let channelCount = Int(format.channelCount)
            let neededFrames = AVAudioFrameCount(frameCount)

            let monoFormat: AVAudioFormat
            if let existing = cachedFormat,
               existing.commonFormat == .pcmFormatFloat32,
               existing.channelCount == 1,
               !existing.isInterleaved,
               existing.sampleRate == format.sampleRate {
                monoFormat = existing
            } else {
                guard let created = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: format.sampleRate,
                    channels: 1,
                    interleaved: false
                ) else {
                    return nil
                }
                cachedFormat = created
                monoFormat = created
            }

            guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: neededFrames),
                  let dst = outputBuffer.floatChannelData?[0]
            else {
                return nil
            }
            let planes = pointers.map { UnsafePointer($0.assumingMemoryBound(to: Float.self)) }
            if channelCount == 1 {
                dst.update(from: planes[0], count: frameCount)
            } else {
                downmix(
                    planes: planes,
                    channelCount: channelCount,
                    frameCount: frameCount,
                    isInterleaved: format.isInterleaved,
                    into: dst
                )
            }
            outputBuffer.frameLength = neededFrames
            return outputBuffer
        }
    }

    private static func downmix(
        planes: [UnsafePointer<Float>],
        channelCount: Int,
        frameCount: Int,
        isInterleaved: Bool,
        into dst: UnsafeMutablePointer<Float>
    ) {
        var scale = 1 / Float(channelCount)
        let len = vDSP_Length(frameCount)
        if isInterleaved {
            let samples = planes[0]
            let stride = vDSP_Stride(channelCount)
            var zero: Float = 0
            vDSP_vsadd(samples, stride, &zero, dst, 1, len)
            for channel in 1..<channelCount {
                vDSP_vadd(dst, 1, samples.advanced(by: channel), stride, dst, 1, len)
            }
        } else {
            memcpy(dst, planes[0], frameCount * MemoryLayout<Float>.size)
            for channel in 1..<channelCount {
                vDSP_vadd(dst, 1, planes[channel], 1, dst, 1, len)
            }
        }
        vDSP_vsmul(dst, 1, &scale, dst, 1, len)
    }

    /// A mono Float32 buffer holding `samples`, to feed a resampler.
    static func makeMonoBuffer(_ samples: [Float], sampleRate: Double) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: sampleRate,
                  channels: 1,
                  interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            channel.update(from: base, count: source.count)
        }
        return buffer
    }

    /// One data pointer per buffer in the list, once each is known to hold
    /// `frameLength` frames.
    private static func dataPointers(of buffer: AVAudioPCMBuffer) -> [UnsafeMutableRawPointer]? {
        let format = buffer.format
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(format.channelCount)
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard frameCount > 0,
              frameCount <= Int(buffer.frameCapacity),
              format.sampleRate.isFinite,
              format.sampleRate > 0,
              channelCount > 0,
              bytesPerFrame > 0
        else {
            return nil
        }

        let buffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: buffer.audioBufferList)
        )
        // Interleaved audio is one buffer; otherwise one buffer per channel.
        guard buffers.count == (format.isInterleaved ? 1 : channelCount) else { return nil }

        let requiredBytes = frameCount * bytesPerFrame
        var pointers: [UnsafeMutableRawPointer] = []
        pointers.reserveCapacity(buffers.count)
        for audioBuffer in buffers {
            guard let data = audioBuffer.mData,
                  Int(audioBuffer.mDataByteSize) >= requiredBytes
            else {
                return nil
            }
            pointers.append(data)
        }
        return pointers
    }
}
