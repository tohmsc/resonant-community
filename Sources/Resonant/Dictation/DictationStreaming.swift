import Accelerate
@preconcurrency import AVFoundation
import CryptoKit
import Foundation
import os

protocol DictationStreamingDecoder: Sendable {
    func append(_ samples: [Float]) async throws -> String
    func finish() async throws -> DetailedTranscription
    func finish(remainingSamples: [Float]) async throws -> DetailedTranscription
    func cancel() async
    func prepareForFinish() async
    func setRollingPreviewEnabled(_ enabled: Bool)
}

extension DictationStreamingDecoder {
    func prepareForFinish() async {}
    func setRollingPreviewEnabled(_ enabled: Bool) {}

    func finish(remainingSamples: [Float]) async throws -> DetailedTranscription {
        var offset = 0
        while offset < remainingSamples.count {
            try Task.checkCancellation()
            let end = min(offset + 8_960, remainingSamples.count)
            _ = try await append(Array(remainingSamples[offset..<end]))
            offset = end
        }
        return try await finish()
    }
}

protocol StreamingDictationTranscriber: Transcriber {
    var supportsSpeculativeStreaming: Bool { get }
    func makeDictationStream(language: String?) async throws -> any DictationStreamingDecoder
}

extension StreamingDictationTranscriber {
    var supportsSpeculativeStreaming: Bool { true }
}

/// The recorder's canonical PCM tap feeds this bounded queue. A slow decoder
/// invalidates the stream instead of dropping samples; the recording remains
/// authoritative. No per-buffer Tasks or unbounded AsyncStreams are created.
final class DictationStreamingAudioBuffer: @unchecked Sendable {
    static let defaultCapacity = 4 * 16_000

