import AVFoundation
import CryptoKit
import Darwin
import Foundation
import os
import XCTest
@testable import Resonant

/// Deterministic opt-in benchmark harness for Phase 0 baseline and before/after comparisons.
///
/// Never runs during normal `swift test` unless `RESONANT_PERF_BASELINE_OUT` is set.
/// Generates synthetic fixtures under a temporary directory and writes one raw JSON report.
final class PerformanceBaselineTests: XCTestCase {

    // MARK: - Entry Point

    func testRunAllBaselineBenchmarks() async throws {
        guard let reportPath = ProcessInfo.processInfo.environment["RESONANT_PERF_BASELINE_OUT"],
              !reportPath.isEmpty else {
            throw XCTSkip("Set RESONANT_PERF_BASELINE_OUT=/path/to/report.json to run baseline benchmarks.")
        }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-perf-baseline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        var scenarios: [String: ScenarioResult] = [:]
        scenarios["capture_sink_contention"] = try runCaptureSinkContention(root: tempRoot)
        scenarios["warm_generation_gate_main_actor"] = try await runWarmGenerationGateMainActor()
        scenarios["preroll_streaming_reuse"] = try await runPrerollStreamingReuse(root: tempRoot)
        scenarios["activity_stream_append_scaling"] = try await runActivityStreamAppendScaling(root: tempRoot)
        scenarios["meeting_finish_and_decode_backpressure"] = try await runMeetingFinishAndDecodeBackpressure(root: tempRoot)
        scenarios["notch_level_tick_invalidations"] = await runNotchLevelTickInvalidations()
        scenarios["meeting_timeline_500_build"] = await runMeetingTimeline500Build()
        scenarios["text_and_guard_hot_path"] = await runTextAndGuardHotPath()
        scenarios["qwen_embedding_footprint"] = try runQwenEmbeddingFootprint(root: tempRoot)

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

        let report = BaselineReport(
            schemaVersion: 1,
            gitRev: ProcessInfo.processInfo.environment["RESONANT_PERF_GIT_REV"] ?? "unknown",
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
        let data = try encoder.encode(report)
        let outURL = URL(fileURLWithPath: reportPath)
        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: outURL, options: .atomic)
    }

    // MARK: - 1. DictationCaptureSink Contention

