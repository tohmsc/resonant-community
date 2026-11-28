import Foundation

/// Tests Memos, JournalSignalEngine, PersonalizationMemoryStore, FormatCorrectionClassifier,
/// TagStore, SmartLinkProcessor, LevelSystem, SurfaceClassifier, and ContextPacketBuilder in isolation.
@MainActor
struct WorkspaceFeaturesHarnessSuite: HarnessSuite {
    let id = "workspace_features"
    let title = "Memos, Journal, Personalization & Context"
    let description = "Verifies sandboxed Memo persistence, Journal signal extraction, Personalization memory & evaluation, TagStore, SmartLinkProcessor, LevelSystem, and ContextPacketBuilder."

    func run(context: HarnessRunContext) async -> HarnessSuiteResult {
        await HarnessCaseRunner.executeSuite(
            id: id,
            title: title,
            description: description,
            context: context,
            cases: [
                HarnessCase("memos_and_tags", "MemoManager save/load/rollback + isolated TagStore") {
                    try await runMemosAndTagsCase()
                },
                HarnessCase("journal_signals_and_levels", "JournalSignalEngine multi-day signals + LevelSystem progression") {
                    try runJournalAndLevelsCase()
                },
                HarnessCase("personalization_memory_and_eval", "PersonalizationMemoryStore + EvaluationEngine + FormatCorrectionClassifier") {
                    try await runPersonalizationCase()
                },
                HarnessCase("context_surface_and_smartlinks", "SurfaceClassifier + ContextPacketBuilder + SmartLinkProcessor") {
                    try runContextAndSmartLinksCase()
                },
            ]
        )
    }

    private func runMemosAndTagsCase() async throws -> HarnessCaseOutcome {
        let sandbox = try HarnessSandbox(name: "memos-tags")
        defer { sandbox.cleanup() }
        let store = try await sandbox.makeDataStore()
        let memoManager = MemoManager(dataStore: store)

        let save1 = await memoManager.save(
            text: "Walk reminder: review the CoreML latency numbers tomorrow morning.",
            duration: 8.5,
            recordingURL: nil,
            shouldPersistAudio: false
        )
        let save2 = await memoManager.save(
            text: "Temporary note to roll back.",
            duration: 2.0,
            recordingURL: nil,
            shouldPersistAudio: false
        )
        let rolledBack = await memoManager.rollback(save2.memo)
        let loaded = await memoManager.load(from: store)

        let tagStore = TagStore(fileURL: sandbox.fileURL("tags.json"))
        tagStore.setTags(["#Engineering", "voice-lab", "engineering"], for: save1.memo.id.uuidString)
        let tags = tagStore.tags(for: save1.memo.id.uuidString)

        return HarnessCaseOutcome(
            summary: "Saved memo, rolled back transient memo, reloaded \(memoManager.memos.count) memo(s), normalized tags=\(tags)",
            assertions: [
                HarnessAssertionResult(name: "memo_saved_to_store", passed: save1.dataStoreCommitted, expected: "true", actual: "\(save1.dataStoreCommitted)"),
                HarnessAssertionResult(name: "memo_rollback_succeeded", passed: rolledBack, expected: "true", actual: "\(rolledBack)"),
                HarnessAssertionResult(name: "memo_reload_count", passed: loaded && memoManager.memos.count == 1, expected: "1", actual: "\(memoManager.memos.count)"),
                HarnessAssertionResult(name: "tag_dedup_preserves_first_case", passed: tags == ["Engineering", "voice-lab"], expected: "Engineering, voice-lab", actual: tags.joined(separator: ", ")),
            ]
        )
    }

    private func runJournalAndLevelsCase() throws -> HarnessCaseOutcome {
        let now = Date()
        let cal = Calendar.current
        var days: [JournalDay] = []
        for offset in stride(from: -4, through: 0, by: 1) {
            let date = cal.date(byAdding: .day, value: offset, to: now) ?? now
            let blocks = [
                JournalBlock(
                    id: UUID(),
                    appName: "Xcode",
                    bundleId: "com.apple.dt.Xcode",
                    contextLabel: "Swift",
                    entries: ["Built observable harness", "Verified CoreML inference", "Analyzed state machines"],
                    startTime: date.addingTimeInterval(-5400),
                    endTime: date,
                    summary: "Deep Swift engineering sprint",
                    wordCount: 450,
                    appsUsed: nil,
                    topicLabel: "Engineering",
                    contextClues: ["HarnessCLI.swift"],
                    accomplishment: "Shipped E2E harness"
                ),
            ]
            let data = (try? JSONEncoder().encode(blocks)) ?? Data()
            days.append(JournalDay(date: date, blocksJSON: data, summary: "Focused engineering sprint"))
        }

        let signals = JournalSignalEngine.signals(from: days, referenceDate: now)
        let levelSys = LevelSystem()
        let startLevel = levelSys.level(for: 0)
        let leveledUp = levelSys.didLevelUp(before: 450, after: 1_200)

        return HarnessCaseOutcome(
            summary: "Extracted \(signals.count) journal signal(s); LevelSystem transition \(startLevel.name) -> \(leveledUp?.name ?? "none")",
            assertions: [
                HarnessAssertionResult(name: "journal_signals_returned", passed: !signals.isEmpty, expected: ">= 1 signal", actual: "\(signals.count)"),
                HarnessAssertionResult(name: "level_progression_triggers", passed: leveledUp != nil && leveledUp != startLevel, expected: "level up", actual: leveledUp?.name ?? "nil"),
            ]
        )
    }

