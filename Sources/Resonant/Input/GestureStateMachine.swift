import Foundation

/// Configuration driving hotkey gesture disambiguation.
struct GestureConfiguration: Equatable {
    var triggers: [HotkeyTrigger]
    var mode: HotkeyMode
    var observesFnTrigger: Bool
    var observesCommandTrigger: Bool
    var holdToTalkLockEnabled: Bool
    var doubleTapLockEnabled: Bool
    var hasCommandShortcut: Bool
    var isControlConfiguredAsTrigger: Bool

    init(
        triggers: [HotkeyTrigger]? = nil,
        mode: HotkeyMode = .hold,
        observesFnTrigger: Bool = true,
        observesCommandTrigger: Bool? = nil,
        holdToTalkLockEnabled: Bool = true,
        doubleTapLockEnabled: Bool = false,
        hasCommandShortcut: Bool = false,
        isControlConfiguredAsTrigger: Bool = false
    ) {
        if let triggers {
            let normalizedTriggers = HotkeyTrigger.normalizedList(triggers)
            self.triggers = normalizedTriggers
            self.observesFnTrigger = normalizedTriggers.contains(.fn)
            self.isControlConfiguredAsTrigger = normalizedTriggers.contains(.custom(keyCode: 59))
                || normalizedTriggers.contains(.custom(keyCode: 62))
        } else {
            var derivedTriggers: [HotkeyTrigger] = []
            if observesFnTrigger {
                derivedTriggers.append(.fn)
            }
            if isControlConfiguredAsTrigger {
                derivedTriggers.append(.custom(keyCode: 59))
            }
            if derivedTriggers.isEmpty {
                derivedTriggers.append(.rightOption)
            }
            self.triggers = derivedTriggers
            self.observesFnTrigger = observesFnTrigger
            self.isControlConfiguredAsTrigger = isControlConfiguredAsTrigger
        }
        let defaultObservesCommandTrigger = self.triggers.contains(.fn)
            || self.triggers.contains(.rightOption)
            || self.triggers.contains { trigger in
                if case .custom(let code) = trigger {
                    return code != 56 && code != 60
                }
                return false
            }
        self.observesCommandTrigger = observesCommandTrigger ?? defaultObservesCommandTrigger
        self.mode = mode.normalized
        self.holdToTalkLockEnabled = holdToTalkLockEnabled
        self.doubleTapLockEnabled = doubleTapLockEnabled
        self.hasCommandShortcut = hasCommandShortcut
    }

    var captureTriggerConfiguration: CaptureTriggerStateMachine.Configuration {
        CaptureTriggerStateMachine.Configuration(
            mode: mode.normalized,
            observesFnTrigger: observesFnTrigger,
            hasCommandShortcut: hasCommandShortcut,
            observesCommandTrigger: observesCommandTrigger
        )
    }
}

/// Lifecycle stage of the current capture's `.start` command.
enum StartDispatchPhase: Equatable, Sendable {
    case awaitingCommandGrace
    case startDispatched
    case startCompleted
}

/// Pending Spacebar chord action waiting for the next trigger edge or grace timeout.
enum SpaceChordArm: Equatable, Sendable {
    case none
    case lockAfterTrigger
    case stopAfterTrigger
}

/// Sub-states for toggle-mode dictation.
enum TogglePhase: Equatable, Sendable {
    case tapCandidate(invalidated: Bool, triggerDownAt: TimeInterval)
    case active(generation: UInt64, tapCandidateHeld: Bool, tapInvalidated: Bool)
}

/// Pending start+end pair deferred until the 250 ms command-chord grace expires
/// when `doubleTapLockEnabled == false` and release confirmed inside grace.
struct DeferredGraceEnd: Equatable, Sendable {
    let triggerUptime: TimeInterval
    let stopUptime: TimeInterval
    let effectiveEndUptime: TimeInterval?
}

/// Exhaustive single-capture hotkey gesture state.
enum GestureState: Equatable, Sendable {
    case idle(spaceChordArm: SpaceChordArm = .none)
    case firstDown(generation: UInt64, triggerDownAt: TimeInterval, startPhase: StartDispatchPhase, holdStartUptime: TimeInterval)
    case gap(generation: UInt64, firstReleasedAt: TimeInterval, triggerDownAt: TimeInterval, startPhase: StartDispatchPhase)
    case secondDown(generation: UInt64, triggerDownAt: TimeInterval, firstTriggerDownAt: TimeInterval, startPhase: StartDispatchPhase, holdStartUptime: TimeInterval)
    case hold(generation: UInt64, triggerDownAt: TimeInterval, startPhase: StartDispatchPhase, holdStartUptime: TimeInterval, releaseConfirmationPending: Bool)
    case memo(generation: UInt64, triggerDownAt: TimeInterval, startPhase: StartDispatchPhase, releaseConfirmationPending: Bool)
    case lockPending(generation: UInt64, mode: DictationMode, triggerHeld: Bool, triggerDownAt: TimeInterval, startPhase: StartDispatchPhase, spaceChordArm: SpaceChordArm, lockSource: String)
    case locked(generation: UInt64, mode: DictationMode, triggerHeld: Bool, spaceChordArm: SpaceChordArm)
    case lockedStopPending(generation: UInt64, mode: DictationMode, startPhase: StartDispatchPhase, triggerDownAt: TimeInterval, wasLockPending: Bool, originalTriggerDownAt: TimeInterval)
    case toggle(TogglePhase)
    case command
    case ending(generation: UInt64?, mode: DictationMode, isToggleSession: Bool, toggleFinalizing: Bool, pendingToggleRestart: Bool, triggerHeld: Bool, tapCandidateInvalidated: Bool, deferredGraceEnd: DeferredGraceEnd?)
}

/// Timer categories managed outside the pure reducer.
enum GestureTimerKind: String, Equatable, Hashable, Sendable {
    case commandGrace
    case doubleTapGap
    case releaseConfirmation
    case lockChordGrace
    case toggleTapRescue
}

/// Identifies a specific timer instance by kind and optional capture generation.
struct GestureTimerSlot: Equatable, Hashable, Sendable {
    let kind: GestureTimerKind
    let generation: UInt64?

    init(kind: GestureTimerKind, generation: UInt64? = nil) {
        self.kind = kind
        self.generation = generation
    }

    static func commandGrace(generation: UInt64) -> GestureTimerSlot {
        GestureTimerSlot(kind: .commandGrace, generation: generation)
    }

    static func doubleTapGap(generation: UInt64) -> GestureTimerSlot {
        GestureTimerSlot(kind: .doubleTapGap, generation: generation)
    }

    static func releaseConfirmation(generation: UInt64) -> GestureTimerSlot {
        GestureTimerSlot(kind: .releaseConfirmation, generation: generation)
    }

    static let lockChordGrace = GestureTimerSlot(kind: .lockChordGrace, generation: nil)
    static let toggleTapRescue = GestureTimerSlot(kind: .toggleTapRescue, generation: nil)
}

/// Complete state owned by the hotkey gesture reducer.
struct GestureMachineState: Equatable {
    var config: GestureConfiguration
    var state: GestureState = .idle(spaceChordArm: .none)
    var nextGeneration: UInt64 = 0
    var commandChord = CaptureTriggerStateMachine()
    var controlHeld: Bool = false
    var nonTriggerModifierHeld: Bool = false
    var suppressNextTriggerUp: Bool = false
    var spaceKeyDown: Bool = false
    var escapeKeyDown: Bool = false
    var externalRecordingActive: Bool = false
    var toggleStartActionAt: TimeInterval?
    var lastToggleTapActionAt: TimeInterval?
    var lastToggleStopActionAt: TimeInterval?
    var pendingReleaseUptime: TimeInterval?
    var pendingToggleTapDownAt: TimeInterval?
    var activeCaptureTriggerUptime: TimeInterval?
    var retiredHoldSyncCount: Int = 0
    var interruptedLockedMode: DictationMode?
    var doubleTapLockedAtUptime: TimeInterval?
    var lastTriggerSource: String = "None"

    init(config: GestureConfiguration = GestureConfiguration()) {
        self.config = config
    }

    var hasRetiredHoldInFlight: Bool {
        retiredHoldSyncCount > 0
    }

    var isRecordingLocked: Bool {
        switch state {
        case .lockPending, .locked, .lockedStopPending:
            return true
        case .idle, .firstDown, .gap, .secondDown, .hold, .memo, .toggle, .command, .ending:
            return false
        }
    }

    var isDoubleTapWindowActive: Bool {
        if case .gap = state {
            return true
        }
        return false
    }

    var activeMode: DictationMode {
        switch state {
        case .idle, .firstDown, .gap, .secondDown, .hold, .toggle:
            return .dictation
        case .memo:
            return .memo
        case .lockPending(_, let mode, _, _, _, _, _),
             .locked(_, let mode, _, _),
             .lockedStopPending(_, let mode, _, _, _, _),
             .ending(_, let mode, _, _, _, _, _, _):
            return mode
        case .command:
            return .command
        }
    }

    var activeGeneration: UInt64? {
        switch state {
        case .idle, .toggle(.tapCandidate), .command:
            return nil
        case .firstDown(let gen, _, _, _),
             .gap(let gen, _, _, _),
             .secondDown(let gen, _, _, _, _),
             .hold(let gen, _, _, _, _),
             .memo(let gen, _, _, _),
             .lockPending(let gen, _, _, _, _, _, _),
             .locked(let gen, _, _, _),
             .lockedStopPending(let gen, _, _, _, _, _),
             .toggle(.active(let gen, _, _)):
            return gen
        case .ending(let gen, _, _, _, _, _, _, _):
            return gen
        }
    }

    var isToggleDictationSessionInProgress: Bool {
        switch state {
        case .toggle(.active):
            return true
        case .ending(_, _, let isToggleSession, _, _, _, _, _):
            return isToggleSession
        default:
            return false
        }
    }

    var isAwaitingPreStartGrace: Bool {
        switch state {
        case .firstDown(_, _, .awaitingCommandGrace, _),
             .gap(_, _, _, .awaitingCommandGrace),
             .secondDown(_, _, _, .awaitingCommandGrace, _),
             .hold(_, _, .awaitingCommandGrace, _, _),
             .memo(_, _, .awaitingCommandGrace, _),
             .lockPending(_, _, _, _, .awaitingCommandGrace, _, _),
             .lockedStopPending(_, _, .awaitingCommandGrace, _, _, _):
            return true
        case .ending(_, _, _, _, _, _, _, let deferredGraceEnd):
            return deferredGraceEnd != nil
        default:
            return false
        }
    }

    /// True while a trigger key-down has emitted `.prepareCapture` (and may
    /// already present the recording indicator) before `.captureCommand(.start)`
    /// has been dispatched to `AppState`.
    var isAwaitingSpeculativeCaptureStart: Bool {
        if isAwaitingPreStartGrace {
            return true
        }
        if case .toggle(.tapCandidate(invalidated: false, _)) = state {
            return true
        }
        return false
    }

    var isTriggerHeld: Bool {
        switch state {
        case .firstDown, .secondDown, .hold, .memo, .lockedStopPending, .toggle(.tapCandidate):
            return true
        case .lockPending(_, _, let triggerHeld, _, _, _, _),
             .locked(_, _, let triggerHeld, _):
            return triggerHeld
        case .toggle(.active(_, let tapCandidateHeld, _)):
            return tapCandidateHeld
        case .ending(_, _, _, _, _, let triggerHeld, _, _):
            return triggerHeld
        case .idle, .gap, .command:
            return false
        }
    }
}

/// Inputs accepted by `GestureStateMachine.reduce(_:event:now:)`.
enum GestureEvent: Equatable {
    case triggerDown(controlHeld: Bool = false, nonTriggerModifierHeld: Bool = false, bypassCommandSuppression: Bool = false)
    case triggerUp(isPhysicallyPressed: Bool = false, bypassReleaseConfirmation: Bool = false)
    case controlChanged(isHeld: Bool)
    case nonTriggerModifierChanged(isHeld: Bool)
    case capsLockToggled(isOn: Bool)
    case interveningKeyDown
    case spaceDown(isTriggerPhysicallyPressed: Bool = false, isRecentTyping: Bool = false)
    case spaceUp
    case commandChordChanged(triggerDown: Bool, shiftDown: Bool)
    case escapeDown
    case escapeUp
    case timerExpired(GestureTimerSlot, isTriggerPhysicallyPressed: Bool = false)
    case captureStartCompleted(generation: UInt64)
    case syncRecordingState(
        isActive: Bool,
        isLocked: Bool,
        isFinishing: Bool = false,
        startRejected: Bool = false,
        isTriggerPhysicallyPressed: Bool = false,
        executingGeneration: UInt64? = nil,
        isExecutingStart: Bool = false,
        hasRetiredWorkInQueue: Bool? = nil,
        isStartQueued: Bool = false,
        escapedStartMode: DictationMode? = nil
    )
    case reconfigure(GestureConfiguration)
    case setDoubleTapLockEnabled(Bool)
    case setHasCommandShortcut(Bool)
    case noteTriggerHold(source: String)

    static func commandChordChanged(functionDown: Bool, shiftDown: Bool) -> GestureEvent {
        .commandChordChanged(triggerDown: functionDown, shiftDown: shiftDown)
    }
}

/// Side effects emitted by `GestureStateMachine.reduce(_:event:now:)`.
enum GestureEffect: Equatable, Sendable {
    case prepareCapture(uptime: TimeInterval)
    case captureCommand(CaptureCommand)
    case markCaptureRejected(generation: UInt64)
    case cancelCaptureQueue
    case armTimer(GestureTimerSlot)
    case cancelTimer(GestureTimerSlot)
    case setDoubleTapWindowDeadline(TimeInterval?)
    case clearObservedTrigger(alsoClearSpace: Bool)
    case startOrToggleCommand
    case endCommand
    case cancelActiveInteraction
}

/// Pure deterministic state machine governing Resonant's hotkey gestures.
enum GestureStateMachine {
    static let doubleTapMinGapDuration: TimeInterval = 0.025
    static let doubleTapMaxHoldDuration: TimeInterval = 0.35
    static let doubleTapMaxSecondHoldDuration: TimeInterval = 0.45
    static let doubleTapMaxGapDuration: TimeInterval = 0.50
    static let doubleTapGapTimerDuration: Duration = .milliseconds(500)
    static let doubleTapPostLockStopArmDelay: TimeInterval = 0.20
    static let lockChordGraceDuration: Duration = .milliseconds(250)
    static let holdTriggerReleaseConfirmationDelay: Duration = .milliseconds(60)
    static let commandChordGraceDuration: Duration = .milliseconds(250)
    static let memoChordPromotionWindow: TimeInterval = 0.12
    static let toggleTapActionCooldown: TimeInterval = 0.18
    static let toggleStopBounceCooldown: TimeInterval = 0.75
    static let toggleStopArmDelay: TimeInterval = 0.65

