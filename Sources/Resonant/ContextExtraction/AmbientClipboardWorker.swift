import AppKit
import Foundation
import ObjCExceptionCatcher

/// One bounded poll in a separate process. A slow pasteboard provider can
/// neither block the UI nor retain a worker forever. The executable's worker
/// entry point runs before AppDelegate, analytics, or any persistence starts.
struct AmbientClipboardWorker: Sendable {
    static let argument = "--ambient-clipboard-poll"
    static let daemonArgument = "--ambient-clipboard-daemon"

    var executableURL: URL? = Bundle.main.executableURL
    var pasteboardName: String?
    var timeout: TimeInterval = 2

    var supportsDaemonMode: Bool {
        guard let executableURL else { return false }
        if executableURL == Bundle.main.executableURL { return true }
        return executableURL.lastPathComponent == "Resonant"
    }

    /// Called only on AmbientClipboardReader's utility queue.
    func poll(since lastChangeCount: Int?) -> AmbientClipboardReader.Outcome? {
        pollResult(since: lastChangeCount).outcome
    }

    /// Detailed worker poll distinguishing confirmed `.unchanged` from `.unavailable`.
    func pollResult(since lastChangeCount: Int?) -> AmbientClipboardReader.PollResult {
        guard let executableURL else { return .unavailable }
        let process = Process()
        process.executableURL = executableURL
        process.arguments = [Self.argument, lastChangeCount.map(String.init) ?? "baseline"]
        if let pasteboardName { process.arguments?.append(pasteboardName) }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return .unavailable
        }

        let lifetime = Lifetime(process)
        let deadline = DispatchWorkItem { lifetime.terminateIfRunning() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer {
            lifetime.finish()
            deadline.cancel()
            try? output.fileHandleForReading.close()
        }

        // Drain before waiting so even a large Unicode string cannot fill the
        // pipe and deadlock the worker. The deadline also releases this read.
        let data = try? output.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0,
              let data
        else {
            return .unavailable
        }
        return Self.decodePollResult(from: data)
    }

    static func decodePollResult(from data: Data) -> AmbientClipboardReader.PollResult {
        let decoded: AmbientClipboardReader.Outcome?
        do {
            decoded = try JSONDecoder().decode(AmbientClipboardReader.Outcome?.self, from: data)
        } catch {
            return .unavailable
        }
        switch decoded {
        case .baseline(let changeCount):
            return .baseline(changeCount: changeCount)
        case .changed(let changeCount, let text):
            return .changed(changeCount: changeCount, text: text)
        case nil:
            return .unchanged
        }
    }

    /// Invoked synchronously on the worker's main thread, never in the GUI.
    @MainActor
    static func run(arguments: [String]) -> Int32 {
        guard (1...2).contains(arguments.count),
              let lastChangeCount = parseLastChangeCount(arguments[0]) else {
            return 2
        }
        let name = arguments.count == 2 ? arguments[1] : nil
        let pasteboard = makePasteboard(named: name)
        let outcome = AmbientClipboardReader.poll(pasteboard, since: lastChangeCount.value)
        do {
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(outcome))
            return 0
        } catch {
            return 1
        }
    }

    /// Long-lived worker loop reading one `baseline` or integer `changeCount`
    /// request per line on stdin and emitting one JSON outcome line on stdout.
    @MainActor
    static func runDaemon(arguments: [String]) -> Int32 {
        guard arguments.count <= 1 else { return 2 }
        let name = arguments.first
        let pasteboard = makePasteboard(named: name)
        let encoder = JSONEncoder()
        while let rawLine = readLine(strippingNewline: true) {
            let keepGoing = autoreleasepool { () -> Bool in
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return true }
                guard let parsed = parseLastChangeCount(trimmed) else { return false }
                let outcome = AmbientClipboardReader.poll(pasteboard, since: parsed.value)
                guard let encoded = try? encoder.encode(outcome) else { return false }
                var line = encoded
                line.append(0x0A)
                do {
                    try FileHandle.standardOutput.write(contentsOf: line)
                    return true
                } catch {
                    return false
                }
            }
            if !keepGoing { break }
        }
        return 0
    }

    private static func parseLastChangeCount(_ token: String) -> (value: Int?, valid: Bool)? {
        if token == "baseline" {
            return (nil, true)
        }
        if let count = Int(token) {
            return (count, true)
        }
        return nil
    }

    private static func makePasteboard(named name: String?) -> AmbientClipboardReader.Pasteboard {
        AmbientClipboardReader.Pasteboard(
            changeCount: { Self.pasteboard(named: name).changeCount },
            readString: { previous in
                var count = previous
                var exception: NSException?
                let text = ObjCSafePasteboardString(Self.pasteboard(named: name), .string, &count, &exception)
                return (text, count, exception != nil)
            }
        )
    }

    private static func pasteboard(named name: String?) -> NSPasteboard {
        name.map { NSPasteboard(name: NSPasteboard.Name($0)) } ?? .general
    }

    private final class Lifetime: @unchecked Sendable {
        private let lock = NSLock()
        private let process: Process
        private var finished = false

        init(_ process: Process) { self.process = process }

        func finish() { lock.withLock { finished = true } }

        func terminateIfRunning() {
            lock.withLock {
                guard !finished, process.isRunning else { return }
                // This is our headless child, not the running app. SIGKILL
                // also bounds a provider that is stuck in synchronous XPC.
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }
}
