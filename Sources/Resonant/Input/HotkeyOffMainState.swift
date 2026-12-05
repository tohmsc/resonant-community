import AppKit
import CoreGraphics
import Foundation
import IOKit.hid

struct SideSpecificModifierKey {
    let familyFlag: NSEvent.ModifierFlags
    let deviceMask: UInt
    let familyDeviceMask: UInt

    private static let leftControlMask: UInt = 0x0000_0001
    private static let leftShiftMask: UInt = 0x0000_0002
    private static let rightShiftMask: UInt = 0x0000_0004
    private static let leftCommandMask: UInt = 0x0000_0008
    private static let rightCommandMask: UInt = 0x0000_0010
    private static let leftOptionMask: UInt = 0x0000_0020
    private static let rightOptionMask: UInt = 0x0000_0040
    private static let rightControlMask: UInt = 0x0000_2000

    private static let commandFamilyMask = leftCommandMask | rightCommandMask
    private static let shiftFamilyMask = leftShiftMask | rightShiftMask
    private static let optionFamilyMask = leftOptionMask | rightOptionMask
    private static let controlFamilyMask = leftControlMask | rightControlMask

    static let byKeyCode: [UInt16: SideSpecificModifierKey] = [
        54: SideSpecificModifierKey(familyFlag: .command, deviceMask: rightCommandMask, familyDeviceMask: commandFamilyMask),
        55: SideSpecificModifierKey(familyFlag: .command, deviceMask: leftCommandMask, familyDeviceMask: commandFamilyMask),
        56: SideSpecificModifierKey(familyFlag: .shift, deviceMask: leftShiftMask, familyDeviceMask: shiftFamilyMask),
        60: SideSpecificModifierKey(familyFlag: .shift, deviceMask: rightShiftMask, familyDeviceMask: shiftFamilyMask),
        58: SideSpecificModifierKey(familyFlag: .option, deviceMask: leftOptionMask, familyDeviceMask: optionFamilyMask),
        61: SideSpecificModifierKey(familyFlag: .option, deviceMask: rightOptionMask, familyDeviceMask: optionFamilyMask),
        59: SideSpecificModifierKey(familyFlag: .control, deviceMask: leftControlMask, familyDeviceMask: controlFamilyMask),
        62: SideSpecificModifierKey(familyFlag: .control, deviceMask: rightControlMask, familyDeviceMask: controlFamilyMask),
    ]

    static func descriptor(for keyCode: UInt16) -> SideSpecificModifierKey? {
        byKeyCode[keyCode]
    }

    static func isPressed(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> Bool? {
        guard let descriptor = descriptor(for: keyCode) else { return nil }
        guard modifierFlags.contains(descriptor.familyFlag) else { return false }

        let rawValue = modifierFlags.rawValue
        let hasSideSpecificBits = (rawValue & descriptor.familyDeviceMask) != 0
        if hasSideSpecificBits {
            return (rawValue & descriptor.deviceMask) != 0
        }

        return nil
    }

    static func shouldUpdateState(for keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags, changedKeyCode: UInt16) -> Bool {
        guard let keyDescriptor = descriptor(for: keyCode) else {
            return keyCode == changedKeyCode
        }

        let changedDescriptor = descriptor(for: changedKeyCode)
        let changedSameFamily = changedDescriptor?.familyFlag == keyDescriptor.familyFlag
        let familyIsUp = !modifierFlags.contains(keyDescriptor.familyFlag)
        let eventHasFamilySideBits = (modifierFlags.rawValue & keyDescriptor.familyDeviceMask) != 0

        if eventHasFamilySideBits || familyIsUp {
            return true
        }

        return changedSameFamily && keyCode == changedKeyCode
    }
}

final class SpaceChordSuppressionState: @unchecked Sendable {
    private let lock = NSLock()
    private var keyStateProvider: (UInt16) -> Bool = { keyCode in
        CGEventSource.keyState(.hidSystemState, key: CGKeyCode(keyCode))
            || CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(keyCode))
    }
    private struct HIDElementKey: Hashable {
        let deviceID: UInt
        let usagePage: UInt32
        let usage: UInt32
    }

    private var observesFn = true
    private var observesRightOption = false
    private var customKeyCodes: Set<UInt16> = []
    private static let recentTypingSpaceWindow: TimeInterval = 0.35
    private static let lockChordGraceWindow: TimeInterval = 0.25
    private static let hidFnReleaseEdgeTolerance: TimeInterval = 0.002

