import CoreGraphics
import XCTest
@testable import Resonant

final class LiveCursorStreamLayoutTests: XCTestCase {
    private let primaryScreen = MicroScreenSnapshot(
        displayID: 1,
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 40, width: 1512, height: 904)
    )

    func testPlacesOverlayBelowCaretByDefaultAndFlipsAboveNearBottomEdge() throws {
        let panelSize = CGSize(width: 260, height: 52)
        let midCaret = CGRect(x: 420, y: 500, width: 2, height: 18)
        let below = try XCTUnwrap(LiveCursorStreamLayout.origin(
            caretAppKitRect: midCaret,
            elementAppKitRect: nil,
            pointer: CGPoint(x: 100, y: 100),
            panelSize: panelSize,
            screens: [primaryScreen],
            fallbackScreen: primaryScreen
        ))
        XCTAssertEqual(below.tier, .caretRange)
        XCTAssertLessThan(below.origin.y, midCaret.minY)
        XCTAssertGreaterThanOrEqual(below.origin.x, primaryScreen.visibleFrame.minX + LiveCursorStreamLayout.screenInset)

        let lowCaret = CGRect(x: 420, y: 52, width: 2, height: 18)
        let flippedAbove = try XCTUnwrap(LiveCursorStreamLayout.origin(
            caretAppKitRect: lowCaret,
            elementAppKitRect: nil,
            pointer: CGPoint(x: 100, y: 100),
            panelSize: panelSize,
            screens: [primaryScreen],
            fallbackScreen: primaryScreen
        ))
        XCTAssertEqual(flippedAbove.tier, .caretRange)
        XCTAssertGreaterThan(flippedAbove.origin.y, lowCaret.maxY - LiveCursorStreamLayout.shadowPadding - 1)
    }

    func testClampsOverlayHorizontallyInsideVisibleFrame() throws {
        let panelSize = CGSize(width: 340, height: 56)
        let rightEdgeCaret = CGRect(x: 1470, y: 480, width: 2, height: 18)
        let result = try XCTUnwrap(LiveCursorStreamLayout.origin(
            caretAppKitRect: rightEdgeCaret,
            elementAppKitRect: nil,
            pointer: .zero,
            panelSize: panelSize,
            screens: [primaryScreen],
            fallbackScreen: primaryScreen
        ))
        XCTAssertLessThanOrEqual(
            result.origin.x + panelSize.width,
            primaryScreen.visibleFrame.maxX - LiveCursorStreamLayout.screenInset
        )
    }

    func testFallsBackToFocusedElementThenPointerWhenCaretUnavailable() throws {
        let panelSize = CGSize(width: 240, height: 48)
        let elementRect = CGRect(x: 220, y: 360, width: 640, height: 220)
        let elementAnchored = try XCTUnwrap(LiveCursorStreamLayout.origin(
            caretAppKitRect: nil,
            elementAppKitRect: elementRect,
            pointer: CGPoint(x: 800, y: 700),
            panelSize: panelSize,
            screens: [primaryScreen],
            fallbackScreen: primaryScreen
        ))
        XCTAssertEqual(elementAnchored.tier, .focusedElement)

        let pointerAnchored = try XCTUnwrap(LiveCursorStreamLayout.origin(
            caretAppKitRect: nil,
            elementAppKitRect: nil,
            pointer: CGPoint(x: 700, y: 600),
            panelSize: panelSize,
            screens: [primaryScreen],
            fallbackScreen: primaryScreen
        ))
        XCTAssertEqual(pointerAnchored.tier, .pointer)
        XCTAssertGreaterThanOrEqual(pointerAnchored.origin.x, primaryScreen.visibleFrame.minX + LiveCursorStreamLayout.screenInset)
    }

    func testDisplayTailCollapsesWhitespaceAndKeepsLatestWordsAtWordBoundary() {
        XCTAssertEqual(LiveCursorStreamLayout.displayTail(for: "  hello\n   world  "), "hello world")
        XCTAssertEqual(LiveCursorStreamLayout.displayTail(for: "   \n  "), "")

        let longText = "one two three four five six seven eight nine ten eleven twelve thirteen fourteen"
        let tail = LiveCursorStreamLayout.displayTail(for: longText, maxCharacters: 40)
        XCTAssertTrue(tail.hasPrefix("…"))
        XCTAssertLessThanOrEqual(tail.count, 40)
        XCTAssertTrue(tail.hasSuffix("fourteen"))
        XCTAssertFalse(tail.hasPrefix("…elve"))
    }
}
