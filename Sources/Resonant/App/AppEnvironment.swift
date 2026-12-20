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
    static let unconfiguredAuthBaseURL = URL(string: "https://localhost.invalid")!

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

    func configuredAuthBaseURL(
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> URL? {
        if let rawProcessValue = processEnvironment[ProcessEnvironmentKey.authBaseURL],
           let parsed = Self.parseURL(rawProcessValue) {
            return parsed
        }
        if let rawInfoValue = infoDictionary?[InfoDictionaryKey.authBaseURL] as? String,
           let parsed = Self.parseURL(rawInfoValue) {
            return parsed
        }
        if Self.isCommunityDistribution(infoDictionary: infoDictionary) {
            return nil
        }
        return defaultAuthBaseURL
    }

    func authBaseURL(
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> URL {
        configuredAuthBaseURL(
            processEnvironment: processEnvironment,
            infoDictionary: infoDictionary
        ) ?? Self.unconfiguredAuthBaseURL
    }

    static func isCommunityDistribution(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> Bool {
        if let distribution = (infoDictionary?["ResonantDistribution"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           distribution == "community" {
            return true
        }
        if let bundleID = (infoDictionary?["CFBundleIdentifier"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           bundleID == "org.resonant.community" {
            return true
        }
        return false
    }

    var defaultsSuiteName: String {
        defaultsSuiteName(infoDictionary: Bundle.main.infoDictionary)
    }

    func defaultsSuiteName(infoDictionary: [String: Any]?) -> String {
        let baseSuite = Self.isCommunityDistribution(infoDictionary: infoDictionary)
            ? "org.resonant.community"
            : "com.resonance.resonant"
        switch self {
        case .development:
            return "\(baseSuite).dev"
        case .production:
            return baseSuite
        }
    }

    var keychainServiceName: String {
        keychainServiceName(infoDictionary: Bundle.main.infoDictionary)
    }

    func keychainServiceName(infoDictionary: [String: Any]?) -> String {
        defaultsSuiteName(infoDictionary: infoDictionary)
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
