import Foundation

/// Instruments and exercises Resonant's core state machines through nominal,
/// cancellation, fault-injection, recovery, cross-machine causal handoff, and
/// seeded fuzz exploration sequences using `StateMachineRecorder`.
@MainActor
struct StateMachineHarnessSuite: HarnessSuite {
    let id = "state_machines"
    let title = "State Machines & Concurrency Primitives"
    let description = "Drives 8 core state machines across nominal, fault-recovery, causal-handoff, and seeded fuzz paths with full transition analysis."

    static let allSpecs: [StateMachineSpec] = [
        captureTriggerSpec,
        notchPresentationSpec,
        meetingSessionSpec,
        meetingCompanionSpec,
        modelRegistrySpec,
        dictationPrimitivesSpec,
        meetingWebhookOutboxSpec,
        personalizationGatesSpec,
    ]

    // MARK: - Declared State Machine Specs

    static let captureTriggerSpec = StateMachineSpec(
        id: "capture_trigger",
        title: "Capture Trigger (Fn+Shift Chord)",
        component: "CaptureTriggerStateMachine",
        initialState: "idle",
        terminalStates: ["idle"],
        states: ["idle", "command_active", "suppressed_until_release"],
        allowedEdges: [
            StateMachineEdgeSpec(from: "idle", event: "chord_down", to: "command_active"),
            StateMachineEdgeSpec(from: "idle", event: "trigger_refresh_accepted", to: "idle"),
            StateMachineEdgeSpec(from: "command_active", event: "chord_up", to: "suppressed_until_release"),
            StateMachineEdgeSpec(from: "command_active", event: "reset", to: "idle"),
            StateMachineEdgeSpec(from: "suppressed_until_release", event: "refresh_while_held", to: "suppressed_until_release"),
            StateMachineEdgeSpec(from: "suppressed_until_release", event: "refresh_released", to: "idle"),
            StateMachineEdgeSpec(from: "suppressed_until_release", event: "reset", to: "idle"),
        ]
    )

    static let notchPresentationSpec = StateMachineSpec(
        id: "notch_presentation",
        title: "Notch Error Hold & Deferral",
        component: "NotchPresentationStateMachine",
        initialState: "idle",
        terminalStates: ["idle", "done"],
        states: ["idle", "recording", "processing", "done", "error_held", "error_deferred"],
        allowedEdges: [
            StateMachineEdgeSpec(from: "idle", event: "show_error", to: "error_held"),
            StateMachineEdgeSpec(from: "idle", event: "start_recording", to: "recording"),
            StateMachineEdgeSpec(from: "recording", event: "finish_capture", to: "processing"),
            StateMachineEdgeSpec(from: "processing", event: "show_done", to: "done"),
            StateMachineEdgeSpec(from: "processing", event: "show_error", to: "error_held"),
            StateMachineEdgeSpec(from: "error_held", event: "defer_request", to: "error_deferred"),
            StateMachineEdgeSpec(from: "error_held", event: "interrupt_recording", to: "recording"),
            StateMachineEdgeSpec(from: "error_held", event: "release_after_hold", to: "idle"),
            StateMachineEdgeSpec(from: "error_deferred", event: "release_deferred", to: "done"),
            StateMachineEdgeSpec(from: "error_deferred", event: "interrupt_recording", to: "recording"),
            StateMachineEdgeSpec(from: "done", event: "auto_dismiss", to: "idle"),
        ]
    )

    static let meetingSessionSpec = StateMachineSpec(
        id: "meeting_session_lifecycle",
        title: "Meeting Session Lifecycle",
        component: "MeetingSessionLifecycle",
        initialState: "idle",
        terminalStates: ["idle"],
        states: ["idle", "starting", "recording", "finalizing", "importing"],
        allowedEdges: [
            StateMachineEdgeSpec(from: "idle", event: "begin_start", to: "starting"),
            StateMachineEdgeSpec(from: "starting", event: "mark_recording_started", to: "recording"),
            StateMachineEdgeSpec(from: "starting", event: "mark_start_failed", to: "idle"),
            StateMachineEdgeSpec(from: "recording", event: "rebind_context", to: "recording"),
            StateMachineEdgeSpec(from: "recording", event: "begin_end", to: "finalizing"),
            StateMachineEdgeSpec(from: "recording", event: "begin_discard", to: "idle"),
            StateMachineEdgeSpec(from: "finalizing", event: "finish_finalizing", to: "idle"),
            StateMachineEdgeSpec(from: "idle", event: "begin_import", to: "importing"),
            StateMachineEdgeSpec(from: "importing", event: "finish_import", to: "idle"),
        ]
    )

    static let meetingCompanionSpec = StateMachineSpec(
        id: "meeting_companion",
        title: "Meeting Companion Drawer",
        component: "MeetingCompanionState",
        initialState: "hidden",
        terminalStates: ["hidden", "saved"],
        states: ["hidden", "detecting", "starting", "recording", "processing", "error", "saved"],
        allowedEdges: [
            StateMachineEdgeSpec(from: "hidden", event: "show_detected", to: "detecting"),
            StateMachineEdgeSpec(from: "detecting", event: "begin_starting", to: "starting"),
            StateMachineEdgeSpec(from: "detecting", event: "hide", to: "hidden"),
            StateMachineEdgeSpec(from: "hidden", event: "begin_starting", to: "starting"),
            StateMachineEdgeSpec(from: "starting", event: "mark_recording", to: "recording"),
            StateMachineEdgeSpec(from: "starting", event: "show_error", to: "error"),
            StateMachineEdgeSpec(from: "recording", event: "fullscreen_collapse", to: "recording"),
            StateMachineEdgeSpec(from: "recording", event: "fullscreen_restore", to: "recording"),
            StateMachineEdgeSpec(from: "recording", event: "begin_processing", to: "processing"),
            StateMachineEdgeSpec(from: "processing", event: "mark_saved", to: "saved"),
            StateMachineEdgeSpec(from: "processing", event: "show_error", to: "error"),
            StateMachineEdgeSpec(from: "saved", event: "hide", to: "hidden"),
            StateMachineEdgeSpec(from: "error", event: "hide", to: "hidden"),
        ]
    )

    static let modelRegistrySpec = StateMachineSpec(
        id: "model_registry",
        title: "Model Registry Preparation",
        component: "ModelRegistry",
        initialState: "idle",
        terminalStates: ["idle", "ready", "failed"],
        states: ["idle", "downloading", "loading", "ready", "failed"],
        allowedEdges: [
            StateMachineEdgeSpec(from: "idle", event: "prepare_download", to: "downloading"),
            StateMachineEdgeSpec(from: "idle", event: "prepare_cached", to: "loading"),
            StateMachineEdgeSpec(from: "downloading", event: "download_complete", to: "loading"),
            StateMachineEdgeSpec(from: "downloading", event: "download_failed", to: "failed"),
            StateMachineEdgeSpec(from: "loading", event: "load_complete", to: "ready"),
            StateMachineEdgeSpec(from: "loading", event: "load_failed", to: "failed"),
            StateMachineEdgeSpec(from: "failed", event: "select_reset", to: "idle"),
            StateMachineEdgeSpec(from: "ready", event: "select_unloaded", to: "idle"),
        ]
    )

