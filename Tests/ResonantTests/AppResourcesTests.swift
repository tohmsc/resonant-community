import XCTest
@testable import Resonant

final class AppResourcesTests: XCTestCase {

    func testResolvedBundleURLPrefersPackagedAppResourcesDirectory() throws {
        let fixture = try BundleFixture()
        defer { fixture.remove() }

        let resolvedURL = AppResources.resolvedBundleURL(
            named: AppResources.appBundleName,
            mainBundleResourceURL: fixture.resourcesURL,
            mainBundleURL: fixture.appURL,
            executableURL: fixture.executableURL
        )

        XCTAssertEqual(resolvedURL?.standardizedFileURL, fixture.bundleURL.standardizedFileURL)
    }

    func testResolvedBundleURLFallsBackToExecutableSiblingForLocalRuns() throws {
        let fixture = try BundleFixture(packagedApp: false)
        defer { fixture.remove() }

        let resolvedURL = AppResources.resolvedBundleURL(
            named: AppResources.appBundleName,
            mainBundleResourceURL: nil,
            mainBundleURL: fixture.workspaceURL,
            executableURL: fixture.executableURL
        )

        XCTAssertEqual(resolvedURL?.standardizedFileURL, fixture.bundleURL.standardizedFileURL)
    }

    func testResourceURLFindsWebUIIndexInShallowSwiftPMBundle() throws {
        let fixture = try BundleFixture()
        defer { fixture.remove() }

        let indexURL = try fixture.writeWebUIIndex(in: fixture.bundleURL, deepBundleLayout: false)

        let resourceURL = AppResources.resourceURL(
            forResource: "index",
            withExtension: "html",
            subdirectory: "WebUIBundle",
            inBundleNamed: AppResources.appBundleName,
            mainBundleResourceURL: fixture.resourcesURL,
            mainBundleURL: fixture.appURL,
            executableURL: fixture.executableURL
        )
        let webMainURL = WebMainWindow.bundledIndexURL(
            mainBundleResourceURL: fixture.resourcesURL,
            mainBundleURL: fixture.appURL,
            executableURL: fixture.executableURL
        )

        XCTAssertEqual(
            resourceURL?.standardizedFileURL.resolvingSymlinksInPath(),
            indexURL.standardizedFileURL.resolvingSymlinksInPath()
        )
        XCTAssertEqual(
            webMainURL?.standardizedFileURL.resolvingSymlinksInPath(),
            indexURL.standardizedFileURL.resolvingSymlinksInPath()
        )
    }

    func testResourceURLFindsWebUIIndexInDeepXcodeBundle() throws {
        let fixture = try BundleFixture()
        defer { fixture.remove() }

        let indexURL = try fixture.writeWebUIIndex(in: fixture.bundleURL, deepBundleLayout: true)

        let resourceURL = AppResources.resourceURL(
            forResource: "index",
            withExtension: "html",
            subdirectory: "WebUIBundle",
            inBundleNamed: AppResources.appBundleName,
            mainBundleResourceURL: fixture.resourcesURL,
            mainBundleURL: fixture.appURL,
            executableURL: fixture.executableURL
        )

        XCTAssertEqual(
            resourceURL?.standardizedFileURL.resolvingSymlinksInPath(),
            indexURL.standardizedFileURL.resolvingSymlinksInPath()
        )
    }

    func testResourceURLSkipsEmptyBundleAndFallsBackToExecutableSibling() throws {
        let fixture = try BundleFixture()
        defer { fixture.remove() }

        // fixture.bundleURL in Contents/Resources exists, but contains no WebUIBundle/index.html.
        let siblingBundleURL = fixture.executableURL
            .deletingLastPathComponent()
            .appendingPathComponent(AppResources.appBundleName, isDirectory: true)
        try FileManager.default.createDirectory(at: siblingBundleURL, withIntermediateDirectories: true)
        let indexURL = try fixture.writeWebUIIndex(in: siblingBundleURL, deepBundleLayout: false)

        let resourceURL = AppResources.resourceURL(
            forResource: "index",
            withExtension: "html",
            subdirectory: "WebUIBundle",
            inBundleNamed: AppResources.appBundleName,
            mainBundleResourceURL: fixture.resourcesURL,
            mainBundleURL: fixture.appURL,
            executableURL: fixture.executableURL
        )

        XCTAssertEqual(
            resourceURL?.standardizedFileURL.resolvingSymlinksInPath(),
            indexURL.standardizedFileURL.resolvingSymlinksInPath()
        )
    }

    func testResourceURLResolvesSymlinkedExecutableSibling() throws {
        let fixture = try BundleFixture(packagedApp: false)
        defer { fixture.remove() }

        let indexURL = try fixture.writeWebUIIndex(in: fixture.bundleURL, deepBundleLayout: false)
        let symlinkDir = fixture.workspaceURL.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkDir, withIntermediateDirectories: true)
        let symlinkExecutableURL = symlinkDir.appendingPathComponent("Resonant")
        try FileManager.default.createSymbolicLink(at: symlinkExecutableURL, withDestinationURL: fixture.executableURL)

