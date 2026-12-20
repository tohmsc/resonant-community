import Accelerate
@preconcurrency import AVFoundation
import CryptoKit
import Darwin
import Defaults
import FluidAudio
import Foundation
import os
import XCTest
@testable import Resonant

/// Opt-in Phase 2 benchmark & parity suite covering:
/// 1. All locally cached macOS dictation models (`Parakeet v3`, `Bark 3.0 Clean`,
///    `Parakeet Unified`, `Nemotron Unified`, `Nemotron Streaming`, `Nemotron 3.5 Lite`)
/// 2. `TranscriberAudioSupport.preparedInput`
/// 3. Meeting transcription pipeline micro+pipeline stages and end-to-end replay
///    with real Silero `VadManager`, real `MeetingNemotronDiarizer`, and real
///    meeting ASR backends (`MeetingCohere2Backend(.nano)`, `MeetingParakeetBackend(.parakeetV3)`,
///    `MeetingNemotron35LiteBackend`).
///
/// Never runs during normal `swift test` unless `RESONANT_PHASE2_BENCH_OUT`
/// and `RESONANT_BENCH_CORPUS_DIR` are both set.
@MainActor
final class MultiModelAndMeetingBenchmarks: XCTestCase {

    // MARK: - Entry Point

    func testRunPhase2Benchmarks() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let outPath = env["RESONANT_PHASE2_BENCH_OUT"], !outPath.isEmpty,
              let corpusDirPath = env["RESONANT_BENCH_CORPUS_DIR"], !corpusDirPath.isEmpty else {
            throw XCTSkip("Set RESONANT_PHASE2_BENCH_OUT and RESONANT_BENCH_CORPUS_DIR to run Phase 2 benchmarks.")
        }

        let corpusDir = URL(fileURLWithPath: corpusDirPath, isDirectory: true)
        let manifest = try Self.loadCorpusManifest(from: corpusDir)
        let clips = try Self.loadCorpusAudio(manifest: manifest, corpusDir: corpusDir)

        var scenarios: [String: P2ScenarioResult] = [:]
        var details = P2DetailsReport(
            corpusCount: clips.count,
            modelTranscripts: [:],
            streamingComparisons: [:],
            meetingSegments: [:]
        )

        scenarios["prepared_input_audio_prep"] = try runPreparedInputBench(clips: clips)
        scenarios["meeting_audio_ingest_and_aux"] = try await runMeetingAudioIngestAndAux(clips: clips)

        let (pv3Scenario, pv3Tx) = try await runFluidAudioBatch(variant: .parakeetV3, clips: clips)
        if let pv3Scenario {
            scenarios["dictation_parakeet_v3"] = pv3Scenario
            details.modelTranscripts["parakeet_v3"] = pv3Tx
        }

        if let (pv3Stream, pv3StreamTx, pv3Diffs) = try await runFluidAudioPauseStreaming(
            variant: .parakeetV3,
            clips: clips,
            batchTranscripts: pv3Tx,
            emitRollingPreview: false
        ) {
            scenarios["dictation_parakeet_v3_streaming"] = pv3Stream
            details.modelTranscripts["parakeet_v3_streaming"] = pv3StreamTx
            details.streamingComparisons["parakeet_v3_streaming"] = pv3Diffs
        }

        if let (pv3StreamPreview, pv3PreviewTx, pv3PreviewDiffs) = try await runFluidAudioPauseStreaming(
            variant: .parakeetV3,
            clips: clips,
            batchTranscripts: pv3Tx,
            emitRollingPreview: true
        ) {
            scenarios["dictation_parakeet_v3_streaming_preview"] = pv3StreamPreview
            details.modelTranscripts["parakeet_v3_streaming_preview"] = pv3PreviewTx
            details.streamingComparisons["parakeet_v3_streaming_preview"] = pv3PreviewDiffs
        }

        let (ultraScenario, ultraTx) = try await runFluidAudioBatch(variant: .parakeetUltra, clips: clips)
        if let ultraScenario {
            scenarios["dictation_parakeet_ultra"] = ultraScenario
            details.modelTranscripts["parakeet_ultra"] = ultraTx
        }

        if let (ultraStream, ultraStreamTx, ultraDiffs) = try await runFluidAudioPauseStreaming(
            variant: .parakeetUltra,
            clips: clips,
            batchTranscripts: ultraTx,
            emitRollingPreview: false
        ) {
            scenarios["dictation_parakeet_ultra_streaming"] = ultraStream
            details.modelTranscripts["parakeet_ultra_streaming"] = ultraStreamTx
            details.streamingComparisons["parakeet_ultra_streaming"] = ultraDiffs
        }

        let (barkScenario, barkTx) = try await runFluidAudioBatch(variant: .bark3Clean, clips: clips)
        if let barkScenario {
            scenarios["dictation_bark3_clean"] = barkScenario
            details.modelTranscripts["bark3_clean"] = barkTx
        }

        if let (puScenario, puTx, puComp) = try await runParakeetUnifiedStreaming(clips: clips) {
            scenarios["dictation_parakeet_unified_streaming"] = puScenario
            details.modelTranscripts["parakeet_unified_batch"] = puTx
            details.streamingComparisons["parakeet_unified"] = puComp
        }

        if let (nuScenario, nuTx, nuComp) = try await runNemotronUnifiedStreaming(clips: clips) {
            scenarios["dictation_nemotron_unified_streaming"] = nuScenario
            details.modelTranscripts["nemotron_unified_batch"] = nuTx
            details.streamingComparisons["nemotron_unified"] = nuComp
        }

        if let (nsScenario, nsTx, nsComp) = try await runNemotronDictationStreaming(clips: clips) {
            scenarios["dictation_nemotron_streaming"] = nsScenario
            details.modelTranscripts["nemotron_streaming_batch"] = nsTx
            details.streamingComparisons["nemotron_streaming"] = nsComp
        }

        if #available(macOS 15, *),
           let (liteScenario, liteTx) = try await runNemotron35LiteDictation(clips: clips) {
            scenarios["dictation_nemotron35_lite"] = liteScenario
            details.modelTranscripts["nemotron35_lite"] = liteTx
        }

