import Foundation

struct RemoteMCPOAuthClientDTO: Encodable, Sendable {
    let id: String
    let name: String
    let createdAt: String
    let lastUsedAt: String?

    init(from record: MCPOAuthClientPublic) {
        self.id = record.id
        self.name = record.name
        self.createdAt = record.createdAt
        self.lastUsedAt = record.lastUsedAt
    }
}

struct RemoteMCPStatusDTO: Encodable, Sendable {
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
    let oauthClients: [RemoteMCPOAuthClientDTO]
    let claudeCliCommand: String
    let codexCliCommand: String
    let httpJsonConfig: String

    init(from snapshot: RemoteMCPSnapshot) {
        self.enabled = snapshot.enabled
        self.running = snapshot.running
        self.port = snapshot.port
        self.localUrl = snapshot.localUrl
        self.lanUrl = snapshot.lanUrl
        self.mode = snapshot.mode
        self.tunnelState = snapshot.tunnelState
        self.tunnelDetail = snapshot.tunnelDetail
        self.cleanupWarning = snapshot.cleanupWarning
        self.publicUrl = snapshot.publicUrl
        self.activeUrl = snapshot.activeUrl
        self.secretPathEnabled = snapshot.secretPathEnabled
        self.secretPathUrl = snapshot.secretPathUrl
        self.bearerToken = snapshot.bearerToken
        self.pairingCode = snapshot.pairingCode
        self.customPublicUrl = snapshot.customPublicUrl
        self.hasCloudflareTunnelToken = snapshot.hasCloudflareTunnelToken
        self.cloudflaredInstalled = snapshot.cloudflaredInstalled
        self.tailscaleInstalled = snapshot.tailscaleInstalled
        self.tailscaleRunning = snapshot.tailscaleRunning
        self.tailscaleDnsName = snapshot.tailscaleDnsName
        self.tailscaleIp = snapshot.tailscaleIp
        self.hipaaBlocked = snapshot.hipaaBlocked
        self.oauthClients = snapshot.oauthClients.map { RemoteMCPOAuthClientDTO(from: $0) }
        self.claudeCliCommand = snapshot.claudeCliCommand
        self.codexCliCommand = snapshot.codexCliCommand
        self.httpJsonConfig = snapshot.httpJsonConfig
    }
}

struct RemoteMCPConfigureParams: Decodable, Sendable {
    let enabled: Bool
    let mode: String
    let customPublicUrl: String?
    let cloudflareTunnelToken: String?
    let clearCloudflareTunnelToken: Bool
    let secretPathEnabled: Bool

    private enum CodingKeys: String, CodingKey {
        case enabled
        case mode
        case customPublicUrl
        case cloudflareTunnelToken
        case clearCloudflareTunnelToken
        case secretPathEnabled
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try container.decode(Bool.self, forKey: .enabled)
        self.mode = try container.decode(String.self, forKey: .mode)
        self.customPublicUrl = try container.decodeIfPresent(String.self, forKey: .customPublicUrl)
        self.cloudflareTunnelToken = try container.decodeIfPresent(String.self, forKey: .cloudflareTunnelToken)
        self.clearCloudflareTunnelToken =
            try container.decodeIfPresent(Bool.self, forKey: .clearCloudflareTunnelToken) ?? false
        self.secretPathEnabled =
            try container.decodeIfPresent(Bool.self, forKey: .secretPathEnabled) ?? false
    }
}

struct RemoteMCPRevokeClientParams: Decodable, Sendable {
    let id: String?
    let all: Bool

    private enum CodingKeys: String, CodingKey {
        case id
        case all
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id)
        self.all = try container.decodeIfPresent(Bool.self, forKey: .all) ?? false
    }
}

extension WebUIBridge {
    func remoteMCPStatus(appState: AppState) -> RemoteMCPStatusDTO {
        let settings = appState.settingsManager
        let snap = appState.remoteMCPManager.snapshot(
            enabled: settings.remoteMCPEnabled,
            mode: settings.remoteMCPMode,
            customPublicURL: settings.remoteMCPCustomURL,
            secretPathEnabled: settings.remoteMCPSecretPathEnabled,
            hipaaMode: settings.hipaaMode
        )
        return RemoteMCPStatusDTO(from: snap)
    }

    func handleRemoteMCPStatus() throws -> any Encodable {
        let appState = try requireAppState()
        appState.remoteMCPManager.refreshTailscaleProbeIfNeeded()
        return remoteMCPStatus(appState: appState)
    }

    func handleRemoteMCPConfigure(_ params: RemoteMCPConfigureParams) throws -> any Encodable {
        let appState = try requireAppState()
        guard RemoteMCPMode(rawValue: params.mode.trimmingCharacters(in: .whitespacesAndNewlines)) != nil else {
            throw BridgeError(errorDescription: "Invalid remote MCP mode.")
        }

        if params.clearCloudflareTunnelToken {
            RemoteMCPCloudflareSecretStore.delete()
        } else if let rawToken = params.cloudflareTunnelToken?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawToken.isEmpty {
            guard RemoteMCPCloudflareSecretStore.save(token: rawToken) else {
                throw BridgeError(errorDescription: "Failed to persist Cloudflare Tunnel Token in Keychain.")
            }
        }

        let settings = appState.settingsManager
        settings.remoteMCPEnabled = params.enabled
        settings.remoteMCPMode = params.mode.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.remoteMCPCustomURL = (params.customPublicUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        settings.remoteMCPSecretPathEnabled = params.secretPathEnabled
        appState.syncRemoteMCPState()

        let dto = remoteMCPStatus(appState: appState)
        push("mcp.remoteChanged", payload: dto)
        return dto
    }

    func handleRemoteMCPRotateToken() throws -> any Encodable {
        let appState = try requireAppState()
        appState.remoteMCPManager.authStore.rotateBearerToken()
        let dto = remoteMCPStatus(appState: appState)
        push("mcp.remoteChanged", payload: dto)
        return dto
    }

    func handleRemoteMCPRotatePairingCode() throws -> any Encodable {
        let appState = try requireAppState()
        appState.remoteMCPManager.authStore.rotatePairingCode()
        let dto = remoteMCPStatus(appState: appState)
        push("mcp.remoteChanged", payload: dto)
        return dto
    }

    func handleRemoteMCPRevokeClient(_ params: RemoteMCPRevokeClientParams) throws -> any Encodable {
        let appState = try requireAppState()
        appState.remoteMCPManager.authStore.revokeClient(id: params.id, all: params.all)
        let dto = remoteMCPStatus(appState: appState)
        push("mcp.remoteChanged", payload: dto)
        return dto
    }
}
