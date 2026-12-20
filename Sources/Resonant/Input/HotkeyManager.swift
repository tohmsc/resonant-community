import AppKit
import CoreGraphics
import ApplicationServices
import IOKit.hid
import os

final class InputCallbackContext: @unchecked Sendable {
    private struct State {
        weak var manager: HotkeyManager?
        var isInvalidated = false
    }

    private let state: OSAllocatedUnfairLock<State>
    let spaceChordSuppressionState: SpaceChordSuppressionState
    let triggerDownOffMainHandler: OSAllocatedUnfairLock<(@Sendable () -> Void)?>
    private let registrationGenerationLock: OSAllocatedUnfairLock<UInt64>

    init(
        manager: HotkeyManager,
        spaceChordSuppressionState: SpaceChordSuppressionState,
        triggerDownOffMainHandler: OSAllocatedUnfairLock<(@Sendable () -> Void)?>,
        registrationGenerationLock: OSAllocatedUnfairLock<UInt64> = OSAllocatedUnfairLock(initialState: 0)
    ) {
        self.state = OSAllocatedUnfairLock(initialState: State(manager: manager, isInvalidated: false))
        self.spaceChordSuppressionState = spaceChordSuppressionState
        self.triggerDownOffMainHandler = triggerDownOffMainHandler
        self.registrationGenerationLock = registrationGenerationLock
    }

    func currentRegistrationGeneration() -> UInt64 {
        registrationGenerationLock.withLock { $0 }
    }

    var isInvalidated: Bool {
        state.withLock { $0.isInvalidated }
    }

    func activeManager() -> HotkeyManager? {
        state.withLock { state in
            guard !state.isInvalidated else { return nil }
            return state.manager
        }
    }

    func invalidate() {
        state.withLock { state in
            state.isInvalidated = true
            state.manager = nil
        }
    }
}

final class RetainedCallbackHandle: @unchecked Sendable {
    private let storage: OSAllocatedUnfairLock<Unmanaged<InputCallbackContext>?>

    init(retaining context: InputCallbackContext) {
        self.storage = OSAllocatedUnfairLock(initialState: Unmanaged.passRetained(context))
    }

    var opaquePointer: UnsafeMutableRawPointer? {
        storage.withLock { $0?.toOpaque() }
    }

    func releaseOnce() {
        let retained = storage.withLock { unmanaged -> Unmanaged<InputCallbackContext>? in
            let current = unmanaged
            unmanaged = nil
            return current
        }
        retained?.release()
    }
}

private struct UncheckedMonitorRef: @unchecked Sendable {
    let monitor: Any
}

/// Detects FN (Globe) or Right Option key press/release via CGEventTap.
/// Hold mode starts immediately on trigger-down so the notch responds on press.
@MainActor
final class HotkeyManager {
    enum EventTapMode: Equatable {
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

    nonisolated static let doubleTapMaxHoldDuration: TimeInterval = GestureStateMachine.doubleTapMaxHoldDuration
    nonisolated static let doubleTapMaxSecondHoldDuration: TimeInterval = GestureStateMachine.doubleTapMaxSecondHoldDuration
    nonisolated static let doubleTapMaxGapDuration: TimeInterval = GestureStateMachine.doubleTapMaxGapDuration
    nonisolated static let doubleTapPostLockStopArmDelay: TimeInterval = GestureStateMachine.doubleTapPostLockStopArmDelay
    private let commandChordSleep: (Duration) async throws -> Void
    private let doubleTapGapSleep: (Duration) async throws -> Void
    private let releaseConfirmationSleep: (Duration) async throws -> Void
    let nowProvider: () -> TimeInterval
    private static let toggleTapRescueInitialDelay: Duration = .milliseconds(80)
    private static let toggleTapRescueRetryDelay: Duration = .milliseconds(50)
    private static let toggleTapRescueRetryCount = 5
    private static let idlePollingInterval: Duration = .milliseconds(50)
    private static let activePollingInterval: Duration = .milliseconds(16)
    /// Maximum age for live `CGEventSource.keyState` release rescue; older
    /// release events may be inspected after the user has already started Tap 2.
    private static let liveReleaseRescueMaxEventAge: TimeInterval = 0.03
    private static let hidFnReleaseEdgeTolerance: TimeInterval = 0.002
    private static let activeTapDowngradeDelay: Duration = .milliseconds(400)
    nonisolated static let escapeKeyCode: UInt16 = 53

    // MARK: - Callbacks (set by AppState)

    /// Speculative microphone preparation only; never starts a recording.
    var onCapturePreparation: (() -> Void)?
    /// Called when a speculative trigger press (which emitted `onCapturePreparation`
    /// during pre-start grace or toggle tap-candidate) ends without dispatching a
    /// capture start or command mode, so any immediate trigger indicator clears.
    var onCapturePreparationCancelled: (() -> Void)?
    /// Called when a speculative trigger press locks during pre-start grace
    /// (e.g. Fn then Space before command-chord grace expires), so immediate
    /// indicator lock state and lock audio feedback update without waiting.
    var onCapturePreparationLocked: (() -> Void)?
    private var handlingEventUptime: TimeInterval?

    func consumeCaptureGestureUptime() -> TimeInterval? {
        captureQueue.consumeStartUptime()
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
        captureQueue.consumeStopUptime()
    }

    func consumeCaptureEffectiveEndUptime() -> TimeInterval? {
        captureQueue.consumeEffectiveEndUptime()
    }

    var onDictationStart: (() async -> Void)?
    var onDictationEnd:   (() async -> Void)?
    var onMemoStart:      (() async -> Void)?
    var onMemoEnd:        (() async -> Void)?
    var onPromoteDictationToMemo: (() async -> Bool)?
    var onRecordingLock:  (() async -> Void)?
    var onCancel:         (() async -> Void)?
    /// Gets first refusal on Escape. Returns true when it used the press
    /// (e.g. an open mic picker closed), and then Escape does not cancel the
    /// recording. Called on Escape down only.
    var escapeInterceptor: (@MainActor () -> Bool)?
    /// When Escape last went to the interceptor. Its duplicate downs (CG tap
    /// and AppKit monitor both deliver) and autorepeats are swallowed too, so
    /// that press never reaches the gesture machine as a cancel.
    private var escapeConsumedByInterceptorAt: TimeInterval?
    private static let escapeDuplicateWindow: TimeInterval = 0.5
    var onCommandToggle:  (() async -> Void)? {
        didSet { syncGestureCommandShortcutFlag() }
    }
    var onCommandStart:   (() async -> Void)? {
        didSet { syncGestureCommandShortcutFlag() }
    }
    var onCommandEnd:     (() async -> Void)? {
        didSet { syncGestureCommandShortcutFlag() }
    }

    // MARK: - Config

    private(set) var triggers: [HotkeyTrigger] = [.fn]
    private var mode: HotkeyMode = .hold
    private var holdToTalkLockEnabled = true
    private var doubleTapLockEnabled = false
    private var customKeyCodes: Set<UInt16> = []
    private let log = Logger.resonant("HotkeyManager")

    // MARK: - State

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var hidManager: IOHIDManager?
    private var eventTapCallbackContext: InputCallbackContext?
    private var eventTapRetainedHandle: RetainedCallbackHandle?
    private var hidCallbackContext: InputCallbackContext?
    private var hidRetainedHandle: RetainedCallbackHandle?
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var pollingTask: Task<Void, Never>?
    private var eventTapWatchdogTask: Task<Void, Never>?
    private var isWatchdogPaused = false
    nonisolated let spaceChordSuppressionState = SpaceChordSuppressionState()
    /// Runs on the event-tap thread the moment a trigger key goes down, before
    /// the main actor has seen the press. Must be fast and thread-safe.
    nonisolated let triggerDownOffMainHandler = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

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
    let sharedRegistrationGeneration = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private(set) var registrationGeneration: UInt64 = 0

    private func advanceRegistrationGeneration() {
        registrationGeneration &+= 1
        let next = registrationGeneration
        sharedRegistrationGeneration.withLock { $0 = next }
    }
    private var activeTapDowngradeTask: Task<Void, Never>?
    private var lastFlagsEventUptime: TimeInterval = 0
    private var lastFlagsFnDownUptime: TimeInterval = 0
    private var lastHIDFnEdgeUptime: TimeInterval = 0
    private var hasObservedHIDFn = false
    private var lastKeyEventFnDownUptime: TimeInterval = 0

    private struct HIDPressedElement: Hashable {
        let deviceID: UInt
        let usagePage: UInt32
        let usage: UInt32
    }

    var keyAggregator = KeySourceAggregator()
    /// Most recent authoritative hardware HID release timestamp per modifier subKey
    /// (63 = Fn/Globe, 61 = Right Option). Used to reconcile delayed/coalesced
    /// `.flagsChanged` snapshots so rapid double-taps never merge into one hold.
    private var lastAuthoritativeHIDReleaseUptime: [UInt16: TimeInterval] = [:]
    /// Currently pressed HID elements per logical modifier subKey (63 = Fn, 61 = Right Option)
    /// keyed by device+usage so releasing one keyboard never terminates a hold on another.
    private var pressedHIDElementsBySubKey: [UInt16: Set<HIDPressedElement>] = [:]
    let captureQueue = CaptureCommandQueue()
    var gestureState = GestureMachineState()
    var timerTasks: [GestureTimerSlot: (id: UUID, task: Task<Void, Never>)] = [:]
    nonisolated private let doubleTapOffMainGate = OSAllocatedUnfairLock<DoubleTapOffMainGateState>(
        initialState: DoubleTapOffMainGateState()
    )
    var keyStateOverrides: [CGKeyCode: Bool] = [:]

