import Foundation

@MainActor
protocol HarnessSuite: Sendable {
    var id: String { get }
    var title: String { get }
    var description: String { get }
    func run(context: HarnessRunContext) async -> HarnessSuiteResult
}

/// Shared execution context passed across suites in a single harness run.
/// Caches loaded CoreML voice adapters so cold load is measured once and
/// warm inference is shared cleanly across `voice_models` and `dictation_e2e`.
@MainActor
final class HarnessRunContext {
    let bus: HarnessEventBus
    let audioCacheDir: URL
    private var loadedAdapters: [String: (adapter: any Transcriber, coldLoadMs: Double)] = [:]

    init(bus: HarnessEventBus, audioCacheDir: URL = SyntheticAudioFixtureGenerator.defaultCacheDirectory()) {
        self.bus = bus
        self.audioCacheDir = audioCacheDir
    }

    func inventoryModels() -> [VoiceModelInfo] {
        let registry = ModelRegistry(captureAnalytics: { _, _ in })
        return registry.all.map { adapter in
            let cachedLoaded = loadedAdapters[adapter.id]?.adapter.isLoaded ?? adapter.isLoaded
            return VoiceModelInfo(
                id: adapter.id,
                displayName: adapter.displayName,
                description: adapter.description,
                isDownloaded: adapter.isDownloaded,
                isLoaded: cachedLoaded,
                downloadSizeBytes: adapter.downloadSizeBytes,
                supportedLanguagesCount: adapter.supportedLanguageCodes.count,
                supportsAutoLanguageDetection: adapter.supportsAutoLanguageDetection,
                supportsDiskBackedURLTranscription: adapter.supportsDiskBackedURLTranscription
            )
        }
    }

    func adapter(for modelID: String) async throws -> (adapter: any Transcriber, coldLoadMs: Double?) {
        if let existing = loadedAdapters[modelID] {
            return (existing.adapter, nil)
        }
        let registry = ModelRegistry(captureAnalytics: { _, _ in })
        guard let adapter = registry.all.first(where: { $0.id == modelID }) else {
            throw TranscriberError.notDownloaded
        }
        guard adapter.isDownloaded else {
            throw TranscriberError.notDownloaded
        }
        let sw = HarnessStopwatch()
        try await adapter.load()
        let loadMs = HarnessStatsMath.round2(sw.elapsedMs())
        loadedAdapters[modelID] = (adapter, loadMs)
        return (adapter, loadMs)
    }
}

struct HarnessCase {
    let id: String
    let name: String
    let body: @MainActor () async throws -> HarnessCaseOutcome

    init(_ id: String, _ name: String, _ body: @escaping @MainActor () async throws -> HarnessCaseOutcome) {
        self.id = id
        self.name = name
        self.body = body
    }
}

