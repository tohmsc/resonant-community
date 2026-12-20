import Accelerate
@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import ObjCExceptionCatcher

/// Only the optional preview reads this ring. The recording is written by
/// `DictationCaptureSink` and never loses samples when preview inference falls behind.
final class DictationPreviewBuffer: @unchecked Sendable {
    struct Snapshot: Sendable {
        let samples: [Float]
        let revision: UInt64
    }

    let capacity: Int
    private let lock = NSLock()
    private var storage: [Float] = []
    private var writeIndex = 0
    private var count = 0
    private var revision: UInt64 = 0
    private var enabled = false

    init(capacity: Int = 15 * 16_000) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    var isEnabled: Bool { lock.withLock { enabled } }

    func activate() {
        lock.withLock {
            storage = [Float](repeating: 0, count: capacity)
            writeIndex = 0
            count = 0
            revision = 0
            enabled = true
        }
    }

    func deactivate() {
        lock.withLock {
            enabled = false
            storage = []
            count = 0
        }
    }

    func append(_ samples: [Float]) {
        lock.withLock {
            guard enabled else { return }
            // Large producer batches are bounded too: retain only their tail.
            for sample in samples.suffix(capacity) {
                storage[writeIndex] = sample
                writeIndex = (writeIndex + 1) % capacity
            }
            count = min(capacity, count + samples.count)
            revision &+= UInt64(samples.count)
        }
    }

    func snapshot(after priorRevision: UInt64, minimumSamples: Int = 16_000) -> Snapshot? {
        lock.withLock {
            guard enabled, count >= minimumSamples, revision != priorRevision else { return nil }
            let start = (writeIndex - count + capacity) % capacity
            let firstCount = min(count, capacity - start)
            var samples = Array(storage[start..<(start + firstCount)])
            samples.append(contentsOf: storage.prefix(count - firstCount))
            return Snapshot(samples: samples, revision: revision)
        }
    }
}

