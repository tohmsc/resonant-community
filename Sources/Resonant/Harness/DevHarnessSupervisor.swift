import AppKit
import Foundation
import os

enum DevHarnessStatus: String, Sendable, Equatable {
    case disabled
    case starting
    case running
    case attached
    case failed
}

/// Keeps the local observable test harness server automatically running and
/// synchronized with whichever Resonant Development build is active.
@MainActor
final class DevHarnessSupervisor {
    private static let log = Logger.resonant("DevHarnessSupervisor")

    private(set) var status: DevHarnessStatus = .disabled {
        didSet {
            if status != oldValue { onStateChange?() }
        }
    }
    private(set) var lastError: String?
    var onStateChange: (() -> Void)?

    let port: Int
    var dashboardURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    private var serverProcess: Process?
    private var logFileHandle: FileHandle?
    private var startupTask: Task<Void, Never>?

    init(port: Int? = nil) {
        self.port = port ?? Self.harnessPort()
    }

    var menuBadge: String {
        switch status {
        case .disabled:
            return "Off"
        case .starting:
            return "Starting…"
        case .running:
            return ":\(port) · Synced"
        case .attached:
            return ":\(port) · Live"
        case .failed:
            return "Offline"
        }
    }

    // MARK: - Pure Policy Helpers

    nonisolated static func shouldAutoLaunch(
        environment: AppEnvironment = AppRuntime.appEnvironment,
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments
    ) -> Bool {
        guard environment == .development else { return false }
        guard processEnvironment["RESONANT_DISABLE_DEV_HARNESS"] != "1" else { return false }
        guard processEnvironment["XCTestConfigurationFilePath"] == nil,
              processEnvironment["XCTestSessionIdentifier"] == nil else {
            return false
        }
        if let firstArg = arguments.dropFirst().first,
           firstArg == "--mcp" || firstArg == "--test-harness" || firstArg == AmbientClipboardWorker.argument {
            return false
        }
        return true
    }

    nonisolated static func harnessPort(
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int {
        let raw = processEnvironment["RESONANT_HARNESS_PORT"]
            ?? processEnvironment["HARNESS_PORT"]
        if let raw, let parsed = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           (1024...65535).contains(parsed) {
            return parsed
        }
        return 8788
    }

    nonisolated static func resolveHarnessDirectory(
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        resourceURL: URL? = Bundle.main.resourceURL,
        compileTimeSourceFile: String = #filePath,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> URL? {
        var candidates: [URL] = []
        if let envDir = processEnvironment["RESONANT_HARNESS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envDir.isEmpty {
            candidates.append(URL(fileURLWithPath: envDir, isDirectory: true))
        }
        if let plistDir = (infoDictionary?["ResonantHarnessDirectory"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !plistDir.isEmpty {
            candidates.append(URL(fileURLWithPath: plistDir, isDirectory: true))
        }
        if let resourceURL {
            candidates.append(resourceURL.appendingPathComponent("harness", isDirectory: true))
        }
        // Fallback: derive <repo>/harness from .../Sources/Resonant/Harness/DevHarnessSupervisor.swift
        let repoRoot = URL(fileURLWithPath: compileTimeSourceFile)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        candidates.append(repoRoot.appendingPathComponent("harness", isDirectory: true))

        for candidate in candidates {
            let serverPy = candidate.appendingPathComponent("server.py").path
            if fileExists(serverPy) {
                return candidate
            }
        }
        return nil
    }

    static func resolvePythonExecutable(
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        let candidates = [
            processEnvironment["HARNESS_PYTHON"],
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for candidate in candidates where isExecutable(candidate) {
            return candidate
        }
        return nil
    }

    // MARK: - Lifecycle

    func startIfEligible() {
        guard Self.shouldAutoLaunch() else { return }
        if serverProcess?.isRunning == true || startupTask != nil { return }
        guard let harnessDir = Self.resolveHarnessDirectory() else {
            lastError = "Harness server.py not found"
            status = .failed
            Self.log.debug("Dev harness disabled: server.py not found")
            return
        }
        guard let pythonPath = Self.resolvePythonExecutable() else {
            lastError = "python3 executable not found"
            status = .failed
            Self.log.warning("Dev harness disabled: python3 not found")
            return
        }

        let currentBin = Bundle.main.executableURL?.path ?? CommandLine.arguments.first ?? ""
        status = .starting
        lastError = nil

        startupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.startupTask = nil }
            await self.ensureSyncedServerRunning(
                harnessDir: harnessDir,
                pythonPath: pythonPath,
                resonantBin: currentBin
            )
        }
    }

    func openDashboard() {
        if status == .disabled || status == .failed {
            startIfEligible()
        }
        NSWorkspace.shared.open(dashboardURL)
    }

    func stop() {
        startupTask?.cancel()
        startupTask = nil
        if let proc = serverProcess, proc.isRunning {
            proc.terminate()
        }
        serverProcess = nil
        try? logFileHandle?.close()
        logFileHandle = nil
    }

    // MARK: - Sync & Spawn

    private struct LiveProbeResponse: Decodable {
        struct DevSync: Decodable {
            let enabled: Bool?
            let resonantBin: String?
        }

        let devSync: DevSync?
    }

    private func probeExistingServer() async -> LiveProbeResponse? {
        let url = dashboardURL.appendingPathComponent("api/live")
        var req = URLRequest(url: url)
        req.timeoutInterval = 0.75
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            return try? JSONDecoder().decode(LiveProbeResponse.self, from: data)
        } catch {
            return nil
        }
    }

    private func shutdownStaleDevServer() async {
        let url = dashboardURL.appendingPathComponent("api/shutdown")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 1.0
        req.setValue("1", forHTTPHeaderField: "X-Harness")
        _ = try? await URLSession.shared.data(for: req)

        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if await probeExistingServer() == nil {
                break
            }
        }
    }