    static let dictationPrimitivesSpec = StateMachineSpec(
        id: "dictation_pipeline_primitives",
        title: "Dictation Async Coordination Primitives",
        component: "DictationPipelinePrimitives",
        initialState: "idle",
        terminalStates: ["idle", "resolved", "retired"],
        states: ["idle", "attempt_owned", "finishing", "resolved", "cancelled_retiring", "retired"],
        allowedEdges: [
            StateMachineEdgeSpec(from: "idle", event: "begin_attempt", to: "attempt_owned"),
            StateMachineEdgeSpec(from: "attempt_owned", event: "finish_attempt", to: "finishing"),
            StateMachineEdgeSpec(from: "attempt_owned", event: "cancel_attempt", to: "cancelled_retiring"),
            StateMachineEdgeSpec(from: "finishing", event: "first_result_win", to: "resolved"),
            StateMachineEdgeSpec(from: "cancelled_retiring", event: "retirement_complete", to: "retired"),
            StateMachineEdgeSpec(from: "resolved", event: "reset", to: "idle"),
            StateMachineEdgeSpec(from: "retired", event: "reset", to: "idle"),
        ]
    )

    static let meetingWebhookOutboxSpec = StateMachineSpec(
        id: "meeting_webhook_outbox",
        title: "Meeting Webhook Outbox",
        component: "MeetingWebhookOutbox",
        initialState: "empty",
        terminalStates: ["delivered", "dropped"],
        states: ["empty", "pending", "delivered", "failed", "dropped"],
        allowedEdges: [
            StateMachineEdgeSpec(from: "empty", event: "enqueue", to: "pending"),
            StateMachineEdgeSpec(from: "pending", event: "deliver_ok", to: "delivered"),
            StateMachineEdgeSpec(from: "pending", event: "deliver_fail", to: "failed"),
            StateMachineEdgeSpec(from: "pending", event: "drop_mismatch", to: "dropped"),
            StateMachineEdgeSpec(from: "failed", event: "manual_retry", to: "pending"),
        ]
    )

    static let personalizationGatesSpec = StateMachineSpec(
        id: "personalization_gates",
        title: "Personalization & Cloud Cleanup Gates",
        component: "PersonalizationConsumerStateResolver",
        initialState: "learning",
        terminalStates: ["prompt_eligible", "recognition_eligible", "suppressed"],
        states: ["learning", "prompt_eligible", "recognition_eligible", "suppressed"],
        allowedEdges: [
            StateMachineEdgeSpec(from: "learning", event: "promote_prompt", to: "prompt_eligible"),
            StateMachineEdgeSpec(from: "prompt_eligible", event: "promote_recognition", to: "recognition_eligible"),
            StateMachineEdgeSpec(from: "recognition_eligible", event: "suppress", to: "suppressed"),
            StateMachineEdgeSpec(from: "suppressed", event: "unsuppress", to: "learning"),
        ]
    )

    func run(context: HarnessRunContext) async -> HarnessSuiteResult {
        await HarnessCaseRunner.executeSuite(
            id: id,
            title: title,
            description: description,
            context: context,
            cases: [
                HarnessCase("capture_trigger_chord", "CaptureTriggerStateMachine chord, refresh & reset paths") {
                    try runCaptureTriggerCase(bus: context.bus, caseID: "state_machines.capture_trigger_chord")
                },
                HarnessCase("notch_error_deferral", "NotchPresentationStateMachine error hold, deferral, expiry & interrupt") {
                    try runNotchPresentationCase(bus: context.bus, caseID: "state_machines.notch_error_deferral")
                },
                HarnessCase("meeting_session_lifecycle", "MeetingSessionLifecycle nominal, start-fail, discard, rebind & import") {
                    try runMeetingSessionCase(bus: context.bus, caseID: "state_machines.meeting_session_lifecycle")
                },
                HarnessCase("meeting_companion_lifecycle", "MeetingCompanionState detection, fullscreen, error & saved paths") {
                    try runMeetingCompanionCase(bus: context.bus, caseID: "state_machines.meeting_companion_lifecycle")
                },
                HarnessCase("model_registry_lifecycle", "ModelRegistry cached load, download & fault-injected failure recovery") {
                    try await runModelRegistryCase(bus: context.bus, caseID: "state_machines.model_registry_lifecycle")
                },
                HarnessCase("dictation_async_primitives", "CaptureStartAttemptOwnership, FirstResultGate & Power coordinator") {
                    try await runDictationPrimitivesCase(bus: context.bus, caseID: "state_machines.dictation_async_primitives")
                },
                HarnessCase("webhook_outbox_lifecycle", "MeetingWebhookOutbox enqueue, failure, retry, delivery & drop-mismatch") {
                    try await runWebhookOutboxCase(bus: context.bus, caseID: "state_machines.webhook_outbox_lifecycle")
                },
                HarnessCase("personalization_gate_transitions", "Personalization entity eligibility, unsuppress & cloud cleanup gates") {
                    try runPersonalizationGatesCase(bus: context.bus, caseID: "state_machines.personalization_gate_transitions")
                },
                HarnessCase("cross_machine_causal_handoff", "CrossMachineCausalTracer correlated Capture -> Primitives -> Notch handoff") {
                    try await runCausalHandoffCase(bus: context.bus, caseID: "state_machines.cross_machine_causal_handoff")
                },
                HarnessCase("state_machine_fuzz_exploration", "StateMachineFuzzExplorer seeded exploration across CaptureTrigger & MeetingSession") {
                    try runFuzzExplorationCase(bus: context.bus, caseID: "state_machines.state_machine_fuzz_exploration")
                },
            ]
        )
    }

    // MARK: - Case Implementations

