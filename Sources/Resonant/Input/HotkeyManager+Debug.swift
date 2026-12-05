#if DEBUG
import AppKit
import CoreGraphics
import Foundation
import IOKit.hid

extension HotkeyManager {
    var debugPendingStartTask: Task<Void, Never>? {
        if let activeGeneration = gestureState.activeGeneration,
           let graceEntry = timerTasks[.commandGrace(generation: activeGeneration)] {
            return graceEntry.task
        }
        if let latestGraceEntry = timerTasks
            .filter({ $0.key.kind == .commandGrace })
            .max(by: { ($0.key.generation ?? 0) < ($1.key.generation ?? 0) })?.value {
            return latestGraceEntry.task
        }
        let targetGeneration: UInt64?
        if let activeGeneration = gestureState.activeGeneration,
           captureQueue.hasExecutingOrQueuedStart(for: activeGeneration) {
            targetGeneration = activeGeneration
        } else {
            targetGeneration = captureQueue.latestPendingStartGeneration
        }
        guard let targetGeneration else { return nil }
        let queue = captureQueue
        return Task { @MainActor in
            await queue.waitUntilStartFinishes(generation: targetGeneration)
        }
    }

    func debugConfigure(
        triggers: [HotkeyTrigger] = [.fn],
        mode: HotkeyMode = .hold,
        holdToTalkLockEnabled: Bool = true,
        doubleTapLockEnabled: Bool = false
    ) {
        applyConfiguration(
            triggers: triggers,
            mode: mode,
            holdToTalkLockEnabled: holdToTalkLockEnabled,
            doubleTapLockEnabled: doubleTapLockEnabled
        )
        resetAllState(cancelQueue: true)
    }

    func debugConfigure(
        trigger: HotkeyTrigger = .fn,
        mode: HotkeyMode = .hold,
        holdToTalkLockEnabled: Bool = true,
        doubleTapLockEnabled: Bool = false
    ) {
        debugConfigure(
            triggers: [trigger],
            mode: mode,
            holdToTalkLockEnabled: holdToTalkLockEnabled,
            doubleTapLockEnabled: doubleTapLockEnabled
        )
    }

    var debugWantsActiveEventTap: Bool {
        desiredEventTapMode == .activeSuppression
    }

    var debugIsDoubleTapWindowActive: Bool {
        isDoubleTapWindowActive(now: nowProvider())
    }

    nonisolated func debugEvaluateTapEvent(
        eventType: CGEventType,
        keyCode: UInt16,
        flags: CGEventFlags,
        eventUptime: TimeInterval
    ) -> (mustDispatch: Bool, shouldSuppress: Bool) {
        let evaluation = evaluateTapEvent(
            eventType: eventType,
            keyCode: keyCode,
            flags: flags,
            eventUptime: eventUptime
        )
        return (mustDispatch: evaluation.mustDispatch, shouldSuppress: evaluation.shouldSuppressEvent)
    }

    nonisolated func debugEvaluateHIDEvent(
        usagePage: UInt32,
        usage: UInt32,
        intValue: CFIndex,
        eventUptime: TimeInterval
    ) {
        _ = evaluateHIDEvent(
            usagePage: usagePage,
            usage: usage,
            intValue: intValue,
            eventUptime: eventUptime
        )
    }

    func debugSetCanSuppressEvents(_ value: Bool) {
        spaceChordSuppressionState.setCanSuppressEvents(value)
    }

    func debugSetTriggerHeldForTapPolicy(_ isHeld: Bool) {
        if isHeld {
            _ = keyAggregator.setLevel(.trigger, source: .system, isDown: true, timestamp: currentUptime())
        } else {
            keyAggregator.clear(.trigger, clearHistory: false)
        }
        refreshEventTapModeIfNeeded()
    }

    func debugSetLockChordHeldForTapPolicy(_ isHeld: Bool) {
        _ = keyAggregator.setLevel(.space, source: .system, isDown: isHeld, timestamp: currentUptime())
        refreshEventTapModeIfNeeded()
    }

    func debugSimulateTriggerDown(controlHeld: Bool = false) {
        dispatch(
            .triggerDown(
                controlHeld: controlHeld,
                nonTriggerModifierHeld: gestureState.nonTriggerModifierHeld,
                bypassCommandSuppression: true
            )
        )
    }

    func debugSimulateTriggerUp() {
        dispatch(.triggerUp(isPhysicallyPressed: false, bypassReleaseConfirmation: true))
    }

    func debugSimulateOtherKeyDown(keyCode: UInt16 = 0) {
        handleKeyEvent(type: .keyDown, keyCode: keyCode)
    }

    func debugSimulateOtherKeyUp(keyCode: UInt16 = 0) {
        handleKeyEvent(type: .keyUp, keyCode: keyCode)
    }

    func debugAllowImmediateToggleStop() {
        gestureState.toggleStartActionAt = currentUptime() - (GestureStateMachine.toggleStopArmDelay + 0.01)
    }