    private func runPersonalizationCase() async throws -> HarnessCaseOutcome {
        let sandbox = try HarnessSandbox(name: "personalization")
        defer { sandbox.cleanup() }
        let store = try await sandbox.makeDataStore()

        let mem = PersonalizationMemoryStore()
        mem.setup(store: store)
        let ctx = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "#eng",
            browserURL: nil,
            contextPacket: nil
        )
        await mem.recordCorrection(
            spoken: "para keet",
            written: "Parakeet",
            spokenIsRealWord: false,
            context: ctx,
            capabilities: .correctionDerivedMutations
        )
        await mem.recordCorrection(
            spoken: "para keet",
            written: "Parakeet",
            spokenIsRealWord: false,
            context: ctx,
            capabilities: .correctionDerivedMutations
        )
        let snapshot = mem.snapshot(for: ctx.surface)

        let signals = FormatCorrectionClassifier.classify(
            pasted: "Check https://linear.app later and call 5551234567",
            edited: "Check linear.app later and call (555) 123-4567"
        )

        let eval = PersonalizationEvaluationEngine.evaluate(
            [
                PersonalizationEvaluationInput(
                    id: UUID(),
                    timestamp: Date(),
                    appName: "Slack",
                    surfaceKind: "chat",
                    pastedText: "hello team",
                    editedText: "Hello team!",
                    corrections: [],
                    hadCorrection: true
                )
            ],
            outcomes: .unavailable
        )

        return HarnessCaseOutcome(
            summary: "Recorded personalization entity (biasTerms=\(snapshot.biasTerms.count)), classified \(signals.count) format signal(s), avgEditDist=\(HarnessStatsMath.round2(eval.averageNormalizedEditDistance))",
            assertions: [
                HarnessAssertionResult(name: "format_classifier_detects_signals", passed: !signals.isEmpty, expected: ">= 1 format signal", actual: "\(signals.count)"),
                HarnessAssertionResult(name: "evaluation_engine_computes_distance", passed: eval.averageNormalizedEditDistance > 0 && eval.editedCorrectionLogEventCount == 1, expected: "> 0 distance", actual: "\(eval.averageNormalizedEditDistance)"),
                HarnessAssertionResult(name: "memory_snapshot_has_entity_or_bias", passed: !snapshot.entities.isEmpty || !snapshot.biasTerms.isEmpty, expected: "non-empty", actual: "entities=\(snapshot.entities.count), bias=\(snapshot.biasTerms.count)"),
            ]
        )
    }

    private func runContextAndSmartLinksCase() throws -> HarnessCaseOutcome {
        let hotEmail = ContextExtractor.HotContext(
            appName: "Mail",
            bundleId: "com.apple.mail",
            windowTitle: "Re: Release Schedule",
            browserURL: "",
            selectedText: "",
            selectedRange: nil,
            focusedFieldContent: "Hi Sam,"
        )
        let packet = ContextPacketBuilder.build(
            transcript: "Let us schedule the release for Friday.",
            hot: hotEmail,
            cold: nil,
            recentTerms: ["Resonant", "Parakeet"]
        )

        let processor = SmartLinkProcessor()
        let links = [
            SmartLink(trigger: "open github", url: "https://github.com/resonantcom/parakeet-swift", label: "GitHub"),
            SmartLink(trigger: "docs", url: "https://docs.example.com", isEnabled: false),
        ]
        let linked = processor.process("Check open github and docs today.", links: links)

        return HarnessCaseOutcome(
            summary: "Classified email surface (\(packet.surface.kind.rawValue)), built \(packet.entities.count) entity(ies), expanded \(linked.matchCount) smart link(s)",
            assertions: [
                HarnessAssertionResult(name: "classified_as_email", passed: packet.surface.kind == .email, expected: "email", actual: packet.surface.kind.rawValue),
                HarnessAssertionResult(name: "smart_link_enabled_only", passed: linked.matchCount == 1 && linked.result.contains("[GitHub](https://github.com/resonantcom/parakeet-swift)") && !linked.result.contains("docs.example.com"), expected: "1 link expanded", actual: linked.result),
            ]
        )
    }
}
