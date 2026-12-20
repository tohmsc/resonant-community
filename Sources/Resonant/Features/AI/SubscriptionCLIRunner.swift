import Darwin
import Foundation
import os

enum SubscriptionCLIRunner {

    enum CLIError: LocalizedError, Sendable {
        case invalidCLI(String)
        case timedOut
        case nonZeroExit(Int32)
        case emptyOutput

        var errorDescription: String? {
            switch self {
            case .invalidCLI(let name):
                return "Unsupported CLI tool: \(name). Supported CLIs are Claude Code, Codex CLI, and Gemini CLI."
            case .timedOut:
                return "The local CLI timed out before replying."
            case .nonZeroExit(let status):
                return "Subscription CLI exited with status \(status). Make sure you are signed in and try again."
            case .emptyOutput:
                return "The local CLI returned an empty response."
            }
        }
    }

    struct ProcessResult: Sendable {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    private final class ProcessBox: @unchecked Sendable {
        private struct State {
            var process: Process?
            var pid: pid_t?
            var cancelled = false
            var timedOut = false
            var exited = false
            var cleared = false
            var terminateDispatched = false
        }

        private let lock = OSAllocatedUnfairLock<State>(initialState: State())

        func attachIfActive(_ process: Process) -> Bool {
            lock.withLock { state in
                guard !state.cancelled, !state.timedOut, !state.exited else { return false }
                state.process = process
                return true
            }
        }

        func markStarted(pid: pid_t, sigkillGraceSeconds: TimeInterval) -> Bool {
            enum Pending { case terminateNow(Process), alreadyExited, ok }
            let decision: Pending = lock.withLock { state in
                if state.exited || state.cleared {
                    return .alreadyExited
                }
                state.pid = pid
                if state.cancelled || state.timedOut, let proc = state.process {
                    state.terminateDispatched = true
                    if proc.isRunning {
                        proc.terminate()
                    }
                    return .terminateNow(proc)
                }
                return .ok
            }
            switch decision {
            case .terminateNow:
                scheduleSIGKILL(forPID: pid, sigkillGraceSeconds: sigkillGraceSeconds)
                return false
            case .alreadyExited:
                return false
            case .ok:
                return true
            }
        }

        func markExited() {
            lock.withLock { state in
                state.exited = true
                state.cleared = true
                state.process = nil
                state.pid = nil
            }
        }

        func clear() {
            markExited()
        }

        func terminate(asTimeout: Bool, sigkillGraceSeconds: TimeInterval = 1.5) {
            let pidToKill: pid_t? = lock.withLock { state in
                if asTimeout {
                    state.timedOut = true
                } else {
                    state.cancelled = true
                }
                guard !state.exited, !state.cleared,
                      let proc = state.process,
                      let pid = state.pid, pid > 0,
                      proc.isRunning else {
                    // If the process already exited or `pid` is not attached yet, never signal a raw PID.
                    return nil
                }
                guard !state.terminateDispatched else { return nil }
                state.terminateDispatched = true
                proc.terminate()
                return pid
            }
            if let pid = pidToKill {
                scheduleSIGKILL(forPID: pid, sigkillGraceSeconds: sigkillGraceSeconds)
            }
        }

        private func scheduleSIGKILL(forPID pid: pid_t, sigkillGraceSeconds: TimeInterval) {
            guard pid > 0 else { return }
            let grace = max(0.05, sigkillGraceSeconds)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace) { [self] in
                lock.withLock { state in
                    guard !state.exited,
                          !state.cleared,
                          let recordedPID = state.pid,
                          recordedPID == pid,
                          let proc = state.process,
                          proc.isRunning else {
                        return
                    }
                    _ = Darwin.kill(recordedPID, SIGKILL)
                }
            }
        }

        var didTimeOut: Bool { lock.withLock { $0.timedOut } }
        var wasCancelled: Bool { lock.withLock { $0.cancelled } }
    }

