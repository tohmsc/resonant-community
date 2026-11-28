import Foundation

/// Correlates state transitions across coupled state machines during a single E2E
/// operation using a shared `correlationID`, and verifies causal ordering invariants
/// across machine handoffs (e.g. CaptureTrigger -> DictationPrimitives -> NotchPresentation).
@MainActor
final class CrossMachineCausalTracer {
    struct HandoffLink: Sendable, Equatable {
        let machineID: String
        let expectedState: String
    }

    let correlationID: String
    private let bus: HarnessEventBus
    private var observedSteps: [(seq: Int, machineID: String, toState: String, event: String)] = []

    init(correlationID: String = "corr-\(UUID().uuidString.prefix(8).lowercased())", bus: HarnessEventBus) {
        self.correlationID = correlationID
        self.bus = bus
    }

    @discardableResult
    func record(
        on recorder: StateMachineRecorder,
        caseID: String,
        from fromState: String? = nil,
        event: String,
        to toState: String,
        guardPassed: Bool = true,
        invariants: [StateInvariantCheck] = []
    ) -> StateTransitionRecord {
        let tr = recorder.record(
            caseID: caseID,
            from: fromState,
            event: event,
            to: toState,
            guardPassed: guardPassed,
            correlationID: correlationID,
            metadata: ["causal_chain": "true"],
            invariants: invariants
        )
        observedSteps.append((seq: tr.seq, machineID: tr.machineID, toState: tr.toState, event: tr.event))
        return tr
    }

    /// Verifies that expected machine handoffs occurred in non-decreasing causal order.
    func verifyCausalChain(_ expectedLinks: [HandoffLink]) -> HarnessAssertionResult {
        var cursor = 0
        for link in expectedLinks {
            var foundIndex: Int?
            while cursor < observedSteps.count {
                let step = observedSteps[cursor]
                cursor += 1
                if step.machineID == link.machineID && step.toState == link.expectedState {
                    foundIndex = cursor - 1
                    break
                }
            }
            if foundIndex == nil {
                let actualSummary = observedSteps
                    .map { "\($0.machineID):\($0.toState)" }
                    .joined(separator: " -> ")
                return HarnessAssertionResult(
                    name: "causal_chain_\(correlationID)",
                    passed: false,
                    expected: expectedLinks.map { "\($0.machineID):\($0.expectedState)" }.joined(separator: " -> "),
                    actual: actualSummary
                )
            }
        }
        return HarnessAssertionResult(
            name: "causal_chain_\(correlationID)",
            passed: true,
            expected: "\(expectedLinks.count) ordered handoff(s)",
            actual: "\(observedSteps.count) correlated transition(s)"
        )
    }
}
