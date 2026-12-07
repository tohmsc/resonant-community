import Foundation

/// Headless CLI entrypoint for `--test-harness`:
/// - `Resonant --test-harness list`
/// - `Resonant --test-harness run [--suite <id|all>] [--output <dir>] [--stream-ndjson]`
/// - `Resonant --test-harness probe --text <phrase> [--model <id>] [--wav <path>] [--vocab <csv>] [--itn true|false] [--fillers true|false] [--punctuation true|false]`
@MainActor
enum HarnessCLI {
    static let registeredPrimitives: [HarnessPrimitiveDescriptor] = [
        HarnessPrimitiveDescriptor(
            id: "harness_clock",
            name: "HarnessVirtualClock & Stopwatch",
            layer: "timing",
            sourcePath: "Sources/Resonant/Harness/Primitives/HarnessClock.swift",
            summary: "Deterministic virtual clock for state-machine dwell/hold windows plus monotonic ContinuousClock span benchmarking and percentile math.",
            capabilities: ["deterministic_time", "monotonic_spans", "percentiles"]
        ),
        HarnessPrimitiveDescriptor(
            id: "harness_event_bus",
            name: "HarnessEventBus (NDJSON Stream)",
            layer: "observability",
            sourcePath: "Sources/Resonant/Harness/Primitives/HarnessEventBus.swift",
            summary: "Lock-safe real-time event emitter outputting line-delimited JSON spans, state transitions, voice samples, and findings.",
            capabilities: ["ndjson_streaming", "span_collection", "live_sse_bridge"]
        ),
        HarnessPrimitiveDescriptor(
            id: "state_machine_observer",
            name: "StateMachineRecorder & StateMachineAnalyzer",
            layer: "state_machines",
            sourcePath: "Sources/Resonant/Harness/Primitives/StateMachineObserver.swift",
            summary: "Instruments state transitions against declared StateMachineSpecs and analyzes coverage, illegal edges, invariants, chatter loops, and dead-end states after every run.",
            capabilities: ["edge_legality", "invariant_checking", "chatter_detection", "coverage_analysis"]
        ),
        HarnessPrimitiveDescriptor(
            id: "harness_sandbox",
            name: "HarnessSandbox",
            layer: "isolation",
            sourcePath: "Sources/Resonant/Harness/Primitives/HarnessSandbox.swift",
            summary: "Per-case isolated temp directory, SwiftData DataStore override, ArchiveWriter root, and containment checks protecting live app data.",
            capabilities: ["swiftdata_isolation", "archive_isolation", "containment_guard"]
        ),
        HarnessPrimitiveDescriptor(
            id: "synthetic_audio_fixture_generator",
            name: "SyntheticAudioFixtureGenerator",
            layer: "voice_acoustics",
            sourcePath: "Sources/Resonant/Harness/Primitives/SyntheticAudioFixtureGenerator.swift",
            summary: "Synthesizes cached 16 kHz mono WAV speech via macOS say+afconvert plus pure DSP negative fixtures (silence, clipping, noisy floor), computes waveform peaks, WER, CER, and token timing validation.",
            capabilities: ["tts_wav_synthesis", "dsp_negative_fixtures", "wer_cer", "waveform_peaks", "timing_alignment"]
        ),
        HarnessPrimitiveDescriptor(
            id: "state_machine_fuzz_explorer",
            name: "StateMachineFuzzExplorer",
            layer: "state_machines",
            sourcePath: "Sources/Resonant/Harness/Primitives/StateMachineFuzzExplorer.swift",
            summary: "Deterministic SplitMix64 seeded explorer that walks reachable state-graph paths with coverage bias while enforcing edge legality and state invariants.",
            capabilities: ["seeded_prng", "coverage_biased_fuzzing", "invariant_stress"]
        ),
        HarnessPrimitiveDescriptor(
            id: "fault_injection_primitive",
            name: "HarnessFaultInjector",
            layer: "resilience",
            sourcePath: "Sources/Resonant/Harness/Primitives/FaultInjectionPrimitive.swift",
            summary: "Armed fault and failure seam injector for testing download errors, load timeouts, disk-full guards, and HTTP webhook recovery.",
            capabilities: ["armed_faults", "one_shot_consume", "recovery_testing"]
        ),
        HarnessPrimitiveDescriptor(
            id: "cross_machine_causal_tracer",
            name: "CrossMachineCausalTracer",
            layer: "observability",
            sourcePath: "Sources/Resonant/Harness/Primitives/CrossMachineCausalTracer.swift",
            summary: "Correlates transitions across coupled state machines via shared correlationID and asserts causal handoff ordering.",
            capabilities: ["correlation_id", "causal_handoff_assertion", "multi_machine_tracing"]
        ),
    ]

