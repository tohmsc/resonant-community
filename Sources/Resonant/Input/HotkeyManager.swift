import AppKit
import CoreGraphics
import ApplicationServices
import IOKit.hid
import os

private struct SideSpecificModifierKey {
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

private final class SpaceChordSuppressionState: @unchecked Sendable {
    private let lock = NSLock()
    private var keyStateProvider: (UInt16) -> Bool = { keyCode in
        CGEventSource.keyState(.hidSystemState, key: CGKeyCode(keyCode))
            || CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(keyCode))
    }
    private var observesFn = true
    private var observesRightOption = false
    private var customKeyCodes: Set<UInt16> = []
    private var canSuppressEvents = false
    private var lockChordEnabled = true
    private var suppressingSpaceSequence = false
    private var observedFnDown = false
    private var observedHIDFnDown = false
    private var observedRightOptionDown = false
    private var observedHIDRightOptionDown = false
    private var observedCustomKeyCodesDown: Set<UInt16> = []

    /// Must be called only while `lock` is held.
    private var anyObservedTriggerDownLocked: Bool {
        observedFnDown
            || observedHIDFnDown
            || observedRightOptionDown
            || observedHIDRightOptionDown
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
            observedHIDFnDown = false
        }
        if !observesRightOption {
            observedRightOptionDown = false
            observedHIDRightOptionDown = false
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
        observedHIDFnDown = false
        observedRightOptionDown = false
        observedHIDRightOptionDown = false
        observedCustomKeyCodesDown.removeAll()
        suppressingSpaceSequence = false
        lock.unlock()
    }

