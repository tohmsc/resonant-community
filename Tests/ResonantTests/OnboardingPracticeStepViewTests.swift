import Defaults
import XCTest
@testable import Resonant

/// Tests the WebUI onboarding bridge practice gate state (`onboarding.state` /
/// `onboarding.skipPractice`), ensuring the skip escape hatch stays hidden until
/// a fallback condition holds and microphone picking remains available during practice.
@MainActor
final class OnboardingPracticeStepViewTests: XCTestCase {

    private var savedTotalDictations = 0

    override func setUp() async throws {
        savedTotalDictations = Defaults[.statsTotalDictations]
        Defaults[.statsTotalDictations] = 0
    }

    override func tearDown() async throws {
        Defaults[.statsTotalDictations] = savedTotalDictations
    }

    func testSkipIsAbsentWhenThePracticeStepFirstAppears() async throws {
        let (bridge, state) = makeConfiguredOnboardingBridge(step: .practice)
        defer {
            bridge.tearDown()
            _ = state
        }
        let raw = try await bridge.handle(method: "onboarding.state", params: [:])
        let dto = try XCTUnwrap(raw as? WebUIBridge.OnboardingSnapshotDTO)

        XCTAssertEqual(dto.step, "practice")
        XCTAssertNil(dto.skipReason)
        XCTAssertFalse(dto.canContinuePractice)
    }

    func testSelectingPrimaryHotkeyTriggerUpdatesSettingsAndReconfiguresManager() {
        let settings = SettingsManager.shared
        let originalPrimary = settings.hotkeyTrigger
        let originalAlternates = settings.hotkeyAlternateTriggers
        defer {
            settings.setHotkeyBindings(primary: originalPrimary, alternates: originalAlternates)
        }

        let manager = AudioInputDeviceManager(
            deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
        )
        let state = AppState(audioInputDeviceManager: manager)
        state.selectPrimaryHotkeyTrigger(.fn)
        XCTAssertEqual(settings.hotkeyTrigger, .fn)
        XCTAssertEqual(state.hotkeyManager.triggers.first, .fn)

        state.selectPrimaryHotkeyTrigger(.rightOption)
        XCTAssertEqual(settings.hotkeyTrigger, .rightOption)
        XCTAssertEqual(state.hotkeyManager.triggers.first, .rightOption)
    }

    func testSkipAppearsOnceAFallbackConditionHolds() async throws {
        let (bridge, state) = makeConfiguredOnboardingBridge(step: .practice)
        defer {
            bridge.tearDown()
            _ = state
        }
        bridge.onboardingSession.skipDelayElapsed = true

        let raw = try await bridge.handle(method: "onboarding.state", params: [:])
        let dto = try XCTUnwrap(raw as? WebUIBridge.OnboardingSnapshotDTO)
        XCTAssertEqual(dto.skipReason, OnboardingPracticeSkipReason.timeout.rawValue)

        _ = try await bridge.handle(method: "onboarding.skipPractice", params: [:])
        let rawAfter = try await bridge.handle(method: "onboarding.state", params: [:])
        let afterSkip = try XCTUnwrap(rawAfter as? WebUIBridge.OnboardingSnapshotDTO)
        XCTAssertTrue(afterSkip.canContinuePractice)
        XCTAssertEqual(afterSkip.practiceOutcome, OnboardingPracticeOutcome.skipped.rawValue)
    }

    func testMicrophoneCanBeChangedFromThePracticeStepBeforeOnboardingCompletes() async throws {
        let (bridge, state) = makeConfiguredOnboardingBridge(step: .practice)
        defer {
            bridge.tearDown()
            _ = state
        }
        let raw = try await bridge.handle(method: "onboarding.state", params: [:])
        let dto = try XCTUnwrap(raw as? WebUIBridge.OnboardingSnapshotDTO)

        XCTAssertTrue(dto.showsMicrophonePicker)
    }

    private func makeConfiguredOnboardingBridge(step: OnboardingStep) -> (WebUIBridge, AppState) {
        let manager = AudioInputDeviceManager(
            deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
        )
        let state = AppState(audioInputDeviceManager: manager)
        let bridge = WebUIBridge(appState: state, surface: .onboarding)
        bridge.configureOnboarding(
            appState: state,
            initialStep: step,
            analyticsContext: OnboardingAnalytics.SessionContext.preSession()
        )
        return (bridge, state)
    }
}
