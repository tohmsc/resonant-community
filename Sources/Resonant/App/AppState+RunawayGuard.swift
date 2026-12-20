import AppKit
import CoreGraphics
import Foundation
import IOKit
import IOKit.pwr_mgt
import os

/// Holds macOS sleep via `IORegisterForSystemPower` / `IOAllowPowerChange`
/// until local audio capture teardown finishes, bounded by a safety timeout so
/// sleep can never stall indefinitely.
final class SystemSleepPowerGate {
    private static let log = Logger.resonant("SystemSleepPowerGate")
    private static let messageCanSystemSleep: UInt32 = 0xe000_0270
    private static let messageSystemWillSleep: UInt32 = 0xe000_0280
    private static let messageSystemHasPoweredOn: UInt32 = 0xe000_0300

    private var rootPort: io_connect_t = 0
    private var notificationPort: IONotificationPortRef?
    private var notifierObject: io_object_t = 0
    private var isStarted = false
    private var onWillSleep: (@MainActor (@escaping @MainActor () -> Void) -> Void)?
    private var onDidWake: (@MainActor () -> Void)?

    let acknowledgeTimeout: Duration

    init(acknowledgeTimeout: Duration = .seconds(5)) {
        self.acknowledgeTimeout = acknowledgeTimeout
    }

    deinit {
        stop()
    }

    func start(
        onWillSleep: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void,
        onDidWake: @escaping @MainActor () -> Void
    ) {
        guard !isStarted else { return }
        self.onWillSleep = onWillSleep
        self.onDidWake = onDidWake

        var notifyPort: IONotificationPortRef?
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceInterestCallback = { refcon, _, messageType, messageArgument in
            guard let refcon else { return }
            let gate = Unmanaged<SystemSleepPowerGate>.fromOpaque(refcon).takeUnretainedValue()
            let notificationID = Int(bitPattern: messageArgument)
            MainActor.assumeIsolated {
                gate.handlePowerMessage(messageType: messageType, notificationID: notificationID)
            }
        }

        let port = IORegisterForSystemPower(context, &notifyPort, callback, &notifierObject)
        guard port != 0, let notifyPort else {
            Self.log.warning("IORegisterForSystemPower failed; falling back to NSWorkspace sleep notifications")
            return
        }

        rootPort = port
        notificationPort = notifyPort
        isStarted = true
        if let runLoopSource = IONotificationPortGetRunLoopSource(notifyPort)?.takeUnretainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
    }

    func stop() {
        onWillSleep = nil
        onDidWake = nil
        guard isStarted else { return }
        isStarted = false
        if notifierObject != 0 {
            IODeregisterForSystemPower(&notifierObject)
            notifierObject = 0
        }
        if let notificationPort {
            if let runLoopSource = IONotificationPortGetRunLoopSource(notificationPort)?.takeUnretainedValue() {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            }
            IONotificationPortDestroy(notificationPort)
            self.notificationPort = nil
        }
        if rootPort != 0 {
            IOServiceClose(rootPort)
            rootPort = 0
        }
    }

    @MainActor
    func handlePowerMessage(messageType: UInt32, notificationID: Int) {
        switch messageType {
        case Self.messageCanSystemSleep:
            allowPowerChange(notificationID: notificationID)
        case Self.messageSystemWillSleep:
            beginSleepWait { [weak self] in
                self?.allowPowerChange(notificationID: notificationID)
            }
        case Self.messageSystemHasPoweredOn:
            onDidWake?()
        default:
            break
        }
    }

    /// Runs `onWillSleep` with a single-shot, timeout-bounded completion
    /// handler that releases the sleep hold as soon as cleanup completes.
    @MainActor
    func beginSleepWait(allowPowerChange: @escaping @MainActor () -> Void) {
        guard let onWillSleep else {
            allowPowerChange()
            return
        }
        var didAllow = false
        var timeoutTask: Task<Void, Never>?
        let allowOnce: @MainActor () -> Void = {
            guard !didAllow else { return }
            didAllow = true
            timeoutTask?.cancel()
            timeoutTask = nil
            allowPowerChange()
        }
        let timeout = acknowledgeTimeout
        timeoutTask = Task { @MainActor in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            if !didAllow {
                Self.log.warning("Sleep preparation hit safety timeout; allowing system sleep")
                allowOnce()
            }
        }
        onWillSleep(allowOnce)
    }

    @MainActor
    private func allowPowerChange(notificationID: Int) {
        guard rootPort != 0 else { return }
        IOAllowPowerChange(rootPort, notificationID)
    }
}

/// Single-shot token tracking an open capture close/cancel boundary so macOS
/// sleep cannot acknowledge while a normal stop or cancellation still owns a
/// live `.caf` recording.
@MainActor
final class CaptureCloseDrainToken {
    private weak var wiring: RunawayGuardWiring?
    private var completed = false

    init(wiring: RunawayGuardWiring) {
        self.wiring = wiring
    }

    func complete() {
        guard !completed else { return }
        completed = true
        wiring?.endCancellationDrain()
        wiring = nil
    }
}

/// Snapshot of the WindowServer session lock and active-console state read
/// off-main during startup so screen lock and fast-user-switching stay
/// tracked on their respective flags.
struct InitialSessionLockSnapshot: Sendable, Equatable {
    let isScreenLocked: Bool
    let isSessionResigned: Bool

    var isLocked: Bool {
        isScreenLocked || isSessionResigned
    }
}

/// Identifies the specific active capture or start preflight owned by a
/// lifecycle cancellation task so a delayed sleep/lock task can never discard a
/// brand-new capture started after wake or unlock.
struct RunawayCaptureOwnershipSnapshot: Equatable {
    let captureIdentity: UInt64
    let preflightID: UUID?
    let dictationID: String?
    let wasRecording: Bool
    let armCount: UInt64
}

/// Runtime state for `AppState`'s runaway-dictation, screen-lock, and sleep
/// local-capture guards. Kept in a dedicated reference object so `AppState`
/// holds a single `@ObservationIgnored` property and tests can inject
/// deterministic clocks, typing probes, and thresholds.
@MainActor
final class RunawayGuardWiring {
    var guardState: DictationRunawayGuard?
    var watchdogTask: Task<Void, Never>?
    var activeTriggerTask: Task<Void, Never>?
    var generation: UInt64 = 0
    var armCount: UInt64 = 0
    var captureIdentity: UInt64 = 0
    var preArmPeakLevel: Float = 0
    var preArmTranscriptText: String?
    var sleepCancellationTask: Task<Void, Never>?
    var sleepCancellationID: UInt64 = 0
    var screenLockCancellationTask: Task<Void, Never>?
    var screenLockCancellationID: UInt64 = 0
    var initialLockProbeTask: Task<Void, Never>?
    var deferredHotMicResumeTask: Task<Void, Never>?
    var deferredHotMicResumeID: UInt64 = 0
    var retiringHotMicResumeTask: Task<Void, Never>?
    var lockBackgroundMicTask: Task<Void, Never>?
    var needsHotMicRestartAfterLock = false
    var isExecutingDeferredHotMicResume = false
    var needsDeferredHotMicRetryAfterActiveRun = false
    var activeLifecycleCancellationTaskCount = 0
    var hotMicLifecycleEpoch: UInt64 = 0
    var suppressStopCueCount = 0
    var isScreenLocked = false
    var isSessionResigned = false
    enum LifecycleCancellationKind: Equatable {
        case lock
        case sleep
    }

