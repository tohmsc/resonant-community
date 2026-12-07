import Foundation

enum AppEnvironment: String, CaseIterable {
    case development
    case production

    enum InfoDictionaryKey {
        static let environment = "ResonantAppEnvironment"
        static let convexCloudURL = "ResonantConvexCloudURL"
        static let authBaseURL = "ResonantAuthBaseURL"
    }

    enum ProcessEnvironmentKey {
        static let environment = "RESONANT_APP_ENV"
        static let convexCloudURL = "RESONANT_CONVEX_CLOUD_URL"
        static let authBaseURL = "RESONANT_AUTH_BASE_URL"
    }

    static let developmentConvexCloudURL = URL(string: "https://localhost.invalid")!
    static let productionConvexCloudURL = URL(string: "https://localhost.invalid")!
    static let developmentAuthBaseURL = URL(string: "http://localhost:3000")!
    static let productionAuthBaseURL = URL(string: "https://www.onresonant.com")!

    static var current: AppEnvironment {
        resolve(
            processEnvironment: ProcessInfo.processInfo.environment,
            infoDictionary: Bundle.main.infoDictionary
        )
    }

    static func resolve(
        processEnvironment: [String: String],
        infoDictionary: [String: Any]?
    ) -> AppEnvironment {
        if let rawProcessValue = processEnvironment[ProcessEnvironmentKey.environment],
           let environment = parse(rawValue: rawProcessValue) {
            return environment
        }

        if let rawInfoValue = infoDictionary?[InfoDictionaryKey.environment] as? String,
           let environment = parse(rawValue: rawInfoValue) {
            return environment
        }

        #if DEBUG
        return .development
        #else
        return .production
        #endif
    }

    static func parse(rawValue: String) -> AppEnvironment? {
        switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "dev", "development":
            .development
        case "prod", "production":
            .production
        default:
            nil
        }
    }

    func convexCloudURL(
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> URL {
        resolveURL(
            processEnvironmentValue: processEnvironment[ProcessEnvironmentKey.convexCloudURL],
            infoDictionaryValue: infoDictionary?[InfoDictionaryKey.convexCloudURL] as? String,
            defaultURL: defaultConvexCloudURL
        )
    }

    func authBaseURL(
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> URL {
        resolveURL(
            processEnvironmentValue: processEnvironment[ProcessEnvironmentKey.authBaseURL],
            infoDictionaryValue: infoDictionary?[InfoDictionaryKey.authBaseURL] as? String,
            defaultURL: defaultAuthBaseURL
        )
    }

    var defaultsSuiteName: String {
        switch self {
        case .development:
            "com.resonance.resonant.dev"
        case .production:
            "com.resonance.resonant"
        }
    }

    var keychainServiceName: String {
        defaultsSuiteName
    }

    var sentryEnvironmentName: String {
        rawValue
    }

    private var defaultConvexCloudURL: URL {
        switch self {
        case .development:
            Self.developmentConvexCloudURL
        case .production:
            Self.productionConvexCloudURL
        }
    }

    private var defaultAuthBaseURL: URL {
        switch self {
        case .development:
            Self.developmentAuthBaseURL
        case .production:
            Self.productionAuthBaseURL
        }
    }

    private func resolveURL(
        processEnvironmentValue: String?,
        infoDictionaryValue: String?,
        defaultURL: URL
    ) -> URL {
        if let rawProcessValue = processEnvironmentValue,
           let parsed = Self.parseURL(rawProcessValue) {
            return parsed
        }

        if let rawInfoValue = infoDictionaryValue,
           let parsed = Self.parseURL(rawInfoValue) {
            return parsed
        }

        return defaultURL
    }

    private static func parseURL(_ rawValue: String) -> URL? {
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        return URL(string: normalized)
    }
}
