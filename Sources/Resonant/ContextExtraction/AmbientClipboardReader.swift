import Foundation

/// Ambient clipboard polling, kept off the main thread.
///
/// `-[NSPasteboard changeCount]` makes a synchronous XPC call to the pasteboard
/// daemon (APPLE-IOS-GF) and `-stringForType:` waits for the owning app's lazy
/// provider (APPLE-IOS-F5); on the main actor either call froze the app for
/// seconds. A background queue cannot safely read the same NSPasteboard
/// instance that the main actor uses for paste and Copy actions: AppKit's type
/// cache races even if polling itself is serialized (APPLE-IOS-QZ). Production
/// reads therefore run in a headless worker process with its own AppKit cache.
/// At most one worker is in flight, and it has a bounded lifetime.
final class AmbientClipboardReader: @unchecked Sendable {
    enum Outcome: Codable, Equatable, Sendable {
        /// The first read only records the clipboard that predates polling,
        /// so that content is never captured as a change.
        case baseline(changeCount: Int)
        /// The change count moved. `text` is nil when the clipboard has no
        /// plain text, the read raised, or the text was filtered out.
        case changed(changeCount: Int, text: String?)
    }

    enum PollResult: Equatable, Sendable {
        /// The first read only records the clipboard that predates polling,
        /// so that content is never captured as a change.
        case baseline(changeCount: Int)
        /// The change count moved. `text` is nil when the clipboard has no
        /// plain text, the read raised, or the text was filtered out.
        case changed(changeCount: Int, text: String?)
        /// The pasteboard change count confirmed no change since `lastChangeCount`.
        case unchanged
        /// The read did not complete (cancelled, timed out, worker error, or another read was in flight).
        case unavailable

        var outcome: Outcome? {
            switch self {
            case .baseline(let changeCount):
                return .baseline(changeCount: changeCount)
            case .changed(let changeCount, let text):
                return .changed(changeCount: changeCount, text: text)
            case .unchanged, .unavailable:
                return nil
            }
        }
    }

    /// The two pasteboard calls a poll makes. Injectable so tests never touch
    /// the real pasteboard.
    struct Pasteboard: Sendable {
        let changeCount: @Sendable () -> Int
        /// Reads `.string` with the change count it belongs to. When AppKit
        /// raises before the count is read, `lastChangeCount` comes back.
        let readString: @Sendable (_ lastChangeCount: Int) -> (
            text: String?,
            changeCount: Int,
            raisedException: Bool
        )
    }

    private let pollResult: @Sendable (Int?) -> PollResult
    private let daemonClient: DaemonClient?
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var isReadInFlight = false

    init(
        pasteboard: Pasteboard? = nil,
        worker: AmbientClipboardWorker = AmbientClipboardWorker(),
        queue: DispatchQueue = DispatchQueue(
            label: "com.resonance.resonant.ambient-clipboard",
            qos: .utility,
            autoreleaseFrequency: .workItem
        )
    ) {
        // Injection is for scripted tests. The default never touches AppKit in
        // this process, including for the initial change-count read.
        if let pasteboard {
            self.daemonClient = nil
            self.pollResult = { lastChangeCount in
                switch Self.poll(pasteboard, since: lastChangeCount) {
                case .baseline(let changeCount):
                    return .baseline(changeCount: changeCount)
                case .changed(let changeCount, let text):
                    return .changed(changeCount: changeCount, text: text)
                case nil:
                    return .unchanged
                }
            }
        } else if worker.supportsDaemonMode {
            let client = DaemonClient(worker: worker)
            self.daemonClient = client
            self.pollResult = { client.pollResult(since: $0) }
        } else {
            self.daemonClient = nil
            self.pollResult = { worker.pollResult(since: $0) }
        }
        self.queue = queue
    }

    deinit {
        daemonClient?.stop()
    }

    /// Terminates any long-lived worker process so idle/sleep states leave no child running.
    func stop() {
        daemonClient?.stop()
    }

    /// Polls once on the reader's queue. Returns nil when the clipboard is
    /// unchanged, when an earlier read is still in flight, or as soon as the
    /// caller is cancelled. A stuck read keeps the slot until it returns, so
    /// cancelling never lets a second read pile up behind it.
    func read(since lastChangeCount: Int?) async -> Outcome? {
        await readResult(since: lastChangeCount).outcome
    }

