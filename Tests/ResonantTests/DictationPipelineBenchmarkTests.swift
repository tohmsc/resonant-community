import Darwin
import Foundation
import XCTest
@testable import Resonant

/// Explicit opt-in: downloads model assets and runs real Core ML inference.
/// Use a generated/public fixture, never enumerate the user's recordings.
@MainActor
final class DictationPipelineBenchmarkTests: XCTestCase {
    func testStreamingAgainstFullDecodeOnIdenticalAudio() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["RESONANT_PIPELINE_BENCHMARK_AUDIO"],
              let reportPath = environment["RESONANT_PIPELINE_BENCHMARK_REPORT"] else {
            throw XCTSkip("Set RESONANT_PIPELINE_BENCHMARK_AUDIO and RESONANT_PIPELINE_BENCHMARK_REPORT for on-device evaluation")
        }
        let samples = try DictationAudioAnalyzer.loadMono16kSamples(from: URL(fileURLWithPath: path))
        let model = NemotronDictationAdapter()
        if !model.isDownloaded { try await model.download { _ in } }
        try await model.load()
        defer { model.unload() }
        var runs: [[String: Any]] = []
        for _ in 0..<3 {
            let batchCPU = processCPUSeconds()
            let batchStart = ContinuousClock.now
            let batch = try await model.transcribeDetailed(audioSamples: samples, language: "en")
            let batchMs = milliseconds(batchStart.duration(to: .now))
            let batchCPUSeconds = processCPUSeconds() - batchCPU
            let controller = DictationStreamingController()
            let buffer = DictationStreamingAudioBuffer()
            let streamCPU = processCPUSeconds()
            let start = ContinuousClock.now
            var firstPartialMs: Double?
            controller.onPartial = { text in
                if !text.isEmpty, firstPartialMs == nil { firstPartialMs = self.milliseconds(start.duration(to: .now)) }
            }
            controller.begin(buffer: buffer, transcriber: model, language: "en")
            for offset in stride(from: 0, to: samples.count, by: 4_000) {
                let end = min(offset + 4_000, samples.count)
                buffer.append(Array(samples[offset..<end]), uptime: ProcessInfo.processInfo.systemUptime)
                try await ContinuousClock().sleep(until: start.advanced(by: .seconds(Double(end) / 16_000)))
            }
            let stopped = ContinuousClock.now
            let streamed = await controller.finish(canonicalSamples: samples)
            let finishMs = milliseconds(stopped.duration(to: .now))
            XCTAssertEqual(controller.lastOutcome, "reused_stream")
            XCTAssertEqual(streamed?.text, batch.text, "Chunk scheduling must preserve the selected model's final transcript")
            var run: [String: Any] = [
                "audio_seconds": Double(samples.count) / 16_000,
                "full_decode_ms": batchMs,
                "full_decode_cpu_seconds": batchCPUSeconds,
                "streaming_cpu_seconds": processCPUSeconds() - streamCPU,
                "process_peak_resident_bytes": peakResidentBytes(),
                "stop_to_final_ms": finishMs,
                "exact_transcript_match": streamed?.text == batch.text,
                "stream_outcome": controller.lastOutcome,
            ]
            if let firstPartialMs { run["first_partial_ms"] = firstPartialMs }
            runs.append(run)
        }
        let report: [String: Any] = [
            "model": model.id,
            "fluid_audio_version": "0.17.5",
            "scope": "Generated fixture; excludes microphone startup, UI and cross-app paste",
            "runs": runs,
        ]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: reportPath), options: .atomic)
    }

    private func processCPUSeconds() -> Double { Double(clock()) / Double(CLOCKS_PER_SEC) }

    private func peakResidentBytes() -> Int64 {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        return Int64(usage.ru_maxrss) // Darwin reports bytes (Linux reports KiB).
    }

    private func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }
}