        let sharedVad = try await MeetingSharedModelStore.shared.acquireVadManager()
        do {
            if MeetingBackendDownloader.isDownloaded(.cohere2Nano) {
                let cohereMeet = try await runMeetingEndToEnd(
                    name: "cohere2_nano",
                    clips: Self.selectMultilingualMeetingClips(from: clips),
                    vadManager: sharedVad,
                    withDiarizer: true,
                    makeBackend: { MeetingCohere2Backend(variant: .nano) }
                )
                scenarios["meeting_e2e_cohere2_nano"] = cohereMeet.scenario
                details.meetingSegments["cohere2_nano"] = cohereMeet.segments
            }

            if MeetingBackendDownloader.isDownloaded(.parakeet) {
                let parakeetMeet = try await runMeetingEndToEnd(
                    name: "parakeet_v3",
                    clips: Self.selectMultilingualMeetingClips(from: clips),
                    vadManager: sharedVad,
                    withDiarizer: true,
                    makeBackend: { MeetingParakeetBackend(variant: .parakeetV3) }
                )
                scenarios["meeting_e2e_parakeet_v3"] = parakeetMeet.scenario
                details.meetingSegments["parakeet_v3"] = parakeetMeet.segments
            }

            if #available(macOS 15, *), MeetingBackendDownloader.isDownloaded(.nemotron35Lite) {
                let liteMeet = try await runMeetingEndToEnd(
                    name: "nemotron35_lite",
                    clips: Self.selectEnglishMeetingClips(from: clips),
                    vadManager: sharedVad,
                    withDiarizer: true,
                    makeBackend: { MeetingNemotron35LiteBackend() }
                )
                scenarios["meeting_e2e_nemotron35_lite"] = liteMeet.scenario
                details.meetingSegments["nemotron35_lite"] = liteMeet.segments
            }
        } catch {
            await MeetingSharedModelStore.shared.releaseVadManager()
            throw error
        }
        await MeetingSharedModelStore.shared.releaseVadManager()

        #if DEBUG
        let buildConfig = "debug"
        #else
        let buildConfig = "release"
        #endif

        #if arch(arm64)
        let hostArch = "arm64"
        #elseif arch(x86_64)
        let hostArch = "x86_64"
        #else
        let hostArch = "unknown"
        #endif

        let report = P2Report(
            schemaVersion: 1,
            gitRev: env["RESONANT_PERF_GIT_REV"] ?? "unknown",
            buildConfig: buildConfig,
            hostArch: hostArch,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            seed: 42,
            recordedAt: ISO8601DateFormatter().string(from: Date()),
            runID: UUID().uuidString.lowercased(),
            scenarios: scenarios
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let outURL = URL(fileURLWithPath: outPath)
        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(report).write(to: outURL, options: .atomic)

        let detailsURL = outURL.deletingPathExtension().appendingPathExtension("details.json")
        try encoder.encode(details).write(to: detailsURL, options: .atomic)
    }

    // MARK: - 1. TranscriberAudioSupport.preparedInput

    private func runPreparedInputBench(clips: [P2LoadedClip]) throws -> P2ScenarioResult {
        var fixtures: [(id: String, bucket: String, samples: [Float])] = []
        for clip in clips {
            fixtures.append((clip.meta.id, clip.meta.bucket, clip.samples))
        }
        if let first = clips.first(where: { $0.samples.count >= 16_000 }) {
            fixtures.append(("sub1s_04", "sub1s", Array(first.samples.prefix(6_400))))
            fixtures.append(("sub1s_08", "sub1s", Array(first.samples.prefix(12_800))))
        }
        if let med = clips.first(where: { $0.meta.bucket == "medium" }) {
            var hot = med.samples
            for i in hot.indices { hot[i] *= 3.0 }
            fixtures.append(("overdriven_med", "overdriven", hot))
        }

        let clock = ContinuousClock()
        let warmups = 2
        let trials = 8
        var allMs: [Double] = []
        var shortMs: [Double] = []
        var mediumMs: [Double] = []
        var longMs: [Double] = []
        var overdrivenMs: [Double] = []
        var cpuSamples: [Double] = []
        var digestHexes: [String] = []

        for trial in 0..<(warmups + trials) {
            let cpuBefore = Self.processCPUTimeMs()
            for item in fixtures {
                let start = clock.now
                let prepared = try TranscriberAudioSupport.preparedInput(item.samples)
                let dt = Self.milliseconds(start.duration(to: clock.now))
                if trial >= warmups {
                    allMs.append(dt)
                    switch item.bucket {
                    case "sub1s", "short": shortMs.append(dt)
                    case "medium": mediumMs.append(dt)
                    case "long", "monologue": longMs.append(dt)
                    case "overdriven": overdrivenMs.append(dt)
                    default: break
                    }
                    if trial == warmups {
                        let sampleHash: String = prepared.preparedSamples.withUnsafeBytes { raw in
                            SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
                        }
                        digestHexes.append(
                            "\(item.id):n=\(prepared.preparedSamples.count):lead=\(prepared.leadingPaddingSampleCount):sha=\(sampleHash.prefix(16))"
                        )
                    }
                }
            }
            if trial >= warmups {
                cpuSamples.append(max(0, Self.processCPUTimeMs() - cpuBefore))
            }
        }

        return P2ScenarioResult(
            metrics: [
                "all_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: allMs),
                "short_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: shortMs),
                "medium_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: mediumMs),
                "long_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: longMs),
                "overdriven_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: overdrivenMs),
                "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuSamples),
            ],
            counters: ["fixtures": fixtures.count, "trials": trials],
            parity: P2ParityRecord(
                sha256: Self.sha256Hex(digestHexes.joined(separator: "\n")),
                sampleOutputs: Array(digestHexes.prefix(8))
            )
        )
    }

    func testParakeetV3StreamingPreservesVocabularyBoostParity() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let corpusDirPath = env["RESONANT_BENCH_CORPUS_DIR"], !corpusDirPath.isEmpty else {
            throw XCTSkip("Set RESONANT_BENCH_CORPUS_DIR to run live Parakeet v3 vocabulary boost parity check.")
        }
        let adapter = FluidAudioAdapter(variant: .parakeetV3)
        guard adapter.isDownloaded, ParakeetVocabularyBoostEngine.isModelDownloaded else {
            throw XCTSkip("Parakeet v3 or CTC 110M helper model not downloaded.")
        }

        let corpusDir = URL(fileURLWithPath: corpusDirPath, isDirectory: true)
        let manifest = try Self.loadCorpusManifest(from: corpusDir)
        let clips = try Self.loadCorpusAudio(manifest: manifest, corpusDir: corpusDir)
        let monoClips = clips.filter { $0.meta.language == "en" && ($0.meta.bucket == "monologue" || $0.meta.id == "real_en_mono_02") }
        guard let targetClip = monoClips.first(where: { $0.meta.id == "real_en_mono_02" }) ?? monoClips.first else {
            throw XCTSkip("No English monologue clip in corpus.")
        }

        let boostEngine = ParakeetVocabularyBoostEngine(
            termsProvider: {
                [
                    VocabularyBoostTerm(text: "Tice", source: .manual),
                    VocabularyBoostTerm(text: "Rotato", source: .manual),
                    VocabularyBoostTerm(text: "Opus", source: .manual),
                ]
            },
            runtimeConfigurationProvider: {
                VocabularyBoostEngineRuntimeConfiguration(enabled: true, lowLatencyMode: false)
            }
        )
        adapter.installVocabularyBoostEngine(boostEngine)
        defer {
            adapter.installVocabularyBoostEngine(nil)
            adapter.unload()
        }

        try await adapter.load()
        // Warm CTC assets so both paths measure steady-state rescoring.
        let batchResult = try await adapter.transcribeDetailed(audioSamples: targetClip.samples, language: "en")

        let decoder = try adapter.makeFluidAudioStream(
            language: "en",
            emitRollingPreview: false,
            isMeetingBusy: { false }
        )
        let singleTranscriber = P2SinglePauseStreamTranscriber(base: adapter, decoder: decoder)
        let buffer = DictationStreamingAudioBuffer(capacity: DictationStreamingAudioBuffer.defaultCapacity)
        let controller = DictationStreamingController()
        controller.begin(buffer: buffer, transcriber: singleTranscriber, language: "en", rollingPreviewEnabled: false)

        let chunkSize = 6_400
        var offset = 0
        while offset < targetClip.samples.count {
            let end = min(offset + chunkSize, targetClip.samples.count)
            while buffer.unreadSampleCount + (end - offset) > DictationStreamingAudioBuffer.defaultCapacity {
                try await Task.sleep(for: .milliseconds(2))
            }
            buffer.append(Array(targetClip.samples[offset..<end]), uptime: Double(end) / 16_000.0)
            offset = end
            await Task.yield()
        }
        var lastUnread = buffer.unreadSampleCount
        var stablePolls = 0
        for _ in 0..<600 {
            try await Task.sleep(for: .milliseconds(5))
            let cur = buffer.unreadSampleCount
            if cur <= 8_000 && cur == lastUnread {
                stablePolls += 1
                if stablePolls >= 4 { break }
            } else {
                stablePolls = 0
            }
            lastUnread = cur
        }
        let streamResult = await controller.finish(canonicalSamples: targetClip.samples)
        XCTAssertEqual(controller.lastOutcome, "reused_stream")
        let streamMetrics = await decoder.metricsSnapshot()
        XCTAssertGreaterThanOrEqual(
            streamMetrics.committedChunks,
            1,
            "Expected at least one committed streaming prefix before final tail"
        )
        let unwrappedStream = try XCTUnwrap(streamResult)

        let configuredTerms = ["tice", "rotato", "opus"]
        let batchLower = batchResult.text.lowercased()
        let streamLower = unwrappedStream.text.lowercased()
        for term in configuredTerms where batchLower.contains(term) {
            XCTAssertTrue(
                streamLower.contains(term),
                "Streaming missed boosted term '\(term)' present in batch: stream=\(unwrappedStream.text) || batch=\(batchResult.text)"
            )
        }

        let batchApplied = Set(batchResult.boostAudit?.appliedTerms.map { $0.lowercased() } ?? [])
        let streamApplied = Set(unwrappedStream.boostAudit?.appliedTerms.map { $0.lowercased() } ?? [])
        for term in batchApplied {
            // CTC rescoring only fires when ASR did not already transcribe the term directly.
            XCTAssertTrue(
                streamApplied.contains(term) || streamLower.contains(term),
                "Streaming neither CTC-boosted nor directly decoded '\(term)': batch=\(batchApplied) stream=\(streamApplied)"
            )
        }
        if !streamApplied.isEmpty {
            XCTAssertNotNil(
                unwrappedStream.boostAudit,
                "Expected streaming boostAudit to be preserved when CTC applied boosts in streaming."
            )
        }
        let wer = Self.normalizedErrorRatePercent(reference: batchResult.text, hypothesis: unwrappedStream.text, language: "en")
        XCTAssertLessThanOrEqual(wer, 2.5, "Boosted streaming WER too high: \(wer)% | stream=\(unwrappedStream.text) || batch=\(batchResult.text)")
    }

    // MARK: - 2 & 3. FluidAudio Batch Dictation (Parakeet v3, Bark 3.0 Clean)

    private func runFluidAudioBatch(
        variant: FluidAudioAdapter.Variant,
        clips: [P2LoadedClip]
    ) async throws -> (P2ScenarioResult?, [String: String]) {
        let adapter = FluidAudioAdapter(variant: variant)
        guard adapter.isDownloaded else { return (nil, [:]) }

        let supported = clips.filter { adapter.supportedLanguageCodes.contains($0.meta.language) }
        let clock = ContinuousClock()
        let loadStart = clock.now
        try await adapter.load()
        let loadMs = Self.milliseconds(loadStart.duration(to: clock.now))
        defer { adapter.unload() }

        if let warmClip = supported.first(where: { $0.meta.bucket == "short" }) ?? supported.first {
            _ = try await adapter.transcribeDetailed(audioSamples: warmClip.samples, language: nil)
        }

        let trials = 2
        var buckets = P2BucketedLatencies()
        var cpuSamples: [Double] = []
        var footprints: [Double] = []
        var transcripts: [String: String] = [:]

        for trial in 0..<trials {
            let cpuBefore = Self.processCPUTimeMs()
            for clip in supported {
                let start = clock.now
                let res = try await adapter.transcribeDetailed(audioSamples: clip.samples, language: nil)
                let dt = Self.milliseconds(start.duration(to: clock.now))
                buckets.record(ms: dt, meta: clip.meta)
                if trial == 0 {
                    transcripts[clip.meta.id] = res.text
                }
            }
            cpuSamples.append(max(0, Self.processCPUTimeMs() - cpuBefore))
            if let fp = Self.currentPhysFootprintMB() {
                footprints.append(fp)
            }
        }

        let parityLines = supported.map { "\($0.meta.id):\(transcripts[$0.meta.id] ?? "")" }
        var metrics: [String: P2MetricRecord] = [
            "model_load_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: [loadMs]),
            "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuSamples),
            "phys_footprint_mb": .make(unit: "MB", direction: .lowerIsBetter, samples: footprints),
        ]
        buckets.insert(prefix: "", into: &metrics)

        let scenario = P2ScenarioResult(
            metrics: metrics,
            counters: ["clips": supported.count, "trials": trials],
            parity: P2ParityRecord(
                sha256: Self.sha256Hex(parityLines.joined(separator: "\n")),
                sampleOutputs: Array(parityLines.prefix(6))
            )
        )
        return (scenario, transcripts)
    }

    private func runFluidAudioPauseStreaming(
        variant: FluidAudioAdapter.Variant,
        clips: [P2LoadedClip],
        batchTranscripts: [String: String],
        emitRollingPreview: Bool
    ) async throws -> (P2ScenarioResult, [String: String], [String: String])? {
        let adapter = FluidAudioAdapter(variant: variant)
        guard adapter.isDownloaded else { return nil }
        let supported = clips.filter { adapter.supportedLanguageCodes.contains($0.meta.language) }
        let clock = ContinuousClock()
        let loadStart = clock.now
        try await adapter.load()
        let loadMs = Self.milliseconds(loadStart.duration(to: clock.now))
        defer { adapter.unload() }

        if let warmClip = supported.first(where: { $0.meta.bucket == "short" }) ?? supported.first {
            _ = try await adapter.transcribeDetailed(audioSamples: warmClip.samples, language: nil)
        }

        let trials = 2
        let bufferCapacity = DictationStreamingAudioBuffer.defaultCapacity
        var finishBuckets = P2BucketedLatencies()
        var cpuSamples: [Double] = []
        var acceptedWerSamples: [Double] = []
        var streamTranscripts: [String: String] = [:]
        var diffs: [String: String] = [:]
        var reusedCount = 0
        var fallbackCount = 0
        var identicalCount = 0
        var clipsWithPreviews = 0

        for trial in 0..<trials {
            let cpuBefore = Self.processCPUTimeMs()
            for clip in supported {
                let simulatedUptime = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
                let rollingPreviewSeen = OSAllocatedUnfairLock<Bool>(initialState: false)
                let decoder = try adapter.makeFluidAudioStream(
                    language: nil,
                    emitRollingPreview: emitRollingPreview,
                    isMeetingBusy: { false },
                    isLivePreviewSystemAllowed: { true },
                    uptimeProvider: { simulatedUptime.withLock { $0 } }
                )
                let singleTranscriber = P2SinglePauseStreamTranscriber(base: adapter, decoder: decoder)
                let buffer = DictationStreamingAudioBuffer(capacity: bufferCapacity)
                let controller = DictationStreamingController()
                controller.onPartial = { text in
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        rollingPreviewSeen.withLock { $0 = true }
                    }
                }
                controller.begin(
                    buffer: buffer,
                    transcriber: singleTranscriber,
                    language: nil,
                    rollingPreviewEnabled: emitRollingPreview
                )

                // Feed 400 ms chunks under production 4s backpressure so pause commits occur mid-recording.
                let chunkSize = 6_400
                var offset = 0
                while offset < clip.samples.count {
                    let end = min(offset + chunkSize, clip.samples.count)
                    let chunk = Array(clip.samples[offset..<end])
                    var spins = 0
                    while buffer.unreadSampleCount + chunk.count > bufferCapacity, spins < 1_000 {
                        try await Task.sleep(for: .milliseconds(2))
                        spins += 1
                    }
                    let simTime = Double(end) / 16_000.0
                    simulatedUptime.withLock { $0 = simTime }
                    buffer.append(chunk, uptime: simTime)
                    offset = end
                    await Task.yield()
                }

                var lastUnread = buffer.unreadSampleCount
                var stablePolls = 0
                for _ in 0..<600 {
                    try await Task.sleep(for: .milliseconds(5))
                    let currentUnread = buffer.unreadSampleCount
                    if currentUnread <= 8_000 && currentUnread == lastUnread {
                        stablePolls += 1
                        if stablePolls >= 4 { break }
                    } else {
                        stablePolls = 0
                    }
                    lastUnread = currentUnread
                }

                let finishStart = clock.now
                let resolved = await controller.finish(canonicalSamples: clip.samples)
                let acceptedStream = resolved != nil && controller.lastOutcome == "reused_stream"
                let effectiveText: String
                if acceptedStream, let resolved {
                    effectiveText = resolved.text
                } else {
                    effectiveText = try await adapter.transcribeDetailed(audioSamples: clip.samples, language: nil).text
                }
                let finishMs = Self.milliseconds(finishStart.duration(to: clock.now))
                finishBuckets.record(ms: finishMs, meta: clip.meta)

                if acceptedStream {
                    reusedCount += 1
                } else {
                    fallbackCount += 1
                }
                if trial == 0 {
                    if rollingPreviewSeen.withLock({ $0 }) {
                        clipsWithPreviews += 1
                    }
                    streamTranscripts[clip.meta.id] = effectiveText
                    let ref = batchTranscripts[clip.meta.id] ?? ""
                    if acceptedStream {
                        let errPct = Self.normalizedErrorRatePercent(reference: ref, hypothesis: effectiveText, language: clip.meta.language)
                        acceptedWerSamples.append(errPct)
                        if effectiveText == ref {
                            identicalCount += 1
                        } else {
                            diffs[clip.meta.id] = String(format: "ERR=%.2f%% | STREAM=%@ || BATCH=%@", errPct, effectiveText, ref)
                        }
                    } else {
                        diffs[clip.meta.id] = "FALLBACK outcome=\(controller.lastOutcome)"
                    }
                }
            }
            cpuSamples.append(max(0, Self.processCPUTimeMs() - cpuBefore))
        }

        let parityLines = supported.map { "\($0.meta.id):\(streamTranscripts[$0.meta.id] ?? "MISSING")" }
        var metrics: [String: P2MetricRecord] = [
            "model_load_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: [loadMs]),
            "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuSamples),
            "accepted_wer_cer_pct": .make(unit: "pct", direction: .lowerIsBetter, samples: acceptedWerSamples.isEmpty ? [0] : acceptedWerSamples),
        ]
        finishBuckets.insert(prefix: "", into: &metrics)

        let scenario = P2ScenarioResult(
            metrics: metrics,
            counters: [
                "clips": supported.count,
                "trials": trials,
                "reused_stream_count": reusedCount,
                "fallback_count": fallbackCount,
                "identical_clips": identicalCount,
                "clips_with_previews": clipsWithPreviews,
            ],
            parity: P2ParityRecord(
                sha256: Self.sha256Hex(parityLines.joined(separator: "\n")),
                sampleOutputs: Array(parityLines.prefix(6))
            )
        )
        return (scenario, streamTranscripts, diffs)
    }

    // MARK: - 4. Parakeet Unified Streaming

    private func runParakeetUnifiedStreaming(
        clips: [P2LoadedClip]
    ) async throws -> (P2ScenarioResult, [String: String], [String: String])? {
        let adapter = ParakeetUnifiedAdapter()
        guard adapter.isDownloaded else { return nil }
        let supported = clips.filter { $0.meta.language == "en" }
        return try await benchmarkNativeStreamingAdapter(
            adapter: adapter,
            clips: supported,
            language: "en"
        )
    }

    // MARK: - 5. Nemotron Unified Multilingual Streaming

    private func runNemotronUnifiedStreaming(
        clips: [P2LoadedClip]
    ) async throws -> (P2ScenarioResult, [String: String], [String: String])? {
        let adapter = NemotronUnifiedAdapter()
        guard adapter.isDownloaded else { return nil }
        let supported = clips.filter { adapter.supportedLanguageCodes.contains($0.meta.language) }
        return try await benchmarkNativeStreamingAdapter(
            adapter: adapter,
            clips: supported,
            language: "auto"
        )
    }

    // MARK: - 6. Nemotron Streaming (EN 1120ms)

    private func runNemotronDictationStreaming(
        clips: [P2LoadedClip]
    ) async throws -> (P2ScenarioResult, [String: String], [String: String])? {
        let adapter = NemotronDictationAdapter()
        guard adapter.isDownloaded else { return nil }
        let supported = clips.filter { $0.meta.language == "en" }
        return try await benchmarkNativeStreamingAdapter(
            adapter: adapter,
            clips: supported,
            language: "en"
        )
    }

    private func benchmarkNativeStreamingAdapter(
        adapter: any StreamingDictationTranscriber,
        clips: [P2LoadedClip],
        language: String?
    ) async throws -> (P2ScenarioResult, [String: String], [String: String]) {
        let clock = ContinuousClock()
        let loadStart = clock.now
        try await adapter.load()
        let loadMs = Self.milliseconds(loadStart.duration(to: clock.now))
        defer { adapter.unload() }

        if let warmClip = clips.first(where: { $0.meta.bucket == "short" }) ?? clips.first {
            _ = try await adapter.transcribeDetailed(audioSamples: warmClip.samples, language: language)
        }

        // Collect batch reference outputs first.
        var batchTranscripts: [String: String] = [:]
        var batchBuckets = P2BucketedLatencies()
        for clip in clips {
            let start = clock.now
            let res = try await adapter.transcribeDetailed(audioSamples: clip.samples, language: language)
            batchBuckets.record(ms: Self.milliseconds(start.duration(to: clock.now)), meta: clip.meta)
            batchTranscripts[clip.meta.id] = res.text
        }

        let trials = 2
        let bufferCapacity = DictationStreamingAudioBuffer.defaultCapacity
        var finishBuckets = P2BucketedLatencies()
        var cpuSamples: [Double] = []
        var werSamples: [Double] = []
        var streamTranscripts: [String: String] = [:]
        var diffs: [String: String] = [:]
        var reusedCount = 0
        var fallbackCount = 0
        var identicalCount = 0

        for trial in 0..<trials {
            let cpuBefore = Self.processCPUTimeMs()
            for clip in clips {
                let buffer = DictationStreamingAudioBuffer(capacity: bufferCapacity)
                let controller = DictationStreamingController()
                controller.begin(
                    buffer: buffer,
                    transcriber: adapter,
                    language: language,
                    rollingPreviewEnabled: true
                )

                let chunkSize = 8_960
                var offset = 0
                while offset < clip.samples.count {
                    let end = min(offset + chunkSize, clip.samples.count)
                    let chunk = Array(clip.samples[offset..<end])
                    var spins = 0
                    while buffer.unreadSampleCount + chunk.count > bufferCapacity, spins < 1_000 {
                        try await Task.sleep(for: .milliseconds(2))
                        spins += 1
                    }
                    buffer.append(chunk, uptime: Double(end) / 16_000.0)
                    offset = end
                    await Task.yield()
                }

                // Wait for streaming worker to drain down to its steady-state tail holdback.
                var lastUnread = buffer.unreadSampleCount
                var stablePolls = 0
                for _ in 0..<600 {
                    try await Task.sleep(for: .milliseconds(5))
                    let currentUnread = buffer.unreadSampleCount
                    if currentUnread <= 8_000 && currentUnread == lastUnread {
                        stablePolls += 1
                        if stablePolls >= 4 { break }
                    } else {
                        stablePolls = 0
                    }
                    lastUnread = currentUnread
                }

                let finishStart = clock.now
                let resolved = await controller.finish(canonicalSamples: clip.samples)
                let usedStream = resolved != nil && controller.lastOutcome == "reused_stream"
                let effectiveText: String
                if let resolved {
                    let trimmed = resolved.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let batchRef = batchTranscripts[clip.meta.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if trimmed.isEmpty && !batchRef.isEmpty {
                        effectiveText = try await adapter.transcribeDetailed(audioSamples: clip.samples, language: language).text
                    } else {
                        effectiveText = resolved.text
                    }
                } else {
                    effectiveText = try await adapter.transcribeDetailed(audioSamples: clip.samples, language: language).text
                }
                let finishMs = Self.milliseconds(finishStart.duration(to: clock.now))
                finishBuckets.record(ms: finishMs, meta: clip.meta)

                if usedStream {
                    reusedCount += 1
                } else {
                    fallbackCount += 1
                }
                if trial == 0 {
                    streamTranscripts[clip.meta.id] = effectiveText
                    let ref = batchTranscripts[clip.meta.id] ?? ""
                    let errPct = Self.normalizedErrorRatePercent(reference: ref, hypothesis: effectiveText, language: clip.meta.language)
                    werSamples.append(errPct)
                    if effectiveText == ref {
                        identicalCount += 1
                    } else {
                        diffs[clip.meta.id] = String(format: "ERR=%.2f%% outcome=%@ | STREAM=%@ || BATCH=%@", errPct, controller.lastOutcome, effectiveText, ref)
                    }
                }
            }
            cpuSamples.append(max(0, Self.processCPUTimeMs() - cpuBefore))
        }

        let parityLines = clips.map { "\($0.meta.id):\(streamTranscripts[$0.meta.id] ?? "FALLBACK")" }
        var metrics: [String: P2MetricRecord] = [
            "model_load_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: [loadMs]),
            "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuSamples),
            "mean_wer_cer_pct": .make(unit: "pct", direction: .lowerIsBetter, samples: werSamples.isEmpty ? [0] : werSamples),
        ]
        finishBuckets.insert(prefix: "finish_", into: &metrics)
        batchBuckets.insert(prefix: "batch_", into: &metrics)

        let scenario = P2ScenarioResult(
            metrics: metrics,
            counters: [
                "clips": clips.count,
                "trials": trials,
                "reused_stream_count": reusedCount,
                "fallback_count": fallbackCount,
                "identical_clips": identicalCount,
            ],
            parity: P2ParityRecord(
                sha256: Self.sha256Hex(parityLines.joined(separator: "\n")),
                sampleOutputs: Array(parityLines.prefix(6))
            )
        )
        return (scenario, batchTranscripts, diffs)
    }

    // MARK: - 7. Nemotron 3.5 Transcribe Lite

    @available(macOS 15, *)
    private func runNemotron35LiteDictation(
        clips: [P2LoadedClip]
    ) async throws -> (P2ScenarioResult, [String: String])? {
        let adapter = NemotronTranscribeLiteAdapter()
        guard adapter.isDownloaded else { return nil }
        let supported = clips.filter { $0.meta.language == "en" }

        let clock = ContinuousClock()
        let loadStart = clock.now
        try await adapter.load()
        let loadMs = Self.milliseconds(loadStart.duration(to: clock.now))
        defer { adapter.unload() }

        if let warmClip = supported.first(where: { $0.meta.bucket == "short" }) ?? supported.first {
            _ = try await adapter.transcribeDetailed(audioSamples: warmClip.samples, language: "en")
        }

        let trials = 2
        var buckets = P2BucketedLatencies()
        var cpuSamples: [Double] = []
        var footprints: [Double] = []
        var transcripts: [String: String] = [:]

        for trial in 0..<trials {
            let cpuBefore = Self.processCPUTimeMs()
            for clip in supported {
                let start = clock.now
                let res = try await adapter.transcribeDetailed(audioSamples: clip.samples, language: "en")
                let dt = Self.milliseconds(start.duration(to: clock.now))
                buckets.record(ms: dt, meta: clip.meta)
                if trial == 0 {
                    transcripts[clip.meta.id] = res.text
                }
            }
            cpuSamples.append(max(0, Self.processCPUTimeMs() - cpuBefore))
            if let fp = Self.currentPhysFootprintMB() {
                footprints.append(fp)
            }
        }

        let parityLines = supported.map { "\($0.meta.id):\(transcripts[$0.meta.id] ?? "")" }
        var metrics: [String: P2MetricRecord] = [
            "model_load_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: [loadMs]),
            "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuSamples),
            "phys_footprint_mb": .make(unit: "MB", direction: .lowerIsBetter, samples: footprints),
        ]
        buckets.insert(prefix: "", into: &metrics)

        let scenario = P2ScenarioResult(
            metrics: metrics,
            counters: ["clips": supported.count, "trials": trials],
            parity: P2ParityRecord(
                sha256: Self.sha256Hex(parityLines.joined(separator: "\n")),
                sampleOutputs: Array(parityLines.prefix(6))
            )
        )
        return (scenario, transcripts)
    }

    // MARK: - 8. Meeting Audio Ingest, Resampling & Auxiliary Stages

    private func runMeetingAudioIngestAndAux(clips: [P2LoadedClip]) async throws -> P2ScenarioResult {
        // Build 3,000 realistic 20 ms 48 kHz stereo Float32 non-interleaved buffers (60 s total).
        let sourceSamples = clips.first(where: { $0.meta.bucket == "monologue" })?.samples
            ?? clips.flatMap(\.samples)
        let resampledSourceBuffers = try Self.make48kStereoBuffers(
            fromMono16k: sourceSamples,
            targetDurationSeconds: 60.0,
            chunkDurationSeconds: 0.020
        )

        let clock = ContinuousClock()
        let warmups = 1
        let trials = 4
        var ingestResampleMs: [Double] = []
        var valleyMs: [Double] = []
        var echoMs: [Double] = []
        var alignMs: [Double] = []
        var normalizeMs: [Double] = []
        var totalMs: [Double] = []
        var cpuSamples: [Double] = []
        var parityRecord = ""

        // Valley search fixture (~6.5 s voiced wave with a realistic quiet dip around 4.8 s)
        var valleyFixture = [Float](repeating: 0.12, count: 104_000)
        for i in valleyFixture.indices {
            valleyFixture[i] = 0.08 * sinf(Float(i) * 0.05)
        }
        for i in 76_000..<78_400 {
            valleyFixture[i] = 0.002 * sinf(Float(i) * 0.05)
        }

        // Echo & alignment fixtures
        let sysTexts = [
            "Okay let us review the pull request metrics and check the deployment status for today",
            "Can we align the roadmap milestones before Friday afternoon with the product team",
            "Sure that sounds reasonable let me share the updated doc in Slack right now",
            "Let us also verify latency targets across English German and Japanese models",
        ]
        let alignWords = (0..<18).map { idx in
            MeetingTranscribedWord(
                text: "word\(idx)\(idx == 8 ? "." : "")",
                startOffset: Double(idx) * 0.25,
                endOffset: Double(idx) * 0.25 + 0.20
            )
        }
        let alignText = alignWords.map(\.text).joined(separator: " ")
        let sp0 = MeetingSpeaker.participant(id: "SPEAKER_0")
        let sp1 = MeetingSpeaker.participant(id: "SPEAKER_1")
        let normFixtures = [
            ("en", "We should check the deploy ment status at I want to test super center now"),
            ("de", "Wir treffen uns morgen um zehn Uhr im Büro für die Besprechung."),
            ("es", "Necesitamos revisar los cambios antes del viernes por la tarde."),
        ]

        for trial in 0..<(warmups + trials) {
            let cpuBefore = Self.processCPUTimeMs()
            let t0 = clock.now

            // A) 60 s 48 kHz stereo ingest + resample through MeetingStreamingTranscriber
            let tIngestStart = clock.now
            let collectedSamples = OSAllocatedUnfairLock(initialState: [Float]())
            let noopVad = P2NoopVADProvider()
            let noopBackend = P2NoopMeetingBackend()
            let transcriber = MeetingStreamingTranscriber(
                backend: noopBackend,
                locale: Locale(identifier: "en"),
                language: "en",
                vadProvider: noopVad,
                speaker: .you,
                channelLabel: "bench-ingest",
                onAudioSamples: { samples, _ in
                    collectedSamples.withLock { $0.append(contentsOf: samples) }
                },
                onFinal: { _ in }
            )
            let (stream, continuation) = AsyncStream<AVAudioPCMBuffer>.makeStream(bufferingPolicy: .unbounded)
            for buf in resampledSourceBuffers {
                continuation.yield(buf)
            }
            continuation.finish()
            await transcriber.run(stream: stream)
            let ingested = collectedSamples.withLock { $0 }
            let dtIngest = Self.milliseconds(tIngestStart.duration(to: clock.now))

            // B) Acoustic valley scanning across growing buffer (4.0 s -> 6.5 s in 4096-sample VAD chunks)
            let tValleyStart = clock.now
            var valleyResults: [Int] = []
            var valleyScanner = MeetingStreamingTranscriber.IncrementalAcousticValleyScanner()
            for endIdx in stride(from: 64_000, through: valleyFixture.count, by: 4_096) {
                if let cut = valleyScanner.nextSplitIndex(in: Array(valleyFixture[..<endIdx])) {
                    valleyResults.append(cut)
                }
            }
            let dtValley = Self.milliseconds(tValleyStart.duration(to: clock.now))

            // C) Live & acoustic echo suppression checks
            let tEchoStart = clock.now
            let liveEcho = MeetingLiveEchoFilter()
            let acousticEcho = MeetingAcousticEchoGate()
            let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
            for (i, txt) in sysTexts.enumerated() {
                let utt = MeetingUtterance(text: txt, speaker: .them, timestamp: baseDate.addingTimeInterval(Double(i)))
                liveEcho.recordSystemUtterance(utt)
                acousticEcho.recordSystemUtterance(utt)
                acousticEcho.recordSystemEnergy(samples: [Float](repeating: 0.25, count: 800), uptime: 100.0 + Double(i))
                acousticEcho.recordMicEnergy(samples: [Float](repeating: 0.02, count: 800), uptime: 100.0 + Double(i))
            }
            var echoHits = 0
            for idx in 0..<40 {
                let micUtt = MeetingUtterance(
                    text: sysTexts[idx % sysTexts.count],
                    speaker: .you,
                    timestamp: baseDate.addingTimeInterval(2.5)
                )
                if liveEcho.shouldSuppressMicUtterance(micUtt) { echoHits += 1 }
                if acousticEcho.shouldSuppressShortMicEcho(
                    micText: "the status",
                    micTimestamp: baseDate.addingTimeInterval(2.5),
                    micStartUptime: 102.0,
                    micEndUptime: 102.4
                ) {
                    echoHits += 1
                }
            }
            let dtEcho = Self.milliseconds(tEchoStart.duration(to: clock.now))

            // D) Word-speaker Viterbi alignment
            let tAlignStart = clock.now
            var alignedTurnsCount = 0
            for _ in 0..<50 {
                let aligned = MeetingWordSpeakerAligner.alignWords(text: alignText, rawWords: alignWords, duration: 5.0)
                let turns = MeetingWordSpeakerAligner.splitIntoTurns(
                    text: alignText,
                    words: aligned,
                    segmentStart: 0,
                    segmentEnd: 5.0,
                    fallback: .them
                ) { start, end in
                    let mid = (start + end) * 0.5
                    return mid < 2.2 ? [sp0: 0.9, sp1: 0.1] : [sp0: 0.1, sp1: 0.9]
                }
                alignedTurnsCount += turns.count
            }
            let dtAlign = Self.milliseconds(tAlignStart.duration(to: clock.now))

            // E) Segment text normalization
            let tNormStart = clock.now
            var normOutputs: [String] = []
            for _ in 0..<25 {
                for (lang, raw) in normFixtures {
                    normOutputs.append(MeetingStreamingTranscriber.normalizeTranscribedText(raw, language: lang))
                }
            }
            let dtNorm = Self.milliseconds(tNormStart.duration(to: clock.now))
            let dtTotal = Self.milliseconds(t0.duration(to: clock.now))

            if trial >= warmups {
                ingestResampleMs.append(dtIngest)
                valleyMs.append(dtValley)
                echoMs.append(dtEcho)
                alignMs.append(dtAlign)
                normalizeMs.append(dtNorm)
                totalMs.append(dtTotal)
                cpuSamples.append(max(0, Self.processCPUTimeMs() - cpuBefore))
                if trial == warmups {
                    // Quantize to 1e-4 to avoid platform FPU/vDSP rounding differences on exact parity only if needed,
                    // wait: AVAudioConverter output can keep exact floats on identical implementation! Hash quantized 1e-4.
                    let ingestSummary = Self.quantizedSamplesDigest(ingested)
                    parityRecord = [
                        "ingested_n=\(ingested.count):sha=\(ingestSummary.prefix(16))",
                        "valleys=\(valleyResults)",
                        "echoHits=\(echoHits)",
                        "turns=\(alignedTurnsCount)",
                        "norm=\(normOutputs.prefix(3).joined(separator: "|"))",
                    ].joined(separator: "\n")
                }
            }
        }

        return P2ScenarioResult(
            metrics: [
                "ingest_resample_60s_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: ingestResampleMs),
                "acoustic_valley_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: valleyMs),
                "echo_suppressor_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: echoMs),
                "word_align_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: alignMs),
                "normalize_text_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: normalizeMs),
                "total_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: totalMs),
                "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuSamples),
            ],
            counters: [
                "source_buffers": resampledSourceBuffers.count,
                "trials": trials,
            ],
            parity: P2ParityRecord(
                sha256: Self.sha256Hex(parityRecord),
                sampleOutputs: parityRecord.components(separatedBy: "\n")
            )
        )
    }

    // MARK: - 9, 10, 11. End-to-End Meeting Replay (Silero VAD + Nemotron 3 Diarizer + Backend)

    private struct MeetingTurnFixture {
        let clipID: String
        let language: String
        let speechBuffers: [AVAudioPCMBuffer]
        let silenceBuffers: [AVAudioPCMBuffer]
    }

    private func runMeetingEndToEnd(
        name: String,
        clips: [P2LoadedClip],
        vadManager: VadManager,
        withDiarizer: Bool,
        makeBackend: @escaping @Sendable () -> any MeetingTranscriptionBackend
    ) async throws -> (scenario: P2ScenarioResult, segments: [String]) {
        // Pass A fixtures: <= 3.6 s speech turns (strictly under MeetingStreamingTranscriber's
        // 4.0 s soft acoustic split) followed by 2.0 s silence (guaranteed > Silero 0.75 s
        // minSilenceDuration across 256 ms VAD chunks) so each turn cleanly triggers 1 emit.
        var latencyTurns: [MeetingTurnFixture] = []
        for clip in clips {
            let trimmedSamples = Array(clip.samples.prefix(min(clip.samples.count, 57_600)))
            let speech = try Self.make48kStereoBuffers(fromMono16kExact: trimmedSamples, chunkDurationSeconds: 0.020)
            let silence = try Self.make48kStereoSilenceBuffers(durationSeconds: 2.0, chunkDurationSeconds: 0.020)
            latencyTurns.append(MeetingTurnFixture(
                clipID: clip.meta.id,
                language: clip.meta.language,
                speechBuffers: speech,
                silenceBuffers: silence
            ))
        }

        // Pass B continuous multi-turn fixtures (full clip durations -> exercises acoustic valley splitting).
        var contFixtures: [MeetingTurnFixture] = []
        for clip in clips {
            let speech = try Self.make48kStereoBuffers(fromMono16kExact: clip.samples, chunkDurationSeconds: 0.020)
            let silence = try Self.make48kStereoSilenceBuffers(durationSeconds: 1.5, chunkDurationSeconds: 0.020)
            contFixtures.append(MeetingTurnFixture(
                clipID: clip.meta.id,
                language: clip.meta.language,
                speechBuffers: speech,
                silenceBuffers: silence
            ))
        }

        // Pass C trailing uninterrupted tail for stop-drain measurement (3.5 s real speech, 0 trailing silence).
        let stopTailClip = clips.first(where: { $0.meta.bucket == "medium" }) ?? clips[0]
        let stopTail16k = Array(stopTailClip.samples.prefix(min(stopTailClip.samples.count, 56_000)))
        let stopTailBuffers = try Self.make48kStereoBuffers(
            fromMono16kExact: stopTail16k,
            chunkDurationSeconds: 0.020
        )

        let clock = ContinuousClock()
        let backend = makeBackend()
        let prepareStart = clock.now
        try await backend.prepare { _ in }
        let prepareMs = Self.milliseconds(prepareStart.duration(to: clock.now))

        do {
        let diarizerAvailable = withDiarizer && MeetingNemotronDiarizer.isDownloaded()

        // Warmup backend once
        if let firstClip = clips.first {
            _ = try await backend.transcribeSegments(firstClip.samples, locale: Locale(identifier: "en"))
        }

        let trials = 2
        var utteranceEndToEmitMs: [Double] = []
        var stopDrainMs: [Double] = []
        var continuousTotalMs: [Double] = []
        var cpuSamples: [Double] = []
        var footprints: [Double] = []
        var recordedSegments: [String] = []
        var timedOutTurns = 0

        for trial in 0..<trials {
            let turnDiarizer: MeetingNemotronDiarizer?
            if diarizerAvailable {
                let d = MeetingNemotronDiarizer()
                try await d.prepare()
                turnDiarizer = d
            } else {
                turnDiarizer = nil
            }
            defer { turnDiarizer?.cleanup() }

            let cpuBefore = Self.processCPUTimeMs()

            // Pass A: Isolated per-turn utterance latency (turn buffers + silence, awaiting segment emit per turn)
            let turnWaiter = P2TurnEmitGate()
            let passATranscriber = MeetingStreamingTranscriber(
                backend: backend,
                locale: Locale(identifier: "en"),
                language: "auto",
                vadManager: vadManager,
                speaker: turnDiarizer != nil ? .them : .you,
                channelLabel: "bench-\(name)-turns",
                diarizer: turnDiarizer,
                onFinal: { seg in
                    turnWaiter.signal(segment: seg)
                }
            )
            let (turnStream, turnCont) = AsyncStream<MeetingAudioStreamEvent>.makeStream(
                bufferingPolicy: MeetingAudioStreamBackpressure.eventBufferingPolicy
            )
            let turnTask = Task.detached(priority: .userInitiated) {
                await passATranscriber.run(eventStream: turnStream)
            }

            var generation: UInt64 = 0
            for turn in latencyTurns {
                turnWaiter.armNextTurn()
                for buf in turn.speechBuffers {
                    turnCont.yield(.buffer(buf, generation: generation, captureUptime: 0))
                }
                let speechEndAt = clock.now
                for buf in turn.silenceBuffers {
                    turnCont.yield(.buffer(buf, generation: generation, captureUptime: 0))
                }
                let emitted = await turnWaiter.waitForEmit(timeout: .seconds(8))
                if !emitted { timedOutTurns += 1 }
                let emitMs = Self.milliseconds(speechEndAt.duration(to: clock.now))
                utteranceEndToEmitMs.append(emitMs)
                generation &+= 1
                turnCont.yield(.pauseBoundary(generation: generation))
                // Settle briefly so pause boundary finishes cleanly before next turn starts
                try await Task.sleep(for: .milliseconds(5))
            }
            turnCont.finish()
            await turnTask.value
            turnDiarizer?.cleanup()

            // Pass B: Continuous multi-turn stream (full clips + 1.5 s silences + 3.5 s trailing tail)
            let contDiarizer: MeetingNemotronDiarizer?
            if diarizerAvailable {
                let d = MeetingNemotronDiarizer()
                try await d.prepare()
                contDiarizer = d
            } else {
                contDiarizer = nil
            }
            defer { contDiarizer?.cleanup() }

            let collected = OSAllocatedUnfairLock(initialState: [MeetingTranscribedSegment]())
            let passBTranscriber = MeetingStreamingTranscriber(
                backend: backend,
                locale: Locale(identifier: "en"),
                language: "auto",
                vadManager: vadManager,
                speaker: contDiarizer != nil ? .them : .you,
                channelLabel: "bench-\(name)-cont",
                diarizer: contDiarizer,
                onFinal: { seg in
                    collected.withLock { $0.append(seg) }
                }
            )
            let (contStream, contCont) = AsyncStream<MeetingAudioStreamEvent>.makeStream(
                bufferingPolicy: MeetingAudioStreamBackpressure.eventBufferingPolicy
            )
            let contStart = clock.now
            let contTask = Task.detached(priority: .userInitiated) {
                await passBTranscriber.run(eventStream: contStream)
            }
            var contYielded = 0
            for turn in contFixtures {
                for buf in turn.speechBuffers {
                    contCont.yield(.buffer(buf, generation: 0, captureUptime: 0))
                    contYielded += 1
                    if contYielded.isMultiple(of: 13) { await Task.yield() }
                }
                for buf in turn.silenceBuffers {
                    contCont.yield(.buffer(buf, generation: 0, captureUptime: 0))
                    contYielded += 1
                    if contYielded.isMultiple(of: 13) { await Task.yield() }
                }
            }
            for buf in stopTailBuffers {
                contCont.yield(.buffer(buf, generation: 0, captureUptime: 0))
                contYielded += 1
                if contYielded.isMultiple(of: 13) { await Task.yield() }
            }
            contCont.finish()
            await contTask.value
            let dtContTotal = Self.milliseconds(contStart.duration(to: clock.now))
            continuousTotalMs.append(dtContTotal)
            contDiarizer?.cleanup()

            // Pass C: Isolated stop-drain latency on trailing uninterrupted 3.5 s speech
            let stopDiarizer: MeetingNemotronDiarizer?
            if diarizerAvailable {
                let d = MeetingNemotronDiarizer()
                try await d.prepare()
                stopDiarizer = d
            } else {
                stopDiarizer = nil
            }
            defer { stopDiarizer?.cleanup() }

            let stopTranscriber = MeetingStreamingTranscriber(
                backend: backend,
                locale: Locale(identifier: "en"),
                language: "auto",
                vadManager: vadManager,
                speaker: stopDiarizer != nil ? .them : .you,
                channelLabel: "bench-\(name)-stop",
                diarizer: stopDiarizer,
                onFinal: { _ in }
            )
            let (stopStream, stopCont) = AsyncStream<MeetingAudioStreamEvent>.makeStream(
                bufferingPolicy: MeetingAudioStreamBackpressure.eventBufferingPolicy
            )
            let stopTask = Task.detached(priority: .userInitiated) {
                await stopTranscriber.run(eventStream: stopStream)
            }
            for buf in stopTailBuffers {
                stopCont.yield(.buffer(buf, generation: 0, captureUptime: 0))
            }
            // Wait until ingestor has consumed all buffered frames up to near the tail
            // (so stop_drain_ms isolates closing-stream VAD tail + diarizer flush + ASR).
            for _ in 0..<200 {
                if stopTranscriber.ingestedSampleCount >= stopTail16k.count - 960 { break }
                try await Task.sleep(for: .milliseconds(2))
            }
            let stopStart = clock.now
            stopCont.finish()
            await stopTask.value
            let dtStopDrain = Self.milliseconds(stopStart.duration(to: clock.now))
            stopDrainMs.append(dtStopDrain)

            cpuSamples.append(max(0, Self.processCPUTimeMs() - cpuBefore))
            if let fp = Self.currentPhysFootprintMB() {
                footprints.append(fp)
            }

            if trial == 0 {
                recordedSegments = collected.withLock { list in
                    list.map { seg in
                        let st = Int((seg.start * 100).rounded())
                        let en = Int((seg.end * 100).rounded())
                        return "spk=\(seg.speaker.storageKey)|s=\(st)|e=\(en)|w=\(seg.words.count)|text=\(seg.text)"
                    }
                }
            }
        }

        await backend.tearDown()

        let scenario = P2ScenarioResult(
            metrics: [
                "backend_prepare_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: [prepareMs]),
                "utterance_end_to_emit_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: utteranceEndToEmitMs),
                "stop_drain_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: stopDrainMs),
                "continuous_total_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: continuousTotalMs),
                "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuSamples),
                "phys_footprint_mb": .make(unit: "MB", direction: .lowerIsBetter, samples: footprints),
            ],
            counters: [
                "turns_per_trial": latencyTurns.count,
                "timed_out_turns": timedOutTurns,
                "trials": trials,
                "continuous_segments": recordedSegments.count,
                "diarizer_active": diarizerAvailable ? 1 : 0,
            ],
            parity: P2ParityRecord(
                sha256: Self.sha256Hex(recordedSegments.joined(separator: "\n")),
                sampleOutputs: Array(recordedSegments.prefix(8))
            )
        )
        return (scenario, recordedSegments)
        } catch {
            await backend.tearDown()
            throw error
        }
    }

    // MARK: - Helpers

    private static func selectMultilingualMeetingClips(from clips: [P2LoadedClip]) -> [P2LoadedClip] {
        let wantedIDs = [
            "real_en_short_01",
            "syn_de_short",
            "real_en_med_01",
            "syn_fr_med",
            "real_en_long_01",
        ]
        let selected = wantedIDs.compactMap { id in clips.first(where: { $0.meta.id == id }) }
        return selected.isEmpty ? Array(clips.prefix(4)) : selected
    }

    private static func selectEnglishMeetingClips(from clips: [P2LoadedClip]) -> [P2LoadedClip] {
        let wantedIDs = [
            "real_en_short_01",
            "real_en_short_02",
            "real_en_med_01",
            "real_en_long_01",
        ]
        let selected = wantedIDs.compactMap { id in clips.first(where: { $0.meta.id == id }) }
        return selected.isEmpty ? clips.filter { $0.meta.language == "en" } : selected
    }

    private static func make48kStereoBuffers(
        fromMono16k samples: [Float],
        targetDurationSeconds: Double,
        chunkDurationSeconds: Double
    ) throws -> [AVAudioPCMBuffer] {
        let targetMonoCount = Int(targetDurationSeconds * 16_000)
        var padded: [Float] = []
        padded.reserveCapacity(targetMonoCount)
        while padded.count < targetMonoCount {
            let need = min(samples.count, targetMonoCount - padded.count)
            padded.append(contentsOf: samples[..<need])
        }
        return try make48kStereoBuffers(fromMono16kExact: padded, chunkDurationSeconds: chunkDurationSeconds)
    }

    private static func make48kStereoBuffers(
        fromMono16kExact monoSamples: [Float],
        chunkDurationSeconds: Double
    ) throws -> [AVAudioPCMBuffer] {
        guard !monoSamples.isEmpty else { return [] }
        let ratio = 3 // 16 kHz -> 48 kHz exact integer factor via linear interpolation for deterministic audio fixture
        let totalOutFrames = monoSamples.count * ratio
        let chunkFrames = max(1, Int((chunkDurationSeconds * 48_000).rounded()))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!

        var buffers: [AVAudioPCMBuffer] = []
        buffers.reserveCapacity((totalOutFrames + chunkFrames - 1) / chunkFrames)
        var frameOffset = 0
        while frameOffset < totalOutFrames {
            let count = min(chunkFrames, totalOutFrames - frameOffset)
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
            buf.frameLength = AVAudioFrameCount(count)
            let left = buf.floatChannelData![0]
            let right = buf.floatChannelData![1]
            for i in 0..<count {
                let globalOut = frameOffset + i
                let srcIdx = globalOut / ratio
                let frac = Float(globalOut % ratio) / Float(ratio)
                let s0 = monoSamples[srcIdx]
                let s1 = srcIdx + 1 < monoSamples.count ? monoSamples[srcIdx + 1] : s0
                let sample = s0 + (s1 - s0) * frac
                left[i] = sample
                right[i] = sample
            }
            buffers.append(buf)
            frameOffset += count
        }
        return buffers
    }

    private static func make48kStereoSilenceBuffers(
        durationSeconds: Double,
        chunkDurationSeconds: Double
    ) throws -> [AVAudioPCMBuffer] {
        let totalFrames = Int((durationSeconds * 48_000).rounded())
        let chunkFrames = max(1, Int((chunkDurationSeconds * 48_000).rounded()))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        var buffers: [AVAudioPCMBuffer] = []
        var offset = 0
        while offset < totalFrames {
            let count = min(chunkFrames, totalFrames - offset)
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
            buf.frameLength = AVAudioFrameCount(count)
            memset(buf.floatChannelData![0], 0, count * MemoryLayout<Float>.size)
            memset(buf.floatChannelData![1], 0, count * MemoryLayout<Float>.size)
            buffers.append(buf)
            offset += count
        }
        return buffers
    }

    private static func quantizedSamplesDigest(_ samples: [Float]) -> String {
        var hasher = SHA256()
        var quantized = [Int32]()
        quantized.reserveCapacity(samples.count)
        for sample in samples {
            let scaled = (sample * 10_000).rounded()
            let clamped = scaled.isFinite ? max(-100_000, min(100_000, scaled)) : 0
            quantized.append(Int32(clamped))
        }
        quantized.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func loadCorpusManifest(from corpusDir: URL) throws -> P2CorpusManifest {
        let data = try Data(contentsOf: corpusDir.appendingPathComponent("manifest.json"))
        return try JSONDecoder().decode(P2CorpusManifest.self, from: data)
    }

    private static func loadCorpusAudio(manifest: P2CorpusManifest, corpusDir: URL) throws -> [P2LoadedClip] {
        try manifest.clips.map { meta in
            let url = corpusDir.appendingPathComponent(meta.file)
            let samples = try DictationAudioAnalyzer.loadMono16kSamples(from: url)
            return P2LoadedClip(meta: meta, samples: samples)
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }

    private static func processCPUTimeMs() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let userMs = Double(usage.ru_utime.tv_sec) * 1_000.0 + Double(usage.ru_utime.tv_usec) / 1_000.0
        let sysMs = Double(usage.ru_stime.tv_sec) * 1_000.0 + Double(usage.ru_stime.tv_usec) / 1_000.0
        return userMs + sysMs
    }

    private static func currentPhysFootprintMB() -> Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    private static func sha256Hex(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizedErrorRatePercent(reference: String, hypothesis: String, language: String) -> Double {
        let isCJK = (language == "ja" || language == "zh")
        if isCJK {
            let refChars = Array(reference.lowercased().filter { !$0.isWhitespace })
            let hypChars = Array(hypothesis.lowercased().filter { !$0.isWhitespace })
            if refChars.isEmpty && hypChars.isEmpty { return 0 }
            let dist = levenshteinDistance(refChars, hypChars)
            return Double(dist) / Double(max(1, refChars.count)) * 100.0
        }
        let refWords = normalizedWords(reference)
        let hypWords = normalizedWords(hypothesis)
        if refWords.isEmpty && hypWords.isEmpty { return 0 }
        let dist = levenshteinDistance(refWords, hypWords)
        return Double(dist) / Double(max(1, refWords.count)) * 100.0
    }

    private static func normalizedWords(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0.isPunctuation })
            .map(String.init)
    }

    private static func levenshteinDistance<T: Equatable>(_ lhs: [T], _ rhs: [T]) -> Int {
        if lhs.isEmpty { return rhs.count }
        if rhs.isEmpty { return lhs.count }
        var dp = Array(0...rhs.count)
        for i in 1...lhs.count {
            var prev = dp[0]
            dp[0] = i
            for j in 1...rhs.count {
                let temp = dp[j]
                let cost = lhs[i - 1] == rhs[j - 1] ? 0 : 1
                dp[j] = min(dp[j] + 1, dp[j - 1] + 1, prev + cost)
                prev = temp
            }
        }
        return dp[rhs.count]
    }
}

