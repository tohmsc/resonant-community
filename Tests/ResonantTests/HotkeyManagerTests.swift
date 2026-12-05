import AppKit
import XCTest
import CoreGraphics
@testable import Resonant

#if DEBUG
@MainActor
final class HotkeyManagerTests: XCTestCase {
    func testHoldAndToggleDeliverOneStartAndOneStopWithIndependentGestureTimes() async {
        for mode in [HotkeyMode.hold, .toggle] {
            let manager = HotkeyManager()
            manager.debugConfigure(trigger: .rightOption, mode: mode)
            let started = expectation(description: "start \(mode)")
            let stopped = expectation(description: "stop \(mode)")
            var startTime: TimeInterval?
            var stopTime: TimeInterval?
            manager.onDictationStart = {
                startTime = manager.consumeCaptureGestureUptime()
                manager.syncRecordingState(isActive: true, isLocked: false)
                started.fulfill()
            }
            manager.onDictationEnd = {
                stopTime = manager.consumeCaptureStopUptime()
                manager.syncRecordingState(isActive: false, isLocked: false)
                stopped.fulfill()
            }
            manager.debugSimulateTriggerDown()
            if mode == .toggle { manager.debugSimulateTriggerUp() }
            await fulfillment(of: [started], timeout: 2)
            if mode == .toggle {
                manager.debugAllowImmediateToggleStop()
                manager.debugExpireToggleTapBounceCooldown()
                manager.debugSimulateTriggerDown()
            }
            manager.debugSimulateTriggerUp()
            await fulfillment(of: [stopped], timeout: 2)
            XCTAssertNotNil(startTime)
            XCTAssertNotNil(stopTime)
            XCTAssertGreaterThanOrEqual(stopTime ?? 0, startTime ?? 0)
            XCTAssertNil(manager.consumeCaptureStopUptime())
        }
    }


    func testTogglePreparesOnKeyDownWithoutChangingStartOnRelease() async {
        let manager = HotkeyManager()
        manager.debugConfigure(trigger: .rightOption, mode: .toggle)
        var preparations = 0
        var starts = 0
        manager.onCapturePreparation = { preparations += 1 }
        let started = expectation(description: "Dictation started")
        manager.onDictationStart = { starts += 1; started.fulfill() }
        manager.debugSimulateTriggerDown()
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(starts, 0)
        XCTAssertNotNil(manager.consumeCaptureGestureUptime())
        XCTAssertNil(manager.consumeCaptureGestureUptime())
        manager.debugSimulateTriggerUp()
        await fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(starts, 1)
    }

    func testStopGestureDoesNotPrepareAnotherMicrophone() async {
        let manager = HotkeyManager()
        manager.debugConfigure(trigger: .rightOption, mode: .toggle)
        var preparations = 0
        manager.onCapturePreparation = { preparations += 1 }
        let started = expectation(description: "Dictation started")
        manager.onDictationStart = {
            manager.syncRecordingState(isActive: true, isLocked: false)
            started.fulfill()
        }
        manager.debugSimulateTriggerDown()
        manager.debugSimulateTriggerUp()
        await fulfillment(of: [started], timeout: 5)
        manager.debugSimulateTriggerDown()
        XCTAssertEqual(preparations, 1)
        manager.debugSimulateTriggerUp()
    }

    func testOnCapturePreparationCancelledFiresOnlyWhenSpeculativePressAbortsWithoutStart() async {
        // 1. Hold mode with command chord enabled: tap + intervening key during gap cancels without starting.
        let holdManager = HotkeyManager()
        holdManager.debugConfigure(trigger: .fn, mode: .hold, holdToTalkLockEnabled: true, doubleTapLockEnabled: true)
        var holdPreparations = 0
        var holdCancellations = 0
        var holdStarts = 0
        holdManager.onCommandStart = {}
        holdManager.onCapturePreparation = { holdPreparations += 1 }
        holdManager.onCapturePreparationCancelled = { holdCancellations += 1 }
        holdManager.onDictationStart = { holdStarts += 1 }

        holdManager.debugSimulateTriggerDown()
        XCTAssertEqual(holdPreparations, 1)
        XCTAssertEqual(holdCancellations, 0)
        holdManager.debugSimulateTriggerUp()
        XCTAssertEqual(holdCancellations, 0)
        holdManager.debugSimulateOtherKeyDown(keyCode: 0)
        XCTAssertEqual(holdCancellations, 1)
        XCTAssertEqual(holdStarts, 0)

        // 2. Promoting speculative press into Fn+Shift command chord hands off instead of cancelling.
        var commandStarts = 0
        holdManager.onCommandStart = { commandStarts += 1 }
        holdManager.debugSimulateTriggerDown()
        XCTAssertEqual(holdPreparations, 2)
        holdManager.debugSimulateCommandChord(function: true, shift: true)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(holdCancellations, 1)
        XCTAssertEqual(commandStarts, 1)
        holdManager.debugSimulateCommandChord(function: false, shift: false)
        holdManager.teardown()

        // 3. Toggle mode: intervening key invalidates tap candidate and fires onCapturePreparationCancelled once.
        let toggleManager = HotkeyManager()
        toggleManager.debugConfigure(trigger: .rightOption, mode: .toggle)
        var togglePreparations = 0
        var toggleCancellations = 0
        var toggleStarts = 0
        toggleManager.onCapturePreparation = { togglePreparations += 1 }
        toggleManager.onCapturePreparationCancelled = { toggleCancellations += 1 }
        toggleManager.onDictationStart = { toggleStarts += 1 }

        toggleManager.debugSimulateTriggerDown()
        XCTAssertEqual(togglePreparations, 1)
        XCTAssertEqual(toggleCancellations, 0)
        toggleManager.debugSimulateOtherKeyDown(keyCode: 0)
        XCTAssertEqual(toggleCancellations, 1)
        toggleManager.debugSimulateTriggerUp()
        XCTAssertEqual(toggleStarts, 0)
        toggleManager.teardown()
    }


    func testPollingFallbackOnlyRunsWithoutGlobalEventAccess() {
        XCTAssertTrue(HotkeyManager.shouldUsePollingFallback(
            hasAccessibilityPermission: false,
            hasInputMonitoringPermission: false
        ))
        XCTAssertFalse(HotkeyManager.shouldUsePollingFallback(
            hasAccessibilityPermission: true,
            hasInputMonitoringPermission: false
        ))
        XCTAssertFalse(HotkeyManager.shouldUsePollingFallback(
            hasAccessibilityPermission: false,
            hasInputMonitoringPermission: true
        ))
        XCTAssertFalse(HotkeyManager.shouldUsePollingFallback(
            hasAccessibilityPermission: true,
            hasInputMonitoringPermission: true
        ))
    }

    func testSupplementalFnPollingStopsWhenInputMonitoringIsAvailable() {
        XCTAssertTrue(HotkeyManager.shouldUseSupplementalFnPolling(
            observesFn: true,
            hasInputMonitoringPermission: false
        ))
        XCTAssertFalse(HotkeyManager.shouldUseSupplementalFnPolling(
            observesFn: true,
            hasInputMonitoringPermission: true
        ))
        XCTAssertFalse(HotkeyManager.shouldUseSupplementalFnPolling(
            observesFn: false,
            hasInputMonitoringPermission: false
        ))
    }

    func testEventTapWatchdogRequiresInputMonitoringPermission() {
        XCTAssertFalse(HotkeyManager.shouldRunEventTapWatchdog(hasInputMonitoringPermission: false))
        XCTAssertTrue(HotkeyManager.shouldRunEventTapWatchdog(hasInputMonitoringPermission: true))
    }

    func testHoldLockEventTapPolicyIsPassiveWhileIdle() {
        let manager = HotkeyManager()

        manager.debugConfigure(trigger: .rightOption, mode: .hold)

        XCTAssertFalse(manager.debugWantsActiveEventTap)
    }

    func testHoldLockEventTapPolicyArmsOnlyWhileTriggerHeld() {
        let manager = HotkeyManager()

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.debugSetTriggerHeldForTapPolicy(true)

        XCTAssertTrue(manager.debugWantsActiveEventTap)

        manager.debugSetTriggerHeldForTapPolicy(false)

        XCTAssertFalse(manager.debugWantsActiveEventTap)
    }

    func testHoldLockEventTapPolicyStaysPassiveWhenHoldLockIsDisabled() {
        let manager = HotkeyManager()

        manager.debugConfigure(
            trigger: .rightOption,
            mode: .hold,
            holdToTalkLockEnabled: false
        )
        manager.debugSetTriggerHeldForTapPolicy(true)

        XCTAssertFalse(manager.debugWantsActiveEventTap)
    }

    func testHoldLockEventTapPolicyStaysPassiveOnBareSpacePress() {
        let manager = HotkeyManager()

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.debugSetLockChordHeldForTapPolicy(true)

        XCTAssertFalse(manager.debugWantsActiveEventTap)
    }

    func testHoldLockEventTapPolicyStaysArmedWhileSuppressedSpaceSequenceIsInFlight() {
        let manager = HotkeyManager()

        manager.debugConfigure(trigger: .rightOption, mode: .hold)

        XCTAssertTrue(manager.debugShouldSuppressSpaceTapEvent(eventType: .keyDown, triggerPressed: true))
        XCTAssertTrue(manager.debugWantsActiveEventTap)

        XCTAssertTrue(manager.debugShouldSuppressSpaceTapEvent(eventType: .keyUp, triggerPressed: false))
        XCTAssertFalse(manager.debugWantsActiveEventTap)
    }

    func testFnShiftTogglesCommandModeOncePerChord() async {
        let manager = HotkeyManager()
        var toggleCount = 0

        // The command chord is the dictation trigger + Shift (#154), so Fn must be the trigger here.
        manager.debugConfigure(trigger: .fn, mode: .hold)
        manager.onCommandToggle = { toggleCount += 1 }

        manager.debugSimulateCommandChord(function: true, shift: false)
        manager.debugSimulateCommandChord(function: true, shift: true)
        await flushCallbacks()
        manager.debugSimulateCommandChord(function: true, shift: true)
        await flushCallbacks()

        XCTAssertEqual(toggleCount, 1)

        manager.debugSimulateCommandChord(function: false, shift: true)
        manager.debugSimulateCommandChord(function: true, shift: true)
        await flushCallbacks()

        XCTAssertEqual(toggleCount, 2)
    }

    func testFnShiftCanUseHoldCommandCallbacks() async {
        let manager = HotkeyManager()
        var events: [String] = []

        // The command chord is the dictation trigger + Shift (#154), so Fn must be the trigger here.
        manager.debugConfigure(trigger: .fn, mode: .hold)
        manager.onCommandStart = { events.append("start") }
        manager.onCommandEnd = { events.append("end") }

        manager.debugSimulateCommandChord(function: true, shift: true)
        await flushCallbacks()
        manager.debugSimulateCommandChord(function: true, shift: false)
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
    }

    func testNonFnTriggerCommandChordUsesConfiguredTriggerAndIgnoresFnShift() async {
        let manager = HotkeyManager()
        var toggleCount = 0

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onCommandToggle = { toggleCount += 1 }

        // Fn+Shift must not trigger command mode when the active trigger is Right Option (#154).
        manager.debugSimulateCommandChord(function: true, shift: true)
        await flushCallbacks()
        manager.debugSimulateCommandChord(function: false, shift: false)
        await flushCallbacks()
        XCTAssertEqual(toggleCount, 0)

        // Right Option + Shift uses flagsChanged trigger state to toggle command mode.
        manager.debugSimulateFlagsChanged(
            function: false,
            shift: false,
            option: true,
            keyCode: 61,
            deviceKeyCodes: [61]
        )
        manager.debugSimulateFlagsChanged(
            function: false,
            shift: true,
            option: true,
            keyCode: 56,
            deviceKeyCodes: [61, 56]
        )
        await flushCallbacks()
        XCTAssertEqual(toggleCount, 1)

        manager.debugSimulateFlagsChanged(
            function: false,
            shift: false,
            option: false,
            keyCode: 61,
            deviceKeyCodes: []
        )
        await flushCallbacks()
    }

    func testFnShiftCommandChordDoesNotStartFnDictation() async {
        let manager = HotkeyManager()
        var toggleCount = 0
        var dictationStarts = 0

        manager.debugConfigure(trigger: .fn, mode: .hold)
        manager.onCommandToggle = { toggleCount += 1 }
        manager.onDictationStart = { dictationStarts += 1 }

        manager.debugSimulateFlagsChanged(function: false, shift: true, keyCode: 56)
        manager.debugSimulateFlagsChanged(function: true, shift: true, keyCode: 63)
        await flushCallbacks()

        XCTAssertEqual(toggleCount, 1)
        XCTAssertEqual(dictationStarts, 0)

        manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 56)
        manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
        await flushCallbacks()

