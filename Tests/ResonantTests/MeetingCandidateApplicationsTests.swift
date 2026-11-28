import Foundation
import XCTest
@testable import Resonant

/// Running applications are read from Launch Services once each, off the
/// main thread (APPLE-IOS-90).
final class MeetingCandidateApplicationsTests: XCTestCase {
    private final class FakeApplication: MeetingCandidateApplication, @unchecked Sendable {
        private let bundleID: String?
        private let name: String?
        private let lock = NSLock()
        private var _bundleIDReads = 0
        private var _nameReads = 0
        private var _readOnMainThread = false

        init(_ bundleID: String?, name: String? = nil) {
            self.bundleID = bundleID
            self.name = name
        }

        var bundleIdentifier: String? {
            lock.withLock {
                _bundleIDReads += 1
                if Thread.isMainThread { _readOnMainThread = true }
            }
            return bundleID
        }

        var localizedName: String? {
            lock.withLock {
                _nameReads += 1
                if Thread.isMainThread { _readOnMainThread = true }
            }
            return name
        }

        var bundleIDReads: Int { lock.withLock { _bundleIDReads } }
        var nameReads: Int { lock.withLock { _nameReads } }
        var readOnMainThread: Bool { lock.withLock { _readOnMainThread } }
    }

    private static let hosts: Set<String> = ["us.zoom.xos", "com.microsoft.teams2", "com.google.Chrome", "com.resonance.resonant"]

    private static func canHostMeeting(_ bundleID: String?) -> Bool {
        bundleID.map(hosts.contains) ?? false
    }

    @MainActor
    func testRunningReadsApplicationsOffTheMainThreadOnceEach() async {
        let apps = [
            FakeApplication("com.apple.finder", name: "Finder"),
            FakeApplication("us.zoom.xos", name: "zoom.us"),
            FakeApplication("com.google.Chrome", name: "Google Chrome"),
            FakeApplication("com.microsoft.teams2", name: "Microsoft Teams"),
            FakeApplication(nil, name: nil),
        ]
        let frontmost = FakeApplication("com.google.Chrome", name: "Google Chrome")

        let running = await MeetingCandidateApplications.running(
            applications: { apps },
            frontmost: { frontmost }
        )
        let ordered = MeetingCandidateApplications.ordered(
            running,
            ownBundleID: "com.resonance.resonant",
            preferredBundleID: "US.ZOOM.XOS",
            canHostMeeting: Self.canHostMeeting
        )
        _ = MeetingCandidateApplications.first(in: running, bundleID: "com.google.chrome")

        XCTAssertEqual(ordered.count, 3)
        for app in apps + [frontmost] {
            XCTAssertFalse(app.readOnMainThread, "Launch Services must not be read on the main thread")
            XCTAssertLessThanOrEqual(app.bundleIDReads, 1)
            XCTAssertLessThanOrEqual(app.nameReads, 1)
        }
        XCTAssertEqual(apps.map(\.bundleIDReads), [1, 1, 1, 1, 1])
    }

    func testOrderIsPreferredThenFrontmostThenName() {
        let zoom = FakeApplication("us.zoom.xos", name: "zoom.us")
        let chrome = FakeApplication("com.google.Chrome", name: "Google Chrome")
        let teams = FakeApplication("com.microsoft.teams2", name: "Microsoft Teams")
        let finder = FakeApplication("com.apple.finder", name: "Finder")
        let own = FakeApplication("com.resonance.resonant", name: "Resonant")
        let unnamed = FakeApplication(nil, name: nil)

        let running = MeetingCandidateApplications.RunningApplications(
            applications: MeetingCandidateApplications.snapshots(of: [zoom, finder, chrome, own, unnamed, teams]),
            frontmostBundleID: "com.google.Chrome"
        )

        let preferred = MeetingCandidateApplications.ordered(
            running,
            ownBundleID: "com.resonance.resonant",
            preferredBundleID: "COM.MICROSOFT.TEAMS2",
            canHostMeeting: Self.canHostMeeting
        )
        XCTAssertTrue(preferred.elementsEqual([teams, chrome, zoom], by: ===))

        let noPreference = MeetingCandidateApplications.ordered(
            running,
            ownBundleID: "com.resonance.resonant",
            preferredBundleID: nil,
            canHostMeeting: Self.canHostMeeting
        )
        XCTAssertTrue(noPreference.elementsEqual([chrome, teams, zoom], by: ===))
    }

    func testFirstMatchesBundleIDWithoutCase() {
        let zoom = FakeApplication("us.zoom.xos", name: "zoom.us")
        let chrome = FakeApplication("com.google.Chrome", name: "Google Chrome")
        let running = MeetingCandidateApplications.RunningApplications(
            applications: MeetingCandidateApplications.snapshots(of: [zoom, chrome]),
            frontmostBundleID: nil
        )

        XCTAssertTrue(MeetingCandidateApplications.first(in: running, bundleID: "COM.GOOGLE.CHROME") === chrome)
        XCTAssertNil(MeetingCandidateApplications.first(in: running, bundleID: "com.apple.finder"))
    }
}
