import Foundation

struct SetupDeepLink: Equatable, Sendable {
    let token: String
    let serverURL: String
}

enum SetupDeepLinkParser {
    static func parse(
        _ url: URL,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> SetupDeepLink? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "resonantmac"
                || scheme == "resonantmac-dev"
                || scheme == "resonant-community"
                || scheme == "resonant-community-dev",
              url.host?.lowercased() == "setup",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems
        else {
            return nil
        }

        guard let token = items.first(where: { $0.name == "token" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !token.isEmpty
        else {
            return nil
        }

        let rawServer = items.first(where: { $0.name == "server" })?.value
        let resolvedServer: String
        if let rawServer, !rawServer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard case .success(let validated) = SelfHostEndpointConfig.validate(rawServer) else {
                return nil
            }
            resolvedServer = validated
        } else if AppEnvironment.isCommunityDistribution(infoDictionary: infoDictionary) {
            return nil
        } else {
            resolvedServer = SelfHostEndpointConfig.defaultServerURL
        }

        return SetupDeepLink(token: token, serverURL: resolvedServer)
    }
}

struct CloudBackupBundle: Codable, Equatable, Sendable {
    let version: Int
    let exportedAt: String
    let hotkeyTrigger: String?
    let hotkeyMode: String?
    let transcriptionLanguage: String?
    let primedLanguages: [String]?
    let mcpServerEnabled: Bool?
    let dictionaryEntries: [DictionaryBackupItem]

    init(
        version: Int,
        exportedAt: String,
        hotkeyTrigger: String?,
        hotkeyMode: String?,
        transcriptionLanguage: String?,
        primedLanguages: [String]? = nil,
        mcpServerEnabled: Bool?,
        dictionaryEntries: [DictionaryBackupItem]
    ) {
        self.version = version
        self.exportedAt = exportedAt
        self.hotkeyTrigger = hotkeyTrigger
        self.hotkeyMode = hotkeyMode
        self.transcriptionLanguage = transcriptionLanguage
        self.primedLanguages = primedLanguages
        self.mcpServerEnabled = mcpServerEnabled
        self.dictionaryEntries = dictionaryEntries
    }

    struct DictionaryBackupItem: Codable, Equatable, Sendable {
        let spoken: String
        let written: String
    }
}

struct CloudBackupUploadRequest: Encodable, Equatable, Sendable {
    let deviceId: String?
    let deviceName: String
    let appVersion: String?
    let macosVersion: String?
    let version: Int
    let bundle: CloudBackupBundle
}

struct CloudBackupMetadata: Codable, Equatable, Sendable {
    let id: String
    let deviceId: String?
    let version: Int
    let checksum: String
    let byteSize: Int
    let createdAt: Double
}

struct CloudBackupUploadResponse: Decodable, Equatable, Sendable {
    let ok: Bool
    let snapshot: CloudBackupMetadata
}

struct CloudBackupLatestEnvelope: Decodable, Equatable, Sendable {
    let ok: Bool
    let snapshots: [CloudBackupMetadata]
    let latest: RestorableBackup?

    struct RestorableBackup: Decodable, Equatable, Sendable {
        let id: String
        let deviceId: String?
        let version: Int
        let checksum: String
        let byteSize: Int
        let createdAt: Double
        let bundle: CloudBackupBundle
    }
}

struct DeviceSetupTokenResponse: Decodable, Equatable, Sendable {
    let ok: Bool
    let token: String
    let setupUrl: String
    let webFallbackUrl: String?
    let serverUrl: String
    let expiresAt: Double
}

struct CloudRegisteredDevice: Decodable, Equatable, Sendable {
    let id: String
    let deviceName: String?
}

struct DeviceSetupRedeemResponse: Decodable, Equatable, Sendable {
    let ok: Bool
    let serverUrl: String
    let accountEmail: String?
    let device: CloudRegisteredDevice?
    let latestBackup: CloudBackupLatestEnvelope.RestorableBackup?
}

struct SupportRequestPayload: Encodable, Equatable, Sendable {
    let email: String?
    let name: String?
    let kind: String
    let severity: String?
    let message: String
    let source: String
    let appVersion: String?
    let macosVersion: String?
    let diagnosticsFilename: String?
    let diagnosticsReport: String?