    func debugExpireToggleTapBounceCooldown() {
        gestureState.lastToggleTapActionAt = currentUptime() - (GestureStateMachine.toggleTapActionCooldown + 0.01)
    }

    func debugExpireToggleStopBounceCooldown() {
        gestureState.lastToggleStopActionAt = currentUptime() - (GestureStateMachine.toggleStopBounceCooldown + 0.01)
    }

    func debugSimulateObservedTriggerDrop(source: String = "debugDrop") {
        let wasDown = keyAggregator.isDown(.trigger)
        clearObservedTriggerState()
        refreshTriggerState(source: source, triggerTransitions: wasDown ? [.up(key: .trigger, timestamp: currentUptime())] : [])
    }

    func debugSetCurrentKeyState(_ isPressed: Bool, for keyCode: UInt16) {
        keyStateOverrides[CGKeyCode(keyCode)] = isPressed
        let overrides = keyStateOverrides
        spaceChordSuppressionState.debugSetKeyStateProvider { keyCode in
            if let override = overrides[CGKeyCode(keyCode)] {
                return override
            }
            return HotkeyManager.defaultKeyState(CGKeyCode(keyCode))
        }
    }

    func debugClearCurrentKeyStates() {
        keyStateOverrides.removeAll()
        spaceChordSuppressionState.debugSetKeyStateProvider { keyCode in
            HotkeyManager.defaultKeyState(CGKeyCode(keyCode))
        }
    }

    func debugSimulateLockChordKeyDown(eventUptime: TimeInterval? = nil) {
        routeSpaceInput(source: .keyEvent, isDown: true, timestamp: eventUptime ?? currentUptime(), isAutorepeat: false)
    }

    func debugSimulateLockChordKeyUp(eventUptime: TimeInterval? = nil) {
        routeSpaceInput(source: .keyEvent, isDown: false, timestamp: eventUptime ?? currentUptime(), isAutorepeat: false)
    }