    struct LifecycleCancellationClaim: Equatable {
        let id: UInt64
        let kind: LifecycleCancellationKind
        let snapshot: RunawayCaptureOwnershipSnapshot
    }

    var isInitialScreenLockPending: Bool
    var isInitialSessionActivePending: Bool
    var activeLifecycleCancellationClaims: [LifecycleCancellationClaim] = []
    var nextLifecycleClaimID: UInt64 = 0
    var lastAutoStopSavedToHistory = false
    var pendingSleepPowerCallbacks: [@MainActor () -> Void] = []
    var sleepPowerGate: SystemSleepPowerGate?

    /// Off-main readable veto checked atomically with `captureSink.arm` from
    /// the hotkey event-tap callback so a locked screen or sleeping system
    /// cannot arm capture pre-roll.
    let preRollVetoLock: OSAllocatedUnfairLock<Bool>

    private var activeCancellationDrainCount = 0
    private var cancellationDrainWaiters: [CheckedContinuation<Void, Never>] = []

    var configuration: DictationRunawayGuard.Configuration = .default
    var tickInterval: Duration = .seconds(1)
    var uptimeProvider: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var startHotMicAction: @MainActor (AppState) async -> Bool = { state in
        await state.startHotMic()
        return state.hotMicManager.isActive
            || !state.settingsManager.hotMicEnabled
    }
    var stopHotMicAction: @MainActor (AppState) async -> Void = { await $0.hotMicManager.stopAndWait() }
    var retireHotMicAfterAdmissionLossAction: @MainActor (AppState) async -> Void = { state in
        await state.retireHotMicAfterAdmissionLoss()
        state.noteHotMicStartInterruptedByAdmissionLoss(scheduleIfAdmissionReopened: true)
    }
    var isUserActivelyTyping: () -> Bool = {
        let elapsed = CGEventSource.secondsSinceLastEventType(
            .combinedSessionState,
            eventType: .keyDown
        )
        return elapsed.isFinite && elapsed >= 0 && elapsed < 0.35
    }

    static var isRunningUnderTests: Bool {
        NSClassFromString("XCTestCase") != nil
    }

    init() {
        // Outside XCTest, start fail-closed before hotkeys are wired until the
        // off-main startup session snapshot resolves (or live lock/session
        // notifications resolve each field independently).
        let requiresStartupProbe = !Self.isRunningUnderTests
        self.isInitialScreenLockPending = requiresStartupProbe
        self.isInitialSessionActivePending = requiresStartupProbe
        self.preRollVetoLock = OSAllocatedUnfairLock(initialState: requiresStartupProbe)
    }

    var isInitialLockStatePending: Bool {
        isInitialScreenLockPending || isInitialSessionActivePending
    }

    var suppressesStopCue: Bool {
        suppressStopCueCount > 0
    }

    var isLifecycleCancellationInFlight: Bool {
        activeLifecycleCancellationTaskCount > 0
    }

    var isScreenOrSessionLocked: Bool {
        isScreenLocked
            || isSessionResigned
            || isInitialScreenLockPending
            || isInitialSessionActivePending
    }

    var pendingLockCancellation: Bool {
        activeLifecycleCancellationClaims.contains { $0.kind == .lock }
    }

    var pendingSleepCancellation: Bool {
        activeLifecycleCancellationClaims.contains { $0.kind == .sleep }
    }

    var hasPendingLifecycleCancellation: Bool {
        !activeLifecycleCancellationClaims.isEmpty
    }

    func addLifecycleCancellationClaim(
        kind: LifecycleCancellationKind,
        snapshot: RunawayCaptureOwnershipSnapshot
    ) -> UInt64 {
        nextLifecycleClaimID &+= 1
        let id = nextLifecycleClaimID
        activeLifecycleCancellationClaims.append(
            LifecycleCancellationClaim(id: id, kind: kind, snapshot: snapshot)
        )
        return id
    }

    func removeLifecycleCancellationClaim(id: UInt64) {
        activeLifecycleCancellationClaims.removeAll { $0.id == id }
    }

    var hasActiveCancellationDrain: Bool {
        activeCancellationDrainCount > 0
    }

    func beginCaptureCloseDrain() -> CaptureCloseDrainToken {
        beginCancellationDrain()
        return CaptureCloseDrainToken(wiring: self)
    }

    func beginCancellationDrain() {
        activeCancellationDrainCount += 1
    }

    func endCancellationDrain() {
        activeCancellationDrainCount = max(0, activeCancellationDrainCount - 1)
        guard activeCancellationDrainCount == 0, !cancellationDrainWaiters.isEmpty else { return }
        let waiters = cancellationDrainWaiters
        cancellationDrainWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitForActiveCancellationDrain() async {
        guard activeCancellationDrainCount > 0 else { return }
        await withCheckedContinuation { continuation in
            cancellationDrainWaiters.append(continuation)
        }
    }
}

// MARK: - Runaway capture, screen-lock, and sleep guards

extension AppState {
    func configureRunawayAudioRecorderHooks() {
        audioRecorder.shouldRetainWarmSession = { [weak self] in
            guard let self else { return false }
            let meetingActive = self.meetingRecorderManager.map {
                $0.isStartingSession || $0.isRecording || $0.isFinalizing
            } ?? false
            return !self.runawayGuard.isScreenOrSessionLocked && !self.isSystemSleeping
                && !self.isShuttingDown && !self.isClearingWorkspace && !meetingActive
        }
        notchCoordinator.canPresentHotMicState = { [weak self] in
            guard let self else { return false }
            return self.hotMicManager.isActive && self.allowsBackgroundMicrophoneActivation
        }
        hotMicManager.shouldAllowMicrophoneActivation = { [weak self] in
            guard let self else { return false }
            return self.settingsManager.hotMicEnabled && self.modelRegistry.activeIsReady && self.allowsBackgroundMicrophoneActivation
        }
        hotMicManager.isHardwareActivationVetoedOffMain = { [veto = runawayGuard.preRollVetoLock] in
            veto.withLock { $0 }
        }
        hotMicManager.onActivationPausedByAdmissionLoss = { [weak self] in
            guard let self else { return }
            self.clearHotMicNotchStateIfNeeded()
            self.noteHotMicStartInterruptedByAdmissionLoss(scheduleIfAdmissionReopened: true)
        }
    }