    var isRecordingLocked: Bool {
        gestureState.isRecordingLocked
    }

    var lastTriggerSource: String {
        gestureState.lastTriggerSource
    }

    private var hasCommandShortcut: Bool {
        onCommandStart != nil || onCommandEnd != nil || onCommandToggle != nil
    }

    private func syncGestureCommandShortcutFlag() {
        dispatch(.setHasCommandShortcut(hasCommandShortcut))
    }

    private func currentGestureConfiguration() -> GestureConfiguration {
        GestureConfiguration(
            triggers: triggers,
            mode: mode,
            holdToTalkLockEnabled: holdToTalkLockEnabled,
            doubleTapLockEnabled: doubleTapLockEnabled,
            hasCommandShortcut: hasCommandShortcut
        )
    }

    private func configureCaptureQueue() {
        captureQueue.onStart = { [weak self] mode in
            await self?.fireStart(mode: mode)
        }
        captureQueue.onPromoteToMemo = { [weak self] in
            await self?.onPromoteDictationToMemo?() ?? false
        }
        captureQueue.onLock = { [weak self] in
            await self?.onRecordingLock?()
        }
        captureQueue.onEnd = { [weak self] mode in
            await self?.fireEnd(mode: mode)
        }
        captureQueue.onStartCompleted = { [weak self] generation in
            self?.dispatch(.captureStartCompleted(generation: generation))
        }
    }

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
            state.deadlineUptime = uptime + GestureStateMachine.doubleTapMaxGapDuration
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

    func currentUptime() -> TimeInterval {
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
        configureCaptureQueue()
    }

    // MARK: - Setup

    func setup(
        triggers: [HotkeyTrigger] = [.fn],
        mode: HotkeyMode = .hold,
        holdToTalkLockEnabled: Bool = true,
        doubleTapLockEnabled: Bool = false
    ) {
        advanceRegistrationGeneration()
        applyConfiguration(
            triggers: triggers,
            mode: mode,
            holdToTalkLockEnabled: holdToTalkLockEnabled,
            doubleTapLockEnabled: doubleTapLockEnabled
        )
        resetAllState(cancelQueue: true)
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
        Self.detachEventTap(
            tap: eventTap,
            source: runLoopSource,
            context: eventTapCallbackContext,
            handle: eventTapRetainedHandle,
            inputRunLoop: inputRunLoop
        )
        Self.detachHIDManager(
            hidManager: hidManager,
            context: hidCallbackContext,
            handle: hidRetainedHandle,
            inputRunLoop: inputRunLoop
        )
        inputRunLoop.stop()
        pollingTask?.cancel()
        eventTapWatchdogTask?.cancel()
        tapReenableTask?.cancel()
        activeTapDowngradeTask?.cancel()
        for (_, entry) in timerTasks {
            entry.task.cancel()
        }

        let monitors = [globalFlagsMonitor, localFlagsMonitor, globalKeyMonitor, localKeyMonitor]
            .compactMap { $0 }
            .map(UncheckedMonitorRef.init(monitor:))
        if !monitors.isEmpty {
            if Thread.isMainThread {
                for entry in monitors {
                    NSEvent.removeMonitor(entry.monitor)
                }
            } else {
                DispatchQueue.main.async {
                    for entry in monitors {
                        NSEvent.removeMonitor(entry.monitor)
                    }
                }
            }
        }
    }

    func teardown() {
        advanceRegistrationGeneration()
        activeTapDowngradeTask?.cancel()
        activeTapDowngradeTask = nil
        Self.detachEventTap(
            tap: eventTap,
            source: runLoopSource,
            context: eventTapCallbackContext,
            handle: eventTapRetainedHandle,
            inputRunLoop: inputRunLoop
        )
        Self.detachHIDManager(
            hidManager: hidManager,
            context: hidCallbackContext,
            handle: hidRetainedHandle,
            inputRunLoop: inputRunLoop
        )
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
        inputRunLoop.stop()
        eventTap = nil
        runLoopSource = nil
        hidManager = nil
        eventTapCallbackContext = nil
        eventTapRetainedHandle = nil
        hidCallbackContext = nil
        hidRetainedHandle = nil
        eventTapRequestedMode = nil
        globalFlagsMonitor = nil
        localFlagsMonitor = nil
        globalKeyMonitor = nil
        localKeyMonitor = nil
        pollingTask = nil
        eventTapWatchdogTask = nil
        hasObservedHIDFn = false
        lastAuthoritativeHIDReleaseUptime.removeAll()
        pressedHIDElementsBySubKey.removeAll()
        spaceChordSuppressionState.resetHIDCapability()
        resetAllState(cancelQueue: true)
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

        advanceRegistrationGeneration()
        activeTapDowngradeTask?.cancel()
        activeTapDowngradeTask = nil
        applyConfiguration(
            triggers: normalizedTriggers,
            mode: normalizedMode,
            holdToTalkLockEnabled: holdToTalkLockEnabled,
            doubleTapLockEnabled: doubleTapLockEnabled
        )
        dispatch(.reconfigure(currentGestureConfiguration()))
        keyAggregator.reset(clearHistory: true)
        lastFlagsEventUptime = 0
        lastFlagsFnDownUptime = 0
        lastHIDFnEdgeUptime = 0
        hasObservedHIDFn = false
        lastAuthoritativeHIDReleaseUptime.removeAll()
        pressedHIDElementsBySubKey.removeAll()
        lastKeyEventFnDownUptime = 0
        spaceChordSuppressionState.resetObservedTriggerState()
        spaceChordSuppressionState.resetHIDCapability()
        refreshEventTapModeIfNeeded()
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
        dispatch(.setDoubleTapLockEnabled(enabled))
    }

