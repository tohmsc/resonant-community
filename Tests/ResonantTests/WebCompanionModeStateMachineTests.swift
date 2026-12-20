import CoreGraphics
import XCTest
@testable import Resonant

final class WebCompanionModeStateMachineTests: XCTestCase {

    typealias Machine = WebCompanionModeStateMachine
    typealias Mode = WebCompanionModeStateMachine.Mode

    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    private func shown(_ mode: Mode) -> Machine {
        var machine = Machine()
        machine.applyShow(mode: mode)
        return machine
    }

    // MARK: Modes

    func testRawValuesMatchThePage() {
        XCTAssertEqual(Mode.allCases.map(\.rawValue), ["dock", "dock-open", "detect", "panel"])
        XCTAssertTrue(Mode.dock.isTab)
        XCTAssertTrue(Mode.dockOpen.isTab)
        XCTAssertFalse(Mode.detect.isTab)
        XCTAssertFalse(Mode.panel.isTab)
    }

    func testShowSetAndHide() {
        var machine = Machine()
        XCTAssertEqual(machine.phase, .idle)
        XCTAssertEqual(machine.mode, .dock)

        machine.applyHide()
        XCTAssertEqual(machine.phase, .idle, "hiding a never-shown companion changes nothing")

        machine.applyShow(mode: .detect)
        XCTAssertEqual(machine.phase, .visible)
        XCTAssertEqual(machine.mode, .detect)

        machine.applySetMode(.panel)
        XCTAssertEqual(machine.mode, .panel)
        XCTAssertEqual(machine.phase, .visible)

        machine.applyHide()
        XCTAssertEqual(machine.phase, .hidden)
        XCTAssertEqual(machine.mode, .panel, "the layout is kept for the next show")
    }

    // MARK: Requests from the page

    func testTabWidenAndNarrowJumpWithoutAnimationOrExpandedChoice() {
        var machine = shown(.dock)
        let widen = machine.applyClientMode("dock-open", activeRecording: false)
        XCTAssertEqual(widen, .init(kind: .changeMode, previousMode: .dock, mode: .dock, shouldAnimate: false, userExpandedChoiceDelta: nil))
        let narrow = machine.applyClientMode("dock", activeRecording: true)
        XCTAssertEqual(narrow, .init(kind: .changeMode, previousMode: .dock, mode: .dock, shouldAnimate: false, userExpandedChoiceDelta: nil))
        XCTAssertEqual(machine.mode, .dock)
    }

    func testOpeningThePanelIsChoosingExpanded() {
        for start in [Mode.dock, .dockOpen, .detect, .panel] {
            var machine = shown(start)
            let transition = machine.applyClientMode("panel", activeRecording: false)
            XCTAssertEqual(transition.kind, .changeMode)
            XCTAssertEqual(transition.mode, .panel)
            XCTAssertTrue(transition.shouldAnimate, "\(start)")
            XCTAssertEqual(transition.userExpandedChoiceDelta, true, "\(start)")
            XCTAssertEqual(machine.mode, .panel)
        }
    }

    func testLeavingThePanelIsChoosingCollapsed() {
        for next in [Mode.dock, .dockOpen, .detect] {
            var machine = shown(.panel)
            let transition = machine.applyClientMode(next.rawValue, activeRecording: false)
            let expectedMode: Mode = next == .dockOpen ? .dock : next
            XCTAssertEqual(transition, .init(kind: .changeMode, previousMode: .panel, mode: expectedMode, shouldAnimate: true, userExpandedChoiceDelta: false))
        }
    }

    func testCardAndTabChangesAnimateWithoutExpandedChoice() {
        var machine = shown(.dock)
        XCTAssertEqual(machine.applyClientMode("detect", activeRecording: false),
                       .init(kind: .changeMode, previousMode: .dock, mode: .detect, shouldAnimate: true, userExpandedChoiceDelta: nil))
        XCTAssertEqual(machine.applyClientMode("dock-open", activeRecording: false),
                       .init(kind: .changeMode, previousMode: .detect, mode: .dock, shouldAnimate: true, userExpandedChoiceDelta: nil))
    }

