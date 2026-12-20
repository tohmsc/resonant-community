import CoreServices
import Foundation

/// Manages the MCP server lifecycle within the main app.
///
/// When enabled, installs a `resonant-mcp` wrapper script and auto-registers
/// with detected MCP clients (Claude Code, Cursor, Windsurf). When disabled,
/// removes the script and deregisters from all clients.
@MainActor
@Observable
final class MCPManager {

    private(set) var isActive = false
    private(set) var installedScriptPath: String?
    private(set) var registeredClients: [MCPClient] = []
    private var latestToggleGeneration: UInt64 = 0

    private let dataStore: DataStore

    /// The directory where the MCP wrapper script is installed.
    static let installDirectory: URL = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".local/bin")
    }()

    static let scriptName = "resonant-mcp"

    static var scriptURL: URL {
        installDirectory.appendingPathComponent(scriptName)
    }

    static let serverKey = "resonant"

    // MARK: - Known MCP clients

    /// How a client's config file holds MCP servers.
    enum ConfigFormat: Sendable, Hashable {
        /// `{"mcpServers": {"resonant": {"command": …}}}` (Claude, Cursor, Windsurf…).
        case json
        /// JSON with the servers object under `keyPath` and entries shaped by `entry`
        /// (VS Code `servers`, Amp `amp.mcpServers`, OpenCode `mcp`…).
        case jsonAt(keyPath: [String], entry: EntryStyle)
        case codexToml

        var keyPath: [String] {
            switch self {
            case .json: ["mcpServers"]
            case .jsonAt(let keyPath, _): keyPath
            case .codexToml: []
            }
        }

        var entryStyle: EntryStyle {
            if case .jsonAt(_, let entry) = self { return entry }
            return .command
        }
    }

    /// The shape of one stdio server entry.
    enum EntryStyle: String, Sendable, Hashable {
        /// `{"command": path}`
        case command
        /// `{"type": "stdio", "command": path, "args": []}` (VS Code, Copilot, Crush…)
        case typedStdio
        /// `{"type": "local", "command": [path], "enabled": true}` (OpenCode)
        case localArray
        /// `{"type": "local", "command": path, "args": [], "tools": ["*"]}` (GitHub Copilot CLI)
        case copilotLocal
        /// `{"command": path, "args": [], "env": {}, "active": true}` (Jan)
        case activeCommand
        /// `{"transport": "stdio", "command": path, "args": [], "enabled": true}` (OpenClaw)
        case transportStdio
    }

    struct ConfigTarget: Sendable, Hashable {
        let url: URL
        let format: ConfigFormat
    }

    /// An AI app that can use Resonant over MCP. The catalogue lives in
    /// `MCPClientCatalog`; clients without a writable config file are listed
    /// with manual setup instructions instead of being auto-registered.
    struct MCPClient: Identifiable, Hashable, Sendable {
        let id: String
        /// Display name (kept as `rawValue` for the old enum's callers).
        let rawValue: String
        let bundleIds: [String]
        let detectPaths: [String]
        let binaries: [String]
        /// `~`-relative config path; nil when the app is set up in its own UI.
        let configPath: String?
        let format: ConfigFormat
        /// How to add Resonant when we can't write the config ourselves.
        let manualHint: String?

        init(_ id: String, _ name: String, bundleIds: [String] = [], paths: [String] = [], binaries: [String] = [],
             config: String?, format: ConfigFormat = .json, manual: String? = nil) {
            self.id = id
            self.rawValue = name
            self.bundleIds = bundleIds
            self.detectPaths = paths
            self.binaries = binaries
            self.configPath = config
            self.format = format
            self.manualHint = manual
        }

        static var allCases: [MCPClient] { MCPClientCatalog.all }

        static func expand(_ path: String) -> URL {
            let home = FileManager.default.homeDirectoryForCurrentUser
            if path == "~" { return home }
            if path.hasPrefix("~/") { return home.appendingPathComponent(String(path.dropFirst(2))) }
            return URL(fileURLWithPath: path)
        }

        var configURL: URL? { configPath.map(Self.expand) }

        var configTarget: ConfigTarget? {
            configURL.map { ConfigTarget(url: $0, format: format) }
        }

        /// Resonant can write this client's config itself.
        var canAutoRegister: Bool { configTarget != nil }

        static let binaryDirectories: [String] = [
            "/usr/local/bin", "/opt/homebrew/bin", "~/.local/bin", "~/bin", "~/.bun/bin",
            "~/.npm-global/bin", "~/.volta/bin", "~/.cargo/bin", "~/go/bin", "~/.deno/bin",
            "~/.claude/local", "~/.opencode/bin", "~/.amp/bin", "~/.factory/bin",
        ]

        private static let installedCacheLock = NSLock()
        private static var installedCache: [String: (value: Bool, cachedAt: Date)] = [:]
        private static let installedCacheTTL: TimeInterval = 60

        static func invalidateInstalledClientsCache() {
            installedCacheLock.lock()
            installedCache.removeAll()
            installedCacheLock.unlock()
        }

        var isInstalled: Bool {
            let now = Date()
            Self.installedCacheLock.lock()
            if let entry = Self.installedCache[id],
               now.timeIntervalSince(entry.cachedAt) < Self.installedCacheTTL {
                Self.installedCacheLock.unlock()
                return entry.value
            }
            Self.installedCacheLock.unlock()

            let computed = computeIsInstalled()
            Self.installedCacheLock.lock()
            Self.installedCache[id] = (computed, Date())
            Self.installedCacheLock.unlock()
            return computed
        }

        private func computeIsInstalled() -> Bool {
            let fm = FileManager.default
            for bundleId in bundleIds where Self.appInstalled(bundleId: bundleId) { return true }
            if detectPaths.contains(where: { fm.fileExists(atPath: Self.expand($0).path) }) { return true }
            for name in binaries {
                for dir in Self.binaryDirectories where fm.isExecutableFile(atPath: Self.expand(dir).appendingPathComponent(name).path) {
                    return true
                }
            }
            return false
        }

        private static func appInstalled(bundleId: String) -> Bool {
            guard let url = LSCopyApplicationURLsForBundleIdentifier(bundleId as CFString, nil)?.takeRetainedValue() as? [URL] else {
                return false
            }
            return !url.isEmpty
        }
    }

    /// The JSON config snippet for manual setup.
    static var configSnippet: String {
        """
        {
          "mcpServers": {
            "\(serverKey)": {
              "command": "\(scriptURL.path)"
            }
          }
        }
        """
    }

    static var codexConfigSnippet: String {
        """
        [mcp_servers.\(serverKey)]
        command = "\(scriptURL.path)"
        """
    }

    init(dataStore: DataStore) {
        self.dataStore = dataStore
        if FileManager.default.fileExists(atPath: Self.scriptURL.path) {
            installedScriptPath = Self.scriptURL.path
            isActive = true
        }
        refreshRegisteredClients()
    }

    // MARK: - Enable / Disable

    func enable() {
        let generation = nextToggleGeneration()
        Task { await self.installAndRegister(generation: generation) }
    }

    /// Re-installs the wrapper and re-registers every installed client (picks
    /// up a client installed since, or a config someone edited by hand).
    /// Returns once the work is done. With MCP off it only re-reads configs.
    func refresh() async {
        guard installedScriptPath != nil || isActive else {
            let all = Self.writableClients()
            let registeredTargets = await configWriter.collectRegistered(all.map(\.1))
            registeredClients = all.filter { registeredTargets.contains($0.1) }.map(\.0)
            return
        }
        await installAndRegister(generation: nextToggleGeneration())
    }

    /// Sets up one app only (its "Set up" button); every other config is left alone.
    func register(clientID: String) async {
        guard let client = MCPClient.allCases.first(where: { $0.id == clientID }),
              let target = client.configTarget else { return }
        let entryData = (try? JSONSerialization.data(withJSONObject: ["command": Self.scriptURL.path])) ?? Data()
        let all = Self.writableClients()
        let executablePath = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? "Resonant"
        let result = await configWriter.serializedInstallAndRegister(
            executablePath: executablePath,
            scriptURL: Self.scriptURL,
            installDirectory: Self.installDirectory,
            entryData: entryData,
            targets: [target],
            all: all.map(\.1)
        )
        registeredClients = all.filter { result.registeredTargets.contains($0.1) }.map(\.0)
        installedScriptPath = result.scriptInstalled ? Self.scriptURL.path : nil
        isActive = result.scriptInstalled
    }

    private func installAndRegister(generation: UInt64) async {
        let serverEntry: [String: Any] = ["command": Self.scriptURL.path]
        guard let entryData = try? JSONSerialization.data(withJSONObject: serverEntry) else { return }

        let targets = MCPClient.allCases.filter(\.isInstalled).compactMap(\.configTarget)
        let all = Self.writableClients()
        let executablePath = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? "Resonant"

        let result = await configWriter.serializedInstallAndRegister(
            executablePath: executablePath,
            scriptURL: Self.scriptURL,
            installDirectory: Self.installDirectory,
            entryData: entryData,
            targets: targets,
            all: all.map(\.1)
        )
        let registered = all.filter { result.registeredTargets.contains($0.1) }.map(\.0)
        guard shouldApplyToggleResult(generation) else { return }
        registeredClients = registered
        installedScriptPath = result.scriptInstalled ? Self.scriptURL.path : nil
        isActive = result.scriptInstalled
    }

    // MARK: - Connection check

    struct ClientCheck: Sendable, Equatable {
        /// `manual`: installed, but set up in the app's own settings (no file we can write).
        /// `disabled`: set up, but turned off in the app itself (its choice, not a fault).
        enum State: String, Sendable { case ok, notInstalled, notRegistered, wrongPath, serverFailed, manual, disabled }
        let client: MCPClient
        let state: State
        let detail: String
    }

    struct CheckReport: Sendable, Equatable {
        let serverOK: Bool
        let toolCount: Int
        let serverDetail: String
        let clients: [ClientCheck]
    }

    /// Checks each client end to end: is it installed, does its config point
    /// at our wrapper, and does that wrapper start a server that answers an
    /// MCP handshake and lists its tools.
    func check() async -> CheckReport {
        let all = MCPClient.allCases
        let script = Self.scriptURL.path
        let entries = await configWriter.entryStatuses(all.compactMap(\.configTarget))
        let probe: MCPProbe.Result = FileManager.default.isExecutableFile(atPath: script)
            ? await MCPProbe.run(executable: script)
            : .failure("The wrapper at \(script) isn't installed. Turn MCP on.")
        let serverOK: Bool, tools: Int, serverDetail: String
        switch probe {
        case .success(let count): (serverOK, tools, serverDetail) = (true, count, "Server answered with \(count) tools.")
        case .failure(let why): (serverOK, tools, serverDetail) = (false, 0, why)
        }
        let clients = all.map { client -> ClientCheck in
            let installed = client.isInstalled
            guard let target = client.configTarget else {
                return ClientCheck(client: client, state: installed ? .manual : .notInstalled,
                                   detail: installed ? (client.manualHint ?? "Add Resonant in its settings.") : "Not installed on this Mac.")
            }
            let entry = entries[target] ?? .missing
            let state = Self.state(installed: installed, command: entry.command, script: script, serverOK: serverOK,
                                   disabled: entry.disabled, unreadable: entry.unreadable)
            return ClientCheck(client: client, state: state,
                               detail: Self.detail(client, state: state, command: entry.command, serverDetail: serverDetail))
        }
        registeredClients = all.filter { client in
            client.isInstalled && (client.configTarget.flatMap { entries[$0]?.command } != nil)
        }
        let report = CheckReport(serverOK: serverOK, toolCount: tools, serverDetail: serverDetail, clients: clients)
        lastReport = report
        lastCheckedAt = Date()
        AppDefaults.suite.set(lastCheckedAt, forKey: Self.lastCheckDefaultsKey)
        return report
    }

    // MARK: - Health (the light on the title-bar icon)

    enum Health: String, Sendable { case off, unknown, ok, warn, error }

    private(set) var lastReport: CheckReport?
    private(set) var lastCheckedAt: Date?
    static let lastCheckDefaultsKey = "mcpLastHealthCheck"

    /// Green: every AI app on this Mac can reach Resonant. Yellow: one needs
    /// setting up or fixing. Red: the server itself doesn't answer.
    var health: Health { Self.health(active: isActive, report: lastReport) }

    nonisolated static func health(active: Bool, report: CheckReport?) -> Health {
        guard active else { return .off }
        guard let report else { return .unknown }
        if !report.serverOK { return .error }
        let needsWork: Set<ClientCheck.State> = [.notRegistered, .wrongPath, .serverFailed]
        return report.clients.contains { needsWork.contains($0.state) } ? .warn : .ok
    }

    private var dailyTimer: Timer?

    /// Checks once soon after launch if the last check is a day old, then
    /// every day: re-registers new or broken apps and updates the health light.
    func startDailyChecks(isEnabled: @escaping @MainActor () -> Bool) {
        dailyTimer?.invalidate()
        let run: @MainActor () -> Void = { [weak self] in
            guard let self, isEnabled() else { return }
            let last = AppDefaults.suite.object(forKey: Self.lastCheckDefaultsKey) as? Date
            guard self.lastReport == nil || last.map({ Date().timeIntervalSince($0) > 23 * 3600 }) ?? true else { return }
            Task { await self.refresh(); _ = await self.check() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { MainActor.assumeIsolated { run() } }
        dailyTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            MainActor.assumeIsolated { run() }
        }
    }

    /// Each app needs its own install evidence: ChatGPT and Codex share one
    /// config, so a Codex CLI entry alone must not make ChatGPT look connected.
    nonisolated static func state(installed: Bool, command: String?, script: String, serverOK: Bool,
                                  disabled: Bool = false, unreadable: Bool = false) -> ClientCheck.State {
        guard installed else { return .notInstalled }
        if unreadable { return .manual }
        guard let command else { return .notRegistered }
        guard (command as NSString).standardizingPath == (script as NSString).standardizingPath else { return .wrongPath }
        if disabled { return .disabled }
        return serverOK ? .ok : .serverFailed
    }

    private static func detail(_ client: MCPClient, state: ClientCheck.State, command: String?, serverDetail: String) -> String {
        if state == .manual, let target = client.configTarget {
            return MCPConfigWriter.manualHint(for: target, serverKey: serverKey, commandPath: scriptURL.path)
        }
        if state == .disabled { return "Resonant is set up but turned off in \(client.rawValue)'s settings." }
        if state == .ok { return "Set up, and Resonant's server answers." }
        guard let command else {
            let path = client.configURL.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "its settings"
            return client.isInstalled ? "Installed, but Resonant isn't in \(path). Refresh to add it." : "Not installed on this Mac."
        }
        if (command as NSString).standardizingPath != (scriptURL.path as NSString).standardizingPath {
            return MCPConfigWriter.isOwnedCommand(command, scriptPath: scriptURL.path)
                ? "Its config points at an old Resonant path. Refresh to fix."
                : "A different server called “resonant” is set up there (\(command)). Resonant leaves it alone."
        }
        return serverDetail
    }

    func disable() {
        let all = Self.writableClients()
        let generation = nextToggleGeneration()

        Task { [configWriter] in
            let registeredTargets = await configWriter.serializedDeregisterAndRemove(
                all: all.map(\.1) + MCPClientCatalog.retiredTargets,
                scriptURL: Self.scriptURL
            )
            let registered = all.filter { registeredTargets.contains($0.1) }.map(\.0)
            await MainActor.run {
                guard self.shouldApplyToggleResult(generation) else { return }
                self.registeredClients = registered
                self.installedScriptPath = nil
                self.isActive = false
            }
        }
    }

    // MARK: - Client registration
    //
    // All wrapper-script and config-file I/O goes through `configWriter`.
    // Invariant: install always happens before register, and deregister always
    // happens before remove, within one serialized queue so rapid toggles
    // cannot leave clients pointing at a deleted script.

    private let configWriter = MCPConfigWriter(serverKey: serverKey)

    func refreshRegisteredClients() {
        let all = Self.writableClients()
        Task { [configWriter] in
            let registeredTargets = await configWriter.collectRegistered(all.map(\.1))
            let registered = all.filter { registeredTargets.contains($0.1) }.map(\.0)
            await MainActor.run { self.registeredClients = registered }
        }
    }

    /// Clients whose config Resonant writes, paired with that config.
    static func writableClients() -> [(MCPClient, ConfigTarget)] {
        MCPClient.allCases.compactMap { client in client.configTarget.map { (client, $0) } }
    }

    private func nextToggleGeneration() -> UInt64 {
        latestToggleGeneration &+= 1
        return latestToggleGeneration
    }

    private func shouldApplyToggleResult(_ generation: UInt64) -> Bool {
        generation == latestToggleGeneration
    }

    /// Run the MCP server in stdio mode (called when app is launched with --mcp).
    func runStdioServer() async {
        let server = MCPServer(dataStore: dataStore)
        await server.run()
    }
}

