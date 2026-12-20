import Defaults
import Foundation

extension Defaults.Keys {
    static let customCloudServerURL = Key<String?>("customCloudServerURL", default: nil, suite: AppDefaults.suite)
    static let approvedCloudCredentialOrigin = Key<String?>("approvedCloudCredentialOrigin", default: nil, suite: AppDefaults.suite)
    static let registeredCloudDeviceID = Key<String?>("registeredCloudDeviceID", default: nil, suite: AppDefaults.suite)
    static let registeredCloudDeviceIDs = Key<[String: String]>("registeredCloudDeviceIDs", default: [:], suite: AppDefaults.suite)
    static let lastCloudBackupSnapshotID = Key<String?>("lastCloudBackupSnapshotID", default: nil, suite: AppDefaults.suite)
    static let lastCloudBackupTimestamp = Key<Double?>("lastCloudBackupTimestamp", default: nil, suite: AppDefaults.suite)
    static let lastCloudBackupByteSize = Key<Int?>("lastCloudBackupByteSize", default: nil, suite: AppDefaults.suite)
}

enum SelfHostEndpointValidationError: LocalizedError, Equatable, Sendable {
    case emptyURL
    case malformedURL
    case embeddedCredentialsNotAllowed
    case insecureScheme

    var errorDescription: String? {
        switch self {
        case .emptyURL:
            "Server URL is required."
        case .malformedURL:
            "Server URL is not a valid URL."
        case .embeddedCredentialsNotAllowed:
            "Server URL must not contain embedded credentials."
        case .insecureScheme:
            "Server URL must use https:// (or http://localhost for local development)."
        }
    }
}

struct SelfHostHealthResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let mode: String
    let version: String
    let d1Connected: Bool
    let authEnabled: Bool
    let backupEnabled: Bool
    let teamsEnabled: Bool
    let t3SupportWebhookEnabled: Bool?
}

struct SelfHostEndpointConfig: Equatable, Sendable {
    static let defaultServerURL = "https://www.onresonant.com"
    static let unconfiguredCommunityServerURL = "https://localhost.invalid"