    func testUnknownModesFallBackToTheDock() {
        for raw in ["", "bogus", "PANEL", "dock_open", " dock", "close ", "\u{0}"] {
            var machine = shown(.panel)
            let transition = machine.applyClientMode(raw, activeRecording: false)
            XCTAssertEqual(transition.kind, .changeMode, raw.debugDescription)
            XCTAssertEqual(transition.mode, .dock, raw.debugDescription)
            XCTAssertEqual(transition.userExpandedChoiceDelta, false, "left the panel: \(raw.debugDescription)")
            XCTAssertEqual(machine.mode, .dock)
        }
    }

    func testCloseWhileRecordingDocksInsteadOfHiding() {
        var machine = shown(.panel)
        let transition = machine.applyClientMode("close", activeRecording: true)
        XCTAssertEqual(transition, .init(kind: .closeToDock, previousMode: .panel, mode: .dock, shouldAnimate: true, userExpandedChoiceDelta: nil))
        XCTAssertTrue(transition.isClose)
        XCTAssertEqual(machine.phase, .visible)
        XCTAssertEqual(machine.mode, .dock)

        var tab = shown(.dockOpen)
        XCTAssertFalse(tab.applyClientMode("close", activeRecording: true).shouldAnimate, "already a tab: no animation")
    }

    func testCloseWithNothingRecordingHides() {
        var machine = shown(.detect)
        let transition = machine.applyClientMode("close", activeRecording: false)
        XCTAssertEqual(transition, .init(kind: .closeAndHide, previousMode: .detect, mode: .detect, shouldAnimate: false, userExpandedChoiceDelta: nil))
        XCTAssertTrue(transition.isClose)
        XCTAssertEqual(machine.phase, .hidden)
        XCTAssertEqual(machine.mode, .detect)
    }

    func testDetectWhileRecordingIsRejectedAndReplaysAuthoritativeMode() {
        for start in [Mode.dock, .panel] {
            var machine = shown(start)
            let transition = machine.applyClientMode("detect", activeRecording: true)
            XCTAssertEqual(
                transition,
                .init(
                    kind: .replayCurrentMode,
                    previousMode: start,
                    mode: start,
                    shouldAnimate: false,
                    userExpandedChoiceDelta: nil
                )
            )
            XCTAssertFalse(transition.isClose)
            XCTAssertEqual(machine.phase, .visible)
            XCTAssertEqual(machine.mode, start)
        }

        var idle = shown(.dock)
        let allowed = idle.applyClientMode("detect", activeRecording: false)
        XCTAssertEqual(
            allowed,
            .init(
                kind: .changeMode,
                previousMode: .dock,
                mode: .detect,
                shouldAnimate: true,
                userExpandedChoiceDelta: nil
            )
        )
        XCTAssertEqual(idle.mode, .detect)
    }

    // MARK: Geometry

    func testDockFramesSitOnTheRightEdgeAtTheSavedHeight() {
        let dock = Machine.frame(for: .dock, visibleFrame: screen, dockFraction: 0.62)
        XCTAssertEqual(dock, CGRect(x: 1164, y: 558, width: 264, height: 44))
        let open = Machine.frame(for: .dockOpen, visibleFrame: screen, dockFraction: 0.62)
        XCTAssertEqual(open, CGRect(x: 1164, y: 558, width: 264, height: 44))
    }

    func testDetectAnchorsAtTheTabAndClampsBelowTheTop() {
        let detect = Machine.frame(for: .detect, visibleFrame: screen, dockFraction: 0.62)
        XCTAssertEqual(detect, CGRect(x: 1228, y: 558, width: 200, height: 244))

        let nearTop = Machine.frame(for: .detect, visibleFrame: screen, dockFraction: 0.98)
        XCTAssertEqual(nearTop.minY, 900 - 244 - 12)
        XCTAssertTrue(screen.contains(nearTop))
    }