        let resourceURL = AppResources.resourceURL(
            forResource: "index",
            withExtension: "html",
            subdirectory: "WebUIBundle",
            inBundleNamed: AppResources.appBundleName,
            mainBundleResourceURL: nil,
            mainBundleURL: symlinkDir,
            executableURL: symlinkExecutableURL
        )

        XCTAssertEqual(
            resourceURL?.standardizedFileURL.resolvingSymlinksInPath(),
            indexURL.standardizedFileURL.resolvingSymlinksInPath()
        )
    }

    func testResourceURLReturnsNilWhenWebUIIndexIsMissing() throws {
        let fixture = try BundleFixture()
        defer { fixture.remove() }

        let emptyWebUIDir = fixture.bundleURL.appendingPathComponent("WebUIBundle", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyWebUIDir, withIntermediateDirectories: true)

        let resourceURL = AppResources.resourceURL(
            forResource: "index",
            withExtension: "html",
            subdirectory: "WebUIBundle",
            inBundleNamed: AppResources.appBundleName,
            mainBundleResourceURL: fixture.resourcesURL,
            mainBundleURL: fixture.appURL,
            executableURL: fixture.executableURL
        )

        XCTAssertNil(resourceURL)
    }

    func testResourceURLSkipsZeroByteIndexAndFallsBackToValidCandidate() throws {
        let fixture = try BundleFixture()
        defer { fixture.remove() }

        let emptyWebUIDir = fixture.bundleURL.appendingPathComponent("WebUIBundle", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyWebUIDir, withIntermediateDirectories: true)
        let zeroByteIndexURL = emptyWebUIDir.appendingPathComponent("index.html")
        try Data().write(to: zeroByteIndexURL)

        XCTAssertNil(
            AppResources.resourceURL(
                forResource: "index",
                withExtension: "html",
                subdirectory: "WebUIBundle",
                inBundleNamed: AppResources.appBundleName,
                mainBundleResourceURL: fixture.resourcesURL,
                mainBundleURL: fixture.appURL,
                executableURL: fixture.executableURL
            )
        )

        let siblingBundleURL = fixture.executableURL
            .deletingLastPathComponent()
            .appendingPathComponent(AppResources.appBundleName, isDirectory: true)
        try FileManager.default.createDirectory(at: siblingBundleURL, withIntermediateDirectories: true)
        let validIndexURL = try fixture.writeWebUIIndex(in: siblingBundleURL, deepBundleLayout: false)

        let resolvedURL = AppResources.resourceURL(
            forResource: "index",
            withExtension: "html",
            subdirectory: "WebUIBundle",
            inBundleNamed: AppResources.appBundleName,
            mainBundleResourceURL: fixture.resourcesURL,
            mainBundleURL: fixture.appURL,
            executableURL: fixture.executableURL
        )

        XCTAssertEqual(
            resolvedURL?.standardizedFileURL.resolvingSymlinksInPath(),
            validIndexURL.standardizedFileURL.resolvingSymlinksInPath()
        )
    }

    func testCandidateBundleURLsPreservesPriorityAndDeduplicates() throws {
        let root = URL(fileURLWithPath: "/nonexistent/ResonantFixture", isDirectory: true)
        let appURL = root.appendingPathComponent("Resonant.app", isDirectory: true)
        let resourcesURL = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        let executableURL = appURL.appendingPathComponent("Contents/MacOS/Resonant")

        let directCandidates = AppResources.candidateBundleURLs(
            named: AppResources.appBundleName,
            mainBundleResourceURL: resourcesURL,
            mainBundleURL: appURL,
            executableURL: executableURL
        )
        XCTAssertEqual(
            directCandidates.map(\.standardizedFileURL.path),
            [
                resourcesURL.appendingPathComponent(AppResources.appBundleName).standardizedFileURL.path,
                executableURL.deletingLastPathComponent().appendingPathComponent(AppResources.appBundleName).standardizedFileURL.path,
                appURL.appendingPathComponent(AppResources.appBundleName).standardizedFileURL.path,
            ]
        )

        let fixture = try BundleFixture(packagedApp: false)
        defer { fixture.remove() }
        let resolvedWorkspace = fixture.workspaceURL.resolvingSymlinksInPath()
        let realExecutableDir = resolvedWorkspace.appendingPathComponent("real", isDirectory: true)
        let symlinkExecutableDir = resolvedWorkspace.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: realExecutableDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: symlinkExecutableDir, withIntermediateDirectories: true)
        let realExecutableURL = realExecutableDir.appendingPathComponent("Resonant")
        XCTAssertTrue(FileManager.default.createFile(atPath: realExecutableURL.path, contents: Data(), attributes: nil))
        let symlinkExecutableURL = symlinkExecutableDir.appendingPathComponent("Resonant")
        try FileManager.default.createSymbolicLink(at: symlinkExecutableURL, withDestinationURL: realExecutableURL)

        let symlinkCandidates = AppResources.candidateBundleURLs(
            named: AppResources.appBundleName,
            mainBundleResourceURL: nil,
            mainBundleURL: symlinkExecutableDir,
            executableURL: symlinkExecutableURL
        )
        XCTAssertEqual(
            symlinkCandidates.map(\.standardizedFileURL.path),
            [
                symlinkExecutableDir.appendingPathComponent("Contents/Resources/\(AppResources.appBundleName)").standardizedFileURL.path,
                symlinkExecutableDir.appendingPathComponent(AppResources.appBundleName).standardizedFileURL.path,
                realExecutableDir.appendingPathComponent(AppResources.appBundleName).standardizedFileURL.path,
            ]
        )
    }

    func testResourceURLResolvesSiblingBundleFromContainingTestBundle() throws {
        let fixture = try BundleFixture(packagedApp: false)
        defer { fixture.remove() }

        let soundsDir = fixture.bundleURL.appendingPathComponent("Sounds", isDirectory: true)
        try FileManager.default.createDirectory(at: soundsDir, withIntermediateDirectories: true)
        let cueURL = soundsDir.appendingPathComponent("cue_start.wav")
        try Data([0x52, 0x49, 0x46, 0x46]).write(to: cueURL)

        let testBundleURL = fixture.workspaceURL.appendingPathComponent("ResonantPackageTests.xctest", isDirectory: true)
        let unrelatedDir = fixture.workspaceURL.appendingPathComponent("xcode-runner", isDirectory: true)
        try FileManager.default.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)
        let unrelatedMainURL = unrelatedDir.appendingPathComponent("xctest", isDirectory: false)

        // Without the containing .xctest bundle, the unrelated xctest runner path does not find the sibling bundle.
        XCTAssertNil(
            AppResources.resourceURL(
                forResource: "cue_start",
                withExtension: "wav",
                subdirectory: "Sounds",
                inBundleNamed: AppResources.appBundleName,
                mainBundleResourceURL: nil,
                mainBundleURL: unrelatedMainURL,
                executableURL: unrelatedMainURL,
                containingBundleURL: nil
            )
        )

        // A non-.xctest containing bundle (such as a packaged .app) must not fall back to sibling bundles outside the app.
        let packagedAppURL = fixture.workspaceURL.appendingPathComponent("Other.app", isDirectory: true)
        XCTAssertNil(
            AppResources.resourceURL(
                forResource: "cue_start",
                withExtension: "wav",
                subdirectory: "Sounds",
                inBundleNamed: AppResources.appBundleName,
                mainBundleResourceURL: nil,
                mainBundleURL: unrelatedMainURL,
                executableURL: unrelatedMainURL,
                containingBundleURL: packagedAppURL
            )
        )

        let resolved = AppResources.resourceURL(
            forResource: "cue_start",
            withExtension: "wav",
            subdirectory: "Sounds",
            inBundleNamed: AppResources.appBundleName,
            mainBundleResourceURL: nil,
            mainBundleURL: unrelatedMainURL,
            executableURL: unrelatedMainURL,
            containingBundleURL: testBundleURL
        )

        XCTAssertEqual(
            resolved?.standardizedFileURL.resolvingSymlinksInPath(),
            cueURL.standardizedFileURL.resolvingSymlinksInPath()
        )
    }
}

