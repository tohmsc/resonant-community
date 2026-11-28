import AppKit
import XCTest
@testable import Resonant

/// APPLE-IOS-6Z/5W/CZ: the notch resolves its target screen once per change
/// instead of on every hover tick.
@MainActor
final class NotchScreenCacheTests: XCTestCase {
    private let screensChanged = Notification.Name("NotchScreenCacheTests.screensChanged")
    private let spaceChanged = Notification.Name("NotchScreenCacheTests.spaceChanged")

    private final class Resolver {
        private(set) var keys: [Int?] = []

        func resolve(_ key: Int?) -> Int {
            keys.append(key)
            return keys.count
        }
    }

    private func makeCache(
        _ resolver: Resolver,
        screens: NotificationCenter,
        workspace: NotificationCenter
    ) -> NotchScreenCache<Int?, Int> {
        let cache = NotchScreenCache<Int?, Int>(
            invalidatingOn: [(screens, screensChanged), (workspace, spaceChanged)],
            resolve: resolver.resolve
        )
        cache.startObserving()
        return cache
    }

    func testRepeatedReadsResolveOnce() {
        let resolver = Resolver()
        let cache = makeCache(resolver, screens: NotificationCenter(), workspace: NotificationCenter())

        let first = cache.value(for: nil)
        for _ in 0..<500 {
            XCTAssertEqual(cache.value(for: nil), first)
        }
        XCTAssertEqual(resolver.keys.count, 1)
    }

    func testEachTriggerResolvesAgainOnTheNextRead() {
        let resolver = Resolver()
        let screens = NotificationCenter()
        let workspace = NotificationCenter()
        let cache = makeCache(resolver, screens: screens, workspace: workspace)
        _ = cache.value(for: nil)

        screens.post(name: screensChanged, object: nil)
        XCTAssertEqual(resolver.keys.count, 1, "Resolving waits for the next read")
        XCTAssertEqual(cache.value(for: nil), 2)

        workspace.post(name: spaceChanged, object: nil)
        workspace.post(name: spaceChanged, object: nil)
        screens.post(name: screensChanged, object: nil)
        XCTAssertEqual(cache.value(for: nil), 3, "A burst of changes resolves once")
        XCTAssertEqual(cache.value(for: nil), 3)

        // Other notifications, and the same name on another center, don't count.
        screens.post(name: spaceChanged, object: nil)
        NotificationCenter.default.post(name: screensChanged, object: nil)
        XCTAssertEqual(cache.value(for: nil), 3)
        XCTAssertEqual(resolver.keys.count, 3)
    }

    func testPinnedDisplayChangeResolvesAgain() {
        let resolver = Resolver()
        let cache = makeCache(resolver, screens: NotificationCenter(), workspace: NotificationCenter())

        _ = cache.value(for: nil)
        _ = cache.value(for: 7)
        _ = cache.value(for: 7)
        _ = cache.value(for: nil)
        XCTAssertEqual(resolver.keys, [nil, 7, nil])
    }

    func testCurrentValueNeverResolves() {
        let resolver = Resolver()
        let screens = NotificationCenter()
        let cache = makeCache(resolver, screens: screens, workspace: NotificationCenter())

        XCTAssertNil(cache.currentValue)
        let value = cache.value(for: 3)
        XCTAssertEqual(cache.currentValue, value)

        screens.post(name: screensChanged, object: nil)
        XCTAssertNil(cache.currentValue, "A stale value is never handed out")
        XCTAssertEqual(resolver.keys.count, 1)
    }

    func testNotificationPostedOffTheMainThreadInvalidates() async {
        let resolver = Resolver()
        let screens = NotificationCenter()
        let cache = makeCache(resolver, screens: screens, workspace: NotificationCenter())
        _ = cache.value(for: nil)

        let name = screensChanged
        await Task.detached {
            screens.post(name: name, object: nil)
        }.value
        XCTAssertEqual(cache.value(for: nil), 2)
    }

    func testStoppingObservationKeepsTheValueAndRestartingRefreshesIt() {
        let resolver = Resolver()
        let screens = NotificationCenter()
        let cache = makeCache(resolver, screens: screens, workspace: NotificationCenter())
        _ = cache.value(for: nil)

        cache.stopObserving()
        screens.post(name: screensChanged, object: nil)
        XCTAssertEqual(cache.value(for: nil), 1)

        // Nothing was watching in between, so restarting assumes a change.
        cache.startObserving()
        XCTAssertEqual(cache.value(for: nil), 2)
        screens.post(name: screensChanged, object: nil)
        XCTAssertEqual(cache.value(for: nil), 3)

        cache.invalidate()
        XCTAssertEqual(cache.value(for: nil), 4)
    }

    func testNotchWatchesDisplaySpaceFocusAndWakeChanges() {
        let workspace = NSWorkspace.shared.notificationCenter
        let expected: [(NotificationCenter, Notification.Name)] = [
            (.default, NSApplication.didChangeScreenParametersNotification),
            (.default, NSWindow.didBecomeKeyNotification),
            (.default, NSWindow.didResignKeyNotification),
            (.default, NSWindow.didChangeScreenNotification),
            (workspace, NSWorkspace.activeSpaceDidChangeNotification),
            (workspace, NSWorkspace.didActivateApplicationNotification),
            (workspace, NSWorkspace.didWakeNotification),
        ]
        let triggers = NotchWindowManager.targetScreenInvalidationTriggers
        for (center, name) in expected {
            XCTAssertTrue(
                triggers.contains { $0.center === center && $0.name == name },
                "Missing \(name.rawValue)"
            )
        }
        XCTAssertEqual(triggers.count, expected.count)
    }
}