    init(
        email: String?,
        name: String?,
        kind: String,
        severity: String?,
        message: String,
        source: String,
        appVersion: String?,
        macosVersion: String?,
        diagnosticsFilename: String? = nil,
        diagnosticsReport: String? = nil
    ) {
        self.email = email
        self.name = name
        self.kind = kind
        self.severity = severity
        self.message = message
        self.source = source
        self.appVersion = appVersion
        self.macosVersion = macosVersion
        self.diagnosticsFilename = diagnosticsFilename
        self.diagnosticsReport = diagnosticsReport
    }
}

struct SupportRequestReceipt: Decodable, Equatable, Sendable {
    let ok: Bool
    let ticketId: String
    let state: String
    let t3Dispatched: Bool
    let diagnosticsAttached: Bool?
}

enum CloudBackupClientError: LocalizedError, Equatable, Sendable {
    case invalidBaseURL
    case httpError(status: Int, message: String)
    case decodingError(String)

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            "Invalid Resonant server URL."
        case .httpError(let status, let message):
            "Server error (\(status)): \(message)"
        case .decodingError(let detail):
            "Could not parse server response: \(detail)"
        }
    }
}

final class CloudBackupClient: Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func checkHealth(baseURL: String) async throws -> SelfHostHealthResponse {
        let url = try endpointURL(baseURL: baseURL, path: "/api/self-host/health")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        return try await send(request, as: SelfHostHealthResponse.self)
    }

    func uploadBackup(
        baseURL: String,
        authToken: String,
        payload: CloudBackupUploadRequest
    ) async throws -> CloudBackupUploadResponse {
        let url = try endpointURL(baseURL: baseURL, path: "/api/cloud/backup")
        var request = try jsonRequest(url: url, method: "POST", body: payload, authToken: authToken)
        request.timeoutInterval = 20
        return try await send(request, as: CloudBackupUploadResponse.self)
    }

    func fetchLatestBackup(
        baseURL: String,
        authToken: String
    ) async throws -> CloudBackupLatestEnvelope {
        let url = try endpointURL(baseURL: baseURL, path: "/api/cloud/backup?includeLatest=1")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 20
        return try await send(request, as: CloudBackupLatestEnvelope.self)
    }

    func mintDeviceSetupToken(
        baseURL: String,
        authToken: String,
        deviceLabel: String?
    ) async throws -> DeviceSetupTokenResponse {
        struct Body: Encodable {
            let deviceLabel: String?
            let serverUrl: String
        }
        let url = try endpointURL(baseURL: baseURL, path: "/api/cloud/device-setup")
        let request = try jsonRequest(
            url: url,
            method: "POST",
            body: Body(deviceLabel: deviceLabel, serverUrl: baseURL),
            authToken: authToken
        )
        return try await send(request, as: DeviceSetupTokenResponse.self)
    }

    func redeemDeviceSetupToken(
        baseURL: String,
        token: String,
        deviceName: String,
        appVersion: String?,
        macosVersion: String?
    ) async throws -> DeviceSetupRedeemResponse {
        struct Body: Encodable {
            let token: String
            let deviceName: String
            let appVersion: String?
            let macosVersion: String?
        }
        let url = try endpointURL(baseURL: baseURL, path: "/api/cloud/device-setup/redeem")
        let request = try jsonRequest(
            url: url,
            method: "POST",
            body: Body(
                token: token,
                deviceName: deviceName,
                appVersion: appVersion,
                macosVersion: macosVersion
            ),
            authToken: nil
        )
        return try await send(request, as: DeviceSetupRedeemResponse.self)
    }

    func submitSupportRequest(
        baseURL: String,
        authToken: String?,
        payload: SupportRequestPayload
    ) async throws -> SupportRequestReceipt {
        let url = try endpointURL(baseURL: baseURL, path: "/api/support/request")
        let request = try jsonRequest(url: url, method: "POST", body: payload, authToken: authToken)
        return try await send(request, as: SupportRequestReceipt.self)
    }

    private func endpointURL(baseURL: String, path: String) throws -> URL {
        guard case .success(let normalized) = SelfHostEndpointConfig.validate(baseURL),
              let url = URL(string: normalized + path)
        else {
            throw CloudBackupClientError.invalidBaseURL
        }
        return url
    }

    private func jsonRequest<T: Encodable>(
        url: URL,
        method: String,
        body: T,
        authToken: String?
    ) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let authToken, !authToken.isEmpty {
            request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private struct ErrorPayload: Decodable {
        let error: String?
    }

    private func send<T: Decodable>(_ request: URLRequest, as type: T.Type) async throws -> T {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudBackupClientError.httpError(status: 0, message: "Non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONDecoder().decode(ErrorPayload.self, from: data).error)
                ?? String(data: data, encoding: .utf8)
                ?? "Request failed"
            throw CloudBackupClientError.httpError(status: http.statusCode, message: message)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw CloudBackupClientError.decodingError(error.localizedDescription)
        }
    }
}
