import Foundation
import os

/// Wraps a declared state machine specification, records every transition with
/// monotonic timing, dwell duration, edge legality, and invariant checks, and
/// streams observations onto `HarnessEventBus`.
final class StateMachineRecorder: @unchecked Sendable {
    let spec: StateMachineSpec
    private let bus: HarnessEventBus?
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private struct State {
        var currentState: String = ""
        var enteredAtMs: Double = 0
        var localSeq: Int = 0
    }

    init(spec: StateMachineSpec, bus: HarnessEventBus?) {
        self.spec = spec
        self.bus = bus
        let initialMs = bus?.currentOffsetMs ?? 0
        lock.withLock { state in
            state.currentState = spec.initialState
            state.enteredAtMs = initialMs
        }
    }

    var currentState: String {
        lock.withLock { $0.currentState }
    }

    func resetToInitial(caseID: String? = nil) {
        let nowMs = bus?.currentOffsetMs ?? 0
        lock.withLock { state in
            state.currentState = spec.initialState
            state.enteredAtMs = nowMs
        }
        if let caseID {
            _ = caseID
        }
    }

    @discardableResult
    func record(
        caseID: String,
        from fromState: String? = nil,
        event: String,
        to toState: String,
        guardPassed: Bool = true,
        correlationID: String? = nil,
        metadata: [String: String] = [:],
        invariants: [StateInvariantCheck] = []
    ) -> StateTransitionRecord {
        let nowMs = bus?.currentOffsetMs ?? 0
        let seq = bus?.nextTransitionSeq() ?? lock.withLock { state in
            state.localSeq += 1
            return state.localSeq
        }

        let resolvedFrom: String
        let dwellMs: Double
        (resolvedFrom, dwellMs) = lock.withLock { state in
            let from = fromState ?? state.currentState
            let dwell = max(0, nowMs - state.enteredAtMs)
            state.currentState = toState
            state.enteredAtMs = nowMs
            return (from, HarnessStatsMath.round2(dwell))
        }

        let isDeclaredEdge = spec.allowedEdges.contains { edge in
            edge.from == resolvedFrom && edge.event == event && edge.to == toState
        }
        let guardValid = guardPassed || (resolvedFrom == toState)
        let allowed = isDeclaredEdge && guardValid

        let record = StateTransitionRecord(
            seq: seq,
            machineID: spec.id,
            caseID: caseID,
            tsMs: nowMs,
            dwellMs: dwellMs,
            fromState: resolvedFrom,
            event: event,
            toState: toState,
            guardPassed: guardPassed,
            allowed: allowed,
            correlationID: correlationID,
            metadata: metadata,
            invariants: invariants
        )
        bus?.recordTransition(record)
        return record
    }
}

/// Analyzes observed transition logs against declared `StateMachineSpec`s after every run,
/// computing coverage, legality, invariant health, chatter loops, dead-end states,
/// and actionable improvement findings.
enum StateMachineAnalyzer {
    static func analyze(
        specs: [StateMachineSpec],
        transitions: [StateTransitionRecord]
    ) -> [StateMachineAnalysis] {
        specs.map { spec in
            let machineTransitions = transitions
                .filter { $0.machineID == spec.id }
                .sorted { $0.seq < $1.seq }
            return analyzeSingle(spec: spec, transitions: machineTransitions)
        }
    }