    /// Registers IOKit sleep gating and workspace/screen-lock observers.
    func observeRunawayLifecycleNotifications() {
        let sleepGate = SystemSleepPowerGate()
        runawayGuard.sleepPowerGate = sleepGate
        sleepGate.start(
            onWillSleep: { [weak self] allowPowerChange in
                guard let self else {
                    allowPowerChange()
                    return
                }
                self.handleSystemWillSleep(allowPowerChange: allowPowerChange)
            },
            onDidWake: { [weak self] in
                self?.handleSystemDidWake()
            }
        )

        let wsCenter = NSWorkspace.shared.notificationCenter
        notificationObservers.observe(NSWorkspace.willSleepNotification, center: wsCenter) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSystemWillSleep(allowPowerChange: nil) }
        }
        notificationObservers.observe(NSWorkspace.didWakeNotification, center: wsCenter) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSystemDidWake() }
        }
        notificationObservers.observe(NSWorkspace.screensDidSleepNotification, center: wsCenter) { [weak self] _ in
            MainActor.assumeIsolated { self?.setDisplaySleepState(true) }
        }
        notificationObservers.observe(NSWorkspace.screensDidWakeNotification, center: wsCenter) { [weak self] _ in
            MainActor.assumeIsolated { self?.setDisplaySleepState(false) }
        }
        notificationObservers.observe(NSWorkspace.sessionDidResignActiveNotification, center: wsCenter) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSessionDidResignActive() }
        }
        notificationObservers.observe(NSWorkspace.sessionDidBecomeActiveNotification, center: wsCenter) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSessionDidBecomeActive() }
        }
        notificationObservers.observe(Notification.Name("com.apple.screenIsLocked"), center: DistributedNotificationCenter.default()) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleScreenLocked() }
        }
        notificationObservers.observe(Notification.Name("com.apple.screenIsUnlocked"), center: DistributedNotificationCenter.default()) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleScreenUnlocked() }
        }

        // Probe the current WindowServer session snapshot off the main actor
        // (APPLE-IOS-32) when launching outside XCTest so an app relaunched
        // while the screen is already locked stays fail-closed until unlock.
        if !RunawayGuardWiring.isRunningUnderTests {
            startInitialScreenLockProbe {
                Self.readCurrentSessionLockSnapshotOffMain()
            }
        }
    }

    nonisolated static func readCurrentSessionLockSnapshotOffMain() -> InitialSessionLockSnapshot? {
        guard let sessionInfo = CGSessionCopyCurrentDictionary() as NSDictionary? else {
            return nil
        }
        let locked = (sessionInfo["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true
        let onConsole = (sessionInfo["kCGSSessionOnConsoleKey"] as? NSNumber)?.boolValue ?? true
        return InitialSessionLockSnapshot(
            isScreenLocked: locked,
            isSessionResigned: !onConsole
        )
    }

    func startInitialScreenLockProbe(
        retryDelay: Duration = .milliseconds(500),
        probe: @escaping @Sendable () -> InitialSessionLockSnapshot?
    ) {
        runawayGuard.initialLockProbeTask?.cancel()
        runawayGuard.isInitialScreenLockPending = true
        runawayGuard.isInitialSessionActivePending = true
        syncRunawayPreRollVeto(disarmIfVetoed: true)
        runawayGuard.initialLockProbeTask = Task { @MainActor [weak self] in
            defer {
                self?.runawayGuard.initialLockProbeTask = nil
            }
            while let self, !Task.isCancelled, !self.isShuttingDown,
                  self.runawayGuard.isInitialLockStatePending {
                let snapshot = await Task.detached(priority: .userInitiated) {
                    probe()
                }.value
                guard !Task.isCancelled, !self.isShuttingDown else { return }
                guard let snapshot else {
                    // WindowServer session dictionary was transiently unavailable:
                    // keep the fail-closed veto on any still-unresolved fields and
                    // retry until the query succeeds or live events resolve them.
                    do {
                        try await Task.sleep(for: retryDelay)
                    } catch {
                        return
                    }
                    continue
                }
                // Resolve screen-lock and session-active startup state independently
                // so a live event for one field never discards the probe's answer
                // for the other field.
                if self.runawayGuard.isInitialScreenLockPending {
                    self.runawayGuard.isInitialScreenLockPending = false
                    self.runawayGuard.isScreenLocked = snapshot.isScreenLocked
                }
                if self.runawayGuard.isInitialSessionActivePending {
                    self.runawayGuard.isInitialSessionActivePending = false
                    self.runawayGuard.isSessionResigned = snapshot.isSessionResigned
                }
                if self.runawayGuard.isScreenOrSessionLocked {
                    self.retireSpeculativePreRollForVeto()
                    self.retireBackgroundMicrophoneForLock()
                    self.cancelActiveNonMemoCaptureForLock()
                    self.syncUserPresenceServices()
                } else {
                    self.syncRunawayPreRollVeto(disarmIfVetoed: false)
                    self.syncUserPresenceServices()
                    if self.modelRegistry.activeIsReady {
                        self.scheduleDeferredHotMicResumeIfNeeded()
                    } else if self.settingsManager.lowLatencyMode,
                              self.audioInputDeviceManager.hasRefreshed {
                        self.activateLowLatencyMode()
                    }
                }
                break
            }
        }
    }

    func syncRunawayPreRollVeto(disarmIfVetoed: Bool = false) {
        let shouldVeto = runawayGuard.isScreenOrSessionLocked
            || isSystemSleeping
            || isShuttingDown
        let captureSink = audioRecorder.captureSink
        // Hold `preRollVetoLock` through `captureSink.disarm()` to match the
        // off-main event-tap lock order and eliminate any arm/disarm race.
        runawayGuard.preRollVetoLock.withLock { isVetoed in
            isVetoed = shouldVeto
            if shouldVeto && disarmIfVetoed { captureSink.disarm() }
        }
        if shouldVeto { hotMicManager.revokePendingMicrophoneStarts() }
    }

    func retireSpeculativePreRollForVeto() {
        syncRunawayPreRollVeto(disarmIfVetoed: true)
        let hadSpeculativeWarmTask = earlyMicrophoneWarmTask != nil
        earlyMicrophoneWarmTask?.cancel()
        earlyMicrophoneWarmTask = nil
        // When low-latency mode is off, cancelling the 2-second speculative
        // warm timer must also release the imminent-capture warm session.
        if hadSpeculativeWarmTask,
           !settingsManager.lowLatencyMode,
           !isRecording,
           !isStartingRecording {
            audioRecorder.teardownWarmSession()
        }
    }

    func handleSystemWillSleep(allowPowerChange: (@MainActor () -> Void)?) {
        if let allowPowerChange {
            runawayGuard.pendingSleepPowerCallbacks.append(allowPowerChange)
        }
        prepareForSystemSleep()
        systemPowerTransitionCoordinator.enqueue { [weak self] stillOwnsTransition in
            await self?.finishSystemSleepPreparation(
                stillOwnsTransition: stillOwnsTransition
            )
            guard let self else { return }
            if stillOwnsTransition() || !self.isSystemSleeping {
                self.drainPendingSleepPowerCallbacks()
            }
        }
    }

    func handleSystemDidWake() {
        guard !isShuttingDown, isSystemSleeping else { return }
        prepareForSystemWake()
        syncRunawayPreRollVeto(disarmIfVetoed: false)
        drainPendingSleepPowerCallbacks()
        systemPowerTransitionCoordinator.enqueue { [weak self] stillOwnsTransition in
            await self?.finishSystemWakePreparation(
                stillOwnsTransition: stillOwnsTransition
            )
        }
    }

    func drainPendingSleepPowerCallbacks() {
        guard !runawayGuard.pendingSleepPowerCallbacks.isEmpty else { return }
        let callbacks = runawayGuard.pendingSleepPowerCallbacks
        runawayGuard.pendingSleepPowerCallbacks.removeAll()
        for callback in callbacks {
            callback()
        }
    }

    func retireInFlightAudioStartsForTerminalLifecycle(
        reason: String,
        includeLocalCapture: Bool = true
    ) {
        markMeetingStartCancelledIfInFlight()

        if includeLocalCapture, isStartingRecording {
            disarmStartingRecordingWatchdog()
            Task { @MainActor [weak self] in
                await self?.cancelRecording(
                    reason: reason,
                    shouldTrackCancellation: false
                )
            }
        }

        if let manager = meetingRecorderManager, manager.isStartingSession {
            Task { @MainActor [weak manager] in
                guard let manager,
                      manager.isStartingSession,
                      manager.isRecording else { return }
                await manager.discardSession()
            }
        }
    }

    func prepareForSystemSleep() {
        isSystemSleeping = true
        runawayGuard.hotMicLifecycleEpoch &+= 1
        retireDeferredHotMicResumeTask()
        clearHotMicNotchStateIfNeeded()
        if settingsManager.hotMicEnabled {
            runawayGuard.needsHotMicRestartAfterLock = true
        }
        disarmRunawayGuard()
        retireSpeculativePreRollForVeto()
        retireInFlightAudioStartsForTerminalLifecycle(
            reason: "system_sleep",
            includeLocalCapture: false
        )
        beginSystemSleepCaptureCancellation()
        audioWarmUpRecoveryCoordinator.cancelPendingActivation()
        audioRecorder.teardownWarmSession()
        setLowLatencyWarmActivity(false)
        syncUserPresenceServices()
    }

    func finishSystemSleepPreparation(
        stillOwnsTransition: SystemPowerTransitionCoordinator.OwnershipCheck
    ) async {
        // Always drain any in-flight cancellation (Escape, lock, sleep, or
        // watchdog), normal stop recorder closure, and deferred recorder
        // quiescence before allowing sleep or wake so no open `.caf` capture
        // file can outlive the sleep boundary.
        while true {
            let pendingLockCancel = runawayGuard.screenLockCancellationTask
            let pendingSleepCancel = runawayGuard.sleepCancellationTask
            let quiescenceTask = captureCancellationQuiescenceTask
            let hasActiveCancelDrain = runawayGuard.hasActiveCancellationDrain
            guard pendingLockCancel != nil
                || pendingSleepCancel != nil
                || quiescenceTask != nil
                || hasActiveCancelDrain else {
                break
            }
            if let pendingLockCancel {
                await pendingLockCancel.value
                if runawayGuard.screenLockCancellationTask == pendingLockCancel {
                    runawayGuard.screenLockCancellationTask = nil
                }
            }
            if let pendingSleepCancel {
                await pendingSleepCancel.value
                if runawayGuard.sleepCancellationTask == pendingSleepCancel {
                    runawayGuard.sleepCancellationTask = nil
                }
            }
            if let quiescenceTask {
                await quiescenceTask.value
            }
            if runawayGuard.hasActiveCancellationDrain {
                await runawayGuard.waitForActiveCancellationDrain()
            }
        }
        guard stillOwnsTransition(), isSystemSleeping, !isShuttingDown else { return }
        // `pause()` intentionally ignores a startup that has not become active
        // yet. Sleep needs the stronger boundary: publish lifecycle
        // invalidation synchronously and join any suspended start/resume before
        // the transition may finish.
        await hotMicManager.stopAndWait()
        guard stillOwnsTransition(), isSystemSleeping, !isShuttingDown else { return }
        await audioRecorder.waitForWarmSessionTeardown()
        guard stillOwnsTransition(), isSystemSleeping, !isShuttingDown else { return }
        await workspaceSyncEngine.stopAndWait()
        guard stillOwnsTransition(), isSystemSleeping, !isShuttingDown else { return }
        await localMeetingSyncManager.stopAndDrain()
        guard stillOwnsTransition(), isSystemSleeping, !isShuttingDown else { return }
        meetingContextDetector.stop()
    }

    func handleScreenLocked() {
        runawayGuard.isInitialScreenLockPending = false
        runawayGuard.isScreenLocked = true
        retireSpeculativePreRollForVeto()
        retireBackgroundMicrophoneForLock()
        cancelActiveNonMemoCaptureForLock()
        syncUserPresenceServices()
    }

    func handleScreenUnlocked() {
        runawayGuard.isInitialScreenLockPending = false
        runawayGuard.isScreenLocked = false
        syncRunawayPreRollVeto(disarmIfVetoed: false)
        syncUserPresenceServices()
        scheduleDeferredHotMicResumeIfNeeded()
    }

    func handleSessionDidResignActive() {
        runawayGuard.isInitialSessionActivePending = false
        runawayGuard.isSessionResigned = true
        retireSpeculativePreRollForVeto()
        retireBackgroundMicrophoneForLock()
        cancelActiveNonMemoCaptureForLock()
        syncUserPresenceServices()
    }

    func handleSessionDidBecomeActive() {
        runawayGuard.isInitialSessionActivePending = false
        runawayGuard.isSessionResigned = false
        syncRunawayPreRollVeto(disarmIfVetoed: false)
        syncUserPresenceServices()
        scheduleDeferredHotMicResumeIfNeeded()
    }

    private func retireDeferredHotMicResumeTask() {
        runawayGuard.needsDeferredHotMicRetryAfterActiveRun = false
        if let active = runawayGuard.deferredHotMicResumeTask {
            active.cancel()
            runawayGuard.retiringHotMicResumeTask = active
            runawayGuard.deferredHotMicResumeTask = nil
        }
    }

    private func retireBackgroundMicrophoneForLock() {
        runawayGuard.hotMicLifecycleEpoch &+= 1
        retireDeferredHotMicResumeTask()
        clearHotMicNotchStateIfNeeded()
        if settingsManager.hotMicEnabled {
            runawayGuard.needsHotMicRestartAfterLock = true
        }
        // Retire pending or idle low-latency warm sessions without disturbing
        // an already-recording memo intentionally preserved across lock.
        audioWarmUpRecoveryCoordinator.cancelPendingActivation()
        if !isRecording, !isStartingRecording {
            audioRecorder.teardownWarmSession()
        }
        setLowLatencyWarmActivity(false)

        // Stop any already-active or starting Hot Mic pipeline and cancel its
        // route-change restarts independently of local dictation cancellation.
        let previousStopTask = runawayGuard.lockBackgroundMicTask
        let retiringResume = runawayGuard.retiringHotMicResumeTask
        let stopAction = runawayGuard.stopHotMicAction
        let task = Task { @MainActor [weak self] in
            if let previousStopTask {
                await previousStopTask.value
            }
            if let retiringResume {
                await retiringResume.value
            }
            guard let self else { return }
            await stopAction(self)
        }
        runawayGuard.lockBackgroundMicTask = task
    }

    private func scheduleDeferredHotMicResumeIfNeeded() {
        guard !runawayGuard.isScreenOrSessionLocked,
              !isSystemSleeping,
              !isShuttingDown else {
            return
        }
        // Coalesce redundant unlock/session-active notifications so an in-flight
        // restoration suspended inside device discovery is never cancelled.
        if runawayGuard.deferredHotMicResumeTask != nil {
            return
        }
        let previousRetiring = runawayGuard.retiringHotMicResumeTask
        let pendingLockStop = runawayGuard.lockBackgroundMicTask
        runawayGuard.deferredHotMicResumeID &+= 1
        let resumeID = runawayGuard.deferredHotMicResumeID
        runawayGuard.deferredHotMicResumeTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.runawayGuard.deferredHotMicResumeID == resumeID {
                    self.runawayGuard.deferredHotMicResumeTask = nil
                    let shouldRetry = self.runawayGuard.needsDeferredHotMicRetryAfterActiveRun
                    self.runawayGuard.needsDeferredHotMicRetryAfterActiveRun = false
                    if shouldRetry,
                       !Task.isCancelled,
                       self.runawayGuard.needsHotMicRestartAfterLock,
                       self.allowsBackgroundMicrophoneActivation,
                       self.settingsManager.hotMicEnabled,
                       !self.hotMicManager.isActive,
                       !self.runawayGuard.isLifecycleCancellationInFlight {
                        self.scheduleDeferredHotMicResumeIfNeeded()
                    }
                }
            }
            if let previousRetiring {
                await previousRetiring.value
            }
            if let pendingLockStop {
                await pendingLockStop.value
            }
            guard let self, !Task.isCancelled else { return }
            if let lockTask = self.runawayGuard.screenLockCancellationTask {
                await lockTask.value
            }
            if let sleepTask = self.runawayGuard.sleepCancellationTask {
                await sleepTask.value
            }
            if let quiescenceTask = self.captureCancellationQuiescenceTask {
                await quiescenceTask.value
            }
            guard !Task.isCancelled,
                  !self.runawayGuard.isScreenOrSessionLocked,
                  !self.isSystemSleeping,
                  !self.isShuttingDown else {
                return
            }
            let hotMicEpoch = self.runawayGuard.hotMicLifecycleEpoch
            self.runawayGuard.isExecutingDeferredHotMicResume = true
            defer { self.runawayGuard.isExecutingDeferredHotMicResume = false }
            let handledPausedResume = await self.resumeHotMicAfterDictation(allowDeferredRestart: false)
            guard !Task.isCancelled,
                  self.runawayGuard.hotMicLifecycleEpoch == hotMicEpoch,
                  !self.runawayGuard.isScreenOrSessionLocked,
                  !self.isSystemSleeping,
                  !self.isShuttingDown else {
                return
            }
            if handledPausedResume {
                self.runawayGuard.needsHotMicRestartAfterLock = false
            } else if self.allowsBackgroundMicrophoneActivation,
                      self.settingsManager.hotMicEnabled,
                      self.modelRegistry.activeIsReady,
                      !self.hotMicManager.isActive,
                      !self.hotMicManager.isPaused,
                      !self.runawayGuard.needsDeferredHotMicRetryAfterActiveRun {
                let activated = await self.runawayGuard.startHotMicAction(self)
                guard !Task.isCancelled,
                      self.runawayGuard.hotMicLifecycleEpoch == hotMicEpoch,
                      !self.runawayGuard.isScreenOrSessionLocked,
                      !self.isSystemSleeping,
                      !self.isShuttingDown else {
                    return
                }
                if activated {
                    self.runawayGuard.needsHotMicRestartAfterLock = false
                } else if self.settingsManager.hotMicEnabled,
                          !self.hotMicManager.isActive {
                    self.runawayGuard.needsHotMicRestartAfterLock = true
                }
            } else if self.settingsManager.hotMicEnabled,
                      !self.hotMicManager.isActive {
                self.runawayGuard.needsHotMicRestartAfterLock = true
            }
            if self.settingsManager.lowLatencyMode {
                self.activateLowLatencyMode()
            }
        }
    }

    func noteHotMicStartInterruptedByAdmissionLoss(scheduleIfAdmissionReopened: Bool = false) {
        guard settingsManager.hotMicEnabled, !hotMicManager.isActive,
              !isShuttingDown, !isClearingWorkspace else { return }
        runawayGuard.needsHotMicRestartAfterLock = true
        if scheduleIfAdmissionReopened, modelRegistry.activeIsReady,
           allowsBackgroundMicrophoneActivation, !runawayGuard.isLifecycleCancellationInFlight {
            _ = restartDeferredHotMicAfterCaptureIfNeeded()
        }
    }

    func clearHotMicNotchStateIfNeeded() {
        if case .hotMic = notchCoordinator.state { notchCoordinator.setState(.idle) }
    }

    @discardableResult
    func publishHotMicListeningIfActive() -> Bool {
        guard hotMicManager.isActive else {
            noteHotMicStartInterruptedByAdmissionLoss(scheduleIfAdmissionReopened: !Task.isCancelled && !hotMicManager.isStarting)
            return !settingsManager.hotMicEnabled
        }
        runawayGuard.needsHotMicRestartAfterLock = false
        notchCoordinator.setState(.hotMic(level: 0, liveText: ""))
        return true
    }

    func restoreHotMicIfModelReadyOrDefer() async {
        guard settingsManager.hotMicEnabled, !hotMicManager.isActive else { return }
        guard modelRegistry.activeIsReady, allowsBackgroundMicrophoneActivation,
              runawayGuard.deferredHotMicResumeTask == nil else {
            noteHotMicStartInterruptedByAdmissionLoss()
            return
        }
        if hotMicManager.isPaused { _ = await resumeHotMicAfterDictation(allowDeferredRestart: false) }
        else { await startHotMic() }
    }

    func consumeDeferredHotMicRestartAfterModelPreparation(_ completion: ModelPreparationCompletion) {
        guard completion.succeeded, modelRegistry.active?.id == completion.modelID,
              modelRegistry.activeIsReady, allowsBackgroundMicrophoneActivation,
              !runawayGuard.isLifecycleCancellationInFlight else { return }
        _ = restartDeferredHotMicAfterCaptureIfNeeded()
    }

    func handleMeetingCaptureStateBecameIdle() {
        drainPendingMemoryExtractions()
        guard allowsBackgroundMicrophoneActivation, !runawayGuard.isLifecycleCancellationInFlight else { return }
        _ = restartDeferredHotMicAfterCaptureIfNeeded()
    }

    func restartDeferredHotMicAfterCaptureIfNeeded() -> Bool {
        if runawayGuard.isExecutingDeferredHotMicResume,
           settingsManager.hotMicEnabled,
           !hotMicManager.isActive {
            runawayGuard.needsDeferredHotMicRetryAfterActiveRun = true
            return true
        }
        guard runawayGuard.needsHotMicRestartAfterLock else { return false }
        if !settingsManager.hotMicEnabled || hotMicManager.isActive {
            runawayGuard.needsHotMicRestartAfterLock = false
            return false
        }
        scheduleDeferredHotMicResumeIfNeeded()
        return true
    }

    func noteRunawayGuardCaptureAttemptStarted() {
        runawayGuard.captureIdentity &+= 1
        runawayGuard.preArmPeakLevel = 0
        runawayGuard.preArmTranscriptText = nil
    }

    func noteRunawayGuardTranscriptSpeech(_ text: String) {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        guard isRecording || isStartingRecording else { return }
        runawayGuard.preArmTranscriptText = normalized
        guard runawayGuard.guardState != nil else { return }
        let now = runawayGuard.uptimeProvider()
        runawayGuard.guardState?.noteTranscriptSpeech(normalized, at: now)
        if notchCoordinator.runawayWarningHint != nil,
           let state = runawayGuard.guardState,
           case .active = state.evaluate(at: now) {
            notchCoordinator.runawayWarningHint = nil
        }
    }

    func armRunawayGuard(mode: DictationMode) {
        let preArmPeak = max(
            runawayGuard.preArmPeakLevel,
            AudioRecorder.normalizedAudioPower(audioRecorder.captureSink.currentCapturePeakPowerDb)
        )
        let preArmTranscript = runawayGuard.preArmTranscriptText
            ?? trimmedNonEmptyRecordingLiveText()
        let hadPartialTimestamp = dictationSession?.firstPartialUptime != nil
        disarmRunawayGuard()
        guard mode == .dictation || mode == .command else { return }

        runawayGuard.generation &+= 1
        runawayGuard.armCount &+= 1
        let expectedGeneration = runawayGuard.generation
        let startUptime = runawayGuard.uptimeProvider()
        var guardState = DictationRunawayGuard(
            startedUptime: startUptime,
            configuration: runawayGuard.configuration,
            preArmPeakLevel: preArmPeak
        )
        if let preArmTranscript {
            guardState.noteTranscriptSpeech(preArmTranscript, at: startUptime)
        } else if hadPartialTimestamp {
            guardState.noteTranscriptSpeech("__partial__", at: startUptime)
        }
        runawayGuard.guardState = guardState
        let interval = runawayGuard.tickInterval
        runawayGuard.watchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    break
                }
                guard let self, !Task.isCancelled else { break }
                await self.evaluateRunawayGuardTick(expectedGeneration: expectedGeneration)
            }
        }
    }

    func recordRunawayGuardLevel(_ level: Float) {
        let sanitized = DictationRunawayGuard.sanitizeLevel(level)
        guard runawayGuard.guardState != nil else {
            if isStartingRecording || isRecording {
                runawayGuard.preArmPeakLevel = max(runawayGuard.preArmPeakLevel, sanitized)
            }
            return
        }
        let now = runawayGuard.uptimeProvider()
        let isHandsFreeCapture = currentCaptureUsesPersistentPresentation
            || settingsManager.hotkeyMode == .toggle
            || currentMode == .command
        let suppressForTyping = isHandsFreeCapture
            && runawayGuard.isUserActivelyTyping()
        let liveSinkPeak = AudioRecorder.normalizedAudioPower(
            audioRecorder.captureSink.currentCapturePeakPowerDb
        )
        runawayGuard.guardState?.recordLevel(
            sanitized,
            at: now,
            suppressSpeechDetection: suppressForTyping
        )
        runawayGuard.guardState?.observeSinkPeak(liveSinkPeak)
        if notchCoordinator.runawayWarningHint != nil,
           let state = runawayGuard.guardState,
           case .active = state.evaluate(at: now) {
            notchCoordinator.runawayWarningHint = nil
        }
    }

    func disarmRunawayGuard(preserveEvidenceForTrigger: Bool = false) {
        runawayGuard.generation &+= 1
        runawayGuard.watchdogTask?.cancel()
        runawayGuard.watchdogTask = nil
        runawayGuard.guardState = nil
        runawayGuard.preArmPeakLevel = 0
        if !preserveEvidenceForTrigger {
            runawayGuard.preArmTranscriptText = nil
        }
        notchCoordinator.runawayWarningHint = nil
    }

    func evaluateRunawayGuardTick(expectedGeneration: UInt64) async {
        guard runawayGuard.generation == expectedGeneration,
              isRecording,
              currentMode == .dictation || currentMode == .command,
              runawayGuard.guardState != nil else {
            disarmRunawayGuard()
            return
        }

        let liveSinkPeak = AudioRecorder.normalizedAudioPower(
            audioRecorder.captureSink.currentCapturePeakPowerDb
        )
        runawayGuard.guardState?.observeSinkPeak(liveSinkPeak)
        guard let state = runawayGuard.guardState else {
            disarmRunawayGuard()
            return
        }

        let activeMode = currentMode
        let evaluation = state.evaluate(at: runawayGuard.uptimeProvider())
        let hasTranscriptEvidence = dictationSession?.firstPartialUptime != nil
            || trimmedNonEmptyRecordingLiveText() != nil
            || runawayGuard.preArmTranscriptText != nil
        switch evaluation {
        case .active:
            notchCoordinator.runawayWarningHint = nil
        case .warning(let reason, let secondsRemaining):
            let savesToHistory = activeMode == .dictation
                && (state.shouldPreserveSpeechForDictation(
                    for: reason,
                    currentSinkPeakLevel: liveSinkPeak
                ) || hasTranscriptEvidence)
            let hint = DictationRunawayGuard.warningHintText(
                for: reason,
                secondsRemaining: secondsRemaining,
                savesToHistory: savesToHistory
            )
            notchCoordinator.runawayWarningHint = hint
        case .trigger(let reason):
            let expectedArmCount = runawayGuard.armCount
            let shouldPreserveSpeech = activeMode == .dictation
                && (state.shouldPreserveSpeechForDictation(
                    for: reason,
                    currentSinkPeakLevel: liveSinkPeak
                ) || hasTranscriptEvidence)
            // Disarm the polling loop first while keeping transcript evidence
            // intact until the decoupled trigger task rechecks right before
            // acting, so a partial or audio chunk arriving during handoff is
            // never discarded and `watchdogTask.cancel()` never cancels
            // `stopAndTranscribe` inside `endDictation`.
            disarmRunawayGuard(preserveEvidenceForTrigger: true)
            let triggerTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.executeRunawayTrigger(
                    reason: reason,
                    expectedMode: activeMode,
                    guardSnapshot: state,
                    shouldPreserveSpeech: shouldPreserveSpeech,
                    expectedArmCount: expectedArmCount
                )
            }
            runawayGuard.activeTriggerTask = triggerTask
        }
    }

    private func executeRunawayTrigger(
        reason: DictationRunawayGuard.TriggerReason,
        expectedMode: DictationMode,
        guardSnapshot: DictationRunawayGuard,
        shouldPreserveSpeech: Bool,
        expectedArmCount: UInt64
    ) async {
        // Re-validate capture ownership before acting: a memo promotion, manual
        // stop, new recording, or lock/sleep claim can land during the 1-turn
        // task handoff and must not be overwritten or cancelled.
        guard isRecording,
              currentMode == expectedMode,
              runawayGuard.armCount == expectedArmCount,
              !hasPendingLifecycleCancellationForCurrentCapture,
              !isSystemSleeping,
              !isShuttingDown else {
            return
        }
        // Recheck live sink peak and late partial transcripts that may have
        // landed during the 1-turn handoff before choosing destructive cancel.
        let latestSinkPeak = AudioRecorder.normalizedAudioPower(
            audioRecorder.captureSink.currentCapturePeakPowerDb
        )
        let hasLateTranscriptEvidence = dictationSession?.firstPartialUptime != nil
            || trimmedNonEmptyRecordingLiveText() != nil
            || runawayGuard.preArmTranscriptText != nil
        let finalShouldPreserveSpeech = shouldPreserveSpeech
            || (expectedMode == .dictation
                && (guardSnapshot.shouldPreserveSpeechForDictation(
                    for: reason,
                    currentSinkPeakLevel: latestSinkPeak
                ) || hasLateTranscriptEvidence))
        runawayGuard.preArmTranscriptText = nil
        runawayGuard.lastAutoStopSavedToHistory = false
        if finalShouldPreserveSpeech {
            await endDictation(suppressAutoPaste: true)
        } else {
            await cancelRecording(
                reason: reason.rawValue,
                shouldTrackCancellation: true
            )
        }
        let savedToHistory = finalShouldPreserveSpeech && runawayGuard.lastAutoStopSavedToHistory
        let canDisplayNotice: Bool
        switch notchCoordinator.state {
        case .idle, .done:
            canDisplayNotice = true
        default:
            canDisplayNotice = false
        }
        if canDisplayNotice,
           !isRecording,
           !isStartingRecording,
           !isSystemSleeping,
           !isShuttingDown,
           runawayGuard.armCount == expectedArmCount {
            notchCoordinator.showNotice(
                NotchOverlayState.Notice(
                    title: reason.noticeTitle(savedToHistory: savedToHistory),
                    detail: reason.noticeDetail,
                    icon: savedToHistory ? "checkmark.circle" : "mic.slash"
                ),
                timeout: .seconds(4)
            )
        }
    }

    var hasPendingLifecycleCancellationForCurrentCapture: Bool {
        runawayGuard.activeLifecycleCancellationClaims.contains { claim in
            matchesCaptureOwnership(claim.snapshot)
        }
    }

    private func captureOwnershipSnapshot() -> RunawayCaptureOwnershipSnapshot {
        RunawayCaptureOwnershipSnapshot(
            captureIdentity: runawayGuard.captureIdentity,
            preflightID: activeStartPreflight?.id,
            dictationID: activeDictationID,
            wasRecording: isRecording,
            armCount: runawayGuard.armCount
        )
    }

    private func matchesCaptureOwnership(_ snapshot: RunawayCaptureOwnershipSnapshot) -> Bool {
        if let preflightID = snapshot.preflightID {
            return activeStartPreflight?.id == preflightID
        }
        guard activeStartPreflight == nil,
              isRecording || isStartingRecording,
              runawayGuard.captureIdentity == snapshot.captureIdentity else {
            return false
        }
        if let expectedDictationID = snapshot.dictationID, activeDictationID != expectedDictationID {
            return false
        }
        if snapshot.wasRecording && runawayGuard.armCount != snapshot.armCount {
            return false
        }
        return true
    }

    private func hasCaptureToCancelForLock() -> Bool {
        // Preserve only a memo that is ALREADY actively recording at lock time.
        // Starting memos, pending preflights, and active dictation/command
        // captures are all cancelled on lock.
        let isAlreadyRecordingMemo = isRecording && !isStartingRecording && currentMode == .memo
        return (!isAlreadyRecordingMemo && (isRecording || isStartingRecording))
            || activeStartPreflight != nil
    }

    private func cancelActiveNonMemoCaptureForLock() {
        guard !isShuttingDown, !isSystemSleeping else { return }
        guard hasCaptureToCancelForLock() else { return }

        let wasRecording = isRecording
        let ownedCapture = captureOwnershipSnapshot()
        // Mark any pending start preflight cancelled synchronously so an unlock
        // before the cancellation task runs cannot let that preflight admit.
        _ = cancelStartPreflightIfPending()
        // Claim cancellation ownership synchronously before yielding to the
        // cancellation task so a queued hotkey release or memo promotion for
        // THIS capture cannot race ahead, without blocking a newer post-unlock
        // capture started while cleanup finishes hot-mic restoration.
        let claimID = runawayGuard.addLifecycleCancellationClaim(
            kind: .lock,
            snapshot: ownedCapture
        )
        disarmRunawayGuard()
        disarmStartingRecordingWatchdog()
        runawayGuard.suppressStopCueCount += 1
        runawayGuard.screenLockCancellationID &+= 1
        runawayGuard.activeLifecycleCancellationTaskCount += 1
        let cancelID = runawayGuard.screenLockCancellationID
        let previousTask = runawayGuard.screenLockCancellationTask
        let task = Task { @MainActor [weak self] in
            if let previousTask {
                await previousTask.value
            }
            guard let self else { return }
            defer {
                self.runawayGuard.activeLifecycleCancellationTaskCount = max(
                    0,
                    self.runawayGuard.activeLifecycleCancellationTaskCount - 1
                )
                self.runawayGuard.removeLifecycleCancellationClaim(id: claimID)
                self.runawayGuard.suppressStopCueCount = max(
                    0,
                    self.runawayGuard.suppressStopCueCount - 1
                )
                if self.runawayGuard.screenLockCancellationID == cancelID {
                    self.runawayGuard.screenLockCancellationTask = nil
                }
            }
            if self.matchesCaptureOwnership(ownedCapture), self.hasCaptureToCancelForLock() {
                await self.cancelRecording(
                    reason: "screen_locked",
                    shouldTrackCancellation: wasRecording
                )
            }
            if let quiescenceTask = self.captureCancellationQuiescenceTask {
                await quiescenceTask.value
            }
        }
        runawayGuard.screenLockCancellationTask = task
    }

    private func beginSystemSleepCaptureCancellation() {
        let hasActiveCapture = isRecording || isStartingRecording || activeStartPreflight != nil
        let hasPendingLockCancel = runawayGuard.screenLockCancellationTask != nil
        guard hasActiveCapture
            || hasPendingLockCancel
            || runawayGuard.hasActiveCancellationDrain else {
            return
        }
        let wasRecording = isRecording
        let ownedCapture: RunawayCaptureOwnershipSnapshot? = hasActiveCapture
            ? captureOwnershipSnapshot()
            : nil
        let claimID: UInt64?
        if let ownedCapture {
            // Mark any pending start preflight cancelled synchronously so a fast
            // wake before the sleep task runs cannot let that preflight admit.
            _ = cancelStartPreflightIfPending()
            // Claim this specific capture synchronously so a queued hotkey release
            // (`endDictation` / `endCommandMode` / `endMemo`) cannot race ahead
            // of sleep cancellation and run after wake.
            claimID = runawayGuard.addLifecycleCancellationClaim(
                kind: .sleep,
                snapshot: ownedCapture
            )
            disarmStartingRecordingWatchdog()
            runawayGuard.suppressStopCueCount += 1
        } else {
            claimID = nil
        }
        runawayGuard.sleepCancellationID &+= 1
        runawayGuard.activeLifecycleCancellationTaskCount += 1
        let cancelID = runawayGuard.sleepCancellationID
        let previousSleepTask = runawayGuard.sleepCancellationTask
        let previousLockTask = runawayGuard.screenLockCancellationTask
        let task = Task { @MainActor [weak self] in
            if let previousSleepTask {
                await previousSleepTask.value
            }
            if let previousLockTask {
                await previousLockTask.value
            }
            guard let self else { return }
            defer {
                self.runawayGuard.activeLifecycleCancellationTaskCount = max(
                    0,
                    self.runawayGuard.activeLifecycleCancellationTaskCount - 1
                )
                if let claimID {
                    self.runawayGuard.removeLifecycleCancellationClaim(id: claimID)
                    self.runawayGuard.suppressStopCueCount = max(
                        0,
                        self.runawayGuard.suppressStopCueCount - 1
                    )
                }
                if self.runawayGuard.sleepCancellationID == cancelID {
                    self.runawayGuard.sleepCancellationTask = nil
                }
            }
            if let ownedCapture,
               self.matchesCaptureOwnership(ownedCapture),
               self.isRecording || self.isStartingRecording || self.activeStartPreflight != nil {
                await self.cancelRecording(
                    reason: "system_sleep",
                    shouldTrackCancellation: wasRecording
                )
            }
            if let quiescenceTask = self.captureCancellationQuiescenceTask {
                await quiescenceTask.value
            }
            if self.runawayGuard.hasActiveCancellationDrain {
                await self.runawayGuard.waitForActiveCancellationDrain()
            }
        }
        runawayGuard.sleepCancellationTask = task
    }

    private func trimmedNonEmptyRecordingLiveText() -> String? {
        guard let current = notchCoordinator.recordingLiveText?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !current.isEmpty else {
            return nil
        }
        return current
    }
}

