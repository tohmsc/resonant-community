import CryptoKit
import Darwin
import Foundation
import Network
import os

enum RemoteMCPMode: String, Codable, Equatable, Sendable {
    case local
    case lan
    case cloudflareQuick = "cloudflare_quick"
    case cloudflareNamed = "cloudflare_named"
    case tailscaleFunnel = "tailscale_funnel"
    case tailscaleServe = "tailscale_serve"

    static func fromWire(_ raw: String) -> RemoteMCPMode {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return RemoteMCPMode(rawValue: trimmed) ?? .cloudflareQuick
    }

    var isTunnel: Bool {
        self != .local && self != .lan
    }

    var exposesNetwork: Bool {
        self != .local
    }
}

enum RemoteMCPTunnelState: String, Codable, Equatable, Sendable {
    case off
    case starting
    case ready
    case error
    case blockedHipaa = "blocked_hipaa"
}

struct NormalizedPublicURL: Equatable, Sendable {
    let origin: String
    let mcpURL: String
}

enum RemoteMCPURLError: Error, LocalizedError, Equatable, Sendable {
    case empty
    case invalidURL
    case embeddedCredentials
    case queryOrFragmentNotAllowed
    case missingHost
    case nonHTTPS

    var errorDescription: String? {
        switch self {
        case .empty:
            return "Public HTTPS URL is required."
        case .invalidURL:
            return "Enter a valid HTTPS URL."
        case .embeddedCredentials:
            return "Public URL must not contain embedded credentials."
        case .queryOrFragmentNotAllowed:
            return "Public URL must not include query parameters or fragments."
        case .missingHost:
            return "Public URL must include a host."
        case .nonHTTPS:
            return "Public URL must use https:// (or http://localhost for testing)."
        }
    }
}

struct TailscaleStatusInfo: Equatable, Sendable {
    let installed: Bool
    let running: Bool
    let dnsName: String?
    let tailscaleIP: String?
    let profileID: String?

    init(
        installed: Bool,
        running: Bool,
        dnsName: String?,
        tailscaleIP: String? = nil,
        profileID: String? = nil
    ) {
        self.installed = installed
        self.running = running
        self.dnsName = dnsName
        self.tailscaleIP = tailscaleIP
        self.profileID = profileID
    }
}

struct RemoteMCPSnapshot: Equatable, Sendable {
    let enabled: Bool
    let running: Bool
    let port: UInt16?
    let localUrl: String
    let lanUrl: String?
    let mode: String
    let tunnelState: String
    let tunnelDetail: String?
    let cleanupWarning: String?
    let publicUrl: String?
    let activeUrl: String
    let secretPathEnabled: Bool
    let secretPathUrl: String?
    let bearerToken: String
    let pairingCode: String
    let customPublicUrl: String
    let hasCloudflareTunnelToken: Bool
    let cloudflaredInstalled: Bool
    let tailscaleInstalled: Bool
    let tailscaleRunning: Bool
    let tailscaleDnsName: String?
    let tailscaleIp: String?
    let hipaaBlocked: Bool
    let oauthClients: [MCPOAuthClientPublic]
    let claudeCliCommand: String
    let codexCliCommand: String
    let httpJsonConfig: String
}

private struct DesiredTunnelSpec: Equatable, Sendable {
    let mode: RemoteMCPMode
    let localPort: UInt16
    let customPublicURL: String
    let tokenDigest: String
    let bindAllInterfaces: Bool
    let lanHostIP: String?
}

private struct LastLANSyncConfig: Equatable, Sendable {
    let enabled: Bool
    let mode: RemoteMCPMode
    let customPublicURL: String
    let secretPathEnabled: Bool
    let hipaaMode: Bool
}

private struct RawTailscaleStatusJSON: Decodable, Sendable {
    struct SelfNode: Decodable, Sendable {
        let id: String?
        let publicKey: String?
        let dnsName: String?
        let tailscaleIPs: [String]?

        enum CodingKeys: String, CodingKey {
            case id = "ID"
            case publicKey = "PublicKey"
            case dnsName = "DNSName"
            case tailscaleIPs = "TailscaleIPs"
        }
    }

    let backendState: String?
    let tailscaleIPs: [String]?
    let selfNode: SelfNode?

    enum CodingKeys: String, CodingKey {
        case backendState = "BackendState"
        case tailscaleIPs = "TailscaleIPs"
        case selfNode = "Self"
    }
}

private enum RawServeJSONValue: Decodable, Sendable {
    case null
    case bool(Bool)
    case string(String)
    case object([String: RawServeJSONValue])
    case other

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        do {
            self = .bool(try container.decode(Bool.self))
            return
        } catch {}
        do {
            self = .string(try container.decode(String.self))
            return
        } catch {}
        do {
            self = .object(try container.decode([String: RawServeJSONValue].self))
            return
        } catch {}
        self = .other
    }
}

private struct SnippetServersEnvelope: Encodable, Sendable {
    struct ServerEntry: Encodable, Sendable {
        let type: String
        let url: String
        let headers: [String: String]
    }

    let mcpServers: [String: ServerEntry]
}

@MainActor
@Observable
final class RemoteMCPManager {
    typealias CommandRunner = @Sendable (String, [String]) -> (exitCode: Int32, stdout: String, stderr: String)
    typealias LANIPDetector = @Sendable () -> String?
    typealias TailscaleDetector = @Sendable () -> String?

    nonisolated private static let tailscaleHTTPSPort = "8443"

    let authStore: MCPOAuthStore
    let httpServer: MCPHTTPServer
    private let commandRunner: CommandRunner
    private let lanIPDetector: LANIPDetector
    private let tailscaleDetector: TailscaleDetector
    private let tailscaleStateURL: URL

    private var generation: UInt64 = 1
    private var desiredSpec: DesiredTunnelSpec?
    private var tunnelState: RemoteMCPTunnelState = .off
    private var tunnelDetail: String?
    private var publicOrigin: String?
    private var publicMCPURL: String?

    private enum TailscaleBindingOwnership: String, Codable, Hashable, Sendable {
        case verified
        case uncertain
    }

    private enum ServePortInspection: Equatable, Sendable {
        case absent
        case matchesResonantOnly
        case unrelatedOnly
        case unverifiable(String)
    }

    private struct TailscaleBinding: Hashable, Sendable {
        let subcommand: String
        let httpsPort: String
        let epoch: UInt64
        let localPort: UInt16
        let profileID: String
        let ownership: TailscaleBindingOwnership
    }

    private struct PersistedTailscaleRecord: Codable, Equatable, Sendable {
        let subcommand: String
        let httpsPort: String
        let localPort: UInt16
        let profileId: String
        let ownership: TailscaleBindingOwnership?
    }

    private struct PersistedTailscaleState: Codable, Equatable, Sendable {
        let version: Int
        let records: [PersistedTailscaleRecord]
        let retiredPorts: [UInt16]?
    }

    private struct RecoverableTailscaleRecord: Decodable, Sendable {
        let localPort: Int?
    }

    private struct RecoverableTailscaleState: Decodable, Sendable {
        let records: [RecoverableTailscaleRecord]?
        let retiredPorts: [Int]?
    }

    private enum LoadedTailscaleState: Sendable {
        case missing
        case loaded(records: [PersistedTailscaleRecord], retiredPorts: Set<UInt16>)
        case corrupted(reason: String, recoveredPorts: Set<UInt16>)
    }

    private struct TailscalePublishCommandOutcome: Sendable {
        let preconditionError: String?
        let commandResult: (exitCode: Int32, stdout: String, stderr: String)?
        let postStatus: TailscaleStatusInfo?
    }

    private var activeTask: Task<Void, Never>?
    private var activeProcess: Process?
    private var activePipes: [Pipe] = []
    private var activeOrPendingTailscale: TailscaleBinding?
    private var retainedTailscaleCleanups: [TailscaleBinding] = []
    private var inFlightCleanups: Set<TailscaleBinding> = []
    private var retiredForwardedPorts: Set<UInt16> = []
    private var unverifiedRetiredPorts: Set<UInt16> = []
    private var tailscaleCleanupWarning: String?
    private var tailscaleStateUnreadable = false
    private var inFlightUnreadableRecovery = false
    private var needsUnreadableRecoveryRetry = false
    private var pendingSyncAfterRecovery: LastLANSyncConfig?
    private var tailscaleOpChain: Task<Void, Never>?
    private var cachedTailscaleStatus = TailscaleStatusInfo(installed: false, running: false, dnsName: nil, tailscaleIP: nil)
    private var lastTailscaleProbeAt: Date?
    private var probeTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private var pathProbeTask: Task<Void, Never>?
    private var lastLANSyncConfig: LastLANSyncConfig?

    init(
        dataStore: DataStore,
        directoryURL: URL = MCPOAuthStore.defaultDirectoryURL,
        commandRunner: @escaping CommandRunner = RemoteMCPManager.runCommandCapture,
        lanIPDetector: @escaping LANIPDetector = RemoteMCPManager.detectPrimaryLANIPv4,
        tailscaleDetector: @escaping TailscaleDetector = RemoteMCPManager.detectTailscale
    ) {
        let auth = MCPOAuthStore(directoryURL: directoryURL)
        let stateURL = directoryURL.appendingPathComponent("mcp-tailscale-state.json")
        self.authStore = auth
        self.httpServer = MCPHTTPServer(
            dataStore: dataStore,
            authStore: auth,
            directoryURL: directoryURL
        )
        self.commandRunner = commandRunner
        self.lanIPDetector = lanIPDetector
        self.tailscaleDetector = tailscaleDetector
        self.tailscaleStateURL = stateURL
        switch Self.loadPersistedTailscaleState(from: stateURL) {
        case .missing:
            break
        case .loaded(let persistedRecords, let persistedRetired):
            for record in persistedRecords {
                let restored = TailscaleBinding(
                    subcommand: record.subcommand,
                    httpsPort: record.httpsPort,
                    epoch: 0,
                    localPort: record.localPort,
                    profileID: record.profileId,
                    ownership: record.ownership ?? .verified
                )
                self.enqueueRetainedCleanup(restored)
                self.retiredForwardedPorts.insert(record.localPort)
            }
            self.unverifiedRetiredPorts = persistedRetired
            self.retiredForwardedPorts.formUnion(persistedRetired)
            if let first = persistedRecords.first {
                self.tailscaleCleanupWarning =
                    "Previous Tailscale \(first.subcommand) shutdown did not finish; forwarded port \(first.localPort) stays closed until cleanup succeeds."
            }
        case .corrupted(let reason, let recoveredPorts):
            self.tailscaleStateUnreadable = true
            self.unverifiedRetiredPorts = recoveredPorts
            self.retiredForwardedPorts.formUnion(recoveredPorts)
            self.tailscaleCleanupWarning =
                "Saved Tailscale forwarding state is unreadable (\(reason)); HTTP MCP startup is paused until Tailscale cleanup succeeds."
        }
        self.httpServer.onClientsChanged = { [weak self] in
            self?.notifyStateChanged()
        }
    }