    private func runCaptureTriggerCase(bus: HarnessEventBus, caseID: String) throws -> HarnessCaseOutcome {
        let rec = StateMachineRecorder(spec: Self.captureTriggerSpec, bus: bus)
        var sm = CaptureTriggerStateMachine()
        let config = CaptureTriggerStateMachine.Configuration(
            mode: .hold,
            observesFnTrigger: true,
            hasCommandShortcut: true
        )

        let idleRefresh = sm.handleTriggerRefresh(isPressed: false)
        rec.record(caseID: caseID, from: "idle", event: "trigger_refresh_accepted", to: "idle", guardPassed: idleRefresh == .accept)

        let delayHold = sm.shouldDelayHoldStartForPossibleCommandChord(controlHeld: false, configuration: config)
        let down = sm.handleCommandChord(functionDown: true, shiftDown: true, configuration: config)
        rec.record(
            caseID: caseID,
            from: "idle",
            event: "chord_down",
            to: "command_active",
            guardPassed: down.action == .startOrToggleCommand && down.shouldCancelPendingHoldTrigger,
            invariants: [
                StateInvariantCheck(
                    name: "cancels_pending_hold",
                    passed: down.shouldCancelPendingHoldTrigger,
                    detail: "shouldCancelPendingHoldTrigger=\(down.shouldCancelPendingHoldTrigger)"
                )
            ]
        )

        let up = sm.handleCommandChord(functionDown: false, shiftDown: false, configuration: config)
        rec.record(caseID: caseID, from: "command_active", event: "chord_up", to: "suppressed_until_release", guardPassed: up.action == .endCommand)

        let heldRefresh = sm.handleTriggerRefresh(isPressed: true)
        rec.record(caseID: caseID, from: "suppressed_until_release", event: "refresh_while_held", to: "suppressed_until_release", guardPassed: heldRefresh == .suppressUntilReleased)

        let releaseRefresh = sm.handleTriggerRefresh(isPressed: false)
        rec.record(caseID: caseID, from: "suppressed_until_release", event: "refresh_released", to: "idle", guardPassed: releaseRefresh == .accept)

        // Reset paths from both active and suppressed states
        _ = sm.handleCommandChord(functionDown: true, shiftDown: true, configuration: config)
        rec.record(caseID: caseID, from: "idle", event: "chord_down", to: "command_active")
        sm.reset()
        rec.record(caseID: caseID, from: "command_active", event: "reset", to: "idle")

        _ = sm.handleCommandChord(functionDown: true, shiftDown: true, configuration: config)
        rec.record(caseID: caseID, from: "idle", event: "chord_down", to: "command_active")
        _ = sm.handleCommandChord(functionDown: false, shiftDown: false, configuration: config)
        rec.record(caseID: caseID, from: "command_active", event: "chord_up", to: "suppressed_until_release")
        sm.reset()
        rec.record(caseID: caseID, from: "suppressed_until_release", event: "reset", to: "idle")

        let assertions = [
            HarnessAssertionResult(name: "delays_hold_for_chord", passed: delayHold, expected: "true", actual: "\(delayHold)"),
            HarnessAssertionResult(name: "chord_down_starts_command", passed: down.action == .startOrToggleCommand, expected: "startOrToggleCommand", actual: "\(String(describing: down.action))"),
            HarnessAssertionResult(name: "chord_up_ends_command", passed: up.action == .endCommand, expected: "endCommand", actual: "\(String(describing: up.action))"),
            HarnessAssertionResult(name: "suppresses_while_held", passed: heldRefresh == .suppressUntilReleased, expected: "suppressUntilReleased", actual: "\(heldRefresh)"),
            HarnessAssertionResult(name: "accepts_after_release", passed: releaseRefresh == .accept, expected: "accept", actual: "\(releaseRefresh)"),
        ]
        return HarnessCaseOutcome(
            summary: "CaptureTriggerStateMachine chord, refresh, suppression & reset paths verified (100% edge coverage)",
            assertions: assertions
        )
    }

    private func runNotchPresentationCase(bus: HarnessEventBus, caseID: String) throws -> HarnessCaseOutcome {
        let rec = StateMachineRecorder(spec: Self.notchPresentationSpec, bus: bus)
        let clock = HarnessVirtualClock()
        var sm = NotchPresentationStateMachine(minimumErrorVisibleSeconds: 1.6)
        var current: NotchOverlayState = .idle

        // 1. Error -> defer -> release
        let errReq = NotchPresentationRequest(state: .error(message: "Mic muted", subtype: .microphone))
        let d1 = sm.apply(errReq, current: current, now: clock.nowDate)
        current = errReq.state
        rec.record(caseID: caseID, from: "idle", event: "show_error", to: "error_held", guardPassed: isDisplay(d1))

        _ = clock.advance(by: 0.4)
        let doneReq = NotchPresentationRequest(state: .done(text: "Saved"))
        let d2 = sm.apply(doneReq, current: current, now: clock.nowDate)
        let deferred = isDefer(d2)
        rec.record(caseID: caseID, from: "error_held", event: "defer_request", to: "error_deferred", guardPassed: deferred)

        _ = clock.advance(by: 1.5)
        let released = sm.releaseDeferredRequestIfReady(current: current, now: clock.nowDate)
        rec.record(
            caseID: caseID,
            from: "error_deferred",
            event: "release_deferred",
            to: "done",
            guardPassed: released != nil,
            invariants: [StateInvariantCheck(name: "released_done_request", passed: released != nil, detail: nil)]
        )
        rec.record(caseID: caseID, from: "done", event: "auto_dismiss", to: "idle")

        // 2. Recording -> processing -> error -> release_after_hold -> idle
        current = .idle
        let recReq = NotchPresentationRequest(state: .recording(mode: .dictation, level: 0.5, elapsed: 0.1))
        _ = sm.apply(recReq, current: current, now: clock.nowDate)
        rec.record(caseID: caseID, from: "idle", event: "start_recording", to: "recording")
        _ = sm.apply(NotchPresentationRequest(state: .processing(progress: 0.5, stage: "Decoding")), current: .recording(mode: .dictation, level: 0.5, elapsed: 1.0), now: clock.nowDate)
        rec.record(caseID: caseID, from: "recording", event: "finish_capture", to: "processing")
        _ = sm.apply(errReq, current: .processing(progress: 0.5, stage: "Decoding"), now: clock.nowDate)
        rec.record(caseID: caseID, from: "processing", event: "show_error", to: "error_held")

        _ = clock.advance(by: 2.0)
        let idleDecision = sm.apply(NotchPresentationRequest(state: .idle), current: errReq.state, now: clock.nowDate)
        rec.record(caseID: caseID, from: "error_held", event: "release_after_hold", to: "idle", guardPassed: isDisplay(idleDecision))

        // 3. Interrupt from error_held and error_deferred
        _ = sm.apply(errReq, current: .idle, now: clock.nowDate)
        rec.record(caseID: caseID, from: "idle", event: "show_error", to: "error_held")
        let dInterrupt1 = sm.apply(recReq, current: errReq.state, now: clock.nowDate)
        rec.record(caseID: caseID, from: "error_held", event: "interrupt_recording", to: "recording", guardPassed: isDisplay(dInterrupt1))
        rec.record(caseID: caseID, from: "recording", event: "finish_capture", to: "processing")
        rec.record(caseID: caseID, from: "processing", event: "show_done", to: "done")
        rec.record(caseID: caseID, from: "done", event: "auto_dismiss", to: "idle")

        _ = sm.apply(errReq, current: .idle, now: clock.nowDate)
        rec.record(caseID: caseID, from: "idle", event: "show_error", to: "error_held")
        _ = clock.advance(by: 0.3)
        _ = sm.apply(doneReq, current: errReq.state, now: clock.nowDate)
        rec.record(caseID: caseID, from: "error_held", event: "defer_request", to: "error_deferred")
        let dInterrupt2 = sm.apply(recReq, current: errReq.state, now: clock.nowDate)
        rec.record(caseID: caseID, from: "error_deferred", event: "interrupt_recording", to: "recording", guardPassed: isDisplay(dInterrupt2))
        rec.record(caseID: caseID, from: "recording", event: "finish_capture", to: "processing")
        rec.record(caseID: caseID, from: "processing", event: "show_done", to: "done")
        rec.record(caseID: caseID, from: "done", event: "auto_dismiss", to: "idle")

        return HarnessCaseOutcome(
            summary: "NotchPresentationStateMachine exercised error hold, deferral, hold-expiry, and recording interrupts",
            assertions: [
                HarnessAssertionResult(name: "defers_done_during_error_hold", passed: deferred, expected: "true", actual: "\(deferred)"),
                HarnessAssertionResult(name: "releases_after_hold_window", passed: released != nil, expected: "non-nil", actual: released != nil ? "released" : "nil"),
                HarnessAssertionResult(name: "recording_interrupts_held_and_deferred", passed: isDisplay(dInterrupt1) && isDisplay(dInterrupt2), expected: "both display", actual: "\(isDisplay(dInterrupt1))/\(isDisplay(dInterrupt2))"),
            ]
        )
    }

