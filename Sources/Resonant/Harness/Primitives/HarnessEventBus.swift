import Foundation
import os

/// Observable NDJSON event bus and telemetry sink for harness runs.
/// Emits events immediately to stdout when streaming is enabled and preserves
/// all typed records for structured JSON reports and post-run state-machine analysis.
final class HarnessEventBus: @unchecked Sendable {
    private struct State {
        var seq: Int = 0
        var spans: [HarnessTraceSpan] = []
        var transitions: [StateTransitionRecord] = []
        var voiceSamples: [VoiceModelSampleTelemetry] = []
        var extraFindings: [HarnessImprovementFinding] = []
        var eventLines: [String] = []
    }

    let runID: String
    private let streamNDJSON: Bool
    private let stopwatch = HarnessStopwatch()
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()

    init(runID: String, streamNDJSON: Bool) {
        self.runID = runID
        self.streamNDJSON = streamNDJSON
    }

    var currentOffsetMs: Double {
        HarnessStatsMath.round2(stopwatch.elapsedMs())
    }

    func emit(type: String, payload: [String: HarnessJSONValue]) {
        let ts = currentOffsetMs
        let envelope = HarnessStreamEnvelope(
            type: type,
            tsMs: ts,
            runID: runID,
            payloadJSON: payload
        )
        guard let data = try? encoder.encode(envelope),
              let line = String(data: data, encoding: .utf8) else {
            return
        }
        state.withLock { $0.eventLines.append(line) }
        if streamNDJSON {
            if let outData = (line + "\n").data(using: .utf8) {
                FileHandle.standardOutput.write(outData)
                fflush(stdout)
            }
        }
    }

    func recordSpan(_ span: HarnessTraceSpan) {
        state.withLock { $0.spans.append(span) }
        emit(
            type: "span",
            payload: [
                "spanID": .string(span.spanID),
                "suiteID": .string(span.suiteID),
                "caseID": .string(span.caseID),
                "name": .string(span.name),
                "startOffsetMs": .number(span.startOffsetMs),
                "durationMs": .number(span.durationMs),
                "status": .string(span.status),
            ]
        )
    }

    func nextTransitionSeq() -> Int {
        state.withLock { state in
            state.seq += 1
            return state.seq
        }
    }

    func recordTransition(_ transition: StateTransitionRecord) {
        state.withLock { $0.transitions.append(transition) }
        let invariantsOk = transition.invariants.allSatisfy(\.passed)
        emit(
            type: "state_transition",
            payload: [
                "seq": .integer(transition.seq),
                "machineID": .string(transition.machineID),
                "caseID": .string(transition.caseID),
                "fromState": .string(transition.fromState),
                "event": .string(transition.event),
                "toState": .string(transition.toState),
                "guardPassed": .bool(transition.guardPassed),
                "allowed": .bool(transition.allowed),
                "invariantsPassed": .bool(invariantsOk),
                "dwellMs": .number(transition.dwellMs),
                "correlationID": transition.correlationID.map(HarnessJSONValue.string) ?? .null,
            ]
        )
    }

    func recordVoiceSample(_ sample: VoiceModelSampleTelemetry) {
        state.withLock { $0.voiceSamples.append(sample) }
        emit(
            type: "voice_model_sample",
            payload: [
                "sampleID": .string(sample.sampleID),
                "caseID": .string(sample.caseID),
                "modelID": .string(sample.modelID),
                "fixtureKind": .string(sample.fixtureKind),
                "audioSeconds": .number(sample.audioSeconds),
                "decodeMs": .number(sample.decodeMs),
                "realTimeFactor": .number(sample.realTimeFactor),
                "wer": sample.wer.map(HarnessJSONValue.number) ?? .null,
                "cer": sample.cer.map(HarnessJSONValue.number) ?? .null,
                "passed": .bool(sample.passed),
            ]
        )
    }

    func recordFinding(_ finding: HarnessImprovementFinding) {
        state.withLock { $0.extraFindings.append(finding) }
        emit(
            type: "improvement_finding",
            payload: [
                "id": .string(finding.id),
                "severity": .string(finding.severity.rawValue),
                "category": .string(finding.category),
                "target": .string(finding.target),
                "title": .string(finding.title),
            ]
        )
    }

    func spans(forCase caseID: String) -> [HarnessTraceSpan] {
        state.withLock { $0.spans.filter { $0.caseID == caseID } }
    }

    func allTransitions() -> [StateTransitionRecord] {
        state.withLock { $0.transitions }
    }

    func allVoiceSamples() -> [VoiceModelSampleTelemetry] {
        state.withLock { $0.voiceSamples }
    }

    func allExtraFindings() -> [HarnessImprovementFinding] {
        state.withLock { $0.extraFindings }
    }

    func allEventLines() -> [String] {
        state.withLock { $0.eventLines }
    }
}
