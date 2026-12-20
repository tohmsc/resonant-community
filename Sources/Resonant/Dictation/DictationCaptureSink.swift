import Accelerate
import Foundation
import os

/// Writes 16 kHz mono 16-bit PCM into a CAF file as samples arrive.
///
/// The data chunk is declared open-ended (size -1) until `finalize()`, which
/// CAF allows for the last chunk, so a process kill leaves every flushed
/// sample readable. Nothing here depends on AVFoundation acknowledging a
/// recording start: the file exists the moment the writer does.
final class DictationCAFWriter {
    static let headerByteCount = 68
    private static let dataChunkSizeOffset: UInt64 = 56
    /// About 100 ms of audio between disk writes.
    private static let flushThresholdBytes = 3_200

    let url: URL
    private let handle: FileHandle
    private var pending = Data()
    private(set) var frameCount = 0
    private var finalized = false
    nonisolated(unsafe) var onBeforeFlushForTesting: (@Sendable () -> Void)?

    init(url: URL, sampleRate: Double = Double(DictationAudioAnalyzer.sampleRate)) throws {
        self.url = url
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Self.header(sampleRate: sampleRate))
    }

    deinit {
        try? finalize()
    }

    func append(_ samples: UnsafeBufferPointer<Int16>) throws {
        guard !finalized, !samples.isEmpty else { return }
        // Apple hardware is little-endian and the header declares little-endian samples.
        pending.append(UnsafeBufferPointer(
            start: UnsafeRawPointer(samples.baseAddress!).assumingMemoryBound(to: UInt8.self),
            count: samples.count * MemoryLayout<Int16>.size
        ))
        frameCount += samples.count
        if pending.count >= Self.flushThresholdBytes {
            try flush()
        }
    }

    func flush() throws {
        guard !finalized, !pending.isEmpty else { return }
        onBeforeFlushForTesting?()
        try handle.write(contentsOf: pending)
        pending.removeAll(keepingCapacity: true)
    }

    /// Writes the real data chunk size and closes the file. Idempotent.
    func finalize(maxFrameCount: Int? = nil) throws {
        guard !finalized else { return }
        defer {
            finalized = true
            try? handle.close()
        }
        if let maxFrameCount {
            let targetFrames = max(0, min(frameCount, maxFrameCount))
            if targetFrames < frameCount {
                let flushedFrames = frameCount - (pending.count / MemoryLayout<Int16>.size)
                if targetFrames >= flushedFrames {
                    let keepPendingFrames = targetFrames - flushedFrames
                    pending = Data(pending.prefix(keepPendingFrames * MemoryLayout<Int16>.size))
                } else {
                    pending.removeAll(keepingCapacity: false)
                    try handle.truncate(atOffset: UInt64(Self.headerByteCount + targetFrames * MemoryLayout<Int16>.size))
                }
                frameCount = targetFrames
            }
        }
        try flush()
        // The data chunk holds a 4-byte edit count before the samples.
        var size = Int64(4 + frameCount * MemoryLayout<Int16>.size).bigEndian
        try handle.seek(toOffset: Self.dataChunkSizeOffset)
        try handle.write(contentsOf: Data(bytes: &size, count: MemoryLayout<Int64>.size))
    }

    private static func header(sampleRate: Double) -> Data {
        var data = Data(capacity: headerByteCount)
        func append<T: FixedWidthInteger>(_ value: T) {
            var bigEndian = value.bigEndian
            withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("caff".utf8))
        append(UInt16(1)) // file version
        append(UInt16(0)) // file flags

        data.append(contentsOf: Array("desc".utf8))
        append(Int64(32))
        append(sampleRate.bitPattern)
        data.append(contentsOf: Array("lpcm".utf8))
        append(UInt32(2)) // kCAFLinearPCMFormatFlagIsLittleEndian
        append(UInt32(2)) // bytes per packet
        append(UInt32(1)) // frames per packet
        append(UInt32(1)) // channels
        append(UInt32(16)) // bits per channel

        data.append(contentsOf: Array("data".utf8))
        append(Int64(-1)) // open-ended until finalize
        append(UInt32(0)) // edit count
        return data
    }
}

/// The single destination for dictation microphone samples.
///
/// One continuously drained data output feeds this sink for the whole life of
/// a capture session. Recording is a state change here, not a change to the
/// capture graph: samples retained since the hotkey press are written first
/// and later samples follow them in the same stream, so no reconfiguration,
/// start acknowledgement or stop-time splice sits between the user's first
/// word and the file.
final class DictationCaptureSink: @unchecked Sendable {
    struct Summary: Equatable, Sendable {
        let url: URL
        let frameCount: Int
        /// Frames that arrived before `beginRecording` and were kept.
        let preRollFrameCount: Int
        /// Set when a disk write failed; `frameCount` then counts the frames written before it.
        let writeFailure: String?
        /// False when every kept sample was exactly zero. A live microphone's
        /// noise floor never produces that; a capture graph left behind by a
        /// device change can deliver on schedule with nothing in it.
        let hasNonZeroAudio: Bool
        /// True when `effectiveEndUptime` trimmed a non-empty capture down to zero frames.
        let trimmedToEmpty: Bool
        /// Normalized 16 kHz mono samples buffered during recording when within
        /// `maximumInMemorySamples`, eliminating stop-time CAF re-reads.
        let canonicalSamples: [Float]?

