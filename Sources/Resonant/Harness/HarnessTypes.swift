import Foundation

// MARK: - Suite & Run Results

enum HarnessRunStatus: String, Codable, Sendable {
    case passed
    case failed
    case warning
}

enum HarnessCaseStatus: String, Codable, Sendable {
    case passed
    case failed
    case skipped
}

struct HarnessAssertionResult: Codable, Sendable, Equatable {
    let name: String
    let passed: Bool
    let expected: String
    let actual: String
    let detail: String?

    init(
        name: String,
        passed: Bool,
        expected: String = "",
        actual: String = "",
        detail: String? = nil
    ) {
        self.name = name
        self.passed = passed
        self.expected = expected
        self.actual = actual
        self.detail = detail
    }
}

struct HarnessTraceSpan: Codable, Sendable, Equatable {
    let spanID: String
    let suiteID: String
    let caseID: String
    let name: String
    let startOffsetMs: Double
    let durationMs: Double
    let status: String
    let attributes: [String: String]
}

struct HarnessCaseResult: Codable, Sendable {
    let id: String
    let suiteID: String
    let name: String
    let status: HarnessCaseStatus
    let durationMs: Double
    let summary: String
    let assertions: [HarnessAssertionResult]
    let spans: [HarnessTraceSpan]
    let metrics: [String: Double]
    let metadata: [String: String]
    let errorMessage: String?
}

struct HarnessSuiteResult: Codable, Sendable {
    let id: String
    let title: String
    let description: String
    let durationMs: Double
    let totalCases: Int
    let passedCases: Int
    let failedCases: Int
    let skippedCases: Int
    let cases: [HarnessCaseResult]
}

// MARK: - Voice Model Telemetry

struct VoiceModelInfo: Codable, Sendable, Equatable {
    let id: String
    let displayName: String
    let description: String
    let isDownloaded: Bool
    let isLoaded: Bool
    let downloadSizeBytes: Int64
    let supportedLanguagesCount: Int
    let supportsAutoLanguageDetection: Bool
    let supportsDiskBackedURLTranscription: Bool
}

struct VoiceAudioDiagnostics: Codable, Sendable, Equatable {
    let durationSeconds: Double
    let sampleRate: Int
    let sampleCount: Int
    let peakRMSDb: Double
    let truePeak: Double
    let clipRatio: Double
    let meanRMSDb: Double
    let noiseFloorDb: Double
    let thresholdRMSDb: Double
    let speechSegmentCount: Int
    let voicedDurationSeconds: Double
    let segmenterSource: String
    let guidanceIssue: String?
}

struct VoiceVADSegment: Codable, Sendable, Equatable {
    let startSeconds: Double
    let endSeconds: Double
    let durationSeconds: Double
}

struct PostProcessingStageDiff: Codable, Sendable, Equatable {
    let stage: String
    let changed: Bool
    let beforeLengthBucket: String
    let afterLengthBucket: String
}

struct VoiceModelSampleTelemetry: Codable, Sendable {
    let sampleID: String
    let caseID: String
    let modelID: String
    let fixtureKind: String
    let expectedText: String
    let rawTranscript: String
    let processedText: String
    let audioSeconds: Double
    let coldLoadMs: Double?
    let decodeMs: Double
    let postProcessMs: Double
    let realTimeFactor: Double
    let wer: Double?
    let cer: Double?
    let tokenCount: Int
    let timingValid: Bool
    let timingAligned: Bool
    let boostApplied: Bool
    let boostReplacementCount: Int
    let qualityLintIssues: [String]
    let audioDiagnostics: VoiceAudioDiagnostics
    let vadSegments: [VoiceVADSegment]
    let waveformPeaks: [Double]
    let stageDiffs: [PostProcessingStageDiff]
    let passed: Bool
    let notes: String?
}

struct VoiceProbeResult: Codable, Sendable {
    let probeID: String
    let timestamp: String
    let modelID: String
    let inputPhrase: String
    let audioSource: String
    let rawTranscript: String
    let processedText: String
    let coldLoadMs: Double?
    let decodeMs: Double
    let postProcessMs: Double
    let totalMs: Double
    let audioSeconds: Double
    let realTimeFactor: Double
    let wer: Double?
    let cer: Double?
    let tokenCount: Int
    let timingValid: Bool
    let timingAligned: Bool
    let boostApplied: Bool
    let boostTermsRequested: [String]
    let qualityLintIssues: [String]
    let audioDiagnostics: VoiceAudioDiagnostics
    let vadSegments: [VoiceVADSegment]
    let waveformPeaks: [Double]
    let stageDiffs: [PostProcessingStageDiff]
    let installedModels: [VoiceModelInfo]
}

// MARK: - State Machine Telemetry & Analysis

struct StateMachineEdgeSpec: Codable, Sendable, Equatable, Hashable {
    let from: String
    let event: String
    let to: String

    var key: String { "\(from) --[\(event)]--> \(to)" }
}

struct StateMachineSpec: Codable, Sendable, Equatable {
    let id: String
    let title: String
    let component: String
    let initialState: String
    let terminalStates: [String]
    let states: [String]
    let allowedEdges: [StateMachineEdgeSpec]
}