    func observeEvent(eventType: CGEventType, keyCode: UInt16, flags: CGEventFlags) {
        guard eventType == .flagsChanged || eventType == .keyDown || eventType == .keyUp else {
            return
        }

        let modifierFlags = NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue))

        lock.lock()
        switch eventType {
        case .flagsChanged:
            if observesFn {
                observedFnDown = modifierFlags.contains(.function)
            }
            if observesRightOption,
               SideSpecificModifierKey.shouldUpdateState(for: 61, modifierFlags: modifierFlags, changedKeyCode: keyCode) {
                observedRightOptionDown = isModifierPressed(
                    modifierFlags: modifierFlags,
                    keyCode: 61
                )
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
                observedFnDown = true
            }
            if observesRightOption, keyCode == 61 {
                observedRightOptionDown = true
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
    func observeHIDEvent(usagePage: UInt32, usage: UInt32, isPressed: Bool) -> Bool {
        let keyboardPage = UInt32(kHIDPage_KeyboardOrKeypad)
        lock.lock()
        defer { lock.unlock() }
        if (usagePage == 0xFF && usage == 0x03) || (usagePage == keyboardPage && usage == 0xB3) {
            guard observesFn else { return false }
            observedHIDFnDown = isPressed
            return true
        }
        if usagePage == keyboardPage && usage == 0xE6 {
            guard observesRightOption else { return false }
            observedHIDRightOptionDown = isPressed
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
        keyCode: UInt16,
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

}

/// Carries the tap's mach port to a background probe. The port and the
/// WindowServer query are thread-safe; Swift just can't see that.
private struct EventTapProbe: @unchecked Sendable {
    let tap: CFMachPort

    func isEnabled() -> Bool {
        CGEvent.tapIsEnabled(tap: tap)
    }
}

/// Detects FN (Globe) or Right Option key press/release via CGEventTap.
/// Hold mode starts immediately on trigger-down so the notch responds on press.
@MainActor
final class HotkeyManager {
    private enum DeferredLockChordAction {
        case none
        case lockAfterTrigger
        case stopAfterTrigger
    }

    private enum EventTapMode: Equatable {
        case observeOnly
        case activeSuppression

        var options: CGEventTapOptions {
            switch self {
            case .observeOnly:
                return .listenOnly
            case .activeSuppression:
                return .defaultTap
            }
        }
    }

    private enum ToggleDictationState {
        case idle
        case starting
        case active
        case stopping
    }

    private enum DoubleTapPhase: Equatable {
        case idle
        case firstPressDown(startedAt: TimeInterval, captureGeneration: UInt64)
        case awaitingSecondPress(firstReleasedAt: TimeInterval, captureGeneration: UInt64)
        case secondPressDown(startedAt: TimeInterval, captureGeneration: UInt64)
    }

    private struct DoubleTapOffMainGateState: Sendable {
        var enabled: Bool = false
        var deadlineUptime: TimeInterval? = nil
    }

    private struct TapEventEvaluation: Sendable {
        let triggerBecameDown: Bool
        let shouldSuppressEvent: Bool
        let shouldRefreshTapMode: Bool
        let mustDispatch: Bool
    }

    private struct PendingRetiredEnd {
        let mode: DictationMode
        let stopUptime: TimeInterval
        let effectiveEndUptime: TimeInterval?
        var startRejected: Bool = false
    }

    private struct ConsumedGapSpacePress {
        let downTimestamp: TimeInterval
        var upTimestamp: TimeInterval?
        var awaitingUp: Bool
    }

    nonisolated static let doubleTapMaxHoldDuration: TimeInterval = 0.25
    nonisolated static let doubleTapMaxGapDuration: TimeInterval = 0.35
    private static let doubleTapGapTimerDuration: Duration = .milliseconds(350)
    private static let consumedGapSpaceTimestampEpsilon: TimeInterval = 0.01
    /// Copies of one press across HID/CG/AppKit share its source time; a
    /// separate press (another keyboard) is almost always further apart; one
    /// within this window is treated as a copy (a known, accepted edge case).
    private static let consumedGapSpaceExactCopyTolerance: TimeInterval = 0.002
    private static let lockChordGraceDuration: Duration = .milliseconds(250)
    private static let holdTriggerReleaseConfirmationDelay: Duration = .milliseconds(60)
    private static let commandChordGraceDuration: Duration = .milliseconds(250)
    private static let memoChordPromotionWindow: TimeInterval = 0.12
    private let commandChordSleep: (Duration) async throws -> Void
    private let doubleTapGapSleep: (Duration) async throws -> Void
    private let releaseConfirmationSleep: (Duration) async throws -> Void
    private let nowProvider: () -> TimeInterval
    private static let toggleTapRescueInitialDelay: Duration = .milliseconds(80)
    private static let toggleTapRescueRetryDelay: Duration = .milliseconds(50)
    private static let toggleTapRescueRetryCount = 5
    // Fn/Globe can arrive through multiple event paths; tap mode needs a short
    // guard so one physical tap cannot become start followed by immediate stop.
    private static let toggleTapActionCooldown: TimeInterval = 0.18
    private static let toggleStopBounceCooldown: TimeInterval = 0.75
    private static let toggleStopArmDelay: TimeInterval = 0.65
    private static let idlePollingInterval: Duration = .milliseconds(50)
    private static let activePollingInterval: Duration = .milliseconds(16)
    nonisolated private static let escapeKeyCode: UInt16 = 53

    // MARK: - Callbacks (set by AppState)

    /// Speculative microphone preparation only; never starts a recording.
    var onCapturePreparation: (() -> Void)?
    private var handlingEventUptime: TimeInterval?
    private var captureGestureStartedUptime: TimeInterval?
    private var captureGestureEndedUptime: TimeInterval?
    private var captureEffectiveEndUptime: TimeInterval?

    func consumeCaptureGestureUptime() -> TimeInterval? {
        defer {
            captureGestureStartedUptime = nil
            captureGestureEndedUptime = nil
            captureEffectiveEndUptime = nil
        }
        return captureGestureStartedUptime
    }

    /// The system uptime of a `CGEvent.timestamp` or `IOHIDValueGetTimeStamp`.
    /// Timestamps count mach absolute-time ticks (which equal nanoseconds only
    /// on Intel; on Apple Silicon a tick is 125/3 ns). Falls back to nanoseconds
    /// if mach-tick conversion is outside `maximumEventClockSkew`, and to `now`
    /// if neither clock falls within skew.
    nonisolated static func uptime(
        ofEventTimestamp timestamp: CGEventTimestamp,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> TimeInterval {
        guard timestamp > 0 else {
            return now
        }
        var timebase = mach_timebase_info_data_t()
        if mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom > 0 {
            let tickSeconds = Double(timestamp) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
            if abs(now - tickSeconds) <= maximumEventClockSkew {
                return tickSeconds
            }
        }
        let nanoSeconds = Double(timestamp) / 1_000_000_000
        if abs(now - nanoSeconds) <= maximumEventClockSkew {
            return nanoSeconds
        }
        return now
    }

    /// An input event is handled within this long of happening.
    nonisolated static let maximumEventClockSkew: TimeInterval = 5

    /// The press time recorded by the event source, for deduplicating copies of
    /// one Space press across HID, CG and AppKit. Unlike `uptime(ofEventTimestamp:)`
    /// it never substitutes `now` for an old event: a copy delayed past
    /// `maximumEventClockSkew` must still compare as the original press, or it
    /// would look newer than the consumed press and lock a fresh hold.
    /// Only future-dated values (a misread clock) fall back to `now`.
    nonisolated static func sourceUptime(
        ofEventTimestamp timestamp: CGEventTimestamp,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> TimeInterval {
        guard timestamp > 0 else { return now }
        var timebase = mach_timebase_info_data_t()
        if mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom > 0 {
            let tickSeconds = Double(timestamp) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
            if abs(now - tickSeconds) <= maximumEventClockSkew {
                return tickSeconds
            }
        }
        let nanoSeconds = Double(timestamp) / 1_000_000_000
        if abs(now - nanoSeconds) <= maximumEventClockSkew {
            return nanoSeconds
        }
        // Outside the skew window. HID stamps mach ticks; CG stamps nanoseconds
        // (observed on Apple Silicon). The two readings differ by the timebase
        // ratio (≈41× on Apple Silicon), so the right encoding is the reading
        // nearest `now`; the misread one is wildly off. Trust it if it's in the
        // past (a late copy), and fall back to `now` if it's future-dated.
        var nearest = nanoSeconds
        if mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom > 0 {
            let tickSeconds = Double(timestamp) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
            if abs(now - tickSeconds) < abs(now - nanoSeconds) {
                nearest = tickSeconds
            }
        }
        return nearest <= now ? nearest : now
    }

    /// Source press time for a timestamp whose encoding the caller knows:
    /// `IOHIDValueGetTimeStamp` is mach ticks; `CGEvent.timestamp` is nanoseconds
    /// since boot. No inference, so an arbitrarily old copy keeps its true time.
    /// Zero or future-dated values fall back to `now`.
    nonisolated static func sourceUptime(
        ofMachTicks ticks: UInt64,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> TimeInterval {
        guard ticks > 0 else { return now }
        var timebase = mach_timebase_info_data_t()
        guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom > 0 else {
            return sourceUptime(ofEventTimestamp: ticks, now: now)
        }
        let seconds = Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
        return seconds <= now + maximumEventClockSkew ? seconds : now
    }

    nonisolated static func sourceUptime(
        ofNanoseconds nanoseconds: UInt64,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> TimeInterval {
        guard nanoseconds > 0 else { return now }
        let seconds = Double(nanoseconds) / 1_000_000_000
        return seconds <= now + maximumEventClockSkew ? seconds : now
    }

    /// AppKit counterpart of `sourceUptime(ofEventTimestamp:)`: `NSEvent.timestamp`
    /// is already seconds since boot.
    nonisolated static func sourceUptime(
        ofAppKitTimestamp timestamp: TimeInterval,
        now: TimeInterval
    ) -> TimeInterval {
        (timestamp > 0 && timestamp <= now + maximumEventClockSkew) ? timestamp : now
    }

    func consumeCaptureStopUptime() -> TimeInterval? {
        defer { captureGestureEndedUptime = nil }
        return captureGestureEndedUptime
    }

    func consumeCaptureEffectiveEndUptime() -> TimeInterval? {
        defer { captureEffectiveEndUptime = nil }
        return captureEffectiveEndUptime
    }

    var onDictationStart: (() async -> Void)?
    var onDictationEnd:   (() async -> Void)?
    var onMemoStart:      (() async -> Void)?
    var onMemoEnd:        (() async -> Void)?
    var onPromoteDictationToMemo: (() async -> Bool)?
    var onRecordingLock:  (() async -> Void)?
    var onCancel:         (() async -> Void)?
    var onCommandToggle:  (() async -> Void)?
    var onCommandStart:   (() async -> Void)?
    var onCommandEnd:     (() async -> Void)?

    // MARK: - Config

    private var triggers: [HotkeyTrigger] = [.fn]
    private var mode: HotkeyMode = .hold
    private var holdToTalkLockEnabled = true
    private var doubleTapLockEnabled = false
    private var customKeyCodes: Set<UInt16> = []
    private let log = Logger.resonant("HotkeyManager")

    // MARK: - State

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var hidManager: IOHIDManager?
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var pollingTask: Task<Void, Never>?
    private var eventTapWatchdogTask: Task<Void, Never>?
    nonisolated private let spaceChordSuppressionState = SpaceChordSuppressionState()
    /// Runs on the event-tap thread the moment a trigger key goes down, before
    /// the main actor has seen the press. Must be fast and thread-safe.
    nonisolated private let triggerDownOffMainHandler = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    /// A stalled main actor delays everything a press does; this hook lets the
    /// microphone start keeping audio from the press itself.
    nonisolated func setTriggerDownOffMainHandler(_ handler: (@Sendable () -> Void)?) {
        triggerDownOffMainHandler.withLock { $0 = handler }
    }
    private let inputRunLoop = InputRunLoopThread(name: "com.resonance.resonant.hotkey-input")
    private var eventTapRequestedMode: EventTapMode?
    private var tapReenableBackoff = EventTapReenableBackoff()
    private var tapReenableBlockedUntil: Date?
    private var tapReenableTask: Task<Void, Never>?

    private var fnDown = false
    private var hidFnDown = false
    private var hidRightOptionDown = false
    private var hidControlDown = false
    private var keyEventTriggerDown = false
    private var flagsFnDown = false
    private var flagsRightOptionDown = false
    private var flagsTriggerDown: Bool {
        flagsFnDown || flagsRightOptionDown
    }
    private var systemTriggerDown = false
    private var pollTriggerDown = false
    private var customKeysDown: Set<UInt16> = []
    private var flagsControlDown = false
    private var pollControlDown = false
    private var recordingActive = false
    private var recordingLocked = false
    private var pendingLockedStop = false
    private var pendingLockAfterStart = false
    private var lockChordKeyDown = false
    private var consumedGapSpacePress: ConsumedGapSpacePress?
    private var activeLockChordDownTimestamp: TimeInterval?
    private var suppressNextTriggerUpEnd = false
    private var deferredLockChordAction: DeferredLockChordAction = .none
    private var lockChordGraceTask: Task<Void, Never>?
    private var holdTriggerReleaseConfirmationTask: Task<Void, Never>?
    private var toggleTapRescueTask: Task<Void, Never>?
    private var chordMode: DictationMode = .dictation
    private var activeMode: DictationMode = .dictation
    private var startTask: Task<Void, Never>?
    private var startTaskHasFiredStart = false
    private var holdStartInitiatedUptime: TimeInterval?
    private var hasPromotedCurrentHoldToMemo = false
    private var memoHoldSessionActive = false
    private var pendingHoldEnd = false
    private var pendingForcedStop = false
    private var pendingHoldEndStopUptime: TimeInterval?
    private var pendingHoldEndEffectiveUptime: TimeInterval?
    private var pendingPriorEndTask: Task<Void, Never>?
    private var retiredHoldEnds: [UInt64: PendingRetiredEnd] = [:]
    private var activeRetiredHoldTasks: [UInt64: Task<Void, Never>] = [:]
    private var toggleDictationState: ToggleDictationState = .idle
    private var toggleTapEligible = false
    private var toggleTapInvalidated = false
    private var toggleStartActionAt: Date?
    private var lastToggleTapActionAt: Date?
    private var lastToggleStopActionAt: Date?
    private var toggleStopFinalizing = false
    private var pendingToggleRestart = false
    private var doubleTapPhase: DoubleTapPhase = .idle
    nonisolated private let doubleTapOffMainGate = OSAllocatedUnfairLock<DoubleTapOffMainGateState>(
        initialState: DoubleTapOffMainGateState()
    )
    private var nonTriggerModifierHeld = false
    private var holdCaptureGeneration: UInt64 = 0
    private var activeCaptureGeneration: UInt64?
    private var startTaskCaptureGeneration: UInt64?
    private var startTaskRejected = false
    private var doubleTapGapTimerTask: Task<Void, Never>?
    private var currentTriggerDownUptime: TimeInterval?
    private var activeHoldEndTask: (id: UUID, task: Task<Void, Never>)?
    private var captureTriggerStateMachine = CaptureTriggerStateMachine()
    private var escapeKeyDown = false
    private(set) var lastTriggerSource = "None"
    private var keyStateOverrides: [CGKeyCode: Bool] = [:]

    nonisolated func isDoubleTapWindowActive(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        doubleTapOffMainGate.withLock { state in
            guard let deadline = state.deadlineUptime else { return false }
            return now <= deadline
        }
    }

    nonisolated private func armDoubleTapWindowDeadlineIfEnabled(from uptime: TimeInterval) {
        doubleTapOffMainGate.withLock { state in
            guard state.enabled else { return }
            state.deadlineUptime = uptime + Self.doubleTapMaxGapDuration
        }
    }

    nonisolated private func armDoubleTapWindowDeadline(from uptime: TimeInterval) {
        doubleTapOffMainGate.withLock { state in
            state.deadlineUptime = uptime + Self.doubleTapMaxGapDuration
        }
    }

    nonisolated private func clearDoubleTapWindowDeadline() {
        doubleTapOffMainGate.withLock { state in
            state.deadlineUptime = nil
        }
    }

    @MainActor
    private func syncOffMainDoubleTapGateEnabled() {
        let enabled = (mode == .hold) && doubleTapLockEnabled
        doubleTapOffMainGate.withLock { state in
            state.enabled = enabled
            if !enabled {
                state.deadlineUptime = nil
            }
        }
    }

    private var isAwaitingDoubleTapSecondPress: Bool {
        if case .awaitingSecondPress = doubleTapPhase {
            return true
        }
        return false
    }

    private func clearDoubleTapGapTimer() {
        doubleTapGapTimerTask?.cancel()
        doubleTapGapTimerTask = nil
    }

    private func armDoubleTapGapTimer(for captureGeneration: UInt64) {
        clearDoubleTapGapTimer()
        let doubleTapGapSleep = self.doubleTapGapSleep
        doubleTapGapTimerTask = Task { [weak self] in
            try? await doubleTapGapSleep(Self.doubleTapGapTimerDuration)
            guard !Task.isCancelled, let self else { return }
            self.handleDoubleTapGapTimerExpired(captureGeneration: captureGeneration)
        }
    }

    private func handleDoubleTapGapTimerExpired(captureGeneration: UInt64) {
        guard case .awaitingSecondPress(let firstReleasedAt, let awaitingGeneration) = doubleTapPhase,
              awaitingGeneration == captureGeneration else {
            return
        }
        clearDoubleTapGapTimer()
        clearDoubleTapWindowDeadline()
        doubleTapPhase = .idle
        lastTriggerSource = "doubleTap: gapExpired"
        endActiveHoldCapture(
            expectedGeneration: captureGeneration,
            stopUptime: firstReleasedAt,
            effectiveEndUptime: firstReleasedAt
        )
    }

    private func invalidateDoubleTapCandidate(endCaptureIfAwaiting: Bool = true) {
        clearDoubleTapGapTimer()
        clearDoubleTapWindowDeadline()
        let awaitingInfo: (firstReleasedAt: TimeInterval, captureGeneration: UInt64)?
        if case .awaitingSecondPress(let firstReleasedAt, let captureGeneration) = doubleTapPhase {
            awaitingInfo = (firstReleasedAt, captureGeneration)
        } else {
            awaitingInfo = nil
        }
        doubleTapPhase = .idle
        if endCaptureIfAwaiting, let awaitingInfo {
            lastTriggerSource = "doubleTap: invalidated"
            endActiveHoldCapture(
                expectedGeneration: awaitingInfo.captureGeneration,
                stopUptime: awaitingInfo.firstReleasedAt,
                effectiveEndUptime: awaitingInfo.firstReleasedAt
            )
        }
    }

    private func currentUptime() -> TimeInterval {
        handlingEventUptime ?? nowProvider()
    }

    private var shouldObserveFnTrigger: Bool {
        triggers.contains(.fn)
    }

    private var shouldObserveRightOptionTrigger: Bool {
        triggers.contains(.rightOption)
    }

    private var shouldObserveCustomTrigger: Bool {
        !customKeyCodes.isEmpty
    }

    private var shouldObserveHIDKeyboard: Bool {
        shouldObserveFnTrigger || shouldObserveRightOptionTrigger || shouldObserveCustomTrigger
    }

    var isListening: Bool {
        eventTap != nil
            || globalFlagsMonitor != nil
            || localFlagsMonitor != nil
            || globalKeyMonitor != nil
            || localKeyMonitor != nil
            || pollingTask != nil
            || hidManager != nil
    }
    var hasAccessibilityPermission: Bool { Self.isAccessibilityTrusted(promptIfNeeded: false) }
    var hasInputMonitoringPermission: Bool { Self.hasListenEventAccess(promptIfNeeded: false) }

    init(
        commandChordSleep: @escaping (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        doubleTapGapSleep: @escaping (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        releaseConfirmationSleep: @escaping (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.commandChordSleep = commandChordSleep
        self.doubleTapGapSleep = doubleTapGapSleep
        self.releaseConfirmationSleep = releaseConfirmationSleep
        self.nowProvider = now
    }

    // MARK: - Setup

    func setup(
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
        resetObservedInputState()
        _ = refreshRegistration(promptIfNeeded: false)
    }

    func setup(
        trigger: HotkeyTrigger = .fn,
        mode: HotkeyMode = .hold,
        holdToTalkLockEnabled: Bool = true,
        doubleTapLockEnabled: Bool = false
    ) {
        setup(
            triggers: [trigger],
            mode: mode,
            holdToTalkLockEnabled: holdToTalkLockEnabled,
            doubleTapLockEnabled: doubleTapLockEnabled
        )
    }

    deinit {
        // Safety net: if `teardown()` was never called, the CGEventTap and its
        // CFRunLoopSource would leak and the input thread would keep spinning.
        // At deinit no other reference remains, so touching these is race-free.
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
        if let runLoopSource {
            inputRunLoop.performSync { runLoop in
                CFRunLoopRemoveSource(runLoop, runLoopSource, .commonModes)
            }
        }
        inputRunLoop.stop()
    }

    func teardown() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            inputRunLoop.performSync { runLoop in
                CFRunLoopRemoveSource(runLoop, src, .commonModes)
            }
        }
        if let globalFlagsMonitor {
            NSEvent.removeMonitor(globalFlagsMonitor)
        }
        if let localFlagsMonitor {
            NSEvent.removeMonitor(localFlagsMonitor)
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
        }
        pollingTask?.cancel()
        eventTapWatchdogTask?.cancel()
        clearTapReenableBackoff()
        if let hidManager {
            inputRunLoop.performSync { runLoop in
                IOHIDManagerUnscheduleFromRunLoop(hidManager, runLoop, CFRunLoopMode.commonModes.rawValue as CFString)
            }
            IOHIDManagerClose(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        eventTap = nil
        runLoopSource = nil
        hidManager = nil
        globalFlagsMonitor = nil
        localFlagsMonitor = nil
        globalKeyMonitor = nil
        localKeyMonitor = nil
        pollingTask = nil
        eventTapWatchdogTask = nil
        inputRunLoop.stop()
        resetObservedInputState()
    }

    func reconfigure(
        triggers: [HotkeyTrigger],
        mode: HotkeyMode,
        holdToTalkLockEnabled: Bool = true,
        doubleTapLockEnabled: Bool = false
    ) {
        let normalizedTriggers = HotkeyTrigger.normalizedList(triggers)
        let normalizedMode = mode.normalized
        if self.triggers == normalizedTriggers,
           self.mode == normalizedMode,
           self.holdToTalkLockEnabled == holdToTalkLockEnabled {
            if self.doubleTapLockEnabled != doubleTapLockEnabled {
                setDoubleTapLockEnabled(doubleTapLockEnabled)
            }
            return
        }

        if recordingLocked || isToggleDictationSessionInProgress {
            applyConfiguration(
                triggers: normalizedTriggers,
                mode: normalizedMode,
                holdToTalkLockEnabled: holdToTalkLockEnabled,
                doubleTapLockEnabled: doubleTapLockEnabled
            )
            resetTransientInputStatePreservingActiveSession()
            _ = refreshRegistration(promptIfNeeded: false)
            return
        }

        let endingMode = activeMode
        var pendingEnd: (stopUptime: TimeInterval, effectiveEndUptime: TimeInterval?)?
        if case .awaitingSecondPress(let firstReleasedAt, _) = doubleTapPhase {
            if startTaskHasFiredStart || startTask == nil {
                pendingEnd = (firstReleasedAt, firstReleasedAt)
            }
        } else if (recordingActive && activeHoldEndTask == nil && retiredHoldEnds.isEmpty)
            || activeCaptureGeneration != nil
            || (startTask != nil && startTaskHasFiredStart) {
            pendingEnd = (
                pendingHoldEndStopUptime ?? currentUptime(),
                pendingHoldEndEffectiveUptime
            )
        }

        if let existingStartTask = startTask, startTaskHasFiredStart {
            if let gen = startTaskCaptureGeneration {
                let resolvedStopUptime = pendingEnd?.stopUptime ?? pendingHoldEndStopUptime ?? currentUptime()
                let resolvedEffectiveEndUptime = pendingEnd?.effectiveEndUptime ?? pendingHoldEndEffectiveUptime
                retiredHoldEnds[gen] = PendingRetiredEnd(
                    mode: endingMode,
                    stopUptime: resolvedStopUptime,
                    effectiveEndUptime: resolvedEffectiveEndUptime,
                    startRejected: startTaskRejected
                )
                activeRetiredHoldTasks[gen] = existingStartTask
            }
            startTask = nil
            startTaskHasFiredStart = false
            startTaskCaptureGeneration = nil
            startTaskRejected = false
            applyConfiguration(
                triggers: normalizedTriggers,
                mode: normalizedMode,
                holdToTalkLockEnabled: holdToTalkLockEnabled,
                doubleTapLockEnabled: doubleTapLockEnabled
            )
            resetObservedInputState(clearRetiredHoldEnds: false)
        } else {
            let shouldScheduleEnd = (startTask == nil) ? pendingEnd : nil
            applyConfiguration(
                triggers: normalizedTriggers,
                mode: normalizedMode,
                holdToTalkLockEnabled: holdToTalkLockEnabled,
                doubleTapLockEnabled: doubleTapLockEnabled
            )
            resetObservedInputState(clearRetiredHoldEnds: false)
            if let end = shouldScheduleEnd {
                scheduleHoldEnd(
                    mode: endingMode,
                    stopUptime: end.stopUptime,
                    effectiveEndUptime: end.effectiveEndUptime
                )
            }
        }
        _ = refreshRegistration(promptIfNeeded: false)
    }

    func reconfigure(
        trigger: HotkeyTrigger,
        mode: HotkeyMode,
        holdToTalkLockEnabled: Bool = true,
        doubleTapLockEnabled: Bool = false
    ) {
        reconfigure(
            triggers: [trigger],
            mode: mode,
            holdToTalkLockEnabled: holdToTalkLockEnabled,
            doubleTapLockEnabled: doubleTapLockEnabled
        )
    }

    func setDoubleTapLockEnabled(_ enabled: Bool) {
        doubleTapLockEnabled = enabled
        syncOffMainDoubleTapGateEnabled()
        invalidateDoubleTapCandidate(endCaptureIfAwaiting: true)
    }

    private func applyConfiguration(
        triggers: [HotkeyTrigger],
        mode: HotkeyMode,
        holdToTalkLockEnabled: Bool,
        doubleTapLockEnabled: Bool
    ) {
        applyTriggers(triggers)
        self.mode = mode.normalized
        self.holdToTalkLockEnabled = holdToTalkLockEnabled
        self.doubleTapLockEnabled = doubleTapLockEnabled
        syncOffMainDoubleTapGateEnabled()
        spaceChordSuppressionState.setLockChordEnabled(holdToTalkLockEnabled)
    }

    private func applyTriggers(_ triggers: [HotkeyTrigger]) {
        self.triggers = HotkeyTrigger.normalizedList(triggers)
        syncCustomKeyCodes()
        spaceChordSuppressionState.updateTriggers(self.triggers)
    }

    private func syncCustomKeyCodes() {
        customKeyCodes = Set(triggers.compactMap { trigger in
            guard case .custom(let keyCode) = trigger else { return nil }
            return keyCode
        })
    }

    var isRecordingLocked: Bool {
        recordingLocked
    }

    func syncRecordingState(
        isActive: Bool,
        isLocked: Bool,
        isFinishing: Bool = false,
        startRejected: Bool = false
    ) {
        let isAwaitingPreStartGrace = startTask != nil && !startTaskHasFiredStart
        let triggerStillDown = hidTriggerPressed
            || keyEventTriggerDown
            || flagsTriggerDown
            || systemTriggerDown
            || pollTriggerDown
            || customTriggerPressed

        if (startRejected || (!isActive && !recordingActive)) && !retiredHoldEnds.isEmpty && !startTaskHasFiredStart {
            for gen in retiredHoldEnds.keys {
                retiredHoldEnds[gen]?.startRejected = true
            }
            recordingActive = isActive
            return
        }

        recordingActive = isActive
        if startRejected {
            recordingLocked = isActive ? isLocked : false
            if startTask != nil {
                startTaskRejected = true
            }
            pendingLockAfterStart = false
            pendingHoldEnd = false
            pendingForcedStop = false
            pendingHoldEndStopUptime = nil
            pendingHoldEndEffectiveUptime = nil
            pendingPriorEndTask = nil
            activeCaptureGeneration = nil
            clearDeferredLockChordAction()
            invalidateDoubleTapCandidate(endCaptureIfAwaiting: false)
        } else if isActive {
            recordingLocked = (isLocked || pendingLockAfterStart) && !pendingForcedStop
        } else {
            recordingLocked = isAwaitingPreStartGrace ? (pendingLockAfterStart && !pendingForcedStop) : false
        }

        let belongsToPriorHoldGeneration =
            (!activeRetiredHoldTasks.isEmpty || activeHoldEndTask != nil)
            && !isToggleDictationSessionInProgress

        var isToggleDictationFinishing = false
        if !isAwaitingPreStartGrace && !belongsToPriorHoldGeneration {
            isToggleDictationFinishing = (mode == .toggle || toggleDictationState != .idle)
                && activeMode == .dictation
                && !isActive
                && isFinishing
            toggleStopFinalizing = isToggleDictationFinishing

            if activeMode == .dictation {
                if isActive {
                    toggleStopFinalizing = false
                    if toggleDictationState != .stopping, (mode == .toggle || toggleDictationState != .idle) {
                        toggleDictationState = .active
                    }
                } else if isToggleDictationFinishing {
                    toggleDictationState = .stopping
                    pendingToggleRestart = false
                } else {
                    toggleDictationState = .idle
                    toggleStartActionAt = nil
                }
            }
        }

        if !isActive {
            if !isAwaitingPreStartGrace {
                if !startRejected {
                    if startTask != nil && startTaskHasFiredStart {
                        startTaskRejected = true
                    }
                    pendingLockAfterStart = false
                    pendingHoldEnd = false
                    pendingForcedStop = false
                    pendingHoldEndStopUptime = nil
                    pendingHoldEndEffectiveUptime = nil
                    activeCaptureGeneration = nil
                    clearDeferredLockChordAction()
                    invalidateDoubleTapCandidate(endCaptureIfAwaiting: false)
                }
                memoHoldSessionActive = false
                if holdTriggerReleaseConfirmationTask != nil {
                    clearHoldTriggerReleaseConfirmationTask()
                    if !triggerStillDown {
                        fnDown = false
                        currentTriggerDownUptime = nil
                        lockChordKeyDown = false
                        activeLockChordDownTimestamp = nil
                        refreshEventTapModeIfNeeded()
                    }
                }
            }
            pendingLockedStop = false
            // Note: lockChordKeyDown is intentionally NOT cleared here — it is
            // reset by the spacebar-up / trigger-up events.  Clearing it during
            // the async stop callback creates a race where a duplicate spacebar
            // event (HID + CGEventTap both fire for the same press) slips past
            // the guard and phantom-locks with no active recording.
            let preserveInProgressToggleTap = !isToggleDictationSessionInProgress
                && fnDown
                && toggleTapEligible
                && (!activeRetiredHoldTasks.isEmpty || activeHoldEndTask != nil)
            if !preserveInProgressToggleTap {
                toggleTapEligible = false
                toggleTapInvalidated = false
                clearToggleTapRescueTask()
            }

            if !isAwaitingPreStartGrace,
               !belongsToPriorHoldGeneration,
               !startRejected,
               !isToggleDictationFinishing,
               pendingToggleRestart,
               mode == .toggle {
                pendingToggleRestart = false
                Task { @MainActor [weak self] in
                    self?.startToggleDictation()
                }
            }
        }
    }

    @discardableResult
    func refreshRegistration(promptIfNeeded: Bool) -> Bool {
        let hasAccessibilityPermission = Self.isAccessibilityTrusted(promptIfNeeded: promptIfNeeded)
        let hasInputMonitoringPermission = Self.hasListenEventAccess(promptIfNeeded: promptIfNeeded)
        let shouldInstallGlobalMonitors = hasAccessibilityPermission || hasInputMonitoringPermission

        // Reinstall when the current trigger state changes the tap kind we need
        // (active suppression vs passive observation).
        if hasInputMonitoringPermission, eventTap != nil, eventTapRequestedMode != desiredEventTapMode {
            teardownEventTap()
        }

        if hasInputMonitoringPermission, eventTap == nil {
            installTap()
        } else if hasInputMonitoringPermission, let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: true)
        } else if !hasInputMonitoringPermission {
            teardownEventTap()
        }

        installEventMonitors(includeGlobal: shouldInstallGlobalMonitors)
        let shouldEnablePolling =
            Self.shouldUseSupplementalFnPolling(
                observesFn: shouldObserveFnTrigger,
                hasInputMonitoringPermission: hasInputMonitoringPermission
            )
            || Self.shouldUsePollingFallback(
                hasAccessibilityPermission: hasAccessibilityPermission,
                hasInputMonitoringPermission: hasInputMonitoringPermission
            )
        updatePollingFallback(
            isEnabled: shouldEnablePolling
        )
        updateEventTapWatchdog(isEnabled: Self.shouldRunEventTapWatchdog(
            hasInputMonitoringPermission: hasInputMonitoringPermission
        ))
        installHIDManagerIfNeeded(hasInputMonitoringPermission: hasInputMonitoringPermission)
        removeHIDManagerIfNeeded(hasInputMonitoringPermission: hasInputMonitoringPermission)

        if !shouldInstallGlobalMonitors {
            if let globalFlagsMonitor {
                NSEvent.removeMonitor(globalFlagsMonitor)
                self.globalFlagsMonitor = nil
            }
            if let globalKeyMonitor {
                NSEvent.removeMonitor(globalKeyMonitor)
                self.globalKeyMonitor = nil
            }
        }

        if shouldEnablePolling {
            log.debug("Hotkey polling active")
        }

        return isListening
    }

    nonisolated static func shouldUseSupplementalFnPolling(
        observesFn: Bool,
        hasInputMonitoringPermission: Bool
    ) -> Bool {
        observesFn && !hasInputMonitoringPermission
    }

    nonisolated static func shouldUsePollingFallback(
        hasAccessibilityPermission: Bool,
        hasInputMonitoringPermission: Bool
    ) -> Bool {
        !(hasAccessibilityPermission || hasInputMonitoringPermission)
    }

    nonisolated static func shouldRunEventTapWatchdog(hasInputMonitoringPermission: Bool) -> Bool {
        hasInputMonitoringPermission
    }

    // MARK: - CGEventTap

    private var desiredEventTapMode: EventTapMode {
        holdToTalkLockEnabled && shouldArmActiveSuppression
            ? .activeSuppression
            : .observeOnly
    }

    // Deliberately ignores lockChordKeyDown: a bare space press (no trigger
    // held) must not flip the tap to .defaultTap — rebuilding an active tap
    // around every space keystroke races the in-flight event's delivery and
    // can double the space in the focused app. Chord windows are covered by
    // the trigger state and an in-flight suppressed space sequence.
    private var shouldArmActiveSuppression: Bool {
        fnDown
            || hidTriggerPressed
            || keyEventTriggerDown
            || flagsTriggerDown
            || systemTriggerDown
            || pollTriggerDown
            || customTriggerPressed
            || spaceChordSuppressionState.requiresActiveSuppression()
    }

    nonisolated private func evaluateTapEvent(
        eventType type: CGEventType,
        keyCode: UInt16,
        flags: CGEventFlags,
        eventUptime: TimeInterval
    ) -> TapEventEvaluation {
        let triggerWasDown = spaceChordSuppressionState.anyObservedTriggerDown()
        spaceChordSuppressionState.observeEvent(eventType: type, keyCode: keyCode, flags: flags)
        let triggerIsDown = spaceChordSuppressionState.anyObservedTriggerDown()

        let triggerBecameDown: Bool
        if !triggerWasDown && triggerIsDown {
            triggerBecameDown = true
        } else {
            triggerBecameDown = false
            if triggerWasDown && !triggerIsDown {
                armDoubleTapWindowDeadlineIfEnabled(from: eventUptime)
            }
        }

        let shouldSuppressEvent = spaceChordSuppressionState.shouldSuppressEvent(
            eventType: type,
            keyCode: keyCode,
            flags: flags
        )
        let shouldRefreshTapMode =
            type == .flagsChanged
            || keyCode == 49
            || spaceChordSuppressionState.observesKeyCode(keyCode)
            || shouldSuppressEvent

        // Skip MainActor dispatch for typing keys we don't observe and that can't affect trigger state.
        let isKeyEvent = type == .keyDown || type == .keyUp
        let mustDispatch =
            !isKeyEvent
            || keyCode == Self.escapeKeyCode
            || keyCode == 49
            || spaceChordSuppressionState.observesKeyCode(keyCode)
            || triggerIsDown
            || isDoubleTapWindowActive(now: eventUptime)

        return TapEventEvaluation(
            triggerBecameDown: triggerBecameDown,
            shouldSuppressEvent: shouldSuppressEvent,
            shouldRefreshTapMode: shouldRefreshTapMode,
            mustDispatch: mustDispatch
        )
    }

    private func installTap() {
        guard eventTap == nil else { return }

        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
            | CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.keyUp.rawValue)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let tapCallback: CGEventTapCallBack = { _, type, event, refcon -> Unmanaged<CGEvent>? in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()

            // Re-enable on tap-disable so hotkeys recover without waiting for the 5s watchdog.
            // Timeout disables go through backoff: re-arming instantly while the process
            // is stalling turns one stall into sustained system-wide keyboard latency.
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                manager.spaceChordSuppressionState.resetObservedTriggerState()
                if type == .tapDisabledByTimeout {
                    Task { @MainActor in manager.handleTapDisabledByTimeout() }
                } else {
                    Task { @MainActor in manager.reenableEventTapIfNeeded() }
                }
                return Unmanaged.passUnretained(event)
            }

            // Extract scalar values synchronously — CGEvent is not Sendable.
            // The field is an Int64 and a trap here would take down the tap.
            let keyCode = HotkeyManager.eventKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            // Space keeps its source press time so a late copy still dedupes
            // against the consumed press (see sourceUptime(ofEventTimestamp:)).
            let eventUptime = keyCode == 49
                ? HotkeyManager.sourceUptime(ofNanoseconds: event.timestamp)
                : HotkeyManager.uptime(ofEventTimestamp: event.timestamp)
            let isAutorepeat = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let evaluation = manager.evaluateTapEvent(
                eventType: type,
                keyCode: keyCode,
                flags: flags,
                eventUptime: eventUptime
            )
            if evaluation.triggerBecameDown {
                manager.triggerDownOffMainHandler.withLock { $0 }?()
            }
            if evaluation.mustDispatch {
                Task { @MainActor in manager.handleRawEvent(eventType: type, keyCode: keyCode, flags: flags, eventUptime: eventUptime, isAutorepeat: isAutorepeat) }
            }
            if evaluation.shouldRefreshTapMode {
                Task { @MainActor in manager.refreshEventTapModeIfNeeded() }
            }
            return evaluation.shouldSuppressEvent ? nil : Unmanaged.passUnretained(event)
        }

        // An active (.defaultTap) tap makes every keystroke on the system wait on
        // this process, so keep the idle tap passive and arm active suppression
        // only around trigger+Space lock-chord windows.
        let requestedMode = desiredEventTapMode
        var resolvedMode = requestedMode
        var tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: resolvedMode.options,
            eventsOfInterest: mask,
            callback: tapCallback,
            userInfo: selfPtr
        )

        if tap == nil, resolvedMode == .activeSuppression {
            resolvedMode = .observeOnly
            tap = CGEvent.tapCreate(
                tap: .cghidEventTap,
                place: .headInsertEventTap,
                options: resolvedMode.options,
                eventsOfInterest: mask,
                callback: tapCallback,
                userInfo: selfPtr
            )
        }

        guard let resolvedTap = tap else {
            print("[HotkeyManager] CGEventTap creation failed — check Accessibility permission")
            return
        }

        spaceChordSuppressionState.setCanSuppressEvents(resolvedMode == .activeSuppression)

        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, resolvedTap, 0)
        inputRunLoop.performSync { runLoop in
            CFRunLoopAddSource(runLoop, src, .commonModes)
        }
        CGEvent.tapEnable(tap: resolvedTap, enable: true)

        eventTap = resolvedTap
        runLoopSource = src
        eventTapRequestedMode = requestedMode
    }

    private func reenableEventTapIfNeeded() {
        if let tapReenableBlockedUntil, Date() < tapReenableBlockedUntil { return }
        guard eventTapRequestedMode == desiredEventTapMode else {
            refreshEventTapModeIfNeeded()
            return
        }
        guard let tap = eventTap, !CGEvent.tapIsEnabled(tap: tap) else { return }
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func refreshEventTapModeIfNeeded() {
        guard eventTap != nil else { return }
        guard eventTapRequestedMode != desiredEventTapMode else { return }
        teardownEventTap()
        installTap()
    }

    private func handleTapDisabledByTimeout() {
        let delay = tapReenableBackoff.recordTimeout()
        guard delay > 0 else {
            reenableEventTapIfNeeded()
            return
        }

        log.warning("event tap timed out x\(self.tapReenableBackoff.consecutiveTimeouts, privacy: .public); re-enabling in \(delay, privacy: .public)s")
        tapReenableBlockedUntil = Date().addingTimeInterval(delay)
        tapReenableTask?.cancel()
        tapReenableTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.tapReenableBlockedUntil = nil
                self.reenableEventTapIfNeeded()
            }
        }
    }

    private func clearTapReenableBackoff() {
        tapReenableTask?.cancel()
        tapReenableTask = nil
        tapReenableBlockedUntil = nil
        tapReenableBackoff = EventTapReenableBackoff()
    }

    private func stopInputRunLoopIfIdle() {
        guard eventTap == nil, hidManager == nil else { return }
        inputRunLoop.stop()
    }

    private func teardownEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            inputRunLoop.performSync { runLoop in
                CFRunLoopRemoveSource(runLoop, src, .commonModes)
            }
        }
        spaceChordSuppressionState.setCanSuppressEvents(false)
        clearTapReenableBackoff()
        eventTap = nil
        runLoopSource = nil
        eventTapRequestedMode = nil
        stopInputRunLoopIfIdle()
    }

    private func installEventMonitors(includeGlobal: Bool) {
        if includeGlobal, globalFlagsMonitor == nil {
            globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleFlagsChanged(modifierFlags: event.modifierFlags, keyCode: event.keyCode)
                }
            }
        }

        if localFlagsMonitor == nil {
            localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleFlagsChanged(modifierFlags: event.modifierFlags, keyCode: event.keyCode)
                }
                return event
            }
        }

        if includeGlobal, globalKeyMonitor == nil {
            globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp, .systemDefined]) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleAppKitEvent(event)
                }
            }
        }

        if localKeyMonitor == nil {
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .systemDefined]) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleAppKitEvent(event)
                }
                return event
            }
        }
    }

    private func startPollingIfNeeded() {
        guard pollingTask == nil else { return }

        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                let interval: Duration? = await MainActor.run { [weak self] in
                    guard let self else { return nil }
                    self.pollHotkeyState()
                    return self.currentPollingInterval()
                }
                try? await Task.sleep(for: interval ?? Self.idlePollingInterval)
            }
        }
    }

    private func stopPollingIfNeeded() {
        guard pollingTask != nil else { return }
        pollingTask?.cancel()
        pollingTask = nil

        let hadPollingState = pollTriggerDown || pollControlDown
        pollTriggerDown = false
        pollControlDown = false
        if hadPollingState {
            refreshTriggerState(source: "pollFallback")
        }
    }

    private func updatePollingFallback(isEnabled: Bool) {
        if isEnabled {
            startPollingIfNeeded()
        } else {
            stopPollingIfNeeded()
        }
    }

    private func currentPollingInterval() -> Duration {
        pollTriggerDown || pollControlDown || lockChordKeyDown
            ? Self.activePollingInterval
            : Self.idlePollingInterval
    }

    private func startEventTapWatchdogIfNeeded() {
        guard eventTapWatchdogTask == nil else { return }

        eventTapWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { break }
                await self?.reenableEventTapAfterBackgroundProbe()
            }
        }
    }

    /// `CGEvent.tapIsEnabled` is a synchronous WindowServer round trip. Asked
    /// from the main actor every 5 s, it hung the app whenever WindowServer
    /// was busy (APPLE-IOS-A0). The watchdog probes from a background task
    /// (not the input thread, which must keep servicing the tap) and returns
    /// to the main actor only for the rare re-enable.
    private func reenableEventTapAfterBackgroundProbe() async {
        if let tapReenableBlockedUntil, Date() < tapReenableBlockedUntil { return }
        guard eventTapRequestedMode == desiredEventTapMode else {
            refreshEventTapModeIfNeeded()
            return
        }
        guard let tap = eventTap else { return }
        let probe = EventTapProbe(tap: tap)
        let isEnabled = await Task.detached(priority: .utility) { probe.isEnabled() }.value
        // The tap may have been replaced or put on timeout backoff meanwhile.
        guard !isEnabled, eventTap === tap else { return }
        if let tapReenableBlockedUntil, Date() < tapReenableBlockedUntil { return }
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func stopEventTapWatchdogIfNeeded() {
        eventTapWatchdogTask?.cancel()
        eventTapWatchdogTask = nil
    }

    private func updateEventTapWatchdog(isEnabled: Bool) {
        if isEnabled {
            startEventTapWatchdogIfNeeded()
        } else {
            stopEventTapWatchdogIfNeeded()
        }
    }

    private func pollHotkeyState() {
        var activeCustomKeys: Set<UInt16> = []
        for code in customKeyCodes {
            let isPressed = currentKeyState(CGKeyCode(code))
            if isPressed {
                activeCustomKeys.insert(code)
            }
        }
        customKeysDown = activeCustomKeys

        let isTriggerPressed =
            (shouldObserveFnTrigger && isFnPressedInCurrentState())
            || (shouldObserveRightOptionTrigger && isRightOptionPressedInCurrentState())
            || !activeCustomKeys.isEmpty

        let isControlPressed = CGEventSource.keyState(.hidSystemState, key: 59)
            || CGEventSource.keyState(.hidSystemState, key: 62)
            || CGEventSource.keyState(.combinedSessionState, key: 59)
            || CGEventSource.keyState(.combinedSessionState, key: 62)

        pollTriggerDown = isTriggerPressed
        pollControlDown = isControlPressed
        refreshTriggerState(source: "poll")
    }

    nonisolated private func evaluateHIDEvent(
        usagePage: UInt32,
        usage: UInt32,
        intValue: CFIndex,
        eventUptime: TimeInterval
    ) -> Bool {
        let isPressed = intValue != 0
        let triggerWasDown = spaceChordSuppressionState.anyObservedTriggerDown()
        let observedTrigger = spaceChordSuppressionState.observeHIDEvent(
            usagePage: usagePage,
            usage: usage,
            isPressed: isPressed
        )
        let triggerIsDown = spaceChordSuppressionState.anyObservedTriggerDown()

        let triggerBecameDown: Bool
        if !triggerWasDown && triggerIsDown {
            triggerBecameDown = true
        } else {
            triggerBecameDown = false
            if observedTrigger && !isPressed && !triggerIsDown {
                armDoubleTapWindowDeadlineIfEnabled(from: eventUptime)
            }
        }

        return triggerBecameDown
    }

    private func installHIDManagerIfNeeded(hasInputMonitoringPermission: Bool) {
        guard shouldObserveHIDKeyboard else { return }
        // IOHIDManagerOpen against keyboard devices can make macOS surface the
        // Input Monitoring privacy prompt. Only install it after the user has
        // already granted access; polling and AppKit monitors cover the launch
        // path without re-prompting.
        guard hasInputMonitoringPermission else { return }
        guard hidManager == nil else { return }

        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))

        let keyboardMatches: [[String: Int]] = [
            [
                kIOHIDDeviceUsagePageKey: Int(kHIDPage_GenericDesktop),
                kIOHIDDeviceUsageKey: Int(kHIDUsage_GD_Keyboard),
            ],
            [
                kIOHIDDeviceUsagePageKey: Int(kHIDPage_GenericDesktop),
                kIOHIDDeviceUsageKey: Int(kHIDUsage_GD_Keypad),
            ],
        ]

        IOHIDManagerSetDeviceMatchingMultiple(manager, keyboardMatches as CFArray)
        IOHIDManagerRegisterInputValueCallback(manager, { context, _, _, value in
            guard let context else { return }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(context).takeUnretainedValue()
            let element = IOHIDValueGetElement(value)
            let usagePage = UInt32(IOHIDElementGetUsagePage(element))
            let usage = UInt32(IOHIDElementGetUsage(element))
            let intValue = IOHIDValueGetIntegerValue(value)
            let isSpacebar = usagePage == UInt32(kHIDPage_KeyboardOrKeypad) && usage == 0x2C
            let eventUptime = isSpacebar
                ? HotkeyManager.sourceUptime(ofMachTicks: IOHIDValueGetTimeStamp(value))
                : HotkeyManager.uptime(ofEventTimestamp: IOHIDValueGetTimeStamp(value))
            let triggerBecameDown = manager.evaluateHIDEvent(
                usagePage: usagePage,
                usage: usage,
                intValue: intValue,
                eventUptime: eventUptime
            )
            if triggerBecameDown {
                manager.triggerDownOffMainHandler.withLock { $0 }?()
            }
            Task { @MainActor in
                manager.handleHIDValue(usagePage: usagePage, usage: usage, intValue: intValue, eventUptime: eventUptime)
            }
        }, Unmanaged.passUnretained(self).toOpaque())
        inputRunLoop.performSync { runLoop in
            IOHIDManagerScheduleWithRunLoop(manager, runLoop, CFRunLoopMode.commonModes.rawValue as CFString)
        }

        let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openResult == kIOReturnSuccess else {
            inputRunLoop.performSync { runLoop in
                IOHIDManagerUnscheduleFromRunLoop(manager, runLoop, CFRunLoopMode.commonModes.rawValue as CFString)
            }
            stopInputRunLoopIfIdle()
            return
        }

        hidManager = manager
    }

    private func removeHIDManagerIfNeeded(hasInputMonitoringPermission: Bool) {
        guard (!shouldObserveHIDKeyboard || !hasInputMonitoringPermission), let hidManager else { return }

        inputRunLoop.performSync { runLoop in
            IOHIDManagerUnscheduleFromRunLoop(hidManager, runLoop, CFRunLoopMode.commonModes.rawValue as CFString)
        }
        IOHIDManagerClose(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.hidManager = nil
        stopInputRunLoopIfIdle()
    }

    private func handleHIDValue(usagePage: UInt32, usage: UInt32, intValue: CFIndex, eventUptime: TimeInterval? = nil) {
        handlingEventUptime = eventUptime
        defer { handlingEventUptime = nil }
        guard shouldObserveHIDKeyboard else { return }
        let isPressed = intValue != 0
        let keyboardPage = UInt32(kHIDPage_KeyboardOrKeypad)

        let isFnUsage = usagePage == 0xFF && usage == 0x03
        let isGlobeKeyUsage = usagePage == keyboardPage && usage == 0xB3
        let isRightOptionUsage = usagePage == keyboardPage && usage == 0xE6
        let isLeftControlUsage = usagePage == keyboardPage && usage == 0xE0
        let isRightControlUsage = usagePage == keyboardPage && usage == 0xE4
        // HID usage 0x2C = Spacebar on the keyboard page.
        // Detected here because macOS may consume ctrl+space (input-source switching)
        // before it reaches CGEventTap / NSEvent monitors, preventing the lock chord
        // from firing during memo recording (fn+ctrl held).
        let isSpacebarUsage = usagePage == keyboardPage && usage == 0x2C

        if isFnUsage || isGlobeKeyUsage {
            hidFnDown = isPressed
        }
        if isRightOptionUsage {
            hidRightOptionDown = isPressed
        }
        if isLeftControlUsage || isRightControlUsage {
            hidControlDown = isPressed
            if isPressed && !isControlConfiguredAsTrigger {
                invalidateDoubleTapCandidate()
            }
        }
        if isSpacebarUsage {
            if isPressed {
                handleLockChordKeyDown(eventUptime: eventUptime)
            } else {
                handleLockChordKeyUp(eventUptime: eventUptime)
            }
            return
        }

        guard isFnUsage || isGlobeKeyUsage || isRightOptionUsage || isLeftControlUsage || isRightControlUsage else {
            return
        }

        refreshTriggerState(source: "hid")
    }

    private static func isAccessibilityTrusted(promptIfNeeded: Bool) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: promptIfNeeded] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private static func hasListenEventAccess(promptIfNeeded: Bool) -> Bool {
        if promptIfNeeded {
            return CGRequestListenEventAccess()
        }

        return CGPreflightListenEventAccess()
    }

    // MARK: - Event handling

    /// Handles pre-extracted event data from the CGEventTap callback.
    /// Values are extracted synchronously in the callback to avoid passing CGEvent across actor boundaries.
    private func handleRawEvent(
        eventType: CGEventType,
        keyCode: UInt16,
        flags: CGEventFlags,
        eventUptime: TimeInterval? = nil,
        isAutorepeat: Bool = false
    ) {
        handlingEventUptime = eventUptime
        defer { handlingEventUptime = nil }
        let modifierFlags = NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue))

        switch eventType {
        case .flagsChanged:
            handleFlagsChanged(modifierFlags: modifierFlags, keyCode: keyCode)
        case .keyDown, .keyUp:
            let appKitType: NSEvent.EventType = eventType == .keyDown ? .keyDown : .keyUp
            handleKeyEvent(type: appKitType, keyCode: keyCode, eventUptime: eventUptime, isAutorepeat: isAutorepeat)
        default:
            break
        }
    }

    private func handleAppKitEvent(_ event: NSEvent) {
        let now = nowProvider()
        let eventUptime: TimeInterval
        if (event.type == .keyDown || event.type == .keyUp), event.keyCode == 49 {
            // Space keeps its source press time even when delivered late.
            eventUptime = Self.sourceUptime(ofAppKitTimestamp: event.timestamp, now: now)
        } else {
            eventUptime = (event.timestamp > 0 && abs(now - event.timestamp) <= Self.maximumEventClockSkew)
                ? event.timestamp
                : now
        }
        handlingEventUptime = eventUptime
        defer { handlingEventUptime = nil }
        switch event.type {
        case .keyDown, .keyUp:
            let isAutorepeat = event.type == .keyDown && event.isARepeat
            handleKeyEvent(type: event.type, keyCode: event.keyCode, eventUptime: eventUptime, isAutorepeat: isAutorepeat)
        case .systemDefined:
            handleSystemDefinedEvent(event)
        default:
            break
        }
    }

    private func handleFlagsChanged(modifierFlags: NSEvent.ModifierFlags, keyCode: UInt16) {
        handleCommandChord(modifierFlags: modifierFlags)

        let hasNonTriggerModifier = hasNonTriggerModifierPressed(
            modifierFlags: modifierFlags,
            changedKeyCode: keyCode
        )
        nonTriggerModifierHeld = hasNonTriggerModifier
        let isCapsLockToggle = keyCode == 57 && !customKeyCodes.contains(57)
        if hasNonTriggerModifier || isCapsLockToggle {
            invalidateDoubleTapCandidate()
        }

        let modifierPressed = isCustomModifierPressed(
            modifierFlags: modifierFlags,
            keyCode: keyCode
        )
        flagsControlDown = modifierFlags.contains(.control)
        flagsFnDown = shouldObserveFnTrigger && isFnPressed(modifierFlags: modifierFlags, keyCode: keyCode)
        if shouldObserveRightOptionTrigger,
           SideSpecificModifierKey.shouldUpdateState(for: 61, modifierFlags: modifierFlags, changedKeyCode: keyCode) {
            flagsRightOptionDown = isRightOptionPressed(modifierFlags: modifierFlags)
        } else if !shouldObserveRightOptionTrigger {
            flagsRightOptionDown = false
        }
        updateCustomModifierState(modifierFlags: modifierFlags, changedKeyCode: keyCode)

        if mode == .toggle,
           fnDown,
           modifierPressed,
           !isObservedTriggerKeyCode(keyCode) {
            let isControlMemoChordPromotion =
                (keyCode == 59 || keyCode == 62)
                && !isControlConfiguredAsTrigger
                && !isToggleDictationSessionInProgress
            if !isControlMemoChordPromotion {
                invalidateToggleTapCandidate()
            }
        }

        refreshTriggerState(source: "flagsChanged")
    }

    private func hasNonTriggerModifierPressed(
        modifierFlags: NSEvent.ModifierFlags,
        changedKeyCode: UInt16
    ) -> Bool {
        if modifierFlags.contains(.function),
           !shouldObserveFnTrigger,
           !customKeyCodes.contains(63),
           !customKeyCodes.contains(0xB3) {
            return true
        }

        let families: [(NSEvent.ModifierFlags, UInt16, UInt16)] = [
            (.shift, 56, 60),
            (.control, 59, 62),
            (.option, 58, 61),
            (.command, 55, 54),
        ]
        for (familyFlag, leftCode, rightCode) in families where modifierFlags.contains(familyFlag) {
            let leftObserved = isObservedTriggerKeyCode(leftCode)
            let rightObserved = isObservedTriggerKeyCode(rightCode)
            if !leftObserved && !rightObserved {
                return true
            }
            if !leftObserved,
               SideSpecificModifierKey.isPressed(keyCode: leftCode, modifierFlags: modifierFlags) == true
                || (changedKeyCode == leftCode && isCustomModifierPressed(modifierFlags: modifierFlags, keyCode: leftCode)) {
                return true
            }
            if !rightObserved,
               SideSpecificModifierKey.isPressed(keyCode: rightCode, modifierFlags: modifierFlags) == true
                || (changedKeyCode == rightCode && isCustomModifierPressed(modifierFlags: modifierFlags, keyCode: rightCode)) {
                return true
            }
        }

        return false
    }

    private func handleCommandChord(modifierFlags: NSEvent.ModifierFlags) {
        let transition = captureTriggerStateMachine.handleCommandChord(
            functionDown: modifierFlags.contains(.function),
            shiftDown: modifierFlags.contains(.shift),
            configuration: captureTriggerConfiguration
        )

        if transition.shouldCancelPendingHoldTrigger || transition.action != nil {
            invalidateDoubleTapCandidate()
        }

        if transition.shouldCancelPendingHoldTrigger {
            cancelPendingTriggerForCommandChord()
        }

        switch transition.action {
        case .startOrToggleCommand:
            Task { @MainActor [weak self] in
                if let onCommandStart = self?.onCommandStart {
                    await onCommandStart()
                } else {
                    await self?.onCommandToggle?()
                }
            }
        case .endCommand:
            if let onCommandEnd {
                Task { @MainActor in
                    await onCommandEnd()
                }
            }
        case nil:
            break
        }
    }

    private func handleKeyEvent(
        type: NSEvent.EventType,
        keyCode: UInt16,
        eventUptime: TimeInterval? = nil,
        isAutorepeat: Bool = false
    ) {
        if keyCode == Self.escapeKeyCode {
            handleEscapeKeyEvent(type: type)
            return
        }

        if type == .keyDown, keyCode != 49, !isObservedTriggerKeyCode(keyCode) {
            invalidateDoubleTapCandidate()
        }

        if customKeyCodes.contains(keyCode), !KeyCodeNames.isModifierKey(keyCode) {
            if type == .keyDown {
                customKeysDown.insert(keyCode)
            } else if type == .keyUp {
                customKeysDown.remove(keyCode)
            }
            refreshTriggerState(source: "customKey")

            if keyCode == 49 {
                return
            }
        }

        if mode == .toggle,
           fnDown,
           type == .keyDown,
           !isObservedTriggerKeyCode(keyCode) {
            invalidateToggleTapCandidate()
        }

        if isObservedModifierTriggerKeyCode(keyCode) {
            switch type {
            case .keyDown:
                keyEventTriggerDown = true
            case .keyUp:
                keyEventTriggerDown = false
            default:
                break
            }
            refreshTriggerState(source: "keyEvent")
            return
        }

        if keyCode == 49 {
            switch type {
            case .keyDown:
                handleLockChordKeyDown(eventUptime: eventUptime, isAutorepeat: isAutorepeat)
            case .keyUp:
                handleLockChordKeyUp(eventUptime: eventUptime)
            default:
                break
            }
            return
        }
    }

    private func handleEscapeKeyEvent(type: NSEvent.EventType) {
        switch type {
        case .keyDown:
            guard !escapeKeyDown else { return }
            resetObservedInputState()
            escapeKeyDown = true
            lastTriggerSource = "escape: cancel"
            Task { [weak self] in
                await self?.onCancel?()
            }
        case .keyUp:
            escapeKeyDown = false
        default:
            break
        }
    }

    /// Key code from a CGEvent's Int64 keycode field. A value outside UInt16
    /// maps to `.max`, which matches no observed key, instead of trapping
    /// inside the event tap.
    nonisolated static func eventKeyCode(_ rawValue: Int64) -> UInt16 {
        UInt16(exactly: rawValue) ?? .max
    }

    /// Packed key data of a `.systemDefined` event lives in the low 32 bits of
    /// `data1`. `data1` is a 64-bit Int, and `Int32(data1)` trapped on events
    /// whose value doesn't fit (APPLE-IOS-YH, mostly macOS 27).
    nonisolated static func systemDefinedKeyData(_ data1: Int) -> UInt32 {
        UInt32(truncatingIfNeeded: data1)
    }

    private func handleSystemDefinedEvent(_ event: NSEvent) {
        guard shouldObserveFnTrigger else { return }

        let rawData = Self.systemDefinedKeyData(event.data1)
        let keyCode = UInt16((rawData & 0xFFFF0000) >> 16)
        let state = UInt8((rawData & 0x0000FF00) >> 8)
        let isDown = state == 0x0A
        let isUp = state == 0x0B

        // .systemDefined events do not support NSEvent.keyCode. Only trust the packed data payload.
        guard keyCode == 0xB3 || keyCode == 63 else {
            return
        }

        if isDown || isUp {
            systemTriggerDown = isDown
            refreshTriggerState(source: "systemDefined")
        }
    }

    private var isToggleDictationSessionInProgress: Bool {
        toggleDictationState != .idle
    }

    private var isMemoHoldSessionInProgress: Bool {
        activeMode == .memo && (memoHoldSessionActive || recordingActive || startTask != nil || recordingLocked)
    }

    private var isControlCurrentlyPressed: Bool {
        (hidControlDown || flagsControlDown || pollControlDown) && !isControlConfiguredAsTrigger
    }

    private func beginToggleTapCandidate() {
        fnDown = true
        toggleTapEligible = true
        toggleTapInvalidated = false
        armToggleTapRescue()
    }

    private func invalidateToggleTapCandidate() {
        guard toggleTapEligible else { return }
        captureGestureStartedUptime = nil
        toggleTapInvalidated = true
        clearToggleTapRescueTask()
    }

    private func handleToggleTriggerUp() {
        defer {
            toggleTapEligible = false
            toggleTapInvalidated = false
            clearToggleTapRescueTask()
        }

        guard toggleTapEligible, !toggleTapInvalidated else { return }
        let now = Date()

        guard !shouldSuppressToggleTapBounce(now: now) else {
            lastTriggerSource = "toggle: bounceSuppressed"
            return
        }

        switch toggleDictationState {
        case .idle:
            noteToggleTapAction(at: now)
            startToggleDictation(startedAt: now)
        case .starting, .active:
            guard canStopToggleDictation(now: now) else {
                lastTriggerSource = "toggle: stopSuppressed"
                return
            }
            noteToggleTapAction(at: now)
            noteToggleStopAction(at: now)
            requestToggleDictationStop()
        case .stopping:
            guard mode == .toggle, !toggleStopFinalizing else {
                lastTriggerSource = "toggle: finishingSuppressed"
                return
            }
            noteToggleTapAction(at: now)
            pendingToggleRestart = true
        }
    }

    private func startToggleDictation(startedAt: Date = Date()) {
        let resolvedPriorEndTask = activeHoldEndTask?.task ?? activeRetiredHoldTasks.max(by: { $0.key < $1.key })?.value
        activeMode = .dictation
        toggleDictationState = .starting
        toggleStartActionAt = startedAt
        pendingPriorEndTask = resolvedPriorEndTask
        startTask?.cancel()
        startTaskHasFiredStart = false
        startTaskCaptureGeneration = nil
        startTaskRejected = false
        startTask = Task { [weak self] in
            if let resolvedPriorEndTask {
                await resolvedPriorEndTask.value
                guard !Task.isCancelled else { return }
            }
            guard let self, !Task.isCancelled else { return }
            guard self.toggleDictationState == .starting else {
                self.startTask = nil
                self.startTaskHasFiredStart = false
                self.pendingPriorEndTask = nil
                return
            }
            self.startTaskHasFiredStart = true
            self.pendingPriorEndTask = nil
            await self.fireStart(mode: .dictation)
            guard !Task.isCancelled else { return }
            self.startTask = nil
            self.startTaskHasFiredStart = false
            if self.toggleDictationState == .starting {
                self.toggleDictationState = self.recordingActive ? .active : .idle
            }
        }
    }

    private func requestToggleDictationStop() {
        toggleDictationState = .stopping
        Task { [weak self] in
            await self?.fireEnd(mode: .dictation)
        }
    }

    private func noteToggleTapAction(at date: Date) {
        lastToggleTapActionAt = date
    }

    private func noteToggleStopAction(at date: Date) {
        lastToggleStopActionAt = date
    }

    private func shouldSuppressToggleTapBounce(now: Date) -> Bool {
        if let lastToggleTapActionAt,
           now.timeIntervalSince(lastToggleTapActionAt) < Self.toggleTapActionCooldown {
            return true
        }

        if let lastToggleStopActionAt,
           now.timeIntervalSince(lastToggleStopActionAt) < Self.toggleStopBounceCooldown {
            return true
        }

        return false
    }

    private func canStopToggleDictation(now: Date) -> Bool {
        guard let toggleStartActionAt else { return true }
        return now.timeIntervalSince(toggleStartActionAt) >= Self.toggleStopArmDelay
    }

    private func isObservedTriggerKeyCode(_ keyCode: UInt16) -> Bool {
        if keyCode == 63, shouldObserveFnTrigger {
            return true
        }

        if keyCode == 0xB3, shouldObserveFnTrigger {
            return true
        }

        if keyCode == 61, shouldObserveRightOptionTrigger {
            return true
        }

        return customKeyCodes.contains(keyCode)
    }

    private func isObservedModifierTriggerKeyCode(_ keyCode: UInt16) -> Bool {
        isObservedTriggerKeyCode(keyCode) && (KeyCodeNames.isModifierKey(keyCode) || keyCode == 0xB3)
    }

    private func isDuplicateOfConsumedGapSpaceDown(at timestamp: TimeInterval, isAutorepeat: Bool = false) -> Bool {
        guard let consumed = consumedGapSpacePress else { return false }
        // A copy of the consumed down carries the same source press time.
        if abs(timestamp - consumed.downTimestamp) <= Self.consumedGapSpaceExactCopyTolerance {
            return true
        }
        // Once the consumed press's release has been seen, only a down that
        // happened before that release can be a copy of it; anything after is a
        // new physical press (another keyboard included).
        if let upTimestamp = consumed.upTimestamp {
            return timestamp < upTimestamp
        }
        // Still held: its autorepeats are the same press, whatever their time.
        if consumed.awaitingUp, isAutorepeat {
            return true
        }
        return timestamp <= consumed.downTimestamp + Self.consumedGapSpaceTimestampEpsilon
    }

    private func isDuplicateOfConsumedGapSpaceUp(at timestamp: TimeInterval) -> Bool {
        guard let consumed = consumedGapSpacePress, !consumed.awaitingUp else { return false }
        if timestamp <= consumed.downTimestamp + Self.consumedGapSpaceTimestampEpsilon {
            return true
        }
        if let upTimestamp = consumed.upTimestamp,
           timestamp <= upTimestamp + Self.consumedGapSpaceTimestampEpsilon {
            return true
        }
        return false
    }

    private func handleLockChordKeyDown(eventUptime: TimeInterval? = nil, isAutorepeat: Bool = false) {
        defer { refreshEventTapModeIfNeeded() }
        let eventTimestamp = eventUptime ?? currentUptime()
        if isDuplicateOfConsumedGapSpaceDown(at: eventTimestamp, isAutorepeat: isAutorepeat) {
            return
        }
        consumedGapSpacePress?.awaitingUp = false
        let wasAwaitingDoubleTap = isAwaitingDoubleTapSecondPress
        invalidateDoubleTapCandidate(endCaptureIfAwaiting: true)

        let triggerPressed = fnDown
            || hidTriggerPressed
            || keyEventTriggerDown
            || flagsTriggerDown
            || systemTriggerDown
            || pollTriggerDown
            || customTriggerPressed

        if wasAwaitingDoubleTap && !triggerPressed {
            consumedGapSpacePress = ConsumedGapSpacePress(
                downTimestamp: eventTimestamp,
                upTimestamp: nil,
                awaitingUp: true
            )
            return
        }

        guard holdToTalkLockEnabled else {
            if mode == .toggle, fnDown {
                invalidateToggleTapCandidate()
            }
            return
        }

        if mode == .toggle,
           !isMemoHoldSessionInProgress,
           !(isControlCurrentlyPressed && triggerPressed && !isToggleDictationSessionInProgress) {
            invalidateToggleTapCandidate()
            return
        }
        guard !lockChordKeyDown else { return }
        if !triggerPressed && !recordingLocked && (startTask != nil || recordingActive) {
            return
        }
        lockChordKeyDown = true
        activeLockChordDownTimestamp = eventTimestamp
        lockChordGraceTask?.cancel()

        if mode == .toggle,
           isControlCurrentlyPressed,
           !isMemoHoldSessionInProgress,
           !recordingLocked,
           !isToggleDictationSessionInProgress,
           triggerPressed {
            toggleTapEligible = false
            toggleTapInvalidated = false
            clearToggleTapRescueTask()
            pendingLockAfterStart = true
            beginHoldRecording(controlHeld: true)
            lastTriggerSource = "spaceChord: lockPending"
            return
        }

        if recordingLocked {
            guard triggerPressed else {
                deferredLockChordAction = .stopAfterTrigger
                lastTriggerSource = "spaceChord: stopPending"
                return
            }

            // If the trigger is already held, stop immediately so the chord has an
            // explicit effect instead of looking like a plain trigger tap.
            if fnDown {
                completeLockedStopUsingChord()
            } else {
                fnDown = true
                currentTriggerDownUptime = currentUptime()
                pendingLockedStop = true
                deferredLockChordAction = .stopAfterTrigger
                lastTriggerSource = "spaceChord: stopPending"
            }
            return
        }

        if pendingForcedStop || suppressNextTriggerUpEnd {
            return
        }

        if !triggerPressed {
            pendingLockAfterStart = true
            pendingHoldEnd = false
            pendingHoldEndStopUptime = nil
            pendingHoldEndEffectiveUptime = nil
            deferredLockChordAction = .lockAfterTrigger
            lastTriggerSource = "spaceChord: lockPending"
            return
        }

        if startTask != nil {
            recordingLocked = true
            pendingLockAfterStart = true
            pendingHoldEnd = false
            pendingHoldEndStopUptime = nil
            pendingHoldEndEffectiveUptime = nil
            deferredLockChordAction = .lockAfterTrigger
            lastTriggerSource = "spaceChord: lockPending"
            return
        }

        clearDeferredLockChordAction()
        requestRecordingLock()
    }

    private func handleLockChordKeyUp(eventUptime: TimeInterval? = nil) {
        defer { refreshEventTapModeIfNeeded() }
        let eventTimestamp = eventUptime ?? currentUptime()

        if let consumed = consumedGapSpacePress,
           consumed.awaitingUp,
           eventTimestamp >= consumed.downTimestamp {
            consumedGapSpacePress?.upTimestamp = eventTimestamp
            consumedGapSpacePress?.awaitingUp = false
            lockChordKeyDown = false
            activeLockChordDownTimestamp = nil
            clearPendingLockIfIdle()
            return
        }

        if let activeDown = activeLockChordDownTimestamp, eventTimestamp < activeDown {
            return
        }

        if !lockChordKeyDown && isDuplicateOfConsumedGapSpaceUp(at: eventTimestamp) {
            return
        }

        lockChordKeyDown = false
        activeLockChordDownTimestamp = nil

        guard deferredLockChordAction != .none, !fnDown else {
            clearPendingLockIfIdle()
            return
        }

        lockChordGraceTask?.cancel()
        lockChordGraceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.lockChordGraceDuration)
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard !self.lockChordKeyDown, !self.fnDown else { return }
                self.clearDeferredLockChordAction()
                self.clearPendingLockIfIdle()
            }
        }
    }

    private func refreshTriggerState(source: String) {
        defer { refreshEventTapModeIfNeeded() }

        let isTriggerPressed = hidTriggerPressed
            || keyEventTriggerDown
            || flagsTriggerDown
            || systemTriggerDown
            || pollTriggerDown
            || customTriggerPressed

        let isControlPressed = isControlCurrentlyPressed

        handleTriggerState(isPressed: isTriggerPressed, controlHeld: isControlPressed, source: source)
    }

    private func handleTriggerState(isPressed: Bool, controlHeld: Bool, source: String) {
        switch captureTriggerStateMachine.handleTriggerRefresh(isPressed: isPressed) {
        case .accept:
            break
        case .suppressUntilReleased:
            lastTriggerSource = "\(source): commandChordSuppressed"
            return
        }

        if isPressed {
            if holdTriggerReleaseConfirmationTask != nil {
                clearHoldTriggerReleaseConfirmationTask()
            }
        }

        if isPressed && !fnDown {
            lastTriggerSource = "\(source): down"
            log.info("trigger down (source=\(source, privacy: .public) control=\(controlHeld, privacy: .public) mode=\(String(describing: self.mode), privacy: .public))")
            onTriggerDown(controlHeld: controlHeld)
        } else if !isPressed && fnDown {
            if scheduleHoldTriggerReleaseConfirmationIfNeeded(source: source) {
                return
            }
            lastTriggerSource = "\(source): up"
            log.info("trigger up (source=\(source, privacy: .public))")
            onTriggerUp()
        } else if fnDown {
            lastTriggerSource = "\(source): hold"
            updateChordMode(controlHeld: controlHeld)
        }
    }

    private func onTriggerDown(controlHeld: Bool) {
        clearHoldTriggerReleaseConfirmationTask()
        suppressNextTriggerUpEnd = false
        let now = currentUptime()

        if recordingLocked {
            invalidateDoubleTapCandidate(endCaptureIfAwaiting: false)
            if deferredLockChordAction == .stopAfterTrigger {
                fnDown = true
                currentTriggerDownUptime = now
                clearDeferredLockChordAction()
                completeLockedStopUsingChord()
                return
            }

            fnDown = true
            currentTriggerDownUptime = now
            pendingLockedStop = true
            lastTriggerSource = "lockedTrigger: stopPending"
            return
        }

        if isToggleDictationSessionInProgress {
            invalidateDoubleTapCandidate(endCaptureIfAwaiting: false)
            currentTriggerDownUptime = now
            switch toggleDictationState {
            case .starting, .active, .stopping:
                beginToggleTapCandidate()
            case .idle:
                fnDown = true
                toggleTapEligible = false
                toggleTapInvalidated = true
            }
            return
        }

        let canTrackDoubleTap =
            mode == .hold
            && doubleTapLockEnabled
            && !controlHeld
            && !lockChordKeyDown
            && deferredLockChordAction == .none
            && !pendingLockAfterStart
            && !nonTriggerModifierHeld

        var priorEndTask: Task<Void, Never>?
        if case .awaitingSecondPress(let firstReleasedAt, let captureGeneration) = doubleTapPhase {
            let gap = now - firstReleasedAt
            if canTrackDoubleTap,
               !pendingForcedStop,
               activeCaptureGeneration == captureGeneration,
               activeMode == .dictation,
               gap >= 0,
               gap <= Self.doubleTapMaxGapDuration {
                clearDoubleTapGapTimer()
                clearDoubleTapWindowDeadline()
                doubleTapPhase = .secondPressDown(startedAt: now, captureGeneration: captureGeneration)
                fnDown = true
                currentTriggerDownUptime = now
                pendingHoldEnd = false
                pendingHoldEndStopUptime = nil
                pendingHoldEndEffectiveUptime = nil
                lastTriggerSource = "doubleTap: secondDown"
                return
            }
            clearDoubleTapGapTimer()
            clearDoubleTapWindowDeadline()
            doubleTapPhase = .idle
            priorEndTask = endActiveHoldCaptureForReplacement(
                expectedGeneration: captureGeneration,
                stopUptime: firstReleasedAt,
                effectiveEndUptime: firstReleasedAt
            )
        }

        captureGestureStartedUptime = now
        onCapturePreparation?()

        if mode == .toggle, !controlHeld, !isMemoHoldSessionInProgress {
            invalidateDoubleTapCandidate(endCaptureIfAwaiting: false)
            currentTriggerDownUptime = now
            switch toggleDictationState {
            case .idle, .starting, .active:
                beginToggleTapCandidate()
            case .stopping:
                fnDown = true
                toggleTapEligible = false
                toggleTapInvalidated = true
            }
            return
        }

        currentTriggerDownUptime = now
        let captureGeneration = beginHoldRecording(controlHeld: controlHeld, after: priorEndTask)
        if canTrackDoubleTap {
            doubleTapPhase = .firstPressDown(startedAt: now, captureGeneration: captureGeneration)
        } else {
            doubleTapPhase = .idle
        }
    }

    @discardableResult
    private func beginHoldRecording(
        controlHeld: Bool,
        after priorEndTask: Task<Void, Never>? = nil
    ) -> UInt64 {
        let resolvedPriorEndTask: Task<Void, Never>?
        if let priorEndTask {
            resolvedPriorEndTask = priorEndTask
        } else if startTask != nil && startTaskHasFiredStart {
            resolvedPriorEndTask = endActiveHoldCaptureForReplacement(
                expectedGeneration: startTaskCaptureGeneration,
                stopUptime: pendingHoldEndStopUptime ?? currentUptime(),
                effectiveEndUptime: pendingHoldEndEffectiveUptime
            )
        } else if let existingEndTask = activeHoldEndTask?.task {
            resolvedPriorEndTask = existingEndTask
        } else {
            resolvedPriorEndTask = activeRetiredHoldTasks.max(by: { $0.key < $1.key })?.value
        }

        fnDown = true
        if currentTriggerDownUptime == nil {
            currentTriggerDownUptime = currentUptime()
        }
        chordMode = controlHeld ? .memo : .dictation
        pendingHoldEnd = false
        pendingForcedStop = false
        pendingHoldEndStopUptime = nil
        pendingHoldEndEffectiveUptime = nil
        pendingPriorEndTask = resolvedPriorEndTask
        holdStartInitiatedUptime = nowProvider()
        hasPromotedCurrentHoldToMemo = false
        memoHoldSessionActive = controlHeld
        if pendingLockAfterStart || lockChordKeyDown || deferredLockChordAction == .lockAfterTrigger {
            recordingLocked = true
            clearDeferredLockChordAction()
        }

        activeMode = chordMode
        holdCaptureGeneration &+= 1
        let captureGeneration = holdCaptureGeneration
        activeCaptureGeneration = captureGeneration
        startTask?.cancel()
        startTaskHasFiredStart = false
        startTaskCaptureGeneration = captureGeneration
        startTaskRejected = false
        let startedMode = activeMode
        let shouldWaitForCommandChord = shouldDelayHoldStartForCommandChord(controlHeld: controlHeld)
        let commandChordSleep = self.commandChordSleep
        startTask = Task { [weak self] in
            if let resolvedPriorEndTask {
                await resolvedPriorEndTask.value
                guard !Task.isCancelled else { return }
            }
            if shouldWaitForCommandChord {
                try? await commandChordSleep(Self.commandChordGraceDuration)
                guard !Task.isCancelled else { return }
            }
            await self?.runHoldStartTask(
                mode: startedMode,
                captureGeneration: captureGeneration
            )
        }
        return captureGeneration
    }

    private func runHoldStartTask(
        mode startedMode: DictationMode,
        captureGeneration: UInt64,
        lockSourceOnPending: String? = nil
    ) async {
        defer {
            activeRetiredHoldTasks.removeValue(forKey: captureGeneration)
        }
        guard !Task.isCancelled,
              startTaskCaptureGeneration == captureGeneration,
              !startTaskRejected,
              activeCaptureGeneration == captureGeneration else {
            return
        }
        startTaskHasFiredStart = true
        pendingPriorEndTask = nil
        await fireStart(mode: startedMode)
        if let retired = retiredHoldEnds.removeValue(forKey: captureGeneration) {
            if !retired.startRejected && !Task.isCancelled {
                await fireEnd(
                    mode: retired.mode,
                    stopUptime: retired.stopUptime,
                    effectiveEndUptime: retired.effectiveEndUptime
                )
            }
            return
        }
        guard !Task.isCancelled,
              startTaskCaptureGeneration == captureGeneration else {
            return
        }
        startTask = nil
        startTaskHasFiredStart = false
        startTaskCaptureGeneration = nil
        let startWasRejected = startTaskRejected
        startTaskRejected = false
        guard !startWasRejected, activeCaptureGeneration == captureGeneration else {
            pendingHoldEnd = false
            pendingForcedStop = false
            pendingHoldEndStopUptime = nil
            pendingHoldEndEffectiveUptime = nil
            pendingLockAfterStart = false
            return
        }
        if pendingLockAfterStart && !pendingForcedStop {
            let source = lockSourceOnPending
                ?? (lastTriggerSource == "doubleTap: lockPending"
                    ? "doubleTap: lock"
                    : "spaceChord: lock")
            requestRecordingLock(source: source)
        }
        guard pendingHoldEnd, (pendingForcedStop || !fnDown) else { return }
        let stopUptime = pendingHoldEndStopUptime
        let effectiveEndUptime = pendingHoldEndEffectiveUptime
        pendingHoldEnd = false
        pendingForcedStop = false
        pendingHoldEndStopUptime = nil
        pendingHoldEndEffectiveUptime = nil
        if activeCaptureGeneration == captureGeneration {
            activeCaptureGeneration = nil
        }
        scheduleHoldEnd(
            mode: activeMode,
            stopUptime: stopUptime,
            effectiveEndUptime: effectiveEndUptime
        )
    }

    private func updateChordMode(controlHeld: Bool) {
        chordMode = controlHeld ? .memo : .dictation
        if controlHeld {
            invalidateDoubleTapCandidate()
        }
        guard controlHeld, !recordingLocked else { return }

        // Toggle mode: Trigger pressed slightly before Control promotes cleanly into a memo hold session.
        if mode == .toggle,
           !isToggleDictationSessionInProgress,
           !isMemoHoldSessionInProgress,
           !recordingActive,
           startTask == nil {
            toggleTapEligible = false
            toggleTapInvalidated = false
            clearToggleTapRescueTask()
            beginHoldRecording(controlHeld: true)
            return
        }

        guard activeMode == .dictation else { return }

        // Hold mode: Trigger pressed slightly before Control while startTask has not yet fired dictation start.
        if startTask != nil, !startTaskHasFiredStart {
            promotePendingStartToMemo()
            return
        }

        // Hold mode: Trigger pressed slightly before Control within the chord grace window after start fired.
        if !hasPromotedCurrentHoldToMemo,
           let startedAt = holdStartInitiatedUptime,
           nowProvider() - startedAt <= Self.memoChordPromotionWindow {
            promoteActiveHoldToMemo()
        }
    }

    private func promotePendingStartToMemo() {
        guard let captureGeneration = activeCaptureGeneration,
              startTaskCaptureGeneration == captureGeneration,
              !startTaskRejected else {
            return
        }
        hasPromotedCurrentHoldToMemo = true
        chordMode = .memo
        activeMode = .memo
        memoHoldSessionActive = true
        let priorEndTask = pendingPriorEndTask
        startTask?.cancel()
        startTaskHasFiredStart = false
        startTaskCaptureGeneration = captureGeneration
        startTaskRejected = false
        startTask = Task { [weak self] in
            if let priorEndTask {
                await priorEndTask.value
                guard !Task.isCancelled else { return }
            }
            await self?.runHoldStartTask(
                mode: .memo,
                captureGeneration: captureGeneration
            )
        }
    }

    private func promoteActiveHoldToMemo() {
        hasPromotedCurrentHoldToMemo = true
        chordMode = .memo
        activeMode = .memo
        memoHoldSessionActive = true
        let promoteHandler = onPromoteDictationToMemo
        Task { [weak self] in
            guard let self else { return }
            if let promoteHandler {
                let promoted = await promoteHandler()
                if !promoted, self.activeMode == .memo, self.fnDown || self.recordingLocked {
                    await self.fireStart(mode: .memo)
                }
            } else {
                await self.fireStart(mode: .memo)
            }
        }
    }

    private func shouldDelayHoldStartForCommandChord(controlHeld: Bool) -> Bool {
        captureTriggerStateMachine.shouldDelayHoldStartForPossibleCommandChord(
            controlHeld: controlHeld,
            configuration: captureTriggerConfiguration
        )
    }

    private var hasCommandShortcut: Bool {
        onCommandStart != nil || onCommandEnd != nil || onCommandToggle != nil
    }

    private var captureTriggerConfiguration: CaptureTriggerStateMachine.Configuration {
        CaptureTriggerStateMachine.Configuration(
            mode: mode,
            observesFnTrigger: shouldObserveFnTrigger,
            hasCommandShortcut: hasCommandShortcut
        )
    }

    private func cancelPendingTriggerForCommandChord() {
        guard fnDown, startTask != nil, !recordingActive else { return }
        startTask?.cancel()
        startTask = nil
        startTaskHasFiredStart = false
        startTaskCaptureGeneration = nil
        startTaskRejected = false
        fnDown = false
        currentTriggerDownUptime = nil
        pendingHoldEnd = false
        pendingForcedStop = false
        pendingHoldEndStopUptime = nil
        pendingHoldEndEffectiveUptime = nil
        pendingLockAfterStart = false
        pendingPriorEndTask = nil
        lockChordKeyDown = false
        activeLockChordDownTimestamp = nil
        activeCaptureGeneration = nil
        clearDoubleTapGapTimer()
        clearDoubleTapWindowDeadline()
        doubleTapPhase = .idle
        clearDeferredLockChordAction()
        clearHoldTriggerReleaseConfirmationTask()
    }

    private func onTriggerUp(uptime: TimeInterval? = nil) {
        let eventUptime = uptime ?? currentUptime()
        clearHoldTriggerReleaseConfirmationTask()
        fnDown = false
        currentTriggerDownUptime = nil
        lockChordKeyDown = false
        activeLockChordDownTimestamp = nil

        if suppressNextTriggerUpEnd {
            invalidateDoubleTapCandidate(endCaptureIfAwaiting: false)
            suppressNextTriggerUpEnd = false
            pendingLockedStop = false
            return
        }

        if !isMemoHoldSessionInProgress,
           ((mode == .toggle && toggleTapEligible) || isToggleDictationSessionInProgress) {
            captureGestureEndedUptime = eventUptime
            captureEffectiveEndUptime = nil
            invalidateDoubleTapCandidate(endCaptureIfAwaiting: false)
            handleToggleTriggerUp()
            return
        }

        if recordingLocked {
            invalidateDoubleTapCandidate(endCaptureIfAwaiting: false)
            if pendingLockedStop {
                pendingLockedStop = false
                pendingLockAfterStart = false
                recordingLocked = false
                endActiveHoldCapture(stopUptime: eventUptime, effectiveEndUptime: nil, forceStop: true)
            }
            return
        }

        if mode == .hold, doubleTapLockEnabled, activeMode == .dictation {
            switch doubleTapPhase {
            case .firstPressDown(let startedAt, let captureGeneration):
                let held = eventUptime - startedAt
                if held >= 0,
                   held <= Self.doubleTapMaxHoldDuration,
                   activeCaptureGeneration == captureGeneration,
                   !startTaskRejected {
                    captureGestureEndedUptime = nil
                    captureEffectiveEndUptime = nil
                    doubleTapPhase = .awaitingSecondPress(
                        firstReleasedAt: eventUptime,
                        captureGeneration: captureGeneration
                    )
                    armDoubleTapWindowDeadline(from: eventUptime)
                    armDoubleTapGapTimer(for: captureGeneration)
                    lastTriggerSource = "doubleTap: awaitingSecondPress"
                    return
                }
                clearDoubleTapGapTimer()
                clearDoubleTapWindowDeadline()
                doubleTapPhase = .idle
                endActiveHoldCapture(
                    expectedGeneration: captureGeneration,
                    stopUptime: eventUptime,
                    effectiveEndUptime: nil
                )
                return
            case .secondPressDown(let startedAt, let captureGeneration):
                let held = eventUptime - startedAt
                clearDoubleTapGapTimer()
                clearDoubleTapWindowDeadline()
                doubleTapPhase = .idle
                if held >= 0,
                   held <= Self.doubleTapMaxHoldDuration,
                   activeCaptureGeneration == captureGeneration,
                   !startTaskRejected {
                    captureGestureEndedUptime = nil
                    captureEffectiveEndUptime = nil
                    lockForDoubleTap(captureGeneration: captureGeneration)
                    return
                }
                endActiveHoldCapture(
                    expectedGeneration: captureGeneration,
                    stopUptime: eventUptime,
                    effectiveEndUptime: nil
                )
                return
            case .idle, .awaitingSecondPress:
                clearDoubleTapGapTimer()
                clearDoubleTapWindowDeadline()
                doubleTapPhase = .idle
            }
        } else {
            clearDoubleTapGapTimer()
            clearDoubleTapWindowDeadline()
            doubleTapPhase = .idle
        }

        if let activeCaptureGeneration {
            endActiveHoldCapture(
                expectedGeneration: activeCaptureGeneration,
                stopUptime: eventUptime,
                effectiveEndUptime: nil
            )
        }
    }

    // MARK: - Fire actions

    private func fireStart(mode: DictationMode) async {
        switch mode {
        case .dictation: await onDictationStart?()
        case .memo:      await onMemoStart?()
        case .command:   break // command mode is triggered via dedicated shortcut, not hotkey
        }
    }

    private func fireEnd(
        mode: DictationMode,
        stopUptime: TimeInterval? = nil,
        effectiveEndUptime: TimeInterval? = nil
    ) async {
        if let stopUptime {
            captureGestureEndedUptime = stopUptime
        }
        captureEffectiveEndUptime = effectiveEndUptime
        switch mode {
        case .dictation: await onDictationEnd?()
        case .memo:      await onMemoEnd?()
        case .command:   break // command mode is triggered via dedicated shortcut, not hotkey
        }
    }

    private func requestRecordingLock(source: String = "spaceChord: lock") {
        guard !pendingForcedStop else { return }
        captureGestureEndedUptime = nil
        captureEffectiveEndUptime = nil
        recordingLocked = true
        pendingLockAfterStart = false
        pendingHoldEnd = false
        pendingHoldEndStopUptime = nil
        pendingHoldEndEffectiveUptime = nil
        pendingLockedStop = false
        lastTriggerSource = source
        Task { [weak self] in
            await self?.onRecordingLock?()
        }
    }

    private func lockForDoubleTap(captureGeneration: UInt64) {
        guard activeCaptureGeneration == captureGeneration, !startTaskRejected, !pendingForcedStop else {
            return
        }
        captureGestureEndedUptime = nil
        captureEffectiveEndUptime = nil
        clearDeferredLockChordAction()
        if startTask != nil {
            guard startTaskCaptureGeneration == captureGeneration else { return }
            recordingLocked = true
            pendingLockAfterStart = true
            pendingHoldEnd = false
            pendingHoldEndStopUptime = nil
            pendingHoldEndEffectiveUptime = nil
            lastTriggerSource = "doubleTap: lockPending"
            if !startTaskHasFiredStart {
                // Tap 2 is already released so fn+Shift cannot follow; skip any
                // remaining command-chord grace sleep and start locked immediately.
                let priorEndTask = pendingPriorEndTask
                startTask?.cancel()
                let startedMode = activeMode
                startTaskHasFiredStart = false
                startTaskCaptureGeneration = captureGeneration
                startTaskRejected = false
                startTask = Task { [weak self] in
                    if let priorEndTask {
                        await priorEndTask.value
                        guard !Task.isCancelled else { return }
                    }
                    await self?.runHoldStartTask(
                        mode: startedMode,
                        captureGeneration: captureGeneration,
                        lockSourceOnPending: "doubleTap: lock"
                    )
                }
            }
            return
        }
        requestRecordingLock(source: "doubleTap: lock")
    }

    private func completeLockedStopUsingChord() {
        guard recordingLocked else { return }

        let stopUptime = currentUptime()
        recordingLocked = false
        pendingLockedStop = false
        pendingLockAfterStart = false
        suppressNextTriggerUpEnd = true
        lastTriggerSource = "spaceChord: stop"

        endActiveHoldCapture(stopUptime: stopUptime, effectiveEndUptime: nil, forceStop: true)
    }

    private func endActiveHoldCapture(
        expectedGeneration: UInt64? = nil,
        stopUptime: TimeInterval? = nil,
        effectiveEndUptime: TimeInterval? = nil,
        forceStop: Bool = false
    ) {
        if let expectedGeneration, activeCaptureGeneration != expectedGeneration {
            return
        }
        let resolvedStopUptime = stopUptime ?? effectiveEndUptime ?? currentUptime()
        if startTask != nil {
            let blockedByLock = !forceStop && (pendingLockAfterStart || lockChordKeyDown)
            let canCancelUnfiredStart = doubleTapLockEnabled || effectiveEndUptime != nil
            if !startTaskHasFiredStart && !blockedByLock && canCancelUnfiredStart {
                startTask?.cancel()
                startTask = nil
                startTaskHasFiredStart = false
                startTaskCaptureGeneration = nil
                startTaskRejected = false
                pendingHoldEnd = false
                pendingForcedStop = false
                pendingHoldEndStopUptime = nil
                pendingHoldEndEffectiveUptime = nil
                pendingPriorEndTask = nil
                activeCaptureGeneration = nil
                if activeMode == .memo {
                    memoHoldSessionActive = false
                }
            } else if !blockedByLock {
                pendingHoldEnd = true
                if forceStop {
                    pendingForcedStop = true
                }
                if pendingHoldEndStopUptime == nil {
                    pendingHoldEndStopUptime = resolvedStopUptime
                    pendingHoldEndEffectiveUptime = effectiveEndUptime
                }
            }
        } else {
            activeCaptureGeneration = nil
            scheduleHoldEnd(
                mode: activeMode,
                stopUptime: resolvedStopUptime,
                effectiveEndUptime: effectiveEndUptime
            )
        }
    }

    private func endActiveHoldCaptureForReplacement(
        expectedGeneration: UInt64? = nil,
        stopUptime: TimeInterval? = nil,
        effectiveEndUptime: TimeInterval? = nil
    ) -> Task<Void, Never>? {
        if let expectedGeneration, activeCaptureGeneration != expectedGeneration {
            return activeHoldEndTask?.task ?? activeRetiredHoldTasks.max(by: { $0.key < $1.key })?.value
        }
        let resolvedStopUptime = stopUptime ?? effectiveEndUptime ?? pendingHoldEndStopUptime ?? currentUptime()
        let resolvedEffectiveEndUptime = effectiveEndUptime ?? pendingHoldEndEffectiveUptime
        if let existingStartTask = startTask {
            if !startTaskHasFiredStart {
                existingStartTask.cancel()
                startTask = nil
                startTaskHasFiredStart = false
                startTaskCaptureGeneration = nil
                startTaskRejected = false
                pendingHoldEnd = false
                pendingForcedStop = false
                pendingHoldEndStopUptime = nil
                pendingHoldEndEffectiveUptime = nil
                pendingPriorEndTask = nil
                activeCaptureGeneration = nil
                if activeMode == .memo {
                    memoHoldSessionActive = false
                }
                return activeHoldEndTask?.task ?? activeRetiredHoldTasks.max(by: { $0.key < $1.key })?.value
            } else {
                if let gen = startTaskCaptureGeneration {
                    retiredHoldEnds[gen] = PendingRetiredEnd(
                        mode: activeMode,
                        stopUptime: resolvedStopUptime,
                        effectiveEndUptime: resolvedEffectiveEndUptime,
                        startRejected: startTaskRejected
                    )
                    activeRetiredHoldTasks[gen] = existingStartTask
                }
                startTask = nil
                startTaskHasFiredStart = false
                startTaskCaptureGeneration = nil
                startTaskRejected = false
                pendingHoldEnd = false
                pendingForcedStop = false
                pendingHoldEndStopUptime = nil
                pendingHoldEndEffectiveUptime = nil
                pendingLockAfterStart = false
                pendingPriorEndTask = nil
                activeCaptureGeneration = nil
                return existingStartTask
            }
        } else {
            if activeCaptureGeneration != nil || recordingActive {
                activeCaptureGeneration = nil
                return scheduleHoldEnd(
                    mode: activeMode,
                    stopUptime: resolvedStopUptime,
                    effectiveEndUptime: resolvedEffectiveEndUptime
                )
            } else {
                return activeHoldEndTask?.task ?? activeRetiredHoldTasks.max(by: { $0.key < $1.key })?.value
            }
        }
    }

    @discardableResult
    private func scheduleHoldEnd(
        mode endingMode: DictationMode,
        stopUptime: TimeInterval? = nil,
        effectiveEndUptime: TimeInterval? = nil
    ) -> Task<Void, Never> {
        if endingMode == .memo {
            memoHoldSessionActive = false
        }
        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeHoldEndTask?.id == taskID {
                    self.activeHoldEndTask = nil
                }
            }
            guard !Task.isCancelled else { return }
            await self.fireEnd(
                mode: endingMode,
                stopUptime: stopUptime,
                effectiveEndUptime: effectiveEndUptime
            )
        }
        activeHoldEndTask = (taskID, task)
        return task
    }

    private var hidTriggerPressed: Bool {
        (shouldObserveFnTrigger && hidFnDown)
            || (shouldObserveRightOptionTrigger && hidRightOptionDown)
    }

    private var customTriggerPressed: Bool {
        !customKeysDown.isEmpty
    }

    private var isControlConfiguredAsTrigger: Bool {
        customKeyCodes.contains(59) || customKeyCodes.contains(62)
    }

    private func armToggleTapRescue() {
        clearToggleTapRescueTask()
        toggleTapRescueTask = Task { [weak self] in
            try? await Task.sleep(for: Self.toggleTapRescueInitialDelay)

            for _ in 0..<Self.toggleTapRescueRetryCount {
                guard !Task.isCancelled, let self else { return }
                guard (self.mode == .toggle || self.isToggleDictationSessionInProgress),
                      self.fnDown,
                      self.toggleTapEligible,
                      !self.toggleTapInvalidated else { return }

                if !self.isTriggerPressedInCurrentState() {
                    self.clearObservedTriggerState()
                    self.lastTriggerSource = "toggleRescue: up"
                    self.onTriggerUp()
                    return
                }

                try? await Task.sleep(for: Self.toggleTapRescueRetryDelay)
            }
        }
    }

    private func scheduleHoldTriggerReleaseConfirmationIfNeeded(source: String) -> Bool {
        guard mode == .hold,
              shouldObserveFnTrigger,
              !suppressNextTriggerUpEnd,
              !recordingLocked else {
            return false
        }

        if isTriggerPressedInCurrentState() {
            lastTriggerSource = "\(source): releaseRescued"
            return true
        }

        let releaseUptime = currentUptime()
        if doubleTapLockEnabled,
           let downUptime = currentTriggerDownUptime,
           releaseUptime - downUptime <= Self.doubleTapMaxHoldDuration {
            return false
        }

        guard holdTriggerReleaseConfirmationTask == nil else { return true }

        lastTriggerSource = "\(source): upPending"
        let releaseConfirmationSleep = self.releaseConfirmationSleep
        holdTriggerReleaseConfirmationTask = Task { [weak self] in
            try? await releaseConfirmationSleep(Self.holdTriggerReleaseConfirmationDelay)
            guard !Task.isCancelled, let self else { return }
            self.holdTriggerReleaseConfirmationTask = nil
            guard self.fnDown, self.mode == .hold else { return }

            if self.isTriggerPressedInCurrentState() {
                self.lastTriggerSource = "\(source): releaseRescued"
                self.log.debug("Rescued transient trigger release source=\(source, privacy: .public)")
                return
            }

            self.lastTriggerSource = "\(source): upConfirmed"
            self.log.debug("Confirmed trigger release source=\(source, privacy: .public)")
            self.onTriggerUp(uptime: releaseUptime)
        }
        return true
    }

    private func clearHoldTriggerReleaseConfirmationTask() {
        holdTriggerReleaseConfirmationTask?.cancel()
        holdTriggerReleaseConfirmationTask = nil
    }

    private func clearToggleTapRescueTask() {
        toggleTapRescueTask?.cancel()
        toggleTapRescueTask = nil
    }

    private func resetTransientInputStatePreservingActiveSession() {
        fnDown = false
        currentTriggerDownUptime = nil
        hidFnDown = false
        hidRightOptionDown = false
        hidControlDown = false
        keyEventTriggerDown = false
        flagsFnDown = false
        flagsRightOptionDown = false
        systemTriggerDown = false
        pollTriggerDown = false
        customKeysDown.removeAll()
        flagsControlDown = false
        pollControlDown = false
        pendingLockedStop = false
        lockChordKeyDown = false
        consumedGapSpacePress = nil
        activeLockChordDownTimestamp = nil
        suppressNextTriggerUpEnd = false
        clearDeferredLockChordAction()
        clearHoldTriggerReleaseConfirmationTask()
        clearToggleTapRescueTask()
        toggleTapEligible = false
        toggleTapInvalidated = false
        clearDoubleTapGapTimer()
        clearDoubleTapWindowDeadline()
        doubleTapPhase = .idle
        nonTriggerModifierHeld = false
        captureTriggerStateMachine.reset()
        escapeKeyDown = false
        spaceChordSuppressionState.resetObservedTriggerState()
        refreshEventTapModeIfNeeded()
    }

    private func resetObservedInputState(clearRetiredHoldEnds: Bool = true) {
        captureGestureStartedUptime = nil
        captureGestureEndedUptime = nil
        captureEffectiveEndUptime = nil
        recordingActive = false
        recordingLocked = false
        pendingLockAfterStart = false
        pendingHoldEnd = false
        pendingForcedStop = false
        pendingHoldEndStopUptime = nil
        pendingHoldEndEffectiveUptime = nil
        pendingPriorEndTask = nil
        startTaskHasFiredStart = false
        startTaskCaptureGeneration = nil
        startTaskRejected = false
        activeCaptureGeneration = nil
        holdStartInitiatedUptime = nil
        hasPromotedCurrentHoldToMemo = false
        memoHoldSessionActive = false
        chordMode = .dictation
        activeMode = .dictation
        toggleDictationState = .idle
        toggleStartActionAt = nil
        lastToggleTapActionAt = nil
        lastToggleStopActionAt = nil
        toggleStopFinalizing = false
        pendingToggleRestart = false
        if clearRetiredHoldEnds {
            retiredHoldEnds.removeAll()
            activeRetiredHoldTasks.removeAll()
            activeHoldEndTask?.task.cancel()
            activeHoldEndTask = nil
        }
        startTask?.cancel()
        startTask = nil
        resetTransientInputStatePreservingActiveSession()
    }

    private func clearPendingLockIfIdle() {
        guard !recordingLocked, startTask == nil, !fnDown else { return }
        pendingLockAfterStart = false
    }

    private func clearDeferredLockChordAction() {
        lockChordGraceTask?.cancel()
        lockChordGraceTask = nil
        deferredLockChordAction = .none
    }

