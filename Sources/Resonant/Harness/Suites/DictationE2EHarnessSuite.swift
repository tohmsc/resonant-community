import Foundation
import SwiftData

/// Full sandboxed Dictation E2E flow:
/// Synthetic WAV -> Audio Analyzer -> Parakeet v3 -> PostProcessingPipeline ->
/// Delivery Readiness / Spacing / Evidence -> SwiftData DataStore -> ArchiveWriter -> RecoveryStore -> CorrectionDiffEngine.
@MainActor
struct DictationE2EHarnessSuite: HarnessSuite {
    let id = "dictation_e2e"
    let title = "Dictation End-to-End Pipeline"
    let description = "Exercises the full dictation lifecycle from 16 kHz audio to SwiftData persistence, markdown archive, recovery cleanup, and correction learning."

    func run(context: HarnessRunContext) async -> HarnessSuiteResult {
        await HarnessCaseRunner.executeSuite(
            id: id,
            title: title,
            description: description,
            context: context,
            cases: [
                HarnessCase("full_audio_to_archive_flow", "Audio -> Parakeet v3 -> PostProcess -> DataStore -> ArchiveWriter -> RecoveryStore") {
                    try await runFullDictationFlow(context: context, caseID: "dictation_e2e.full_audio_to_archive_flow")
                },
                HarnessCase("delivery_evidence_and_spacing", "DeliveryEvidence normalization, recovery policy & SmartInsertionSpacing") {
                    try await runDeliveryVerificationCase()
                },
                HarnessCase("correction_diff_learning", "CorrectionDiffEngine post-paste edit extraction") {
                    try runCorrectionDiffCase()
                },
            ]
        )
    }

    private func runFullDictationFlow(context: HarnessRunContext, caseID: String) async throws -> HarnessCaseOutcome {
        let sandbox = try HarnessSandbox(name: "dictation-e2e")
        defer { sandbox.cleanup() }

        let store = try await sandbox.makeDataStore()
        let archiveWriter = sandbox.makeArchiveWriter()
        let recoveryStore = sandbox.makeRecoveryStore()

        let phrase = "Please archive this dictation into the isolated sandbox store."
        let wavURL = try SyntheticAudioFixtureGenerator.synthesizeSpeechWAV(
            phrase: phrase,
            slug: "dictation-e2e",
            cacheDirectory: context.audioCacheDir
        )

        let telemetry = try await VoiceModelHarnessSuite.executeVoiceProbeTelemetry(
            context: context,
            suiteID: id,
            caseID: caseID,
            modelID: "parakeet-tdt-0.6b-v3",
            fixtureKind: "dictation_e2e",
            expectedPhrase: phrase,
            wavURL: wavURL,
            configuration: PostProcessingConfiguration(
                removeFillersEnabled: true,
                removeFalseStartsEnabled: true,
                itnEnabled: true,
                autoPunctuationEnabled: true,
                bulletPointsEnabled: false
            ),
            vocabTerms: []
        )
        context.bus.recordVoiceSample(telemetry)

        let entryID = UUID()
        let entry = DictationEntry(
            id: entryID,
            text: telemetry.processedText,
            appName: "Notes",
            bundleId: "com.apple.Notes",
            wordCount: telemetry.processedText.split(whereSeparator: \.isWhitespace).count,
            duration: telemetry.audioSeconds,
            mode: .dictation,
            date: Date(),
            rawTranscript: telemetry.rawTranscript,
            deliveredText: telemetry.processedText,
            autoPasted: true
        )

        let recovery = ActiveCaptureRecovery(
            id: entryID,
            kind: .dictation,
            startedAt: Date(),
            audioPath: wavURL.path,
            targetAppName: "Notes",
            targetBundleId: "com.apple.Notes",
            windowTitle: nil,
            browserURL: nil
        )
        let savedRecovery = await recoveryStore.saveActiveCapture(recovery)
        let loadedBefore = await recoveryStore.loadActiveCapture()

        let saved = await store.save(entry)
        let archiveRes = await archiveWriter.writeDictation(
            entry: entry,
            rawTranscript: telemetry.rawTranscript,
            deliveredText: telemetry.processedText,
            recordingURL: wavURL
        )
        let clearedRecovery = await recoveryStore.clearActiveCapture(id: entryID)
        let loadedAfter = await recoveryStore.loadActiveCapture()

        let fetched = store.fetch(FetchDescriptor<DictationEntry>())
        let matchedEntry = fetched.first(where: { $0.id == entryID })
        let audioPathPopulated = matchedEntry?.audioPath != nil

        return HarnessCaseOutcome(
            summary: "Persisted dictation (\(matchedEntry?.wordCount ?? 0) words), wrote markdown archive, cleared recovery marker",
            assertions: [
                HarnessAssertionResult(name: "datastore_saved", passed: saved && matchedEntry != nil, expected: "saved & fetched", actual: "saved=\(saved), fetched=\(matchedEntry != nil)"),
                HarnessAssertionResult(name: "archive_markdown_written", passed: archiveRes.didWriteMarkdown, expected: "true", actual: "\(archiveRes.didWriteMarkdown)"),
                HarnessAssertionResult(name: "archive_audio_copied", passed: archiveRes.didCopyRecordingToArchive && audioPathPopulated, expected: "true", actual: "copied=\(archiveRes.didCopyRecordingToArchive), path=\(audioPathPopulated)"),
                HarnessAssertionResult(name: "recovery_saved_and_cleared", passed: savedRecovery && loadedBefore != nil && clearedRecovery && loadedAfter == nil, expected: "saved -> cleared", actual: "before=\(loadedBefore != nil), after=\(loadedAfter != nil)"),
            ],
            metrics: [
                "decode_ms": telemetry.decodeMs,
                "rtf": telemetry.realTimeFactor,
            ]
        )
    }

