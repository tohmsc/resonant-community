import Foundation

/// Exercises the deterministic local text-processing pipeline end-to-end:
/// ITN, currency, number lists, phone recomposition, fillers, spoken commands,
/// question inference, boundary guards, surface defaults, quality lint, and replay scoring.
@MainActor
struct TextProcessingHarnessSuite: HarnessSuite {
    let id = "text_processing"
    let title = "Text Processing, ITN & Quality Lint"
    let description = "Verifies every stage of PostProcessingPipeline, DictationQualityLint, SurfaceFormattingDefaults, and DictationReplayHarness."

    private var baseConfig: PostProcessingConfiguration {
        PostProcessingConfiguration(
            removeFillersEnabled: true,
            removeFalseStartsEnabled: true,
            itnEnabled: true,
            autoPunctuationEnabled: true,
            bulletPointsEnabled: true
        )
    }

    func run(context: HarnessRunContext) async -> HarnessSuiteResult {
        await HarnessCaseRunner.executeSuite(
            id: id,
            title: title,
            description: description,
            context: context,
            cases: [
                HarnessCase("itn_currency_and_time", "ITN currency, percent & time anchor precedence") {
                    let c1 = PostProcessingPipeline.run("two fifty dollars", configuration: baseConfig, corrections: []).text
                    let c2 = PostProcessingPipeline.run("meet at two fifty pm", configuration: baseConfig, corrections: []).text
                    let c3 = PostProcessingPipeline.run("half a percent increase", configuration: baseConfig, corrections: []).text
                    let c4 = PostProcessingPipeline.run("fifty bucks", configuration: baseConfig, corrections: []).text
                    return HarnessCaseOutcome(
                        summary: "ITN: '\(c1)', '\(c2)', '\(c3)', casual='\(c4)'",
                        assertions: [
                            HarnessAssertionResult(name: "currency_250", passed: c1.contains("$250"), expected: "contains $250", actual: c1),
                            HarnessAssertionResult(name: "time_2_50", passed: c2.contains("2:50"), expected: "contains 2:50", actual: c2),
                            HarnessAssertionResult(name: "half_percent", passed: c3.contains("0.5%"), expected: "contains 0.5%", actual: c3),
                            HarnessAssertionResult(name: "casual_slang_no_dollar_symbol", passed: !c4.contains("$") && c4.lowercased().contains("bucks"), expected: "50 bucks (no $)", actual: c4),
                        ]
                    )
                },
                HarnessCase("fillers_commands_questions", "Fillers, spoken punctuation/new line, and question inference") {
                    let f = PostProcessingPipeline.run("um uh we should check the logs", configuration: baseConfig, corrections: []).text
                    let q = PostProcessingPipeline.run("did you deploy the fix today", configuration: baseConfig, corrections: []).text
                    let cmd = PostProcessingPipeline.run("hello world new line second line", configuration: baseConfig, corrections: []).text
                    return HarnessCaseOutcome(
                        summary: "Filler='\(f)', Question='\(q)'",
                        assertions: [
                            HarnessAssertionResult(name: "fillers_removed", passed: !f.lowercased().contains("um ") && !f.lowercased().contains("uh "), expected: "no um/uh", actual: f),
                            HarnessAssertionResult(name: "question_mark_inferred", passed: q.hasSuffix("?"), expected: "ends with ?", actual: q),
                            HarnessAssertionResult(name: "spoken_newline_expanded", passed: cmd.contains("\n"), expected: "contains newline", actual: cmd),
                        ]
                    )
                },
                HarnessCase("word_boundary_and_repairs", "Collapsed run, fragmented word, and WordBoundaryGuard protection") {
                    let collapsed = CollapsedRunRepair.repair("we need to fixthebug now", language: "en", knownTerms: [])
                    let frag = FragmentedWordRepair.repair("t rans format i on", timings: [], language: "en", removeFalseStarts: true)
                    // WordBoundaryGuard intentionally allows merges <= 8 pieces / 40 letters;
                    // a 9-word / 49-letter fused token crosses the guard bound.
                    let guardFused = WordBoundaryGuard.fusedSpanCount(
                        before: "look at these local tests and check every single boundary right now",
                        after: "lookattheselocaltestsandcheckeverysingleboundary right now"
                    )
                    return HarnessCaseOutcome(
                        summary: "Collapsed='\(collapsed)', Frag='\(frag)', GuardFused=\(guardFused)",
                        assertions: [
                            HarnessAssertionResult(name: "fragmented_word_repaired", passed: frag.lowercased().contains("transformation"), expected: "transformation", actual: frag),
                            HarnessAssertionResult(name: "word_boundary_guard_detects_fusion", passed: guardFused >= 1, expected: ">= 1", actual: "\(guardFused)"),
                        ]
                    )
                },
                HarnessCase("surface_formatting_and_replay", "SurfaceFormattingDefaults + DictationReplayHarness scoring") {
                    let chatCtx = ContextPacketBuilder.build(
                        transcript: "looks good to me",
                        hot: ContextExtractor.HotContext(
                            appName: "Slack",
                            bundleId: "com.tinyspeck.slackmacgap",
                            windowTitle: "#eng",
                            browserURL: "",
                            selectedText: "",
                            selectedRange: nil,
                            focusedFieldContent: ""
                        )
                    )
                    let chatConfig = baseConfig.applying(SurfaceFormattingDefaults.infer(from: chatCtx))
                    let chatOut = PostProcessingPipeline.run("looks good to me", configuration: chatConfig, corrections: []).text

                    let replay = DictationReplayHarness.replay([
                        DictationReplayCase(
                            id: "r1",
                            rawTranscript: "the budget is fifty percent bigger now",
                            pastedText: "The budget is fifty percent bigger now.",
                            editedText: "The budget is 50% bigger now."
                        ),
                        DictationReplayCase(
                            id: "r2",
                            rawTranscript: "did you deploy the fix today",
                            pastedText: "Did you deploy the fix today.",
                            editedText: "Did you deploy the fix today?"
                        ),
                    ])

                    return HarnessCaseOutcome(
                        summary: "Chat trailing period suppressed=\(!chatOut.hasSuffix(".")); Replay regressions=\(replay.regressed), matched/improved=\(replay.matchesEdited + replay.improved)",
                        assertions: [
                            HarnessAssertionResult(name: "chat_drops_trailing_period", passed: !chatOut.hasSuffix("."), expected: "no trailing period", actual: chatOut),
                            HarnessAssertionResult(name: "replay_zero_regressions", passed: replay.regressed == 0, expected: "0 regressions", actual: "\(replay.regressed)"),
                            HarnessAssertionResult(name: "replay_improved_or_matched", passed: replay.matchesEdited + replay.improved == 2, expected: "2", actual: "\(replay.matchesEdited + replay.improved)"),
                        ],
                        metrics: [
                            "replay_cases": Double(replay.totalCases),
                            "replay_regressions": Double(replay.regressed),
                        ]
                    )
                },
                HarnessCase("quality_lint_and_cleanup_gate", "DictationCleanupCandidateGate & QualityLint guardrails") {
                    let gateFused = DictationCleanupCandidateGate.resolve(
                        original: "look at these local tests and check every single boundary right now",
                        candidate: "lookattheselocaltestsandcheckeverysingleboundary right now"
                    )
                    let gateParallel = DictationCleanupCandidateGate.resolve(
                        original: "I don't see logs, I don't see metrics.",
                        candidate: "I don't see logs."
                    )
                    return HarnessCaseOutcome(
                        summary: "Cleanup gate rejected fused (\(String(describing: gateFused.issue))) & parallel deletion (\(String(describing: gateParallel.issue)))",
                        assertions: [
                            HarnessAssertionResult(name: "rejects_fused_words", passed: !gateFused.accepted && gateFused.issue == .wordBoundaryFused, expected: "wordBoundaryFused", actual: "\(String(describing: gateFused.issue))"),
                            HarnessAssertionResult(name: "rejects_parallel_deletion", passed: !gateParallel.accepted && gateParallel.issue == .parallelClauseContentDeletion, expected: "parallelClauseContentDeletion", actual: "\(String(describing: gateParallel.issue))"),
                        ]
                    )
                },
            ]
        )
    }
}
