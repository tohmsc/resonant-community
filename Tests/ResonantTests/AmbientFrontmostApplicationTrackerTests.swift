import AppKit
import XCTest
@testable import Resonant

@MainActor
final class AmbientFrontmostApplicationTrackerTests: XCTestCase {
    func testBeginSeedsTheCurrentAppOffTheMainThread() async throws {
        let frontmost = try runningApplications().first
        let ranOnMainThread = FrontmostTestValue<Bool?>(nil)
        let tracker = AmbientFrontmostApplicationTracker(currentApplication: {
            ranOnMainThread.set(Thread.isMainThread)
            return frontmost
        })

        let seed = tracker.begin()
        XCTAssertNil(tracker.application)
        await seed.value

        XCTAssertTrue(tracker.application === frontmost)
        XCTAssertEqual(ranOnMainThread.value, false)
    }

    func testPollsReadTheTrackedAppWithoutAskingNSWorkspaceAgain() async throws {
        let (frontmost, activated) = try runningApplications()
        let providerCalls = FrontmostTestValue(0)
        let tracker = AmbientFrontmostApplicationTracker(currentApplication: {
            _ = providerCalls.increment()
            return frontmost
        })
        await tracker.begin().value

        for _ in 0..<5 {
            XCTAssertTrue(tracker.application === frontmost)
        }
        tracker.activated(activated)

        XCTAssertTrue(tracker.application === activated)
        XCTAssertEqual(providerCalls.value, 1)
    }

    func testActivationReportedBeforeTheSeedReturnsWins() async throws {
        let (stale, activated) = try runningApplications()
        let release = DispatchSemaphore(value: 0)
        let tracker = AmbientFrontmostApplicationTracker(currentApplication: {
            release.wait()
            return stale
        })

        let seed = tracker.begin()
        tracker.activated(activated)
        release.signal()
        await seed.value

        XCTAssertTrue(tracker.application === activated)
    }

    func testRestartIgnoresTheSeedOfTheEarlierObservation() async throws {
        let stale = try runningApplications().first
        let firstEntered = expectation(description: "first seed is reading")
        let releaseFirst = DispatchSemaphore(value: 0)
        let providerCalls = FrontmostTestValue(0)
        let tracker = AmbientFrontmostApplicationTracker(currentApplication: {
            guard providerCalls.increment() == 1 else { return nil }
            firstEntered.fulfill()
            releaseFirst.wait()
            return stale
        })

        let firstSeed = tracker.begin()
        await fulfillment(of: [firstEntered], timeout: 5)
        await tracker.begin().value
        XCTAssertNil(tracker.application)

        releaseFirst.signal()
        await firstSeed.value

        XCTAssertNil(tracker.application)
    }

    /// Two distinct app instances; the tracker only stores and compares them.
    private func runningApplications() throws -> (first: NSRunningApplication, second: NSRunningApplication) {
        let apps = NSWorkspace.shared.runningApplications
        guard apps.count >= 2 else {
            throw XCTSkip("Needs two running applications")
        }
        return (apps[0], apps[1])
    }
}

private final class FrontmostTestValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        storage = value
    }

    var value: Value {
        lock.withLock { storage }
    }

    func set(_ value: Value) {
        lock.withLock { storage = value }
    }
}

private extension FrontmostTestValue where Value == Int {
    func increment() -> Int {
        lock.withLock {
            storage += 1
            return storage
        }
    }
}
