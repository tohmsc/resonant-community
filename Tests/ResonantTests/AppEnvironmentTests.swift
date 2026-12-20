import XCTest
@testable import Resonant

final class AppEnvironmentTests: XCTestCase {

    func testLocalDebugStoreOverrideRequiresDevelopmentAndAbsoluteFilePath() {
        let key = "RESONANT_DEVELOPMENT_STORE_PATH"
        XCTAssertEqual(AppRuntime.developmentStoreOverride(
            environment: .development, processEnvironment: [key: "/tmp/Resonant-local.store"]
        )?.path, "/tmp/Resonant-local.store")
        XCTAssertNil(AppRuntime.developmentStoreOverride(
            environment: .production, processEnvironment: [key: "/tmp/Resonant-local.store"]
        ))
        for path in ["", "relative.store", "/tmp/"] {
            XCTAssertNil(AppRuntime.developmentStoreOverride(
                environment: .development, processEnvironment: [key: path]
            ))
        }
    }

    func testResolvePrefersProcessEnvironmentOverride() {
        let environment = AppEnvironment.resolve(
            processEnvironment: [AppEnvironment.ProcessEnvironmentKey.environment: "dev"],
            infoDictionary: [AppEnvironment.InfoDictionaryKey.environment: "production"]
        )

        XCTAssertEqual(environment, .development)
    }

    func testResolveFallsBackToInfoDictionaryValue() {
        let environment = AppEnvironment.resolve(
            processEnvironment: [:],
            infoDictionary: [AppEnvironment.InfoDictionaryKey.environment: "production"]
        )

        XCTAssertEqual(environment, .production)
    }

    func testDevelopmentEnvironmentUsesDevNamespacesAndURLs() {
        let environment = AppEnvironment.development

        XCTAssertEqual(environment.defaultsSuiteName, "com.resonance.resonant.dev")
        XCTAssertEqual(environment.keychainServiceName, "com.resonance.resonant.dev")
        XCTAssertEqual(
            environment.convexCloudURL(processEnvironment: [:], infoDictionary: nil),
            AppEnvironment.developmentConvexCloudURL
        )
        XCTAssertEqual(
            environment.authBaseURL(processEnvironment: [:], infoDictionary: nil),
            AppEnvironment.developmentAuthBaseURL
        )
    }

    func testProductionEnvironmentUsesProdNamespacesAndURLs() {
        let environment = AppEnvironment.production

        XCTAssertEqual(environment.defaultsSuiteName, "com.resonance.resonant")
        XCTAssertEqual(environment.keychainServiceName, "com.resonance.resonant")
        XCTAssertEqual(
            environment.convexCloudURL(processEnvironment: [:], infoDictionary: nil),
            AppEnvironment.productionConvexCloudURL
        )
        XCTAssertEqual(
            environment.authBaseURL(processEnvironment: [:], infoDictionary: nil),
            AppEnvironment.productionAuthBaseURL
        )
    }

    func testURLOverridesWinOverBundleMetadata() {
        let environment = AppEnvironment.production

        let convexCloudURL = environment.convexCloudURL(
            processEnvironment: [AppEnvironment.ProcessEnvironmentKey.convexCloudURL: "https://example.convex.cloud"],
            infoDictionary: [AppEnvironment.InfoDictionaryKey.convexCloudURL: "https://ignored.convex.cloud"]
        )
        let authBaseURL = environment.authBaseURL(
            processEnvironment: [AppEnvironment.ProcessEnvironmentKey.authBaseURL: "https://auth.example.com"],
            infoDictionary: [AppEnvironment.InfoDictionaryKey.authBaseURL: "https://ignored.example.com"]
        )

        XCTAssertEqual(convexCloudURL.absoluteString, "https://example.convex.cloud")
        XCTAssertEqual(authBaseURL.absoluteString, "https://auth.example.com")
    }