    private var canSuppressEvents = false
    private var lockChordEnabled = true
    private var suppressingSpaceSequence = false
    private var observedFnDown = false
    private var observedHIDFnElements: Set<HIDElementKey> = []
    private var hasObservedHIDFn = false
    private var observedRightOptionDown = false
    private var observedHIDRightOptionElements: Set<HIDElementKey> = []
    private var observedCustomKeyCodesDown: Set<UInt16> = []
    private var lastTriggerDownUptime: TimeInterval = 0
    private var lastHIDFnEdgeUptime: TimeInterval = 0
    private var lastHIDReleaseUptimeBySubKey: [UInt16: TimeInterval] = [:]
    private var lastTypingKeyDownUptime: TimeInterval = -.infinity
    private var lockChordGraceDeadline: TimeInterval? = nil
    private var bareSpacePressedForLockArm = false

    /// Must be called only while `lock` is held.
    private var anyObservedTriggerDownLocked: Bool {
        observedFnDown
            || !observedHIDFnElements.isEmpty
            || observedRightOptionDown
            || !observedHIDRightOptionElements.isEmpty
            || !observedCustomKeyCodesDown.isEmpty
    }

    func updateTriggers(_ triggers: [HotkeyTrigger]) {
        lock.lock()
        observesFn = triggers.contains(.fn)
        observesRightOption = triggers.contains(.rightOption)
        customKeyCodes = Set(triggers.compactMap { trigger in
            guard case .custom(let keyCode) = trigger,
                  keyCode != 49,
                  HotkeyTrigger.isAllowedCustomKeyCode(keyCode)
            else { return nil }
            return keyCode
        })
        if !observesFn {
            observedFnDown = false
            observedHIDFnElements.removeAll()
            hasObservedHIDFn = false
            lastHIDFnEdgeUptime = 0
            lastHIDReleaseUptimeBySubKey.removeValue(forKey: 63)
        }
        if !observesRightOption {
            observedRightOptionDown = false
            observedHIDRightOptionElements.removeAll()
            lastHIDReleaseUptimeBySubKey.removeValue(forKey: 61)
        }
        observedCustomKeyCodesDown.formIntersection(customKeyCodes)
        lock.unlock()
    }

    func setLockChordEnabled(_ value: Bool) {
        lock.lock()
        lockChordEnabled = value
        if !value {
            suppressingSpaceSequence = false
        }
        lock.unlock()
    }

    func setCanSuppressEvents(_ value: Bool) {
        lock.lock()
        canSuppressEvents = value
        if !value {
            suppressingSpaceSequence = false
        }
        lock.unlock()
    }

    func resetObservedTriggerState() {
        lock.lock()
        observedFnDown = false
        observedHIDFnElements.removeAll()
        observedRightOptionDown = false
        observedHIDRightOptionElements.removeAll()
        observedCustomKeyCodesDown.removeAll()
        suppressingSpaceSequence = false
        lastTriggerDownUptime = 0
        lastHIDFnEdgeUptime = 0
        lastHIDReleaseUptimeBySubKey.removeAll()
        lastTypingKeyDownUptime = -.infinity
        lockChordGraceDeadline = nil
        bareSpacePressedForLockArm = false
        lock.unlock()
    }

    func resetHIDCapability() {
        lock.lock()
        hasObservedHIDFn = false
        lastHIDFnEdgeUptime = 0
        lastHIDReleaseUptimeBySubKey.removeValue(forKey: 63)
        lock.unlock()
    }

    func recordTypingKeyDown(at uptime: TimeInterval) {
        lock.lock()
        lastTypingKeyDownUptime = uptime
        lockChordGraceDeadline = nil
        bareSpacePressedForLockArm = false
        lock.unlock()
    }

    @discardableResult
    func recordTypingKeyDownAndConsumeLockChordGrace(at uptime: TimeInterval) -> Bool {
        lock.lock()
        let wasGraceActive = lockChordEnabled && (lockChordGraceDeadline.map { uptime < $0 } ?? false)
        lastTypingKeyDownUptime = uptime
        lockChordGraceDeadline = nil
        bareSpacePressedForLockArm = false
        lock.unlock()
        return wasGraceActive
    }

    func isRecentTyping(at uptime: TimeInterval) -> Bool {
        lock.lock()
        let elapsed = uptime - lastTypingKeyDownUptime
        let recent = elapsed >= 0 && elapsed <= Self.recentTypingSpaceWindow
        lock.unlock()
        return recent
    }