    private func runCaptureSinkContention(root: URL) throws -> ScenarioResult {
        let workDir = root.appendingPathComponent("capture_sink", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let sampleQueue = DispatchQueue(label: "perf.capture.sample", qos: .userInteractive)
        let firstChunk = Self.deterministicInt16Ramp(count: 1_600, offset: 0)
        let tailChunk = Self.deterministicInt16Ramp(count: 480, offset: 1_600)
        let expectedSamples = firstChunk + tailChunk
        let clock = ContinuousClock()

        func runCell(delaySeconds: TimeInterval, warmups: Int, trials: Int) throws -> (armMs: [Double], matches: Int) {
            var armSamplesMs: [Double] = []
            armSamplesMs.reserveCapacity(trials)
            var matched = 0

            for trial in 0..<(warmups + trials) {
                let cafURL = workDir.appendingPathComponent("trial-\(Int(delaySeconds * 1000))-\(trial).caf")
                defer { try? FileManager.default.removeItem(at: cafURL) }

                let sink = DictationCaptureSink()
                let writeEntered = DispatchSemaphore(value: 0)
                let releaseWrite = DispatchSemaphore(value: 0)
                let firstWriteTriggered = OSAllocatedUnfairLock(initialState: false)
                sink.onBeforeDiskWriteForTesting = {
                    let isFirst = firstWriteTriggered.withLock { flag -> Bool in
                        if flag { return false }
                        flag = true
                        return true
                    }
                    guard isFirst else { return }
                    writeEntered.signal()
                    if delaySeconds > 0 {
                        _ = releaseWrite.wait(timeout: .now() + delaySeconds)
                    }
                }

                let token = try sink.beginRecording(to: cafURL)
                let appendDone = DispatchSemaphore(value: 0)
                sampleQueue.async {
                    sink.append(firstChunk, arrivalUptime: 100.0)
                    sink.append(tailChunk, arrivalUptime: 100.1)
                    appendDone.signal()
                }

                guard writeEntered.wait(timeout: .now() + 5) == .success else {
                    releaseWrite.signal()
                    throw NSError(domain: "PerformanceBaselineTests", code: 101, userInfo: [
                        NSLocalizedDescriptionKey: "Scenario 1 worker did not enter disk write within 5s"
                    ])
                }
                let start = clock.now
                sink.arm(expiresAfter: 10)
                let elapsedMs = Self.milliseconds(start.duration(to: clock.now))
                releaseWrite.signal()
                guard appendDone.wait(timeout: .now() + 5) == .success else {
                    throw NSError(domain: "PerformanceBaselineTests", code: 102, userInfo: [
                        NSLocalizedDescriptionKey: "Scenario 1 worker did not finish append within 5s"
                    ])
                }

                let summary = sink.finish(token)
                let readBack = try Self.readInt16CAF(cafURL)
                let ok = summary?.frameCount == expectedSamples.count && readBack == expectedSamples
                if trial >= warmups {
                    armSamplesMs.append(elapsedMs)
                    if ok { matched += 1 }
                }
            }
            return (armSamplesMs, matched)
        }

        let control = try runCell(delaySeconds: 0, warmups: 3, trials: 20)
        let stalled = try runCell(delaySeconds: 0.025, warmups: 3, trials: 20)
        let totalMatched = control.matches + stalled.matches

        return ScenarioResult(
            metrics: [
                "arm_0ms_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: control.armMs),
                "arm_25ms_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: stalled.armMs),
            ],
            counters: [
                "decoded_pcm_match": totalMatched,
                "total_trials": 40,
            ],
            parity: ParityRecord(
                sha256: Self.sha256Hex("matched=\(totalMatched)/40"),
                sampleOutputs: ["matched=\(totalMatched)/40"]
            )
        )
    }

    // MARK: - 2. AudioWarmRequestGenerationGate Main-Actor Block

    private func runWarmGenerationGateMainActor() async throws -> ScenarioResult {
        let clock = ContinuousClock()
        let bgQueue = DispatchQueue(label: "perf.warm.gate", qos: .userInitiated)
        let warmups = 1
        let trials = 5
        var publishMs: [Double] = []
        var maxHeartbeatLagMs: [Double] = []
        var staleAdmitted = 0
        var latestCurrent = 0

        for idx in 0..<(warmups + trials) {
            let gate = AudioWarmRequestGenerationGate()
            let baseGen = UInt64(idx * 10 + 1)
            gate.publish(baseGen)

            let entered = DispatchSemaphore(value: 0)
            let releaseConstructor = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            bgQueue.async {
                _ = gate.performIfCurrent(baseGen) {
                    entered.signal()
                    _ = releaseConstructor.wait(timeout: .now() + 0.080)
                }
                finished.signal()
            }
            guard await Self.waitAsync(entered, timeoutSeconds: 5) else {
                releaseConstructor.signal()
                throw NSError(domain: "PerformanceBaselineTests", code: 201, userInfo: [
                    NSLocalizedDescriptionKey: "Scenario 2 worker did not enter constructor within 5s"
                ])
            }

            let probe = MainActorHeartbeatProbe()
            await probe.start(intervalMs: 5)
            let elapsedMs = await MainActor.run {
                let start = clock.now
                gate.publishVeto(baseGen + 1)
                return Self.milliseconds(start.duration(to: clock.now))
            }
            let maxLag = await probe.stop()
            releaseConstructor.signal()
            await gate.waitForInFlightInputConstruction()
            guard await Self.waitAsync(finished, timeoutSeconds: 5) else {
                throw NSError(domain: "PerformanceBaselineTests", code: 202, userInfo: [
                    NSLocalizedDescriptionKey: "Scenario 2 constructor worker did not exit within 5s"
                ])
            }

            let admitted = gate.performIfCurrent(baseGen) {}
            if admitted { staleAdmitted += 1 }
            if gate.isCurrent(baseGen + 1) { latestCurrent += 1 }

            if idx >= warmups {
                publishMs.append(elapsedMs)
                maxHeartbeatLagMs.append(maxLag)
            }
        }

        return ScenarioResult(
            metrics: [
                "publish_main_block_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: publishMs),
                "max_heartbeat_lag_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: maxHeartbeatLagMs),
            ],
            counters: [
                "stale_admitted": staleAdmitted,
                "latest_current_ok": latestCurrent,
            ],
            parity: ParityRecord(
                sha256: Self.sha256Hex("stale=\(staleAdmitted),current=\(latestCurrent)"),
                sampleOutputs: ["stale=\(staleAdmitted),current=\(latestCurrent)"]
            )
        )
    }

    // MARK: - 3. Pre-Roll & Nemotron Streaming Reuse

    private func runPrerollStreamingReuse(root: URL) async throws -> ScenarioResult {
        let dir = root.appendingPathComponent("preroll_streaming", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let fullSignal = Self.deterministicInt16Noise(count: 4_000 + 35 * 800, seed: 1_337)
        let preRoll = Array(fullSignal[0..<4_000])
        let activeChunks: [[Int16]] = (0..<35).map { i in
            let start = 4_000 + i * 800
            return Array(fullSignal[start..<(start + 800)])
        }
        let clock = ContinuousClock()

        func runBatch(withPreRoll: Bool, trials: Int) async throws -> (reused: Int, mismatch: Int, finishMs: [Double], parityLines: [String]) {
            var reused = 0
            var mismatch = 0
            var finishMs: [Double] = []
            var parityLines: [String] = []

            for trial in 0..<trials {
                let cafURL = dir.appendingPathComponent("stream-\(withPreRoll ? "pre" : "no")-\(trial).caf")
                defer { try? FileManager.default.removeItem(at: cafURL) }

                let sink = DictationCaptureSink()
                let buffer = DictationStreamingAudioBuffer()
                let decoder = BaselineStreamDecoder()
                let transcriber = BaselineStreamingTranscriber(decoder: decoder)
                let controller = await MainActor.run { DictationStreamingController() }

                sink.arm(expiresAfter: 10)
                if withPreRoll {
                    // Key-down pre-roll arrives into `sink` before @MainActor enables `streamingAudio`.
                    sink.append(preRoll, arrivalUptime: 100.0)
                }

                let token = try sink.beginRecording(to: cafURL)
                await MainActor.run {
                    sink.enableStreaming(buffer)
                    controller.begin(buffer: buffer, transcriber: transcriber, language: "en")
                }

                for (idx, chunk) in activeChunks.enumerated() {
                    let uptime = 100.3 + Double(idx) * 0.05
                    sink.append(chunk, arrivalUptime: uptime)
                    if idx % 4 == 3 {
                        try? await Task.sleep(for: .milliseconds(3))
                    }
                }
                let reached = await decoder.waitUntilAppendedAtLeast(16_000, timeout: .seconds(5))
                if !reached {
                    throw NSError(domain: "PerformanceBaselineTests", code: 301, userInfo: [
                        NSLocalizedDescriptionKey: "Scenario 3 streaming decoder did not reach 16,000 samples within 5s"
                    ])
                }

                let summary = sink.finish(token)
                buffer.seal()
                sink.disarm()
                let start = clock.now
                let result = await controller.finish(canonicalSamples: nil, audioURL: cafURL)
                let elapsed = Self.milliseconds(start.duration(to: clock.now))
                let outcome = await MainActor.run { controller.lastOutcome }
                finishMs.append(elapsed)
                if outcome == "reused_stream" { reused += 1 }
                if outcome == "fallback_audio_mismatch" { mismatch += 1 }
                if !withPreRoll {
                    let decodedCount = await decoder.samples.count
                    parityLines.append("\(outcome):\(result?.text ?? "nil"):\(decodedCount):\(summary?.frameCount ?? 0)")
                }
            }
            return (reused, mismatch, finishMs, parityLines)
        }

        let noPre = try await runBatch(withPreRoll: false, trials: 5)
        let withPre = try await runBatch(withPreRoll: true, trials: 5)
        let rateSamples = (0..<withPre.reused).map { _ in 1.0 } + (0..<(5 - withPre.reused)).map { _ in 0.0 }

        return ScenarioResult(
            metrics: [
                "finish_0ms_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: noPre.finishMs),
                "finish_250ms_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: withPre.finishMs),
                "reuse_rate_250ms": .make(unit: "ratio", direction: .higherIsBetter, samples: rateSamples),
            ],
            counters: [
                "reuse_count_0ms": noPre.reused,
                "fallback_mismatch_count_0ms": noPre.mismatch,
                "reuse_count_250ms": withPre.reused,
                "fallback_mismatch_count_250ms": withPre.mismatch,
            ],
            parity: ParityRecord(
                sha256: Self.sha256Hex(noPre.parityLines.joined(separator: "\n")),
                sampleOutputs: Array(noPre.parityLines.prefix(3))
            )
        )
    }

    // MARK: - 4. ActivityStreamWriter Scaling

    private func runActivityStreamAppendScaling(root: URL) async throws -> ScenarioResult {
        defer { ActivityStreamWriter.onAppendMetricsForTesting = nil }

        let baseTimestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let clock = ContinuousClock()
        let collected = OSAllocatedUnfairLock(initialState: [ActivityStreamWriter.AppendMetrics]())
        ActivityStreamWriter.onAppendMetricsForTesting = { metric in
            collected.withLock { $0.append(metric) }
        }

        func makeSnapshot(index: Int) -> AmbientContextSnapshot {
            let uuid = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!
            return AmbientContextSnapshot(
                id: uuid,
                timestamp: baseTimestamp,
                appName: "Brave Browser",
                bundleId: "com.brave.Browser",
                windowTitle: String(format: "Bench Window %04d", index),
                browserURL: String(format: "https://example.com/doc/%04d", index),
                focusedFieldContent: "Synthetic ambient text payload for baseline benchmark scaling.",
                visibleTextSnippetsJSON: #"["Snippet Alpha","Snippet Beta"]"#,
                dwellDurationSeconds: 12,
                clipboardText: "Synthetic clipboard entry",
                browserTabsJSON: #"["Tab One","Tab Two"]"#
            )
        }

        func runScale(count: Int, runs: Int, tag: String) async throws -> (
            perAppendMs: [Double],
            totalsMs: [Double],
            lastRunBytesRead: Int,
            lastRunBytesWritten: Int,
            lastRunParsedLines: Int,
            firstRunFileData: Data
        ) {
            let expectedIDs = (0..<count).map { index in
                UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!.uuidString
            }
            let decoder = JSONDecoder()
            var allTotals: [Double] = []
            var lastPerAppend: [Double] = []
            var lastRead = 0
            var lastWritten = 0
            var lastParsed = 0
            var firstFileData = Data()

            for run in 0..<runs {
                let dir = root.appendingPathComponent("activity_\(tag)_\(run)", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: dir) }

                let writer = await MainActor.run {
                    ActivityStreamWriter(
                        fileManager: .default,
                        supportRoot: dir,
                        ambientWriteLedger: AmbientStreamWriteLedger()
                    )
                }
                collected.withLock { $0.removeAll(keepingCapacity: true) }

                var perAppend: [Double] = []
                perAppend.reserveCapacity(count)
                let totalStart = clock.now
                for i in 0..<count {
                    let event = ActivityStreamWriter.makeAmbientEvent(from: makeSnapshot(index: i))
                    let t0 = clock.now
                    await MainActor.run {
                        _ = Task { @MainActor in _ = () }
                    }
                    await writer.writeAmbientEvent(event, timestamp: baseTimestamp)
                    perAppend.append(Self.milliseconds(t0.duration(to: clock.now)))
                }
                await writer.quiesceForWorkspaceClear()
                allTotals.append(Self.milliseconds(totalStart.duration(to: clock.now)))

                let metrics = collected.withLock { $0 }
                lastRead = metrics.reduce(0) { $0 + $1.bytesRead }
                lastWritten = metrics.reduce(0) { $0 + $1.bytesWritten }
                lastParsed = metrics.reduce(0) { $0 + $1.parsedLines }
                lastPerAppend = perAppend

                let ambientDir = dir.appendingPathComponent("stream/ambient", isDirectory: true)
                let files = try FileManager.default.contentsOfDirectory(
                    at: ambientDir,
                    includingPropertiesForKeys: nil
                )
                let jsonlFiles = files.filter { $0.pathExtension == "jsonl" }
                XCTAssertEqual(jsonlFiles.count, 1, "Expected single ambient JSONL file for \(tag) run \(run)")
                let jsonl = try XCTUnwrap(jsonlFiles.first, "Missing ambient JSONL file for \(tag) run \(run)")
                let fileData = try Data(contentsOf: jsonl)
                let lineSlices = fileData.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
                let persistedIDs = try lineSlices.map { lineBytes in
                    try decoder.decode(AmbientStreamEvent.self, from: Data(lineBytes)).id
                }
                XCTAssertEqual(
                    persistedIDs,
                    expectedIDs,
                    "Persisted ambient event IDs must match expected order for \(tag) run \(run)"
                )
                if run == 0 {
                    firstFileData = fileData
                }
            }
            return (lastPerAppend, allTotals, lastRead, lastWritten, lastParsed, firstFileData)
        }

        let n100 = try await runScale(count: 100, runs: 3, tag: "n100")
        let n500 = try await runScale(count: 500, runs: 2, tag: "n500")
        let n1000 = try await runScale(count: 1_000, runs: 1, tag: "n1000")

        let n100Lines = String(decoding: n100.firstRunFileData, as: UTF8.self)
            .split(separator: "\n")
            .prefix(2)
            .map(String.init)
        let combinedParity = [
            "n100=\(Self.sha256Hex(n100.firstRunFileData))",
            "n500=\(Self.sha256Hex(n500.firstRunFileData))",
            "n1000=\(Self.sha256Hex(n1000.firstRunFileData))",
        ].joined(separator: "\n")

        return ScenarioResult(
            metrics: [
                "append_n100_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: n100.perAppendMs),
                "append_n1000_last100_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: Array(n1000.perAppendMs.suffix(100))),
                "total_n100_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: n100.totalsMs),
                "total_n500_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: n500.totalsMs),
                "total_n1000_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: n1000.totalsMs),
            ],
            counters: [
                "logical_bytes_read_n100": n100.lastRunBytesRead,
                "logical_bytes_read_n500": n500.lastRunBytesRead,
                "logical_bytes_read_n1000": n1000.lastRunBytesRead,
                "parsed_lines_n1000": n1000.lastRunParsedLines,
                "bytes_written_n1000": n1000.lastRunBytesWritten,
            ],
            parity: ParityRecord(
                sha256: Self.sha256Hex(combinedParity),
                sampleOutputs: n100Lines
            )
        )
    }

    // MARK: - 5. Meeting Audio Finish & Decode Backpressure

    private func runMeetingFinishAndDecodeBackpressure(root: URL) async throws -> ScenarioResult {
        let dir = root.appendingPathComponent("meeting_audio", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let clock = ContinuousClock()

        // Part A: 120-second stereo mix on finish()
        let stemChunkMic = Self.deterministicFloatSine(count: 16_000, frequency: 220, amplitude: 0.35)
        let stemChunkSys = Self.deterministicFloatSine(count: 16_000, frequency: 440, amplitude: 0.25)
        var finishMainMs: [Double] = []
        var maxFinishHeartbeatLagMs: [Double] = []
        var mixDigest = ""

        for run in 0..<4 {
            let subDir = dir.appendingPathComponent("mix-\(run)", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: subDir) }

            let started = ProcessInfo.processInfo.systemUptime
            let recorder = try MeetingAudioRecorder(
                sessionID: UUID(),
                directory: subDir,
                startedUptime: started
            )
            for sec in 0..<120 {
                let ts = started + Double(sec) * 0.000_001 // Keep initial silence near zero cleanly.
                recorder.append(stemChunkMic, channel: .mic, uptime: sec == 0 ? started : ts)
                recorder.append(stemChunkSys, channel: .system, uptime: sec == 0 ? started : ts)
            }

            let probe = MainActorHeartbeatProbe()
            await probe.start(intervalMs: 10)
            let (elapsedMs, mixURL) = await Self.measureMainActorBlock(clock: clock) {
                await recorder.finish()
            }
            let maxLag = await probe.stop()

            if run == 1 {
                let resolvedMixURL = try XCTUnwrap(
                    mixURL,
                    "Expected mixed recording URL from MeetingAudioRecorder.finish()"
                )
                let file = try AVAudioFile(forReading: resolvedMixURL)
                let expectedFrames = AVAudioFramePosition(120 * stemChunkMic.count)
                XCTAssertEqual(file.length, expectedFrames)
                var hash = SHA256()
                var length = file.length
                withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
                let chunkCapacity: AVAudioFrameCount = 16_384
                let chunk = try XCTUnwrap(
                    AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkCapacity)
                )
                var hashedFrames: AVAudioFramePosition = 0
                while file.framePosition < file.length {
                    let remaining = file.length - file.framePosition
                    let framesToRead = AVAudioFrameCount(min(AVAudioFramePosition(chunkCapacity), remaining))
                    chunk.frameLength = 0
                    try file.read(into: chunk, frameCount: framesToRead)
                    guard chunk.frameLength > 0 else { break }
                    let channelData = try XCTUnwrap(chunk.floatChannelData)
                    hash.update(
                        data: Data(
                            bytes: channelData[0],
                            count: Int(chunk.frameLength) * MemoryLayout<Float>.size
                        )
                    )
                    hashedFrames += AVAudioFramePosition(chunk.frameLength)
                }
                XCTAssertEqual(hashedFrames, expectedFrames)
                mixDigest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            }
            if let mixURL { try? FileManager.default.removeItem(at: mixURL) }

            if run >= 1 {
                finishMainMs.append(elapsedMs)
                maxFinishHeartbeatLagMs.append(maxLag)
            }
        }

        // Part B: 300-second 48kHz audio decode under slow consumer
        let wavURL = dir.appendingPathComponent("decode-300s-48k.wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }
        try Self.writeDeterministicFloatWAV(url: wavURL, sampleRate: 48_000, totalSeconds: 300)

        let baselineFootprint = Self.physicalFootprintMiB() ?? 0
        var peakFootprintDelta = 0.0
        var decodedFrames = 0
        var bufferCount = 0
        var decodeHash = SHA256()
        let decodeStart = clock.now
        let stream = try MeetingRecorderManager.decodeAudioFileThrowing(url: wavURL)
        for try await buffer in stream {
            decodedFrames += Int(buffer.frameLength)
            if let ptr = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                decodeHash.update(data: Data(bytes: ptr, count: Int(buffer.frameLength) * MemoryLayout<Float>.size))
            }
            bufferCount += 1
            if bufferCount % 20 == 0, let current = Self.physicalFootprintMiB() {
                peakFootprintDelta = max(peakFootprintDelta, max(0, current - baselineFootprint))
            }
            if bufferCount % 8 == 0 {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        let decodeMs = Self.milliseconds(decodeStart.duration(to: clock.now))
        let decodeDigest = decodeHash.finalize().map { String(format: "%02x", $0) }.joined()
        if let current = Self.physicalFootprintMiB() {
            peakFootprintDelta = max(peakFootprintDelta, max(0, current - baselineFootprint))
        }

        return ScenarioResult(
            metrics: [
                "finish_main_block_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: finishMainMs),
                "finish_max_heartbeat_lag_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: maxFinishHeartbeatLagMs),
                "decode_peak_footprint_delta_mib": .make(unit: "MiB", direction: .lowerIsBetter, samples: [peakFootprintDelta]),
                "decode_wall_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: [decodeMs]),
            ],
            counters: [
                "decoded_frame_count": decodedFrames,
                "decoded_buffer_count": bufferCount,
            ],
            parity: ParityRecord(
                sha256: Self.sha256Hex("\(mixDigest)|frames=\(decodedFrames)|decode=\(decodeDigest)"),
                sampleOutputs: [
                    "mix=\(mixDigest.prefix(16))",
                    "decoded_frames=\(decodedFrames)",
                    "decode_pcm=\(decodeDigest.prefix(16))",
                ]
            )
        )
    }

    // MARK: - 6. Notch 20 Hz Level-Tick Invalidation Storm

    @MainActor
    private func runNotchLevelTickInvalidations() async -> ScenarioResult {
        let coordinator = NotchCoordinator()
        coordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        coordinator.setState(.recording(mode: .dictation, level: 0.1, elapsed: 0))
        await Task.yield()

        let sizeInvalidations = OSAllocatedUnfairLock(initialState: 0)
        let modeInvalidations = OSAllocatedUnfairLock(initialState: 0)
        let sizeNeedsArm = OSAllocatedUnfairLock(initialState: true)
        let modeNeedsArm = OSAllocatedUnfairLock(initialState: true)

        func rearmIfNeeded() {
            if sizeNeedsArm.withLock({ let v = $0; $0 = false; return v }) {
                withObservationTracking {
                    _ = coordinator.preferredSize(for: .notch)
                } onChange: {
                    sizeInvalidations.withLock { $0 += 1 }
                    sizeNeedsArm.withLock { $0 = true }
                }
            }
            if modeNeedsArm.withLock({ let v = $0; $0 = false; return v }) {
                withObservationTracking {
                    _ = coordinator.modeLabel
                } onChange: {
                    modeInvalidations.withLock { $0 += 1 }
                    modeNeedsArm.withLock { $0 = true }
                }
            }
        }

        rearmIfNeeded()
        for tick in 1...200 {
            let level = Float(tick % 20) * 0.045 + 0.05
            let elapsed = Double(tick) * 0.05
            coordinator.setState(.recording(mode: .dictation, level: level, elapsed: elapsed))
            await Task.yield()
            rearmIfNeeded()
        }

        let sizeCount = sizeInvalidations.withLock { $0 }
        let modeCount = modeInvalidations.withLock { $0 }
        let finalSize = coordinator.preferredSize(for: .notch)
        let parityString = String(format: "%.1fx%.1f|%@", finalSize.width, finalSize.height, coordinator.modeLabel)

        return ScenarioResult(
            metrics: [
                "size_invalidations_200_ticks": .make(unit: "count", direction: .structuralZero, samples: [Double(sizeCount)]),
                "mode_label_invalidations_200_ticks": .make(unit: "count", direction: .structuralZero, samples: [Double(modeCount)]),
            ],
            counters: [
                "ticks": 200,
                "size_invalidations": sizeCount,
                "mode_label_invalidations": modeCount,
            ],
            parity: ParityRecord(
                sha256: Self.sha256Hex(parityString),
                sampleOutputs: [parityString]
            )
        )
    }

    // MARK: - 7. Meeting Timeline 500 Build

    @MainActor
    private func runMeetingTimeline500Build() async -> ScenarioResult {
        let now = Date(timeIntervalSince1970: 1_732_500_000)
        var entries: [MeetingEntry] = []
        entries.reserveCapacity(500)
        var events: [MeetingCalendarEvent] = []
        events.reserveCapacity(100)

        for i in 0..<500 {
            let start = now.addingTimeInterval(-Double(i) * 4 * 3_600)
            let id = UUID(uuidString: String(format: "10000000-0000-0000-0000-%012d", i + 1))!
            let entry = MeetingEntry(
                id: id,
                startedAt: start,
                endedAt: start.addingTimeInterval(1_800),
                detectedApp: i % 2 == 0 ? "Zoom" : "Google Meet",
                customTitle: "Project Sync \(i) Alpha Beta",
                durationSeconds: 1_800,
                wordCount: 450,
                calendarEventID: i < 40 ? "evt_\(i)" : nil,
                attendeeNamesJSON: #"["Alice","Bob","Charlie"]"#,
                conferencingURL: "https://meet.google.com/abc-defg-\(i)"
            )
            entries.append(entry)
        }
        for i in 0..<100 {
            let start = now.addingTimeInterval(Double(i - 50) * 3_600)
            events.append(MeetingCalendarEvent(
                id: "evt_\(i)",
                title: "Calendar Event \(i)",
                startDate: start,
                endDate: start.addingTimeInterval(1_800),
                organizerName: "Ada Lovelace",
                attendeeNames: ["Ada", "Grace"],
                attendeeEmails: ["ada@example.com"],
                conferencingURL: "https://zoom.us/j/\(1_000_000 + i)",
                calendarName: "Work",
                calendarColor: nil,
                isRecurring: false
            ))
        }

        let clock = ContinuousClock()
        for _ in 0..<3 {
            _ = MeetingTimelineBuilder.build(
                calendarEvents: events,
                meetings: entries,
                activeSession: nil,
                hiddenCalendarEventIDs: [],
                ignoredCalendarEventIDs: [],
                now: now
            )
        }

        var buildSamples: [Double] = []
        var latestIndex = MeetingTimelineIndex.empty
        for _ in 0..<15 {
            let start = clock.now
            let built = MeetingTimelineBuilder.build(
                calendarEvents: events,
                meetings: entries,
                activeSession: nil,
                hiddenCalendarEventIDs: [],
                ignoredCalendarEventIDs: [],
                now: now
            )
            latestIndex = MeetingTimelineIndex(items: built)
            buildSamples.append(Self.milliseconds(start.duration(to: clock.now)))
        }

        let query = "Project Sync 42"
        var typing10Chars1xMs: [Double] = []
        var totalFilteredMatches = 0
        var lastFilteredCount = 0
        var benchCalendar = Calendar(identifier: .gregorian)
        benchCalendar.locale = Locale(identifier: "en_US_POSIX")
        benchCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        benchCalendar.firstWeekday = 2 // Monday (ISO-8601)
        benchCalendar.minimumDaysInFirstWeek = 4
        for _ in 0..<5 {
            let start = clock.now
            var prefix = ""
            for ch in query.prefix(10) {
                prefix.append(ch)
                let presentation = MeetingTimelinePresentation.compute(
                    from: latestIndex,
                    searchText: prefix,
                    historyDisplayLimit: 40,
                    now: now,
                    calendar: benchCalendar
                )
                totalFilteredMatches += presentation.filteredItems.count
                lastFilteredCount = presentation.filteredItems.count + presentation.historyGroups.count
            }
            typing10Chars1xMs.append(Self.milliseconds(start.duration(to: clock.now)))
        }

        let orderedIDs = latestIndex.items.map(\.id)
        let parityPayload = "\(orderedIDs.joined(separator: "\n"))\ntyping=\(totalFilteredMatches):\(lastFilteredCount)"
        return ScenarioResult(
            metrics: [
                "build_500_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: buildSamples),
                "typing_10_chars_1x_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: typing10Chars1xMs),
            ],
            counters: [
                "timeline_items_count": latestIndex.items.count,
                "typing_total_matches": totalFilteredMatches,
                "typing_last_filtered_count": lastFilteredCount,
            ],
            parity: ParityRecord(
                sha256: Self.sha256Hex(parityPayload),
                sampleOutputs: Array(orderedIDs.prefix(5))
            )
        )
    }

    // MARK: - 8. Text Processing, Cleanup Guard, Entity Extraction & RMS VAD

    private func runTextAndGuardHotPath() async -> ScenarioResult {
        let corpus = Self.makeTextCorpus()
        let guardPairs = Self.makeCleanupGuardPairs()
        let entityPacks = Self.makeEntityExtractorPacks()
        let signal60s = Self.deterministicSpeechSignal60s()
        let config = DictationReplayHarness.defaultConfiguration
        let clock = ContinuousClock()

        // Warmup 2 passes
        for _ in 0..<2 {
            for item in corpus {
                _ = PostProcessingPipeline.run(item.raw, configuration: config, corrections: [], language: item.language)
            }
            for pair in guardPairs {
                _ = CleanupFactGuard.rejectionReason(original: pair.original, result: pair.result)
            }
        }

        var postprocWarmMs: [Double] = []
        var postprocColdPassMs: [Double] = []
        var factGuardPairMs: [Double] = []
        var finalOutputs: [String] = []
        var guardReasons: [String] = []

        for pass in 0..<8 {
            for (idx, item) in corpus.enumerated() {
                let start = clock.now
                let out = PostProcessingPipeline.run(item.raw, configuration: config, corrections: [], language: item.language)
                postprocWarmMs.append(Self.milliseconds(start.duration(to: clock.now)))
                if pass == 0 {
                    finalOutputs.append("\(idx):\(out.text)")
                }
            }

            SpellCheckSerialization.resetRememberedAnswers()
            let coldStart = clock.now
            for item in corpus {
                _ = PostProcessingPipeline.run(item.raw, configuration: config, corrections: [], language: item.language)
            }
            postprocColdPassMs.append(Self.milliseconds(coldStart.duration(to: clock.now)))

            for (idx, pair) in guardPairs.enumerated() {
                let start = clock.now
                let reason = CleanupFactGuard.rejectionReason(original: pair.original, result: pair.result)
                factGuardPairMs.append(Self.milliseconds(start.duration(to: clock.now)))
                if pass == 0 {
                    guardReasons.append("\(idx):\(reason ?? "nil")")
                }
            }
        }

        let (entityMs, entityTokens) = await MainActor.run { () -> ([Double], [String]) in
            var localEntityMs: [Double] = []
            var localEntityTokens: [String] = []
            for _ in 0..<2 {
                for pack in entityPacks {
                    _ = ContextEntityExtractor.extract(
                        surface: pack.surface,
                        hot: pack.hot,
                        cold: pack.cold,
                        transcript: pack.transcript
                    )
                }
            }
            for pass in 0..<5 {
                for (idx, pack) in entityPacks.enumerated() {
                    let start = clock.now
                    let entities = ContextEntityExtractor.extract(
                        surface: pack.surface,
                        hot: pack.hot,
                        cold: pack.cold,
                        transcript: pack.transcript
                    )
                    localEntityMs.append(Self.milliseconds(start.duration(to: clock.now)))
                    if pass == 0 {
                        let summary = entities.map { "\($0.type.rawValue):\($0.value)" }.joined(separator: ",")
                        localEntityTokens.append("\(idx):\(summary)")
                    }
                }
            }
            return (localEntityMs, localEntityTokens)
        }

        for _ in 0..<2 {
            _ = DictationAudioAnalyzer.detectSpeechSegments(in: signal60s)
        }
        var rmsVadMs: [Double] = []
        var vadSegments: [DictationAudioAnalyzer.SpeechSegment] = []
        for run in 0..<10 {
            let start = clock.now
            let segs = DictationAudioAnalyzer.detectSpeechSegments(in: signal60s)
            rmsVadMs.append(Self.milliseconds(start.duration(to: clock.now)))
            if run == 0 { vadSegments = segs }
        }

        let vadSummary = vadSegments.map { "\($0.startSample)-\($0.endSample)" }.joined(separator: ",")
        let parityPayload = (finalOutputs + guardReasons + entityTokens + ["vad:\(vadSummary)"]).joined(separator: "\n")

        return ScenarioResult(
            metrics: [
                "postproc_warm_case_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: postprocWarmMs),
                "postproc_cold_pass_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: postprocColdPassMs),
                "fact_guard_pair_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: factGuardPairMs),
                "entity_extract_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: entityMs),
                "rms_vad_60s_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: rmsVadMs),
            ],
            counters: [
                "corpus_cases": corpus.count,
                "guard_pairs": guardPairs.count,
                "vad_segment_count": vadSegments.count,
            ],
            parity: ParityRecord(
                sha256: Self.sha256Hex(parityPayload),
                sampleOutputs: Array(finalOutputs.prefix(5))
            )
        )
    }

    // MARK: - 9. Qwen3 Embedding Weights Footprint

    private func runQwenEmbeddingFootprint(root: URL) throws -> ScenarioResult {
        #if !arch(arm64)
        return ScenarioResult(
            metrics: [:],
            counters: ["skipped_non_arm64": 1],
            parity: ParityRecord(sha256: Self.sha256Hex("skipped"), sampleOutputs: ["skipped"])
        )
        #else
        let fileURL = root.appendingPathComponent("qwen3_test_embeddings.bin")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        try Self.writeSyntheticQwenEmbeddings(to: fileURL)

        let clock = ContinuousClock()
        let baselineFootprint = Self.physicalFootprintMiB() ?? 0
        let loadStart = clock.now
        let weights = try EmbeddingWeights(contentsOf: fileURL)
        let loadMs = Self.milliseconds(loadStart.duration(to: clock.now))
        let afterLoadDelta = max(0, (Self.physicalFootprintMiB() ?? baselineFootprint) - baselineFootprint)

        var rng = SplitMix64(seed: 42)
        var indices: [Int] = []
        indices.reserveCapacity(1_024)
        for _ in 0..<1_024 {
            indices.append(Int(rng.next() % UInt64(Qwen3AsrConfig.vocabSize)))
        }

        var lookupChecksum: Float = 0
        let lookupStart = clock.now
        for tokenID in indices {
            let vec = weights.embedding(for: tokenID)
            if let first = vec.first {
                lookupChecksum += first
            }
        }
        let lookupMs = Self.milliseconds(lookupStart.duration(to: clock.now))
        let afterTouchDelta = max(0, (Self.physicalFootprintMiB() ?? baselineFootprint) - baselineFootprint)

        var hash = SHA256()
        var checksumBits = lookupChecksum.bitPattern
        withUnsafeBytes(of: &checksumBits) { hash.update(bufferPointer: $0) }
        for tokenID in indices {
            let vec = weights.embedding(for: tokenID)
            XCTAssertEqual(vec.count, Qwen3AsrConfig.hiddenSize)
            if Qwen3AsrConfig.hiddenSize > 0 {
                let expectedLow = Float(Float16(bitPattern: UInt16(0x3400 | (tokenID & 0x03FF))))
                XCTAssertEqual(vec[0], expectedLow)
            }
            if Qwen3AsrConfig.hiddenSize > 1 {
                let expectedHigh = Float(Float16(bitPattern: UInt16(0x3400 | ((tokenID >> 10) & 0x03FF))))
                XCTAssertEqual(vec[1], expectedHigh)
            }
            vec.withUnsafeBytes { hash.update(bufferPointer: $0) }
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()

        return ScenarioResult(
            metrics: [
                "load_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: [loadMs]),
                "lookup_1024_ms": .make(unit: "ms", direction: .lowerIsBetter, samples: [lookupMs]),
                "post_load_footprint_delta_mib": .make(unit: "MiB", direction: .lowerIsBetter, samples: [afterLoadDelta]),
                "post_touch_footprint_delta_mib": .make(unit: "MiB", direction: .lowerIsBetter, samples: [afterTouchDelta]),
            ],
            counters: [
                "vocab_size": weights.vocabSize,
                "hidden_size": weights.hiddenSize,
            ],
            parity: ParityRecord(
                sha256: digest,
                sampleOutputs: ["embed_digest=\(digest.prefix(16))"]
            )
        )
        #endif
    }

    // MARK: - Helpers & Deterministic Fixtures

    @MainActor
    private static func measureMainActorBlock<T: Sendable>(
        clock: ContinuousClock,
        operation: @MainActor () async -> T
    ) async -> (Double, T) {
        let pingerQueue = DispatchQueue(label: "perf.main.block.pinger", qos: .userInteractive)
        let pingerReady = DispatchSemaphore(value: 0)
        let pingerFinished = DispatchSemaphore(value: 0)
        let state = OSAllocatedUnfairLock(initialState: (done: false, maxBlockMs: 0.0, sampleCount: 0, didTimeOut: false))

        pingerQueue.async {
            func recordPing(start: ContinuousClock.Instant, timedOut: Bool) {
                let elapsedMs = Self.milliseconds(start.duration(to: clock.now))
                state.withLock {
                    $0.maxBlockMs = max($0.maxBlockMs, elapsedMs)
                    $0.sampleCount += 1
                    if timedOut {
                        $0.didTimeOut = true
                    }
                }
            }

            func queueAndAwaitPing() {
                let ack = DispatchSemaphore(value: 0)
                let pingStart = clock.now
                DispatchQueue.main.async {
                    ack.signal()
                }
                let result = ack.wait(timeout: .now() + 5)
                recordPing(start: pingStart, timedOut: result != .success)
            }

            // Queue the first ping before signaling readiness so the loop cannot
            // exit with zero samples if the operation finishes immediately.
            let firstAck = DispatchSemaphore(value: 0)
            let firstPingStart = clock.now
            DispatchQueue.main.async {
                firstAck.signal()
            }
            pingerReady.signal()
            let firstResult = firstAck.wait(timeout: .now() + 5)
            recordPing(start: firstPingStart, timedOut: firstResult != .success)

            while !state.withLock({ $0.done }) {
                queueAndAwaitPing()
                Thread.sleep(forTimeInterval: 0.001)
            }
            pingerFinished.signal()
        }

        _ = await Self.waitAsync(pingerReady, timeoutSeconds: 5)
        let result = await operation()
        state.withLock { $0.done = true }
        _ = await Self.waitAsync(pingerFinished, timeoutSeconds: 5)
        let (maxBlockMs, sampleCount, didTimeOut) = state.withLock {
            ($0.maxBlockMs, $0.sampleCount, $0.didTimeOut)
        }
        XCTAssertFalse(didTimeOut, "MainActor heartbeat ping timed out after 5s")
        XCTAssertGreaterThanOrEqual(sampleCount, 1)
        return (maxBlockMs, result)
    }

    private static func waitAsync(
        _ semaphore: DispatchSemaphore,
        timeoutSeconds: Double
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInteractive).async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + timeoutSeconds) == .success)
            }
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func physicalFootprintMiB() -> Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    private static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func deterministicInt16Ramp(count: Int, offset: Int) -> [Int16] {
        (0..<count).map { i in
            let v = ((i + offset) % 2_000) - 1_000
            return Int16(v * 10)
        }
    }