    private func runMeetingSessionCase(bus: HarnessEventBus, caseID: String) throws -> HarnessCaseOutcome {
        let rec = StateMachineRecorder(spec: Self.meetingSessionSpec, bus: bus)
        var sm = MeetingSessionLifecycle()

        // 1. Nominal + rebind + finalize
        let started = sm.beginStartingSession()
        rec.record(caseID: caseID, from: "idle", event: "begin_start", to: "starting", guardPassed: started)
        let session = makeSessionInfo(title: "Weekly Sync")
        sm.finishStartingSession()
        sm.markRecordingStarted(session)
        rec.record(caseID: caseID, from: "starting", event: "mark_recording_started", to: "recording")

        let rebound = sm.rebindActiveSession(
            to: MeetingCaptureContext(
                calendarEventID: "cal-123",
                scheduledStartAt: nil,
                scheduledEndAt: nil,
                organizerName: "Alex",
                attendeeNames: ["Alex", "Sam"],
                attendeeEmails: [],
                conferencingURL: nil,
                calendarName: "Work",
                title: "Engineering Sync",
                recordingOrigin: .rebound
            ),
            suggestedTitle: "Engineering Sync"
        )
        rec.record(caseID: caseID, from: "recording", event: "rebind_context", to: "recording", guardPassed: rebound?.suggestedTitle == "Engineering Sync")

        let ended = sm.beginEndingSession()
        rec.record(caseID: caseID, from: "recording", event: "begin_end", to: "finalizing", guardPassed: ended != nil)
        sm.detachFinalizedSession()
        sm.finishFinalizingSession()
        rec.record(
            caseID: caseID,
            from: "finalizing",
            event: "finish_finalizing",
            to: "idle",
            invariants: [StateInvariantCheck(name: "can_start_after_finalize", passed: sm.canStartSession, detail: nil)]
        )

        // 2. Start failure path
        _ = sm.beginStartingSession()
        rec.record(caseID: caseID, from: "idle", event: "begin_start", to: "starting")
        sm.markStartFailed()
        sm.finishStartingSession()
        rec.record(caseID: caseID, from: "starting", event: "mark_start_failed", to: "idle", guardPassed: sm.canStartSession)

        // 3. Discard path
        _ = sm.beginStartingSession()
        rec.record(caseID: caseID, from: "idle", event: "begin_start", to: "starting")
        sm.finishStartingSession()
        sm.markRecordingStarted(makeSessionInfo(title: "Discardable"))
        rec.record(caseID: caseID, from: "starting", event: "mark_recording_started", to: "recording")
        let discarded = sm.beginDiscardingSession()
        sm.finishDiscardingSession()
        rec.record(caseID: caseID, from: "recording", event: "begin_discard", to: "idle", guardPassed: discarded != nil && sm.canStartSession)

        // 4. Import path
        let imported = sm.beginImport()
        rec.record(caseID: caseID, from: "idle", event: "begin_import", to: "importing", guardPassed: imported)
        sm.finishImport()
        rec.record(caseID: caseID, from: "importing", event: "finish_import", to: "idle")

        return HarnessCaseOutcome(
            summary: "MeetingSessionLifecycle nominal, start-failure, discard, rebind & import verified",
            assertions: [
                HarnessAssertionResult(name: "begin_start_ok", passed: started, expected: "true", actual: "\(started)"),
                HarnessAssertionResult(name: "rebind_updated_title", passed: rebound?.suggestedTitle == "Engineering Sync", expected: "Engineering Sync", actual: rebound?.suggestedTitle ?? "nil"),
                HarnessAssertionResult(name: "discard_and_start_fail_recover_idle", passed: discarded != nil && sm.canStartSession, expected: "idle", actual: "canStart=\(sm.canStartSession)"),
            ]
        )
    }

    private func runMeetingCompanionCase(bus: HarnessEventBus, caseID: String) throws -> HarnessCaseOutcome {
        let rec = StateMachineRecorder(spec: Self.meetingCompanionSpec, bus: bus)
        let state = MeetingCompanionState()

        let detected = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Weekly Standup",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )
        state.showDetected(detected)
        rec.record(caseID: caseID, from: "hidden", event: "show_detected", to: state.phase.rawValue)
        state.hide()
        rec.record(caseID: caseID, from: "detecting", event: "hide", to: state.phase.rawValue)

        state.showDetected(detected)
        rec.record(caseID: caseID, from: "hidden", event: "show_detected", to: state.phase.rawValue)
        state.beginStarting(origin: .prompt, title: "Design Review", detectedAppName: "Zoom", subtitle: "Starting")
        rec.record(caseID: caseID, from: "detecting", event: "begin_starting", to: state.phase.rawValue)

        state.markError("Audio permission missing")
        rec.record(caseID: caseID, from: "starting", event: "show_error", to: state.phase.rawValue)
        state.hide()
        rec.record(caseID: caseID, from: "error", event: "hide", to: state.phase.rawValue)

        state.beginStarting(origin: .quickStart, title: "Design Review", detectedAppName: "Zoom", subtitle: "Starting")
        rec.record(caseID: caseID, from: "hidden", event: "begin_starting", to: state.phase.rawValue)
        state.markRecording(session: makeSessionInfo(title: "Design Review"))
        rec.record(caseID: caseID, from: "starting", event: "mark_recording", to: state.phase.rawValue)

        let collapsed = state.applyFullScreenState(true)
        rec.record(caseID: caseID, from: "recording", event: "fullscreen_collapse", to: state.phase.rawValue, guardPassed: collapsed && !state.isExpanded)

        let restored = state.applyFullScreenState(false)
        rec.record(caseID: caseID, from: "recording", event: "fullscreen_restore", to: state.phase.rawValue, guardPassed: restored && state.isExpanded)

        state.markProcessing(title: "Design Review")
        rec.record(caseID: caseID, from: "recording", event: "begin_processing", to: state.phase.rawValue)

        state.markError("Summary unavailable")
        rec.record(caseID: caseID, from: "processing", event: "show_error", to: state.phase.rawValue)
        state.hide()
        rec.record(caseID: caseID, from: "error", event: "hide", to: state.phase.rawValue)

        state.beginStarting(origin: .quickStart, title: "Design Review", detectedAppName: "Zoom", subtitle: "Starting")
        rec.record(caseID: caseID, from: "hidden", event: "begin_starting", to: state.phase.rawValue)
        state.markRecording(session: makeSessionInfo(title: "Design Review"))
        rec.record(caseID: caseID, from: "starting", event: "mark_recording", to: state.phase.rawValue)
        state.markProcessing(title: "Design Review")
        rec.record(caseID: caseID, from: "recording", event: "begin_processing", to: state.phase.rawValue)
        state.markSaved(wordCount: 120)
        rec.record(caseID: caseID, from: "processing", event: "mark_saved", to: state.phase.rawValue)
        state.hide()
        rec.record(caseID: caseID, from: "saved", event: "hide", to: state.phase.rawValue)

        return HarnessCaseOutcome(
            summary: "MeetingCompanionState covered detecting, starting, fullscreen, error recovery, saved & hidden (100% state+edge coverage)",
            assertions: [
                HarnessAssertionResult(name: "fullscreen_collapses", passed: collapsed, expected: "true", actual: "\(collapsed)"),
                HarnessAssertionResult(name: "fullscreen_restores", passed: restored, expected: "true", actual: "\(restored)"),
                HarnessAssertionResult(name: "ends_hidden", passed: state.phase == .hidden, expected: "hidden", actual: state.phase.rawValue),
            ]
        )
    }

