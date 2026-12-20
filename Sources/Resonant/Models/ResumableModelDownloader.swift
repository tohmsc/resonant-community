import CryptoKit
import Foundation
import OSLog

/// The exact files a model needs, pinned to one repo commit.
struct ModelFileManifest: Sendable {
    struct File: Sendable, Equatable {
        let path: String
        let size: Int64
        let sha256: String
    }

    let repo: String
    let revision: String
    let files: [File]

    var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    var approximateSizeText: String {
        Self.formatApproximateByteSize(totalBytes)
    }

    static func formatApproximateByteSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "Built-in" }
        let gb = Double(bytes) / 1_000_000_000
        if gb >= 1.0 {
            return String(format: "~%.1f GB", gb)
        }
        let mb = max(1, Int((Double(bytes) / 1_000_000).rounded()))
        return "~\(mb) MB"
    }
}

enum ModelDownloadError: LocalizedError {
    case http(status: Int, path: String)
    case integrity(path: String)
    case exhausted(path: String, underlying: Error?)

    var errorDescription: String? {
        switch self {
        case .http(let status, _):
            return status == 429 || status == 503
                ? "The model host is busy right now. Wait a minute, then retry."
                : "The model host refused the download (HTTP \(status)). Check your network or VPN, then retry."
        case .integrity:
            return "A downloaded model file was corrupted in transit. Retry to fetch it again."
        case .exhausted(_, let underlying):
            let detail = underlying.map { " (\($0.localizedDescription))" } ?? ""
            return "The connection kept dropping\(detail). Your progress is saved — retry to continue."
        }
    }
}

/// Fetches a manifest's files into a cache directory.
///
/// Nine tenths of Parakeet v3 is one 445 MB weights file. A downloader that
/// restarts that file from zero on every dropped connection cannot finish on a
/// flaky link, so each file streams into a `.partial` sibling and resumes with
/// an HTTP `Range` request. Every file is SHA-256 verified before it is moved
/// into place: a truncated or tampered file never reaches Core ML.
struct ResumableModelDownloader: Sendable {
    typealias Progress = @Sendable (_ completedBytes: Int64, _ totalBytes: Int64) -> Void

    private static let log = Logger.resonant("ResumableModelDownloader")

    /// Our R2 copy of every pinned file. `scripts/mirror_models.py` fills it,
    /// and release.sh runs that script before each release.
    static let mirrorBaseURL = URL(string: "https://downloads.onresonant.com/models")!
    static let huggingFaceBaseURL = URL(string: "https://huggingface.co")!

    let manifest: ModelFileManifest
    /// Tried in order. Each must serve `<base>/<repo>/resolve/<revision>/<path>`.
    /// The mirror goes first: HuggingFace is slow or blocked on some networks,
    /// and an outage there would otherwise stop onboarding.
    var baseURLs: [URL] = [Self.mirrorBaseURL, Self.huggingFaceBaseURL]
    /// Consecutive failures tolerated on one file *without any new bytes*.
    /// Attempts that make progress never count against the budget.
    var maxStalledAttempts = 5
    /// Periodic byte-progress heartbeat so slow connections still refresh the
    /// caller's stall watchdog before transferring a full 1 MiB chunk.
    var progressHeartbeatInterval: TimeInterval = 2.0
    var session: URLSession = .shared
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    func download(to directory: URL, onProgress: @escaping Progress) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        ModelCacheBackupExclusion.excludeDirectory(directory, fileManager: fm)
        let total = manifest.totalBytes
        var completed: Int64 = 0
        // The host that delivered one file is asked first for the next, so a
        // mirror that is down costs one failed attempt, not one per file.
        var host = 0

