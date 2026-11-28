@preconcurrency import AVFoundation
import Foundation
import os

/// In-band audio stream events carrying the pause generation and capture uptime
/// stamped at hardware callback time so stalled ingest loops never misclassify
/// pre-pause or paused audio after resume.
enum MeetingAudioStreamEvent: @unchecked Sendable {
    case buffer(AVAudioPCMBuffer, generation: UInt64, captureUptime: TimeInterval)
    case pauseBoundary(generation: UInt64)
}

/// Capture-time pause gate serialized under an unfair lock so audio buffers
/// arriving during pause are dropped immediately before copying/queuing, while
/// pause transitions inject an in-band boundary generation into the consumer stream.
final class MeetingAudioPauseGate: @unchecked Sendable {

    enum YieldOutcome {
        case droppedWhilePaused
        case yielded(AsyncStream<MeetingAudioStreamEvent>.Continuation.YieldResult)
    }

    private struct State {
        var isPaused: Bool
        var generation: UInt64 = 0
        var continuation: AsyncStream<MeetingAudioStreamEvent>.Continuation?
    }

    private let state: OSAllocatedUnfairLock<State>

    init(
        initiallyPaused: Bool = false,
        initialGeneration: UInt64 = 0,
        continuation: AsyncStream<MeetingAudioStreamEvent>.Continuation
    ) {
        self.state = OSAllocatedUnfairLock(initialState: State(
            isPaused: initiallyPaused,
            generation: initialGeneration,
            continuation: continuation
        ))
    }

    var isPaused: Bool {
        state.withLock { $0.isPaused }
    }

    var currentGeneration: UInt64 {
        state.withLock { $0.generation }
    }

    func yieldBuffer(
        _ buffer: AVAudioPCMBuffer,
        captureUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> YieldOutcome {
        state.withLock { s in
            guard !s.isPaused, let continuation = s.continuation else {
                return .droppedWhilePaused
            }
            return .yielded(continuation.yield(.buffer(buffer, generation: s.generation, captureUptime: captureUptime)))
        }
    }

    @discardableResult
    func setPaused(_ paused: Bool, generation: UInt64? = nil) -> UInt64 {
        state.withLock { s in
            guard s.isPaused != paused else {
                if let generation, generation > s.generation {
                    s.generation = generation
                }
                return s.generation
            }
            s.isPaused = paused
            if paused {
                s.generation = generation.map { max($0, s.generation &+ 1) } ?? (s.generation &+ 1)
                _ = s.continuation?.yield(.pauseBoundary(generation: s.generation))
            } else if let generation, generation > s.generation {
                s.generation = generation
            }
            return s.generation
        }
    }

    func finish() {
        let continuation = state.withLock { s -> AsyncStream<MeetingAudioStreamEvent>.Continuation? in
            let current = s.continuation
            s.continuation = nil
            return current
        }
        continuation?.finish()
    }
}

/// Tracks per-channel leading silence (discrete 16 kHz frames) and cumulative
/// pause wall-clock offsets indexed by pause generation, independent of whether
/// WAV recording is enabled.
final class MeetingChannelTimelineTracker: @unchecked Sendable {
    private struct State: Sendable {
        var isPaused = false
        var pauseStartedUptime: TimeInterval?
        var pausedDurationUptime: TimeInterval = 0
        var completedPauses: [(start: TimeInterval, end: TimeInterval)] = []
        var currentGeneration: UInt64 = 0
        var cumulativePauseByGeneration: [UInt64: TimeInterval] = [0: 0]
        var leadingSilenceByChannel: [MeetingAudioRecorder.Channel: TimeInterval] = [:]
    }

    private let startedUptime: TimeInterval
    private let sampleRate: Double
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(startedUptime: TimeInterval, sampleRate: Double = 16_000) {
        self.startedUptime = startedUptime
        self.sampleRate = sampleRate
    }

    var currentPauseGeneration: UInt64 {
        state.withLock { $0.currentGeneration }
    }

    @discardableResult
    func setPaused(_ paused: Bool, uptime: TimeInterval) -> UInt64 {
        state.withLock { s in
            guard s.isPaused != paused else { return s.currentGeneration }
            s.isPaused = paused
            if paused {
                s.pauseStartedUptime = uptime
                s.currentGeneration &+= 1
                return s.currentGeneration
            } else {
                if let pauseStart = s.pauseStartedUptime {
                    let end = max(pauseStart, uptime)
                    s.completedPauses.append((start: pauseStart, end: end))
                    s.pausedDurationUptime += (end - pauseStart)
                }
                s.pauseStartedUptime = nil
                s.cumulativePauseByGeneration[s.currentGeneration] = s.pausedDurationUptime
                return s.currentGeneration
            }
        }
    }

    func recordFirstAudioIfNeeded(
        channel: MeetingAudioRecorder.Channel,
        captureUptime: TimeInterval
    ) {
        state.withLock { s in
            guard s.leadingSilenceByChannel[channel] == nil else { return }
            let activeElapsed = Self.activeElapsed(
                at: captureUptime,
                startedUptime: startedUptime,
                completedPauses: s.completedPauses,
                activePauseStart: s.isPaused ? s.pauseStartedUptime : nil
            )
            let discreteLeading = Double(Int((activeElapsed * sampleRate).rounded(.down))) / sampleRate
            s.leadingSilenceByChannel[channel] = discreteLeading
        }
    }

    static func activeElapsed(
        at captureUptime: TimeInterval,
        startedUptime: TimeInterval,
        completedPauses: [(start: TimeInterval, end: TimeInterval)],
        activePauseStart: TimeInterval?
    ) -> TimeInterval {
        let rawElapsed = captureUptime - startedUptime
        guard rawElapsed > 0 else { return 0 }

        var pausedOverlap: TimeInterval = 0
        for pause in completedPauses {
            let clampedStart = max(startedUptime, pause.start)
            let clampedEnd = min(captureUptime, pause.end)
            if clampedEnd > clampedStart {
                pausedOverlap += clampedEnd - clampedStart
            }
        }
        if let activePauseStart {
            let clampedStart = max(startedUptime, activePauseStart)
            if captureUptime > clampedStart {
                pausedOverlap += captureUptime - clampedStart
            }
        }
        return max(0, rawElapsed - pausedOverlap)
    }

    func leadingSilenceSeconds(for channel: MeetingAudioRecorder.Channel) -> TimeInterval {
        state.withLock { $0.leadingSilenceByChannel[channel] ?? 0 }
    }

    func wallClockPauseOffset(forPauseGeneration generation: UInt64) -> TimeInterval {
        state.withLock { s in
            if let exact = s.cumulativePauseByGeneration[generation] {
                return exact
            }
            let prior = s.cumulativePauseByGeneration
                .filter { $0.key <= generation }
                .max(by: { $0.key < $1.key })?
                .value
            return prior ?? s.pausedDurationUptime
        }
    }
}
