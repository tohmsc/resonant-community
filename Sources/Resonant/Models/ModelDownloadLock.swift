import Darwin
import FluidAudio
import Foundation
import os

/// Cross-process advisory lock over the shared FluidAudio model cache.
///
/// The app is unsandboxed, so the dev build (com.resonance.resonant.dev) and the
/// release build both write to `~/Library/Application Support/FluidAudio/Models`.
/// FluidAudio's downloader skips files that already exist and moves temp files
/// into place with no locking, so two concurrent downloads interleave one's
/// remove/move against the other's existence check and leave a half-written
/// bundle behind. A single `flock`'d file beside the cache serializes whole
/// downloads across processes.
enum ModelDownloadLock {

    private static let log = Logger.resonant("ModelDownloadLock")

    private static let lockFileName = ".resonant-download.lock"
    private static let retryPollInterval: Duration = .milliseconds(200)

    /// Runs `body` while holding the exclusive cache lock. If the lock cannot
    /// be created (unwritable cache parent, …) the download proceeds unlocked —
    /// a contention risk beats refusing to install the model.
    static func withLock<T>(
        reportingWaitTo onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void,
        in directory: URL? = nil,
        onContention: (@Sendable () -> Void)? = nil,
        _ body: () async throws -> T
    ) async throws -> T {
        onProgress(ModelDownloadProgress(fraction: 0, phase: .preparing))
        let lockDir = directory ?? MLModelConfigurationUtils.defaultModelsDirectory()
        let descriptor = try await acquire(in: lockDir, onContention: onContention)
        defer { release(descriptor) }
        return try await body()
    }

    private static func acquire(
        in directory: URL,
        onContention: (@Sendable () -> Void)?
    ) async throws -> Int32? {
        guard let descriptor = openLockFile(in: directory) else {
            return nil
        }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR {
                continue
            }
            if code != EWOULDBLOCK {
                log.error("Model cache lock unavailable (flock failed: \(code, privacy: .public))")
                close(descriptor)
                return nil
            }
            onContention?()
            if Task.isCancelled {
                close(descriptor)
                throw CancellationError()
            }
            do {
                try await Task.sleep(for: retryPollInterval)
            } catch {
                close(descriptor)
                throw error
            }
        }
        return descriptor
    }

    private static func openLockFile(in modelsDirectory: URL) -> Int32? {
        do {
            try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        } catch {
            log.error("Model cache directory unavailable (\(error.localizedDescription, privacy: .public))")
            return nil
        }
        let url = modelsDirectory.appendingPathComponent(lockFileName)
        _ = ModelCacheBackupExclusion.excludeDirectory(modelsDirectory)

        let descriptor = open(url.path, O_CREAT | O_RDWR, 0o644)
        guard descriptor >= 0 else {
            log.error("Model cache lock unavailable (open failed: \(errno, privacy: .public))")
            return nil
        }
        return descriptor
    }

    private static func release(_ descriptor: Int32?) {
        guard let descriptor else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