    private static func deterministicInt16Noise(count: Int, seed: UInt64) -> [Int16] {
        var rng = SplitMix64(seed: seed)
        var samples: [Int16] = []
        samples.reserveCapacity(count)
        for _ in 0..<count {
            let raw = Int(rng.next() & 0x3FFF) - 8_192
            samples.append(Int16(raw))
        }
        return samples
    }

    private static func deterministicFloatSine(count: Int, frequency: Double, amplitude: Float) -> [Float] {
        (0..<count).map { i in
            amplitude * Float(sin(2.0 * Double.pi * frequency * Double(i) / 16_000.0))
        }
    }

    private static func deterministicSpeechSignal60s() -> [Float] {
        var samples = [Float](repeating: 0.0002, count: 60 * 16_000)
        for sec in stride(from: 2, to: 58, by: 4) {
            let start = sec * 16_000
            let end = min(samples.count, start + 24_000)
            for i in start..<end {
                samples[i] = 0.08 * Float(sin(2.0 * Double.pi * 210.0 * Double(i) / 16_000.0))
            }
        }
        return samples
    }

    private static func readInt16CAF(_ url: URL) throws -> [Int16] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        guard file.length > 0 else { return [] }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(file.length)
        ))
        var samples: [Int16] = []
        samples.reserveCapacity(Int(file.length))
        while file.framePosition < file.length {
            try file.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            let channel = try XCTUnwrap(buffer.int16ChannelData?[0])
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        return samples
    }

    private static func writeDeterministicFloatWAV(url: URL, sampleRate: Double, totalSeconds: Int) throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let chunkFrames = Int(sampleRate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)))
        buffer.frameLength = AVAudioFrameCount(chunkFrames)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<chunkFrames {
            channel[i] = 0.05 * Float(sin(2.0 * Double.pi * 300.0 * Double(i) / sampleRate))
        }
        for _ in 0..<totalSeconds {
            try file.write(from: buffer)
        }
    }

    private static func writeSyntheticQwenEmbeddings(to url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }

        var header = Data(capacity: 8)
        var vocabLE = UInt32(Qwen3AsrConfig.vocabSize).littleEndian
        var hiddenLE = UInt32(Qwen3AsrConfig.hiddenSize).littleEndian
        withUnsafeBytes(of: &vocabLE) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: &hiddenLE) { header.append(contentsOf: $0) }
        try handle.write(contentsOf: header)

        let vocabSize = Qwen3AsrConfig.vocabSize
        let hiddenSize = Qwen3AsrConfig.hiddenSize
        let rowsPerBlock = max(1, 524_288 / max(1, hiddenSize))
        var block = Data(count: rowsPerBlock * hiddenSize * MemoryLayout<UInt16>.size)

        var tokenID = 0
        while tokenID < vocabSize {
            let rowsInBatch = min(rowsPerBlock, vocabSize - tokenID)
            let byteCount = rowsInBatch * hiddenSize * MemoryLayout<UInt16>.size
            block.withUnsafeMutableBytes { raw in
                let ptr = raw.bindMemory(to: UInt16.self)
                for localRow in 0..<rowsInBatch {
                    let rowTokenID = tokenID + localRow
                    let rowBase = localRow * hiddenSize
                    let lowBits = rowTokenID & 0x03FF
                    let highBits = (rowTokenID >> 10) & 0x03FF
                    let tokenMix = (rowTokenID &* 31) ^ (rowTokenID >> 8)
                    if hiddenSize > 0 {
                        ptr[rowBase] = UInt16(0x3400 | lowBits).littleEndian
                    }
                    if hiddenSize > 1 {
                        ptr[rowBase + 1] = UInt16(0x3400 | highBits).littleEndian
                    }
                    if hiddenSize > 2 {
                        for col in 2..<hiddenSize {
                            let mantissa = (tokenMix &+ (col &* 17)) & 0x03FF
                            ptr[rowBase + col] = UInt16(0x3400 | mantissa).littleEndian
                        }
                    }
                }
            }
            if byteCount == block.count {
                try handle.write(contentsOf: block)
            } else {
                try handle.write(contentsOf: block.prefix(byteCount))
            }
            tokenID += rowsInBatch
        }
    }

    private struct CorpusCase {
        let raw: String
        let language: String?
    }

    private static func makeTextCorpus() -> [CorpusCase] {
        let base: [CorpusCase] = [
            CorpusCase(raw: "um send this to sarah at three pm please", language: "en"),
            CorpusCase(raw: "first item second item third item next line thank you", language: "en"),
            CorpusCase(raw: "i met dr. smith e.g. at the u.s. embassy yesterday and he asked whether user.name is working", language: "en"),
            CorpusCase(raw: "please check out the pull request on github for resonant swift and pay twenty five dollars and fifty cents", language: "en"),
            CorpusCase(raw: "every thing in check.out looks ready and we can ship it to mail.google.com by friday", language: "auto"),
            CorpusCase(raw: "uh i wanted to say i didn't go to the meeting with mr. oldendorf and ms. schlossmacher today", language: "en"),
            CorpusCase(raw: "call five five five zero one nine two or four one five eight eight nine zero zero one one", language: "en"),
            CorpusCase(raw: "das ist ein guter test fuer die deutsche spracherkennung ohne englisches woerterbuch", language: "de"),
            CorpusCase(raw: String(repeating: "We reviewed the latency numbers for dictation, post-processing, and context extraction across multiple browsers and native editors today. ", count: 8), language: "en"),
            CorpusCase(raw: String(repeating: "Uh basically we need to verify that dr. jones and mr. brown can check out user.name and file.name before three thirty pm. ", count: 6), language: "auto"),
        ]
        return (0..<40).map { base[$0 % base.count] }
    }

    private static func makeCleanupGuardPairs() -> [(original: String, result: String)] {
        let base: [(String, String)] = [
            ("I met Mr. Oldendorf and bought 15 apples because I did not want pears.", "I met Mr. Oldendorf and bought 15 apples because I did not want pears."),
            ("We ordered 15 chairs for room 204.", "We ordered 50 chairs for room 204."),
            ("I do not think this will ship today.", "I think this will ship today."),
            ("I spoke with Mr. Oldendorf about the timeline.", "I spoke with Mr. Old end or about the timeline."),
            ("Please ask Schlossmacher to review the diff.", "Please ask Sch loss mac her to review the diff."),
            ("Everyday we test Sanfransisco routes.", "Every day we test San Francisco routes."),
            ("We have twenty five items ready at 4 pm.", "We have 25 items ready at 4 PM."),
            ("Contact Alice and Bob before 10:30 AM.", "Contact Alice and Bob before 10:30 AM."),
        ]
        return (0..<40).map { base[$0 % base.count] }
    }

    private struct EntityPack {
        let surface: SurfaceDescriptor
        let hot: ContextExtractor.HotContext
        let cold: ContextExtractor.ColdContext
        let transcript: String
    }

    private static func makeEntityExtractorPacks() -> [EntityPack] {
        let snippets = (0..<30).map { i in
            "Thread #\(i): Reviewing Resonant Swift PR #111 with @alice_smith and Dr. Oldendorf in ContextEntityExtractor.swift"
        }
        return (0..<20).map { i in
            EntityPack(
                surface: SurfaceDescriptor(
                    kind: i % 2 == 0 ? .browser : .code,
                    appName: i % 2 == 0 ? "Google Chrome" : "Xcode",
                    bundleId: i % 2 == 0 ? "com.google.Chrome" : "com.apple.dt.Xcode",
                    windowTitle: "mail.google.com - Inbox (\(i))",
                    browserURL: "https://mail.google.com/mail/u/0/#inbox",
                    siteHost: "mail.google.com",
                    siteName: "Gmail",
                    fieldKind: .compose,
                    conversationLabel: "Alice Smith",
                    documentLabel: "ContextEntityExtractor.swift",
                    projectLabel: "parakeet-swift"
                ),
                hot: ContextExtractor.HotContext(
                    appName: "Google Chrome",
                    bundleId: "com.google.Chrome",
                    windowTitle: "Inbox - mail.google.com",
                    browserURL: "https://mail.google.com/mail/u/0/#inbox",
                    selectedText: "Check PostProcessor.swift and ActivityStreamWriter.swift",
                    focusedFieldContent: "Hi Alice, let's check Medium and Resonant"
                ),
                cold: ContextExtractor.ColdContext(
                    codeFiles: ["ContextEntityExtractor.swift", "Sources/Resonant/App/AppState.swift"],
                    slackMembers: ["Alice Smith", "Bob Jones"],
                    visibleTextSnippets: snippets
                ),
                transcript: "send this to alice smith about resonant swift and medium"
            )
        }
    }
}

