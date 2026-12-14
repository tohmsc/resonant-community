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
}