    func testCommunityDistributionIsolatesDefaultsAndKeychainNamespaces() {
        let byDistribution: [String: Any] = ["ResonantDistribution": "community"]
        let byBundleID: [String: Any] = ["CFBundleIdentifier": "org.resonant.community"]
        let official: [String: Any] = ["CFBundleIdentifier": "com.resonance.resonant"]

        XCTAssertTrue(AppEnvironment.isCommunityDistribution(infoDictionary: byDistribution))
        XCTAssertTrue(AppEnvironment.isCommunityDistribution(infoDictionary: byBundleID))
        XCTAssertFalse(AppEnvironment.isCommunityDistribution(infoDictionary: official))

        XCTAssertEqual(AppEnvironment.production.defaultsSuiteName(infoDictionary: byDistribution), "org.resonant.community")
        XCTAssertEqual(AppEnvironment.production.keychainServiceName(infoDictionary: byDistribution), "org.resonant.community")
        XCTAssertEqual(AppEnvironment.development.defaultsSuiteName(infoDictionary: byBundleID), "org.resonant.community.dev")
        XCTAssertEqual(AppEnvironment.development.keychainServiceName(infoDictionary: byBundleID), "org.resonant.community.dev")
    }

    func testCommunityDistributionIsolatesStorageLocalAPIAndHostedDefaults() {
        let communityInfo: [String: Any] = [
            "ResonantDistribution": "community",
            "CFBundleIdentifier": "org.resonant.community",
        ]
        let officialInfo: [String: Any] = [
            "CFBundleIdentifier": "com.resonance.resonant",
        ]

        // Application Support & SwiftData store isolation
        XCTAssertEqual(AppSupportPaths.directoryName(infoDictionary: communityInfo), "Resonant Community")
        XCTAssertEqual(AppSupportPaths.directoryName(infoDictionary: officialInfo), "Resonant")
        XCTAssertEqual(
            DataStore.resolvedStoreURL(override: nil, infoDictionary: communityInfo)
                .deletingLastPathComponent().lastPathComponent,
            "Resonant Community"
        )
        XCTAssertEqual(
            DataStore.resolvedStoreURL(override: nil, infoDictionary: officialInfo)
                .deletingLastPathComponent().lastPathComponent,
            "Resonant"
        )

        // Local API port/token isolation
        let home = URL(fileURLWithPath: "/tmp/resonant-home-fixture", isDirectory: true)
        XCTAssertEqual(
            LocalAPIServer.defaultPortFileURL(homeDirectory: home, infoDictionary: communityInfo).path,
            "/tmp/resonant-home-fixture/.resonant-community/api.port"
        )
        XCTAssertEqual(
            LocalAPIServer.defaultTokenFileURL(homeDirectory: home, infoDictionary: communityInfo).path,
            "/tmp/resonant-home-fixture/.resonant-community/api.token"
        )
        XCTAssertEqual(
            LocalAPIServer.defaultTokenFileURL(homeDirectory: home, infoDictionary: officialInfo).path,
            "/tmp/resonant-home-fixture/.resonant/api.token"
        )

        // Unconfigured Community auth & self-host endpoint fail closed (never fall back to onresonant.com)
        XCTAssertNil(
            AppEnvironment.production.configuredAuthBaseURL(
                processEnvironment: [:],
                infoDictionary: communityInfo
            )
        )
        XCTAssertEqual(
            AppEnvironment.production.authBaseURL(
                processEnvironment: [:],
                infoDictionary: communityInfo
            ),
            AppEnvironment.unconfiguredAuthBaseURL
        )
        XCTAssertEqual(
            AppEnvironment.production.configuredAuthBaseURL(
                processEnvironment: [AppEnvironment.ProcessEnvironmentKey.authBaseURL: "https://auth.example.com"],
                infoDictionary: communityInfo
            )?.absoluteString,
            "https://auth.example.com"
        )
        XCTAssertEqual(
            SelfHostEndpointConfig.defaultServerURL(infoDictionary: communityInfo),
            SelfHostEndpointConfig.unconfiguredCommunityServerURL
        )
        XCTAssertFalse(
            SelfHostEndpointConfig.canSendCloudCredential(
                to: SelfHostEndpointConfig.defaultServerURL,
                approvedCustomOrigin: nil,
                infoDictionary: communityInfo
            )
        )
        XCTAssertTrue(
            SelfHostEndpointConfig.canSendCloudCredential(
                to: "https://selfhost.example.com",
                approvedCustomOrigin: "https://selfhost.example.com",
                infoDictionary: communityInfo
            )
        )
        XCTAssertNil(
            SetupDeepLinkParser.parse(
                URL(string: "resonant-community://setup?token=rst_test")!,
                infoDictionary: communityInfo
            )
        )
        XCTAssertEqual(
            SetupDeepLinkParser.parse(
                URL(string: "resonant-community://setup?token=rst_test&server=https%3A%2F%2Fselfhost.example.com")!,
                infoDictionary: communityInfo
            )?.serverURL,
            "https://selfhost.example.com"
        )
    }
}