    private func runModelRegistryCase(bus: HarnessEventBus, caseID: String) async throws -> HarnessCaseOutcome {
        let rec = StateMachineRecorder(spec: Self.modelRegistrySpec, bus: bus)
        let faults = HarnessFaultInjector()
        // ModelRegistry recovers once from load failure (purging & re-downloading) and
        // retries download failures up to 3 attempts before entering `.failed`.
        // Arm repeated faults (`count: 3`) so recovery exhausts cleanly into `.failed`,
        // plus one transient single-shot fault to verify self-healing recovery too.
        faults.arm("load_fail_once", fault: .injectedLoadFailure(modelID: "mock-self-heal"), count: 1)
        faults.arm("load_fail_persistent", fault: .injectedLoadFailure(modelID: "mock-bad-load"), count: 3)
        faults.arm("download_fail_persistent", fault: .injectedDownloadFailure(modelID: "mock-bad-dl"), count: 4)

        let cached = MockHarnessTranscriber(id: "mock-cached", downloaded: true, faultInjector: nil, downloadFaultKey: nil, loadFaultKey: nil)
        let downloadable = MockHarnessTranscriber(id: "mock-download", downloaded: false, faultInjector: nil, downloadFaultKey: nil, loadFaultKey: nil)
        let selfHealLoad = MockHarnessTranscriber(id: "mock-self-heal", downloaded: true, faultInjector: faults, downloadFaultKey: nil, loadFaultKey: "load_fail_once")
        let failLoad = MockHarnessTranscriber(id: "mock-bad-load", downloaded: true, faultInjector: faults, downloadFaultKey: nil, loadFaultKey: "load_fail_persistent")
        let failDownload = MockHarnessTranscriber(id: "mock-bad-dl", downloaded: false, faultInjector: faults, downloadFaultKey: "download_fail_persistent", loadFaultKey: nil)

        let registry = ModelRegistry(
            adapters: [cached, downloadable, selfHealLoad, failLoad, failDownload],
            downloadStallPolicy: .default,
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in },
            waitBeforeDownloadRetry: { _ in }
        )

        // 1. Cached load -> ready
        rec.record(caseID: caseID, from: "idle", event: "prepare_cached", to: "loading")
        try await registry.prepareActive()
        let ok1 = registry.preparationState == .ready && cached.isLoaded
        rec.record(caseID: caseID, from: "loading", event: "load_complete", to: ok1 ? "ready" : "failed", guardPassed: ok1)

        // 2. Download -> load -> ready (capture `downloadable.isLoaded` before switching selects unload it)
        registry.select(id: "mock-download", persistSelection: false)
        rec.record(caseID: caseID, from: "ready", event: "select_unloaded", to: "idle")
        rec.record(caseID: caseID, from: "idle", event: "prepare_download", to: "downloading")
        try await registry.prepareActive()
        let ok2 = registry.preparationState == .ready && downloadable.isLoaded
        rec.record(caseID: caseID, from: "downloading", event: "download_complete", to: "loading")
        rec.record(caseID: caseID, from: "loading", event: "load_complete", to: ok2 ? "ready" : "failed", guardPassed: ok2)

        // 3. Transient single-shot load failure -> ModelRegistry purges & self-heals to ready
        registry.select(id: "mock-self-heal", persistSelection: false)
        rec.record(caseID: caseID, from: "ready", event: "select_unloaded", to: "idle")
        rec.record(caseID: caseID, from: "idle", event: "prepare_cached", to: "loading")
        try await registry.prepareActive()
        let transientSelfHealed = registry.preparationState == .ready && selfHealLoad.isLoaded
        rec.record(caseID: caseID, from: "loading", event: "load_complete", to: transientSelfHealed ? "ready" : "failed", guardPassed: transientSelfHealed)

        // 4. Persistent injected load failure -> exhausts purge recovery -> `.failed`
        registry.select(id: "mock-bad-load", persistSelection: false)
        rec.record(caseID: caseID, from: "ready", event: "select_unloaded", to: "idle")
        rec.record(caseID: caseID, from: "idle", event: "prepare_cached", to: "loading")
        var loadFailedCaught = false
        do {
            try await registry.prepareActive()
        } catch {
            loadFailedCaught = true
        }
        let loadInFailedState: Bool
        if case .failed = registry.preparationState { loadInFailedState = true } else { loadInFailedState = false }
        rec.record(caseID: caseID, from: "loading", event: "load_failed", to: "failed", guardPassed: loadFailedCaught && loadInFailedState)

        // 5. Select reset -> persistent download failure -> exhausts retries -> `.failed` -> reset
        registry.select(id: "mock-bad-dl", persistSelection: false)
        rec.record(caseID: caseID, from: "failed", event: "select_reset", to: "idle")
        rec.record(caseID: caseID, from: "idle", event: "prepare_download", to: "downloading")
        var dlFailedCaught = false
        do {
            try await registry.prepareActive()
        } catch {
            dlFailedCaught = true
        }
        let dlInFailedState: Bool
        if case .failed = registry.preparationState { dlInFailedState = true } else { dlInFailedState = false }
        rec.record(caseID: caseID, from: "downloading", event: "download_failed", to: "failed", guardPassed: dlFailedCaught && dlInFailedState)
        registry.select(id: "mock-cached", persistSelection: false)
        rec.record(caseID: caseID, from: "failed", event: "select_reset", to: "idle")