@MainActor
extension NotchOverlayState {
    var isHotMic: Bool {
        if case .hotMic = self { return true }
        return false
    }
}

@MainActor
extension NotchCoordinator {
    /// Runaway countdown takes priority over ordinary low-audio/noise-bed hints
    /// and is never cleared by the 10 Hz audio-level feedback check.
    var effectiveRecordingHint: String? {
        if let runaway = runawayWarningHint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !runaway.isEmpty {
            return runaway
        }
        return recordingHint
    }

    var commandListeningStatusText: String {
        effectiveRecordingHint ?? "Listening for command..."
    }

    /// Notch live transcript yields to an active runaway countdown so the
    /// original notch always surfaces the countdown even when a fresh preview
    /// arrives during the max-duration warning window.
    var effectiveNotchRecordingLiveText: String? {
        if let runaway = runawayWarningHint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !runaway.isEmpty {
            return nil
        }
        return recordingLiveText
    }

    /// Touches both `runawayWarningHint` and `recordingLiveText` unconditionally
    /// so `withObservationTracking` observes updates to either property.
    var observedMicroCalloutTextTuple: (String?, String?) {
        (runawayWarningHint, recordingLiveText)
    }

    /// Surfaces the runaway countdown on Glass Circle even when live transcript
    /// preview is disabled, returning to normal preview settings once cleared.
    func glassCircleTranscriptChannel(
        liveTranscriptPreviewEnabled: Bool
    ) -> (enabled: Bool, text: String?) {
        if let runaway = runawayWarningHint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !runaway.isEmpty {
            return (true, runaway)
        }
        return (liveTranscriptPreviewEnabled, recordingLiveText)
    }

