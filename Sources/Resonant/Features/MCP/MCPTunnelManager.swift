import CryptoKit
import Foundation
import os

enum RemoteMCPMode: String, Codable, Equatable, Sendable {
    case local
    case cloudflareQuick = "cloudflare_quick"
    case cloudflareNamed = "cloudflare_named"
    case tailscaleFunnel = "tailscale_funnel"
    case tailscaleServe = "tailscale_serve"

    static func fromWire(_ raw: String) -> RemoteMCPMode {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return RemoteMCPMode(rawValue: trimmed) ?? .cloudflareQuick
    }

    var isTunnel: Bool {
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
}

struct RemoteMCPSnapshot: Equatable, Sendable {
    let enabled: Bool
    let running: Bool
    let port: UInt16?
    let localUrl: String
    let mode: String
    let tunnelState: String
    let tunnelDetail: String?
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
}

private struct RawTailscaleStatusJSON: Decodable, Sendable {
    struct SelfNode: Decodable, Sendable {
        let dnsName: String?

        enum CodingKeys: String, CodingKey {
            case dnsName = "DNSName"
        }
    }

    let backendState: String?
    let selfNode: SelfNode?

    enum CodingKeys: String, CodingKey {
        case backendState = "BackendState"
        case selfNode = "Self"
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
    nonisolated private static let tailscaleHTTPSPort = "8443"

    let authStore: MCPOAuthStore
    let httpServer: MCPHTTPServer

    private var generation: UInt64 = 0
    private var desiredSpec: DesiredTunnelSpec?
    private var tunnelState: RemoteMCPTunnelState = .off
    private var tunnelDetail: String?
    private var publicOrigin: String?
    private var publicMCPURL: String?

    private var activeTask: Task<Void, Never>?
    private var activeProcess: Process?
    private var activePipes: [Pipe] = []
    private var activeTailscale: (binPath: String, subcommand: String)?
    private var cachedTailscaleStatus = TailscaleStatusInfo(installed: false, running: false, dnsName: nil)
    private var probeTask: Task<Void, Never>?