@MainActor
enum HarnessCaseRunner {
    static func executeSuite(
        id: String,
        title: String,
        description: String,
        context: HarnessRunContext,
        cases: [HarnessCase]
    ) async -> HarnessSuiteResult {
        context.bus.emit(
            type: "suite_started",
            payload: [
                "suiteID": .string(id),
                "title": .string(title),
                "totalCases": .integer(cases.count),
            ]
        )
        let suiteStopwatch = HarnessStopwatch()
        var results: [HarnessCaseResult] = []

        for item in cases {
            let fullCaseID = "\(id).\(item.id)"
            context.bus.emit(
                type: "case_started",
                payload: [
                    "suiteID": .string(id),
                    "caseID": .string(fullCaseID),
                    "name": .string(item.name),
                ]
            )
            let caseStopwatch = HarnessStopwatch()
            let caseResult: HarnessCaseResult
            do {
                let outcome = try await item.body()
                let durationMs = HarnessStatsMath.round2(caseStopwatch.elapsedMs())
                let allAssertionsPass = outcome.assertions.allSatisfy(\.passed)
                let status: HarnessCaseStatus = outcome.skipped
                    ? .skipped
                    : (allAssertionsPass ? .passed : .failed)
                let failedDetails = outcome.assertions
                    .filter { !$0.passed }
                    .map { "\($0.name): expected \($0.expected), got \($0.actual)" }
                    .joined(separator: "; ")
                caseResult = HarnessCaseResult(
                    id: fullCaseID,
                    suiteID: id,
                    name: item.name,
                    status: status,
                    durationMs: durationMs,
                    summary: outcome.summary,
                    assertions: outcome.assertions,
                    spans: context.bus.spans(forCase: fullCaseID),
                    metrics: outcome.metrics,
                    metadata: outcome.metadata,
                    errorMessage: failedDetails.isEmpty ? nil : failedDetails
                )
            } catch {
                let durationMs = HarnessStatsMath.round2(caseStopwatch.elapsedMs())
                caseResult = HarnessCaseResult(
                    id: fullCaseID,
                    suiteID: id,
                    name: item.name,
                    status: .failed,
                    durationMs: durationMs,
                    summary: "Case threw error: \(error.localizedDescription)",
                    assertions: [
                        HarnessAssertionResult(
                            name: "no_unhandled_error",
                            passed: false,
                            expected: "no error",
                            actual: error.localizedDescription
                        )
                    ],
                    spans: context.bus.spans(forCase: fullCaseID),
                    metrics: [:],
                    metadata: [:],
                    errorMessage: error.localizedDescription
                )
            }

            results.append(caseResult)
            context.bus.emit(
                type: "case_finished",
                payload: [
                    "suiteID": .string(id),
                    "caseID": .string(fullCaseID),
                    "name": .string(item.name),
                    "status": .string(caseResult.status.rawValue),
                    "durationMs": .number(caseResult.durationMs),
                    "summary": .string(caseResult.summary),
                ]
            )
        }

        let passed = results.filter { $0.status == .passed }.count
        let failed = results.filter { $0.status == .failed }.count
        let skipped = results.filter { $0.status == .skipped }.count
        let suiteDuration = HarnessStatsMath.round2(suiteStopwatch.elapsedMs())

        context.bus.emit(
            type: "suite_finished",
            payload: [
                "suiteID": .string(id),
                "totalCases": .integer(results.count),
                "passedCases": .integer(passed),
                "failedCases": .integer(failed),
                "skippedCases": .integer(skipped),
                "durationMs": .number(suiteDuration),
            ]
        )

        return HarnessSuiteResult(
            id: id,
            title: title,
            description: description,
            durationMs: suiteDuration,
            totalCases: results.count,
            passedCases: passed,
            failedCases: failed,
            skippedCases: skipped,
            cases: results
        )
    }

    static func measureSpan<T>(
        bus: HarnessEventBus,
        suiteID: String,
        caseID: String,
        name: String,
        attributes: [String: String] = [:],
        operation: () async throws -> T
    ) async rethrows -> T {
        let startOffset = bus.currentOffsetMs
        let sw = HarnessStopwatch()
        do {
            let value = try await operation()
            bus.recordSpan(
                HarnessTraceSpan(
                    spanID: UUID().uuidString.lowercased(),
                    suiteID: suiteID,
                    caseID: caseID,
                    name: name,
                    startOffsetMs: startOffset,
                    durationMs: HarnessStatsMath.round2(sw.elapsedMs()),
                    status: "ok",
                    attributes: attributes
                )
            )
            return value
        } catch {
            bus.recordSpan(
                HarnessTraceSpan(
                    spanID: UUID().uuidString.lowercased(),
                    suiteID: suiteID,
                    caseID: caseID,
                    name: name,
                    startOffsetMs: startOffset,
                    durationMs: HarnessStatsMath.round2(sw.elapsedMs()),
                    status: "error",
                    attributes: attributes.merging(["error": error.localizedDescription]) { _, new in new }
                )
            )
            throw error
        }
    }
}

struct HarnessCaseOutcome {
    var summary: String
    var assertions: [HarnessAssertionResult]
    var metrics: [String: Double] = [:]
    var metadata: [String: String] = [:]
    var skipped: Bool = false
}

enum HarnessHardwareProbe {
    static func collect() -> HarnessHardwareInfo {
        let info = ProcessInfo.processInfo
        let osVer = info.operatingSystemVersion
        let osString = "macOS \(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif

        let physicalGB = HarnessStatsMath.round2(Double(info.physicalMemory) / 1_073_741_824.0)
        let gitBranch = runGit(["rev-parse", "--abbrev-ref", "HEAD"])
        let gitCommit = runGit(["rev-parse", "--short", "HEAD"])

        return HarnessHardwareInfo(
            hostName: info.hostName,
            osVersion: osString,
            architecture: arch,
            logicalCores: info.processorCount,
            physicalMemoryGB: physicalGB,
            gitBranch: gitBranch,
            gitCommit: gitCommit
        )
    }

    private static func runGit(_ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (out?.isEmpty == false) ? out : nil
    }
}