        XCTAssertEqual(toggleCount, 1)
        XCTAssertEqual(dictationStarts, 0)
    }

    func testFnThenShiftCommandChordDoesNotRaceFnDictation() async throws {
        try await assertFnThenShiftCancelsDictation(after: .milliseconds(30))
    }

    func testFnThenShiftCommandChordAllowsHumanModifierRoll() async throws {
        try await assertFnThenShiftCancelsDictation(after: .milliseconds(200))
    }

    private func assertFnThenShiftCancelsDictation(after modifierDelay: Duration) async throws {
        let clock = CommandChordClock()
        let sleeping = expectation(description: "Command grace started")
        let toggled = expectation(description: "Command toggled")
        clock.onSleep = { sleeping.fulfill() }
        let manager = HotkeyManager(commandChordSleep: { await clock.sleep(for: $0) })
        var toggleCount = 0
        var dictationStarts = 0
        manager.debugConfigure(trigger: .fn, mode: .hold)
        manager.onCommandToggle = { toggleCount += 1; toggled.fulfill() }
        manager.onDictationStart = { dictationStarts += 1 }

        manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
        let pendingStart = try XCTUnwrap(manager.debugPendingStartTask)
        await fulfillment(of: [sleeping], timeout: 5)
        defer { clock.advance(by: .seconds(1)) }
        XCTAssertEqual(clock.requestedDuration, .milliseconds(250))
        clock.advance(by: modifierDelay)
        XCTAssertEqual(dictationStarts, 0)

        manager.debugSimulateFlagsChanged(function: true, shift: true, keyCode: 56)
        await fulfillment(of: [toggled], timeout: 5)
        clock.advance(by: .milliseconds(250) - modifierDelay)
        // Join the cancelled start even if the injected clock ignores cancellation.
        await pendingStart.value
        XCTAssertEqual(toggleCount, 1)
        XCTAssertEqual(dictationStarts, 0)
        manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
    }

    func testFnStartsDictationWhenCommandGraceExpires() async throws {
        let clock = CommandChordClock()
        let sleeping = expectation(description: "Command grace started")
        clock.onSleep = { sleeping.fulfill() }
        let manager = HotkeyManager(commandChordSleep: { await clock.sleep(for: $0) })
        var dictationStarts = 0
        manager.debugConfigure(trigger: .fn, mode: .hold)
        manager.onCommandToggle = {}
        manager.onDictationStart = { dictationStarts += 1 }
        manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
        let pendingStart = try XCTUnwrap(manager.debugPendingStartTask)
        await fulfillment(of: [sleeping], timeout: 5)
        defer { clock.advance(by: .seconds(1)) }
        XCTAssertEqual(clock.requestedDuration, .milliseconds(250))
        clock.advance(by: .milliseconds(249))
        XCTAssertEqual(dictationStarts, 0)
        clock.advance(by: .milliseconds(1))
        await pendingStart.value
        XCTAssertEqual(dictationStarts, 1)
        manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
    }

    func testPrintableKeysAreNotAllowedAsGlobalTriggers() {
        XCTAssertFalse(HotkeyTrigger.custom(keyCode: 8).isAllowedAsGlobalTrigger) // C
        XCTAssertFalse(HotkeyTrigger.custom(keyCode: 46).isAllowedAsGlobalTrigger) // M
        XCTAssertFalse(HotkeyTrigger.custom(keyCode: 49).isAllowedAsGlobalTrigger) // Space

        XCTAssertTrue(HotkeyTrigger.custom(keyCode: 122).isAllowedAsGlobalTrigger) // F1
        XCTAssertEqual(
            HotkeyTrigger.normalizedList([.custom(keyCode: 8), .rightOption]),
            [.rightOption]
        )
    }

    func testToggleTapStartsAndStopsDictation() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .toggle)
        manager.onDictationStart = { events.append("start") }
        manager.onDictationEnd = { events.append("end") }

        manager.debugSimulateTriggerDown()
        await flushCallbacks()
        XCTAssertTrue(events.isEmpty)

        manager.debugSimulateTriggerUp()
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        manager.syncRecordingState(isActive: true, isLocked: false)
        manager.debugAllowImmediateToggleStop()
        manager.debugExpireToggleTapBounceCooldown()
        manager.debugSimulateTriggerDown()
        await flushCallbacks()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
    }

    func testToggleTapHandlesFnKeyDownUpEvents() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .toggle)
        manager.onDictationStart = { events.append("start") }
        manager.onDictationEnd = { events.append("end") }

        manager.debugSimulateTriggerKeyDown()
        await flushCallbacks()
        XCTAssertTrue(events.isEmpty)

        manager.debugSimulateTriggerKeyUp()
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        manager.syncRecordingState(isActive: true, isLocked: false)
        manager.debugAllowImmediateToggleStop()
        manager.debugExpireToggleTapBounceCooldown()
        manager.debugSimulateTriggerKeyDown()
        await flushCallbacks()
        manager.debugSimulateTriggerKeyUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
    }

    func testToggleTapHandlesGlobeKeyCodeEvents() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .toggle)
        manager.onDictationStart = { events.append("start") }

        manager.debugSimulateTriggerKeyDown(keyCode: 0xB3)
        manager.debugSimulateTriggerKeyUp(keyCode: 0xB3)
        await flushCallbacks()

        XCTAssertEqual(events, ["start"])
    }

    func testToggleTapRescuesMissedFnUp() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .toggle)
        manager.onDictationStart = { events.append("start") }
        manager.debugSetCurrentKeyState(false, for: 63)
        manager.debugSetCurrentKeyState(false, for: 0xB3)

        manager.debugSimulateHIDFnDown()
        await waitForToggleTapRescue()

        XCTAssertEqual(events, ["start"])
    }

    func testToggleTapRescuesMissedFnUpWhileActive() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .toggle)
        manager.onDictationStart = { events.append("start") }
        manager.onDictationEnd = { events.append("end") }
        manager.debugSetCurrentKeyState(false, for: 63)
        manager.debugSetCurrentKeyState(false, for: 0xB3)

        manager.debugSimulateTriggerDown()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        manager.syncRecordingState(isActive: true, isLocked: false)
        manager.debugAllowImmediateToggleStop()
        manager.debugExpireToggleTapBounceCooldown()
        manager.debugSimulateHIDFnDown()
        await waitForToggleTapRescue()

        XCTAssertEqual(events, ["start", "end"])
    }

    func testToggleTapSuppressesImmediateDuplicateStopAfterStart() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .toggle)
        manager.onDictationStart = { events.append("start") }
        manager.onDictationEnd = { events.append("end") }

        manager.debugSimulateTriggerDown()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        manager.syncRecordingState(isActive: true, isLocked: false)
        manager.debugSimulateHIDFnDown()
        await waitForToggleTapRescue()

        XCTAssertEqual(events, ["start"])

        manager.debugAllowImmediateToggleStop()
        manager.debugExpireToggleTapBounceCooldown()
        manager.debugSimulateTriggerDown()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
    }

    func testHoldModeRescuesTransientFnReleaseBeforeEnding() async {
        let clock = TestAsyncClock(startAt: 100.0)
        let manager = HotkeyManager(
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .hold)
        manager.onDictationStart = { events.append("start") }
        manager.onDictationEnd = { events.append("end") }

        manager.debugSetCurrentKeyState(true, for: 63)
        manager.debugSimulateTriggerDown()
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)

        await clock.advance(by: 0.40)

        manager.debugSimulateObservedTriggerDrop()
        await flushCallbacks()
        await clock.advance(by: 0.07)
        await drainCaptureQueue(manager)

        XCTAssertEqual(events, ["start"])

        manager.debugSetCurrentKeyState(false, for: 63)
        manager.debugSimulateObservedTriggerDrop()
        await flushCallbacks()
        await clock.advance(by: 0.07)
        await drainCaptureQueue(manager)

        XCTAssertEqual(events, ["start", "end"])
    }

    func testToggleModeIgnoresTriggerSpaceAsTapShortcut() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .toggle)
        manager.onDictationStart = { events.append("start") }

        manager.debugSimulateTriggerDown()
        manager.debugSimulateLockChordKeyDown()
        await flushCallbacks()
        manager.debugSimulateLockChordKeyUp()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertTrue(events.isEmpty)
    }

    func testToggleModeMemoStillUsesHoldSemantics() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .toggle)
        manager.onMemoStart = { events.append("start") }
        manager.onMemoEnd = { events.append("end") }

        manager.debugSimulateTriggerDown(controlHeld: true)
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        manager.syncRecordingState(isActive: true, isLocked: false)
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
    }

    func testControlBackupKeyStartsDictationInsteadOfMemo() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(triggers: [.fn, .custom(keyCode: 59)], mode: .hold)
        manager.onDictationStart = { events.append("dictation") }
        manager.onMemoStart = { events.append("memo") }

        manager.debugSimulateFlagsChanged(function: false, shift: false, control: true, keyCode: 59)
        await flushCallbacks()

        XCTAssertEqual(events, ["dictation"])
    }

    func testPairedCustomModifierTriggersIgnoreSiblingFlags() async {
        let pairs: [(configured: UInt16, sibling: UInt16)] = [
            (54, 55), // right command, left command
            (55, 54), // left command, right command
            (56, 60), // left shift, right shift
            (60, 56), // right shift, left shift
            (58, 61), // left option, right option
            (61, 58), // right option, left option
            (59, 62), // left control, right control
            (62, 59), // right control, left control
        ]

        for pair in pairs {
            let manager = HotkeyManager()
            var startCount = 0

            manager.debugConfigure(trigger: .custom(keyCode: pair.configured), mode: .hold)
            manager.onDictationStart = { startCount += 1 }

            simulateModifierFlagsChanged(
                manager,
                keyCode: pair.sibling,
                familyDown: true,
                deviceKeyCodes: [pair.sibling]
            )
            await flushCallbacks()

            XCTAssertEqual(
                startCount,
                0,
                "\(KeyCodeNames.name(for: pair.configured)) should ignore \(KeyCodeNames.name(for: pair.sibling))"
            )

            simulateModifierFlagsChanged(
                manager,
                keyCode: pair.configured,
                familyDown: true,
                deviceKeyCodes: [pair.configured]
            )
            await flushCallbacks()

            XCTAssertEqual(
                startCount,
                1,
                "\(KeyCodeNames.name(for: pair.configured)) should start from its own key"
            )
        }
    }

    func testCustomRightCommandReleaseEndsWhileLeftCommandRemainsHeld() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .custom(keyCode: 54), mode: .hold)
        manager.onDictationStart = { events.append("start") }
        manager.onDictationEnd = { events.append("end") }

        simulateModifierFlagsChanged(manager, keyCode: 54, familyDown: true, deviceKeyCodes: [54])
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)

        simulateModifierFlagsChanged(manager, keyCode: 55, familyDown: true, deviceKeyCodes: [54, 55])
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        simulateModifierFlagsChanged(manager, keyCode: 54, familyDown: true, deviceKeyCodes: [55])
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
    }

    func testBothCommandTriggersRemainActiveUntilBothSidesRelease() async {
        var now: TimeInterval = 100.0
        let manager = HotkeyManager(now: { now })
        var events: [String] = []

        manager.debugConfigure(triggers: [.custom(keyCode: 54), .custom(keyCode: 55)], mode: .hold)
        manager.onDictationStart = { events.append("start") }
        manager.onDictationEnd = { events.append("end") }

        simulateModifierFlagsChanged(manager, keyCode: 54, familyDown: true, deviceKeyCodes: [54])
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)

        simulateModifierFlagsChanged(manager, keyCode: 55, familyDown: true, deviceKeyCodes: [54, 55])
        await flushCallbacks()
        simulateModifierFlagsChanged(manager, keyCode: 54, familyDown: true, deviceKeyCodes: [55])
        await flushCallbacks()

        XCTAssertEqual(events, ["start"])

        now = 100.40
        simulateModifierFlagsChanged(manager, keyCode: 55, familyDown: false, deviceKeyCodes: [])
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
    }

    func testRightOptionPresetIgnoresLeftOptionChangesWhileHeld() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onDictationStart = { events.append("start") }
        manager.onDictationEnd = { events.append("end") }

        simulateModifierFlagsChanged(manager, keyCode: 61, familyDown: true, deviceKeyCodes: [61])
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)

        simulateModifierFlagsChanged(manager, keyCode: 58, familyDown: true, deviceKeyCodes: [58, 61])
        await flushCallbacks()

        XCTAssertEqual(events, ["start"])

        simulateModifierFlagsChanged(manager, keyCode: 61, familyDown: true, deviceKeyCodes: [58])
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
    }

    func testFamilyOnlyModifierFlagsFallbackToChangedKeyCode() async {
        let manager = HotkeyManager()
        var startCount = 0

        manager.debugConfigure(trigger: .custom(keyCode: 54), mode: .hold)
        manager.onDictationStart = { startCount += 1 }
        manager.debugSetCurrentKeyState(true, for: 54)

        simulateModifierFlagsChanged(manager, keyCode: 54, familyDown: true, deviceKeyCodes: [])
        await flushCallbacks()

        XCTAssertEqual(startCount, 1)
    }

    func testFamilyOnlyCustomRightCommandPreservesStateOnSiblingChanges() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .custom(keyCode: 54), mode: .hold)
        manager.onDictationStart = { events.append("start") }
        manager.onDictationEnd = { events.append("end") }

        manager.debugSetCurrentKeyState(true, for: 54)
        simulateModifierFlagsChanged(manager, keyCode: 54, familyDown: true, deviceKeyCodes: [])
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)

        manager.debugSetCurrentKeyState(true, for: 55)
        simulateModifierFlagsChanged(manager, keyCode: 55, familyDown: true, deviceKeyCodes: [])
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        manager.debugSetCurrentKeyState(false, for: 54)
        simulateModifierFlagsChanged(manager, keyCode: 54, familyDown: true, deviceKeyCodes: [])
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
    }

    func testFamilyOnlyRightOptionPresetPreservesStateOnSiblingChanges() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onDictationStart = { events.append("start") }
        manager.onDictationEnd = { events.append("end") }

        manager.debugSetCurrentKeyState(true, for: 61)
        simulateModifierFlagsChanged(manager, keyCode: 61, familyDown: true, deviceKeyCodes: [])
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)

        manager.debugSetCurrentKeyState(false, for: 61)
        manager.debugSetCurrentKeyState(true, for: 58)
        simulateModifierFlagsChanged(manager, keyCode: 58, familyDown: true, deviceKeyCodes: [])
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        manager.debugSetCurrentKeyState(false, for: 61)
        simulateModifierFlagsChanged(manager, keyCode: 61, familyDown: true, deviceKeyCodes: [])
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
    }

    func testSuppressionTracksCustomRightCommandReleaseWhileLeftCommandRemainsHeld() {
        let manager = HotkeyManager()

        manager.debugConfigure(trigger: .custom(keyCode: 54), mode: .hold)

        simulateSuppressionFlagsChanged(manager, keyCode: 54, familyDown: true, deviceKeyCodes: [54])
        XCTAssertTrue(manager.debugSuppressionHasObservedTriggerDown)

        simulateSuppressionFlagsChanged(manager, keyCode: 55, familyDown: true, deviceKeyCodes: [54, 55])
        XCTAssertTrue(manager.debugSuppressionHasObservedTriggerDown)

        simulateSuppressionFlagsChanged(manager, keyCode: 54, familyDown: true, deviceKeyCodes: [55])
        XCTAssertFalse(manager.debugSuppressionHasObservedTriggerDown)
    }

    func testSuppressionTracksRightOptionReleaseWhileLeftOptionRemainsHeld() {
        let manager = HotkeyManager()

        manager.debugConfigure(trigger: .rightOption, mode: .hold)

        simulateSuppressionFlagsChanged(manager, keyCode: 61, familyDown: true, deviceKeyCodes: [61])
        XCTAssertTrue(manager.debugSuppressionHasObservedTriggerDown)

        simulateSuppressionFlagsChanged(manager, keyCode: 58, familyDown: true, deviceKeyCodes: [58, 61])
        XCTAssertTrue(manager.debugSuppressionHasObservedTriggerDown)

        simulateSuppressionFlagsChanged(manager, keyCode: 61, familyDown: true, deviceKeyCodes: [58])
        XCTAssertFalse(manager.debugSuppressionHasObservedTriggerDown)
    }

    func testSuppressionFamilyOnlyCustomRightCommandPreservesStateOnSiblingChanges() {
        let manager = HotkeyManager()

        manager.debugConfigure(trigger: .custom(keyCode: 54), mode: .hold)

        manager.debugSetCurrentKeyState(true, for: 54)
        simulateSuppressionFlagsChanged(manager, keyCode: 54, familyDown: true, deviceKeyCodes: [])
        XCTAssertTrue(manager.debugSuppressionHasObservedTriggerDown)

        manager.debugSetCurrentKeyState(false, for: 54)
        manager.debugSetCurrentKeyState(true, for: 55)
        simulateSuppressionFlagsChanged(manager, keyCode: 55, familyDown: true, deviceKeyCodes: [])
        XCTAssertTrue(manager.debugSuppressionHasObservedTriggerDown)

        simulateSuppressionFlagsChanged(manager, keyCode: 54, familyDown: true, deviceKeyCodes: [])
        XCTAssertFalse(manager.debugSuppressionHasObservedTriggerDown)
    }

    func testSuppressionFamilyOnlyRightOptionPreservesStateOnSiblingChanges() {
        let manager = HotkeyManager()

        manager.debugConfigure(trigger: .rightOption, mode: .hold)

        manager.debugSetCurrentKeyState(true, for: 61)
        simulateSuppressionFlagsChanged(manager, keyCode: 61, familyDown: true, deviceKeyCodes: [])
        XCTAssertTrue(manager.debugSuppressionHasObservedTriggerDown)

        manager.debugSetCurrentKeyState(false, for: 61)
        manager.debugSetCurrentKeyState(true, for: 58)
        simulateSuppressionFlagsChanged(manager, keyCode: 58, familyDown: true, deviceKeyCodes: [])
        XCTAssertTrue(manager.debugSuppressionHasObservedTriggerDown)

        simulateSuppressionFlagsChanged(manager, keyCode: 61, familyDown: true, deviceKeyCodes: [])
        XCTAssertFalse(manager.debugSuppressionHasObservedTriggerDown)
    }

    func testToggleModeLockedMemoStopsWithTriggerTap() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .toggle)
        manager.onMemoStart = { events.append("start") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onMemoEnd = { events.append("end") }

        await beginLockedMemo(with: manager)

        manager.debugSimulateTriggerDown()
        await flushCallbacks()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "lock", "end"])
        XCTAssertFalse(manager.isRecordingLocked)
    }

    func testTriggerTapStopsLockedRecording() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onDictationStart = { events.append("start") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onDictationEnd = { events.append("end") }

        await beginLockedDictation(with: manager)

        manager.debugSimulateTriggerDown()
        await flushCallbacks()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "lock", "end"])
        XCTAssertFalse(manager.isRecordingLocked)
    }

    func testLockChordCanAlsoStopLockedRecording() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onDictationStart = { events.append("start") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onDictationEnd = { events.append("end") }

        await beginLockedDictation(with: manager)

        manager.debugSimulateTriggerDown()
        manager.debugSimulateLockChordKeyDown()
        await flushCallbacks()
        manager.debugSimulateLockChordKeyUp()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "lock", "end"])
        XCTAssertFalse(manager.isRecordingLocked)
    }

    func testHoldLockDisabledLeavesHoldRecordingMomentary() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(
            trigger: .rightOption,
            mode: .hold,
            holdToTalkLockEnabled: false
        )
        manager.onDictationStart = { events.append("start") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onDictationEnd = { events.append("end") }

        manager.debugSimulateTriggerDown()
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)
        manager.debugSimulateLockChordKeyDown()
        await flushCallbacks()
        manager.debugSimulateLockChordKeyUp()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
        XCTAssertFalse(manager.isRecordingLocked)
    }

    func testLockChordStopsLockedRecordingBeforeTriggerRelease() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onDictationStart = { events.append("start") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onDictationEnd = { events.append("end") }

        await beginLockedDictation(with: manager)

        manager.debugSimulateTriggerDown()
        manager.debugSimulateLockChordKeyDown()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "lock", "end"])
        XCTAssertFalse(manager.isRecordingLocked)

        manager.debugSimulateLockChordKeyUp()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "lock", "end"])
    }

    func testLockChordPressedBeforeTriggerStillLocksRecording() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onDictationStart = { events.append("start") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onDictationEnd = { events.append("end") }

        manager.debugSimulateLockChordKeyDown()
        manager.debugSimulateTriggerDown()
        manager.debugSimulateLockChordKeyUp()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events.first, "start")
        XCTAssertFalse(events.contains("end"))
        XCTAssertTrue(manager.isRecordingLocked)
    }

    func testPendingLockWaitsUntilStartCompletes() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onDictationStart = {
            events.append("start")
            await Task.yield()
        }
        manager.onRecordingLock = { events.append("lock") }

        manager.debugSimulateTriggerDown()
        manager.debugSimulateLockChordKeyDown()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "lock"])
        XCTAssertTrue(manager.isRecordingLocked)
    }

    func testFnHIDSpaceChordLocksWhenSpaceArrivesBeforeFnState() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .hold)
        manager.onDictationStart = { events.append("start") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onDictationEnd = { events.append("end") }

        manager.debugSimulateHIDSpaceDown()
        manager.debugSimulateHIDFnDown()
        manager.debugSimulateHIDSpaceUp()
        manager.debugSimulateHIDFnUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "lock"])
        XCTAssertTrue(manager.isRecordingLocked)
    }

    func testFnHIDSpaceChordStopsLockedRecording() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .hold)
        manager.onDictationStart = { events.append("start") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onDictationEnd = { events.append("end") }

        manager.debugSimulateHIDFnDown()
        await flushCallbacks()
        manager.debugSimulateHIDSpaceDown()
        await flushCallbacks()
        manager.debugSimulateHIDSpaceUp()
        manager.debugSimulateHIDFnUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "lock"])
        XCTAssertTrue(manager.isRecordingLocked)

        manager.debugSimulateHIDSpaceDown()
        manager.debugSimulateHIDFnDown()
        await flushCallbacks()
        manager.debugSimulateHIDSpaceUp()
        manager.debugSimulateHIDFnUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "lock", "end"])
        XCTAssertFalse(manager.isRecordingLocked)
    }

    func testRecentSpaceChordStillLocksWhenTriggerStateArrivesAfterSpaceUp() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .hold)
        manager.onDictationStart = { events.append("start") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onDictationEnd = { events.append("end") }

        manager.debugSimulateLockChordKeyDown()
        manager.debugSimulateLockChordKeyUp()
        manager.debugSimulateTriggerDown()
        await flushCallbacks()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "lock"])
        XCTAssertTrue(manager.isRecordingLocked)
    }

    func testRecentSpaceChordStillStopsLockedRecordingWhenTriggerStateArrivesAfterSpaceUp() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .hold)
        manager.onDictationStart = { events.append("start") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onDictationEnd = { events.append("end") }

        await beginLockedDictation(with: manager)

        manager.debugSimulateLockChordKeyDown()
        manager.debugSimulateLockChordKeyUp()
        manager.debugSimulateTriggerDown()
        await flushCallbacks()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "lock", "end"])
        XCTAssertFalse(manager.isRecordingLocked)
    }

    func testToggleTapDuringStoppingQueuesRestartAfterBounceWindow() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .toggle)
        manager.onDictationStart = { events.append("start") }
        manager.onDictationEnd = { events.append("end") }

        // Start toggle dictation
        manager.debugSimulateTriggerDown()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        manager.syncRecordingState(isActive: true, isLocked: false)

        // Stop toggle dictation
        manager.debugAllowImmediateToggleStop()
        manager.debugExpireToggleTapBounceCooldown()
        manager.debugSimulateTriggerDown()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()
        XCTAssertEqual(events, ["start", "end"])

        // Tap fn again while still in .stopping (before syncRecordingState clears it).
        // This is outside the bounce window, so it is an intentional restart.
        manager.debugExpireToggleTapBounceCooldown()
        manager.debugExpireToggleStopBounceCooldown()
        manager.debugSimulateTriggerDown()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        // Stop hasn't completed yet — no new start fired
        XCTAssertEqual(events, ["start", "end"])

        // Now the stop completes
        manager.syncRecordingState(isActive: false, isLocked: false)
        await flushCallbacks()

        // Pending restart should have fired
        XCTAssertEqual(events, ["start", "end", "start"])
    }

    func testToggleTapDuringStoppingSuppressesImmediateBounceRestart() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .toggle)
        manager.onDictationStart = { events.append("start") }
        manager.onDictationEnd = { events.append("end") }

        manager.debugSimulateTriggerDown()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        manager.syncRecordingState(isActive: true, isLocked: false)
        manager.debugAllowImmediateToggleStop()
        manager.debugExpireToggleTapBounceCooldown()
        manager.debugSimulateTriggerDown()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()
        XCTAssertEqual(events, ["start", "end"])

        manager.debugSimulateTriggerDown()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()
        manager.syncRecordingState(isActive: false, isLocked: false)
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
    }

    func testToggleTapStopBounceIsSuppressedAfterRecordingStateSyncsInactive() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .toggle)
        manager.onDictationStart = { events.append("start") }
        manager.onDictationEnd = { events.append("end") }

        manager.debugSimulateTriggerDown()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        manager.syncRecordingState(isActive: true, isLocked: false)
        manager.debugAllowImmediateToggleStop()
        manager.debugExpireToggleTapBounceCooldown()
        manager.debugSimulateTriggerDown()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()
        XCTAssertEqual(events, ["start", "end"])

        manager.syncRecordingState(isActive: false, isLocked: false, isFinishing: true)
        manager.debugExpireToggleTapBounceCooldown()
        manager.debugExpireToggleStopBounceCooldown()
        manager.debugSimulateTriggerDown()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        manager.syncRecordingState(isActive: false, isLocked: false)
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
    }

    func testSpaceChordTapSuppressionDropsSpaceDownAndUp() {
        let manager = HotkeyManager()

        manager.debugConfigure(trigger: .rightOption, mode: .hold)

        XCTAssertTrue(manager.debugShouldSuppressSpaceTapEvent(eventType: .keyDown, triggerPressed: true))
        XCTAssertTrue(manager.debugShouldSuppressSpaceTapEvent(eventType: .keyUp, triggerPressed: false))
    }

    func testSpaceChordTapSuppressionLeavesPlainSpaceUntouched() {
        let manager = HotkeyManager()

        manager.debugConfigure(trigger: .rightOption, mode: .hold)

        XCTAssertFalse(manager.debugShouldSuppressSpaceTapEvent(eventType: .keyDown, triggerPressed: false))
        XCTAssertFalse(manager.debugShouldSuppressSpaceTapEvent(eventType: .keyUp, triggerPressed: false))
    }

    func testSpaceChordTapSuppressionIsDisabledWhenHoldLockIsDisabled() {
        let manager = HotkeyManager()

        manager.debugConfigure(
            trigger: .rightOption,
            mode: .hold,
            holdToTalkLockEnabled: false
        )

        XCTAssertFalse(manager.debugShouldSuppressSpaceTapEvent(eventType: .keyDown, triggerPressed: true))
        XCTAssertFalse(manager.debugShouldSuppressSpaceTapEvent(eventType: .keyUp, triggerPressed: false))
    }

    func testEscapeCancelsOnceUntilReleased() async {
        let manager = HotkeyManager()
        var cancelCount = 0

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onCancel = { cancelCount += 1 }

        manager.debugSimulateEscapeKeyDown()
        manager.debugSimulateEscapeKeyDown()
        await flushCallbacks()
        XCTAssertEqual(cancelCount, 1)

        manager.debugSimulateEscapeKeyUp()
        manager.debugSimulateEscapeKeyDown()
        await flushCallbacks()
        XCTAssertEqual(cancelCount, 2)
    }

    func testEscapeClosingAnOpenPickerDoesNotCancelTheRecording() async {
        let manager = HotkeyManager()
        var cancelCount = 0
        var pickerOpen = true
        var offered = 0

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onCancel = { cancelCount += 1 }
        manager.escapeInterceptor = {
            offered += 1
            guard pickerOpen else { return false }
            pickerOpen = false
            return true
        }
        await beginLockedDictation(with: manager)

        // The press closes the picker; its duplicate (other event source) and
        // its release don't reach the gesture machine either.
        manager.debugSimulateEscapeKeyDown()
        manager.debugSimulateEscapeKeyDown()
        manager.debugSimulateEscapeKeyUp()
        await flushCallbacks()
        XCTAssertFalse(pickerOpen)
        XCTAssertEqual(offered, 1)
        XCTAssertEqual(cancelCount, 0, "closing the picker keeps the recording")
        XCTAssertTrue(manager.isRecordingLocked)
    }

    func testEscapeAfterThePickerClosedCancelsAsUsual() async {
        var now: TimeInterval = 1_000
        let manager = HotkeyManager(now: { now })
        var cancelCount = 0
        var pickerOpen = true

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onCancel = { cancelCount += 1 }
        manager.escapeInterceptor = {
            guard pickerOpen else { return false }
            pickerOpen = false
            return true
        }

        manager.debugSimulateEscapeKeyDown()
        manager.debugSimulateEscapeKeyUp()
        await flushCallbacks()
        XCTAssertEqual(cancelCount, 0)

        now += 1
        manager.debugSimulateEscapeKeyDown()
        await flushCallbacks()
        XCTAssertEqual(cancelCount, 1, "a later Escape with no picker open still cancels")
    }

    func testEscapeCancelsLockedSpaceChordRecording() async {
        let manager = HotkeyManager()
        var cancelCount = 0

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onCancel = { cancelCount += 1 }
        await beginLockedDictation(with: manager)

        manager.debugSimulateEscapeKeyDown()
        await flushCallbacks()

        XCTAssertEqual(cancelCount, 1)
        XCTAssertFalse(manager.isRecordingLocked)
    }

    func testPlainFnSpaceLockAndTriggerSpaceStopFiresSingleEndWithSync() async {
        // 1. Right Option trigger + Space lock, stopped by trigger + Space.
        do {
            var now: TimeInterval = 100.0
            let manager = HotkeyManager(now: { now })
            var events: [String] = []

            manager.debugConfigure(trigger: .rightOption, mode: .hold)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            now = 100.00
            manager.debugSimulateTriggerDown()
            await flushCallbacks()
            manager.debugSimulateLockChordKeyDown()
            await flushCallbacks()
            manager.debugSimulateLockChordKeyUp()
            now = 100.12
            manager.debugSimulateTriggerUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock"])
            XCTAssertTrue(manager.isRecordingLocked)

            now = 102.00
            manager.debugSimulateTriggerDown()
            manager.debugSimulateLockChordKeyDown()
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock", "end"])
            XCTAssertFalse(manager.isRecordingLocked)

            now = 102.08
            manager.debugSimulateLockChordKeyUp()
            now = 102.12
            manager.debugSimulateTriggerUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock", "end"])
            XCTAssertFalse(manager.isRecordingLocked)
        }

        // 2. Real fn path (HID 0xFF/0x03 + flagsChanged keyCode 63) + Space lock, stopped by fn + Space.
        do {
            var now: TimeInterval = 100.0
            let manager = HotkeyManager(now: { now })
            var events: [String] = []

            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            now = 100.00
            manager.debugSimulateHIDFnDown()
            manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
            await flushCallbacks()
            manager.debugSimulateHIDSpaceDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceUp()
            now = 100.12
            manager.debugSimulateHIDFnUp()
            manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock"])
            XCTAssertTrue(manager.isRecordingLocked)

            now = 102.00
            manager.debugSimulateHIDFnDown()
            manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
            manager.debugSimulateHIDSpaceDown()
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock", "end"])
            XCTAssertFalse(manager.isRecordingLocked)

            now = 102.08
            manager.debugSimulateHIDSpaceUp()
            now = 102.12
            manager.debugSimulateHIDFnUp()
            manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock", "end"])
            XCTAssertFalse(manager.isRecordingLocked)
        }
    }

    func testInactiveSyncDuringPendingReleaseConfirmationClearsFnDown() async {
        // 1. Real fn via HID 0xFF/0x03.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            await clock.advance(by: 0.40)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.syncRecordingState(isActive: false, isLocked: false)
            await flushCallbacks()

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "start"])

            await clock.advance(by: 0.40)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await drainCaptureQueue(manager)
            XCTAssertEqual(events, ["start", "start", "end"])
        }

        // 2. Real fn via flagsChanged keyCode 63.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            await clock.advance(by: 0.40)
            manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.syncRecordingState(isActive: false, isLocked: false)
            await flushCallbacks()

            manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "start"])

            await clock.advance(by: 0.40)
            manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await drainCaptureQueue(manager)
            XCTAssertEqual(events, ["start", "start", "end"])
        }
    }

    func testOffMainDoubleTapDeadlineDispatchesImmediateKeysExpiresAndNeverSuppressesSpace() {
        let manager = HotkeyManager()
        manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)

        let downEval = manager.debugEvaluateTapEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: .maskSecondaryFn,
            eventUptime: 100.00
        )
        XCTAssertTrue(downEval.mustDispatch)
        XCTAssertFalse(downEval.shouldSuppress)

        let upEval = manager.debugEvaluateTapEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: [],
            eventUptime: 100.10
        )
        XCTAssertTrue(upEval.mustDispatch)
        XCTAssertFalse(upEval.shouldSuppress)

        let immediateKeyEval = manager.debugEvaluateTapEvent(
            eventType: .keyDown,
            keyCode: 0,
            flags: [],
            eventUptime: 100.105
        )
        XCTAssertTrue(immediateKeyEval.mustDispatch)
        XCTAssertFalse(immediateKeyEval.shouldSuppress)

        let immediateSpaceEval = manager.debugEvaluateTapEvent(
            eventType: .keyDown,
            keyCode: 49,
            flags: [],
            eventUptime: 100.105
        )
        XCTAssertTrue(immediateSpaceEval.mustDispatch)
        XCTAssertFalse(immediateSpaceEval.shouldSuppress)

        let stillActiveKeyEval = manager.debugEvaluateTapEvent(
            eventType: .keyDown,
            keyCode: 0,
            flags: [],
            eventUptime: 100.451
        )
        XCTAssertTrue(stillActiveKeyEval.mustDispatch)
        XCTAssertFalse(stillActiveKeyEval.shouldSuppress)

        let expiredKeyEval = manager.debugEvaluateTapEvent(
            eventType: .keyDown,
            keyCode: 0,
            flags: [],
            eventUptime: 100.601
        )
        XCTAssertFalse(expiredKeyEval.mustDispatch)
        XCTAssertFalse(expiredKeyEval.shouldSuppress)

        manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: false)
        _ = manager.debugEvaluateTapEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: .maskSecondaryFn,
            eventUptime: 100.00
        )
        _ = manager.debugEvaluateTapEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: [],
            eventUptime: 100.10
        )
        let disabledEval = manager.debugEvaluateTapEvent(
            eventType: .keyDown,
            keyCode: 0,
            flags: [],
            eventUptime: 100.105
        )
        XCTAssertFalse(disabledEval.mustDispatch)
        XCTAssertFalse(disabledEval.shouldSuppress)

        manager.debugConfigure(trigger: .fn, mode: .toggle, doubleTapLockEnabled: true)
        _ = manager.debugEvaluateTapEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: .maskSecondaryFn,
            eventUptime: 100.00
        )
        _ = manager.debugEvaluateTapEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: [],
            eventUptime: 100.10
        )
        let toggleEval = manager.debugEvaluateTapEvent(
            eventType: .keyDown,
            keyCode: 0,
            flags: [],
            eventUptime: 100.105
        )
        XCTAssertFalse(toggleEval.mustDispatch)
        XCTAssertFalse(toggleEval.shouldSuppress)
    }

    func testDoubleTapLocksSingleCaptureAcrossRealFnAndTriggerGapsAndStopsCleanly() async {
        enum TriggerPath: CaseIterable {
            case fnHID
            case fnFlagsChanged
            case rightOption
            case customF1

            var hotkeyTrigger: HotkeyTrigger {
                switch self {
                case .fnHID, .fnFlagsChanged: return .fn
                case .rightOption: return .rightOption
                case .customF1: return .custom(keyCode: 122)
                }
            }
        }

        let gaps: [TimeInterval] = [0.030, 0.059, 0.150, 0.349, 0.499]

        for path in TriggerPath.allCases {
            for (index, gap) in gaps.enumerated() {
                let clock = TestAsyncClock(startAt: 100.0)
                let manager = HotkeyManager(
                    doubleTapGapSleep: { try await clock.sleep(for: $0) },
                    releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                    now: { clock.now() }
                )
                var events: [String] = []

                manager.debugConfigure(trigger: path.hotkeyTrigger, mode: .hold, doubleTapLockEnabled: true)
                manager.debugSetCurrentKeyState(false, for: 63)
                manager.debugSetCurrentKeyState(false, for: 0xB3)
                manager.onDictationStart = {
                    events.append("start")
                    manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
                }
                manager.onRecordingLock = {
                    events.append("lock")
                    manager.syncRecordingState(isActive: true, isLocked: true)
                }
                manager.onDictationEnd = {
                    events.append("end")
                    manager.syncRecordingState(isActive: false, isLocked: false)
                }

                func pressTrigger() {
                    switch path {
                    case .fnHID:
                        manager.debugSimulateHIDFnDown()
                    case .fnFlagsChanged:
                        manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
                    case .rightOption:
                        manager.debugSimulateTriggerDown()
                    case .customF1:
                        manager.debugSimulateTriggerKeyDown(keyCode: 122)
                    }
                }

                func releaseTrigger() {
                    switch path {
                    case .fnHID:
                        manager.debugSimulateHIDFnUp()
                    case .fnFlagsChanged:
                        manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
                    case .rightOption:
                        manager.debugSimulateTriggerUp()
                    case .customF1:
                        manager.debugSimulateTriggerKeyUp(keyCode: 122)
                    }
                }

                // Tap 1 (< 0.35s) keeps a single capture open across the gap.
                pressTrigger()
                await clock.advance(by: 0.08)
                releaseTrigger()
                await flushCallbacks()

                XCTAssertEqual(events, ["start"], "\(path) gap=\(gap)")
                XCTAssertTrue(manager.debugIsDoubleTapWindowActive, "\(path) gap=\(gap)")
                XCTAssertFalse(manager.isRecordingLocked, "\(path) gap=\(gap)")

                // Tap 2 within gap locks the same capture without emitting an intermediate end.
                await clock.advance(by: gap)
                XCTAssertEqual(events, ["start"], "\(path) gap=\(gap)")
                pressTrigger()
                await clock.advance(by: 0.08)
                releaseTrigger()
                await flushCallbacks()

                XCTAssertEqual(events, ["start", "lock"], "\(path) gap=\(gap)")
                XCTAssertTrue(manager.isRecordingLocked, "\(path) gap=\(gap)")
                XCTAssertFalse(manager.debugIsDoubleTapWindowActive, "\(path) gap=\(gap)")

                // Alternate stopping via next trigger tap and via trigger+Space.
                await clock.advance(by: 1.0)
                if index.isMultiple(of: 2) {
                    pressTrigger()
                    await clock.advance(by: 0.08)
                    releaseTrigger()
                } else {
                    pressTrigger()
                    if path == .fnHID {
                        manager.debugSimulateHIDSpaceDown()
                    } else {
                        manager.debugSimulateLockChordKeyDown()
                    }
                    await flushCallbacks()
                    if path == .fnHID {
                        manager.debugSimulateHIDSpaceUp()
                    } else {
                        manager.debugSimulateLockChordKeyUp()
                    }
                    await clock.advance(by: 0.08)
                    releaseTrigger()
                }
                await flushCallbacks()

                XCTAssertEqual(events, ["start", "lock", "end"], "\(path) gap=\(gap)")
                XCTAssertFalse(manager.isRecordingLocked, "\(path) gap=\(gap)")
                XCTAssertFalse(manager.debugIsDoubleTapWindowActive, "\(path) gap=\(gap)")
            }
        }
    }

    func testDoubleTapGapExpiryEndsSingleCaptureAt501msAndAllowsFreshCapture() async {
        for useRealFnHID in [false, true] {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: useRealFnHID ? .fn : .rightOption, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            func press() {
                if useRealFnHID { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
            }
            func release() {
                if useRealFnHID { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
            }

            press()
            await clock.advance(by: 0.10)
            release()
            await flushCallbacks()

            XCTAssertEqual(events, ["start"])
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            // Advancing past 500ms ends Tap 1 BEFORE Tap 2 goes down.
            await clock.advance(by: 0.501)
            await drainCaptureQueue(manager)
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            XCTAssertFalse(manager.isRecordingLocked)

            press()
            await clock.advance(by: 0.10)
            release()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end", "start"])
            XCTAssertFalse(manager.isRecordingLocked)

            await clock.advance(by: 0.501)
            await drainCaptureQueue(manager)
            XCTAssertEqual(events, ["start", "end", "start", "end"])
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        }
    }

    func testDoubleTapCancelledByInterleavedKeysModifiersAndBareSpaceDuringGap() async {
        // 1. Interleaved letter 'a' during gap on both .rightOption and real .fn (HID).
        for useRealFnHID in [false, true] {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: useRealFnHID ? .fn : .rightOption, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            if useRealFnHID { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
            await clock.advance(by: 0.10)
            if useRealFnHID { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)
            XCTAssertEqual(events, ["start"])

            await clock.advance(by: 0.05)
            manager.debugSimulateOtherKeyDown(keyCode: 0) // 'a'
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            await clock.advance(by: 0.03)
            manager.debugSimulateOtherKeyUp(keyCode: 0)
            XCTAssertEqual(events, ["start", "end"])

            await clock.advance(by: 0.04)
            if useRealFnHID { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
            await clock.advance(by: 0.08)
            if useRealFnHID { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end", "start"])
            XCTAssertFalse(manager.isRecordingLocked)

            await clock.advance(by: 0.501)
            await flushCallbacks()
            XCTAssertFalse(events.contains("lock"))
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }

        // 2. Interleaved Shift modifier via flagsChanged ends Tap 1 immediately.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .rightOption, mode: .hold, doubleTapLockEnabled: true)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = { events.append("lock") }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.10)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.05)
            manager.debugSimulateFlagsChanged(function: false, shift: true, keyCode: 56)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            await clock.advance(by: 0.03)
            manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 56)
            XCTAssertEqual(events, ["start", "end"])

            await clock.advance(by: 0.04)
            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            await clock.advance(by: 0.501)
            await flushCallbacks()

            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }

        // 3. Interleaved sibling Left Option (keyCode 58 when trigger is .rightOption) ends Tap 1 immediately.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .rightOption, mode: .hold, doubleTapLockEnabled: true)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = { events.append("lock") }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.10)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.05)
            simulateModifierFlagsChanged(manager, keyCode: 58, familyDown: true, deviceKeyCodes: [58])
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            await clock.advance(by: 0.03)
            simulateModifierFlagsChanged(manager, keyCode: 58, familyDown: false, deviceKeyCodes: [])
            XCTAssertEqual(events, ["start", "end"])

            await clock.advance(by: 0.04)
            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            await clock.advance(by: 0.501)
            await flushCallbacks()

            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }

        // 4. Bare Space during the gap ends Tap 1 immediately and never locks (both Space key and HID Space).
        for useRealFnHID in [false, true] {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: useRealFnHID ? .fn : .rightOption, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            if useRealFnHID { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
            await clock.advance(by: 0.10)
            if useRealFnHID { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.05)
            if useRealFnHID {
                manager.debugSimulateHIDSpaceDown()
                await flushCallbacks()
                manager.debugSimulateHIDSpaceUp()
            } else {
                manager.debugSimulateSpaceKeyDown()
                await flushCallbacks()
                manager.debugSimulateSpaceKeyUp()
            }
            await flushCallbacks()

            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "end"])

            await clock.advance(by: 0.05)
            if useRealFnHID { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
            await clock.advance(by: 0.08)
            if useRealFnHID { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
            await flushCallbacks()
            await clock.advance(by: 0.501)
            await flushCallbacks()

            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(events.contains("lock"))
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }
    }

    func testDoubleTapTapThenHoldAndLongFirstTapBehavior() async {
        // 1. Tap 1 (0.10s), gap (0.10s), Tap 2 held 0.451s -> stays active while held and ends on release without locking.
        for isRealFn in [false, true] {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: isRealFn ? .fn : .rightOption, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
            await clock.advance(by: 0.10)
            if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.10)
            if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
            await clock.advance(by: 0.451)

            XCTAssertEqual(events, ["start"])
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
            await flushCallbacks()
            if isRealFn {
                await clock.advance(by: 0.07)
            }
            await drainCaptureQueue(manager)

            XCTAssertEqual(events, ["start", "end"])
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        }

        // 2. Tap 1 held 0.351s -> never arms 500ms gap timer; ends cleanly after release confirmation.
        for isRealFn in [false, true] {
            let clock = TestAsyncClock(startAt: 100.0)
            var scheduledDurations: [Duration] = []
            clock.onSleepScheduled = { scheduledDurations.append($0) }
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: isRealFn ? .fn : .rightOption, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = { events.append("lock") }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            if isRealFn {
                manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
            } else {
                manager.debugSimulateTriggerDown()
            }
            await clock.advance(by: 0.351)
            if isRealFn {
                manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
                await flushCallbacks()
                await clock.advance(by: 0.07)
            } else {
                manager.debugSimulateTriggerUp()
                await flushCallbacks()
            }

            XCTAssertEqual(events, ["start", "end"])
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(scheduledDurations.contains(.milliseconds(500)))
        }
    }

    func testRelaxedDoubleTapLocksAndLongSecondTapEndsWithoutLocking() async {
        for isRealFn in [false, true] {
            // 1. Slow Tap 1 (0.30s), gap (0.40s), and slow Tap 2 (0.40s) locks cleanly, then Tap 3 stops after 0.25s.
            do {
                let clock = TestAsyncClock(startAt: 100.0)
                let manager = HotkeyManager(
                    doubleTapGapSleep: { try await clock.sleep(for: $0) },
                    releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                    now: { clock.now() }
                )
                var events: [String] = []

                manager.debugConfigure(trigger: isRealFn ? .fn : .rightOption, mode: .hold, doubleTapLockEnabled: true)
                manager.debugSetCurrentKeyState(false, for: 63)
                manager.debugSetCurrentKeyState(false, for: 0xB3)
                manager.onDictationStart = {
                    events.append("start")
                    manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
                }
                manager.onRecordingLock = {
                    events.append("lock")
                    manager.syncRecordingState(isActive: true, isLocked: true)
                }
                manager.onDictationEnd = {
                    events.append("end")
                    manager.syncRecordingState(isActive: false, isLocked: false)
                }

                if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
                await clock.advance(by: 0.30)
                if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
                await flushCallbacks()
                XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

                await clock.advance(by: 0.40)
                if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
                await clock.advance(by: 0.40)
                if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
                await flushCallbacks()

                XCTAssertEqual(events, ["start", "lock"])
                XCTAssertTrue(manager.isRecordingLocked)
                XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

                await clock.advance(by: 0.25)
                if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
                await clock.advance(by: 0.08)
                if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
                await flushCallbacks()

                XCTAssertEqual(events, ["start", "lock", "end"])
                XCTAssertFalse(manager.isRecordingLocked)
            }

            // 2. Slow Tap 1 (0.30s), gap (0.40s), Tap 2 held 0.451s ends without locking.
            do {
                let clock = TestAsyncClock(startAt: 100.0)
                let manager = HotkeyManager(
                    doubleTapGapSleep: { try await clock.sleep(for: $0) },
                    releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                    now: { clock.now() }
                )
                var events: [String] = []

                manager.debugConfigure(trigger: isRealFn ? .fn : .rightOption, mode: .hold, doubleTapLockEnabled: true)
                manager.debugSetCurrentKeyState(false, for: 63)
                manager.debugSetCurrentKeyState(false, for: 0xB3)
                manager.onDictationStart = {
                    events.append("start")
                    manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
                }
                manager.onRecordingLock = {
                    events.append("lock")
                    manager.syncRecordingState(isActive: true, isLocked: true)
                }
                manager.onDictationEnd = {
                    events.append("end")
                    manager.syncRecordingState(isActive: false, isLocked: false)
                }

                if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
                await clock.advance(by: 0.30)
                if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
                await flushCallbacks()

                await clock.advance(by: 0.40)
                if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
                await clock.advance(by: 0.451)
                XCTAssertEqual(events, ["start"])
                XCTAssertFalse(manager.isRecordingLocked)

                if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
                await flushCallbacks()
                if isRealFn {
                    await clock.advance(by: 0.07)
                }
                await drainCaptureQueue(manager)

                XCTAssertEqual(events, ["start", "end"])
                XCTAssertFalse(manager.isRecordingLocked)
            }
        }
    }

    func testDoubleTapPostLockBounceGuardIgnoresImmediateBounceButAllowsTap3After200msAndImmediateChordOrEscape() async {
        for isRealFn in [false, true] {
            // 1. Plain bounce within 200ms of double-tap lock is ignored; Tap 3 at >= 200ms stops cleanly.
            do {
                let clock = TestAsyncClock(startAt: 100.0)
                let manager = HotkeyManager(
                    doubleTapGapSleep: { try await clock.sleep(for: $0) },
                    releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                    now: { clock.now() }
                )
                var events: [String] = []

                manager.debugConfigure(trigger: isRealFn ? .fn : .rightOption, mode: .hold, doubleTapLockEnabled: true)
                manager.debugSetCurrentKeyState(false, for: 63)
                manager.debugSetCurrentKeyState(false, for: 0xB3)
                manager.onDictationStart = {
                    events.append("start")
                    manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
                }
                manager.onRecordingLock = {
                    events.append("lock")
                    manager.syncRecordingState(isActive: true, isLocked: true)
                }
                manager.onDictationEnd = {
                    events.append("end")
                    manager.syncRecordingState(isActive: false, isLocked: false)
                }

                if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
                await clock.advance(by: 0.08)
                if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
                await clock.advance(by: 0.08)
                if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
                await clock.advance(by: 0.08)
                if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
                await flushCallbacks()
                XCTAssertEqual(events, ["start", "lock"])
                XCTAssertTrue(manager.isRecordingLocked)

                await clock.advance(by: 0.05)
                if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
                await clock.advance(by: 0.08)
                if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
                await flushCallbacks()
                XCTAssertEqual(events, ["start", "lock"])
                XCTAssertTrue(manager.isRecordingLocked)

                await clock.advance(by: 0.10) // Total +0.23s since lock (>= 0.20s).
                if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
                await clock.advance(by: 0.08)
                if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
                await flushCallbacks()
                XCTAssertEqual(events, ["start", "lock", "end"])
                XCTAssertFalse(manager.isRecordingLocked)
            }

            // 2. Immediate trigger+Space chord inside 200ms still stops locked recording right away.
            do {
                let clock = TestAsyncClock(startAt: 100.0)
                let manager = HotkeyManager(
                    doubleTapGapSleep: { try await clock.sleep(for: $0) },
                    releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                    now: { clock.now() }
                )
                var events: [String] = []

                manager.debugConfigure(trigger: isRealFn ? .fn : .rightOption, mode: .hold, doubleTapLockEnabled: true)
                manager.debugSetCurrentKeyState(false, for: 63)
                manager.debugSetCurrentKeyState(false, for: 0xB3)
                manager.onDictationStart = {
                    events.append("start")
                    manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
                }
                manager.onRecordingLock = {
                    events.append("lock")
                    manager.syncRecordingState(isActive: true, isLocked: true)
                }
                manager.onDictationEnd = {
                    events.append("end")
                    manager.syncRecordingState(isActive: false, isLocked: false)
                }

                if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
                await clock.advance(by: 0.08)
                if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
                await clock.advance(by: 0.08)
                if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
                await clock.advance(by: 0.08)
                if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
                await flushCallbacks()
                XCTAssertEqual(events, ["start", "lock"])

                await clock.advance(by: 0.05)
                if isRealFn {
                    manager.debugSimulateHIDFnDown()
                    manager.debugSimulateHIDSpaceDown()
                    await flushCallbacks()
                    manager.debugSimulateHIDSpaceUp()
                    manager.debugSimulateHIDFnUp()
                } else {
                    manager.debugSimulateTriggerDown()
                    manager.debugSimulateLockChordKeyDown()
                    await flushCallbacks()
                    manager.debugSimulateLockChordKeyUp()
                    manager.debugSimulateTriggerUp()
                }
                await flushCallbacks()
                XCTAssertEqual(events, ["start", "lock", "end"])
                XCTAssertFalse(manager.isRecordingLocked)
            }

            // 3. Immediate Escape inside 200ms still cancels locked recording right away.
            do {
                let clock = TestAsyncClock(startAt: 100.0)
                let manager = HotkeyManager(
                    doubleTapGapSleep: { try await clock.sleep(for: $0) },
                    releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                    now: { clock.now() }
                )
                var events: [String] = []

                manager.debugConfigure(trigger: isRealFn ? .fn : .rightOption, mode: .hold, doubleTapLockEnabled: true)
                manager.debugSetCurrentKeyState(false, for: 63)
                manager.debugSetCurrentKeyState(false, for: 0xB3)
                manager.onDictationStart = {
                    events.append("start")
                    manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
                }
                manager.onRecordingLock = {
                    events.append("lock")
                    manager.syncRecordingState(isActive: true, isLocked: true)
                }
                manager.onCancel = {
                    events.append("cancel")
                    manager.syncRecordingState(isActive: false, isLocked: false)
                }

                if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
                await clock.advance(by: 0.08)
                if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
                await clock.advance(by: 0.08)
                if isRealFn { manager.debugSimulateHIDFnDown() } else { manager.debugSimulateTriggerDown() }
                await clock.advance(by: 0.08)
                if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
                await flushCallbacks()
                XCTAssertEqual(events, ["start", "lock"])

                await clock.advance(by: 0.05)
                manager.debugSimulateEscapeKeyDown()
                await flushCallbacks()
                manager.debugSimulateEscapeKeyUp()
                XCTAssertEqual(events, ["start", "lock", "cancel"])
                XCTAssertFalse(manager.isRecordingLocked)
            }
        }
    }

    func testDoubleTapConvertsInFlightFirstTapSessionIntoLockedWithoutSecondStart() async throws {
        // Case A: Async onDictationStart suspends while Tap 2 completes.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            let startEntered = expectation(description: "onDictationStart entered")
            var startContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .rightOption, mode: .hold, doubleTapLockEnabled: true)
            manager.onDictationStart = {
                events.append("start")
                startEntered.fulfill()
                await withCheckedContinuation { continuation in
                    startContinuation = continuation
                }
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateTriggerDown()
            await fulfillment(of: [startEntered], timeout: 2)
            defer {
                startContinuation?.resume()
                startContinuation = nil
            }
            XCTAssertNotNil(manager.debugPendingStartTask)

            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.10)
            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["start"])
            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            startContinuation?.resume()
            startContinuation = nil
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock"])
            XCTAssertTrue(manager.isRecordingLocked)
        }

        // Case B: Tap 1 waiting inside 250ms command grace cancels remaining grace and starts locked immediately.
        do {
            let commandClock = CommandChordClock()
            let sleeping = expectation(description: "Command grace started")
            commandClock.onSleep = { sleeping.fulfill() }

            let asyncClock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                commandChordSleep: { await commandClock.sleep(for: $0) },
                doubleTapGapSleep: { try await asyncClock.sleep(for: $0) },
                releaseConfirmationSleep: { try await asyncClock.sleep(for: $0) },
                now: { asyncClock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onCommandToggle = {}
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            let initialStartTask = try XCTUnwrap(manager.debugPendingStartTask)
            await fulfillment(of: [sleeping], timeout: 2)
            defer { commandClock.advance(by: .seconds(1)) }
            XCTAssertTrue(events.isEmpty)

            await asyncClock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await asyncClock.advance(by: 0.10)
            manager.debugSimulateHIDFnDown()
            await asyncClock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock"])
            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            // Resuming the cancelled grace sleep must never trigger a second start.
            commandClock.advance(by: .seconds(1))
            await initialStartTask.value
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "lock"])
        }
    }

    func testDoubleTapSettingToggledMidSessionPreservesActiveLockAndEndsPendingGap() async {
        // 1. Disabling via setDoubleTapLockEnabled(false) while locked keeps lock active and stops cleanly.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .rightOption, mode: .hold, doubleTapLockEnabled: true)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            await clock.advance(by: 0.10)
            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock"])
            XCTAssertTrue(manager.isRecordingLocked)

            manager.setDoubleTapLockEnabled(false)
            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.50)
            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock", "end"])
            XCTAssertFalse(manager.isRecordingLocked)
        }

        // 2. Disabling via reconfigure(..., doubleTapLockEnabled: false) while locked preserves lock and stops cleanly.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .rightOption, mode: .hold, doubleTapLockEnabled: true)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            await clock.advance(by: 0.10)
            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock"])
            XCTAssertTrue(manager.isRecordingLocked)

            manager.reconfigure(
                trigger: .rightOption,
                mode: .hold,
                holdToTalkLockEnabled: true,
                doubleTapLockEnabled: false
            )
            XCTAssertTrue(manager.isRecordingLocked)

            await clock.advance(by: 0.50)
            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock", "end"])
            XCTAssertFalse(manager.isRecordingLocked)
        }

        // 3. Disabling during the 500ms gap invalidates the candidate and ends Tap 1 cleanly.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .rightOption, mode: .hold, doubleTapLockEnabled: true)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = { events.append("lock") }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["start"])
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            manager.setDoubleTapLockEnabled(false)
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "end"])
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            XCTAssertFalse(manager.isRecordingLocked)
        }
    }

    func testDoubleTapCapsLockWithCustomF1Trigger() async {
        // 1. Toggling Caps Lock ON before pressing F1 does not latch nonTriggerModifierHeld.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .custom(keyCode: 122), mode: .hold, doubleTapLockEnabled: true)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateFlagsChanged(function: false, shift: false, capsLock: true, keyCode: 57)
            await clock.advance(by: 0.05)

            manager.debugSimulateTriggerKeyDown(keyCode: 122)
            await clock.advance(by: 0.10)
            manager.debugSimulateTriggerKeyUp(keyCode: 122)
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.12)
            manager.debugSimulateTriggerKeyDown(keyCode: 122)
            await clock.advance(by: 0.10)
            manager.debugSimulateTriggerKeyUp(keyCode: 122)
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock"])
            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        }

        // 2. Toggling Caps Lock between F1 Tap 1 and Tap 2 invalidates the double-tap candidate and ends Tap 1.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .custom(keyCode: 122), mode: .hold, doubleTapLockEnabled: true)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = { events.append("lock") }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateTriggerKeyDown(keyCode: 122)
            await clock.advance(by: 0.10)
            manager.debugSimulateTriggerKeyUp(keyCode: 122)
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.05)
            manager.debugSimulateFlagsChanged(function: false, shift: false, capsLock: true, keyCode: 57)
            await flushCallbacks()
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            XCTAssertEqual(events, ["start", "end"])

            await clock.advance(by: 0.05)
            manager.debugSimulateTriggerKeyDown(keyCode: 122)
            await clock.advance(by: 0.10)
            manager.debugSimulateTriggerKeyUp(keyCode: 122)
            await flushCallbacks()
            await clock.advance(by: 0.501)
            await flushCallbacks()

            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(events.contains("lock"))
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }
    }

    func testDoubleTapWhenFirstStartRejectedNeverLocksOrEndsUnrelatedCapture() async throws {
        // 1. Synchronous rejection during onDictationStart.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var lockCount = 0
            var endCount = 0

            manager.debugConfigure(trigger: .rightOption, mode: .hold, doubleTapLockEnabled: true)
            manager.onDictationStart = {
                manager.syncRecordingState(isActive: false, isLocked: false, startRejected: true)
            }
            manager.onRecordingLock = { lockCount += 1 }
            manager.onDictationEnd = { endCount += 1 }

            manager.debugSimulateTriggerDown()
            await flushCallbacks()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.10)
            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()

            XCTAssertEqual(lockCount, 0)
            XCTAssertEqual(endCount, 0)
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        }

        // 2. Async rejection after Tap 1 up + Tap 2 down/up completes while start is in flight.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var lockCount = 0
            let startEntered = expectation(description: "rejected async start entered")
            var startContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .rightOption, mode: .hold, doubleTapLockEnabled: true)
            manager.onDictationStart = {
                startEntered.fulfill()
                await withCheckedContinuation { continuation in
                    startContinuation = continuation
                }
                manager.syncRecordingState(isActive: false, isLocked: false)
            }
            manager.onRecordingLock = { lockCount += 1 }

            manager.debugSimulateTriggerDown()
            await fulfillment(of: [startEntered], timeout: 2)
            defer {
                startContinuation?.resume()
                startContinuation = nil
            }

            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.10)
            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()

            startContinuation?.resume()
            startContinuation = nil
            await flushCallbacks()

            XCTAssertEqual(lockCount, 0)
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        }

        // 3. startRejected: true while an unrelated capture is active leaves that capture intact.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var lockCount = 0
            var endCount = 0

            manager.debugConfigure(trigger: .rightOption, mode: .hold, doubleTapLockEnabled: true)
            manager.syncRecordingState(isActive: true, isLocked: false)
            manager.onDictationStart = {
                manager.syncRecordingState(isActive: true, isLocked: false, startRejected: true)
            }
            manager.onRecordingLock = { lockCount += 1 }
            manager.onDictationEnd = { endCount += 1 }

            manager.debugSimulateTriggerDown()
            await flushCallbacks()
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()

            XCTAssertEqual(lockCount, 0)
            XCTAssertEqual(endCount, 0)
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        }
    }

    func testDoubleTapDisabledSettingNeverLocksWhileSpaceLockStillWorks() async {
        let clock = TestAsyncClock(startAt: 100.0)
        var scheduledDurations: [Duration] = []
        clock.onSleepScheduled = { scheduledDurations.append($0) }
        let manager = HotkeyManager(
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var events: [String] = []

        manager.debugConfigure(
            trigger: .rightOption,
            mode: .hold,
            holdToTalkLockEnabled: true,
            doubleTapLockEnabled: false
        )
        manager.onDictationStart = {
            events.append("start")
            manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
        }
        manager.onRecordingLock = {
            events.append("lock")
            manager.syncRecordingState(isActive: true, isLocked: true)
        }
        manager.onDictationEnd = {
            events.append("end")
            manager.syncRecordingState(isActive: false, isLocked: false)
        }

        manager.debugSimulateTriggerDown()
        await clock.advance(by: 0.10)
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        XCTAssertEqual(events, ["start", "end"])
        XCTAssertFalse(scheduledDurations.contains(.milliseconds(500)))

        await clock.advance(by: 0.10)
        manager.debugSimulateTriggerDown()
        await clock.advance(by: 0.10)
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertFalse(manager.isRecordingLocked)
        XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        XCTAssertFalse(events.contains("lock"))
        XCTAssertEqual(events, ["start", "end", "start", "end"])

        // trigger+Space still locks when doubleTapLockEnabled is false.
        await clock.advance(by: 0.50)
        manager.debugSimulateTriggerDown()
        await flushCallbacks()
        manager.debugSimulateLockChordKeyDown()
        await flushCallbacks()
        manager.debugSimulateLockChordKeyUp()
        await clock.advance(by: 0.50)
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertTrue(manager.isRecordingLocked)
        XCTAssertEqual(events, ["start", "end", "start", "end", "start", "lock"])
    }

    func testDoubleTapIsNoOpInToggleMode() async {
        let clock = TestAsyncClock(startAt: 100.0)
        let manager = HotkeyManager(
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .toggle, doubleTapLockEnabled: true)
        manager.onDictationStart = {
            events.append("start")
            manager.syncRecordingState(isActive: true, isLocked: false)
        }
        manager.onRecordingLock = { events.append("lock") }
        manager.onDictationEnd = { events.append("end") }

        manager.debugSimulateTriggerDown()
        await clock.advance(by: 0.08)
        manager.debugSimulateTriggerUp()
        await flushCallbacks()
        XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

        await clock.advance(by: 0.08)
        manager.debugSimulateTriggerDown()
        await clock.advance(by: 0.08)
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["start"])
        XCTAssertFalse(manager.isRecordingLocked)
        XCTAssertFalse(events.contains("lock"))
        XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
    }

    func testDoubleTapDoesNotFireForModifierChords() async throws {
        // 1. Quick fn+Ctrl tap-release twice starts/ends memo without locking.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onMemoStart = {
                events.append("memoStart")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onMemoEnd = {
                events.append("memoEnd")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }
            manager.onRecordingLock = { events.append("lock") }

            manager.debugSimulateHIDControlDown()
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            manager.debugSimulateHIDControlUp()
            await flushCallbacks()
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.10)
            manager.debugSimulateHIDControlDown()
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            manager.debugSimulateHIDControlUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["memoStart", "memoEnd", "memoStart", "memoEnd"])
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(events.contains("lock"))
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        }

        // 2. fn+Ctrl+Space locks memo and stops cleanly on next trigger tap.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onMemoStart = {
                events.append("memoStart")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onMemoEnd = {
                events.append("memoEnd")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDControlDown()
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceUp()
            await clock.advance(by: 0.10)
            manager.debugSimulateHIDFnUp()
            manager.debugSimulateHIDControlUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["memoStart", "lock"])
            XCTAssertTrue(manager.isRecordingLocked)

            await clock.advance(by: 0.50)
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["memoStart", "lock", "memoEnd"])
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        }

        // 3. fn+Shift command chord during gap (after 250ms command-chord grace) invalidates double-tap, ends Tap 1 with effectiveEndUptime == 100.08, and toggles command mode normally.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                commandChordSleep: { try await clock.sleep(for: $0) },
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var commandToggles = 0
            var capturedEffectiveEndUptime: TimeInterval?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onCommandToggle = { commandToggles += 1 }
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                capturedEffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }
            manager.onRecordingLock = { events.append("lock") }

            manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
            await flushCallbacks()
            await clock.advance(by: 0.08)
            manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)
            XCTAssertEqual(events, [])

            await clock.advance(by: 0.20)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            manager.debugSimulateFlagsChanged(function: true, shift: true, keyCode: 56)
            await flushCallbacks()
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            XCTAssertEqual(commandToggles, 1)
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertEqual(try XCTUnwrap(capturedEffectiveEndUptime), 100.08, accuracy: 1e-6)

            await clock.advance(by: 0.08)
            manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
            await flushCallbacks()
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(events.contains("lock"))
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        }

        // 3b. fn+Shift arriving within the 250ms command-chord grace cancels pending start cleanly before firing.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                commandChordSleep: { try await clock.sleep(for: $0) },
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var commandToggles = 0

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onCommandToggle = { commandToggles += 1 }
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }
            manager.onRecordingLock = { events.append("lock") }

            manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
            await flushCallbacks()
            await clock.advance(by: 0.08)
            manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)
            XCTAssertEqual(events, [])

            await clock.advance(by: 0.04)
            manager.debugSimulateFlagsChanged(function: true, shift: true, keyCode: 56)
            await flushCallbacks()
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            XCTAssertEqual(commandToggles, 1)
            XCTAssertEqual(events, [])

            await clock.advance(by: 0.08)
            manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
            await clock.advance(by: 0.40)
            await flushCallbacks()
            XCTAssertEqual(commandToggles, 1)
            XCTAssertEqual(events, [])
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        }

        // 4. fn+Space continues locking normally via real HID fn + HID Space.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = { events.append("end") }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceUp()
            await clock.advance(by: 0.50)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock"])
            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        }
    }

    func testLoneQuickTapEndsWithTap1EffectiveEndUptimeAndLockedStopIsUnaffected() async throws {
        // 1. 180ms tap whose gap expires at 100.68 captures stopUptime == 100.18 and effectiveEndUptime == 100.18.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var capturedStopUptime: TimeInterval?
            var capturedEffectiveEndUptime: TimeInterval?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                capturedStopUptime = manager.consumeCaptureStopUptime()
                capturedEffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            await clock.advance(to: 100.18)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(to: 100.68)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertEqual(try XCTUnwrap(capturedStopUptime), 100.18, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(capturedEffectiveEndUptime), 100.18, accuracy: 1e-6)
        }

        // 2. Intervening key 'a' during gap captures stopUptime == 100.18 and effectiveEndUptime == 100.18.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var capturedStopUptime: TimeInterval?
            var capturedEffectiveEndUptime: TimeInterval?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                capturedStopUptime = manager.consumeCaptureStopUptime()
                capturedEffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            await clock.advance(to: 100.18)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(to: 100.25)
            manager.debugSimulateOtherKeyDown(keyCode: 0)
            await flushCallbacks()
            manager.debugSimulateOtherKeyUp(keyCode: 0)
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "end"])
            XCTAssertEqual(try XCTUnwrap(capturedStopUptime), 100.18, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(capturedEffectiveEndUptime), 100.18, accuracy: 1e-6)
        }

        // 3. Locked double-tap stopped later at 105.00 via plain fn tap AND via fn+Space stop chord captures effectiveEndUptime == nil and stopUptime == 105.00.
        for stopViaSpaceChord in [false, true] {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var capturedStopUptime: TimeInterval?
            var capturedEffectiveEndUptime: TimeInterval?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                capturedStopUptime = manager.consumeCaptureStopUptime()
                capturedEffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.20)
            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.30)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "lock"])
            XCTAssertTrue(manager.isRecordingLocked)

            if stopViaSpaceChord {
                await clock.advance(to: 105.00)
                manager.debugSimulateHIDFnDown()
                await flushCallbacks()
                manager.debugSimulateHIDSpaceDown()
                await flushCallbacks()
                manager.debugSimulateHIDSpaceUp()
                manager.debugSimulateHIDFnUp()
                await flushCallbacks()
            } else {
                await clock.advance(to: 104.95)
                manager.debugSimulateHIDFnDown()
                await clock.advance(to: 105.00)
                manager.debugSimulateHIDFnUp()
                await flushCallbacks()
            }

            XCTAssertEqual(events, ["start", "lock", "end"])
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertNil(capturedEffectiveEndUptime)
            XCTAssertEqual(try XCTUnwrap(capturedStopUptime), 105.00, accuracy: 1e-6)
        }
    }

    func testStopChordDuringPendingAsyncStartAfterDoubleTapDeliversSingleEnd() async {
        for releaseChordBeforeStartResumes in [true, false] {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var endCount = 0
            let startEntered = expectation(description: "onDictationStart entered")
            let endCompleted = expectation(description: "onDictationEnd called")
            var startContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                startEntered.fulfill()
                await withCheckedContinuation { continuation in
                    startContinuation = continuation
                }
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                endCount += 1
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
                endCompleted.fulfill()
            }

            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [startEntered], timeout: 2)
            defer {
                startContinuation?.resume()
                startContinuation = nil
            }
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(by: 0.10)
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["start"])
            XCTAssertTrue(manager.isRecordingLocked)

            await clock.advance(by: 0.20)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceDown()
            await flushCallbacks()

            if releaseChordBeforeStartResumes {
                manager.debugSimulateHIDSpaceUp()
                manager.debugSimulateHIDFnUp()
                await flushCallbacks()
                startContinuation?.resume()
                startContinuation = nil
                await fulfillment(of: [endCompleted], timeout: 2)
            } else {
                startContinuation?.resume()
                startContinuation = nil
                await fulfillment(of: [endCompleted], timeout: 2)
                XCTAssertEqual(endCount, 1)
                XCTAssertEqual(events, ["start", "end"])
                XCTAssertFalse(manager.isRecordingLocked)

                manager.debugSimulateHIDSpaceUp()
                manager.debugSimulateHIDFnUp()
                await flushCallbacks()
            }

            XCTAssertEqual(endCount, 1)
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertFalse(manager.isRecordingLocked)
        }
    }

    func testSecondSpacePressAfterAcceptedStopDuringAsyncStartCannotUndoStop() async {
        let clock = TestAsyncClock(startAt: 100.0)
        let manager = HotkeyManager(
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var events: [String] = []
        var endCount = 0
        var lockCount = 0
        let startEntered = expectation(description: "onDictationStart entered")
        let endCompleted = expectation(description: "onDictationEnd completed before key-up")
        var startContinuation: CheckedContinuation<Void, Never>?

        manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
        manager.debugSetCurrentKeyState(false, for: 63)
        manager.debugSetCurrentKeyState(false, for: 0xB3)
        manager.onDictationStart = {
            events.append("start")
            startEntered.fulfill()
            await withCheckedContinuation { continuation in
                startContinuation = continuation
            }
            manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
        }
        manager.onRecordingLock = {
            lockCount += 1
            events.append("lock")
            manager.syncRecordingState(isActive: true, isLocked: true)
        }
        manager.onDictationEnd = {
            endCount += 1
            events.append("end")
            manager.syncRecordingState(isActive: false, isLocked: false)
            endCompleted.fulfill()
        }

        // Double-tap to enter LockPending while start is suspended.
        manager.debugSimulateHIDFnDown()
        await fulfillment(of: [startEntered], timeout: 2)
        defer {
            startContinuation?.resume()
            startContinuation = nil
        }
        await clock.advance(by: 0.08)
        manager.debugSimulateHIDFnUp()
        await flushCallbacks()

        await clock.advance(by: 0.10)
        manager.debugSimulateHIDFnDown()
        await clock.advance(by: 0.08)
        manager.debugSimulateHIDFnUp()
        await flushCallbacks()
        XCTAssertTrue(manager.isRecordingLocked)

        // Hold fn, press Space to stop, release Space, then press Space a second time while fn is still held.
        await clock.advance(by: 0.20)
        manager.debugSimulateHIDFnDown()
        manager.debugSimulateHIDSpaceDown()
        XCTAssertFalse(manager.isRecordingLocked)

        manager.debugSimulateHIDSpaceUp()
        manager.debugSimulateHIDSpaceDown()
        XCTAssertFalse(manager.isRecordingLocked)

        // Resume start and await onDictationEnd BEFORE releasing either Space or fn.
        startContinuation?.resume()
        startContinuation = nil
        await fulfillment(of: [endCompleted], timeout: 2)
        XCTAssertEqual(endCount, 1)
        XCTAssertEqual(lockCount, 0)
        XCTAssertEqual(events, ["start", "end"])
        XCTAssertFalse(manager.isRecordingLocked)

        // Even another Space press while fn stays held after end cannot re-lock.
        manager.debugSimulateHIDSpaceUp()
        manager.debugSimulateHIDSpaceDown()
        manager.debugSimulateHIDSpaceUp()
        manager.debugSimulateHIDFnUp()
        await flushCallbacks()

        XCTAssertEqual(endCount, 1)
        XCTAssertEqual(lockCount, 0)
        XCTAssertEqual(events, ["start", "end"])
        XCTAssertFalse(manager.isRecordingLocked)
    }

    func testFullReconfigureDuringDoubleTapGapAndUnlockedHoldEndsCapture() async throws {
        // Subcase A: trigger change, mode change, and Space-lock change during .awaitingSecondPress.
        do {
            // A1. Trigger change (.fn -> .rightOption) during gap ends Tap 1 and new trigger works cleanly.
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var lastEffectiveEndUptime: TimeInterval?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                lastEffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(to: 100.15)
            manager.reconfigure(trigger: .rightOption, mode: .hold, doubleTapLockEnabled: true)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertEqual(try XCTUnwrap(lastEffectiveEndUptime), 100.10, accuracy: 1e-6)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.40)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end", "start", "end"])
            XCTAssertNil(lastEffectiveEndUptime)
        }

        do {
            // A2. Mode change (.hold -> .toggle) during gap ends Tap 1 and toggle mode works cleanly.
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var lastEffectiveEndUptime: TimeInterval?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                lastEffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.15)
            manager.reconfigure(trigger: .fn, mode: .toggle)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertEqual(try XCTUnwrap(lastEffectiveEndUptime), 100.10, accuracy: 1e-6)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end", "start"])

            manager.debugAllowImmediateToggleStop()
            manager.debugExpireToggleTapBounceCooldown()
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }

        do {
            // A3. Space-lock change (holdToTalkLockEnabled: true -> false) during gap ends Tap 1 and disables Space lock.
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var lastEffectiveEndUptime: TimeInterval?

            manager.debugConfigure(trigger: .fn, mode: .hold, holdToTalkLockEnabled: true, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                lastEffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.15)
            manager.reconfigure(trigger: .fn, mode: .hold, holdToTalkLockEnabled: false, doubleTapLockEnabled: true)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertEqual(try XCTUnwrap(lastEffectiveEndUptime), 100.10, accuracy: 1e-6)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceUp()
            await clock.advance(by: 0.30)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }

        // Subcase B: trigger change during .awaitingSecondPress while onDictationStart is still suspended asynchronously.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var capturedEffectiveEndUptime: TimeInterval?
            let startEntered = expectation(description: "reconfigure suspended start entered")
            var startContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                startEntered.fulfill()
                await withCheckedContinuation { continuation in
                    startContinuation = continuation
                }
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                capturedEffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [startEntered], timeout: 2)
            defer {
                startContinuation?.resume()
                startContinuation = nil
            }
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.15)
            manager.reconfigure(trigger: .rightOption, mode: .hold, doubleTapLockEnabled: true)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            startContinuation?.resume()
            startContinuation = nil
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertEqual(try XCTUnwrap(capturedEffectiveEndUptime), 100.10, accuracy: 1e-6)
        }

        // Subcase C: full reconfigure during an active unlocked hold (> 0.35s, trigger held).
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var capturedEffectiveEndUptime: TimeInterval?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                capturedEffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.40)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.reconfigure(trigger: .rightOption, mode: .hold, doubleTapLockEnabled: true)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertNil(capturedEffectiveEndUptime)

            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
        }

        // Subcase D: full reconfigure while locked preserves active lock and stops cleanly with the new trigger.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(by: 0.10)
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "lock"])
            XCTAssertTrue(manager.isRecordingLocked)

            await clock.advance(by: 0.50)
            manager.reconfigure(trigger: .rightOption, mode: .hold, doubleTapLockEnabled: true)
            await flushCallbacks()
            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "lock"])

            manager.debugSimulateTriggerDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "lock", "end"])
            XCTAssertFalse(manager.isRecordingLocked)
        }
    }

    func testTriggerOnlyReconfigureBetweenNonFnTriggersRetiresAndPreservesSessions() async throws {
        // 2(a). Trigger-only reconfigure during held Right Option fires onDictationEnd immediately and allows F1 (122).
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var lastEffectiveEndUptime: TimeInterval?

            manager.debugConfigure(trigger: .rightOption, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 61)
            manager.debugSetCurrentKeyState(false, for: 122)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                lastEffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDRightOptionDown()
            await clock.advance(by: 0.30)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.reconfigure(trigger: .custom(keyCode: 122), mode: .hold)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertNil(lastEffectiveEndUptime)

            manager.debugSimulateTriggerKeyDown(keyCode: 122)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end", "start"])

            await clock.advance(by: 0.30)
            manager.debugSimulateTriggerKeyUp(keyCode: 122)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end", "start", "end"])
            XCTAssertNil(lastEffectiveEndUptime)
        }

        // 2(b). Trigger-only reconfigure between custom keys during .gap retires A's capture and B starts a fresh capture.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var lastEffectiveEndUptime: TimeInterval?

            manager.debugConfigure(trigger: .custom(keyCode: 122), mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 122)
            manager.debugSetCurrentKeyState(false, for: 120)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                lastEffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateTriggerKeyDown(keyCode: 122)
            await flushCallbacks()
            await clock.advance(to: 100.10)
            manager.debugSimulateTriggerKeyUp(keyCode: 122)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(to: 100.15)
            manager.reconfigure(trigger: .custom(keyCode: 120), mode: .hold, doubleTapLockEnabled: true)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertEqual(try XCTUnwrap(lastEffectiveEndUptime), 100.10, accuracy: 1e-6)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            await clock.advance(to: 100.20)
            manager.debugSimulateTriggerKeyDown(keyCode: 120)
            await clock.advance(to: 100.28)
            manager.debugSimulateTriggerKeyUp(keyCode: 120)
            await flushCallbacks()
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "end", "start"])
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.51)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end", "start", "end"])
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            XCTAssertEqual(try XCTUnwrap(lastEffectiveEndUptime), 100.28, accuracy: 1e-6)
        }

        // 2(c). Trigger-only reconfigure from lockedStopPending preserves lock without premature end and stops cleanly on F1 (122).
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .rightOption, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 61)
            manager.debugSetCurrentKeyState(false, for: 122)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDRightOptionDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceUp()
            manager.debugSimulateHIDRightOptionUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "lock"])
            XCTAssertTrue(manager.isRecordingLocked)

            await clock.advance(by: 0.20)
            manager.debugSimulateHIDRightOptionDown()
            await flushCallbacks()
            if case .lockedStopPending = manager.gestureState.state {
            } else {
                XCTFail("Expected .lockedStopPending, got \(manager.gestureState.state)")
            }

            manager.reconfigure(trigger: .custom(keyCode: 122), mode: .hold)
            await flushCallbacks()
            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertFalse(manager.gestureState.isTriggerHeld)
            XCTAssertEqual(events, ["start", "lock"])

            manager.debugSimulateTriggerKeyDown(keyCode: 122)
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerKeyUp(keyCode: 122)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "lock", "end"])
            XCTAssertFalse(manager.isRecordingLocked)
        }
    }

    func testLateSecondPressDuringInFlightStartEndsGen1BeforeStartingGen2() async throws {
        // 1. Gap expires while gen-1 onDictationStart is suspended, then Tap 2 presses.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var startCount = 0
            var endCount = 0
            var gen1EffectiveEndUptime: TimeInterval?
            let gen1StartEntered = expectation(description: "gen1 start entered (gap expired)")
            var gen1StartContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                startCount += 1
                let gen = startCount
                events.append("start-\(gen)")
                if gen == 1 {
                    gen1StartEntered.fulfill()
                    await withCheckedContinuation { continuation in
                        gen1StartContinuation = continuation
                    }
                }
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                endCount += 1
                if endCount == 1 {
                    gen1EffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                } else {
                    _ = manager.consumeCaptureEffectiveEndUptime()
                }
                events.append("end-\(endCount)")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [gen1StartEntered], timeout: 2)
            defer {
                gen1StartContinuation?.resume()
                gen1StartContinuation = nil
            }
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.60)
            await flushCallbacks()
            await clock.advance(to: 100.65)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(startCount, 1)
            XCTAssertEqual(events, ["start-1"])

            gen1StartContinuation?.resume()
            gen1StartContinuation = nil
            await flushCallbacks()
            XCTAssertEqual(events, ["start-1", "end-1", "start-2"])
            XCTAssertEqual(try XCTUnwrap(gen1EffectiveEndUptime), 100.10, accuracy: 1e-6)

            await clock.advance(to: 101.05)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["start-1", "end-1", "start-2", "end-2"])
        }

        // 2. Late Tap 2 at 100.61 BEFORE gap timer fires while gen-1 onDictationStart is suspended.
        do {
            var currentNow: TimeInterval = 100.0
            let gapClock = TestAsyncClock(startAt: 100.0)
            let releaseClock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await gapClock.sleep(for: $0) },
                releaseConfirmationSleep: { try await releaseClock.sleep(for: $0) },
                now: { currentNow }
            )
            var events: [String] = []
            var startCount = 0
            var endCount = 0
            var gen1EffectiveEndUptime: TimeInterval?
            let gen1StartEntered = expectation(description: "gen1 start entered (late tap 2 before timer)")
            var gen1StartContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                startCount += 1
                let gen = startCount
                events.append("start-\(gen)")
                if gen == 1 {
                    gen1StartEntered.fulfill()
                    await withCheckedContinuation { continuation in
                        gen1StartContinuation = continuation
                    }
                }
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                endCount += 1
                if endCount == 1 {
                    gen1EffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                } else {
                    _ = manager.consumeCaptureEffectiveEndUptime()
                }
                events.append("end-\(endCount)")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [gen1StartEntered], timeout: 2)
            defer {
                gen1StartContinuation?.resume()
                gen1StartContinuation = nil
            }
            currentNow = 100.10
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            // Advance clock past 500ms without firing gap timer yet, then press Tap 2 at 100.61.
            currentNow = 100.61
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(startCount, 1)
            XCTAssertEqual(events, ["start-1"])

            gen1StartContinuation?.resume()
            gen1StartContinuation = nil
            await flushCallbacks()
            XCTAssertEqual(events, ["start-1", "end-1", "start-2"])
            XCTAssertEqual(try XCTUnwrap(gen1EffectiveEndUptime), 100.10, accuracy: 1e-6)

            currentNow = 101.01
            await releaseClock.advance(to: 101.01)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            currentNow = 101.08
            await releaseClock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["start-1", "end-1", "start-2", "end-2"])
        }

        // 3. Ineligible fn+Ctrl at 100.20 while gen-1 onDictationStart is suspended.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var dictationStartCount = 0
            var memoStartCount = 0
            var gen1EffectiveEndUptime: TimeInterval?
            let gen1StartEntered = expectation(description: "gen1 start entered (ineligible fn+Ctrl)")
            var gen1StartContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                dictationStartCount += 1
                events.append("start-\(dictationStartCount)")
                if dictationStartCount == 1 {
                    gen1StartEntered.fulfill()
                    await withCheckedContinuation { continuation in
                        gen1StartContinuation = continuation
                    }
                }
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                gen1EffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end-1")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }
            manager.onMemoStart = {
                memoStartCount += 1
                events.append("start-2")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onMemoEnd = {
                events.append("end-2")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [gen1StartEntered], timeout: 2)
            defer {
                gen1StartContinuation?.resume()
                gen1StartContinuation = nil
            }
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.20)
            manager.debugSimulateHIDControlDown()
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(dictationStartCount, 1)
            XCTAssertEqual(memoStartCount, 0)
            XCTAssertEqual(events, ["start-1"])

            gen1StartContinuation?.resume()
            gen1StartContinuation = nil
            await flushCallbacks()
            XCTAssertEqual(dictationStartCount, 1)
            XCTAssertEqual(memoStartCount, 1)
            XCTAssertEqual(events, ["start-1", "end-1", "start-2"])
            XCTAssertEqual(try XCTUnwrap(gen1EffectiveEndUptime), 100.10, accuracy: 1e-6)

            await clock.advance(to: 100.50)
            manager.debugSimulateHIDFnUp()
            manager.debugSimulateHIDControlUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["start-1", "end-1", "start-2", "end-2"])
        }

        // 4. Gen 1 already started with async onDictationEnd suspended waits for gen-1 end before starting gen 2.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var startCount = 0
            var endCount = 0
            let gen1EndEntered = expectation(description: "gen1 end entered")
            var gen1EndContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                startCount += 1
                events.append("start-\(startCount)")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                endCount += 1
                let currentEnd = endCount
                if currentEnd == 1 {
                    gen1EndEntered.fulfill()
                    await withCheckedContinuation { continuation in
                        gen1EndContinuation = continuation
                    }
                }
                events.append("end-\(currentEnd)")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.60)
            await fulfillment(of: [gen1EndEntered], timeout: 2)
            defer {
                gen1EndContinuation?.resume()
                gen1EndContinuation = nil
            }
            XCTAssertEqual(events, ["start-1"])

            await clock.advance(to: 100.65)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(startCount, 1)
            XCTAssertEqual(events, ["start-1"])

            gen1EndContinuation?.resume()
            gen1EndContinuation = nil
            await flushCallbacks()
            XCTAssertEqual(startCount, 2)
            XCTAssertEqual(events, ["start-1", "end-1", "start-2"])

            await clock.advance(to: 101.05)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["start-1", "end-1", "start-2", "end-2"])
        }
    }

    func testDuplicateHIDAndCGSpaceDuringDoubleTapGapNeverPhantomArmsLock() async {
        for hidFirst in [true, false] {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.05)
            if hidFirst {
                manager.debugSimulateHIDSpaceDown()
                manager.debugSimulateSpaceKeyDown()
                manager.debugSimulateHIDSpaceUp()
                manager.debugSimulateSpaceKeyUp()
            } else {
                manager.debugSimulateSpaceKeyDown()
                manager.debugSimulateHIDSpaceDown()
                manager.debugSimulateSpaceKeyUp()
                manager.debugSimulateHIDSpaceUp()
            }
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "end"])
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            // Pressing plain fn right after (within 250ms grace) never phantom-arms lock.
            await clock.advance(by: 0.05)
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(events.contains("lock"))
            XCTAssertEqual(events, ["start", "end", "start"])

            await clock.advance(by: 0.501)
            await flushCallbacks()
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(events.contains("lock"))
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }
    }

    func testDoubleTapDisabledEndsShortPressAndPlainHoldImmediatelyWithoutGap() async {
        // 1. Non-fn trigger with double-tap disabled ends immediately on short release.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var effectiveEndUptime: TimeInterval?

            manager.debugConfigure(trigger: .rightOption, mode: .hold, doubleTapLockEnabled: false)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                effectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateTriggerDown()
            await flushCallbacks()
            await clock.advance(by: 0.08)
            manager.debugSimulateTriggerUp()
            await flushCallbacks()

            XCTAssertEqual(events, ["start", "end"])
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            XCTAssertNil(effectiveEndUptime)
        }

        // 2. .fn short tap and plain hold with double-tap disabled end after 60 ms confirmation, never waiting 500 ms.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var effectiveEndUptime: TimeInterval?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: false)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                effectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            XCTAssertNil(effectiveEndUptime)

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            await clock.advance(by: 0.30)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end", "start", "end"])
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            XCTAssertNil(effectiveEndUptime)
        }
    }

    func testReconfigurePreservesTap1EffectiveEndUptimeAfterGapEndedDuringInFlightStart() async throws {
        // 1. Gap timer expires while onDictationStart is suspended, then reconfigure runs before start returns.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var capturedStopUptime: TimeInterval?
            var capturedEffectiveEndUptime: TimeInterval?
            let startEntered = expectation(description: "start entered before gap expiry")
            let endCompleted = expectation(description: "end completed after reconfigure")
            var startContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                startEntered.fulfill()
                await withCheckedContinuation { continuation in
                    startContinuation = continuation
                }
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                capturedStopUptime = manager.consumeCaptureStopUptime()
                capturedEffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
                endCompleted.fulfill()
            }

            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [startEntered], timeout: 2)
            defer {
                startContinuation?.resume()
                startContinuation = nil
            }
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            // Gap expires at 100.60 while start is still suspended.
            await clock.advance(to: 100.60)
            await flushCallbacks()
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            await clock.advance(to: 100.65)
            manager.reconfigure(trigger: .rightOption, mode: .hold)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            startContinuation?.resume()
            startContinuation = nil
            await fulfillment(of: [endCompleted], timeout: 2)

            XCTAssertEqual(events, ["start", "end"])
            XCTAssertEqual(try XCTUnwrap(capturedStopUptime), 100.10, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(capturedEffectiveEndUptime), 100.10, accuracy: 1e-6)
        }

        // 2. Intervening "a" key invalidates gap while onDictationStart is suspended, then reconfigure runs before start returns.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var capturedStopUptime: TimeInterval?
            var capturedEffectiveEndUptime: TimeInterval?
            let startEntered = expectation(description: "start entered before key invalidation")
            let endCompleted = expectation(description: "end completed after reconfigure")
            var startContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                startEntered.fulfill()
                await withCheckedContinuation { continuation in
                    startContinuation = continuation
                }
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                capturedStopUptime = manager.consumeCaptureStopUptime()
                capturedEffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
                endCompleted.fulfill()
            }

            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [startEntered], timeout: 2)
            defer {
                startContinuation?.resume()
                startContinuation = nil
            }
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.20)
            manager.debugSimulateOtherKeyDown(keyCode: 0)
            manager.debugSimulateOtherKeyUp(keyCode: 0)
            await flushCallbacks()
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            await clock.advance(to: 100.25)
            manager.reconfigure(trigger: .rightOption, mode: .hold)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            startContinuation?.resume()
            startContinuation = nil
            await fulfillment(of: [endCompleted], timeout: 2)

            XCTAssertEqual(events, ["start", "end"])
            XCTAssertEqual(try XCTUnwrap(capturedStopUptime), 100.10, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(capturedEffectiveEndUptime), 100.10, accuracy: 1e-6)
        }
    }

    func testHoldToToggleReconfigureDuringSuspendedHoldStartSerializesFirstToggleTap() async {
        // 1. Complete toggle tap while gen-1 hold start is suspended, plus async suspended gen-1 end.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var startCount = 0
            var endCount = 0
            let gen1StartEntered = expectation(description: "gen1 hold start entered")
            let gen1EndEntered = expectation(description: "gen1 hold end entered")
            let gen2StartEntered = expectation(description: "gen2 toggle start entered")
            let gen2EndCompleted = expectation(description: "gen2 toggle end completed")
            var gen1StartContinuation: CheckedContinuation<Void, Never>?
            var gen1EndContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                startCount += 1
                let gen = startCount
                events.append("start-\(gen)")
                if gen == 1 {
                    gen1StartEntered.fulfill()
                    await withCheckedContinuation { continuation in
                        gen1StartContinuation = continuation
                    }
                    manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
                } else {
                    manager.syncRecordingState(isActive: true, isLocked: false)
                    gen2StartEntered.fulfill()
                }
            }
            manager.onDictationEnd = {
                endCount += 1
                let gen = endCount
                if gen == 1 {
                    manager.syncRecordingState(isActive: false, isLocked: false, isFinishing: true)
                    gen1EndEntered.fulfill()
                    await withCheckedContinuation { continuation in
                        gen1EndContinuation = continuation
                    }
                    events.append("end-1")
                    manager.syncRecordingState(isActive: false, isLocked: false)
                } else {
                    events.append("end-\(gen)")
                    manager.syncRecordingState(isActive: false, isLocked: false)
                    gen2EndCompleted.fulfill()
                }
            }

            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [gen1StartEntered], timeout: 2)
            defer {
                gen1StartContinuation?.resume()
                gen1StartContinuation = nil
                gen1EndContinuation?.resume()
                gen1EndContinuation = nil
            }

            await clock.advance(to: 100.10)
            manager.reconfigure(trigger: .fn, mode: .toggle)
            await flushCallbacks()

            // First toggle tap happens while gen-1 hold start is still suspended.
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertEqual(startCount, 1)
            XCTAssertEqual(events, ["start-1"])

            gen1StartContinuation?.resume()
            gen1StartContinuation = nil
            await fulfillment(of: [gen1EndEntered], timeout: 2)
            XCTAssertEqual(startCount, 1)
            XCTAssertEqual(events, ["start-1"])

            gen1EndContinuation?.resume()
            gen1EndContinuation = nil
            await fulfillment(of: [gen2StartEntered], timeout: 2)
            XCTAssertEqual(startCount, 2)
            XCTAssertEqual(events, ["start-1", "end-1", "start-2"])

            manager.debugAllowImmediateToggleStop()
            manager.debugExpireToggleTapBounceCooldown()
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await fulfillment(of: [gen2EndCompleted], timeout: 2)
            XCTAssertEqual(events, ["start-1", "end-1", "start-2", "end-2"])
        }

        // 2. Toggle fn-down before gen-1 end syncs inactive and fn-up after still starts toggle dictation.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var startCount = 0
            var endCount = 0
            let gen1StartEntered = expectation(description: "gen1 hold start entered (straddling tap)")
            let gen1EndEntered = expectation(description: "gen1 hold end entered (straddling tap)")
            let gen2StartEntered = expectation(description: "gen2 toggle start entered (straddling tap)")
            var gen1StartContinuation: CheckedContinuation<Void, Never>?
            var gen1EndContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                startCount += 1
                let gen = startCount
                events.append("start-\(gen)")
                if gen == 1 {
                    gen1StartEntered.fulfill()
                    await withCheckedContinuation { continuation in
                        gen1StartContinuation = continuation
                    }
                    manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
                } else {
                    manager.syncRecordingState(isActive: true, isLocked: false)
                    gen2StartEntered.fulfill()
                }
            }
            manager.onDictationEnd = {
                endCount += 1
                if endCount == 1 {
                    manager.syncRecordingState(isActive: false, isLocked: false, isFinishing: true)
                    gen1EndEntered.fulfill()
                    await withCheckedContinuation { continuation in
                        gen1EndContinuation = continuation
                    }
                    events.append("end-1")
                    manager.syncRecordingState(isActive: false, isLocked: false)
                } else {
                    events.append("end-\(endCount)")
                    manager.syncRecordingState(isActive: false, isLocked: false)
                }
            }

            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [gen1StartEntered], timeout: 2)
            defer {
                gen1StartContinuation?.resume()
                gen1StartContinuation = nil
                gen1EndContinuation?.resume()
                gen1EndContinuation = nil
            }

            manager.reconfigure(trigger: .fn, mode: .toggle)
            gen1StartContinuation?.resume()
            gen1StartContinuation = nil
            await fulfillment(of: [gen1EndEntered], timeout: 2)

            manager.debugSimulateHIDFnDown()
            gen1EndContinuation?.resume()
            gen1EndContinuation = nil
            await flushCallbacks()

            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await fulfillment(of: [gen2StartEntered], timeout: 2)
            XCTAssertEqual(startCount, 2)
            XCTAssertEqual(events, ["start-1", "end-1", "start-2"])
        }
    }

    func testThreeSourceSpaceDuringGapExpiresAndRejectsLateAppKitSpaceAfterHIDUp() async {
        // 1. Late AppKit Space-down after HID Space-up carrying the original press timestamp cannot phantom-arm lock.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var lockCount = 0

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                lockCount += 1
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            // Source 1 (HID) consumes bare Space and ends Tap 1; Source 2 (CG) is ignored; HID Space-up records upTimestamp.
            await clock.advance(to: 100.15)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.15)
            manager.debugSimulateSpaceKeyDown(eventUptime: 100.152)
            await clock.advance(to: 100.19)
            manager.debugSimulateHIDSpaceUp(eventUptime: 100.19)
            await flushCallbacks()

            // Source 3 (late AppKit NSEvent monitor) delivers Space-down with the original press hardware timestamps.
            await clock.advance(to: 100.21)
            manager.debugSimulateSpaceKeyDown(eventUptime: 100.15)
            manager.debugSimulateSpaceKeyUp(eventUptime: 100.19)
            await flushCallbacks()

            // Pressing fn right after must not phantom-lock.
            await clock.advance(to: 100.23)
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.501)
            await flushCallbacks()

            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(lockCount, 0)
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }

        // 2. Dropped Space-up does not block a genuinely newer Space+fn chord from locking.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var lockCount = 0

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                lockCount += 1
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.15)
            manager.debugSimulateHIDSpaceDown()
            await flushCallbacks()
            // Space-up dropped!

            await clock.advance(to: 100.35)
            manager.debugSimulateSpaceKeyDown()
            manager.debugSimulateHIDFnDown()
            manager.debugSimulateSpaceKeyUp()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertEqual(lockCount, 1)
            XCTAssertEqual(events, ["start", "end", "start", "lock"])
        }

        // 3. After a dropped Space-up, fn-down followed by a genuinely newer Space press locks normally.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var lockCount = 0

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                lockCount += 1
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.15)
            manager.debugSimulateHIDSpaceDown()
            await flushCallbacks()
            // Space-up dropped!

            await clock.advance(to: 100.20)
            manager.debugSimulateHIDFnDown()
            manager.debugSimulateSpaceKeyDown()
            manager.debugSimulateSpaceKeyUp()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertEqual(lockCount, 1)
            XCTAssertEqual(events, ["start", "end", "start", "lock"])
        }
    }

    func testShortReleaseConfirmationBypassRequiresDoubleTapEnabledAndPhysicalKeyUp() async {
        // 1. doubleTapLockEnabled: true with physical fn still down rescues observed drop at 0.10s.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            await clock.advance(by: 0.10)
            manager.debugSetCurrentKeyState(true, for: 63)
            manager.debugSimulateObservedTriggerDrop()
            await flushCallbacks()

            XCTAssertEqual(events, ["start"])
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        }

        // 2. doubleTapLockEnabled: false with physical fn up enters 60ms confirmation; re-pressing cancels without splitting capture.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: false)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            await clock.advance(by: 0.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            await clock.advance(by: 0.03)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            await clock.advance(by: 0.04)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
        }
    }

    func testTimestampSpaceDeduplicationAcrossLateAppKitCGAndGenuinePresses() async {
        // 1. Late AppKit duplicate at 200 ms -> no lock.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var lockCount = 0

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                lockCount += 1
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(to: 100.15)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.15)
            await clock.advance(to: 100.19)
            manager.debugSimulateHIDSpaceUp(eventUptime: 100.19)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])

            await clock.advance(to: 100.35)
            manager.debugSimulateSpaceKeyDown(eventUptime: 100.15)
            manager.debugSimulateSpaceKeyUp(eventUptime: 100.19)
            await flushCallbacks()

            await clock.advance(to: 100.37)
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.40)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()

            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(lockCount, 0)
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }

        // 2. CG duplicate arriving after the next fn-down -> no lock, and fn release ends the capture.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var lockCount = 0

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                lockCount += 1
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.15)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.15)
            await clock.advance(to: 100.19)
            manager.debugSimulateHIDSpaceUp(eventUptime: 100.19)
            await flushCallbacks()

            await clock.advance(to: 100.25)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end", "start"])

            await clock.advance(to: 100.27)
            manager.debugSimulateSpaceKeyDown(eventUptime: 100.152)
            manager.debugSimulateSpaceKeyUp(eventUptime: 100.192)
            await flushCallbacks()
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(lockCount, 0)

            await clock.advance(to: 100.65)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()

            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(lockCount, 0)
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }

        // 3. Genuine second Space 100 ms after the consumed one, with a newer timestamp, then fn -> locks.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var lockCount = 0

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                lockCount += 1
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.15)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.15)
            await clock.advance(to: 100.19)
            manager.debugSimulateHIDSpaceUp(eventUptime: 100.19)
            await flushCallbacks()

            await clock.advance(to: 100.25)
            manager.debugSimulateSpaceKeyDown(eventUptime: 100.25)
            await clock.advance(to: 100.28)
            manager.debugSimulateSpaceKeyUp(eventUptime: 100.28)
            await clock.advance(to: 100.29)
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertEqual(lockCount, 1)
            XCTAssertEqual(events, ["start", "end", "start", "lock"])
        }

        // 4. HID + CG + AppKit triple -> no lock.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var lockCount = 0

            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                lockCount += 1
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.15)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.150)
            manager.debugSimulateSpaceKeyDown(eventUptime: 100.152)
            await clock.advance(to: 100.19)
            manager.debugSimulateHIDSpaceUp(eventUptime: 100.190)
            manager.debugSimulateSpaceKeyUp(eventUptime: 100.192)
            await flushCallbacks()

            await clock.advance(to: 100.35)
            manager.debugSimulateSpaceKeyDown(eventUptime: 100.154)
            manager.debugSimulateSpaceKeyUp(eventUptime: 100.194)
            await flushCallbacks()

            await clock.advance(to: 100.37)
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.40)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()

            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(lockCount, 0)
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }
    }

    func testConsumedGapSpaceAutorepeatLateCopyAndSecondKeyboardPress() async {
        func makeManager(_ clock: TestAsyncClock) -> HotkeyManager {
            HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
        }
        func wire(_ manager: HotkeyManager, events: @escaping (String) -> Void) {
            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }
        }

        // 1. Space consumed in the gap and kept held; its autorepeat during a
        //    fresh fn hold is the same press -> no lock, fn release ends it.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = makeManager(clock)
            var events: [String] = []
            wire(manager) { events.append($0) }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(to: 100.15)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.15)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])

            await clock.advance(to: 100.30)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            await clock.advance(to: 100.60)
            manager.debugSimulateSpaceKeyDown(eventUptime: 100.60, isAutorepeat: true)
            await clock.advance(to: 100.65)
            manager.debugSimulateSpaceKeyDown(eventUptime: 100.65, isAutorepeat: true)
            await flushCallbacks()
            XCTAssertFalse(manager.isRecordingLocked)

            await clock.advance(to: 100.70)
            manager.debugSimulateHIDSpaceUp(eventUptime: 100.70)
            await clock.advance(to: 100.80)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()

            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }

        // 2. A copy delivered long after the press still carries the original
        //    press time (sourceUptime), so it dedupes even after a fresh fn-down.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = makeManager(clock)
            var events: [String] = []
            wire(manager) { events.append($0) }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(to: 100.15)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.15)
            await clock.advance(to: 100.19)
            manager.debugSimulateHIDSpaceUp(eventUptime: 100.19)
            await flushCallbacks()

            await clock.advance(to: 106.50)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            manager.debugSimulateSpaceKeyDown(eventUptime: 100.15)
            manager.debugSimulateSpaceKeyUp(eventUptime: 100.19)
            await flushCallbacks()
            XCTAssertFalse(manager.isRecordingLocked)

            await clock.advance(to: 106.90)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()

            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }

        // 3. After the consumed press's release, a new Space on a second
        //    keyboard within 10 ms of the consumed down is a real press -> locks.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = makeManager(clock)
            var events: [String] = []
            wire(manager) { events.append($0) }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(to: 100.150)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.150)
            await clock.advance(to: 100.153)
            manager.debugSimulateHIDSpaceUp(eventUptime: 100.153)
            await flushCallbacks()

            await clock.advance(to: 100.155)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            await clock.advance(to: 100.158)
            manager.debugSimulateSpaceKeyDown(eventUptime: 100.158)
            await flushCallbacks()

            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "end", "start", "lock"])
        }

        // 4. Overlapping presses on two keyboards: A's up (before B's down) must
        //    not be taken as B's release, and B's late copy (original time) must
        //    still dedupe against B -> no lock on a fresh hold.
        do {
            let clock = TestAsyncClock(startAt: 99.90)
            let manager = makeManager(clock)
            var events: [String] = []
            wire(manager) { events.append($0) }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 99.95)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(to: 100.004)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.004) // B, consumed
            await flushCallbacks()
            manager.debugSimulateSpaceKeyUp(eventUptime: 100.000)   // late copy of A's up
            await flushCallbacks()
            await clock.advance(to: 100.05)
            manager.debugSimulateHIDSpaceUp(eventUptime: 100.05)    // B's real up
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])

            await clock.advance(to: 106.0)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            manager.debugSimulateSpaceKeyDown(eventUptime: 100.004) // B's AppKit copy, 6 s late
            manager.debugSimulateSpaceKeyUp(eventUptime: 100.05)
            await flushCallbacks()
            XCTAssertFalse(manager.isRecordingLocked)

            await clock.advance(to: 106.40)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }
    }

    func testSameSourceHIDSpaceCopyWithinExactToleranceAfterUpNeverLocks() async {
        func makeManager(_ clock: TestAsyncClock) -> HotkeyManager {
            HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
        }
        func wire(_ manager: HotkeyManager, onEvent: @escaping (String) -> Void) {
            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                onEvent("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                onEvent("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                onEvent("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }
        }

        // 1. +1 ms same-source HID copy after 1 ms consumed gap Space release must dedupe -> no lock.
        // 2. +2 ms boundary same-source HID copy must also dedupe -> no lock.
        for copyOffset in [0.001, 0.002] {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = makeManager(clock)
            var events: [String] = []
            var lockCount = 0
            wire(manager) { event in
                if event == "lock" {
                    lockCount += 1
                }
                events.append(event)
            }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.100)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

            await clock.advance(to: 100.150)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.150)
            await clock.advance(to: 100.151)
            manager.debugSimulateHIDSpaceUp(eventUptime: 100.151)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])

            await clock.advance(to: 100.152)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.150 + copyOffset)
            await flushCallbacks()
            XCTAssertFalse(manager.isRecordingLocked, "copyOffset=\(copyOffset)")
            XCTAssertEqual(lockCount, 0, "copyOffset=\(copyOffset)")

            await clock.advance(by: 0.400)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.070)
            await flushCallbacks()

            XCTAssertFalse(manager.isRecordingLocked, "copyOffset=\(copyOffset)")
            XCTAssertEqual(lockCount, 0, "copyOffset=\(copyOffset)")
            XCTAssertEqual(events, ["start", "end", "start", "end"], "copyOffset=\(copyOffset)")
        }

        // 3. Contrast: +3 ms same-source HID Space down after release is outside 2 ms tolerance -> locks.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = makeManager(clock)
            var events: [String] = []
            var lockCount = 0
            wire(manager) { event in
                if event == "lock" {
                    lockCount += 1
                }
                events.append(event)
            }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.100)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.150)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.150)
            await clock.advance(to: 100.151)
            manager.debugSimulateHIDSpaceUp(eventUptime: 100.151)
            await flushCallbacks()

            await clock.advance(to: 100.152)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            await clock.advance(to: 100.153)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.153)
            await flushCallbacks()

            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertEqual(lockCount, 1)
            XCTAssertEqual(events, ["start", "end", "start", "lock"])
        }
    }

    func testDelayedSpaceCopyPredatingLockUpDoesNotStopWhileNewerSpaceStops() async {
        for trigger in [HotkeyTrigger.fn, .rightOption] {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var endCount = 0

            manager.debugConfigure(trigger: trigger, mode: .hold, holdToTalkLockEnabled: true, doubleTapLockEnabled: false)
            if trigger == .fn {
                manager.debugSetCurrentKeyState(false, for: 63)
                manager.debugSetCurrentKeyState(false, for: 0xB3)
            } else {
                manager.debugSetCurrentKeyState(false, for: 61)
            }
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                endCount += 1
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            if trigger == .fn {
                manager.debugSimulateHIDFnDown()
            } else {
                manager.debugSimulateHIDRightOptionDown()
            }
            await drainCaptureQueue(manager)
            XCTAssertEqual(events, ["start"])

            // HID Space down locks, HID Space up releases while trigger remains held.
            await clock.advance(to: 100.150)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.150)
            await drainCaptureQueue(manager)
            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "lock"])

            await clock.advance(to: 100.190)
            manager.debugSimulateHIDSpaceUp(eventUptime: 100.190)
            await drainCaptureQueue(manager)

            // Delayed CG and AppKit copies stamped before 100.190 must not stop the locked recording.
            let flags: CGEventFlags = trigger == .fn ? .maskSecondaryFn : .maskAlternate
            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: 49, flags: flags, eventUptime: 100.150)
            manager.debugSimulateRawEvent(eventType: .keyUp, keyCode: 49, flags: flags, eventUptime: 100.190)
            manager.debugSimulateKeyEvent(type: .keyDown, keyCode: 49, source: .appKit, eventUptime: 100.152)
            manager.debugSimulateKeyEvent(type: .keyUp, keyCode: 49, source: .appKit, eventUptime: 100.190)
            await drainCaptureQueue(manager)
            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertEqual(endCount, 0)
            XCTAssertEqual(events, ["start", "lock"])

            // A genuinely newer Space press while trigger is still held stops the locked capture cleanly.
            await clock.advance(to: 100.250)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.250)
            await clock.advance(to: 100.280)
            manager.debugSimulateHIDSpaceUp(eventUptime: 100.280)
            await drainCaptureQueue(manager)
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(endCount, 1)
            XCTAssertEqual(events, ["start", "lock", "end"])
        }
    }

    func testUnflaggedRepeatSpaceDownWhileLockedDoesNotStopCapture() async {
        func makeManager(_ clock: TestAsyncClock) -> HotkeyManager {
            HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
        }
        func wire(_ manager: HotkeyManager, onEvent: @escaping (String) -> Void) {
            manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                onEvent("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                onEvent("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                onEvent("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }
        }

        // 1. HID path: consumed gap Space held (no up) -> fresh fn hold -> unflagged HID Space downs at +300 ms and +500 ms.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = makeManager(clock)
            var events: [String] = []
            wire(manager) { events.append($0) }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.15)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.15) // consumed in gap, held without up
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])

            await clock.advance(to: 100.30)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()

            await clock.advance(to: 100.45) // +300 ms from consumed gap down -> locks
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.45)
            await flushCallbacks()
            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "end", "start", "lock"])

            await clock.advance(to: 100.65) // +500 ms unflagged repeat while Space is still down -> ignored
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.65)
            await flushCallbacks()
            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "end", "start", "lock"])

            await clock.advance(to: 100.80)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()

            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "end", "start", "lock"])
        }

        // 2. Mixed HID gap + unflagged keyEvent repeats, then Space up and fn+Space stop works cleanly.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = makeManager(clock)
            var events: [String] = []
            wire(manager) { events.append($0) }

            manager.debugSimulateHIDFnDown()
            await clock.advance(to: 100.10)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            await clock.advance(to: 100.15)
            manager.debugSimulateHIDSpaceDown(eventUptime: 100.15)
            await flushCallbacks()

            await clock.advance(to: 100.30)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()

            await clock.advance(to: 100.45)
            manager.debugSimulateSpaceKeyDown(eventUptime: 100.45, isAutorepeat: false)
            await flushCallbacks()
            XCTAssertTrue(manager.isRecordingLocked)

            await clock.advance(to: 100.65)
            manager.debugSimulateSpaceKeyDown(eventUptime: 100.65, isAutorepeat: false)
            await flushCallbacks()
            XCTAssertTrue(manager.isRecordingLocked)

            await clock.advance(to: 100.80)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertTrue(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "end", "start", "lock"])

            await clock.advance(to: 100.85)
            manager.debugSimulateHIDSpaceUp(eventUptime: 100.85)
            await clock.advance(to: 101.00)
            manager.debugSimulateHIDFnDown()
            manager.debugSimulateHIDSpaceDown(eventUptime: 101.00)
            await flushCallbacks()

            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertEqual(events, ["start", "end", "start", "lock", "end"])
        }
    }

    func testDoubleTapDisabledShortFnTapInsideCommandGraceFiresStartThenEnd() async throws {
        let clock = TestAsyncClock(startAt: 100.0)
        let manager = HotkeyManager(
            commandChordSleep: { try await clock.sleep(for: $0) },
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var events: [String] = []
        var capturedStopUptime: TimeInterval?
        var capturedEffectiveEndUptime: TimeInterval?

        manager.debugConfigure(trigger: .fn, mode: .hold)
        manager.debugSetCurrentKeyState(false, for: 63)
        manager.debugSetCurrentKeyState(false, for: 0xB3)
        manager.onCommandToggle = {}
        manager.onDictationStart = {
            events.append("start")
            manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
        }
        manager.onDictationEnd = {
            capturedStopUptime = manager.consumeCaptureStopUptime()
            capturedEffectiveEndUptime = manager.consumeCaptureEffectiveEndUptime()
            events.append("end")
            manager.syncRecordingState(isActive: false, isLocked: false)
        }

        manager.debugSimulateHIDFnDown()
        await flushCallbacks()
        XCTAssertEqual(events, [])

        await clock.advance(to: 100.10)
        manager.debugSimulateHIDFnUp()
        await flushCallbacks()
        XCTAssertEqual(events, [])

        // Release confirmation (60 ms) finishes at 100.16, inside the 250 ms command-chord grace.
        await clock.advance(to: 100.17)
        await flushCallbacks()
        XCTAssertEqual(events, [])
        XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

        // Command-chord grace expires at 100.25 -> fires start then end.
        await clock.advance(to: 100.26)
        await drainCaptureQueue(manager)
        XCTAssertEqual(events, ["start", "end"])
        XCTAssertEqual(try XCTUnwrap(capturedStopUptime), 100.10, accuracy: 1e-6)
        XCTAssertNil(capturedEffectiveEndUptime)
        XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
    }

    func testHoldToToggleFirstTapCompletingWhileRetiredHoldEndFinalizesIsNotDropped() async {
        // Subcase A: reconfigure during suspended hold start, resume start, enter finalizing end, complete full toggle tap before finalizing completes.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var startCount = 0
            var endCount = 0
            let gen1StartEntered = expectation(description: "gen1 hold start entered")
            let gen1EndEntered = expectation(description: "gen1 hold end finalizing")
            let gen2StartEntered = expectation(description: "gen2 toggle start entered")
            let gen2EndCompleted = expectation(description: "gen2 toggle end completed")
            var gen1StartContinuation: CheckedContinuation<Void, Never>?
            var gen1EndContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                startCount += 1
                let gen = startCount
                events.append("start-\(gen)")
                if gen == 1 {
                    gen1StartEntered.fulfill()
                    await withCheckedContinuation { continuation in
                        gen1StartContinuation = continuation
                    }
                    manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
                } else {
                    manager.syncRecordingState(isActive: true, isLocked: false)
                    gen2StartEntered.fulfill()
                }
            }
            manager.onDictationEnd = {
                endCount += 1
                let gen = endCount
                if gen == 1 {
                    manager.syncRecordingState(isActive: false, isLocked: false, isFinishing: true)
                    gen1EndEntered.fulfill()
                    await withCheckedContinuation { continuation in
                        gen1EndContinuation = continuation
                    }
                    events.append("end-1")
                    manager.syncRecordingState(isActive: false, isLocked: false)
                } else {
                    events.append("end-\(gen)")
                    manager.syncRecordingState(isActive: false, isLocked: false)
                    gen2EndCompleted.fulfill()
                }
            }

            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [gen1StartEntered], timeout: 2)
            defer {
                gen1StartContinuation?.resume()
                gen1StartContinuation = nil
                gen1EndContinuation?.resume()
                gen1EndContinuation = nil
            }

            await clock.advance(to: 100.10)
            manager.reconfigure(trigger: .fn, mode: .toggle)
            await flushCallbacks()

            // Resume gen-1 hold start -> enters retired gen-1 end and suspends with isFinishing: true.
            gen1StartContinuation?.resume()
            gen1StartContinuation = nil
            await fulfillment(of: [gen1EndEntered], timeout: 2)
            XCTAssertEqual(startCount, 1)
            XCTAssertEqual(events, ["start-1"])

            // Complete full toggle tap (fn down + fn up) while retired gen-1 end is still finalizing.
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertEqual(startCount, 1)
            XCTAssertEqual(events, ["start-1"])

            gen1EndContinuation?.resume()
            gen1EndContinuation = nil
            await fulfillment(of: [gen2StartEntered], timeout: 2)
            XCTAssertEqual(startCount, 2)
            XCTAssertEqual(events, ["start-1", "end-1", "start-2"])

            manager.debugAllowImmediateToggleStop()
            manager.debugExpireToggleTapBounceCooldown()
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await fulfillment(of: [gen2EndCompleted], timeout: 2)
            XCTAssertEqual(events, ["start-1", "end-1", "start-2", "end-2"])
        }

        // Subcase B: active non-suspended hold -> reconfigure to toggle -> complete full toggle tap while end is finalizing.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var startCount = 0
            var endCount = 0
            let gen1EndEntered = expectation(description: "active hold end finalizing")
            let gen2StartEntered = expectation(description: "gen2 toggle start entered (active hold)")
            let gen2EndCompleted = expectation(description: "gen2 toggle end completed (active hold)")
            var gen1EndContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                startCount += 1
                let gen = startCount
                events.append("start-\(gen)")
                manager.syncRecordingState(isActive: true, isLocked: false)
                if gen == 2 {
                    gen2StartEntered.fulfill()
                }
            }
            manager.onDictationEnd = {
                endCount += 1
                let gen = endCount
                if gen == 1 {
                    manager.syncRecordingState(isActive: false, isLocked: false, isFinishing: true)
                    gen1EndEntered.fulfill()
                    await withCheckedContinuation { continuation in
                        gen1EndContinuation = continuation
                    }
                    events.append("end-1")
                    manager.syncRecordingState(isActive: false, isLocked: false)
                } else {
                    events.append("end-\(gen)")
                    manager.syncRecordingState(isActive: false, isLocked: false)
                    gen2EndCompleted.fulfill()
                }
            }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(events, ["start-1"])

            await clock.advance(to: 100.20)
            manager.reconfigure(trigger: .fn, mode: .toggle)
            await fulfillment(of: [gen1EndEntered], timeout: 2)
            defer {
                gen1EndContinuation?.resume()
                gen1EndContinuation = nil
            }

            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            XCTAssertEqual(startCount, 1)
            XCTAssertEqual(events, ["start-1"])

            gen1EndContinuation?.resume()
            gen1EndContinuation = nil
            await fulfillment(of: [gen2StartEntered], timeout: 2)
            XCTAssertEqual(startCount, 2)
            XCTAssertEqual(events, ["start-1", "end-1", "start-2"])

            manager.debugAllowImmediateToggleStop()
            manager.debugExpireToggleTapBounceCooldown()
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await fulfillment(of: [gen2EndCompleted], timeout: 2)
            XCTAssertEqual(events, ["start-1", "end-1", "start-2", "end-2"])
        }
    }

    func testHoldToToggleLateInactiveSyncAfterToggleActiveReSyncsAndStopsCleanly() async {
        let clock = TestAsyncClock(startAt: 100.0)
        let manager = HotkeyManager(
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var events: [String] = []
        var startCount = 0
        var endCount = 0
        var busyStartCount = 0
        var isAppRecording = false
        let gen1StartEntered = expectation(description: "gen1 hold start entered")
        let gen1EndEntered = expectation(description: "gen1 hold end finalizing")
        let gen2StartEntered = expectation(description: "gen2 toggle start entered")
        let gen2EndCompleted = expectation(description: "gen2 toggle end completed")
        var gen1StartContinuation: CheckedContinuation<Void, Never>?
        var gen1EndContinuation: CheckedContinuation<Void, Never>?

        manager.debugConfigure(trigger: .fn, mode: .hold)
        manager.debugSetCurrentKeyState(false, for: 63)
        manager.debugSetCurrentKeyState(false, for: 0xB3)
        manager.onDictationStart = {
            if isAppRecording {
                busyStartCount += 1
                events.append("busyStart")
                manager.syncRecordingState(isActive: true, isLocked: false, startRejected: true)
                return
            }
            isAppRecording = true
            startCount += 1
            let gen = startCount
            events.append("start-\(gen)")
            if gen == 1 {
                gen1StartEntered.fulfill()
                await withCheckedContinuation { continuation in
                    gen1StartContinuation = continuation
                }
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            } else {
                manager.syncRecordingState(isActive: true, isLocked: false)
                gen2StartEntered.fulfill()
            }
        }
        manager.onDictationEnd = {
            endCount += 1
            let gen = endCount
            if gen == 1 {
                manager.syncRecordingState(isActive: false, isLocked: false, isFinishing: true)
                gen1EndEntered.fulfill()
                await withCheckedContinuation { continuation in
                    gen1EndContinuation = continuation
                }
                isAppRecording = false
                events.append("end-1")
                manager.syncRecordingState(isActive: false, isLocked: false)
            } else {
                isAppRecording = false
                events.append("end-\(gen)")
                manager.syncRecordingState(isActive: false, isLocked: false)
                gen2EndCompleted.fulfill()
            }
        }

        manager.debugSimulateHIDFnDown()
        await fulfillment(of: [gen1StartEntered], timeout: 2)
        defer {
            gen1StartContinuation?.resume()
            gen1StartContinuation = nil
            gen1EndContinuation?.resume()
            gen1EndContinuation = nil
        }

        // Switch hold -> toggle while gen 1 start is suspended (retiring gen 1).
        await clock.advance(to: 100.10)
        manager.reconfigure(trigger: .fn, mode: .toggle)
        await flushCallbacks()

        // Tap toggle while gen 1 is retiring; queues gen 2 behind gen 1's end.
        manager.debugSimulateHIDFnDown()
        await clock.advance(by: 0.08)
        manager.debugSimulateHIDFnUp()
        await flushCallbacks()
        XCTAssertEqual(startCount, 1)

        // Resume gen 1 start -> enters gen 1 end -> finish gen 1 end -> gen 2 toggle starts.
        gen1StartContinuation?.resume()
        gen1StartContinuation = nil
        await fulfillment(of: [gen1EndEntered], timeout: 2)
        gen1EndContinuation?.resume()
        gen1EndContinuation = nil
        await fulfillment(of: [gen2StartEntered], timeout: 2)
        await flushCallbacks()

        XCTAssertEqual(startCount, 2)
        XCTAssertEqual(endCount, 1)
        XCTAssertEqual(events, ["start-1", "end-1", "start-2"])

        // Retired generation's late inactive sync arrives after toggle session is already active.
        manager.syncRecordingState(isActive: false, isLocked: false)
        await flushCallbacks()

        // App re-syncs active toggle session.
        manager.syncRecordingState(isActive: true, isLocked: false)
        await flushCallbacks()

        // Advance past the 0.18s tap bounce cooldown (under 0.65s stop arm delay so we also verify
        // toggleStartActionAt stayed nil) and tap trigger to stop.
        await clock.advance(by: 0.25)
        manager.debugSimulateHIDFnDown()
        await clock.advance(by: 0.08)
        manager.debugSimulateHIDFnUp()
        await fulfillment(of: [gen2EndCompleted], timeout: 2)

        XCTAssertEqual(startCount, 2)
        XCTAssertEqual(endCount, 2)
        XCTAssertEqual(busyStartCount, 0)
        XCTAssertEqual(events, ["start-1", "end-1", "start-2", "end-2"])
    }

    func testSyncRecordingStateAuditCasesAcrossQueuedStartLockedReSyncAndRejectedRetiredHold() async {
        // 1. Non-rejected inactive sync while .start is queued in CaptureCommandQueue does not drop hold, memo, or toggle.
        do {
            let manager = HotkeyManager()
            var events: [String] = []

            manager.debugConfigure(trigger: .rightOption, mode: .hold)
            manager.onDictationStart = {
                events.append("dictStart")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("dictEnd")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }
            manager.onMemoStart = {
                events.append("memoStart")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onMemoEnd = {
                events.append("memoEnd")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateTriggerDown()
            manager.syncRecordingState(isActive: false, isLocked: false)
            await flushCallbacks()
            XCTAssertEqual(events, ["dictStart"])
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["dictStart", "dictEnd"])

            manager.debugSimulateTriggerDown(controlHeld: true)
            manager.syncRecordingState(isActive: false, isLocked: false)
            await flushCallbacks()
            XCTAssertEqual(events, ["dictStart", "dictEnd", "memoStart"])
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["dictStart", "dictEnd", "memoStart", "memoEnd"])

            manager.reconfigure(trigger: .rightOption, mode: .toggle)
            manager.debugSimulateTriggerDown()
            manager.debugSimulateTriggerUp()
            manager.syncRecordingState(isActive: false, isLocked: false)
            await flushCallbacks()
            XCTAssertEqual(events, ["dictStart", "dictEnd", "memoStart", "memoEnd", "dictStart"])
        }

        // 2. Locked dictation & locked memo dropped by stale inactive sync restore locked state on active re-sync.
        do {
            let manager = HotkeyManager()
            var events: [String] = []

            manager.debugConfigure(trigger: .rightOption, mode: .hold)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            await beginLockedDictation(with: manager)
            manager.syncRecordingState(isActive: false, isLocked: false)
            XCTAssertFalse(manager.isRecordingLocked)

            manager.syncRecordingState(isActive: true, isLocked: true)
            XCTAssertTrue(manager.isRecordingLocked)

            manager.debugSimulateTriggerDown()
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "lock", "end"])
            XCTAssertFalse(manager.isRecordingLocked)
        }

        do {
            let manager = HotkeyManager()
            var events: [String] = []

            manager.debugConfigure(trigger: .rightOption, mode: .hold)
            manager.onMemoStart = {
                events.append("memoStart")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onMemoEnd = {
                events.append("memoEnd")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            await beginLockedMemo(with: manager)
            manager.syncRecordingState(isActive: false, isLocked: false)
            XCTAssertFalse(manager.isRecordingLocked)

            manager.syncRecordingState(isActive: true, isLocked: true)
            XCTAssertTrue(manager.isRecordingLocked)

            manager.debugSimulateTriggerDown()
            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["memoStart", "lock", "memoEnd"])
            XCTAssertFalse(manager.isRecordingLocked)
        }

        // 3. Retired hold start rejecting during .ending purges its queued .end before starting the pending toggle tap.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            var startCount = 0
            var endCount = 0
            let gen1StartEntered = expectation(description: "gen1 hold start entered for rejection")
            let gen2StartEntered = expectation(description: "gen2 toggle start entered after rejection")
            let gen2EndCompleted = expectation(description: "gen2 toggle end completed after rejection")
            var gen1StartContinuation: CheckedContinuation<Void, Never>?

            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                startCount += 1
                let gen = startCount
                events.append("start-\(gen)")
                if gen == 1 {
                    gen1StartEntered.fulfill()
                    await withCheckedContinuation { continuation in
                        gen1StartContinuation = continuation
                    }
                    manager.syncRecordingState(isActive: false, isLocked: false, startRejected: true)
                } else {
                    manager.syncRecordingState(isActive: true, isLocked: false)
                    gen2StartEntered.fulfill()
                }
            }
            manager.onDictationEnd = {
                endCount += 1
                events.append("end-\(startCount)")
                manager.syncRecordingState(isActive: false, isLocked: false)
                gen2EndCompleted.fulfill()
            }

            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [gen1StartEntered], timeout: 2)
            defer {
                gen1StartContinuation?.resume()
                gen1StartContinuation = nil
            }

            await clock.advance(to: 100.10)
            manager.reconfigure(trigger: .fn, mode: .toggle)
            await flushCallbacks()

            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()

            gen1StartContinuation?.resume()
            gen1StartContinuation = nil
            await fulfillment(of: [gen2StartEntered], timeout: 2)
            XCTAssertEqual(startCount, 2)
            XCTAssertEqual(endCount, 0)
            XCTAssertEqual(events, ["start-1", "start-2"])

            await clock.advance(by: 0.70)
            manager.debugSimulateHIDFnDown()
            await clock.advance(by: 0.08)
            manager.debugSimulateHIDFnUp()
            await fulfillment(of: [gen2EndCompleted], timeout: 2)
            XCTAssertEqual(endCount, 1)
            XCTAssertEqual(events, ["start-1", "start-2", "end-2"])
        }
    }

    func testOffMainHIDTriggerSetsAndClearsObservedDownStateForDispatchAndSpaceSuppression() {
        let manager = HotkeyManager()
        manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
        manager.debugSetCanSuppressEvents(true)

        manager.debugEvaluateHIDEvent(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 100.00)
        XCTAssertTrue(manager.debugSuppressionHasObservedTriggerDown)

        let letterDuringHold = manager.debugEvaluateTapEvent(
            eventType: .keyDown,
            keyCode: 0,
            flags: [],
            eventUptime: 100.01
        )
        XCTAssertTrue(letterDuringHold.mustDispatch)
        XCTAssertFalse(letterDuringHold.shouldSuppress)

        let shiftFlagsEval = manager.debugEvaluateTapEvent(
            eventType: .flagsChanged,
            keyCode: 56,
            flags: .maskShift,
            eventUptime: 100.02
        )
        XCTAssertTrue(shiftFlagsEval.mustDispatch)
        XCTAssertFalse(shiftFlagsEval.shouldSuppress)
        XCTAssertTrue(manager.debugSuppressionHasObservedTriggerDown)

        let spaceDownEval = manager.debugEvaluateTapEvent(
            eventType: .keyDown,
            keyCode: 49,
            flags: [],
            eventUptime: 100.05
        )
        XCTAssertTrue(spaceDownEval.shouldSuppress)
        let spaceUpEval = manager.debugEvaluateTapEvent(
            eventType: .keyUp,
            keyCode: 49,
            flags: [],
            eventUptime: 100.08
        )
        XCTAssertTrue(spaceUpEval.shouldSuppress)

        manager.debugEvaluateHIDEvent(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 100.10)
        XCTAssertFalse(manager.debugSuppressionHasObservedTriggerDown)

        let letterDuringGap = manager.debugEvaluateTapEvent(
            eventType: .keyDown,
            keyCode: 0,
            flags: [],
            eventUptime: 100.12
        )
        XCTAssertTrue(letterDuringGap.mustDispatch)
        XCTAssertFalse(letterDuringGap.shouldSuppress)

        let spaceDuringGapDown = manager.debugEvaluateTapEvent(
            eventType: .keyDown,
            keyCode: 49,
            flags: [],
            eventUptime: 100.12
        )
        XCTAssertFalse(spaceDuringGapDown.shouldSuppress)
        let spaceDuringGapUp = manager.debugEvaluateTapEvent(
            eventType: .keyUp,
            keyCode: 49,
            flags: [],
            eventUptime: 100.13
        )
        XCTAssertFalse(spaceDuringGapUp.shouldSuppress)

        let letterStillInGap = manager.debugEvaluateTapEvent(
            eventType: .keyDown,
            keyCode: 0,
            flags: [],
            eventUptime: 100.46
        )
        XCTAssertTrue(letterStillInGap.mustDispatch)
        XCTAssertFalse(letterStillInGap.shouldSuppress)

        let letterAfterExpiry = manager.debugEvaluateTapEvent(
            eventType: .keyDown,
            keyCode: 0,
            flags: [],
            eventUptime: 100.61
        )
        XCTAssertFalse(letterAfterExpiry.mustDispatch)
        XCTAssertFalse(letterAfterExpiry.shouldSuppress)
    }

    func testTwoSourceSamePathReleasesOnFirstUpAcrossCustomAndModifierTriggers() async {
        // 1. Non-modifier custom key (F1 = 122): CG raw .keyDown + AppKit .keyDown -> AppKit .keyUp ends hold (shared .customKey).
        do {
            let manager = HotkeyManager()
            var events: [String] = []
            manager.debugConfigure(trigger: .custom(keyCode: 122), mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 122)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: 122, flags: [])
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.debugSimulateKeyEvent(type: .keyDown, keyCode: 122, source: .appKit)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.debugSimulateKeyEvent(type: .keyUp, keyCode: 122, source: .appKit)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
        }

        // 2a. Custom modifier key (Right Command = 54): CG raw .keyDown + AppKit .keyDown -> AppKit .keyUp ends hold (shared .keyEvent).
        do {
            let manager = HotkeyManager()
            var events: [String] = []
            manager.debugConfigure(trigger: .custom(keyCode: 54), mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 54)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: 54, flags: .maskCommand)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.debugSimulateKeyEvent(type: .keyDown, keyCode: 54, source: .appKit)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.debugSimulateKeyEvent(type: .keyUp, keyCode: 54, source: .appKit)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
        }

        // 2b. Custom modifier key (Right Command = 54): CG raw .flagsChanged + AppKit flagsChanged -> AppKit flagsChanged up ends hold (shared .flags).
        do {
            let manager = HotkeyManager()
            var events: [String] = []
            manager.debugConfigure(trigger: .custom(keyCode: 54), mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 54)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            let rightCommandFlags = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x0000_0010)
            manager.debugSimulateRawEvent(eventType: .flagsChanged, keyCode: 54, flags: rightCommandFlags)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            simulateModifierFlagsChanged(manager, keyCode: 54, familyDown: true, deviceKeyCodes: [54])
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            simulateModifierFlagsChanged(manager, keyCode: 54, familyDown: false, deviceKeyCodes: [])
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
        }

        // 3a. fn (63 / 0xB3): CG raw .keyDown + AppKit .keyDown -> AppKit .keyUp ends hold (shared .keyEvent).
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: 63, flags: .maskSecondaryFn)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.debugSimulateKeyEvent(type: .keyDown, keyCode: 63, source: .appKit)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.debugSimulateKeyEvent(type: .keyUp, keyCode: 63, source: .appKit)
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])

            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: 0xB3, flags: .maskSecondaryFn)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end", "start"])

            manager.debugSimulateKeyEvent(type: .keyDown, keyCode: 63, source: .appKit)
            await flushCallbacks()
            manager.debugSimulateKeyEvent(type: .keyUp, keyCode: 63, source: .appKit)
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }

        // 3b. fn (63): CG raw .flagsChanged + AppKit flagsChanged -> AppKit flagsChanged up ends hold (shared .flags).
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateRawEvent(eventType: .flagsChanged, keyCode: 63, flags: .maskSecondaryFn)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
        }

        // 4. rightOption (61): CG raw .keyDown(61) + AppKit .keyDown(61) -> AppKit .keyUp(61) ends hold (shared .keyEvent).
        do {
            let manager = HotkeyManager()
            var events: [String] = []
            manager.debugConfigure(trigger: .rightOption, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 61)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: 61, flags: .maskAlternate)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.debugSimulateKeyEvent(type: .keyDown, keyCode: 61, source: .appKit)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.debugSimulateKeyEvent(type: .keyUp, keyCode: 61, source: .appKit)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
        }
    }

    func testIndependentTriggerSourcesStayActiveUntilAllSourcesRelease() async {
        // 1. fn: HID fn down + Flags fn down -> Flags fn up keeps hold active until HID fn up.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
            await flushCallbacks()
            manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
            await flushCallbacks()
            await clock.advance(by: 0.10)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
        }

        // 2. fn: HID fn down + SystemDefined fn down -> SystemDefined fn up keeps hold active until HID fn up.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            manager.debugSimulateSystemDefinedFn(isDown: true)
            await flushCallbacks()
            manager.debugSimulateSystemDefinedFn(isDown: false)
            await flushCallbacks()
            await clock.advance(by: 0.10)
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
        }

        // 3. rightOption: HID rightOption down + Flags rightOption down -> Flags rightOption up keeps hold active until HID rightOption up.
        do {
            let manager = HotkeyManager()
            var events: [String] = []
            manager.debugConfigure(trigger: .rightOption, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 61)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDRightOptionDown()
            await flushCallbacks()
            simulateModifierFlagsChanged(manager, keyCode: 61, familyDown: true, deviceKeyCodes: [61])
            await flushCallbacks()
            simulateModifierFlagsChanged(manager, keyCode: 61, familyDown: false, deviceKeyCodes: [])
            await flushCallbacks()
            XCTAssertEqual(events, ["start"])

            manager.debugSimulateHIDRightOptionUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end"])
        }
    }

    func testControlMemoChordGroupingAcrossHIDFlagsAndCGAppKit() async {
        // 1. HID control down + Flags control down -> Flags control up keeps control active so fn starts .memo until HID control up.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("dictationStart")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("dictationEnd")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }
            manager.onMemoStart = {
                events.append("memoStart")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onMemoEnd = {
                events.append("memoEnd")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDControlDown()
            manager.debugSimulateFlagsChanged(function: false, shift: false, control: true, keyCode: 59)
            manager.debugSimulateFlagsChanged(function: false, shift: false, control: false, keyCode: 59)

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(events, ["memoStart"])

            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["memoStart", "memoEnd"])

            manager.debugSimulateHIDControlUp()
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(events, ["memoStart", "memoEnd", "dictationStart"])

            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["memoStart", "memoEnd", "dictationStart", "dictationEnd"])
        }

        // 2. CG flagsChanged control down + AppKit flagsChanged control down -> AppKit flagsChanged control up releases control.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("dictationStart")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("dictationEnd")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }
            manager.onMemoStart = {
                events.append("memoStart")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }

            manager.debugSimulateRawEvent(eventType: .flagsChanged, keyCode: 59, flags: .maskControl)
            manager.debugSimulateFlagsChanged(function: false, shift: false, control: true, keyCode: 59)
            manager.debugSimulateFlagsChanged(function: false, shift: false, control: false, keyCode: 59)

            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(events, ["dictationStart"])

            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["dictationStart", "dictationEnd"])
        }
    }

    func testFreshTriggerDownAfterDroppedTriggerUpClearsSuppressNextTriggerUpAndStartsCapture() async {
        // 1. Trigger+Space stop followed by clearObservedTriggerState (dropped up without .up transition):
        //    fresh trigger-down clears suppressNextTriggerUp and immediately starts a new capture.
        do {
            let manager = HotkeyManager()
            var events: [String] = []
            manager.debugConfigure(trigger: .rightOption, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 61)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDRightOptionDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceUp()
            manager.debugSimulateHIDRightOptionUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "lock"])
            XCTAssertTrue(manager.isRecordingLocked)

            manager.debugSimulateHIDRightOptionDown()
            manager.debugSimulateHIDSpaceDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceUp()
            XCTAssertEqual(events, ["start", "lock", "end"])
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertTrue(manager.gestureState.suppressNextTriggerUp)

            manager.clearObservedTriggerState()
            XCTAssertTrue(manager.gestureState.suppressNextTriggerUp)

            manager.debugSimulateHIDRightOptionDown()
            await flushCallbacks()
            XCTAssertFalse(manager.gestureState.suppressNextTriggerUp)
            XCTAssertEqual(events, ["start", "lock", "end", "start"])

            manager.debugSimulateHIDRightOptionUp()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "lock", "end", "start", "end"])
        }

        // 2. Trigger+Space stop followed by debugSimulateObservedTriggerDrop emits .up and allows fresh raw CG capture.
        do {
            let manager = HotkeyManager()
            var events: [String] = []
            manager.debugConfigure(trigger: .rightOption, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 61)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onRecordingLock = {
                events.append("lock")
                manager.syncRecordingState(isActive: true, isLocked: true)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: 61, flags: .maskAlternate)
            await flushCallbacks()
            manager.debugSimulateHIDSpaceDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceUp()
            manager.debugSimulateRawEvent(eventType: .keyUp, keyCode: 61, flags: [])
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "lock"])

            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: 61, flags: .maskAlternate)
            manager.debugSimulateHIDSpaceDown()
            await flushCallbacks()
            manager.debugSimulateHIDSpaceUp()
            XCTAssertEqual(events, ["start", "lock", "end"])
            XCTAssertTrue(manager.gestureState.suppressNextTriggerUp)

            manager.debugSimulateObservedTriggerDrop()
            await flushCallbacks()
            XCTAssertFalse(manager.gestureState.suppressNextTriggerUp)

            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: 61, flags: .maskAlternate)
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "lock", "end", "start"])

            manager.debugSimulateRawEvent(eventType: .keyUp, keyCode: 61, flags: [])
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "lock", "end", "start", "end"])
        }
    }

    func testEscapeWhilePreStartSuspendedEndsRecordingOnceEscapedStartSyncsActiveAcrossModes() async {
        for mode in [DictationMode.dictation, .memo] {
            let manager = HotkeyManager()
            manager.debugConfigure(trigger: .rightOption, mode: .hold)

            var events: [String] = []
            var isRecording = false
            var startCount = 0
            var endCount = 0

            let start1Entered = expectation(description: "start-1 entered (\(mode.rawValue))")
            let end1Completed = expectation(description: "end-1 completed (\(mode.rawValue))")
            let start2Completed = expectation(description: "start-2 completed (\(mode.rawValue))")
            let end2Completed = expectation(description: "end-2 completed (\(mode.rawValue))")
            var start1Continuation: CheckedContinuation<Void, Never>?
            defer {
                start1Continuation?.resume()
                start1Continuation = nil
            }

            let handleStart: @MainActor (DictationMode) async -> Void = { startedMode in
                startCount += 1
                let index = startCount
                events.append("start-\(index):\(startedMode.rawValue)")
                if index == 1 {
                    await withCheckedContinuation { continuation in
                        start1Continuation = continuation
                        start1Entered.fulfill()
                    }
                    isRecording = true
                    manager.syncRecordingState(isActive: true, isLocked: false)
                } else {
                    isRecording = true
                    manager.syncRecordingState(isActive: true, isLocked: false)
                    start2Completed.fulfill()
                }
            }
            let handleEnd: @MainActor (DictationMode) async -> Void = { endedMode in
                endCount += 1
                let index = endCount
                events.append("end-\(index):\(endedMode.rawValue)")
                isRecording = false
                manager.syncRecordingState(isActive: false, isLocked: false)
                if index == 1 {
                    end1Completed.fulfill()
                } else {
                    end2Completed.fulfill()
                }
            }

            manager.onDictationStart = { await handleStart(.dictation) }
            manager.onMemoStart = { await handleStart(.memo) }
            manager.onDictationEnd = { await handleEnd(.dictation) }
            manager.onMemoEnd = { await handleEnd(.memo) }
            manager.onCancel = {
                // Intentionally a no-op because AppState has not set isStartingRecording/isRecording yet.
            }

            manager.debugSimulateTriggerDown(controlHeld: mode == .memo)
            await fulfillment(of: [start1Entered], timeout: 2)

            manager.debugSimulateTriggerUp()
            await flushCallbacks()
            XCTAssertTrue(manager.captureQueue.hasPendingWork(for: 1))

            manager.debugSimulateEscapeKeyDown()
            await flushCallbacks()
            manager.debugSimulateEscapeKeyUp()
            XCTAssertEqual(manager.captureQueue.cancelledInFlightStartMode, mode)
            XCTAssertNil(manager.captureQueue.currentDrainTask)

            start1Continuation?.resume()
            start1Continuation = nil
            await fulfillment(of: [end1Completed], timeout: 2)
            await flushCallbacks()

            XCTAssertFalse(isRecording)
            XCTAssertNil(manager.captureQueue.cancelledInFlightStartMode)
            XCTAssertEqual(events, ["start-1:\(mode.rawValue)", "end-1:\(mode.rawValue)"])

            manager.debugSimulateTriggerDown(controlHeld: mode == .memo)
            await fulfillment(of: [start2Completed], timeout: 2)
            XCTAssertTrue(isRecording)

            manager.debugSimulateTriggerUp()
            await fulfillment(of: [end2Completed], timeout: 2)
            XCTAssertFalse(isRecording)
            XCTAssertEqual(
                events,
                [
                    "start-1:\(mode.rawValue)",
                    "end-1:\(mode.rawValue)",
                    "start-2:\(mode.rawValue)",
                    "end-2:\(mode.rawValue)"
                ]
            )
        }
    }

    func testEscapeCancelsSuspendedStartImmediatelyAndAllowsSubsequentGenerationWithoutBlocking() async {
        let manager = HotkeyManager()
        manager.debugConfigure(trigger: .rightOption, mode: .hold)

        var events: [String] = []
        var startCount = 0
        let start1Entered = expectation(description: "start-1 entered")
        let start1CancelledExpectation = expectation(description: "start-1 cancelled")
        let start2Entered = expectation(description: "start-2 entered")
        let end2Completed = expectation(description: "end-2 completed")
        let start1Gate = TestCancellableGate()
        start1Gate.onEntered = { start1Entered.fulfill() }
        start1Gate.onCancel = { start1CancelledExpectation.fulfill() }
        defer { start1Gate.resume() }

        manager.onDictationStart = {
            startCount += 1
            let index = startCount
            events.append("start-\(index)")
            if index == 1 {
                await start1Gate.suspend()
            } else {
                manager.syncRecordingState(isActive: true, isLocked: false)
                start2Entered.fulfill()
            }
        }
        manager.onDictationEnd = {
            events.append("end-\(startCount)")
            manager.syncRecordingState(isActive: false, isLocked: false)
            end2Completed.fulfill()
        }

        manager.debugSimulateTriggerDown()
        await fulfillment(of: [start1Entered], timeout: 2)

        manager.debugSimulateEscapeKeyDown()
        await fulfillment(of: [start1CancelledExpectation], timeout: 2)
        XCTAssertTrue(start1Gate.wasCancelled)
        manager.debugSimulateEscapeKeyUp()

        manager.debugSimulateTriggerDown()
        await fulfillment(of: [start2Entered], timeout: 2)
        manager.debugSimulateTriggerUp()
        await fulfillment(of: [end2Completed], timeout: 2)

        XCTAssertEqual(events, ["start-1", "start-2", "end-2"])
        XCTAssertEqual(manager.gestureState.nextGeneration, 2)
    }

    func testEscapedStartLateRejectionOrInactiveSyncDoesNotCancelNextRecording() async {
        // Subcase 1: Escaped gen-1 unwinding calls syncRecordingState(startRejected: true) while gen-2 is suspended in onDictationStart.
        do {
            let manager = HotkeyManager()
            manager.debugConfigure(trigger: .rightOption, mode: .hold)

            var events: [String] = []
            var startCount = 0
            let start1Entered = expectation(description: "start-1 entered")
            let start1Unwound = expectation(description: "start-1 unwound")
            let start2Entered = expectation(description: "start-2 entered")
            let start2Completed = expectation(description: "start-2 completed")
            let end2Completed = expectation(description: "end-2 completed")
            var start1Continuation: CheckedContinuation<Void, Never>?
            var start2Continuation: CheckedContinuation<Void, Never>?
            defer {
                start1Continuation?.resume()
                start1Continuation = nil
                start2Continuation?.resume()
                start2Continuation = nil
            }

            manager.onDictationStart = {
                startCount += 1
                let index = startCount
                events.append("start-\(index)")
                if index == 1 {
                    await withCheckedContinuation { continuation in
                        start1Continuation = continuation
                        start1Entered.fulfill()
                    }
                    manager.syncRecordingState(isActive: false, isLocked: false, startRejected: true)
                    start1Unwound.fulfill()
                } else {
                    await withCheckedContinuation { continuation in
                        start2Continuation = continuation
                        start2Entered.fulfill()
                    }
                    manager.syncRecordingState(isActive: true, isLocked: false)
                    start2Completed.fulfill()
                }
            }
            manager.onDictationEnd = {
                events.append("end-\(startCount)")
                manager.syncRecordingState(isActive: false, isLocked: false)
                end2Completed.fulfill()
            }

            manager.debugSimulateTriggerDown()
            await fulfillment(of: [start1Entered], timeout: 2)

            manager.debugSimulateEscapeKeyDown()
            await flushCallbacks()
            manager.debugSimulateEscapeKeyUp()

            manager.debugSimulateTriggerDown()
            await fulfillment(of: [start2Entered], timeout: 2)

            start1Continuation?.resume()
            start1Continuation = nil
            await fulfillment(of: [start1Unwound], timeout: 2)
            await flushCallbacks()
            XCTAssertEqual(manager.gestureState.activeGeneration, 2)

            start2Continuation?.resume()
            start2Continuation = nil
            await fulfillment(of: [start2Completed], timeout: 2)

            manager.debugSimulateTriggerUp()
            await fulfillment(of: [end2Completed], timeout: 2)
            XCTAssertEqual(events, ["start-1", "start-2", "end-2"])
        }

        // Subcase 2: Unstructured child Task from escaped gen-1 calls non-rejected inactive sync while gen-2 is active with executingGeneration == nil.
        do {
            let manager = HotkeyManager()
            manager.debugConfigure(trigger: .rightOption, mode: .hold)

            var events: [String] = []
            var startCount = 0
            let start1TaskEntered = expectation(description: "start-1 task entered")
            let gen1LateSyncDone = expectation(description: "gen-1 late sync done")
            let start2Completed = expectation(description: "start-2 completed")
            let end2Completed = expectation(description: "end-2 completed")
            var gen1TaskContinuation: CheckedContinuation<Void, Never>?
            var gen1Task: Task<Void, Never>?
            defer {
                gen1TaskContinuation?.resume()
                gen1TaskContinuation = nil
                gen1Task?.cancel()
            }

            manager.onDictationStart = {
                startCount += 1
                let index = startCount
                events.append("start-\(index)")
                if index == 1 {
                    gen1Task = Task { @MainActor in
                        await withCheckedContinuation { continuation in
                            gen1TaskContinuation = continuation
                            start1TaskEntered.fulfill()
                        }
                        manager.syncRecordingState(isActive: false, isLocked: false)
                        gen1LateSyncDone.fulfill()
                    }
                } else {
                    manager.syncRecordingState(isActive: true, isLocked: false)
                    start2Completed.fulfill()
                }
            }
            manager.onDictationEnd = {
                events.append("end-\(startCount)")
                manager.syncRecordingState(isActive: false, isLocked: false)
                end2Completed.fulfill()
            }

            manager.debugSimulateTriggerDown()
            await fulfillment(of: [start1TaskEntered], timeout: 2)
            await drainCaptureQueue(manager)

            manager.debugSimulateEscapeKeyDown()
            await flushCallbacks()
            manager.debugSimulateEscapeKeyUp()

            manager.debugSimulateTriggerDown()
            await fulfillment(of: [start2Completed], timeout: 2)
            await drainCaptureQueue(manager)
            XCTAssertNil(manager.captureQueue.executingGeneration)

            gen1TaskContinuation?.resume()
            gen1TaskContinuation = nil
            await fulfillment(of: [gen1LateSyncDone], timeout: 2)
            await flushCallbacks()
            XCTAssertEqual(manager.gestureState.activeGeneration, 2)

            manager.debugSimulateTriggerUp()
            await fulfillment(of: [end2Completed], timeout: 2)
            XCTAssertEqual(events, ["start-1", "start-2", "end-2"])
        }

        // Subcase 3: Gen-2 awaiting fn 250ms command-chord grace survives escaped gen-1 rejection sync.
        do {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                commandChordSleep: { try await clock.sleep(for: $0) },
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)

            var events: [String] = []
            var startCount = 0
            let start1Entered = expectation(description: "fn start-1 entered")
            let start1Unwound = expectation(description: "fn start-1 unwound")
            let start2Completed = expectation(description: "fn start-2 completed")
            let end2Completed = expectation(description: "fn end-2 completed")
            var start1Continuation: CheckedContinuation<Void, Never>?
            var nextSleepExpectation: XCTestExpectation?
            clock.onSleepScheduled = { _ in
                let expectation = nextSleepExpectation
                nextSleepExpectation = nil
                expectation?.fulfill()
            }
            defer {
                start1Continuation?.resume()
                start1Continuation = nil
            }

            manager.onCommandToggle = {}
            manager.onDictationStart = {
                startCount += 1
                let index = startCount
                events.append("start-\(index)")
                if index == 1 {
                    await withCheckedContinuation { continuation in
                        start1Continuation = continuation
                        start1Entered.fulfill()
                    }
                    manager.syncRecordingState(isActive: false, isLocked: false, startRejected: true)
                    start1Unwound.fulfill()
                } else {
                    manager.syncRecordingState(isActive: true, isLocked: false)
                    start2Completed.fulfill()
                }
            }
            manager.onDictationEnd = {
                events.append("end-\(startCount)")
                manager.syncRecordingState(isActive: false, isLocked: false)
                end2Completed.fulfill()
            }

            let grace1Scheduled = expectation(description: "fn grace-1 scheduled")
            nextSleepExpectation = grace1Scheduled
            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [grace1Scheduled], timeout: 2)
            await clock.advance(by: 0.251)
            await fulfillment(of: [start1Entered], timeout: 2)

            manager.debugSimulateEscapeKeyDown()
            await flushCallbacks()
            manager.debugSimulateEscapeKeyUp()

            let grace2Scheduled = expectation(description: "fn grace-2 scheduled")
            nextSleepExpectation = grace2Scheduled
            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [grace2Scheduled], timeout: 2)
            XCTAssertEqual(manager.gestureState.activeGeneration, 2)

            start1Continuation?.resume()
            start1Continuation = nil
            await fulfillment(of: [start1Unwound], timeout: 2)
            await flushCallbacks()
            XCTAssertEqual(manager.gestureState.activeGeneration, 2)
            XCTAssertEqual(events, ["start-1"])

            await clock.advance(by: 0.251)
            await fulfillment(of: [start2Completed], timeout: 2)

            let release2Scheduled = expectation(description: "fn release-2 scheduled")
            nextSleepExpectation = release2Scheduled
            manager.debugSimulateHIDFnUp()
            await fulfillment(of: [release2Scheduled], timeout: 2)
            await clock.advance(by: 0.07)
            await fulfillment(of: [end2Completed], timeout: 2)
            await drainCaptureQueue(manager)
            XCTAssertEqual(events, ["start-1", "start-2", "end-2"])
        }
    }

    func testEscapeDuringPromoteFallbackMemoStartEndsMemoOnceEscapedStartSyncsActive() async {
        let clock = TestAsyncClock(startAt: 100.0)
        let manager = HotkeyManager(
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.debugSetCurrentKeyState(false, for: 61)

        var events: [String] = []
        var isRecording = false
        var memoEndCount = 0

        let dictationStarted = expectation(description: "dictation started")
        let memoStartEntered = expectation(description: "fallback memo start entered")
        let memoEndCompleted = expectation(description: "fallback memo end completed")
        var memoStartContinuation: CheckedContinuation<Void, Never>?
        defer {
            memoStartContinuation?.resume()
            memoStartContinuation = nil
        }

        manager.onDictationStart = {
            events.append("dictation-start")
            manager.syncRecordingState(isActive: true, isLocked: false)
            dictationStarted.fulfill()
        }
        manager.onPromoteDictationToMemo = {
            events.append("promote:false")
            return false
        }
        manager.onMemoStart = {
            events.append("memo-start")
            await withCheckedContinuation { continuation in
                memoStartContinuation = continuation
                memoStartEntered.fulfill()
            }
            isRecording = true
            manager.syncRecordingState(isActive: true, isLocked: false)
        }
        manager.onMemoEnd = {
            memoEndCount += 1
            events.append("memo-end")
            isRecording = false
            manager.syncRecordingState(isActive: false, isLocked: false)
            memoEndCompleted.fulfill()
        }
        manager.onDictationEnd = {
            events.append("dictation-end")
        }
        manager.onCancel = {
            // Intentionally a no-op before AppState marks the fallback memo start active.
        }

        manager.debugSimulateFlagsChanged(
            function: false,
            shift: false,
            control: false,
            option: true,
            keyCode: 61,
            deviceKeyCodes: [61]
        )
        await fulfillment(of: [dictationStarted], timeout: 2)

        await clock.advance(by: 0.020)
        manager.debugSimulateFlagsChanged(
            function: false,
            shift: false,
            control: true,
            option: true,
            keyCode: 59,
            deviceKeyCodes: [59, 61]
        )
        await fulfillment(of: [memoStartEntered], timeout: 2)
        let drain1 = manager.captureQueue.currentDrainTask
        XCTAssertNotNil(drain1)

        manager.debugSimulateEscapeKeyDown()
        await flushCallbacks()
        manager.debugSimulateEscapeKeyUp()
        XCTAssertEqual(manager.captureQueue.cancelledInFlightStartMode, .memo)
        XCTAssertNil(manager.captureQueue.currentDrainTask)

        memoStartContinuation?.resume()
        memoStartContinuation = nil
        await fulfillment(of: [memoEndCompleted], timeout: 2)
        await drain1?.value
        await drainCaptureQueue(manager)

        XCTAssertEqual(memoEndCount, 1)
        XCTAssertFalse(isRecording)
        XCTAssertNil(manager.captureQueue.cancelledInFlightStartMode)
        XCTAssertEqual(events, ["dictation-start", "promote:false", "memo-start", "memo-end"])
    }

    func testCommandGraceDefersUntilPriorEndFinishesAcrossInEndAndDuringGraceCommandChords() async {
        // Subcase 1: fn pressed while end-1 is suspended does not start commandChordSleep;
        // fn+Shift while end-1 is still suspended toggles command and never fires start-2.
        do {
            let commandClock = CommandChordClock()
            let releaseClock = TestAsyncClock(startAt: 100.0)
            var commandSleepCalls = 0
            commandClock.onSleep = { commandSleepCalls += 1 }

            let manager = HotkeyManager(
                commandChordSleep: { await commandClock.sleep(for: $0) },
                doubleTapGapSleep: { try await releaseClock.sleep(for: $0) },
                releaseConfirmationSleep: { try await releaseClock.sleep(for: $0) },
                now: { releaseClock.now() }
            )
            defer { commandClock.advance(by: .seconds(1)) }

            var startCount = 0
            var toggleCount = 0
            let start1Completed = expectation(description: "start-1 completed")
            let end1Entered = expectation(description: "end-1 entered")
            let toggled = expectation(description: "command toggled")
            var end1Continuation: CheckedContinuation<Void, Never>?
            defer {
                end1Continuation?.resume()
                end1Continuation = nil
            }

            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                startCount += 1
                manager.syncRecordingState(isActive: true, isLocked: false)
                if startCount == 1 {
                    start1Completed.fulfill()
                }
            }
            manager.onDictationEnd = {
                await withCheckedContinuation { continuation in
                    end1Continuation = continuation
                    end1Entered.fulfill()
                }
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [start1Completed], timeout: 2)

            await releaseClock.advance(by: 0.20)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await releaseClock.advance(by: 0.07)
            await fulfillment(of: [end1Entered], timeout: 2)

            manager.onCommandToggle = {
                toggleCount += 1
                toggled.fulfill()
            }

            manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
            await flushCallbacks()
            XCTAssertEqual(commandSleepCalls, 0)
            XCTAssertNil(commandClock.requestedDuration)
            XCTAssertEqual(startCount, 1)

            manager.debugSimulateFlagsChanged(function: true, shift: true, keyCode: 56)
            await fulfillment(of: [toggled], timeout: 2)
            XCTAssertEqual(toggleCount, 1)

            end1Continuation?.resume()
            end1Continuation = nil
            await flushCallbacks()
            commandClock.advance(by: .milliseconds(300))
            await flushCallbacks()

            XCTAssertEqual(startCount, 1)
            XCTAssertEqual(commandSleepCalls, 0)
            manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
        }

        // Subcase 2: fn pressed while end-1 is suspended waits until end-1 finishes before
        // starting the full 250 ms commandChordSleep; Shift during that grace cancels start-2.
        do {
            let commandClock = CommandChordClock()
            let releaseClock = TestAsyncClock(startAt: 100.0)
            var commandSleepCalls = 0
            let commandSleepStarted = expectation(description: "command grace sleep started")
            commandClock.onSleep = {
                commandSleepCalls += 1
                commandSleepStarted.fulfill()
            }

            let manager = HotkeyManager(
                commandChordSleep: { await commandClock.sleep(for: $0) },
                doubleTapGapSleep: { try await releaseClock.sleep(for: $0) },
                releaseConfirmationSleep: { try await releaseClock.sleep(for: $0) },
                now: { releaseClock.now() }
            )
            defer { commandClock.advance(by: .seconds(1)) }

            var startCount = 0
            var toggleCount = 0
            let start1Completed = expectation(description: "start-1 completed")
            let end1Entered = expectation(description: "end-1 entered")
            let toggled = expectation(description: "command toggled")
            var end1Continuation: CheckedContinuation<Void, Never>?
            defer {
                end1Continuation?.resume()
                end1Continuation = nil
            }

            manager.debugConfigure(trigger: .fn, mode: .hold)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                startCount += 1
                manager.syncRecordingState(isActive: true, isLocked: false)
                if startCount == 1 {
                    start1Completed.fulfill()
                }
            }
            manager.onDictationEnd = {
                await withCheckedContinuation { continuation in
                    end1Continuation = continuation
                    end1Entered.fulfill()
                }
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateHIDFnDown()
            await fulfillment(of: [start1Completed], timeout: 2)

            await releaseClock.advance(by: 0.20)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await releaseClock.advance(by: 0.07)
            await fulfillment(of: [end1Entered], timeout: 2)

            manager.onCommandToggle = {
                toggleCount += 1
                toggled.fulfill()
            }

            manager.debugSimulateFlagsChanged(function: true, shift: false, keyCode: 63)
            await flushCallbacks()
            XCTAssertEqual(commandSleepCalls, 0)
            XCTAssertNil(commandClock.requestedDuration)
            XCTAssertEqual(startCount, 1)

            end1Continuation?.resume()
            end1Continuation = nil
            await fulfillment(of: [commandSleepStarted], timeout: 2)

            XCTAssertEqual(commandSleepCalls, 1)
            XCTAssertEqual(commandClock.requestedDuration, .milliseconds(250))
            XCTAssertEqual(startCount, 1)

            commandClock.advance(by: .milliseconds(200))
            await flushCallbacks()
            XCTAssertEqual(startCount, 1)

            manager.debugSimulateFlagsChanged(function: true, shift: true, keyCode: 56)
            await fulfillment(of: [toggled], timeout: 2)
            XCTAssertEqual(toggleCount, 1)

            commandClock.advance(by: .milliseconds(100))
            await flushCallbacks()
            XCTAssertEqual(startCount, 1)
            manager.debugSimulateFlagsChanged(function: false, shift: false, keyCode: 63)
        }
    }

    func testEscapeClearsOffMainDoubleTapWindowDeadlineEvenWhenIdle() async {
        let clock = TestAsyncClock(startAt: 100.0)
        let manager = HotkeyManager(now: { clock.now() })
        manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)

        _ = manager.debugEvaluateTapEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: .maskSecondaryFn,
            eventUptime: 100.00
        )
        _ = manager.debugEvaluateTapEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: [],
            eventUptime: 100.08
        )

        XCTAssertEqual(manager.gestureState.state, .idle(spaceChordArm: .none))
        XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

        manager.debugSimulateEscapeKeyDown()
        await flushCallbacks()

        XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        XCTAssertEqual(manager.gestureState.state, .idle(spaceChordArm: .none))
    }

    func testDebugPendingStartTaskResolvesWhenStartFinishesWhileEndSuspendsAndPrefersActiveOrHighestGraceTimer() async throws {
        // 1. Scoped to start completion even when .end(1) is queued and suspends on onDictationEnd.
        do {
            let manager = HotkeyManager()
            manager.debugConfigure(trigger: .rightOption, mode: .hold)

            let start1Entered = expectation(description: "start-1 entered")
            let end1Entered = expectation(description: "end-1 entered")
            var start1Continuation: CheckedContinuation<Void, Never>?
            var end1Continuation: CheckedContinuation<Void, Never>?
            defer {
                start1Continuation?.resume()
                start1Continuation = nil
                end1Continuation?.resume()
                end1Continuation = nil
            }

            manager.onDictationStart = {
                await withCheckedContinuation { continuation in
                    start1Continuation = continuation
                    start1Entered.fulfill()
                }
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                await withCheckedContinuation { continuation in
                    end1Continuation = continuation
                    end1Entered.fulfill()
                }
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            manager.debugSimulateTriggerDown()
            await fulfillment(of: [start1Entered], timeout: 2)

            manager.debugSimulateTriggerUp()
            await flushCallbacks()

            let pendingStart = try XCTUnwrap(manager.debugPendingStartTask)

            start1Continuation?.resume()
            start1Continuation = nil
            await fulfillment(of: [end1Entered], timeout: 2)

            await pendingStart.value
            XCTAssertNil(manager.debugPendingStartTask)

            end1Continuation?.resume()
            end1Continuation = nil
            await manager.captureQueue.currentDrainTask?.value
        }

        // 2. Deterministically prefers activeGeneration, or highest-generation .commandGrace timer otherwise.
        do {
            let manager = HotkeyManager()
            manager.debugConfigure(trigger: .fn, mode: .hold)

            let gate1 = TestCancellableGate()
            let gate2 = TestCancellableGate()
            let gate5 = TestCancellableGate()
            defer {
                gate1.resume()
                gate2.resume()
                gate5.resume()
                manager.timerTasks.removeAll()
            }

            let task1Entered = expectation(description: "task1 entered")
            let task2Entered = expectation(description: "task2 entered")
            let task5Entered = expectation(description: "task5 entered")
            gate1.onEntered = { task1Entered.fulfill() }
            gate2.onEntered = { task2Entered.fulfill() }
            gate5.onEntered = { task5Entered.fulfill() }

            let task1 = Task<Void, Never> { @MainActor in
                await gate1.suspend()
            }
            let task2 = Task<Void, Never> { @MainActor in
                await gate2.suspend()
            }
            let task5 = Task<Void, Never> { @MainActor in
                await gate5.suspend()
            }
            await fulfillment(of: [task1Entered, task2Entered, task5Entered], timeout: 2)

            manager.timerTasks[.commandGrace(generation: 2)] = (id: UUID(), task: task2)
            manager.timerTasks[.commandGrace(generation: 5)] = (id: UUID(), task: task5)
            manager.timerTasks[.commandGrace(generation: 1)] = (id: UUID(), task: task1)

            // With activeGeneration == 2, returns generation 2's task even though generation 5 exists.
            manager.gestureState.state = .hold(
                generation: 2,
                triggerDownAt: 100.0,
                startPhase: .awaitingCommandGrace,
                holdStartUptime: 100.0,
                releaseConfirmationPending: false
            )
            let activeMatch = try XCTUnwrap(manager.debugPendingStartTask)
            gate2.resume()
            await activeMatch.value

            // With activeGeneration == nil, falls back to the highest-generation .commandGrace timer (5).
            manager.gestureState.state = .idle(spaceChordArm: .none)
            let highestMatch = try XCTUnwrap(manager.debugPendingStartTask)
            gate5.resume()
            await highestMatch.value

            gate1.resume()
            await task1.value
            manager.timerTasks.removeAll()
        }
    }

    private func beginLockedDictation(with manager: HotkeyManager) async {
        manager.debugSimulateTriggerDown()
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)
        manager.debugSimulateLockChordKeyDown()
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: true)
        manager.debugSimulateLockChordKeyUp()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertTrue(manager.isRecordingLocked)
    }

    private func beginLockedMemo(with manager: HotkeyManager) async {
        manager.debugSimulateTriggerDown(controlHeld: true)
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)
        manager.debugSimulateLockChordKeyDown()
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: true)
        manager.debugSimulateLockChordKeyUp()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertTrue(manager.isRecordingLocked)
    }

    private func simulateModifierFlagsChanged(
        _ manager: HotkeyManager,
        keyCode: UInt16,
        familyDown: Bool,
        deviceKeyCodes: Set<UInt16>
    ) {
        manager.debugSimulateFlagsChanged(
            function: false,
            shift: familyDown && (keyCode == 56 || keyCode == 60),
            control: familyDown && (keyCode == 59 || keyCode == 62),
            command: familyDown && (keyCode == 54 || keyCode == 55),
            option: familyDown && (keyCode == 58 || keyCode == 61),
            keyCode: keyCode,
            deviceKeyCodes: deviceKeyCodes
        )
    }

    private func simulateSuppressionFlagsChanged(
        _ manager: HotkeyManager,
        keyCode: UInt16,
        familyDown: Bool,
        deviceKeyCodes: Set<UInt16>
    ) {
        manager.debugSimulateSuppressionFlagsChanged(
            function: false,
            shift: familyDown && (keyCode == 56 || keyCode == 60),
            control: familyDown && (keyCode == 59 || keyCode == 62),
            command: familyDown && (keyCode == 54 || keyCode == 55),
            option: familyDown && (keyCode == 58 || keyCode == 61),
            keyCode: keyCode,
            deviceKeyCodes: deviceKeyCodes
        )
    }

    private func flushCallbacks() async {
        for _ in 0..<4 {
            await Task.yield()
        }
    }

    private func drainCaptureQueue(_ manager: HotkeyManager) async {
        while let drainTask = manager.captureQueue.currentDrainTask {
            await drainTask.value
        }
    }

    private func waitForToggleTapRescue() async {
        try? await Task.sleep(for: .milliseconds(650))
        await flushCallbacks()
    }

    func testSourceUptimePreservesHardwareTimestampAndOffMainTriggerDownGuardsStallReleaseRescue() async {
        XCTAssertEqual(
            HotkeyManager.sourceUptime(ofAppKitTimestamp: 99.85, now: 100.0),
            99.85,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            HotkeyManager.sourceUptime(ofAppKitTimestamp: 0, now: 100.0),
            100.0,
            accuracy: 0.0001
        )

        let clock = TestAsyncClock(startAt: 100.0)
        let manager = HotkeyManager(
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var locked = false
        let started = expectation(description: "locked start")
        manager.debugConfigure(trigger: .fn, mode: .hold, holdToTalkLockEnabled: true, doubleTapLockEnabled: true)
        manager.onDictationStart = {
            manager.syncRecordingState(isActive: true, isLocked: false)
            started.fulfill()
        }
        manager.onRecordingLock = {
            locked = true
            manager.syncRecordingState(isActive: true, isLocked: true)
        }

        // Simulate hardware saying FN is currently held (as if Tap 2 already began while Tap 1 UP waited).
        manager.debugSetCurrentKeyState(true, for: 63)
        manager.debugSetCurrentKeyState(false, for: 0xB3)

        // Tap 1 DOWN at 100.000, followed by Tap 1 UP at 100.090 delivered after a 40ms MainActor hitch
        // AND after off-main input already saw Tap 2 DOWN at 100.120.
        manager.handleFlagsChanged(modifierFlags: [.function], keyCode: 63, eventUptime: 100.000)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 100.001)
        await fulfillment(of: [started], timeout: 2)

        await clock.advance(to: 100.130)
        _ = manager.evaluateHIDEvent(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 100.120)
        XCTAssertTrue(manager.spaceChordSuppressionState.hasTriggerDownAfter(100.090))

        // Tap 1 UP at 100.090 clears mirrored .flags FN subkey and is NOT falsely rescued.
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 100.090)
        await flushCallbacks()
        XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

        // Tap 2 DOWN + UP locks cleanly.
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 100.120)
        await clock.advance(to: 100.200)
        manager.debugSetCurrentKeyState(false, for: 63)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 100.200)
        await drainCaptureQueue(manager)
        await flushCallbacks()

        XCTAssertTrue(locked)
    }

    func testDoubleTapStopWithPostHIDUpKeyEventEchoNeverReopensAfterEndFinishes() async {
        for fnKeyCode: UInt16 in [63, 0xB3] {
            for echoIsStaleTimestamp in [true, false] {
                let clock = TestAsyncClock(startAt: 100.0)
                let manager = HotkeyManager(
                    commandChordSleep: { try await clock.sleep(for: $0) },
                    doubleTapGapSleep: { try await clock.sleep(for: $0) },
                    releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                    now: { clock.now() }
                )

                var startCount = 0
                var lockCount = 0
                var endCount = 0
                var prepCount = 0
                var prepCancelCount = 0
                let endEntered = expectation(description: "end entered")
                var endContinuation: CheckedContinuation<Void, Never>?
                defer {
                    endContinuation?.resume()
                    endContinuation = nil
                }

                manager.debugConfigure(
                    trigger: .fn,
                    mode: .hold,
                    holdToTalkLockEnabled: true,
                    doubleTapLockEnabled: true
                )
                manager.debugSetCurrentKeyState(false, for: 63)
                manager.debugSetCurrentKeyState(false, for: 0xB3)
                manager.onCapturePreparation = { prepCount += 1 }
                manager.onCapturePreparationCancelled = { prepCancelCount += 1 }
                manager.onDictationStart = {
                    startCount += 1
                    manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
                }
                manager.onRecordingLock = {
                    lockCount += 1
                    manager.syncRecordingState(isActive: true, isLocked: true)
                }
                manager.onDictationEnd = {
                    endCount += 1
                    await withCheckedContinuation { continuation in
                        endContinuation = continuation
                        endEntered.fulfill()
                    }
                    manager.syncRecordingState(isActive: false, isLocked: false)
                }

                func sendHIDFn(isPressed: Bool, uptime: TimeInterval) {
                    _ = manager.evaluateHIDEvent(
                        usagePage: 0xFF,
                        usage: 0x03,
                        intValue: isPressed ? 1 : 0,
                        eventUptime: uptime
                    )
                    manager.handleHIDValue(
                        usagePage: 0xFF,
                        usage: 0x03,
                        intValue: isPressed ? 1 : 0,
                        eventUptime: uptime
                    )
                }

                // Double-tap Fn via HID to start & lock hands-free dictation.
                sendHIDFn(isPressed: true, uptime: 100.000)
                await clock.advance(to: 100.060)
                sendHIDFn(isPressed: false, uptime: 100.060)
                await clock.advance(to: 100.140)
                sendHIDFn(isPressed: true, uptime: 100.140)
                await clock.advance(to: 100.220)
                sendHIDFn(isPressed: false, uptime: 100.220)
                await drainCaptureQueue(manager)
                await flushCallbacks()

                XCTAssertEqual(startCount, 1)
                XCTAssertEqual(lockCount, 1)
                XCTAssertTrue(manager.isRecordingLocked)

                // Tap Fn to stop while transcription/paste (`onDictationEnd`) suspends.
                await clock.advance(to: 110.000)
                sendHIDFn(isPressed: true, uptime: 110.000)
                await clock.advance(to: 110.065)
                sendHIDFn(isPressed: false, uptime: 110.065)
                await fulfillment(of: [endEntered], timeout: 2)

                let prepBeforeEcho = prepCount
                let cancelBeforeEcho = prepCancelCount

                // Stray CG/AppKit keyDown echo arrives 10 ms after HID up, with NO matching keyUp.
                await clock.advance(to: 110.075)
                let echoUptime = echoIsStaleTimestamp ? 110.002 : 110.075
                _ = manager.evaluateTapEvent(
                    eventType: .keyDown,
                    keyCode: fnKeyCode,
                    flags: .maskSecondaryFn,
                    eventUptime: echoUptime
                )
                manager.debugSimulateRawEvent(
                    eventType: .keyDown,
                    keyCode: fnKeyCode,
                    flags: .maskSecondaryFn,
                    eventUptime: echoUptime
                )
                await flushCallbacks()

                XCTAssertFalse(manager.debugSuppressionHasObservedTriggerDown)
                XCTAssertFalse(manager.keyAggregator.isDown(.trigger))
                XCTAssertEqual(prepCount, prepBeforeEcho)
                XCTAssertEqual(prepCancelCount, cancelBeforeEcho)

                // Transcription + paste finishes; advance well past 250 ms commandGrace.
                await clock.advance(to: 111.000)
                endContinuation?.resume()
                endContinuation = nil
                await drainCaptureQueue(manager)
                await clock.advance(by: 0.400)
                await drainCaptureQueue(manager)
                await flushCallbacks()

                XCTAssertEqual(startCount, 1)
                XCTAssertEqual(endCount, 1)
                XCTAssertFalse(manager.debugSuppressionHasObservedTriggerDown)
                XCTAssertFalse(manager.keyAggregator.isDown(.trigger))

                let spaceEval = manager.evaluateTapEvent(
                    eventType: .keyDown,
                    keyCode: 49,
                    flags: [],
                    eventUptime: clock.now()
                )
                XCTAssertFalse(spaceEval.shouldSuppressEvent)
            }
        }
    }

    func testGenuineSecondHIDFnPressDuringSuspendedEndStillRestartsAfterPaste() async {
        let clock = TestAsyncClock(startAt: 100.0)
        let manager = HotkeyManager(
            commandChordSleep: { try await clock.sleep(for: $0) },
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )

        var startCount = 0
        let start2 = expectation(description: "second start fired")
        let end1Entered = expectation(description: "first end entered")
        var end1Continuation: CheckedContinuation<Void, Never>?
        defer {
            end1Continuation?.resume()
            end1Continuation = nil
        }

        manager.debugConfigure(
            trigger: .fn,
            mode: .hold,
            holdToTalkLockEnabled: true,
            doubleTapLockEnabled: true
        )
        manager.debugSetCurrentKeyState(false, for: 63)
        manager.debugSetCurrentKeyState(false, for: 0xB3)
        manager.onDictationStart = {
            startCount += 1
            manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            if startCount == 2 {
                start2.fulfill()
            }
        }
        manager.onRecordingLock = {
            manager.syncRecordingState(isActive: true, isLocked: true)
        }
        manager.onDictationEnd = {
            if startCount == 1 {
                await withCheckedContinuation { continuation in
                    end1Continuation = continuation
                    end1Entered.fulfill()
                }
            }
            manager.syncRecordingState(isActive: false, isLocked: false)
        }

        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 100.000)
        await clock.advance(to: 100.060)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 100.060)
        await clock.advance(to: 100.140)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 100.140)
        await clock.advance(to: 100.220)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 100.220)
        await drainCaptureQueue(manager)

        await clock.advance(to: 105.000)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 105.000)
        await clock.advance(to: 105.065)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 105.065)
        await fulfillment(of: [end1Entered], timeout: 2)

        // Genuine new HID Fn press while paste/end-1 is still in flight.
        await clock.advance(to: 105.120)
        manager.debugSetCurrentKeyState(true, for: 63)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 105.120)
        await flushCallbacks()
        XCTAssertEqual(startCount, 1)

        end1Continuation?.resume()
        end1Continuation = nil
        await clock.advance(by: 0.300)
        await fulfillment(of: [start2], timeout: 2)
        XCTAssertEqual(startCount, 2)

        manager.debugSetCurrentKeyState(false, for: 63)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: clock.now())
        await clock.advance(by: 0.600)
        await drainCaptureQueue(manager)
    }

    func testHIDFnUpClearsMirroredKeyEventAndOffMainSuppressionState() async {
        for fnKeyCode: UInt16 in [63, 0xB3] {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                commandChordSleep: { try await clock.sleep(for: $0) },
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            manager.debugConfigure(
                trigger: .fn,
                mode: .hold,
                holdToTalkLockEnabled: true,
                doubleTapLockEnabled: false
            )
            manager.debugSetCanSuppressEvents(true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            _ = manager.evaluateHIDEvent(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 100.000)
            manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 100.000)
            _ = manager.evaluateTapEvent(eventType: .keyDown, keyCode: fnKeyCode, flags: .maskSecondaryFn, eventUptime: 100.002)
            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: fnKeyCode, flags: .maskSecondaryFn, eventUptime: 100.002)
            await clock.advance(by: 0.300)
            await drainCaptureQueue(manager)
            XCTAssertEqual(events, ["start"])
            XCTAssertTrue(manager.debugSuppressionHasObservedTriggerDown)

            let heldSpaceDown = manager.evaluateTapEvent(
                eventType: .keyDown,
                keyCode: 49,
                flags: .maskSecondaryFn,
                eventUptime: 100.320
            )
            let heldSpaceUp = manager.evaluateTapEvent(
                eventType: .keyUp,
                keyCode: 49,
                flags: .maskSecondaryFn,
                eventUptime: 100.350
            )
            XCTAssertTrue(heldSpaceDown.shouldSuppressEvent)
            XCTAssertTrue(heldSpaceUp.shouldSuppressEvent)

            // HID releases without any matching CG keyUp for 63/0xB3.
            _ = manager.evaluateHIDEvent(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 100.400)
            manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 100.400)
            await clock.advance(by: 0.100)
            await drainCaptureQueue(manager)

            XCTAssertEqual(events, ["start", "end"])
            XCTAssertFalse(manager.keyAggregator.isDown(.trigger))
            XCTAssertFalse(manager.debugSuppressionHasObservedTriggerDown)

            let spaceDown = manager.evaluateTapEvent(
                eventType: .keyDown,
                keyCode: 49,
                flags: [],
                eventUptime: clock.now()
            )
            let spaceUp = manager.evaluateTapEvent(
                eventType: .keyUp,
                keyCode: 49,
                flags: [],
                eventUptime: clock.now() + 0.02
            )
            XCTAssertFalse(spaceDown.shouldSuppressEvent)
            XCTAssertFalse(spaceUp.shouldSuppressEvent)
        }
    }

    func testKeyEventFnFallbackWorksWithoutHIDAndAfterEchoWindowWhenPhysicallyPressed() async {
        let clock = TestAsyncClock(startAt: 100.0)
        let manager = HotkeyManager(
            commandChordSleep: { try await clock.sleep(for: $0) },
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var events: [String] = []
        manager.debugConfigure(
            trigger: .fn,
            mode: .hold,
            holdToTalkLockEnabled: true,
            doubleTapLockEnabled: false
        )
        manager.debugSetCurrentKeyState(false, for: 63)
        manager.debugSetCurrentKeyState(false, for: 0xB3)
        manager.onDictationStart = {
            events.append("start")
            manager.syncRecordingState(isActive: true, isLocked: false)
        }
        manager.onDictationEnd = {
            events.append("end")
            manager.syncRecordingState(isActive: false, isLocked: false)
        }

        // Keyboard 1 uses HID Fn and releases.
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 100.000)
        await clock.advance(by: 0.300)
        await drainCaptureQueue(manager)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 100.350)
        await clock.advance(by: 0.100)
        await drainCaptureQueue(manager)
        XCTAssertEqual(events, ["start", "end"])

        // >150 ms later, a second non-HID keyboard physically holds Fn and sends keyEvent only.
        await clock.advance(to: 100.600)
        manager.debugSetCurrentKeyState(true, for: 63)
        manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: 63, flags: .maskSecondaryFn, eventUptime: 100.600)
        await clock.advance(by: 0.300)
        await drainCaptureQueue(manager)
        XCTAssertEqual(events, ["start", "end", "start"])

        manager.debugSetCurrentKeyState(false, for: 63)
        manager.debugSimulateRawEvent(eventType: .keyUp, keyCode: 63, flags: [], eventUptime: 100.950)
        await clock.advance(by: 0.100)
        await drainCaptureQueue(manager)
        XCTAssertEqual(events, ["start", "end", "start", "end"])
    }

    func testFnKeyEventBoundaryMatchesOffMainAndMainFiltersAcrossColdStartEchoAndSecondKeyboard() async {
        // 1. Cold start (no HID Fn ever observed): both keyCodes 63 and 0xB3 work off-main and on main.
        for fnKeyCode: UInt16 in [63, 0xB3] {
            let clock = TestAsyncClock(startAt: 100.0)
            let manager = HotkeyManager(
                commandChordSleep: { try await clock.sleep(for: $0) },
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            manager.debugConfigure(
                trigger: .fn,
                mode: .hold,
                holdToTalkLockEnabled: true,
                doubleTapLockEnabled: false
            )
            manager.debugSetCanSuppressEvents(true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            _ = manager.evaluateTapEvent(eventType: .keyDown, keyCode: fnKeyCode, flags: .maskSecondaryFn, eventUptime: 100.000)
            XCTAssertTrue(manager.debugSuppressionHasObservedTriggerDown)
            XCTAssertTrue(manager.evaluateTapEvent(eventType: .keyDown, keyCode: 49, flags: .maskSecondaryFn, eventUptime: 100.020).shouldSuppressEvent)
            XCTAssertTrue(manager.evaluateTapEvent(eventType: .keyUp, keyCode: 49, flags: .maskSecondaryFn, eventUptime: 100.040).shouldSuppressEvent)

            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: fnKeyCode, flags: .maskSecondaryFn, eventUptime: 100.000)
            await clock.advance(by: 0.300)
            await drainCaptureQueue(manager)
            XCTAssertEqual(events, ["start"])

            _ = manager.evaluateTapEvent(eventType: .keyUp, keyCode: fnKeyCode, flags: [], eventUptime: 100.350)
            manager.debugSimulateRawEvent(eventType: .keyUp, keyCode: fnKeyCode, flags: [], eventUptime: 100.350)
            await clock.advance(by: 0.100)
            await drainCaptureQueue(manager)
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertFalse(manager.debugSuppressionHasObservedTriggerDown)
        }

        // 2. Post-HID boundaries: release-edge copy (1 ms), delayed echo (151 ms), and 2nd keyboard (< 150 ms while physically down).
        for fnKeyCode: UInt16 in [63, 0xB3] {
            let clock = TestAsyncClock(startAt: 200.0)
            let manager = HotkeyManager(
                commandChordSleep: { try await clock.sleep(for: $0) },
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var events: [String] = []
            manager.debugConfigure(
                trigger: .fn,
                mode: .hold,
                holdToTalkLockEnabled: true,
                doubleTapLockEnabled: false
            )
            manager.debugSetCanSuppressEvents(true)
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                events.append("start")
                manager.syncRecordingState(isActive: true, isLocked: false)
            }
            manager.onDictationEnd = {
                events.append("end")
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            // HID Fn press + release at t = 200.300.
            _ = manager.evaluateHIDEvent(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 200.000)
            manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 200.000)
            await clock.advance(by: 0.300)
            await drainCaptureQueue(manager)
            _ = manager.evaluateHIDEvent(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 200.300)
            manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 200.300)
            await clock.advance(by: 0.100)
            await drainCaptureQueue(manager)
            XCTAssertEqual(events, ["start", "end"])

            // 1 ms release-edge copy is rejected both off-main and on main even if live state momentarily reads true.
            manager.debugSetCurrentKeyState(true, for: fnKeyCode)
            _ = manager.evaluateTapEvent(eventType: .keyDown, keyCode: fnKeyCode, flags: .maskSecondaryFn, eventUptime: 200.301)
            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: fnKeyCode, flags: .maskSecondaryFn, eventUptime: 200.301)
            await clock.advance(by: 0.010)
            XCTAssertFalse(manager.debugSuppressionHasObservedTriggerDown)
            XCTAssertFalse(manager.keyAggregator.isDown(.trigger))
            manager.debugSetCurrentKeyState(false, for: fnKeyCode)

            // 151 ms after HID-up while Fn is physically up: BOTH off-main and main reject it and next Space passes through.
            await clock.advance(to: 200.451)
            _ = manager.evaluateTapEvent(eventType: .keyDown, keyCode: fnKeyCode, flags: .maskSecondaryFn, eventUptime: 200.451)
            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: fnKeyCode, flags: .maskSecondaryFn, eventUptime: 200.451)
            await clock.advance(by: 0.300)
            await drainCaptureQueue(manager)
            XCTAssertFalse(manager.debugSuppressionHasObservedTriggerDown)
            XCTAssertFalse(manager.keyAggregator.isDown(.trigger))
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertFalse(manager.evaluateTapEvent(eventType: .keyDown, keyCode: 49, flags: [], eventUptime: 200.760).shouldSuppressEvent)
            XCTAssertFalse(manager.evaluateTapEvent(eventType: .keyUp, keyCode: 49, flags: [], eventUptime: 200.780).shouldSuppressEvent)

            // Second keyboard presses keyEvent-only Fn INSIDE the 150 ms window (80 ms after a fresh HID-up, past 60 ms release confirmation) while live state confirms Fn is down.
            await clock.advance(to: 201.000)
            _ = manager.evaluateHIDEvent(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 201.000)
            manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 201.000)
            await clock.advance(by: 0.300)
            await drainCaptureQueue(manager)
            _ = manager.evaluateHIDEvent(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 201.300)
            manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 201.300)
            await clock.advance(by: 0.080)
            await drainCaptureQueue(manager)

            manager.debugSetCurrentKeyState(true, for: fnKeyCode)
            _ = manager.evaluateTapEvent(eventType: .keyDown, keyCode: fnKeyCode, flags: .maskSecondaryFn, eventUptime: 201.380)
            XCTAssertTrue(manager.debugSuppressionHasObservedTriggerDown)
            XCTAssertTrue(manager.evaluateTapEvent(eventType: .keyDown, keyCode: 49, flags: .maskSecondaryFn, eventUptime: 201.385).shouldSuppressEvent)
            XCTAssertTrue(manager.evaluateTapEvent(eventType: .keyUp, keyCode: 49, flags: .maskSecondaryFn, eventUptime: 201.395).shouldSuppressEvent)

            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: fnKeyCode, flags: .maskSecondaryFn, eventUptime: 201.380)
            await clock.advance(by: 0.300)
            await drainCaptureQueue(manager)
            XCTAssertEqual(events, ["start", "end", "start", "end", "start"])

            manager.debugSetCurrentKeyState(false, for: fnKeyCode)
            _ = manager.evaluateTapEvent(eventType: .keyUp, keyCode: fnKeyCode, flags: [], eventUptime: 201.750)
            manager.debugSimulateRawEvent(eventType: .keyUp, keyCode: fnKeyCode, flags: [], eventUptime: 201.750)
            await clock.advance(by: 0.100)
            await drainCaptureQueue(manager)
            XCTAssertEqual(events, ["start", "end", "start", "end", "start", "end"])
        }
    }

    func testIdleReconfigurePreservingTapModeRetainsCurrentRegistrationGeneration() async throws {
        let clock = TestAsyncClock(startAt: 300.0)
        let manager = HotkeyManager(
            commandChordSleep: { try await clock.sleep(for: $0) },
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var events: [String] = []
        manager.debugConfigure(
            trigger: .fn,
            mode: .hold,
            holdToTalkLockEnabled: true,
            doubleTapLockEnabled: false
        )
        manager.onDictationStart = {
            events.append("start")
            manager.syncRecordingState(isActive: true, isLocked: false)
        }
        manager.onDictationEnd = {
            events.append("end")
            manager.syncRecordingState(isActive: false, isLocked: false)
        }

        // Capture the retained context that an installed passive tap holds across trigger reconfiguration.
        let retainedContext = manager.debugMakeRetainedEventTapContext()
        let initialGeneration = manager.debugRegistrationGeneration
        XCTAssertFalse(manager.debugWantsActiveEventTap)

        manager.reconfigure(
            triggers: [.rightOption],
            mode: .hold,
            holdToTalkLockEnabled: true,
            doubleTapLockEnabled: false
        )
        XCTAssertFalse(manager.debugWantsActiveEventTap)
        XCTAssertNotEqual(manager.debugRegistrationGeneration, initialGeneration)
        XCTAssertEqual(retainedContext.currentRegistrationGeneration(), manager.debugRegistrationGeneration)

        let rightOptionDown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 61, keyDown: true))
        rightOptionDown.type = .flagsChanged
        let descriptor = try XCTUnwrap(SideSpecificModifierKey.descriptor(for: 61))
        rightOptionDown.flags = CGEventFlags(
            rawValue: UInt64(NSEvent.ModifierFlags.option.rawValue) | UInt64(descriptor.deviceMask)
        )
        _ = HotkeyManager.handleEventTapCallback(
            type: .flagsChanged,
            event: rightOptionDown,
            refcon: Unmanaged.passUnretained(retainedContext).toOpaque()
        )
        await flushCallbacks()
        await clock.advance(by: 0.300)
        await drainCaptureQueue(manager)
        XCTAssertEqual(events, ["start"])

        let rightOptionUp = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 61, keyDown: false))
        rightOptionUp.type = .flagsChanged
        rightOptionUp.flags = []
        _ = HotkeyManager.handleEventTapCallback(
            type: .flagsChanged,
            event: rightOptionUp,
            refcon: Unmanaged.passUnretained(retainedContext).toOpaque()
        )
        await flushCallbacks()
        await clock.advance(by: 0.100)
        await drainCaptureQueue(manager)
        XCTAssertEqual(events, ["start", "end"])
    }

    func testOrphanedFnKeyEventCleanupAtCommandGraceAbortsFnOnlyAndPreservesOtherHeldTrigger() async {
        // Case A: Fn-only orphaned .keyEvent 63 aborts before commandGrace expires under both doubleTapLock settings.
        for doubleTapEnabled in [false, true] {
            let clock = TestAsyncClock(startAt: 400.0)
            let manager = HotkeyManager(
                commandChordSleep: { try await clock.sleep(for: $0) },
                doubleTapGapSleep: { try await clock.sleep(for: $0) },
                releaseConfirmationSleep: { try await clock.sleep(for: $0) },
                now: { clock.now() }
            )
            var startCount = 0
            var endCount = 0
            manager.debugConfigure(
                trigger: .fn,
                mode: .hold,
                holdToTalkLockEnabled: true,
                doubleTapLockEnabled: doubleTapEnabled
            )
            manager.onCommandStart = {}
            manager.debugSetCurrentKeyState(false, for: 63)
            manager.debugSetCurrentKeyState(false, for: 0xB3)
            manager.onDictationStart = {
                startCount += 1
                manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
            }
            manager.onDictationEnd = {
                endCount += 1
                manager.syncRecordingState(isActive: false, isLocked: false)
            }

            // Record initial HID cycle so hasObservedHIDFn is true.
            manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 400.000)
            await clock.advance(to: 400.300)
            manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 400.300)
            await clock.advance(to: 401.000)
            await drainCaptureQueue(manager)
            startCount = 0
            endCount = 0

            // Inject .keyEvent 63 down (> 2 ms after HID up) while live state briefly says pressed, then drops before grace expires.
            await clock.advance(to: 402.000)
            manager.debugSetCurrentKeyState(true, for: 63)
            _ = manager.evaluateTapEvent(eventType: .keyDown, keyCode: 63, flags: .maskSecondaryFn, eventUptime: 402.000)
            manager.debugSimulateRawEvent(eventType: .keyDown, keyCode: 63, flags: .maskSecondaryFn, eventUptime: 402.000)
            manager.debugSetCurrentKeyState(false, for: 63)

            await clock.advance(by: 0.400)
            await drainCaptureQueue(manager)
            XCTAssertEqual(startCount, 0)
            XCTAssertEqual(endCount, 0)
            XCTAssertFalse(manager.keyAggregator.isDown(.trigger))
            XCTAssertFalse(manager.debugSuppressionHasObservedTriggerDown)
        }

        // Case B: Co-held Right Option under the same .keyEvent source survives orphaned Fn cleanup and records normally.
        let clock = TestAsyncClock(startAt: 500.0)
        let manager = HotkeyManager(
            commandChordSleep: { try await clock.sleep(for: $0) },
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var startCount = 0
        var endCount = 0
        manager.debugConfigure(
            triggers: [.fn, .rightOption],
            mode: .hold,
            holdToTalkLockEnabled: true,
            doubleTapLockEnabled: true
        )
        manager.onCommandStart = {}
        manager.debugSetCurrentKeyState(false, for: 63)
        manager.debugSetCurrentKeyState(false, for: 0xB3)
        manager.onDictationStart = {
            startCount += 1
            manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
        }
        manager.onDictationEnd = {
            endCount += 1
            manager.syncRecordingState(isActive: false, isLocked: false)
        }

        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 500.000)
        await clock.advance(to: 500.300)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 500.300)
        await clock.advance(to: 501.000)
        await drainCaptureQueue(manager)
        startCount = 0
        endCount = 0

        await clock.advance(to: 502.000)
        manager.debugSetCurrentKeyState(true, for: 63)
        manager.debugSimulateKeyEvent(type: .keyDown, keyCode: 63, source: .keyEvent, eventUptime: 502.000)
        manager.debugSimulateKeyEvent(type: .keyDown, keyCode: 61, source: .keyEvent, eventUptime: 502.010)
        manager.debugSetCurrentKeyState(false, for: 63)

        await clock.advance(by: 0.400)
        await drainCaptureQueue(manager)
        XCTAssertFalse(manager.keyAggregator.isSubKeyDown(.trigger, source: .keyEvent, subKey: 63))
        XCTAssertTrue(manager.keyAggregator.isSubKeyDown(.trigger, source: .keyEvent, subKey: 61))
        XCTAssertEqual(startCount, 1)

        manager.debugSimulateKeyEvent(type: .keyUp, keyCode: 61, source: .keyEvent, eventUptime: 502.500)
        await clock.advance(by: 0.100)
        await drainCaptureQueue(manager)
        XCTAssertEqual(endCount, 1)
        XCTAssertFalse(manager.keyAggregator.isDown(.trigger))
    }
}

