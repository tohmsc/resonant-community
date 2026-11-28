import AppKit
import XCTest
@testable import Resonant

/// The closed-notch size the notch view and coordinator read on every state
/// change must not ask the window server each time (APPLE-IOS-12J).
@MainActor
final class MainScreenClosedNotchSizeTests: XCTestCase {
    private let screensChanged = Notification.Name("MainScreenClosedNotchSizeTests.screensChanged")

    func testRepeatedReadsMeasureOnce() {
        let center = NotificationCenter()
        var measurements = 0
        let size = MainScreenClosedNotchSize(invalidatingOn: [(center, screensChanged)]) {
            measurements += 1
            return CGSize(width: 200, height: 32)
        }

        for _ in 0..<50 {
            XCTAssertEqual(size.value, CGSize(width: 200, height: 32))
        }

        XCTAssertEqual(measurements, 1)
    }

    func testScreenChangeMeasuresAgain() {
        let center = NotificationCenter()
        var current = CGSize(width: 200, height: 32)
        var measurements = 0
        let size = MainScreenClosedNotchSize(invalidatingOn: [(center, screensChanged)]) {
            measurements += 1
            return current
        }
        XCTAssertEqual(size.value, CGSize(width: 200, height: 32))

        current = CGSize(width: 180, height: 24)
        XCTAssertEqual(size.value, CGSize(width: 200, height: 32), "no change was announced")

        center.post(name: screensChanged, object: nil)

        XCTAssertEqual(size.value, CGSize(width: 180, height: 24))
        XCTAssertEqual(size.value, CGSize(width: 180, height: 24))
        XCTAssertEqual(measurements, 2)
    }

    /// `NSScreen.main` follows the key window. Dragging it to another display
    /// changes no key, space or display state, only the window's screen.
    func testKeyWindowMovingToAnotherDisplayMeasuresAgainWithTheProductionTriggers() {
        var current = CGSize(width: 200, height: 32)
        var measurements = 0
        let size = MainScreenClosedNotchSize {
            measurements += 1
            return current
        }
        XCTAssertEqual(size.value, CGSize(width: 200, height: 32))

        current = CGSize(width: 180, height: 24)
        NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: nil)

        XCTAssertEqual(size.value, CGSize(width: 180, height: 24))
        XCTAssertEqual(measurements, 2)
    }

    func testGlobalReadGoesThroughTheSharedCache() {
        let original = MainScreenClosedNotchSize.shared
        defer { MainScreenClosedNotchSize.shared = original }

        var measurements = 0
        MainScreenClosedNotchSize.shared = MainScreenClosedNotchSize(invalidatingOn: []) {
            measurements += 1
            return CGSize(width: 222, height: 33)
        }

        for _ in 0..<10 {
            XCTAssertEqual(currentClosedNotchSize(), CGSize(width: 222, height: 33))
        }
        XCTAssertEqual(measurements, 1)
    }

    func testNotchSurfacesReadTheSharedCache() {
        let original = MainScreenClosedNotchSize.shared
        defer { MainScreenClosedNotchSize.shared = original }

        var measurements = 0
        MainScreenClosedNotchSize.shared = MainScreenClosedNotchSize(invalidatingOn: []) {
            measurements += 1
            return CGSize(width: 222, height: 33)
        }

        let coordinator = NotchCoordinator()
        for _ in 0..<20 {
            _ = coordinator.preferredSize(for: .notch)
        }
        XCTAssertLessThanOrEqual(measurements, 1)
    }
}