        init(
            url: URL, frameCount: Int, preRollFrameCount: Int,
            writeFailure: String?, hasNonZeroAudio: Bool, trimmedToEmpty: Bool = false, canonicalSamples: [Float]? = nil
        ) {
            self.url = url; self.frameCount = frameCount; self.preRollFrameCount = preRollFrameCount
            self.writeFailure = writeFailure; self.hasNonZeroAudio = hasNonZeroAudio; self.trimmedToEmpty = trimmedToEmpty
            self.canonicalSamples = canonicalSamples
        }
    }

    private struct ChunkBoundary {
        let frameEnd: Int
        let arrivalUptime: TimeInterval
    }

    private struct CommittedDeliveryWaiterState {
        var continuation: CheckedContinuation<Void, Never>?
        var timeoutTask: Task<Void, Never>?
    }

    private final class CommittedDeliveryWaiter: Sendable {
        let token: UInt64
        let requestedAt: TimeInterval
        private let state: OSAllocatedUnfairLock<CommittedDeliveryWaiterState>

        init(token: UInt64, requestedAt: TimeInterval, continuation: CheckedContinuation<Void, Never>) {
            self.token = token
            self.requestedAt = requestedAt
            self.state = OSAllocatedUnfairLock(initialState: CommittedDeliveryWaiterState(
                continuation: continuation,
                timeoutTask: nil
            ))
        }

        func attachTimeout(_ task: Task<Void, Never>) {
            let cancelNow = state.withLock { s in
                if s.continuation == nil { return true }
                s.timeoutTask = task
                return false
            }
            if cancelNow { task.cancel() }
        }

        func resume() {
            let (cont, timer) = state.withLock { s -> (CheckedContinuation<Void, Never>?, Task<Void, Never>?) in
                let pair = (s.continuation, s.timeoutTask)
                s.continuation = nil
                s.timeoutTask = nil
                return pair
            }
            timer?.cancel()
            cont?.resume()
        }
    }

    /// The oldest audio is kept when the cap is hit: those are the words
    /// spoken right after the press.
    static let defaultMaximumRetainedSamples = 10 * DictationAudioAnalyzer.sampleRate
    private static let maximumDeferredStreamHeadSamples = DictationStreamingAudioBuffer.defaultCapacity
    private static let maximumTrackedChunkBoundaries = 1_024
    private static let retainedTrackedChunkBoundaries = 512

    private let maximumRetainedSamples: Int
    private let maximumInMemorySamples: Int

    // Lock hierarchy: `ioLock` → `stateLock` → `streamingBuffer.lock`. Never reverse.
    // `ioLock` guards disk writer mutations, the bounded in-memory PCM mirror, and
    // flushes ONLY; `stateLock` guards pre-roll, stats, and streaming synchronization so
    // `arm()` and `disarm()` never block on disk I/O.
    private let ioLock = NSLock()
    private var writer: DictationCAFWriter?
    private var recordingToken: UInt64?
    private var preRollFrameCount = 0
    private var writeFailure: String?
    private var writtenFrameCount = 0
    private var inMemoryPCM: [Int16] = []
    private var inMemoryPCMOverflowed = false
    nonisolated(unsafe) var onBeforeDiskWriteForTesting: (@Sendable () -> Void)?
    private var chunkBoundaries: [ChunkBoundary] = []
    private var droppedChunkBoundaries = false

    private let stateLock = NSLock()
    private var armed = false
    private var recording = false
    /// `systemUptime` after which audio that never became a recording is dropped.
    private var armExpiry: TimeInterval?
    private var nextToken: UInt64 = 0
    private var activeToken: UInt64?
    private var retained: [Int16] = []
    private var preRollChunkBoundaries: [ChunkBoundary] = []
    private var droppedPreRollChunkBoundaries = false
    private var retainedForwardedToStream = 0
    private var streamingBuffer: DictationStreamingAudioBuffer?
    private var streamingDisabledForCapture = false
    private var streamingSyncedForRecording = false
    private var unforwardedRecordingHead: [Int16] = []
    private var unforwardedRecordingHeadOverflowed = false
    private var keptFrameCount = 0
    private var firstKeptUptime: TimeInterval?
    private var lastDelivery: TimeInterval?
    private var lastCommittedRecordingDelivery: (token: UInt64, uptime: TimeInterval)?
    private var committedDeliveryWaiter: CommittedDeliveryWaiter?
    private var lastNonZeroDelivery: TimeInterval?
    /// Arrival of the first buffer in the current run of exact-zero buffers;
    /// nil while the newest buffer had signal.
    private var digitalSilenceStart: TimeInterval?
    private var keptNonZeroAudio = false
    private var squaredSumSinceLastRead: Double = 0
    private var sampleCountSinceLastRead = 0
    private var peakKeptPowerDb: Float = -160

    init(
        maximumRetainedSamples: Int = DictationCaptureSink.defaultMaximumRetainedSamples,
        maximumInMemorySamples: Int = TranscriberAudioSupport.maximumInMemorySampleCount
    ) {
        precondition(maximumRetainedSamples > 0)
        precondition(maximumInMemorySamples >= 0)
        self.maximumRetainedSamples = maximumRetainedSamples
        self.maximumInMemorySamples = maximumInMemorySamples
    }