    private final class DataBox: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<Data>(initialState: Data())
        func set(_ data: Data) { lock.withLock { $0 = data } }
        func get() -> Data { lock.withLock { $0 } }
    }

    private struct CachedDetectedCLIs {
        let key: String
        let detectedAt: ContinuousClock.Instant
        let clis: [DetectedCLI]
    }

    private static let detectCache = OSAllocatedUnfairLock<CachedDetectedCLIs?>(initialState: nil)
    private static let detectCacheTTL: Duration = .seconds(30)

    static func detectInstalled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [DetectedCLI] {
        let pathValue = environment["PATH"] ?? ""
        let cacheKey = "\(homeDirectory)|\(pathValue)"
        let now = ContinuousClock.now
        if let cached = detectCache.withLock({ $0 }),
           cached.key == cacheKey,
           now - cached.detectedAt < detectCacheTTL {
            return cached.clis
        }
        var searchDirs = [
            "\(homeDirectory)/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(homeDirectory)/.npm-global/bin",
            "\(homeDirectory)/.npm/bin",
            "/usr/bin",
        ]
        if let pathEnv = environment["PATH"] {
            for entry in pathEnv.split(separator: ":").map(String.init) where !entry.isEmpty {
                if !searchDirs.contains(entry) {
                    searchDirs.append(entry)
                }
            }
        }

        let candidates: [(id: String, name: String, binary: String)] = [
            ("claude", "Claude Code", "claude"),
            ("codex", "Codex CLI", "codex"),
            ("gemini", "Gemini CLI", "gemini"),
        ]

        let fm = FileManager.default
        var detected: [DetectedCLI] = []
        for candidate in candidates {
            if Task.isCancelled { return [] }
            for dir in searchDirs {
                if Task.isCancelled { return [] }
                let fullPath = (dir as NSString).appendingPathComponent(candidate.binary)
                if fm.isExecutableFile(atPath: fullPath) {
                    detected.append(DetectedCLI(id: candidate.id, name: candidate.name, path: fullPath))
                    break
                }
            }
        }
        detectCache.withLock {
            $0 = CachedDetectedCLIs(key: cacheKey, detectedAt: now, clis: detected)
        }
        return detected
    }

    static func commandArguments(for cli: DetectedCLI, systemPrompt: String) throws -> [String] {
        switch cli.id {
        case "claude":
            return [
                "-p",
                "--output-format", "text",
                "--no-session-persistence",
                "--tools", "",
                "--strict-mcp-config",
                "--disable-slash-commands",
                "--setting-sources", "",
                "--system-prompt", systemPrompt,
            ]
        case "codex":
            return [
                "exec",
                "--sandbox", "read-only",
                "--skip-git-repo-check",
                "-",
            ]
        case "gemini":
            return ["-p", ""]
        default:
            throw CLIError.invalidCLI(cli.id)
        }
    }

    static func formattedStdinPayload(
        for cli: DetectedCLI,
        systemPrompt: String,
        userPrompt: String
    ) -> String {
        switch cli.id {
        case "claude":
            return userPrompt
        default:
            let trimmedSystem = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSystem.isEmpty else { return userPrompt }
            return "\(trimmedSystem)\n\n\(userPrompt)"
        }
    }

    static func run(
        cli: DetectedCLI,
        systemPrompt: String,
        userPrompt: String,
        timeoutSeconds: TimeInterval = 60
    ) async throws -> String {
        let args = try commandArguments(for: cli, systemPrompt: systemPrompt)
        let payload = formattedStdinPayload(for: cli, systemPrompt: systemPrompt, userPrompt: userPrompt)

        let result = try await runProcess(
            executablePath: cli.path,
            arguments: args,
            stdinPayload: payload,
            timeoutSeconds: timeoutSeconds
        )

        guard result.status == 0 else {
            throw CLIError.nonZeroExit(result.status)
        }

        let stdoutText = (String(data: result.stdout, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stdoutText.isEmpty else {
            throw CLIError.emptyOutput
        }
        return stdoutText
    }

    static func runProcess(
        executablePath: String,
        arguments: [String],
        stdinPayload: String,
        timeoutSeconds: TimeInterval = 60,
        sigkillGraceSeconds: TimeInterval = 1.5
    ) async throws -> ProcessResult {
        let box = ProcessBox()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                let fm = FileManager.default
                let scratchDir = fm.temporaryDirectory.appendingPathComponent("resonant-cli-\(UUID().uuidString)", isDirectory: true)
                try fm.createDirectory(at: scratchDir, withIntermediateDirectories: true)
                defer { try? fm.removeItem(at: scratchDir) }

                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.currentDirectoryURL = scratchDir
                process.arguments = arguments

                let stdinPipe = Pipe()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardInput = stdinPipe
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                guard box.attachIfActive(process), !Task.isCancelled else {
                    throw CancellationError()
                }

                process.terminationHandler = { _ in
                    box.markExited()
                }
                try process.run()
                let startedWithoutCancel = box.markStarted(
                    pid: process.processIdentifier,
                    sigkillGraceSeconds: sigkillGraceSeconds
                )

                // Close child ends in parent immediately so EOF works reliably.
                try? stdinPipe.fileHandleForReading.close()
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()

                let stdinWriteHandle = stdinPipe.fileHandleForWriting
                _ = Darwin.fcntl(stdinWriteHandle.fileDescriptor, F_SETNOSIGPIPE, 1)

                let stdoutBox = DataBox()
                let stderrBox = DataBox()
                let ioGroup = DispatchGroup()

                // 1. Start both pipe drains BEFORE writing stdin to avoid 64KB buffer deadlocks.
                ioGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    stdoutBox.set(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
                    ioGroup.leave()
                }
                ioGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    stderrBox.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
                    ioGroup.leave()
                }

                // 2. Arm the timeout watchdog BEFORE writing stdin so a stalled reader still times out.
                let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                watchdog.schedule(deadline: .now() + max(0.05, timeoutSeconds))
                watchdog.setEventHandler {
                    box.terminate(asTimeout: true, sigkillGraceSeconds: sigkillGraceSeconds)
                }
                watchdog.resume()

                // 3. Stream stdin concurrently while stdout/stderr drain and watchdog ticks.
                let stdinGroup = DispatchGroup()
                stdinGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer {
                        try? stdinWriteHandle.close()
                        stdinGroup.leave()
                    }
                    if startedWithoutCancel, let data = stdinPayload.data(using: .utf8), !data.isEmpty {
                        try? stdinWriteHandle.write(contentsOf: data)
                    }
                }

                process.waitUntilExit()
                watchdog.cancel()
                box.clear()

                // Bound drainage in case a grandchild inherited stdout/stderr and lingered.
                if ioGroup.wait(timeout: .now() + .seconds(2)) == .timedOut {
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()
                    _ = ioGroup.wait(timeout: .now() + .milliseconds(500))
                }
                _ = stdinGroup.wait(timeout: .now() + .seconds(1))

                if box.wasCancelled || Task.isCancelled {
                    throw CancellationError()
                }
                if box.didTimeOut {
                    throw CLIError.timedOut
                }

                return ProcessResult(
                    status: process.terminationStatus,
                    stdout: stdoutBox.get(),
                    stderr: stderrBox.get()
                )
            }.value
        } onCancel: {
            box.terminate(asTimeout: false, sigkillGraceSeconds: sigkillGraceSeconds)
        }
    }
}