    private func runDeliveryVerificationCase() async throws -> HarnessCaseOutcome {
        let evidenceLanded = DeliveryEvidence.classify(
            baseline: "Hello",
            expected: "Hello \"world\"!",
            current: "Hello\u{00A0}\u{201C}world\u{201D}!\n",
            inserted: "\"world\"!"
        )
        let evidenceUnchanged = DeliveryEvidence.classify(
            baseline: "Hello",
            expected: "Hello world",
            current: "Hello",
            inserted: "world"
        )

        var readyCounter = 0
        let ready = await DeliveryReadiness.wait(timeout: .milliseconds(80)) {
            readyCounter += 1
            return readyCounter >= 2
        }

        let target = SmartInsertionSpacing.Target(bundleID: "com.apple.Notes", windowTitle: "Note", browserURL: nil)
        let lastDelivery = SmartInsertionSpacing.LastDelivery(deliveredText: "Hello", target: target)
        let cursorCtx = SmartInsertionSpacing.cursorContext(
            textBeforeCursor: "Hello",
            lastDelivery: lastDelivery,
            target: target,
            autoPunctuationEnabled: true
        )
        let adjusted = SmartInsertionSpacing.adjustedText("world", context: cursorCtx)

        let verification = DeliveryRecoveryPolicy.verification(
            delivered: true,
            unconfirmedReason: .targetBypassesReadback,
            onboardingCompleted: true
        )

        return HarnessCaseOutcome(
            summary: "DeliveryEvidence=\(evidenceLanded), readiness=\(ready), adjusted='\(adjusted)', verification=\(verification.rawValue)",
            assertions: [
                HarnessAssertionResult(name: "evidence_normalizes_nbsp_quotes", passed: evidenceLanded == .landed, expected: "landed", actual: "\(evidenceLanded)"),
                HarnessAssertionResult(name: "evidence_detects_unchanged", passed: evidenceUnchanged == .unchanged, expected: "unchanged", actual: "\(evidenceUnchanged)"),
                HarnessAssertionResult(name: "delivery_readiness_converges", passed: ready && readyCounter == 2, expected: "ready at attempt 2", actual: "ready=\(ready), attempts=\(readyCounter)"),
                HarnessAssertionResult(name: "smart_spacing_joins_continuation", passed: adjusted.hasPrefix(" "), expected: "leading space", actual: "'\(adjusted)'"),
                HarnessAssertionResult(name: "bypasses_readback_unverifiable", passed: verification == .unverifiable, expected: "unverifiable", actual: verification.rawValue),
            ]
        )
    }

    private func runCorrectionDiffCase() throws -> HarnessCaseOutcome {
        let corrections = CorrectionDiffEngine.extractCorrections(
            original: "Let us talk to John about resonant later.",
            edited: "Let us talk to John about Resonant later."
        )
        let pairs = corrections.map { "\($0.spoken)->\($0.written)" }
        let matchedResonant = corrections.contains { $0.written == "Resonant" }
        return HarnessCaseOutcome(
            summary: "Extracted \(corrections.count) correction(s): \(pairs.joined(separator: ", "))",
            assertions: [
                HarnessAssertionResult(
                    name: "extracts_proper_noun_correction",
                    passed: !corrections.isEmpty && matchedResonant,
                    expected: "contains ->Resonant",
                    actual: pairs.joined(separator: ", ")
                )
            ]
        )
    }
}