        for file in manifest.files {
            try Task.checkCancellation()
            let destination = directory.appendingPathComponent(file.path)
            if Self.existingFileIsValid(destination, file: file) {
                completed += file.size
                onProgress(completed, total)
                continue
            }
            try fm.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let base = completed
            host = try await fetch(file, to: destination, firstHost: host) { fileBytes in
                onProgress(base + fileBytes, total)
            }
            completed += file.size
            onProgress(completed, total)
        }
    }

    /// Large files are trusted by size once in place — they were hashed before
    /// the move, and rehashing 445 MB on every launch check is wasted work.
    /// Small files are cheap, so they are rehashed.
    static func existingFileIsValid(_ url: URL, file: ModelFileManifest.File) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path), fileSize(url) == file.size else {
            return false
        }
        guard file.size <= 4 * 1024 * 1024 else { return true }
        return (try? sha256(of: url)) == file.sha256
    }

    /// Full byte-size and SHA-256 verification across every file in a manifest,
    /// run off the main actor before any load-failure recovery purges verified caches.
    static func verifyManifest(
        _ manifest: ModelFileManifest,
        in directory: URL
    ) async throws -> DownloadedModelIntegrity {
        let task = Task.detached(priority: .utility) { () throws -> DownloadedModelIntegrity in
            let fm = FileManager.default
            for file in manifest.files {
                try Task.checkCancellation()
                let url = directory.appendingPathComponent(file.path)
                let actualSize: Int64
                do {
                    let attributes = try fm.attributesOfItem(atPath: url.path)
                    if attributes[.type] as? FileAttributeType == .typeDirectory {
                        return .corrupt
                    }
                    guard let sizeNumber = attributes[.size] as? NSNumber else {
                        return .unverifiable
                    }
                    actualSize = sizeNumber.int64Value
                } catch {
                    return isMissingFileError(error) ? .corrupt : .unverifiable
                }
                guard actualSize == file.size else {
                    return .corrupt
                }
                do {
                    try Task.checkCancellation()
                    let actualHash = try sha256(of: url)
                    try Task.checkCancellation()
                    if actualHash != file.sha256 {
                        return .corrupt
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    return isMissingFileError(error) ? .corrupt : .unverifiable
                }
            }
            return .verified
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func isMissingFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain
            && (nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError) {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(POSIXErrorCode.ENOENT.rawValue) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isMissingFileError(underlying)
        }
        return false
    }

    // MARK: - One file

    /// Returns the index in `baseURLs` of the host that delivered the file.
    private func fetch(
        _ file: ModelFileManifest.File,
        to destination: URL,
        firstHost: Int,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) async throws -> Int {
        let partial = destination.appendingPathExtension("partial")
        var stalledAttempts = 0
        var lastError: Error?
        // Indices into `baseURLs`, in the order they get a turn.
        var hosts = Array(baseURLs.indices[firstHost...]) + Array(baseURLs.indices[..<firstHost])
        var turn = 0

        while stalledAttempts < maxStalledAttempts {
            try Task.checkCancellation()
            let offsetBefore = Self.fileSize(partial)
            let host = hosts[turn]
            do {
                try await transfer(file, from: baseURLs[host], into: partial, onBytes: onBytes)
                guard try Self.sha256(of: partial) == file.sha256 else {
                    try? FileManager.default.removeItem(at: partial)
                    throw ModelDownloadError.integrity(path: file.path)
                }
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: partial, to: destination)
                return host
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                let madeProgress = Self.fileSize(partial) > offsetBefore
                Self.log.error(
                    "Model file attempt failed path=\(file.path, privacy: .public) host=\(baseURLs[host].host() ?? "", privacy: .public) progress=\(madeProgress, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
                if hosts.count > 1, Self.hostLacksFile(error) {
                    // An answer, not a stall: this host will never have the
                    // file. Drop it and ask the next one now.
                    hosts.remove(at: turn)
                    turn %= hosts.count
                    continue
                }
                stalledAttempts = madeProgress ? 0 : stalledAttempts + 1
                // A host that was delivering keeps the file. One that was
                // not gives the next host a turn.
                if !madeProgress {
                    turn = (turn + 1) % hosts.count
                }
                // The caller's stall watchdog reads silence as a hang; a tick
                // tells it this pause is a deliberate backoff.
                onBytes(Self.fileSize(partial))
                try await sleep(Self.backoff(after: error, stalledAttempts: stalledAttempts))
            }
        }
        if let known = lastError as? ModelDownloadError {
            throw known
        }
        throw ModelDownloadError.exhausted(path: file.path, underlying: lastError)
    }

    /// The host answered, and the answer was that it does not have the file.
    static func hostLacksFile(_ error: Error) -> Bool {
        guard case ModelDownloadError.http(let status, _) = error else { return false }
        return status == 403 || status == 404 || status == 410
    }

    /// Rate limits use a multi-minute window, so they wait longer than a
    /// dropped connection — but stay under the caller's 120 s stall budget.
    static func backoff(after error: Error, stalledAttempts: Int) -> Duration {
        if case ModelDownloadError.http(let status, _) = error, status == 429 || status == 503 {
            return .seconds(60)
        }
        return .seconds(min(30, 2 * max(1, stalledAttempts) * max(1, stalledAttempts)))
    }

    private func transfer(
        _ file: ModelFileManifest.File,
        from base: URL,
        into partial: URL,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) async throws {
        var offset = Self.fileSize(partial)
        if offset > file.size {
            try? FileManager.default.removeItem(at: partial)
            offset = 0
        }
        if offset == file.size, offset > 0 { return }

        // `appending(path:)` keeps a base's own path (the mirror's `/models`),
        // which resolving relative to it would drop.
        let url = base.appending(path: "\(manifest.repo)/resolve/\(manifest.revision)/\(file.path)")
        var request = URLRequest(url: url, timeoutInterval: 60)
        if offset > 0 {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }

        let sink = FileSink(
            partial: partial,
            path: file.path,
            requestedOffset: offset,
            progressHeartbeatInterval: progressHeartbeatInterval,
            onBytes: onBytes
        )
        let task = session.dataTask(with: request)
        task.delegate = sink
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                sink.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - Helpers

    /// `URL.resourceValues` caches per URL object, so a second read of a
    /// growing `.partial` returns the first answer. Resume offsets must be live.
    static func fileSize(_ url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else {
                break
            }
            try Task.checkCancellation()
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Streams one response body onto the end of the `.partial` file. URLSession
/// serializes delegate callbacks per task, so the mutable state needs no lock.
private final class FileSink: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    var continuation: CheckedContinuation<Void, Error>?
    private let partial: URL
    private let path: String
    private let requestedOffset: Int64
    private let progressHeartbeatInterval: TimeInterval
    private let onBytes: @Sendable (Int64) -> Void
    private var handle: FileHandle?
    private var written: Int64 = 0
    private var lastReported: Int64 = 0
    private var lastReportedUptime: TimeInterval = 0
    private var failure: Error?

    init(
        partial: URL,
        path: String,
        requestedOffset: Int64,
        progressHeartbeatInterval: TimeInterval = 2.0,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) {
        self.partial = partial
        self.path = path
        self.requestedOffset = requestedOffset
        self.progressHeartbeatInterval = progressHeartbeatInterval
        self.onBytes = onBytes
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        do {
            switch status {
            case 206 where requestedOffset > 0:
                written = requestedOffset
            case 200:
                // The host ignored the Range header: start the file over.
                try? FileManager.default.removeItem(at: partial)
                written = 0
            case 416:
                // The partial no longer lines up with the remote file.
                try? FileManager.default.removeItem(at: partial)
                throw ModelDownloadError.http(status: status, path: path)
            default:
                throw ModelDownloadError.http(status: status, path: path)
            }
            if !FileManager.default.fileExists(atPath: partial.path) {
                FileManager.default.createFile(atPath: partial.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: partial)
            try handle.seekToEnd()
            self.handle = handle
            lastReported = written
            lastReportedUptime = ProcessInfo.processInfo.systemUptime
            onBytes(written)
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try handle?.write(contentsOf: data)
            written += Int64(data.count)
            let now = ProcessInfo.processInfo.systemUptime
            // Chunks arrive thousands of times a second; throttle normal ticks to
            // 1 MiB while still emitting a periodic heartbeat on slow links.
            if written - lastReported >= 1 << 20
                || (written > lastReported && now - lastReportedUptime >= progressHeartbeatInterval) {
                lastReported = written
                lastReportedUptime = now
                onBytes(written)
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        let continuation = continuation
        self.continuation = nil
        if let failure {
            continuation?.resume(throwing: failure)
        } else if let error {
            let cancelled = (error as? URLError)?.code == .cancelled
            continuation?.resume(throwing: cancelled ? CancellationError() : error)
        } else {
            continuation?.resume()
        }
    }
}