    func notifyStateChanged() {
        NotificationCenter.default.post(name: .remoteMCPStateChanged, object: nil)
    }

    func sync(
        enabled: Bool,
        mode rawMode: String,
        customPublicURL rawCustomURL: String,
        secretPathEnabled: Bool,
        hipaaMode: Bool
    ) {
        let mode = RemoteMCPMode.fromWire(rawMode)
        let customPublicURL = rawCustomURL.trimmingCharacters(in: .whitespacesAndNewlines)

        httpServer.hipaaBlocked = hipaaMode
        httpServer.secretPathEnabled = secretPathEnabled

        if tailscaleStateUnreadable {
            pendingSyncAfterRecovery = LastLANSyncConfig(
                enabled: enabled,
                mode: mode,
                customPublicURL: customPublicURL,
                secretPathEnabled: secretPathEnabled,
                hipaaMode: hipaaMode
            )
            lastLANSyncConfig = nil
            startPathMonitorIfNeeded(active: false)
            tearDownTunnelOnly()
            httpServer.stop()
            tunnelState = (hipaaMode && enabled) ? .blockedHipaa : (enabled ? .error : .off)
            if hipaaMode && enabled {
                tunnelDetail = "Remote MCP URLs and tunnels are disabled while HIPAA mode is enabled."
            } else if enabled {
                tunnelDetail = "HTTP MCP is paused until saved Tailscale forwarding state is verified and turned off."
            } else {
                tunnelDetail = nil
            }
            triggerUnreadableRecoveryIfNeeded()
            notifyStateChanged()
            return
        }

        if hipaaMode {
            tearDownTunnelOnly()
            httpServer.stop()
            tunnelState = enabled ? .blockedHipaa : .off
            lastLANSyncConfig = nil
            startPathMonitorIfNeeded(active: false)
            tunnelDetail = enabled
                ? "Remote MCP URLs and tunnels are disabled while HIPAA mode is enabled."
                : nil
            notifyStateChanged()
            return
        }

        if !enabled {
            lastLANSyncConfig = nil
            startPathMonitorIfNeeded(active: false)
            tearDownTunnelOnly()
            httpServer.stop()
            tunnelState = .off
            tunnelDetail = nil
            notifyStateChanged()
            return
        }

        lastLANSyncConfig = mode == .lan
            ? LastLANSyncConfig(
                enabled: enabled,
                mode: mode,
                customPublicURL: customPublicURL,
                secretPathEnabled: secretPathEnabled,
                hipaaMode: hipaaMode
            )
            : nil
        startPathMonitorIfNeeded(active: mode == .lan)

        let lanIP = lanIPDetector()
        let effectiveTS = tailscaleDetector() != nil
            ? cachedTailscaleStatus
            : TailscaleStatusInfo(installed: false, running: false, dnsName: nil, tailscaleIP: nil)
        let resolvedLANHost = mode == .lan
            ? Self.resolveLANHostIP(lanIP: lanIP, tailscale: effectiveTS)
            : nil

        retireActiveTailscaleIfLeaving(nextMode: mode)
        if mode == .lan && resolvedLANHost == nil {
            httpServer.stop()
        } else {
            httpServer.start(bindAllInterfaces: mode == .lan, avoidPorts: retiredForwardedPorts)
        }
        refreshTailscaleProbeIfNeeded()

        let cfToken = RemoteMCPCloudflareSecretStore.read()
        let currentPort = httpServer.isRunning && httpServer.port > 0
            ? httpServer.port
            : MCPHTTPServer.defaultPort
        let spec = DesiredTunnelSpec(
            mode: mode,
            localPort: currentPort,
            customPublicURL: customPublicURL,
            tokenDigest: Self.sha256Hex(cfToken ?? ""),
            bindAllInterfaces: mode == .lan,
            lanHostIP: resolvedLANHost
        )

        let sameSpec = (desiredSpec == spec)
        let stillActive = (tunnelState == .starting || tunnelState == .ready)
        if sameSpec && stillActive {
            notifyStateChanged()
            return
        }

        reconcileTunnel(spec: spec, cloudflareToken: cfToken)
        notifyStateChanged()
    }

    func stop() {
        pendingSyncAfterRecovery = nil
        lastLANSyncConfig = nil
        startPathMonitorIfNeeded(active: false)
        tearDownTunnelOnly()
        probeTask?.cancel()
        probeTask = nil
        httpServer.stop()
        tunnelState = .off
        tunnelDetail = nil
        notifyStateChanged()
    }

    func snapshot(
        enabled: Bool,
        mode rawMode: String,
        customPublicURL rawCustomURL: String,
        secretPathEnabled: Bool,
        hipaaMode: Bool
    ) -> RemoteMCPSnapshot {
        let mode = RemoteMCPMode.fromWire(rawMode)
        let customPublicURL = rawCustomURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cloudflaredInstalled = Self.detectCloudflared() != nil
        let tailscaleBin = tailscaleDetector()
        let tailscaleInstalled = (tailscaleBin != nil)
        let effectiveTS = tailscaleInstalled
            ? cachedTailscaleStatus
            : TailscaleStatusInfo(installed: false, running: false, dnsName: nil, tailscaleIP: nil)

        let lanIP = lanIPDetector()
        let initialPort: UInt16? = httpServer.isRunning && httpServer.port > 0 ? httpServer.port : nil
        let portNumber = initialPort ?? MCPHTTPServer.defaultPort

        if enabled && !hipaaMode && mode == .lan {
            let liveHostIP = Self.resolveLANHostIP(lanIP: lanIP, tailscale: effectiveTS)
            if let liveHostIP {
                if tunnelState == .ready {
                    let resolvedOrigin = "http://\(liveHostIP):\(portNumber)"
                    let resolvedMCP = "\(resolvedOrigin)/mcp"
                    if publicMCPURL != resolvedMCP {
                        publicOrigin = resolvedOrigin
                        publicMCPURL = resolvedMCP
                        httpServer.publicOrigin = resolvedOrigin
                    }
                    if let prev = desiredSpec, prev.mode == .lan,
                       prev.lanHostIP != liveHostIP || prev.localPort != portNumber {
                        desiredSpec = DesiredTunnelSpec(
                            mode: .lan,
                            localPort: portNumber,
                            customPublicURL: prev.customPublicURL,
                            tokenDigest: prev.tokenDigest,
                            bindAllInterfaces: true,
                            lanHostIP: liveHostIP
                        )
                    }
                }
            } else if tunnelState == .ready || httpServer.isRunning {
                tearDownTunnelOnly()
                httpServer.stop()
                tunnelState = .error
                tunnelDetail = "No active local network interface found. Connect to Wi-Fi or Ethernet and retry."
            }
        }

        let effectivePort: UInt16? = httpServer.isRunning && httpServer.port > 0 ? httpServer.port : nil
        let resolvedPort = effectivePort ?? MCPHTTPServer.defaultPort
        let localURL = "http://127.0.0.1:\(resolvedPort)/mcp"
        let lanURL = lanIP.map { "http://\($0):\(resolvedPort)/mcp" }
        let effectiveTunnelState: RemoteMCPTunnelState = (hipaaMode && enabled)
            ? .blockedHipaa
            : (!enabled ? .off : tunnelState)
        let activePublicURL = effectiveTunnelState == .ready ? publicMCPURL : nil
        let endpointReady = enabled && !hipaaMode && effectiveTunnelState == .ready && httpServer.isRunning
        let activeURL = activePublicURL ?? (endpointReady ? localURL : "")

        let token = authStore.bearerToken
        let pairingCode = authStore.pairingCode
        let secretPathURL: String?
        if endpointReady && secretPathEnabled && !activeURL.isEmpty {
            let trimmedBase = activeURL.hasSuffix("/mcp")
                ? String(activeURL.dropLast("/mcp".count))
                : activeURL
            secretPathURL = "\(trimmedBase)/mcp/t/\(token)"
        } else {
            secretPathURL = nil
        }

        let (claudeCmd, codexCmd, jsonConfig) = endpointReady && !activeURL.isEmpty
            ? Self.buildRemoteSnippets(activeURL: activeURL, bearerToken: token)
            : ("", "", "")

        return RemoteMCPSnapshot(
            enabled: enabled,
            running: httpServer.isRunning && !hipaaMode,
            port: effectivePort,
            localUrl: localURL,
            lanUrl: lanURL,
            mode: mode.rawValue,
            tunnelState: effectiveTunnelState.rawValue,
            tunnelDetail: tunnelDetail,
            cleanupWarning: tailscaleCleanupWarning,
            publicUrl: activePublicURL,
            activeUrl: activeURL,
            secretPathEnabled: secretPathEnabled,
            secretPathUrl: secretPathURL,
            bearerToken: token,
            pairingCode: pairingCode,
            customPublicUrl: customPublicURL,
            hasCloudflareTunnelToken: RemoteMCPCloudflareSecretStore.hasToken(),
            cloudflaredInstalled: cloudflaredInstalled,
            tailscaleInstalled: tailscaleInstalled,
            tailscaleRunning: effectiveTS.running,
            tailscaleDnsName: effectiveTS.dnsName,
            tailscaleIp: effectiveTS.tailscaleIP,
            hipaaBlocked: hipaaMode,
            oauthClients: authStore.oauthClientsPublic(),
            claudeCliCommand: claudeCmd,
            codexCliCommand: codexCmd,
            httpJsonConfig: jsonConfig
        )
    }

    // MARK: - Reconciliation & Process Lifecycle