    func noteSpaceTapEdge(isDown: Bool, at uptime: TimeInterval) {
        lock.lock()
        if isDown {
            let elapsed = uptime - lastTypingKeyDownUptime
            let recent = elapsed >= 0 && elapsed <= Self.recentTypingSpaceWindow
            lockChordGraceDeadline = nil
            bareSpacePressedForLockArm = lockChordEnabled && !anyObservedTriggerDownLocked && !recent
        } else {
            if bareSpacePressedForLockArm && lockChordEnabled && !anyObservedTriggerDownLocked {
                lockChordGraceDeadline = uptime + Self.lockChordGraceWindow
            } else {
                lockChordGraceDeadline = nil
            }
            bareSpacePressedForLockArm = false
        }
        lock.unlock()
    }

    func clearLockChordGrace() {
        lock.lock()
        lockChordGraceDeadline = nil
        bareSpacePressedForLockArm = false
        lock.unlock()
    }

    func isLockChordGraceActive(now: TimeInterval) -> Bool {
        lock.lock()
        let active = lockChordEnabled && (lockChordGraceDeadline.map { now < $0 } ?? false)
        lock.unlock()
        return active
    }

    func recordTriggerDown(at uptime: TimeInterval) {
        lock.lock()
        if uptime > lastTriggerDownUptime {
            lastTriggerDownUptime = uptime
        }
        lock.unlock()
    }

    func hasTriggerDownAfter(_ uptime: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return lastTriggerDownUptime > uptime + 0.0005
    }