    private func ensureSyncedServerRunning(
        harnessDir: URL,
        pythonPath: String,
        resonantBin: String
    ) async {
        if let existing = await probeExistingServer() {
            let existingEnabled = existing.devSync?.enabled == true
            if !existingEnabled || existing.devSync?.resonantBin == resonantBin {
                status = existingEnabled ? .running : .attached
                Self.log.info("Attached to existing test harness at \(self.dashboardURL.absoluteString, privacy: .public)")
                return
            }
            Self.log.info("Replacing stale dev-synced harness for updated binary")
            await shutdownStaleDevServer()
        }

        guard !Task.isCancelled else { return }

        do {
            let dataDir = harnessDir.appendingPathComponent("data", isDirectory: true)
            try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
            let logURL = dataDir.appendingPathComponent("dev-server.log")
            if !FileManager.default.fileExists(atPath: logURL.path) {
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
            }
            let fh = try? FileHandle(forWritingTo: logURL)
            _ = try? fh?.seekToEnd()
            self.logFileHandle = fh

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: pythonPath)
            proc.arguments = ["-B", harnessDir.appendingPathComponent("server.py").path]
            proc.currentDirectoryURL = harnessDir.deletingLastPathComponent()

            var env = ProcessInfo.processInfo.environment
            env["HARNESS_PORT"] = "\(port)"
            env["RESONANT_BIN"] = resonantBin
            env["HARNESS_DEV_SYNC"] = "1"
            env["HARNESS_PARENT_PID"] = "\(ProcessInfo.processInfo.processIdentifier)"
            env["HARNESS_APP_VERSION"] = "\(AppRuntime.appVersion) (\(AppRuntime.buildNumber))"
            env["HARNESS_APP_BUNDLE_ID"] = AppRuntime.bundleIdentifier
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            proc.environment = env

            proc.standardOutput = fh ?? FileHandle.nullDevice
            proc.standardError = fh ?? FileHandle.nullDevice
            proc.terminationHandler = { [weak self] finished in
                Task { @MainActor [weak self] in
                    guard let self, self.serverProcess === finished else { return }
                    self.serverProcess = nil
                    if self.status != .disabled {
                        self.status = .failed
                    }
                }
            }

            try proc.run()
            self.serverProcess = proc

            for _ in 0..<20 {
                if !proc.isRunning { break }
                if await probeExistingServer() != nil {
                    self.status = .running
                    Self.log.info("Dev test harness running at \(self.dashboardURL.absoluteString, privacy: .public)")
                    return
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }

            if proc.isRunning {
                self.status = .running
            } else {
                self.lastError = "server.py exited with status \(proc.terminationStatus)"
                self.status = .failed
                Self.log.warning("Dev test harness exited early: \(proc.terminationStatus)")
            }
        } catch {
            self.lastError = error.localizedDescription
            self.status = .failed
            Self.log.error("Failed to start dev test harness: \(error.localizedDescription, privacy: .public)")
        }
    }
}
