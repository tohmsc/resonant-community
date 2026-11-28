import XCTest
@testable import Resonant

@MainActor
final class DevHarnessSupervisorTests: XCTestCase {

    func testShouldAutoLaunchOnlyInUnflaggedDevelopmentAppSession() {
        XCTAssertTrue(
            DevHarnessSupervisor.shouldAutoLaunch(
                environment: .development,
                processEnvironment: [:],
                arguments: ["/Applications/Resonant Dev.app/Contents/MacOS/Resonant"]
            )
        )

        XCTAssertFalse(
            DevHarnessSupervisor.shouldAutoLaunch(
                environment: .production,
                processEnvironment: [:],
                arguments: ["/Applications/Resonant.app/Contents/MacOS/Resonant"]
            )
        )

        XCTAssertFalse(
            DevHarnessSupervisor.shouldAutoLaunch(
                environment: .development,
                processEnvironment: ["RESONANT_DISABLE_DEV_HARNESS": "1"],
                arguments: ["/Applications/Resonant Dev.app/Contents/MacOS/Resonant"]
            )
        )

        XCTAssertFalse(
            DevHarnessSupervisor.shouldAutoLaunch(
                environment: .development,
                processEnvironment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"],
                arguments: ["Resonant"]
            )
        )

        XCTAssertFalse(
            DevHarnessSupervisor.shouldAutoLaunch(
                environment: .development,
                processEnvironment: [:],
                arguments: ["Resonant", "--mcp"]
            )
        )

        XCTAssertFalse(
            DevHarnessSupervisor.shouldAutoLaunch(
                environment: .development,
                processEnvironment: [:],
                arguments: ["Resonant", "--test-harness", "list"]
            )
        )

        XCTAssertFalse(
            DevHarnessSupervisor.shouldAutoLaunch(
                environment: .development,
                processEnvironment: [:],
                arguments: ["Resonant", AmbientClipboardWorker.argument]
            )
        )

        // Probe text or downstream flags must not hijack GUI launch unless it is the subcommand
        XCTAssertTrue(
            DevHarnessSupervisor.shouldAutoLaunch(
                environment: .development,
                processEnvironment: [:],
                arguments: ["/Applications/Resonant Dev.app/Contents/MacOS/Resonant", "--other", "--mcp"]
            )
        )
    }

    func testResolveHarnessDirectoryPrecedence() {
        let envWinner = DevHarnessSupervisor.resolveHarnessDirectory(
            processEnvironment: ["RESONANT_HARNESS_DIR": "/env/harness"],
            infoDictionary: ["ResonantHarnessDirectory": "/plist/harness"],
            resourceURL: URL(fileURLWithPath: "/bundle/Resources"),
            fileExists: { path in path == "/env/harness/server.py" || path == "/plist/harness/server.py" }
        )
        XCTAssertEqual(envWinner?.path, "/env/harness")

        let plistWinner = DevHarnessSupervisor.resolveHarnessDirectory(
            processEnvironment: [:],
            infoDictionary: ["ResonantHarnessDirectory": "/plist/harness"],
            resourceURL: URL(fileURLWithPath: "/bundle/Resources"),
            fileExists: { path in path == "/plist/harness/server.py" }
        )
        XCTAssertEqual(plistWinner?.path, "/plist/harness")

        let repoFallback = DevHarnessSupervisor.resolveHarnessDirectory(
            processEnvironment: [:],
            infoDictionary: nil,
            resourceURL: nil,
            compileTimeSourceFile: "/repo/Sources/Resonant/Harness/DevHarnessSupervisor.swift",
            fileExists: { path in path == "/repo/harness/server.py" }
        )
        XCTAssertEqual(repoFallback?.path, "/repo/harness")
    }

    func testHarnessPortParsingAndDefault() {
        XCTAssertEqual(DevHarnessSupervisor.harnessPort(processEnvironment: [:]), 8788)
        XCTAssertEqual(DevHarnessSupervisor.harnessPort(processEnvironment: ["HARNESS_PORT": "9100"]), 9100)
        XCTAssertEqual(
            DevHarnessSupervisor.harnessPort(processEnvironment: ["RESONANT_HARNESS_PORT": "18788", "HARNESS_PORT": "9100"]),
            18788
        )
        XCTAssertEqual(DevHarnessSupervisor.harnessPort(processEnvironment: ["RESONANT_HARNESS_PORT": "invalid"]), 8788)
        XCTAssertEqual(DevHarnessSupervisor.harnessPort(processEnvironment: ["RESONANT_HARNESS_PORT": "80"]), 8788)
    }
}
