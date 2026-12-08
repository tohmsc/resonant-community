import CoreGraphics
import XCTest
@testable import Resonant

@MainActor
final class MeetingCompanionFullScreenTests: XCTestCase {

    func testAutoCollapsesOnFullScreenAndRestoresWhenLeavingFullScreen() {
        let state = MeetingCompanionState()
        state.beginStarting(origin: .app, title: "Sync", detectedAppName: "Zoom", subtitle: nil)
        XCTAssertTrue(state.isExpanded)

        XCTAssertTrue(state.applyFullScreenState(true))
        XCTAssertFalse(state.isExpanded)
        XCTAssertTrue(state.autoCollapsedForFullScreen)

        // Repeated full-screen notifications are no-ops.
        XCTAssertFalse(state.applyFullScreenState(true))
        XCTAssertFalse(state.isExpanded)

        // Leaving full-screen restores the side panel back to expanded.
        XCTAssertTrue(state.applyFullScreenState(false))
        XCTAssertTrue(state.isExpanded)
        XCTAssertFalse(state.autoCollapsedForFullScreen)
    }

    func testUserClickSmallOverridesAutoExpandWhenLeavingFullScreen() {
        let state = MeetingCompanionState()
        state.beginStarting(origin: .app, title: "Sync", detectedAppName: "Zoom", subtitle: nil)

        state.applyUserExpandedChoice(false)
        XCTAssertFalse(state.isExpanded)
        XCTAssertEqual(state.userOverrideExpanded, false)

        // Entering and leaving full-screen respects the user's explicit small choice.
        XCTAssertFalse(state.applyFullScreenState(true))
        XCTAssertFalse(state.isExpanded)
        XCTAssertFalse(state.applyFullScreenState(false))
        XCTAssertFalse(state.isExpanded)
    }

    func testUserClickBigOverridesAutoCollapseWhenEnteringFullScreen() {
        let state = MeetingCompanionState()
        state.beginStarting(origin: .app, title: "Sync", detectedAppName: "Zoom", subtitle: nil)

        // Auto-collapsed by full-screen first, then user explicitly clicks to expand it.
        XCTAssertTrue(state.applyFullScreenState(true))
        XCTAssertFalse(state.isExpanded)

        state.applyUserExpandedChoice(true)
        XCTAssertTrue(state.isExpanded)
        XCTAssertEqual(state.userOverrideExpanded, true)

        // Stays expanded even across full-screen transitions and processing phase.
        XCTAssertFalse(state.applyFullScreenState(true))
        XCTAssertTrue(state.isExpanded)
        state.markProcessing(title: "Sync")
        XCTAssertTrue(state.isExpanded)
    }

    func testFullScreenWindowFrameDetection() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        XCTAssertTrue(
            FullScreenFrontmostDetector.isWindowFrameFullScreen(
                CGRect(x: 0, y: 0, width: 1512, height: 982),
                screenFrame: screen
            )
        )
        // Normal windowed app leaves room for menu bar / dock.
        XCTAssertFalse(
            FullScreenFrontmostDetector.isWindowFrameFullScreen(
                CGRect(x: 0, y: 38, width: 1512, height: 870),
                screenFrame: screen
            )
        )
        // Notched MacBook native full-screen fills below the camera housing while Dock takes space.
        XCTAssertTrue(
            FullScreenFrontmostDetector.isWindowFrameFullScreen(
                CGRect(x: 0, y: 0, width: 1512, height: 944),
                screenFrame: screen,
                safeAreaTopInset: 38,
                visibleFrame: CGRect(x: 0, y: 74, width: 1512, height: 870)
            )
        )
        // Auto-hidden Dock maximized desktop window on a notched MacBook fills visibleFrame and is not full-screen.
        XCTAssertFalse(
            FullScreenFrontmostDetector.isWindowFrameFullScreen(
                CGRect(x: 0, y: 0, width: 1512, height: 944),
                screenFrame: screen,
                safeAreaTopInset: 38,
                visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 944)
            )
        )
    }
}
