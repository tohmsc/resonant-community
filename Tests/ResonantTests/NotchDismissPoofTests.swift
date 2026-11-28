import XCTest
@testable import Resonant

@MainActor
final class NotchDismissPoofTests: XCTestCase {

    func testPastedPoofsOnceWhenTheNotchCollapses() {
        let coordinator = NotchCoordinator()
        coordinator.setState(.recording(mode: .dictation, level: 0.4, elapsed: 1))
        coordinator.setState(.processing(progress: 0.5, stage: "Transcribing…"))
        XCTAssertEqual(coordinator.dismissPoofCount, 0)

        coordinator.showDone("Pasted!")
        XCTAssertEqual(coordinator.dismissPoofCount, 1)

        // `.done` is already the closed notch — the auto-dismiss to idle must
        // not poof a second time.
        coordinator.setState(.idle)
        XCTAssertEqual(coordinator.dismissPoofCount, 1)
    }

    func testPlainDismissalAfterDictationPoofs() {
        let coordinator = NotchCoordinator()
        coordinator.setState(.recording(mode: .dictation, level: 0.4, elapsed: 1))

        coordinator.setState(.idle)

        XCTAssertEqual(coordinator.dismissPoofCount, 1)
    }

    func testRecordingLevelUpdatesDoNotPoof() {
        let coordinator = NotchCoordinator()
        coordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 1))
        coordinator.setState(.recording(mode: .dictation, level: 0.6, elapsed: 2))
        coordinator.setState(.processing(progress: 0, stage: "Transcribing…"))

        XCTAssertEqual(coordinator.dismissPoofCount, 0)
    }

    func testHoverHomeClosingDoesNotPoof() {
        let coordinator = NotchCoordinator()
        coordinator.homeVisible = true
        coordinator.homeVisible = false

        XCTAssertEqual(coordinator.dismissPoofCount, 0)
    }

    func testErrorsDoNotPoof() {
        let coordinator = NotchCoordinator()
        coordinator.setState(.recording(mode: .dictation, level: 0.4, elapsed: 1))
        coordinator.showError("Couldn't paste", subtype: .paste)

        // Neither showing an error nor recording over one closes the notch.
        coordinator.setState(.recording(mode: .dictation, level: 0.1, elapsed: 0))
        coordinator.showError("Couldn't paste", subtype: .paste)
        XCTAssertEqual(coordinator.dismissPoofCount, 0)
    }

    func testMeetingStripKeepsTheNotchOpenSoNoPoof() {
        let coordinator = NotchCoordinator()
        coordinator.isMeetingRecording = true
        coordinator.setState(.recording(mode: .dictation, level: 0.4, elapsed: 1))

        coordinator.setState(.idle)

        XCTAssertEqual(coordinator.dismissPoofCount, 0)
    }

    func testPoofStampsTheCollapseForTheContentView() {
        let coordinator = NotchCoordinator()
        XCTAssertNil(coordinator.lastDismissPoofAt)

        coordinator.setState(.recording(mode: .dictation, level: 0.4, elapsed: 1))
        coordinator.showDone("Pasted!")

        XCTAssertNotNil(coordinator.lastDismissPoofAt)
    }

    func testGhostStartsExactlyOnTheNotchAndIsBrief() {
        let ghost = NotchPoofGhost(sourceSize: CGSize(width: 290, height: 38), bottomCornerRadius: 8)

        XCTAssertLessThanOrEqual(NotchPoofGhost.duration, 0.6)
        XCTAssertEqual(ghost.canvasSize.width, 290 + NotchPoofGhost.margin.width * 2)
        XCTAssertEqual(ghost.canvasSize.height, 38 + NotchPoofGhost.margin.height)
        // The haze (drift + swell + blur) has to fit inside the window margin.
        for layer in ghost.layers {
            XCTAssertLessThanOrEqual(abs(layer.drift.dx) + layer.swell.width + layer.blur * 1.5, NotchPoofGhost.margin.width)
            XCTAssertLessThanOrEqual(layer.drift.dy + layer.swell.height + layer.blur * 1.5, NotchPoofGhost.margin.height)
        }
        XCTAssertEqual(ghost.layers.filter(\.holdsSolid).count, 1)
    }

    func testBottomPillCompletionDoesNotIncrementDismissPoofCount() {
        let coordinator = NotchCoordinator()
        coordinator.silenceCheckSleep = nil
        coordinator.dictationAtBottom = true
        defer { coordinator.setState(.idle) }

        // Dictation flow completes in the bottom pill without triggering top-notch poofs.
        coordinator.setState(.recording(mode: .dictation, level: 0.4, elapsed: 1))
        coordinator.setState(.processing(progress: 0.5, stage: "Transcribing…"))
        coordinator.showDone("Pasted!")
        coordinator.setState(.idle)
        XCTAssertEqual(coordinator.dismissPoofCount, 0)

        // Memo flow completes in the bottom pill without triggering top-notch poofs.
        coordinator.setState(.recording(mode: .memo, level: 0.3, elapsed: 1))
        coordinator.setState(.processing(progress: 0.5, stage: "Saving memo…"))
        coordinator.showDone("Memo: Walk")
        coordinator.setState(.idle)
        XCTAssertEqual(coordinator.dismissPoofCount, 0)

        // Command flow completes in the bottom pill without triggering top-notch poofs.
        coordinator.setState(.command(stage: .listening(level: 0.2, elapsed: 1)))
        coordinator.setState(.command(stage: .thinking(status: "Running agent command...")))
        coordinator.setState(.command(stage: .result(text: "Done", success: true)))
        coordinator.setState(.idle)
        XCTAssertEqual(coordinator.dismissPoofCount, 0)

        // Notices and Hot Mic still present in the top notch and poof on collapse.
        coordinator.showNotice(.init(title: "Update"))
        coordinator.setState(.idle)
        XCTAssertEqual(coordinator.dismissPoofCount, 1)

        coordinator.setState(.hotMic(level: 0.2, liveText: "hey"))
        coordinator.setState(.idle)
        XCTAssertEqual(coordinator.dismissPoofCount, 2)
    }
}
