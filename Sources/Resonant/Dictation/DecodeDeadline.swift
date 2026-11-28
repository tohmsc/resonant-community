import Foundation

/// Bounds a decode that cannot be cancelled cooperatively. CoreML/ANE inference
/// ignores task cancellation, so a wedged prediction would otherwise hold the
/// finishing phase — and every later hotkey press — until relaunch. On expiry
/// the caller stops waiting; the abandoned work keeps running detached and its
/// late result is dropped.
enum DecodeDeadline {
    /// Parakeet decodes far faster than real time, so 3× the clip length only
    /// trips on a genuine hang, never on thermal slowdown.
    static func budget(forAudioDuration duration: TimeInterval) -> Duration {
        .seconds(max(30, duration * 3))
    }

    static func run<T: Sendable>(
        timeout: Duration,
        onTimeout: @escaping @Sendable () -> Void = {},
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = Gate<T>()
        let work = Task {
            do {
                gate.resume(with: .success(try await operation()))
            } catch {
                gate.resume(with: .failure(error))
            }
        }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            gate.resume(with: .failure(DictationError.transcriptionTimedOut))
            work.cancel()
        }
        defer { timer.cancel() }
        // Cancellation is forwarded, not raced: callers rely on a cancelled
        // decode having actually quiesced before they tear down its inputs.
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    gate.install(continuation)
                }
            } onCancel: {
                work.cancel()
            }
        } catch DictationError.transcriptionTimedOut {
            // Invalidate the wedged decoder before returning control to the
            // caller, which may immediately start another dictation.
            onTimeout()
            throw DictationError.transcriptionTimedOut
        }
    }

    private final class Gate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var pending: Result<T, Error>?
        private var finished = false

        func install(_ continuation: CheckedContinuation<T, Error>) {
            let ready: Result<T, Error>? = lock.withLock {
                if let pending {
                    self.pending = nil
                    return pending
                }
                self.continuation = continuation
                return nil
            }
            if let ready {
                continuation.resume(with: ready)
            }
        }

        func resume(with result: Result<T, Error>) {
            let target: CheckedContinuation<T, Error>? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                guard let continuation else {
                    pending = result
                    return nil
                }
                self.continuation = nil
                return continuation
            }
            target?.resume(with: result)
        }
    }
}
