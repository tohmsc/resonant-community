import XCTest
@testable import Resonant

/// Replays a corpus of stored raw transcripts through the production
/// post-processing pipeline. Writes every output (to diff before/after an
/// optimization — output must stay byte-identical) and a timing report.
///
/// The corpus is personal dictation data and is never checked in:
///   RESONANT_POSTPROC_CORPUS=/path/dictations.json   [{"id","rawTranscript"}]
///   RESONANT_POSTPROC_REPORT=/path/report-prefix
///   RESONANT_POSTPROC_COLD_SPELLCHECK=1   forget spell-check answers before each case
final class PostProcessingCorpusBenchmarkTests: XCTestCase {
    private struct Case: Decodable {
        let id: String
        let rawTranscript: String
    }

    func testReplayCorpus() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let corpusPath = environment["RESONANT_POSTPROC_CORPUS"],
              let reportPrefix = environment["RESONANT_POSTPROC_REPORT"] else {
            throw XCTSkip("Set RESONANT_POSTPROC_CORPUS and RESONANT_POSTPROC_REPORT to run this benchmark.")
        }
        let cases = try JSONDecoder().decode(
            [Case].self,
            from: Data(contentsOf: URL(fileURLWithPath: corpusPath))
        )
        let configuration = DictationReplayHarness.defaultConfiguration
        let clock = ContinuousClock()
        let coldSpellCheck = environment["RESONANT_POSTPROC_COLD_SPELLCHECK"] == "1"

        // Warm-up pass: static regexes compile on first use.
        for item in cases.prefix(50) {
            _ = PostProcessingPipeline.run(item.rawTranscript, configuration: configuration, corrections: [])
        }

        let passes = 3
        var bestPerCase = [Double](repeating: .infinity, count: cases.count)
        var outputs = [String](repeating: "", count: cases.count)
        var passTotals: [Double] = []
        for _ in 0..<passes {
            var total = 0.0
            for (index, item) in cases.enumerated() {
                // Worst case for the spell-check memo: every dictation
                // arrives after its answers have expired.
                if coldSpellCheck { SpellCheckSerialization.resetRememberedAnswers() }
                let start = clock.now
                let result = PostProcessingPipeline.run(
                    item.rawTranscript,
                    configuration: configuration,
                    corrections: []
                )
                let ms = Self.milliseconds(start.duration(to: clock.now))
                total += ms
                bestPerCase[index] = min(bestPerCase[index], ms)
                outputs[index] = result.text
            }
            passTotals.append(total)
        }

        // Stage attribution: the same chain the pipeline runs with this
        // configuration and no context, timed stage by stage.
        let filler = FillerRemover()
        let itn = ITNProcessor()
        let stages: [(String, (String) -> String)] = [
            ("collapsed_run_repair", { CollapsedRunRepair.repair($0) }),
            ("fragmented_word_repair", { FragmentedWordRepair.repair($0, removeFalseStarts: true) }),
            ("seam_case_repair", { SeamCaseRepair.repair($0) }),
            ("filler_removal", { filler.process($0, removeFillersEnabled: true, removeFalseStartsEnabled: true) }),
            ("itn", { itn.process($0, autoPunctuationEnabled: true, phoneStyle: PhoneNumberRecomposer.style(named: nil)) }),
            ("spoken_commands", { SpokenCommandProcessor.process($0) }),
            ("contextual_entity_repair", {
                ContextualEntityRepair.repair($0, using: nil, suppressedDomainHosts: [], dictionaryWrittenForms: []).text
            }),
            ("final_formatting", {
                TextFormatter.finalize($0, bulletPointsEnabled: true, ensureTrailingPunctuation: true, capitalizeLeadingLetters: true)
            }),
            ("question_inference", { QuestionInference.apply(to: $0) }),
        ]
        var stageTotals = [Double](repeating: 0, count: stages.count)
        for item in cases {
            var text = item.rawTranscript
            for (index, stage) in stages.enumerated() {
                let start = clock.now
                text = stage.1(text)
                stageTotals[index] += Self.milliseconds(start.duration(to: clock.now))
            }
        }

        let sorted = bestPerCase.sorted()
        func percentile(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        var lines: [String] = []
        lines.append("cases=\(cases.count) passes=\(passes)")
        lines.append("pass_totals_ms=" + passTotals.map { String(format: "%.1f", $0) }.joined(separator: ","))
        lines.append(String(
            format: "per_case_ms p50=%.3f p90=%.3f p99=%.3f max=%.3f",
            percentile(0.5), percentile(0.9), percentile(0.99), sorted.last ?? 0
        ))
        let stageSum = stageTotals.reduce(0, +)
        for (index, stage) in stages.enumerated().sorted(by: { stageTotals[$0.offset] > stageTotals[$1.offset] }) {
            lines.append(String(
                format: "stage %-26@ %9.1f ms %5.1f%%",
                stage.0 as NSString, stageTotals[index], stageTotals[index] / stageSum * 100
            ))
        }
        let slowest = bestPerCase.enumerated().sorted { $0.element > $1.element }.prefix(5)
        for entry in slowest {
            lines.append(String(
                format: "slowest id=%@ chars=%d ms=%.2f",
                cases[entry.offset].id, cases[entry.offset].rawTranscript.count, entry.element
            ))
        }
        let report = lines.joined(separator: "\n")
        print(report)
        try report.write(toFile: reportPrefix + ".timing.txt", atomically: true, encoding: .utf8)

        let outputRecords = zip(cases, outputs).map { ["id": $0.id, "output": $1] }
        let outputData = try JSONSerialization.data(withJSONObject: outputRecords, options: [.prettyPrinted, .sortedKeys])
        try outputData.write(to: URL(fileURLWithPath: reportPrefix + ".outputs.json"))
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }
}
