import XCTest
@testable import Resonant

/// Decodes a manifest of stored dictation recordings with the default batch
/// model and reports decode time against clip length, plus each transcript so
/// a change can be checked against the previous run.
///
/// The recordings are personal data and are never checked in:
///   RESONANT_DECODE_CORPUS=/path/audio.json  [{"id","audioPath","duration","rawTranscript"}]
///   RESONANT_DECODE_REPORT=/path/report.json
///   RESONANT_DECODE_BOOST_TERMS=/path/terms.json   ["term", ...] to include vocabulary rescoring
final class DictationDecodeCorpusBenchmarkTests: XCTestCase {
    private struct Case: Decodable {
        let id: String
        let audioPath: String
        let duration: Double
        let rawTranscript: String
    }

    func testDecodeCorpus() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let corpusPath = environment["RESONANT_DECODE_CORPUS"],
              let reportPath = environment["RESONANT_DECODE_REPORT"] else {
            throw XCTSkip("Set RESONANT_DECODE_CORPUS and RESONANT_DECODE_REPORT to run this benchmark.")
        }
        let cases = try JSONDecoder().decode(
            [Case].self,
            from: Data(contentsOf: URL(fileURLWithPath: corpusPath))
        )
        let model = FluidAudioAdapter()
        guard model.isDownloaded else { throw XCTSkip("Parakeet v3 is not downloaded on this Mac.") }
        let loadStart = ContinuousClock.now
        try await model.load()
        let loadMs = Self.milliseconds(loadStart.duration(to: .now))
        defer { model.unload() }

        // Optional: the user's vocabulary terms, to include the CTC rescoring
        // pass the app runs after every eligible decode.
        if let termsPath = environment["RESONANT_DECODE_BOOST_TERMS"] {
            let terms = try JSONDecoder().decode([String].self, from: Data(contentsOf: URL(fileURLWithPath: termsPath)))
                .map { VocabularyBoostTerm(text: $0, source: .manual) }
            model.installVocabularyBoostEngine(ParakeetVocabularyBoostEngine(termsProvider: { terms }))
        }

        // The first decodes after a load pay Core ML program setup.
        let warmUp = [Float](repeating: 0, count: 16_000 * 3)
        for _ in 0..<2 { _ = try? await model.transcribeDetailed(audioSamples: warmUp, language: nil) }

        var records: [[String: Any]] = []
        for item in cases {
            let readStart = ContinuousClock.now
            let samples = try DictationAudioAnalyzer.loadMono16kSamples(from: URL(fileURLWithPath: item.audioPath))
            let readMs = Self.milliseconds(readStart.duration(to: .now))

            var decodeRuns: [Double] = []
            var text = ""
            for _ in 0..<2 {
                let start = ContinuousClock.now
                let result = try await model.transcribeDetailed(audioSamples: samples, language: nil)
                decodeRuns.append(Self.milliseconds(start.duration(to: .now)))
                text = result.text
            }
            let analyzeStart = ContinuousClock.now
            _ = try? await DictationAudioAnalyzer.analyze(audioSamples: samples)
            let analyzeMs = Self.milliseconds(analyzeStart.duration(to: .now))

            records.append([
                "id": item.id,
                "audio_seconds": Double(samples.count) / 16_000,
                "read_ms": readMs,
                "decode_ms": decodeRuns,
                "analyze_ms": analyzeMs,
                "text": text,
                "matches_stored": text == item.rawTranscript,
            ])
        }
        let report: [String: Any] = ["load_ms": loadMs, "cases": records]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(fileURLWithPath: reportPath))
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }
}
