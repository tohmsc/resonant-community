import XCTest
@testable import Resonant

final class GestureStateMachineTests: XCTestCase {

    // MARK: - Test Harness

    private struct Step {
        let now: TimeInterval
        let event: GestureEvent
        let expectedEffects: [GestureEffect]?
        let file: StaticString
        let line: UInt
        let verify: ((GestureMachineState) -> Void)?

        init(
            at now: TimeInterval,
            _ event: GestureEvent,
            effects expectedEffects: [GestureEffect]? = nil,
            file: StaticString = #filePath,
            line: UInt = #line,
            verify: ((GestureMachineState) -> Void)? = nil
        ) {
            self.now = now
            self.event = event
            self.expectedEffects = expectedEffects
            self.file = file
            self.line = line
            self.verify = verify
        }
    }

    @discardableResult
    private func run(
        _ state: inout GestureMachineState,
        at now: TimeInterval,
        event: GestureEvent
    ) -> [GestureEffect] {
        let (next, effects) = GestureStateMachine.reduce(state, event: event, now: now)
        state = next
        return effects
    }

    @discardableResult
    private func run(
        config: GestureConfiguration = GestureConfiguration(),
        steps: [Step]
    ) -> GestureMachineState {
        var machine = GestureMachineState(config: config)
        for step in steps {
            let (next, effects) = GestureStateMachine.reduce(machine, event: step.event, now: step.now)
            machine = next
            if let expectedEffects = step.expectedEffects {
                assertEffectsEqual(effects, expectedEffects, "Unexpected effects at t=\(step.now)", file: step.file, line: step.line)
            }
            step.verify?(machine)
        }
        return machine
    }

    private func assertEffectsEqual(
        _ actual: [GestureEffect],
        _ expected: [GestureEffect],
        _ message: @autoclosure () -> String = "",
        accuracy: TimeInterval = 1e-9,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if gestureEffectsMatch(actual, expected, accuracy: accuracy) {
            return
        }
        XCTAssertEqual(actual, expected, message(), file: file, line: line)
    }

    private func gestureEffectsMatch(
        _ lhs: [GestureEffect],
        _ rhs: [GestureEffect],
        accuracy: TimeInterval
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { gestureEffectMatches($0, $1, accuracy: accuracy) }
    }

    private func gestureEffectMatches(
        _ lhs: GestureEffect,
        _ rhs: GestureEffect,
        accuracy: TimeInterval
    ) -> Bool {
        switch (lhs, rhs) {
        case (.prepareCapture(let a), .prepareCapture(let b)):
            return timeIntervalsMatch(a, b, accuracy: accuracy)
        case (.captureCommand(let a), .captureCommand(let b)):
            return captureCommandsMatch(a, b, accuracy: accuracy)
        case (.setDoubleTapWindowDeadline(let a), .setDoubleTapWindowDeadline(let b)):
            switch (a, b) {
            case (nil, nil):
                return true
            case (.some(let x), .some(let y)):
                return timeIntervalsMatch(x, y, accuracy: accuracy)
            default:
                return false
            }
        default:
            return lhs == rhs
        }
    }

    private func captureCommandsMatch(
        _ lhs: CaptureCommand,
        _ rhs: CaptureCommand,
        accuracy: TimeInterval
    ) -> Bool {
        switch (lhs, rhs) {
        case (.start(let genA, let modeA, let uptimeA), .start(let genB, let modeB, let uptimeB)):
            return genA == genB && modeA == modeB && timeIntervalsMatch(uptimeA, uptimeB, accuracy: accuracy)
        case (.end(let genA, let modeA, let stopA, let effectiveA), .end(let genB, let modeB, let stopB, let effectiveB)):
            let effectiveMatches: Bool
            switch (effectiveA, effectiveB) {
            case (nil, nil):
                effectiveMatches = true
            case (.some(let x), .some(let y)):
                effectiveMatches = timeIntervalsMatch(x, y, accuracy: accuracy)
            default:
                effectiveMatches = false
            }
            return genA == genB
                && modeA == modeB
                && timeIntervalsMatch(stopA, stopB, accuracy: accuracy)
                && effectiveMatches
        default:
            return lhs == rhs
        }
    }

    private func timeIntervalsMatch(
        _ lhs: TimeInterval,
        _ rhs: TimeInterval,
        accuracy: TimeInterval
    ) -> Bool {
        abs(lhs - rhs) <= accuracy
    }

    private func assertTimerConstants() {
        XCTAssertEqual(GestureStateMachine.doubleTapMinGapDuration, 0.025)
        XCTAssertEqual(GestureStateMachine.doubleTapMaxHoldDuration, 0.35)
        XCTAssertEqual(GestureStateMachine.doubleTapMaxSecondHoldDuration, 0.45)
        XCTAssertEqual(GestureStateMachine.doubleTapMaxGapDuration, 0.50)
        XCTAssertEqual(GestureStateMachine.doubleTapGapTimerDuration, .milliseconds(500))
        XCTAssertEqual(GestureStateMachine.doubleTapPostLockStopArmDelay, 0.20)
        XCTAssertEqual(GestureStateMachine.lockChordGraceDuration, .milliseconds(250))
        XCTAssertEqual(GestureStateMachine.holdTriggerReleaseConfirmationDelay, .milliseconds(60))
        XCTAssertEqual(GestureStateMachine.commandChordGraceDuration, .milliseconds(250))
        XCTAssertEqual(GestureStateMachine.memoChordPromotionWindow, 0.12)
        XCTAssertEqual(GestureStateMachine.toggleTapActionCooldown, 0.18)
        XCTAssertEqual(GestureStateMachine.toggleStopBounceCooldown, 0.75)
        XCTAssertEqual(GestureStateMachine.toggleStopArmDelay, 0.65)
    }

    func testTimingConstantsMatchSpecification() {
        assertTimerConstants()
    }

    // MARK: - 1. Hold Dictation