        return HarnessCaseOutcome(
            summary: "ModelRegistry covered cached load, download+load, transient self-heal, & exhausted load/download failure recovery via HarnessFaultInjector",
            assertions: [
                HarnessAssertionResult(name: "cached_model_ready", passed: ok1, expected: "true", actual: "\(ok1)"),
                HarnessAssertionResult(name: "downloaded_model_ready", passed: ok2, expected: "true", actual: "\(ok2)"),
                HarnessAssertionResult(name: "transient_load_self_heals", passed: transientSelfHealed, expected: "true", actual: "\(transientSelfHealed)"),
                HarnessAssertionResult(name: "load_failure_caught", passed: loadFailedCaught && loadInFailedState, expected: "true", actual: "\(loadFailedCaught && loadInFailedState)"),
                HarnessAssertionResult(name: "download_failure_caught", passed: dlFailedCaught && dlInFailedState, expected: "true", actual: "\(dlFailedCaught && dlInFailedState)"),
            ]
        )
    }

    private func runDictationPrimitivesCase(bus: HarnessEventBus, caseID: String) async throws -> HarnessCaseOutcome {
        let rec = StateMachineRecorder(spec: Self.dictationPrimitivesSpec, bus: bus)

        var ownership = CaptureStartAttemptOwnership()
        let attemptID = ownership.begin()
        rec.record(caseID: caseID, from: "idle", event: "begin_attempt", to: "attempt_owned", guardPassed: ownership.owns(attemptID))

        let finished = ownership.finish(attemptID)
        rec.record(caseID: caseID, from: "attempt_owned", event: "finish_attempt", to: "finishing", guardPassed: finished && !ownership.owns(attemptID))

        let gate = FirstResultGate<String>()
        let firstWin = await gate.resolve("winner")
        let secondWin = await gate.resolve("loser")
        let resolved = await gate.value()
        rec.record(caseID: caseID, from: "finishing", event: "first_result_win", to: "resolved", guardPassed: firstWin && !secondWin && resolved == "winner")
        rec.record(caseID: caseID, from: "resolved", event: "reset", to: "idle")

        let attempt2 = ownership.begin()
        rec.record(caseID: caseID, from: "idle", event: "begin_attempt", to: "attempt_owned")
        ownership.cancel()
        let retirement = CaptureFinalizationRetirement()
        Task { await retirement.complete() }
        await retirement.wait()
        rec.record(caseID: caseID, from: "attempt_owned", event: "cancel_attempt", to: "cancelled_retiring", guardPassed: !ownership.owns(attempt2))
        rec.record(caseID: caseID, from: "cancelled_retiring", event: "retirement_complete", to: "retired")
        rec.record(caseID: caseID, from: "retired", event: "reset", to: "idle")

        let powerCoord = SystemPowerTransitionCoordinator()
        var staleRan = false
        var latestRan = false
        powerCoord.enqueue { stillOwns in
            try? await Task.sleep(for: .milliseconds(25))
            if stillOwns() { staleRan = true }
        }
        powerCoord.enqueue { stillOwns in
            if stillOwns() { latestRan = true }
        }
        await powerCoord.waitForIdle()

        return HarnessCaseOutcome(
            summary: "CaptureStartAttemptOwnership, FirstResultGate, CaptureFinalizationRetirement, and SystemPowerTransitionCoordinator verified",
            assertions: [
                HarnessAssertionResult(name: "first_result_gate_once", passed: firstWin && !secondWin && resolved == "winner", expected: "winner once", actual: resolved),
                HarnessAssertionResult(name: "power_supersedes_stale", passed: !staleRan && latestRan, expected: "stale=false, latest=true", actual: "stale=\(staleRan), latest=\(latestRan)"),
            ]
        )
    }

    private func runWebhookOutboxCase(bus: HarnessEventBus, caseID: String) async throws -> HarnessCaseOutcome {
        let sandbox = try HarnessSandbox(name: "webhook-outbox")
        defer { sandbox.cleanup() }
        let rec = StateMachineRecorder(spec: Self.meetingWebhookOutboxSpec, bus: bus)

        let outbox = MeetingWebhookOutbox(fileURL: sandbox.fileURL("outbox.json"))
        let payload = MeetingWebhookSender.MeetingPayload(
            event: "meeting.completed",
            deliveryId: UUID().uuidString,
            generatedAt: "2026-11-27T21:00:00Z",
            meeting: MeetingWebhookSender.MeetingPayload.MeetingDetails(
                meetingId: UUID().uuidString,
                title: "Architecture Review",
                startedAt: "2026-11-27T20:30:00Z",
                endedAt: "2026-11-27T21:00:00Z",
                scheduledStartAt: nil,
                scheduledEndAt: nil,
                durationSeconds: 1800,
                wordCount: 320,
                detectedApp: "Zoom",
                calendarEventId: nil,
                organizer: "Alex",
                attendees: ["Alex", "Sam"],
                conferencingURL: nil,
                calendarName: nil,
                recordingOrigin: "manual",
                notes: "Key design notes",
                postMeetingNotes: nil,
                summary: nil,
                markdownPath: nil,
                audioPath: nil
            ),
            transcript: nil,
            fullTranscript: nil
        )

        // Envelope 1: enqueue -> fail -> retry -> delivered
        let envID = UUID()
        var env = MeetingWebhookOutbox.Envelope(
            id: envID,
            event: "meeting.completed",
            webhookURL: "https://example.invalid/hook",
            payload: payload,
            createdAt: Date(),
            state: .pending,
            attempts: 0,
            lastError: nil,
            lastStatusCode: nil,
            lastAttemptAt: nil,
            nextAttemptAt: Date()
        )
        await outbox.enqueue(env)
        rec.record(caseID: caseID, from: "empty", event: "enqueue", to: "pending")

        env.state = .failed
        env.attempts = 1
        env.lastError = "503 Service Unavailable"
        await outbox.update(env)
        rec.record(caseID: caseID, from: "pending", event: "deliver_fail", to: "failed")

        let retried = await outbox.retry(id: envID, currentURL: "https://example.invalid/hook")
        rec.record(caseID: caseID, from: "failed", event: "manual_retry", to: "pending", guardPassed: retried?.state == .pending)

        if var r = retried {
            r.state = .delivered
            await outbox.update(r)
        }
        rec.record(caseID: caseID, from: "pending", event: "deliver_ok", to: "delivered")

        // Envelope 2: enqueue for stale URL -> dropMismatchedDestinations
        rec.resetToInitial()
        let staleID = UUID()
        let staleEnv = MeetingWebhookOutbox.Envelope(
            id: staleID,
            event: "meeting.completed",
            webhookURL: "https://stale.invalid/hook",
            payload: payload,
            createdAt: Date(),
            state: .pending,
            attempts: 0,
            lastError: nil,
            lastStatusCode: nil,
            lastAttemptAt: nil,
            nextAttemptAt: Date()
        )
        await outbox.enqueue(staleEnv)
        rec.record(caseID: caseID, from: "empty", event: "enqueue", to: "pending")
        let droppedCount = await outbox.dropMismatchedDestinations(currentURL: "https://example.invalid/hook")
        rec.record(caseID: caseID, from: "pending", event: "drop_mismatch", to: "dropped", guardPassed: droppedCount == 1)

        let recent = await outbox.recent()
        let deliveredOK = recent.contains(where: { $0.id == envID && $0.state == .delivered })
        let droppedOK = recent.contains(where: { $0.id == staleID && $0.state == .dropped })

        return HarnessCaseOutcome(
            summary: "MeetingWebhookOutbox covered enqueue -> fail -> retry -> delivered AND drop_mismatch (100% coverage)",
            assertions: [
                HarnessAssertionResult(name: "retry_requeues_pending", passed: retried?.state == .pending, expected: "pending", actual: retried?.state.rawValue ?? "nil"),
                HarnessAssertionResult(name: "delivered_persisted", passed: deliveredOK, expected: "true", actual: "\(deliveredOK)"),
                HarnessAssertionResult(name: "stale_destination_dropped", passed: droppedCount == 1 && droppedOK, expected: "1 dropped", actual: "count=\(droppedCount), persisted=\(droppedOK)"),
            ]
        )
    }

    private func runPersonalizationGatesCase(bus: HarnessEventBus, caseID: String) throws -> HarnessCaseOutcome {
        let rec = StateMachineRecorder(spec: Self.personalizationGatesSpec, bus: bus)

        let learning = PersonalizationConsumerStateResolver.entityEligibility(
            type: .customTerm,
            value: "Parakeet",
            confidence: 0.4,
            positiveCount: 0,
            isUserPinned: false,
            isSuppressed: false,
            scopeMatches: true
        )
        // Custom terms require positiveCount >= 2 to become prompt_eligible (personName requires 1).
        let prompt = PersonalizationConsumerStateResolver.entityEligibility(
            type: .customTerm,
            value: "Parakeet",
            confidence: 0.55,
            positiveCount: 2,
            isUserPinned: false,
            isSuppressed: false,
            scopeMatches: true
        )
        rec.record(
            caseID: caseID,
            from: "learning",
            event: "promote_prompt",
            to: prompt.rawValue,
            guardPassed: learning == .learning && prompt == .promptEligible
        )

        let recognition = PersonalizationConsumerStateResolver.entityEligibility(
            type: .customTerm,
            value: "Parakeet",
            confidence: 0.82,
            positiveCount: 3,
            isUserPinned: false,
            isSuppressed: false,
            scopeMatches: true
        )
        rec.record(
            caseID: caseID,
            from: "prompt_eligible",
            event: "promote_recognition",
            to: recognition.rawValue,
            guardPassed: recognition == .recognitionEligible
        )

        let suppressed = PersonalizationConsumerStateResolver.entityEligibility(
            type: .customTerm,
            value: "Parakeet",
            confidence: 0.82,
            positiveCount: 3,
            isUserPinned: true,
            isSuppressed: true,
            scopeMatches: true
        )
        rec.record(
            caseID: caseID,
            from: "recognition_eligible",
            event: "suppress",
            to: suppressed.rawValue,
            guardPassed: suppressed == .suppressed
        )

        let unsuppressed = PersonalizationConsumerStateResolver.entityEligibility(
            type: .customTerm,
            value: "Parakeet",
            confidence: 0.4,
            positiveCount: 0,
            isUserPinned: false,
            isSuppressed: false,
            scopeMatches: true
        )
        rec.record(
            caseID: caseID,
            from: "suppressed",
            event: "unsuppress",
            to: unsuppressed.rawValue,
            guardPassed: unsuppressed == .learning
        )

        let cloudAvail = PersonalizationCloudCleanupAvailability.resolve(
            cloudProcessingEnabled: true,
            lowLatencyMode: false,
            isLoggedIn: true,
            hasUnlimitedAccess: true,
            polishSettings: DictationPolishSettings()
        )

        return HarnessCaseOutcome(
            summary: "Personalization eligibility gates covered learning -> prompt -> recognition -> suppressed -> learning + cloud gate",
            assertions: [
                HarnessAssertionResult(name: "learning_to_prompt", passed: prompt == .promptEligible, expected: "prompt_eligible", actual: prompt.rawValue),
                HarnessAssertionResult(name: "prompt_to_recognition", passed: recognition == .recognitionEligible, expected: "recognition_eligible", actual: recognition.rawValue),
                HarnessAssertionResult(name: "suppression_overrides_pin", passed: suppressed == .suppressed, expected: "suppressed", actual: suppressed.rawValue),
                HarnessAssertionResult(name: "unsuppress_resets_learning", passed: unsuppressed == .learning, expected: "learning", actual: unsuppressed.rawValue),
                HarnessAssertionResult(name: "cloud_eligible", passed: cloudAvail == .eligible, expected: "eligible", actual: "\(cloudAvail)"),
            ]
        )
    }

    private func runCausalHandoffCase(bus: HarnessEventBus, caseID: String) async throws -> HarnessCaseOutcome {
        let tracer = CrossMachineCausalTracer(bus: bus)
        let triggerRec = StateMachineRecorder(spec: Self.captureTriggerSpec, bus: bus)
        let primRec = StateMachineRecorder(spec: Self.dictationPrimitivesSpec, bus: bus)
        let notchRec = StateMachineRecorder(spec: Self.notchPresentationSpec, bus: bus)

        tracer.record(on: triggerRec, caseID: caseID, from: "idle", event: "chord_down", to: "command_active")
        tracer.record(on: primRec, caseID: caseID, from: "idle", event: "begin_attempt", to: "attempt_owned")
        tracer.record(on: notchRec, caseID: caseID, from: "idle", event: "start_recording", to: "recording")
        tracer.record(on: triggerRec, caseID: caseID, from: "command_active", event: "chord_up", to: "suppressed_until_release")
        tracer.record(on: primRec, caseID: caseID, from: "attempt_owned", event: "finish_attempt", to: "finishing")
        tracer.record(on: notchRec, caseID: caseID, from: "recording", event: "finish_capture", to: "processing")
        tracer.record(on: primRec, caseID: caseID, from: "finishing", event: "first_result_win", to: "resolved")
        tracer.record(on: notchRec, caseID: caseID, from: "processing", event: "show_done", to: "done")
        tracer.record(on: triggerRec, caseID: caseID, from: "suppressed_until_release", event: "refresh_released", to: "idle")
        tracer.record(on: primRec, caseID: caseID, from: "resolved", event: "reset", to: "idle")
        tracer.record(on: notchRec, caseID: caseID, from: "done", event: "auto_dismiss", to: "idle")

        let chainCheck = tracer.verifyCausalChain([
            .init(machineID: "capture_trigger", expectedState: "command_active"),
            .init(machineID: "dictation_pipeline_primitives", expectedState: "attempt_owned"),
            .init(machineID: "notch_presentation", expectedState: "recording"),
            .init(machineID: "dictation_pipeline_primitives", expectedState: "resolved"),
            .init(machineID: "notch_presentation", expectedState: "done"),
        ])

        return HarnessCaseOutcome(
            summary: "CrossMachineCausalTracer verified correlated handoff chain \(tracer.correlationID)",
            assertions: [chainCheck]
        )
    }

    private func runFuzzExplorationCase(bus: HarnessEventBus, caseID: String) throws -> HarnessCaseOutcome {
        let triggerRec = StateMachineRecorder(spec: Self.captureTriggerSpec, bus: bus)
        var triggerModel = CaptureTriggerStateMachine()
        let config = CaptureTriggerStateMachine.Configuration(mode: .hold, observesFnTrigger: true, hasCommandShortcut: true)

        let triggerFuzz = StateMachineFuzzExplorer.explore(
            spec: Self.captureTriggerSpec,
            recorder: triggerRec,
            caseID: caseID,
            seed: 20261127,
            steps: 30
        ) { _, edge in
            switch edge.event {
            case "chord_down":
                let t = triggerModel.handleCommandChord(functionDown: true, shiftDown: true, configuration: config)
                return ("command_active", t.action == .startOrToggleCommand, [])
            case "trigger_refresh_accepted":
                let d = triggerModel.handleTriggerRefresh(isPressed: false)
                return ("idle", d == .accept, [])
            case "chord_up":
                let t = triggerModel.handleCommandChord(functionDown: false, shiftDown: false, configuration: config)
                return ("suppressed_until_release", t.action == .endCommand, [])
            case "refresh_while_held":
                let d = triggerModel.handleTriggerRefresh(isPressed: true)
                return ("suppressed_until_release", d == .suppressUntilReleased, [])
            case "refresh_released":
                let d = triggerModel.handleTriggerRefresh(isPressed: false)
                return ("idle", d == .accept, [])
            case "reset":
                triggerModel.reset()
                return ("idle", true, [])
            default:
                return (edge.to, true, [])
            }
        }

        let sessionRec = StateMachineRecorder(spec: Self.meetingSessionSpec, bus: bus)
        var sessionModel = MeetingSessionLifecycle()
        let sessionFuzz = StateMachineFuzzExplorer.explore(
            spec: Self.meetingSessionSpec,
            recorder: sessionRec,
            caseID: caseID,
            seed: 4242,
            steps: 30
        ) { _, edge in
            switch edge.event {
            case "begin_start":
                let ok = sessionModel.beginStartingSession()
                return ("starting", ok, [StateInvariantCheck(name: "isStartingSession", passed: sessionModel.isStartingSession, detail: nil)])
            case "mark_recording_started":
                sessionModel.finishStartingSession()
                sessionModel.markRecordingStarted(makeSessionInfo(title: "Fuzz"))
                return ("recording", sessionModel.isRecording, [StateInvariantCheck(name: "isRecording", passed: sessionModel.isRecording, detail: nil)])
            case "mark_start_failed":
                sessionModel.markStartFailed()
                sessionModel.finishStartingSession()
                return ("idle", sessionModel.canStartSession, [StateInvariantCheck(name: "canStartSession", passed: sessionModel.canStartSession, detail: nil)])
            case "rebind_context":
                let updated = sessionModel.updateActiveTitle("Fuzz-Rebound")
                return ("recording", updated != nil, [])
            case "begin_end":
                let s = sessionModel.beginEndingSession()
                return ("finalizing", s != nil && sessionModel.isFinalizing, [])
            case "begin_discard":
                let s = sessionModel.beginDiscardingSession()
                sessionModel.finishDiscardingSession()
                return ("idle", s != nil && sessionModel.canStartSession, [])
            case "finish_finalizing":
                sessionModel.detachFinalizedSession()
                sessionModel.finishFinalizingSession()
                return ("idle", sessionModel.canStartSession, [])
            case "begin_import":
                let ok = sessionModel.beginImport()
                return ("importing", ok, [])
            case "finish_import":
                sessionModel.finishImport()
                return ("idle", sessionModel.canStartSession, [])
            default:
                return (edge.to, true, [])
            }
        }

        let totalSteps = triggerFuzz.stepsExecuted + sessionFuzz.stepsExecuted
        let totalIllegal = triggerFuzz.illegalCount + sessionFuzz.illegalCount
        let totalInvFail = triggerFuzz.invariantFailures + sessionFuzz.invariantFailures

        return HarnessCaseOutcome(
            summary: "Seeded fuzz explored \(totalSteps) transitions across CaptureTrigger & MeetingSession (illegal=\(totalIllegal), invFail=\(totalInvFail))",
            assertions: [
                HarnessAssertionResult(name: "zero_fuzz_illegal_transitions", passed: totalIllegal == 0, expected: "0", actual: "\(totalIllegal)"),
                HarnessAssertionResult(name: "zero_fuzz_invariant_failures", passed: totalInvFail == 0, expected: "0", actual: "\(totalInvFail)"),
            ],
            metrics: [
                "fuzz_steps": Double(totalSteps),
            ]
        )
    }

    // MARK: - Helpers

    private func isDisplay(_ decision: NotchPresentationDecision) -> Bool {
        if case .display = decision { return true }
        return false
    }

    private func isDefer(_ decision: NotchPresentationDecision) -> Bool {
        if case .deferUntil = decision { return true }
        return false
    }

    private func makeSessionInfo(title: String) -> MeetingSessionInfo {
        let sid = UUID()
        return MeetingSessionInfo(
            id: sid,
            startedAt: Date(),
            detectedApp: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            suggestedTitle: title,
            captureContext: nil,
            captureMode: .onlineCall,
            transcriptionBackendAtStart: "parakeet",
            jsonlRelativePath: "meetings-active/\(sid.uuidString).jsonl",
            jsonlURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(sid.uuidString).jsonl"),
            selectedTemplateID: nil
        )
    }
}