// MARK: - Helper Types & Report Schema

private struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }
}

private final class MainActorHeartbeatProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var task: Task<Void, Never>?
    private var maxLagMs: Double = 0
    private var expectedIntervalMs: Double = 0
    private var lastTick: ContinuousClock.Instant?

    func start(intervalMs: Int) async {
        lock.withLock {
            running = true
            maxLagMs = 0
            expectedIntervalMs = Double(intervalMs)
            lastTick = nil
        }
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            task = Task { @MainActor [weak self] in
                guard let self else {
                    ready.resume()
                    return
                }
                let clock = ContinuousClock()
                self.lock.withLock {
                    self.lastTick = clock.now
                }
                ready.resume()
                while self.isRunning() {
                    try? await Task.sleep(for: .milliseconds(intervalMs))
                    guard self.isRunning() else { break }
                    self.recordTick(now: clock.now)
                }
            }
        }
    }

    func stop() async -> Double {
        await MainActor.run {
            self.recordTick(now: ContinuousClock().now)
        }
        lock.withLock { running = false }
        task?.cancel()
        task = nil
        return lock.withLock { maxLagMs }
    }

    private func recordTick(now: ContinuousClock.Instant) {
        lock.withLock {
            guard running else { return }
            if let lastTick {
                let elapsed = lastTick.duration(to: now)
                let elapsedMs = Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
                let lag = max(0, elapsedMs - expectedIntervalMs)
                maxLagMs = max(maxLagMs, lag)
            }
            lastTick = now
        }
    }

    private func isRunning() -> Bool {
        lock.withLock { running }
    }
}