    static func analyzeSingle(
        spec: StateMachineSpec,
        transitions: [StateTransitionRecord]
    ) -> StateMachineAnalysis {
        var visitedStateSet = Set<String>()
        if !transitions.isEmpty {
            visitedStateSet.insert(spec.initialState)
        }
        var exitedStateSet = Set<String>()
        var edgeCounts: [StateMachineEdgeSpec: Int] = [:]

        for tr in transitions {
            visitedStateSet.insert(tr.fromState)
            visitedStateSet.insert(tr.toState)
            if tr.fromState != tr.toState {
                exitedStateSet.insert(tr.fromState)
            }
            let edge = StateMachineEdgeSpec(from: tr.fromState, event: tr.event, to: tr.toState)
            edgeCounts[edge, default: 0] += 1
        }

        let visitedStates = spec.states.filter { visitedStateSet.contains($0) }
            + visitedStateSet.subtracting(spec.states).sorted()
        let unvisitedStates = spec.states.filter { !visitedStateSet.contains($0) }

        let declaredEdgeSet = Set(spec.allowedEdges)
        let visitedEdges = edgeCounts.keys
            .filter { declaredEdgeSet.contains($0) }
            .sorted { $0.key < $1.key }
            .map { StateEdgeCount(from: $0.from, event: $0.event, to: $0.to, count: edgeCounts[$0] ?? 0) }
        let unvisitedEdges = spec.allowedEdges.filter { (edgeCounts[$0] ?? 0) == 0 }

        let illegalTransitions = transitions.filter { !$0.allowed }
        let invariantViolations = transitions.filter { tr in
            tr.invariants.contains { !$0.passed }
        }

        let chatterLoops = detectChatterLoops(transitions: transitions)

        let terminalSet = Set(spec.terminalStates)
        let deadEndStates = visitedStates.filter { state in
            !terminalSet.contains(state)
                && state != spec.initialState
                && !exitedStateSet.contains(state)
        }

        let dwells = transitions.map(\.dwellMs)
        let maxDwellMs = dwells.max() ?? 0
        let meanDwellMs = HarnessStatsMath.round2(HarnessStatsMath.mean(dwells))

        let stateCoveragePct = spec.states.isEmpty
            ? 100.0
            : HarnessStatsMath.round2(
                Double(spec.states.count - unvisitedStates.count) / Double(spec.states.count) * 100.0
            )
        let edgeCoveragePct = spec.allowedEdges.isEmpty
            ? 100.0
            : HarnessStatsMath.round2(
                Double(spec.allowedEdges.count - unvisitedEdges.count) / Double(spec.allowedEdges.count) * 100.0
            )

        // Health score: starts at 100, deducts heavily for illegal transitions/invariant failures,
        // moderately for chatter loops or dead-end non-terminal states, and scales gently with coverage.
        var score = 100.0
        score -= Double(illegalTransitions.count) * 25.0
        score -= Double(invariantViolations.count) * 25.0
        score -= Double(chatterLoops.count) * 8.0
        score -= Double(deadEndStates.count) * 4.0
        let coveragePenalty = ((100.0 - stateCoveragePct) * 0.15) + ((100.0 - edgeCoveragePct) * 0.15)
        score -= coveragePenalty
        let healthScore = HarnessStatsMath.round2(max(0, min(100, score)))

        let findings = buildFindings(
            spec: spec,
            transitions: transitions,
            unvisitedStates: unvisitedStates,
            unvisitedEdges: unvisitedEdges,
            illegalTransitions: illegalTransitions,
            invariantViolations: invariantViolations,
            chatterLoops: chatterLoops,
            deadEndStates: deadEndStates
        )

        return StateMachineAnalysis(
            machineID: spec.id,
            title: spec.title,
            component: spec.component,
            spec: spec,
            transitionCount: transitions.count,
            visitedStates: visitedStates,
            unvisitedStates: unvisitedStates,
            stateCoveragePct: stateCoveragePct,
            visitedEdges: visitedEdges,
            unvisitedEdges: unvisitedEdges,
            edgeCoveragePct: edgeCoveragePct,
            illegalTransitions: illegalTransitions,
            invariantViolations: invariantViolations,
            chatterLoops: chatterLoops,
            deadEndStates: deadEndStates,
            maxDwellMs: HarnessStatsMath.round2(maxDwellMs),
            meanDwellMs: meanDwellMs,
            healthScore: healthScore,
            findings: findings
        )
    }

    private static func detectChatterLoops(transitions: [StateTransitionRecord]) -> [StateChatterLoop] {
        // Detect A -> B -> A -> B oscillation across non-self transitions within one case.
        let moving = transitions.filter { $0.fromState != $0.toState }
        guard moving.count >= 4 else { return [] }

        var loops: [StateChatterLoop] = []
        var idx = 0
        while idx <= moving.count - 4 {
            let t0 = moving[idx]
            let t1 = moving[idx + 1]
            let t2 = moving[idx + 2]
            let t3 = moving[idx + 3]
            if t0.caseID == t3.caseID,
               t0.fromState == t1.toState,
               t0.toState == t1.fromState,
               t2.fromState == t0.fromState,
               t2.toState == t0.toState,
               t3.fromState == t1.fromState,
               t3.toState == t1.toState
            {
                loops.append(
                    StateChatterLoop(
                        states: [t0.fromState, t0.toState],
                        startSeq: t0.seq,
                        endSeq: t3.seq,
                        detail: "Rapid oscillation \(t0.fromState) <-> \(t0.toState) across 4 transitions in case \(t0.caseID)"
                    )
                )
                idx += 4
            } else {
                idx += 1
            }
        }
        return loops
    }

