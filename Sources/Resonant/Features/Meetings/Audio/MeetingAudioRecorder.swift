import Accelerate
@preconcurrency import AVFoundation
import Dispatch
import Foundation
import os

/// Persists meeting mic and system audio as 16kHz mono PCM and produces a mixed file on finalize.
final class MeetingAudioRecorder: @unchecked Sendable {

    enum Channel: Hashable, Sendable {
        case mic
        case system
    }

    struct FinishedRecording: Sendable {
        let mixURL: URL?
        let micStemURL: URL?
        let systemStemURL: URL?
        let droppedWriteChannels: Set<Channel>
        let cleanupStems: @Sendable () -> Void

        func stemURL(for channel: Channel) -> URL? {
            switch channel {
            case .mic: micStemURL
            case .system: systemStemURL
            }
        }
    }

    private static let chunkFrameCount = 8192
    private static let maxPendingWrites = 512

    private struct AppendState: Sendable {
        var isClosed = false
        var pendingCount = 0
        var droppedWriteCount = 0
        var droppedChannels: Set<Channel> = []
        var isPaused = false
        var pauseStartedUptime: TimeInterval?
        var completedPauses: [(start: TimeInterval, end: TimeInterval)] = []
        var leadingSilenceByChannel: [Channel: TimeInterval] = [:]
    }