    static func reduce(
        _ state: GestureMachineState,
        event: GestureEvent,
        now: TimeInterval
    ) -> (GestureMachineState, [GestureEffect]) {
        var next = state
        var effects: [GestureEffect] = []

        switch event {
        case .triggerDown(let controlHeld, let nonTriggerModifierHeld, let bypassCommandSuppression):
            handleTriggerDown(
                &next,
                effects: &effects,
                controlHeld: controlHeld,
                nonTriggerModifierHeld: nonTriggerModifierHeld,
                bypassCommandSuppression: bypassCommandSuppression,
                now: now
            )
        case .triggerUp(let isPhysicallyPressed, let bypassReleaseConfirmation):
            handleTriggerUp(
                &next,
                effects: &effects,
                isPhysicallyPressed: isPhysicallyPressed,
                bypassReleaseConfirmation: bypassReleaseConfirmation,
                now: now
            )
        case .controlChanged(let isHeld):
            handleControlChanged(&next, effects: &effects, isHeld: isHeld, now: now)
        case .nonTriggerModifierChanged(let isHeld):
            handleNonTriggerModifierChanged(&next, effects: &effects, isHeld: isHeld)
        case .capsLockToggled(let isOn):
            handleCapsLockToggled(&next, effects: &effects, isOn: isOn)
        case .interveningKeyDown:
            handleInterveningKeyDown(&next, effects: &effects)
        case .spaceDown(let isTriggerPhysicallyPressed, let isRecentTyping):
            handleSpaceDown(&next, effects: &effects, isTriggerPhysicallyPressed: isTriggerPhysicallyPressed, isRecentTyping: isRecentTyping, now: now)
        case .spaceUp:
            handleSpaceUp(&next, effects: &effects)
        case .commandChordChanged(let triggerDown, let shiftDown):
            handleCommandChordChanged(&next, effects: &effects, triggerDown: triggerDown, shiftDown: shiftDown)
        case .escapeDown:
            handleEscapeDown(&next, effects: &effects)
        case .escapeUp:
            next.escapeKeyDown = false
        case .timerExpired(let slot, let isTriggerPhysicallyPressed):
            handleTimerExpired(&next, effects: &effects, slot: slot, isTriggerPhysicallyPressed: isTriggerPhysicallyPressed, now: now)
        case .captureStartCompleted(let generation):
            handleCaptureStartCompleted(&next, generation: generation)
        case .syncRecordingState(
            let isActive,
            let isLocked,
            let isFinishing,
            let startRejected,
            let isTriggerPhysicallyPressed,
            let executingGeneration,
            let isExecutingStart,
            let hasRetiredWorkInQueue,
            let isStartQueued,
            let escapedStartMode
        ):
            handleSyncRecordingState(
                &next,
                effects: &effects,
                isActive: isActive,
                isLocked: isLocked,
                isFinishing: isFinishing,
                startRejected: startRejected,
                isTriggerPhysicallyPressed: isTriggerPhysicallyPressed,
                executingGeneration: executingGeneration,
                isExecutingStart: isExecutingStart,
                hasRetiredWorkInQueue: hasRetiredWorkInQueue,
                isStartQueued: isStartQueued,
                escapedStartMode: escapedStartMode,
                now: now
            )
        case .reconfigure(let newConfig):
            handleReconfigure(&next, effects: &effects, newConfig: newConfig, now: now)
        case .setDoubleTapLockEnabled(let enabled):
            handleSetDoubleTapLockEnabled(&next, effects: &effects, enabled: enabled)
        case .setHasCommandShortcut(let hasCommandShortcut):
            next.config.hasCommandShortcut = hasCommandShortcut
        case .noteTriggerHold(let source):
            next.lastTriggerSource = "\(source): hold"
        }

        return (next, effects)
    }

    // MARK: - Trigger Down

    private static func handleTriggerDown(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        controlHeld: Bool,
        nonTriggerModifierHeld: Bool,
        bypassCommandSuppression: Bool,
        now: TimeInterval
    ) {
        if !bypassCommandSuppression {
            switch next.commandChord.handleTriggerRefresh(isPressed: true) {
            case .accept:
                break
            case .suppressUntilReleased:
                next.lastTriggerSource = "trigger: commandChordSuppressed"
                return
            }
        }

        next.interruptedLockedMode = nil

        let effectiveControlHeld = (controlHeld || next.controlHeld) && !next.config.isControlConfiguredAsTrigger
        let effectiveNonTriggerMod = nonTriggerModifierHeld || next.nonTriggerModifierHeld

        // If trigger is already logically held (e.g. pending release confirmation rescue or chord update).
        if next.isTriggerHeld {
            cancelPendingReleaseConfirmationIfNeeded(&next, effects: &effects)
            updateChordMode(&next, effects: &effects, controlHeld: effectiveControlHeld, now: now)
            return
        }

        next.suppressNextTriggerUp = false

        switch next.state {
        case .idle(let spaceChordArm):
            beginFromIdleOrEnded(
                &next,
                effects: &effects,
                spaceChordArm: spaceChordArm,
                controlHeld: effectiveControlHeld,
                nonTriggerModifierHeld: effectiveNonTriggerMod,
                now: now
            )

        case .gap(let gen, let firstReleasedAt, let triggerDownAt, let startPhase):
            let gap = now - firstReleasedAt
            if gap >= 0,
               gap < doubleTapMinGapDuration,
               next.config.mode == .hold,
               !effectiveControlHeld,
               !next.spaceKeyDown,
               !effectiveNonTriggerMod {
                effects.append(.cancelTimer(.doubleTapGap(generation: gen)))
                effects.append(.setDoubleTapWindowDeadline(nil))
                next.activeCaptureTriggerUptime = triggerDownAt
                next.lastTriggerSource = "doubleTap: bounceRescuedToHold"
                next.state = .hold(
                    generation: gen,
                    triggerDownAt: triggerDownAt,
                    startPhase: startPhase,
                    holdStartUptime: triggerDownAt,
                    releaseConfirmationPending: false
                )
                return
            }

            let canTrackDoubleTap = next.config.mode == .hold
                && next.config.doubleTapLockEnabled
                && !effectiveControlHeld
                && !next.spaceKeyDown
                && !effectiveNonTriggerMod

            if canTrackDoubleTap, gap >= doubleTapMinGapDuration, gap <= doubleTapMaxGapDuration {
                effects.append(.cancelTimer(.doubleTapGap(generation: gen)))
                effects.append(.setDoubleTapWindowDeadline(nil))
                next.activeCaptureTriggerUptime = triggerDownAt
                next.lastTriggerSource = "doubleTap: secondDown"
                next.state = .secondDown(
                    generation: gen,
                    triggerDownAt: now,
                    firstTriggerDownAt: triggerDownAt,
                    startPhase: startPhase,
                    holdStartUptime: triggerDownAt
                )
                return
            }

            // Late or ineligible second press: retire gen 1 at Tap 1 release, then start gen 2.
            effects.append(.cancelTimer(.doubleTapGap(generation: gen)))
            effects.append(.setDoubleTapWindowDeadline(nil))
            retireGapCapture(&next, effects: &effects, gen: gen, firstReleasedAt: firstReleasedAt, startPhase: startPhase)
            if startPhase != .awaitingCommandGrace {
                next.retiredHoldSyncCount += 1
            }
            beginFromIdleOrEnded(
                &next,
                effects: &effects,
                spaceChordArm: .none,
                controlHeld: effectiveControlHeld,
                nonTriggerModifierHeld: effectiveNonTriggerMod,
                now: now
            )

        case .lockPending(let gen, let mode, _, let originalTriggerDownAt, let startPhase, let spaceChordArm, let lockSource):
            if spaceChordArm == .stopAfterTrigger {
                effects.append(.cancelTimer(.lockChordGrace))
                performTerminalStop(
                    &next,
                    effects: &effects,
                    gen: gen,
                    mode: mode,
                    startPhase: startPhase,
                    triggerDownAt: originalTriggerDownAt,
                    stopUptime: now,
                    suppressSubsequentTriggerUp: true
                )
            } else if let lockedAt = next.doubleTapLockedAtUptime,
                      now >= lockedAt,
                      now - lockedAt < doubleTapPostLockStopArmDelay {
                next.lastTriggerSource = "doubleTap: postLockBounceIgnored"
                next.state = .lockPending(
                    generation: gen,
                    mode: mode,
                    triggerHeld: true,
                    triggerDownAt: originalTriggerDownAt,
                    startPhase: startPhase,
                    spaceChordArm: spaceChordArm,
                    lockSource: lockSource
                )
                return
            } else {
                next.lastTriggerSource = "lockedTrigger: stopPending"
                next.state = .lockedStopPending(
                    generation: gen,
                    mode: mode,
                    startPhase: startPhase,
                    triggerDownAt: now,
                    wasLockPending: true,
                    originalTriggerDownAt: originalTriggerDownAt
                )
            }

        case .locked(let gen, let mode, _, let spaceChordArm):
            if spaceChordArm == .stopAfterTrigger {
                effects.append(.cancelTimer(.lockChordGrace))
                performTerminalStop(
                    &next,
                    effects: &effects,
                    gen: gen,
                    mode: mode,
                    startPhase: .startCompleted,
                    triggerDownAt: now,
                    stopUptime: now,
                    suppressSubsequentTriggerUp: true
                )
            } else if let lockedAt = next.doubleTapLockedAtUptime,
                      now >= lockedAt,
                      now - lockedAt < doubleTapPostLockStopArmDelay {
                next.lastTriggerSource = "doubleTap: postLockBounceIgnored"
                next.state = .locked(
                    generation: gen,
                    mode: mode,
                    triggerHeld: true,
                    spaceChordArm: spaceChordArm
                )
                return
            } else {
                next.lastTriggerSource = "lockedTrigger: stopPending"
                next.state = .lockedStopPending(
                    generation: gen,
                    mode: mode,
                    startPhase: .startCompleted,
                    triggerDownAt: now,
                    wasLockPending: false,
                    originalTriggerDownAt: now
                )
            }

        case .toggle(.active(let gen, _, _)):
            // Stop gesture does NOT prepare another capture.
            next.state = .toggle(.active(generation: gen, tapCandidateHeld: true, tapInvalidated: false))
            effects.append(.armTimer(.toggleTapRescue))

        case .ending(let gen, let mode, let isToggleSession, let toggleFinalizing, let pendingToggleRestart, _, _, let deferredGraceEnd):
            if isToggleSession {
                if !pendingToggleRestart {
                    next.pendingToggleTapDownAt = now
                }
                next.state = .ending(
                    generation: gen,
                    mode: mode,
                    isToggleSession: true,
                    toggleFinalizing: toggleFinalizing,
                    pendingToggleRestart: pendingToggleRestart,
                    triggerHeld: true,
                    tapCandidateInvalidated: false,
                    deferredGraceEnd: nil
                )
                effects.append(.armTimer(.toggleTapRescue))
            } else if next.config.mode == .toggle && !effectiveControlHeld {
                if !pendingToggleRestart {
                    next.pendingToggleTapDownAt = now
                }
                effects.append(.prepareCapture(uptime: now))
                next.state = .ending(
                    generation: gen,
                    mode: mode,
                    isToggleSession: false,
                    toggleFinalizing: toggleFinalizing,
                    pendingToggleRestart: pendingToggleRestart,
                    triggerHeld: true,
                    tapCandidateInvalidated: false,
                    deferredGraceEnd: deferredGraceEnd
                )
                effects.append(.armTimer(.toggleTapRescue))
            } else {
                // Starting a new hold/memo capture while a prior hold is ending.
                if let gen, deferredGraceEnd != nil {
                    effects.append(.cancelTimer(.commandGrace(generation: gen)))
                } else {
                    next.retiredHoldSyncCount += 1
                }
                beginFromIdleOrEnded(
                    &next,
                    effects: &effects,
                    spaceChordArm: .none,
                    controlHeld: effectiveControlHeld,
                    nonTriggerModifierHeld: effectiveNonTriggerMod,
                    now: now
                )
            }

        case .command:
            break

        case .firstDown, .secondDown, .hold, .memo, .lockedStopPending, .toggle(.tapCandidate):
            break
        }
    }

    private static func beginFromIdleOrEnded(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        spaceChordArm: SpaceChordArm,
        controlHeld: Bool,
        nonTriggerModifierHeld: Bool,
        now: TimeInterval
    ) {
        if spaceChordArm == .lockAfterTrigger {
            effects.append(.cancelTimer(.lockChordGrace))
        }
        effects.append(.prepareCapture(uptime: now))

        if next.config.mode == .toggle && !controlHeld {
            next.state = .toggle(.tapCandidate(invalidated: false, triggerDownAt: now))
            effects.append(.armTimer(.toggleTapRescue))
            return
        }

        let startedMode: DictationMode = controlHeld ? .memo : .dictation
        let gen = allocateGeneration(&next)
        next.activeCaptureTriggerUptime = now
        next.doubleTapLockedAtUptime = nil

        let shouldDelay = next.commandChord.shouldDelayHoldStartForPossibleCommandChord(
            controlHeld: controlHeld,
            configuration: next.config.captureTriggerConfiguration
        )
        let startPhase: StartDispatchPhase = shouldDelay ? .awaitingCommandGrace : .startDispatched

        if spaceChordArm == .lockAfterTrigger {
            next.state = .lockPending(
                generation: gen,
                mode: startedMode,
                triggerHeld: true,
                triggerDownAt: now,
                startPhase: startPhase,
                spaceChordArm: .none,
                lockSource: "spaceChord: lock"
            )
            if shouldDelay {
                next.lastTriggerSource = "spaceChord: lockPending"
                effects.append(.armTimer(.commandGrace(generation: gen)))
            } else {
                next.lastTriggerSource = "spaceChord: lock"
                effects.append(.captureCommand(.start(generation: gen, mode: startedMode, triggerUptime: now)))
                effects.append(.captureCommand(.lock(generation: gen)))
            }
            return
        }

        if shouldDelay {
            effects.append(.armTimer(.commandGrace(generation: gen)))
        } else {
            effects.append(.captureCommand(.start(generation: gen, mode: startedMode, triggerUptime: now)))
        }

        if startedMode == .memo {
            next.state = .memo(
                generation: gen,
                triggerDownAt: now,
                startPhase: startPhase,
                releaseConfirmationPending: false
            )
            return
        }

        let canTrackDoubleTap = next.config.mode == .hold
            && next.config.doubleTapLockEnabled
            && !controlHeld
            && !next.spaceKeyDown
            && !nonTriggerModifierHeld

        if canTrackDoubleTap {
            next.state = .firstDown(
                generation: gen,
                triggerDownAt: now,
                startPhase: startPhase,
                holdStartUptime: now
            )
        } else {
            next.state = .hold(
                generation: gen,
                triggerDownAt: now,
                startPhase: startPhase,
                holdStartUptime: now,
                releaseConfirmationPending: false
            )
        }
    }

    // MARK: - Trigger Up