/// Advances only when the test requests it, independent of runner load.
@MainActor
private final class CommandChordClock {
    var onSleep: (() -> Void)?
    private(set) var requestedDuration: Duration?
    private var elapsed: Duration = .zero
    private var continuation: CheckedContinuation<Void, Never>?

    func sleep(for duration: Duration) async {
        requestedDuration = duration
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            onSleep?()
        }
    }

    func advance(by duration: Duration) {
        elapsed += duration
        guard let requestedDuration, elapsed >= requestedDuration else { return }
        let pending = continuation
        continuation = nil
        pending?.resume()
    }
}

@MainActor
private final class TestAsyncClock {
    private struct Waiter {
        let id: UUID
        let wakeAt: TimeInterval
        let continuation: CheckedContinuation<Void, Error>
    }

    private(set) var currentTime: TimeInterval
    var onSleepScheduled: ((Duration) -> Void)?
    private var waiters: [Waiter] = []
    private var pendingResumedWaiterIDs: Set<UUID> = []
    private var advanceWaiters: [CheckedContinuation<Void, Never>] = []

    init(startAt: TimeInterval = 100.0) {
        self.currentTime = startAt
    }

    func now() -> TimeInterval { currentTime }

    func sleep(for duration: Duration) async throws {
        let components = duration.components
        let seconds = TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
        let id = UUID()
        let wakeAt = currentTime + seconds
        defer { finishResumedWaiter(id: id) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append(Waiter(id: id, wakeAt: wakeAt, continuation: continuation))
                onSleepScheduled?(duration)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id: id)
            }
        }
    }

    func advance(to targetTime: TimeInterval) async {
        // Yield once so any timer Task spawned synchronously before `advance` registers its waiter first.
        await Task.yield()
        currentTime = targetTime
        while resumeDueWaiters() {
            await waitForPendingResumedWaiters()
            await Task.yield()
        }
    }

    func advance(by delta: TimeInterval) async {
        await advance(to: currentTime + delta)
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func resumeDueWaiters() -> Bool {
        let due = waiters.filter { $0.wakeAt <= currentTime + 1e-9 }
        guard !due.isEmpty else { return false }
        waiters.removeAll { $0.wakeAt <= currentTime + 1e-9 }
        for waiter in due {
            pendingResumedWaiterIDs.insert(waiter.id)
            waiter.continuation.resume()
        }
        return true
    }

    private func finishResumedWaiter(id: UUID) {
        guard pendingResumedWaiterIDs.remove(id) != nil else { return }
        if pendingResumedWaiterIDs.isEmpty {
            let waiting = advanceWaiters
            advanceWaiters.removeAll()
            for continuation in waiting {
                continuation.resume()
            }
        }
    }

    private func waitForPendingResumedWaiters() async {
        while !pendingResumedWaiterIDs.isEmpty {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if pendingResumedWaiterIDs.isEmpty {
                    continuation.resume()
                } else {
                    advanceWaiters.append(continuation)
                }
            }
        }
    }
}

@MainActor
private final class TestCancellableGate {
    var onEntered: (() -> Void)?
    var onCancel: (() -> Void)?
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var wasCancelled = false

    func suspend() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    self.wasCancelled = true
                    let callback = self.onCancel
                    self.onCancel = nil
                    self.onEntered = nil
                    callback?()
                    continuation.resume()
                    return
                }
                self.continuation = continuation
                let entered = self.onEntered
                self.onEntered = nil
                entered?()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    func resume() {
        onCancel = nil
        onEntered = nil
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume()
    }

    private func cancel() {
        wasCancelled = true
        let callback = onCancel
        onCancel = nil
        onEntered = nil
        callback?()
        resume()
    }
}
#endif