    private let lock = NSLock()
    private let capacity: Int
    private var samples: [Float] = []
    private var readOffset = 0
    private var enabled = false
    private var sealed = false
    private var overflow = false
    private var firstUptime: TimeInterval?
    private var waiters: [UUID: (keepingTail: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
    init(capacity: Int = DictationStreamingAudioBuffer.defaultCapacity) { self.capacity = capacity }

    var isEnabled: Bool { lock.withLock { enabled && !sealed && !overflow } }
    var firstAudioUptime: TimeInterval? { lock.withLock { firstUptime } }
    var isValid: Bool { lock.withLock { enabled && !overflow } }
    var isSealed: Bool { lock.withLock { sealed } }
    var unreadSampleCount: Int { lock.withLock { samples.count - readOffset } }

    private static func drainAllWaiters(
        _ waiters: inout [UUID: (keepingTail: Int, continuation: CheckedContinuation<Void, Never>)]
    ) -> [CheckedContinuation<Void, Never>] {
        guard !waiters.isEmpty else { return [] }
        let continuations = waiters.values.map(\.continuation)
        waiters.removeAll()
        return continuations
    }

    private static func drainReadyWaiters(
        _ waiters: inout [UUID: (keepingTail: Int, continuation: CheckedContinuation<Void, Never>)],
        availableSamples: Int
    ) -> [CheckedContinuation<Void, Never>] {
        guard !waiters.isEmpty else { return [] }
        var continuations: [CheckedContinuation<Void, Never>] = []
        for (id, entry) in waiters where availableSamples > entry.keepingTail {
            waiters.removeValue(forKey: id)
            continuations.append(entry.continuation)
        }
        return continuations
    }

    private static func resumeWaiters(_ continuations: [CheckedContinuation<Void, Never>]) {
        for continuation in continuations {
            continuation.resume()
        }
    }

    func begin() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !enabled else { return [] }
            samples = []; samples.reserveCapacity(capacity)
            readOffset = 0
            enabled = true; sealed = false; overflow = false; firstUptime = nil
            return Self.drainAllWaiters(&waiters)
        }
        Self.resumeWaiters(pending)
    }
    func append(_ chunk: [Float], uptime: TimeInterval) {
        let readyWaiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard enabled, !sealed, !overflow else { return [] }
            let unreadCount = samples.count - readOffset
            guard unreadCount + chunk.count <= capacity else {
                overflow = true; samples = []; readOffset = 0
                return Self.drainAllWaiters(&waiters)
            }
            if readOffset > 0 && samples.count + chunk.count > capacity {
                samples.removeFirst(readOffset)
                readOffset = 0
            }
            if !chunk.isEmpty { firstUptime = firstUptime ?? uptime }
            samples.append(contentsOf: chunk)
            return Self.drainReadyWaiters(&waiters, availableSamples: samples.count - readOffset)
        }
        Self.resumeWaiters(readyWaiters)
    }
    /// Converts 16-bit little-endian PCM to canonical Float32 (`Float(s) / 32_768`,
    /// exact power-of-two scaling).
    static func convertInt16ToCanonicalFloat(_ chunk: UnsafeBufferPointer<Int16>) -> [Float] {
        guard let base = chunk.baseAddress, !chunk.isEmpty else { return [] }
        var canonical = [Float](repeating: 0, count: chunk.count)
        vDSP_vflt16(base, 1, &canonical, 1, vDSP_Length(chunk.count))
        var scale: Float = 1.0 / 32_768.0
        vDSP_vsmul(canonical, 1, &scale, &canonical, 1, vDSP_Length(chunk.count))
        return canonical
    }

    /// Converts 16-bit little-endian PCM to canonical Float32 and appends to the bounded streaming queue.
    func appendInt16(_ chunk: UnsafeBufferPointer<Int16>, uptime: TimeInterval) {
        guard !chunk.isEmpty, isEnabled else { return }
        append(Self.convertInt16ToCanonicalFloat(chunk), uptime: uptime)
    }
    func invalidate() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            overflow = true
            samples = []
            readOffset = 0
            return Self.drainAllWaiters(&waiters)
        }
        Self.resumeWaiters(pending)
    }
    func waitForReadableOrEnd(keepingTail: Int = 8_000) async {
        if Task.isCancelled { return }
        let alreadyReady = lock.withLock {
            !enabled || overflow || sealed || (samples.count - readOffset) > keepingTail
        }
        if alreadyReady { return }

        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let shouldResumeNow: Bool = lock.withLock {
                    if Task.isCancelled || !enabled || overflow || sealed || (samples.count - readOffset) > keepingTail {
                        return true
                    }
                    waiters[id] = (keepingTail: keepingTail, continuation: continuation)
                    return false
                }
                if shouldResumeNow {
                    continuation.resume()
                }
            }
        } onCancel: {
            let removed = lock.withLock {
                waiters.removeValue(forKey: id)?.continuation
            }
            removed?.resume()
        }
    }
    func take(maximum: Int = 8_960, keepingTail: Int = 8_000) -> [Float]? {
        lock.withLock {
            guard enabled, !overflow, !sealed else { return nil }
            let available = samples.count - readOffset
            let count = min(maximum, available - keepingTail)
            guard count > 0 else { return nil }
            let result = Array(samples[readOffset..<(readOffset + count)])
            readOffset += count
            if readOffset >= 8_192 && readOffset * 2 >= samples.count {
                samples.removeFirst(readOffset)
                readOffset = 0
            }
            return result
        }
    }
    func seal() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            sealed = true
            return Self.drainAllWaiters(&waiters)
        }
        Self.resumeWaiters(pending)
    }
    func reset() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            samples = []; readOffset = 0; enabled = false; sealed = false; overflow = false; firstUptime = nil
            return Self.drainAllWaiters(&waiters)
        }
        Self.resumeWaiters(pending)
    }
}

/// Streaming is speculative until the decoded prefix exactly matches the
/// finalized recording. This catches lost buffers, route changes, different
/// pre-roll alignment, and resampling discrepancies without guessing at text.
/// The unprocessed tail is read from that same finalized recording.
@MainActor
final class DictationStreamingController {
    private static let log = Logger.resonant("DictationStreaming")