    private static func handleTriggerUp(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        isPhysicallyPressed: Bool,
        bypassReleaseConfirmation: Bool = false,
        cancelRescueTimer: Bool = true,
        now: TimeInterval
    ) {
        _ = next.commandChord.handleTriggerRefresh(isPressed: false)

        if next.suppressNextTriggerUp {
            next.suppressNextTriggerUp = false
            switch next.state {
            case .ending(let gen, let mode, let isToggleSession, let toggleFinalizing, let pendingToggleRestart, let triggerHeld, _, let deferredGraceEnd):
                if triggerHeld {
                    if cancelRescueTimer {
                        effects.append(.cancelTimer(.toggleTapRescue))
                    }
                    next.state = .ending(
                        generation: gen,
                        mode: mode,
                        isToggleSession: isToggleSession,
                        toggleFinalizing: toggleFinalizing,
                        pendingToggleRestart: pendingToggleRestart,
                        triggerHeld: false,
                        tapCandidateInvalidated: false,
                        deferredGraceEnd: deferredGraceEnd
                    )
                }
            default:
                break
            }
            return
        }

        switch next.state {
        case .idle, .gap, .command:
            break

        case .firstDown(let gen, let triggerDownAt, let startPhase, let holdStartUptime):
            if !bypassReleaseConfirmation && next.config.mode == .hold && next.config.observesFnTrigger && isPhysicallyPressed {
                next.lastTriggerSource = "release: rescued"
                return
            }
            let held = now - triggerDownAt
            if held >= 0 && held <= doubleTapMaxHoldDuration {
                next.lastTriggerSource = "doubleTap: awaitingSecondPress"
                next.state = .gap(
                    generation: gen,
                    firstReleasedAt: now,
                    triggerDownAt: triggerDownAt,
                    startPhase: startPhase
                )
                effects.append(.setDoubleTapWindowDeadline(now + doubleTapMaxGapDuration))
                effects.append(.armTimer(.doubleTapGap(generation: gen)))
                return
            }

            if !bypassReleaseConfirmation && next.config.mode == .hold && next.config.observesFnTrigger {
                next.pendingReleaseUptime = now
                next.lastTriggerSource = "release: upPending"
                next.state = .hold(
                    generation: gen,
                    triggerDownAt: triggerDownAt,
                    startPhase: startPhase,
                    holdStartUptime: holdStartUptime,
                    releaseConfirmationPending: true
                )
                effects.append(.armTimer(.releaseConfirmation(generation: gen)))
                return
            }

            endHoldOrMemoCapture(
                &next,
                effects: &effects,
                gen: gen,
                mode: .dictation,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                stopUptime: now
            )

        case .secondDown(let gen, let triggerDownAt, let firstTriggerDownAt, let startPhase, let holdStartUptime):
            if !bypassReleaseConfirmation && next.config.mode == .hold && next.config.observesFnTrigger && isPhysicallyPressed {
                next.lastTriggerSource = "release: rescued"
                return
            }
            let held = now - triggerDownAt
            if held >= 0 && held <= doubleTapMaxSecondHoldDuration {
                next.doubleTapLockedAtUptime = now
                switch startPhase {
                case .awaitingCommandGrace:
                    next.lastTriggerSource = "doubleTap: lockPending"
                    effects.append(.cancelTimer(.commandGrace(generation: gen)))
                    effects.append(.captureCommand(.start(generation: gen, mode: .dictation, triggerUptime: firstTriggerDownAt)))
                    effects.append(.captureCommand(.lock(generation: gen)))
                    next.state = .lockPending(
                        generation: gen,
                        mode: .dictation,
                        triggerHeld: false,
                        triggerDownAt: firstTriggerDownAt,
                        startPhase: .startDispatched,
                        spaceChordArm: .none,
                        lockSource: "doubleTap: lock"
                    )
                case .startDispatched:
                    next.lastTriggerSource = "doubleTap: lockPending"
                    effects.append(.captureCommand(.lock(generation: gen)))
                    next.state = .lockPending(
                        generation: gen,
                        mode: .dictation,
                        triggerHeld: false,
                        triggerDownAt: firstTriggerDownAt,
                        startPhase: .startDispatched,
                        spaceChordArm: .none,
                        lockSource: "doubleTap: lock"
                    )
                case .startCompleted:
                    next.lastTriggerSource = "doubleTap: lock"
                    effects.append(.captureCommand(.lock(generation: gen)))
                    next.state = .locked(
                        generation: gen,
                        mode: .dictation,
                        triggerHeld: false,
                        spaceChordArm: .none
                    )
                }
                return
            }

            if !bypassReleaseConfirmation && next.config.mode == .hold && next.config.observesFnTrigger {
                next.pendingReleaseUptime = now
                next.activeCaptureTriggerUptime = firstTriggerDownAt
                next.lastTriggerSource = "release: upPending"
                next.state = .hold(
                    generation: gen,
                    triggerDownAt: triggerDownAt,
                    startPhase: startPhase,
                    holdStartUptime: holdStartUptime,
                    releaseConfirmationPending: true
                )
                effects.append(.armTimer(.releaseConfirmation(generation: gen)))
                return
            }

            endHoldOrMemoCapture(
                &next,
                effects: &effects,
                gen: gen,
                mode: .dictation,
                triggerDownAt: firstTriggerDownAt,
                startPhase: startPhase,
                stopUptime: now
            )

        case .hold(let gen, let triggerDownAt, let startPhase, let holdStartUptime, let releasePending):
            guard !releasePending else {
                if isPhysicallyPressed {
                    next.pendingReleaseUptime = nil
                    next.lastTriggerSource = "release: rescued"
                    next.state = .hold(
                        generation: gen,
                        triggerDownAt: triggerDownAt,
                        startPhase: startPhase,
                        holdStartUptime: holdStartUptime,
                        releaseConfirmationPending: false
                    )
                    effects.append(.cancelTimer(.releaseConfirmation(generation: gen)))
                }
                return
            }
            if needsReleaseConfirmation(next, triggerDownAt: triggerDownAt, bypassReleaseConfirmation: bypassReleaseConfirmation, now: now) {
                if isPhysicallyPressed {
                    next.lastTriggerSource = "release: rescued"
                    return
                }
                next.pendingReleaseUptime = now
                next.lastTriggerSource = "release: upPending"
                next.state = .hold(
                    generation: gen,
                    triggerDownAt: triggerDownAt,
                    startPhase: startPhase,
                    holdStartUptime: holdStartUptime,
                    releaseConfirmationPending: true
                )
                effects.append(.armTimer(.releaseConfirmation(generation: gen)))
                return
            }

            endHoldOrMemoCapture(
                &next,
                effects: &effects,
                gen: gen,
                mode: .dictation,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                stopUptime: now
            )

        case .memo(let gen, let triggerDownAt, let startPhase, let releasePending):
            guard !releasePending else {
                if isPhysicallyPressed {
                    next.pendingReleaseUptime = nil
                    next.lastTriggerSource = "release: rescued"
                    next.state = .memo(
                        generation: gen,
                        triggerDownAt: triggerDownAt,
                        startPhase: startPhase,
                        releaseConfirmationPending: false
                    )
                    effects.append(.cancelTimer(.releaseConfirmation(generation: gen)))
                }
                return
            }
            if needsReleaseConfirmation(next, triggerDownAt: triggerDownAt, bypassReleaseConfirmation: bypassReleaseConfirmation, now: now) {
                if isPhysicallyPressed {
                    next.lastTriggerSource = "release: rescued"
                    return
                }
                next.pendingReleaseUptime = now
                next.lastTriggerSource = "release: upPending"
                next.state = .memo(
                    generation: gen,
                    triggerDownAt: triggerDownAt,
                    startPhase: startPhase,
                    releaseConfirmationPending: true
                )
                effects.append(.armTimer(.releaseConfirmation(generation: gen)))
                return
            }

            endHoldOrMemoCapture(
                &next,
                effects: &effects,
                gen: gen,
                mode: .memo,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                stopUptime: now
            )

        case .lockPending(let gen, let mode, _, let triggerDownAt, let startPhase, let spaceChordArm, let lockSource):
            next.state = .lockPending(
                generation: gen,
                mode: mode,
                triggerHeld: false,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                spaceChordArm: spaceChordArm,
                lockSource: lockSource
            )

        case .locked(let gen, let mode, _, let spaceChordArm):
            next.state = .locked(
                generation: gen,
                mode: mode,
                triggerHeld: false,
                spaceChordArm: spaceChordArm
            )

        case .lockedStopPending(let gen, let mode, let startPhase, _, _, let originalTriggerDownAt):
            performTerminalStop(
                &next,
                effects: &effects,
                gen: gen,
                mode: mode,
                startPhase: startPhase,
                triggerDownAt: originalTriggerDownAt,
                stopUptime: now,
                suppressSubsequentTriggerUp: false
            )

        case .toggle(let phase):
            completeToggleTriggerUp(&next, effects: &effects, phase: phase, cancelRescueTimer: cancelRescueTimer, now: now)

        case .ending(let gen, let mode, let isToggleSession, let toggleFinalizing, let pendingToggleRestart, let triggerHeld, let tapInvalidated, let deferredGraceEnd):
            guard triggerHeld else { return }
            if cancelRescueTimer {
                effects.append(.cancelTimer(.toggleTapRescue))
            }
            var updatedRestart = pendingToggleRestart
            if next.config.mode == .toggle && !toggleFinalizing && !tapInvalidated {
                if shouldSuppressToggleTapBounce(next, now: now) {
                    next.lastTriggerSource = "toggle: bounceSuppressed"
                    if !pendingToggleRestart {
                        next.pendingToggleTapDownAt = nil
                    }
                } else {
                    next.lastToggleTapActionAt = now
                    if next.pendingToggleTapDownAt == nil {
                        next.pendingToggleTapDownAt = now
                    }
                    updatedRestart = true
                }
            } else if !pendingToggleRestart {
                next.pendingToggleTapDownAt = nil
            }
            next.state = .ending(
                generation: gen,
                mode: mode,
                isToggleSession: isToggleSession,
                toggleFinalizing: toggleFinalizing,
                pendingToggleRestart: updatedRestart,
                triggerHeld: false,
                tapCandidateInvalidated: false,
                deferredGraceEnd: deferredGraceEnd
            )
        }
    }

    // MARK: - Modifier / Intervening Key / Space Events

    private static func handleControlChanged(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        isHeld: Bool,
        now: TimeInterval
    ) {
        next.controlHeld = isHeld
        guard isHeld, !next.config.isControlConfiguredAsTrigger else { return }

        if case .gap(let gen, let firstReleasedAt, _, let startPhase) = next.state {
            invalidateGapToEnd(&next, effects: &effects, gen: gen, firstReleasedAt: firstReleasedAt, startPhase: startPhase)
            return
        }

        if case .toggle(.active(let gen, true, let invalidated)) = next.state {
            if !invalidated {
                effects.append(.cancelTimer(.toggleTapRescue))
                next.state = .toggle(.active(generation: gen, tapCandidateHeld: true, tapInvalidated: true))
            }
            return
        }

        if case .ending(let gen, let mode, true, let toggleFinalizing, let pendingToggleRestart, true, let invalidated, let deferredGraceEnd) = next.state {
            if !invalidated {
                effects.append(.cancelTimer(.toggleTapRescue))
                next.state = .ending(
                    generation: gen,
                    mode: mode,
                    isToggleSession: true,
                    toggleFinalizing: toggleFinalizing,
                    pendingToggleRestart: pendingToggleRestart,
                    triggerHeld: true,
                    tapCandidateInvalidated: true,
                    deferredGraceEnd: deferredGraceEnd
                )
            }
            return
        }

        updateChordMode(&next, effects: &effects, controlHeld: true, now: now)
    }