// MARK: - Supporting Helpers & Report Types

private struct P2NoopVADProvider: MeetingVADProvider {
    private final class Session: MeetingVADSession, @unchecked Sendable {
        func processChunk(_: [Float]) async throws -> MeetingVADEventKind? { nil }
    }
    func makeSession() async -> any MeetingVADSession { Session() }
}

private final class P2NoopMeetingBackend: MeetingTranscriptionBackend, @unchecked Sendable {
    let displayName = "NoopBenchBackend"
    func prepare(onStatus _: @Sendable (String) -> Void) async throws {}
    func transcribe(_: [Float], locale _: Locale) async throws -> String { "" }
}

private final class P2TurnEmitGate: @unchecked Sendable {
    private struct State {
        var epoch: UInt64 = 0
        var signaled = false
        var continuation: CheckedContinuation<Bool, Never>?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    @discardableResult
    func armNextTurn() -> UInt64 {
        state.withLock { s in
            s.epoch &+= 1
            s.signaled = false
            s.continuation = nil
            return s.epoch
        }
    }

    func signal(segment _: MeetingTranscribedSegment) {
        let cont = state.withLock { s -> CheckedContinuation<Bool, Never>? in
            s.signaled = true
            let c = s.continuation
            s.continuation = nil
            return c
        }
        cont?.resume(returning: true)
    }