    /// True from `arm()` or `beginRecording` until the capture ends or the arm expires.
    var isArmed: Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return stateLock.withLock { armed && !isExpiredLocked(at: now) }
    }
    var isRecording: Bool { stateLock.withLock { recording } }
    /// True once microphone audio spoken now is being kept.
    var hasAudio: Bool { stateLock.withLock { armed && keptFrameCount > 0 } }
    var firstAudioUptime: TimeInterval? { stateLock.withLock { firstKeptUptime } }
    /// `systemUptime` of the newest buffer the microphone delivered, kept or not.
    var lastDeliveryUptime: TimeInterval? { stateLock.withLock { lastDelivery } }
    /// `systemUptime` of the newest buffer for `token` whose disk write and
    /// signal metadata have both committed.
    func lastCommittedDeliveryUptime(for token: UInt64) -> TimeInterval? {
        stateLock.withLock {
            guard let committed = lastCommittedRecordingDelivery,
                  committed.token == token else {
                return nil
            }
            return committed.uptime
        }
    }

    /// Suspends until a buffer for `token` commits at or after `requestedAt`,
    /// the recording ends, the task cancels, or `timeout` elapses.
    func waitForCommittedDelivery(
        for token: UInt64,
        atOrAfter requestedAt: TimeInterval,
        timeout: TimeInterval
    ) async {
        guard timeout > 0, !Task.isCancelled else { return }
        let alreadyDone = stateLock.withLock {
            !recording || activeToken != token || hasCommittedLocked(token: token, atOrAfter: requestedAt)
        }
        if alreadyDone { return }

        let waiterSlot = OSAllocatedUnfairLock<CommittedDeliveryWaiter?>(initialState: nil)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let waiter = CommittedDeliveryWaiter(token: token, requestedAt: requestedAt, continuation: continuation)
                waiterSlot.withLock { $0 = waiter }
                let (shouldStore, previous) = stateLock.withLock { () -> (Bool, CommittedDeliveryWaiter?) in
                    if Task.isCancelled || !recording || activeToken != token || hasCommittedLocked(token: token, atOrAfter: requestedAt) {
                        return (false, nil)
                    }
                    let old = committedDeliveryWaiter
                    committedDeliveryWaiter = waiter
                    return (true, old)
                }
                previous?.resume()
                if !shouldStore {
                    waiter.resume()
                    return
                }
                let timeoutNanos = UInt64(max(1, (timeout * 1_000_000_000).rounded()))
                let timer = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: timeoutNanos) } catch { return }
                    self?.clearWaiter(waiter)
                    waiter.resume()
                }
                waiter.attachTimeout(timer)
            }
        } onCancel: {
            if let waiter = waiterSlot.withLock({ $0 }) {
                clearWaiter(waiter)
                waiter.resume()
            }
        }
    }

    private func hasCommittedLocked(token: UInt64, atOrAfter requestedAt: TimeInterval) -> Bool {
        guard let committed = lastCommittedRecordingDelivery, committed.token == token else { return false }
        return committed.uptime >= requestedAt
    }

    private func clearWaiter(_ waiter: CommittedDeliveryWaiter) {
        stateLock.withLock {
            if committedDeliveryWaiter === waiter {
                committedDeliveryWaiter = nil
            }
        }
    }
    var keptSeconds: TimeInterval {
        stateLock.withLock { Double(keptFrameCount) / Double(DictationAudioAnalyzer.sampleRate) }
    }
    /// `systemUptime` of the newest buffer that held at least one non-zero sample, kept or not.
    var lastNonZeroDeliveryUptime: TimeInterval? { stateLock.withLock { lastNonZeroDelivery } }
    /// `systemUptime` of the first buffer in the current run of exact-zero
    /// buffers; nil while the newest buffer had signal or nothing has arrived.
    var digitalSilenceStartUptime: TimeInterval? { stateLock.withLock { digitalSilenceStart } }
    /// True once the audio kept since `arm()` or `beginRecording` held a
    /// non-zero sample. Reset when the capture ends.
    var currentCaptureHasNonZeroAudio: Bool { stateLock.withLock { keptNonZeroAudio } }
    /// Loudest chunk power (dBFS) observed since `arm()` or `beginRecording`.
    var currentCapturePeakPowerDb: Float { stateLock.withLock { peakKeptPowerDb } }

    /// Average power of the audio kept since the previous call, in dBFS.
    func consumeAveragePower() -> Float {
        stateLock.withLock {
            let power = Self.powerDb(squaredSum: squaredSumSinceLastRead, sampleCount: sampleCountSinceLastRead)
            squaredSumSinceLastRead = 0
            sampleCountSinceLastRead = 0
            return power
        }
    }

    /// Attaches a streaming audio buffer and atomically replays any pre-roll or
    /// opening recording samples already captured, in exact CAF order.
    func enableStreaming(_ buffer: DictationStreamingAudioBuffer) {
        let fallbackUptime = ProcessInfo.processInfo.systemUptime
        stateLock.withLock {
            streamingBuffer = buffer
            streamingDisabledForCapture = false
            buffer.begin()
            let uptime = firstKeptUptime ?? fallbackUptime
            if !recording {
                if armed {
                    syncRetainedToStreamLocked(buffer, uptime: uptime)
                }
            } else if !streamingSyncedForRecording {
                if unforwardedRecordingHeadOverflowed {
                    buffer.invalidate()
                } else if !unforwardedRecordingHead.isEmpty {
                    appendSliceToStream(unforwardedRecordingHead, from: 0, to: buffer, uptime: uptime)
                }
                unforwardedRecordingHead.removeAll(keepingCapacity: false)
                unforwardedRecordingHeadOverflowed = false
                streamingSyncedForRecording = true
            }
        }
    }

    /// Detaches and resets streaming for captures that cannot stream (e.g. batch models or cleanup).
    func disableStreaming() {
        stateLock.withLock {
            streamingBuffer?.reset()
            streamingBuffer = nil
            streamingDisabledForCapture = true
            retainedForwardedToStream = 0
            unforwardedRecordingHead.removeAll(keepingCapacity: false)
            unforwardedRecordingHeadOverflowed = false
            streamingSyncedForRecording = false
        }
    }

    /// Starts keeping audio in memory. Idempotent, so a second call at capture
    /// start keeps what arrived since the key-down.
    ///
    /// With `expiresAfter`, the kept audio is dropped by itself when no
    /// recording begins in time. The hotkey's event-tap thread arms this way,
    /// so a press is kept from its first sample even while the main actor is
    /// stalled, and a press that never becomes a capture cannot leave audio
    /// behind. Without it the caller owns disarming; an expiry already set is cleared.
    func arm(expiresAfter: TimeInterval? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        let staleWaiter = stateLock.withLock { () -> CommittedDeliveryWaiter? in
            let expired = armed && isExpiredLocked(at: now)
            if armed, !expired {
                if expiresAfter == nil { armExpiry = nil }
                return nil
            }
            if expired {
                streamingBuffer?.reset()
            }
            armExpiry = expiresAfter.map { now + $0 }
            armed = true
            let stale = resetCaptureMetricsLocked()
            retained = []
            retained.reserveCapacity(2 * DictationAudioAnalyzer.sampleRate)
            preRollChunkBoundaries.removeAll(keepingCapacity: true)
            droppedPreRollChunkBoundaries = false
            retainedForwardedToStream = 0
            unforwardedRecordingHead.removeAll(keepingCapacity: false)
            unforwardedRecordingHeadOverflowed = false
            streamingSyncedForRecording = false
            streamingDisabledForCapture = false
            return stale
        }
        staleWaiter?.resume()
    }

    /// Stops keeping audio that never became a recording. No effect once a
    /// recording has begun.
    func disarm() {
        let staleWaiter = stateLock.withLock { () -> CommittedDeliveryWaiter? in
            guard !recording else { return nil }
            return resetPreRollStateLocked(resetStreamingBuffer: true)
        }
        staleWaiter?.resume()
    }

    /// Opens the file, writes what was kept since `arm()`, and routes every
    /// later sample to it. The returned token names this recording for
    /// `finish` and `abort`.
    func beginRecording(to url: URL) throws -> UInt64 {
        var staleWaiter: CommittedDeliveryWaiter?
        defer { staleWaiter?.resume() }
        return try ioLock.withLock {
            if let stale = writer {
                try? stale.finalize()
                writer = nil
            }
            let newWriter = try DictationCAFWriter(url: url)
            newWriter.onBeforeFlushForTesting = onBeforeDiskWriteForTesting
            writeFailure = nil

            let now = ProcessInfo.processInfo.systemUptime
            let (preRoll, preRollBoundaries, droppedPreRollBoundaries, token) = stateLock.withLock { () -> ([Int16], [ChunkBoundary], Bool, UInt64) in
                if armed && isExpiredLocked(at: now) {
                    retained = []
                    preRollChunkBoundaries.removeAll(keepingCapacity: true)
                    droppedPreRollChunkBoundaries = false
                    retainedForwardedToStream = 0
                    armed = false
                    streamingBuffer?.reset()
                }
                let capturedPreRoll = retained
                let capturedBoundaries = preRollChunkBoundaries
                let capturedDropped = droppedPreRollChunkBoundaries
                let alreadyForwarded = retainedForwardedToStream
                retained = []
                preRollChunkBoundaries.removeAll(keepingCapacity: true)
                droppedPreRollChunkBoundaries = false
                retainedForwardedToStream = 0
                unforwardedRecordingHead.removeAll(keepingCapacity: false)
                unforwardedRecordingHeadOverflowed = false
                streamingSyncedForRecording = false

                nextToken &+= 1
                let issuedToken = nextToken
                if !armed {
                    staleWaiter = resetCaptureMetricsLocked()
                }
                armed = true
                armExpiry = nil
                recording = true
                activeToken = issuedToken

                if let buffer = streamingBuffer, buffer.isEnabled {
                    if alreadyForwarded < capturedPreRoll.count {
                        appendSliceToStream(capturedPreRoll, from: alreadyForwarded, to: buffer, uptime: firstKeptUptime ?? now)
                    }
                    streamingSyncedForRecording = true
                } else if !streamingDisabledForCapture {
                    if capturedPreRoll.count <= Self.maximumDeferredStreamHeadSamples {
                        unforwardedRecordingHead = capturedPreRoll
                    } else {
                        unforwardedRecordingHeadOverflowed = true
                    }
                }
                return (capturedPreRoll, capturedBoundaries, capturedDropped, issuedToken)
            }

            do {
                try preRoll.withUnsafeBufferPointer { try newWriter.append($0) }
                try newWriter.flush()
            } catch {
                writeFailure = error.localizedDescription
            }
            if writeFailure == nil, preRoll.count <= maximumInMemorySamples {
                inMemoryPCM = preRoll
                inMemoryPCM.reserveCapacity(min(maximumInMemorySamples, max(preRoll.count, 32_000)))
                inMemoryPCMOverflowed = false
            } else {
                inMemoryPCM.removeAll(keepingCapacity: false)
                inMemoryPCMOverflowed = true
            }
            preRollFrameCount = preRoll.count
            writtenFrameCount = newWriter.frameCount
            if newWriter.frameCount == 0 || writeFailure != nil {
                chunkBoundaries.removeAll(keepingCapacity: true)
                droppedChunkBoundaries = false
            } else {
                chunkBoundaries = preRollBoundaries
                droppedChunkBoundaries = droppedPreRollBoundaries
            }
            writer = newWriter
            recordingToken = token
            return token
        }
    }

    /// Called on the capture output's queue for every delivered buffer.
    func append(_ chunk: UnsafeBufferPointer<Int16>, arrivalUptime: TimeInterval) {
        // Stops at the first non-zero sample, so a live microphone costs a few reads.
        let hasSignal = chunk.contains { $0 != 0 }
        enum AppendRoute {
            case ignore
            case preRoll
            case recording(token: UInt64)
        }

        var expiredWaiter: CommittedDeliveryWaiter?
        let route = stateLock.withLock { () -> AppendRoute in
            noteDeliveryLocked(at: arrivalUptime, hasNonZeroSignal: hasSignal)
            if armed && isExpiredLocked(at: arrivalUptime) {
                expiredWaiter = resetPreRollStateLocked(resetStreamingBuffer: true)
                return .ignore
            }
            guard armed, !chunk.isEmpty else { return .ignore }
            if recording, let activeToken {
                return .recording(token: activeToken)
            }
            let room = maximumRetainedSamples - retained.count
            guard room > 0 else { return .ignore }
            let kept = min(room, chunk.count)
            retained.append(contentsOf: chunk.prefix(kept))
            if kept > 0 {
                Self.appendChunkBoundary(
                    frameEnd: retained.count,
                    arrivalUptime: arrivalUptime,
                    into: &preRollChunkBoundaries,
                    dropped: &droppedPreRollChunkBoundaries
                )
            }
            if let buffer = streamingBuffer, buffer.isEnabled {
                syncRetainedToStreamLocked(buffer, uptime: arrivalUptime)
            }
            keptFrameCount += kept
            if firstKeptUptime == nil { firstKeptUptime = arrivalUptime }
            if hasSignal { keptNonZeroAudio = true }
            return .preRoll
        }

        switch route {
        case .ignore:
            expiredWaiter?.resume()
            return
        case .preRoll:
            guard hasSignal else {
                stateLock.withLock {
                    guard armed else { return }
                    sampleCountSinceLastRead += chunk.count
                }
                return
            }
            let squaredSum = Self.normalizedSquaredSum(chunk)
            let chunkPowerDb = Self.powerDb(squaredSum: squaredSum, sampleCount: chunk.count)
            stateLock.withLock {
                guard armed else { return }
                squaredSumSinceLastRead += squaredSum
                sampleCountSinceLastRead += chunk.count
                peakKeptPowerDb = max(peakKeptPowerDb, chunkPowerDb)
            }
        case .recording(let targetToken):
            let squaredSum = hasSignal ? Self.normalizedSquaredSum(chunk) : 0
            let chunkPowerDb = Self.powerDb(squaredSum: squaredSum, sampleCount: chunk.count)
            var waiterToResume: CommittedDeliveryWaiter?
            defer { waiterToResume?.resume() }
            ioLock.withLock {
                guard let writer, recordingToken == targetToken, writeFailure == nil else {
                    return
                }
                // Publish peak before disk I/O so concurrent timeout checks see it.
                stateLock.withLock { peakKeptPowerDb = max(peakKeptPowerDb, chunkPowerDb) }
                do {
                    try writer.append(chunk)
                    writtenFrameCount = writer.frameCount
                    if chunk.count > 0 {
                        appendChunkBoundaryLocked(frameEnd: writtenFrameCount, arrivalUptime: arrivalUptime)
                    }
                    if !inMemoryPCMOverflowed {
                        if chunk.count <= maximumInMemorySamples - inMemoryPCM.count {
                            inMemoryPCM.append(contentsOf: chunk)
                        } else {
                            inMemoryPCM.removeAll(keepingCapacity: false)
                            inMemoryPCMOverflowed = true
                        }
                    }
                } catch {
                    writeFailure = error.localizedDescription
                    inMemoryPCM.removeAll(keepingCapacity: false)
                    inMemoryPCMOverflowed = true
                    waiterToResume = stateLock.withLock {
                        let stale = committedDeliveryWaiter
                        committedDeliveryWaiter = nil
                        return stale
                    }
                    return
                }

                // Commit metadata and committed-delivery timestamp while still holding
                // `ioLock` (`ioLock` -> `stateLock`) so `finish(token)` cannot return
                // a frame count without its signal metadata or tail commit.
                stateLock.withLock {
                    guard armed, recording, activeToken == targetToken else { return }
                    keptFrameCount += chunk.count
                    if firstKeptUptime == nil { firstKeptUptime = arrivalUptime }
                    if hasSignal { keptNonZeroAudio = true }
                    squaredSumSinceLastRead += squaredSum
                    sampleCountSinceLastRead += chunk.count
                    lastCommittedRecordingDelivery = (token: targetToken, uptime: arrivalUptime)
                    if let waiter = committedDeliveryWaiter, waiter.token == targetToken, arrivalUptime >= waiter.requestedAt {
                        committedDeliveryWaiter = nil
                        waiterToResume = waiter
                    }

                    if let buffer = streamingBuffer, buffer.isEnabled {
                        if !streamingSyncedForRecording {
                            if unforwardedRecordingHeadOverflowed {
                                buffer.invalidate()
                            } else if !unforwardedRecordingHead.isEmpty {
                                appendSliceToStream(
                                    unforwardedRecordingHead,
                                    from: 0,
                                    to: buffer,
                                    uptime: firstKeptUptime ?? arrivalUptime
                                )
                            }
                            unforwardedRecordingHead.removeAll(keepingCapacity: false)
                            unforwardedRecordingHeadOverflowed = false
                            streamingSyncedForRecording = true
                        }
                        if buffer.isEnabled {
                            buffer.appendInt16(chunk, uptime: arrivalUptime)
                        }
                    } else if !streamingDisabledForCapture, !streamingSyncedForRecording, !unforwardedRecordingHeadOverflowed {
                        if unforwardedRecordingHead.count + chunk.count <= Self.maximumDeferredStreamHeadSamples {
                            unforwardedRecordingHead.append(contentsOf: chunk)
                        } else {
                            unforwardedRecordingHead.removeAll(keepingCapacity: false)
                            unforwardedRecordingHeadOverflowed = true
                        }
                    }
                }
            }
        }
    }

    func append(_ chunk: [Int16], arrivalUptime: TimeInterval) {
        chunk.withUnsafeBufferPointer { append($0, arrivalUptime: arrivalUptime) }
    }

    /// Records that the microphone delivered a buffer nobody needed to keep.
    /// Pass `hasNonZeroSignal: false` only when every sample was exactly
    /// zero; a buffer that could not be inspected counts as signal.
    func noteDelivery(at uptime: TimeInterval, hasNonZeroSignal: Bool = true) {
        stateLock.withLock { noteDeliveryLocked(at: uptime, hasNonZeroSignal: hasNonZeroSignal) }
    }

    /// Call with `stateLock` held.
    private func noteDeliveryLocked(at uptime: TimeInterval, hasNonZeroSignal: Bool) {
        lastDelivery = uptime
        if hasNonZeroSignal {
            lastNonZeroDelivery = uptime
            digitalSilenceStart = nil
        } else if digitalSilenceStart == nil {
            digitalSilenceStart = uptime
        }
    }

    /// Closes the recording named by `token`. Returns nil when that recording
    /// is no longer current.
    func finish(_ token: UInt64, effectiveEndUptime: TimeInterval? = nil) -> Summary? {
        var staleWaiter: CommittedDeliveryWaiter?
        defer { staleWaiter?.resume() }
        return ioLock.withLock {
            guard recordingToken == token, let writer else { return nil }
            var failure = writeFailure
            let originalFrameCount = writtenFrameCount
            let targetFrameCount = effectiveEndUptime.flatMap {
                targetFrameCountLocked(effectiveEndUptime: $0, totalFrameCount: originalFrameCount)
            }
            do {
                try writer.finalize(maxFrameCount: targetFrameCount)
            } catch {
                failure = failure ?? error.localizedDescription
            }
            let finalFrameCount = writer.frameCount
            let finalPreRollFrameCount = min(preRollFrameCount, finalFrameCount)
            let trimmedToEmpty = effectiveEndUptime != nil && originalFrameCount > 0 && finalFrameCount == 0
            let canonicalSamples: [Float]?
            if failure == nil, !inMemoryPCMOverflowed, finalFrameCount > 0, inMemoryPCM.count >= finalFrameCount {
                canonicalSamples = inMemoryPCM.withUnsafeBufferPointer { full in
                    guard let base = full.baseAddress else { return [] }
                    let prefix = UnsafeBufferPointer(start: base, count: finalFrameCount)
                    return DictationStreamingAudioBuffer.convertInt16ToCanonicalFloat(prefix)
                }
            } else {
                canonicalSamples = nil
            }
            let summary = Summary(
                url: writer.url,
                frameCount: finalFrameCount,
                preRollFrameCount: finalPreRollFrameCount,
                writeFailure: failure,
                hasNonZeroAudio: stateLock.withLock { keptNonZeroAudio },
                trimmedToEmpty: trimmedToEmpty,
                canonicalSamples: canonicalSamples
            )
            staleWaiter = resetRecordingLocked(resetStreamingBuffer: false)
            return summary
        }
    }

    /// Closes the recording named by `token` without reporting it. The caller
    /// owns deleting the file.
    func abort(_ token: UInt64) {
        var staleWaiter: CommittedDeliveryWaiter?
        defer { staleWaiter?.resume() }
        ioLock.withLock {
            guard recordingToken == token else { return }
            try? writer?.finalize()
            staleWaiter = resetRecordingLocked(resetStreamingBuffer: true)
        }
    }

    /// Call with `ioLock` held.
    private func appendChunkBoundaryLocked(frameEnd: Int, arrivalUptime: TimeInterval) {
        Self.appendChunkBoundary(
            frameEnd: frameEnd,
            arrivalUptime: arrivalUptime,
            into: &chunkBoundaries,
            dropped: &droppedChunkBoundaries
        )
    }

    private static func appendChunkBoundary(
        frameEnd: Int,
        arrivalUptime: TimeInterval,
        into boundaries: inout [ChunkBoundary],
        dropped: inout Bool
    ) {
        boundaries.append(ChunkBoundary(frameEnd: frameEnd, arrivalUptime: arrivalUptime))
        if boundaries.count > Self.maximumTrackedChunkBoundaries {
            boundaries.removeFirst(boundaries.count - Self.retainedTrackedChunkBoundaries)
            dropped = true
        }
    }

    /// `AVCaptureAudioDataOutput` buffers are stamped with callback arrival time
    /// rather than an `AVAudioTime` host-time capture stamp, so keep up to 50 ms
    /// past `effectiveEndUptime` rather than risk clipping real pre-release audio.
    static let effectiveEndTrimToleranceSeconds: TimeInterval = 0.05

    /// Call with `ioLock` held.
    private func targetFrameCountLocked(effectiveEndUptime: TimeInterval, totalFrameCount: Int) -> Int? {
        guard totalFrameCount > 0, !chunkBoundaries.isEmpty else { return nil }
        let cutoffUptime = effectiveEndUptime + Self.effectiveEndTrimToleranceSeconds
        if droppedChunkBoundaries, let first = chunkBoundaries.first, cutoffUptime < first.arrivalUptime {
            return nil
        }
        guard let last = chunkBoundaries.last, cutoffUptime < last.arrivalUptime else {
            return nil
        }
        var previousFrameEnd = 0
        for boundary in chunkBoundaries {
            if boundary.arrivalUptime <= cutoffUptime {
                previousFrameEnd = boundary.frameEnd
            } else {
                let chunkFrames = max(0, boundary.frameEnd - previousFrameEnd)
                let sampleRate = Double(DictationAudioAnalyzer.sampleRate)
                let chunkDuration = Double(chunkFrames) / sampleRate
                let chunkStartUptime = boundary.arrivalUptime - chunkDuration
                let keepFromChunk: Int
                if cutoffUptime > chunkStartUptime {
                    keepFromChunk = min(chunkFrames, max(0, Int(((cutoffUptime - chunkStartUptime) * sampleRate).rounded())))
                } else {
                    keepFromChunk = 0
                }
                return min(totalFrameCount, previousFrameEnd + keepFromChunk)
            }
        }
        return nil
    }

    /// Call with `ioLock` held.
    private func resetRecordingLocked(resetStreamingBuffer: Bool) -> CommittedDeliveryWaiter? {
        writer = nil
        recordingToken = nil
        preRollFrameCount = 0
        writtenFrameCount = 0
        writeFailure = nil
        inMemoryPCM.removeAll(keepingCapacity: false)
        inMemoryPCMOverflowed = false
        chunkBoundaries.removeAll(keepingCapacity: false)
        droppedChunkBoundaries = false
        return stateLock.withLock {
            // On normal finish, detach `streamingBuffer` without resetting it so
            // a subsequent `disarm()` (e.g. `AudioRecorder.retirePreRoll()`) cannot
            // invalidate the sealed buffer before `DictationStreamingController.finish`
            // validates `buffer.isValid` and consumes the tail.
            if resetStreamingBuffer {
                streamingBuffer?.reset()
            }
            streamingBuffer = nil
            recording = false
            activeToken = nil
            return resetPreRollStateLocked(resetStreamingBuffer: false)
        }
    }

    /// Call with `stateLock` held.
    private func resetPreRollStateLocked(resetStreamingBuffer: Bool) -> CommittedDeliveryWaiter? {
        if resetStreamingBuffer {
            streamingBuffer?.reset()
        }
        armed = false
        armExpiry = nil
        retained.removeAll(keepingCapacity: false)
        preRollChunkBoundaries.removeAll(keepingCapacity: false)
        droppedPreRollChunkBoundaries = false
        retainedForwardedToStream = 0
        unforwardedRecordingHead.removeAll(keepingCapacity: false)
        unforwardedRecordingHeadOverflowed = false
        streamingSyncedForRecording = false
        streamingDisabledForCapture = false
        return resetCaptureMetricsLocked()
    }

    /// Call with `stateLock` held.
    private func resetCaptureMetricsLocked() -> CommittedDeliveryWaiter? {
        let staleWaiter = committedDeliveryWaiter
        committedDeliveryWaiter = nil
        keptFrameCount = 0
        firstKeptUptime = nil
        lastCommittedRecordingDelivery = nil
        keptNonZeroAudio = false
        squaredSumSinceLastRead = 0
        sampleCountSinceLastRead = 0
        peakKeptPowerDb = -160
        return staleWaiter
    }

    /// Call with `stateLock` held.
    private func syncRetainedToStreamLocked(_ buffer: DictationStreamingAudioBuffer, uptime: TimeInterval) {
        guard retainedForwardedToStream < retained.count else { return }
        appendSliceToStream(retained, from: retainedForwardedToStream, to: buffer, uptime: firstKeptUptime ?? uptime)
        retainedForwardedToStream = retained.count
    }

    private func appendSliceToStream(
        _ source: [Int16],
        from startIndex: Int,
        to buffer: DictationStreamingAudioBuffer,
        uptime: TimeInterval
    ) {
        guard startIndex < source.count else { return }
        source.withUnsafeBufferPointer { full in
            guard let base = full.baseAddress else { return }
            let sub = UnsafeBufferPointer(start: base.advanced(by: startIndex), count: source.count - startIndex)
            buffer.appendInt16(sub, uptime: uptime)
        }
    }

    /// Call with `stateLock` held.
    private func isExpiredLocked(at uptime: TimeInterval) -> Bool {
        guard !recording, let armExpiry else { return false }
        return uptime > armExpiry
    }

    private static func powerDb(squaredSum: Double, sampleCount: Int) -> Float {
        guard sampleCount > 0, squaredSum > 0 else { return -160 }
        return max(-160, Float(10 * log10(squaredSum / Double(sampleCount))))
    }

    /// Sum of squares with samples scaled to ±1.
    private static func normalizedSquaredSum(_ chunk: UnsafeBufferPointer<Int16>) -> Double {
        guard let base = chunk.baseAddress, !chunk.isEmpty else { return 0 }
        var floats = [Float](repeating: 0, count: chunk.count)
        vDSP_vflt16(base, 1, &floats, 1, vDSP_Length(chunk.count))
        var squaredSum: Float = 0
        vDSP_svesq(floats, 1, &squaredSum, vDSP_Length(chunk.count))
        return Double(squaredSum) / (32_768.0 * 32_768.0)
    }
}