    func observeEvent(
        eventType: CGEventType,
        keyCode: UInt16,
        flags: CGEventFlags,
        eventUptime: TimeInterval? = nil
    ) {
        guard eventType == .flagsChanged || eventType == .keyDown || eventType == .keyUp else {
            return
        }

        let modifierFlags = NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue))

        lock.lock()
        switch eventType {
        case .flagsChanged:
            if observesFn {
                let fnDown = modifierFlags.contains(.function)
                if fnDown {
                    if !observedHIDFnElements.isEmpty {
                        observedFnDown = true
                    } else if let ts = eventUptime,
                              isStalePreReleaseSnapshotLocked(subKey: 63, eventUptime: ts)
                                || (lastHIDFnEdgeUptime > 0 && ts + 0.0005 < lastHIDFnEdgeUptime) {
                        // Reject stale pre-release flagsChanged snapshot so bare Space is never swallowed.
                    } else {
                        observedFnDown = true
                    }
                } else {
                    observedFnDown = false
                }
            }
            if observesRightOption,
               SideSpecificModifierKey.shouldUpdateState(for: 61, modifierFlags: modifierFlags, changedKeyCode: keyCode) {
                let rightOptDown = isModifierPressed(
                    modifierFlags: modifierFlags,
                    keyCode: 61
                )
                if rightOptDown {
                    if !observedHIDRightOptionElements.isEmpty {
                        observedRightOptionDown = true
                    } else if let ts = eventUptime,
                              isStalePreReleaseSnapshotLocked(subKey: 61, eventUptime: ts) {
                        // Reject stale pre-release flagsChanged snapshot.
                    } else {
                        observedRightOptionDown = true
                    }
                } else {
                    observedRightOptionDown = false
                }
            }
            for customKeyCode in customKeyCodes where KeyCodeNames.isModifierKey(customKeyCode) {
                guard SideSpecificModifierKey.shouldUpdateState(
                    for: customKeyCode,
                    modifierFlags: modifierFlags,
                    changedKeyCode: keyCode
                ) else {
                    continue
                }

                if isModifierPressed(
                    modifierFlags: modifierFlags,
                    keyCode: customKeyCode
                ) {
                    observedCustomKeyCodesDown.insert(customKeyCode)
                } else {
                    observedCustomKeyCodesDown.remove(customKeyCode)
                }
            }
        case .keyDown:
            if observesFn, keyCode == 63 || keyCode == 0xB3 {
                if !shouldIgnoreFnKeyEventDownLocked(eventUptime: eventUptime) {
                    observedFnDown = true
                }
            }
            if observesRightOption, keyCode == 61 {
                if let ts = eventUptime, isStalePreReleaseSnapshotLocked(subKey: 61, eventUptime: ts) {
                    // Reject stale pre-release keyDown after HID release.
                } else {
                    observedRightOptionDown = true
                }
            }
            if customKeyCodes.contains(keyCode) {
                observedCustomKeyCodesDown.insert(keyCode)
            }
        case .keyUp:
            if observesFn, keyCode == 63 || keyCode == 0xB3 {
                observedFnDown = false
            }
            if observesRightOption, keyCode == 61 {
                observedRightOptionDown = false
            }
            if customKeyCodes.contains(keyCode) {
                observedCustomKeyCodesDown.remove(keyCode)
            }
        default:
            break
        }
        lock.unlock()
    }

    func anyObservedTriggerDown() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return anyObservedTriggerDownLocked
    }

    func requiresActiveSuppression() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return lockChordEnabled && (anyObservedTriggerDownLocked || suppressingSpaceSequence)
    }

    func observesKeyCode(_ keyCode: UInt16) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if keyCode == 63 || keyCode == 0xB3 { return observesFn || customKeyCodes.contains(keyCode) }
        if keyCode == 61 { return observesRightOption || customKeyCodes.contains(keyCode) }
        return customKeyCodes.contains(keyCode)
    }

    @discardableResult
    func observeHIDEvent(
        usagePage: UInt32,
        usage: UInt32,
        isPressed: Bool,
        deviceID: UInt = 0,
        eventUptime: TimeInterval? = nil
    ) -> Bool {
        let keyboardPage = UInt32(kHIDPage_KeyboardOrKeypad)
        let elementKey = HIDElementKey(deviceID: deviceID, usagePage: usagePage, usage: usage)
        lock.lock()
        defer { lock.unlock() }
        if (usagePage == 0xFF && usage == 0x03) || (usagePage == keyboardPage && usage == 0xB3) {
            guard observesFn else { return false }
            hasObservedHIDFn = true
            if let eventUptime {
                lastHIDFnEdgeUptime = max(lastHIDFnEdgeUptime, eventUptime)
            }
            if isPressed {
                observedHIDFnElements.insert(elementKey)
            } else {
                observedHIDFnElements.remove(elementKey)
                // Only clear the flags mirror and stamp release once the last physical
                // keyboard holding Fn releases it.
                if observedHIDFnElements.isEmpty {
                    observedFnDown = false
                    recordHIDReleaseLocked(subKey: 63, eventUptime: eventUptime)
                }
            }
            return true
        }
        if usagePage == keyboardPage && usage == 0xE6 {
            guard observesRightOption else { return false }
            if isPressed {
                observedHIDRightOptionElements.insert(elementKey)
            } else {
                observedHIDRightOptionElements.remove(elementKey)
                if observedHIDRightOptionElements.isEmpty {
                    observedRightOptionDown = false
                    recordHIDReleaseLocked(subKey: 61, eventUptime: eventUptime)
                }
            }
            return true
        }
        return false
    }

    /// Clears any pressed HID elements belonging to a disconnected keyboard device so
    /// unplugging a keyboard while holding Fn/Right Option can never leave Space suppressed.
    func observeHIDDeviceRemoved(deviceID: UInt, eventUptime: TimeInterval? = nil) {
        lock.lock()
        defer { lock.unlock() }

        let hadFn = !observedHIDFnElements.isEmpty
        observedHIDFnElements = observedHIDFnElements.filter { $0.deviceID != deviceID }
        if hadFn && observedHIDFnElements.isEmpty {
            observedFnDown = false
            if let eventUptime {
                lastHIDFnEdgeUptime = max(lastHIDFnEdgeUptime, eventUptime)
            }
            recordHIDReleaseLocked(subKey: 63, eventUptime: eventUptime)
        }

        let hadRightOpt = !observedHIDRightOptionElements.isEmpty
        observedHIDRightOptionElements = observedHIDRightOptionElements.filter { $0.deviceID != deviceID }
        if hadRightOpt && observedHIDRightOptionElements.isEmpty {
            observedRightOptionDown = false
            recordHIDReleaseLocked(subKey: 61, eventUptime: eventUptime)
        }
    }

    /// Samples current physical key state for any configured trigger synchronously
    /// on the input callback thread (before MainActor dispatch latency can race
    /// with a rapid second tap).
    func isAnyObservedTriggerPhysicallyPressed() -> Bool {
        lock.lock()
        let fn = observesFn
        let rightOpt = observesRightOption
        let custom = customKeyCodes
        let provider = keyStateProvider
        lock.unlock()

        if fn, provider(63) || provider(0xB3) {
            return true
        }
        if rightOpt, provider(61) {
            return true
        }
        for code in custom where provider(code) {
            return true
        }
        return false
    }

    func shouldSuppressEvent(eventType: CGEventType, keyCode: UInt16, flags: CGEventFlags) -> Bool {
        guard eventType == .keyDown || eventType == .keyUp, keyCode == 49 else {
            return false
        }

        lock.lock()
        let canSuppressEvents = canSuppressEvents
        let lockChordEnabled = lockChordEnabled
        let suppressingSpaceSequence = suppressingSpaceSequence
        let observedTriggerDown = anyObservedTriggerDownLocked
        lock.unlock()

        guard canSuppressEvents, lockChordEnabled else { return false }

        switch eventType {
        case .keyDown:
            if suppressingSpaceSequence {
                return true
            }

            let shouldSuppress = observedTriggerDown

            lock.lock()
            self.suppressingSpaceSequence = shouldSuppress
            lock.unlock()
            return shouldSuppress
        case .keyUp:
            guard suppressingSpaceSequence else { return false }
            lock.lock()
            self.suppressingSpaceSequence = false
            lock.unlock()
            return true
        default:
            return false
        }
    }

