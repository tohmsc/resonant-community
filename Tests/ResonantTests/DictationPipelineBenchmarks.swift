import AVFoundation
import CryptoKit
import CTranscribe
import Darwin
import Defaults
import FluidAudio
import Foundation
import os
import XCTest
@testable import Resonant

/// Opt-in Release benchmark & multilingual quality-parity suite for the
/// macOS dictation critical path (key-release -> capture stop -> ASR -> post-process -> pre-paste).
///
/// Never runs during normal `swift test` unless `RESONANT_DICTATION_BENCH_OUT`
/// and `RESONANT_BENCH_CORPUS_DIR` are both set.
@MainActor
final class DictationPipelineBenchmarks: XCTestCase {

    // MARK: - Entry Point

    func testRunDictationPipelineBenchmarks() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let outPath = env["RESONANT_DICTATION_BENCH_OUT"], !outPath.isEmpty,
              let corpusDirPath = env["RESONANT_BENCH_CORPUS_DIR"], !corpusDirPath.isEmpty else {
            throw XCTSkip("Set RESONANT_DICTATION_BENCH_OUT and RESONANT_BENCH_CORPUS_DIR to run dictation benchmarks.")
        }

        let corpusDir = URL(fileURLWithPath: corpusDirPath, isDirectory: true)
        let manifest = try Self.loadCorpusManifest(from: corpusDir)
        let loadedClips = try Self.loadCorpusAudio(manifest: manifest, corpusDir: corpusDir)

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-dict-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        var scenarios: [String: BenchScenarioResult] = [:]
        var details = BenchDetailsReport(
            corpusCount: loadedClips.count,
            cohereProbe: nil,
            cohereWordTranscripts: [:],
            cohereNoneTranscripts: [:],
            cohereWordVsNoneDiffs: [:],
            cohereStreamingTranscripts: [:],
            cohereStreamingVsBatchDiffs: [:],
            cohereStreamingQuality: nil,
            parakeetTranscripts: [:],
            postProcessOutputs: [:],
            postProcessStageMeansMs: [:]
        )

        scenarios["capture_stop_drain"] = try await runCaptureStopDrain(root: tempRoot)
        scenarios["pre_tx_gate_and_prep"] = try await runPreTxGateAndPrep(clips: loadedClips)
        scenarios["vad_segment_analysis"] = try await runVadSegmentAnalysis(clips: loadedClips)

        let (cohereScenario, cohereDetails) = try await runCohere2NanoGGUF(clips: loadedClips)
        scenarios["asr_cohere2_nano_gguf"] = cohereScenario
        details.cohereProbe = cohereDetails.probe
        details.cohereWordTranscripts = cohereDetails.wordTranscripts
        details.cohereNoneTranscripts = cohereDetails.noneTranscripts
        details.cohereWordVsNoneDiffs = cohereDetails.diffs

        let (streamScenario, streamDetails) = try await runCohere2NanoStreaming(
            clips: loadedClips,
            batchTranscripts: cohereDetails.wordTranscripts
        )
        scenarios["asr_cohere2_nano_streaming"] = streamScenario
        details.cohereStreamingTranscripts = streamDetails.transcripts
        details.cohereStreamingVsBatchDiffs = streamDetails.diffs
        details.cohereStreamingQuality = streamDetails.quality

        scenarios["asr_cohere2_nano_streaming_preview"] = try await runCohere2NanoStreamingPreview(
            clips: loadedClips
        )

        let (parakeetScenario, parakeetTranscripts) = try await runParakeetV3(clips: loadedClips)
        scenarios["asr_parakeet_v3"] = parakeetScenario
        details.parakeetTranscripts = parakeetTranscripts

        let (postScenario, postOutputs, stageMeans) = await runPostProcessPerStage(clips: loadedClips)
        scenarios["post_process_per_stage"] = postScenario
        details.postProcessOutputs = postOutputs
        details.postProcessStageMeansMs = stageMeans

        scenarios["pre_paste_persistence_and_setup"] = try await runPrePastePersistence(root: tempRoot)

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