    private struct Progress: Sendable {
        let decoder: any DictationStreamingDecoder
        let count: Int
        let digest: Data
    }
    private var task: Task<Progress?, Never>?
    private var retirement: Task<Void, Never>?
    private var buffer: DictationStreamingAudioBuffer?
    private var activeDecoder: (any DictationStreamingDecoder)?
    private var rollingPreviewEnabled = true
    private var generation = UUID()
    var onPartial: ((String) -> Void)?
    var onUnavailable: (() -> Void)?
    private(set) var lastOutcome = "not_started"
    var isActive: Bool { task != nil }

    func setRollingPreviewEnabled(_ enabled: Bool) {
        rollingPreviewEnabled = enabled
        activeDecoder?.setRollingPreviewEnabled(enabled)
    }

    func begin(
        buffer: DictationStreamingAudioBuffer,
        transcriber: any StreamingDictationTranscriber,
        language: String?,
        rollingPreviewEnabled: Bool = true
    ) {
        let retired = cancel()
        let id = UUID()
        generation = id
        self.buffer = buffer
        self.rollingPreviewEnabled = rollingPreviewEnabled
        buffer.begin()
        lastOutcome = "streaming"
        task = Task { [weak self] in
            await retired?.value
            guard !Task.isCancelled else { return nil }
            var decoder: (any DictationStreamingDecoder)?
            do {
                let stream = try await transcriber.makeDictationStream(language: language)
                decoder = stream
                if !Task.isCancelled, let self, self.generation == id {
                    stream.setRollingPreviewEnabled(self.rollingPreviewEnabled)
                    self.activeDecoder = stream
                }
                var count = 0
                var hash = SHA256()
                var loggedFirstPartial = false
                while !buffer.isSealed {
                    try Task.checkCancellation()
                    guard buffer.isValid else { throw StreamingFailure.discontinuousAudio }
                    if let samples = buffer.take() {
                        let partial = try await stream.append(samples)
                        samples.withUnsafeBytes { hash.update(bufferPointer: $0) }
                        count += samples.count
                        if !Task.isCancelled, self?.generation == id, !partial.isEmpty {
                            if !loggedFirstPartial {
                                loggedFirstPartial = true
                                Self.log.info("Streaming first partial len=\(partial.count, privacy: .public) samples=\(count, privacy: .public)")
                            }
                            self?.onPartial?(partial)
                        }
                    } else {
                        await buffer.waitForReadableOrEnd(keepingTail: 8_000)
                    }
                }
                try Task.checkCancellation()
                guard buffer.isValid else { throw StreamingFailure.discontinuousAudio }
                return Progress(decoder: stream, count: count, digest: Data(hash.finalize()))
            } catch {
                await decoder?.cancel()
                if let self, self.generation == id {
                    buffer.reset()
                    self.activeDecoder = nil
                    self.task = nil
                    self.buffer = nil
                    self.lastOutcome = "fallback_stream_error"
                    Self.log.info("Streaming fallback_stream_error")
                    self.onUnavailable?()
                }
                return nil
            }
        }
    }