    /// Detailed poll result distinguishing confirmed `.unchanged` from `.unavailable`.
    func readResult(since lastChangeCount: Int?) async -> PollResult {
        guard !Task.isCancelled, beginRead() else { return .unavailable }
        let delivery = Delivery()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                delivery.install(continuation)
                queue.async { [self] in
                    let result = pollResult(lastChangeCount)
                    endRead()
                    delivery.resume(returning: result)
                }
            }
        } onCancel: {
            delivery.resume(returning: .unavailable)
        }
    }

    /// One poll's decision. The string is read only after the count moved.
    static func poll(_ pasteboard: Pasteboard, since lastChangeCount: Int?) -> Outcome? {
        let currentCount = pasteboard.changeCount()
        guard let lastChangeCount else { return .baseline(changeCount: currentCount) }
        // Reading the string can block on the owning app's lazy pasteboard
        // provider (APPLE-IOS-F5). An unchanged count yields nil anyway.
        guard currentCount != lastChangeCount else { return nil }

        let read = pasteboard.readString(lastChangeCount)
        guard read.changeCount != lastChangeCount else { return nil }
        guard !read.raisedException,
              let text = read.text,
              !text.isEmpty,
              text.count <= 2000,
              !looksLikeSensitive(text) else {
            return .changed(changeCount: read.changeCount, text: nil)
        }
        return .changed(changeCount: read.changeCount, text: text)
    }

    /// Skip clipboard content that looks like a secret or token.
    /// Intentionally conservative — may skip long UUIDs or SHAs to avoid capturing passwords.
    private static func looksLikeSensitive(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("\n") { return false }
        if trimmed.count > 20 && !trimmed.contains(" ") { return true }
        return false
    }

    private func beginRead() -> Bool {
        lock.withLock {
            guard !isReadInFlight else { return false }
            isReadInFlight = true
            return true
        }
    }

    private func endRead() {
        lock.withLock { isReadInFlight = false }
    }

    /// Resumes the waiting poll exactly once: with the read's result, or with
    /// `.unavailable` when the poll is cancelled first.
    private final class Delivery: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<PollResult, Never>?
        private var isResolved = false

        func install(_ continuation: CheckedContinuation<PollResult, Never>) {
            let alreadyResolved = lock.withLock {
                if isResolved { return true }
                self.continuation = continuation
                return false
            }
            // The read is dispatched only after this install, so only
            // cancellation can resolve first.
            if alreadyResolved {
                continuation.resume(returning: .unavailable)
            }
        }

        func resume(returning result: PollResult) {
            let target: CheckedContinuation<PollResult, Never>? = lock.withLock {
                guard !isResolved else { return nil }
                isResolved = true
                defer { continuation = nil }
                return continuation
            }
            target?.resume(returning: result)
        }
    }

    /// Persistent headless child process that handles clipboard polls over
    /// newline-delimited stdin/stdout JSON, avoiding a `fork+exec` per poll.
    private final class DaemonClient: @unchecked Sendable {
        private struct Session {
            let process: Process
            let stdinHandle: FileHandle
            let stdoutHandle: FileHandle
        }

        private let worker: AmbientClipboardWorker
        private let stateLock = NSLock()
        private var session: Session?

        init(worker: AmbientClipboardWorker) {
            self.worker = worker
        }

        deinit {
            stop()
        }

        func stop() {
            let current = stateLock.withLock { () -> Session? in
                let s = session
                session = nil
                return s
            }
            guard let current else { return }
            try? current.stdinHandle.close()
            if current.process.isRunning {
                kill(current.process.processIdentifier, SIGKILL)
            }
            DispatchQueue.global(qos: .utility).async {
                current.process.waitUntilExit()
                try? current.stdoutHandle.close()
            }
        }

        func pollResult(since lastChangeCount: Int?) -> PollResult {
            guard let active = acquireSession() else { return .unavailable }
            let command = "\(lastChangeCount.map(String.init) ?? "baseline")\n"
            let deadline = DispatchWorkItem { [weak self] in
                self?.killIfCurrent(process: active.process)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + worker.timeout,
                execute: deadline
            )

            do {
                try active.stdinHandle.write(contentsOf: Data(command.utf8))
            } catch {
                deadline.cancel()
                discardSession(matching: active.process)
                return .unavailable
            }

            let lineData = readLine(from: active.stdoutHandle.fileDescriptor)
            deadline.cancel()

            guard let lineData else {
                discardSession(matching: active.process)
                return .unavailable
            }
            return AmbientClipboardWorker.decodePollResult(from: lineData)
        }

        private func acquireSession() -> Session? {
            if let existing = stateLock.withLock({ session }), existing.process.isRunning {
                return existing
            }
            guard let executableURL = worker.executableURL else { return nil }
            let process = Process()
            process.executableURL = executableURL
            var args = [AmbientClipboardWorker.daemonArgument]
            if let pasteboardName = worker.pasteboardName {
                args.append(pasteboardName)
            }
            process.arguments = args

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = FileHandle.nullDevice

            do {
                try process.run()
            } catch {
                try? stdinPipe.fileHandleForWriting.close()
                try? stdoutPipe.fileHandleForReading.close()
                return nil
            }

            // Close parent copies of child-side pipe ends so EOF works as expected.
            try? stdinPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()

            let created = Session(
                process: process,
                stdinHandle: stdinPipe.fileHandleForWriting,
                stdoutHandle: stdoutPipe.fileHandleForReading
            )
            let previous = stateLock.withLock { () -> Session? in
                let old = session
                session = created
                return old
            }
            if let previous {
                try? previous.stdinHandle.close()
                if previous.process.isRunning {
                    kill(previous.process.processIdentifier, SIGKILL)
                }
                DispatchQueue.global(qos: .utility).async {
                    previous.process.waitUntilExit()
                    try? previous.stdoutHandle.close()
                }
            }
            return created
        }

        private func killIfCurrent(process target: Process) {
            let shouldKill = stateLock.withLock { session?.process === target }
            guard shouldKill, target.isRunning else { return }
            kill(target.processIdentifier, SIGKILL)
        }

        private func discardSession(matching target: Process) {
            let stale = stateLock.withLock { () -> Session? in
                guard session?.process === target else { return nil }
                let s = session
                session = nil
                return s
            }
            guard let stale else { return }
            try? stale.stdinHandle.close()
            if stale.process.isRunning {
                kill(stale.process.processIdentifier, SIGKILL)
            }
            DispatchQueue.global(qos: .utility).async {
                stale.process.waitUntilExit()
                try? stale.stdoutHandle.close()
            }
        }

        private func readLine(from fd: Int32) -> Data? {
            var data = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(fd, &chunk, chunk.count)
                if count > 0 {
                    if let newlineIndex = chunk.prefix(count).firstIndex(of: 0x0A) {
                        data.append(contentsOf: chunk.prefix(newlineIndex))
                        return data
                    }
                    data.append(contentsOf: chunk.prefix(count))
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    return nil
                }
            }
        }
    }
}