/// Decides when a capture that stopped receiving microphone buffers should
/// have its session rebuilt. A healthy microphone delivers buffers in a silent
/// room too, so a delivery gap means the capture graph stalled, not that the
/// user paused. The recording file is kept across a rebuild; only the gap is lost.
enum CaptureStallPolicy {
    /// A graph that was delivering and went quiet for this long has stalled.
    static let stalledAfterSeconds: TimeInterval = 1.0
    /// A session that has not delivered its first buffer yet gets longer:
    /// Bluetooth and aggregate devices can take over a second to start.
    static let firstBufferGraceSeconds: TimeInterval = 2.5
    static let maximumRestartsPerCapture = 3

    static func shouldRestart(
        secondsSinceSessionStart: TimeInterval,
        secondsSinceLastDelivery: TimeInterval?,
        restartsSoFar: Int
    ) -> Bool {
        guard restartsSoFar < maximumRestartsPerCapture else { return false }
        guard let secondsSinceLastDelivery,
              secondsSinceLastDelivery <= secondsSinceSessionStart else {
            // Nothing delivered since this session started.
            return secondsSinceSessionStart >= firstBufferGraceSeconds
        }
        return secondsSinceLastDelivery >= stalledAfterSeconds
    }

    /// A warm session is only worth promoting when it is delivering right now.
    static let warmSessionFreshnessSeconds: TimeInterval = 0.5