#if DEBUG
    func debugSetKeyStateProvider(_ provider: @escaping (UInt16) -> Bool) {
        lock.lock()
        keyStateProvider = provider
        lock.unlock()
    }

    func debugShouldSuppressSpaceEvent(eventType: CGEventType, keyCode: UInt16, triggerPressed: Bool) -> Bool {
        guard eventType == .keyDown || eventType == .keyUp, keyCode == 49 else {
            return false
        }

        lock.lock()
        defer { lock.unlock() }
        guard lockChordEnabled else { return false }
        observedFnDown = triggerPressed

        switch eventType {
        case .keyDown:
            if suppressingSpaceSequence {
                return true
            }
            suppressingSpaceSequence = triggerPressed
            return triggerPressed
        case .keyUp:
            guard suppressingSpaceSequence else { return false }
            suppressingSpaceSequence = false
            return true
        default:
            return false
        }
    }
#endif

    private func isModifierPressed(
        modifierFlags: NSEvent.ModifierFlags,
        keyCode: UInt16
    ) -> Bool {
        if let pressed = SideSpecificModifierKey.isPressed(
            keyCode: keyCode,
            modifierFlags: modifierFlags
        ) {
            return pressed
        }

        if SideSpecificModifierKey.descriptor(for: keyCode) != nil {
            return keyStateProvider(keyCode)
        }

        switch keyCode {
        case 57:     return modifierFlags.contains(.capsLock)
        case 63:     return modifierFlags.contains(.function)
        default:     return false
        }
    }

    private func recordHIDReleaseLocked(subKey: UInt16, eventUptime: TimeInterval?) {
        guard let eventUptime else { return }
        let prev = lastHIDReleaseUptimeBySubKey[subKey] ?? -.infinity
        if eventUptime > prev {
            lastHIDReleaseUptimeBySubKey[subKey] = eventUptime
        }
    }

    private func isStalePreReleaseSnapshotLocked(subKey: UInt16, eventUptime: TimeInterval) -> Bool {
        guard let lastRelease = lastHIDReleaseUptimeBySubKey[subKey] else {
            return false
        }
        return eventUptime <= lastRelease
    }

    private func shouldIgnoreFnKeyEventDownLocked(eventUptime: TimeInterval?) -> Bool {
        if let eventUptime, lastHIDFnEdgeUptime > 0, eventUptime + 0.0005 < lastHIDFnEdgeUptime {
            return true
        }
        guard hasObservedHIDFn, observedHIDFnElements.isEmpty else {
            return false
        }
        if let eventUptime, isStalePreReleaseSnapshotLocked(subKey: 63, eventUptime: eventUptime) {
            return true
        }
        let lastRelease = lastHIDReleaseUptimeBySubKey[63] ?? 0
        let isReleaseEdgeCopy = lastRelease > 0
            && eventUptime.map { abs($0 - lastRelease) <= Self.hidFnReleaseEdgeTolerance } ?? false
        let isLiveFnPressed = keyStateProvider(63) || keyStateProvider(0xB3)
        return isReleaseEdgeCopy || !isLiveFnPressed
    }
}

/// Carries the tap's mach port to a background probe. The port and the
/// WindowServer query are thread-safe; Swift just can't see that.
struct EventTapProbe: @unchecked Sendable {
    let tap: CFMachPort

    func isEnabled() -> Bool {
        CGEvent.tapIsEnabled(tap: tap)
    }
}

struct DoubleTapOffMainGateState: Sendable {
    var enabled: Bool = false
    var deadlineUptime: TimeInterval? = nil
}

struct TapEventEvaluation: Sendable {
    let triggerBecameDown: Bool
    let shouldSuppressEvent: Bool
    let shouldRefreshTapMode: Bool
    let mustDispatch: Bool
}