    static func defaultServerURL(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> String {
        AppEnvironment.isCommunityDistribution(infoDictionary: infoDictionary)
            ? unconfiguredCommunityServerURL
            : defaultServerURL
    }

    let serverURL: String

    var isCustomServer: Bool {
        serverURL != Self.defaultServerURL(infoDictionary: Bundle.main.infoDictionary)
    }

    var origin: String {
        Self.origin(of: serverURL) ?? Self.defaultServerURL(infoDictionary: Bundle.main.infoDictionary)
    }

    init(
        serverURL: String = Self.defaultServerURL(infoDictionary: Bundle.main.infoDictionary),
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) {
        if case .success(let normalized) = Self.validate(serverURL) {
            self.serverURL = normalized
        } else {
            self.serverURL = Self.defaultServerURL(infoDictionary: infoDictionary)
        }
    }

    static func origin(of raw: String) -> String? {
        guard case .success(let normalized) = validate(raw),
              let components = URLComponents(string: normalized),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased()
        else {
            return nil
        }
        if let port = components.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    /// Returns true unless `targetURL` is already the built-in Resonant origin or an
    /// explicitly approved custom credential origin. Checking persisted credential approval
    /// (rather than `currentServerURL`) prevents a legacy unapproved saved URL from silently
    /// gaining bearer-token trust across upgrades.
    static func requiresExplicitTrustConfirmation(
        for targetURL: String,
        approvedCustomOrigin: String? = Defaults[.approvedCloudCredentialOrigin]
    ) -> Bool {
        !canSendCloudCredential(to: targetURL, approvedCustomOrigin: approvedCustomOrigin)
    }

    /// Cloud bearer tokens are only sent to the built-in Resonant origin or a custom
    /// origin that the user explicitly approved via Settings or a confirmed setup flow.
    static func canSendCloudCredential(
        to serverURL: String,
        approvedCustomOrigin: String? = Defaults[.approvedCloudCredentialOrigin],
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> Bool {
        guard let targetOrigin = origin(of: serverURL) else { return false }
        if !AppEnvironment.isCommunityDistribution(infoDictionary: infoDictionary),
           targetOrigin == origin(of: defaultServerURL) {
            return true
        }
        guard let approvedCustomOrigin, let approvedOrigin = origin(of: approvedCustomOrigin) else {
            return false
        }
        return targetOrigin == approvedOrigin
    }

    static func approveCredentialOrigin(
        for serverURL: String?,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) {
        let isCommunity = AppEnvironment.isCommunityDistribution(infoDictionary: infoDictionary)
        guard let serverURL,
              let targetOrigin = origin(of: serverURL),
              isCommunity || targetOrigin != origin(of: defaultServerURL)
        else {
            Defaults[.approvedCloudCredentialOrigin] = nil
            return
        }
        Defaults[.approvedCloudCredentialOrigin] = targetOrigin
    }

    static func deviceIDStorageKey(serverURL: String, accountEmail: String?) -> String {
        let resolvedOrigin = origin(of: serverURL) ?? defaultServerURL
        let normalizedEmail = accountEmail?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? "anonymous"
        return "\(resolvedOrigin)|\(normalizedEmail)"
    }

    static func registeredDeviceID(forServerURL serverURL: String, accountEmail: String?) -> String? {
        let key = deviceIDStorageKey(serverURL: serverURL, accountEmail: accountEmail)
        if let scoped = Defaults[.registeredCloudDeviceIDs][key], !scoped.isEmpty {
            return scoped
        }
        return nil
    }

    static func saveRegisteredDeviceID(_ deviceID: String?, forServerURL serverURL: String, accountEmail: String?) {
        let key = deviceIDStorageKey(serverURL: serverURL, accountEmail: accountEmail)
        var map = Defaults[.registeredCloudDeviceIDs]
        if let deviceID, !deviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
            map[key] = trimmed
            Defaults[.registeredCloudDeviceID] = trimmed
        } else {
            map.removeValue(forKey: key)
        }
        Defaults[.registeredCloudDeviceIDs] = map
    }

    static func validate(_ raw: String) -> Result<String, SelfHostEndpointValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.emptyURL)
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host,
              !host.isEmpty
        else {
            return .failure(.malformedURL)
        }
        if components.user != nil || components.password != nil {
            return .failure(.embeddedCredentialsNotAllowed)
        }
        let isLocal = host == "localhost" || host == "127.0.0.1"
        guard scheme == "https" || (isLocal && scheme == "http") else {
            return .failure(.insecureScheme)
        }

        var normalized = "\(scheme)://\(host)"
        if let port = components.port {
            normalized += ":\(port)"
        }
        let cleanedPath = components.path.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        if !cleanedPath.isEmpty {
            normalized += cleanedPath
        }
        return .success(normalized)
    }

    static func current(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> SelfHostEndpointConfig {
        if let saved = Defaults[.customCloudServerURL], !saved.isEmpty {
            return SelfHostEndpointConfig(serverURL: saved, infoDictionary: infoDictionary)
        }
        return SelfHostEndpointConfig(
            serverURL: defaultServerURL(infoDictionary: infoDictionary),
            infoDictionary: infoDictionary
        )
    }

    static func saveCustomURL(
        _ raw: String?,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> Result<SelfHostEndpointConfig, SelfHostEndpointValidationError> {
        let fallback = defaultServerURL(infoDictionary: infoDictionary)
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            Defaults[.customCloudServerURL] = nil
            return .success(SelfHostEndpointConfig(serverURL: fallback, infoDictionary: infoDictionary))
        }
        switch validate(raw) {
        case .success(let normalized):
            Defaults[.customCloudServerURL] = normalized == fallback ? nil : normalized
            return .success(SelfHostEndpointConfig(serverURL: normalized, infoDictionary: infoDictionary))
        case .failure(let error):
            return .failure(error)
        }
    }
}