    func debugSimulateHIDFnDown() {
        handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1)
    }

    func debugSimulateHIDFnUp() {
        handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0)
    }

    func debugSimulateHIDRightOptionDown() {
        handleHIDValue(usagePage: UInt32(kHIDPage_KeyboardOrKeypad), usage: 0xE6, intValue: 1)
    }

    func debugSimulateHIDRightOptionUp() {
        handleHIDValue(usagePage: UInt32(kHIDPage_KeyboardOrKeypad), usage: 0xE6, intValue: 0)
    }

    func debugSimulateSystemDefinedFn(isDown: Bool) {
        handleSystemDefinedFnEvent(isDown: isDown)
    }

    func debugSimulateKeyEvent(
        type: NSEvent.EventType,
        keyCode: UInt16,
        source: KeyInputSource,
        eventUptime: TimeInterval? = nil,
        isAutorepeat: Bool = false
    ) {
        handleKeyEvent(
            type: type,
            keyCode: keyCode,
            source: source,
            eventUptime: eventUptime,
            isAutorepeat: isAutorepeat
        )
    }

    func debugSimulateRawEvent(
        eventType: CGEventType,
        keyCode: UInt16,
        flags: CGEventFlags,
        eventUptime: TimeInterval? = nil,
        isAutorepeat: Bool = false
    ) {
        handleRawEvent(
            eventType: eventType,
            keyCode: keyCode,
            flags: flags,
            eventUptime: eventUptime,
            isAutorepeat: isAutorepeat
        )
    }

    func debugSimulateTriggerKeyDown(keyCode: UInt16 = 63) {
        handleKeyEvent(type: .keyDown, keyCode: keyCode)
    }

    func debugSimulateTriggerKeyUp(keyCode: UInt16 = 63) {
        handleKeyEvent(type: .keyUp, keyCode: keyCode)
    }

    func debugSimulateEscapeKeyDown() {
        handleKeyEvent(type: .keyDown, keyCode: Self.escapeKeyCode)
    }

    func debugSimulateEscapeKeyUp() {
        handleKeyEvent(type: .keyUp, keyCode: Self.escapeKeyCode)
    }

    func debugSimulateCommandChord(function: Bool, shift: Bool) {
        var flags: NSEvent.ModifierFlags = []
        if function {
            flags.insert(.function)
        }
        if shift {
            flags.insert(.shift)
        }
        handleCommandChord(modifierFlags: flags)
    }

    func debugSimulateFlagsChanged(
        function: Bool,
        shift: Bool,
        control: Bool = false,
        command: Bool = false,
        option: Bool = false,
        capsLock: Bool = false,
        keyCode: UInt16,
        deviceKeyCodes: Set<UInt16>? = nil
    ) {
        let modifierFlags = Self.debugModifierFlags(
            function: function,
            shift: shift,
            control: control,
            command: command,
            option: option,
            capsLock: capsLock,
            changedKeyCode: keyCode,
            deviceKeyCodes: deviceKeyCodes
        )
        handleFlagsChanged(modifierFlags: modifierFlags, keyCode: keyCode)
    }

    func debugSimulateSuppressionFlagsChanged(
        function: Bool,
        shift: Bool,
        control: Bool = false,
        command: Bool = false,
        option: Bool = false,
        capsLock: Bool = false,
        keyCode: UInt16,
        deviceKeyCodes: Set<UInt16>? = nil
    ) {
        let modifierFlags = Self.debugModifierFlags(
            function: function,
            shift: shift,
            control: control,
            command: command,
            option: option,
            capsLock: capsLock,
            changedKeyCode: keyCode,
            deviceKeyCodes: deviceKeyCodes
        )
        let flags = CGEventFlags(rawValue: UInt64(modifierFlags.rawValue))
        spaceChordSuppressionState.observeEvent(eventType: .flagsChanged, keyCode: keyCode, flags: flags)
    }

    var debugSuppressionHasObservedTriggerDown: Bool {
        spaceChordSuppressionState.anyObservedTriggerDown()
    }

    private static func debugModifierFlags(
        function: Bool,
        shift: Bool,
        control: Bool,
        command: Bool,
        option: Bool,
        capsLock: Bool = false,
        changedKeyCode: UInt16,
        deviceKeyCodes: Set<UInt16>?
    ) -> NSEvent.ModifierFlags {
        var modifierFlags: NSEvent.ModifierFlags = []
        if function {
            modifierFlags.insert(.function)
        }
        if shift {
            modifierFlags.insert(.shift)
        }
        if control {
            modifierFlags.insert(.control)
        }
        if command {
            modifierFlags.insert(.command)
        }
        if option {
            modifierFlags.insert(.option)
        }
        if capsLock {
            modifierFlags.insert(.capsLock)
        }

        let effectiveDeviceKeyCodes: Set<UInt16>
        if let deviceKeyCodes {
            effectiveDeviceKeyCodes = deviceKeyCodes
        } else if let descriptor = SideSpecificModifierKey.descriptor(for: changedKeyCode),
                  modifierFlags.contains(descriptor.familyFlag) {
            effectiveDeviceKeyCodes = [changedKeyCode]
        } else {
            effectiveDeviceKeyCodes = []
        }

        let rawValue = effectiveDeviceKeyCodes.reduce(modifierFlags.rawValue) { partialValue, keyCode in
            guard let descriptor = SideSpecificModifierKey.descriptor(for: keyCode) else {
                return partialValue
            }
            return partialValue | descriptor.deviceMask
        }

        return NSEvent.ModifierFlags(rawValue: rawValue)
    }

    func debugSimulateHIDSpaceDown(eventUptime: TimeInterval? = nil) {
        handleHIDValue(
            usagePage: UInt32(kHIDPage_KeyboardOrKeypad),
            usage: 0x2C,
            intValue: 1,
            eventUptime: eventUptime
        )
    }

    func debugSimulateHIDSpaceUp(eventUptime: TimeInterval? = nil) {
        handleHIDValue(
            usagePage: UInt32(kHIDPage_KeyboardOrKeypad),
            usage: 0x2C,
            intValue: 0,
            eventUptime: eventUptime
        )
    }

    func debugSimulateHIDControlDown() {
        handleHIDValue(
            usagePage: UInt32(kHIDPage_KeyboardOrKeypad),
            usage: 0xE0,
            intValue: 1
        )
    }

    func debugSimulateHIDControlUp() {
        handleHIDValue(
            usagePage: UInt32(kHIDPage_KeyboardOrKeypad),
            usage: 0xE0,
            intValue: 0
        )
    }

    func debugSimulateSpaceKeyDown(eventUptime: TimeInterval? = nil, isAutorepeat: Bool = false) {
        handleKeyEvent(type: .keyDown, keyCode: 49, eventUptime: eventUptime, isAutorepeat: isAutorepeat)
    }

    func debugSimulateSpaceKeyUp(eventUptime: TimeInterval? = nil) {
        handleKeyEvent(type: .keyUp, keyCode: 49, eventUptime: eventUptime)
    }

    var debugRegistrationGeneration: UInt64 {
        registrationGeneration
    }

    func debugMakeRetainedEventTapContext() -> InputCallbackContext {
        InputCallbackContext(
            manager: self,
            spaceChordSuppressionState: spaceChordSuppressionState,
            triggerDownOffMainHandler: triggerDownOffMainHandler,
            registrationGenerationLock: sharedRegistrationGeneration
        )
    }

    var debugActiveMode: DictationMode {
        gestureState.activeMode
    }

    func debugShouldSuppressSpaceTapEvent(eventType: CGEventType, keyCode: UInt16 = 49, triggerPressed: Bool) -> Bool {
        spaceChordSuppressionState.debugShouldSuppressSpaceEvent(
            eventType: eventType,
            keyCode: keyCode,
            triggerPressed: triggerPressed
        )
    }
}
#endif