    func waitForEmit(timeout: Duration) async -> Bool {
        let (alreadySignaled, targetEpoch) = state.withLock { ($0.signaled, $0.epoch) }
        if alreadySignaled { return true }

        let waiter = Task<Bool, Never> {
            await withCheckedContinuation { cont in
                let immediate = self.state.withLock { s -> Bool in
                    if s.epoch != targetEpoch || s.signaled { return true }
                    s.continuation = cont
                    return false
                }
                if immediate {
                    cont.resume(returning: true)
                }
            }
        }
        let timer = Task<Void, Never> {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let timedOutCont = self.state.withLock { s -> CheckedContinuation<Bool, Never>? in
                guard s.epoch == targetEpoch, !s.signaled else { return nil }
                s.signaled = true
                let c = s.continuation
                s.continuation = nil
                return c
            }
            timedOutCont?.resume(returning: false)
        }
        let ok = await waiter.value
        timer.cancel()
        _ = await timer.value
        return ok
    }
}

private struct P2CorpusManifest: Codable {
    let version: Int
    let clips: [P2CorpusMeta]
}

private struct P2CorpusMeta: Codable {
    let id: String
    let file: String
    let source: String
    let bucket: String
    let language: String
    let energy: String
    let durationS: Double
    let reference: String

    enum CodingKeys: String, CodingKey {
        case id, file, source, bucket, language, energy, reference
        case durationS = "duration_s"
    }
}

private struct P2LoadedClip {
    let meta: P2CorpusMeta
    let samples: [Float]
}

private struct P2BucketedLatencies {
    var all: [Double] = []
    var short: [Double] = []
    var medium: [Double] = []
    var long: [Double] = []
    var monologue: [Double] = []
    var multilingual: [Double] = []
    var quiet: [Double] = []