    func testPanelAnchorsCompactPopoverAtPillHeightWithInsets() {
        let panel = Machine.frame(for: .panel, visibleFrame: screen, dockFraction: 0.62)
        XCTAssertEqual(panel, CGRect(x: 1148, y: 558, width: 280, height: 220))
    }

    func testFramesFollowAnOffsetVisibleFrame() {
        let visible = CGRect(x: 100, y: 50, width: 1000, height: 800)
        let dock = Machine.frame(for: .dock, visibleFrame: visible, dockFraction: 0.5)
        XCTAssertEqual(dock, CGRect(x: 824, y: 450, width: 264, height: 44))
        for mode in Mode.allCases {
            let frame = Machine.frame(for: mode, visibleFrame: visible, dockFraction: 0.5)
            XCTAssertEqual(frame.maxX, visible.maxX - 12, "\(mode)")
            XCTAssertTrue(visible.contains(frame), "\(mode)")
        }
    }

    func testOutOfRangeAndCorruptFractionsStayOnScreen() {
        let top = Machine.frame(for: .dock, visibleFrame: screen, dockFraction: 5)
        XCTAssertEqual(top.maxY, screen.maxY - 12)
        XCTAssertEqual(Machine.frame(for: .dock, visibleFrame: screen, dockFraction: 1), top)

        let bottom = Machine.frame(for: .dock, visibleFrame: screen, dockFraction: -3)
        XCTAssertEqual(bottom.minY, screen.minY + 12)

        let fallback = Machine.frame(for: .dock, visibleFrame: screen, dockFraction: Machine.defaultDockFraction)
        for corrupt in [Double.nan, Double.infinity, -Double.infinity, Double.signalingNaN] {
            XCTAssertEqual(Machine.frame(for: .dock, visibleFrame: screen, dockFraction: corrupt), fallback, "\(corrupt)")
        }
    }

    func testClampedDockFractionRemembersTheDropHeight() {
        XCTAssertEqual(Machine.clampedDockFraction(minY: 558, height: 44, visibleFrame: screen), 0.62, accuracy: 1e-9)
        XCTAssertEqual(Machine.clampedDockFraction(minY: 5_000, height: 44, visibleFrame: screen), 856.0 / 900.0, accuracy: 1e-9, "dragged above the top")
        XCTAssertEqual(Machine.clampedDockFraction(minY: -400, height: 44, visibleFrame: screen), 0, "dragged below the bottom")

        let offset = CGRect(x: 0, y: 100, width: 800, height: 500)
        XCTAssertEqual(Machine.clampedDockFraction(minY: 350, height: 44, visibleFrame: offset), 0.5, accuracy: 1e-9)
    }

    func testClampedDockFractionNeverDividesByZeroOrReturnsNaN() {
        let flat = CGRect(x: 0, y: 0, width: 800, height: 0)
        XCTAssertTrue(Machine.clampedDockFraction(minY: 10, height: 44, visibleFrame: flat).isFinite)
        XCTAssertEqual(Machine.clampedDockFraction(minY: .nan, height: 44, visibleFrame: screen), Machine.defaultDockFraction)
    }

    func testDropThenRestoreRoundTrips() {
        for fraction in stride(from: 12.0 / 900.0, through: 844.0 / 900.0, by: 0.05) {
            let frame = Machine.frame(for: .dock, visibleFrame: screen, dockFraction: fraction)
            let restored = Machine.clampedDockFraction(minY: frame.minY, height: frame.height, visibleFrame: screen)
            XCTAssertEqual(restored, fraction, accuracy: 1e-9)
        }
    }

    @MainActor
    func testControllerUsesTheMachinesGeometry() {
        let controller = WebMeetingCompanionController()
        for mode in Mode.allCases {
            XCTAssertEqual(
                controller.frame(for: mode, visibleFrame: screen, dockFraction: 0.3),
                Machine.frame(for: mode, visibleFrame: screen, dockFraction: 0.3)
            )
        }
    }
}