    private func reconcileTunnel(spec: DesiredTunnelSpec, cloudflareToken: String?) {
        tearDownTunnelOnly()
        guard !tailscaleStateUnreadable else {
            httpServer.stop()
            return
        }
        if spec.mode != .lan && !httpServer.isRunning {
            httpServer.start(bindAllInterfaces: false, avoidPorts: retiredForwardedPorts)
        }
        generation &+= 1
        let epoch = generation
        desiredSpec = spec
        tunnelState = .starting
        tunnelDetail = "Starting HTTP MCP server..."

        activeTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.generation == epoch else { return }
            if spec.mode == .lan {
                await self.reconcileLANMode(epoch: epoch)
                return
            }

            let boundPort = await self.waitForHTTPPort(epoch: epoch)
            guard !Task.isCancelled, self.generation == epoch, let localPort = boundPort else { return }

            if spec.mode == .local {
                self.reconcileLocalMode(epoch: epoch, customPublicURL: spec.customPublicURL)
                return
            }

            switch spec.mode {
            case .local, .lan:
                break
            case .cloudflareQuick:
                await self.startCloudflareQuick(epoch: epoch, localPort: localPort)
            case .cloudflareNamed:
                await self.startCloudflareNamed(
                    epoch: epoch,
                    customPublicURL: spec.customPublicURL,
                    cloudflareToken: cloudflareToken
                )
            case .tailscaleFunnel, .tailscaleServe:
                await self.startTailscale(epoch: epoch, mode: spec.mode, localPort: localPort)
            }
        }
    }

    private func waitForHTTPPort(epoch: UInt64) async -> UInt16? {
        for _ in 0..<50 {
            if Task.isCancelled || generation != epoch {
                return nil
            }
            if httpServer.isRunning && httpServer.port > 0 {
                return httpServer.port
            }
            if let failure = httpServer.startFailure {
                failTunnel(epoch: epoch, detail: failure)
                return nil
            }
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return nil
            }
        }
        if let failure = httpServer.startFailure {
            failTunnel(epoch: epoch, detail: failure)
        } else {
            failTunnel(epoch: epoch, detail: "Local MCP HTTP server did not become ready in time.")
        }
        return nil
    }

    private func reconcileLocalMode(epoch: UInt64, customPublicURL: String) {
        guard generation == epoch else { return }
        if !customPublicURL.isEmpty {
            switch Self.normalizePublicMCPURL(customPublicURL, allowPrivateHTTP: true) {
            case .success(let normalized):
                markTunnelReady(
                    epoch: epoch,
                    origin: normalized.origin,
                    mcpURL: normalized.mcpURL,
                    detail: "Listening locally with custom URL."
                )
            case .failure(let error):
                failTunnel(epoch: epoch, detail: error.localizedDescription)
            }
        } else {
            tunnelState = .ready
            tunnelDetail = "Listening locally on loopback only."
            publicOrigin = nil
            publicMCPURL = nil
            httpServer.publicOrigin = nil
            notifyStateChanged()
        }
    }

    nonisolated static func resolveLANHostIP(
        lanIP: String?,
        tailscale: TailscaleStatusInfo
    ) -> String? {
        if let lanIP = lanIP?.trimmingCharacters(in: .whitespacesAndNewlines), !lanIP.isEmpty {
            return lanIP
        }
        if tailscale.running,
           let tsIP = tailscale.tailscaleIP?.trimmingCharacters(in: .whitespacesAndNewlines),
           !tsIP.isEmpty {
            return tsIP
        }
        return nil
    }

    private func startPathMonitorIfNeeded(active: Bool) {
        if active {
            guard pathMonitor == nil else { return }
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleNetworkPathUpdate()
                }
            }
            monitor.start(queue: DispatchQueue(label: "ai.resonant.mcp-lan-monitor", qos: .utility))
            pathMonitor = monitor
        } else {
            pathProbeTask?.cancel()
            pathProbeTask = nil
            pathMonitor?.cancel()
            pathMonitor = nil
        }
    }

    private func handleNetworkPathUpdate() {
        _ = refreshNetworkStateNow()
    }

    @discardableResult
    func refreshNetworkStateNow() -> Task<Void, Never>? {
        guard let cfg = lastLANSyncConfig, cfg.enabled, !cfg.hipaaMode, cfg.mode == .lan else {
            return nil
        }
        pathProbeTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let tsChanged: Bool
            if let binPath = self.tailscaleDetector() {
                let runner = self.commandRunner
                let info = await Task.detached(priority: .utility) {
                    Self.queryTailscaleStatus(binPath: binPath, runner: runner)
                }.value
                guard !Task.isCancelled else { return }
                tsChanged = self.updateCachedTailscaleStatus(info)
            } else {
                let cleared = TailscaleStatusInfo(installed: false, running: false, dnsName: nil, tailscaleIP: nil)
                tsChanged = self.updateCachedTailscaleStatus(cleared)
            }
            guard !Task.isCancelled,
                  let activeCfg = self.lastLANSyncConfig,
                  activeCfg == cfg,
                  activeCfg.enabled,
                  !activeCfg.hipaaMode,
                  activeCfg.mode == .lan else {
                return
            }
            let lanIP = self.lanIPDetector()
            let effectiveTS = self.tailscaleDetector() != nil
                ? self.cachedTailscaleStatus
                : TailscaleStatusInfo(installed: false, running: false, dnsName: nil, tailscaleIP: nil)
            let resolvedLAN = Self.resolveLANHostIP(lanIP: lanIP, tailscale: effectiveTS)
            if resolvedLAN != self.desiredSpec?.lanHostIP
                || (self.tunnelState == .error && resolvedLAN != nil)
                || (self.tunnelState == .ready && resolvedLAN == nil) {
                self.sync(
                    enabled: activeCfg.enabled,
                    mode: activeCfg.mode.rawValue,
                    customPublicURL: activeCfg.customPublicURL,
                    secretPathEnabled: activeCfg.secretPathEnabled,
                    hipaaMode: activeCfg.hipaaMode
                )
            } else if tsChanged {
                self.notifyStateChanged()
            }
        }
        pathProbeTask = task
        return task
    }

    private func reconcileLANMode(epoch: UInt64) async {
        guard !Task.isCancelled, generation == epoch else { return }
        var lanIP = lanIPDetector()
        if lanIP == nil, let binPath = tailscaleDetector() {
            let runner = commandRunner
            let info = await Task.detached(priority: .utility) {
                Self.queryTailscaleStatus(binPath: binPath, runner: runner)
            }.value
            guard !Task.isCancelled, generation == epoch else { return }
            _ = updateCachedTailscaleStatus(info)
        }
        guard !Task.isCancelled, generation == epoch else { return }
        lanIP = lanIPDetector()
        let effectiveTS = tailscaleDetector() != nil
            ? cachedTailscaleStatus
            : TailscaleStatusInfo(installed: false, running: false, dnsName: nil, tailscaleIP: nil)
        guard let hostIP = Self.resolveLANHostIP(lanIP: lanIP, tailscale: effectiveTS) else {
            guard !Task.isCancelled, generation == epoch else { return }
            httpServer.stop()
            failTunnel(
                epoch: epoch,
                detail: "No active local network interface found. Connect to Wi-Fi or Ethernet and retry."
            )
            return
        }
        guard !Task.isCancelled, generation == epoch, !tailscaleStateUnreadable else { return }
        httpServer.start(bindAllInterfaces: true, avoidPorts: retiredForwardedPorts)
        guard let localPort = await waitForHTTPPort(epoch: epoch) else { return }
        guard !Task.isCancelled, generation == epoch else { return }
        if let prev = desiredSpec, prev.mode == .lan {
            desiredSpec = DesiredTunnelSpec(
                mode: .lan,
                localPort: localPort,
                customPublicURL: prev.customPublicURL,
                tokenDigest: prev.tokenDigest,
                bindAllInterfaces: true,
                lanHostIP: hostIP
            )
        }
        let origin = "http://\(hostIP):\(localPort)"
        let mcpURL = "\(origin)/mcp"
        markTunnelReady(
            epoch: epoch,
            origin: origin,
            mcpURL: mcpURL,
            detail: "Reachable on your local network (API key required)."
        )
    }

    private func startCloudflareQuick(epoch: UInt64, localPort: UInt16) async {
        guard let binPath = Self.detectCloudflared() else {
            failTunnel(
                epoch: epoch,
                detail: "cloudflared is not installed. Run `brew install cloudflared` and retry."
            )
            return
        }

        tunnelState = .starting
        tunnelDetail = "Opening Cloudflare Quick Tunnel..."
        notifyStateChanged()

        let targetURL = "http://127.0.0.1:\(localPort)"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binPath)
        process.arguments = ["tunnel", "--no-autoupdate", "--url", targetURL]

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let onceLock = OSAllocatedUnfairLock(initialState: false)

        let handleLine: @Sendable (String) -> Void = { [weak self] line in
            guard let url = Self.extractTryCloudflareURL(from: line) else { return }
            let shouldNotify: Bool = onceLock.withLock { discovered in
                if discovered { return false }
                discovered = true
                return true
            }
            guard shouldNotify else { return }
            Task { @MainActor [weak self] in
                guard let self, self.generation == epoch else { return }
                self.markTunnelReady(
                    epoch: epoch,
                    origin: url,
                    mcpURL: "\(url)/mcp",
                    detail: "Cloudflare Quick Tunnel connected."
                )
            }
        }

        attachLineReader(to: stdoutPipe, onLine: handleLine)
        attachLineReader(to: stderrPipe, onLine: handleLine)

        process.terminationHandler = { [weak self] terminated in
            Task { @MainActor [weak self] in
                guard let self, self.generation == epoch else { return }
                if self.activeProcess === terminated {
                    self.activeProcess = nil
                }
                if self.tunnelState != .ready {
                    self.failTunnel(
                        epoch: epoch,
                        detail: "cloudflared exited before publishing a URL (status \(terminated.terminationStatus))."
                    )
                } else {
                    self.failTunnel(epoch: epoch, detail: "Tunnel process exited.")
                }
            }
        }

        do {
            try process.run()
        } catch {
            clearPipeHandlers([stdoutPipe, stderrPipe])
            failTunnel(epoch: epoch, detail: "Failed to launch cloudflared: \(error.localizedDescription)")
            return
        }

        activeProcess = process
        activePipes = [stdoutPipe, stderrPipe]

        do {
            try await Task.sleep(for: .seconds(30))
        } catch {
            return
        }

        if generation == epoch && tunnelState == .starting {
            terminateActiveProcess()
            failTunnel(epoch: epoch, detail: "Timed out waiting for Cloudflare Quick Tunnel URL.")
        }
    }

    private func startCloudflareNamed(
        epoch: UInt64,
        customPublicURL: String,
        cloudflareToken: String?
    ) async {
        guard let binPath = Self.detectCloudflared() else {
            failTunnel(
                epoch: epoch,
                detail: "cloudflared is not installed. Run `brew install cloudflared` and retry."
            )
            return
        }

        let normalized: NormalizedPublicURL
        switch Self.normalizePublicMCPURL(customPublicURL) {
        case .success(let value):
            normalized = value
        case .failure(let error):
            failTunnel(epoch: epoch, detail: error.localizedDescription)
            return
        }

        guard let token = cloudflareToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            failTunnel(
                epoch: epoch,
                detail: "Cloudflare Tunnel Token is required for named tunnels. Paste it above and save."
            )
            return
        }

        tunnelState = .starting
        tunnelDetail = "Connecting Cloudflare Named Tunnel..."
        notifyStateChanged()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binPath)
        process.arguments = ["tunnel", "--no-autoupdate", "run"]
        var environment = ProcessInfo.processInfo.environment
        environment["TUNNEL_TOKEN"] = token
        process.environment = environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let onceLock = OSAllocatedUnfairLock(initialState: false)

        let handleLine: @Sendable (String) -> Void = { [weak self] line in
            let isRegistered = line.contains("Registered tunnel connection") ||
                (line.contains("Connection ") && line.contains("registered"))
            guard isRegistered else { return }
            let shouldNotify: Bool = onceLock.withLock { markedRegistered in
                if markedRegistered { return false }
                markedRegistered = true
                return true
            }
            guard shouldNotify else { return }
            Task { @MainActor [weak self] in
                guard let self, self.generation == epoch else { return }
                self.markTunnelReady(
                    epoch: epoch,
                    origin: normalized.origin,
                    mcpURL: normalized.mcpURL,
                    detail: "Cloudflare Named Tunnel connected."
                )
            }
        }

        attachLineReader(to: stdoutPipe, onLine: handleLine)
        attachLineReader(to: stderrPipe, onLine: handleLine)

        process.terminationHandler = { [weak self] terminated in
            Task { @MainActor [weak self] in
                guard let self, self.generation == epoch else { return }
                if self.activeProcess === terminated {
                    self.activeProcess = nil
                }
                if self.tunnelState != .ready {
                    self.failTunnel(
                        epoch: epoch,
                        detail: "cloudflared exited before connecting. Verify your tunnel token and hostname."
                    )
                } else {
                    self.failTunnel(epoch: epoch, detail: "Tunnel process exited.")
                }
            }
        }

        do {
            try process.run()
        } catch {
            clearPipeHandlers([stdoutPipe, stderrPipe])
            failTunnel(epoch: epoch, detail: "Failed to launch cloudflared: \(error.localizedDescription)")
            return
        }

        activeProcess = process
        activePipes = [stdoutPipe, stderrPipe]

        do {
            try await Task.sleep(for: .milliseconds(2500))
        } catch {
            return
        }

        if generation == epoch && tunnelState == .starting && process.isRunning {
            markTunnelReady(
                epoch: epoch,
                origin: normalized.origin,
                mcpURL: normalized.mcpURL,
                detail: "Cloudflare Named Tunnel connected."
            )
        }
    }

    private func updateCachedTailscaleStatus(_ info: TailscaleStatusInfo) -> Bool {
        let changed = cachedTailscaleStatus != info
        cachedTailscaleStatus = info
        lastTailscaleProbeAt = Date()
        return changed
    }

    private func releaseRetiredPortIfUnused(_ port: UInt16) {
        guard !unverifiedRetiredPorts.contains(port) else { return }
        let usedInActive = activeOrPendingTailscale?.localPort == port
        let usedInRetained = retainedTailscaleCleanups.contains { $0.localPort == port }
        if !usedInActive && !usedInRetained {
            retiredForwardedPorts.remove(port)
        }
    }

    private func enqueueRetainedCleanup(_ binding: TailscaleBinding) {
        if let existingIndex = retainedTailscaleCleanups.firstIndex(where: {
            $0.epoch == binding.epoch
                && $0.subcommand == binding.subcommand
                && $0.httpsPort == binding.httpsPort
                && $0.localPort == binding.localPort
                && $0.profileID == binding.profileID
        }) {
            if binding.ownership == .uncertain && retainedTailscaleCleanups[existingIndex].ownership != .uncertain {
                retainedTailscaleCleanups[existingIndex] = binding
            }
            return
        }
        retainedTailscaleCleanups.append(binding)
    }

    @discardableResult
    private func persistTailscaleState() -> Bool {
        if tailscaleStateUnreadable {
            return false
        }
        var keyIndices: [String: Int] = [:]
        var records: [PersistedTailscaleRecord] = []
        let candidates = (activeOrPendingTailscale.map { [$0] } ?? []) + retainedTailscaleCleanups
        for item in candidates {
            let trimmedProfile = item.profileID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (item.subcommand == "funnel" || item.subcommand == "serve"),
                  item.httpsPort == Self.tailscaleHTTPSPort,
                  item.localPort > 0,
                  !trimmedProfile.isEmpty else {
                continue
            }
            let key = "\(item.subcommand)|\(item.httpsPort)|\(item.localPort)|\(trimmedProfile)"
            let persistedOwnership: TailscaleBindingOwnership? = item.ownership == .uncertain ? .uncertain : nil
            if let existingIndex = keyIndices[key] {
                if item.ownership == .uncertain && records[existingIndex].ownership != .uncertain {
                    let prev = records[existingIndex]
                    records[existingIndex] = PersistedTailscaleRecord(
                        subcommand: prev.subcommand,
                        httpsPort: prev.httpsPort,
                        localPort: prev.localPort,
                        profileId: prev.profileId,
                        ownership: .uncertain
                    )
                }
            } else {
                keyIndices[key] = records.count
                records.append(PersistedTailscaleRecord(
                    subcommand: item.subcommand,
                    httpsPort: item.httpsPort,
                    localPort: item.localPort,
                    profileId: trimmedProfile,
                    ownership: persistedOwnership
                ))
            }
        }
        let sortedRetired = Array(unverifiedRetiredPorts).filter { $0 > 0 }.sorted()
        return Self.savePersistedTailscaleState(records, retiredPorts: sortedRetired, to: tailscaleStateURL)
    }

    nonisolated private static func extractRecoverablePorts(
        from data: Data,
        defaultPort: UInt16
    ) -> Set<UInt16> {
        var ports: Set<UInt16> = []
        if defaultPort > 0 {
            ports.insert(defaultPort)
        }
        do {
            let partial = try JSONDecoder().decode(RecoverableTailscaleState.self, from: data)
            for rec in partial.records ?? [] {
                if let p = rec.localPort, p > 0, p <= Int(UInt16.max) {
                    ports.insert(UInt16(p))
                }
            }
            for p in partial.retiredPorts ?? [] where p > 0 && p <= Int(UInt16.max) {
                ports.insert(UInt16(p))
            }
        } catch {
            print("[RemoteMCPManager] Partial JSON port scan fallback: \(error)")
        }
        if let text = String(data: data, encoding: .utf8) {
            var searchStart = text.startIndex
            let key = "\"localPort\""
            while let keyRange = text.range(of: key, range: searchStart..<text.endIndex) {
                var idx = keyRange.upperBound
                while idx < text.endIndex && text[idx].isWhitespace {
                    idx = text.index(after: idx)
                }
                if idx < text.endIndex && text[idx] == ":" {
                    idx = text.index(after: idx)
                    while idx < text.endIndex && text[idx].isWhitespace {
                        idx = text.index(after: idx)
                    }
                    let digitStart = idx
                    while idx < text.endIndex && text[idx].isASCII && text[idx].isNumber {
                        idx = text.index(after: idx)
                    }
                    if digitStart < idx,
                       let parsed = UInt16(text[digitStart..<idx]),
                       parsed > 0 {
                        ports.insert(parsed)
                    }
                }
                searchStart = keyRange.upperBound
            }
            scanRetiredPortsText(in: text, into: &ports)
        }
        return ports
    }

    nonisolated private static func scanRetiredPortsText(
        in text: String,
        into ports: inout Set<UInt16>
    ) {
        var searchStart = text.startIndex
        let key = "\"retiredPorts\""
        while let keyRange = text.range(of: key, range: searchStart..<text.endIndex) {
            var idx = keyRange.upperBound
            while idx < text.endIndex && text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex, text[idx] == ":" else {
                searchStart = keyRange.upperBound
                continue
            }
            idx = text.index(after: idx)
            while idx < text.endIndex && text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex, text[idx] == "[" else {
                searchStart = keyRange.upperBound
                continue
            }
            idx = text.index(after: idx)
            while idx < text.endIndex {
                while idx < text.endIndex && (text[idx].isWhitespace || text[idx] == ",") {
                    idx = text.index(after: idx)
                }
                let digitStart = idx
                while idx < text.endIndex && text[idx].isASCII && text[idx].isNumber {
                    idx = text.index(after: idx)
                }
                guard digitStart < idx else {
                    break
                }
                if let parsed = UInt16(text[digitStart..<idx]), parsed > 0 {
                    ports.insert(parsed)
                }
                while idx < text.endIndex && text[idx].isWhitespace {
                    idx = text.index(after: idx)
                }
                guard idx < text.endIndex, text[idx] == "," else {
                    break
                }
            }
            searchStart = keyRange.upperBound
        }
    }

    nonisolated private static func loadPersistedTailscaleState(from url: URL) -> LoadedTailscaleState {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            let nsErr = error as NSError
            let isMissing = (nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSFileReadNoSuchFileError)
                || (nsErr.domain == NSPOSIXErrorDomain && nsErr.code == Int(ENOENT))
            if isMissing {
                return .missing
            }
            print("[RemoteMCPManager] Failed to read Tailscale state from \(url.path): \(error)")
            return .corrupted(
                reason: error.localizedDescription,
                recoveredPorts: [MCPHTTPServer.defaultPort]
            )
        }

        do {
            let decoded = try JSONDecoder().decode(PersistedTailscaleState.self, from: data)
            let recovered = extractRecoverablePorts(from: data, defaultPort: MCPHTTPServer.defaultPort)
            guard decoded.version == 1 else {
                return .corrupted(
                    reason: "unsupported state version \(decoded.version)",
                    recoveredPorts: recovered
                )
            }
            let persistedRetired = decoded.retiredPorts ?? []
            if persistedRetired.contains(0) {
                return .corrupted(
                    reason: "invalid retired port 0",
                    recoveredPorts: recovered
                )
            }
            for record in decoded.records {
                let validSub = record.subcommand == "funnel" || record.subcommand == "serve"
                let validPort = record.localPort > 0
                let validHttps = record.httpsPort == Self.tailscaleHTTPSPort
                let validProfile = !record.profileId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if !validSub || !validPort || !validHttps || !validProfile {
                    return .corrupted(
                        reason: "invalid forwarding record",
                        recoveredPorts: recovered
                    )
                }
            }
            return .loaded(records: decoded.records, retiredPorts: Set(persistedRetired))
        } catch {
            print("[RemoteMCPManager] Failed to decode Tailscale state from \(url.path): \(error)")
            return .corrupted(
                reason: error.localizedDescription,
                recoveredPorts: extractRecoverablePorts(from: data, defaultPort: MCPHTTPServer.defaultPort)
            )
        }
    }

    @discardableResult
    nonisolated private static func savePersistedTailscaleState(
        _ records: [PersistedTailscaleRecord],
        retiredPorts: [UInt16],
        to url: URL
    ) -> Bool {
        let fm = FileManager.default
        let sortedRetired = Array(Set(retiredPorts.filter { $0 > 0 })).sorted()
        if records.isEmpty && sortedRetired.isEmpty {
            if !fm.fileExists(atPath: url.path) {
                return true
            }
            do {
                try fm.removeItem(at: url)
                return true
            } catch {
                print("[RemoteMCPManager] Failed to remove Tailscale state file \(url.path): \(error)")
                return false
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let payload = PersistedTailscaleState(
                version: 1,
                records: records,
                retiredPorts: sortedRetired.isEmpty ? nil : sortedRetired
            )
            let data = try encoder.encode(payload)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            print("[RemoteMCPManager] Failed to persist Tailscale state to \(url.path): \(error)")
            return false
        }
    }

    nonisolated private static func serveConfigPortAbsent(
        in root: [String: RawServeJSONValue],
        httpsPort: String,
        portSuffix: String
    ) -> Bool {
        if let rawTCP = root["TCP"], case .null = rawTCP {
            // Absent when null.
        } else if let rawTCP = root["TCP"] {
            guard case .object(let tcp) = rawTCP else { return false }
            if let entry = tcp[httpsPort] {
                if case .null = entry {} else { return false }
            }
        }
        if let rawWeb = root["Web"], case .null = rawWeb {
            // Absent when null.
        } else if let rawWeb = root["Web"] {
            guard case .object(let web) = rawWeb else { return false }
            for (key, value) in web where key.hasSuffix(portSuffix) {
                if case .null = value {} else { return false }
            }
        }
        if let rawAllowFunnel = root["AllowFunnel"], case .null = rawAllowFunnel {
            // Absent when null.
        } else if let rawAllowFunnel = root["AllowFunnel"] {
            guard case .object(let allowFunnel) = rawAllowFunnel else { return false }
            for (key, value) in allowFunnel where key.hasSuffix(portSuffix) {
                if case .bool(true) = value {
                    return false
                }
            }
        }
        if let rawForeground = root["Foreground"], case .null = rawForeground {
            // Absent when null.
        } else if let rawForeground = root["Foreground"] {
            guard case .object(let foreground) = rawForeground else { return false }
            for (_, entry) in foreground {
                if case .null = entry {
                    continue
                }
                guard case .object(let child) = entry,
                      serveConfigPortAbsent(in: child, httpsPort: httpsPort, portSuffix: portSuffix) else {
                    return false
                }
            }
        }
        return true
    }

    nonisolated private static func parseLoopbackProxyTarget(
        _ proxyURL: String
    ) -> (port: UInt16, isExactRootHTTP: Bool)? {
        let trimmed = proxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]",
              let rawPort = components.port,
              let parsedPort = UInt16(exactly: rawPort),
              parsedPort > 0 else {
            return nil
        }
        let isExactRootHTTP = scheme == "http"
            && components.user == nil
            && components.password == nil
            && (components.path.isEmpty || components.path == "/")
            && components.query == nil
            && components.fragment == nil
        return (port: parsedPort, isExactRootHTTP: isExactRootHTTP)
    }

    nonisolated private static func inspectServeHandlers(
        in root: [String: RawServeJSONValue],
        httpsPort: String,
        portSuffix: String,
        allowedPorts: Set<UInt16>,
        matchedHandlers: inout Int,
        unrelatedHandlers: inout Int
    ) -> String? {
        if let rawTCP = root["TCP"], case .null = rawTCP {
            // Absent when null.
        } else if let rawTCP = root["TCP"] {
            guard case .object(let tcp) = rawTCP else {
                return "invalid TCP section"
            }
            if let entry = tcp[httpsPort], case .null = entry {
                // Absent when null.
            } else if let entry = tcp[httpsPort] {
                guard case .object(let tcpEntry) = entry else {
                    return "invalid TCP port entry"
                }
                if let rawForward = tcpEntry["TCPForward"], case .null = rawForward {
                    // Absent when null.
                } else if let rawForward = tcpEntry["TCPForward"] {
                    if case .string(let target) = rawForward {
                        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
                        let forwardPort = trimmed.split(separator: ":").last.flatMap { UInt16($0) }
                        let matchesResonant = forwardPort.map { allowedPorts.contains($0) } ?? false
                        if matchesResonant {
                            matchedHandlers += 1
                            unrelatedHandlers += 1
                        } else {
                            unrelatedHandlers += 1
                        }
                    } else {
                        unrelatedHandlers += 1
                    }
                }
            }
        }
        if let rawWeb = root["Web"], case .null = rawWeb {
            // Absent when null.
        } else if let rawWeb = root["Web"] {
            guard case .object(let web) = rawWeb else {
                return "invalid Web section"
            }
            for (host, value) in web where host.hasSuffix(portSuffix) {
                if case .null = value {
                    continue
                }
                guard case .object(let hostObj) = value else {
                    return "invalid Web host entry"
                }
                guard let rawHandlers = hostObj["Handlers"],
                      case .object(let handlers) = rawHandlers else {
                    return "missing Web Handlers object"
                }
                for (path, handlerVal) in handlers {
                    guard case .object(let handlerObj) = handlerVal else {
                        return "invalid Web handler entry"
                    }
                    if handlerObj.isEmpty {
                        continue
                    }
                    if let rawProxy = handlerObj["Proxy"],
                       case .string(let proxyURL) = rawProxy,
                       let target = parseLoopbackProxyTarget(proxyURL) {
                        if allowedPorts.contains(target.port) {
                            if path == "/" && handlerObj.count == 1 && target.isExactRootHTTP {
                                matchedHandlers += 1
                            } else {
                                matchedHandlers += 1
                                unrelatedHandlers += 1
                            }
                        } else {
                            unrelatedHandlers += 1
                        }
                    } else {
                        unrelatedHandlers += 1
                    }
                }
            }
        }
        if let rawForeground = root["Foreground"], case .null = rawForeground {
            // Absent when null.
        } else if let rawForeground = root["Foreground"] {
            guard case .object(let foreground) = rawForeground else {
                return "invalid Foreground section"
            }
            for (_, entry) in foreground {
                if case .null = entry {
                    continue
                }
                guard case .object(let child) = entry else {
                    return "invalid Foreground entry"
                }
                if let err = inspectServeHandlers(
                    in: child,
                    httpsPort: httpsPort,
                    portSuffix: portSuffix,
                    allowedPorts: allowedPorts,
                    matchedHandlers: &matchedHandlers,
                    unrelatedHandlers: &unrelatedHandlers
                ) {
                    return err
                }
            }
        }
        return nil
    }

    nonisolated private static func inspectTailscaleServePort(
        binPath: String,
        httpsPort: String,
        allowedPorts: Set<UInt16>,
        runner: @escaping CommandRunner
    ) -> ServePortInspection {
        let status = runner(binPath, ["serve", "status", "--json"])
        guard status.exitCode == 0 else {
            return .unverifiable("tailscale serve status --json exited with \(status.exitCode)")
        }
        guard let data = status.stdout.data(using: .utf8) else {
            return .unverifiable("invalid UTF-8 in tailscale serve status --json")
        }
        let decoded: RawServeJSONValue
        do {
            decoded = try JSONDecoder().decode(RawServeJSONValue.self, from: data)
        } catch {
            return .unverifiable("invalid tailscale serve status --json output")
        }
        guard case .object(let root) = decoded else {
            return .unverifiable("invalid tailscale serve status --json output")
        }
        let portSuffix = ":\(httpsPort)"
        if serveConfigPortAbsent(in: root, httpsPort: httpsPort, portSuffix: portSuffix) {
            return .absent
        }
        var matchedHandlers = 0
        var unrelatedHandlers = 0
        if let err = inspectServeHandlers(
            in: root,
            httpsPort: httpsPort,
            portSuffix: portSuffix,
            allowedPorts: allowedPorts,
            matchedHandlers: &matchedHandlers,
            unrelatedHandlers: &unrelatedHandlers
        ) {
            return .unverifiable(err)
        }
        if matchedHandlers > 0 && unrelatedHandlers == 0 {
            return .matchesResonantOnly
        }
        if matchedHandlers == 0 && unrelatedHandlers > 0 {
            return .unrelatedOnly
        }
        if matchedHandlers > 0 && unrelatedHandlers > 0 {
            return .unverifiable("port \(httpsPort) has mixed Resonant and unrelated Tailscale handlers")
        }
        return .unverifiable("port \(httpsPort) is active in Tailscale Serve without an inspectable Resonant handler")
    }

    nonisolated private static func isTailscalePortAbsent(
        binPath: String,
        httpsPort: String,
        runner: @escaping CommandRunner
    ) -> Bool {
        inspectTailscaleServePort(
            binPath: binPath,
            httpsPort: httpsPort,
            allowedPorts: [],
            runner: runner
        ) == .absent
    }

    nonisolated private static func runTailscaleOffCheckingAbsence(
        detector: @escaping TailscaleDetector,
        subcommand: String,
        httpsPort: String,
        expectedProfileID: String?,
        verifyTargetPort: UInt16? = nil,
        runner: @escaping CommandRunner
    ) -> (exitCode: Int32, stdout: String, stderr: String) {
        guard let binPath = detector() else {
            return (-1, "", "Tailscale CLI is unavailable.")
        }
        if let expectedProfileID {
            let current = queryTailscaleStatus(binPath: binPath, runner: runner)
            guard current.profileID == expectedProfileID else {
                return (-1, "", "Active Tailscale profile does not match originating profile (\(expectedProfileID)).")
            }
        }
        if let verifyTargetPort {
            let inspection = inspectTailscaleServePort(
                binPath: binPath,
                httpsPort: httpsPort,
                allowedPorts: [verifyTargetPort],
                runner: runner
            )
            switch inspection {
            case .absent, .unrelatedOnly:
                if let expectedProfileID {
                    let current = queryTailscaleStatus(binPath: binPath, runner: runner)
                    guard current.profileID == expectedProfileID else {
                        return (-1, "", "Active Tailscale profile changed before route absence could be confirmed (\(expectedProfileID)).")
                    }
                }
                return (0, "", "")
            case .matchesResonantOnly:
                break
            case .unverifiable(let reason):
                return (-1, "", "Could not verify Tailscale port \(httpsPort) forwarding target (\(reason)).")
            }
        }
        let result = runner(binPath, [subcommand, "--https=\(httpsPort)", "off"])
        if result.exitCode == 0 {
            if let expectedProfileID {
                let current = queryTailscaleStatus(binPath: binPath, runner: runner)
                guard current.profileID == expectedProfileID else {
                    return (-1, "", "Active Tailscale profile changed during cleanup (\(expectedProfileID)).")
                }
            }
            return result
        }
        if !result.stderr.localizedCaseInsensitiveContains("timed out"),
           isTailscalePortAbsent(binPath: binPath, httpsPort: httpsPort, runner: runner) {
            if let expectedProfileID {
                let current = queryTailscaleStatus(binPath: binPath, runner: runner)
                guard current.profileID == expectedProfileID else {
                    return (-1, "", "Active Tailscale profile changed before route absence could be confirmed (\(expectedProfileID)).")
                }
            }
            return (0, "", "")
        }
        return result
    }

    private func triggerUnreadableRecoveryIfNeeded() {
        guard tailscaleStateUnreadable else { return }
        if inFlightUnreadableRecovery {
            needsUnreadableRecoveryRetry = true
            return
        }
        guard tailscaleDetector() != nil else {
            tailscaleCleanupWarning =
                "Saved Tailscale forwarding state is unreadable and Tailscale CLI is unavailable; HTTP MCP stays paused until Tailscale can clear port \(Self.tailscaleHTTPSPort)."
            return
        }
        inFlightUnreadableRecovery = true
        needsUnreadableRecoveryRetry = false
        let httpsPort = Self.tailscaleHTTPSPort
        let stateURL = tailscaleStateURL
        let previous = tailscaleOpChain
        let runner = commandRunner
        let detector = tailscaleDetector
        let retiredPortsSnapshot = Array(unverifiedRetiredPorts).filter { $0 > 0 }.sorted()
        let recoverTask = Task<(Bool, String?), Never>.detached(priority: .utility) {
            if let previous {
                _ = await previous.value
            }
            guard let binPath = detector() else {
                return (false, "Tailscale CLI is unavailable.")
            }
            let allowedPorts = Set(retiredPortsSnapshot)
            var unrelatedWarning: String?
            for subcommand in ["funnel", "serve"] {
                let inspection = Self.inspectTailscaleServePort(
                    binPath: binPath,
                    httpsPort: httpsPort,
                    allowedPorts: allowedPorts,
                    runner: runner
                )
                switch inspection {
                case .absent:
                    unrelatedWarning = nil
                case .matchesResonantOnly:
                    let offResult = Self.runTailscaleOffCheckingAbsence(
                        detector: detector,
                        subcommand: subcommand,
                        httpsPort: httpsPort,
                        expectedProfileID: nil,
                        runner: runner
                    )
                    guard offResult.exitCode == 0 else {
                        let rawMsg = offResult.stderr.isEmpty ? offResult.stdout : offResult.stderr
                        let detail = rawMsg.isEmpty ? "exit status \(offResult.exitCode)" : rawMsg
                        return (false, detail)
                    }
                    continue
                case .unrelatedOnly:
                    unrelatedWarning =
                        "Tailscale port \(httpsPort) currently forwards to another service and was left untouched; retired Resonant ports stay closed."
                case .unverifiable(let reason):
                    return (false, reason)
                }
                break
            }
            guard Self.savePersistedTailscaleState([], retiredPorts: retiredPortsSnapshot, to: stateURL) else {
                return (false, "Failed to persist retired Tailscale ports")
            }
            return (true, unrelatedWarning)
        }
        tailscaleOpChain = Task { [weak self] in
            let (ok, errDetail) = await recoverTask.value
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.inFlightUnreadableRecovery = false
                if ok {
                    self.tailscaleStateUnreadable = false
                    self.needsUnreadableRecoveryRetry = false
                    if self.retainedTailscaleCleanups.isEmpty {
                        self.retiredForwardedPorts = self.unverifiedRetiredPorts
                        self.tailscaleCleanupWarning = errDetail
                    } else if let errDetail {
                        self.tailscaleCleanupWarning = errDetail
                    }
                    if let pending = self.pendingSyncAfterRecovery {
                        self.pendingSyncAfterRecovery = nil
                        self.sync(
                            enabled: pending.enabled,
                            mode: pending.mode.rawValue,
                            customPublicURL: pending.customPublicURL,
                            secretPathEnabled: pending.secretPathEnabled,
                            hipaaMode: pending.hipaaMode
                        )
                        return
                    }
                    self.notifyStateChanged()
                    return
                }
                let reason = errDetail ?? "unknown error"
                self.tailscaleCleanupWarning =
                    "Saved Tailscale forwarding state could not be cleared (\(reason)); HTTP MCP stays paused until cleanup succeeds."
                self.notifyStateChanged()
                if self.needsUnreadableRecoveryRetry {
                    self.needsUnreadableRecoveryRetry = false
                    self.triggerUnreadableRecoveryIfNeeded()
                }
            }
        }
    }

    private func handleTailscaleOffResult(
        binding: TailscaleBinding,
        result: (exitCode: Int32, stdout: String, stderr: String)
    ) {
        inFlightCleanups.remove(binding)
        if result.exitCode == 0 {
            retainedTailscaleCleanups.removeAll {
                $0.epoch == binding.epoch
                    && $0.subcommand == binding.subcommand
                    && $0.httpsPort == binding.httpsPort
                    && $0.localPort == binding.localPort
                    && $0.profileID == binding.profileID
            }
            releaseRetiredPortIfUnused(binding.localPort)
            _ = persistTailscaleState()
            if retainedTailscaleCleanups.isEmpty && !tailscaleStateUnreadable && tailscaleCleanupWarning != nil {
                tailscaleCleanupWarning = nil
                notifyStateChanged()
            }
            return
        }
        enqueueRetainedCleanup(binding)
        retiredForwardedPorts.insert(binding.localPort)
        if httpServer.isRunning && httpServer.port == binding.localPort {
            httpServer.stop()
        }
        _ = persistTailscaleState()
        let reason = result.stderr.isEmpty ? result.stdout : result.stderr
        let detail = reason.isEmpty ? "exit status \(result.exitCode)" : reason
        tailscaleCleanupWarning =
            "Could not turn off Tailscale \(binding.subcommand) (\(detail)); forwarded port \(binding.localPort) stays closed."
        notifyStateChanged()
    }

    private func retryRetainedCleanups(
        excludingHTTPSPort activeHTTPSPort: String?,
        activeProfileID: String?
    ) {
        let pending = retainedTailscaleCleanups
        for item in pending where !(item.httpsPort == activeHTTPSPort && item.profileID == activeProfileID) {
            enqueueTailscaleOff(binding: item)
        }
    }

    private func retireActiveTailscaleIfLeaving(nextMode: RemoteMCPMode?) {
        let nextSub: String?
        switch nextMode {
        case .tailscaleFunnel:
            nextSub = "funnel"
        case .tailscaleServe:
            nextSub = "serve"
        default:
            nextSub = nil
        }
        let nextHTTPSPort = nextSub != nil ? Self.tailscaleHTTPSPort : nil
        if let activeTS = activeOrPendingTailscale, activeTS.subcommand != nextSub {
            activeOrPendingTailscale = nil
            retiredForwardedPorts.insert(activeTS.localPort)
            if httpServer.isRunning && httpServer.port == activeTS.localPort {
                httpServer.stop()
            }
            enqueueRetainedCleanup(activeTS)
            _ = persistTailscaleState()
        } else if httpServer.isRunning && retiredForwardedPorts.contains(httpServer.port) {
            httpServer.stop()
        }
        if let activeTS = activeOrPendingTailscale {
            retryRetainedCleanups(excludingHTTPSPort: activeTS.httpsPort, activeProfileID: activeTS.profileID)
        } else if let nextHTTPSPort {
            let pending = retainedTailscaleCleanups
            for item in pending where item.httpsPort != nextHTTPSPort {
                enqueueTailscaleOff(binding: item)
            }
        } else {
            retryRetainedCleanups(excludingHTTPSPort: nil, activeProfileID: nil)
        }
    }

    private func enqueueTailscaleStatusQuery(binPath: String) async -> TailscaleStatusInfo {
        let previous = tailscaleOpChain
        let runner = commandRunner
        let task = Task<TailscaleStatusInfo, Never>.detached(priority: .utility) {
            if let previous {
                _ = await previous.value
            }
            return Self.queryTailscaleStatus(binPath: binPath, runner: runner)
        }
        tailscaleOpChain = Task { _ = await task.value }
        return await task.value
    }

    private func enqueueTailscalePublish(
        binPath: String,
        subcommand: String,
        httpsPort: String,
        targetArg: String,
        expectedProfileID: String
    ) async -> TailscalePublishCommandOutcome {
        let previous = tailscaleOpChain
        let runner = commandRunner
        let task = Task<TailscalePublishCommandOutcome, Never>.detached(priority: .utility) {
            if let previous {
                _ = await previous.value
            }
            let preStatus = Self.queryTailscaleStatus(binPath: binPath, runner: runner)
            guard preStatus.running,
                  preStatus.profileID == expectedProfileID,
                  preStatus.dnsName != nil else {
                return TailscalePublishCommandOutcome(
                    preconditionError: "Active Tailscale profile changed before forwarding could start.",
                    commandResult: nil,
                    postStatus: preStatus
                )
            }
            let cmdRes = runner(binPath, [subcommand, "--bg", "--https=\(httpsPort)", targetArg])
            let postStatus = Self.queryTailscaleStatus(binPath: binPath, runner: runner)
            return TailscalePublishCommandOutcome(
                preconditionError: nil,
                commandResult: cmdRes,
                postStatus: postStatus
            )
        }
        tailscaleOpChain = Task { _ = await task.value }
        return await task.value
    }

    private func enqueueTailscaleOffCommand(
        subcommand: String,
        httpsPort: String,
        expectedProfileID: String?,
        verifyTargetPort: UInt16? = nil
    ) async -> (exitCode: Int32, stdout: String, stderr: String) {
        let previous = tailscaleOpChain
        let runner = commandRunner
        let detector = tailscaleDetector
        let task = Task<(exitCode: Int32, stdout: String, stderr: String), Never>.detached(priority: .utility) {
            if let previous {
                _ = await previous.value
            }
            return Self.runTailscaleOffCheckingAbsence(
                detector: detector,
                subcommand: subcommand,
                httpsPort: httpsPort,
                expectedProfileID: expectedProfileID,
                verifyTargetPort: verifyTargetPort,
                runner: runner
            )
        }
        tailscaleOpChain = Task { _ = await task.value }
        return await task.value
    }

    private func enqueueTailscaleOff(binding: TailscaleBinding) {
        guard !inFlightCleanups.contains(binding) else { return }
        inFlightCleanups.insert(binding)
        let previous = tailscaleOpChain
        let runner = commandRunner
        let detector = tailscaleDetector
        let verifyTargetPort: UInt16? = binding.localPort
        let offTask = Task<(exitCode: Int32, stdout: String, stderr: String), Never>.detached(priority: .utility) {
            if let previous {
                _ = await previous.value
            }
            return Self.runTailscaleOffCheckingAbsence(
                detector: detector,
                subcommand: binding.subcommand,
                httpsPort: binding.httpsPort,
                expectedProfileID: binding.profileID,
                verifyTargetPort: verifyTargetPort,
                runner: runner
            )
        }
        tailscaleOpChain = Task { [weak self] in
            let result = await offTask.value
            await MainActor.run { [weak self] in
                self?.handleTailscaleOffResult(binding: binding, result: result)
            }
        }
    }

    private func startTailscale(epoch: UInt64, mode: RemoteMCPMode, localPort: UInt16) async {
        guard !Task.isCancelled, generation == epoch else { return }
        guard let binPath = tailscaleDetector() else {
            failTunnel(
                epoch: epoch,
                detail: "Tailscale is not installed. Install Tailscale and sign in to your tailnet."
            )
            return
        }

        let statusInfo = await enqueueTailscaleStatusQuery(binPath: binPath)

        guard !Task.isCancelled, generation == epoch else { return }
        if updateCachedTailscaleStatus(statusInfo) {
            notifyStateChanged()
        }

        guard statusInfo.running else {
            failTunnel(epoch: epoch, detail: "Tailscale is installed but not connected to a tailnet.")
            return
        }
        guard let dnsName = statusInfo.dnsName else {
            failTunnel(
                epoch: epoch,
                detail: "Tailscale MagicDNS is disabled. Enable MagicDNS and HTTPS certificates in your Tailscale admin console."
            )
            return
        }
        guard let currentProfileID = statusInfo.profileID else {
            failTunnel(
                epoch: epoch,
                detail: "Tailscale node identity is unavailable in `tailscale status --json`."
            )
            return
        }

        let subcommand = (mode == .tailscaleFunnel) ? "funnel" : "serve"
        let httpsPort = Self.tailscaleHTTPSPort

        // Switching Funnel -> Serve on the same profile (or recovering from a failed Funnel off on the
        // same port/profile) must confirm `funnel off` succeeded before Serve ever exposes anything on 8443.
        if subcommand == "serve" {
            let blockingFunnels = retainedTailscaleCleanups.filter {
                $0.httpsPort == httpsPort && $0.subcommand == "funnel" && $0.profileID == currentProfileID
            }
            for item in blockingFunnels {
                let offResult = await enqueueTailscaleOffCommand(
                    subcommand: "funnel",
                    httpsPort: httpsPort,
                    expectedProfileID: item.profileID,
                    verifyTargetPort: item.localPort
                )
                guard !Task.isCancelled, generation == epoch else {
                    if offResult.exitCode == 0 {
                        retainedTailscaleCleanups.removeAll {
                            $0.epoch == item.epoch
                                && $0.subcommand == item.subcommand
                                && $0.httpsPort == item.httpsPort
                                && $0.localPort == item.localPort
                                && $0.profileID == item.profileID
                        }
                        releaseRetiredPortIfUnused(item.localPort)
                        _ = persistTailscaleState()
                    }
                    return
                }
                if offResult.exitCode == 0 {
                    retainedTailscaleCleanups.removeAll {
                        $0.epoch == item.epoch
                            && $0.subcommand == item.subcommand
                            && $0.httpsPort == item.httpsPort
                            && $0.localPort == item.localPort
                            && $0.profileID == item.profileID
                    }
                    releaseRetiredPortIfUnused(item.localPort)
                    _ = persistTailscaleState()
                } else {
                    let reason = offResult.stderr.isEmpty ? offResult.stdout : offResult.stderr
                    let detail = reason.isEmpty ? "exit status \(offResult.exitCode)" : reason
                    tailscaleCleanupWarning =
                        "Could not turn off Tailscale funnel (\(detail)); forwarded port \(item.localPort) stays closed."
                    failTunnel(
                        epoch: epoch,
                        detail: "Could not disable public Tailscale Funnel before enabling Tailscale Serve (\(detail))."
                    )
                    return
                }
            }
        }

        let targetArg = "http://127.0.0.1:\(localPort)"
        let binding = TailscaleBinding(
            subcommand: subcommand,
            httpsPort: httpsPort,
            epoch: epoch,
            localPort: localPort,
            profileID: currentProfileID,
            ownership: .uncertain
        )

        activeOrPendingTailscale = binding
        guard persistTailscaleState() else {
            if activeOrPendingTailscale?.epoch == epoch {
                activeOrPendingTailscale = nil
            }
            retiredForwardedPorts.insert(binding.localPort)
            if httpServer.isRunning && httpServer.port == binding.localPort {
                httpServer.stop()
            }
            failTunnel(epoch: epoch, detail: "Could not persist Tailscale forwarding state before activation.")
            return
        }
        let publishOutcome = await enqueueTailscalePublish(
            binPath: binPath,
            subcommand: subcommand,
            httpsPort: httpsPort,
            targetArg: targetArg,
            expectedProfileID: currentProfileID
        )

        if let postStatus = publishOutcome.postStatus, updateCachedTailscaleStatus(postStatus) {
            notifyStateChanged()
        }

        guard !Task.isCancelled, generation == epoch else {
            if publishOutcome.preconditionError != nil {
                if activeOrPendingTailscale?.epoch == epoch {
                    activeOrPendingTailscale = nil
                    _ = persistTailscaleState()
                }
                return
            }
            if let postStatus = publishOutcome.postStatus,
               postStatus.profileID != currentProfileID {
                if activeOrPendingTailscale?.epoch == epoch {
                    activeOrPendingTailscale = nil
                }
                retiredForwardedPorts.insert(binding.localPort)
                if httpServer.isRunning && httpServer.port == binding.localPort {
                    httpServer.stop()
                }
                let uncertainOrig = TailscaleBinding(
                    subcommand: binding.subcommand,
                    httpsPort: binding.httpsPort,
                    epoch: binding.epoch,
                    localPort: binding.localPort,
                    profileID: binding.profileID,
                    ownership: .uncertain
                )
                enqueueRetainedCleanup(uncertainOrig)
                if let otherID = postStatus.profileID {
                    enqueueRetainedCleanup(TailscaleBinding(
                        subcommand: subcommand,
                        httpsPort: httpsPort,
                        epoch: epoch,
                        localPort: localPort,
                        profileID: otherID,
                        ownership: .uncertain
                    ))
                } else {
                    unverifiedRetiredPorts.insert(binding.localPort)
                }
                _ = persistTailscaleState()
                return
            }
            if activeOrPendingTailscale?.epoch == epoch {
                retireActiveTailscaleIfLeaving(nextMode: nil)
            }
            return
        }

        if let preconditionError = publishOutcome.preconditionError {
            if activeOrPendingTailscale?.epoch == epoch {
                activeOrPendingTailscale = nil
                _ = persistTailscaleState()
            }
            failTunnel(epoch: epoch, detail: preconditionError)
            return
        }

        guard let outputResult = publishOutcome.commandResult else {
            return
        }

        let postMatches = publishOutcome.postStatus?.running == true
            && publishOutcome.postStatus?.profileID == currentProfileID
        if !postMatches {
            if activeOrPendingTailscale?.epoch == epoch {
                activeOrPendingTailscale = nil
            }
            retiredForwardedPorts.insert(binding.localPort)
            if httpServer.isRunning && httpServer.port == binding.localPort {
                httpServer.stop()
            }
            let uncertainOrig = TailscaleBinding(
                subcommand: binding.subcommand,
                httpsPort: binding.httpsPort,
                epoch: binding.epoch,
                localPort: binding.localPort,
                profileID: binding.profileID,
                ownership: .uncertain
            )
            enqueueRetainedCleanup(uncertainOrig)
            if let otherID = publishOutcome.postStatus?.profileID {
                enqueueRetainedCleanup(TailscaleBinding(
                    subcommand: subcommand,
                    httpsPort: httpsPort,
                    epoch: epoch,
                    localPort: localPort,
                    profileID: otherID,
                    ownership: .uncertain
                ))
            } else {
                unverifiedRetiredPorts.insert(binding.localPort)
            }
            let warn = "Active Tailscale profile changed during \(subcommand) startup; forwarded port \(binding.localPort) stays closed."
            tailscaleCleanupWarning = warn
            _ = persistTailscaleState()
            failTunnel(epoch: epoch, detail: warn)
            return
        }

        guard outputResult.exitCode == 0 else {
            if activeOrPendingTailscale?.epoch == epoch {
                activeOrPendingTailscale = nil
            }
            retiredForwardedPorts.insert(binding.localPort)
            if httpServer.isRunning && httpServer.port == binding.localPort {
                httpServer.stop()
            }
            enqueueRetainedCleanup(binding)
            _ = persistTailscaleState()
            enqueueTailscaleOff(binding: binding)
            let reason = outputResult.stderr.isEmpty ? outputResult.stdout : outputResult.stderr
            let base = reason.isEmpty ? "Tailscale \(subcommand) exited with status \(outputResult.exitCode)." : reason
            let lower = base.lowercased()
            let message: String
            if lower.contains("https") && (lower.contains("not enabled") || lower.contains("cert") || lower.contains("login.tailscale.com")) {
                message = "\(base) Enable HTTPS certificates in your Tailscale DNS settings, or use Local Network mode over your Tailscale IP."
            } else {
                message = base
            }
            failTunnel(epoch: epoch, detail: message)
            return
        }

        if activeOrPendingTailscale?.epoch == epoch {
            activeOrPendingTailscale = TailscaleBinding(
                subcommand: binding.subcommand,
                httpsPort: binding.httpsPort,
                epoch: binding.epoch,
                localPort: binding.localPort,
                profileID: binding.profileID,
                ownership: .verified
            )
        }
        let supersededSamePort = retainedTailscaleCleanups.filter {
            $0.httpsPort == httpsPort && $0.epoch < epoch && $0.profileID == currentProfileID
        }
        retainedTailscaleCleanups.removeAll {
            $0.httpsPort == httpsPort && $0.epoch < epoch && $0.profileID == currentProfileID
        }
        for removed in supersededSamePort {
            releaseRetiredPortIfUnused(removed.localPort)
        }
        _ = persistTailscaleState()
        if retainedTailscaleCleanups.isEmpty && !tailscaleStateUnreadable && tailscaleCleanupWarning != nil {
            tailscaleCleanupWarning = nil
        }

        let origin = "https://\(dnsName):\(httpsPort)"
        let mcpURL = "\(origin)/mcp"
        let detail = mode == .tailscaleFunnel
            ? "Tailscale Funnel active (public HTTPS)."
            : "Tailscale Serve active (private to your tailnet)."
        markTunnelReady(epoch: epoch, origin: origin, mcpURL: mcpURL, detail: detail)
    }

    private func markTunnelReady(epoch: UInt64, origin: String, mcpURL: String, detail: String) {
        guard !Task.isCancelled, generation == epoch else { return }
        tunnelState = .ready
        tunnelDetail = detail
        publicOrigin = origin
        publicMCPURL = mcpURL
        httpServer.publicOrigin = origin
        notifyStateChanged()
    }

    private func failTunnel(epoch: UInt64, detail: String) {
        guard !Task.isCancelled, generation == epoch else { return }
        if tailscaleStateUnreadable || desiredSpec?.mode == .lan || (httpServer.isRunning && retiredForwardedPorts.contains(httpServer.port)) {
            httpServer.stop()
        }
        if activeOrPendingTailscale == nil {
            retryRetainedCleanups(excludingHTTPSPort: nil, activeProfileID: nil)
        }
        tunnelState = .error
        tunnelDetail = detail
        publicOrigin = nil
        publicMCPURL = nil
        httpServer.publicOrigin = nil
        notifyStateChanged()
    }

    private func tearDownTunnelOnly() {
        generation &+= 1
        activeTask?.cancel()
        activeTask = nil
        terminateActiveProcess()
        retireActiveTailscaleIfLeaving(nextMode: nil)

        desiredSpec = nil
        publicOrigin = nil
        publicMCPURL = nil
        httpServer.publicOrigin = nil
    }

    private func terminateActiveProcess() {
        clearPipeHandlers(activePipes)
        activePipes = []
        if let proc = activeProcess {
            activeProcess = nil
            proc.terminationHandler = nil
            if proc.isRunning {
                proc.terminate()
            }
        }
    }

    private func clearPipeHandlers(_ pipes: [Pipe]) {
        for pipe in pipes {
            pipe.fileHandleForReading.readabilityHandler = nil
        }
    }

    private func attachLineReader(to pipe: Pipe, onLine: @escaping @Sendable (String) -> Void) {
        let bufferLock = OSAllocatedUnfairLock(initialState: Data())
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            let lines: [String] = bufferLock.withLock { remainder in
                remainder.append(chunk)
                var extracted: [String] = []
                let newline = UInt8(ascii: "\n")
                while let index = remainder.firstIndex(of: newline) {
                    let lineData = remainder[remainder.startIndex..<index]
                    remainder.removeSubrange(remainder.startIndex...index)
                    if let line = String(data: lineData, encoding: .utf8) {
                        extracted.append(line.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                }
                return extracted
            }
            for line in lines where !line.isEmpty {
                onLine(line)
            }
        }
    }

    func refreshTailscaleProbeIfNeeded(force: Bool = false) {
        guard probeTask == nil, let binPath = tailscaleDetector() else { return }
        if !force, let last = lastTailscaleProbeAt, Date().timeIntervalSince(last) < 15 {
            return
        }
        lastTailscaleProbeAt = Date()
        let runner = commandRunner
        probeTask = Task { @MainActor [weak self] in
            let info = await Task.detached(priority: .utility) {
                Self.queryTailscaleStatus(binPath: binPath, runner: runner)
            }.value
            guard let self else { return }
            self.probeTask = nil
            if self.updateCachedTailscaleStatus(info) {
                self.notifyStateChanged()
            }
        }
    }

    // MARK: - Pure URL / Snippet / Binary Helpers

    nonisolated static func normalizePublicMCPURL(
        _ raw: String,
        allowPrivateHTTP: Bool = false
    ) -> Result<NormalizedPublicURL, RemoteMCPURLError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard let components = URLComponents(string: trimmed) else {
            return .failure(.invalidURL)
        }
        if components.user != nil || components.password != nil {
            return .failure(.embeddedCredentials)
        }
        if components.query != nil || components.fragment != nil {
            return .failure(.queryOrFragmentNotAllowed)
        }
        guard let host = components.host, !host.isEmpty else {
            return .failure(.missingHost)
        }
        let lowerScheme = (components.scheme ?? "").lowercased()
        let isLocal = (host == "localhost" || host == "127.0.0.1")
        let isAllowedPrivateHTTP = allowPrivateHTTP && MCPHTTPServer.isPrivateOrLocalHost(host)
        guard lowerScheme == "https" || ((isLocal || isAllowedPrivateHTTP) && lowerScheme == "http") else {
            return .failure(.nonHTTPS)
        }

        var origin = "\(lowerScheme)://\(host)"
        if let explicitPort = components.port {
            origin += ":\(explicitPort)"
        }

        var cleanPath = components.path
        while cleanPath.hasSuffix("/") {
            cleanPath.removeLast()
        }

        let mcpURL: String
        if cleanPath.isEmpty {
            mcpURL = "\(origin)/mcp"
        } else if cleanPath.hasSuffix("/mcp") {
            mcpURL = "\(origin)\(cleanPath)"
        } else {
            mcpURL = "\(origin)\(cleanPath)/mcp"
        }

        return .success(NormalizedPublicURL(origin: origin, mcpURL: mcpURL))
    }

    nonisolated static func extractTryCloudflareURL(from line: String) -> String? {
        let marker = "https://"
        var searchRange = line.startIndex..<line.endIndex
        while let found = line.range(of: marker, range: searchRange) {
            let tail = line[found.lowerBound...]
            let tokenChars = tail.prefix { ch in
                ch.isASCII && (ch.isLetter || ch.isNumber || ch == ":" || ch == "/" || ch == "." || ch == "-")
            }
            let candidate = String(tokenChars)
            if let url = URL(string: candidate),
               url.scheme?.lowercased() == "https",
               let host = url.host?.lowercased(),
               host.hasSuffix(".trycloudflare.com"),
               host.count > ".trycloudflare.com".count {
                return "https://\(host)"
            }
            if found.upperBound >= line.endIndex {
                break
            }
            searchRange = found.upperBound..<line.endIndex
        }
        return nil
    }

    nonisolated static func parseTailscaleStatusJSON(_ raw: String) -> TailscaleStatusInfo {
        let decoder = JSONDecoder()
        let decoded: RawTailscaleStatusJSON
        do {
            decoded = try decoder.decode(RawTailscaleStatusJSON.self, from: Data(raw.utf8))
        } catch {
            return TailscaleStatusInfo(installed: true, running: false, dnsName: nil, tailscaleIP: nil)
        }

        let running = (decoded.backendState == "Running")
        let dnsName: String?
        if let rawDNS = decoded.selfNode?.dnsName {
            let trimmed = rawDNS.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            dnsName = trimmed.isEmpty ? nil : trimmed
        } else {
            dnsName = nil
        }

        let topIPs = decoded.tailscaleIPs ?? []
        let nodeIPs = decoded.selfNode?.tailscaleIPs ?? []
        let ipCandidates = topIPs.isEmpty ? nodeIPs : topIPs
        let tailscaleIP = ipCandidates.first { MCPHTTPServer.parseIPv4Octets($0) != nil }

        let trimmedID = decoded.selfNode?.id?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPK = decoded.selfNode?.publicKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileID: String?
        if let trimmedID, !trimmedID.isEmpty {
            profileID = "id:\(trimmedID)"
        } else if let trimmedPK, !trimmedPK.isEmpty {
            profileID = "key:\(trimmedPK)"
        } else if let dnsName {
            profileID = "dns:\(dnsName.lowercased())"
        } else {
            profileID = nil
        }

        return TailscaleStatusInfo(
            installed: true,
            running: running,
            dnsName: dnsName,
            tailscaleIP: tailscaleIP,
            profileID: profileID
        )
    }

    nonisolated static func selectPrimaryLANIPv4(from candidates: [(name: String, ip: String)]) -> String? {
        var best: (rank: Int, ip: String)?
        for candidate in candidates {
            guard let octets = MCPHTTPServer.parseIPv4Octets(candidate.ip),
                  MCPHTTPServer.isRFC1918PrivateIPv4(octets) else {
                continue
            }
            let rank: Int
            if candidate.name == "en0" {
                rank = 0
            } else if candidate.name == "en1" {
                rank = 1
            } else {
                rank = 2
            }
            if let currentBest = best {
                if rank < currentBest.rank {
                    best = (rank, candidate.ip)
                }
            } else {
                best = (rank, candidate.ip)
            }
        }
        return best?.ip
    }

    nonisolated static func detectPrimaryLANIPv4() -> String? {
        var addressPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addressPointer) == 0, let first = addressPointer else { return nil }
        defer { freeifaddrs(addressPointer) }

        var candidates: [(name: String, ip: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp && isRunning && !isLoopback,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let name = String(cString: current.pointee.ifa_name)
            if name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw")
                || name.hasPrefix("bridge") || name.hasPrefix("lo") {
                continue
            }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let res = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard res == 0 else { continue }
            candidates.append((name: name, ip: String(cString: hostname)))
        }
        return selectPrimaryLANIPv4(from: candidates)
    }

    nonisolated static func buildRemoteSnippets(
        activeURL: String,
        bearerToken: String
    ) -> (claude: String, codex: String, jsonConfig: String) {
        let claude = "claude mcp add --transport http resonant \(activeURL) --header \"Authorization: Bearer \(bearerToken)\""
        let codex = "codex mcp add resonant --url \(activeURL)"

        let envelope = SnippetServersEnvelope(
            mcpServers: [
                "resonant": SnippetServersEnvelope.ServerEntry(
                    type: "http",
                    url: activeURL,
                    headers: ["Authorization": "Bearer \(bearerToken)"]
                )
            ]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let jsonConfig: String
        do {
            let data = try encoder.encode(envelope)
            jsonConfig = String(data: data, encoding: .utf8) ?? "{}"
        } catch {
            jsonConfig = "{}"
        }
        return (claude, codex, jsonConfig)
    }

    nonisolated private static func detectCloudflared() -> String? {
        let candidates = [
            "/opt/homebrew/bin/cloudflared",
            "/usr/local/bin/cloudflared",
            "/usr/bin/cloudflared"
        ]
        return findExecutable(named: "cloudflared", fallbackPaths: candidates)
    }

    nonisolated private static func detectTailscale() -> String? {
        let candidates = [
            "/opt/homebrew/bin/tailscale",
            "/usr/local/bin/tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/usr/bin/tailscale"
        ]
        return findExecutable(named: "tailscale", fallbackPaths: candidates)
    }

    nonisolated private static func findExecutable(named binary: String, fallbackPaths: [String]) -> String? {
        let fm = FileManager.default
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/\(binary)"
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        for path in fallbackPaths where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    nonisolated private static func queryTailscaleStatus(
        binPath: String,
        runner: CommandRunner = RemoteMCPManager.runCommandCapture
    ) -> TailscaleStatusInfo {
        let result = runner(binPath, ["status", "--json"])
        guard result.exitCode == 0 else {
            return TailscaleStatusInfo(installed: true, running: false, dnsName: nil)
        }
        return parseTailscaleStatusJSON(result.stdout)
    }

    private struct PipeCaptureBuffer: Sendable {
        var data = Data()
        var eof = false
    }

    nonisolated private static func runCommandCapture(
        executablePath: String,
        arguments: [String]
    ) -> (exitCode: Int32, stdout: String, stderr: String) {
        runCommandCaptureWithTimeout(
            executablePath: executablePath,
            arguments: arguments,
            timeoutSeconds: 5.0
        )
    }

    nonisolated static func runCommandCaptureWithTimeout(
        executablePath: String,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) -> (exitCode: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdoutLock = OSAllocatedUnfairLock(initialState: PipeCaptureBuffer())
        let stderrLock = OSAllocatedUnfairLock(initialState: PipeCaptureBuffer())
        let doneSemaphore = DispatchSemaphore(value: 0)

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                stdoutLock.withLock { $0.eof = true }
            } else {
                stdoutLock.withLock { $0.data.append(chunk) }
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                stderrLock.withLock { $0.eof = true }
            } else {
                stderrLock.withLock { $0.data.append(chunk) }
            }
        }
        process.terminationHandler = { _ in
            doneSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            return (-1, "", error.localizedDescription)
        }

        let waitResult = doneSemaphore.wait(timeout: .now() + max(0.05, timeoutSeconds))
        if waitResult == .timedOut {
            if process.isRunning {
                process.terminate()
                if doneSemaphore.wait(timeout: .now() + 0.25) == .timedOut, process.isRunning {
                    Darwin.kill(process.processIdentifier, SIGKILL)
                    _ = doneSemaphore.wait(timeout: .now() + 0.25)
                }
            }
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            let partialErr = stderrLock.withLock {
                String(data: $0.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            let message = partialErr.isEmpty
                ? "Command timed out after \(Int(timeoutSeconds.rounded()))s."
                : "\(partialErr) (timed out)"
            return (-1, "", message)
        }

        for _ in 0..<10 {
            if stdoutLock.withLock({ $0.eof }) && stderrLock.withLock({ $0.eof }) {
                break
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil

        let outStr = stdoutLock.withLock {
            (String(data: $0.data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let errStr = stderrLock.withLock {
            (String(data: $0.data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (process.terminationStatus, outStr, errStr)
    }

    nonisolated private static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