    func updateRecordingTransientState(for new: NotchOverlayState) {
        switch new {
        case .recording:
            break
        case .command(.listening):
            recordingLocked = false
            recordingSelectionWordCount = nil
        default:
            recordingLocked = false
            recordingHint = nil
            runawayWarningHint = nil
            recordingSelectionWordCount = nil
            recordingLiveText = nil
        }
    }
}

@MainActor
extension MicroIndicatorCalloutContent {
    /// Resolves callout content for floating micro indicators, giving an active
    /// runaway countdown priority across both dictation and command listening.
    static func resolveForCoordinator(
        _ coordinator: NotchCoordinator,
        style: DictationIndicatorStyle,
        modelTransfer: IndicatorModelTransferState? = nil
    ) -> MicroIndicatorCalloutContent? {
        resolveWithRunawayWarning(
            state: coordinator.state,
            style: style,
            liveText: coordinator.recordingLiveText,
            runawayWarningHint: coordinator.runawayWarningHint,
            modelTransfer: modelTransfer
        )
    }

    static func resolveWithRunawayWarning(
        state: NotchOverlayState,
        style: DictationIndicatorStyle,
        liveText: String?,
        runawayWarningHint: String?,
        modelTransfer: IndicatorModelTransferState? = nil
    ) -> MicroIndicatorCalloutContent? {
        if style.usesFloatingMicroPanel,
           let warning = runawayWarningHint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !warning.isEmpty {
            switch state {
            case .recording, .command(.listening):
                return .live(warning)
            default:
                break
            }
        }
        return resolve(
            state: state,
            style: style,
            liveText: liveText,
            modelTransfer: modelTransfer
        )
    }