    mutating func record(ms: Double, meta: P2CorpusMeta) {
        all.append(ms)
        switch meta.bucket {
        case "short": short.append(ms)
        case "medium": medium.append(ms)
        case "long": long.append(ms)
        case "monologue": monologue.append(ms)
        default: break
        }
        if meta.language != "en" { multilingual.append(ms) }
        if meta.energy == "quiet" { quiet.append(ms) }
    }

    func insert(prefix: String, into dict: inout [String: P2MetricRecord]) {
        let pairs: [(String, [Double])] = [
            ("all_ms", all),
            ("short_ms", short),
            ("medium_ms", medium),
            ("long_ms", long),
            ("monologue_ms", monologue),
            ("multilingual_ms", multilingual),
            ("quiet_ms", quiet),
        ]
        for (suffix, samples) in pairs where !samples.isEmpty {
            dict[prefix + suffix] = .make(unit: "ms", direction: .lowerIsBetter, samples: samples)
        }
    }
}

private struct P2Report: Codable {
    let schemaVersion: Int
    let gitRev: String
    let buildConfig: String
    let hostArch: String
    let osVersion: String
    let seed: Int
    let recordedAt: String
    let runID: String
    let scenarios: [String: P2ScenarioResult]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case gitRev = "git_rev"
        case buildConfig = "build_config"
        case hostArch = "host_arch"
        case osVersion = "os_version"
        case seed
        case recordedAt = "recorded_at"
        case runID = "run_id"
        case scenarios
    }
}