    func applyConfiguration(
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

    func syncRecordingState(
        isActive: Bool,
        isLocked: Bool,
        isFinishing: Bool = false,
        startRejected: Bool = false
    ) {
        let isStartQueued = gestureState.activeGeneration.map {
            captureQueue.hasQueuedStart(for: $0)
        } ?? false
        let taskContext = captureQueue.currentTaskCommand
        let executingGeneration = taskContext?.generation ?? captureQueue.executingGeneration
        let isExecutingStart = taskContext?.isStart ?? captureQueue.isExecutingStart
        let escapedStartMode: DictationMode?
        if let taskContext {
            escapedStartMode = captureQueue.cancelledInFlightStartMode(for: taskContext.drainID)
        } else {
            escapedStartMode = captureQueue.cancelledInFlightStartMode
        }
        dispatch(
            .syncRecordingState(
                isActive: isActive,
                isLocked: isLocked,
                isFinishing: isFinishing,
                startRejected: startRejected,
                isTriggerPhysicallyPressed: keyAggregator.isDown(.trigger),
                executingGeneration: executingGeneration,
                isExecutingStart: isExecutingStart,
                hasRetiredWorkInQueue: captureQueue.hasPendingWorkExcluding(generation: gestureState.activeGeneration),
                isStartQueued: isStartQueued,
                escapedStartMode: escapedStartMode
            )
        )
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

    var desiredEventTapMode: EventTapMode {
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
        gestureState.isTriggerHeld
            || keyAggregator.isDown(.trigger)
            || spaceChordSuppressionState.requiresActiveSuppression()
    }

    nonisolated func evaluateTapEvent(
        eventType type: CGEventType,
        keyCode: UInt16,
        flags: CGEventFlags,
        eventUptime: TimeInterval
    ) -> TapEventEvaluation {
        let triggerWasDown = spaceChordSuppressionState.anyObservedTriggerDown()
        spaceChordSuppressionState.observeEvent(
            eventType: type,
            keyCode: keyCode,
            flags: flags,
            eventUptime: eventUptime
        )
        let triggerIsDown = spaceChordSuppressionState.anyObservedTriggerDown()

        let triggerBecameDown: Bool
        if !triggerWasDown && triggerIsDown {
            triggerBecameDown = true
            spaceChordSuppressionState.recordTriggerDown(at: eventUptime)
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
        var disarmedLockChordGrace = false
        if type == .keyDown,
           keyCode != 49,
           keyCode != Self.escapeKeyCode,
           !spaceChordSuppressionState.observesKeyCode(keyCode) {
            disarmedLockChordGrace = spaceChordSuppressionState.recordTypingKeyDownAndConsumeLockChordGrace(at: eventUptime)
        } else if keyCode == 49, (type == .keyDown || type == .keyUp), !triggerIsDown {
            spaceChordSuppressionState.noteSpaceTapEdge(isDown: type == .keyDown, at: eventUptime)
        }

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
            || disarmedLockChordGrace

        return TapEventEvaluation(
            triggerBecameDown: triggerBecameDown,
            shouldSuppressEvent: shouldSuppressEvent,
            shouldRefreshTapMode: shouldRefreshTapMode,
            mustDispatch: mustDispatch
        )
    }

    nonisolated static func handleEventTapCallback(
        type: CGEventType,
        event: CGEvent,
        refcon: UnsafeMutableRawPointer?
    ) -> Unmanaged<CGEvent>? {
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let context = Unmanaged<InputCallbackContext>.fromOpaque(refcon).takeUnretainedValue()
        guard let manager = context.activeManager() else { return Unmanaged.passUnretained(event) }
        let generation = context.currentRegistrationGeneration()

        // Re-enable on tap-disable so hotkeys recover without waiting for the 5s watchdog.
        // Timeout disables go through backoff: re-arming instantly while the process
        // is stalling turns one stall into sustained system-wide keyboard latency.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            context.spaceChordSuppressionState.resetObservedTriggerState()
            if type == .tapDisabledByTimeout {
                Task { @MainActor [weak manager, context] in
                    guard !context.isInvalidated, let manager else { return }
                    manager.handleTapDisabledByTimeout()
                }
            } else {
                Task { @MainActor [weak manager, context] in
                    guard !context.isInvalidated, let manager else { return }
                    manager.reenableEventTapIfNeeded()
                }
            }
            return Unmanaged.passUnretained(event)
        }

        // Extract scalar values synchronously — CGEvent is not Sendable.
        // The field is an Int64 and a trap here would take down the tap.
        let keyCode = HotkeyManager.eventKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        // CGEvent timestamps are nanoseconds since boot; preserve exact source time
        // across main-queue delays so ordering against HID releases stays accurate.
        let eventUptime = HotkeyManager.sourceUptime(ofNanoseconds: event.timestamp)
        let isAutorepeat = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let evaluation = manager.evaluateTapEvent(
            eventType: type,
            keyCode: keyCode,
            flags: flags,
            eventUptime: eventUptime
        )
        if evaluation.triggerBecameDown {
            context.triggerDownOffMainHandler.withLock { $0 }?()
        }
        if evaluation.mustDispatch {
            let triggerPhysicallyPressedAtEvent: Bool? = (type == .flagsChanged)
                ? context.spaceChordSuppressionState.isAnyObservedTriggerPhysicallyPressed()
                : nil
            DispatchQueue.main.async { [weak manager, context] in
                MainActor.assumeIsolated {
                    guard !context.isInvalidated,
                          let manager,
                          manager.registrationGeneration == generation else { return }
                    manager.handleRawEvent(
                        eventType: type,
                        keyCode: keyCode,
                        flags: flags,
                        eventUptime: eventUptime,
                        isAutorepeat: isAutorepeat,
                        isTriggerPhysicallyPressedAtEvent: triggerPhysicallyPressedAtEvent
                    )
                }
            }
        }
        if evaluation.shouldRefreshTapMode {
            DispatchQueue.main.async { [weak manager, context] in
                MainActor.assumeIsolated {
                    guard !context.isInvalidated,
                          let manager,
                          manager.registrationGeneration == generation else { return }
                    manager.refreshEventTapModeIfNeeded()
                }
            }
        }
        return evaluation.shouldSuppressEvent ? nil : Unmanaged.passUnretained(event)
    }

    private func installTap() {
        guard eventTap == nil else { return }

        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
            | CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.keyUp.rawValue)
        let callbackContext = InputCallbackContext(
            manager: self,
            spaceChordSuppressionState: spaceChordSuppressionState,
            triggerDownOffMainHandler: triggerDownOffMainHandler,
            registrationGenerationLock: sharedRegistrationGeneration
        )
        let retainedHandle = RetainedCallbackHandle(retaining: callbackContext)
        let contextPtr = retainedHandle.opaquePointer

        let tapCallback: CGEventTapCallBack = { _, type, event, refcon -> Unmanaged<CGEvent>? in
            HotkeyManager.handleEventTapCallback(type: type, event: event, refcon: refcon)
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
            userInfo: contextPtr
        )

        if tap == nil, resolvedMode == .activeSuppression {
            resolvedMode = .observeOnly
            tap = CGEvent.tapCreate(
                tap: .cghidEventTap,
                place: .headInsertEventTap,
                options: resolvedMode.options,
                eventsOfInterest: mask,
                callback: tapCallback,
                userInfo: contextPtr
            )
        }

        guard let resolvedTap = tap else {
            callbackContext.invalidate()
            retainedHandle.releaseOnce()
            print("[HotkeyManager] CGEventTap creation failed — check Accessibility permission")
            return
        }

        spaceChordSuppressionState.setCanSuppressEvents(resolvedMode == .activeSuppression)
        eventTapCallbackContext = callbackContext
        eventTapRetainedHandle = retainedHandle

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
        if eventTapRequestedMode != desiredEventTapMode {
            if desiredEventTapMode == .activeSuppression || !holdToTalkLockEnabled {
                refreshEventTapModeIfNeeded()
                return
            }
            activeTapDowngradeTask?.cancel()
            activeTapDowngradeTask = nil
            teardownEventTap()
            installTap()
            return
        }
        guard let tap = eventTap, !CGEvent.tapIsEnabled(tap: tap) else { return }
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func refreshEventTapModeIfNeeded() {
        guard eventTap != nil else {
            activeTapDowngradeTask?.cancel()
            activeTapDowngradeTask = nil
            return
        }
        let targetMode = desiredEventTapMode
        guard eventTapRequestedMode != targetMode else {
            activeTapDowngradeTask?.cancel()
            activeTapDowngradeTask = nil
            return
        }
        if targetMode == .activeSuppression || !holdToTalkLockEnabled {
            activeTapDowngradeTask?.cancel()
            activeTapDowngradeTask = nil
            teardownEventTap()
            installTap()
            return
        }
        guard activeTapDowngradeTask == nil else { return }
        let generation = registrationGeneration
        activeTapDowngradeTask = Task { [weak self] in
            try? await Task.sleep(for: Self.activeTapDowngradeDelay)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.registrationGeneration == generation else { return }
                self.activeTapDowngradeTask = nil
                guard self.eventTap != nil,
                      self.eventTapRequestedMode == .activeSuppression,
                      self.desiredEventTapMode == .observeOnly else {
                    return
                }
                self.teardownEventTap()
                self.installTap()
            }
        }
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

    nonisolated static func detachEventTap(
        tap: CFMachPort?,
        source: CFRunLoopSource?,
        context: InputCallbackContext?,
        handle: RetainedCallbackHandle?,
        inputRunLoop: InputRunLoopThread
    ) {
        context?.invalidate()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source {
            let outcome = inputRunLoop.performSyncWithOutcome { runLoop in
                CFRunLoopRemoveSource(runLoop, source, .commonModes)
                withExtendedLifetime(tap) {}
                handle?.releaseOnce()
            }
            if outcome == .notScheduled {
                handle?.releaseOnce()
            }
        } else {
            handle?.releaseOnce()
        }
    }

    nonisolated static func detachHIDManager(
        hidManager: IOHIDManager?,
        context: InputCallbackContext?,
        handle: RetainedCallbackHandle?,
        inputRunLoop: InputRunLoopThread
    ) {
        context?.invalidate()
        guard let hidManager else {
            handle?.releaseOnce()
            return
        }
        let outcome = inputRunLoop.performSyncWithOutcome { runLoop in
            IOHIDManagerRegisterInputValueCallback(hidManager, nil, nil)
            IOHIDManagerRegisterDeviceRemovalCallback(hidManager, nil, nil)
            IOHIDManagerUnscheduleFromRunLoop(
                hidManager,
                runLoop,
                CFRunLoopMode.commonModes.rawValue as CFString
            )
            IOHIDManagerClose(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
            handle?.releaseOnce()
        }
        if outcome == .notScheduled {
            IOHIDManagerRegisterInputValueCallback(hidManager, nil, nil)
            IOHIDManagerRegisterDeviceRemovalCallback(hidManager, nil, nil)
            IOHIDManagerClose(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
            handle?.releaseOnce()
        }
    }

    private func teardownEventTap() {
        activeTapDowngradeTask?.cancel()
        activeTapDowngradeTask = nil
        Self.detachEventTap(
            tap: eventTap,
            source: runLoopSource,
            context: eventTapCallbackContext,
            handle: eventTapRetainedHandle,
            inputRunLoop: inputRunLoop
        )
        spaceChordSuppressionState.setCanSuppressEvents(false)
        clearTapReenableBackoff()
        eventTap = nil
        runLoopSource = nil
        eventTapRequestedMode = nil
        eventTapCallbackContext = nil
        eventTapRetainedHandle = nil
        stopInputRunLoopIfIdle()
    }

    private func installEventMonitors(includeGlobal: Bool) {
        let suppressionState = spaceChordSuppressionState
        if includeGlobal, globalFlagsMonitor == nil {
            globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                let modifierFlags = event.modifierFlags
                let keyCode = event.keyCode
                let rawTimestamp = event.timestamp
                let triggerPhysicallyPressed = suppressionState.isAnyObservedTriggerPhysicallyPressed()
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        let eventUptime = Self.sourceUptime(ofAppKitTimestamp: rawTimestamp, now: self.nowProvider())
                        self.handleFlagsChanged(
                            modifierFlags: modifierFlags,
                            keyCode: keyCode,
                            eventUptime: eventUptime,
                            isTriggerPhysicallyPressedAtEvent: triggerPhysicallyPressed
                        )
                    }
                }
            }
        }

        if localFlagsMonitor == nil {
            localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                let modifierFlags = event.modifierFlags
                let keyCode = event.keyCode
                let rawTimestamp = event.timestamp
                let triggerPhysicallyPressed = suppressionState.isAnyObservedTriggerPhysicallyPressed()
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        let eventUptime = Self.sourceUptime(ofAppKitTimestamp: rawTimestamp, now: self.nowProvider())
                        self.handleFlagsChanged(
                            modifierFlags: modifierFlags,
                            keyCode: keyCode,
                            eventUptime: eventUptime,
                            isTriggerPhysicallyPressedAtEvent: triggerPhysicallyPressed
                        )
                    }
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

        let hadPollingState = keyAggregator.activeSources(for: .trigger).contains(.poll)
            || keyAggregator.activeSources(for: .control).contains(.poll)
        let timestamp = currentUptime()
        let triggerTransitions = keyAggregator.setLevel(.trigger, source: .poll, isDown: false, timestamp: timestamp)
        _ = keyAggregator.setLevel(.control, source: .poll, isDown: false, timestamp: timestamp)
        if hadPollingState {
            if !isControlConfiguredAsTrigger && isControlCurrentlyPressed != gestureState.controlHeld {
                dispatch(.controlChanged(isHeld: isControlCurrentlyPressed))
            }
            refreshTriggerState(source: "pollFallback", triggerTransitions: triggerTransitions)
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
        keyAggregator.activeSources(for: .trigger).contains(.poll)
            || keyAggregator.activeSources(for: .control).contains(.poll)
            || keyAggregator.isDown(.space)
            ? Self.activePollingInterval
            : Self.idlePollingInterval
    }

    func setWatchdogPaused(_ paused: Bool) {
        guard isWatchdogPaused != paused else { return }
        isWatchdogPaused = paused
        if paused {
            stopEventTapWatchdogIfNeeded()
        } else if eventTap != nil {
            startEventTapWatchdogIfNeeded()
        }
    }

    private func startEventTapWatchdogIfNeeded() {
        guard !isWatchdogPaused, eventTapWatchdogTask == nil else { return }

        eventTapWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                let interval = await MainActor.run { [weak self] () -> Duration in
                    guard let self else { return .seconds(15) }
                    return (self.desiredEventTapMode == .activeSuppression || self.eventTapRequestedMode != self.desiredEventTapMode)
                        ? .seconds(5)
                        : .seconds(15)
                }
                try? await Task.sleep(for: interval)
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
        if eventTapRequestedMode != desiredEventTapMode,
           desiredEventTapMode == .activeSuppression || !holdToTalkLockEnabled {
            refreshEventTapModeIfNeeded()
            return
        }
        guard let tap = eventTap else { return }
        let probe = EventTapProbe(tap: tap)
        let isEnabled = await Task.detached(priority: .utility) { probe.isEnabled() }.value
        // The tap may have been replaced or put on timeout backoff meanwhile.
        guard !isEnabled, eventTap === tap else { return }
        if let tapReenableBlockedUntil, Date() < tapReenableBlockedUntil { return }
        if eventTapRequestedMode != desiredEventTapMode {
            activeTapDowngradeTask?.cancel()
            activeTapDowngradeTask = nil
            teardownEventTap()
            installTap()
            return
        }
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
        var customTriggerPressed = false
        for code in customKeyCodes {
            if currentKeyState(CGKeyCode(code)) {
                customTriggerPressed = true
                break
            }
        }

        let isTriggerPressed =
            (shouldObserveFnTrigger && isFnPressedInCurrentState())
            || (shouldObserveRightOptionTrigger && isRightOptionPressedInCurrentState())
            || customTriggerPressed

        let isControlPressed = CGEventSource.keyState(.hidSystemState, key: 59)
            || CGEventSource.keyState(.hidSystemState, key: 62)
            || CGEventSource.keyState(.combinedSessionState, key: 59)
            || CGEventSource.keyState(.combinedSessionState, key: 62)

        let timestamp = currentUptime()
        let triggerTransitions = keyAggregator.setLevel(.trigger, source: .poll, isDown: isTriggerPressed, timestamp: timestamp)
        _ = keyAggregator.setLevel(.control, source: .poll, isDown: isControlPressed, timestamp: timestamp)
        if !isControlConfiguredAsTrigger && isControlCurrentlyPressed != gestureState.controlHeld {
            dispatch(.controlChanged(isHeld: isControlCurrentlyPressed))
        }
        refreshTriggerState(source: "poll", triggerTransitions: triggerTransitions)
    }

    nonisolated func evaluateHIDEvent(
        usagePage: UInt32,
        usage: UInt32,
        intValue: CFIndex,
        eventUptime: TimeInterval,
        deviceID: UInt = 0
    ) -> Bool {
        let isPressed = intValue != 0
        let triggerWasDown = spaceChordSuppressionState.anyObservedTriggerDown()
        let observedTrigger = spaceChordSuppressionState.observeHIDEvent(
            usagePage: usagePage,
            usage: usage,
            isPressed: isPressed,
            deviceID: deviceID,
            eventUptime: eventUptime
        )
        let triggerIsDown = spaceChordSuppressionState.anyObservedTriggerDown()

        if observedTrigger && isPressed {
            spaceChordSuppressionState.recordTriggerDown(at: eventUptime)
        }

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

        let callbackContext = InputCallbackContext(
            manager: self,
            spaceChordSuppressionState: spaceChordSuppressionState,
            triggerDownOffMainHandler: triggerDownOffMainHandler,
            registrationGenerationLock: sharedRegistrationGeneration
        )
        let retainedHandle = RetainedCallbackHandle(retaining: callbackContext)
        IOHIDManagerSetDeviceMatchingMultiple(manager, keyboardMatches as CFArray)
        IOHIDManagerRegisterInputValueCallback(manager, { context, _, _, value in
            guard let context else { return }
            let callbackContext = Unmanaged<InputCallbackContext>.fromOpaque(context).takeUnretainedValue()
            guard let manager = callbackContext.activeManager() else { return }
            let generation = callbackContext.currentRegistrationGeneration()
            let element = IOHIDValueGetElement(value)
            let usagePage = UInt32(IOHIDElementGetUsagePage(element))
            let usage = UInt32(IOHIDElementGetUsage(element))
            let intValue = IOHIDValueGetIntegerValue(value)
            let device = IOHIDElementGetDevice(element)
            let deviceID = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
            let eventUptime = HotkeyManager.sourceUptime(ofMachTicks: IOHIDValueGetTimeStamp(value))
            let triggerBecameDown = manager.evaluateHIDEvent(
                usagePage: usagePage,
                usage: usage,
                intValue: intValue,
                eventUptime: eventUptime,
                deviceID: deviceID
            )
            if triggerBecameDown {
                callbackContext.triggerDownOffMainHandler.withLock { $0 }?()
            }
            DispatchQueue.main.async { [weak manager, callbackContext] in
                MainActor.assumeIsolated {
                    guard !callbackContext.isInvalidated,
                          let manager,
                          manager.registrationGeneration == generation else { return }
                    manager.handleHIDValue(
                        usagePage: usagePage,
                        usage: usage,
                        intValue: intValue,
                        eventUptime: eventUptime,
                        deviceID: deviceID
                    )
                }
            }
        }, retainedHandle.opaquePointer)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            let callbackContext = Unmanaged<InputCallbackContext>.fromOpaque(context).takeUnretainedValue()
            guard let manager = callbackContext.activeManager() else { return }
            let generation = callbackContext.currentRegistrationGeneration()
            let deviceID = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
            let eventUptime = ProcessInfo.processInfo.systemUptime
            manager.spaceChordSuppressionState.observeHIDDeviceRemoved(
                deviceID: deviceID,
                eventUptime: eventUptime
            )
            DispatchQueue.main.async { [weak manager, callbackContext] in
                MainActor.assumeIsolated {
                    guard !callbackContext.isInvalidated,
                          let manager,
                          manager.registrationGeneration == generation else { return }
                    manager.handleHIDDeviceRemoved(deviceID: deviceID, eventUptime: eventUptime)
                }
            }
        }, retainedHandle.opaquePointer)
        hidCallbackContext = callbackContext
        hidRetainedHandle = retainedHandle
        inputRunLoop.performSync { runLoop in
            IOHIDManagerScheduleWithRunLoop(manager, runLoop, CFRunLoopMode.commonModes.rawValue as CFString)
        }

        let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openResult == kIOReturnSuccess else {
            Self.detachHIDManager(
                hidManager: manager,
                context: callbackContext,
                handle: retainedHandle,
                inputRunLoop: inputRunLoop
            )
            hidCallbackContext = nil
            hidRetainedHandle = nil
            stopInputRunLoopIfIdle()
            return
        }

        hidManager = manager
    }