    init(
        dataStore: DataStore,
        directoryURL: URL = MCPOAuthStore.defaultDirectoryURL
    ) {
        let auth = MCPOAuthStore(directoryURL: directoryURL)
        self.authStore = auth
        self.httpServer = MCPHTTPServer(
            dataStore: dataStore,
            authStore: auth,
            directoryURL: directoryURL
        )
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

        if hipaaMode {
            tearDownTunnelOnly()
            httpServer.stop()
            tunnelState = enabled ? .blockedHipaa : .off
            tunnelDetail = enabled
                ? "Remote MCP URLs and tunnels are disabled while HIPAA mode is enabled."
                : nil
            notifyStateChanged()
            return
        }

        if !enabled {
            tearDownTunnelOnly()
            httpServer.stop()
            tunnelState = .off
            tunnelDetail = nil
            notifyStateChanged()
            return
        }

        httpServer.start()
        refreshTailscaleProbeIfNeeded()

        let cfToken = RemoteMCPCloudflareSecretStore.read()
        let currentPort = httpServer.isRunning && httpServer.port > 0
            ? httpServer.port
            : MCPHTTPServer.defaultPort
        let spec = DesiredTunnelSpec(
            mode: mode,
            localPort: currentPort,
            customPublicURL: customPublicURL,
            tokenDigest: Self.sha256Hex(cfToken ?? "")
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
        let effectivePort: UInt16? = httpServer.isRunning && httpServer.port > 0 ? httpServer.port : nil
        let portNumber = effectivePort ?? MCPHTTPServer.defaultPort
        let localURL = "http://127.0.0.1:\(portNumber)/mcp"
        let activePublicURL = publicMCPURL
        let activeURL = activePublicURL ?? localURL

        let token = authStore.bearerToken
        let pairingCode = authStore.pairingCode
        let secretPathURL: String?
        if secretPathEnabled && !hipaaMode {
            let trimmedBase = activeURL.hasSuffix("/mcp")
                ? String(activeURL.dropLast("/mcp".count))
                : activeURL
            secretPathURL = "\(trimmedBase)/mcp/t/\(token)"
        } else {
            secretPathURL = nil
        }

        let cloudflaredInstalled = Self.detectCloudflared() != nil
        let tailscaleBin = Self.detectTailscale()
        let tailscaleInstalled = (tailscaleBin != nil)
        let effectiveTS = tailscaleInstalled
            ? cachedTailscaleStatus
            : TailscaleStatusInfo(installed: false, running: false, dnsName: nil)

        let (claudeCmd, codexCmd, jsonConfig) = Self.buildRemoteSnippets(
            activeURL: activeURL,
            bearerToken: token
        )

        return RemoteMCPSnapshot(
            enabled: enabled,
            running: httpServer.isRunning && !hipaaMode,
            port: effectivePort,
            localUrl: localURL,
            mode: mode.rawValue,
            tunnelState: hipaaMode && enabled ? RemoteMCPTunnelState.blockedHipaa.rawValue : tunnelState.rawValue,
            tunnelDetail: tunnelDetail,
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
        generation &+= 1
        let epoch = generation
        desiredSpec = spec
        tunnelState = .starting
        tunnelDetail = "Starting HTTP MCP server..."

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let boundPort = await self.waitForHTTPPort(epoch: epoch)
            guard self.generation == epoch, let localPort = boundPort else { return }

            if spec.mode == .local {
                self.reconcileLocalMode(epoch: epoch, customPublicURL: spec.customPublicURL)
                return
            }

            switch spec.mode {
            case .local:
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
            if generation != epoch {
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
            switch Self.normalizePublicMCPURL(customPublicURL) {
            case .success(let normalized):
                markTunnelReady(
                    epoch: epoch,
                    origin: normalized.origin,
                    mcpURL: normalized.mcpURL,
                    detail: "Listening locally with custom public URL."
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

    private func startTailscale(epoch: UInt64, mode: RemoteMCPMode, localPort: UInt16) async {
        guard let binPath = Self.detectTailscale() else {
            failTunnel(
                epoch: epoch,
                detail: "Tailscale is not installed. Install Tailscale and sign in to your tailnet."
            )
            return
        }

        let statusInfo = await Task.detached(priority: .utility) {
            Self.queryTailscaleStatus(binPath: binPath)
        }.value

        guard generation == epoch else { return }
        cachedTailscaleStatus = statusInfo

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

        let subcommand = (mode == .tailscaleFunnel) ? "funnel" : "serve"
        let targetArg = "http://127.0.0.1:\(localPort)"
        let httpsFlag = "--https=\(Self.tailscaleHTTPSPort)"

        let outputResult = await Task.detached(priority: .utility) {
            Self.runCommandCapture(
                executablePath: binPath,
                arguments: [subcommand, "--bg", httpsFlag, targetArg]
            )
        }.value

        guard generation == epoch else { return }

        guard outputResult.exitCode == 0 else {
            let reason = outputResult.stderr.isEmpty ? outputResult.stdout : outputResult.stderr
            let message = reason.isEmpty ? "Tailscale \(subcommand) exited with status \(outputResult.exitCode)." : reason
            failTunnel(epoch: epoch, detail: message)
            return
        }

        activeTailscale = (binPath: binPath, subcommand: subcommand)
        let origin = "https://\(dnsName):\(Self.tailscaleHTTPSPort)"
        let mcpURL = "\(origin)/mcp"
        let detail = mode == .tailscaleFunnel
            ? "Tailscale Funnel active (public HTTPS)."
            : "Tailscale Serve active (private to your tailnet)."
        markTunnelReady(epoch: epoch, origin: origin, mcpURL: mcpURL, detail: detail)
    }

    private func markTunnelReady(epoch: UInt64, origin: String, mcpURL: String, detail: String) {
        guard generation == epoch else { return }
        tunnelState = .ready
        tunnelDetail = detail
        publicOrigin = origin
        publicMCPURL = mcpURL
        httpServer.publicOrigin = origin
        notifyStateChanged()
    }

    private func failTunnel(epoch: UInt64, detail: String) {
        guard generation == epoch else { return }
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

        if let activeTS = activeTailscale {
            activeTailscale = nil
            let binPath = activeTS.binPath
            let subcommand = activeTS.subcommand
            let httpsFlag = "--https=\(Self.tailscaleHTTPSPort)"
            Task.detached(priority: .utility) {
                _ = Self.runCommandCapture(
                    executablePath: binPath,
                    arguments: [subcommand, httpsFlag, "off"]
                )
            }
        }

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

    private func refreshTailscaleProbeIfNeeded() {
        guard probeTask == nil, let binPath = Self.detectTailscale() else { return }
        probeTask = Task { @MainActor [weak self] in
            let info = await Task.detached(priority: .utility) {
                Self.queryTailscaleStatus(binPath: binPath)
            }.value
            guard let self else { return }
            self.probeTask = nil
            if self.cachedTailscaleStatus != info {
                self.cachedTailscaleStatus = info
                self.notifyStateChanged()
            }
        }
    }

    // MARK: - Pure URL / Snippet / Binary Helpers

    nonisolated static func normalizePublicMCPURL(_ raw: String) -> Result<NormalizedPublicURL, RemoteMCPURLError> {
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
        guard lowerScheme == "https" || (isLocal && lowerScheme == "http") else {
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
            return TailscaleStatusInfo(installed: true, running: false, dnsName: nil)
        }

        let running = (decoded.backendState == "Running")
        let dnsName: String?
        if let rawDNS = decoded.selfNode?.dnsName {
            let trimmed = rawDNS.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            dnsName = trimmed.isEmpty ? nil : trimmed
        } else {
            dnsName = nil
        }

        return TailscaleStatusInfo(installed: true, running: running, dnsName: dnsName)
    }

    nonisolated static func buildRemoteSnippets(
        activeURL: String,
        bearerToken: String
    ) -> (claude: String, codex: String, jsonConfig: String) {
        let claude = "claude mcp add --transport http resonant \(activeURL)"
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

    nonisolated private static func queryTailscaleStatus(binPath: String) -> TailscaleStatusInfo {
        let result = runCommandCapture(executablePath: binPath, arguments: ["status", "--json"])
        guard result.exitCode == 0 else {
            return TailscaleStatusInfo(installed: true, running: false, dnsName: nil)
        }
        return parseTailscaleStatusJSON(result.stdout)
    }

    nonisolated private static func runCommandCapture(
        executablePath: String,
        arguments: [String]
    ) -> (exitCode: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return (-1, "", error.localizedDescription)
        }

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let outStr = (String(data: outData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let errStr = (String(data: errData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (process.terminationStatus, outStr, errStr)
    }

    nonisolated private static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