/// The capture session's only output. It is drained for as long as its
/// connection is enabled, which keeps the capture graph healthy, and hands
/// every buffer to the capture sink (the recording), the live preview and the
/// streaming decoder.
final class DictationPreviewAudioSource: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let buffer = DictationPreviewBuffer()
    let stream: DictationStreamingAudioBuffer?
    /// Shared with the recorder; keeps audio from the hotkey press and writes the recording.
    let sink: DictationCaptureSink?

    init(sink: DictationCaptureSink? = nil, stream: DictationStreamingAudioBuffer? = nil) {
        self.sink = sink
        self.stream = stream
        super.init()
    }
    // Accessed only on the recorder's lifecycle queue. The session owns it.
    private weak var output: AVCaptureAudioDataOutput?
    // The capture graph has a small fixed buffer pool. A consumer that is
    // starved for a few seconds exhausts it and the graph drops every frame
    // ("out of buffers") until the consumer catches up: under a CPU load of
    // 40+ a utility-QoS queue lost 4.9 s of a 5 s stretch. Draining must
    // outrank decoding, exports and UI work.
    private let sampleQueue = DispatchQueue(label: "com.resonance.resonant.capture-samples", qos: .userInteractive)
    private let enabledLock = NSLock()
    private var enabledSince: TimeInterval?

    /// `systemUptime` when buffers were last switched on, nil while off.
    var enabledSinceUptime: TimeInterval? { enabledLock.withLock { enabledSince } }

    /// Called on the recorder's lifecycle queue while configuring the graph.
    static func attach(
        to session: AVCaptureSession,
        reusing existing: DictationPreviewAudioSource? = nil,
        sink: DictationCaptureSink? = nil,
        stream: DictationStreamingAudioBuffer? = nil
    ) -> DictationPreviewAudioSource? {
        let source = existing ?? DictationPreviewAudioSource(sink: sink, stream: stream)
        let output = AVCaptureAudioDataOutput()
        let exception = ObjCTryCatch { output.audioSettings = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ] }
        guard exception == nil, session.canAddOutput(output) else { return nil }
        output.setSampleBufferDelegate(source, queue: source.sampleQueue)
        session.addOutput(output)
        source.output = output
        // A new output's connection starts enabled.
        source.enabledLock.withLock { source.enabledSince = ProcessInfo.processInfo.systemUptime }
        return source
    }

    /// Call after commitConfiguration, on the recorder's lifecycle queue.
    /// With the connection off the capture graph does not run at all, so the
    /// first buffer after switching it on trails by the device's start time.
    func setCaptureEnabled(_ enabled: Bool) {
        guard let connection = output?.connection(with: .audio) else { return }
        if connection.isEnabled != enabled {
            connection.isEnabled = enabled
        }
        enabledLock.withLock {
            if !enabled {
                enabledSince = nil
            } else if enabledSince == nil {
                enabledSince = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        consume(sampleBuffer)
    }

    func consume(_ sampleBuffer: CMSampleBuffer) {
        let arrivalUptime = ProcessInfo.processInfo.systemUptime
        let wantsSink = sink?.isArmed == true
        let wantsStreamDirectly = (sink == nil) && (stream?.isEnabled == true)
        guard buffer.isEnabled || wantsSink || wantsStreamDirectly else {
            if let sink {
                sink.noteDelivery(at: arrivalUptime, hasNonZeroSignal: Self.containsNonZeroSample(sampleBuffer))
            }
            return
        }
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let streamDesc = CMAudioFormatDescriptionGetStreamBasicDescription(description) else { return }
        let asbd = streamDesc.pointee
        guard asbd.mSampleRate == 16_000,
              asbd.mChannelsPerFrame == 1,
              asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mBitsPerChannel == 16,
              (asbd.mFormatFlags & kLinearPCMFormatFlagIsFloat) == 0,
              (asbd.mFormatFlags & kLinearPCMFormatFlagIsBigEndian) == 0 else {
            return
        }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0, frames <= buffer.capacity else { return }

        func forwardChunk(_ chunk: UnsafeBufferPointer<Int16>) {
            // The recording comes first: nothing optional may delay or drop it.
            // When `sink` is attached, it forwards pre-roll and recording audio to
            // `streamingAudio` in exact CAF order so prefix hashes stay aligned.
            if let sink {
                sink.append(chunk, arrivalUptime: arrivalUptime)
            }
            if buffer.isEnabled || wantsStreamDirectly, let base = chunk.baseAddress {
                let canonical = [Float](unsafeUninitializedCapacity: chunk.count) { dest, initializedCount in
                    vDSP_vflt16(base, 1, dest.baseAddress!, 1, vDSP_Length(chunk.count))
                    var scale: Float = 1.0 / 32_768.0
                    vDSP_vsmul(dest.baseAddress!, 1, &scale, dest.baseAddress!, 1, vDSP_Length(chunk.count))
                    initializedCount = chunk.count
                }
                if buffer.isEnabled { buffer.append(canonical) }
                if wantsStreamDirectly { self.stream?.append(canonical, uptime: arrivalUptime) }
            }
        }

        // Fast zero-copy path over contiguous CMBlockBuffer samples, avoiding per-buffer AVAudioFormat/AVAudioPCMBuffer allocations.
        var lengthAtOffset = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        if let block = CMSampleBufferGetDataBuffer(sampleBuffer),
           CMBlockBufferGetDataPointer(
               block,
               atOffset: 0,
               lengthAtOffsetOut: &lengthAtOffset,
               totalLengthOut: &totalLength,
               dataPointerOut: &dataPointer
           ) == kCMBlockBufferNoErr,
           let dataPointer,
           lengthAtOffset == totalLength,
           totalLength == frames * MemoryLayout<Int16>.size {
            dataPointer.withMemoryRebound(to: Int16.self, capacity: frames) { ptr in
                forwardChunk(UnsafeBufferPointer(start: ptr, count: frames))
            }
            return
        }

        var mutableASBD = asbd
        guard let format = AVAudioFormat(streamDescription: &mutableASBD),
              format.commonFormat == .pcmFormatInt16,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        pcm.frameLength = AVAudioFrameCount(frames)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList
        ) == noErr, let samples = pcm.int16ChannelData?[0] else { return }
        forwardChunk(UnsafeBufferPointer(start: samples, count: frames))
    }

    /// Whether any byte of the buffer's PCM is non-zero, read in place without
    /// copying. A linear PCM sample is exactly zero only when all its bytes
    /// are, and a live microphone's noise floor ends the scan within a few
    /// bytes. A buffer that cannot be read counts as signal, so it can never
    /// cause a rebuild.
    static func containsNonZeroSample(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return true }
        let totalLength = CMBlockBufferGetDataLength(block)
        guard totalLength > 0 else { return true }
        var offset = 0
        // A non-contiguous block buffer is read one contiguous range at a time.
        while offset < totalLength {
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(
                block,
                atOffset: offset,
                lengthAtOffsetOut: &length,
                totalLengthOut: nil,
                dataPointerOut: &pointer
            ) == kCMBlockBufferNoErr, let pointer, length > 0 else { return true }
            if UnsafeRawBufferPointer(start: pointer, count: length).contains(where: { $0 != 0 }) {
                return true
            }
            offset += length
        }
        return false
    }
}