    static func resolveForMenuBarWarning(
        state: NotchOverlayState,
        runawayWarningHint: String?
    ) -> MicroIndicatorCalloutContent? {
        guard let warning = runawayWarningHint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !warning.isEmpty else {
            return nil
        }
        switch state {
        case .recording, .command(.listening):
            return .live(warning)
        default:
            return nil
        }
    }
}

@MainActor
extension MenuBarGlyphVisualizationAdapter {
    func syncRunawayWarningCallout(
        for phase: MenuBarMicroGlyphView.Phase,
        coordinator: NotchCoordinator
    ) {
        switch phase {
        case .listening, .memo, .command:
            guard let content = MicroIndicatorCalloutContent.resolveForMenuBarWarning(
                state: coordinator.state,
                runawayWarningHint: coordinator.runawayWarningHint
            ),
                  let anchor = indicatorAnchor() else {
                runawayCallout.hide()
                return
            }
            let placed = MicroIndicatorCalloutPlacement.anchor(
                indicator: anchor.rect,
                passiveMicCard: MicroMicTooltipController.shared.passiveCardFrame
            )
            runawayCallout.sync(
                content,
                anchor: placed,
                edge: anchor.edge,
                issue: nil,
                onAction: {}
            )
        case .idle, .processing, .done, .error:
            runawayCallout.hide()
        }
    }
}