/// Serializes wrapper-script and third-party MCP client config file I/O.
/// An internal task chain establishes one total order for install/register,
/// refresh, and deregister/remove transactions.
actor MCPConfigWriter {
    struct SerializedRegistrationResult: Sendable {
        let scriptInstalled: Bool
        let registeredTargets: Set<MCPManager.ConfigTarget>
    }

    private let serverKey: String
    private var pendingOperation: Task<Void, Never>?

    init(serverKey: String) {
        self.serverKey = serverKey
    }

    /// Chains synchronous filesystem transactions so async callers still share
    /// one serialization point without blocking the actor on I/O.
    private func enqueue<T: Sendable>(_ operation: @Sendable @escaping () -> T) async -> T {
        let previous = pendingOperation
        let task = Task<T, Never> {
            if let previous {
                await previous.value
            }
            return operation()
        }
        pendingOperation = Task {
            _ = await task.value
        }
        return await task.value
    }

    func serializedInstallAndRegister(
        executablePath: String,
        scriptURL: URL,
        installDirectory: URL,
        entryData: Data,
        targets: [MCPManager.ConfigTarget],
        all: [MCPManager.ConfigTarget]
    ) async -> SerializedRegistrationResult {
        let serverKey = self.serverKey
        return await enqueue {
            let scriptInstalled = Self.installScript(
                executablePath: executablePath,
                scriptURL: scriptURL,
                installDirectory: installDirectory
            )
            if scriptInstalled {
                for target in targets {
                    Self.register(
                        entryData: entryData,
                        commandPath: scriptURL.path,
                        target: target,
                        serverKey: serverKey
                    )
                }
            }
            let registeredTargets = Self.collectRegistered(all, serverKey: serverKey)
            return SerializedRegistrationResult(
                scriptInstalled: scriptInstalled,
                registeredTargets: registeredTargets
            )
        }
    }

    func serializedDeregisterAndRemove(
        all: [MCPManager.ConfigTarget],
        scriptURL: URL
    ) async -> Set<MCPManager.ConfigTarget> {
        let serverKey = self.serverKey
        return await enqueue {
            for target in all {
                Self.deregister(target: target, serverKey: serverKey, scriptPath: scriptURL.path)
            }
            let registeredTargets = Self.collectRegistered(all, serverKey: serverKey)
            Self.removeScript(at: scriptURL)
            return registeredTargets
        }
    }

    struct EntryStatus: Sendable, Equatable {
        /// Our entry's command ("" when it has none); nil when there's no entry.
        let command: String?
        /// The app has the entry turned off (`disabled: true`, `enabled: false`, `active: false`).
        let disabled: Bool
        /// The file exists but isn't plain JSON (comments, JSON5), so Resonant won't touch it.
        let unreadable: Bool
        static let missing = EntryStatus(command: nil, disabled: false, unreadable: false)
    }

    func entryStatuses(_ targets: [MCPManager.ConfigTarget]) async -> [MCPManager.ConfigTarget: EntryStatus] {
        let serverKey = self.serverKey
        return await enqueue {
            var out: [MCPManager.ConfigTarget: EntryStatus] = [:]
            for target in targets { out[target] = Self.entryStatus(target: target, serverKey: serverKey) }
            return out
        }
    }

    static func entryStatus(target: MCPManager.ConfigTarget, serverKey: String) -> EntryStatus {
        switch target.format {
        case .codexToml:
            return EntryStatus(command: configuredCommand(target: target, serverKey: serverKey), disabled: false, unreadable: false)
        case .json, .jsonAt:
            guard let data = try? Data(contentsOf: target.url) else { return .missing }
            guard let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return EntryStatus(command: nil, disabled: false, unreadable: true)
            }
            guard let entry = object(in: config, at: target.format.keyPath)?[serverKey] else { return .missing }
            let dict = entry as? [String: Any] ?? [:]
            let command = dict["command"]
            let disabled = (dict["disabled"] as? Bool) == true || (dict["enabled"] as? Bool) == false || (dict["active"] as? Bool) == false
            return EntryStatus(command: (command as? String) ?? (command as? [String])?.first ?? "", disabled: disabled, unreadable: false)
        }
    }

    /// What to add by hand when Resonant won't rewrite the file itself.
    static func manualHint(for target: MCPManager.ConfigTarget, serverKey: String, commandPath: String) -> String {
        let entry = jsonEntry(commandPath: commandPath, style: target.format.entryStyle)
        let json = (try? JSONSerialization.data(withJSONObject: [serverKey: entry], options: [.sortedKeys, .withoutEscapingSlashes]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let path = (target.url.path as NSString).abbreviatingWithTildeInPath
        let key = target.format.keyPath.map { "\"\($0)\"" }.joined(separator: " › ")
        return "Its config has comments, so Resonant won't rewrite it. In \(path), add under \(key): \(json)"
    }

    /// The `command` each config has for our server, keyed by config; configs
    /// without our server are left out.
    func configuredCommands(_ targets: [MCPManager.ConfigTarget]) async -> [MCPManager.ConfigTarget: String] {
        let serverKey = self.serverKey
        return await enqueue {
            var out: [MCPManager.ConfigTarget: String] = [:]
            for target in targets {
                if let command = Self.configuredCommand(target: target, serverKey: serverKey) { out[target] = command }
            }
            return out
        }
    }

    static func configuredCommand(target: MCPManager.ConfigTarget, serverKey: String) -> String? {
        switch target.format {
        case .json, .jsonAt:
            guard let data = try? Data(contentsOf: target.url),
                  let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let servers = object(in: config, at: target.format.keyPath),
                  let entry = servers[serverKey] else { return nil }
            let command = (entry as? [String: Any])?["command"]
            return (command as? String) ?? (command as? [String])?.first ?? ""
        case .codexToml:
            guard let text = try? String(contentsOf: target.url, encoding: .utf8) else { return nil }
            return codexTOMLCommand(in: text, serverKey: serverKey)
        }
    }

    /// `command = "…"` inside `[mcp_servers.<key>]`; "" when the table has none.
    static func codexTOMLCommand(in text: String, serverKey: String) -> String? {
        var inSection = false, found = false
        for line in text.components(separatedBy: .newlines) {
            if isCodexTOMLServerHeader(line, serverKey: serverKey) {
                inSection = line.trimmingCharacters(in: .whitespaces) == "[mcp_servers.\(serverKey)]"
                found = true
                continue
            }
            if isTOMLTableHeader(line) { inSection = false; continue }
            guard inSection else { continue }
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, parts[0] == "command" else { continue }
            var value = parts[1]
            if value.hasPrefix("\""), let end = value.dropFirst().firstIndex(of: "\"") {
                value = String(value[value.index(after: value.startIndex)..<end])
                    .replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
            } else if value.hasPrefix("'"), let end = value.dropFirst().firstIndex(of: "'") {
                value = String(value[value.index(after: value.startIndex)..<end])
            }
            return value
        }
        return found ? "" : nil
    }

    func collectRegistered(_ targets: [MCPManager.ConfigTarget]) async -> Set<MCPManager.ConfigTarget> {
        let serverKey = self.serverKey
        return await enqueue {
            Self.collectRegistered(targets, serverKey: serverKey)
        }
    }

    private static func installScript(
        executablePath: String,
        scriptURL: URL,
        installDirectory: URL
    ) -> Bool {
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: installDirectory, withIntermediateDirectories: true)

            let script = """
            #!/bin/sh
            exec "\(executablePath)" --mcp "$@"
            """

            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
            return true
        } catch {
            print("[MCPManager] Failed to install MCP script: \(error)")
            return false
        }
    }

    private static func removeScript(at scriptURL: URL) {
        let fm = FileManager.default
        if fm.fileExists(atPath: scriptURL.path) {
            try? fm.removeItem(at: scriptURL)
        }
    }

    private static func register(
        entryData: Data,
        commandPath: String,
        target: MCPManager.ConfigTarget,
        serverKey: String
    ) {
        if let existing = configuredCommand(target: target, serverKey: serverKey) {
            // Already right: leave the entry (and the user's own settings on it) alone.
            if (existing as NSString).standardizingPath == (commandPath as NSString).standardizingPath { return }
            // Someone else's server that happens to be called "resonant": not ours to change.
            if !existing.isEmpty, !isOwnedCommand(existing, scriptPath: commandPath) { return }
        }
        switch target.format {
        case .json, .jsonAt:
            registerJSON(entry: jsonEntry(commandPath: commandPath, style: target.format.entryStyle, fallback: entryData),
                         at: target.url, keyPath: target.format.keyPath, serverKey: serverKey)
        case .codexToml:
            registerCodexTOML(commandPath: commandPath, at: target.url, serverKey: serverKey)
        }
    }

    static func jsonEntry(commandPath: String, style: MCPManager.EntryStyle, fallback: Data? = nil) -> [String: Any] {
        switch style {
        case .command:
            if let fallback, let entry = try? JSONSerialization.jsonObject(with: fallback) as? [String: Any] { return entry }
            return ["command": commandPath]
        case .typedStdio:
            return ["type": "stdio", "command": commandPath, "args": [String]()]
        case .localArray:
            return ["type": "local", "command": [commandPath], "enabled": true]
        case .copilotLocal:
            return ["type": "local", "command": commandPath, "args": [String](), "tools": ["*"]]
        case .activeCommand:
            return ["command": commandPath, "args": [String](), "env": [String: String](), "active": true]
        case .transportStdio:
            return ["transport": "stdio", "command": commandPath, "args": [String](), "enabled": true]
        }
    }

    /// Reads the JSON object at `keyPath` (each element is one literal key, so
    /// `["amp.mcpServers"]` is a single dotted key).
    static func object(in config: [String: Any], at keyPath: [String]) -> [String: Any]? {
        var node: Any = config
        for key in keyPath {
            guard let dict = node as? [String: Any], let next = dict[key] else { return nil }
            node = next
        }
        return node as? [String: Any]
    }

    static func setting(_ value: [String: Any], in config: [String: Any], at keyPath: [String]) -> [String: Any] {
        guard let key = keyPath.first else { return value }
        var config = config
        let child = config[key] as? [String: Any] ?? [:]
        config[key] = setting(value, in: child, at: Array(keyPath.dropFirst()))
        return config
    }

    private static func registerJSON(entry: [String: Any], at configURL: URL, keyPath: [String], serverKey: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var config: [String: Any] = [:]
        if fm.fileExists(atPath: configURL.path) {
            // File exists — must parse successfully, otherwise abort to avoid
            // clobbering other keys (e.g. Claude Code stores project history,
            // auth, and settings alongside `mcpServers` in ~/.claude.json).
            // JSON-with-comments files fail here too, so they're never rewritten.
            guard let data = try? Data(contentsOf: configURL),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                print("[MCPConfigWriter] Refusing to overwrite \(configURL.path): existing file failed to parse")
                return
            }
            config = json
        }

        var servers = object(in: config, at: keyPath) ?? [:]
        // Repair: replace only the command we manage; keep every other key
        // the user set on the entry (env, timeouts, tools, …).
        var merged = servers[serverKey] as? [String: Any] ?? [:]
        merged["command"] = entry["command"]
        for (key, value) in entry where merged[key] == nil { merged[key] = value }
        servers[serverKey] = merged
        config = setting(servers, in: config, at: keyPath)

        if let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: configURL, options: .atomic)
        }
    }

    private static func registerCodexTOML(commandPath: String, at configURL: URL, serverKey: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""
        // Repair in place when the table exists: swap the command line, keep
        // the rest of the table (startup_timeout_sec, env, …).
        if let repaired = replacingCodexTOMLCommand(in: existing, serverKey: serverKey, commandPath: commandPath) {
            try? repaired.write(to: configURL, atomically: true, encoding: .utf8)
            return
        }
        var text = removeCodexTOMLServerSection(from: existing, serverKey: serverKey)
            .trimmingCharacters(in: .newlines)
        if !text.isEmpty {
            text += "\n\n"
        }
        text += """
        [mcp_servers.\(serverKey)]
        command = "\(escapeTOMLString(commandPath))"
        """
        text += "\n"
        try? text.write(to: configURL, atomically: true, encoding: .utf8)
    }

    /// Resonant only removes entries it owns: ones that run a `resonant-mcp`
    /// wrapper (this one, or one an older version installed elsewhere).
    static func isOwnedCommand(_ command: String, scriptPath: String) -> Bool {
        let standard = (command as NSString).standardizingPath
        return standard == (scriptPath as NSString).standardizingPath
            || (standard as NSString).lastPathComponent == MCPManager.scriptName
    }

    private static func deregister(target: MCPManager.ConfigTarget, serverKey: String, scriptPath: String) {
        guard let command = configuredCommand(target: target, serverKey: serverKey),
              isOwnedCommand(command, scriptPath: scriptPath) else { return }
        switch target.format {
        case .json, .jsonAt:
            deregisterJSON(at: target.url, keyPath: target.format.keyPath, serverKey: serverKey)
        case .codexToml:
            deregisterCodexTOML(at: target.url, serverKey: serverKey)
        }
    }

    static func replacingCodexTOMLCommand(in text: String, serverKey: String, commandPath: String) -> String? {
        var lines = text.components(separatedBy: "\n")
        var inSection = false
        let newLine = "command = \"\(escapeTOMLString(commandPath))\""
        for i in lines.indices {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if trimmed == "[mcp_servers.\(serverKey)]" { inSection = true; continue }
            if isTOMLTableHeader(lines[i]) {
                if inSection { lines.insert(newLine, at: i); return lines.joined(separator: "\n") }
                continue
            }
            if inSection, trimmed.hasPrefix("command"), trimmed.dropFirst("command".count).trimmingCharacters(in: .whitespaces).hasPrefix("=") {
                lines[i] = newLine
                return lines.joined(separator: "\n")
            }
        }
        if inSection { return lines.joined(separator: "\n") + "\n" + newLine + "\n" }
        return nil
    }

    private static func deregisterJSON(at configURL: URL, keyPath: [String], serverKey: String) {
        guard let data = try? Data(contentsOf: configURL),
              var config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var servers = object(in: config, at: keyPath),
              servers[serverKey] != nil else {
            return
        }
        servers.removeValue(forKey: serverKey)
        config = setting(servers, in: config, at: keyPath)
        if let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: configURL, options: .atomic)
        }
    }

    private static func deregisterCodexTOML(at configURL: URL, serverKey: String) {
        guard let existing = try? String(contentsOf: configURL, encoding: .utf8) else { return }
        let text = removeCodexTOMLServerSection(from: existing, serverKey: serverKey)
            .trimmingCharacters(in: .newlines) + "\n"
        try? text.write(to: configURL, atomically: true, encoding: .utf8)
    }

    private static func collectRegistered(
        _ targets: [MCPManager.ConfigTarget],
        serverKey: String
    ) -> Set<MCPManager.ConfigTarget> {
        var result: Set<MCPManager.ConfigTarget> = []
        for target in targets where isRegistered(target: target, serverKey: serverKey) {
            result.insert(target)
        }
        return result
    }

    private static func isRegistered(target: MCPManager.ConfigTarget, serverKey: String) -> Bool {
        switch target.format {
        case .json, .jsonAt:
            return isRegisteredJSON(at: target.url, keyPath: target.format.keyPath, serverKey: serverKey)
        case .codexToml:
            return isRegisteredCodexTOML(at: target.url, serverKey: serverKey)
        }
    }

    private static func isRegisteredJSON(at configURL: URL, keyPath: [String], serverKey: String) -> Bool {
        guard let data = try? Data(contentsOf: configURL),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = object(in: config, at: keyPath) else {
            return false
        }
        return servers[serverKey] != nil
    }

    private static func isRegisteredCodexTOML(at configURL: URL, serverKey: String) -> Bool {
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else {
            return false
        }
        return text
            .components(separatedBy: .newlines)
            .contains { isCodexTOMLServerHeader($0, serverKey: serverKey) }
    }

    private static func removeCodexTOMLServerSection(from text: String, serverKey: String) -> String {
        var output: [String] = []
        var skipping = false

        for line in text.components(separatedBy: .newlines) {
            if isCodexTOMLServerHeader(line, serverKey: serverKey) {
                skipping = true
                continue
            }
            if skipping && isTOMLTableHeader(line) {
                skipping = false
            }
            if !skipping {
                output.append(line)
            }
        }

        return output.joined(separator: "\n")
    }

    private static func isCodexTOMLServerHeader(_ line: String, serverKey: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "[mcp_servers.\(serverKey)]"
            || trimmed.hasPrefix("[mcp_servers.\(serverKey).")
    }

    private static func isTOMLTableHeader(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("[") && trimmed.hasSuffix("]")
    }

    private static func escapeTOMLString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