    static func isWarmSessionDelivering(secondsSinceLastDelivery: TimeInterval?) -> Bool {
        guard let secondsSinceLastDelivery else { return false }
        return secondsSinceLastDelivery <= warmSessionFreshnessSeconds
    }

    // MARK: Digital silence

    // A live microphone's noise floor never produces exact-zero PCM, even in a
    // silent room. A capture graph left behind by a hardware change can keep
    // delivering buffers on schedule while every sample is zero, which every
    // delivery-timing check above takes for a healthy session.

    /// An active capture whose session has delivered only exact zeros this long is rebuilt.
    static let digitalSilenceRestartAfterSeconds: TimeInterval = 1.0
    /// A genuinely muted microphone also delivers zeros, so a capture gets one
    /// rebuild for it and then records what the device sends.
    static let maximumDigitalSilenceRestartsPerCapture = 1
    /// An idle warm session that delivered only exact zeros this long is not
    /// promoted and is rebuilt once.
    static let warmDigitalSilenceSeconds: TimeInterval = 2.5

    /// How long the session has been delivering only exact-zero buffers, or
    /// nil when its newest buffer had signal or it has not delivered yet.
    /// A run that began before the session started counts from its start.
    static func secondsOfDigitalSilence(
        secondsSinceSessionStart: TimeInterval,
        secondsSinceLastDelivery: TimeInterval?,
        secondsSinceDigitalSilenceBegan: TimeInterval?
    ) -> TimeInterval? {
        guard let secondsSinceLastDelivery,
              secondsSinceLastDelivery <= secondsSinceSessionStart,
              let secondsSinceDigitalSilenceBegan else { return nil }
        return min(secondsSinceDigitalSilenceBegan, secondsSinceSessionStart)
    }