private actor BaselineStreamDecoder: DictationStreamingDecoder {
    private(set) var samples: [Float] = []
    private var thresholdWaiters: [(id: UUID, target: Int, cont: CheckedContinuation<Bool, Never>)] = []

    func append(_ samples: [Float]) async throws -> String {
        self.samples.append(contentsOf: samples)
        let current = self.samples.count
        var remaining: [(id: UUID, target: Int, cont: CheckedContinuation<Bool, Never>)] = []
        for entry in thresholdWaiters {
            if current >= entry.target {
                entry.cont.resume(returning: true)
            } else {
                remaining.append(entry)
            }
        }
        thresholdWaiters = remaining
        return "Partial"
    }

    func waitUntilAppendedAtLeast(_ target: Int, timeout: Duration = .seconds(5)) async -> Bool {
        if samples.count >= target { return true }
        let waiterID = UUID()
        return await withCheckedContinuation { continuation in
            thresholdWaiters.append((waiterID, target, continuation))
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expireWaiter(id: waiterID)
            }
        }
    }

    private func expireWaiter(id: UUID) {
        guard let idx = thresholdWaiters.firstIndex(where: { $0.id == id }) else { return }
        let entry = thresholdWaiters.remove(at: idx)
        entry.cont.resume(returning: samples.count >= entry.target)
    }

    func finish() async throws -> DetailedTranscription {
        DetailedTranscription(text: "Complete transcript", tokenTimings: [])
    }

    func cancel() async {}
}