    private static func buildFindings(
        spec: StateMachineSpec,
        transitions: [StateTransitionRecord],
        unvisitedStates: [String],
        unvisitedEdges: [StateMachineEdgeSpec],
        illegalTransitions: [StateTransitionRecord],
        invariantViolations: [StateTransitionRecord],
        chatterLoops: [StateChatterLoop],
        deadEndStates: [String]
    ) -> [HarnessImprovementFinding] {
        var findings: [HarnessImprovementFinding] = []

        if transitions.isEmpty {
            findings.append(
                HarnessImprovementFinding(
                    id: "sm:\(spec.id):no_transitions",
                    severity: .critical,
                    category: "coverage_gap",
                    target: spec.id,
                    title: "\(spec.title) recorded zero transitions",
                    detail: "No runtime transitions were observed for \(spec.component).",
                    recommendation: "Ensure the suite exercising \(spec.id) runs and drives transitions through StateMachineRecorder."
                )
            )
            return findings
        }

        if !illegalTransitions.isEmpty {
            let sample = illegalTransitions.prefix(3).map {
                "\($0.fromState) --[\($0.event)]--> \($0.toState) (case: \($0.caseID))"
            }.joined(separator: "; ")
            findings.append(
                HarnessImprovementFinding(
                    id: "sm:\(spec.id):illegal_transitions",
                    severity: .critical,
                    category: "state_legality",
                    target: spec.id,
                    title: "\(illegalTransitions.count) illegal transition(s) in \(spec.title)",
                    detail: "Observed transition(s) outside declared spec or with failed guard: \(sample).",
                    recommendation: "Inspect guard checks in \(spec.component) or update StateMachineSpec if the transition is valid."
                )
            )
        }

        if !invariantViolations.isEmpty {
            let failedNames = invariantViolations
                .flatMap { $0.invariants.filter { !$0.passed }.map(\.name) }
                .prefix(4)
                .joined(separator: ", ")
            findings.append(
                HarnessImprovementFinding(
                    id: "sm:\(spec.id):invariant_violations",
                    severity: .critical,
                    category: "invariant_violation",
                    target: spec.id,
                    title: "\(invariantViolations.count) invariant violation(s) in \(spec.title)",
                    detail: "Invariant check(s) failed: \(failedNames).",
                    recommendation: "Fix state consistency bug in \(spec.component) before shipping."
                )
            )
        }

        if !chatterLoops.isEmpty {
            findings.append(
                HarnessImprovementFinding(
                    id: "sm:\(spec.id):chatter",
                    severity: .warn,
                    category: "oscillation",
                    target: spec.id,
                    title: "\(chatterLoops.count) chatter loop(s) detected in \(spec.title)",
                    detail: chatterLoops.map(\.detail).joined(separator: "; "),
                    recommendation: "Verify hysteresis/cooldown or confirm oscillation was intentional stress testing."
                )
            )
        }

        if !unvisitedStates.isEmpty {
            findings.append(
                HarnessImprovementFinding(
                    id: "sm:\(spec.id):unvisited_states",
                    severity: .warn,
                    category: "coverage_gap",
                    target: spec.id,
                    title: "\(unvisitedStates.count) unvisited state(s) in \(spec.title)",
                    detail: "States never entered: \(unvisitedStates.joined(separator: ", ")).",
                    recommendation: "Add fault-injection or recovery test cases targeting \(unvisitedStates.joined(separator: ", "))."
                )
            )
        }

        if !unvisitedEdges.isEmpty {
            let preview = unvisitedEdges.prefix(5).map(\.key).joined(separator: "; ")
            let suffix = unvisitedEdges.count > 5 ? " (+\(unvisitedEdges.count - 5) more)" : ""
            findings.append(
                HarnessImprovementFinding(
                    id: "sm:\(spec.id):unvisited_edges",
                    severity: .info,
                    category: "edge_coverage_gap",
                    target: spec.id,
                    title: "\(unvisitedEdges.count) unvisited edge(s) in \(spec.title)",
                    detail: "Edges not exercised: \(preview)\(suffix).",
                    recommendation: "Expand sequence fuzzing or targeted transition drivers to traverse remaining edges."
                )
            )
        }

        if !deadEndStates.isEmpty {
            findings.append(
                HarnessImprovementFinding(
                    id: "sm:\(spec.id):dead_ends",
                    severity: .info,
                    category: "lifecycle_exit_gap",
                    target: spec.id,
                    title: "Visited state(s) never exited in \(spec.title)",
                    detail: "Non-terminal state(s) entered without observed exit: \(deadEndStates.joined(separator: ", ")).",
                    recommendation: "Add teardown/recovery transitions out of \(deadEndStates.joined(separator: ", "))."
                )
            )
        }

        return findings
    }
}