private struct P2ScenarioResult: Codable {
    let metrics: [String: P2MetricRecord]
    let counters: [String: Int]
    let parity: P2ParityRecord
}

private struct P2MetricRecord: Codable {
    enum Direction: String, Codable {
        case lowerIsBetter = "lower_is_better"
        case higherIsBetter = "higher_is_better"
        case structuralZero = "structural_zero"
    }

    struct Summary: Codable {
        let n: Int
        let mean: Double
        let p50: Double
        let p95: Double
        let p99: Double
        let max: Double
    }

    let unit: String
    let direction: Direction
    let rawSamples: [Double]
    let summary: Summary

    enum CodingKeys: String, CodingKey {
        case unit
        case direction
        case rawSamples = "raw_samples"
        case summary
    }

    static func make(unit: String, direction: Direction, samples: [Double]) -> P2MetricRecord {
        let sorted = samples.sorted()
        let count = sorted.count
        let mean = count > 0 ? sorted.reduce(0, +) / Double(count) : 0
        func pct(_ p: Double) -> Double {
            guard count > 0 else { return 0 }
            let idx = min(count - 1, Int(Double(count - 1) * p))
            return sorted[idx]
        }
        return P2MetricRecord(
            unit: unit,
            direction: direction,
            rawSamples: samples,
            summary: Summary(
                n: count,
                mean: mean,
                p50: pct(0.50),
                p95: pct(0.95),
                p99: pct(0.99),
                max: sorted.last ?? 0
            )
        )
    }
}

