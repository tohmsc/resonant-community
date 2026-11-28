import AppKit
import SwiftUI
import XCTest
@testable import Resonant

/// Renders the real practice step and reads what it puts on screen, so the
/// gate cannot be bypassed in the view while the policy tests keep passing.
@MainActor
final class OnboardingPracticeStepViewTests: XCTestCase {

    func testSkipIsAbsentWhenThePracticeStepFirstAppears() {
        let controls = renderedControls(skipDelayElapsed: false)

        XCTAssertNotNil(controls, "The step never rendered")
        XCTAssertEqual(controls?.contains(.skip), false)
    }

    func testSkipAppearsOnceAFallbackConditionHolds() {
        XCTAssertEqual(renderedControls(skipDelayElapsed: true)?.contains(.skip), true)
    }

    func testMicrophoneCanBeChangedFromThePracticeStepBeforeOnboardingCompletes() {
        // "Change Mic" on the notch strip lands on the onboarding window while
        // onboarding is incomplete, so the picker has to be on this step.
        XCTAssertEqual(renderedControls(skipDelayElapsed: false)?.contains(.microphonePicker), true)
    }

    /// Hosts the real step and returns the controls it put on screen, or nil
    /// if it never rendered.
    private func renderedControls(skipDelayElapsed: Bool) -> PracticeStepControls? {
        let manager = AudioInputDeviceManager(
            deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
        )
        let state = AppState(audioInputDeviceManager: manager)
        final class Box { var controls: PracticeStepControls?; var appeared = false }
        let box = Box()
        let host = NSHostingView(
            rootView: PracticeStep(outcome: nil, resolve: { _, _, _ in }, skipDelayElapsed: skipDelayElapsed)
                .environment(state)
                .frame(width: 560, height: 640)
                .onPreferenceChange(PracticeStepControlsKey.self) { box.controls = $0 }
                .onAppear { box.appeared = true }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        window.contentView = nil
        guard box.appeared else { return nil }
        return box.controls ?? []
    }
}
