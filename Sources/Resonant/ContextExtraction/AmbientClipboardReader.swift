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

    private let poll: @Sendable (Int?) -> Outcome?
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
            self.poll = { Self.poll(pasteboard, since: $0) }
        } else {
            self.poll = { worker.poll(since: $0) }
        }
        self.queue = queue
    }

    /// Polls once on the reader's queue. Returns nil when the clipboard is
    /// unchanged, when an earlier read is still in flight, or as soon as the
    /// caller is cancelled. A stuck read keeps the slot until it returns, so
    /// cancelling never lets a second read pile up behind it.
    func read(since lastChangeCount: Int?) async -> Outcome? {
        guard !Task.isCancelled, beginRead() else { return nil }
        let delivery = Delivery()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                delivery.install(continuation)
                queue.async { [self] in
                    let outcome = poll(lastChangeCount)
                    endRead()
                    delivery.resume(returning: outcome)
                }
            }
        } onCancel: {
            delivery.resume(returning: nil)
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

    /// Resumes the waiting poll exactly once: with the read's outcome, or with
    /// nil when the poll is cancelled first.
    private final class Delivery: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Outcome?, Never>?
        private var isResolved = false

        func install(_ continuation: CheckedContinuation<Outcome?, Never>) {
            let alreadyResolved = lock.withLock {
                if isResolved { return true }
                self.continuation = continuation
                return false
            }
            // The read is dispatched only after this install, so only
            // cancellation can resolve first.
            if alreadyResolved {
                continuation.resume(returning: nil)
            }
        }

        func resume(returning outcome: Outcome?) {
            let target: CheckedContinuation<Outcome?, Never>? = lock.withLock {
                guard !isResolved else { return nil }
                isResolved = true
                defer { continuation = nil }
                return continuation
            }
            target?.resume(returning: outcome)
        }
    }
}