    private func removeHIDManagerIfNeeded(hasInputMonitoringPermission: Bool) {
        guard (!shouldObserveHIDKeyboard || !hasInputMonitoringPermission), let hidManager else { return }

        Self.detachHIDManager(
            hidManager: hidManager,
            context: hidCallbackContext,
            handle: hidRetainedHandle,
            inputRunLoop: inputRunLoop
        )
        self.hidManager = nil
        self.hidCallbackContext = nil
        self.hidRetainedHandle = nil
        lastAuthoritativeHIDReleaseUptime.removeAll()
        pressedHIDElementsBySubKey.removeAll()
        stopInputRunLoopIfIdle()
    }

    func handleHIDValue(
        usagePage: UInt32,
        usage: UInt32,
        intValue: CFIndex,
        eventUptime: TimeInterval? = nil,
        deviceID: UInt = 0
    ) {
        handlingEventUptime = eventUptime
        defer { handlingEventUptime = nil }
        guard shouldObserveHIDKeyboard else { return }
        let isPressed = intValue != 0
        let timestamp = eventUptime ?? currentUptime()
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

        var triggerTransitions: [KeyTransition] = []
        var authoritativeHIDReleased = false
        let elementKey = HIDPressedElement(deviceID: deviceID, usagePage: usagePage, usage: usage)
        if (isFnUsage || isGlobeKeyUsage) && shouldObserveFnTrigger {
            hasObservedHIDFn = true
            lastHIDFnEdgeUptime = max(lastHIDFnEdgeUptime, timestamp)
            let result = reconcileHIDTriggerSubKey(63, element: elementKey, isPressed: isPressed, timestamp: timestamp)
            triggerTransitions.append(contentsOf: result.transitions)
            authoritativeHIDReleased = authoritativeHIDReleased || result.releasedLastElement
            if isPressed {
                refreshEventTapModeIfNeeded()
            }
        }
        if isRightOptionUsage && shouldObserveRightOptionTrigger {
            let result = reconcileHIDTriggerSubKey(61, element: elementKey, isPressed: isPressed, timestamp: timestamp)
            triggerTransitions.append(contentsOf: result.transitions)
            authoritativeHIDReleased = authoritativeHIDReleased || result.releasedLastElement
        }
        if isLeftControlUsage || isRightControlUsage {
            _ = keyAggregator.setLevel(.control, source: .hid, isDown: isPressed, timestamp: timestamp)
            if !isControlConfiguredAsTrigger {
                let controlNowHeld = isControlCurrentlyPressed
                if controlNowHeld != gestureState.controlHeld {
                    dispatch(.controlChanged(isHeld: controlNowHeld))
                }
            }
        }
        if isSpacebarUsage {
            routeSpaceInput(source: .hid, isDown: isPressed, timestamp: timestamp, isAutorepeat: false)
            return
        }

        guard isFnUsage || isGlobeKeyUsage || isRightOptionUsage || isLeftControlUsage || isRightControlUsage else {
            return
        }

        if isFnUsage || isGlobeKeyUsage || isRightOptionUsage {
            handleCommandChord(modifierFlags: NSEvent.modifierFlags)
        }
        // Only trust the release as physically UP when the last HID keyboard holding
        // that trigger released it; never re-poll live keyState later on MainActor.
        let hidPhysicalOverride: Bool? = authoritativeHIDReleased ? false : nil
        refreshTriggerState(
            source: "hid",
            triggerTransitions: triggerTransitions,
            isPhysicallyPressedOverride: hidPhysicalOverride
        )
    }