    private let log = Logger.resonant("MeetingAudioRecorder")
    private let queue: DispatchQueue
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
    )!
    private let startedUptime: TimeInterval
    private let channelsToRecord: Set<Channel>
    private let micURL: URL
    private let systemURL: URL
    private let mixURL: URL
    private let appendState = OSAllocatedUnfairLock(initialState: AppendState())
    private let writeScratchBuffer: AVAudioPCMBuffer
    private let silenceScratchBuffer: AVAudioPCMBuffer

    private var micFile: AVAudioFile?
    private var systemFile: AVAudioFile?
    private var wroteInitialSilenceChannels: Set<Channel> = []
    private var sampleCountByChannel: [Channel: Int] = [:]
    private var didFail = false
    private var didFinalize = false
    private var didReportFailure = false

    /// Invoked at most once when audio capture stops being viable mid-session
    /// (write/mix error). The recording will end up discarded by `finish()` —
    /// callers should surface this to the user before that happens silently.
    var onCaptureFailed: (@Sendable (String) -> Void)?
    nonisolated(unsafe) var onBeforeMixForTesting: (@Sendable () -> Void)?

    init(
        sessionID: UUID,
        directory: URL? = nil,
        startedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        channelsToRecord: Set<Channel> = [.mic, .system]
    ) throws {
        queue = DispatchQueue(label: "com.resonance.resonant.meeting-audio.\(sessionID.uuidString.lowercased())")
        let capacity = AVAudioFrameCount(Self.chunkFrameCount)
        guard let writeScratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity),
              let silenceScratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw MeetingAudioRecorderError.bufferAllocationFailed
        }
        silenceScratch.frameLength = capacity
        if let silenceChannel = silenceScratch.floatChannelData?[0] {
            silenceChannel.initialize(repeating: 0, count: Self.chunkFrameCount)
        }
        self.writeScratchBuffer = writeScratch
        self.silenceScratchBuffer = silenceScratch

        let root = (directory ?? AppSupportPaths.resonantRoot())
            .appendingPathComponent("meetings-active/audio", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let baseName = sessionID.uuidString.lowercased()
        micURL = root.appendingPathComponent("\(baseName)-mic.wav")
        systemURL = root.appendingPathComponent("\(baseName)-system.wav")
        mixURL = root.appendingPathComponent("\(baseName)-mix.wav")

        self.channelsToRecord = channelsToRecord
        micFile = channelsToRecord.contains(.mic) ? try Self.makeFile(at: micURL, format: format) : nil
        systemFile = channelsToRecord.contains(.system) ? try Self.makeFile(at: systemURL, format: format) : nil
        self.startedUptime = startedUptime
    }

    func setPaused(_ paused: Bool, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        appendState.withLock { state in
            guard state.isPaused != paused else { return }
            state.isPaused = paused
            if paused {
                state.pauseStartedUptime = uptime
            } else {
                if let pauseStart = state.pauseStartedUptime {
                    let end = max(pauseStart, uptime)
                    state.completedPauses.append((start: pauseStart, end: end))
                }
                state.pauseStartedUptime = nil
            }
        }
    }

    func leadingSilenceSeconds(for channel: Channel) -> TimeInterval {
        recordedLeadingSilenceSeconds(for: channel) ?? 0
    }

    /// Returns the discrete leading silence recorded on `channel`, or `nil` when
    /// `channel` is not being recorded by this instance or has not received audio yet.
    func recordedLeadingSilenceSeconds(for channel: Channel) -> TimeInterval? {
        guard channelsToRecord.contains(channel) else { return nil }
        return appendState.withLock { $0.leadingSilenceByChannel[channel] }
    }

    func append(_ samples: [Float], channel: Channel, uptime: TimeInterval) {
        guard !samples.isEmpty, channelsToRecord.contains(channel) else { return }

        let (accepted, totalDropped, leadingSilence) = appendState.withLock { state -> (Bool, Int, TimeInterval?) in
            guard !state.isClosed else { return (false, 0, nil) }
            guard state.pendingCount < Self.maxPendingWrites else {
                state.droppedWriteCount += 1
                state.droppedChannels.insert(channel)
                return (false, state.droppedWriteCount, nil)
            }
            state.pendingCount += 1
            let resolvedLeading: TimeInterval?
            if state.leadingSilenceByChannel[channel] == nil {
                let activeElapsed = MeetingChannelTimelineTracker.activeElapsed(
                    at: uptime,
                    startedUptime: startedUptime,
                    completedPauses: state.completedPauses,
                    activePauseStart: state.isPaused ? state.pauseStartedUptime : nil
                )
                // Only leading integer silence samples written to disk become part of the media timeline.
                let discreteLeading = Double(Int((activeElapsed * format.sampleRate).rounded(.down))) / format.sampleRate
                state.leadingSilenceByChannel[channel] = discreteLeading
                resolvedLeading = discreteLeading
            } else {
                resolvedLeading = nil
            }
            return (true, 0, resolvedLeading)
        }
        guard accepted else {
            if totalDropped == 1 || (totalDropped > 0 && totalDropped.isMultiple(of: 50)) {
                log.warning("Meeting audio recorder queue full; dropped_chunks=\(totalDropped, privacy: .public)")
            }
            return
        }

        queue.async { [self] in
            defer {
                appendState.withLock { $0.pendingCount = max(0, $0.pendingCount - 1) }
            }
            guard !didFail && !didFinalize else { return }

            do {
                if let leadingSilence {
                    try writeInitialSilenceIfNeeded(for: channel, leadingSeconds: leadingSilence)
                }
                try write(samples, to: channel)
            } catch {
                didFail = true
                log.error("Meeting audio capture failed: \(error.localizedDescription)")
                reportFailureUnlocked(error.localizedDescription)
            }
        }
    }

    func finish() async -> URL? {
        let finished = await finishWithStems(retainMix: true)
        finished.cleanupStems()
        return finished.mixURL
    }

    /// Finalizes active stem files. When `retainMix` is `true`, produces the
    /// combined `-mix.wav` while leaving per-channel stems on disk until the
    /// returned `cleanupStems` closure runs (enabling post-meeting offline
    /// diarization over the clean unmixed stem). When `retainMix` is `false`
    /// (ephemeral stem mode), skips mixing and leaves only the recorded stems
    /// until `cleanupStems` deletes them (along with any stray `-mix.wav`).
    func finishWithStems(retainMix: Bool) async -> FinishedRecording {
        let dropped = appendState.withLock { state -> Set<Channel> in
            state.isClosed = true
            return state.droppedChannels
        }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                didFinalize = true
                guard !didFail else {
                    discardUnlocked()
                    continuation.resume(returning: FinishedRecording(
                        mixURL: nil,
                        micStemURL: nil,
                        systemStemURL: nil,
                        droppedWriteChannels: dropped,
                        cleanupStems: {}
                    ))
                    return
                }

                micFile = nil
                systemFile = nil

                let micSamples = sampleCountByChannel[.mic] ?? 0
                let systemSamples = sampleCountByChannel[.system] ?? 0
                guard micSamples > 0 || systemSamples > 0 else {
                    discardUnlocked()
                    continuation.resume(returning: FinishedRecording(
                        mixURL: nil,
                        micStemURL: nil,
                        systemStemURL: nil,
                        droppedWriteChannels: dropped,
                        cleanupStems: {}
                    ))
                    return
                }

                let resolvedMixURL: URL?
                if retainMix {
                    do {
                        if FileManager.default.fileExists(atPath: mixURL.path) {
                            try FileManager.default.removeItem(at: mixURL)
                        }

                        if micSamples > 0 && systemSamples > 0 {
                            try mixTracks()
                        } else {
                            let sourceURL = micSamples > 0 ? micURL : systemURL
                            try FileManager.default.copyItem(at: sourceURL, to: mixURL)
                        }
                        resolvedMixURL = mixURL
                    } catch {
                        log.error("Failed to finalize meeting audio: \(error.localizedDescription)")
                        reportFailureUnlocked(error.localizedDescription)
                        discardUnlocked()
                        continuation.resume(returning: FinishedRecording(
                            mixURL: nil,
                            micStemURL: nil,
                            systemStemURL: nil,
                            droppedWriteChannels: dropped,
                            cleanupStems: {}
                        ))
                        return
                    }
                } else {
                    resolvedMixURL = nil
                }

                let micStem = micSamples > 0 ? micURL : nil
                let systemStem = systemSamples > 0 ? systemURL : nil
                let capturedMicURL = micURL
                let capturedSystemURL = systemURL
                let capturedMixURL = mixURL
                let cleaned = OSAllocatedUnfairLock(initialState: false)
                let cleanup: @Sendable () -> Void = {
                    let shouldDelete = cleaned.withLock { alreadyCleaned -> Bool in
                        guard !alreadyCleaned else { return false }
                        alreadyCleaned = true
                        return true
                    }
                    guard shouldDelete else { return }
                    try? FileManager.default.removeItem(at: capturedMicURL)
                    try? FileManager.default.removeItem(at: capturedSystemURL)
                    if !retainMix {
                        try? FileManager.default.removeItem(at: capturedMixURL)
                    }
                }

                continuation.resume(returning: FinishedRecording(
                    mixURL: resolvedMixURL,
                    micStemURL: micStem,
                    systemStemURL: systemStem,
                    droppedWriteChannels: dropped,
                    cleanupStems: cleanup
                ))
            }
        }
    }

    func discard() async {
        appendState.withLock { $0.isClosed = true }
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                didFinalize = true
                discardUnlocked()
                continuation.resume()
            }
        }
    }

    private func writeInitialSilenceIfNeeded(for channel: Channel, leadingSeconds: TimeInterval) throws {
        guard wroteInitialSilenceChannels.insert(channel).inserted else { return }
        let leadingSamples = Int((leadingSeconds * format.sampleRate).rounded(.down))
        guard leadingSamples > 0 else { return }

        try writeSilence(frameCount: leadingSamples, to: channel)
    }

    private func write(_ samples: [Float], to channel: Channel) throws {
        guard let channelData = writeScratchBuffer.floatChannelData?[0] else {
            throw MeetingAudioRecorderError.bufferAllocationFailed
        }
        var offset = 0
        while offset < samples.count {
            let count = min(samples.count - offset, Self.chunkFrameCount)
            writeScratchBuffer.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                channelData.update(from: base + offset, count: count)
            }
            try file(for: channel)?.write(from: writeScratchBuffer)
            sampleCountByChannel[channel, default: 0] += count
            offset += count
        }
    }

    private func writeSilence(frameCount: Int, to channel: Channel) throws {
        var remaining = frameCount
        while remaining > 0 {
            let count = min(remaining, Self.chunkFrameCount)
            silenceScratchBuffer.frameLength = AVAudioFrameCount(count)
            try file(for: channel)?.write(from: silenceScratchBuffer)
            sampleCountByChannel[channel, default: 0] += count
            remaining -= count
        }
    }

    private func mixTracks() throws {
        onBeforeMixForTesting?()
        let micInput = try AVAudioFile(forReading: micURL)
        let systemInput = try AVAudioFile(forReading: systemURL)
        let mixOutput = try Self.makeFile(at: mixURL, format: format)
        let chunkSize = AVAudioFrameCount(Self.chunkFrameCount)

        guard let micBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkSize),
              let systemBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkSize),
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkSize),
              let mic = micBuffer.floatChannelData?[0],
              let system = systemBuffer.floatChannelData?[0],
              let output = outputBuffer.floatChannelData?[0]
        else {
            throw MeetingAudioRecorderError.bufferAllocationFailed
        }

        while true {
            micBuffer.frameLength = 0
            systemBuffer.frameLength = 0

            // `read(into:frameCount:)` throws at end of file rather than returning
            // zero frames, so stop reading each track once it is exhausted.
            if micInput.framePosition < micInput.length {
                let remaining = AVAudioFrameCount(min(AVAudioFramePosition(chunkSize), micInput.length - micInput.framePosition))
                try micInput.read(into: micBuffer, frameCount: remaining)
            }
            if systemInput.framePosition < systemInput.length {
                let remaining = AVAudioFrameCount(min(AVAudioFramePosition(chunkSize), systemInput.length - systemInput.framePosition))
                try systemInput.read(into: systemBuffer, frameCount: remaining)
            }

            let micCount = Int(micBuffer.frameLength)
            let systemCount = Int(systemBuffer.frameLength)
            let frameCount = max(micCount, systemCount)
            guard frameCount > 0 else { break }

            outputBuffer.frameLength = AVAudioFrameCount(frameCount)
            let commonCount = min(micCount, systemCount)
            var half: Float = 0.5
            var minBound: Float = -1.0
            var maxBound: Float = 1.0

            if commonCount > 0 {
                let len = vDSP_Length(commonCount)
                vDSP_vadd(mic, 1, system, 1, output, 1, len)
                vDSP_vsmul(output, 1, &half, output, 1, len)
                vDSP_vclip(output, 1, &minBound, &maxBound, output, 1, len)
            }
            if micCount > commonCount {
                let tailLen = vDSP_Length(micCount - commonCount)
                let tailOut = output.advanced(by: commonCount)
                vDSP_vsmul(mic.advanced(by: commonCount), 1, &half, tailOut, 1, tailLen)
                vDSP_vclip(tailOut, 1, &minBound, &maxBound, tailOut, 1, tailLen)
            } else if systemCount > commonCount {
                let tailLen = vDSP_Length(systemCount - commonCount)
                let tailOut = output.advanced(by: commonCount)
                vDSP_vsmul(system.advanced(by: commonCount), 1, &half, tailOut, 1, tailLen)
                vDSP_vclip(tailOut, 1, &minBound, &maxBound, tailOut, 1, tailLen)
            }

            try mixOutput.write(from: outputBuffer)
        }
    }

    private func file(for channel: Channel) -> AVAudioFile? {
        switch channel {
        case .mic:
            return micFile
        case .system:
            return systemFile
        }
    }

    private func cleanupStemFiles() {
        try? FileManager.default.removeItem(at: micURL)
        try? FileManager.default.removeItem(at: systemURL)
    }

    private func discardUnlocked() {
        didFinalize = true
        micFile = nil
        systemFile = nil
        cleanupStemFiles()
        try? FileManager.default.removeItem(at: mixURL)
    }

    private func reportFailureUnlocked(_ detail: String) {
        guard !didReportFailure else { return }
        didReportFailure = true
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = trimmed.isEmpty
            ? "Meeting audio capture failed. Recording will be saved without audio."
            : "Meeting audio capture failed: \(trimmed). Recording will be saved without audio."
        onCaptureFailed?(message)
    }

    private static func makeFile(at url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        return try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        )
    }

    static func audioDurationSeconds(at url: URL) -> TimeInterval? {
        guard FileManager.default.fileExists(atPath: url.path),
              let file = try? AVAudioFile(forReading: url),
              file.processingFormat.sampleRate > 0 else {
            return nil
        }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    /// Concatenates `existingURL` followed by `appendingURL` into `outputURL`
    /// as 16 kHz mono Float32 PCM WAV, resampling if either source differs.
    static func concatenateAudio(
        existingURL: URL,
        appendingURL: URL,
        outputURL: URL
    ) throws {
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        )!
        let fm = FileManager.default
        let parent = outputURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        let stagedURL = parent.appendingPathComponent(".\(UUID().uuidString)-\(outputURL.lastPathComponent)")
        defer { try? fm.removeItem(at: stagedURL) }

        do {
            try writeConcatenatedWAV(
                sources: [existingURL, appendingURL],
                to: stagedURL,
                targetFormat: targetFormat
            )
        }

        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }
        try fm.moveItem(at: stagedURL, to: outputURL)
    }

    private static func writeConcatenatedWAV(
        sources: [URL],
        to stagedURL: URL,
        targetFormat: AVAudioFormat
    ) throws {
        var outFile: AVAudioFile? = try makeFile(at: stagedURL, format: targetFormat)
        if let file = outFile {
            for sourceURL in sources {
                try appendAudioFile(sourceURL, into: file, targetFormat: targetFormat)
            }
        }
        // Release AVAudioFile so CoreAudio flushes the RIFF data-chunk header before move.
        outFile = nil
    }

    private static func appendAudioFile(
        _ sourceURL: URL,
        into outFile: AVAudioFile,
        targetFormat: AVAudioFormat
    ) throws {
        let inputFile = try AVAudioFile(forReading: sourceURL)
        let sourceFormat = inputFile.processingFormat
        let sourceFrameCapacity = AVAudioFrameCount(chunkFrameCount)

        let matchesTarget = sourceFormat.sampleRate == targetFormat.sampleRate
            && sourceFormat.channelCount == targetFormat.channelCount
            && sourceFormat.commonFormat == targetFormat.commonFormat
            && sourceFormat.isInterleaved == targetFormat.isInterleaved

        if matchesTarget {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: sourceFrameCapacity) else {
                throw MeetingAudioRecorderError.bufferAllocationFailed
            }
            while inputFile.framePosition < inputFile.length {
                let remaining = AVAudioFrameCount(min(
                    AVAudioFramePosition(sourceFrameCapacity),
                    inputFile.length - inputFile.framePosition
                ))
                guard remaining > 0 else { break }
                buffer.frameLength = 0
                try inputFile.read(into: buffer, frameCount: remaining)
                guard buffer.frameLength > 0 else { break }
                try outFile.write(from: buffer)
            }
            return
        }

        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat),
              let readBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: sourceFrameCapacity) else {
            throw MeetingAudioRecorderError.bufferAllocationFailed
        }
        let ratio = sourceFormat.sampleRate > 0 ? (targetFormat.sampleRate / sourceFormat.sampleRate) : 1.0
        let outputCapacity = max(
            AVAudioFrameCount(1024),
            AVAudioFrameCount(ceil(Double(sourceFrameCapacity) * ratio)) + 64
        )
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
            throw MeetingAudioRecorderError.bufferAllocationFailed
        }

        var reachedEOF = false
        while !reachedEOF {
            outputBuffer.frameLength = 0
            var didProvideInput = false
            var readError: Error?
            var conversionError: NSError?

            let status = autoreleasepool {
                converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                    if reachedEOF || inputFile.framePosition >= inputFile.length {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    if didProvideInput {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    readBuffer.frameLength = 0
                    do {
                        let remaining = AVAudioFrameCount(min(
                            AVAudioFramePosition(sourceFrameCapacity),
                            inputFile.length - inputFile.framePosition
                        ))
                        try inputFile.read(into: readBuffer, frameCount: remaining)
                        guard readBuffer.frameLength > 0 else {
                            reachedEOF = true
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                        didProvideInput = true
                        outStatus.pointee = .haveData
                        return readBuffer
                    } catch {
                        readError = error
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                }
            }

            if let readError { throw readError }
            if let conversionError { throw conversionError }
            if outputBuffer.frameLength > 0 {
                try outFile.write(from: outputBuffer)
            }
            if status == .endOfStream || status == .error || (!didProvideInput && outputBuffer.frameLength == 0) {
                break
            }
        }
    }
}

private enum MeetingAudioRecorderError: Error {
    case bufferAllocationFailed
}