private final class BaselineStreamingTranscriber: StreamingDictationTranscriber, @unchecked Sendable {
    let decoder: BaselineStreamDecoder
    init(decoder: BaselineStreamDecoder) { self.decoder = decoder }
    let id = "baseline-stream"
    let displayName = "BaselineStream"
    let description = "BaselineStream"
    let isLoaded = true
    let isDownloaded = true
    let requiresDownload = false
    let downloadSizeBytes: Int64 = 0
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = ["en"]
    let supportsAutoLanguageDetection = false
    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {}
    func load() async throws {}
    func unload() {}
    func makeDictationStream(language: String?) async throws -> any DictationStreamingDecoder { decoder }
    func transcribe(audioURL: URL, language: String?) async throws -> String { "Batch" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "Batch" }
}

private struct BaselineReport: Codable {
    let schemaVersion: Int
    let gitRev: String
    let buildConfig: String
    let hostArch: String
    let osVersion: String
    let seed: Int
    let recordedAt: String
    let runID: String
    let scenarios: [String: ScenarioResult]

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

private struct ScenarioResult: Codable {
    let metrics: [String: MetricRecord]
    let counters: [String: Int]
    let parity: ParityRecord
}

private struct MetricRecord: Codable {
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

    static func make(unit: String, direction: Direction, samples: [Double]) -> MetricRecord {
        let sorted = samples.sorted()
        let count = sorted.count
        let mean = count > 0 ? sorted.reduce(0, +) / Double(count) : 0
        func pct(_ p: Double) -> Double {
            guard count > 0 else { return 0 }
            let idx = min(count - 1, Int(Double(count - 1) * p))
            return sorted[idx]
        }
        return MetricRecord(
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

private struct ParityRecord: Codable {
    let sha256: String
    let sampleOutputs: [String]

    enum CodingKeys: String, CodingKey {
        case sha256
        case sampleOutputs = "sample_outputs"
    }
}