    /// Reconciles an authoritative hardware HID press/release for a modifier trigger
    /// sub-key (63 = Fn/Globe, 61 = Right Option). Tracks pressed HID elements per
    /// keyboard device so releasing one keyboard never terminates a hold on another;
    /// once the last element releases, clears lagging `.flags`/`.keyEvent`/`.poll` mirrors immediately.
    private func reconcileHIDTriggerSubKey(
        _ subKey: UInt16,
        element: HIDPressedElement,
        isPressed: Bool,
        timestamp: TimeInterval
    ) -> (transitions: [KeyTransition], releasedLastElement: Bool) {
        var elements = pressedHIDElementsBySubKey[subKey] ?? []
        if isPressed {
            elements.insert(element)
            pressedHIDElementsBySubKey[subKey] = elements
            let transitions = keyAggregator.setSubKey(
                .trigger,
                source: .hid,
                subKey: subKey,
                isDown: true,
                timestamp: timestamp
            )
            return (transitions, false)
        }

        elements.remove(element)
        if elements.isEmpty {
            pressedHIDElementsBySubKey.removeValue(forKey: subKey)
        } else {
            // Another keyboard is still physically holding this trigger key.
            pressedHIDElementsBySubKey[subKey] = elements
            return ([], false)
        }

        let transitions = releaseLastHIDTriggerSubKey(subKey, timestamp: timestamp)
        return (transitions, true)
    }

    private func releaseLastHIDTriggerSubKey(_ subKey: UInt16, timestamp: TimeInterval) -> [KeyTransition] {
        var transitions = keyAggregator.setSubKey(
            .trigger,
            source: .hid,
            subKey: subKey,
            isDown: false,
            timestamp: timestamp
        )
        let previous = lastAuthoritativeHIDReleaseUptime[subKey] ?? -.infinity
        if timestamp > previous {
            lastAuthoritativeHIDReleaseUptime[subKey] = timestamp
        }
        let canClearFlags = (subKey != 63) || (timestamp >= lastFlagsFnDownUptime - 0.0005)
        if canClearFlags, keyAggregator.isSubKeyDown(.trigger, source: .flags, subKey: subKey) {
            transitions.append(
                contentsOf: keyAggregator.setSubKey(
                    .trigger,
                    source: .flags,
                    subKey: subKey,
                    isDown: false,
                    timestamp: timestamp
                )
            )
        }
        if subKey == 63,
           timestamp >= lastKeyEventFnDownUptime - 0.002,
           keyAggregator.isSubKeyDown(.trigger, source: .keyEvent, subKey: 63) {
            transitions.append(
                contentsOf: keyAggregator.setSubKey(
                    .trigger,
                    source: .keyEvent,
                    subKey: 63,
                    isDown: false,
                    timestamp: timestamp
                )
            )
        }
        if subKey == 63, keyAggregator.activeSources(for: .trigger).contains(.system) {
            transitions.append(
                contentsOf: keyAggregator.setLevel(
                    .trigger,
                    source: .system,
                    isDown: false,
                    timestamp: timestamp
                )
            )
        }
        if keyAggregator.activeSources(for: .trigger) == [.poll] {
            transitions.append(
                contentsOf: keyAggregator.setLevel(
                    .trigger,
                    source: .poll,
                    isDown: false,
                    timestamp: timestamp
                )
            )
        }
        return transitions
    }

    /// Cleans up pressed HID trigger elements belonging to a disconnected keyboard so
    /// unplugging a keyboard mid-hold never strands dictation or Space suppression.
    func handleHIDDeviceRemoved(deviceID: UInt, eventUptime: TimeInterval? = nil) {
        handlingEventUptime = eventUptime
        defer { handlingEventUptime = nil }
        let timestamp = eventUptime ?? currentUptime()

        var transitions: [KeyTransition] = []
        var releasedAnyLastElement = false

        for subKey in Array(pressedHIDElementsBySubKey.keys) {
            guard var elements = pressedHIDElementsBySubKey[subKey] else { continue }
            let beforeCount = elements.count
            elements = elements.filter { $0.deviceID != deviceID }
            guard elements.count != beforeCount else { continue }

            if !elements.isEmpty {
                pressedHIDElementsBySubKey[subKey] = elements
                continue
            }

            pressedHIDElementsBySubKey.removeValue(forKey: subKey)
            if subKey == 63 {
                lastHIDFnEdgeUptime = max(lastHIDFnEdgeUptime, timestamp)
            }
            releasedAnyLastElement = true
            transitions.append(contentsOf: releaseLastHIDTriggerSubKey(subKey, timestamp: timestamp))
        }

        if releasedAnyLastElement {
            refreshTriggerState(
                source: "hidDeviceRemoved",
                triggerTransitions: transitions,
                isPhysicallyPressedOverride: false
            )
        }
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
    func handleRawEvent(
        eventType: CGEventType,
        keyCode: UInt16,
        flags: CGEventFlags,
        eventUptime: TimeInterval? = nil,
        isAutorepeat: Bool = false,
        isTriggerPhysicallyPressedAtEvent: Bool? = nil
    ) {
        handlingEventUptime = eventUptime
        defer { handlingEventUptime = nil }
        let modifierFlags = NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue))

        switch eventType {
        case .flagsChanged:
            handleFlagsChanged(
                modifierFlags: modifierFlags,
                keyCode: keyCode,
                eventUptime: eventUptime,
                isTriggerPhysicallyPressedAtEvent: isTriggerPhysicallyPressedAtEvent
            )
        case .keyDown, .keyUp:
            let appKitType: NSEvent.EventType = eventType == .keyDown ? .keyDown : .keyUp
            handleKeyEvent(type: appKitType, keyCode: keyCode, source: .cg, eventUptime: eventUptime, isAutorepeat: isAutorepeat)
        default:
            break
        }
    }

    private func handleAppKitEvent(_ event: NSEvent) {
        let now = nowProvider()
        let eventUptime: TimeInterval
        if (event.type == .keyDown || event.type == .keyUp),
           (event.keyCode == 49 || event.keyCode == 63 || event.keyCode == 0xB3) {
            // Space and Fn keep their source press time even when delivered late.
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
            handleKeyEvent(type: event.type, keyCode: event.keyCode, source: .appKit, eventUptime: eventUptime, isAutorepeat: isAutorepeat)
        case .systemDefined:
            handleSystemDefinedEvent(event)
        default:
            break
        }
    }