        let report = BenchReport(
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

    // MARK: - 1. Capture Stop Drain & Finish

    private func runCaptureStopDrain(root: URL) async throws -> BenchScenarioResult {
        let workDir = root.appendingPathComponent("capture_stop", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let clock = ContinuousClock()
        let warmups = 1
        let trials = 5

        var finish5sMs: [Double] = []
        var finish20sMs: [Double] = []
        var finish45sDiskMs: [Double] = []
        var cpuMsSamples: [Double] = []
        var peakFootprintMB: [Double] = []
        var parityHashes: [String] = []

        for trial in 0..<(warmups + trials) {
            let cpuBefore = Self.processCPUTimeMs()
            let t5 = try runSingleSinkCapture(seconds: 5, url: workDir.appendingPathComponent("cap5-\(trial).caf"), clock: clock)
            let t20 = try runSingleSinkCapture(seconds: 20, url: workDir.appendingPathComponent("cap20-\(trial).caf"), clock: clock)
            let t45 = try runSingleSinkCapture(seconds: 45, url: workDir.appendingPathComponent("cap45-\(trial).caf"), clock: clock)
            let cpuDelta = max(0, Self.processCPUTimeMs() - cpuBefore)

            if trial >= warmups {
                finish5sMs.append(t5.elapsedMs)
                finish20sMs.append(t20.elapsedMs)
                finish45sDiskMs.append(t45.elapsedMs)
                cpuMsSamples.append(cpuDelta)
                if let fp = Self.currentPhysFootprintMB() {
                    peakFootprintMB.append(fp)
                }
                if trial == warmups {
                    parityHashes = [
                        "5s:\(t5.sampleCount):\(t5.inMemory)",
                        "20s:\(t20.sampleCount):\(t20.inMemory)",
                        "45s:\(t45.sampleCount):\(t45.inMemory)",
                    ]
                }
            }
        }

        let parityJoined = parityHashes.joined(separator: "|")
        return BenchScenarioResult(
            metrics: [
                "finish_5s_inmem_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: finish5sMs),
                "finish_20s_inmem_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: finish20sMs),
                "finish_45s_disk_fallback_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: finish45sDiskMs),
                "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuMsSamples),
                "phys_footprint_mb": .make(unit: "MB", direction: .lowerIsBetter, samples: peakFootprintMB),
            ],
            counters: ["trials": trials],
            parity: BenchParityRecord(sha256: Self.sha256Hex(parityJoined), sampleOutputs: parityHashes)
        )
    }

    private func runSingleSinkCapture(
        seconds: Int,
        url: URL,
        clock: ContinuousClock
    ) throws -> (elapsedMs: Double, sampleCount: Int, inMemory: Bool) {
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()
        let token = try sink.beginRecording(to: url)
        let chunkFrames = 320
        let totalChunks = (seconds * 16_000) / chunkFrames
        let chunk = (0..<chunkFrames).map { Int16(truncatingIfNeeded: ($0 * 97) % 4_000 - 2_000) }

        chunk.withUnsafeBufferPointer { buf in
            for idx in 0..<totalChunks {
                sink.append(buf, arrivalUptime: 1_000.0 + Double(idx) * 0.02)
            }
        }

        let start = clock.now
        let summary = sink.finish(token)
        var resolvedCount = summary?.canonicalSamples?.count ?? 0
        let hadInMemory = summary?.canonicalSamples != nil
        if summary?.canonicalSamples == nil, let finishedURL = summary?.url {
            let loaded = try DictationAudioAnalyzer.loadMono16kSamples(from: finishedURL)
            resolvedCount = loaded.count
        }
        let elapsedMs = Self.milliseconds(start.duration(to: clock.now))
        return (elapsedMs, resolvedCount, hadInMemory)
    }

    // MARK: - 2. Pre-Transcription Gate & Preparation

    private func runPreTxGateAndPrep(clips: [LoadedClip]) async throws -> BenchScenarioResult {
        let clock = ContinuousClock()
        let warmups = 1
        let trials = 3

        var allMs: [Double] = []
        var shortMs: [Double] = []
        var mediumMs: [Double] = []
        var longMs: [Double] = []
        var monologueMs: [Double] = []
        var cpuMsSamples: [Double] = []
        var parityLines: [String] = []

        for trial in 0..<(warmups + trials) {
            let cpuBefore = Self.processCPUTimeMs()
            for clip in clips {
                let start = clock.now
                let gate = try await DictationQuietSpeechRecovery.evaluatePreTranscriptionGate(audioSamples: clip.samples)
                let prepared = try TranscriberAudioSupport.preparedInput(clip.samples)
                let silent = CohereTranscribe2Adapter.isSilentAudio(prepared.preparedSamples)
                let elapsed = Self.milliseconds(start.duration(to: clock.now))

                if trial >= warmups {
                    allMs.append(elapsed)
                    switch clip.meta.bucket {
                    case "short": shortMs.append(elapsed)
                    case "medium": mediumMs.append(elapsed)
                    case "long": longMs.append(elapsed)
                    case "monologue": monologueMs.append(elapsed)
                    default: break
                    }
                    if trial == warmups {
                        parityLines.append("\(clip.meta.id):rej=\(gate.shouldReject):quiet=\(gate.quietSpeechEligible):n=\(prepared.preparedSamples.count):sil=\(silent)")
                    }
                }
            }
            if trial >= warmups {
                cpuMsSamples.append(max(0, Self.processCPUTimeMs() - cpuBefore))
            }
        }

        return BenchScenarioResult(
            metrics: [
                "all_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: allMs),
                "short_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: shortMs),
                "medium_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: mediumMs),
                "long_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: longMs),
                "monologue_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: monologueMs),
                "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuMsSamples),
            ],
            counters: ["clips": clips.count, "trials": trials],
            parity: BenchParityRecord(
                sha256: Self.sha256Hex(parityLines.joined(separator: "\n")),
                sampleOutputs: Array(parityLines.prefix(8))
            )
        )
    }

    // MARK: - 3. VAD Segment Analysis (Silero VAD)

    private func runVadSegmentAnalysis(clips: [LoadedClip]) async throws -> BenchScenarioResult {
        let clock = ContinuousClock()
        let vadClips = clips.filter { ["medium", "long", "monologue"].contains($0.meta.bucket) }
        if let first = vadClips.first {
            _ = try await DictationAudioAnalyzer.analyze(audioSamples: first.samples)
        }

        let trials = 2
        var allMs: [Double] = []
        var mediumMs: [Double] = []
        var longMs: [Double] = []
        var monologueMs: [Double] = []
        var cpuMsSamples: [Double] = []
        var parityLines: [String] = []

        for trial in 0..<trials {
            let cpuBefore = Self.processCPUTimeMs()
            for clip in vadClips {
                let start = clock.now
                let analysis = try await DictationAudioAnalyzer.analyze(audioSamples: clip.samples)
                let elapsed = Self.milliseconds(start.duration(to: clock.now))
                allMs.append(elapsed)
                switch clip.meta.bucket {
                case "medium": mediumMs.append(elapsed)
                case "long": longMs.append(elapsed)
                case "monologue": monologueMs.append(elapsed)
                default: break
                }
                if trial == 0 {
                    let voicedMs = Int((analysis.voicedDuration * 1_000).rounded())
                    parityLines.append("\(clip.meta.id):seg=\(analysis.speechSegments.count):voicedMs=\(voicedMs):src=\(analysis.segmentationSource.rawValue)")
                }
            }
            cpuMsSamples.append(max(0, Self.processCPUTimeMs() - cpuBefore))
        }

        return BenchScenarioResult(
            metrics: [
                "all_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: allMs),
                "medium_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: mediumMs),
                "long_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: longMs),
                "monologue_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: monologueMs),
                "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuMsSamples),
            ],
            counters: ["clips": vadClips.count, "trials": trials],
            parity: BenchParityRecord(
                sha256: Self.sha256Hex(parityLines.joined(separator: "\n")),
                sampleOutputs: Array(parityLines.prefix(8))
            )
        )
    }

    // MARK: - 4. Cohere Transcribe 2 Nano (GGUF / Metal)

    private struct CohereBenchDetails {
        let probe: CTranscribeProbeSummary?
        let wordTranscripts: [String: String]
        let noneTranscripts: [String: String]
        let diffs: [String: String]
    }

    private func runCohere2NanoGGUF(
        clips: [LoadedClip]
    ) async throws -> (BenchScenarioResult, CohereBenchDetails) {
        let settings = SettingsManager.shared
        let savedFillers = settings.removeFillersEnabled
        let savedFalseStarts = settings.removeFalseStartsEnabled
        let savedPrimed = settings.primedLanguages
        let savedLang = settings.transcriptionLanguage
        defer {
            settings.removeFillersEnabled = savedFillers
            settings.removeFalseStartsEnabled = savedFalseStarts
            settings.primedLanguages = savedPrimed
            settings.transcriptionLanguage = savedLang
        }
        settings.removeFillersEnabled = true
        settings.removeFalseStartsEnabled = true
        settings.primedLanguages = ["en"]
        settings.transcriptionLanguage = "auto"

        let adapter = CohereTranscribe2Adapter(variant: .nano)
        XCTAssertTrue(adapter.isDownloaded, "Cohere Transcribe 2 Nano GGUF must be downloaded locally")

        let clock = ContinuousClock()
        let loadStart = clock.now
        try await adapter.load()
        let loadMs = Self.milliseconds(loadStart.duration(to: clock.now))
        defer { adapter.unload() }

        if let warmClip = clips.first(where: { $0.meta.bucket == "short" }) ?? clips.first {
            _ = try await adapter.transcribeDetailed(audioSamples: warmClip.samples, language: nil)
            _ = try await adapter.transcribe(audioSamples: warmClip.samples, language: nil)
        }

        let trials = 2
        var wordMetrics = BucketedLatencies()
        var noneMetrics = BucketedLatencies()
        var cpuMsSamples: [Double] = []
        var footprintSamples: [Double] = []

        var wordTranscripts: [String: String] = [:]
        var noneTranscripts: [String: String] = [:]
        var diffs: [String: String] = [:]
        var wordTimingsCount = 0

        for trial in 0..<trials {
            let cpuBefore = Self.processCPUTimeMs()
            for clip in clips {
                let wStart = clock.now
                let detailed = try await adapter.transcribeDetailed(audioSamples: clip.samples, language: nil)
                let wMs = Self.milliseconds(wStart.duration(to: clock.now))
                wordMetrics.record(ms: wMs, meta: clip.meta)

                let nStart = clock.now
                let plain = try await adapter.transcribe(audioSamples: clip.samples, language: nil)
                let nMs = Self.milliseconds(nStart.duration(to: clock.now))
                noneMetrics.record(ms: nMs, meta: clip.meta)

                if trial == 0 {
                    wordTranscripts[clip.meta.id] = detailed.text
                    noneTranscripts[clip.meta.id] = plain
                    wordTimingsCount += detailed.tokenTimings.count
                    if detailed.text != plain {
                        diffs[clip.meta.id] = "WORD=\(detailed.text) || NONE=\(plain)"
                    }
                }
            }
            cpuMsSamples.append(max(0, Self.processCPUTimeMs() - cpuBefore))
            if let fp = Self.currentPhysFootprintMB() {
                footprintSamples.append(fp)
            }
        }

        adapter.unload()
        try? await Task.sleep(for: .milliseconds(50))
        let probe = try runDirectCTranscribeProbe(clips: clips)

        let parityLines = clips.map { clip in
            let id = clip.meta.id
            return "\(id)|W:\(wordTranscripts[id] ?? "")|N:\(noneTranscripts[id] ?? "")"
        }

        var metrics: [String: BenchMetricRecord] = [
            "model_load_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: [loadMs]),
            "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuMsSamples),
            "phys_footprint_mb": .make(unit: "MB", direction: .lowerIsBetter, samples: footprintSamples),
        ]
        wordMetrics.insert(prefix: "word_ts_", into: &metrics)
        noneMetrics.insert(prefix: "no_ts_", into: &metrics)

        let scenario = BenchScenarioResult(
            metrics: metrics,
            counters: [
                "clips": clips.count,
                "trials": trials,
                "word_timings_total": wordTimingsCount,
                "word_vs_none_diffs": diffs.count,
            ],
            parity: BenchParityRecord(
                sha256: Self.sha256Hex(parityLines.joined(separator: "\n")),
                sampleOutputs: Array(parityLines.prefix(6))
            )
        )
        return (scenario, CohereBenchDetails(
            probe: probe,
            wordTranscripts: wordTranscripts,
            noneTranscripts: noneTranscripts,
            diffs: diffs
        ))
    }

    private func runCohere2NanoStreaming(
        clips: [LoadedClip],
        batchTranscripts: [String: String]
    ) async throws -> (BenchScenarioResult, CohereStreamingDetails) {
        let settings = SettingsManager.shared
        let savedFillers = settings.removeFillersEnabled
        let savedFalseStarts = settings.removeFalseStartsEnabled
        let savedPrimed = settings.primedLanguages
        let savedLang = settings.transcriptionLanguage
        let savedPreview = settings.liveTranscriptPreviewEnabled
        let savedFieldStream = settings.liveFieldStreamingEnabled
        defer {
            settings.removeFillersEnabled = savedFillers
            settings.removeFalseStartsEnabled = savedFalseStarts
            settings.primedLanguages = savedPrimed
            settings.transcriptionLanguage = savedLang
            settings.liveTranscriptPreviewEnabled = savedPreview
            settings.liveFieldStreamingEnabled = savedFieldStream
        }
        settings.removeFillersEnabled = true
        settings.removeFalseStartsEnabled = true
        settings.primedLanguages = ["en"]
        settings.transcriptionLanguage = "auto"
        settings.liveTranscriptPreviewEnabled = false
        settings.liveFieldStreamingEnabled = false

        let adapter = CohereTranscribe2Adapter(variant: .nano)
        try await adapter.load()
        defer { adapter.unload() }

        if let warmClip = clips.first(where: { $0.meta.bucket == "short" }) ?? clips.first {
            let warmStream = try await adapter.makeDictationStream(language: nil)
            _ = try await warmStream.append(warmClip.samples)
            _ = try await warmStream.finish()
        }

        let trials = 2
        let clock = ContinuousClock()
        let bufferCapacity = DictationStreamingAudioBuffer.defaultCapacity
        var finishMetrics = BucketedLatencies()
        var cpuMsSamples: [Double] = []
        var werCerSamples: [Double] = []
        var streamTranscripts: [String: String] = [:]
        var diffs: [String: String] = [:]
        var perLangErrors: [String: [Double]] = [:]
        var reusedCount = 0
        var fallbackCount = 0
        var acceptedTrial0Count = 0
        var identicalCount = 0
        var committedTotal = 0
        var fallbackClipIDs: [String] = []

        for trial in 0..<trials {
            let cpuBefore = Self.processCPUTimeMs()
            for clip in clips {
                let decoder = try adapter.makeCohere2Stream(language: nil, emitRollingPreview: false)
                let buffer = DictationStreamingAudioBuffer(capacity: bufferCapacity)
                let controller = DictationStreamingController()
                let benchTranscriber = FixedStreamBenchTranscriber(base: adapter, decoder: decoder)
                controller.begin(
                    buffer: buffer,
                    transcriber: benchTranscriber,
                    language: nil,
                    rollingPreviewEnabled: false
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

                // Wait until speculative worker drains all complete pre-tail chunks and finishes any active append.
                let tailFloor = max(8_000, chunkSize)
                for _ in 0..<600 {
                    if buffer.unreadSampleCount <= tailFloor { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                _ = await decoder.metricsSnapshot()

                let finishStart = clock.now
                let resolved: DetailedTranscription?
                if let streamed = await controller.finish(canonicalSamples: clip.samples),
                   !streamed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    resolved = streamed
                } else {
                    resolved = nil
                }
                let acceptedStream = resolved != nil
                if resolved == nil {
                    _ = try await adapter.transcribeDetailed(audioSamples: clip.samples, language: nil)
                }
                let finishMs = Self.milliseconds(finishStart.duration(to: clock.now))
                finishMetrics.record(ms: finishMs, meta: clip.meta)

                if acceptedStream, controller.lastOutcome == "reused_stream" {
                    reusedCount += 1
                } else {
                    fallbackCount += 1
                    if trial == 0 {
                        fallbackClipIDs.append(clip.meta.id)
                    }
                }
                if trial == 0 {
                    let snap = await decoder.metricsSnapshot()
                    committedTotal += snap.committedChunks
                    if let resolved {
                        acceptedTrial0Count += 1
                        let text = resolved.text
                        streamTranscripts[clip.meta.id] = text
                        let batch = batchTranscripts[clip.meta.id] ?? ""
                        let errPct = Self.normalizedErrorRatePercent(reference: batch, hypothesis: text, language: clip.meta.language)
                        werCerSamples.append(errPct)
                        perLangErrors[clip.meta.language, default: []].append(errPct)
                        if text == batch {
                            identicalCount += 1
                        } else {
                            diffs[clip.meta.id] = String(format: "ERR=%.2f%% chunks=%d | STREAM=%@ || BATCH=%@", errPct, snap.committedChunks, text, batch)
                        }
                    } else {
                        diffs[clip.meta.id] = "FALLBACK (\(controller.lastOutcome)) chunks=\(snap.committedChunks)"
                    }
                }
            }
            cpuMsSamples.append(max(0, Self.processCPUTimeMs() - cpuBefore))
        }

        let parityLines = clips.map { "\($0.meta.id):\(streamTranscripts[$0.meta.id] ?? "FALLBACK")" }
        var perLangMean: [String: Double] = [:]
        for (lang, vals) in perLangErrors {
            perLangMean[lang] = vals.reduce(0, +) / Double(max(1, vals.count))
        }
        let meanErr = werCerSamples.isEmpty ? 0 : werCerSamples.reduce(0, +) / Double(werCerSamples.count)
        let maxErr = werCerSamples.max() ?? 0

        var metrics: [String: BenchMetricRecord] = [
            "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuMsSamples),
            "mean_wer_cer_pct": .make(unit: "pct", direction: .lowerIsBetter, samples: werCerSamples.isEmpty ? [0] : werCerSamples),
            "max_wer_cer_pct": .make(unit: "pct", direction: .lowerIsBetter, samples: [maxErr]),
        ]
        finishMetrics.insert(prefix: "finish_", into: &metrics)

        let scenario = BenchScenarioResult(
            metrics: metrics,
            counters: [
                "clips": clips.count,
                "trials": trials,
                "chunks_committed_total": committedTotal,
                "identical_clips": identicalCount,
                "accepted_clip_count": acceptedTrial0Count,
                "fallback_clip_count": fallbackClipIDs.count,
                "reused_stream_count": reusedCount,
                "fallback_count": fallbackCount,
            ],
            parity: BenchParityRecord(
                sha256: Self.sha256Hex(parityLines.joined(separator: "\n")),
                sampleOutputs: Array(parityLines.prefix(6))
            )
        )
        let quality = CohereStreamingQualitySummary(
            meanErrorRatePct: meanErr,
            maxErrorRatePct: maxErr,
            perLanguageMeanErrorRatePct: perLangMean,
            identicalClips: identicalCount,
            acceptedClips: acceptedTrial0Count,
            fallbackClips: fallbackClipIDs.count,
            fallbackTrialsCount: fallbackCount,
            fallbackClipIDs: fallbackClipIDs,
            totalClips: clips.count
        )
        return (scenario, CohereStreamingDetails(transcripts: streamTranscripts, diffs: diffs, quality: quality))
    }

    private func runCohere2NanoStreamingPreview(clips: [LoadedClip]) async throws -> BenchScenarioResult {
        let targetClips = clips.filter { $0.meta.bucket == "long" || $0.meta.bucket == "monologue" }
        let selectedClips = targetClips.isEmpty ? Array(clips.suffix(3)) : targetClips

        let adapter = CohereTranscribe2Adapter(variant: .nano)
        try await adapter.load()
        defer { adapter.unload() }

        if let warmClip = selectedClips.first {
            let warmStream = try await adapter.makeDictationStream(language: nil)
            _ = try await warmStream.append(Array(warmClip.samples.prefix(min(warmClip.samples.count, 32_000))))
            _ = try await warmStream.finish()
        }

        let clock = ContinuousClock()
        let bufferCapacity = DictationStreamingAudioBuffer.defaultCapacity
        var finishSamples: [Double] = []
        var cpuSamples: [Double] = []
        var reusedCount = 0
        var fallbackCount = 0
        var partialsTotal = 0
        var clipsWithPartials = 0
        var rollingPreviewDecodesTotal = 0
        var clipsWithRollingPreviews = 0
        var parityLines: [String] = []

        let cpuBefore = Self.processCPUTimeMs()
        for clip in selectedClips {
            let uptimeLock = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
            let decoder = try adapter.makeCohere2Stream(
                language: nil,
                emitRollingPreview: true,
                isLivePreviewSystemAllowed: { true },
                uptimeProvider: { uptimeLock.withLock { $0 } }
            )
            let buffer = DictationStreamingAudioBuffer(capacity: bufferCapacity)
            let controller = DictationStreamingController()
            var emittedPartials: [String] = []
            controller.onPartial = { text in
                emittedPartials.append(text)
            }
            let benchTranscriber = FixedStreamBenchTranscriber(base: adapter, decoder: decoder)
            controller.begin(
                buffer: buffer,
                transcriber: benchTranscriber,
                language: nil,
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
                let audioUptime = Double(end) / 16_000.0
                uptimeLock.withLock { $0 = audioUptime }
                buffer.append(chunk, uptime: audioUptime)
                offset = end
                await Task.yield()
            }

            let tailFloor = max(8_000, chunkSize)
            for _ in 0..<600 {
                if buffer.unreadSampleCount <= tailFloor { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let snap = await decoder.metricsSnapshot()
            rollingPreviewDecodesTotal += snap.rollingPreviewEmissions
            if snap.rollingPreviewEmissions > 0 { clipsWithRollingPreviews += 1 }

            let finishStart = clock.now
            let resolved: DetailedTranscription
            if let streamed = await controller.finish(canonicalSamples: clip.samples),
               !streamed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolved = streamed
                reusedCount += 1
            } else {
                resolved = try await adapter.transcribeDetailed(audioSamples: clip.samples, language: nil)
                fallbackCount += 1
            }
            finishSamples.append(Self.milliseconds(finishStart.duration(to: clock.now)))
            partialsTotal += emittedPartials.count
            if !emittedPartials.isEmpty { clipsWithPartials += 1 }
            parityLines.append("\(clip.meta.id):\(resolved.text)")
        }
        cpuSamples.append(max(0, Self.processCPUTimeMs() - cpuBefore))

        return BenchScenarioResult(
            metrics: [
                "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuSamples),
                "finish_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: finishSamples),
            ],
            counters: [
                "clips": selectedClips.count,
                "reused_stream_count": reusedCount,
                "fallback_count": fallbackCount,
                "rolling_preview_decodes_total": rollingPreviewDecodesTotal,
                "clips_with_rolling_previews": clipsWithRollingPreviews,
                "partials_total": partialsTotal,
                "clips_with_partials": clipsWithPartials,
            ],
            parity: BenchParityRecord(
                sha256: Self.sha256Hex(parityLines.joined(separator: "\n")),
                sampleOutputs: Array(parityLines.prefix(4))
            )
        )
    }

    private func runDirectCTranscribeProbe(clips: [LoadedClip]) throws -> CTranscribeProbeSummary? {
        let modelURL = CohereTranscribe2Adapter.modelFileURL(for: .nano)
        var loadParams = transcribe_model_load_params()
        transcribe_model_load_params_init(&loadParams)
        loadParams.backend = TRANSCRIBE_BACKEND_AUTO
        var model: OpaquePointer?
        let loadStatus = modelURL.path.withCString { transcribe_model_load_file($0, &loadParams, &model) }
        guard loadStatus == TRANSCRIBE_OK, let model else { return nil }
        defer { transcribe_model_free(model) }

        var caps = transcribe_capabilities()
        transcribe_capabilities_init(&caps)
        _ = transcribe_model_get_capabilities(model, &caps)
        let backend = transcribe_model_backend(model).map { String(cString: $0) } ?? "unknown"

        var sessionParams = transcribe_session_params()
        transcribe_session_params_init(&sessionParams)
        sessionParams.n_threads = Int32(CohereTranscribe2Adapter.optimalCPUThreadCount())
        var session: OpaquePointer?
        guard transcribe_session_init(model, &sessionParams, &session) == TRANSCRIBE_OK, let session else {
            return nil
        }
        defer { transcribe_session_free(session) }

        var limits = transcribe_session_limits()
        transcribe_session_limits_init(&limits)
        _ = transcribe_session_get_limits(session, &limits)

        let probeIDs = ["real_en_short_01", "real_en_med_01", "real_en_long_01", "syn_de_med"]
        let probeClips = probeIDs.compactMap { id in clips.first(where: { $0.meta.id == id }) }
        var timings: [CTranscribeClipTiming] = []

        for clip in probeClips {
            for (kindLabel, kind) in [("word", TRANSCRIBE_TIMESTAMPS_WORD), ("none", TRANSCRIBE_TIMESTAMPS_NONE)] {
                transcribe_reset_timings(session)
                var runParams = transcribe_run_params()
                transcribe_run_params_init(&runParams)
                runParams.task = TRANSCRIBE_TASK_TRANSCRIBE
                runParams.timestamps = kind
                runParams.transcript_style = TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN
                runParams.language = nil
                let status = clip.samples.withUnsafeBufferPointer { buf in
                    transcribe_run(session, buf.baseAddress, Int32(buf.count), &runParams)
                }
                var t = transcribe_timings()
                transcribe_timings_init(&t)
                _ = transcribe_get_timings(session, &t)
                let wordCount = Int(transcribe_n_words(session))
                timings.append(CTranscribeClipTiming(
                    clipID: clip.meta.id,
                    timestampsKind: kindLabel,
                    status: Int(status.rawValue),
                    melMs: Double(t.mel_ms),
                    encodeMs: Double(t.encode_ms),
                    decodeMs: Double(t.decode_ms),
                    wordCount: wordCount
                ))
            }
        }

        return CTranscribeProbeSummary(
            backend: backend,
            supportsSpecDecode: caps.supports_spec_decode,
            maxAudioMs: Int(caps.max_audio_ms),
            effectiveMaxAudioMs: Int(limits.effective_max_audio_ms),
            supportsTempFallback: transcribe_model_supports(model, TRANSCRIBE_FEATURE_TEMPERATURE_FALLBACK),
            supportsPrefix: transcribe_model_supports(model, TRANSCRIBE_FEATURE_TRANSCRIPT_PREFIX),
            timings: timings
        )
    }

    // MARK: - 5. Parakeet v3 (CoreML / ANE)

    private func runParakeetV3(
        clips: [LoadedClip]
    ) async throws -> (BenchScenarioResult, [String: String]) {
        let adapter = FluidAudioAdapter(variant: .parakeetV3)
        XCTAssertTrue(adapter.isDownloaded, "Parakeet v3 must be downloaded locally")

        let supportedClips = clips.filter { adapter.supportedLanguageCodes.contains($0.meta.language) }
        let clock = ContinuousClock()
        let loadStart = clock.now
        try await adapter.load()
        let loadMs = Self.milliseconds(loadStart.duration(to: clock.now))
        defer { adapter.unload() }

        if let warmClip = supportedClips.first(where: { $0.meta.bucket == "short" }) ?? supportedClips.first {
            _ = try await adapter.transcribeDetailed(audioSamples: warmClip.samples, language: nil)
        }

        let trials = 2
        var metricsAcc = BucketedLatencies()
        var cpuMsSamples: [Double] = []
        var footprintSamples: [Double] = []
        var transcripts: [String: String] = [:]

        for trial in 0..<trials {
            let cpuBefore = Self.processCPUTimeMs()
            for clip in supportedClips {
                let start = clock.now
                let detailed = try await adapter.transcribeDetailed(audioSamples: clip.samples, language: nil)
                let elapsed = Self.milliseconds(start.duration(to: clock.now))
                metricsAcc.record(ms: elapsed, meta: clip.meta)
                if trial == 0 {
                    transcripts[clip.meta.id] = detailed.text
                }
            }
            cpuMsSamples.append(max(0, Self.processCPUTimeMs() - cpuBefore))
            if let fp = Self.currentPhysFootprintMB() {
                footprintSamples.append(fp)
            }
        }

        let parityLines = supportedClips.map { "\($0.meta.id):\(transcripts[$0.meta.id] ?? "")" }
        var metrics: [String: BenchMetricRecord] = [
            "model_load_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: [loadMs]),
            "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuMsSamples),
            "phys_footprint_mb": .make(unit: "MB", direction: .lowerIsBetter, samples: footprintSamples),
        ]
        metricsAcc.insert(prefix: "", into: &metrics)

        let scenario = BenchScenarioResult(
            metrics: metrics,
            counters: ["clips": supportedClips.count, "trials": trials],
            parity: BenchParityRecord(
                sha256: Self.sha256Hex(parityLines.joined(separator: "\n")),
                sampleOutputs: Array(parityLines.prefix(6))
            )
        )
        return (scenario, transcripts)
    }

    // MARK: - 6. Post-Processing Per-Stage Breakdown

    private func runPostProcessPerStage(
        clips: [LoadedClip]
    ) async -> (BenchScenarioResult, [String: String], [String: Double]) {
        CleanupV3Engine.shared.prepare()
        for _ in 0..<50 {
            if CleanupV3Engine.shared.isLoaded { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let cleanupLoaded = CleanupV3Engine.shared.isLoaded

        let textItems = Self.buildPostProcessCorpus(from: clips)
        let corrections = Self.buildBenchmarkCorrections()
        let config = PostProcessingConfiguration(
            removeFillersEnabled: true,
            removeFalseStartsEnabled: true,
            localDisfluencyClassifierEnabled: true,
            itnEnabled: true,
            autoPunctuationEnabled: true,
            bulletPointsEnabled: true,
            learnedWordCasings: ["github": "GitHub", "posthog": "PostHog"]
        )
        let itn = ITNProcessor()
        let fillers = FillerRemover()

        // Warm caches once before timed trials
        for item in textItems {
            _ = PostProcessingPipeline.run(
                item.text,
                configuration: config,
                corrections: corrections,
                contextPacket: item.packet,
                language: item.language,
                modelID: "cohere-transcribe-2-nano-q8",
                primedLanguages: ["en"]
            )
        }

        let clock = ContinuousClock()
        let trials = 5
        var totalAllMs: [Double] = []
        var totalEnMs: [Double] = []
        var totalNonEnMs: [Double] = []
        var coldSpellCheckMs: [Double] = []
        var cpuMsSamples: [Double] = []
        var stageSamples: [String: [Double]] = [:]
        var outputs: [String: String] = [:]

        for trial in 0..<trials {
            let cpuBefore = Self.processCPUTimeMs()
            for item in textItems {
                let start = clock.now
                let res = PostProcessingPipeline.run(
                    item.text,
                    configuration: config,
                    corrections: corrections,
                    contextPacket: item.packet,
                    language: item.language,
                    modelID: "cohere-transcribe-2-nano-q8",
                    primedLanguages: ["en"]
                )
                let elapsed = Self.milliseconds(start.duration(to: clock.now))
                totalAllMs.append(elapsed)
                if item.language == "en" {
                    totalEnMs.append(elapsed)
                } else {
                    totalNonEnMs.append(elapsed)
                }
                if trial == 0 {
                    outputs[item.id] = res.text
                }
            }

            measureIsolatedStages(
                items: textItems,
                config: config,
                corrections: corrections,
                itn: itn,
                fillers: fillers,
                clock: clock,
                into: &stageSamples
            )

            SpellCheckSerialization.resetRememberedAnswers()
            let coldStart = clock.now
            for item in textItems {
                _ = PostProcessingPipeline.run(
                    item.text,
                    configuration: config,
                    corrections: corrections,
                    contextPacket: item.packet,
                    language: item.language,
                    modelID: "cohere-transcribe-2-nano-q8",
                    primedLanguages: ["en"]
                )
            }
            coldSpellCheckMs.append(Self.milliseconds(coldStart.duration(to: clock.now)))
            cpuMsSamples.append(max(0, Self.processCPUTimeMs() - cpuBefore))
        }

        var metrics: [String: BenchMetricRecord] = [
            "total_all_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: totalAllMs),
            "total_en_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: totalEnMs),
            "total_non_en_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: totalNonEnMs),
            "cold_spellcheck_pass_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: coldSpellCheckMs),
            "cpu_time_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: cpuMsSamples),
        ]
        var stageMeans: [String: Double] = [:]
        for (stage, samples) in stageSamples.sorted(by: { $0.key < $1.key }) {
            let rec = BenchMetricRecord.make(unit: "ms", direction: .lowerIsBetter, samples: samples)
            metrics["stage_\(stage)_ms"] = rec
            stageMeans[stage] = rec.summary.mean
        }

        let parityLines = textItems.map { "\($0.id):\(outputs[$0.id] ?? "")" }
        let scenario = BenchScenarioResult(
            metrics: metrics,
            counters: [
                "items": textItems.count,
                "trials": trials,
                "cleanup_v3_loaded": cleanupLoaded ? 1 : 0,
            ],
            parity: BenchParityRecord(
                sha256: Self.sha256Hex(parityLines.joined(separator: "\n")),
                sampleOutputs: Array(parityLines.prefix(8))
            )
        )
        return (scenario, outputs, stageMeans)
    }

    private func measureIsolatedStages(
        items: [PostProcessItem],
        config: PostProcessingConfiguration,
        corrections: [DictionaryCorrectionSnapshot],
        itn: ITNProcessor,
        fillers: FillerRemover,
        clock: ContinuousClock,
        into stageSamples: inout [String: [Double]]
    ) {
        let specialPattern = try! NSRegularExpression(pattern: #"<\|[^|]+\|>"#)
        for item in items {
            let knownTerms = corrections.map(\.written) + (item.packet?.entities.map(\.value) ?? [])
            let policy = WordBoundaryGuard.Policy.stage(language: item.language, knownTerms: knownTerms)
            var current = item.text

            func measure(_ name: String, allowsJoin: Bool = false, _ block: (String) -> String) {
                let s = clock.now
                let out = block(current)
                let guarded = WordBoundaryGuard.restore(
                    before: current,
                    after: out,
                    policy: allowsJoin ? policy.allowingWordJoins() : policy
                )
                let dt = Self.milliseconds(s.duration(to: clock.now))
                stageSamples[name, default: []].append(dt)
                current = guarded.text
            }

            measure("special_tokens") {
                specialPattern.stringByReplacingMatches(in: $0, range: NSRange($0.startIndex..., in: $0), withTemplate: "")
            }
            measure("collapsed_run_repair") {
                CollapsedRunRepair.repair($0, language: item.language, knownTerms: knownTerms)
            }
            measure("fragmented_word_repair") {
                FragmentedWordRepair.repair($0, language: item.language, removeFalseStarts: config.removeFalseStartsEnabled)
            }
            measure("seam_case_repair") { SeamCaseRepair.repair($0, language: item.language) }
            measure("disfluency_classifier") { input in
                LocalDisfluencyClassifier.shared.clean(
                    input,
                    modelID: "cohere-transcribe-2-nano-q8",
                    language: item.language,
                    primedLanguages: ["en"],
                    removeFillers: config.removeFillersEnabled,
                    removeFalseStarts: config.removeFalseStartsEnabled,
                    protectedTerms: knownTerms
                ) ?? input
            }
            measure("filler_removal") {
                fillers.process($0, removeFillersEnabled: config.removeFillersEnabled, removeFalseStartsEnabled: config.removeFalseStartsEnabled)
            }
            measure("itn") {
                itn.process($0, autoPunctuationEnabled: config.autoPunctuationEnabled)
            }
            measure("spoken_commands") { SpokenCommandProcessor.process($0) }
            measure("dictionary_correction", allowsJoin: true) { DictionaryCorrectionApplier.apply(corrections, to: $0) }
            measure("learned_casing") { LearnedCasingApplier.apply(config.learnedWordCasings, to: $0) }
            measure("contextual_entity_repair", allowsJoin: true) {
                ContextualEntityRepair.repair($0, using: item.packet, dictionaryWrittenForms: corrections.map(\.written)).text
            }
            measure("final_formatting") {
                TextFormatter.finalize($0, bulletPointsEnabled: config.bulletPointsEnabled, ensureTrailingPunctuation: true, capitalizeLeadingLetters: true, language: item.language)
            }
            measure("question_inference") { QuestionInference.apply(to: $0) }
        }
    }

    // MARK: - 7. Pre-Paste Persistence & Setup

    private func runPrePastePersistence(root: URL) async throws -> BenchScenarioResult {
        let storeRoot = root.appendingPathComponent("persistence", isDirectory: true)
        try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)

        let dataStore = DataStore(storeURLOverride: storeRoot.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let recoveryStore = RecoveryStore(rootURL: storeRoot)
        let feedManager = FeedManager()

        let clock = ContinuousClock()
        let warmups = 2
        let trials = 12
        var recoveryPrepareMs: [Double] = []
        var dataStoreSaveMs: [Double] = []
        var feedRecordMs: [Double] = []
        var totalMs: [Double] = []
        var savedCount = 0

        for idx in 0..<(warmups + trials) {
            let capID = UUID()
            let entryID = UUID()
            let audioPath = storeRoot.appendingPathComponent("cap-\(idx).caf").path
            let recovery = ActiveCaptureRecovery(
                id: capID,
                kind: .dictation,
                startedAt: Date(),
                audioPath: audioPath,
                targetAppName: "Notes",
                targetBundleId: "com.apple.Notes",
                windowTitle: "Draft",
                browserURL: nil
            )
            _ = await recoveryStore.saveActiveCapture(recovery)

            let entry = DictationEntry.make(
                id: entryID,
                text: "Benchmark dictation entry \(idx) verifying SwiftData persistence latency.",
                context: .empty,
                wordCount: 9,
                duration: 3.2,
                mode: .dictation,
                date: Date(),
                rawTranscript: "benchmark dictation entry \(idx) verifying swift data persistence latency",
                deliveredText: nil,
                autoPasted: true,
                copiedToClipboard: false,
                autoSent: false
            )

            let totalStart = clock.now
            let rStart = clock.now
            let prepared = await recoveryStore.prepareActiveCaptureForPersistence(
                id: capID,
                entryID: entryID,
                entryDate: entry.date,
                shouldPersistAudio: false
            )
            let rMs = Self.milliseconds(rStart.duration(to: clock.now))

            let dStart = clock.now
            let saved = await dataStore.save(entry)
            let dMs = Self.milliseconds(dStart.duration(to: clock.now))

            let fStart = clock.now
            feedManager.record(entry)
            let fMs = Self.milliseconds(fStart.duration(to: clock.now))
            let tot = Self.milliseconds(totalStart.duration(to: clock.now))

            _ = await recoveryStore.clearActiveCapture(id: capID)

            if idx >= warmups {
                recoveryPrepareMs.append(rMs)
                dataStoreSaveMs.append(dMs)
                feedRecordMs.append(fMs)
                totalMs.append(tot)
                if prepared && saved { savedCount += 1 }
            }
        }

        return BenchScenarioResult(
            metrics: [
                "recovery_prepare_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: recoveryPrepareMs),
                "datastore_save_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: dataStoreSaveMs),
                "feed_record_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: feedRecordMs),
                "total_pre_paste_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: totalMs),
            ],
            counters: ["saved": savedCount, "trials": trials],
            parity: BenchParityRecord(
                sha256: Self.sha256Hex("saved=\(savedCount)/\(trials):feed=\(feedManager.items.count)"),
                sampleOutputs: ["saved=\(savedCount)/\(trials)"]
            )
        )
    }

    // MARK: - Helpers & Fixtures

    private struct CorpusMeta: Codable {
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

    private struct CorpusManifest: Codable {
        let version: Int
        let clips: [CorpusMeta]
    }

    private struct LoadedClip {
        let meta: CorpusMeta
        let samples: [Float]
    }

    private struct PostProcessItem {
        let id: String
        let language: String
        let text: String
        let packet: ContextPacket?
    }

    private struct BucketedLatencies {
        var all: [Double] = []
        var short: [Double] = []
        var medium: [Double] = []
        var long: [Double] = []
        var monologue: [Double] = []
        var multilingual: [Double] = []
        var quiet: [Double] = []

        mutating func record(ms: Double, meta: CorpusMeta) {
            all.append(ms)
            switch meta.bucket {
            case "short": short.append(ms)
            case "medium": medium.append(ms)
            case "long": long.append(ms)
            case "monologue": monologue.append(ms)
            default: break
            }
            if meta.language != "en" {
                multilingual.append(ms)
            }
            if meta.energy == "quiet" {
                quiet.append(ms)
            }
        }

        func insert(prefix: String, into dict: inout [String: BenchMetricRecord]) {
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

    private static func loadCorpusManifest(from corpusDir: URL) throws -> CorpusManifest {
        let data = try Data(contentsOf: corpusDir.appendingPathComponent("manifest.json"))
        return try JSONDecoder().decode(CorpusManifest.self, from: data)
    }

    private static func loadCorpusAudio(manifest: CorpusManifest, corpusDir: URL) throws -> [LoadedClip] {
        try manifest.clips.map { meta in
            let url = corpusDir.appendingPathComponent(meta.file)
            let samples = try DictationAudioAnalyzer.loadMono16kSamples(from: url)
            return LoadedClip(meta: meta, samples: samples)
        }
    }

    private static func buildBenchmarkCorrections() -> [DictionaryCorrectionSnapshot] {
        let specs: [(String, String, String)] = [
            ("resonant", "Resonant", #"\bresonant\b"#),
            ("cohere", "Cohere", #"\bcohere\b"#),
            ("super center", "Supercenter", #"\bsuper\s+center\b"#),
            ("kubeflow", "KubeFlow", #"\bkubeflow\b"#),
        ]
        return specs.compactMap { spoken, written, pattern in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return nil
            }
            return DictionaryCorrectionSnapshot(spoken: spoken, written: written, regex: regex)
        }
    }

    private static func buildPostProcessCorpus(from clips: [LoadedClip]) -> [PostProcessItem] {
        let surfacePacket = ContextPacketBuilder.build(
            transcript: "send this to Sarah Chen about ContextPacket.swift",
            hot: ContextExtractor.HotContext(
                appName: "Slack",
                bundleId: "com.tinyspeck.slackmacgap",
                windowTitle: "engineering - Slack",
                browserURL: "",
                selectedText: "",
                selectedRange: nil,
                focusedFieldContent: ""
            ),
            personalizationSnapshot: PersonalizationMemorySnapshot(
                entities: [
                    ContextEntity(
                        type: .personName,
                        value: "Sarah Chen",
                        normalizedValue: "sarah chen",
                        spokenForms: ["sarah shin"],
                        source: .correctionMemory,
                        confidence: 0.9,
                        recencyScore: 0.1,
                        proximityScore: 0.6,
                        trustTier: .biasTerm,
                        isSensitive: false,
                        evidence: "bench",
                        surfaceScope: "chat",
                        appScope: "com.tinyspeck.slackmacgap",
                        siteScope: nil,
                        projectScope: nil
                    )
                ],
                biasTerms: ["Sarah Chen", "ContextPacket.swift"],
                styleHint: nil
            )
        )

        var items: [PostProcessItem] = clips.compactMap { clip in
            guard !clip.meta.reference.isEmpty else { return nil }
            return PostProcessItem(
                id: clip.meta.id,
                language: clip.meta.language,
                text: clip.meta.reference,
                packet: clip.meta.language == "en" ? surfacePacket : nil
            )
        }

        let extra: [(String, String, String)] = [
            ("edge_collapsed", "en", "Iwanttousemyprotonmailemailmail@sourcetms. com and check kubeflow"),
            ("edge_fragmented", "en", "we need a t rans format i on on super center by three thirty pm"),
            ("edge_itn_complex", "en", "um please send two hundred forty five dollars to sarah shin at asa at growthfarm dot com by three fifteen pm"),
            ("edge_commands", "en", "first item twenty five dollars new line second item fourteen percent new paragraph did we ship it"),
            ("edge_de_itn", "de", "Wir treffen uns um vierzehn Uhr dreißig und prüfen fünfzig Einträge bis Freitag"),
            ("edge_ja_clean", "ja", "明日の午後三時に新しいバージョンのテストを始めます。"),
        ]
        for (id, lang, text) in extra {
            items.append(PostProcessItem(id: id, language: lang, text: text, packet: lang == "en" ? surfacePacket : nil))
        }
        return items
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
}

// MARK: - Report Models (compare_perf.py compatible)

private struct BenchReport: Codable {
    let schemaVersion: Int
    let gitRev: String
    let buildConfig: String
    let hostArch: String
    let osVersion: String
    let seed: Int
    let recordedAt: String
    let runID: String
    let scenarios: [String: BenchScenarioResult]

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

private struct BenchScenarioResult: Codable {
    let metrics: [String: BenchMetricRecord]
    let counters: [String: Int]
    let parity: BenchParityRecord
}

private struct BenchMetricRecord: Codable {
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

    static func make(unit: String, direction: Direction, samples: [Double]) -> BenchMetricRecord {
        let sorted = samples.sorted()
        let count = sorted.count
        let mean = count > 0 ? sorted.reduce(0, +) / Double(count) : 0
        func pct(_ p: Double) -> Double {
            guard count > 0 else { return 0 }
            let idx = min(count - 1, Int(Double(count - 1) * p))
            return sorted[idx]
        }
        return BenchMetricRecord(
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

private struct BenchParityRecord: Codable {
    let sha256: String
    let sampleOutputs: [String]

    enum CodingKeys: String, CodingKey {
        case sha256
        case sampleOutputs = "sample_outputs"
    }
}

private struct CTranscribeClipTiming: Codable {
    let clipID: String
    let timestampsKind: String
    let status: Int
    let melMs: Double
    let encodeMs: Double
    let decodeMs: Double
    let wordCount: Int
}

private struct CTranscribeProbeSummary: Codable {
    let backend: String
    let supportsSpecDecode: Bool
    let maxAudioMs: Int
    let effectiveMaxAudioMs: Int
    let supportsTempFallback: Bool
    let supportsPrefix: Bool
    let timings: [CTranscribeClipTiming]
}

private struct CohereStreamingQualitySummary: Codable {
    let meanErrorRatePct: Double
    let maxErrorRatePct: Double
    let perLanguageMeanErrorRatePct: [String: Double]
    let identicalClips: Int
    let acceptedClips: Int
    let fallbackClips: Int
    let fallbackTrialsCount: Int
    let fallbackClipIDs: [String]
    let totalClips: Int
}

private struct CohereStreamingDetails {
    let transcripts: [String: String]
    let diffs: [String: String]
    let quality: CohereStreamingQualitySummary
}

private struct BenchDetailsReport: Codable {
    let corpusCount: Int
    var cohereProbe: CTranscribeProbeSummary?
    var cohereWordTranscripts: [String: String]
    var cohereNoneTranscripts: [String: String]
    var cohereWordVsNoneDiffs: [String: String]
    var cohereStreamingTranscripts: [String: String]
    var cohereStreamingVsBatchDiffs: [String: String]
    var cohereStreamingQuality: CohereStreamingQualitySummary?
    var parakeetTranscripts: [String: String]
    var postProcessOutputs: [String: String]
    var postProcessStageMeansMs: [String: Double]
}

private final class FixedStreamBenchTranscriber: StreamingDictationTranscriber, Sendable {
    private let base: CohereTranscribe2Adapter
    private let decoder: CohereTranscribe2StreamingDecoder

    init(base: CohereTranscribe2Adapter, decoder: CohereTranscribe2StreamingDecoder) {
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

private extension DictationPipelineBenchmarks {
    static func normalizedErrorRatePercent(reference: String, hypothesis: String, language: String) -> Double {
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

    static func normalizedWords(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0.isPunctuation })
            .map(String.init)
    }

    static func levenshteinDistance<T: Equatable>(_ lhs: [T], _ rhs: [T]) -> Int {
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
