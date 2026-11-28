import Accelerate
import Foundation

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

        init(
            url: URL,
            frameCount: Int,
            preRollFrameCount: Int,
            writeFailure: String?,
            hasNonZeroAudio: Bool,
            trimmedToEmpty: Bool = false
        ) {
            self.url = url
            self.frameCount = frameCount
            self.preRollFrameCount = preRollFrameCount
            self.writeFailure = writeFailure
            self.hasNonZeroAudio = hasNonZeroAudio
            self.trimmedToEmpty = trimmedToEmpty
        }
    }

    private struct ChunkBoundary {
        let frameEnd: Int
        let arrivalUptime: TimeInterval
    }

    /// The oldest audio is kept when the cap is hit: those are the words
    /// spoken right after the press.
    static let defaultMaximumRetainedSamples = 10 * DictationAudioAnalyzer.sampleRate
    private static let maximumTrackedChunkBoundaries = 1_024
    private static let retainedTrackedChunkBoundaries = 512

    private let maximumRetainedSamples: Int

    // `ioLock` guards the retained samples and the writer and may be held
    // across a disk write. `statsLock` guards only plain values, so readers on
    // the main actor never wait on the disk.
    private let ioLock = NSLock()
    private var retained: [Int16] = []
    private var writer: DictationCAFWriter?
    private var recordingToken: UInt64?
    private var preRollFrameCount = 0
    private var writeFailure: String?
    private var writtenFrameCount = 0
    private var chunkBoundaries: [ChunkBoundary] = []
    private var droppedChunkBoundaries = false

    private let statsLock = NSLock()
    private var armed = false
    private var recording = false
    /// `systemUptime` after which audio that never became a recording is dropped.
    private var armExpiry: TimeInterval?
    private var nextToken: UInt64 = 0
    private var keptFrameCount = 0
    private var firstKeptUptime: TimeInterval?
    private var lastDelivery: TimeInterval?
    private var lastNonZeroDelivery: TimeInterval?
    /// Arrival of the first buffer in the current run of exact-zero buffers;
    /// nil while the newest buffer had signal.
    private var digitalSilenceStart: TimeInterval?
    private var keptNonZeroAudio = false
    private var squaredSumSinceLastRead: Double = 0
    private var sampleCountSinceLastRead = 0

    init(maximumRetainedSamples: Int = DictationCaptureSink.defaultMaximumRetainedSamples) {
        precondition(maximumRetainedSamples > 0)
        self.maximumRetainedSamples = maximumRetainedSamples
    }

    /// True from `arm()` or `beginRecording` until the capture ends or the arm expires.
    var isArmed: Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return statsLock.withLock { armed && !isExpiredLocked(at: now) }
    }
    var isRecording: Bool { statsLock.withLock { recording } }
    /// True once microphone audio spoken now is being kept.
    var hasAudio: Bool { statsLock.withLock { armed && keptFrameCount > 0 } }
    var firstAudioUptime: TimeInterval? { statsLock.withLock { firstKeptUptime } }
    /// `systemUptime` of the newest buffer the microphone delivered, kept or not.
    var lastDeliveryUptime: TimeInterval? { statsLock.withLock { lastDelivery } }
    var keptSeconds: TimeInterval {
        statsLock.withLock { Double(keptFrameCount) / Double(DictationAudioAnalyzer.sampleRate) }
    }
    /// `systemUptime` of the newest buffer that held at least one non-zero sample, kept or not.
    var lastNonZeroDeliveryUptime: TimeInterval? { statsLock.withLock { lastNonZeroDelivery } }
    /// `systemUptime` of the first buffer in the current run of exact-zero
    /// buffers; nil while the newest buffer had signal or nothing has arrived.
    var digitalSilenceStartUptime: TimeInterval? { statsLock.withLock { digitalSilenceStart } }
    /// True once the audio kept since `arm()` or `beginRecording` held a
    /// non-zero sample. Reset when the capture ends.
    var currentCaptureHasNonZeroAudio: Bool { statsLock.withLock { keptNonZeroAudio } }

    /// Average power of the audio kept since the previous call, in dBFS.
    func consumeAveragePower() -> Float {
        statsLock.withLock {
            defer {
                squaredSumSinceLastRead = 0
                sampleCountSinceLastRead = 0
            }
            guard sampleCountSinceLastRead > 0, squaredSumSinceLastRead > 0 else { return -160 }
            let meanSquare = squaredSumSinceLastRead / Double(sampleCountSinceLastRead)
            return max(-160, Float(10 * log10(meanSquare)))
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
        ioLock.withLock {
            let shouldReset = statsLock.withLock { () -> Bool in
                let expired = armed && isExpiredLocked(at: now)
                if armed, !expired {
                    if expiresAfter == nil { armExpiry = nil }
                    return false
                }
                armExpiry = expiresAfter.map { now + $0 }
                armed = true
                keptFrameCount = 0
                firstKeptUptime = nil
                keptNonZeroAudio = false
                squaredSumSinceLastRead = 0
                sampleCountSinceLastRead = 0
                return true
            }
            guard shouldReset else { return }
            retained = []
            retained.reserveCapacity(2 * DictationAudioAnalyzer.sampleRate)
            chunkBoundaries.removeAll(keepingCapacity: true)
            droppedChunkBoundaries = false
        }
    }

    /// Stops keeping audio that never became a recording. No effect once a
    /// recording has begun.
    func disarm() {
        ioLock.withLock {
            guard writer == nil else { return }
            resetLocked()
        }
    }

    /// Opens the file, writes what was kept since `arm()`, and routes every
    /// later sample to it. The returned token names this recording for
    /// `finish` and `abort`.
    func beginRecording(to url: URL) throws -> UInt64 {
        try ioLock.withLock {
            if let stale = writer {
                try? stale.finalize()
                writer = nil
            }
            let newWriter = try DictationCAFWriter(url: url)
            writeFailure = nil
            let now = ProcessInfo.processInfo.systemUptime
            if statsLock.withLock({ armed && isExpiredLocked(at: now) }) {
                retained = []
                chunkBoundaries.removeAll(keepingCapacity: true)
                droppedChunkBoundaries = false
                statsLock.withLock { armed = false }
            }
            do {
                try retained.withUnsafeBufferPointer { try newWriter.append($0) }
                try newWriter.flush()
            } catch {
                writeFailure = error.localizedDescription
            }
            preRollFrameCount = retained.count
            writtenFrameCount = newWriter.frameCount
            if newWriter.frameCount == 0 {
                chunkBoundaries.removeAll(keepingCapacity: true)
                droppedChunkBoundaries = false
            }
            retained = []
            writer = newWriter
            let token = statsLock.withLock { () -> UInt64 in
                nextToken &+= 1
                if !armed {
                    keptFrameCount = 0
                    firstKeptUptime = nil
                    keptNonZeroAudio = false
                    squaredSumSinceLastRead = 0
                    sampleCountSinceLastRead = 0
                }
                armed = true
                armExpiry = nil
                recording = true
                return nextToken
            }
            recordingToken = token
            return token
        }
    }

    /// Called on the capture output's queue for every delivered buffer.
    func append(_ chunk: UnsafeBufferPointer<Int16>, arrivalUptime: TimeInterval) {
        // Stops at the first non-zero sample, so a live microphone costs a few reads.
        let hasSignal = chunk.contains { $0 != 0 }
        var expired = false
        let wantsAudio = statsLock.withLock { () -> Bool in
            noteDeliveryLocked(at: arrivalUptime, hasNonZeroSignal: hasSignal)
            expired = armed && isExpiredLocked(at: arrivalUptime)
            return armed && !expired
        }
        if expired { disarm() }
        guard wantsAudio, !chunk.isEmpty else { return }

        var kept = 0
        ioLock.withLock {
            if let writer {
                guard writeFailure == nil else { return }
                do {
                    try writer.append(chunk)
                    writtenFrameCount = writer.frameCount
                    kept = chunk.count
                    if kept > 0 {
                        appendChunkBoundaryLocked(frameEnd: writtenFrameCount, arrivalUptime: arrivalUptime)
                    }
                } catch {
                    writeFailure = error.localizedDescription
                }
            } else if statsLock.withLock({ armed }) {
                let room = maximumRetainedSamples - retained.count
                guard room > 0 else { return }
                kept = min(room, chunk.count)
                retained.append(contentsOf: chunk.prefix(kept))
                if kept > 0 {
                    appendChunkBoundaryLocked(frameEnd: retained.count, arrivalUptime: arrivalUptime)
                }
            }
        }
        guard kept > 0 else { return }

        let squaredSum = hasSignal ? Self.normalizedSquaredSum(chunk) : 0
        statsLock.withLock {
            guard armed else { return }
            keptFrameCount += kept
            if firstKeptUptime == nil { firstKeptUptime = arrivalUptime }
            if hasSignal { keptNonZeroAudio = true }
            squaredSumSinceLastRead += squaredSum
            sampleCountSinceLastRead += chunk.count
        }
    }

    func append(_ chunk: [Int16], arrivalUptime: TimeInterval) {
        chunk.withUnsafeBufferPointer { append($0, arrivalUptime: arrivalUptime) }
    }

    /// Records that the microphone delivered a buffer nobody needed to keep.
    /// Pass `hasNonZeroSignal: false` only when every sample was exactly
    /// zero; a buffer that could not be inspected counts as signal.
    func noteDelivery(at uptime: TimeInterval, hasNonZeroSignal: Bool = true) {
        statsLock.withLock { noteDeliveryLocked(at: uptime, hasNonZeroSignal: hasNonZeroSignal) }
    }

    /// Call with `statsLock` held.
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
        ioLock.withLock {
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
            let summary = Summary(
                url: writer.url,
                frameCount: finalFrameCount,
                preRollFrameCount: finalPreRollFrameCount,
                writeFailure: failure,
                hasNonZeroAudio: statsLock.withLock { keptNonZeroAudio },
                trimmedToEmpty: trimmedToEmpty
            )
            resetLocked()
            return summary
        }
    }

    /// Closes the recording named by `token` without reporting it. The caller
    /// owns deleting the file.
    func abort(_ token: UInt64) {
        ioLock.withLock {
            guard recordingToken == token else { return }
            try? writer?.finalize()
            resetLocked()
        }
    }

    /// Call with `ioLock` held.
    private func appendChunkBoundaryLocked(frameEnd: Int, arrivalUptime: TimeInterval) {
        chunkBoundaries.append(ChunkBoundary(frameEnd: frameEnd, arrivalUptime: arrivalUptime))
        if chunkBoundaries.count > Self.maximumTrackedChunkBoundaries {
            chunkBoundaries.removeFirst(chunkBoundaries.count - Self.retainedTrackedChunkBoundaries)
            droppedChunkBoundaries = true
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

    private func resetLocked() {
        writer = nil
        recordingToken = nil
        retained = []
        preRollFrameCount = 0
        writtenFrameCount = 0
        writeFailure = nil
        chunkBoundaries.removeAll(keepingCapacity: false)
        droppedChunkBoundaries = false
        statsLock.withLock {
            armed = false
            recording = false
            armExpiry = nil
            keptFrameCount = 0
            firstKeptUptime = nil
            keptNonZeroAudio = false
            squaredSumSinceLastRead = 0
            sampleCountSinceLastRead = 0
        }
    }

    /// Call with `statsLock` held.
    private func isExpiredLocked(at uptime: TimeInterval) -> Bool {
        guard !recording, let armExpiry else { return false }
        return uptime > armExpiry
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