    /// An active capture that has kept only exact zeros since it started and
    /// whose session delivered nothing else for `digitalSilenceRestartAfterSeconds`
    /// gets one rebuild. Signal earlier in the capture means the graph works
    /// and later zeros are the user's mute, so those never restart.
    static func shouldRestartForDigitalSilence(
        secondsSinceSessionStart: TimeInterval,
        secondsSinceLastDelivery: TimeInterval?,
        secondsSinceDigitalSilenceBegan: TimeInterval?,
        captureHasNonZeroAudio: Bool,
        restartsSoFar: Int,
        digitalSilenceRestartsSoFar: Int
    ) -> Bool {
        guard !captureHasNonZeroAudio,
              restartsSoFar < maximumRestartsPerCapture,
              digitalSilenceRestartsSoFar < maximumDigitalSilenceRestartsPerCapture,
              let silence = secondsOfDigitalSilence(
                  secondsSinceSessionStart: secondsSinceSessionStart,
                  secondsSinceLastDelivery: secondsSinceLastDelivery,
                  secondsSinceDigitalSilenceBegan: secondsSinceDigitalSilenceBegan
              ) else { return false }
        return silence >= digitalSilenceRestartAfterSeconds
    }

    /// A warm session that has delivered only exact zeros for
    /// `warmDigitalSilenceSeconds` is not worth promoting or keeping.
    static func isWarmSessionDigitallySilent(
        secondsSinceSessionStart: TimeInterval,
        secondsSinceLastDelivery: TimeInterval?,
        secondsSinceDigitalSilenceBegan: TimeInterval?
    ) -> Bool {
        guard let silence = secondsOfDigitalSilence(
            secondsSinceSessionStart: secondsSinceSessionStart,
            secondsSinceLastDelivery: secondsSinceLastDelivery,
            secondsSinceDigitalSilenceBegan: secondsSinceDigitalSilenceBegan
        ) else { return false }
        return silence >= warmDigitalSilenceSeconds
    }

    /// An idle warm session is rebuilt for digital silence once. Another
    /// rebuild waits until the microphone has delivered signal since the
    /// last one, so a hardware-muted microphone is not reopened forever.
    static func mayRebuildWarmSessionForDigitalSilence(
        secondsSincePreviousSilenceRebuild: TimeInterval?,
        secondsSinceLastNonZeroDelivery: TimeInterval?
    ) -> Bool {
        guard let secondsSincePreviousSilenceRebuild else { return true }
        guard let secondsSinceLastNonZeroDelivery else { return false }
        return secondsSinceLastNonZeroDelivery < secondsSincePreviousSilenceRebuild
    }
}