    func testHoldDictationTableAcrossDoubleTapAndFnConfirmationVariants() {
        struct Case {
            let name: String
            let config: GestureConfiguration
            let holdDuration: TimeInterval
            let expectsCommandGrace: Bool
            let expectsReleaseConfirmation: Bool
        }

        let cases: [Case] = [
            Case(
                name: "default doubleTap off, non-fn immediate end",
                config: GestureConfiguration(mode: .hold, observesFnTrigger: false, doubleTapLockEnabled: false),
                holdDuration: 0.08,
                expectsCommandGrace: false,
                expectsReleaseConfirmation: false
            ),
            Case(
                name: "default doubleTap off, fn long hold confirms release at 60ms",
                config: GestureConfiguration(mode: .hold, observesFnTrigger: true, doubleTapLockEnabled: false),
                holdDuration: 0.40,
                expectsCommandGrace: false,
                expectsReleaseConfirmation: true
            ),
            Case(
                name: "doubleTap on, fn long hold (>0.35s) skips gap and confirms at 60ms",
                config: GestureConfiguration(mode: .hold, observesFnTrigger: true, doubleTapLockEnabled: true),
                holdDuration: 0.351,
                expectsCommandGrace: false,
                expectsReleaseConfirmation: true
            ),
            Case(
                name: "doubleTap off, fn with command shortcut uses 250ms grace and 60ms confirmation",
                config: GestureConfiguration(mode: .hold, observesFnTrigger: true, doubleTapLockEnabled: false, hasCommandShortcut: true),
                holdDuration: 0.30,
                expectsCommandGrace: true,
                expectsReleaseConfirmation: true
            )
        ]

        for testCase in cases {
            var steps: [Step] = []
            if testCase.expectsCommandGrace {
                steps.append(Step(
                    at: 100.00,
                    .triggerDown(),
                    effects: [.prepareCapture(uptime: 100.00), .armTimer(.commandGrace(generation: 1))]
                ) { state in
                    XCTAssertEqual(state.state, .hold(generation: 1, triggerDownAt: 100.00, startPhase: .awaitingCommandGrace, holdStartUptime: 100.00, releaseConfirmationPending: false))
                })
                steps.append(Step(
                    at: 100.25,
                    .timerExpired(.commandGrace(generation: 1)),
                    effects: [.captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]
                ))
            } else {
                steps.append(Step(
                    at: 100.00,
                    .triggerDown(),
                    effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]
                ))
            }

            steps.append(Step(at: 100.01, .syncRecordingState(isActive: true, isLocked: false), effects: []))

            let releaseAt = 100.00 + testCase.holdDuration
            if testCase.expectsReleaseConfirmation {
                steps.append(Step(
                    at: releaseAt,
                    .triggerUp(isPhysicallyPressed: false),
                    effects: [.armTimer(.releaseConfirmation(generation: 1))]
                ) { state in
                    XCTAssertFalse(state.isDoubleTapWindowActive, testCase.name)
                })
                steps.append(Step(
                    at: releaseAt + 0.06,
                    .timerExpired(.releaseConfirmation(generation: 1), isTriggerPhysicallyPressed: false),
                    effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: releaseAt, effectiveEndUptime: nil))]
                ))
            } else {
                steps.append(Step(
                    at: releaseAt,
                    .triggerUp(isPhysicallyPressed: false),
                    effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: releaseAt, effectiveEndUptime: nil))]
                ))
            }

            steps.append(Step(at: releaseAt + 0.07, .syncRecordingState(isActive: false, isLocked: false), effects: []) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none), testCase.name)
                XCTAssertFalse(state.isRecordingLocked, testCase.name)
                XCTAssertFalse(state.isDoubleTapWindowActive, testCase.name)
            })

            run(config: testCase.config, steps: steps)
        }
    }

    func testDoubleTapDisabledShortFnTapInsideCommandGraceFiresStartThenEnd() {
        let config = GestureConfiguration(
            mode: .hold,
            observesFnTrigger: true,
            holdToTalkLockEnabled: true,
            doubleTapLockEnabled: false,
            hasCommandShortcut: true
        )

        run(config: config, steps: [
            Step(
                at: 100.00,
                .triggerDown(),
                effects: [.prepareCapture(uptime: 100.00), .armTimer(.commandGrace(generation: 1))]
            ) { state in
                XCTAssertEqual(state.state, .hold(generation: 1, triggerDownAt: 100.00, startPhase: .awaitingCommandGrace, holdStartUptime: 100.00, releaseConfirmationPending: false))
            },
            Step(
                at: 100.10,
                .triggerUp(isPhysicallyPressed: false),
                effects: [.armTimer(.releaseConfirmation(generation: 1))]
            ) { state in
                XCTAssertFalse(state.isDoubleTapWindowActive)
            },
            // 60ms release confirmation expires at 100.16 inside the 250ms command-chord grace.
            Step(
                at: 100.16,
                .timerExpired(.releaseConfirmation(generation: 1), isTriggerPhysicallyPressed: false),
                effects: []
            ) { state in
                XCTAssertEqual(
                    state.state,
                    .ending(
                        generation: 1,
                        mode: .dictation,
                        isToggleSession: false,
                        toggleFinalizing: false,
                        pendingToggleRestart: false,
                        triggerHeld: false,
                        tapCandidateInvalidated: false,
                        deferredGraceEnd: DeferredGraceEnd(triggerUptime: 100.00, stopUptime: 100.10, effectiveEndUptime: nil)
                    )
                )
            },
            // 250ms command-chord grace expires -> emits start then end with stopUptime == 100.10.
            Step(
                at: 100.25,
                .timerExpired(.commandGrace(generation: 1)),
                effects: [
                    .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00)),
                    .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.10, effectiveEndUptime: nil))
                ]
            ),
            Step(at: 100.26, .syncRecordingState(isActive: false, isLocked: false), effects: []) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
            }
        ])
    }

    func testHoldModeReleaseConfirmationRescuesPhysicalHoldAndRepress() {
        let config = GestureConfiguration(mode: .hold, observesFnTrigger: true, doubleTapLockEnabled: true)

        // 1. Physical key still down rescues synchronously even during short <= 0.35s window,
        //    and physical key still down rescues at 60ms timer expiry during longer holds.
        run(config: config, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.01, .syncRecordingState(isActive: true, isLocked: false), effects: []),
            Step(at: 100.10, .triggerUp(isPhysicallyPressed: true), effects: []) { state in
                XCTAssertEqual(state.state, .firstDown(generation: 1, triggerDownAt: 100.00, startPhase: .startCompleted, holdStartUptime: 100.00))
                XCTAssertFalse(state.isDoubleTapWindowActive)
            },
            Step(at: 100.40, .triggerUp(isPhysicallyPressed: false), effects: [.armTimer(.releaseConfirmation(generation: 1))]),
            Step(at: 100.46, .timerExpired(.releaseConfirmation(generation: 1), isTriggerPhysicallyPressed: true), effects: []) { state in
                XCTAssertEqual(state.state, .hold(generation: 1, triggerDownAt: 100.00, startPhase: .startCompleted, holdStartUptime: 100.00, releaseConfirmationPending: false))
            },
            Step(at: 100.60, .triggerUp(isPhysicallyPressed: false), effects: [.armTimer(.releaseConfirmation(generation: 1))]),
            Step(at: 100.66, .timerExpired(.releaseConfirmation(generation: 1), isTriggerPhysicallyPressed: false), effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.60, effectiveEndUptime: nil))]),
            Step(at: 100.67, .syncRecordingState(isActive: false, isLocked: false), effects: [])
        ])

        // 2. Re-pressing trigger during 60ms confirmation cancels confirmation without splitting capture.
        run(config: GestureConfiguration(mode: .hold, observesFnTrigger: true, doubleTapLockEnabled: false), steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.10, .triggerUp(isPhysicallyPressed: false), effects: [.armTimer(.releaseConfirmation(generation: 1))]),
            Step(at: 100.13, .triggerDown(), effects: [.cancelTimer(.releaseConfirmation(generation: 1))]) { state in
                XCTAssertEqual(state.state, .hold(generation: 1, triggerDownAt: 100.00, startPhase: .startDispatched, holdStartUptime: 100.00, releaseConfirmationPending: false))
            },
            Step(at: 100.30, .triggerUp(isPhysicallyPressed: false), effects: [.armTimer(.releaseConfirmation(generation: 1))]),
            Step(at: 100.36, .timerExpired(.releaseConfirmation(generation: 1), isTriggerPhysicallyPressed: false), effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.30, effectiveEndUptime: nil))])
        ])
    }

    // MARK: - 2. Quick Single Tap (Opt-In Double-Tap)

    func testQuickSingleTapGapExpiryAndCommandGraceCancellation() {
        // 1. Started capture expires at 500ms -> ends with effectiveEndUptime == Tap 1 release.
        for observesFn in [false, true] {
            let config = GestureConfiguration(mode: .hold, observesFnTrigger: observesFn, doubleTapLockEnabled: true)
            run(config: config, steps: [
                Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
                Step(at: 100.01, .syncRecordingState(isActive: true, isLocked: false), effects: []),
                Step(
                    at: 100.18,
                    .triggerUp(isPhysicallyPressed: false),
                    effects: [.setDoubleTapWindowDeadline(100.68), .armTimer(.doubleTapGap(generation: 1))]
                ) { state in
                    XCTAssertTrue(state.isDoubleTapWindowActive)
                    XCTAssertFalse(state.isRecordingLocked)
                },
                Step(
                    at: 100.68,
                    .timerExpired(.doubleTapGap(generation: 1)),
                    effects: [
                        .setDoubleTapWindowDeadline(nil),
                        .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.18, effectiveEndUptime: 100.18))
                    ]
                ) { state in
                    XCTAssertFalse(state.isDoubleTapWindowActive)
                    XCTAssertFalse(state.isRecordingLocked)
                },
                Step(at: 100.69, .syncRecordingState(isActive: false, isLocked: false), effects: []) { state in
                    XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
                }
            ])
        }

        // 2. If commandGrace is still unfired when 500ms gap expires, cancels commandGrace straight to idle.
        let graceConfig = GestureConfiguration(mode: .hold, observesFnTrigger: true, doubleTapLockEnabled: true, hasCommandShortcut: true)
        run(config: graceConfig, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .armTimer(.commandGrace(generation: 1))]),
            Step(at: 100.08, .triggerUp(isPhysicallyPressed: false), effects: [.setDoubleTapWindowDeadline(100.58), .armTimer(.doubleTapGap(generation: 1))]),
            Step(
                at: 100.58,
                .timerExpired(.doubleTapGap(generation: 1)),
                effects: [.setDoubleTapWindowDeadline(nil), .cancelTimer(.commandGrace(generation: 1))]
            ) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
            }
        ])
    }

    // MARK: - 3. Double-Tap Lock

    func testDoubleTapLockAcrossGraceDispatchedAndCompletedPhases() {
        struct Case {
            let name: String
            let gap: TimeInterval
            let tap1Duration: TimeInterval
            let tap2Duration: TimeInterval
            let hasCommandShortcut: Bool
            let syncActiveBeforeTap2Up: Bool
            let commandGraceExpiresInGap: Bool
        }

        let cases: [Case] = [
            Case(name: "completed start, short gap 0.03s", gap: 0.030, tap1Duration: 0.08, tap2Duration: 0.08, hasCommandShortcut: false, syncActiveBeforeTap2Up: true, commandGraceExpiresInGap: false),
            // Keep 1ms margin under non-dyadic 0.35/0.45 thresholds at t=100.0 (avoid IEEE 754 ULP overshoot).
            Case(name: "completed start, boundary gap 0.499s, 0.349s Tap 1, and 0.449s Tap 2", gap: 0.499, tap1Duration: 0.349, tap2Duration: 0.449, hasCommandShortcut: false, syncActiveBeforeTap2Up: true, commandGraceExpiresInGap: false),
            Case(name: "async in-flight startDispatched (Case A) enters lockPending then locked", gap: 0.100, tap1Duration: 0.08, tap2Duration: 0.08, hasCommandShortcut: false, syncActiveBeforeTap2Up: false, commandGraceExpiresInGap: false),
            Case(name: "awaitingCommandGrace (Case B) cancels commandGrace and emits start+lock immediately", gap: 0.100, tap1Duration: 0.08, tap2Duration: 0.08, hasCommandShortcut: true, syncActiveBeforeTap2Up: false, commandGraceExpiresInGap: false),
            Case(name: "commandGrace expires during gap then Tap 2 locks", gap: 0.220, tap1Duration: 0.08, tap2Duration: 0.08, hasCommandShortcut: true, syncActiveBeforeTap2Up: true, commandGraceExpiresInGap: true)
        ]

        for testCase in cases {
            var steps: [Step] = []
            let tap1Up = 100.00 + testCase.tap1Duration
            let tap2Down = tap1Up + testCase.gap
            let tap2Up = tap2Down + testCase.tap2Duration

            if testCase.hasCommandShortcut {
                steps.append(Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .armTimer(.commandGrace(generation: 1))]))
            } else {
                steps.append(Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]))
                if testCase.syncActiveBeforeTap2Up {
                    steps.append(Step(at: 100.02, .syncRecordingState(isActive: true, isLocked: false), effects: []))
                }
            }

            steps.append(Step(
                at: tap1Up,
                .triggerUp(),
                effects: [.setDoubleTapWindowDeadline(tap1Up + 0.50), .armTimer(.doubleTapGap(generation: 1))]
            ))

            if testCase.commandGraceExpiresInGap {
                steps.append(Step(
                    at: 100.25,
                    .timerExpired(.commandGrace(generation: 1)),
                    effects: [.captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]
                ) { state in
                    XCTAssertTrue(state.isDoubleTapWindowActive, testCase.name)
                })
                if testCase.syncActiveBeforeTap2Up {
                    steps.append(Step(at: 100.26, .syncRecordingState(isActive: true, isLocked: false), effects: []))
                }
            }

            steps.append(Step(
                at: tap2Down,
                .triggerDown(),
                effects: [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil)]
            ) { state in
                XCTAssertFalse(state.isDoubleTapWindowActive, testCase.name)
            })

            if testCase.hasCommandShortcut && !testCase.commandGraceExpiresInGap {
                steps.append(Step(
                    at: tap2Up,
                    .triggerUp(),
                    effects: [
                        .cancelTimer(.commandGrace(generation: 1)),
                        .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00)),
                        .captureCommand(.lock(generation: 1))
                    ]
                ) { state in
                    XCTAssertTrue(state.isRecordingLocked, testCase.name)
                    XCTAssertEqual(state.state, .lockPending(generation: 1, mode: .dictation, triggerHeld: false, triggerDownAt: 100.00, startPhase: .startDispatched, spaceChordArm: .none, lockSource: "doubleTap: lock"), testCase.name)
                })
                steps.append(Step(at: tap2Up + 0.01, .syncRecordingState(isActive: true, isLocked: true), effects: []) { state in
                    XCTAssertEqual(state.state, .locked(generation: 1, mode: .dictation, triggerHeld: false, spaceChordArm: .none), testCase.name)
                })
            } else if !testCase.syncActiveBeforeTap2Up {
                steps.append(Step(at: tap2Up, .triggerUp(), effects: [.captureCommand(.lock(generation: 1))]) { state in
                    XCTAssertTrue(state.isRecordingLocked, testCase.name)
                    XCTAssertEqual(state.state, .lockPending(generation: 1, mode: .dictation, triggerHeld: false, triggerDownAt: 100.00, startPhase: .startDispatched, spaceChordArm: .none, lockSource: "doubleTap: lock"), testCase.name)
                })
                steps.append(Step(at: tap2Up + 0.05, .syncRecordingState(isActive: true, isLocked: false), effects: []) { state in
                    XCTAssertEqual(state.state, .locked(generation: 1, mode: .dictation, triggerHeld: false, spaceChordArm: .none), testCase.name)
                })
            } else {
                steps.append(Step(at: tap2Up, .triggerUp(), effects: [.captureCommand(.lock(generation: 1))]) { state in
                    XCTAssertTrue(state.isRecordingLocked, testCase.name)
                    XCTAssertEqual(state.state, .locked(generation: 1, mode: .dictation, triggerHeld: false, spaceChordArm: .none), testCase.name)
                })
            }

            // Next trigger tap stops locked recording cleanly.
            let stopDown = tap2Up + 1.0
            let stopUp = stopDown + 0.08
            steps.append(Step(at: stopDown, .triggerDown(), effects: []) { state in
                XCTAssertEqual(state.state, .lockedStopPending(generation: 1, mode: .dictation, startPhase: .startCompleted, triggerDownAt: stopDown, wasLockPending: false, originalTriggerDownAt: stopDown), testCase.name)
            })
            steps.append(Step(at: stopUp, .triggerUp(), effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: stopUp, effectiveEndUptime: nil))]) { state in
                XCTAssertFalse(state.isRecordingLocked, testCase.name)
                XCTAssertFalse(state.suppressNextTriggerUp, testCase.name)
            })

            run(
                config: GestureConfiguration(
                    mode: .hold,
                    observesFnTrigger: true,
                    doubleTapLockEnabled: true,
                    hasCommandShortcut: testCase.hasCommandShortcut
                ),
                steps: steps
            )
        }
    }

    // MARK: - 4. Tap-Then-Hold

    func testTapThenHoldStaysUnlockedAndEndsOnRelease() {
        for observesFn in [false, true] {
            let config = GestureConfiguration(mode: .hold, observesFnTrigger: observesFn, doubleTapLockEnabled: true)
            var steps: [Step] = [
                Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
                Step(at: 100.01, .syncRecordingState(isActive: true, isLocked: false), effects: []),
                Step(at: 100.10, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.60), .armTimer(.doubleTapGap(generation: 1))]),
                Step(at: 100.20, .triggerDown(), effects: [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil)]) { state in
                    XCTAssertFalse(state.isRecordingLocked)
                    XCTAssertFalse(state.isDoubleTapWindowActive)
                }
            ]

            let tap2Up: TimeInterval = 100.651
            if observesFn {
                steps.append(Step(at: tap2Up, .triggerUp(isPhysicallyPressed: false), effects: [.armTimer(.releaseConfirmation(generation: 1))]) { state in
                    XCTAssertFalse(state.isRecordingLocked)
                })
                steps.append(Step(
                    at: tap2Up + 0.06,
                    .timerExpired(.releaseConfirmation(generation: 1), isTriggerPhysicallyPressed: false),
                    effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: tap2Up, effectiveEndUptime: nil))]
                ))
            } else {
                steps.append(Step(
                    at: tap2Up,
                    .triggerUp(),
                    effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: tap2Up, effectiveEndUptime: nil))]
                ))
            }

            run(config: config, steps: steps)
        }
    }

    // MARK: - 5. Gap Invalidation, Caps Lock, Non-Trigger Modifier & Late Tap 2

    func testGapInvalidationTableWithInterleavedInputsAndCapsLockBeforeTap1() {
        let invalidators: [(name: String, event: GestureEvent)] = [
            ("intervening keyDown", .interveningKeyDown),
            ("non-trigger modifier", .nonTriggerModifierChanged(isHeld: true)),
            ("capsLock toggle on", .capsLockToggled(isOn: true)),
            ("capsLock toggle off", .capsLockToggled(isOn: false)),
            ("control down", .controlChanged(isHeld: true)),
            ("bare space with holdToTalkLockEnabled=true", .spaceDown()),
            ("setDoubleTapLockEnabled(false)", .setDoubleTapLockEnabled(false))
        ]

        for entry in invalidators {
            for holdToTalkLock in [true, false] {
                if case .spaceDown = entry.event, !holdToTalkLock {
                    // Explicitly verify bare Space in gap STILL ends Tap 1 before checking holdToTalkLockEnabled.
                } else if !holdToTalkLock {
                    continue
                }

                let config = GestureConfiguration(
                    mode: .hold,
                    observesFnTrigger: true,
                    holdToTalkLockEnabled: holdToTalkLock,
                    doubleTapLockEnabled: true
                )
                run(config: config, steps: [
                    Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
                    Step(at: 100.01, .syncRecordingState(isActive: true, isLocked: false), effects: []),
                    Step(at: 100.10, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.60), .armTimer(.doubleTapGap(generation: 1))]),
                    Step(
                        at: 100.15,
                        entry.event,
                        effects: [
                            .cancelTimer(.doubleTapGap(generation: 1)),
                            .setDoubleTapWindowDeadline(nil),
                            .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.10, effectiveEndUptime: 100.10))
                        ]
                    ) { state in
                        XCTAssertFalse(state.isDoubleTapWindowActive, entry.name)
                        XCTAssertFalse(state.isRecordingLocked, entry.name)
                        XCTAssertFalse(state.spaceKeyDown, "\(entry.name) must never leave spaceKeyDown set")
                    },
                    Step(at: 100.16, .syncRecordingState(isActive: false, isLocked: false), effects: []) { state in
                        XCTAssertEqual(state.state, .idle(spaceChordArm: .none), entry.name)
                    }
                ])
            }
        }

        // Caps Lock toggled BEFORE Tap 1 does NOT block double-tap; non-trigger modifier held BEFORE Tap 1 DOES.
        let doubleTapConfig = GestureConfiguration(mode: .hold, observesFnTrigger: false, doubleTapLockEnabled: true)
        run(config: doubleTapConfig, steps: [
            Step(at: 100.00, .capsLockToggled(isOn: true), effects: []),
            Step(at: 100.05, .triggerDown(), effects: [.prepareCapture(uptime: 100.05), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.05))]) { state in
                XCTAssertEqual(state.state, .firstDown(generation: 1, triggerDownAt: 100.05, startPhase: .startDispatched, holdStartUptime: 100.05))
            },
            Step(at: 100.13, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.63), .armTimer(.doubleTapGap(generation: 1))]),
            Step(at: 100.23, .triggerDown(), effects: [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil)]),
            Step(at: 100.31, .triggerUp(), effects: [.captureCommand(.lock(generation: 1))]) { state in
                XCTAssertTrue(state.isRecordingLocked)
            }
        ])

        run(config: doubleTapConfig, steps: [
            Step(at: 100.00, .nonTriggerModifierChanged(isHeld: true), effects: []),
            Step(at: 100.05, .triggerDown(), effects: [.prepareCapture(uptime: 100.05), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.05))]) { state in
                XCTAssertEqual(state.state, .hold(generation: 1, triggerDownAt: 100.05, startPhase: .startDispatched, holdStartUptime: 100.05, releaseConfirmationPending: false))
            }
        ])
    }

    func testLateOrIneligibleTriggerDownInGapRetiresGen1BeforeStartingGen2() {
        let config = GestureConfiguration(mode: .hold, observesFnTrigger: true, doubleTapLockEnabled: true)

        // 1. Late Tap 2 (> 0.50s) before gap timer fires retires gen 1 with effectiveEndUptime == 100.10, then starts gen 2.
        run(config: config, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.10, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.60), .armTimer(.doubleTapGap(generation: 1))]),
            Step(
                at: 100.61,
                .triggerDown(),
                effects: [
                    .cancelTimer(.doubleTapGap(generation: 1)),
                    .setDoubleTapWindowDeadline(nil),
                    .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.10, effectiveEndUptime: 100.10)),
                    .prepareCapture(uptime: 100.61),
                    .captureCommand(.start(generation: 2, mode: .dictation, triggerUptime: 100.61))
                ]
            ) { state in
                XCTAssertEqual(state.state, .firstDown(generation: 2, triggerDownAt: 100.61, startPhase: .startDispatched, holdStartUptime: 100.61))
                XCTAssertTrue(state.hasRetiredHoldInFlight)
            },
            // Gen 1's start/end syncs complete without killing gen 2.
            Step(at: 100.62, .syncRecordingState(isActive: true, isLocked: false), effects: []) { state in
                XCTAssertEqual(state.state, .firstDown(generation: 2, triggerDownAt: 100.61, startPhase: .startDispatched, holdStartUptime: 100.61))
            },
            Step(at: 100.63, .syncRecordingState(isActive: false, isLocked: false), effects: []) { state in
                XCTAssertEqual(state.state, .firstDown(generation: 2, triggerDownAt: 100.61, startPhase: .startDispatched, holdStartUptime: 100.61))
                XCTAssertFalse(state.hasRetiredHoldInFlight)
            },
            Step(at: 100.64, .syncRecordingState(isActive: true, isLocked: false), effects: []) { state in
                XCTAssertEqual(state.state, .firstDown(generation: 2, triggerDownAt: 100.61, startPhase: .startCompleted, holdStartUptime: 100.61))
            }
        ])

        // 2. Ineligible fn+Ctrl within 0.50s gap retires gen 1 and starts gen 2 as .memo.
        run(config: config, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.10, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.60), .armTimer(.doubleTapGap(generation: 1))]),
            Step(
                at: 100.20,
                .triggerDown(controlHeld: true),
                effects: [
                    .cancelTimer(.doubleTapGap(generation: 1)),
                    .setDoubleTapWindowDeadline(nil),
                    .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.10, effectiveEndUptime: 100.10)),
                    .prepareCapture(uptime: 100.20),
                    .captureCommand(.start(generation: 2, mode: .memo, triggerUptime: 100.20))
                ]
            ) { state in
                XCTAssertEqual(state.state, .memo(generation: 2, triggerDownAt: 100.20, startPhase: .startDispatched, releaseConfirmationPending: false))
            }
        ])
    }

    func testDoubleTapMinGapConstantAndSub25msBounceRescuesToHold() {
        XCTAssertEqual(GestureStateMachine.doubleTapMinGapDuration, 0.025)
        let config = GestureConfiguration(mode: .hold, observesFnTrigger: true, holdToTalkLockEnabled: true, doubleTapLockEnabled: true)

        // 1. Sub-25ms bounce (12ms gap) rescues back to .hold so later release ends instead of locking.
        run(config: config, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.10, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.60), .armTimer(.doubleTapGap(generation: 1))]),
            Step(at: 100.112, .triggerDown(), effects: [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil)]) { state in
                XCTAssertEqual(state.lastTriggerSource, "doubleTap: bounceRescuedToHold")
                XCTAssertEqual(state.state, .hold(generation: 1, triggerDownAt: 100.00, startPhase: .startDispatched, holdStartUptime: 100.00, releaseConfirmationPending: false))
                XCTAssertFalse(state.isRecordingLocked)
            },
            Step(at: 100.30, .triggerUp(bypassReleaseConfirmation: true), effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.30, effectiveEndUptime: nil))]) { state in
                XCTAssertFalse(state.isRecordingLocked)
            }
        ])

        // 2. Deliberate double-tap with >= 25ms gap (26ms) still enters .secondDown and locks on release.
        run(config: config, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.10, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.60), .armTimer(.doubleTapGap(generation: 1))]),
            Step(at: 100.126, .triggerDown(), effects: [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil)]) { state in
                XCTAssertEqual(state.lastTriggerSource, "doubleTap: secondDown")
            },
            Step(at: 100.20, .triggerUp(bypassReleaseConfirmation: true), effects: [.captureCommand(.lock(generation: 1))]) { state in
                XCTAssertTrue(state.isRecordingLocked)
            }
        ])
    }

    // MARK: - 6. Space Lock, Grace & Terminal Stop Immunity

    func testSpaceChordLockStopGraceAndTerminalStopImmunity() {
        let config = GestureConfiguration(mode: .hold, observesFnTrigger: true, holdToTalkLockEnabled: true, doubleTapLockEnabled: true)

        // 1. Space before trigger within 250ms grace locks; after 250ms grace expiry stays unlocked.
        run(config: config, steps: [
            Step(at: 100.00, .spaceDown(), effects: [.cancelTimer(.lockChordGrace)]) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .lockAfterTrigger))
            },
            Step(at: 100.04, .spaceUp, effects: [.armTimer(.lockChordGrace)]),
            Step(at: 100.28, .timerExpired(.lockChordGrace), effects: []) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
            },
            Step(at: 100.30, .spaceDown(), effects: [.cancelTimer(.lockChordGrace)]),
            Step(at: 100.32, .spaceUp, effects: [.armTimer(.lockChordGrace)]),
            Step(
                at: 100.40,
                .triggerDown(),
                effects: [
                    .cancelTimer(.lockChordGrace),
                    .prepareCapture(uptime: 100.40),
                    .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.40)),
                    .captureCommand(.lock(generation: 1))
                ]
            ) { state in
                XCTAssertTrue(state.isRecordingLocked)
            },
            Step(at: 100.41, .syncRecordingState(isActive: true, isLocked: true), effects: []),
            Step(at: 100.45, .triggerUp(), effects: []) { state in
                XCTAssertEqual(state.state, .locked(generation: 1, mode: .dictation, triggerHeld: false, spaceChordArm: .none))
            },
            // Space then trigger within 250ms stops locked recording immediately.
            Step(at: 101.00, .spaceDown(), effects: [.cancelTimer(.lockChordGrace)]),
            Step(at: 101.04, .spaceUp, effects: [.armTimer(.lockChordGrace)]),
            Step(
                at: 101.10,
                .triggerDown(),
                effects: [
                    .cancelTimer(.lockChordGrace),
                    .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 101.10, effectiveEndUptime: nil))
                ]
            ) { state in
                XCTAssertFalse(state.isRecordingLocked)
                XCTAssertTrue(state.suppressNextTriggerUp)
            },
            // Releasing trigger clears suppressNextTriggerUp.
            Step(at: 101.15, .triggerUp(), effects: []) { state in
                XCTAssertFalse(state.suppressNextTriggerUp)
            }
        ])

        // 2. Terminal stop during async LockPending: suppressNextTriggerUp survives syncRecordingState(isActive: false)
        //    so a second Space press while fn remains held CANNOT re-arm lock.
        run(config: config, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.08, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.58), .armTimer(.doubleTapGap(generation: 1))]),
            Step(at: 100.18, .triggerDown(), effects: [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil)]),
            Step(at: 100.26, .triggerUp(), effects: [.captureCommand(.lock(generation: 1))]) { state in
                XCTAssertEqual(state.state, .lockPending(generation: 1, mode: .dictation, triggerHeld: false, triggerDownAt: 100.00, startPhase: .startDispatched, spaceChordArm: .none, lockSource: "doubleTap: lock"))
            },
            Step(at: 100.40, .triggerDown(), effects: []),
            Step(
                at: 100.42,
                .spaceDown(),
                effects: [
                    .cancelTimer(.lockChordGrace),
                    .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.42, effectiveEndUptime: nil))
                ]
            ) { state in
                XCTAssertFalse(state.isRecordingLocked)
                XCTAssertTrue(state.suppressNextTriggerUp)
            },
            Step(at: 100.43, .spaceUp, effects: []),
            Step(at: 100.44, .spaceDown(), effects: []) { state in
                XCTAssertFalse(state.isRecordingLocked)
            },
            Step(at: 100.45, .syncRecordingState(isActive: false, isLocked: false), effects: []) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
                XCTAssertTrue(state.suppressNextTriggerUp)
            },
            // fn is still held: pressing Space in idle MUST NOT arm lock while suppressNextTriggerUp is true.
            Step(at: 100.46, .spaceUp, effects: []),
            Step(at: 100.47, .spaceDown(isTriggerPhysicallyPressed: true), effects: []) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
            },
            Step(at: 100.48, .spaceUp, effects: []),
            Step(at: 100.50, .triggerUp(), effects: []) { state in
                XCTAssertFalse(state.suppressNextTriggerUp)
            }
        ])

        // 3. Terminal stop in .lockPending during awaitingCommandGrace with doubleTapLockEnabled == true cancels straight to idle.
        let graceDoubleTap = GestureConfiguration(mode: .hold, observesFnTrigger: true, holdToTalkLockEnabled: true, doubleTapLockEnabled: true, hasCommandShortcut: true)
        run(config: graceDoubleTap, steps: [
            Step(at: 100.00, .spaceDown(), effects: [.cancelTimer(.lockChordGrace)]),
            Step(at: 100.02, .triggerDown(), effects: [.cancelTimer(.lockChordGrace), .prepareCapture(uptime: 100.02), .armTimer(.commandGrace(generation: 1))]),
            Step(at: 100.03, .spaceUp, effects: []),
            Step(at: 100.05, .spaceDown(), effects: [.cancelTimer(.lockChordGrace), .cancelTimer(.commandGrace(generation: 1))]) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
                XCTAssertTrue(state.suppressNextTriggerUp)
            },
            Step(at: 100.08, .triggerUp(), effects: []) { state in
                XCTAssertFalse(state.suppressNextTriggerUp)
            }
        ])
    }

    func testSpaceChordTypingAndInterveningKeyDisarm() {
        let config = GestureConfiguration(mode: .hold, observesFnTrigger: true, holdToTalkLockEnabled: true, doubleTapLockEnabled: true)

        // 1. Intervening typing key during 250ms Space grace disarms .lockAfterTrigger so trigger stays unlocked.
        run(config: config, steps: [
            Step(at: 100.00, .spaceDown(), effects: [.cancelTimer(.lockChordGrace)]) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .lockAfterTrigger))
            },
            Step(at: 100.04, .spaceUp, effects: [.armTimer(.lockChordGrace)]),
            Step(at: 100.08, .interveningKeyDown, effects: [.cancelTimer(.lockChordGrace)]) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
            },
            Step(at: 100.12, .triggerDown(), effects: [.prepareCapture(uptime: 100.12), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.12))]) { state in
                XCTAssertFalse(state.isRecordingLocked)
                XCTAssertEqual(state.state, .firstDown(generation: 1, triggerDownAt: 100.12, startPhase: .startDispatched, holdStartUptime: 100.12))
            }
        ])

        // 2. Space tap flagged as recent typing does not arm .lockAfterTrigger.
        run(config: config, steps: [
            Step(at: 100.00, .spaceDown(isRecentTyping: true), effects: []) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
            },
            Step(at: 100.04, .spaceUp, effects: []) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
            },
            Step(at: 100.08, .triggerDown(), effects: [.prepareCapture(uptime: 100.08), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.08))]) { state in
                XCTAssertFalse(state.isRecordingLocked)
                XCTAssertEqual(state.state, .firstDown(generation: 1, triggerDownAt: 100.08, startPhase: .startDispatched, holdStartUptime: 100.08))
            }
        ])
    }

    // MARK: - 7 & 8. Memo Promotion & Locked Memo

    func testMemoPromotionAndControlBackupTriggerAcrossHoldAndToggle() {
        // 1. Control before trigger starts .memo directly and keeps memo on Control release.
        run(config: GestureConfiguration(mode: .hold, observesFnTrigger: false, doubleTapLockEnabled: true), steps: [
            Step(at: 100.00, .controlChanged(isHeld: true), effects: []),
            Step(at: 100.05, .triggerDown(), effects: [.prepareCapture(uptime: 100.05), .captureCommand(.start(generation: 1, mode: .memo, triggerUptime: 100.05))]) { state in
                XCTAssertEqual(state.activeMode, .memo)
            },
            Step(at: 100.10, .controlChanged(isHeld: false), effects: []) { state in
                XCTAssertEqual(state.activeMode, .memo)
            },
            Step(at: 100.20, .triggerUp(), effects: [.captureCommand(.end(generation: 1, mode: .memo, stopUptime: 100.20, effectiveEndUptime: nil))])
        ])

        // 2. Trigger before Control during awaitingCommandGrace cancels grace and starts .memo directly.
        run(config: GestureConfiguration(mode: .hold, observesFnTrigger: true, doubleTapLockEnabled: true, hasCommandShortcut: true), steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .armTimer(.commandGrace(generation: 1))]),
            Step(
                at: 100.04,
                .controlChanged(isHeld: true),
                effects: [.cancelTimer(.commandGrace(generation: 1)), .captureCommand(.start(generation: 1, mode: .memo, triggerUptime: 100.00))]
            ) { state in
                XCTAssertEqual(state.state, .memo(generation: 1, triggerDownAt: 100.00, startPhase: .startDispatched, releaseConfirmationPending: false))
            }
        ])

        // 3. Within 120ms after start promotes via .promoteToMemo; after 120ms downgrades FirstDown -> Hold without promoting.
        // Use t = 0.00 -> 0.12 so `now - holdStartUptime == 0.12` exactly in IEEE 754 binary64
        // (100.12 - 100.00 rounds to 0.12000000000000455 > 0.12).
        run(config: GestureConfiguration(mode: .hold, observesFnTrigger: false, doubleTapLockEnabled: true), steps: [
            Step(at: 0.00, .triggerDown(), effects: [.prepareCapture(uptime: 0.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 0.00))]),
            Step(at: 0.12, .controlChanged(isHeld: true), effects: [.captureCommand(.promoteToMemo(generation: 1))]) { state in
                XCTAssertEqual(state.activeMode, .memo)
            },
            Step(at: 0.20, .controlChanged(isHeld: false), effects: []),
            Step(at: 0.30, .triggerUp(), effects: [.captureCommand(.end(generation: 1, mode: .memo, stopUptime: 0.30, effectiveEndUptime: nil))]),
            Step(at: 0.31, .syncRecordingState(isActive: false, isLocked: false), effects: []),
            // Late > 0.12s Control downgrades FirstDown -> Hold.
            Step(at: 101.00, .triggerDown(), effects: [.prepareCapture(uptime: 101.00), .captureCommand(.start(generation: 2, mode: .dictation, triggerUptime: 101.00))]),
            Step(at: 101.13, .controlChanged(isHeld: true), effects: []) { state in
                XCTAssertEqual(state.state, .hold(generation: 2, triggerDownAt: 101.00, startPhase: .startDispatched, holdStartUptime: 101.00, releaseConfirmationPending: false))
                XCTAssertEqual(state.activeMode, .dictation)
            },
            Step(at: 101.15, .controlChanged(isHeld: false), effects: []),
            Step(at: 101.20, .triggerUp(), effects: [.captureCommand(.end(generation: 2, mode: .dictation, stopUptime: 101.20, effectiveEndUptime: nil))])
        ])

        // 4. Control configured as trigger starts dictation instead of memo and allows double-tap.
        run(config: GestureConfiguration(mode: .hold, observesFnTrigger: false, doubleTapLockEnabled: true, isControlConfiguredAsTrigger: true), steps: [
            Step(at: 100.00, .triggerDown(controlHeld: true), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]) { state in
                XCTAssertEqual(state.activeMode, .dictation)
                XCTAssertEqual(state.state, .firstDown(generation: 1, triggerDownAt: 100.00, startPhase: .startDispatched, holdStartUptime: 100.00))
            }
        ])

        // 5. fn+Ctrl+Space locked memo in hold and initial toggle press.
        run(config: GestureConfiguration(mode: .toggle, observesFnTrigger: true, holdToTalkLockEnabled: true), steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .armTimer(.toggleTapRescue)]),
            Step(at: 100.03, .controlChanged(isHeld: true), effects: [.cancelTimer(.toggleTapRescue), .captureCommand(.start(generation: 1, mode: .memo, triggerUptime: 100.00))]) { state in
                XCTAssertEqual(state.activeMode, .memo)
            },
            Step(at: 100.06, .spaceDown(), effects: [.cancelTimer(.lockChordGrace), .captureCommand(.lock(generation: 1))]) { state in
                XCTAssertEqual(state.state, .lockPending(generation: 1, mode: .memo, triggerHeld: true, triggerDownAt: 100.00, startPhase: .startDispatched, spaceChordArm: .none, lockSource: "spaceChord: lock"))
            },
            Step(at: 100.08, .spaceUp, effects: []),
            Step(at: 100.09, .controlChanged(isHeld: false), effects: []),
            Step(at: 100.10, .triggerUp(), effects: []),
            Step(at: 100.12, .syncRecordingState(isActive: true, isLocked: true), effects: []) { state in
                XCTAssertEqual(state.state, .locked(generation: 1, mode: .memo, triggerHeld: false, spaceChordArm: .none))
            },
            Step(at: 101.00, .triggerDown(), effects: []),
            Step(at: 101.05, .triggerUp(), effects: [.captureCommand(.end(generation: 1, mode: .memo, stopUptime: 101.05, effectiveEndUptime: nil))])
        ])
    }

    // MARK: - 9. Toggle Dictation + Toggle Guards

    func testToggleDictationGuardsRescuePendingRestartAndFinalizing() {
        let config = GestureConfiguration(mode: .toggle, observesFnTrigger: true, doubleTapLockEnabled: true)

        run(config: config, steps: [
            // Start via toggleTapRescue (missed keyUp).
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .armTimer(.toggleTapRescue)]),
            Step(at: 100.08, .timerExpired(.toggleTapRescue, isTriggerPhysicallyPressed: true), effects: []),
            Step(at: 100.13, .timerExpired(.toggleTapRescue, isTriggerPhysicallyPressed: false), effects: [.clearObservedTrigger(alsoClearSpace: false), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]) { state in
                XCTAssertFalse(state.isDoubleTapWindowActive)
                XCTAssertFalse(state.isRecordingLocked)
                XCTAssertEqual(state.state, .toggle(.active(generation: 1, tapCandidateHeld: false, tapInvalidated: false)))
            },
            Step(at: 100.14, .syncRecordingState(isActive: true, isLocked: false), effects: []),
            // Control+Space during active toggle dictation never locks or promotes to memo.
            Step(at: 100.20, .controlChanged(isHeld: true), effects: []),
            Step(at: 100.21, .spaceDown(), effects: []),
            Step(at: 100.22, .spaceUp, effects: []),
            Step(at: 100.23, .controlChanged(isHeld: false), effects: []) { state in
                XCTAssertFalse(state.isRecordingLocked)
                XCTAssertEqual(state.activeMode, .dictation)
            },
            // Tap within 0.18s bounce cooldown is ignored.
            Step(at: 100.25, .triggerDown(), effects: [.armTimer(.toggleTapRescue)]),
            Step(at: 100.27, .triggerUp(), effects: [.cancelTimer(.toggleTapRescue)]) { state in
                XCTAssertEqual(state.state, .toggle(.active(generation: 1, tapCandidateHeld: false, tapInvalidated: false)))
            },
            // Tap after 0.18s but before 0.65s stop arm delay is suppressed.
            Step(at: 100.50, .triggerDown(), effects: [.armTimer(.toggleTapRescue)]),
            Step(at: 100.55, .triggerUp(), effects: [.cancelTimer(.toggleTapRescue)]) { state in
                XCTAssertEqual(state.state, .toggle(.active(generation: 1, tapCandidateHeld: false, tapInvalidated: false)))
            },
            // Tap after >= 0.65s stops toggle dictation.
            Step(at: 100.80, .triggerDown(), effects: [.armTimer(.toggleTapRescue)]),
            Step(
                at: 100.85,
                .triggerUp(),
                effects: [
                    .cancelTimer(.toggleTapRescue),
                    .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.85, effectiveEndUptime: nil))
                ]
            ),
            // Tap within 0.75s stop bounce cooldown while stopping does NOT queue restart.
            Step(at: 101.40, .triggerDown(), effects: [.armTimer(.toggleTapRescue)]),
            Step(at: 101.45, .triggerUp(), effects: [.cancelTimer(.toggleTapRescue)]),
            // Tap after 0.75s while stopping queues pendingToggleRestart.
            Step(at: 101.65, .triggerDown(), effects: [.armTimer(.toggleTapRescue)]),
            Step(at: 101.70, .triggerUp(), effects: [.cancelTimer(.toggleTapRescue)]) { state in
                XCTAssertEqual(
                    state.state,
                    .ending(
                        generation: 1,
                        mode: .dictation,
                        isToggleSession: true,
                        toggleFinalizing: false,
                        pendingToggleRestart: true,
                        triggerHeld: false,
                        tapCandidateInvalidated: false,
                        deferredGraceEnd: nil
                    )
                )
            },
            Step(at: 101.75, .syncRecordingState(isActive: false, isLocked: false), effects: [.captureCommand(.start(generation: 2, mode: .dictation, triggerUptime: 101.65))]) { state in
                XCTAssertEqual(state.state, .toggle(.active(generation: 2, tapCandidateHeld: false, tapInvalidated: false)))
            }
        ])

        // isFinishing: true clears pendingToggleRestart and suppresses new taps until stop completes.
        run(config: config, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .armTimer(.toggleTapRescue)]),
            Step(at: 100.08, .triggerUp(), effects: [.cancelTimer(.toggleTapRescue), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.80, .triggerDown(), effects: [.armTimer(.toggleTapRescue)]),
            Step(at: 100.85, .triggerUp(), effects: [.cancelTimer(.toggleTapRescue), .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.85, effectiveEndUptime: nil))]),
            Step(at: 101.00, .syncRecordingState(isActive: false, isLocked: false, isFinishing: true), effects: []),
            Step(at: 101.70, .triggerDown(), effects: [.armTimer(.toggleTapRescue)]),
            Step(at: 101.75, .triggerUp(), effects: [.cancelTimer(.toggleTapRescue)]),
            Step(at: 101.80, .syncRecordingState(isActive: false, isLocked: false), effects: []) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
            }
        ])
    }

    // MARK: - 10. Command Chord (fn+Shift)

    func testCommandChordGatingGraceCancellationGapTerminationAndSuppression() {
        let enabledConfig = GestureConfiguration(mode: .hold, observesFnTrigger: true, doubleTapLockEnabled: true, hasCommandShortcut: true)
        let disabledConfig = GestureConfiguration(mode: .hold, observesFnTrigger: true, doubleTapLockEnabled: true, hasCommandShortcut: false)

        // 1. Gated by hasCommandShortcut == false: no command effects, only non-trigger modifier downgrade.
        run(config: disabledConfig, steps: [
            Step(at: 100.00, .commandChordChanged(functionDown: true, shiftDown: true), effects: []),
            Step(at: 100.01, .triggerDown(nonTriggerModifierHeld: true), effects: [.prepareCapture(uptime: 100.01), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.01))]) { state in
                XCTAssertEqual(state.state, .hold(generation: 1, triggerDownAt: 100.01, startPhase: .startDispatched, holdStartUptime: 100.01, releaseConfirmationPending: false))
            }
        ])

        // 2. Simultaneous fn+Shift suppresses trigger until released even after Shift releases first.
        run(config: enabledConfig, steps: [
            Step(at: 100.00, .commandChordChanged(functionDown: true, shiftDown: true), effects: [.startOrToggleCommand]) { state in
                XCTAssertEqual(state.state, .command)
            },
            Step(at: 100.01, .triggerDown(), effects: []) { state in
                XCTAssertEqual(state.state, .command)
            },
            Step(at: 100.10, .commandChordChanged(functionDown: true, shiftDown: false), effects: [.endCommand]) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
            },
            Step(at: 100.11, .triggerDown(), effects: []) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
            },
            Step(at: 100.20, .triggerUp(), effects: []),
            Step(at: 100.30, .triggerDown(), effects: [.prepareCapture(uptime: 100.30), .armTimer(.commandGrace(generation: 1))])
        ])

        // 3. fn then Shift during 250ms grace cancels grace with zero start/end.
        run(config: enabledConfig, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .armTimer(.commandGrace(generation: 1))]),
            Step(at: 100.08, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.58), .armTimer(.doubleTapGap(generation: 1))]),
            Step(
                at: 100.12,
                .commandChordChanged(functionDown: true, shiftDown: true),
                effects: [
                    .cancelTimer(.doubleTapGap(generation: 1)),
                    .setDoubleTapWindowDeadline(nil),
                    .cancelTimer(.commandGrace(generation: 1)),
                    .startOrToggleCommand
                ]
            ) { state in
                XCTAssertEqual(state.state, .command)
            }
        ])

        // 4. fn+Shift during Gap AFTER 250ms grace ends Tap 1 with effectiveEndUptime == Tap 1 release.
        run(config: enabledConfig, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .armTimer(.commandGrace(generation: 1))]),
            Step(at: 100.08, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.58), .armTimer(.doubleTapGap(generation: 1))]),
            Step(at: 100.25, .timerExpired(.commandGrace(generation: 1)), effects: [.captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(
                at: 100.28,
                .commandChordChanged(functionDown: true, shiftDown: true),
                effects: [
                    .cancelTimer(.doubleTapGap(generation: 1)),
                    .setDoubleTapWindowDeadline(nil),
                    .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.08, effectiveEndUptime: 100.08)),
                    .startOrToggleCommand
                ]
            ) { state in
                XCTAssertFalse(state.isDoubleTapWindowActive)
            }
        ])
    }

    // MARK: - 11. Escape Cancel Across Every State

    func testEscapeCancelsFromEveryActiveAndPendingStateAndDedupesUntilEscapeUp() {
        let initialStates: [(name: String, state: GestureMachineState, expectedCancels: [GestureEffect])] = [
            (
                "idle with armed space chord",
                {
                    var s = GestureMachineState()
                    s.state = .idle(spaceChordArm: .lockAfterTrigger)
                    return s
                }(),
                [.cancelTimer(.lockChordGrace), .setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]
            ),
            (
                "firstDown awaitingCommandGrace",
                {
                    var s = GestureMachineState()
                    s.state = .firstDown(generation: 1, triggerDownAt: 100.0, startPhase: .awaitingCommandGrace, holdStartUptime: 100.0)
                    return s
                }(),
                [.cancelTimer(.commandGrace(generation: 1)), .setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]
            ),
            (
                "gap awaitingCommandGrace",
                {
                    var s = GestureMachineState()
                    s.state = .gap(generation: 1, firstReleasedAt: 100.1, triggerDownAt: 100.0, startPhase: .awaitingCommandGrace)
                    return s
                }(),
                [.cancelTimer(.doubleTapGap(generation: 1)), .cancelTimer(.commandGrace(generation: 1)), .setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]
            ),
            (
                "gap startCompleted",
                {
                    var s = GestureMachineState()
                    s.state = .gap(generation: 1, firstReleasedAt: 100.1, triggerDownAt: 100.0, startPhase: .startCompleted)
                    return s
                }(),
                [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]
            ),
            (
                "secondDown",
                {
                    var s = GestureMachineState()
                    s.state = .secondDown(generation: 1, triggerDownAt: 100.2, firstTriggerDownAt: 100.0, startPhase: .startCompleted, holdStartUptime: 100.0)
                    return s
                }(),
                [.setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]
            ),
            (
                "hold with pending release confirmation",
                {
                    var s = GestureMachineState()
                    s.state = .hold(generation: 1, triggerDownAt: 100.0, startPhase: .startCompleted, holdStartUptime: 100.0, releaseConfirmationPending: true)
                    return s
                }(),
                [.cancelTimer(.releaseConfirmation(generation: 1)), .setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]
            ),
            (
                "memo",
                {
                    var s = GestureMachineState()
                    s.state = .memo(generation: 1, triggerDownAt: 100.0, startPhase: .startDispatched, releaseConfirmationPending: false)
                    return s
                }(),
                [.setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]
            ),
            (
                "lockPending with commandGrace and lockChordGrace",
                {
                    var s = GestureMachineState()
                    s.state = .lockPending(generation: 1, mode: .dictation, triggerHeld: false, triggerDownAt: 100.0, startPhase: .awaitingCommandGrace, spaceChordArm: .stopAfterTrigger, lockSource: "spaceChord: lock")
                    return s
                }(),
                [.cancelTimer(.commandGrace(generation: 1)), .cancelTimer(.lockChordGrace), .setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]
            ),
            (
                "locked with stopAfterTrigger",
                {
                    var s = GestureMachineState()
                    s.state = .locked(generation: 1, mode: .dictation, triggerHeld: false, spaceChordArm: .stopAfterTrigger)
                    return s
                }(),
                [.cancelTimer(.lockChordGrace), .setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]
            ),
            (
                "lockedStopPending",
                {
                    var s = GestureMachineState()
                    s.state = .lockedStopPending(generation: 1, mode: .dictation, startPhase: .startCompleted, triggerDownAt: 101.0, wasLockPending: false, originalTriggerDownAt: 100.0)
                    return s
                }(),
                [.setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]
            ),
            (
                "toggle tapCandidate",
                {
                    var s = GestureMachineState(config: GestureConfiguration(mode: .toggle))
                    s.state = .toggle(.tapCandidate(invalidated: false, triggerDownAt: 100.0))
                    return s
                }(),
                [.cancelTimer(.toggleTapRescue), .setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]
            ),
            (
                "toggle active with tapCandidateHeld",
                {
                    var s = GestureMachineState(config: GestureConfiguration(mode: .toggle))
                    s.state = .toggle(.active(generation: 1, tapCandidateHeld: true, tapInvalidated: false))
                    return s
                }(),
                [.cancelTimer(.toggleTapRescue), .setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]
            ),
            (
                "command",
                {
                    var s = GestureMachineState(config: GestureConfiguration(hasCommandShortcut: true))
                    s.state = .command
                    return s
                }(),
                [.setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]
            ),
            (
                "ending with deferredGraceEnd",
                {
                    var s = GestureMachineState()
                    s.state = .ending(generation: 1, mode: .dictation, isToggleSession: false, toggleFinalizing: false, pendingToggleRestart: false, triggerHeld: false, tapCandidateInvalidated: false, deferredGraceEnd: DeferredGraceEnd(triggerUptime: 100.0, stopUptime: 100.1, effectiveEndUptime: nil))
                    return s
                }(),
                [.cancelTimer(.commandGrace(generation: 1)), .setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]
            )
        ]

        for entry in initialStates {
            let (afterEsc1, effects1) = GestureStateMachine.reduce(entry.state, event: .escapeDown, now: 102.0)
            XCTAssertEqual(effects1, entry.expectedCancels, entry.name)
            XCTAssertEqual(afterEsc1.state, .idle(spaceChordArm: .none), entry.name)
            XCTAssertFalse(afterEsc1.isRecordingLocked, entry.name)
            XCTAssertFalse(afterEsc1.isDoubleTapWindowActive, entry.name)
            XCTAssertTrue(afterEsc1.escapeKeyDown, entry.name)

            let (afterEsc2, effects2) = GestureStateMachine.reduce(afterEsc1, event: .escapeDown, now: 102.05)
            XCTAssertEqual(effects2, [], "\(entry.name) duplicate escapeDown")
            XCTAssertEqual(afterEsc2, afterEsc1, entry.name)

            let (afterUp, upEffects) = GestureStateMachine.reduce(afterEsc2, event: .escapeUp, now: 102.10)
            XCTAssertEqual(upEffects, [], entry.name)
            XCTAssertFalse(afterUp.escapeKeyDown, entry.name)

            let (_, effects3) = GestureStateMachine.reduce(afterUp, event: .escapeDown, now: 102.20)
            XCTAssertEqual(effects3, [.setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction], entry.name)
        }
    }

    func testSyncRecordingStateWithEscapedStartModeEndsFromIdleVariants() {
        for mode in [DictationMode.dictation, .memo] {
            // 1. Plain .idle emits .captureCommand(.end) and enters .ending.
            do {
                var machine = GestureMachineState(config: GestureConfiguration(mode: .hold, observesFnTrigger: true))
                machine.nextGeneration = 1
                machine.interruptedLockedMode = .memo

                let (next, effects) = GestureStateMachine.reduce(
                    machine,
                    event: .syncRecordingState(isActive: true, isLocked: false, escapedStartMode: mode),
                    now: 105.0
                )
                assertEffectsEqual(
                    effects,
                    [.captureCommand(.end(generation: 2, mode: mode, stopUptime: 105.0, effectiveEndUptime: nil))]
                )
                XCTAssertEqual(
                    next.state,
                    .ending(
                        generation: 2,
                        mode: mode,
                        isToggleSession: false,
                        toggleFinalizing: false,
                        pendingToggleRestart: false,
                        triggerHeld: false,
                        tapCandidateInvalidated: false,
                        deferredGraceEnd: nil
                    )
                )
                XCTAssertFalse(next.externalRecordingActive)
                XCTAssertNil(next.interruptedLockedMode)

                let (afterStop, stopEffects) = GestureStateMachine.reduce(
                    next,
                    event: .syncRecordingState(isActive: false, isLocked: false),
                    now: 105.05
                )
                XCTAssertEqual(stopEffects, [])
                XCTAssertEqual(afterStop.state, .idle(spaceChordArm: .none))
            }

            // 2. .idle(spaceChordArm: .lockAfterTrigger) cancels .lockChordGrace before emitting .end.
            do {
                var machine = GestureMachineState(config: GestureConfiguration(mode: .hold, observesFnTrigger: true))
                machine.nextGeneration = 2
                machine.state = .idle(spaceChordArm: .lockAfterTrigger)

                let (next, effects) = GestureStateMachine.reduce(
                    machine,
                    event: .syncRecordingState(isActive: true, isLocked: false, escapedStartMode: mode),
                    now: 106.0
                )
                assertEffectsEqual(
                    effects,
                    [
                        .cancelTimer(.lockChordGrace),
                        .captureCommand(.end(generation: 3, mode: mode, stopUptime: 106.0, effectiveEndUptime: nil))
                    ]
                )
                XCTAssertEqual(
                    next.state,
                    .ending(
                        generation: 3,
                        mode: mode,
                        isToggleSession: false,
                        toggleFinalizing: false,
                        pendingToggleRestart: false,
                        triggerHeld: false,
                        tapCandidateInvalidated: false,
                        deferredGraceEnd: nil
                    )
                )
                XCTAssertFalse(next.externalRecordingActive)
            }

            // 3. .idle with retiredHoldInFlight bypasses the retired-work early return when escapedStartMode != nil.
            do {
                var machine = GestureMachineState(config: GestureConfiguration(mode: .hold, observesFnTrigger: true))
                machine.nextGeneration = 3
                machine.retiredHoldSyncCount = 1
                XCTAssertTrue(machine.hasRetiredHoldInFlight)

                let (next, effects) = GestureStateMachine.reduce(
                    machine,
                    event: .syncRecordingState(
                        isActive: true,
                        isLocked: false,
                        hasRetiredWorkInQueue: true,
                        escapedStartMode: mode
                    ),
                    now: 107.0
                )
                assertEffectsEqual(
                    effects,
                    [.captureCommand(.end(generation: 4, mode: mode, stopUptime: 107.0, effectiveEndUptime: nil))]
                )
                XCTAssertEqual(
                    next.state,
                    .ending(
                        generation: 4,
                        mode: mode,
                        isToggleSession: false,
                        toggleFinalizing: false,
                        pendingToggleRestart: false,
                        triggerHeld: false,
                        tapCandidateInvalidated: false,
                        deferredGraceEnd: nil
                    )
                )
                XCTAssertFalse(next.externalRecordingActive)
            }

            // 4. .idle with executingGeneration: 1 and escapedStartMode != nil still triggers escaped-start cleanup,
            // while an active generation 2 state isolates the escaped gen-1 rejection.
            do {
                var idleMachine = GestureMachineState(config: GestureConfiguration(mode: .hold, observesFnTrigger: true))
                idleMachine.nextGeneration = 1

                let (idleNext, idleEffects) = GestureStateMachine.reduce(
                    idleMachine,
                    event: .syncRecordingState(
                        isActive: true,
                        isLocked: false,
                        executingGeneration: 1,
                        isExecutingStart: true,
                        escapedStartMode: mode
                    ),
                    now: 108.0
                )
                assertEffectsEqual(
                    idleEffects,
                    [.captureCommand(.end(generation: 2, mode: mode, stopUptime: 108.0, effectiveEndUptime: nil))]
                )
                XCTAssertFalse(idleNext.externalRecordingActive)

                var gen2Machine = GestureMachineState(config: GestureConfiguration(mode: .hold, observesFnTrigger: false))
                gen2Machine.nextGeneration = 2
                gen2Machine.retiredHoldSyncCount = 1
                gen2Machine.state = mode == .memo
                    ? .memo(
                        generation: 2,
                        triggerDownAt: 108.5,
                        startPhase: .startDispatched,
                        releaseConfirmationPending: false
                    )
                    : .hold(
                        generation: 2,
                        triggerDownAt: 108.5,
                        startPhase: .startDispatched,
                        holdStartUptime: 108.5,
                        releaseConfirmationPending: false
                    )

                let (gen2Next, gen2Effects) = GestureStateMachine.reduce(
                    gen2Machine,
                    event: .syncRecordingState(
                        isActive: false,
                        isLocked: false,
                        startRejected: true,
                        executingGeneration: 1,
                        isExecutingStart: true,
                        escapedStartMode: mode
                    ),
                    now: 108.6
                )
                assertEffectsEqual(gen2Effects, [.markCaptureRejected(generation: 1)])
                XCTAssertEqual(gen2Next.activeGeneration, 2)
                XCTAssertEqual(gen2Next.retiredHoldSyncCount, 1)
            }
        }
    }

    // MARK: - 12. Rejected Start & Retired Generation Isolation

    func testRejectedStartAndRetiredGenerationIsolation() {
        let config = GestureConfiguration(mode: .hold, observesFnTrigger: false, doubleTapLockEnabled: true)

        // 1. Synchronous startRejected clears state so Tap 1 up & Tap 2 never lock or end.
        run(config: config, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.00, .syncRecordingState(isActive: false, isLocked: false, startRejected: true), effects: [.markCaptureRejected(generation: 1)]) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
            },
            Step(at: 100.08, .triggerUp(), effects: []) { state in
                XCTAssertFalse(state.isDoubleTapWindowActive)
            }
        ])

        // 2. Unrelated active capture protected when startRejected: true arrives with isActive: true.
        run(config: config, steps: [
            Step(at: 100.00, .syncRecordingState(isActive: true, isLocked: false), effects: []) { state in
                XCTAssertTrue(state.externalRecordingActive)
            },
            Step(at: 100.05, .triggerDown(), effects: [.prepareCapture(uptime: 100.05), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.05))]),
            Step(at: 100.05, .syncRecordingState(isActive: true, isLocked: false, startRejected: true), effects: [.markCaptureRejected(generation: 1)]) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
                XCTAssertTrue(state.externalRecordingActive)
            },
            Step(at: 100.12, .triggerUp(), effects: [])
        ])

        // 3. Retired prior hold rejection does NOT cancel gen 2 while gen 2 is awaitingCommandGrace.
        let graceConfig = GestureConfiguration(mode: .hold, observesFnTrigger: true, doubleTapLockEnabled: true, hasCommandShortcut: true)
        run(config: graceConfig, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .armTimer(.commandGrace(generation: 1))]),
            Step(at: 100.25, .timerExpired(.commandGrace(generation: 1)), effects: [.captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.30, .reconfigure(graceConfig.withMode(.hold, holdToTalkLockEnabled: false)), effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.30, effectiveEndUptime: nil))]),
            Step(at: 100.35, .triggerDown(), effects: [.prepareCapture(uptime: 100.35), .armTimer(.commandGrace(generation: 2))]) { state in
                XCTAssertTrue(state.hasRetiredHoldInFlight)
            },
            Step(at: 100.36, .syncRecordingState(isActive: false, isLocked: false, startRejected: true), effects: []) { state in
                XCTAssertEqual(state.state, .firstDown(generation: 2, triggerDownAt: 100.35, startPhase: .awaitingCommandGrace, holdStartUptime: 100.35))
                XCTAssertFalse(state.hasRetiredHoldInFlight)
            }
        ])

        // 4. Hold -> Toggle reconfigure with finalizing retired hold end preserves first toggle tap.
        run(config: GestureConfiguration(mode: .hold, observesFnTrigger: true), steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(
                at: 100.10,
                .reconfigure(GestureConfiguration(mode: .toggle, observesFnTrigger: true)),
                effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.10, effectiveEndUptime: nil))]
            ),
            Step(at: 100.12, .syncRecordingState(isActive: false, isLocked: false, isFinishing: true), effects: []),
            Step(at: 100.15, .triggerDown(), effects: [.prepareCapture(uptime: 100.15), .armTimer(.toggleTapRescue)]),
            Step(at: 100.20, .triggerUp(), effects: [.cancelTimer(.toggleTapRescue)]) { state in
                XCTAssertEqual(
                    state.state,
                    .ending(
                        generation: 1,
                        mode: .dictation,
                        isToggleSession: false,
                        toggleFinalizing: false,
                        pendingToggleRestart: true,
                        triggerHeld: false,
                        tapCandidateInvalidated: false,
                        deferredGraceEnd: nil
                    )
                )
            },
            Step(at: 100.25, .syncRecordingState(isActive: false, isLocked: false), effects: [.captureCommand(.start(generation: 2, mode: .dictation, triggerUptime: 100.15))]) { state in
                XCTAssertEqual(state.state, .toggle(.active(generation: 2, tapCandidateHeld: false, tapInvalidated: false)))
            }
        ])
    }

    func testToggleLateInactiveSyncReSyncAndSyncAuditInvariants() {
        let holdConfig = GestureConfiguration(mode: .hold, observesFnTrigger: true)
        let toggleConfig = GestureConfiguration(mode: .toggle, observesFnTrigger: true)

        // 1. HT2: hold -> reconfigure toggle -> toggle tap -> retired gen 1 finishes & gen 2 toggle starts ->
        //    late inactive sync drops toggle to idle -> active re-sync restores toggle(.active) with nil toggleStartActionAt ->
        //    stop tap ends session without starting a duplicate capture.
        run(config: holdConfig, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.05, .reconfigure(toggleConfig), effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.05, effectiveEndUptime: nil))]),
            Step(at: 100.08, .triggerDown(), effects: [.prepareCapture(uptime: 100.08), .armTimer(.toggleTapRescue)]),
            Step(at: 100.16, .triggerUp(), effects: [.cancelTimer(.toggleTapRescue)]),
            Step(at: 100.20, .syncRecordingState(isActive: true, isLocked: false, executingGeneration: 1, isExecutingStart: true), effects: []),
            Step(at: 100.25, .syncRecordingState(isActive: false, isLocked: false, isFinishing: true, executingGeneration: 1), effects: []),
            Step(
                at: 100.30,
                .syncRecordingState(isActive: false, isLocked: false, executingGeneration: 1),
                effects: [.captureCommand(.start(generation: 2, mode: .dictation, triggerUptime: 100.08))]
            ) { state in
                XCTAssertEqual(state.state, .toggle(.active(generation: 2, tapCandidateHeld: false, tapInvalidated: false)))
            },
            Step(at: 100.32, .syncRecordingState(isActive: true, isLocked: false, executingGeneration: 2, isExecutingStart: true), effects: []),
            Step(at: 100.33, .captureStartCompleted(generation: 2), effects: []),
            // Stale inactive sync from retired generation arrives once queue is idle.
            Step(at: 100.35, .syncRecordingState(isActive: false, isLocked: false), effects: []) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
                XCTAssertNil(state.toggleStartActionAt)
            },
            // App re-syncs active toggle session.
            Step(at: 100.36, .syncRecordingState(isActive: true, isLocked: false), effects: []) { state in
                XCTAssertEqual(state.state, .toggle(.active(generation: 3, tapCandidateHeld: false, tapInvalidated: false)))
                XCTAssertFalse(state.externalRecordingActive)
                XCTAssertNil(state.toggleStartActionAt)
            },
            // Stop tap ends cleanly without preparing a fresh start.
            Step(at: 100.45, .triggerDown(), effects: [.armTimer(.toggleTapRescue)]),
            Step(
                at: 100.53,
                .triggerUp(),
                effects: [
                    .cancelTimer(.toggleTapRescue),
                    .captureCommand(.end(generation: 3, mode: .dictation, stopUptime: 100.53, effectiveEndUptime: nil))
                ]
            ) { state in
                XCTAssertEqual(
                    state.state,
                    .ending(
                        generation: 3,
                        mode: .dictation,
                        isToggleSession: true,
                        toggleFinalizing: false,
                        pendingToggleRestart: false,
                        triggerHeld: false,
                        tapCandidateInvalidated: false,
                        deferredGraceEnd: nil
                    )
                )
            },
            Step(at: 100.60, .syncRecordingState(isActive: false, isLocked: false), effects: []) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
            }
        ])

        // 2. Stale inactive sync with pending retired work (hasRetiredWorkInQueue or retiredHoldSyncCount)
        //    preserves both .toggle(.active) and .locked.
        do {
            var toggleActive = GestureMachineState(config: toggleConfig)
            toggleActive.state = .toggle(.active(generation: 1, tapCandidateHeld: false, tapInvalidated: false))
            let (afterQueueRetired, effects1) = GestureStateMachine.reduce(
                toggleActive,
                event: .syncRecordingState(isActive: false, isLocked: false, hasRetiredWorkInQueue: true),
                now: 100.0
            )
            XCTAssertEqual(effects1, [])
            XCTAssertEqual(afterQueueRetired.state, toggleActive.state)

            var toggleWithCounter = toggleActive
            toggleWithCounter.retiredHoldSyncCount = 1
            let (afterCounterRetired, effects2) = GestureStateMachine.reduce(
                toggleWithCounter,
                event: .syncRecordingState(isActive: false, isLocked: false),
                now: 100.0
            )
            XCTAssertEqual(effects2, [])
            XCTAssertEqual(afterCounterRetired.state, toggleActive.state)
            XCTAssertFalse(afterCounterRetired.hasRetiredHoldInFlight)

            var lockedState = GestureMachineState(config: holdConfig)
            lockedState.state = .locked(generation: 1, mode: .memo, triggerHeld: false, spaceChordArm: .none)
            let (afterLockedRetired, effects3) = GestureStateMachine.reduce(
                lockedState,
                event: .syncRecordingState(isActive: false, isLocked: false, hasRetiredWorkInQueue: true),
                now: 100.0
            )
            XCTAssertEqual(effects3, [])
            XCTAssertEqual(afterLockedRetired.state, lockedState.state)
        }

        // 3. Active sync in .idle with retired hold work pending does not promote .idle to .toggle(.active).
        run(config: toggleConfig, steps: [
            Step(at: 100.00, .syncRecordingState(isActive: true, isLocked: false, hasRetiredWorkInQueue: true), effects: []) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
                XCTAssertTrue(state.externalRecordingActive)
            }
        ])

        // 4. Active re-sync while holding .toggle(.tapCandidate) transitions to .toggle(.active) with tapCandidateHeld: true.
        run(config: toggleConfig, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .armTimer(.toggleTapRescue)]),
            Step(at: 100.05, .syncRecordingState(isActive: true, isLocked: false), effects: []) { state in
                XCTAssertEqual(state.state, .toggle(.active(generation: 1, tapCandidateHeld: true, tapInvalidated: false)))
            },
            Step(
                at: 100.12,
                .triggerUp(),
                effects: [
                    .cancelTimer(.toggleTapRescue),
                    .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.12, effectiveEndUptime: nil))
                ]
            )
        ])

        // 5. Queued pre-start (`isStartQueued: true`) ignores non-rejected inactive syncs across hold, memo, gap,
        //    lockPending, toggle(.active), and ending, while startRejected: true still cancels.
        do {
            let queuedCases: [(String, GestureState)] = [
                ("hold", .hold(generation: 1, triggerDownAt: 100.0, startPhase: .startDispatched, holdStartUptime: 100.0, releaseConfirmationPending: false)),
                ("memo", .memo(generation: 1, triggerDownAt: 100.0, startPhase: .startDispatched, releaseConfirmationPending: false)),
                ("gap", .gap(generation: 1, firstReleasedAt: 100.1, triggerDownAt: 100.0, startPhase: .startDispatched)),
                ("lockPending", .lockPending(generation: 1, mode: .dictation, triggerHeld: false, triggerDownAt: 100.0, startPhase: .startDispatched, spaceChordArm: .none, lockSource: "doubleTap: lock")),
                ("toggleActive", .toggle(.active(generation: 1, tapCandidateHeld: false, tapInvalidated: false))),
                ("ending", .ending(generation: 1, mode: .dictation, isToggleSession: false, toggleFinalizing: false, pendingToggleRestart: true, triggerHeld: false, tapCandidateInvalidated: false, deferredGraceEnd: nil))
            ]
            for (name, initialState) in queuedCases {
                var machine = GestureMachineState(config: holdConfig)
                machine.state = initialState
                let (afterQueuedInactive, effects) = GestureStateMachine.reduce(
                    machine,
                    event: .syncRecordingState(isActive: false, isLocked: false, isStartQueued: true),
                    now: 100.2
                )
                XCTAssertEqual(effects, [], name)
                XCTAssertEqual(afterQueuedInactive.state, initialState, name)
            }

            var queuedHold = GestureMachineState(config: holdConfig)
            queuedHold.state = .hold(generation: 1, triggerDownAt: 100.0, startPhase: .startDispatched, holdStartUptime: 100.0, releaseConfirmationPending: false)
            let (afterRejected, rejectedEffects) = GestureStateMachine.reduce(
                queuedHold,
                event: .syncRecordingState(isActive: false, isLocked: false, startRejected: true, isStartQueued: true),
                now: 100.2
            )
            XCTAssertEqual(rejectedEffects, [.markCaptureRejected(generation: 1)])
            XCTAssertEqual(afterRejected.state, .idle(spaceChordArm: .none))
        }

        // 6. Active locked sync (`isLocked: true`) locks .hold, .memo, and .gap in .startCompleted,
        //    and restores .locked from .idle preserving .memo mode after an inactive drop.
        do {
            var completedHold = GestureMachineState(config: holdConfig)
            completedHold.state = .hold(generation: 1, triggerDownAt: 100.0, startPhase: .startCompleted, holdStartUptime: 100.0, releaseConfirmationPending: true)
            let (lockedHold, holdEffects) = GestureStateMachine.reduce(
                completedHold,
                event: .syncRecordingState(isActive: true, isLocked: true),
                now: 100.2
            )
            XCTAssertEqual(holdEffects, [.cancelTimer(.releaseConfirmation(generation: 1))])
            XCTAssertEqual(lockedHold.state, .locked(generation: 1, mode: .dictation, triggerHeld: false, spaceChordArm: .none))

            var completedMemo = GestureMachineState(config: holdConfig)
            completedMemo.state = .memo(generation: 1, triggerDownAt: 100.0, startPhase: .startCompleted, releaseConfirmationPending: false)
            let (lockedMemo, memoEffects) = GestureStateMachine.reduce(
                completedMemo,
                event: .syncRecordingState(isActive: true, isLocked: true),
                now: 100.2
            )
            XCTAssertEqual(memoEffects, [])
            XCTAssertEqual(lockedMemo.state, .locked(generation: 1, mode: .memo, triggerHeld: true, spaceChordArm: .none))

            var completedGap = GestureMachineState(config: GestureConfiguration(mode: .hold, observesFnTrigger: true, doubleTapLockEnabled: true))
            completedGap.state = .gap(generation: 1, firstReleasedAt: 100.1, triggerDownAt: 100.0, startPhase: .startCompleted)
            let (lockedGap, gapEffects) = GestureStateMachine.reduce(
                completedGap,
                event: .syncRecordingState(isActive: true, isLocked: true),
                now: 100.2
            )
            XCTAssertEqual(gapEffects, [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil)])
            XCTAssertEqual(lockedGap.state, .locked(generation: 1, mode: .dictation, triggerHeld: false, spaceChordArm: .none))

            // Inactive drop followed by active locked re-sync preserves .memo mode.
            run(config: holdConfig, steps: [
                Step(at: 100.00, .triggerDown(controlHeld: true), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .memo, triggerUptime: 100.00))]),
                Step(at: 100.02, .spaceDown(), effects: [.cancelTimer(.lockChordGrace), .captureCommand(.lock(generation: 1))]),
                Step(at: 100.04, .spaceUp, effects: []),
                Step(at: 100.06, .triggerUp(bypassReleaseConfirmation: true), effects: []),
                Step(at: 100.08, .syncRecordingState(isActive: true, isLocked: true), effects: []) { state in
                    XCTAssertEqual(state.state, .locked(generation: 1, mode: .memo, triggerHeld: false, spaceChordArm: .none))
                },
                Step(at: 100.10, .syncRecordingState(isActive: false, isLocked: false), effects: []) { state in
                    XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
                    XCTAssertEqual(state.interruptedLockedMode, .memo)
                },
                Step(at: 100.12, .syncRecordingState(isActive: true, isLocked: true), effects: []) { state in
                    XCTAssertEqual(state.state, .locked(generation: 2, mode: .memo, triggerHeld: false, spaceChordArm: .none))
                },
                Step(at: 100.20, .triggerDown(), effects: []),
                Step(at: 100.25, .triggerUp(bypassReleaseConfirmation: true), effects: [.captureCommand(.end(generation: 2, mode: .memo, stopUptime: 100.25, effectiveEndUptime: nil))])
            ])
        }

        // 7. Failed/rejected retired hold start in .ending(pendingToggleRestart: true) emits .markCaptureRejected(gen: 1)
        //    before starting gen 2 for both `startRejected: true` and `isExecutingStart: true, isActive: false`.
        for useStartRejected in [true, false] {
            var ending = GestureMachineState(config: toggleConfig)
            ending.nextGeneration = 1
            ending.pendingToggleTapDownAt = 100.15
            ending.state = .ending(
                generation: 1,
                mode: .dictation,
                isToggleSession: false,
                toggleFinalizing: false,
                pendingToggleRestart: true,
                triggerHeld: false,
                tapCandidateInvalidated: false,
                deferredGraceEnd: nil
            )
            let (next, effects) = GestureStateMachine.reduce(
                ending,
                event: .syncRecordingState(
                    isActive: false,
                    isLocked: false,
                    startRejected: useStartRejected,
                    isExecutingStart: !useStartRejected
                ),
                now: 100.20
            )
            XCTAssertEqual(
                effects,
                [
                    .markCaptureRejected(generation: 1),
                    .captureCommand(.start(generation: 2, mode: .dictation, triggerUptime: 100.15))
                ]
            )
            XCTAssertEqual(next.state, .toggle(.active(generation: 2, tapCandidateHeld: false, tapInvalidated: false)))
        }

        // 8. `isFinishing: true` from .idle in toggle mode enters finalizing .ending and suppresses taps until
        //    finalization completes; `isActive: true` clears `toggleFinalizing`.
        run(config: toggleConfig, steps: [
            Step(at: 100.00, .syncRecordingState(isActive: false, isLocked: false, isFinishing: true), effects: []) { state in
                XCTAssertEqual(
                    state.state,
                    .ending(
                        generation: nil,
                        mode: .dictation,
                        isToggleSession: true,
                        toggleFinalizing: true,
                        pendingToggleRestart: false,
                        triggerHeld: false,
                        tapCandidateInvalidated: false,
                        deferredGraceEnd: nil
                    )
                )
            },
            Step(at: 100.05, .triggerDown(), effects: [.armTimer(.toggleTapRescue)]),
            Step(at: 100.10, .triggerUp(), effects: [.cancelTimer(.toggleTapRescue)]),
            Step(at: 100.12, .syncRecordingState(isActive: true, isLocked: false), effects: []) { state in
                XCTAssertEqual(
                    state.state,
                    .ending(
                        generation: nil,
                        mode: .dictation,
                        isToggleSession: true,
                        toggleFinalizing: false,
                        pendingToggleRestart: false,
                        triggerHeld: false,
                        tapCandidateInvalidated: false,
                        deferredGraceEnd: nil
                    )
                )
            },
            Step(at: 100.14, .syncRecordingState(isActive: false, isLocked: false, isFinishing: true), effects: []),
            Step(at: 100.20, .syncRecordingState(isActive: false, isLocked: false), effects: []) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
            }
        ])
    }

    // MARK: - 13. Reconfigure & setDoubleTapLockEnabled Across All States

    func testReconfigureAndSetDoubleTapLockEnabledAcrossAllStates() {
        let baseConfig = GestureConfiguration(mode: .hold, observesFnTrigger: true, holdToTalkLockEnabled: true, doubleTapLockEnabled: true)
        let toggleConfig = GestureConfiguration(mode: .toggle, observesFnTrigger: true, holdToTalkLockEnabled: true, doubleTapLockEnabled: true)

        // 1. Preserved states under reconfigure: lockPending, locked, lockedStopPending, toggle(.active), ending(isToggleSession: true).
        do {
            var lockPendingState = GestureMachineState(config: baseConfig)
            lockPendingState.state = .lockPending(generation: 1, mode: .dictation, triggerHeld: true, triggerDownAt: 100.0, startPhase: .startDispatched, spaceChordArm: .stopAfterTrigger, lockSource: "doubleTap: lock")
            let (next, effects) = GestureStateMachine.reduce(lockPendingState, event: .reconfigure(toggleConfig), now: 101.0)
            XCTAssertEqual(effects, [.cancelTimer(.lockChordGrace)])
            XCTAssertEqual(next.state, .lockPending(generation: 1, mode: .dictation, triggerHeld: false, triggerDownAt: 100.0, startPhase: .startDispatched, spaceChordArm: .none, lockSource: "doubleTap: lock"))
        }

        do {
            var lockedState = GestureMachineState(config: baseConfig)
            lockedState.state = .locked(generation: 1, mode: .memo, triggerHeld: true, spaceChordArm: .none)
            let (next, effects) = GestureStateMachine.reduce(lockedState, event: .reconfigure(toggleConfig), now: 101.0)
            XCTAssertEqual(effects, [])
            XCTAssertEqual(next.state, .locked(generation: 1, mode: .memo, triggerHeld: false, spaceChordArm: .none))
        }

        do {
            var stopPendingState = GestureMachineState(config: baseConfig)
            stopPendingState.state = .lockedStopPending(generation: 1, mode: .dictation, startPhase: .startCompleted, triggerDownAt: 101.0, wasLockPending: false, originalTriggerDownAt: 100.0)
            let (next, effects) = GestureStateMachine.reduce(stopPendingState, event: .reconfigure(toggleConfig), now: 101.1)
            XCTAssertEqual(effects, [])
            XCTAssertEqual(next.state, .locked(generation: 1, mode: .dictation, triggerHeld: false, spaceChordArm: .none))
        }

        do {
            var toggleActiveState = GestureMachineState(config: toggleConfig)
            toggleActiveState.state = .toggle(.active(generation: 1, tapCandidateHeld: true, tapInvalidated: false))
            let (next, effects) = GestureStateMachine.reduce(toggleActiveState, event: .reconfigure(baseConfig), now: 101.0)
            XCTAssertEqual(effects, [.cancelTimer(.toggleTapRescue)])
            XCTAssertEqual(next.state, .toggle(.active(generation: 1, tapCandidateHeld: false, tapInvalidated: false)))
        }

        do {
            var toggleEndingState = GestureMachineState(config: toggleConfig)
            toggleEndingState.state = .ending(generation: 1, mode: .dictation, isToggleSession: true, toggleFinalizing: false, pendingToggleRestart: true, triggerHeld: true, tapCandidateInvalidated: false, deferredGraceEnd: nil)
            let (next, effects) = GestureStateMachine.reduce(toggleEndingState, event: .reconfigure(baseConfig), now: 101.0)
            XCTAssertEqual(effects, [.cancelTimer(.toggleTapRescue)])
            XCTAssertEqual(next.state, .ending(generation: 1, mode: .dictation, isToggleSession: true, toggleFinalizing: false, pendingToggleRestart: true, triggerHeld: false, tapCandidateInvalidated: false, deferredGraceEnd: nil))
        }

        // 2. Unlocked states end or cancel on reconfigure.
        do {
            var gapState = GestureMachineState(config: baseConfig)
            gapState.state = .gap(generation: 1, firstReleasedAt: 100.10, triggerDownAt: 100.00, startPhase: .startCompleted)
            let (next, effects) = GestureStateMachine.reduce(gapState, event: .reconfigure(toggleConfig), now: 100.15)
            XCTAssertEqual(
                effects,
                [
                    .cancelTimer(.doubleTapGap(generation: 1)),
                    .setDoubleTapWindowDeadline(nil),
                    .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.10, effectiveEndUptime: 100.10))
                ]
            )
            XCTAssertEqual(next.state, .ending(generation: 1, mode: .dictation, isToggleSession: false, toggleFinalizing: false, pendingToggleRestart: false, triggerHeld: false, tapCandidateInvalidated: false, deferredGraceEnd: nil))
        }

        do {
            var graceHoldState = GestureMachineState(config: GestureConfiguration(mode: .hold, observesFnTrigger: true, doubleTapLockEnabled: true, hasCommandShortcut: true))
            graceHoldState.state = .firstDown(generation: 1, triggerDownAt: 100.0, startPhase: .awaitingCommandGrace, holdStartUptime: 100.0)
            let (next, effects) = GestureStateMachine.reduce(graceHoldState, event: .reconfigure(toggleConfig), now: 100.05)
            XCTAssertEqual(effects, [.cancelTimer(.commandGrace(generation: 1))])
            XCTAssertEqual(next.state, .idle(spaceChordArm: .none))
        }

        // 3. Reconfigure differing ONLY in doubleTapLockEnabled delegates to setDoubleTapLockEnabled:
        //    preserves lock, downgrades firstDown/secondDown -> hold, and ends gap.
        do {
            var firstDownState = GestureMachineState(config: baseConfig)
            firstDownState.state = .firstDown(generation: 1, triggerDownAt: 100.0, startPhase: .startCompleted, holdStartUptime: 100.0)
            let disabledConfig = GestureConfiguration(mode: .hold, observesFnTrigger: true, holdToTalkLockEnabled: true, doubleTapLockEnabled: false)
            let (next, effects) = GestureStateMachine.reduce(firstDownState, event: .reconfigure(disabledConfig), now: 100.05)
            XCTAssertEqual(effects, [])
            XCTAssertEqual(next.state, .hold(generation: 1, triggerDownAt: 100.0, startPhase: .startCompleted, holdStartUptime: 100.0, releaseConfirmationPending: false))
            XCTAssertFalse(next.config.doubleTapLockEnabled)
        }

        do {
            var lockedState = GestureMachineState(config: baseConfig)
            lockedState.state = .locked(generation: 1, mode: .dictation, triggerHeld: false, spaceChordArm: .none)
            let (next, effects) = GestureStateMachine.reduce(lockedState, event: .setDoubleTapLockEnabled(false), now: 100.5)
            XCTAssertEqual(effects, [])
            XCTAssertTrue(next.isRecordingLocked)
            XCTAssertFalse(next.config.doubleTapLockEnabled)
        }
    }

    func testTriggerOnlyReconfigureRetiresUnlockedCapturesAndPreservesLockedOrToggleSessions() {
        XCTAssertEqual(GestureConfiguration().triggers, [.fn])
        XCTAssertEqual(GestureConfiguration(mode: .hold, observesFnTrigger: false).triggers, [.rightOption])
        XCTAssertEqual(
            GestureConfiguration(mode: .hold, observesFnTrigger: false, isControlConfiguredAsTrigger: true).triggers,
            [.custom(keyCode: 59)]
        )
        let controlAndFnConfig = GestureConfiguration(triggers: [.custom(keyCode: 62), .fn])
        XCTAssertTrue(controlAndFnConfig.observesFnTrigger)
        XCTAssertTrue(controlAndFnConfig.isControlConfiguredAsTrigger)

        let rightOptionHold = GestureConfiguration(
            triggers: [.rightOption],
            mode: .hold,
            holdToTalkLockEnabled: true,
            doubleTapLockEnabled: true
        )
        let f1Hold = GestureConfiguration(
            triggers: [.custom(keyCode: 122)],
            mode: .hold,
            holdToTalkLockEnabled: true,
            doubleTapLockEnabled: true
        )
        let f2Hold = GestureConfiguration(
            triggers: [.custom(keyCode: 120)],
            mode: .hold,
            holdToTalkLockEnabled: true,
            doubleTapLockEnabled: true
        )
        let rightOptionToggle = GestureConfiguration(triggers: [.rightOption], mode: .toggle)
        let f1Toggle = GestureConfiguration(triggers: [.custom(keyCode: 122)], mode: .toggle)

        // 1. Trigger-only change retires active .hold via .end -> .ending.
        do {
            var holdState = GestureMachineState(config: rightOptionHold)
            holdState.state = .hold(
                generation: 1,
                triggerDownAt: 100.0,
                startPhase: .startCompleted,
                holdStartUptime: 100.0,
                releaseConfirmationPending: false
            )
            let (next, effects) = GestureStateMachine.reduce(holdState, event: .reconfigure(f1Hold), now: 100.40)
            XCTAssertEqual(
                effects,
                [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.40, effectiveEndUptime: nil))]
            )
            XCTAssertEqual(
                next.state,
                .ending(
                    generation: 1,
                    mode: .dictation,
                    isToggleSession: false,
                    toggleFinalizing: false,
                    pendingToggleRestart: false,
                    triggerHeld: false,
                    tapCandidateInvalidated: false,
                    deferredGraceEnd: nil
                )
            )
            XCTAssertEqual(next.config, f1Hold)
        }

        // 2. Trigger-only change between custom keys retires .gap with firstReleasedAt effectiveEndUptime -> .ending.
        do {
            var gapState = GestureMachineState(config: f1Hold)
            gapState.state = .gap(
                generation: 1,
                firstReleasedAt: 100.10,
                triggerDownAt: 100.00,
                startPhase: .startCompleted
            )
            let (next, effects) = GestureStateMachine.reduce(gapState, event: .reconfigure(f2Hold), now: 100.15)
            XCTAssertEqual(
                effects,
                [
                    .cancelTimer(.doubleTapGap(generation: 1)),
                    .setDoubleTapWindowDeadline(nil),
                    .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.10, effectiveEndUptime: 100.10))
                ]
            )
            XCTAssertEqual(
                next.state,
                .ending(
                    generation: 1,
                    mode: .dictation,
                    isToggleSession: false,
                    toggleFinalizing: false,
                    pendingToggleRestart: false,
                    triggerHeld: false,
                    tapCandidateInvalidated: false,
                    deferredGraceEnd: nil
                )
            )
            XCTAssertEqual(next.config, f2Hold)
        }

        // 3. Trigger-only change preserves .lockPending, .locked, and .toggle(.active) while clearing transient input state.
        do {
            var lockPendingState = GestureMachineState(config: rightOptionHold)
            lockPendingState.controlHeld = true
            lockPendingState.nonTriggerModifierHeld = true
            lockPendingState.suppressNextTriggerUp = true
            lockPendingState.spaceKeyDown = true
            lockPendingState.escapeKeyDown = true
            lockPendingState.pendingReleaseUptime = 100.5
            lockPendingState.state = .lockPending(
                generation: 1,
                mode: .dictation,
                triggerHeld: true,
                triggerDownAt: 100.0,
                startPhase: .startDispatched,
                spaceChordArm: .stopAfterTrigger,
                lockSource: "doubleTap: lock"
            )
            let (next, effects) = GestureStateMachine.reduce(lockPendingState, event: .reconfigure(f1Hold), now: 101.0)
            XCTAssertEqual(effects, [.cancelTimer(.lockChordGrace)])
            XCTAssertEqual(
                next.state,
                .lockPending(
                    generation: 1,
                    mode: .dictation,
                    triggerHeld: false,
                    triggerDownAt: 100.0,
                    startPhase: .startDispatched,
                    spaceChordArm: .none,
                    lockSource: "doubleTap: lock"
                )
            )
            XCTAssertEqual(next.config, f1Hold)
            XCTAssertFalse(next.controlHeld)
            XCTAssertFalse(next.nonTriggerModifierHeld)
            XCTAssertFalse(next.suppressNextTriggerUp)
            XCTAssertFalse(next.spaceKeyDown)
            XCTAssertFalse(next.escapeKeyDown)
            XCTAssertNil(next.pendingReleaseUptime)
        }

        do {
            var lockedState = GestureMachineState(config: f1Hold)
            lockedState.controlHeld = true
            lockedState.nonTriggerModifierHeld = true
            lockedState.suppressNextTriggerUp = true
            lockedState.spaceKeyDown = true
            lockedState.escapeKeyDown = true
            lockedState.pendingReleaseUptime = 100.5
            lockedState.state = .locked(generation: 1, mode: .memo, triggerHeld: true, spaceChordArm: .none)
            let (next, effects) = GestureStateMachine.reduce(lockedState, event: .reconfigure(f2Hold), now: 101.0)
            XCTAssertEqual(effects, [])
            XCTAssertEqual(next.state, .locked(generation: 1, mode: .memo, triggerHeld: false, spaceChordArm: .none))
            XCTAssertEqual(next.config, f2Hold)
            XCTAssertFalse(next.controlHeld)
            XCTAssertFalse(next.nonTriggerModifierHeld)
            XCTAssertFalse(next.suppressNextTriggerUp)
            XCTAssertFalse(next.spaceKeyDown)
            XCTAssertFalse(next.escapeKeyDown)
            XCTAssertNil(next.pendingReleaseUptime)
        }

        do {
            var toggleActiveState = GestureMachineState(config: rightOptionToggle)
            toggleActiveState.controlHeld = true
            toggleActiveState.nonTriggerModifierHeld = true
            toggleActiveState.suppressNextTriggerUp = true
            toggleActiveState.spaceKeyDown = true
            toggleActiveState.escapeKeyDown = true
            toggleActiveState.pendingReleaseUptime = 100.5
            toggleActiveState.state = .toggle(.active(generation: 1, tapCandidateHeld: true, tapInvalidated: true))
            let (next, effects) = GestureStateMachine.reduce(toggleActiveState, event: .reconfigure(f1Toggle), now: 101.0)
            XCTAssertEqual(effects, [.cancelTimer(.toggleTapRescue)])
            XCTAssertEqual(next.state, .toggle(.active(generation: 1, tapCandidateHeld: false, tapInvalidated: false)))
            XCTAssertEqual(next.config, f1Toggle)
            XCTAssertFalse(next.controlHeld)
            XCTAssertFalse(next.nonTriggerModifierHeld)
            XCTAssertFalse(next.suppressNextTriggerUp)
            XCTAssertFalse(next.spaceKeyDown)
            XCTAssertFalse(next.escapeKeyDown)
            XCTAssertNil(next.pendingReleaseUptime)
        }

        // 4. Trigger-only change transitions .lockedStopPending back to .lockPending / .locked, clearing triggerHeld.
        do {
            var stopPendingFromLockPending = GestureMachineState(config: rightOptionHold)
            stopPendingFromLockPending.state = .lockedStopPending(
                generation: 1,
                mode: .dictation,
                startPhase: .startDispatched,
                triggerDownAt: 101.0,
                wasLockPending: true,
                originalTriggerDownAt: 100.0
            )
            let (next, effects) = GestureStateMachine.reduce(stopPendingFromLockPending, event: .reconfigure(f1Hold), now: 101.1)
            XCTAssertEqual(effects, [])
            XCTAssertEqual(
                next.state,
                .lockPending(
                    generation: 1,
                    mode: .dictation,
                    triggerHeld: false,
                    triggerDownAt: 100.0,
                    startPhase: .startDispatched,
                    spaceChordArm: .none,
                    lockSource: "spaceChord: lock"
                )
            )
            XCTAssertFalse(next.isTriggerHeld)
            XCTAssertEqual(next.config, f1Hold)
        }

        do {
            var stopPendingFromLocked = GestureMachineState(config: f1Hold)
            stopPendingFromLocked.state = .lockedStopPending(
                generation: 1,
                mode: .dictation,
                startPhase: .startCompleted,
                triggerDownAt: 101.0,
                wasLockPending: false,
                originalTriggerDownAt: 100.0
            )
            let (next, effects) = GestureStateMachine.reduce(stopPendingFromLocked, event: .reconfigure(f2Hold), now: 101.1)
            XCTAssertEqual(effects, [])
            XCTAssertEqual(next.state, .locked(generation: 1, mode: .dictation, triggerHeld: false, spaceChordArm: .none))
            XCTAssertFalse(next.isTriggerHeld)
            XCTAssertEqual(next.config, f2Hold)
        }
    }

    func testBypassReleaseConfirmationEndsImmediatelyAndTriggerUpPreservesSpaceKeyDown() {
        let fnHoldConfig = GestureConfiguration(
            mode: .hold,
            observesFnTrigger: true,
            holdToTalkLockEnabled: true,
            doubleTapLockEnabled: false
        )

        // 1. bypassReleaseConfirmation: true skips the 60ms release confirmation even when isPhysicallyPressed is true.
        do {
            var state = GestureMachineState(config: fnHoldConfig)
            let effectsDown = run(
                &state,
                at: 100.0,
                event: .triggerDown(controlHeld: false, nonTriggerModifierHeld: false)
            )
            XCTAssertEqual(
                effectsDown,
                [.prepareCapture(uptime: 100.0), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.0))]
            )
            _ = run(&state, at: 100.01, event: .captureStartCompleted(generation: 1))

            let effectsUp = run(
                &state,
                at: 100.30,
                event: .triggerUp(isPhysicallyPressed: true, bypassReleaseConfirmation: true)
            )
            XCTAssertEqual(
                effectsUp,
                [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.30, effectiveEndUptime: nil))]
            )
        }

        // 2. triggerUp while Space stays held preserves spaceKeyDown; stop-arming Space press after triggerUp arms lockChordGrace on spaceUp.
        do {
            var state = GestureMachineState(config: fnHoldConfig)
            _ = run(&state, at: 100.0, event: .triggerDown())
            _ = run(&state, at: 100.01, event: .captureStartCompleted(generation: 1))
            _ = run(&state, at: 100.10, event: .spaceDown(isTriggerPhysicallyPressed: true))
            XCTAssertTrue(state.spaceKeyDown)

            _ = run(&state, at: 100.15, event: .triggerUp())
            XCTAssertTrue(state.spaceKeyDown)

            let spaceUpEffects = run(&state, at: 100.20, event: .spaceUp)
            XCTAssertFalse(state.spaceKeyDown)
            XCTAssertEqual(spaceUpEffects, [])

            _ = run(&state, at: 100.30, event: .spaceDown(isTriggerPhysicallyPressed: false))
            XCTAssertTrue(state.spaceKeyDown)
            let stopArmUpEffects = run(&state, at: 100.35, event: .spaceUp)
            XCTAssertFalse(state.spaceKeyDown)
            XCTAssertEqual(stopArmUpEffects, [.armTimer(.lockChordGrace)])
        }

        // 3. fn+Shift command chord cancels .commandGrace in .ending(deferredGraceEnd) and released .lockPending.
        do {
            let fnCmdConfig = GestureConfiguration(
                mode: .hold,
                observesFnTrigger: true,
                holdToTalkLockEnabled: true,
                doubleTapLockEnabled: false,
                hasCommandShortcut: true
            )
            var deferredState = GestureMachineState(config: fnCmdConfig)
            _ = run(&deferredState, at: 100.00, event: .triggerDown())
            _ = run(&deferredState, at: 100.04, event: .triggerUp(bypassReleaseConfirmation: true))
            XCTAssertFalse(deferredState.isTriggerHeld)
            let cmdEffects = run(&deferredState, at: 100.06, event: .commandChordChanged(functionDown: true, shiftDown: true))
            XCTAssertEqual(cmdEffects, [.cancelTimer(.commandGrace(generation: 1)), .startOrToggleCommand])
            XCTAssertEqual(deferredState.state, .command)

            var lockPendingReleased = GestureMachineState(config: fnCmdConfig)
            _ = run(&lockPendingReleased, at: 100.00, event: .spaceDown())
            _ = run(&lockPendingReleased, at: 100.02, event: .triggerDown())
            _ = run(&lockPendingReleased, at: 100.04, event: .triggerUp(bypassReleaseConfirmation: true))
            let lpCmdEffects = run(&lockPendingReleased, at: 100.06, event: .commandChordChanged(functionDown: true, shiftDown: true))
            XCTAssertEqual(lpCmdEffects, [.cancelTimer(.commandGrace(generation: 1)), .startOrToggleCommand])
            XCTAssertEqual(lockPendingReleased.state, .command)
        }
    }

    func testSetHasCommandShortcutAndNoteTriggerHoldEvents() {
        var state = GestureMachineState(
            config: GestureConfiguration(mode: .hold, observesFnTrigger: true, hasCommandShortcut: false)
        )

        let enableEffects = run(&state, at: 100.00, event: .setHasCommandShortcut(true))
        XCTAssertEqual(enableEffects, [])
        XCTAssertTrue(state.config.hasCommandShortcut)
        XCTAssertEqual(state.state, .idle(spaceChordArm: .none))

        let triggerEffects = run(&state, at: 100.05, event: .triggerDown())
        XCTAssertEqual(
            triggerEffects,
            [.prepareCapture(uptime: 100.05), .armTimer(.commandGrace(generation: 1))]
        )

        let holdNoteEffects = run(&state, at: 100.10, event: .noteTriggerHold(source: "hid"))
        XCTAssertEqual(holdNoteEffects, [])
        XCTAssertEqual(state.lastTriggerSource, "hid: hold")
        XCTAssertEqual(
            state.state,
            .hold(
                generation: 1,
                triggerDownAt: 100.05,
                startPhase: .awaitingCommandGrace,
                holdStartUptime: 100.05,
                releaseConfirmationPending: false
            )
        )

        let disableEffects = run(&state, at: 100.15, event: .setHasCommandShortcut(false))
        XCTAssertEqual(disableEffects, [])
        XCTAssertFalse(state.config.hasCommandShortcut)
    }

    func testDoubleTapSecondHoldThresholdLocksUpTo450msAndEndsAbove450ms() {
        for observesFn in [false, true] {
            let config = GestureConfiguration(mode: .hold, observesFnTrigger: observesFn, doubleTapLockEnabled: true)

            // 1. Tap 1 (0.35s), gap (0.50s), Tap 2 (0.40s <= 0.45s) locks and records doubleTapLockedAtUptime.
            run(config: config, steps: [
                Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
                Step(at: 100.01, .syncRecordingState(isActive: true, isLocked: false), effects: []),
                Step(at: 100.35, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.85), .armTimer(.doubleTapGap(generation: 1))]),
                Step(at: 100.85, .triggerDown(), effects: [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil)]),
                Step(at: 101.25, .triggerUp(), effects: [.captureCommand(.lock(generation: 1))]) { state in
                    XCTAssertTrue(state.isRecordingLocked)
                    XCTAssertEqual(state.doubleTapLockedAtUptime, 101.25)
                }
            ])

            // 1b. Exact 0.45s Tap 2 boundary at small uptime (0.65 - 0.20 == 0.45 in IEEE 754 binary64).
            run(config: config, steps: [
                Step(at: 0.00, .triggerDown(), effects: [.prepareCapture(uptime: 0.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 0.00))]),
                Step(at: 0.01, .syncRecordingState(isActive: true, isLocked: false), effects: []),
                Step(at: 0.10, .triggerUp(), effects: [.setDoubleTapWindowDeadline(0.60), .armTimer(.doubleTapGap(generation: 1))]),
                Step(at: 0.20, .triggerDown(), effects: [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil)]),
                Step(at: 0.65, .triggerUp(), effects: [.captureCommand(.lock(generation: 1))]) { state in
                    XCTAssertTrue(state.isRecordingLocked)
                    XCTAssertEqual(state.doubleTapLockedAtUptime, 0.65)
                }
            ])

            // 2. Tap 1 (0.35s), gap (0.50s), Tap 2 (0.46s > 0.45s) stays unlocked and ends cleanly without locking.
            var steps: [Step] = [
                Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
                Step(at: 100.01, .syncRecordingState(isActive: true, isLocked: false), effects: []),
                Step(at: 100.35, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.85), .armTimer(.doubleTapGap(generation: 1))]),
                Step(at: 100.85, .triggerDown(), effects: [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil)])
            ]
            if observesFn {
                steps.append(Step(at: 101.31, .triggerUp(isPhysicallyPressed: false), effects: [.armTimer(.releaseConfirmation(generation: 1))]) { state in
                    XCTAssertFalse(state.isRecordingLocked)
                    XCTAssertNil(state.doubleTapLockedAtUptime)
                })
                steps.append(Step(
                    at: 101.37,
                    .timerExpired(.releaseConfirmation(generation: 1), isTriggerPhysicallyPressed: false),
                    effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 101.31, effectiveEndUptime: nil))]
                ))
            } else {
                steps.append(Step(
                    at: 101.31,
                    .triggerUp(),
                    effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 101.31, effectiveEndUptime: nil))]
                ) { state in
                    XCTAssertFalse(state.isRecordingLocked)
                    XCTAssertNil(state.doubleTapLockedAtUptime)
                })
            }
            run(config: config, steps: steps)
        }
    }

    func testDoubleTapPostLockBounceGuardAndImmediateChordOrEscape() {
        let config = GestureConfiguration(mode: .hold, observesFnTrigger: true, holdToTalkLockEnabled: true, doubleTapLockEnabled: true)

        // 1. In .locked after double-tap lock, plain triggerDown < 0.20s is ignored as bounce (keeping triggerHeld: true for immediate Space stop),
        //    plain bounce release keeps lock, Escape cancels immediately, and Tap 3 at >= 0.20s stops cleanly.
        run(config: config, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.01, .syncRecordingState(isActive: true, isLocked: false), effects: []),
            Step(at: 100.08, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.58), .armTimer(.doubleTapGap(generation: 1))]),
            Step(at: 100.16, .triggerDown(), effects: [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil)]),
            Step(at: 100.24, .triggerUp(), effects: [.captureCommand(.lock(generation: 1))]) { state in
                XCTAssertEqual(state.doubleTapLockedAtUptime, 100.24)
            },
            Step(at: 100.25, .syncRecordingState(isActive: true, isLocked: true), effects: []) { state in
                XCTAssertEqual(state.state, .locked(generation: 1, mode: .dictation, triggerHeld: false, spaceChordArm: .none))
            },
            // Bounce within 0.20s: down sets triggerHeld=true, up resets triggerHeld=false without stopping.
            Step(at: 100.34, .triggerDown(), effects: []) { state in
                XCTAssertEqual(state.lastTriggerSource, "doubleTap: postLockBounceIgnored")
                XCTAssertEqual(state.state, .locked(generation: 1, mode: .dictation, triggerHeld: true, spaceChordArm: .none))
            },
            Step(at: 100.39, .triggerUp(), effects: []) { state in
                XCTAssertEqual(state.state, .locked(generation: 1, mode: .dictation, triggerHeld: false, spaceChordArm: .none))
                XCTAssertTrue(state.isRecordingLocked)
            },
            // Tap 3 at >= 0.20s stops cleanly.
            Step(at: 100.44, .triggerDown(), effects: []) { state in
                XCTAssertEqual(state.lastTriggerSource, "lockedTrigger: stopPending")
            },
            Step(at: 100.50, .triggerUp(), effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.50, effectiveEndUptime: nil))]) { state in
                XCTAssertNil(state.doubleTapLockedAtUptime)
            }
        ])

        // 2. Immediate Space chord inside < 0.20s stops immediately even if bounce triggerDown arrived first.
        run(config: config, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.01, .syncRecordingState(isActive: true, isLocked: false), effects: []),
            Step(at: 100.08, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.58), .armTimer(.doubleTapGap(generation: 1))]),
            Step(at: 100.16, .triggerDown(), effects: [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil)]),
            Step(at: 100.24, .triggerUp(), effects: [.captureCommand(.lock(generation: 1))]),
            Step(at: 100.25, .syncRecordingState(isActive: true, isLocked: true), effects: []),
            Step(at: 100.29, .triggerDown(), effects: []) { state in
                XCTAssertEqual(state.lastTriggerSource, "doubleTap: postLockBounceIgnored")
                XCTAssertEqual(state.state, .locked(generation: 1, mode: .dictation, triggerHeld: true, spaceChordArm: .none))
            },
            Step(at: 100.30, .spaceDown(), effects: [.cancelTimer(.lockChordGrace), .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.30, effectiveEndUptime: nil))]) { state in
                XCTAssertFalse(state.isRecordingLocked)
                XCTAssertTrue(state.suppressNextTriggerUp)
                XCTAssertNil(state.doubleTapLockedAtUptime)
            }
        ])

        // 3. Immediate Escape inside < 0.20s cancels immediately.
        run(config: config, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.08, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.58), .armTimer(.doubleTapGap(generation: 1))]),
            Step(at: 100.16, .triggerDown(), effects: [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil)]),
            Step(at: 100.24, .triggerUp(), effects: [.captureCommand(.lock(generation: 1))]),
            Step(at: 100.29, .escapeDown, effects: [.setDoubleTapWindowDeadline(nil), .cancelCaptureQueue, .cancelActiveInteraction]) { state in
                XCTAssertEqual(state.state, .idle(spaceChordArm: .none))
                XCTAssertNil(state.doubleTapLockedAtUptime)
            }
        ])

        // 4. .lockPending also enforces the 0.20s bounce guard on plain bounce while allowing immediate Space stop.
        run(config: config, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.08, .triggerUp(), effects: [.setDoubleTapWindowDeadline(100.58), .armTimer(.doubleTapGap(generation: 1))]),
            Step(at: 100.16, .triggerDown(), effects: [.cancelTimer(.doubleTapGap(generation: 1)), .setDoubleTapWindowDeadline(nil)]),
            Step(at: 100.24, .triggerUp(), effects: [.captureCommand(.lock(generation: 1))]),
            Step(at: 100.34, .triggerDown(), effects: []) { state in
                XCTAssertEqual(state.lastTriggerSource, "doubleTap: postLockBounceIgnored")
                XCTAssertTrue(state.isRecordingLocked)
            },
            Step(at: 100.35, .triggerUp(), effects: []) { state in
                XCTAssertTrue(state.isRecordingLocked)
            },
            Step(at: 100.36, .triggerDown(), effects: []),
            Step(at: 100.37, .spaceDown(), effects: [.cancelTimer(.lockChordGrace), .captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.37, effectiveEndUptime: nil))]) { state in
                XCTAssertFalse(state.isRecordingLocked)
            }
        ])

        // 5. Contrast: Space-chord lock leaves doubleTapLockedAtUptime == nil, so Tap 3 at +0.05s stops immediately.
        run(config: config, steps: [
            Step(at: 100.00, .triggerDown(), effects: [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))]),
            Step(at: 100.05, .spaceDown(), effects: [.cancelTimer(.lockChordGrace), .captureCommand(.lock(generation: 1))]),
            Step(at: 100.10, .spaceUp, effects: []),
            Step(at: 100.15, .triggerUp(bypassReleaseConfirmation: true), effects: []) { state in
                XCTAssertNil(state.doubleTapLockedAtUptime)
            },
            Step(at: 100.20, .triggerDown(), effects: []) { state in
                XCTAssertEqual(state.lastTriggerSource, "lockedTrigger: stopPending")
            },
            Step(at: 100.25, .triggerUp(), effects: [.captureCommand(.end(generation: 1, mode: .dictation, stopUptime: 100.25, effectiveEndUptime: nil))])
        ])
    }

    func testObservesCommandTriggerDefaultsAcrossTriggers() {
        for trigger in [HotkeyTrigger.fn, .rightOption, .custom(keyCode: 122)] {
            let cfg = GestureConfiguration(triggers: [trigger], mode: .hold, hasCommandShortcut: true)
            XCTAssertTrue(cfg.observesCommandTrigger, "Expected \(trigger) to observe command trigger")
            var state = GestureMachineState(config: cfg)
            let effects = run(&state, at: 100.00, event: .triggerDown())
            XCTAssertEqual(effects, [.prepareCapture(uptime: 100.00), .armTimer(.commandGrace(generation: 1))], "\(trigger)")
        }

        for shiftCode in [UInt16(56), UInt16(60)] {
            let cfg = GestureConfiguration(triggers: [.custom(keyCode: shiftCode)], mode: .hold, hasCommandShortcut: true)
            XCTAssertFalse(cfg.observesCommandTrigger, "Expected Shift keyCode \(shiftCode) not to observe command trigger")
            var state = GestureMachineState(config: cfg)
            let downEffects = run(&state, at: 100.00, event: .triggerDown())
            XCTAssertEqual(downEffects, [.prepareCapture(uptime: 100.00), .captureCommand(.start(generation: 1, mode: .dictation, triggerUptime: 100.00))], "\(shiftCode)")
            let chordEffects = run(&state, at: 100.05, event: .commandChordChanged(triggerDown: false, shiftDown: true))
            XCTAssertEqual(chordEffects, [], "\(shiftCode)")
        }
    }
}

private extension GestureConfiguration {
    func withMode(_ mode: HotkeyMode, holdToTalkLockEnabled: Bool) -> GestureConfiguration {
        GestureConfiguration(
            triggers: triggers,
            mode: mode,
            observesFnTrigger: observesFnTrigger,
            observesCommandTrigger: observesCommandTrigger,
            holdToTalkLockEnabled: holdToTalkLockEnabled,
            doubleTapLockEnabled: doubleTapLockEnabled,
            hasCommandShortcut: hasCommandShortcut,
            isControlConfiguredAsTrigger: isControlConfiguredAsTrigger
        )
    }
}