private struct P2ParityRecord: Codable {
    let sha256: String
    let sampleOutputs: [String]

    enum CodingKeys: String, CodingKey {
        case sha256
        case sampleOutputs = "sample_outputs"
    }
}

private struct P2DetailsReport: Codable {
    let corpusCount: Int
    var modelTranscripts: [String: [String: String]]
    var streamingComparisons: [String: [String: String]]
    var meetingSegments: [String: [String]]
}

private final class P2SinglePauseStreamTranscriber: StreamingDictationTranscriber, Sendable {
    private let base: FluidAudioAdapter
    private let decoder: PauseCommittedStreamingDecoder

    init(base: FluidAudioAdapter, decoder: PauseCommittedStreamingDecoder) {
        self.base = base
        self.decoder = decoder
    }

    var id: String { base.id }
    var displayName: String { base.displayName }
    var description: String { base.description }
    var isLoaded: Bool { base.isLoaded }
    var isDownloaded: Bool { base.isDownloaded }
    var requiresDownload: Bool { base.requiresDownload }
    var downloadSizeBytes: Int64 { base.downloadSizeBytes }
    var modelURL: URL? { base.modelURL }
    var supportedLanguageCodes: Set<String> { base.supportedLanguageCodes }
    var supportsAutoLanguageDetection: Bool { base.supportsAutoLanguageDetection }
    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        try await base.download(onProgress: onProgress)
    }
    func load() async throws { try await base.load() }
    func unload() { base.unload() }
    func transcribe(audioURL: URL, language: String?) async throws -> String {
        try await base.transcribe(audioURL: audioURL, language: language)
    }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String {
        try await base.transcribe(audioSamples: audioSamples, language: language)
    }
    func makeDictationStream(language: String?) async throws -> any DictationStreamingDecoder { decoder }
}
