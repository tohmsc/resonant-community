import XCTest
@testable import Resonant

@MainActor
final class HarnessPrimitivesTests: XCTestCase {

    func testVirtualClockAdvancesDeterministically() {
        let epoch = Date(timeIntervalSince1970: 1_750_000_000)
        let clock = HarnessVirtualClock(epoch: epoch)
        XCTAssertEqual(clock.nowDate, epoch)
        let next = clock.advance(by: 1.6)
        XCTAssertEqual(next.timeIntervalSince(epoch), 1.6, accuracy: 1e-6)
    }

    func testStateMachineAnalyzerFlagsIllegalChatterAndUnvisited() {
        let spec = StateMachineSpec(
            id: "test_sm",
            title: "Test Machine",
            component: "Test",
            initialState: "idle",
            terminalStates: ["idle", "done"],
            states: ["idle", "active", "done", "never_seen"],
            allowedEdges: [
                StateMachineEdgeSpec(from: "idle", event: "start", to: "active"),
                StateMachineEdgeSpec(from: "active", event: "stop", to: "idle"),
                StateMachineEdgeSpec(from: "active", event: "finish", to: "done"),
            ]
        )
        let bus = HarnessEventBus(runID: "unit-test", streamNDJSON: false)
        let recorder = StateMachineRecorder(spec: spec, bus: bus)

        // Chatter loop idle <-> active twice
        recorder.record(caseID: "c1", from: "idle", event: "start", to: "active")
        recorder.record(caseID: "c1", from: "active", event: "stop", to: "idle")
        recorder.record(caseID: "c1", from: "idle", event: "start", to: "active")
        recorder.record(caseID: "c1", from: "active", event: "stop", to: "idle")
        // Illegal undeclared jump idle -> done
        recorder.record(
            caseID: "c1",
            from: "idle",
            event: "illegal_jump",
            to: "done",
            invariants: [StateInvariantCheck(name: "must_be_active", passed: false, detail: "jumped")]
        )

        let analysis = StateMachineAnalyzer.analyzeSingle(spec: spec, transitions: bus.allTransitions())
        XCTAssertEqual(analysis.illegalTransitions.count, 1)
        XCTAssertEqual(analysis.invariantViolations.count, 1)
        XCTAssertEqual(analysis.chatterLoops.count, 1)
        XCTAssertEqual(analysis.unvisitedStates, ["never_seen"])
        XCTAssertLessThan(analysis.healthScore, 50)
    }

    func testFuzzExplorerIsDeterministicForSameSeed() {
        let spec = StateMachineHarnessSuite.captureTriggerSpec
        let bus1 = HarnessEventBus(runID: "fuzz1", streamNDJSON: false)
        let rec1 = StateMachineRecorder(spec: spec, bus: bus1)
        let sum1 = StateMachineFuzzExplorer.explore(spec: spec, recorder: rec1, caseID: "c", seed: 77, steps: 20) { _, edge in
            (edge.to, true, [])
        }

        let bus2 = HarnessEventBus(runID: "fuzz2", streamNDJSON: false)
        let rec2 = StateMachineRecorder(spec: spec, bus: bus2)
        let sum2 = StateMachineFuzzExplorer.explore(spec: spec, recorder: rec2, caseID: "c", seed: 77, steps: 20) { _, edge in
            (edge.to, true, [])
        }

        XCTAssertEqual(sum1.stepsExecuted, 20)
        XCTAssertEqual(sum1.illegalCount, 0)
        XCTAssertEqual(
            bus1.allTransitions().map(\.toState),
            bus2.allTransitions().map(\.toState)
        )
    }

    func testCrossMachineCausalTracerValidatesOrdering() {
        let bus = HarnessEventBus(runID: "causal", streamNDJSON: false)
        let tracer = CrossMachineCausalTracer(bus: bus)
        let r1 = StateMachineRecorder(spec: StateMachineHarnessSuite.captureTriggerSpec, bus: bus)
        let r2 = StateMachineRecorder(spec: StateMachineHarnessSuite.notchPresentationSpec, bus: bus)

        tracer.record(on: r1, caseID: "c", from: "idle", event: "chord_down", to: "command_active")
        tracer.record(on: r2, caseID: "c", from: "idle", event: "start_recording", to: "recording")

        let ok = tracer.verifyCausalChain([
            .init(machineID: "capture_trigger", expectedState: "command_active"),
            .init(machineID: "notch_presentation", expectedState: "recording"),
        ])
        let wrongOrder = tracer.verifyCausalChain([
            .init(machineID: "notch_presentation", expectedState: "recording"),
            .init(machineID: "capture_trigger", expectedState: "command_active"),
        ])
        XCTAssertTrue(ok.passed)
        XCTAssertFalse(wrongOrder.passed)
    }

    func testSyntheticAudioFixtureWERAndWaveformPeaks() throws {
        XCTAssertEqual(
            SyntheticAudioFixtureGenerator.computeWER(
                reference: "Hello world today",
                hypothesis: "hello world tomorrow"
            ),
            0.3333,
            accuracy: 0.001
        )
        let peaks = SyntheticAudioFixtureGenerator.waveformPeaks(samples: [0.1, -0.8, 0.2, 0.5], buckets: 2)
        XCTAssertEqual(peaks.count, 2)
        XCTAssertEqual(peaks[0], 0.8, accuracy: 0.01)
        XCTAssertEqual(peaks[1], 0.5, accuracy: 0.01)

        // Spoken and ITN-formatted transcripts both score 0 WER against equivalent references
        let spoken = SyntheticAudioFixtureGenerator.bestWERAndCER(
            references: [
                "The budget is two hundred fifty dollars and growth reached twelve percent.",
                "The budget is $250 and growth reached 12%.",
            ],
            hypothesis: "The budget is two hundred fifty dollars and growth reached twelve percent."
        )
        let formatted = SyntheticAudioFixtureGenerator.bestWERAndCER(
            references: [
                "The budget is two hundred fifty dollars and growth reached twelve percent.",
                "The budget is $250 and growth reached 12%.",
            ],
            hypothesis: "The budget is $250 and growth reached 12%."
        )
        let wrong = SyntheticAudioFixtureGenerator.bestWERAndCER(
            references: [
                "The budget is two hundred fifty dollars and growth reached twelve percent.",
                "The budget is $250 and growth reached 12%.",
            ],
            hypothesis: "Completely unrelated words."
        )
        XCTAssertEqual(spoken?.wer ?? -1, 0, accuracy: 1e-6)
        XCTAssertEqual(formatted?.wer ?? -1, 0, accuracy: 1e-6)
        XCTAssertGreaterThan(wrong?.wer ?? 0, 0.5)
    }

    func testFaultInjectorConsumesArmedFaultOnce() throws {
        let injector = HarnessFaultInjector()
        injector.arm("net", fault: .injectedNetworkError(statusCode: 503, detail: "down"))
        XCTAssertThrowsError(try injector.consume("net"))
        XCTAssertNoThrow(try injector.consume("net"))
        XCTAssertEqual(injector.triggeredPoints, ["net"])

        injector.arm("retry", fault: .injectedLoadFailure(modelID: "m1"), count: 2)
        XCTAssertThrowsError(try injector.consume("retry"))
        XCTAssertThrowsError(try injector.consume("retry"))
        XCTAssertNoThrow(try injector.consume("retry"))
    }
}
