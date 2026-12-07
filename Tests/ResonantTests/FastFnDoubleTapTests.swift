import AppKit
import CoreGraphics
import XCTest
@testable import Resonant

@MainActor
final class FastFnDoubleTapTests: XCTestCase {

    @MainActor
    private final class ManualClock {
        private var current: TimeInterval
        private var waiters: [(id: UUID, deadline: TimeInterval, continuation: CheckedContinuation<Void, Error>)] = []

        init(startAt: TimeInterval) {
            self.current = startAt
        }

        func now() -> TimeInterval { current }

        func sleep(for duration: Duration) async throws {
            let comps = duration.components
            let seconds = Double(comps.seconds) + Double(comps.attoseconds) / 1e18
            let deadline = current + seconds
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    waiters.append((id: waiterID, deadline: deadline, continuation: cont))
                }
            } onCancel: {
                Task { @MainActor in
                    guard let idx = self.waiters.firstIndex(where: { $0.id == waiterID }) else { return }
                    let removed = self.waiters.remove(at: idx)
                    removed.continuation.resume(throwing: CancellationError())
                }
            }
        }

        func advance(by delta: TimeInterval) async {
            current += delta
            let ready = waiters.filter { $0.deadline <= current }
            waiters.removeAll { $0.deadline <= current }
            for waiter in ready {
                waiter.continuation.resume()
            }
            await Task.yield()
        }
    }

    private func flushCallbacks() async {
        for _ in 0..<4 {
            await Task.yield()
        }
    }

    func testFastFnDoubleTapLocksEvenWhenFlagsChangedLagsBehindHID() async {
        let clock = ManualClock(startAt: 100.0)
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
        manager.onDictationEnd = {
            events.append("end")
            manager.syncRecordingState(isActive: false, isLocked: false)
        }
        manager.onRecordingLock = {
            lockCount += 1
            events.append("lock")
            manager.syncRecordingState(isActive: true, isLocked: true)
        }

        // Tap 1 DOWN: HID arrives, then flagsChanged arrives 2 ms later.
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 100.000)
        await clock.advance(by: 0.002)
        manager.handleRawEvent(eventType: .flagsChanged, keyCode: 63, flags: .maskSecondaryFn, eventUptime: 100.002)
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        // Tap 1 UP via HID at 45 ms — flagsChanged has NOT delivered Tap 1 UP yet!
        await clock.advance(by: 0.043)
        // Simulate fast finger already landing on Tap 2 by the time MainActor runs Tap 1 UP.
        manager.debugSetCurrentKeyState(true, for: 63)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 100.045)
        await flushCallbacks()
        XCTAssertTrue(manager.debugIsDoubleTapWindowActive, "HID Tap 1 UP must enter double-tap gap despite lagging .flags and live Tap 2 press")

        // Delayed Tap 1 flagsChanged DOWN (pre-release timestamp) arrives late — must be ignored.
        manager.handleRawEvent(eventType: .flagsChanged, keyCode: 63, flags: .maskSecondaryFn, eventUptime: 100.010)
        XCTAssertTrue(manager.debugIsDoubleTapWindowActive, "Stale pre-release flagsChanged DOWN must not abort double-tap gap")

        // Tap 2 DOWN via HID 35 ms later (before Tap 1 flagsChanged UP arrives).
        await clock.advance(by: 0.035)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 100.080)
        // Delayed Tap 1 flagsChanged UP arrives now — must NOT kill Tap 2!
        manager.handleRawEvent(eventType: .flagsChanged, keyCode: 63, flags: [], eventUptime: 100.046)
        await flushCallbacks()

        // Tap 2 UP via HID 45 ms later -> MUST lock hands-free!
        await clock.advance(by: 0.045)
        manager.debugSetCurrentKeyState(false, for: 63)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 100.125)
        await flushCallbacks()

        XCTAssertTrue(manager.isRecordingLocked)
        XCTAssertEqual(lockCount, 1)
        XCTAssertEqual(events, ["start", "lock"])
    }

    func testFlagsOnlyFastDoubleTapUsesEventTimePhysicalState() async {
        let clock = ManualClock(startAt: 200.0)
        let manager = HotkeyManager(
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
        manager.onDictationStart = {
            events.append("start")
            manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
        }
        manager.onRecordingLock = {
            events.append("lock")
            manager.syncRecordingState(isActive: true, isLocked: true)
        }

        // Tap 1 DOWN (flagsChanged only, no HID)
        manager.handleRawEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: .maskSecondaryFn,
            eventUptime: 200.000,
            isTriggerPhysicallyPressedAtEvent: true
        )
        await flushCallbacks()

        // Tap 1 UP: physical key was UP at event time, even though by the time MainActor runs
        // live keyState[63] is already TRUE because Tap 2 landed!
        await clock.advance(by: 0.050)
        manager.debugSetCurrentKeyState(true, for: 63)
        manager.handleRawEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: [],
            eventUptime: 200.050,
            isTriggerPhysicallyPressedAtEvent: false
        )
        await flushCallbacks()
        XCTAssertTrue(manager.debugIsDoubleTapWindowActive)

        // Tap 2 DOWN + UP
        await clock.advance(by: 0.030)
        manager.handleRawEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: .maskSecondaryFn,
            eventUptime: 200.080,
            isTriggerPhysicallyPressedAtEvent: true
        )
        await clock.advance(by: 0.050)
        manager.debugSetCurrentKeyState(false, for: 63)
        manager.handleRawEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: [],
            eventUptime: 200.130,
            isTriggerPhysicallyPressedAtEvent: false
        )
        await flushCallbacks()

        XCTAssertTrue(manager.isRecordingLocked)
        XCTAssertEqual(events, ["start", "lock"])
    }

    func testSpuriousFlagsDropDuringHIDHoldDoesNotInterruptRecording() async {
        let clock = ManualClock(startAt: 300.0)
        let manager = HotkeyManager(
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
        manager.debugSetCurrentKeyState(true, for: 63)
        manager.onDictationStart = {
            events.append("start")
            manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
        }
        manager.onDictationEnd = {
            events.append("end")
            manager.syncRecordingState(isActive: false, isLocked: false)
        }

        // Hold Fn: both HID and flags report down.
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 300.000)
        manager.handleRawEvent(eventType: .flagsChanged, keyCode: 63, flags: .maskSecondaryFn, eventUptime: 300.002)
        await flushCallbacks()

        // Spurious macOS flags drop at 1.0s while physical HID hold stays down.
        await clock.advance(by: 1.0)
        manager.handleRawEvent(eventType: .flagsChanged, keyCode: 63, flags: [], eventUptime: 301.000)
        await clock.advance(by: 0.1)
        await flushCallbacks()
        XCTAssertEqual(events, ["start"], "Spurious flagsChanged drop while HID is held must not end recording")

        // Real HID release at 1.5s ends the hold cleanly after release confirmation.
        await clock.advance(by: 0.4)
        manager.debugSetCurrentKeyState(false, for: 63)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 301.500)
        await flushCallbacks()
        await clock.advance(by: 0.07)
        await flushCallbacks()
        XCTAssertEqual(events, ["start", "end"])
    }

    func testSpaceChordSuppressionStateClearsFlagsMirrorOnHIDRelease() {
        let state = SpaceChordSuppressionState()
        state.updateTriggers([.fn])

        state.observeHIDEvent(usagePage: 0xFF, usage: 0x03, isPressed: true, deviceID: 1, eventUptime: 100.00)
        state.observeEvent(eventType: .flagsChanged, keyCode: 63, flags: .maskSecondaryFn, eventUptime: 100.01)
        XCTAssertTrue(state.anyObservedTriggerDown())

        // Authoritative HID release must clear the lagging flags mirror immediately.
        state.observeHIDEvent(usagePage: 0xFF, usage: 0x03, isPressed: false, deviceID: 1, eventUptime: 100.05)
        XCTAssertFalse(state.anyObservedTriggerDown())
    }

    func testStaleFlagsChangedAfterHIDReleaseDoesNotSuppressBareSpace() {
        let manager = HotkeyManager()
        manager.debugConfigure(trigger: .fn, mode: .hold, holdToTalkLockEnabled: true, doubleTapLockEnabled: true)
        manager.debugSetCanSuppressEvents(true)

        // HID Fn press + release at t=100.00 -> 100.05.
        _ = manager.evaluateHIDEvent(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 100.00, deviceID: 1)
        _ = manager.evaluateHIDEvent(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 100.05, deviceID: 1)
        XCTAssertFalse(manager.spaceChordSuppressionState.anyObservedTriggerDown())

        // Delayed pre-release flagsChanged Fn DOWN (t=100.01 <= 100.05) must NOT re-arm trigger or triggerDownOffMain.
        let staleEval = manager.evaluateTapEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: .maskSecondaryFn,
            eventUptime: 100.01
        )
        XCTAssertFalse(staleEval.triggerBecameDown)
        XCTAssertFalse(manager.spaceChordSuppressionState.anyObservedTriggerDown())

        // Subsequent bare Space must NOT be suppressed.
        let spaceEval = manager.evaluateTapEvent(
            eventType: .keyDown,
            keyCode: 49,
            flags: [],
            eventUptime: 100.06
        )
        XCTAssertFalse(spaceEval.shouldSuppressEvent, "Bare Space after HID Fn release must never be swallowed by stale flagsChanged")
    }

    func testMultiKeyboardHIDReleaseKeepsHoldAliveUntilLastKeyboardReleases() async {
        let clock = ManualClock(startAt: 400.0)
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
        manager.onDictationEnd = {
            events.append("end")
            manager.syncRecordingState(isActive: false, isLocked: false)
        }

        // Press Right Option on keyboard A (deviceID 0x1001) and keyboard B (deviceID 0x2002).
        manager.handleHIDValue(usagePage: 0x07, usage: 0xE6, intValue: 1, eventUptime: 400.00, deviceID: 0x1001)
        manager.handleHIDValue(usagePage: 0x07, usage: 0xE6, intValue: 1, eventUptime: 400.05, deviceID: 0x2002)
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        // Releasing keyboard A must NOT end the hold or enter double-tap gap while keyboard B is still held.
        await clock.advance(by: 0.50)
        manager.handleHIDValue(usagePage: 0x07, usage: 0xE6, intValue: 0, eventUptime: 400.50, deviceID: 0x1001)
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])
        XCTAssertFalse(manager.debugIsDoubleTapWindowActive)

        // Releasing keyboard B (the last keyboard holding Right Option) ends the hold cleanly.
        await clock.advance(by: 0.30)
        manager.handleHIDValue(usagePage: 0x07, usage: 0xE6, intValue: 0, eventUptime: 400.80, deviceID: 0x2002)
        await flushCallbacks()
        XCTAssertEqual(events, ["start", "end"])
    }

    func testStaleKeyDownAfterHIDReleaseDoesNotSuppressBareSpace() {
        let manager = HotkeyManager()
        manager.debugConfigure(trigger: .fn, mode: .hold, holdToTalkLockEnabled: true, doubleTapLockEnabled: true)
        manager.debugSetCanSuppressEvents(true)

        _ = manager.evaluateHIDEvent(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 500.00, deviceID: 1)
        _ = manager.evaluateHIDEvent(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 500.05, deviceID: 1)
        XCTAssertFalse(manager.spaceChordSuppressionState.anyObservedTriggerDown())

        // Stale pre-release keyDown for Fn (63) or Globe (0xB3) must not re-arm trigger or swallow Space.
        let staleKeyDown = manager.evaluateTapEvent(
            eventType: .keyDown,
            keyCode: 63,
            flags: [],
            eventUptime: 500.02
        )
        XCTAssertFalse(staleKeyDown.triggerBecameDown)
        XCTAssertFalse(manager.spaceChordSuppressionState.anyObservedTriggerDown())

        let spaceEval = manager.evaluateTapEvent(
            eventType: .keyDown,
            keyCode: 49,
            flags: [],
            eventUptime: 500.06
        )
        XCTAssertFalse(spaceEval.shouldSuppressEvent)
    }

    func testHIDDeviceRemovalMidHoldReleasesDictationAndSpaceSuppression() async {
        let clock = ManualClock(startAt: 600.0)
        let manager = HotkeyManager(
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .hold, holdToTalkLockEnabled: true, doubleTapLockEnabled: true)
        manager.debugSetCanSuppressEvents(true)
        manager.onDictationStart = {
            events.append("start")
            manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
        }
        manager.onDictationEnd = {
            events.append("end")
            manager.syncRecordingState(isActive: false, isLocked: false)
        }

        // Hold Right Option on external keyboard 0xABCD, then unplug it mid-hold.
        _ = manager.evaluateHIDEvent(usagePage: 0x07, usage: 0xE6, intValue: 1, eventUptime: 600.00, deviceID: 0xABCD)
        manager.handleHIDValue(usagePage: 0x07, usage: 0xE6, intValue: 1, eventUptime: 600.00, deviceID: 0xABCD)
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])
        XCTAssertTrue(manager.spaceChordSuppressionState.anyObservedTriggerDown())

        await clock.advance(by: 0.60)
        manager.spaceChordSuppressionState.observeHIDDeviceRemoved(deviceID: 0xABCD, eventUptime: 600.60)
        manager.handleHIDDeviceRemoved(deviceID: 0xABCD, eventUptime: 600.60)
        await flushCallbacks()

        XCTAssertFalse(manager.spaceChordSuppressionState.anyObservedTriggerDown())
        XCTAssertEqual(events, ["start", "end"])
        let spaceEval = manager.evaluateTapEvent(eventType: .keyDown, keyCode: 49, flags: [], eventUptime: 600.65)
        XCTAssertFalse(spaceEval.shouldSuppressEvent)
    }

    func testDelayedStaleFlagsUpWithResampledSecondPressEntersDoubleTapLock() async {
        let clock = ManualClock(startAt: 700.0)
        let manager = HotkeyManager(
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var events: [String] = []
        var lockCount = 0

        manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
        manager.onDictationStart = {
            events.append("start")
            manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
        }
        manager.onRecordingLock = {
            lockCount += 1
            events.append("lock")
            manager.syncRecordingState(isActive: true, isLocked: true)
        }

        // Tap 1 DOWN at 0 ms.
        manager.handleRawEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: .maskSecondaryFn,
            eventUptime: 700.000,
            isTriggerPhysicallyPressedAtEvent: true
        )
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        // Tap 1 UP happened at 50 ms, but the callback runs at 120 ms (>30 ms stale)
        // when Tap 2 is already down so the callback samples physical == true.
        await clock.advance(by: 0.120)
        manager.handleRawEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: [],
            eventUptime: 700.050,
            isTriggerPhysicallyPressedAtEvent: true
        )
        await flushCallbacks()
        XCTAssertTrue(manager.debugIsDoubleTapWindowActive, "Stale flagsChanged UP must enter double-tap gap even if callback sampled Tap 2 as held")

        // Tap 2 DOWN at 130 ms, then UP at 180 ms -> must lock recording.
        await clock.advance(by: 0.010)
        manager.handleRawEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: .maskSecondaryFn,
            eventUptime: 700.130,
            isTriggerPhysicallyPressedAtEvent: true
        )
        await clock.advance(by: 0.050)
        manager.handleRawEvent(
            eventType: .flagsChanged,
            keyCode: 63,
            flags: [],
            eventUptime: 700.180,
            isTriggerPhysicallyPressedAtEvent: false
        )
        await flushCallbacks()

        XCTAssertTrue(manager.isRecordingLocked)
        XCTAssertEqual(lockCount, 1)
        XCTAssertEqual(events, ["start", "lock"])
    }

    func testCancelClearsStuckHIDKeyboardElementSoSecondKeyboardReleasesCleanly() async {
        let clock = ManualClock(startAt: 800.0)
        let manager = HotkeyManager(
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .hold, holdToTalkLockEnabled: true, doubleTapLockEnabled: true)
        manager.debugSetCanSuppressEvents(true)
        manager.onDictationStart = {
            events.append("start")
            manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
        }
        manager.onDictationEnd = {
            events.append("end")
            manager.syncRecordingState(isActive: false, isLocked: false)
        }
        manager.onCancel = {
            events.append("cancel")
            manager.syncRecordingState(isActive: false, isLocked: false)
        }

        // Keyboard A presses Right Option and loses its release event.
        _ = manager.evaluateHIDEvent(usagePage: 0x07, usage: 0xE6, intValue: 1, eventUptime: 800.00, deviceID: 0x1111)
        manager.handleHIDValue(usagePage: 0x07, usage: 0xE6, intValue: 1, eventUptime: 800.00, deviceID: 0x1111)
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        // User presses Escape to cancel. Stuck HID pressed element from Keyboard A must be cleared.
        manager.handleRawEvent(eventType: .keyDown, keyCode: 53, flags: [], eventUptime: 800.10)
        manager.handleRawEvent(eventType: .keyUp, keyCode: 53, flags: [], eventUptime: 800.15)
        await flushCallbacks()
        XCTAssertEqual(events, ["start", "cancel"])

        // Keyboard B taps Right Option: hold + release must end cleanly without being held by Keyboard A's phantom state.
        await clock.advance(by: 0.60)
        _ = manager.evaluateHIDEvent(usagePage: 0x07, usage: 0xE6, intValue: 1, eventUptime: 800.60, deviceID: 0x2222)
        manager.handleHIDValue(usagePage: 0x07, usage: 0xE6, intValue: 1, eventUptime: 800.60, deviceID: 0x2222)
        await clock.advance(by: 0.60)
        _ = manager.evaluateHIDEvent(usagePage: 0x07, usage: 0xE6, intValue: 0, eventUptime: 801.20, deviceID: 0x2222)
        manager.handleHIDValue(usagePage: 0x07, usage: 0xE6, intValue: 0, eventUptime: 801.20, deviceID: 0x2222)
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "cancel", "start", "end"])
    }

    func testLongHIDFnHoldEndsEvenWhenCGKeyStateLagsTrueAtReleaseConfirmation() async {
        let clock = ManualClock(startAt: 900.0)
        let manager = HotkeyManager(
            doubleTapGapSleep: { try await clock.sleep(for: $0) },
            releaseConfirmationSleep: { try await clock.sleep(for: $0) },
            now: { clock.now() }
        )
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .hold, doubleTapLockEnabled: true)
        manager.debugSetCurrentKeyState(true, for: 63)
        manager.debugSetCurrentKeyState(false, for: 0xB3)
        manager.onDictationStart = {
            events.append("start")
            manager.syncRecordingState(isActive: true, isLocked: manager.isRecordingLocked)
        }
        manager.onDictationEnd = {
            events.append("end")
            manager.syncRecordingState(isActive: false, isLocked: false)
        }

        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 900.000)
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        await clock.advance(by: 2.0)
        // Authoritative HID release arrives while macOS CGEventSource.keyState(63) still lags true.
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 902.000)
        await flushCallbacks()
        await clock.advance(by: 0.07)
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
        XCTAssertFalse(manager.isRecordingLocked)
    }

    func testLongHIDFnHoldReleaseClearsOrphanedSystemDefinedFnDown() async {
        let clock = ManualClock(startAt: 950.0)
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

        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1, eventUptime: 950.000)
        manager.handleSystemDefinedFnEvent(isDown: true)
        await flushCallbacks()
        XCTAssertEqual(events, ["start"])

        await clock.advance(by: 2.0)
        manager.handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0, eventUptime: 952.000)
        await flushCallbacks()
        await clock.advance(by: 0.07)
        await flushCallbacks()

        XCTAssertEqual(events, ["start", "end"])
        XCTAssertFalse(manager.keyAggregator.isDown(.trigger))
    }
}
