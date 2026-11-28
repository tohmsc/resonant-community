@preconcurrency import AVFoundation
import FluidAudio

/// Delivers audio-tap buffers to a streaming recognizer in capture order.
///
/// Spawning a `Task` per buffer from the tap gives no ordering guarantee and, on a
/// busy machine, piles up one task per buffer. A single consumer keeps the audio in
/// order with one long-lived task. The forwarder is owned by the tap closure, so
/// removing the tap finishes the stream and ends the consumer.
final class StreamingAudioForwarder: Sendable {
    private let continuation: AsyncStream<AVAudioPCMBuffer>.Continuation

    init(manager: SlidingWindowAsrManager) {
        let (stream, continuation) = AsyncStream<AVAudioPCMBuffer>.makeStream()
        self.continuation = continuation
        Task.detached(priority: .userInitiated) {
            for await buffer in stream {
                await manager.streamAudio(buffer)
            }
        }
    }

    deinit {
        continuation.finish()
    }

    /// The recognizer reads `buffer` on another thread, so finish reading it
    /// first: its channel-pointer table is built lazily, without a lock
    /// (APPLE-IOS-XB).
    func send(_ buffer: AVAudioPCMBuffer) {
        continuation.yield(buffer)
    }
}