#if DEBUG
    var debugPendingStartTask: Task<Void, Never>? { startTask }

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
        resetObservedInputState()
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
        fnDown = isHeld
        refreshEventTapModeIfNeeded()
    }

    func debugSetLockChordHeldForTapPolicy(_ isHeld: Bool) {
        lockChordKeyDown = isHeld
        refreshEventTapModeIfNeeded()
    }

    func debugSimulateTriggerDown(controlHeld: Bool = false) {
        onTriggerDown(controlHeld: controlHeld)
    }

    func debugSimulateTriggerUp() {
        onTriggerUp()
    }

    func debugSimulateOtherKeyDown(keyCode: UInt16 = 0) {
        handleKeyEvent(type: .keyDown, keyCode: keyCode)
    }

    func debugSimulateOtherKeyUp(keyCode: UInt16 = 0) {
        handleKeyEvent(type: .keyUp, keyCode: keyCode)
    }

    func debugAllowImmediateToggleStop() {
        toggleStartActionAt = Date(timeIntervalSinceNow: -Self.toggleStopArmDelay)
    }

    func debugExpireToggleTapBounceCooldown() {
        lastToggleTapActionAt = Date(timeIntervalSinceNow: -Self.toggleTapActionCooldown)
    }

    func debugExpireToggleStopBounceCooldown() {
        lastToggleStopActionAt = Date(timeIntervalSinceNow: -Self.toggleStopBounceCooldown)
    }

    func debugSimulateObservedTriggerDrop(source: String = "debugDrop") {
        clearObservedTriggerState()
        refreshTriggerState(source: source)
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
        handleLockChordKeyDown(eventUptime: eventUptime)
    }

    func debugSimulateLockChordKeyUp(eventUptime: TimeInterval? = nil) {
        let eventTimestamp = eventUptime ?? currentUptime()
        if let consumed = consumedGapSpacePress,
           consumed.awaitingUp,
           eventTimestamp >= consumed.downTimestamp {
            consumedGapSpacePress?.upTimestamp = eventTimestamp
            consumedGapSpacePress?.awaitingUp = false
        }
        lockChordKeyDown = false
        activeLockChordDownTimestamp = nil
    }

    func debugSimulateHIDFnDown() {
        handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 1)
    }

    func debugSimulateHIDFnUp() {
        handleHIDValue(usagePage: 0xFF, usage: 0x03, intValue: 0)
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
        var modifierFlags: NSEvent.ModifierFlags = []
        if function {
            modifierFlags.insert(.function)
        }
        if shift {
            modifierFlags.insert(.shift)
        }
        handleCommandChord(modifierFlags: modifierFlags)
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

    var debugActiveMode: DictationMode {
        activeMode
    }

    func debugShouldSuppressSpaceTapEvent(eventType: CGEventType, keyCode: UInt16 = 49, triggerPressed: Bool) -> Bool {
        spaceChordSuppressionState.debugShouldSuppressSpaceEvent(
            eventType: eventType,
            keyCode: keyCode,
            triggerPressed: triggerPressed
        )
    }
#endif

    private static func defaultKeyState(_ keyCode: CGKeyCode) -> Bool {
        CGEventSource.keyState(.hidSystemState, key: keyCode)
            || CGEventSource.keyState(.combinedSessionState, key: keyCode)
    }

    private func currentKeyState(_ keyCode: CGKeyCode) -> Bool {
        if let override = keyStateOverrides[keyCode] {
            return override
        }

        return Self.defaultKeyState(keyCode)
    }

    private func isFnPressedInCurrentState() -> Bool {
        currentKeyState(63)
            || currentKeyState(0xB3)
    }

    private func isRightOptionPressedInCurrentState() -> Bool {
        currentKeyState(61)
    }

    private func isTriggerPressedInCurrentState() -> Bool {
        let customPressed = customKeyCodes.contains { keyCode in
            currentKeyState(CGKeyCode(keyCode))
        }

        return (shouldObserveFnTrigger && isFnPressedInCurrentState())
            || (shouldObserveRightOptionTrigger && isRightOptionPressedInCurrentState())
            || customPressed
    }

    private func clearObservedTriggerState() {
        hidFnDown = false
        hidRightOptionDown = false
        keyEventTriggerDown = false
        flagsFnDown = false
        flagsRightOptionDown = false
        systemTriggerDown = false
        pollTriggerDown = false
        customKeysDown.removeAll()
        spaceChordSuppressionState.resetObservedTriggerState()
        refreshEventTapModeIfNeeded()
    }

    private func isFnPressed(modifierFlags: NSEvent.ModifierFlags, keyCode: UInt16) -> Bool {
        modifierFlags.contains(.function)
    }

    private func isRightOptionPressed(modifierFlags: NSEvent.ModifierFlags) -> Bool {
        if let pressed = SideSpecificModifierKey.isPressed(
            keyCode: 61,
            modifierFlags: modifierFlags
        ) {
            return pressed
        }

        return currentKeyState(61)
    }

    private func isCustomModifierPressed(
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
            return currentKeyState(CGKeyCode(keyCode))
        }

        switch keyCode {
        case 57:     return modifierFlags.contains(.capsLock)
        case 63:     return modifierFlags.contains(.function)
        default:     return false
        }
    }

    private func updateCustomModifierState(modifierFlags: NSEvent.ModifierFlags, changedKeyCode: UInt16) {
        for keyCode in customKeyCodes where KeyCodeNames.isModifierKey(keyCode) {
            guard SideSpecificModifierKey.shouldUpdateState(
                for: keyCode,
                modifierFlags: modifierFlags,
                changedKeyCode: changedKeyCode
            ) else {
                continue
            }

            if isCustomModifierPressed(
                modifierFlags: modifierFlags,
                keyCode: keyCode
            ) {
                customKeysDown.insert(keyCode)
            } else {
                customKeysDown.remove(keyCode)
            }
        }
    }

}