    func handleFlagsChanged(
        modifierFlags: NSEvent.ModifierFlags,
        keyCode: UInt16,
        eventUptime: TimeInterval? = nil,
        isTriggerPhysicallyPressedAtEvent: Bool? = nil
    ) {
        let timestamp = eventUptime ?? currentUptime()
        if eventUptime != nil, timestamp < lastFlagsEventUptime - 0.001 {
            // Drop stale AppKit monitor duplicates arriving after a newer CG flags event.
            return
        }
        let previousHandlingUptime = handlingEventUptime
        if let eventUptime {
            handlingEventUptime = eventUptime
        }
        defer {
            handlingEventUptime = previousHandlingUptime
        }
        lastFlagsEventUptime = max(lastFlagsEventUptime, timestamp)

        if keyCode == 57 && !customKeyCodes.contains(57) {
            dispatch(.capsLockToggled(isOn: modifierFlags.contains(.capsLock)))
        }

        _ = keyAggregator.setLevel(.control, source: .flags, isDown: modifierFlags.contains(.control), timestamp: timestamp)

        var triggerUpdates: [UInt16: Bool] = [:]
        if shouldObserveFnTrigger || customKeyCodes.contains(63) {
            let flagsFnDown = isFnPressed(modifierFlags: modifierFlags, keyCode: keyCode)
            if flagsFnDown {
                // Ignore stale `.flags` FN-down snapshots predating a newer HID FN edge
                // or an authoritative HID release so a lagging AppKit/CG event never
                // re-asserts FN after HID UP.
                let isBeforeHIDRelease = lastAuthoritativeHIDReleaseUptime[63].map { timestamp <= $0 } ?? false
                if !isBeforeHIDRelease, timestamp + 0.0005 >= lastHIDFnEdgeUptime {
                    triggerUpdates[63] = true
                    lastFlagsFnDownUptime = max(lastFlagsFnDownUptime, timestamp)
                }
            } else {
                triggerUpdates[63] = false
            }
        } else if keyAggregator.isSubKeyDown(.trigger, source: .flags, subKey: 63) {
            triggerUpdates[63] = false
        }

        if shouldObserveRightOptionTrigger || customKeyCodes.contains(61) {
            if SideSpecificModifierKey.shouldUpdateState(for: 61, modifierFlags: modifierFlags, changedKeyCode: keyCode) {
                let rightOptDown = isRightOptionPressed(modifierFlags: modifierFlags)
                if rightOptDown, let lastHIDRelease = lastAuthoritativeHIDReleaseUptime[61], timestamp <= lastHIDRelease {
                    // Stale pre-release flagsChanged snapshot from an earlier tap that HID already released.
                } else {
                    triggerUpdates[61] = rightOptDown
                }
            }
        } else if keyAggregator.isSubKeyDown(.trigger, source: .flags, subKey: 61) {
            triggerUpdates[61] = false
        }

        for customCode in customKeyCodes where KeyCodeNames.isModifierKey(customCode) && customCode != 63 && customCode != 61 {
            guard SideSpecificModifierKey.shouldUpdateState(
                for: customCode,
                modifierFlags: modifierFlags,
                changedKeyCode: keyCode
            ) else {
                continue
            }
            triggerUpdates[customCode] = isCustomModifierPressed(
                modifierFlags: modifierFlags,
                keyCode: customCode
            )
        }

        var triggerTransitions: [KeyTransition] = []
        if !triggerUpdates.isEmpty {
            triggerTransitions = keyAggregator.updateSubKeys(
                .trigger,
                source: .flags,
                updates: triggerUpdates.map { (subKey: $0.key, isDown: $0.value) },
                timestamp: timestamp
            )
        }

        let controlNowHeld = isControlCurrentlyPressed
        if controlNowHeld != gestureState.controlHeld {
            dispatch(.controlChanged(isHeld: controlNowHeld))
        }

        let hasNonTriggerModifier = hasNonTriggerModifierPressed(
            modifierFlags: modifierFlags,
            changedKeyCode: keyCode
        )
        if hasNonTriggerModifier != gestureState.nonTriggerModifierHeld || hasNonTriggerModifier {
            dispatch(.nonTriggerModifierChanged(isHeld: hasNonTriggerModifier))
        }

        handleCommandChord(modifierFlags: modifierFlags)
        refreshTriggerState(
            source: "flagsChanged",
            triggerTransitions: triggerTransitions,
            isPhysicallyPressedOverride: isTriggerPhysicallyPressedAtEvent
        )
    }

    private var nonShiftCustomTriggerKeyCodes: [UInt16] {
        customKeyCodes.filter { $0 != 56 && $0 != 60 }.sorted()
    }

    private func isNonShiftTriggerPressed(modifierFlags: NSEvent.ModifierFlags) -> Bool {
        if shouldObserveFnTrigger,
           keyAggregator.isSubKeyDown(.trigger, source: .hid, subKey: 63)
            || keyAggregator.isSubKeyDown(.trigger, source: .flags, subKey: 63)
            || modifierFlags.contains(.function)
        {
            return true
        }
        if shouldObserveRightOptionTrigger,
           keyAggregator.isSubKeyDown(.trigger, source: .hid, subKey: 61)
            || keyAggregator.isSubKeyDown(.trigger, source: .flags, subKey: 61)
            || isRightOptionPressed(modifierFlags: modifierFlags)
        {
            return true
        }
        for code in nonShiftCustomTriggerKeyCodes {
            if keyAggregator.isSubKeyDown(.trigger, source: .customKey, subKey: code)
                || keyAggregator.isSubKeyDown(.trigger, source: .flags, subKey: code)
            {
                return true
            }
            if KeyCodeNames.isModifierKey(code) {
                if isCustomModifierPressed(modifierFlags: modifierFlags, keyCode: code) {
                    return true
                }
            } else if currentKeyState(CGKeyCode(code)) {
                return true
            }
        }
        return false
    }

