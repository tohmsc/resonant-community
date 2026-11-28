import XCTest
@testable import Resonant

final class DeliveryStrategyMemoryTests: XCTestCase {
    private let chrome = DeliveryStrategyMemory.Key(bundleID: "com.google.Chrome", browserURL: "https://example.com/a?b=c")

    func testAccessibilityWriteIsAttemptedUntilTheTargetIgnoresItRepeatedly() {
        var memory = DeliveryStrategyMemory()
        XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: chrome))
        memory.record(.accessibilityWriteIgnored, for: chrome)
        XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: chrome), "One ignored write may be a slow frame")
        memory.record(.accessibilityWriteIgnored, for: chrome)
        XCTAssertFalse(memory.shouldAttemptAccessibilityWrite(for: chrome))
    }

    func testLandedWriteBetweenIgnoredOnesKeepsTheAccessibilityPath() {
        var memory = DeliveryStrategyMemory()
        memory.record(.accessibilityWriteIgnored, for: chrome)
        memory.record(.accessibilityWriteLanded, for: chrome)
        memory.record(.accessibilityWriteIgnored, for: chrome)
        XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: chrome))
    }

    func testSkippedTargetIsProbedAgainAndALandedProbeRestoresTheAccessibilityPath() {
        var memory = DeliveryStrategyMemory()
        memory.record(.accessibilityWriteIgnored, for: chrome)
        memory.record(.accessibilityWriteIgnored, for: chrome)
        for _ in 0..<DeliveryStrategyMemory.skippedWritesBeforeReprobe {
            XCTAssertFalse(memory.shouldAttemptAccessibilityWrite(for: chrome))
        }
        XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: chrome), "Probe after the skip window")

        var ignoredAgain = memory
        ignoredAgain.record(.accessibilityWriteIgnored, for: chrome)
        XCTAssertFalse(ignoredAgain.shouldAttemptAccessibilityWrite(for: chrome))

        memory.record(.accessibilityWriteLanded, for: chrome)
        XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: chrome))
        XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: chrome))
    }

    func testUnconfirmedKeyboardInsertionRestoresTheAccessibilityPath() {
        var memory = DeliveryStrategyMemory()
        memory.record(.accessibilityWriteIgnored, for: chrome)
        memory.record(.accessibilityWriteIgnored, for: chrome)
        XCTAssertFalse(memory.shouldAttemptAccessibilityWrite(for: chrome))
        memory.record(.keyboardInsertionNotConfirmed, for: chrome)
        XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: chrome))
    }

    func testStrategyIsScopedToBundleAndWebHostOnly() {
        var memory = DeliveryStrategyMemory()
        memory.record(.accessibilityWriteIgnored, for: chrome)
        memory.record(.accessibilityWriteIgnored, for: chrome)

        let sameHost = DeliveryStrategyMemory.Key(bundleID: " COM.google.chrome ", browserURL: "https://EXAMPLE.com/other")
        let otherHost = DeliveryStrategyMemory.Key(bundleID: "com.google.Chrome", browserURL: "https://docs.example.org")
        let otherApp = DeliveryStrategyMemory.Key(bundleID: "com.apple.Notes")
        XCTAssertEqual(sameHost, chrome)
        XCTAssertEqual(chrome?.host, "example.com")
        XCTAssertFalse(memory.shouldAttemptAccessibilityWrite(for: sameHost))
        XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: otherHost))
        XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: otherApp))
        XCTAssertNil(DeliveryStrategyMemory.Key(bundleID: nil))
        XCTAssertNil(DeliveryStrategyMemory.Key(bundleID: "  "))
        XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: nil))
    }

    func testUnconfirmedKeyboardInsertionClearsIgnoredWritesCountedSoFar() {
        var memory = DeliveryStrategyMemory()
        memory.record(.accessibilityWriteIgnored, for: chrome)
        memory.record(.keyboardInsertionNotConfirmed, for: chrome)
        memory.record(.accessibilityWriteIgnored, for: chrome)
        XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: chrome))
    }

    func testMemoryIsBoundedAndDropsTheLeastRecentlyUsedTarget() {
        var memory = DeliveryStrategyMemory()
        let first = DeliveryStrategyMemory.Key(bundleID: "app.first")
        memory.record(.accessibilityWriteIgnored, for: first)
        memory.record(.accessibilityWriteIgnored, for: first)
        for index in 0..<DeliveryStrategyMemory.capacity {
            memory.record(.accessibilityWriteIgnored, for: .init(bundleID: "app.\(index)"))
        }
        XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: first))
    }
}
