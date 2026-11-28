import AppKit
import XCTest
@testable import Resonant

/// The detector's lifecycle check looks up the tracked application through
/// the off-main snapshot (APPLE-IOS-90), and a lookup that was still running
/// when tracking stopped or restarted must not end the new tracking.
@MainActor
final class MeetingContextDetectorLifecycleLookupTests: XCTestCase {
    private final class FakeRunningApplication: NSRunningApplication, @unchecked Sendable {
        private let fakeBundleID: String?
        private let lock = NSLock()
        private var _reads = 0
        private var _readOnMainThread = false

        init(bundleID: String?) {
            fakeBundleID = bundleID
            super.init()
        }

        override var bundleIdentifier: String? {
            lock.withLock {
                _reads += 1
                if Thread.isMainThread { _readOnMainThread = true }
            }
            return fakeBundleID
        }

        override var localizedName: String? { fakeBundleID }

        var reads: Int { lock.withLock { _reads } }
        var readOnMainThread: Bool { lock.withLock { _readOnMainThread } }
    }

    private final class NoCalendarHints: MeetingCalendarHintSource {
        var authorizationStatus: MeetingCalendarAuthorizationStatus { .notDetermined }
        func requestAuthorizationIfNeeded(userInitiated: Bool) async -> Bool { false }
        func activeMeetingHints(now: Date) async -> [MeetingCalendarHint] { [] }
        func calendarEvents(from startDate: Date, to endDate: Date) async -> [MeetingCalendarEvent] { [] }
    }

    /// Lets a test hold the background lookup open, as slow Launch Services does.
    private final class Gate: @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
    }

    private struct Left: Equatable {
        let meeting: MeetingContextDetector.DetectedMeeting
        let signal: MeetingContextDetector.LifecycleSignal
    }

    private func meeting(title: String) -> MeetingContextDetector.DetectedMeeting {
        MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.example.fakemeet", name: "Fake Meet"),
            windowTitle: title,
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )
    }

    private func makeDetector(
        applications: [FakeRunningApplication],
        frontmost: FakeRunningApplication? = nil,
        gate: Gate? = nil
    ) -> MeetingContextDetector {
        MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: .shared,
            calendarHintSource: NoCalendarHints(),
            runningApplications: {
                await MeetingCandidateApplications.running(
                    applications: {
                        if let gate {
                            gate.entered.signal()
                            gate.release.wait()
                        }
                        return applications as [NSRunningApplication]
                    },
                    frontmost: { frontmost }
                )
            }
        )
    }

    func testLifecycleCheckReadsApplicationsOffTheMainThread() async {
        let applications = [
            FakeRunningApplication(bundleID: "com.example.one"),
            FakeRunningApplication(bundleID: "com.example.two"),
            FakeRunningApplication(bundleID: nil),
        ]
        let detector = makeDetector(applications: applications)
        var left: [Left] = []
        detector.onMeetingLeft = { left.append(Left(meeting: $0, signal: $1)) }
        let tracked = meeting(title: "First")
        detector.beginLifecycleTracking(for: tracked)

        await detector.refreshLifecycleTracking()

        XCTAssertEqual(left, [Left(meeting: tracked, signal: .strongEndSignal)], "the tracked app is not running")
        XCTAssertEqual(applications.map(\.reads), [1, 1, 1], "the detector must use the snapshot, once per app")
        XCTAssertFalse(applications.contains(where: \.readOnMainThread))
    }

    func testLookupFinishingAfterTrackingRestartedDoesNotEndTheNewTracking() async {
        let gate = Gate()
        let detector = makeDetector(applications: [], gate: gate)
        var left: [Left] = []
        detector.onMeetingLeft = { left.append(Left(meeting: $0, signal: $1)) }
        detector.beginLifecycleTracking(for: meeting(title: "First"))

        let evaluation = Task { await detector.refreshLifecycleTracking() }
        await waitOffMain(for: gate.entered)

        // The first recording stops and a second one starts in the same app
        // while the lookup for the first is still blocked.
        detector.stopLifecycleTracking()
        detector.beginLifecycleTracking(for: meeting(title: "Second"))
        gate.release.signal()
        await evaluation.value

        XCTAssertEqual(left, [], "a lookup from before the restart must not end the new tracking")
        detector.stopLifecycleTracking()
    }

    func testLookupFinishingAfterTrackingStoppedReportsNothing() async {
        let gate = Gate()
        let detector = makeDetector(applications: [], gate: gate)
        var left: [Left] = []
        detector.onMeetingLeft = { left.append(Left(meeting: $0, signal: $1)) }
        detector.beginLifecycleTracking(for: meeting(title: "First"))

        let evaluation = Task { await detector.refreshLifecycleTracking() }
        await waitOffMain(for: gate.entered)
        detector.stopLifecycleTracking()
        gate.release.signal()
        await evaluation.value

        XCTAssertEqual(left, [])
    }

    /// Whether the tracked app is frontmost comes from the off-main snapshot,
    /// not from `NSWorkspace.frontmostApplication` on the main thread. With
    /// no readable meeting context, a frontmost tracked app is a weak end
    /// signal and two in a row end the meeting.
    func testFrontmostTrackedAppComesFromTheSnapshot() async {
        let app = FakeRunningApplication(bundleID: "com.example.fakemeet")
        let detector = makeDetector(applications: [app], frontmost: app)
        var left: [Left] = []
        detector.onMeetingLeft = { left.append(Left(meeting: $0, signal: $1)) }
        let tracked = meeting(title: "First")
        detector.beginLifecycleTracking(for: tracked)

        await detector.refreshLifecycleTracking()
        await detector.refreshLifecycleTracking()

        XCTAssertEqual(left, [Left(meeting: tracked, signal: .weakEndSignal)])
        detector.stopLifecycleTracking()
    }

    func testTrackedAppInTheBackgroundStaysAmbiguous() async {
        let app = FakeRunningApplication(bundleID: "com.example.fakemeet")
        let other = FakeRunningApplication(bundleID: "com.example.other")
        let detector = makeDetector(applications: [app, other], frontmost: other)
        var left: [Left] = []
        detector.onMeetingLeft = { left.append(Left(meeting: $0, signal: $1)) }
        detector.beginLifecycleTracking(for: meeting(title: "First"))

        await detector.refreshLifecycleTracking()
        await detector.refreshLifecycleTracking()
        await detector.refreshLifecycleTracking()

        XCTAssertEqual(left, [])
        detector.stopLifecycleTracking()
    }

    private func waitOffMain(for semaphore: DispatchSemaphore) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                semaphore.wait()
                continuation.resume()
            }
        }
    }
}