    func finish(canonicalSamples: [Float]?, audioURL: URL? = nil) async -> DetailedTranscription? {
        guard let task, let buffer else {
            await retirement?.value
            return nil
        }
        let decoderToPrepare = activeDecoder
        activeDecoder = nil
        buffer.seal()
        await decoderToPrepare?.prepareForFinish()
        let id = generation
        let completedProgress = await task.value
        guard generation == id else {
            await completedProgress?.decoder.cancel()
            await retirement?.value
            return nil
        }
        self.task = nil
        defer {
            if generation == id { buffer.reset(); self.buffer = nil }
        }
        guard let progress = completedProgress else {
            await retirement?.value
            return nil
        }
        do {
            try Task.checkCancellation()
            guard generation == id, buffer.isValid else { throw StreamingFailure.discontinuousAudio }
            if let canonicalSamples {
                guard canonicalSamples.count >= max(progress.count, 16_000) else {
                    throw StreamingFailure.discontinuousAudio
                }
                let samplesValid: Bool = canonicalSamples.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress, !buf.isEmpty else { return true }
                    var maxMag: Float = 0
                    vDSP_maxmgv(base, 1, &maxMag, vDSP_Length(buf.count))
                    return maxMag.isFinite && maxMag <= TranscriberAudioSupport.normalizationPeakCeiling
                }
                let prefixDigest: Data = canonicalSamples.withUnsafeBytes { raw in
                    let byteCount = progress.count * MemoryLayout<Float>.stride
                    return Data(SHA256.hash(data: UnsafeRawBufferPointer(rebasing: raw.prefix(byteCount))))
                }
                guard samplesValid, prefixDigest == progress.digest else {
                    throw StreamingFailure.discontinuousAudio
                }
                // Only the finalized file's suffix is authoritative. Never
                // append both the tap's tail and the file's tail.
                let remaining = progress.count < canonicalSamples.count
                    ? Array(canonicalSamples[progress.count..<canonicalSamples.count])
                    : []
                let result = try await progress.decoder.finish(remainingSamples: remaining)
                guard !Task.isCancelled, generation == id else { return nil }
                lastOutcome = "reused_stream"
                return result
            } else if let audioURL {
                let reader = CanonicalRecordingReader(url: audioURL)
                var hash = SHA256()
                var remaining = progress.count
                while remaining > 0 {
                    try Task.checkCancellation()
                    let chunk = try await reader.next(limit: min(16_000, remaining))
                    guard !chunk.isEmpty else { throw StreamingFailure.discontinuousAudio }
                    chunk.withUnsafeBytes { hash.update(bufferPointer: $0) }
                    remaining -= chunk.count
                }
                guard Data(hash.finalize()) == progress.digest else { throw StreamingFailure.discontinuousAudio }
                while true {
                    try Task.checkCancellation()
                    let chunk = try await reader.next(limit: 16_000)
                    if chunk.isEmpty { break }
                    _ = try await progress.decoder.append(chunk)
                }
                let result = try await progress.decoder.finish()
                guard !Task.isCancelled, generation == id else { return nil }
                lastOutcome = "reused_stream"
                return result
            } else { throw StreamingFailure.discontinuousAudio }
        } catch {
            await progress.decoder.cancel()
            if generation == id {
                let outcome = error is StreamingFailure ? "fallback_audio_mismatch" : "fallback_finish_error"
                lastOutcome = outcome
                Self.log.info("Streaming \(outcome, privacy: .public)")
            }
            return nil
        }
    }

    func prepareForBatchCapture() {
        cancel()
        lastOutcome = "not_started"
    }

    /// Returns a retirement handle. A non-cooperative inference retains its
    /// exclusive model lease until it actually stops, even after Escape.
    @discardableResult
    func cancel() -> Task<Void, Never>? {
        generation = UUID()
        let decoderToAbort = activeDecoder
        activeDecoder = nil
        buffer?.seal()
        buffer = nil
        let retired = task
        task = nil
        retired?.cancel()
        let prior = retirement
        guard retired != nil else { return prior }
        let joined = Task {
            await decoderToAbort?.prepareForFinish()
            await prior?.value
            let progress = await retired?.value
            await progress?.decoder.cancel()
        }
        retirement = joined
        return joined
    }

    private enum StreamingFailure: Error { case discontinuousAudio }
}

/// Bounded-memory finalization of long captures. Recorder output is already
/// canonical; a different format fails closed to the adapter's URL decoder.
private actor CanonicalRecordingReader {
    let url: URL
    private var file: AVAudioFile?
    init(url: URL) { self.url = url }
    func next(limit: Int) throws -> [Float] {
        if file == nil { file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false) }
        guard let file, file.processingFormat.sampleRate == 16_000,
              file.processingFormat.channelCount == 1 else { throw TranscriberError.transcriptionFailed("Noncanonical recording") }
        guard file.framePosition < file.length else { return [] }
        guard let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(limit)) else {
            throw TranscriberError.transcriptionFailed("Cannot read recording")
        }
        try file.read(into: pcm, frameCount: AVAudioFrameCount(limit))
        guard pcm.frameLength > 0, let channel = pcm.floatChannelData?[0] else {
            throw TranscriberError.transcriptionFailed("Incomplete recording")
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(pcm.frameLength)))
    }
}