    private static func disarmSpaceChordIfIdleOrLocked(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect]
    ) {
        switch next.state {
        case .idle(let spaceChordArm) where spaceChordArm != .none:
            effects.append(.cancelTimer(.lockChordGrace))
            next.state = .idle(spaceChordArm: .none)
        case .lockPending(let gen, let mode, let triggerHeld, let triggerDownAt, let startPhase, let spaceChordArm, let lockSource) where spaceChordArm != .none:
            effects.append(.cancelTimer(.lockChordGrace))
            next.state = .lockPending(
                generation: gen,
                mode: mode,
                triggerHeld: triggerHeld,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                spaceChordArm: .none,
                lockSource: lockSource
            )
        case .locked(let gen, let mode, let triggerHeld, let spaceChordArm) where spaceChordArm != .none:
            effects.append(.cancelTimer(.lockChordGrace))
            next.state = .locked(
                generation: gen,
                mode: mode,
                triggerHeld: triggerHeld,
                spaceChordArm: .none
            )
        default:
            break
        }
    }

    private static func handleNonTriggerModifierChanged(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        isHeld: Bool
    ) {
        next.nonTriggerModifierHeld = isHeld
        guard isHeld else { return }
        invalidateDoubleTapOrToggleCandidate(&next, effects: &effects)
        disarmSpaceChordIfIdleOrLocked(&next, effects: &effects)
    }

    private static func handleCapsLockToggled(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        isOn: Bool
    ) {
        // Caps Lock never latches `nonTriggerModifierHeld`; toggling it only
        // invalidates an active double-tap candidate (and ON invalidates toggle tap).
        invalidateDoubleTapCandidate(&next, effects: &effects)
        disarmSpaceChordIfIdleOrLocked(&next, effects: &effects)
        if isOn {
            invalidateToggleTapCandidateIfHeld(&next, effects: &effects)
        }
    }

    private static func handleInterveningKeyDown(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect]
    ) {
        invalidateDoubleTapOrToggleCandidate(&next, effects: &effects)
        disarmSpaceChordIfIdleOrLocked(&next, effects: &effects)
    }

    private static func handleSpaceDown(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        isTriggerPhysicallyPressed: Bool,
        isRecentTyping: Bool,
        now: TimeInterval
    ) {
        // Bare Space during Gap invalidates the double-tap candidate FIRST,
        // before `holdToTalkLockEnabled` is checked, and never sets `spaceKeyDown`.
        if case .gap(let gen, let firstReleasedAt, _, let startPhase) = next.state {
            invalidateGapToEnd(&next, effects: &effects, gen: gen, firstReleasedAt: firstReleasedAt, startPhase: startPhase)
            return
        }

        if !next.config.holdToTalkLockEnabled {
            switch next.state {
            case .firstDown, .secondDown:
                invalidateDoubleTapCandidate(&next, effects: &effects)
            case .toggle(.tapCandidate), .toggle(.active(_, true, _)), .ending(_, _, _, _, _, true, _, _):
                invalidateToggleTapCandidateIfHeld(&next, effects: &effects)
            default:
                break
            }
            return
        }

        if case .toggle(let phase) = next.state {
            switch phase {
            case .tapCandidate(let invalidated, let triggerDownAt):
                if next.controlHeld && !next.config.isControlConfiguredAsTrigger && !next.externalRecordingActive {
                    guard !next.spaceKeyDown else { return }
                    effects.append(.cancelTimer(.lockChordGrace))
                    effects.append(.cancelTimer(.toggleTapRescue))
                    next.spaceKeyDown = true
                    let gen = allocateGeneration(&next)
                    next.activeCaptureTriggerUptime = triggerDownAt
                    next.lastTriggerSource = "spaceChord: lockPending"
                    effects.append(.captureCommand(.start(generation: gen, mode: .memo, triggerUptime: triggerDownAt)))
                    effects.append(.captureCommand(.lock(generation: gen)))
                    next.state = .lockPending(
                        generation: gen,
                        mode: .memo,
                        triggerHeld: true,
                        triggerDownAt: triggerDownAt,
                        startPhase: .startDispatched,
                        spaceChordArm: .none,
                        lockSource: "spaceChord: lock"
                    )
                    return
                }
                if !invalidated {
                    effects.append(.cancelTimer(.toggleTapRescue))
                    next.state = .toggle(.tapCandidate(invalidated: true, triggerDownAt: triggerDownAt))
                }
                return
            case .active(let gen, let tapHeld, let invalidated):
                if tapHeld && !invalidated {
                    effects.append(.cancelTimer(.toggleTapRescue))
                    next.state = .toggle(.active(generation: gen, tapCandidateHeld: true, tapInvalidated: true))
                }
                return
            }
        }

        if case .ending(_, _, true, _, _, _, _, _) = next.state {
            invalidateToggleTapCandidateIfHeld(&next, effects: &effects)
            return
        }

        guard !next.spaceKeyDown else { return }

        switch next.state {
        case .idle(let spaceChordArm):
            guard next.config.mode == .hold,
                  !next.suppressNextTriggerUp,
                  !next.externalRecordingActive,
                  !isTriggerPhysicallyPressed,
                  !isRecentTyping else {
                return
            }
            next.spaceKeyDown = true
            effects.append(.cancelTimer(.lockChordGrace))
            next.lastTriggerSource = "spaceChord: lockPending"
            if spaceChordArm != .lockAfterTrigger {
                next.state = .idle(spaceChordArm: .lockAfterTrigger)
            }

        case .firstDown(let gen, let triggerDownAt, let startPhase, _):
            guard !next.suppressNextTriggerUp else { return }
            next.spaceKeyDown = true
            effects.append(.cancelTimer(.lockChordGrace))
            lockHoldOrMemoCapture(
                &next,
                effects: &effects,
                gen: gen,
                mode: .dictation,
                triggerHeld: true,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase
            )

        case .secondDown(let gen, _, let firstTriggerDownAt, let startPhase, _):
            guard !next.suppressNextTriggerUp else { return }
            next.spaceKeyDown = true
            effects.append(.cancelTimer(.lockChordGrace))
            lockHoldOrMemoCapture(
                &next,
                effects: &effects,
                gen: gen,
                mode: .dictation,
                triggerHeld: true,
                triggerDownAt: firstTriggerDownAt,
                startPhase: startPhase
            )

        case .hold(let gen, let triggerDownAt, let startPhase, _, let releasePending):
            guard !next.suppressNextTriggerUp else { return }
            next.spaceKeyDown = true
            effects.append(.cancelTimer(.lockChordGrace))
            if releasePending {
                effects.append(.cancelTimer(.releaseConfirmation(generation: gen)))
                next.pendingReleaseUptime = nil
            }
            let initialDownAt = next.activeCaptureTriggerUptime ?? triggerDownAt
            lockHoldOrMemoCapture(
                &next,
                effects: &effects,
                gen: gen,
                mode: .dictation,
                triggerHeld: !releasePending,
                triggerDownAt: initialDownAt,
                startPhase: startPhase
            )

        case .memo(let gen, let triggerDownAt, let startPhase, let releasePending):
            guard !next.suppressNextTriggerUp else { return }
            next.spaceKeyDown = true
            effects.append(.cancelTimer(.lockChordGrace))
            if releasePending {
                effects.append(.cancelTimer(.releaseConfirmation(generation: gen)))
                next.pendingReleaseUptime = nil
            }
            lockHoldOrMemoCapture(
                &next,
                effects: &effects,
                gen: gen,
                mode: .memo,
                triggerHeld: !releasePending,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase
            )

        case .lockPending(let gen, let mode, let triggerHeld, let triggerDownAt, let startPhase, _, _):
            guard !next.suppressNextTriggerUp else { return }
            next.spaceKeyDown = true
            effects.append(.cancelTimer(.lockChordGrace))
            if triggerHeld {
                performTerminalStop(
                    &next,
                    effects: &effects,
                    gen: gen,
                    mode: mode,
                    startPhase: startPhase,
                    triggerDownAt: triggerDownAt,
                    stopUptime: now,
                    suppressSubsequentTriggerUp: true
                )
            } else if isTriggerPhysicallyPressed {
                next.lastTriggerSource = "spaceChord: stopPending"
                next.state = .lockedStopPending(
                    generation: gen,
                    mode: mode,
                    startPhase: startPhase,
                    triggerDownAt: now,
                    wasLockPending: true,
                    originalTriggerDownAt: triggerDownAt
                )
            } else {
                next.lastTriggerSource = "spaceChord: stopPending"
                next.state = .lockPending(
                    generation: gen,
                    mode: mode,
                    triggerHeld: false,
                    triggerDownAt: triggerDownAt,
                    startPhase: startPhase,
                    spaceChordArm: .stopAfterTrigger,
                    lockSource: "spaceChord: lock"
                )
            }

        case .locked(let gen, let mode, let triggerHeld, _):
            guard !next.suppressNextTriggerUp else { return }
            next.spaceKeyDown = true
            effects.append(.cancelTimer(.lockChordGrace))
            if triggerHeld {
                performTerminalStop(
                    &next,
                    effects: &effects,
                    gen: gen,
                    mode: mode,
                    startPhase: .startCompleted,
                    triggerDownAt: now,
                    stopUptime: now,
                    suppressSubsequentTriggerUp: true
                )
            } else if isTriggerPhysicallyPressed {
                next.lastTriggerSource = "spaceChord: stopPending"
                next.state = .lockedStopPending(
                    generation: gen,
                    mode: mode,
                    startPhase: .startCompleted,
                    triggerDownAt: now,
                    wasLockPending: false,
                    originalTriggerDownAt: now
                )
            } else {
                next.lastTriggerSource = "spaceChord: stopPending"
                next.state = .locked(
                    generation: gen,
                    mode: mode,
                    triggerHeld: false,
                    spaceChordArm: .stopAfterTrigger
                )
            }

        case .lockedStopPending(let gen, let mode, let startPhase, _, _, let originalTriggerDownAt):
            guard !next.suppressNextTriggerUp else { return }
            next.spaceKeyDown = true
            effects.append(.cancelTimer(.lockChordGrace))
            performTerminalStop(
                &next,
                effects: &effects,
                gen: gen,
                mode: mode,
                startPhase: startPhase,
                triggerDownAt: originalTriggerDownAt,
                stopUptime: now,
                suppressSubsequentTriggerUp: true
            )

        case .ending(let gen, let mode, let isToggleSession, let toggleFinalizing, let pendingToggleRestart, let triggerHeld, let invalidated, let deferredGraceEnd):
            if triggerHeld && !invalidated && !isToggleSession && next.config.mode == .toggle {
                effects.append(.cancelTimer(.toggleTapRescue))
                next.state = .ending(
                    generation: gen,
                    mode: mode,
                    isToggleSession: false,
                    toggleFinalizing: toggleFinalizing,
                    pendingToggleRestart: pendingToggleRestart,
                    triggerHeld: true,
                    tapCandidateInvalidated: true,
                    deferredGraceEnd: deferredGraceEnd
                )
            }

        case .gap, .toggle, .command:
            break
        }
    }

    private static func handleSpaceUp(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect]
    ) {
        next.spaceKeyDown = false

        switch next.state {
        case .idle(let spaceChordArm) where spaceChordArm != .none:
            effects.append(.armTimer(.lockChordGrace))
        case .lockPending(_, _, let triggerHeld, _, _, let spaceChordArm, _) where spaceChordArm != .none && !triggerHeld:
            effects.append(.armTimer(.lockChordGrace))
        case .locked(_, _, let triggerHeld, let spaceChordArm) where spaceChordArm != .none && !triggerHeld:
            effects.append(.armTimer(.lockChordGrace))
        default:
            break
        }
    }

    // MARK: - Command Chord

    private static func handleCommandChordChanged(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        triggerDown: Bool,
        shiftDown: Bool
    ) {
        let transition = next.commandChord.handleCommandChord(
            triggerDown: triggerDown,
            shiftDown: shiftDown,
            configuration: next.config.captureTriggerConfiguration
        )

        if transition.shouldCancelPendingHoldTrigger || transition.action != nil {
            invalidateDoubleTapCandidate(&next, effects: &effects)
        }

        if transition.shouldCancelPendingHoldTrigger {
            cancelPendingTriggerForCommandChord(&next, effects: &effects)
        }

        switch transition.action {
        case .startOrToggleCommand:
            if case .idle(let spaceChordArm) = next.state {
                if spaceChordArm != .none {
                    effects.append(.cancelTimer(.lockChordGrace))
                }
                next.state = .command
            }
            effects.append(.startOrToggleCommand)
        case .endCommand:
            if case .command = next.state {
                next.state = .idle(spaceChordArm: .none)
            }
            effects.append(.endCommand)
        case nil:
            break
        }
    }

    private static func cancelPendingTriggerForCommandChord(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect]
    ) {
        switch next.state {
        case .firstDown(let gen, _, .awaitingCommandGrace, _),
             .secondDown(let gen, _, _, .awaitingCommandGrace, _):
            effects.append(.cancelTimer(.commandGrace(generation: gen)))
            clearCaptureLifecycleFields(&next)
            next.state = .command

        case .hold(let gen, _, .awaitingCommandGrace, _, let releasePending),
             .memo(let gen, _, .awaitingCommandGrace, let releasePending):
            effects.append(.cancelTimer(.commandGrace(generation: gen)))
            if releasePending {
                effects.append(.cancelTimer(.releaseConfirmation(generation: gen)))
            }
            clearCaptureLifecycleFields(&next)
            next.state = .command

        case .lockPending(let gen, _, _, _, .awaitingCommandGrace, let spaceChordArm, _):
            effects.append(.cancelTimer(.commandGrace(generation: gen)))
            if spaceChordArm != .none {
                effects.append(.cancelTimer(.lockChordGrace))
            }
            next.spaceKeyDown = false
            clearCaptureLifecycleFields(&next)
            next.state = .command

        case .lockedStopPending(let gen, _, .awaitingCommandGrace, _, _, _):
            effects.append(.cancelTimer(.commandGrace(generation: gen)))
            next.spaceKeyDown = false
            clearCaptureLifecycleFields(&next)
            next.state = .command

        case .ending(let gen?, _, false, _, _, _, _, _?):
            effects.append(.cancelTimer(.commandGrace(generation: gen)))
            clearCaptureLifecycleFields(&next)
            next.state = .command

        default:
            break
        }
    }

    // MARK: - Escape

    private static func handleEscapeDown(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect]
    ) {
        guard !next.escapeKeyDown else { return }
        cancelAllStateTimers(next, effects: &effects)
        effects.append(.setDoubleTapWindowDeadline(nil))
        resetAllObservedState(&next)
        next.escapeKeyDown = true
        next.lastTriggerSource = "escape: cancel"
        effects.append(.cancelCaptureQueue)
        effects.append(.cancelActiveInteraction)
    }

    // MARK: - Timer Expiration

    private static func handleTimerExpired(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        slot: GestureTimerSlot,
        isTriggerPhysicallyPressed: Bool,
        now: TimeInterval
    ) {
        switch slot.kind {
        case .commandGrace:
            guard let timerGen = slot.generation else { return }
            switch next.state {
            case .firstDown(let gen, let triggerDownAt, .awaitingCommandGrace, let holdStartUptime) where gen == timerGen:
                effects.append(.captureCommand(.start(generation: gen, mode: .dictation, triggerUptime: triggerDownAt)))
                next.state = .firstDown(
                    generation: gen,
                    triggerDownAt: triggerDownAt,
                    startPhase: .startDispatched,
                    holdStartUptime: holdStartUptime
                )

            case .gap(let gen, let firstReleasedAt, let triggerDownAt, .awaitingCommandGrace) where gen == timerGen:
                effects.append(.captureCommand(.start(generation: gen, mode: .dictation, triggerUptime: triggerDownAt)))
                next.state = .gap(
                    generation: gen,
                    firstReleasedAt: firstReleasedAt,
                    triggerDownAt: triggerDownAt,
                    startPhase: .startDispatched
                )

            case .secondDown(let gen, let triggerDownAt, let firstTriggerDownAt, .awaitingCommandGrace, let holdStartUptime) where gen == timerGen:
                effects.append(.captureCommand(.start(generation: gen, mode: .dictation, triggerUptime: firstTriggerDownAt)))
                next.state = .secondDown(
                    generation: gen,
                    triggerDownAt: triggerDownAt,
                    firstTriggerDownAt: firstTriggerDownAt,
                    startPhase: .startDispatched,
                    holdStartUptime: holdStartUptime
                )

            case .hold(let gen, let triggerDownAt, .awaitingCommandGrace, let holdStartUptime, let releasePending) where gen == timerGen:
                let startUptime = next.activeCaptureTriggerUptime ?? triggerDownAt
                effects.append(.captureCommand(.start(generation: gen, mode: .dictation, triggerUptime: startUptime)))
                next.state = .hold(
                    generation: gen,
                    triggerDownAt: triggerDownAt,
                    startPhase: .startDispatched,
                    holdStartUptime: holdStartUptime,
                    releaseConfirmationPending: releasePending
                )

            case .memo(let gen, let triggerDownAt, .awaitingCommandGrace, let releasePending) where gen == timerGen:
                effects.append(.captureCommand(.start(generation: gen, mode: .memo, triggerUptime: triggerDownAt)))
                next.state = .memo(
                    generation: gen,
                    triggerDownAt: triggerDownAt,
                    startPhase: .startDispatched,
                    releaseConfirmationPending: releasePending
                )

            case .lockPending(let gen, let mode, let triggerHeld, let triggerDownAt, .awaitingCommandGrace, let spaceChordArm, let lockSource) where gen == timerGen:
                effects.append(.captureCommand(.start(generation: gen, mode: mode, triggerUptime: triggerDownAt)))
                effects.append(.captureCommand(.lock(generation: gen)))
                next.state = .lockPending(
                    generation: gen,
                    mode: mode,
                    triggerHeld: triggerHeld,
                    triggerDownAt: triggerDownAt,
                    startPhase: .startDispatched,
                    spaceChordArm: spaceChordArm,
                    lockSource: lockSource
                )

            case .lockedStopPending(let gen, let mode, .awaitingCommandGrace, let triggerDownAt, let wasLockPending, let originalTriggerDownAt) where gen == timerGen:
                effects.append(.captureCommand(.start(generation: gen, mode: mode, triggerUptime: originalTriggerDownAt)))
                if wasLockPending {
                    effects.append(.captureCommand(.lock(generation: gen)))
                }
                next.state = .lockedStopPending(
                    generation: gen,
                    mode: mode,
                    startPhase: .startDispatched,
                    triggerDownAt: triggerDownAt,
                    wasLockPending: wasLockPending,
                    originalTriggerDownAt: originalTriggerDownAt
                )

            case .ending(let gen, let mode, let isToggleSession, let toggleFinalizing, let pendingToggleRestart, let triggerHeld, let tapInvalidated, let deferredGraceEnd?) where gen == timerGen:
                effects.append(.captureCommand(.start(generation: timerGen, mode: mode, triggerUptime: deferredGraceEnd.triggerUptime)))
                effects.append(.captureCommand(.end(
                    generation: timerGen,
                    mode: mode,
                    stopUptime: deferredGraceEnd.stopUptime,
                    effectiveEndUptime: deferredGraceEnd.effectiveEndUptime
                )))
                next.state = .ending(
                    generation: gen,
                    mode: mode,
                    isToggleSession: isToggleSession,
                    toggleFinalizing: toggleFinalizing,
                    pendingToggleRestart: pendingToggleRestart,
                    triggerHeld: triggerHeld,
                    tapCandidateInvalidated: tapInvalidated,
                    deferredGraceEnd: nil
                )

            default:
                break
            }

        case .doubleTapGap:
            guard let timerGen = slot.generation,
                  case .gap(let gen, let firstReleasedAt, _, let startPhase) = next.state,
                  gen == timerGen else {
                return
            }
            next.lastTriggerSource = "doubleTap: gapExpired"
            invalidateGapToEnd(
                &next,
                effects: &effects,
                gen: gen,
                firstReleasedAt: firstReleasedAt,
                startPhase: startPhase,
                cancelGapTimer: false
            )

        case .releaseConfirmation:
            guard let timerGen = slot.generation else { return }
            switch next.state {
            case .hold(let gen, let triggerDownAt, let startPhase, let holdStartUptime, true) where gen == timerGen:
                if isTriggerPhysicallyPressed {
                    next.pendingReleaseUptime = nil
                    next.lastTriggerSource = "release: rescued"
                    next.state = .hold(
                        generation: gen,
                        triggerDownAt: triggerDownAt,
                        startPhase: startPhase,
                        holdStartUptime: holdStartUptime,
                        releaseConfirmationPending: false
                    )
                } else {
                    let stopUptime = next.pendingReleaseUptime ?? now
                    next.pendingReleaseUptime = nil
                    next.lastTriggerSource = "release: confirmed"
                    endHoldOrMemoCapture(
                        &next,
                        effects: &effects,
                        gen: gen,
                        mode: .dictation,
                        triggerDownAt: triggerDownAt,
                        startPhase: startPhase,
                        stopUptime: stopUptime
                    )
                }

            case .memo(let gen, let triggerDownAt, let startPhase, true) where gen == timerGen:
                if isTriggerPhysicallyPressed {
                    next.pendingReleaseUptime = nil
                    next.lastTriggerSource = "release: rescued"
                    next.state = .memo(
                        generation: gen,
                        triggerDownAt: triggerDownAt,
                        startPhase: startPhase,
                        releaseConfirmationPending: false
                    )
                } else {
                    let stopUptime = next.pendingReleaseUptime ?? now
                    next.pendingReleaseUptime = nil
                    next.lastTriggerSource = "release: confirmed"
                    endHoldOrMemoCapture(
                        &next,
                        effects: &effects,
                        gen: gen,
                        mode: .memo,
                        triggerDownAt: triggerDownAt,
                        startPhase: startPhase,
                        stopUptime: stopUptime
                    )
                }

            default:
                break
            }

        case .lockChordGrace:
            guard !next.spaceKeyDown, !next.isTriggerHeld else { return }
            switch next.state {
            case .idle(let arm) where arm != .none:
                next.state = .idle(spaceChordArm: .none)
            case .lockPending(let gen, let mode, false, let triggerDownAt, let startPhase, let arm, let lockSource) where arm != .none:
                next.state = .lockPending(
                    generation: gen,
                    mode: mode,
                    triggerHeld: false,
                    triggerDownAt: triggerDownAt,
                    startPhase: startPhase,
                    spaceChordArm: .none,
                    lockSource: lockSource
                )
            case .locked(let gen, let mode, false, let arm) where arm != .none:
                next.state = .locked(
                    generation: gen,
                    mode: mode,
                    triggerHeld: false,
                    spaceChordArm: .none
                )
            default:
                break
            }

        case .toggleTapRescue:
            guard !isTriggerPhysicallyPressed else { return }
            switch next.state {
            case .toggle(let phase):
                effects.append(.clearObservedTrigger(alsoClearSpace: false))
                next.lastTriggerSource = "toggleRescue: up"
                completeToggleTriggerUp(&next, effects: &effects, phase: phase, cancelRescueTimer: false, now: now)
            case .ending(_, _, _, _, _, true, _, _):
                effects.append(.clearObservedTrigger(alsoClearSpace: false))
                next.lastTriggerSource = "toggleRescue: up"
                handleTriggerUp(&next, effects: &effects, isPhysicallyPressed: false, cancelRescueTimer: false, now: now)
            default:
                break
            }
        }
    }

    // MARK: - Capture Start Completed & Sync Recording State

    private static func handleCaptureStartCompleted(
        _ next: inout GestureMachineState,
        generation: UInt64
    ) {
        switch next.state {
        case .firstDown(let gen, let triggerDownAt, .startDispatched, let holdStartUptime) where gen == generation:
            next.state = .firstDown(
                generation: gen,
                triggerDownAt: triggerDownAt,
                startPhase: .startCompleted,
                holdStartUptime: holdStartUptime
            )
        case .gap(let gen, let firstReleasedAt, let triggerDownAt, .startDispatched) where gen == generation:
            next.state = .gap(
                generation: gen,
                firstReleasedAt: firstReleasedAt,
                triggerDownAt: triggerDownAt,
                startPhase: .startCompleted
            )
        case .secondDown(let gen, let triggerDownAt, let firstTriggerDownAt, .startDispatched, let holdStartUptime) where gen == generation:
            next.state = .secondDown(
                generation: gen,
                triggerDownAt: triggerDownAt,
                firstTriggerDownAt: firstTriggerDownAt,
                startPhase: .startCompleted,
                holdStartUptime: holdStartUptime
            )
        case .hold(let gen, let triggerDownAt, .startDispatched, let holdStartUptime, let releasePending) where gen == generation:
            next.state = .hold(
                generation: gen,
                triggerDownAt: triggerDownAt,
                startPhase: .startCompleted,
                holdStartUptime: holdStartUptime,
                releaseConfirmationPending: releasePending
            )
        case .memo(let gen, let triggerDownAt, .startDispatched, let releasePending) where gen == generation:
            next.state = .memo(
                generation: gen,
                triggerDownAt: triggerDownAt,
                startPhase: .startCompleted,
                releaseConfirmationPending: releasePending
            )
        case .lockPending(let gen, let mode, let triggerHeld, _, .startDispatched, let spaceChordArm, _) where gen == generation:
            next.state = .locked(
                generation: gen,
                mode: mode,
                triggerHeld: triggerHeld,
                spaceChordArm: spaceChordArm
            )
        case .lockedStopPending(let gen, let mode, .startDispatched, let triggerDownAt, _, let originalTriggerDownAt) where gen == generation:
            next.state = .lockedStopPending(
                generation: gen,
                mode: mode,
                startPhase: .startCompleted,
                triggerDownAt: triggerDownAt,
                wasLockPending: false,
                originalTriggerDownAt: originalTriggerDownAt
            )
        default:
            break
        }
    }

    private static func handleSyncRecordingState(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        isActive: Bool,
        isLocked: Bool,
        isFinishing: Bool,
        startRejected: Bool,
        isTriggerPhysicallyPressed: Bool,
        executingGeneration: UInt64?,
        isExecutingStart: Bool,
        hasRetiredWorkInQueue: Bool?,
        isStartQueued: Bool,
        escapedStartMode: DictationMode?,
        now: TimeInterval
    ) {
        // When CaptureCommandQueue knows which generation emitted this sync,
        // isolate retired generations directly before touching the current one.
        if let execGen = executingGeneration {
            if execGen != next.activeGeneration {
                let isEscapedActiveStartWhileIdle: Bool
                if case .idle = next.state, isActive, !startRejected, escapedStartMode != nil {
                    isEscapedActiveStartWhileIdle = true
                } else {
                    isEscapedActiveStartWhileIdle = false
                }
                if !isEscapedActiveStartWhileIdle {
                    if startRejected || (!isActive && isExecutingStart) {
                        effects.append(.markCaptureRejected(generation: execGen))
                    }
                    if escapedStartMode == nil && !isActive && !isFinishing && next.retiredHoldSyncCount > 0 {
                        next.retiredHoldSyncCount -= 1
                    }
                    if next.activeGeneration == nil && !next.isToggleDictationSessionInProgress {
                        next.externalRecordingActive = isActive
                    }
                    return
                }
            } else {
                next.retiredHoldSyncCount = 0
            }
        }

        // Fallback retired-hold isolation when no executingGeneration is supplied.
        let retiredPending = hasRetiredWorkInQueue ?? (next.retiredHoldSyncCount > 0)
        if executingGeneration == nil && !isActive && retiredPending {
            switch next.state {
            case .firstDown(_, _, let startPhase, _),
                 .gap(_, _, _, let startPhase),
                 .secondDown(_, _, _, let startPhase, _),
                 .hold(_, _, let startPhase, _, _),
                 .memo(_, _, let startPhase, _),
                 .lockPending(_, _, _, _, let startPhase, _, _),
                 .lockedStopPending(_, _, let startPhase, _, _, _):
                if startPhase != .startCompleted {
                    if !isFinishing && next.retiredHoldSyncCount > 0 {
                        next.retiredHoldSyncCount -= 1
                    }
                    return
                }
            case .toggle, .locked:
                if !isFinishing && next.retiredHoldSyncCount > 0 {
                    next.retiredHoldSyncCount -= 1
                }
                return
            default:
                break
            }
        }

        if startRejected {
            handleRejectedStartSync(
                &next,
                effects: &effects,
                isActive: isActive,
                isLocked: isLocked,
                isTriggerPhysicallyPressed: isTriggerPhysicallyPressed,
                retiredPending: retiredPending,
                now: now
            )
            return
        }

        if isActive {
            handleActiveSync(
                &next,
                effects: &effects,
                isLocked: isLocked,
                executingGeneration: executingGeneration,
                retiredPending: retiredPending,
                isStartQueued: isStartQueued,
                escapedStartMode: escapedStartMode,
                now: now
            )
        } else {
            handleInactiveSync(
                &next,
                effects: &effects,
                isFinishing: isFinishing,
                isTriggerPhysicallyPressed: isTriggerPhysicallyPressed,
                isExecutingStart: isExecutingStart,
                retiredPending: retiredPending,
                isStartQueued: isStartQueued,
                now: now
            )
        }

        if !next.isRecordingLocked {
            next.doubleTapLockedAtUptime = nil
        }
    }

    private static func handleRejectedStartSync(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        isActive: Bool,
        isLocked: Bool,
        isTriggerPhysicallyPressed: Bool,
        retiredPending: Bool,
        now: TimeInterval
    ) {
        let wasToggleEnding: Bool
        if case .ending(_, _, true, _, _, _, _, _) = next.state {
            wasToggleEnding = true
        } else {
            wasToggleEnding = false
        }

        next.externalRecordingActive = isActive
        switch next.state {
        case .idle, .command:
            break

        case .firstDown(let gen, _, let startPhase, _),
             .secondDown(let gen, _, _, let startPhase, _):
            if startPhase == .awaitingCommandGrace {
                effects.append(.cancelTimer(.commandGrace(generation: gen)))
            } else {
                effects.append(.markCaptureRejected(generation: gen))
            }
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)

        case .gap(let gen, _, _, let startPhase):
            effects.append(.cancelTimer(.doubleTapGap(generation: gen)))
            effects.append(.setDoubleTapWindowDeadline(nil))
            if startPhase == .awaitingCommandGrace {
                effects.append(.cancelTimer(.commandGrace(generation: gen)))
            } else {
                effects.append(.markCaptureRejected(generation: gen))
            }
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)

        case .hold(let gen, _, let startPhase, _, let releasePending),
             .memo(let gen, _, let startPhase, let releasePending):
            if startPhase == .awaitingCommandGrace {
                effects.append(.cancelTimer(.commandGrace(generation: gen)))
            } else {
                effects.append(.markCaptureRejected(generation: gen))
            }
            if releasePending {
                effects.append(.cancelTimer(.releaseConfirmation(generation: gen)))
                if !isTriggerPhysicallyPressed {
                    next.spaceKeyDown = false
                    effects.append(.clearObservedTrigger(alsoClearSpace: true))
                }
            }
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)

        case .lockPending(let gen, _, _, _, let startPhase, let spaceChordArm, _):
            if startPhase == .awaitingCommandGrace {
                effects.append(.cancelTimer(.commandGrace(generation: gen)))
            } else {
                effects.append(.markCaptureRejected(generation: gen))
            }
            if spaceChordArm != .none {
                effects.append(.cancelTimer(.lockChordGrace))
            }
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)

        case .locked(let gen, _, _, let spaceChordArm):
            if spaceChordArm != .none {
                effects.append(.cancelTimer(.lockChordGrace))
            }
            effects.append(.markCaptureRejected(generation: gen))
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)

        case .lockedStopPending(let gen, _, let startPhase, _, _, _):
            if startPhase == .awaitingCommandGrace {
                effects.append(.cancelTimer(.commandGrace(generation: gen)))
            } else {
                effects.append(.markCaptureRejected(generation: gen))
            }
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)

        case .toggle(.tapCandidate):
            effects.append(.cancelTimer(.toggleTapRescue))
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)

        case .toggle(.active(let gen, let tapHeld, _)):
            if tapHeld {
                effects.append(.cancelTimer(.toggleTapRescue))
            }
            effects.append(.markCaptureRejected(generation: gen))
            next.toggleStartActionAt = nil
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)

        case .ending(let gen, _, let isToggleSession, _, let pendingToggleRestart, let triggerHeld, let tapInvalidated, let deferredGraceEnd):
            if !isToggleSession && !isActive && deferredGraceEnd == nil && next.config.mode == .toggle && (pendingToggleRestart || (triggerHeld && !tapInvalidated)) {
                if let gen {
                    effects.append(.markCaptureRejected(generation: gen))
                }
                handleInactiveSync(
                    &next,
                    effects: &effects,
                    isFinishing: false,
                    isTriggerPhysicallyPressed: isTriggerPhysicallyPressed,
                    isExecutingStart: false,
                    retiredPending: retiredPending,
                    isStartQueued: false,
                    now: now
                )
                return
            }
            if let gen {
                if deferredGraceEnd != nil {
                    effects.append(.cancelTimer(.commandGrace(generation: gen)))
                } else {
                    effects.append(.markCaptureRejected(generation: gen))
                }
            }
            if triggerHeld {
                effects.append(.cancelTimer(.toggleTapRescue))
            }
            if isToggleSession {
                next.toggleStartActionAt = nil
            }
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)
        }

        next.interruptedLockedMode = nil
        if isActive && !retiredPending && !wasToggleEnding, case .idle = next.state {
            if isLocked {
                next.doubleTapLockedAtUptime = nil
                let preservedGen = allocateGeneration(&next)
                next.externalRecordingActive = false
                next.state = .locked(
                    generation: preservedGen,
                    mode: .dictation,
                    triggerHeld: false,
                    spaceChordArm: .none
                )
            } else if next.config.mode == .toggle {
                let preservedGen = allocateGeneration(&next)
                next.externalRecordingActive = false
                next.state = .toggle(.active(generation: preservedGen, tapCandidateHeld: false, tapInvalidated: false))
            }
        }
    }

    private static func handleActiveSync(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        isLocked: Bool,
        executingGeneration: UInt64?,
        retiredPending: Bool,
        isStartQueued: Bool,
        escapedStartMode: DictationMode?,
        now: TimeInterval
    ) {
        if executingGeneration == nil && retiredPending && escapedStartMode == nil {
            switch next.state {
            case .idle:
                next.externalRecordingActive = true
                return
            case .firstDown, .gap, .secondDown, .hold, .memo, .lockPending, .lockedStopPending, .toggle(.tapCandidate):
                return
            default:
                break
            }
        }

        if isStartQueued && !isLocked {
            return
        }

        switch next.state {
        case .idle(let spaceChordArm):
            if let escapedStartMode {
                if spaceChordArm != .none {
                    effects.append(.cancelTimer(.lockChordGrace))
                }
                next.interruptedLockedMode = nil
                let cleanupGen = allocateGeneration(&next)
                next.externalRecordingActive = false
                effects.append(.captureCommand(.end(
                    generation: cleanupGen,
                    mode: escapedStartMode,
                    stopUptime: now,
                    effectiveEndUptime: nil
                )))
                next.state = .ending(
                    generation: cleanupGen,
                    mode: escapedStartMode,
                    isToggleSession: false,
                    toggleFinalizing: false,
                    pendingToggleRestart: false,
                    triggerHeld: false,
                    tapCandidateInvalidated: false,
                    deferredGraceEnd: nil
                )
                return
            }
            let restoredMode = next.interruptedLockedMode ?? .dictation
            next.interruptedLockedMode = nil
            if isLocked {
                next.doubleTapLockedAtUptime = nil
                if spaceChordArm == .lockAfterTrigger {
                    effects.append(.cancelTimer(.lockChordGrace))
                }
                let gen = allocateGeneration(&next)
                next.externalRecordingActive = false
                next.state = .locked(
                    generation: gen,
                    mode: restoredMode,
                    triggerHeld: false,
                    spaceChordArm: spaceChordArm == .stopAfterTrigger ? .stopAfterTrigger : .none
                )
            } else if next.config.mode == .toggle {
                if spaceChordArm != .none {
                    effects.append(.cancelTimer(.lockChordGrace))
                }
                let gen = allocateGeneration(&next)
                next.externalRecordingActive = false
                next.state = .toggle(.active(generation: gen, tapCandidateHeld: false, tapInvalidated: false))
            } else {
                next.externalRecordingActive = true
            }

        case .command:
            next.externalRecordingActive = true

        case .firstDown(let gen, let triggerDownAt, let startPhase, let holdStartUptime) where startPhase != .awaitingCommandGrace:
            next.externalRecordingActive = false
            next.interruptedLockedMode = nil
            if isLocked {
                next.doubleTapLockedAtUptime = nil
                if isStartQueued {
                    next.state = .lockPending(
                        generation: gen,
                        mode: .dictation,
                        triggerHeld: true,
                        triggerDownAt: triggerDownAt,
                        startPhase: .startDispatched,
                        spaceChordArm: .none,
                        lockSource: "spaceChord: lock"
                    )
                } else {
                    next.state = .locked(generation: gen, mode: .dictation, triggerHeld: true, spaceChordArm: .none)
                }
            } else if startPhase == .startDispatched {
                next.state = .firstDown(generation: gen, triggerDownAt: triggerDownAt, startPhase: .startCompleted, holdStartUptime: holdStartUptime)
            }

        case .gap(let gen, let firstReleasedAt, let triggerDownAt, let startPhase) where startPhase != .awaitingCommandGrace:
            next.externalRecordingActive = false
            next.interruptedLockedMode = nil
            if isLocked {
                next.doubleTapLockedAtUptime = nil
                effects.append(.cancelTimer(.doubleTapGap(generation: gen)))
                effects.append(.setDoubleTapWindowDeadline(nil))
                if isStartQueued {
                    next.state = .lockPending(
                        generation: gen,
                        mode: .dictation,
                        triggerHeld: false,
                        triggerDownAt: triggerDownAt,
                        startPhase: .startDispatched,
                        spaceChordArm: .none,
                        lockSource: "spaceChord: lock"
                    )
                } else {
                    next.state = .locked(generation: gen, mode: .dictation, triggerHeld: false, spaceChordArm: .none)
                }
            } else if startPhase == .startDispatched {
                next.state = .gap(generation: gen, firstReleasedAt: firstReleasedAt, triggerDownAt: triggerDownAt, startPhase: .startCompleted)
            }

        case .secondDown(let gen, let triggerDownAt, let firstTriggerDownAt, let startPhase, let holdStartUptime) where startPhase != .awaitingCommandGrace:
            next.externalRecordingActive = false
            next.interruptedLockedMode = nil
            if isLocked {
                next.doubleTapLockedAtUptime = nil
                if isStartQueued {
                    next.state = .lockPending(
                        generation: gen,
                        mode: .dictation,
                        triggerHeld: true,
                        triggerDownAt: firstTriggerDownAt,
                        startPhase: .startDispatched,
                        spaceChordArm: .none,
                        lockSource: "spaceChord: lock"
                    )
                } else {
                    next.state = .locked(generation: gen, mode: .dictation, triggerHeld: true, spaceChordArm: .none)
                }
            } else if startPhase == .startDispatched {
                next.state = .secondDown(
                    generation: gen,
                    triggerDownAt: triggerDownAt,
                    firstTriggerDownAt: firstTriggerDownAt,
                    startPhase: .startCompleted,
                    holdStartUptime: holdStartUptime
                )
            }

        case .hold(let gen, let triggerDownAt, let startPhase, let holdStartUptime, let releasePending) where startPhase != .awaitingCommandGrace:
            next.externalRecordingActive = false
            next.interruptedLockedMode = nil
            if isLocked {
                next.doubleTapLockedAtUptime = nil
                if releasePending {
                    effects.append(.cancelTimer(.releaseConfirmation(generation: gen)))
                    next.pendingReleaseUptime = nil
                }
                if isStartQueued {
                    next.state = .lockPending(
                        generation: gen,
                        mode: .dictation,
                        triggerHeld: !releasePending,
                        triggerDownAt: triggerDownAt,
                        startPhase: .startDispatched,
                        spaceChordArm: .none,
                        lockSource: "spaceChord: lock"
                    )
                } else {
                    next.state = .locked(generation: gen, mode: .dictation, triggerHeld: !releasePending, spaceChordArm: .none)
                }
            } else if startPhase == .startDispatched {
                next.state = .hold(
                    generation: gen,
                    triggerDownAt: triggerDownAt,
                    startPhase: .startCompleted,
                    holdStartUptime: holdStartUptime,
                    releaseConfirmationPending: releasePending
                )
            }

        case .memo(let gen, let triggerDownAt, let startPhase, let releasePending) where startPhase != .awaitingCommandGrace:
            next.externalRecordingActive = false
            next.interruptedLockedMode = nil
            if isLocked {
                next.doubleTapLockedAtUptime = nil
                if releasePending {
                    effects.append(.cancelTimer(.releaseConfirmation(generation: gen)))
                    next.pendingReleaseUptime = nil
                }
                if isStartQueued {
                    next.state = .lockPending(
                        generation: gen,
                        mode: .memo,
                        triggerHeld: !releasePending,
                        triggerDownAt: triggerDownAt,
                        startPhase: .startDispatched,
                        spaceChordArm: .none,
                        lockSource: "spaceChord: lock"
                    )
                } else {
                    next.state = .locked(generation: gen, mode: .memo, triggerHeld: !releasePending, spaceChordArm: .none)
                }
            } else if startPhase == .startDispatched {
                next.state = .memo(
                    generation: gen,
                    triggerDownAt: triggerDownAt,
                    startPhase: .startCompleted,
                    releaseConfirmationPending: releasePending
                )
            }

        case .lockPending(let gen, let mode, let triggerHeld, _, .startDispatched, let spaceChordArm, _) where !isStartQueued:
            next.externalRecordingActive = false
            next.interruptedLockedMode = nil
            next.state = .locked(
                generation: gen,
                mode: mode,
                triggerHeld: triggerHeld,
                spaceChordArm: spaceChordArm
            )

        case .lockedStopPending(let gen, let mode, .startDispatched, let triggerDownAt, _, let originalTriggerDownAt) where !isStartQueued:
            next.externalRecordingActive = false
            next.interruptedLockedMode = nil
            next.state = .lockedStopPending(
                generation: gen,
                mode: mode,
                startPhase: .startCompleted,
                triggerDownAt: triggerDownAt,
                wasLockPending: false,
                originalTriggerDownAt: originalTriggerDownAt
            )

        case .toggle(.tapCandidate(let invalidated, _)):
            next.interruptedLockedMode = nil
            if isLocked {
                next.doubleTapLockedAtUptime = nil
                effects.append(.cancelTimer(.toggleTapRescue))
                let gen = allocateGeneration(&next)
                next.externalRecordingActive = false
                next.state = .locked(
                    generation: gen,
                    mode: .dictation,
                    triggerHeld: true,
                    spaceChordArm: .none
                )
            } else if next.config.mode == .toggle {
                let gen = allocateGeneration(&next)
                next.externalRecordingActive = false
                next.state = .toggle(.active(generation: gen, tapCandidateHeld: true, tapInvalidated: invalidated))
            }

        case .ending(let gen, let mode, true, true, let pendingToggleRestart, let triggerHeld, let tapInvalidated, let deferredGraceEnd):
            next.externalRecordingActive = false
            next.interruptedLockedMode = nil
            next.state = .ending(
                generation: gen,
                mode: mode,
                isToggleSession: true,
                toggleFinalizing: false,
                pendingToggleRestart: pendingToggleRestart,
                triggerHeld: triggerHeld,
                tapCandidateInvalidated: tapInvalidated,
                deferredGraceEnd: deferredGraceEnd
            )

        case .firstDown, .gap, .secondDown, .hold, .memo, .lockPending, .locked, .lockedStopPending, .toggle, .ending:
            break
        }
    }

    private static func handleInactiveSync(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        isFinishing: Bool,
        isTriggerPhysicallyPressed: Bool,
        isExecutingStart: Bool,
        retiredPending: Bool,
        isStartQueued: Bool,
        now: TimeInterval
    ) {
        next.externalRecordingActive = false

        if isStartQueued {
            return
        }

        switch next.state {
        case .idle(let spaceChordArm):
            if isFinishing && !retiredPending && next.config.mode == .toggle {
                if spaceChordArm != .none {
                    effects.append(.cancelTimer(.lockChordGrace))
                }
                next.interruptedLockedMode = nil
                next.state = .ending(
                    generation: nil,
                    mode: .dictation,
                    isToggleSession: true,
                    toggleFinalizing: true,
                    pendingToggleRestart: false,
                    triggerHeld: false,
                    tapCandidateInvalidated: false,
                    deferredGraceEnd: nil
                )
            }

        case .command:
            break

        case .firstDown(_, _, .awaitingCommandGrace, _),
             .gap(_, _, _, .awaitingCommandGrace),
             .secondDown(_, _, _, .awaitingCommandGrace, _),
             .hold(_, _, .awaitingCommandGrace, _, _),
             .memo(_, _, .awaitingCommandGrace, _),
             .lockPending(_, _, _, _, .awaitingCommandGrace, _, _),
             .lockedStopPending(_, _, .awaitingCommandGrace, _, _, _):
            // Pre-start command grace has not fired `.start` yet; ignore inactive sync.
            break

        case .firstDown(let gen, _, let startPhase, _),
             .secondDown(let gen, _, _, let startPhase, _):
            if startPhase == .startDispatched {
                effects.append(.markCaptureRejected(generation: gen))
            }
            next.interruptedLockedMode = nil
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)

        case .gap(let gen, _, _, let startPhase):
            effects.append(.cancelTimer(.doubleTapGap(generation: gen)))
            effects.append(.setDoubleTapWindowDeadline(nil))
            if startPhase == .startDispatched {
                effects.append(.markCaptureRejected(generation: gen))
            }
            next.interruptedLockedMode = nil
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)

        case .hold(let gen, _, let startPhase, _, let releasePending),
             .memo(let gen, _, let startPhase, let releasePending):
            if startPhase == .startDispatched {
                effects.append(.markCaptureRejected(generation: gen))
            }
            if releasePending {
                effects.append(.cancelTimer(.releaseConfirmation(generation: gen)))
                if !isTriggerPhysicallyPressed {
                    next.spaceKeyDown = false
                    effects.append(.clearObservedTrigger(alsoClearSpace: true))
                }
            }
            next.interruptedLockedMode = nil
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)

        case .lockPending(let gen, let mode, _, _, let startPhase, let spaceChordArm, _):
            if startPhase == .startDispatched {
                effects.append(.markCaptureRejected(generation: gen))
            }
            if spaceChordArm != .none {
                effects.append(.cancelTimer(.lockChordGrace))
            }
            next.interruptedLockedMode = mode
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)

        case .locked(_, let mode, _, let spaceChordArm):
            if spaceChordArm != .none {
                effects.append(.cancelTimer(.lockChordGrace))
            }
            next.interruptedLockedMode = mode
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)

        case .lockedStopPending(let gen, let mode, let startPhase, _, _, _):
            if startPhase == .startDispatched {
                effects.append(.markCaptureRejected(generation: gen))
            }
            next.interruptedLockedMode = mode
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)

        case .toggle(.tapCandidate):
            effects.append(.cancelTimer(.toggleTapRescue))
            next.interruptedLockedMode = nil
            clearCaptureLifecycleFields(&next)
            if isFinishing && !retiredPending && next.config.mode == .toggle {
                next.state = .ending(
                    generation: nil,
                    mode: .dictation,
                    isToggleSession: true,
                    toggleFinalizing: true,
                    pendingToggleRestart: false,
                    triggerHeld: false,
                    tapCandidateInvalidated: false,
                    deferredGraceEnd: nil
                )
            } else {
                next.state = .idle(spaceChordArm: .none)
            }

        case .toggle(.active(let gen, let tapHeld, let tapInvalidated)):
            if isFinishing {
                next.state = .ending(
                    generation: gen,
                    mode: .dictation,
                    isToggleSession: true,
                    toggleFinalizing: true,
                    pendingToggleRestart: false,
                    triggerHeld: tapHeld,
                    tapCandidateInvalidated: tapInvalidated,
                    deferredGraceEnd: nil
                )
            } else {
                if tapHeld {
                    effects.append(.cancelTimer(.toggleTapRescue))
                }
                if isExecutingStart {
                    effects.append(.markCaptureRejected(generation: gen))
                }
                next.interruptedLockedMode = nil
                next.toggleStartActionAt = nil
                clearCaptureLifecycleFields(&next)
                next.state = .idle(spaceChordArm: .none)
            }

        case .ending(let gen, let mode, let isToggleSession, let toggleFinalizing, let pendingToggleRestart, let triggerHeld, let tapInvalidated, let deferredGraceEnd):
            if deferredGraceEnd != nil {
                // Unfired command grace hasn't dispatched start yet; ignore external inactive sync.
                return
            }

            if isFinishing {
                if isToggleSession {
                    if triggerHeld {
                        effects.append(.cancelTimer(.toggleTapRescue))
                    }
                    next.state = .ending(
                        generation: gen,
                        mode: mode,
                        isToggleSession: true,
                        toggleFinalizing: true,
                        pendingToggleRestart: false,
                        triggerHeld: false,
                        tapCandidateInvalidated: false,
                        deferredGraceEnd: nil
                    )
                }
                // If `!isToggleSession`, a retired hold end is finalizing; preserve any
                // in-progress toggle tap (`triggerHeld`) or `pendingToggleRestart`.
                return
            }

            if isExecutingStart, let gen {
                effects.append(.markCaptureRejected(generation: gen))
            }

            // Capture finished ending (`isFinishing == false`).
            if pendingToggleRestart && next.config.mode == .toggle && !(isToggleSession && toggleFinalizing) {
                let downAt = next.pendingToggleTapDownAt ?? now
                next.pendingToggleTapDownAt = nil
                next.retiredHoldSyncCount = 0
                next.interruptedLockedMode = nil
                next.toggleStartActionAt = now
                let newGen = allocateGeneration(&next)
                effects.append(.captureCommand(.start(generation: newGen, mode: .dictation, triggerUptime: downAt)))
                next.state = .toggle(.active(generation: newGen, tapCandidateHeld: false, tapInvalidated: false))
                return
            }

            if !isToggleSession && next.config.mode == .toggle && triggerHeld && !tapInvalidated {
                let downAt = next.pendingToggleTapDownAt ?? now
                next.pendingToggleTapDownAt = nil
                next.retiredHoldSyncCount = 0
                next.interruptedLockedMode = nil
                next.state = .toggle(.tapCandidate(invalidated: false, triggerDownAt: downAt))
                return
            }

            if triggerHeld {
                effects.append(.cancelTimer(.toggleTapRescue))
            }
            if isToggleSession {
                next.toggleStartActionAt = nil
            }
            next.retiredHoldSyncCount = 0
            next.interruptedLockedMode = nil
            clearCaptureLifecycleFields(&next)
            next.state = .idle(spaceChordArm: .none)
        }
    }

    // MARK: - Reconfigure & Settings

    private static func handleReconfigure(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        newConfig rawConfig: GestureConfiguration,
        now: TimeInterval
    ) {
        let normalizedTriggers = HotkeyTrigger.normalizedList(rawConfig.triggers)
        let newConfig = GestureConfiguration(
            triggers: normalizedTriggers,
            mode: rawConfig.mode.normalized,
            observesCommandTrigger: rawConfig.observesCommandTrigger,
            holdToTalkLockEnabled: rawConfig.holdToTalkLockEnabled,
            doubleTapLockEnabled: rawConfig.doubleTapLockEnabled,
            hasCommandShortcut: rawConfig.hasCommandShortcut
        )

        if next.config.triggers == newConfig.triggers,
           next.config.mode == newConfig.mode,
           next.config.observesFnTrigger == newConfig.observesFnTrigger,
           next.config.observesCommandTrigger == newConfig.observesCommandTrigger,
           next.config.holdToTalkLockEnabled == newConfig.holdToTalkLockEnabled,
           next.config.hasCommandShortcut == newConfig.hasCommandShortcut,
           next.config.isControlConfiguredAsTrigger == newConfig.isControlConfiguredAsTrigger {
            if next.config.doubleTapLockEnabled != newConfig.doubleTapLockEnabled {
                handleSetDoubleTapLockEnabled(&next, effects: &effects, enabled: newConfig.doubleTapLockEnabled)
            }
            return
        }

        next.config = newConfig

        switch next.state {
        case .lockPending(let gen, let mode, _, let triggerDownAt, let startPhase, let spaceChordArm, let lockSource):
            if spaceChordArm != .none {
                effects.append(.cancelTimer(.lockChordGrace))
            }
            resetTransientInputState(&next)
            next.state = .lockPending(
                generation: gen,
                mode: mode,
                triggerHeld: false,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                spaceChordArm: .none,
                lockSource: lockSource
            )

        case .locked(let gen, let mode, _, let spaceChordArm):
            if spaceChordArm != .none {
                effects.append(.cancelTimer(.lockChordGrace))
            }
            resetTransientInputState(&next)
            next.state = .locked(
                generation: gen,
                mode: mode,
                triggerHeld: false,
                spaceChordArm: .none
            )

        case .lockedStopPending(let gen, let mode, let startPhase, _, let wasLockPending, let originalTriggerDownAt):
            resetTransientInputState(&next)
            if wasLockPending {
                next.state = .lockPending(
                    generation: gen,
                    mode: mode,
                    triggerHeld: false,
                    triggerDownAt: originalTriggerDownAt,
                    startPhase: startPhase,
                    spaceChordArm: .none,
                    lockSource: "spaceChord: lock"
                )
            } else {
                next.state = .locked(
                    generation: gen,
                    mode: mode,
                    triggerHeld: false,
                    spaceChordArm: .none
                )
            }

        case .toggle(.active(let gen, let tapHeld, _)):
            if tapHeld {
                effects.append(.cancelTimer(.toggleTapRescue))
            }
            resetTransientInputState(&next)
            next.state = .toggle(.active(generation: gen, tapCandidateHeld: false, tapInvalidated: false))

        case .ending(let gen, let mode, true, let toggleFinalizing, let pendingToggleRestart, let triggerHeld, _, let deferredGraceEnd):
            if triggerHeld {
                effects.append(.cancelTimer(.toggleTapRescue))
            }
            resetTransientInputState(&next)
            next.state = .ending(
                generation: gen,
                mode: mode,
                isToggleSession: true,
                toggleFinalizing: toggleFinalizing,
                pendingToggleRestart: pendingToggleRestart,
                triggerHeld: false,
                tapCandidateInvalidated: false,
                deferredGraceEnd: deferredGraceEnd
            )

        case .idle(let spaceChordArm):
            if spaceChordArm != .none {
                effects.append(.cancelTimer(.lockChordGrace))
            }
            let priorRetired = next.retiredHoldSyncCount
            resetAllObservedState(&next)
            next.retiredHoldSyncCount = priorRetired

        case .command:
            let priorRetired = next.retiredHoldSyncCount
            resetAllObservedState(&next)
            next.retiredHoldSyncCount = priorRetired

        case .toggle(.tapCandidate):
            effects.append(.cancelTimer(.toggleTapRescue))
            let priorRetired = next.retiredHoldSyncCount
            resetAllObservedState(&next)
            next.retiredHoldSyncCount = priorRetired

        case .firstDown(let gen, _, let startPhase, _),
             .secondDown(let gen, _, _, let startPhase, _):
            retireUnlockedCaptureOnReconfigure(&next, effects: &effects, gen: gen, mode: .dictation, stopUptime: now, effectiveEndUptime: nil, startPhase: startPhase, releasePending: false)

        case .gap(let gen, let firstReleasedAt, _, let startPhase):
            effects.append(.cancelTimer(.doubleTapGap(generation: gen)))
            effects.append(.setDoubleTapWindowDeadline(nil))
            retireUnlockedCaptureOnReconfigure(&next, effects: &effects, gen: gen, mode: .dictation, stopUptime: firstReleasedAt, effectiveEndUptime: firstReleasedAt, startPhase: startPhase, releasePending: false)

        case .hold(let gen, _, let startPhase, _, let releasePending):
            retireUnlockedCaptureOnReconfigure(&next, effects: &effects, gen: gen, mode: .dictation, stopUptime: now, effectiveEndUptime: nil, startPhase: startPhase, releasePending: releasePending)

        case .memo(let gen, _, let startPhase, let releasePending):
            retireUnlockedCaptureOnReconfigure(&next, effects: &effects, gen: gen, mode: .memo, stopUptime: now, effectiveEndUptime: nil, startPhase: startPhase, releasePending: releasePending)

        case .ending(let gen, let mode, false, _, _, let triggerHeld, _, let deferredGraceEnd):
            if triggerHeld {
                effects.append(.cancelTimer(.toggleTapRescue))
            }
            if let gen, deferredGraceEnd != nil {
                effects.append(.cancelTimer(.commandGrace(generation: gen)))
                let priorRetired = next.retiredHoldSyncCount
                resetAllObservedState(&next)
                next.retiredHoldSyncCount = priorRetired
            } else {
                resetTransientInputState(&next)
                next.pendingToggleTapDownAt = nil
                next.toggleStartActionAt = nil
                next.lastToggleTapActionAt = nil
                next.lastToggleStopActionAt = nil
                next.state = .ending(
                    generation: gen,
                    mode: mode,
                    isToggleSession: false,
                    toggleFinalizing: false,
                    pendingToggleRestart: false,
                    triggerHeld: false,
                    tapCandidateInvalidated: false,
                    deferredGraceEnd: nil
                )
            }
        }
    }

    private static func retireUnlockedCaptureOnReconfigure(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        gen: UInt64,
        mode: DictationMode,
        stopUptime: TimeInterval,
        effectiveEndUptime: TimeInterval?,
        startPhase: StartDispatchPhase,
        releasePending: Bool
    ) {
        if releasePending {
            effects.append(.cancelTimer(.releaseConfirmation(generation: gen)))
        }
        let priorRetired = next.retiredHoldSyncCount
        resetAllObservedState(&next)

        if startPhase == .awaitingCommandGrace {
            effects.append(.cancelTimer(.commandGrace(generation: gen)))
            next.retiredHoldSyncCount = priorRetired
            next.state = .idle(spaceChordArm: .none)
            return
        }

        next.retiredHoldSyncCount = priorRetired
        effects.append(.captureCommand(.end(
            generation: gen,
            mode: mode,
            stopUptime: stopUptime,
            effectiveEndUptime: effectiveEndUptime
        )))
        next.state = .ending(
            generation: gen,
            mode: mode,
            isToggleSession: false,
            toggleFinalizing: false,
            pendingToggleRestart: false,
            triggerHeld: false,
            tapCandidateInvalidated: false,
            deferredGraceEnd: nil
        )
    }

    private static func handleSetDoubleTapLockEnabled(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        enabled: Bool
    ) {
        next.config.doubleTapLockEnabled = enabled
        invalidateDoubleTapCandidate(&next, effects: &effects)
    }

    // MARK: - Helpers

    private static func allocateGeneration(_ next: inout GestureMachineState) -> UInt64 {
        next.nextGeneration &+= 1
        return next.nextGeneration
    }

    private static func needsReleaseConfirmation(
        _ state: GestureMachineState,
        triggerDownAt: TimeInterval,
        bypassReleaseConfirmation: Bool,
        now: TimeInterval
    ) -> Bool {
        guard !bypassReleaseConfirmation,
              state.config.mode == .hold,
              state.config.observesFnTrigger,
              !state.suppressNextTriggerUp else {
            return false
        }
        if state.config.doubleTapLockEnabled {
            let held = now - triggerDownAt
            if held >= 0 && held <= doubleTapMaxHoldDuration {
                return false
            }
        }
        return true
    }

    private static func endHoldOrMemoCapture(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        gen: UInt64,
        mode: DictationMode,
        triggerDownAt: TimeInterval,
        startPhase: StartDispatchPhase,
        stopUptime: TimeInterval
    ) {
        let initialUptime = next.activeCaptureTriggerUptime ?? triggerDownAt
        clearCaptureLifecycleFields(&next)

        if startPhase == .awaitingCommandGrace {
            if next.config.doubleTapLockEnabled {
                effects.append(.cancelTimer(.commandGrace(generation: gen)))
                next.state = .idle(spaceChordArm: .none)
            } else {
                // Double-tap disabled: short release inside 250ms command grace keeps
                // `.commandGrace` alive and emits `.start` then `.end` once grace expires.
                next.state = .ending(
                    generation: gen,
                    mode: mode,
                    isToggleSession: false,
                    toggleFinalizing: false,
                    pendingToggleRestart: false,
                    triggerHeld: false,
                    tapCandidateInvalidated: false,
                    deferredGraceEnd: DeferredGraceEnd(
                        triggerUptime: initialUptime,
                        stopUptime: stopUptime,
                        effectiveEndUptime: nil
                    )
                )
            }
            return
        }

        effects.append(.captureCommand(.end(
            generation: gen,
            mode: mode,
            stopUptime: stopUptime,
            effectiveEndUptime: nil
        )))
        next.state = .ending(
            generation: gen,
            mode: mode,
            isToggleSession: false,
            toggleFinalizing: false,
            pendingToggleRestart: false,
            triggerHeld: false,
            tapCandidateInvalidated: false,
            deferredGraceEnd: nil
        )
    }

    private static func lockHoldOrMemoCapture(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        gen: UInt64,
        mode: DictationMode,
        triggerHeld: Bool,
        triggerDownAt: TimeInterval,
        startPhase: StartDispatchPhase
    ) {
        next.doubleTapLockedAtUptime = nil
        switch startPhase {
        case .awaitingCommandGrace:
            next.lastTriggerSource = "spaceChord: lockPending"
            next.state = .lockPending(
                generation: gen,
                mode: mode,
                triggerHeld: triggerHeld,
                triggerDownAt: triggerDownAt,
                startPhase: .awaitingCommandGrace,
                spaceChordArm: .none,
                lockSource: "spaceChord: lock"
            )
        case .startDispatched:
            next.lastTriggerSource = "spaceChord: lockPending"
            effects.append(.captureCommand(.lock(generation: gen)))
            next.state = .lockPending(
                generation: gen,
                mode: mode,
                triggerHeld: triggerHeld,
                triggerDownAt: triggerDownAt,
                startPhase: .startDispatched,
                spaceChordArm: .none,
                lockSource: "spaceChord: lock"
            )
        case .startCompleted:
            next.lastTriggerSource = "spaceChord: lock"
            effects.append(.captureCommand(.lock(generation: gen)))
            next.state = .locked(
                generation: gen,
                mode: mode,
                triggerHeld: triggerHeld,
                spaceChordArm: .none
            )
        }
    }

    private static func performTerminalStop(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        gen: UInt64,
        mode: DictationMode,
        startPhase: StartDispatchPhase,
        triggerDownAt: TimeInterval,
        stopUptime: TimeInterval,
        suppressSubsequentTriggerUp: Bool
    ) {
        if suppressSubsequentTriggerUp {
            next.suppressNextTriggerUp = true
            next.lastTriggerSource = "spaceChord: stop"
        }
        clearCaptureLifecycleFields(&next)

        if startPhase == .awaitingCommandGrace {
            if next.config.doubleTapLockEnabled {
                effects.append(.cancelTimer(.commandGrace(generation: gen)))
                next.state = .idle(spaceChordArm: .none)
            } else {
                next.state = .ending(
                    generation: gen,
                    mode: mode,
                    isToggleSession: false,
                    toggleFinalizing: false,
                    pendingToggleRestart: false,
                    triggerHeld: false,
                    tapCandidateInvalidated: false,
                    deferredGraceEnd: DeferredGraceEnd(
                        triggerUptime: triggerDownAt,
                        stopUptime: stopUptime,
                        effectiveEndUptime: nil
                    )
                )
            }
            return
        }

        effects.append(.captureCommand(.end(
            generation: gen,
            mode: mode,
            stopUptime: stopUptime,
            effectiveEndUptime: nil
        )))
        next.state = .ending(
            generation: gen,
            mode: mode,
            isToggleSession: false,
            toggleFinalizing: false,
            pendingToggleRestart: false,
            triggerHeld: false,
            tapCandidateInvalidated: false,
            deferredGraceEnd: nil
        )
    }

    private static func updateChordMode(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        controlHeld: Bool,
        now: TimeInterval
    ) {
        guard controlHeld, !next.config.isControlConfiguredAsTrigger else { return }

        if case .toggle(.tapCandidate(_, let triggerDownAt)) = next.state {
            guard !next.externalRecordingActive else { return }
            effects.append(.cancelTimer(.toggleTapRescue))
            let gen = allocateGeneration(&next)
            next.activeCaptureTriggerUptime = triggerDownAt
            effects.append(.captureCommand(.start(generation: gen, mode: .memo, triggerUptime: triggerDownAt)))
            next.state = .memo(
                generation: gen,
                triggerDownAt: triggerDownAt,
                startPhase: .startDispatched,
                releaseConfirmationPending: false
            )
            return
        }

        if case .ending(_, _, false, _, _, true, _, _) = next.state,
           next.config.mode == .toggle,
           !next.externalRecordingActive {
            effects.append(.cancelTimer(.toggleTapRescue))
            let downAt = next.pendingToggleTapDownAt ?? now
            next.pendingToggleTapDownAt = nil
            let newGen = allocateGeneration(&next)
            next.activeCaptureTriggerUptime = downAt
            next.retiredHoldSyncCount += 1
            effects.append(.captureCommand(.start(generation: newGen, mode: .memo, triggerUptime: downAt)))
            next.state = .memo(
                generation: newGen,
                triggerDownAt: downAt,
                startPhase: .startDispatched,
                releaseConfirmationPending: false
            )
            return
        }

        switch next.state {
        case .firstDown(let gen, let triggerDownAt, let startPhase, let holdStartUptime):
            promoteHoldCandidateToMemo(
                &next,
                effects: &effects,
                gen: gen,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                holdStartUptime: holdStartUptime,
                startTriggerUptime: triggerDownAt,
                downgradeToHoldOnLateControl: true,
                now: now
            )

        case .secondDown(let gen, let triggerDownAt, let firstTriggerDownAt, let startPhase, let holdStartUptime):
            promoteHoldCandidateToMemo(
                &next,
                effects: &effects,
                gen: gen,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                holdStartUptime: holdStartUptime,
                startTriggerUptime: firstTriggerDownAt,
                downgradeToHoldOnLateControl: true,
                now: now
            )

        case .hold(let gen, let triggerDownAt, let startPhase, let holdStartUptime, let releasePending):
            guard !releasePending else { return }
            let startUptime = next.activeCaptureTriggerUptime ?? triggerDownAt
            promoteHoldCandidateToMemo(
                &next,
                effects: &effects,
                gen: gen,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                holdStartUptime: holdStartUptime,
                startTriggerUptime: startUptime,
                downgradeToHoldOnLateControl: false,
                now: now
            )

        default:
            break
        }
    }

    private static func promoteHoldCandidateToMemo(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        gen: UInt64,
        triggerDownAt: TimeInterval,
        startPhase: StartDispatchPhase,
        holdStartUptime: TimeInterval,
        startTriggerUptime: TimeInterval,
        downgradeToHoldOnLateControl: Bool,
        now: TimeInterval
    ) {
        if startPhase == .awaitingCommandGrace {
            effects.append(.cancelTimer(.commandGrace(generation: gen)))
            effects.append(.captureCommand(.start(generation: gen, mode: .memo, triggerUptime: startTriggerUptime)))
            next.state = .memo(
                generation: gen,
                triggerDownAt: startTriggerUptime,
                startPhase: .startDispatched,
                releaseConfirmationPending: false
            )
            return
        }

        if now - holdStartUptime <= memoChordPromotionWindow {
            effects.append(.captureCommand(.promoteToMemo(generation: gen)))
            next.state = .memo(
                generation: gen,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                releaseConfirmationPending: false
            )
            return
        }

        if downgradeToHoldOnLateControl {
            next.activeCaptureTriggerUptime = startTriggerUptime
            next.state = .hold(
                generation: gen,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                holdStartUptime: holdStartUptime,
                releaseConfirmationPending: false
            )
        }
    }

    private static func completeToggleTriggerUp(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        phase: TogglePhase,
        cancelRescueTimer: Bool = true,
        now: TimeInterval
    ) {
        switch phase {
        case .tapCandidate(let invalidated, let triggerDownAt):
            if cancelRescueTimer {
                effects.append(.cancelTimer(.toggleTapRescue))
            }
            guard !invalidated else {
                next.state = .idle(spaceChordArm: .none)
                return
            }
            guard !shouldSuppressToggleTapBounce(next, now: now) else {
                next.lastTriggerSource = "toggle: bounceSuppressed"
                next.state = .idle(spaceChordArm: .none)
                return
            }
            next.lastToggleTapActionAt = now
            next.toggleStartActionAt = now
            let gen = allocateGeneration(&next)
            effects.append(.captureCommand(.start(generation: gen, mode: .dictation, triggerUptime: triggerDownAt)))
            next.state = .toggle(.active(generation: gen, tapCandidateHeld: false, tapInvalidated: false))

        case .active(let gen, let tapHeld, let invalidated):
            guard tapHeld else { return }
            if cancelRescueTimer {
                effects.append(.cancelTimer(.toggleTapRescue))
            }
            guard !invalidated else {
                next.state = .toggle(.active(generation: gen, tapCandidateHeld: false, tapInvalidated: false))
                return
            }
            guard !shouldSuppressToggleTapBounce(next, now: now) else {
                next.lastTriggerSource = "toggle: bounceSuppressed"
                next.state = .toggle(.active(generation: gen, tapCandidateHeld: false, tapInvalidated: false))
                return
            }
            guard canStopToggleDictation(next, now: now) else {
                next.lastTriggerSource = "toggle: stopSuppressed"
                next.state = .toggle(.active(generation: gen, tapCandidateHeld: false, tapInvalidated: false))
                return
            }
            next.lastToggleTapActionAt = now
            next.lastToggleStopActionAt = now
            effects.append(.captureCommand(.end(generation: gen, mode: .dictation, stopUptime: now, effectiveEndUptime: nil)))
            next.state = .ending(
                generation: gen,
                mode: .dictation,
                isToggleSession: true,
                toggleFinalizing: false,
                pendingToggleRestart: false,
                triggerHeld: false,
                tapCandidateInvalidated: false,
                deferredGraceEnd: nil
            )
        }
    }

    private static func shouldSuppressToggleTapBounce(_ state: GestureMachineState, now: TimeInterval) -> Bool {
        if let lastTap = state.lastToggleTapActionAt, now - lastTap < toggleTapActionCooldown {
            return true
        }
        if let lastStop = state.lastToggleStopActionAt, now - lastStop < toggleStopBounceCooldown {
            return true
        }
        return false
    }

    private static func canStopToggleDictation(_ state: GestureMachineState, now: TimeInterval) -> Bool {
        guard let startedAt = state.toggleStartActionAt else { return true }
        return now - startedAt >= toggleStopArmDelay
    }

    private static func invalidateDoubleTapOrToggleCandidate(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect]
    ) {
        invalidateDoubleTapCandidate(&next, effects: &effects)
        invalidateToggleTapCandidateIfHeld(&next, effects: &effects)
    }

    private static func invalidateDoubleTapCandidate(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect]
    ) {
        switch next.state {
        case .firstDown(let gen, let triggerDownAt, let startPhase, let holdStartUptime):
            next.state = .hold(
                generation: gen,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                holdStartUptime: holdStartUptime,
                releaseConfirmationPending: false
            )

        case .secondDown(let gen, let triggerDownAt, let firstTriggerDownAt, let startPhase, let holdStartUptime):
            next.activeCaptureTriggerUptime = firstTriggerDownAt
            next.state = .hold(
                generation: gen,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                holdStartUptime: holdStartUptime,
                releaseConfirmationPending: false
            )

        case .gap(let gen, let firstReleasedAt, _, let startPhase):
            next.lastTriggerSource = "doubleTap: invalidated"
            invalidateGapToEnd(&next, effects: &effects, gen: gen, firstReleasedAt: firstReleasedAt, startPhase: startPhase)

        default:
            break
        }
    }

    private static func invalidateGapToEnd(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        gen: UInt64,
        firstReleasedAt: TimeInterval,
        startPhase: StartDispatchPhase,
        cancelGapTimer: Bool = true
    ) {
        if cancelGapTimer {
            effects.append(.cancelTimer(.doubleTapGap(generation: gen)))
        }
        effects.append(.setDoubleTapWindowDeadline(nil))
        retireGapCapture(&next, effects: &effects, gen: gen, firstReleasedAt: firstReleasedAt, startPhase: startPhase)
        if startPhase == .awaitingCommandGrace {
            next.state = .idle(spaceChordArm: .none)
        } else {
            next.state = .ending(
                generation: gen,
                mode: .dictation,
                isToggleSession: false,
                toggleFinalizing: false,
                pendingToggleRestart: false,
                triggerHeld: false,
                tapCandidateInvalidated: false,
                deferredGraceEnd: nil
            )
        }
    }

    private static func retireGapCapture(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect],
        gen: UInt64,
        firstReleasedAt: TimeInterval,
        startPhase: StartDispatchPhase
    ) {
        clearCaptureLifecycleFields(&next)
        if startPhase == .awaitingCommandGrace {
            effects.append(.cancelTimer(.commandGrace(generation: gen)))
            return
        }
        effects.append(.captureCommand(.end(
            generation: gen,
            mode: .dictation,
            stopUptime: firstReleasedAt,
            effectiveEndUptime: firstReleasedAt
        )))
    }

    private static func invalidateToggleTapCandidateIfHeld(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect]
    ) {
        switch next.state {
        case .toggle(.tapCandidate(false, let triggerDownAt)):
            effects.append(.cancelTimer(.toggleTapRescue))
            next.state = .toggle(.tapCandidate(invalidated: true, triggerDownAt: triggerDownAt))

        case .toggle(.active(let gen, true, false)):
            effects.append(.cancelTimer(.toggleTapRescue))
            next.state = .toggle(.active(generation: gen, tapCandidateHeld: true, tapInvalidated: true))

        case .ending(let gen, let mode, let isToggleSession, let toggleFinalizing, let pendingToggleRestart, true, false, let deferredGraceEnd):
            effects.append(.cancelTimer(.toggleTapRescue))
            next.state = .ending(
                generation: gen,
                mode: mode,
                isToggleSession: isToggleSession,
                toggleFinalizing: toggleFinalizing,
                pendingToggleRestart: pendingToggleRestart,
                triggerHeld: true,
                tapCandidateInvalidated: true,
                deferredGraceEnd: deferredGraceEnd
            )

        default:
            break
        }
    }

    private static func cancelPendingReleaseConfirmationIfNeeded(
        _ next: inout GestureMachineState,
        effects: inout [GestureEffect]
    ) {
        switch next.state {
        case .hold(let gen, let triggerDownAt, let startPhase, let holdStartUptime, true):
            next.pendingReleaseUptime = nil
            effects.append(.cancelTimer(.releaseConfirmation(generation: gen)))
            next.state = .hold(
                generation: gen,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                holdStartUptime: holdStartUptime,
                releaseConfirmationPending: false
            )
        case .memo(let gen, let triggerDownAt, let startPhase, true):
            next.pendingReleaseUptime = nil
            effects.append(.cancelTimer(.releaseConfirmation(generation: gen)))
            next.state = .memo(
                generation: gen,
                triggerDownAt: triggerDownAt,
                startPhase: startPhase,
                releaseConfirmationPending: false
            )
        default:
            break
        }
    }

    private static func cancelAllStateTimers(
        _ state: GestureMachineState,
        effects: inout [GestureEffect]
    ) {
        switch state.state {
        case .idle(let spaceChordArm) where spaceChordArm != .none:
            effects.append(.cancelTimer(.lockChordGrace))
        case .firstDown(let gen, _, let startPhase, _),
             .secondDown(let gen, _, _, let startPhase, _):
            if startPhase == .awaitingCommandGrace {
                effects.append(.cancelTimer(.commandGrace(generation: gen)))
            }
        case .gap(let gen, _, _, let startPhase):
            effects.append(.cancelTimer(.doubleTapGap(generation: gen)))
            if startPhase == .awaitingCommandGrace {
                effects.append(.cancelTimer(.commandGrace(generation: gen)))
            }
        case .hold(let gen, _, let startPhase, _, let releasePending),
             .memo(let gen, _, let startPhase, let releasePending):
            if startPhase == .awaitingCommandGrace {
                effects.append(.cancelTimer(.commandGrace(generation: gen)))
            }
            if releasePending {
                effects.append(.cancelTimer(.releaseConfirmation(generation: gen)))
            }
        case .lockPending(let gen, _, _, _, let startPhase, let spaceChordArm, _):
            if startPhase == .awaitingCommandGrace {
                effects.append(.cancelTimer(.commandGrace(generation: gen)))
            }
            if spaceChordArm != .none {
                effects.append(.cancelTimer(.lockChordGrace))
            }
        case .locked(_, _, _, let spaceChordArm) where spaceChordArm != .none:
            effects.append(.cancelTimer(.lockChordGrace))
        case .lockedStopPending(let gen, _, let startPhase, _, _, _):
            if startPhase == .awaitingCommandGrace {
                effects.append(.cancelTimer(.commandGrace(generation: gen)))
            }
        case .toggle(.tapCandidate):
            effects.append(.cancelTimer(.toggleTapRescue))
        case .toggle(.active(_, true, _)):
            effects.append(.cancelTimer(.toggleTapRescue))
        case .ending(let gen, _, _, _, _, let triggerHeld, _, let deferredGraceEnd):
            if let gen, deferredGraceEnd != nil {
                effects.append(.cancelTimer(.commandGrace(generation: gen)))
            }
            if triggerHeld {
                effects.append(.cancelTimer(.toggleTapRescue))
            }
        case .idle, .locked, .toggle(.active), .command:
            break
        }
    }

    private static func clearCaptureLifecycleFields(_ next: inout GestureMachineState) {
        next.pendingReleaseUptime = nil
        next.pendingToggleTapDownAt = nil
        next.activeCaptureTriggerUptime = nil
        next.doubleTapLockedAtUptime = nil
    }

    private static func resetTransientInputState(_ next: inout GestureMachineState) {
        next.commandChord.reset()
        next.controlHeld = false
        next.nonTriggerModifierHeld = false
        next.suppressNextTriggerUp = false
        next.spaceKeyDown = false
        next.escapeKeyDown = false
        next.pendingReleaseUptime = nil
    }

    private static func resetAllObservedState(_ next: inout GestureMachineState) {
        resetTransientInputState(&next)
        next.externalRecordingActive = false
        next.toggleStartActionAt = nil
        next.lastToggleTapActionAt = nil
        next.lastToggleStopActionAt = nil
        next.pendingToggleTapDownAt = nil
        next.activeCaptureTriggerUptime = nil
        next.doubleTapLockedAtUptime = nil
        next.retiredHoldSyncCount = 0
        next.interruptedLockedMode = nil
        next.state = .idle(spaceChordArm: .none)
    }
}
