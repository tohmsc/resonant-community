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

            let scale = 1 / Float(channelCount)
            var mono = [Float](repeating: 0, count: frameCount)
            if format.isInterleaved {
                let samples = planes[0]
                for frame in 0..<frameCount {
                    var sum: Float = 0
                    for channel in 0..<channelCount {
                        sum += samples[frame * channelCount + channel]
                    }
                    mono[frame] = sum * scale
                }
            } else {
                for frame in 0..<frameCount {
                    var sum: Float = 0
                    for channel in 0..<channelCount {
                        sum += planes[channel][frame]
                    }
                    mono[frame] = sum * scale
                }
            }
            return mono
        }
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