private struct BundleFixture {
    let workspaceURL: URL
    let appURL: URL
    let resourcesURL: URL
    let executableURL: URL
    let bundleURL: URL

    init(packagedApp: Bool = true) throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)

        workspaceURL = rootURL
        appURL = rootURL.appendingPathComponent("Resonant.app", isDirectory: true)
        resourcesURL = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        executableURL = packagedApp
            ? appURL.appendingPathComponent("Contents/MacOS/Resonant")
            : rootURL.appendingPathComponent("Resonant")
        bundleURL = packagedApp
            ? resourcesURL.appendingPathComponent(AppResources.appBundleName, isDirectory: true)
            : rootURL.appendingPathComponent(AppResources.appBundleName, isDirectory: true)

        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: executableURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        _ = FileManager.default.createFile(
            atPath: executableURL.path,
            contents: Data(),
            attributes: nil
        )
    }

    func writeWebUIIndex(in bundleURL: URL, deepBundleLayout: Bool) throws -> URL {
        let resourceRoot: URL
        if deepBundleLayout {
            let contentsDir = bundleURL.appendingPathComponent("Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "CFBundleIdentifier": "com.resonance.resonant.resources",
                "CFBundlePackageType": "BNDL",
                "CFBundleName": "Resonant",
            ]
            let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try plistData.write(to: contentsDir.appendingPathComponent("Info.plist"))
            resourceRoot = contentsDir.appendingPathComponent("Resources", isDirectory: true)
        } else {
            resourceRoot = bundleURL
        }

        let webUIDir = resourceRoot.appendingPathComponent("WebUIBundle", isDirectory: true)
        try FileManager.default.createDirectory(at: webUIDir, withIntermediateDirectories: true)
        let indexURL = webUIDir.appendingPathComponent("index.html")
        try Data("<!doctype html><html><body>ok</body></html>".utf8).write(to: indexURL)
        return indexURL
    }

    func remove() {
        try? FileManager.default.removeItem(at: workspaceURL)
    }
}