    func handleCommandChord(modifierFlags: NSEvent.ModifierFlags) {
        dispatch(
            .commandChordChanged(
                triggerDown: isNonShiftTriggerPressed(modifierFlags: modifierFlags),
                shiftDown: modifierFlags.contains(.shift)
            )
        )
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

    func handleKeyEvent(
        type: NSEvent.EventType,
        keyCode: UInt16,
        source: KeyInputSource = .keyEvent,
        eventUptime: TimeInterval? = nil,
        isAutorepeat: Bool = false
    ) {
        if keyCode == Self.escapeKeyCode {
            spaceChordSuppressionState.clearLockChordGrace()
            handleEscapeKeyEvent(type: type, isAutorepeat: isAutorepeat)
            return
        }

        let timestamp = eventUptime ?? currentUptime()

        if type == .keyDown, keyCode != 49, !isObservedTriggerKeyCode(keyCode) {
            spaceChordSuppressionState.recordTypingKeyDown(at: timestamp)
            dispatch(.interveningKeyDown)
        }

        if customKeyCodes.contains(keyCode), !KeyCodeNames.isModifierKey(keyCode) {
            let triggerTransitions: [KeyTransition]
            switch type {
            case .keyDown:
                triggerTransitions = keyAggregator.setSubKey(
                    .trigger,
                    source: .customKey,
                    subKey: keyCode,
                    isDown: true,
                    timestamp: timestamp,
                    isAutorepeat: isAutorepeat
                )
            case .keyUp:
                triggerTransitions = keyAggregator.setSubKey(
                    .trigger,
                    source: .customKey,
                    subKey: keyCode,
                    isDown: false,
                    timestamp: timestamp
                )
            default:
                triggerTransitions = []
            }
            if keyCode != 56 && keyCode != 60 {
                handleCommandChord(modifierFlags: NSEvent.modifierFlags)
            }
            refreshTriggerState(source: "customKey", triggerTransitions: triggerTransitions)

            if keyCode == 49 {
                return
            }
        }

        if isObservedModifierTriggerKeyCode(keyCode) {
            let subKey: UInt16 = (keyCode == 0xB3) ? 63 : keyCode
            let isFnKey = (subKey == 63) && (shouldObserveFnTrigger || customKeyCodes.contains(63) || customKeyCodes.contains(0xB3))
            let triggerTransitions: [KeyTransition]
            switch type {
            case .keyDown:
                if isFnKey, !isAutorepeat {
                    if lastHIDFnEdgeUptime > 0, timestamp + 0.0005 < lastHIDFnEdgeUptime {
                        log.info("ignored stale fn keyEvent down predating HID edge")
                        return
                    }
                    if hasObservedHIDFn, !keyAggregator.isSubKeyDown(.trigger, source: .hid, subKey: 63) {
                        let lastHIDFnUp = lastAuthoritativeHIDReleaseUptime[63] ?? 0
                        let isBeforeHIDRelease = lastHIDFnUp > 0 && timestamp <= lastHIDFnUp
                        let isReleaseEdgeCopy = lastHIDFnUp > 0
                            && abs(timestamp - lastHIDFnUp) <= Self.hidFnReleaseEdgeTolerance
                        if isBeforeHIDRelease || isReleaseEdgeCopy || !isFnPressedInCurrentState() {
                            log.info("ignored fn keyEvent down while HID fn is up")
                            return
                        }
                    }
                    lastKeyEventFnDownUptime = max(lastKeyEventFnDownUptime, timestamp)
                }
                triggerTransitions = keyAggregator.setSubKey(
                    .trigger,
                    source: .keyEvent,
                    subKey: subKey,
                    isDown: true,
                    timestamp: timestamp,
                    isAutorepeat: isAutorepeat
                )
            case .keyUp:
                triggerTransitions = keyAggregator.setSubKey(
                    .trigger,
                    source: .keyEvent,
                    subKey: subKey,
                    isDown: false,
                    timestamp: timestamp
                )
            default:
                triggerTransitions = []
            }
            refreshTriggerState(source: "keyEvent", triggerTransitions: triggerTransitions)
            return
        }

        if keyCode == 49 {
            switch type {
            case .keyDown:
                routeSpaceInput(source: source, isDown: true, timestamp: timestamp, isAutorepeat: isAutorepeat)
            case .keyUp:
                routeSpaceInput(source: source, isDown: false, timestamp: timestamp, isAutorepeat: false)
            default:
                break
            }
            return
        }
    }

    private func handleEscapeKeyEvent(type: NSEvent.EventType, isAutorepeat: Bool = false) {
        switch type {
        case .keyDown:
            let now = currentUptime()
            if let consumedAt = escapeConsumedByInterceptorAt {
                if isAutorepeat || now - consumedAt < Self.escapeDuplicateWindow { return }
                escapeConsumedByInterceptorAt = nil
            }
            if escapeInterceptor?() == true {
                escapeConsumedByInterceptorAt = now
                return
            }
            dispatch(.escapeDown)
        case .keyUp:
            // Kept until the window passes so a late duplicate down from the
            // other event source still counts as the same press.
            dispatch(.escapeUp)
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
            handleSystemDefinedFnEvent(isDown: isDown)
        }
    }

    func handleSystemDefinedFnEvent(isDown: Bool) {
        guard shouldObserveFnTrigger else { return }
        let triggerTransitions = keyAggregator.setLevel(.trigger, source: .system, isDown: isDown, timestamp: currentUptime())
        refreshTriggerState(source: "systemDefined", triggerTransitions: triggerTransitions)
    }

    private var isControlCurrentlyPressed: Bool {
        keyAggregator.isDown(.control) && !isControlConfiguredAsTrigger
    }

    private var isControlConfiguredAsTrigger: Bool {
        customKeyCodes.contains(59) || customKeyCodes.contains(62)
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

    func routeSpaceInput(
        source: KeyInputSource,
        isDown: Bool,
        timestamp: TimeInterval,
        isAutorepeat: Bool
    ) {
        let triggerPressed = gestureState.isTriggerHeld || keyAggregator.isDown(.trigger)
        let transitions: [KeyTransition]
        if isDown {
            let isBareSpaceInGap = gestureState.isDoubleTapWindowActive && !triggerPressed
            transitions = keyAggregator.recordDown(
                .space,
                source: source,
                timestamp: timestamp,
                isAutorepeat: isAutorepeat,
                consumeInGap: isBareSpaceInGap
            )
        } else {
            transitions = keyAggregator.recordUp(.space, source: source, timestamp: timestamp)
        }
        guard !transitions.isEmpty else {
            refreshEventTapModeIfNeeded()
            return
        }
        let wasIdle: Bool
        if case .idle = gestureState.state {
            wasIdle = true
        } else {
            wasIdle = false
        }
        let stateBefore = gestureState.state
        for transition in transitions {
            switch transition {
            case .down:
                let isRecentTyping = !triggerPressed && spaceChordSuppressionState.isRecentTyping(at: timestamp)
                dispatch(.spaceDown(isTriggerPhysicallyPressed: triggerPressed, isRecentTyping: isRecentTyping))
            case .up:
                dispatch(.spaceUp)
            }
        }
        let isIdleNow: Bool
        if case .idle = gestureState.state {
            isIdleNow = true
        } else {
            isIdleNow = false
        }
        if !(wasIdle && isIdleNow) && gestureState.state != stateBefore {
            log.info("space gesture (source=\(source.rawValue, privacy: .public) triggerPressed=\(triggerPressed, privacy: .public) state=\(self.gestureState.lastTriggerSource, privacy: .public))")
        }
    }

    func refreshTriggerState(
        source: String,
        triggerTransitions: [KeyTransition] = [],
        isPhysicallyPressedOverride: Bool? = nil
    ) {
        defer { refreshEventTapModeIfNeeded() }

        let isTriggerPressed = keyAggregator.isDown(.trigger)
        let triggerWentDown = triggerTransitions.contains {
            if case .down(.trigger, _) = $0 { return true }
            return false
        }
        let triggerWentUp = triggerTransitions.contains {
            if case .up(.trigger, _) = $0 { return true }
            return false
        }
        let isControlPressed = isControlCurrentlyPressed

        if gestureState.isTriggerHeld {
            if isTriggerPressed {
                dispatch(.noteTriggerHold(source: source))
                if isControlPressed != gestureState.controlHeld {
                    dispatch(.controlChanged(isHeld: isControlPressed))
                }
                if case .hold(_, _, _, _, true) = gestureState.state {
                    dispatch(.triggerDown(controlHeld: isControlPressed, nonTriggerModifierHeld: gestureState.nonTriggerModifierHeld))
                } else if case .memo(_, _, _, true) = gestureState.state {
                    dispatch(.triggerDown(controlHeld: isControlPressed, nonTriggerModifierHeld: gestureState.nonTriggerModifierHeld))
                }
            } else {
                let releasePending: Bool
                switch gestureState.state {
                case .hold(_, _, _, _, let pending), .memo(_, _, _, let pending):
                    releasePending = pending
                default:
                    releasePending = false
                }
                if !releasePending {
                    let eventUptime = triggerTransitions.compactMap {
                        if case .up(.trigger, let timestamp) = $0 { return timestamp }
                        return nil
                    }.last ?? currentUptime()
                    let isStaleOrSuperseded = (nowProvider() - eventUptime > Self.liveReleaseRescueMaxEventAge)
                        || spaceChordSuppressionState.hasTriggerDownAfter(eventUptime)
                    let isPhysicallyPressed = isStaleOrSuperseded
                        ? false
                        : (isPhysicallyPressedOverride ?? isTriggerPressedInCurrentState())
                    log.info("trigger up (source=\(source, privacy: .public) physical=\(isPhysicallyPressed, privacy: .public))")
                    dispatch(.triggerUp(isPhysicallyPressed: isPhysicallyPressed))
                }
            }
        } else if triggerWentDown {
            log.info("trigger down (source=\(source, privacy: .public) control=\(isControlPressed, privacy: .public) mode=\(String(describing: self.mode), privacy: .public))")
            dispatch(.triggerDown(controlHeld: isControlPressed, nonTriggerModifierHeld: gestureState.nonTriggerModifierHeld))
        } else if triggerWentUp && (gestureState.suppressNextTriggerUp || gestureState.commandChord.isSuppressingTriggerUntilReleased) {
            log.info("trigger up suppressed (source=\(source, privacy: .public))")
            dispatch(.triggerUp())
        }
    }

    // MARK: - Gesture State Machine

    func dispatch(_ event: GestureEvent, now: TimeInterval? = nil) {
        let resolvedNow = now ?? currentUptime()
        let wasAwaitingSpeculativeStart = gestureState.isAwaitingSpeculativeCaptureStart
        let wasLocked = gestureState.isRecordingLocked
        let (nextState, effects) = GestureStateMachine.reduce(
            gestureState,
            event: event,
            now: resolvedNow
        )
        gestureState = nextState
        if !wasLocked && nextState.isRecordingLocked {
            log.info("recording locked (source=\(nextState.lastTriggerSource, privacy: .public))")
        }
        execute(effects)
        if !wasLocked, nextState.isRecordingLocked, nextState.isAwaitingPreStartGrace {
            let emittedPrepare = effects.contains { effect in
                if case .prepareCapture = effect {
                    return true
                }
                return false
            }
            if !emittedPrepare {
                onCapturePreparationLocked?()
            }
        }
        if wasAwaitingSpeculativeStart && !nextState.isAwaitingSpeculativeCaptureStart {
            let handedOff = effects.contains { effect in
                switch effect {
                case .captureCommand(.start), .startOrToggleCommand:
                    return true
                default:
                    return false
                }
            }
            if !handedOff {
                onCapturePreparationCancelled?()
            }
        }
        refreshEventTapModeIfNeeded()
    }

    private func execute(_ effects: [GestureEffect]) {
        for effect in effects {
            switch effect {
            case .prepareCapture(let uptime):
                captureQueue.setPreparedStartUptime(uptime)
                onCapturePreparation?()

            case .captureCommand(let command):
                captureQueue.enqueue(command)

            case .markCaptureRejected(let generation):
                captureQueue.markRejected(generation: generation)

            case .cancelCaptureQueue:
                captureQueue.cancelAllPending()

            case .armTimer(let slot):
                armTimer(slot)

            case .cancelTimer(let slot):
                cancelTimer(slot)

            case .setDoubleTapWindowDeadline(let deadline):
                doubleTapOffMainGate.withLock { state in
                    state.deadlineUptime = deadline
                }

            case .clearObservedTrigger(let alsoClearSpace):
                keyAggregator.clear(.trigger, clearHistory: false)
                if alsoClearSpace {
                    keyAggregator.clear(.space, clearHistory: false)
                }
                pressedHIDElementsBySubKey.removeAll()
                spaceChordSuppressionState.resetObservedTriggerState()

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

            case .cancelActiveInteraction:
                keyAggregator.reset(clearHistory: true)
                lastAuthoritativeHIDReleaseUptime.removeAll()
                pressedHIDElementsBySubKey.removeAll()
                spaceChordSuppressionState.resetObservedTriggerState()
                Task { [weak self] in
                    await self?.onCancel?()
                }
            }
        }
    }

    private func armTimer(_ slot: GestureTimerSlot) {
        cancelTimer(slot)
        let id = UUID()
        let task = Task { [weak self] in
            switch slot.kind {
            case .commandGrace:
                guard let self else { return }
                let generation = slot.generation ?? 0
                await self.captureQueue.waitUntilPriorWorkFinishes(before: generation)
                guard !Task.isCancelled, self.timerTasks[slot]?.id == id else { return }
                try? await self.commandChordSleep(GestureStateMachine.commandChordGraceDuration)
                guard !Task.isCancelled, self.timerTasks[slot]?.id == id else { return }
                if let triggerDownAt = self.orphanedFnKeyEventTriggerDownAt(for: generation) {
                    self.log.warning("cleared orphaned fn keyEvent before commandGrace start")
                    _ = self.keyAggregator.setSubKey(.trigger, source: .keyEvent, subKey: 63, isDown: false, timestamp: self.nowProvider())
                    self.spaceChordSuppressionState.observeEvent(eventType: .keyUp, keyCode: 63, flags: [])
                    if !self.keyAggregator.isDown(.trigger) {
                        self.clearTimerIfMatching(slot: slot, id: id)
                        if self.gestureState.config.doubleTapLockEnabled {
                            let resolvedNow = max(
                                self.nowProvider(),
                                triggerDownAt + GestureStateMachine.doubleTapMaxHoldDuration + 0.01
                            )
                            self.dispatch(.triggerUp(isPhysicallyPressed: false, bypassReleaseConfirmation: true), now: resolvedNow)
                        } else {
                            self.dispatch(.syncRecordingState(
                                isActive: false,
                                isLocked: false,
                                startRejected: true,
                                isTriggerPhysicallyPressed: false
                            ))
                        }
                        self.refreshEventTapModeIfNeeded()
                        return
                    }
                }
                self.dispatch(.timerExpired(slot))
                await self.captureQueue.waitUntilStartFinishes(generation: generation)
                self.clearTimerIfMatching(slot: slot, id: id)

            case .doubleTapGap:
                guard let self else { return }
                try? await self.doubleTapGapSleep(GestureStateMachine.doubleTapGapTimerDuration)
                guard !Task.isCancelled, self.timerTasks[slot]?.id == id else { return }
                self.clearTimerIfMatching(slot: slot, id: id)
                self.dispatch(.timerExpired(slot))

            case .releaseConfirmation:
                guard let self else { return }
                try? await self.releaseConfirmationSleep(GestureStateMachine.holdTriggerReleaseConfirmationDelay)
                guard !Task.isCancelled, self.timerTasks[slot]?.id == id else { return }
                self.clearTimerIfMatching(slot: slot, id: id)
                let physicallyPressed = self.isTriggerPressedForReleaseConfirmation()
                self.dispatch(.timerExpired(slot, isTriggerPhysicallyPressed: physicallyPressed))

            case .lockChordGrace:
                try? await Task.sleep(for: GestureStateMachine.lockChordGraceDuration)
                guard !Task.isCancelled, let self, self.timerTasks[slot]?.id == id else { return }
                self.clearTimerIfMatching(slot: slot, id: id)
                self.dispatch(.timerExpired(slot))

            case .toggleTapRescue:
                try? await Task.sleep(for: Self.toggleTapRescueInitialDelay)
                for _ in 0..<Self.toggleTapRescueRetryCount {
                    guard !Task.isCancelled, let self, self.timerTasks[slot]?.id == id else { return }
                    if !self.isTriggerPressedInCurrentState() {
                        self.clearTimerIfMatching(slot: slot, id: id)
                        self.dispatch(.timerExpired(slot, isTriggerPhysicallyPressed: false))
                        return
                    }
                    try? await Task.sleep(for: Self.toggleTapRescueRetryDelay)
                }
                self?.clearTimerIfMatching(slot: slot, id: id)
            }
        }
        timerTasks[slot] = (id, task)
    }

    private func cancelTimer(_ slot: GestureTimerSlot) {
        if slot == .lockChordGrace {
            spaceChordSuppressionState.clearLockChordGrace()
        }
        timerTasks.removeValue(forKey: slot)?.task.cancel()
    }

    private func cancelAllTimers() {
        for (_, entry) in timerTasks {
            entry.task.cancel()
        }
        timerTasks.removeAll()
    }

    private func clearTimerIfMatching(slot: GestureTimerSlot, id: UUID) {
        if timerTasks[slot]?.id == id {
            timerTasks.removeValue(forKey: slot)
        }
    }

    private func orphanedFnKeyEventTriggerDownAt(for generation: UInt64) -> TimeInterval? {
        guard hasObservedHIDFn,
              shouldObserveFnTrigger,
              keyAggregator.isSubKeyDown(.trigger, source: .keyEvent, subKey: 63),
              !keyAggregator.isSubKeyDown(.trigger, source: .hid, subKey: 63),
              !keyAggregator.isSubKeyDown(.trigger, source: .flags, subKey: 63),
              !isFnPressedInCurrentState() else {
            return nil
        }
        switch gestureState.state {
        case .firstDown(let gen, let triggerDownAt, .awaitingCommandGrace, _) where gen == generation:
            return triggerDownAt
        case .hold(let gen, let triggerDownAt, .awaitingCommandGrace, _, _) where gen == generation:
            return triggerDownAt
        case .memo(let gen, let triggerDownAt, .awaitingCommandGrace, _) where gen == generation:
            return triggerDownAt
        default:
            return nil
        }
    }

    func resetAllState(cancelQueue: Bool) {
        let wasAwaitingSpeculativeStart = gestureState.isAwaitingSpeculativeCaptureStart
        let preservedGeneration = gestureState.nextGeneration
        cancelAllTimers()
        if cancelQueue {
            captureQueue.cancelAllPending()
        } else {
            captureQueue.setPreparedStartUptime(nil)
        }
        gestureState = GestureMachineState(config: currentGestureConfiguration())
        gestureState.nextGeneration = preservedGeneration
        doubleTapOffMainGate.withLock { state in
            state.deadlineUptime = nil
        }
        keyAggregator.reset(clearHistory: true)
        lastFlagsEventUptime = 0
        lastFlagsFnDownUptime = 0
        lastHIDFnEdgeUptime = 0
        hasObservedHIDFn = false
        lastAuthoritativeHIDReleaseUptime.removeAll()
        pressedHIDElementsBySubKey.removeAll()
        lastKeyEventFnDownUptime = 0
        spaceChordSuppressionState.resetObservedTriggerState()
        spaceChordSuppressionState.resetHIDCapability()
        if wasAwaitingSpeculativeStart {
            onCapturePreparationCancelled?()
        }
        refreshEventTapModeIfNeeded()
    }

    // MARK: - Fire actions

    private func fireStart(mode: DictationMode) async {
        switch mode {
        case .dictation: await onDictationStart?()
        case .memo:      await onMemoStart?()
        case .command:   break // command mode is triggered via dedicated shortcut, not hotkey
        }
    }

    private func fireEnd(mode: DictationMode) async {
        switch mode {
        case .dictation: await onDictationEnd?()
        case .memo:      await onMemoEnd?()
        case .command:   break // command mode is triggered via dedicated shortcut, not hotkey
        }
    }

    nonisolated static func defaultKeyState(_ keyCode: CGKeyCode) -> Bool {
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

    /// Avoids rescuing an authoritative HID Fn release via a lagging `CGEventSource.keyState(63)` snapshot.
    private func isTriggerPressedForReleaseConfirmation() -> Bool {
        let fnPressed: Bool
        if shouldObserveFnTrigger {
            let authoritativeHIDReleaseCoversPending =
                hasObservedHIDFn
                && !keyAggregator.isSubKeyDown(.trigger, source: .hid, subKey: 63)
                && !keyAggregator.isSubKeyDown(.trigger, source: .flags, subKey: 63)
                && !keyAggregator.isSubKeyDown(.trigger, source: .keyEvent, subKey: 63)
                && (lastAuthoritativeHIDReleaseUptime[63].map { releaseUptime in
                    guard let pendingAt = gestureState.pendingReleaseUptime else { return true }
                    return releaseUptime >= pendingAt - 0.001
                } ?? false)
            fnPressed = authoritativeHIDReleaseCoversPending ? false : isFnPressedInCurrentState()
        } else {
            fnPressed = false
        }

        let rightOptionPressed = shouldObserveRightOptionTrigger && isRightOptionPressedInCurrentState()
        let customPressed = customKeyCodes.contains { keyCode in
            currentKeyState(CGKeyCode(keyCode))
        }
        return fnPressed || rightOptionPressed || customPressed
    }

    func clearObservedTriggerState() {
        keyAggregator.clear(.trigger, clearHistory: false)
        lastFlagsEventUptime = 0
        lastFlagsFnDownUptime = 0
        lastHIDFnEdgeUptime = 0
        lastAuthoritativeHIDReleaseUptime.removeAll()
        pressedHIDElementsBySubKey.removeAll()
        lastKeyEventFnDownUptime = 0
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

}
