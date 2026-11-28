@preconcurrency import AVFoundation
import os

/// Bounds the capture → transcriber audio streams.
///
/// The transcriber's ingest loop does no ASR, so it normally keeps pace with the
/// hardware and this limit is never reached. It exists so a stalled consumer on an
/// overloaded machine costs a bounded amount of memory instead of growing for the
/// rest of the meeting.
enum MeetingAudioStreamBackpressure {
    /// Capture buffers are ~10–20 ms each, so this is roughly a minute of audio
    /// (tens of MB at 48 kHz stereo) before the oldest buffers are dropped.
    static let maxBufferedAudioBuffers = 4096

    static var bufferingPolicy: AsyncStream<AVAudioPCMBuffer>.Continuation.BufferingPolicy {
        .bufferingNewest(maxBufferedAudioBuffers)
    }

    static var eventBufferingPolicy: AsyncStream<MeetingAudioStreamEvent>.Continuation.BufferingPolicy {
        .bufferingNewest(maxBufferedAudioBuffers)
    }
}

/// Counts buffers dropped by a bounded stream. Safe to call from audio callbacks:
/// it only logs when the count reaches a power of two.
final class MeetingAudioDropCounter: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    private let channelLabel: String
    private let log = Logger.resonant("MeetingAudioBackpressure")

    init(channelLabel: String) {
        self.channelLabel = channelLabel
    }

    var droppedBufferCount: Int {
        count.withLock { $0 }
    }

    func record(_ result: AsyncStream<AVAudioPCMBuffer>.Continuation.YieldResult) {
        guard case .dropped = result else { return }
        incrementAndLog()
    }

    func record(_ outcome: MeetingAudioPauseGate.YieldOutcome) {
        guard case .yielded(let result) = outcome,
              case .dropped = result else { return }
        incrementAndLog()
    }

    private func incrementAndLog() {
        let total = count.withLock { value -> Int in
            value += 1
            return value
        }
        if total & (total - 1) == 0 {
            log.error("Audio stream backlog full channel=\(self.channelLabel, privacy: .public) dropped_buffers=\(total, privacy: .public)")
        }
    }
}