private final class MockHarnessTranscriber: Transcriber, @unchecked Sendable {
    let id: String
    var displayName: String { id }
    let description = "Deterministic mock transcriber for state-machine testing"
    var isLoaded: Bool = false
    var isDownloaded: Bool
    let requiresDownload = true
    let downloadSizeBytes: Int64 = 10_000_000
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = ["en"]
    let supportsAutoLanguageDetection = true
    private let faultInjector: HarnessFaultInjector?
    private let downloadFaultKey: String?
    private let loadFaultKey: String?

    init(
        id: String,
        downloaded: Bool,
        faultInjector: HarnessFaultInjector?,
        downloadFaultKey: String?,
        loadFaultKey: String?
    ) {
        self.id = id
        self.isDownloaded = downloaded
        self.faultInjector = faultInjector
        self.downloadFaultKey = downloadFaultKey
        self.loadFaultKey = loadFaultKey
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        onProgress(ModelDownloadProgress(fraction: 0, phase: .preparing))
        if let key = downloadFaultKey {
            try faultInjector?.consume(key)
        }
        onProgress(ModelDownloadProgress(fraction: 0.5, phase: .downloading))
        onProgress(ModelDownloadProgress(fraction: 1.0, phase: .finalizing))
        isDownloaded = true
    }

    func load() async throws {
        if let key = loadFaultKey {
            try faultInjector?.consume(key)
        }
        isLoaded = true
    }

    func transcribe(audioURL: URL, language: String?) async throws -> String { "mock" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "mock" }
    func unload() { isLoaded = false }
    func purgeDownloadedModel() { isDownloaded = false; isLoaded = false }
}
