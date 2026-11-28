import Foundation

/// Deterministic seeded PRNG (SplitMix64) so state-machine fuzz exploration
/// reproduces exact failure/transition sequences across runs.
struct HarnessSeededRNG: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64 = 0x5245_534F_4E41_4E54) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(upperBound: Int) -> Int {
        guard upperBound > 0 else { return 0 }
        return Int(next() % UInt64(upperBound))
    }
}

/// Deterministic seeded fuzz explorer over any declared `StateMachineSpec`.
/// Explores reachable paths across `steps` randomized event selections while
/// exercising legal edges, self-loops, resets, and invariant callbacks.
enum StateMachineFuzzExplorer {
    struct Summary: Sendable {
        let machineID: String
        let stepsExecuted: Int
        let uniqueStatesVisited: Int
        let uniqueEdgesVisited: Int
        let illegalCount: Int
        let invariantFailures: Int
    }

    /// Drives a state machine model via a step closure that maps `(currentState, candidateEdge)`
    /// to `(actualNextState, guardPassed, invariants)`.
    @MainActor
    static func explore(
        spec: StateMachineSpec,
        recorder: StateMachineRecorder,
        caseID: String,
        seed: UInt64,
        steps: Int,
        stepHandler: (_ currentState: String, _ edge: StateMachineEdgeSpec) -> (nextState: String, guardPassed: Bool, invariants: [StateInvariantCheck])
    ) -> Summary {
        var rng = HarnessSeededRNG(seed: seed)
        recorder.resetToInitial(caseID: caseID)

        var current = spec.initialState
        var previousFromState: String?
        var visitedStates: Set<String> = [current]
        var visitedEdges: Set<StateMachineEdgeSpec> = []
        var illegalCount = 0
        var invariantFailures = 0

        for stepIdx in 0..<steps {
            let outgoing = spec.allowedEdges.filter { $0.from == current }
            guard !outgoing.isEmpty else {
                // Reset back to initial when hitting a sink state so exploration continues.
                current = spec.initialState
                previousFromState = nil
                recorder.resetToInitial(caseID: caseID)
                continue
            }

            // Maximize edge coverage first, then avoid trivial 2-state A <-> B ping-pong
            // when alternative multi-state paths exist from the current state.
            let unvisitedOutgoing = outgoing.filter { !visitedEdges.contains($0) }
            let basePool = unvisitedOutgoing.isEmpty ? outgoing : unvisitedOutgoing
            let nonReversing = basePool.filter { $0.to != previousFromState || $0.to == current }
            let pool = nonReversing.isEmpty ? basePool : nonReversing
            let chosen = pool[rng.nextInt(upperBound: pool.count)]

            let outcome = stepHandler(current, chosen)
            let record = recorder.record(
                caseID: caseID,
                from: current,
                event: chosen.event,
                to: outcome.nextState,
                guardPassed: outcome.guardPassed,
                metadata: ["fuzz_step": "\(stepIdx)", "seed": "\(seed)"],
                invariants: outcome.invariants
            )
            if !record.allowed { illegalCount += 1 }
            if outcome.invariants.contains(where: { !$0.passed }) { invariantFailures += 1 }

            if outcome.nextState != current {
                previousFromState = current
            }
            current = outcome.nextState
            visitedStates.insert(current)
            visitedEdges.insert(StateMachineEdgeSpec(from: record.fromState, event: record.event, to: record.toState))
        }

        return Summary(
            machineID: spec.id,
            stepsExecuted: steps,
            uniqueStatesVisited: visitedStates.count,
            uniqueEdgesVisited: visitedEdges.count,
            illegalCount: illegalCount,
            invariantFailures: invariantFailures
        )
    }
}