struct StateInvariantCheck: Codable, Sendable, Equatable {
    let name: String
    let passed: Bool
    let detail: String?
}

struct StateTransitionRecord: Codable, Sendable, Equatable {
    let seq: Int
    let machineID: String
    let caseID: String
    let tsMs: Double
    let dwellMs: Double
    let fromState: String
    let event: String
    let toState: String
    let guardPassed: Bool
    let allowed: Bool
    let correlationID: String?
    let metadata: [String: String]
    let invariants: [StateInvariantCheck]
}

struct StateEdgeCount: Codable, Sendable, Equatable {
    let from: String
    let event: String
    let to: String
    let count: Int
}

struct StateChatterLoop: Codable, Sendable, Equatable {
    let states: [String]
    let startSeq: Int
    let endSeq: Int
    let detail: String
}

struct StateMachineAnalysis: Codable, Sendable {
    let machineID: String
    let title: String
    let component: String
    let spec: StateMachineSpec
    let transitionCount: Int
    let visitedStates: [String]
    let unvisitedStates: [String]
    let stateCoveragePct: Double
    let visitedEdges: [StateEdgeCount]
    let unvisitedEdges: [StateMachineEdgeSpec]
    let edgeCoveragePct: Double
    let illegalTransitions: [StateTransitionRecord]
    let invariantViolations: [StateTransitionRecord]
    let chatterLoops: [StateChatterLoop]
    let deadEndStates: [String]
    let maxDwellMs: Double
    let meanDwellMs: Double
    let healthScore: Double
    let findings: [HarnessImprovementFinding]
}

// MARK: - Improvement Findings & Primitives

enum FindingSeverity: String, Codable, Sendable {
    case critical
    case warn
    case info
}

struct HarnessImprovementFinding: Codable, Sendable, Equatable {
    let id: String
    let severity: FindingSeverity
    let category: String
    let target: String
    let title: String
    let detail: String
    let recommendation: String
}

struct HarnessPrimitiveDescriptor: Codable, Sendable, Equatable {
    let id: String
    let name: String
    let layer: String
    let sourcePath: String
    let summary: String
    let capabilities: [String]
}

// MARK: - Full Run Report

struct HarnessHardwareInfo: Codable, Sendable {
    let hostName: String
    let osVersion: String
    let architecture: String
    let logicalCores: Int
    let physicalMemoryGB: Double
    let gitBranch: String?
    let gitCommit: String?
}

struct HarnessAggregateMetrics: Codable, Sendable {
    let totalSuites: Int
    let totalCases: Int
    let passedCases: Int
    let failedCases: Int
    let skippedCases: Int
    let passRatePct: Double
    let durationMs: Double
    let avgVoiceRTF: Double?
    let avgVoiceWER: Double?
    let avgVoiceCER: Double?
    let voiceColdLoadMs: Double?
    let totalTransitions: Int
    let overallStateCoveragePct: Double
    let overallEdgeCoveragePct: Double
    let overallInvariantHealthPct: Double
    let illegalTransitionCount: Int
    let invariantViolationCount: Int
    let chatterLoopCount: Int
    let stateMachineHealthScore: Double
}

struct HarnessRunReport: Codable, Sendable {
    let schemaVersion: Int
    let runID: String
    let startedAt: String
    let finishedAt: String
    let status: HarnessRunStatus
    let suiteFilter: String
    let hardware: HarnessHardwareInfo
    let metrics: HarnessAggregateMetrics
    let installedModels: [VoiceModelInfo]
    let suites: [HarnessSuiteResult]
    let voiceSamples: [VoiceModelSampleTelemetry]
    let stateMachines: [StateMachineAnalysis]
    let transitions: [StateTransitionRecord]
    let findings: [HarnessImprovementFinding]
    let primitives: [HarnessPrimitiveDescriptor]
}

// MARK: - Catalog & NDJSON Streaming Events

struct HarnessCatalog: Codable, Sendable {
    let suites: [SuiteDescriptor]
    let stateMachines: [StateMachineSpec]
    let installedModels: [VoiceModelInfo]
    let primitives: [HarnessPrimitiveDescriptor]

    struct SuiteDescriptor: Codable, Sendable {
        let id: String
        let title: String
        let description: String
    }
}

struct HarnessStreamEnvelope: Codable, Sendable {
    let type: String
    let tsMs: Double
    let runID: String
    let payloadJSON: [String: HarnessJSONValue]
}

enum HarnessJSONValue: Codable, Sendable, Equatable {
    case string(String)
    case number(Double)
    case integer(Int)
    case bool(Bool)
    case array([HarnessJSONValue])
    case object([String: HarnessJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .integer(i)
        } else if let d = try? container.decode(Double.self) {
            self = .number(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let a = try? container.decode([HarnessJSONValue].self) {
            self = .array(a)
        } else if let o = try? container.decode([String: HarnessJSONValue].self) {
            self = .object(o)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .number(let n): try container.encode(n.isFinite ? n : 0)
        case .integer(let i): try container.encode(i)
        case .bool(let b): try container.encode(b)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        case .null: try container.encodeNil()
        }
    }
}