    static func allSuites() -> [any HarnessSuite] {
        [
            VoiceModelHarnessSuite(),
            StateMachineHarnessSuite(),
            TextProcessingHarnessSuite(),
            DictationE2EHarnessSuite(),
            MeetingsHarnessSuite(),
            WorkspaceFeaturesHarnessSuite(),
            APIMCPWebUIHarnessSuite(),
        ]
    }

    static func run(arguments: [String]) async -> Int32 {
        let subArgs = argumentsAfterFlag(arguments, flag: "--test-harness")
        let subcommand = subArgs.first ?? "list"

        do {
            switch subcommand {
            case "list":
                return try runList()
            case "run":
                return try await runSuites(args: Array(subArgs.dropFirst()))
            case "probe":
                return try await runProbe(args: Array(subArgs.dropFirst()))
            case "telemetry-check":
                return try await runTelemetryCheck(args: Array(subArgs.dropFirst()))
            default:
                fputs("Unknown --test-harness subcommand: \(subcommand)\n", stderr)
                return 2
            }
        } catch {
            fputs("Harness error: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func runList() throws -> Int32 {
        let bus = HarnessEventBus(runID: "catalog", streamNDJSON: false)
        let context = HarnessRunContext(bus: bus)
        let catalog = HarnessCatalog(
            suites: allSuites().map {
                HarnessCatalog.SuiteDescriptor(id: $0.id, title: $0.title, description: $0.description)
            },
            stateMachines: StateMachineHarnessSuite.allSpecs,
            installedModels: context.inventoryModels(),
            primitives: registeredPrimitives
        )
        try writeJSONToStdout(catalog)
        return 0
    }

    private static func runSuites(args: [String]) async throws -> Int32 {
        let suiteFilter = flagValue(args, name: "--suite") ?? "all"
        let outputDirPath = flagValue(args, name: "--output")
        let streamNDJSON = args.contains("--stream-ndjson")

        let runID = makeRunID()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let startedAt = iso.string(from: Date())

        let bus = HarnessEventBus(runID: runID, streamNDJSON: streamNDJSON)
        let context = HarnessRunContext(bus: bus)
        let runStopwatch = HarnessStopwatch()

        let requestedIDs = Set(
            suiteFilter
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        let selectedSuites: [any HarnessSuite]
        if suiteFilter == "all" || requestedIDs.isEmpty {
            selectedSuites = allSuites()
        } else {
            selectedSuites = allSuites().filter { requestedIDs.contains($0.id) }
        }
        guard !selectedSuites.isEmpty else {
            fputs("No matching suites for filter: \(suiteFilter)\n", stderr)
            return 2
        }

        bus.emit(
            type: "run_started",
            payload: [
                "suiteFilter": .string(suiteFilter),
                "totalSuites": .integer(selectedSuites.count),
                "startedAt": .string(startedAt),
            ]
        )

        var suiteResults: [HarnessSuiteResult] = []
        for suite in selectedSuites {
            let result = await suite.run(context: context)
            suiteResults.append(result)
        }

        let transitions = bus.allTransitions()
        let voiceSamples = bus.allVoiceSamples()
        let analyses = StateMachineAnalyzer.analyze(
            specs: StateMachineHarnessSuite.allSpecs,
            transitions: transitions
        )

        for analysis in analyses {
            bus.emit(
                type: "state_machine_analysis",
                payload: [
                    "machineID": .string(analysis.machineID),
                    "stateCoveragePct": .number(analysis.stateCoveragePct),
                    "edgeCoveragePct": .number(analysis.edgeCoveragePct),
                    "healthScore": .number(analysis.healthScore),
                    "illegalCount": .integer(analysis.illegalTransitions.count),
                    "invariantViolationCount": .integer(analysis.invariantViolations.count),
                    "chatterCount": .integer(analysis.chatterLoops.count),
                ]
            )
        }

        let analysisFindings = analyses.flatMap(\.findings)
        for finding in analysisFindings {
            bus.emit(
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
        let allFindings = analysisFindings + bus.allExtraFindings()

        let totalCases = suiteResults.reduce(0) { $0 + $1.totalCases }
        let passedCases = suiteResults.reduce(0) { $0 + $1.passedCases }
        let failedCases = suiteResults.reduce(0) { $0 + $1.failedCases }
        let skippedCases = suiteResults.reduce(0) { $0 + $1.skippedCases }
        let passRatePct = totalCases > 0
            ? HarnessStatsMath.round2(Double(passedCases) / Double(totalCases) * 100.0)
            : 0

        let rtfs = voiceSamples.map(\.realTimeFactor)
        let wers = voiceSamples.compactMap(\.wer)
        let cers = voiceSamples.compactMap(\.cer)
        let coldLoads = voiceSamples.compactMap(\.coldLoadMs)

        let activeAnalyses = analyses.filter { $0.transitionCount > 0 }
        let overallStateCov = activeAnalyses.isEmpty
            ? 0
            : HarnessStatsMath.round2(HarnessStatsMath.mean(activeAnalyses.map(\.stateCoveragePct)))
        let overallEdgeCov = activeAnalyses.isEmpty
            ? 0
            : HarnessStatsMath.round2(HarnessStatsMath.mean(activeAnalyses.map(\.edgeCoveragePct)))
        let totalIllegal = analyses.reduce(0) { $0 + $1.illegalTransitions.count }
        let totalInvariantViolations = analyses.reduce(0) { $0 + $1.invariantViolations.count }
        let totalChatter = analyses.reduce(0) { $0 + $1.chatterLoops.count }
        let healthScore = activeAnalyses.isEmpty
            ? 0
            : HarnessStatsMath.round2(HarnessStatsMath.mean(activeAnalyses.map(\.healthScore)))
        let invariantHealthPct = transitions.isEmpty
            ? 100.0
            : HarnessStatsMath.round2(
                Double(transitions.count - totalInvariantViolations - totalIllegal) / Double(transitions.count) * 100.0
            )

        let runDurationMs = HarnessStatsMath.round2(runStopwatch.elapsedMs())
        let status: HarnessRunStatus = (failedCases == 0 && totalIllegal == 0 && totalInvariantViolations == 0)
            ? .passed
            : .failed

        let aggregate = HarnessAggregateMetrics(
            totalSuites: suiteResults.count,
            totalCases: totalCases,
            passedCases: passedCases,
            failedCases: failedCases,
            skippedCases: skippedCases,
            passRatePct: passRatePct,
            durationMs: runDurationMs,
            avgVoiceRTF: rtfs.isEmpty ? nil : HarnessStatsMath.round4(HarnessStatsMath.mean(rtfs)),
            avgVoiceWER: wers.isEmpty ? nil : HarnessStatsMath.round4(HarnessStatsMath.mean(wers)),
            avgVoiceCER: cers.isEmpty ? nil : HarnessStatsMath.round4(HarnessStatsMath.mean(cers)),
            voiceColdLoadMs: coldLoads.first,
            totalTransitions: transitions.count,
            overallStateCoveragePct: overallStateCov,
            overallEdgeCoveragePct: overallEdgeCov,
            overallInvariantHealthPct: invariantHealthPct,
            illegalTransitionCount: totalIllegal,
            invariantViolationCount: totalInvariantViolations,
            chatterLoopCount: totalChatter,
            stateMachineHealthScore: healthScore
        )

        let finishedAt = iso.string(from: Date())
        let report = HarnessRunReport(
            schemaVersion: 1,
            runID: runID,
            startedAt: startedAt,
            finishedAt: finishedAt,
            status: status,
            suiteFilter: suiteFilter,
            hardware: HarnessHardwareProbe.collect(),
            metrics: aggregate,
            installedModels: context.inventoryModels(),
            suites: suiteResults,
            voiceSamples: voiceSamples,
            stateMachines: analyses,
            transitions: transitions,
            findings: allFindings,
            primitives: registeredPrimitives
        )

        bus.emit(
            type: "run_finished",
            payload: [
                "status": .string(status.rawValue),
                "passRatePct": .number(passRatePct),
                "durationMs": .number(runDurationMs),
                "totalCases": .integer(totalCases),
                "passedCases": .integer(passedCases),
                "failedCases": .integer(failedCases),
                "stateMachineHealthScore": .number(healthScore),
            ]
        )

        if let outputDirPath {
            let outDir = URL(fileURLWithPath: outputDirPath, isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let reportData = try encoder.encode(report)
            try reportData.write(to: outDir.appendingPathComponent("report.json"), options: [.atomic])
            let ndjson = bus.allEventLines().joined(separator: "\n") + "\n"
            try ndjson.write(to: outDir.appendingPathComponent("events.ndjson"), atomically: true, encoding: .utf8)
        }

        if !streamNDJSON {
            try writeJSONToStdout(report)
        }

        return status == .passed ? 0 : 1
    }

    private static func runProbe(args: [String]) async throws -> Int32 {
        let phrase = flagValue(args, name: "--text") ?? "Testing local Parakeet voice model telemetry."
        let modelID = flagValue(args, name: "--model") ?? "parakeet-tdt-0.6b-v3"
        let wavPath = flagValue(args, name: "--wav")
        let vocabRaw = flagValue(args, name: "--vocab") ?? ""
        let vocabTerms = vocabRaw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let itn = boolFlag(args, name: "--itn", defaultValue: true)
        let fillers = boolFlag(args, name: "--fillers", defaultValue: true)
        let punctuation = boolFlag(args, name: "--punctuation", defaultValue: true)

        let result = try await VoiceModelHarnessSuite.runInteractiveProbe(
            phrase: phrase,
            modelID: modelID,
            wavPath: wavPath,
            vocabTerms: vocabTerms,
            removeFillers: fillers,
            itnEnabled: itn,
            autoPunctuation: punctuation
        )
        try writeJSONToStdout(result)
        return 0
    }

    private struct TelemetryCheckReport: Encodable {
        let appEnvironment: String
        let bundleIdentifier: String
        let appVersion: String
        let buildNumber: String
        let installId: String
        let postHogKeyPresent: Bool
        let postHogConfigured: Bool
        let postHogHost: String
        let sentryDSNPresent: Bool
        let sentryConfigured: Bool
        let sentryEnvironment: String
        let sentryProject: String?
        let analyticsEnabled: Bool
        let extendedTelemetryEnabled: Bool
        let crashDiagnosticsEnabled: Bool
        let hipaaMode: Bool
        let localTelemetryMirrorEnabled: Bool
        let localTelemetryDirectory: String
        let dictationLatencyLoggingEnabled: Bool
        let selfTestSent: Bool
        let localMirrorVerified: Bool
    }

    private static func runTelemetryCheck(args: [String]) async throws -> Int32 {
        let shouldSend = args.contains("--send")
        let environment = AppRuntime.appEnvironment
        if shouldSend && environment != .development {
            fputs("Error: --send is only permitted in development builds.\n", stderr)
            return 2
        }

        let settings = SettingsManager.shared
        let analytics = AnalyticsManager.shared
        let sentry = SentryManager.shared
        let mirror = LocalTelemetryMirror.shared

        var selfTestSent = false
        var localMirrorVerified = false

        if shouldSend {
            sentry.syncConfiguration(userId: settings.userId, email: nil)
            analytics.setup()
            analytics.capture("dev_telemetry_self_test", properties: [
                "self_test": true,
                "source": "HarnessCLI",
            ])
            analytics.flush()
            let sentrySent = sentry.captureDevSelfTestEvent()
            mirror.flush()
            selfTestSent = analytics.isPostHogConfigured || sentrySent

            let mirrorFileURL = mirror.currentLogFileURL(environment: environment)
            if let content = try? String(contentsOf: mirrorFileURL, encoding: .utf8) {
                localMirrorVerified = content.contains("\"dev_telemetry_self_test\"")
            }
        }

        let report = TelemetryCheckReport(
            appEnvironment: environment.rawValue,
            bundleIdentifier: AppRuntime.bundleIdentifier,
            appVersion: AppRuntime.appVersion,
            buildNumber: AppRuntime.buildNumber,
            installId: AnalyticsIdentity.installID(),
            postHogKeyPresent: AnalyticsManager.hasConfiguredAPIKey,
            postHogConfigured: analytics.isPostHogConfigured,
            postHogHost: AnalyticsManager.effectiveHost,
            sentryDSNPresent: SentryManager.hasConfiguredDSN,
            sentryConfigured: sentry.isSentryConfigured,
            sentryEnvironment: environment.sentryEnvironmentName,
            sentryProject: SentryManager.configuredProject,
            analyticsEnabled: settings.analyticsEnabled,
            extendedTelemetryEnabled: settings.effectiveExtendedTelemetryEnabled,
            crashDiagnosticsEnabled: settings.crashDiagnosticsEnabled,
            hipaaMode: settings.hipaaMode,
            localTelemetryMirrorEnabled: mirror.isEnabledForCurrentRuntime(hipaaMode: settings.hipaaMode),
            localTelemetryDirectory: mirror.directoryURL.path,
            dictationLatencyLoggingEnabled: DictationLatencyLogger.isLoggingEnabled,
            selfTestSent: selfTestSent,
            localMirrorVerified: localMirrorVerified
        )
        try writeJSONToStdout(report)
        return 0
    }

    // MARK: - Helpers

    private static func makeRunID() -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return "run-\(fmt.string(from: Date()))-\(UUID().uuidString.prefix(6).lowercased())"
    }

    private static func argumentsAfterFlag(_ args: [String], flag: String) -> [String] {
        guard let idx = args.firstIndex(of: flag) else { return [] }
        return Array(args.dropFirst(idx + 1))
    }

    private static func flagValue(_ args: [String], name: String) -> String? {
        guard let idx = args.firstIndex(of: name), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private static func boolFlag(_ args: [String], name: String, defaultValue: Bool) -> Bool {
        guard let val = flagValue(args, name: name)?.lowercased() else { return defaultValue }
        return !["false", "0", "no", "off"].contains(val)
    }

    private static func writeJSONToStdout<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
        fflush(stdout)
    }
}
