import XCTest
import CoreGraphics
@testable import Resonant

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

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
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

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onCommandStart = { events.append("start") }
        manager.onCommandEnd = { events.append("end") }

        manager.debugSimulateCommandChord(function: true, shift: true)
        await flushCallbacks()
        manager.debugSimulateCommandChord(function: true, shift: false)
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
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

        XCTAssertEqual(events, ["start"])

        manager.debugSetCurrentKeyState(false, for: 63)
        manager.debugSimulateObservedTriggerDrop()
        await flushCallbacks()
        await clock.advance(by: 0.07)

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

        let expiredKeyEval = manager.debugEvaluateTapEvent(
            eventType: .keyDown,
            keyCode: 0,
            flags: [],
            eventUptime: 100.451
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

        let gaps: [TimeInterval] = [0.030, 0.059, 0.150, 0.349]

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

                // Tap 1 (< 0.25s) keeps a single capture open across the gap.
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

    func testDoubleTapGapExpiryEndsSingleCaptureAt351msAndAllowsFreshCapture() async {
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

            // Advancing past 350ms ends Tap 1 BEFORE Tap 2 goes down.
            await clock.advance(by: 0.351)
            XCTAssertEqual(events, ["start", "end"])
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
            XCTAssertFalse(manager.isRecordingLocked)

            press()
            await clock.advance(by: 0.10)
            release()
            await flushCallbacks()
            XCTAssertEqual(events, ["start", "end", "start"])
            XCTAssertFalse(manager.isRecordingLocked)

            await clock.advance(by: 0.351)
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

            await clock.advance(by: 0.351)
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
            await clock.advance(by: 0.351)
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
            await clock.advance(by: 0.351)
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
            await clock.advance(by: 0.351)
            await flushCallbacks()

            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(events.contains("lock"))
            XCTAssertEqual(events, ["start", "end", "start", "end"])
        }
    }

    func testDoubleTapTapThenHoldAndLongFirstTapBehavior() async {
        // 1. Tap 1 (0.10s), gap (0.10s), Tap 2 held 0.251s -> stays active while held and ends on release without locking.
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
            await clock.advance(by: 0.251)

            XCTAssertEqual(events, ["start"])
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            if isRealFn { manager.debugSimulateHIDFnUp() } else { manager.debugSimulateTriggerUp() }
            await flushCallbacks()
            if isRealFn {
                await clock.advance(by: 0.07)
            }

            XCTAssertEqual(events, ["start", "end"])
            XCTAssertFalse(manager.isRecordingLocked)
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)
        }

        // 2. Tap 1 held 0.251s -> never arms 350ms gap timer; ends cleanly after release confirmation.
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
            await clock.advance(by: 0.251)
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
            XCTAssertFalse(scheduledDurations.contains(.milliseconds(350)))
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

        // 3. Disabling during the 350ms gap invalidates the candidate and ends Tap 1 cleanly.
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
            await clock.advance(by: 0.351)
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
        XCTAssertFalse(scheduledDurations.contains(.milliseconds(350)))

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
        // 1. 180ms tap whose gap expires at 100.53 captures stopUptime == 100.18 and effectiveEndUptime == 100.18.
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

            await clock.advance(to: 100.53)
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
            await clock.advance(by: 0.30)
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

        // Subcase C: full reconfigure during an active unlocked hold (> 0.25s, trigger held).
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
            await clock.advance(by: 0.30)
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

            await clock.advance(to: 100.50)
            await flushCallbacks()
            await clock.advance(to: 100.55)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(startCount, 1)
            XCTAssertEqual(events, ["start-1"])

            gen1StartContinuation?.resume()
            gen1StartContinuation = nil
            await flushCallbacks()
            XCTAssertEqual(events, ["start-1", "end-1", "start-2"])
            XCTAssertEqual(try XCTUnwrap(gen1EffectiveEndUptime), 100.10, accuracy: 1e-6)

            await clock.advance(to: 100.85)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            await clock.advance(by: 0.07)
            await flushCallbacks()
            XCTAssertEqual(events, ["start-1", "end-1", "start-2", "end-2"])
        }

        // 2. Late Tap 2 at 100.46 BEFORE gap timer fires while gen-1 onDictationStart is suspended.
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

            // Advance clock past 350ms without firing gap timer yet, then press Tap 2 at 100.46.
            currentNow = 100.46
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(startCount, 1)
            XCTAssertEqual(events, ["start-1"])

            gen1StartContinuation?.resume()
            gen1StartContinuation = nil
            await flushCallbacks()
            XCTAssertEqual(events, ["start-1", "end-1", "start-2"])
            XCTAssertEqual(try XCTUnwrap(gen1EffectiveEndUptime), 100.10, accuracy: 1e-6)

            currentNow = 100.76
            await releaseClock.advance(to: 100.76)
            manager.debugSimulateHIDFnUp()
            await flushCallbacks()
            currentNow = 100.83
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

            await clock.advance(to: 100.50)
            await fulfillment(of: [gen1EndEntered], timeout: 2)
            defer {
                gen1EndContinuation?.resume()
                gen1EndContinuation = nil
            }
            XCTAssertEqual(events, ["start-1"])

            await clock.advance(to: 100.55)
            manager.debugSimulateHIDFnDown()
            await flushCallbacks()
            XCTAssertEqual(startCount, 1)
            XCTAssertEqual(events, ["start-1"])

            gen1EndContinuation?.resume()
            gen1EndContinuation = nil
            await flushCallbacks()
            XCTAssertEqual(startCount, 2)
            XCTAssertEqual(events, ["start-1", "end-1", "start-2"])

            await clock.advance(to: 100.85)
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

            await clock.advance(by: 0.351)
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

        // 2. .fn short tap and plain hold with double-tap disabled end after 60 ms confirmation, never waiting 350 ms.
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

            // Gap expires at 100.45..100.50 while start is still suspended.
            await clock.advance(to: 100.50)
            await flushCallbacks()
            XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

            await clock.advance(to: 100.55)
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
            await clock.advance(by: 0.351)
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
            await clock.advance(by: 0.30)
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

            await clock.advance(to: 100.60)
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
            await clock.advance(by: 0.30)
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

            await clock.advance(to: 106.80)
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
        await flushCallbacks()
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

        let letterAfterExpiry = manager.debugEvaluateTapEvent(
            eventType: .keyDown,
            keyCode: 0,
            flags: [],
            eventUptime: 100.46
        )
        XCTAssertFalse(letterAfterExpiry.mustDispatch)
        XCTAssertFalse(letterAfterExpiry.shouldSuppress)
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

    private func waitForToggleTapRescue() async {
        try? await Task.sleep(for: .milliseconds(650))
        await flushCallbacks()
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

    init(startAt: TimeInterval = 100.0) {
        self.currentTime = startAt
    }

    func now() -> TimeInterval { currentTime }

    func sleep(for duration: Duration) async throws {
        let components = duration.components
        let seconds = TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
        let id = UUID()
        let wakeAt = currentTime + seconds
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
        currentTime = targetTime
        resumeDueWaiters()
        for _ in 0..<4 {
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

    private func resumeDueWaiters() {
        let due = waiters.filter { $0.wakeAt <= currentTime + 1e-9 }
        waiters.removeAll { $0.wakeAt <= currentTime + 1e-9 }
        for waiter in due {
            waiter.continuation.resume()
        }
    }
}
