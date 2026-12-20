import AppKit
import Defaults
import Foundation
import os
import SwiftData
import XCTest
@testable import Resonant

@MainActor
final class EditExemplarWhisperTests: XCTestCase {
    @MainActor
    private final class InlineAmbientFieldProvider: AmbientFieldContentProviding {
        var content: String?
        let fingerprint: ContextTargetFingerprint
        private(set) var readCount = 0

        init(content: String?, fingerprint: ContextTargetFingerprint) {
            self.content = content
            self.fingerprint = fingerprint
        }

        func currentFieldContent(for app: NSRunningApplication?) async -> String? {
            readCount += 1
            return content
        }

        func correctionHotSnapshot(for app: NSRunningApplication?) async -> CorrectionHotSnapshot? {
            readCount += 1
            guard let content else { return nil }
            return CorrectionHotSnapshot(
                fullFieldContent: content,
                processIdentifier: 42,
                bundleIdentifier: "com.tinyspeck.slackmacgap",
                isSensitiveInput: false,
                targetFingerprint: fingerprint
            )
        }
    }

    // MARK: - EditExemplarDiffSummary & MemoryNote.editLearned

    func testEditExemplarDiffSummaryExtractsAndTruncatesEditsPreservingCaseAndPunctuation() throws {
        let replacement = try XCTUnwrap(EditExemplarDiffSummary.summarize(
            original: "Hey team, I will send it tomorrow.",
            edited: "Hey team, I'll send it tomorrow."
        ))
        XCTAssertEqual(replacement.before, "I will")
        XCTAssertEqual(replacement.after, "I'll")

        let insertion = try XCTUnwrap(EditExemplarDiffSummary.summarize(
            original: "send the report",
            edited: "send the Q3 report"
        ))
        XCTAssertEqual(insertion.before, "the")
        XCTAssertEqual(insertion.after, "the Q3")

        let deletion = try XCTUnwrap(EditExemplarDiffSummary.summarize(
            original: "please send the report",
            edited: "send the report"
        ))
        XCTAssertEqual(deletion.before, "please send")
        XCTAssertEqual(deletion.after, "send")

        let casingAndPunct = try XCTUnwrap(EditExemplarDiffSummary.summarize(
            original: "Sounds good.",
            edited: "sounds good"
        ))
        XCTAssertEqual(casingAndPunct.before, "Sounds good.")
        XCTAssertEqual(casingAndPunct.after, "sounds good")

        let longOrig = "we should probably reschedule tomorrow's planning meeting for Wednesday"
        let longEdit = "let's push Thursday's engineering planning sync to early next week instead"
        let clamped = try XCTUnwrap(EditExemplarDiffSummary.summarize(original: longOrig, edited: longEdit))
        XCTAssertLessThanOrEqual(clamped.before.count, EditExemplarDiffSummary.maxSideCharacters)
        XCTAssertLessThanOrEqual(clamped.after.count, EditExemplarDiffSummary.maxSideCharacters)
        XCTAssertTrue(clamped.before.hasSuffix("…"))
        XCTAssertTrue(clamped.after.hasSuffix("…"))

        XCTAssertNil(EditExemplarDiffSummary.summarize(original: "same text", edited: "same text"))
        XCTAssertNil(EditExemplarDiffSummary.summarize(original: "   ", edited: "non-empty"))
        XCTAssertNil(EditExemplarDiffSummary.summarize(original: "non-empty", edited: "\n"))
    }

    func testMemoryNoteEditLearnedPreservesCaseInNoveltyKeyAndIsReversible() {
        let idA = UUID()
        let noteA = MemoryNote.editLearned(EditExemplarActivation(
            eventID: idA,
            before: "Hello team.",
            after: "hello team",
            surfaceName: "Slack"
        ))
        let noteB = MemoryNote.editLearned(EditExemplarActivation(
            eventID: UUID(),
            before: "hello team.",
            after: "Hello team",
            surfaceName: "Slack"
        ))

        XCTAssertEqual(noteA.signal, .editLearned)
        XCTAssertTrue(noteA.isReversible)
        XCTAssertEqual(noteA.undoToken, idA.uuidString)
        XCTAssertEqual(noteA.surfaceName, "Slack")
        XCTAssertEqual(noteA.title, "Learned edit")
        XCTAssertEqual(noteA.detailText, "Applied from now on")
        XCTAssertEqual(noteA.accessibilityAnnouncement, "Learned edit: Hello team. to hello team.")
        XCTAssertTrue(noteA.noveltyKey.hasPrefix("editLearned:"))
        XCTAssertFalse(noteA.noveltyKey.contains("Hello team."))
        XCTAssertFalse(noteA.noveltyKey.contains("hello team"))
        XCTAssertNotEqual(noteA.noveltyKey, noteB.noveltyKey)
    }

    func testNoveltyLedgerRemoveAndSignalClearPreserveVoiceprint() throws {
        let suiteName = "Resonant.NoveltyLedger.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let ledger = MemoryWhisperNoveltyLedger(defaults: defaults)
        let editNote = MemoryNote.editLearned(EditExemplarActivation(
            eventID: UUID(),
            before: "I will",
            after: "I'll",
            surfaceName: "Slack"
        ))
        ledger.markShown(.voiceprint)
        ledger.markShown(editNote)
        XCTAssertFalse(ledger.canShow(.voiceprint))
        XCTAssertFalse(ledger.canShow(editNote))

        ledger.remove(editNote)
        XCTAssertTrue(ledger.canShow(editNote))

        ledger.markShown(editNote)
        ledger.removeAll(signal: .editLearned)
        XCTAssertTrue(ledger.canShow(editNote))
        XCTAssertFalse(ledger.canShow(.voiceprint))
    }

    // MARK: - PersonalizationMemoryStore exemplar activation & undo

    func testPerformRecordFeedbackEmitsEditExemplarAndSuppressesWhenWordOrHabitNotifies() async throws {
        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )

        // 1. Standalone phrasing edit fires onEditExemplarLearned once.
        let store = PersonalizationMemoryStore()
        var activations: [EditExemplarActivation] = []
        store.onEditExemplarLearned = { activations.append($0) }

        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, I will send the deck tomorrow.",
            editedText: "Hey team, I'll send the deck tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))

        XCTAssertEqual(activations.count, 1)
        let firstActivation = try XCTUnwrap(activations.first)
        XCTAssertEqual(firstActivation.before, "I will")
        XCTAssertEqual(firstActivation.after, "I'll")
        XCTAssertEqual(firstActivation.surfaceName, "Slack")

        // 2. When a word-learn notification already fired for the edit, suppress duplicate exemplar whisper.
        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "We met at resonant earlier today.",
            editedText: "we met at Resonant earlier today",
            rawTranscript: nil,
            corrections: [StoredCorrectionPair(spoken: "resonant", written: "Resonant", spokenIsRealWord: false)],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: true
        ))
        XCTAssertEqual(activations.count, 1)

        // 3. When a format habit activates in the same feedback call, suppress duplicate exemplar whisper.
        var habitActivations: [FormatHabitActivation] = []
        store.onFormatHabitActivated = { habitActivations.append($0) }

        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Please check our resonant deck tomorrow morning.",
            editedText: "please check our Resonant deck tomorrow morning",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))
        XCTAssertEqual(habitActivations.count, 1)
        XCTAssertEqual(activations.count, 1)
        XCTAssertEqual(store.snapshot(for: slackSurface).editExemplars.count, 3)
    }

    func testSuppressedWordCasingPreferenceBlocksMatchingExemplarsAcrossSnapshotDispatchReloadScopeAndRestore() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-CasingPrefUndo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let storeURL = tempDir.appendingPathComponent("Resonant.store")
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let store = PersonalizationMemoryStore()
        store.setup(store: dataStore)
        var habitActivations: [FormatHabitActivation] = []
        var exemplarActivations: [EditExemplarActivation] = []
        store.onFormatHabitActivated = { habitActivations.append($0) }
        store.onEditExemplarLearned = { exemplarActivations.append($0) }

        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )

        // 1. Seed one unrelated exemplar and two casing edits that activate `.wordCasing` "Resonant".
        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, I will send the deck tomorrow.",
            editedText: "Hey team, I'll send the deck tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))
        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "We met at resonant earlier today.",
            editedText: "we met at Resonant earlier today",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))
        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Please check our resonant deck tomorrow morning.",
            editedText: "please check our Resonant deck tomorrow morning",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))

        let activatedHabit = try XCTUnwrap(habitActivations.first)
        guard case .preference(let prefID, let category, let scopeKey, let preferredValue) = activatedHabit.kind else {
            return XCTFail("Expected preference activation for Resonant casing")
        }
        XCTAssertEqual(category, .wordCasing)
        XCTAssertEqual(scopeKey, FormatCorrectionClassifier.globalScope)
        XCTAssertEqual(preferredValue, "Resonant")

        let preUndoExemplars = store.snapshot(for: slackSurface).editExemplars
        XCTAssertEqual(preUndoExemplars.count, 3)

        // 2. Undoing the casing preference excludes matching exemplars from snapshot & live dispatch.
        let undone = await store.suppressFormatPreferenceConfirmingPersistence(id: prefID)
        XCTAssertTrue(undone)

        let postUndoExemplars = store.snapshot(for: slackSurface).editExemplars
        XCTAssertEqual(postUndoExemplars.map(\.edited), ["Hey team, I'll send the deck tomorrow."])
        XCTAssertEqual(
            store.filterActiveEditExemplars(preUndoExemplars, for: slackSurface).map(\.edited),
            ["Hey team, I'll send the deck tomorrow."]
        )

        let secretStore = WhisperTestSecretStore()
        let isolatedSettings = SettingsManager(keychainAccess: secretStore.keychainAccess)
        let prevHipaa = isolatedSettings.hipaaMode
        let prevAutoLearn = isolatedSettings.autoLearnVocabularyEnabled
        let prevCleanup = isolatedSettings.aiDictationCleanupEnabled
        let prevMode = isolatedSettings.aiProcessingMode
        let prevConsent = isolatedSettings.cloudPersonalizationExamplesEnabled
        defer {
            isolatedSettings.cloudPersonalizationExamplesEnabled = prevConsent
            isolatedSettings.aiProcessingMode = prevMode
            isolatedSettings.aiDictationCleanupEnabled = prevCleanup
            isolatedSettings.autoLearnVocabularyEnabled = prevAutoLearn
            isolatedSettings.hipaaMode = prevHipaa
        }
        isolatedSettings.hipaaMode = false
        isolatedSettings.autoLearnVocabularyEnabled = true
        isolatedSettings.aiDictationCleanupEnabled = true
        isolatedSettings.aiProcessingMode = AIProcessingMode.apple.rawValue
        isolatedSettings.cloudPersonalizationExamplesEnabled = false

        var dispatchedPrompt: String?
        let cleanupResult = await AIEngineService.cleanupDictation(
            transcript: "I will send the deck tomorrow.",
            contextHint: "Slack",
            dictionaryTerms: [],
            styleInstruction: nil,
            polishLevel: .clean,
            editExemplars: preUndoExemplars,
            cleanupProfile: .message,
            settings: isolatedSettings,
            dispatchAuthorizer: { _, _ in
                DirectCleanupDispatchInputs(
                    dictionaryTerms: [],
                    styleInstruction: nil,
                    editExemplars: store.filterActiveEditExemplars(preUndoExemplars, for: slackSurface)
                )
            },
            appleCompletionOverride: { _, user in
                dispatchedPrompt = user
                return "I'll send the deck tomorrow."
            }
        )
        XCTAssertEqual(cleanupResult?.text, "I'll send the deck tomorrow.")
        let promptText = try XCTUnwrap(dispatchedPrompt)
        XCTAssertTrue(promptText.contains("I'll send the deck tomorrow."))
        XCTAssertFalse(promptText.contains("Resonant"))

        // Additional matching casing edits while suppressed must not fire new exemplar whispers or enter snapshots.
        exemplarActivations.removeAll()
        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "We saw resonant at lunch.",
            editedText: "We saw Resonant at lunch.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))
        XCTAssertTrue(exemplarActivations.isEmpty)
        XCTAssertEqual(store.snapshot(for: slackSurface).editExemplars.map(\.edited), ["Hey team, I'll send the deck tomorrow."])

        // 3. Reloading from disk keeps the matching exemplars suppressed.
        let reloaded = PersonalizationMemoryStore()
        await reloaded.setupAsync(store: dataStore)
        XCTAssertEqual(reloaded.snapshot(for: slackSurface).editExemplars.map(\.edited), ["Hey team, I'll send the deck tomorrow."])
        XCTAssertEqual(
            reloaded.filterActiveEditExemplars(preUndoExemplars, for: slackSurface).map(\.edited),
            ["Hey team, I'll send the deck tomorrow."]
        )

        // 4. Explicit restoration re-enables matching exemplars immediately and across reload.
        await reloaded.setFormatPreferenceSuppressed(id: prefID, isSuppressed: false)
        XCTAssertTrue(reloaded.snapshot(for: slackSurface).editExemplars.contains { $0.edited.contains("Resonant") })
        XCTAssertEqual(reloaded.filterActiveEditExemplars(preUndoExemplars, for: slackSurface).count, 3)

        let afterRestoreReload = PersonalizationMemoryStore()
        await afterRestoreReload.setupAsync(store: dataStore)
        XCTAssertTrue(afterRestoreReload.snapshot(for: slackSurface).editExemplars.contains { $0.edited.contains("Resonant") })

        // 5. Suppression respects exact preferred casing (case-sensitive) and scope isolation.
        let exactStore = PersonalizationMemoryStore()
        let globalResonantKey = PersonalizationMemoryStore.formatPreferenceKey(
            category: .wordCasing,
            scopeKey: FormatCorrectionClassifier.globalScope,
            preferredValue: "Resonant"
        )
        exactStore.formatPreferencesByKey[globalResonantKey] = PersonalizationMemoryStore.FormatPreferenceRecord(
            id: UUID(),
            category: .wordCasing,
            scopeKey: FormatCorrectionClassifier.globalScope,
            preferredValue: "Resonant",
            positiveCount: 2,
            negativeCount: 0,
            confidence: 0.78,
            isSuppressed: true,
            suppressionReconciliationVersion: 1,
            createdAt: Date(),
            lastSeenAt: Date()
        )
        for (pasted, edited) in [
            ("We use resonant daily.", "We use Resonant daily."),
            ("We use resonant daily.", "We use RESONANT daily."),
            ("We use Resonant daily.", "We use resonant daily."),
        ] {
            await exactStore.recordFeedback(DictationFeedbackEvent(
                pastedText: pasted,
                editedText: edited,
                rawTranscript: nil,
                corrections: [],
                context: slackContext,
                capabilities: .correctionDerivedMutations,
                wasEdited: true,
                didEmitWordLearnNotification: false
            ))
        }
        let exactKept = Set(exactStore.snapshot(for: slackSurface).editExemplars.map(\.edited))
        XCTAssertEqual(exactKept, Set(["We use RESONANT daily.", "We use resonant daily."]))
        XCTAssertEqual(exactStore.formatPreferencesByKey[globalResonantKey]?.preferredValue, "Resonant")
        XCTAssertEqual(exactStore.formatPreferencesByKey[globalResonantKey]?.isSuppressed, true)

        let notesContext = CorrectionObservationContext(
            appName: "Notes",
            bundleId: "com.apple.Notes",
            windowTitle: "Notes",
            browserURL: nil,
            contextPacket: nil
        )
        let notesSurface = SurfaceClassifier.classify(
            appName: "Notes",
            bundleId: "com.apple.Notes",
            windowTitle: "Notes",
            browserURL: nil
        )
        let linearContext = CorrectionObservationContext(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Linear",
            browserURL: "https://linear.app/example-workspace/eng",
            contextPacket: nil
        )
        let linearSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Linear",
            browserURL: "https://linear.app/example-workspace/eng"
        )
        let githubContext = CorrectionObservationContext(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "GitHub",
            browserURL: "https://github.com/org/repo",
            contextPacket: nil
        )
        let githubSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "GitHub",
            browserURL: "https://github.com/org/repo"
        )

        let scopedStore = PersonalizationMemoryStore()
        let notesAcmeKey = PersonalizationMemoryStore.formatPreferenceKey(
            category: .wordCasing,
            scopeKey: "com.apple.notes",
            preferredValue: "Acme"
        )
        scopedStore.formatPreferencesByKey[notesAcmeKey] = PersonalizationMemoryStore.FormatPreferenceRecord(
            id: UUID(),
            category: .wordCasing,
            scopeKey: "com.apple.notes",
            preferredValue: "Acme",
            positiveCount: 2,
            negativeCount: 0,
            confidence: 0.78,
            isSuppressed: true,
            suppressionReconciliationVersion: 1,
            createdAt: Date(),
            lastSeenAt: Date()
        )
        let linearSiteKey = PersonalizationMemoryStore.formatPreferenceKey(
            category: .wordCasing,
            scopeKey: "linear.app",
            preferredValue: "Linear"
        )
        scopedStore.formatPreferencesByKey[linearSiteKey] = PersonalizationMemoryStore.FormatPreferenceRecord(
            id: UUID(),
            category: .wordCasing,
            scopeKey: "linear.app",
            preferredValue: "Linear",
            positiveCount: 2,
            negativeCount: 0,
            confidence: 0.78,
            isSuppressed: true,
            suppressionReconciliationVersion: 1,
            createdAt: Date(),
            lastSeenAt: Date()
        )
        for ctx in [notesContext, slackContext] {
            await scopedStore.recordFeedback(DictationFeedbackEvent(
                pastedText: "We met at acme today.",
                editedText: "We met at Acme today.",
                rawTranscript: nil,
                corrections: [],
                context: ctx,
                capabilities: .correctionDerivedMutations,
                wasEdited: true,
                didEmitWordLearnNotification: false
            ))
        }
        for ctx in [linearContext, githubContext] {
            await scopedStore.recordFeedback(DictationFeedbackEvent(
                pastedText: "Check linear board today.",
                editedText: "Check Linear board today.",
                rawTranscript: nil,
                corrections: [],
                context: ctx,
                capabilities: .correctionDerivedMutations,
                wasEdited: true,
                didEmitWordLearnNotification: false
            ))
        }
        XCTAssertTrue(scopedStore.snapshot(for: notesSurface).editExemplars.isEmpty)
        XCTAssertEqual(scopedStore.snapshot(for: slackSurface).editExemplars.map(\.edited), ["We met at Acme today."])
        XCTAssertTrue(scopedStore.snapshot(for: linearSurface).editExemplars.isEmpty)
        XCTAssertEqual(scopedStore.snapshot(for: githubSurface).editExemplars.map(\.edited), ["Check Linear board today."])

        let overrideStore = PersonalizationMemoryStore()
        overrideStore.formatPreferencesByKey[globalResonantKey] = PersonalizationMemoryStore.FormatPreferenceRecord(
            id: UUID(),
            category: .wordCasing,
            scopeKey: FormatCorrectionClassifier.globalScope,
            preferredValue: "Resonant",
            positiveCount: 2,
            negativeCount: 0,
            confidence: 0.78,
            isSuppressed: true,
            suppressionReconciliationVersion: 1,
            createdAt: Date(),
            lastSeenAt: Date()
        )
        let slackResonantKey = PersonalizationMemoryStore.formatPreferenceKey(
            category: .wordCasing,
            scopeKey: "com.tinyspeck.slackmacgap",
            preferredValue: "Resonant"
        )
        overrideStore.formatPreferencesByKey[slackResonantKey] = PersonalizationMemoryStore.FormatPreferenceRecord(
            id: UUID(),
            category: .wordCasing,
            scopeKey: "com.tinyspeck.slackmacgap",
            preferredValue: "Resonant",
            positiveCount: 1,
            negativeCount: 0,
            confidence: 0.50,
            isSuppressed: false,
            suppressionReconciliationVersion: 1,
            createdAt: Date(),
            lastSeenAt: Date()
        )
        for ctx in [slackContext, notesContext] {
            await overrideStore.recordFeedback(DictationFeedbackEvent(
                pastedText: "We use resonant daily.",
                editedText: "We use Resonant daily.",
                rawTranscript: nil,
                corrections: [],
                context: ctx,
                capabilities: .correctionDerivedMutations,
                wasEdited: true,
                didEmitWordLearnNotification: false
            ))
        }
        // Ineligible scoped preference below activation threshold cannot override global suppression.
        XCTAssertTrue(overrideStore.snapshot(for: slackSurface).editExemplars.isEmpty)
        XCTAssertTrue(overrideStore.snapshot(for: notesSurface).editExemplars.isEmpty)
        XCTAssertNil(overrideStore.formattingPreferences(for: slackSurface).learnedWordCasings["resonant"])
        XCTAssertNil(overrideStore.formattingPreferences(for: notesSurface).learnedWordCasings["resonant"])

        // Decayed scoped preference below confidence threshold also cannot override global suppression.
        overrideStore.formatPreferencesByKey[slackResonantKey]?.positiveCount = 2
        overrideStore.formatPreferencesByKey[slackResonantKey]?.negativeCount = 2
        overrideStore.formatPreferencesByKey[slackResonantKey]?.confidence = 0.20
        XCTAssertTrue(overrideStore.snapshot(for: slackSurface).editExemplars.isEmpty)
        XCTAssertNil(overrideStore.formattingPreferences(for: slackSurface).learnedWordCasings["resonant"])
        XCTAssertNil(overrideStore.formattingPreferences(for: notesSurface).learnedWordCasings["resonant"])

        // Promoting the scoped preference to formatter-eligible overrides global suppression on Slack only.
        overrideStore.formatPreferencesByKey[slackResonantKey]?.negativeCount = 0
        overrideStore.formatPreferencesByKey[slackResonantKey]?.confidence = 0.78
        XCTAssertEqual(overrideStore.snapshot(for: slackSurface).editExemplars.map(\.edited), ["We use Resonant daily."])
        XCTAssertTrue(overrideStore.snapshot(for: notesSurface).editExemplars.isEmpty)
        let slackCasings = overrideStore.formattingPreferences(for: slackSurface).learnedWordCasings
        let notesCasings = overrideStore.formattingPreferences(for: notesSurface).learnedWordCasings
        XCTAssertEqual(slackCasings["resonant"], "Resonant")
        XCTAssertNil(notesCasings["resonant"])
        XCTAssertEqual(
            LearnedCasingApplier.apply(slackCasings, to: "We use resonant daily."),
            "We use Resonant daily."
        )
        XCTAssertEqual(
            LearnedCasingApplier.apply(notesCasings, to: "We use resonant daily."),
            "We use resonant daily."
        )
        XCTAssertEqual(overrideStore.preferredWordCasing(for: "resonant", surface: slackSurface), "Resonant")
        XCTAssertNil(overrideStore.preferredWordCasing(for: "resonant", surface: notesSurface))
        XCTAssertNil(overrideStore.preferredWordCasing(for: "resonant"))

        // Reverse precedence: an eligible global casing preference applies on Slack,
        // while an explicit scoped suppression on Notes keeps Notes lowercase.
        let reverseStore = PersonalizationMemoryStore()
        reverseStore.formatPreferencesByKey[globalResonantKey] = PersonalizationMemoryStore.FormatPreferenceRecord(
            id: UUID(),
            category: .wordCasing,
            scopeKey: FormatCorrectionClassifier.globalScope,
            preferredValue: "Resonant",
            positiveCount: 2,
            negativeCount: 0,
            confidence: 0.78,
            isSuppressed: false,
            suppressionReconciliationVersion: 1,
            createdAt: Date(),
            lastSeenAt: Date()
        )
        let notesResonantKey = PersonalizationMemoryStore.formatPreferenceKey(
            category: .wordCasing,
            scopeKey: "com.apple.notes",
            preferredValue: "Resonant"
        )
        reverseStore.formatPreferencesByKey[notesResonantKey] = PersonalizationMemoryStore.FormatPreferenceRecord(
            id: UUID(),
            category: .wordCasing,
            scopeKey: "com.apple.notes",
            preferredValue: "Resonant",
            positiveCount: 2,
            negativeCount: 0,
            confidence: 0.78,
            isSuppressed: true,
            suppressionReconciliationVersion: 1,
            createdAt: Date(),
            lastSeenAt: Date()
        )
        let reverseSlackCasings = reverseStore.formattingPreferences(for: slackSurface).learnedWordCasings
        let reverseNotesCasings = reverseStore.formattingPreferences(for: notesSurface).learnedWordCasings
        XCTAssertEqual(
            LearnedCasingApplier.apply(reverseSlackCasings, to: "We use resonant daily."),
            "We use Resonant daily."
        )
        XCTAssertEqual(
            LearnedCasingApplier.apply(reverseNotesCasings, to: "We use resonant daily."),
            "We use resonant daily."
        )
    }

    func testFormatPreferenceSetupFailureFailsClosedAcrossSyncAndAsyncSetupAndRecovers() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-FormatPrefSetupFailClosed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let dataStore = DataStore(storeURLOverride: tempDir.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )

        let seeded = await dataStore.performBackgroundWrite { context in
            context.insert(LearnedFormatPreference(
                categoryRaw: FormatCorrectionCategory.wordCasing.rawValue,
                scopeKey: FormatCorrectionClassifier.globalScope,
                preferredValue: "Resonant",
                positiveCount: 3,
                confidence: 0.85,
                isSuppressed: true
            ))
            context.insert(DictationCorrectionEvent(
                appName: "Slack",
                bundleId: slackSurface.bundleId,
                surfaceKind: slackSurface.kind.rawValue,
                pastedTextPreview: "We met at resonant earlier today.",
                editedTextPreview: "We met at Resonant earlier today.",
                hadCorrection: true
            ))
            context.insert(DictationCorrectionEvent(
                appName: "Slack",
                bundleId: slackSurface.bundleId,
                surfaceKind: slackSurface.kind.rawValue,
                pastedTextPreview: "Hey team, I will send the deck tomorrow.",
                editedTextPreview: "Hey team, I'll send the deck tomorrow.",
                hadCorrection: true
            ))
            return true
        }
        XCTAssertEqual(seeded, true)

        let exemplarCandidate = DictationEditExemplar(
            original: "We met at resonant earlier today.",
            edited: "We met at Resonant earlier today."
        )

        struct InjectedFormatPreferenceFetchError: Error {}
        dataStore.preFetchHookForTesting = { operation in
            if operation == "personalization_memory_format_preferences_setup_async"
                || operation == "personalization_memory_format_preferences_setup" {
                throw InjectedFormatPreferenceFetchError()
            }
        }
        defer { dataStore.preFetchHookForTesting = nil }

        let memoryStore = PersonalizationMemoryStore()
        await memoryStore.setupAsync(store: dataStore)
        XCTAssertTrue(memoryStore.isFormatPreferenceSuppressionUnverified)
        XCTAssertTrue(memoryStore.snapshot(for: slackSurface).editExemplars.isEmpty)
        XCTAssertTrue(memoryStore.filterActiveEditExemplars([exemplarCandidate], for: slackSurface).isEmpty)
        XCTAssertTrue(memoryStore.formattingPreferences(for: slackSurface).learnedWordCasings.isEmpty)
        XCTAssertNil(memoryStore.preferredWordCasing(for: "resonant"))

        // Format edits observed while suppression state is unverified must not shadow persisted vetoes.
        for _ in 0..<2 {
            memoryStore.recordFormatCorrections(
                pasted: "we use resonant daily",
                edited: "we use Resonant daily",
                context: slackContext,
                capabilities: .correctionDerivedMutations
            )
        }
        await memoryStore.saveChanges()
        XCTAssertTrue(memoryStore.formatPreferencesByKey.isEmpty)

        // Sync setup must also fail closed when preference loading throws.
        memoryStore.setup(store: dataStore)
        XCTAssertTrue(memoryStore.isFormatPreferenceSuppressionUnverified)
        XCTAssertTrue(memoryStore.snapshot(for: slackSurface).editExemplars.isEmpty)
        XCTAssertTrue(memoryStore.filterActiveEditExemplars([exemplarCandidate], for: slackSurface).isEmpty)
        XCTAssertTrue(memoryStore.formattingPreferences(for: slackSurface).learnedWordCasings.isEmpty)

        // Recovery clears unverified gating while keeping the persisted suppressed casing excluded.
        dataStore.preFetchHookForTesting = nil
        await memoryStore.setupAsync(store: dataStore)
        XCTAssertFalse(memoryStore.isFormatPreferenceSuppressionUnverified)
        XCTAssertEqual(
            memoryStore.snapshot(for: slackSurface).editExemplars.map(\.edited),
            ["Hey team, I'll send the deck tomorrow."]
        )
        XCTAssertTrue(memoryStore.filterActiveEditExemplars([exemplarCandidate], for: slackSurface).isEmpty)
        XCTAssertNil(memoryStore.preferredWordCasing(for: "resonant"))

        memoryStore.setup(store: dataStore)
        XCTAssertFalse(memoryStore.isFormatPreferenceSuppressionUnverified)
        XCTAssertEqual(
            memoryStore.snapshot(for: slackSurface).editExemplars.map(\.edited),
            ["Hey team, I'll send the deck tomorrow."]
        )
        XCTAssertTrue(memoryStore.filterActiveEditExemplars([exemplarCandidate], for: slackSurface).isEmpty)
    }

    func testUndoLearnedEditExemplarRemovesMemoryAndDeletesPersistedEvent() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-EditExemplarUndo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let dataStore = DataStore(storeURLOverride: tempDir.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let store = PersonalizationMemoryStore()
        store.setup(store: dataStore)

        var activations: [EditExemplarActivation] = []
        store.onEditExemplarLearned = { activations.append($0) }

        let context = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )

        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, I will send the deck tomorrow.",
            editedText: "Hey team, I'll send the deck tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: context,
            capabilities: .correctionDerivedMutations,
            wasEdited: true
        ))

        let activation = try XCTUnwrap(activations.first)
        XCTAssertEqual(store.snapshot(for: surface).editExemplars.count, 1)
        XCTAssertEqual(dataStore.fetch(FetchDescriptor<DictationCorrectionEvent>()).count, 1)

        let undone = await store.undoLearnedEditExemplar(eventID: activation.eventID)
        XCTAssertTrue(undone)
        XCTAssertTrue(store.snapshot(for: surface).editExemplars.isEmpty)
        XCTAssertTrue(dataStore.fetch(FetchDescriptor<DictationCorrectionEvent>()).isEmpty)

        // Missing or failed DB deletion returns false and does not claim Undo succeeded.
        let missingUndone = await store.undoLearnedEditExemplar(eventID: UUID())
        XCTAssertFalse(missingUndone)
    }

    func testFilterModeDefersExemplarNotificationUntilApprovedAndSkipsRejectedOrUnpersisted() async throws {
        let context = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )

        // Unsetup DataStore fails persistence and must roll back exemplar without notifying.
        let brokenTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-UnreadyStore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: brokenTemp, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: brokenTemp)
            } catch {}
        }
        let unreadyDataStore = DataStore(storeURLOverride: brokenTemp.appendingPathComponent("Missing.store"))
        let failingStore = PersonalizationMemoryStore()
        failingStore.setup(store: unreadyDataStore)
        var failingActivations: [EditExemplarActivation] = []
        failingStore.onEditExemplarLearned = { failingActivations.append($0) }
        await failingStore.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, I will send the deck tomorrow.",
            editedText: "Hey team, I'll send the deck tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: context,
            capabilities: .correctionDerivedMutations,
            wasEdited: true
        ))
        XCTAssertTrue(failingActivations.isEmpty)
        XCTAssertTrue(failingStore.snapshot(for: surface).editExemplars.isEmpty)

        // In filter mode, notifications wait until the review model approves the exemplar.
        let store = PersonalizationMemoryStore()
        store.exemplarReviewMode = { .filter }
        var activations: [EditExemplarActivation] = []
        store.onEditExemplarLearned = { activations.append($0) }

        var nextCategory: JevExemplarReview.Category = .recognition
        var holdReview = true
        var reviewGate: CheckedContinuation<Void, Never>?
        var reviewCalls = 0
        defer {
            reviewGate?.resume()
            reviewGate = nil
        }
        store.exemplarReviewer = { _, _ in
            let (chosen, shouldHold) = await MainActor.run {
                reviewCalls += 1
                return (nextCategory, holdReview)
            }
            if shouldHold {
                await withCheckedContinuation { continuation in
                    Task { @MainActor in
                        reviewGate = continuation
                    }
                }
            }
            return JevExemplarReview(
                policyVersion: JevExemplarReview.currentPolicyVersion,
                model: "test-model",
                category: chosen,
                confidence: 0.96,
                meaningPreserved: 0.98,
                reusableStyle: 0.97
            )
        }

        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, I will send the deck tomorrow.",
            editedText: "Hey team, I'll send the deck tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: context,
            capabilities: .correctionDerivedMutations,
            wasEdited: true
        ))
        XCTAssertTrue(activations.isEmpty, "filter mode must not notify before review resolves")
        for _ in 0..<200 where reviewGate == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(reviewGate, "expected review callback to suspend at gate")
        XCTAssertTrue(activations.isEmpty)
        reviewGate?.resume()
        reviewGate = nil
        for _ in 0..<200 where reviewCalls < 1 || !store.exemplarReviewTasks.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(reviewCalls, 1)
        XCTAssertTrue(store.exemplarReviewTasks.isEmpty)
        XCTAssertTrue(activations.isEmpty, "rejected exemplar must not notify")
        XCTAssertTrue(store.pendingFilteredExemplarNotices.isEmpty)

        nextCategory = .phrasing
        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Please let me know once it ships.",
            editedText: "Let me know once it ships.",
            rawTranscript: nil,
            corrections: [],
            context: context,
            capabilities: .correctionDerivedMutations,
            wasEdited: true
        ))
        XCTAssertTrue(activations.isEmpty, "filter mode must still hold approved notice while gated")
        for _ in 0..<200 where reviewGate == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(reviewGate, "expected second review callback to suspend at gate")
        XCTAssertTrue(activations.isEmpty)
        reviewGate?.resume()
        reviewGate = nil
        for _ in 0..<200 where reviewCalls < 2 || !store.exemplarReviewTasks.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(reviewCalls, 2)
        XCTAssertTrue(store.exemplarReviewTasks.isEmpty)
        XCTAssertEqual(activations.count, 1)
        XCTAssertTrue(store.pendingFilteredExemplarNotices.isEmpty)

        // Un-gated fast approved review completing before or during saveChanges() still notifies once.
        holdReview = false
        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "We will update the onboarding checklist soon.",
            editedText: "we'll update the onboarding checklist soon",
            rawTranscript: nil,
            corrections: [],
            context: context,
            capabilities: .correctionDerivedMutations,
            wasEdited: true
        ))
        for _ in 0..<200 where reviewCalls < 3 || !store.exemplarReviewTasks.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(reviewCalls, 3)
        XCTAssertTrue(store.exemplarReviewTasks.isEmpty)
        XCTAssertEqual(activations.count, 2)
        XCTAssertTrue(store.pendingFilteredExemplarNotices.isEmpty)
    }

    func testAsyncUndoCoordinatorDoesNotShowUndoneWhenPersistenceFails() async throws {
        let notch = NotchCoordinator()
        var undoCalls = 0
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .bottomPill },
            promptDuration: 5.0,
            feedbackDuration: 5.0,
            whispers: MemoryWhisperHooks(onUndoMemoryAsync: { _, _ in
                undoCalls += 1
                return false
            })
        )
        coordinator.start()
        defer { coordinator.teardown() }

        XCTAssertTrue(coordinator.enqueueMemory(.editLearned(EditExemplarActivation(
            eventID: UUID(),
            before: "I will",
            after: "I'll",
            surfaceName: "Slack"
        ))))
        let active = try XCTUnwrap(coordinator.activePrompt)
        notch.triggerLearningPromptAction(.undo, for: active.id)
        for _ in 0..<200 where undoCalls < 1 || coordinator.activePrompt != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(undoCalls, 1)
        XCTAssertNil(coordinator.activePrompt)
        XCTAssertNil(notch.activeLearningPrompt)
        if let absorption = notch.learningWhisperAbsorption {
            XCTAssertEqual(absorption.prompt.id, active.id)
            XCTAssertFalse(absorption.pulses)
            XCTAssertNil(absorption.pulseStartsAt)
            XCTAssertNotEqual(absorption.prompt.feedback, .undone(label: "Undone"))
        }
        for _ in 0..<200 where notch.learningWhisperAbsorption != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(notch.learningWhisperAbsorption)
    }

    // MARK: - Glass Pill duration, routing, and HIPAA gate

    func testGlassPillPassiveDurationAndCaretRoutingIncludeEditLearned() {
        XCTAssertEqual(WordLearningPrompt.passiveWhisperDuration, 2.8, accuracy: 0.0001)
        XCTAssertEqual(WordLearningPrompt.glassPillPassiveDuration, 4.2, accuracy: 0.0001)

        let editPrompt = WordLearningPrompt(kind: .memory(.editLearned(EditExemplarActivation(
            eventID: UUID(),
            before: "I will",
            after: "I'll",
            surfaceName: "Slack"
        ))))
        let caret = CGRect(x: 600, y: 400, width: 2, height: 18)
        let screens = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        let routed = MemoryWhisperCaretRouting.resolve(
            prompt: editPrompt,
            base: .glassCircle,
            isGlassLayout: true,
            caretRect: caret,
            caretAge: 0.5,
            screenFrames: screens
        )
        XCTAssertEqual(routed, .caret)
    }

    func testAppStateKeepsGlassPillWhispersOnPillAndRespectsHipaaMode() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-GlassPillWhisper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let settings = SettingsManager.shared
        let prevLabs = settings.labsAllIndicatorsEnabled
        let prevStyle = settings.dictationIndicatorStyle
        let prevLayout = settings.bottomPillLayout
        let prevCircle = settings.glassCircleEnabled
        let prevHipaa = settings.hipaaMode
        let prevAutoLearn = settings.autoLearnVocabularyEnabled
        let prevCleanupEnabled = settings.aiDictationCleanupEnabled
        let prevAIMode = settings.aiProcessingMode
        let prevLocalEndpoint = settings.localAIEndpointURL
        let prevPolishChat = settings.polishLevelChat
        let prevPolishEmail = settings.polishLevelEmail
        let prevPolishOther = settings.polishLevelOther
        defer {
            settings.polishLevelOther = prevPolishOther
            settings.polishLevelEmail = prevPolishEmail
            settings.polishLevelChat = prevPolishChat
            settings.localAIEndpointURL = prevLocalEndpoint
            settings.aiProcessingMode = prevAIMode
            settings.aiDictationCleanupEnabled = prevCleanupEnabled
            settings.autoLearnVocabularyEnabled = prevAutoLearn
            settings.hipaaMode = prevHipaa
            settings.glassCircleEnabled = prevCircle
            settings.bottomPillLayout = prevLayout
            settings.dictationIndicatorStyle = prevStyle
            settings.labsAllIndicatorsEnabled = prevLabs
        }

        settings.labsAllIndicatorsEnabled = true
        settings.dictationIndicatorStyle = .bottomPill
        settings.bottomPillLayout = .glass
        settings.glassCircleEnabled = false
        settings.hipaaMode = false
        settings.autoLearnVocabularyEnabled = true
        settings.aiDictationCleanupEnabled = true
        settings.localAIEndpointURL = LocalAIProviderPreset.ollama.defaultEndpointURL
        settings.polishLevelChat = .clean
        settings.polishLevelEmail = .clean
        settings.polishLevelOther = .clean
        settings.aiProcessingMode = AIProcessingMode.localAI.rawValue

        let dataStore = DataStore(storeURLOverride: tempDir.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: ModelRegistry(
                adapters: [],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: tempDir),
            archiveWriter: ArchiveWriter(appSupportRoot: tempDir),
            recoveryStore: RecoveryStore(rootURL: tempDir)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        appState.configureMemoryWhispers()
        let ledgerSuiteName = "Resonant.EditExemplarWhisperTests.\(UUID().uuidString)"
        let ledgerDefaults = try XCTUnwrap(UserDefaults(suiteName: ledgerSuiteName))
        defer { ledgerDefaults.removePersistentDomain(forName: ledgerSuiteName) }
        appState.wordLearningPromptCoordinator.whispers.noveltyLedger = MemoryWhisperNoveltyLedger(defaults: ledgerDefaults)
        appState.wordLearningPromptCoordinator.start()
        defer {
            appState.wordLearningPromptCoordinator.teardown()
            appState.shutdown()
        }

        // Glass Pill stays on `.bottomPill` even when a fresh caret exists, and uses the 4.2 s duration.
        appState.memoryWhispers.caret = (rect: CGRect(x: 600, y: 400, width: 2, height: 18), capturedAt: Date())
        appState.whisperEditExemplarLearned(EditExemplarActivation(
            eventID: UUID(),
            before: "I will send",
            after: "I'll send",
            surfaceName: "Slack"
        ))
        let presented = try XCTUnwrap(appState.wordLearningPromptCoordinator.activePrompt)
        XCTAssertEqual(presented.duration, WordLearningPrompt.glassPillPassiveDuration, accuracy: 0.0001)
        XCTAssertEqual(appState.notchCoordinator.learningPromptSurface, .bottomPill)
        XCTAssertTrue(appState.notchCoordinator.showsLearningPromptInBottomPill)
        appState.notchCoordinator.triggerLearningPromptAction(.dismiss(reason: .preempted), for: presented.id)

        // HIPAA mode automatically dismisses live and queued whispers without manual dismissal.
        let secondActivator = EditExemplarActivation(
            eventID: UUID(),
            before: "We will go",
            after: "We'll go",
            surfaceName: "Slack"
        )
        appState.whisperEditExemplarLearned(secondActivator)
        _ = try XCTUnwrap(appState.wordLearningPromptCoordinator.activePrompt)
        XCTAssertTrue(appState.wordLearningPromptCoordinator.enqueueMemory(.editLearned(EditExemplarActivation(
            eventID: UUID(),
            before: "Please check",
            after: "Check",
            surfaceName: "Slack"
        ))))
        XCTAssertEqual(appState.wordLearningPromptCoordinator.pendingCountForTesting, 1)
        settings.hipaaMode = true
        for _ in 0..<40 where appState.wordLearningPromptCoordinator.activePrompt != nil
            || appState.wordLearningPromptCoordinator.pendingCountForTesting > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(appState.wordLearningPromptCoordinator.activePrompt)
        XCTAssertEqual(appState.wordLearningPromptCoordinator.pendingCountForTesting, 0)
        XCTAssertNil(appState.notchCoordinator.activeLearningPrompt)

        appState.whisperAutoLearned(spoken: "kuber netes", written: "Kubernetes")
        appState.whisperEditExemplarLearned(EditExemplarActivation(
            eventID: UUID(),
            before: "I will send",
            after: "I'll send",
            surfaceName: "Slack"
        ))
        XCTAssertNil(appState.wordLearningPromptCoordinator.activePrompt)
    }

    func testHipaaGateRejectsSynchronousUndoAndClearsQueuedWhispers() throws {
        let notch = NotchCoordinator()
        var hipaaEnabled = false
        var undoCalls = 0
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .bottomPill },
            promptDuration: 5.0,
            feedbackDuration: 0.05,
            whispers: MemoryWhisperHooks(
                onUndoMemoryAsync: { _, _ in
                    undoCalls += 1
                    return true
                },
                onUndoAutoLearnedAsync: { _, _ in
                    undoCalls += 1
                    return true
                },
                canPresent: { !hipaaEnabled }
            )
        )
        coordinator.start()
        defer { coordinator.teardown() }

        XCTAssertTrue(coordinator.enqueueAutoLearned(spoken: "kuber netes", written: "Kubernetes"))
        let active = try XCTUnwrap(coordinator.activePrompt)
        XCTAssertTrue(coordinator.enqueueMemory(.editLearned(EditExemplarActivation(
            eventID: UUID(),
            before: "I will",
            after: "I'll",
            surfaceName: "Slack"
        ))))
        XCTAssertEqual(coordinator.pendingCountForTesting, 1)

        // Flipping HIPAA gate rejects an immediate synchronous .undo before observation ticks run.
        hipaaEnabled = true
        notch.triggerLearningPromptAction(.undo, for: active.id)
        XCTAssertEqual(undoCalls, 0)
        XCTAssertNil(coordinator.activePrompt)
        XCTAssertEqual(coordinator.pendingCountForTesting, 0)
        XCTAssertNil(notch.activeLearningPrompt)
    }

    func testAutoLearnedUndoConfirmsPersistenceAndRollsBackOnFailure() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-AutoLearnUndo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        // Failed background save on a ready DataStore must roll back suppression and return false.
        let failingDataStore = DataStore(storeURLOverride: tempDir.appendingPathComponent("FailingSave.store"))
        await failingDataStore.setup()
        XCTAssertTrue(failingDataStore.isReady)
        let brokenStore = DictionaryStore()
        await brokenStore.setupAsync(store: failingDataStore)
        brokenStore.recordAutoCorrection(spoken: "kuber netes", written: "Kubernetes", spokenIsRealWord: false)
        brokenStore.recordAutoCorrection(spoken: "kuber netes", written: "Kubernetes", spokenIsRealWord: false)
        await brokenStore.saveChanges()
        let seededEntry = try XCTUnwrap(brokenStore.allWords.first(where: { $0.spoken == "kuber netes" }))
        XCTAssertFalse(seededEntry.isSuppressed)
        XCTAssertFalse(brokenStore.dirtyWordIDs.contains(seededEntry.id))

        struct InjectedDictionarySaveError: Error {}
        failingDataStore.preSaveHookForTesting = { operation in
            if operation == "background_write_save" {
                throw InjectedDictionarySaveError()
            }
        }
        defer { failingDataStore.preSaveHookForTesting = nil }

        let k8sPair = WordLearningPair(spoken: "kuber netes", written: "Kubernetes")
        let failedUndo = await brokenStore.suppressAutoLearnedConfirmingPersistence(pairs: [k8sPair])
        XCTAssertFalse(failedUndo)
        let rolledBackEntry = try XCTUnwrap(brokenStore.allWords.first(where: { $0.spoken == "kuber netes" }))
        XCTAssertFalse(rolledBackEntry.isSuppressed)
        XCTAssertFalse(brokenStore.dirtyWordIDs.contains(rolledBackEntry.id))

        // Initialized DataStore persists suppression, preserves manual entries, and drives coordinator feedback.
        let readyDataStore = DataStore(storeURLOverride: tempDir.appendingPathComponent("Ready.store"))
        await readyDataStore.setup()
        XCTAssertTrue(readyDataStore.isReady)
        let readyStore = DictionaryStore()
        readyStore.setup(store: readyDataStore)
        readyStore.add(spoken: "manual term", written: "ManualTerm")
        readyStore.recordAutoCorrection(spoken: "grafanna", written: "Grafana", spokenIsRealWord: false)
        readyStore.recordAutoCorrection(spoken: "grafanna", written: "Grafana", spokenIsRealWord: false)
        await readyStore.saveChanges()

        let manualUndone = await readyStore.suppressAutoLearnedConfirmingPersistence(pairs: [
            WordLearningPair(spoken: "manual term", written: "ManualTerm")
        ])
        XCTAssertFalse(manualUndone)

        let notch = NotchCoordinator()
        var shouldSucceed = false
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .bottomPill },
            promptDuration: 5.0,
            feedbackDuration: 5.0,
            whispers: MemoryWhisperHooks(
                onUndoAutoLearnedAsync: { pairs, _ in
                    guard shouldSucceed else { return false }
                    return await readyStore.suppressAutoLearnedConfirmingPersistence(pairs: pairs)
                }
            )
        )
        coordinator.start()
        defer { coordinator.teardown() }

        XCTAssertTrue(coordinator.enqueueAutoLearned(spoken: "grafanna", written: "Grafana"))
        let failPrompt = try XCTUnwrap(coordinator.activePrompt)
        notch.triggerLearningPromptAction(.undo, for: failPrompt.id)
        for _ in 0..<200 where coordinator.activePrompt != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(coordinator.activePrompt)
        XCTAssertNil(notch.activeLearningPrompt)
        if let absorption = notch.learningWhisperAbsorption {
            XCTAssertEqual(absorption.prompt.id, failPrompt.id)
            XCTAssertFalse(absorption.pulses)
            XCTAssertNil(absorption.pulseStartsAt)
            XCTAssertNotEqual(absorption.prompt.feedback, .undone(label: "Undone"))
        }
        for _ in 0..<200 where notch.learningWhisperAbsorption != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(notch.learningWhisperAbsorption)

        shouldSucceed = true
        XCTAssertTrue(coordinator.enqueueAutoLearned(spoken: "grafanna", written: "Grafana"))
        let passPrompt = try XCTUnwrap(coordinator.activePrompt)
        notch.triggerLearningPromptAction(.undo, for: passPrompt.id)
        for _ in 0..<200 where coordinator.activePrompt?.feedback != .undone(label: "Undone") {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(coordinator.activePrompt?.feedback, .undone(label: "Undone"))
        let persistedEntry = try XCTUnwrap(readyStore.allWords.first(where: { $0.spoken == "grafanna" }))
        XCTAssertTrue(persistedEntry.isSuppressed)
        XCTAssertFalse(readyStore.dirtyWordIDs.contains(persistedEntry.id))
    }

    func testFormatHabitActivationPreservesDisplaySurfaceCasing() async throws {
        let store = PersonalizationMemoryStore()
        var habits: [FormatHabitActivation] = []
        store.onFormatHabitActivated = { habits.append($0) }

        let context = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        for index in 0..<3 {
            await store.recordStyleTransition(StyleTransitionFeedbackRequest(
                pastedText: "Message \(index)",
                editedText: "message \(index)",
                context: context,
                capabilities: .correctionDerivedMutations,
                appliedStylePolicy: .none
            ))
        }

        let styleHabit = try XCTUnwrap(habits.first {
            if case .stylePolicy = $0.kind { return true }
            return false
        })
        guard case .stylePolicy(_, let surfaceName, _) = styleHabit.kind else {
            return XCTFail("Expected stylePolicy habit")
        }
        XCTAssertEqual(surfaceName, "Slack")
    }

    func testEditExemplarWhisperSanitizesSensitiveSummaryAndRejectsPiiOnlySwaps() async throws {
        let context = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        let store = PersonalizationMemoryStore()
        var activations: [EditExemplarActivation] = []
        store.onEditExemplarLearned = { activations.append($0) }

        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Please email alice@example.com today.",
            editedText: "please email alice@example.com today",
            rawTranscript: nil,
            corrections: [],
            context: context,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))
        let sanitized = try XCTUnwrap(activations.first)
        XCTAssertFalse(sanitized.before.contains("alice@example.com"))
        XCTAssertFalse(sanitized.after.contains("alice@example.com"))

        activations.removeAll()
        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Email alice@example.com about the report today.",
            editedText: "Email bob@example.org about the report today.",
            rawTranscript: nil,
            corrections: [],
            context: context,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))
        XCTAssertTrue(activations.isEmpty)
    }

    func testAutoLearnedUndoRequiresExactWrittenMatchAndAtomicBatch() async throws {
        let store = DictionaryStore()
        store.recordAutoCorrection(spoken: "grafanna", written: "Grafana", spokenIsRealWord: false)
        store.recordAutoCorrection(spoken: "grafanna", written: "Grafana", spokenIsRealWord: false)
        store.recordAutoCorrection(spoken: "kuber netes", written: "Kubernetes", spokenIsRealWord: false)
        store.recordAutoCorrection(spoken: "kuber netes", written: "Kubernetes", spokenIsRealWord: false)

        // Overwriting the spoken key with a newer written replacement invalidates stale Undo.
        store.recordAutoCorrection(spoken: "grafanna", written: "GrafanaCloud", spokenIsRealWord: false)
        store.recordAutoCorrection(spoken: "grafanna", written: "GrafanaCloud", spokenIsRealWord: false)

        let staleSingle = await store.suppressAutoLearnedConfirmingPersistence(pairs: [
            WordLearningPair(spoken: "grafanna", written: "Grafana")
        ])
        XCTAssertFalse(staleSingle)
        let currentGrafana = try XCTUnwrap(store.allWords.first(where: { $0.spoken == "grafanna" }))
        XCTAssertEqual(currentGrafana.written, "GrafanaCloud")
        XCTAssertFalse(currentGrafana.isSuppressed)

        // Partially matching batch must fail atomically without suppressing the matching neighbor.
        let partialBatch = await store.suppressAutoLearnedConfirmingPersistence(pairs: [
            WordLearningPair(spoken: "kuber netes", written: "Kubernetes"),
            WordLearningPair(spoken: "grafanna", written: "Grafana")
        ])
        XCTAssertFalse(partialBatch)
        let k8sEntry = try XCTUnwrap(store.allWords.first(where: { $0.spoken == "kuber netes" }))
        XCTAssertFalse(k8sEntry.isSuppressed)
        XCTAssertFalse(currentGrafana.isSuppressed)
    }

    func testPersonalizationResetInvalidatesInFlightCaretWhisperLookup() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-CaretResetRace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let settings = SettingsManager.shared
        let prevLabs = settings.labsAllIndicatorsEnabled
        let prevStyle = settings.dictationIndicatorStyle
        let prevLayout = settings.bottomPillLayout
        let prevCircle = settings.glassCircleEnabled
        let prevHipaa = settings.hipaaMode
        let prevAutoLearn = settings.autoLearnVocabularyEnabled
        let prevCleanupEnabled = settings.aiDictationCleanupEnabled
        let prevAIMode = settings.aiProcessingMode
        let prevLocalEndpoint = settings.localAIEndpointURL
        let prevPolishChat = settings.polishLevelChat
        let prevPolishEmail = settings.polishLevelEmail
        let prevPolishOther = settings.polishLevelOther
        defer {
            settings.polishLevelOther = prevPolishOther
            settings.polishLevelEmail = prevPolishEmail
            settings.polishLevelChat = prevPolishChat
            settings.localAIEndpointURL = prevLocalEndpoint
            settings.aiProcessingMode = prevAIMode
            settings.aiDictationCleanupEnabled = prevCleanupEnabled
            settings.autoLearnVocabularyEnabled = prevAutoLearn
            settings.hipaaMode = prevHipaa
            settings.glassCircleEnabled = prevCircle
            settings.bottomPillLayout = prevLayout
            settings.dictationIndicatorStyle = prevStyle
            settings.labsAllIndicatorsEnabled = prevLabs
        }

        settings.labsAllIndicatorsEnabled = true
        settings.dictationIndicatorStyle = .bottomPill
        settings.bottomPillLayout = .glass
        settings.glassCircleEnabled = true
        settings.hipaaMode = false
        settings.autoLearnVocabularyEnabled = true
        settings.aiDictationCleanupEnabled = true
        settings.localAIEndpointURL = LocalAIProviderPreset.ollama.defaultEndpointURL
        settings.polishLevelChat = .clean
        settings.polishLevelEmail = .clean
        settings.polishLevelOther = .clean
        settings.aiProcessingMode = AIProcessingMode.localAI.rawValue

        let dataStore = DataStore(storeURLOverride: tempDir.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: ModelRegistry(
                adapters: [],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: tempDir),
            archiveWriter: ArchiveWriter(appSupportRoot: tempDir),
            recoveryStore: RecoveryStore(rootURL: tempDir)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        appState.configureMemoryWhispers()
        let ledgerSuiteName = "Resonant.CaretResetTests.\(UUID().uuidString)"
        let ledgerDefaults = try XCTUnwrap(UserDefaults(suiteName: ledgerSuiteName))
        defer { ledgerDefaults.removePersistentDomain(forName: ledgerSuiteName) }
        let ledger = MemoryWhisperNoveltyLedger(defaults: ledgerDefaults)
        appState.wordLearningPromptCoordinator.whispers.noveltyLedger = ledger
        appState.wordLearningPromptCoordinator.start()
        defer {
            appState.wordLearningPromptCoordinator.teardown()
            appState.shutdown()
        }

        var caretGate: CheckedContinuation<CGRect?, Never>?
        defer {
            caretGate?.resume(returning: nil)
            caretGate = nil
        }
        appState.memoryWhispers.caretReader = { _ in
            await withCheckedContinuation { continuation in
                Task { @MainActor in
                    caretGate = continuation
                }
            }
        }

        let activation = EditExemplarActivation(
            eventID: UUID(),
            before: "I will send",
            after: "I'll send",
            surfaceName: "Slack"
        )
        appState.whisperEditExemplarLearned(activation)
        for _ in 0..<200 where caretGate == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(caretGate, "expected detached caret lookup to suspend at continuation")

        appState.personalizationMemoryStore.onPersonalizationMemoryCleared?()
        caretGate?.resume(returning: CGRect(x: 600, y: 400, width: 2, height: 18))
        caretGate = nil

        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(appState.wordLearningPromptCoordinator.activePrompt)
        XCTAssertEqual(appState.wordLearningPromptCoordinator.pendingCountForTesting, 0)
        XCTAssertNil(appState.memoryWhispers.caret)
        XCTAssertTrue(ledger.canShow(.editLearned(activation)))
    }

    func testUndoneDictionaryWordExcludesMatchingCleanupExemplarBeforeAndAfterRelaunch() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-UndoExemplarRelaunch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let storeURL = tempDir.appendingPathComponent("Resonant.store")
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let dictionaryStore = DictionaryStore()
        dictionaryStore.setup(store: dataStore)
        let memoryStore = PersonalizationMemoryStore()
        memoryStore.setup(store: dataStore)
        memoryStore.dictionaryPairSuppressionProvider = { [weak dictionaryStore] spoken, written in
            dictionaryStore?.hasSuppressedMapping(spoken: spoken, written: written) ?? false
        }

        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )

        XCTAssertTrue(dictionaryStore.recordAutoCorrection(
            spoken: "resonant",
            written: "Resonant",
            spokenIsRealWord: false,
            writtenIsProperNoun: true
        ))
        await memoryStore.recordFeedback(DictationFeedbackEvent(
            pastedText: "We met at resonant earlier today.",
            editedText: "we met at Resonant earlier today",
            rawTranscript: nil,
            corrections: [StoredCorrectionPair(spoken: "resonant", written: "Resonant", spokenIsRealWord: false)],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: true
        ))
        await memoryStore.recordFeedback(DictationFeedbackEvent(
            pastedText: "We picked resonant, then shipped.",
            editedText: "we picked Resonant, then shipped!",
            rawTranscript: nil,
            corrections: [StoredCorrectionPair(spoken: "resonant,", written: "Resonant,", spokenIsRealWord: false)],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: true
        ))
        await memoryStore.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, I will send it tomorrow.",
            editedText: "Hey team, I'll send it tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))
        XCTAssertEqual(memoryStore.snapshot(for: slackSurface).editExemplars.count, 3)

        let undone = await dictionaryStore.suppressAutoLearnedConfirmingPersistence(pairs: [
            WordLearningPair(spoken: "resonant", written: "Resonant")
        ])
        XCTAssertTrue(undone)

        let afterUndo = memoryStore.snapshot(for: slackSurface).editExemplars
        XCTAssertEqual(afterUndo.count, 1)
        XCTAssertEqual(afterUndo.first?.edited, "Hey team, I'll send it tomorrow.")

        // Fresh stores loading from disk after relaunch must keep excluding the suppressed mapping.
        let relaunchedDictionary = DictionaryStore()
        relaunchedDictionary.setup(store: dataStore)
        let relaunchedMemory = PersonalizationMemoryStore()
        relaunchedMemory.setup(store: dataStore)
        relaunchedMemory.dictionaryPairSuppressionProvider = { [weak relaunchedDictionary] spoken, written in
            relaunchedDictionary?.hasSuppressedMapping(spoken: spoken, written: written) ?? false
        }

        let afterRelaunch = relaunchedMemory.snapshot(for: slackSurface).editExemplars
        XCTAssertEqual(afterRelaunch.count, 1)
        XCTAssertEqual(afterRelaunch.first?.edited, "Hey team, I'll send it tomorrow.")
    }

    func testPersonalizationResetCancelsPendingCorrectionObservationBeforeClearing() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-ResetObserverDrain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let settings = SettingsManager.shared
        let prevHipaa = settings.hipaaMode
        let prevAutoLearn = settings.autoLearnVocabularyEnabled
        defer {
            settings.hipaaMode = prevHipaa
            settings.autoLearnVocabularyEnabled = prevAutoLearn
        }
        settings.hipaaMode = false
        settings.autoLearnVocabularyEnabled = true

        let dataStore = DataStore(storeURLOverride: tempDir.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: ModelRegistry(
                adapters: [],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: tempDir),
            archiveWriter: ArchiveWriter(appSupportRoot: tempDir),
            recoveryStore: RecoveryStore(rootURL: tempDir)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        appState.personalizationMemoryStore.setup(store: dataStore)
        appState.configureMemoryWhispers()
        appState.wordLearningPromptCoordinator.start()
        defer {
            appState.wordLearningPromptCoordinator.teardown()
            appState.shutdown()
        }

        let fingerprint = ContextTargetFingerprint(
            role: "AXTextArea",
            subrole: "AXStandardTextArea",
            isSensitiveInput: false,
            identifierToken: "field-id",
            titleToken: "title-token",
            descriptionToken: "description-token",
            placeholderToken: "placeholder-token",
            helpToken: "help-token",
            frameBucket: "1:2:3:4",
            selectedRangeBucket: "0:0"
        )
        let provider = InlineAmbientFieldProvider(
            content: "Hey team, I will send the deck tomorrow.",
            fingerprint: fingerprint
        )
        appState.correctionObserver.ambientFieldContentProvider = provider

        let insertion = try XCTUnwrap(PasteManager.makeUTF16InsertionAnchor(
            baselineValue: "",
            selectedRange: nil,
            postDeliveryValue: "Hey team, I will send the deck tomorrow."
        ))
        let attribution = try XCTUnwrap(PasteManager.makeDeliveryAttribution(
            targetProcessIdentifier: 42,
            targetBundleIdentifier: "com.tinyspeck.slackmacgap",
            targetFingerprint: fingerprint,
            anchor: insertion.anchor,
            preDeliveryFieldUTF16Length: 0
        ))
        let outcome = PasteManager.DeliveryOutcome(
            delivered: true,
            receipt: nil,
            targetProcessIdentifier: 42,
            targetBundleIdentifier: "com.tinyspeck.slackmacgap",
            deliveryAttemptID: UUID(),
            effectiveInsertedText: "Hey team, I will send the deck tomorrow.",
            targetObservedSettledText: "Hey team, I will send the deck tomorrow.",
            deliveryAttribution: attribution
        )

        let started = await appState.correctionObserver.observe(
            deliveryOutcome: outcome,
            targetApp: nil,
            capabilities: .correctionDerivedMutations,
            appliedStylePolicy: .none
        )
        XCTAssertTrue(started)
        XCTAssertNotNil(appState.correctionObserver.pendingObservationIDForTesting)
        XCTAssertTrue(appState.correctionObserver.hasOwnedObservationTasksForTesting)

        provider.content = "Hey team, I'll send the deck tomorrow."
        try await appState.resetPersonalizationMemory()

        XCTAssertNil(appState.correctionObserver.pendingObservationIDForTesting)
        XCTAssertFalse(appState.correctionObserver.hasOwnedObservationTasksForTesting)
        let readsAfterReset = provider.readCount

        await appState.correctionObserver.captureProvisionalSampleForTesting()
        await appState.correctionObserver.flushBeforeDictation()
        XCTAssertEqual(provider.readCount, readsAfterReset)

        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )
        XCTAssertTrue(appState.personalizationMemoryStore.snapshot(for: slackSurface).editExemplars.isEmpty)
        XCTAssertTrue(dataStore.fetch(FetchDescriptor<DictationCorrectionEvent>()).isEmpty)
        XCTAssertNil(appState.wordLearningPromptCoordinator.activePrompt)
        XCTAssertEqual(appState.wordLearningPromptCoordinator.pendingCountForTesting, 0)
    }

    func testResetPersonalizationFailurePreservesStateAndThrowsError() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-ResetFail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let settings = SettingsManager.shared
        let prevHipaa = settings.hipaaMode
        defer { settings.hipaaMode = prevHipaa }
        settings.hipaaMode = false

        let dataStore = DataStore(storeURLOverride: tempDir.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: ModelRegistry(
                adapters: [],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: tempDir),
            archiveWriter: ArchiveWriter(appSupportRoot: tempDir),
            recoveryStore: RecoveryStore(rootURL: tempDir)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        appState.personalizationMemoryStore.setup(store: dataStore)
        appState.configureMemoryWhispers()
        defer {
            appState.wordLearningPromptCoordinator.teardown()
            appState.shutdown()
        }

        var clearedCallbacks = 0
        let existingCleared = appState.personalizationMemoryStore.onPersonalizationMemoryCleared
        appState.personalizationMemoryStore.onPersonalizationMemoryCleared = {
            clearedCallbacks += 1
            existingCleared?()
        }

        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )
        await appState.personalizationMemoryStore.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, I will send the deck tomorrow.",
            editedText: "Hey team, I'll send the deck tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true
        ))
        XCTAssertEqual(appState.personalizationMemoryStore.snapshot(for: slackSurface).editExemplars.count, 1)
        XCTAssertEqual(dataStore.fetch(FetchDescriptor<DictationCorrectionEvent>()).count, 1)

        dataStore.preSaveHookForTesting = { operation in
            if operation == "background_write_save" {
                throw NSError(domain: "EditExemplarWhisperTests", code: 1)
            }
        }
        defer { dataStore.preSaveHookForTesting = nil }

        do {
            try await appState.resetPersonalizationMemory()
            XCTFail("Expected resetPersonalizationMemory() to throw when persistence fails")
        } catch let error as WebUIBridge.BridgeError {
            XCTAssertEqual(error.errorDescription, "Could not reset learned personalization data.")
        }

        XCTAssertEqual(clearedCallbacks, 0)
        XCTAssertEqual(appState.personalizationMemoryStore.snapshot(for: slackSurface).editExemplars.count, 1)
        XCTAssertEqual(dataStore.fetch(FetchDescriptor<DictationCorrectionEvent>()).count, 1)

        dataStore.preSaveHookForTesting = nil
        try await appState.resetPersonalizationMemory()
        XCTAssertEqual(clearedCallbacks, 1)
        XCTAssertTrue(appState.personalizationMemoryStore.snapshot(for: slackSurface).editExemplars.isEmpty)
        XCTAssertTrue(dataStore.fetch(FetchDescriptor<DictationCorrectionEvent>()).isEmpty)
    }

    func testEmailCasingFormatHabitUsesGenericNoticeAndOpaqueNoveltyKey() async throws {
        let store = PersonalizationMemoryStore()
        var habits: [FormatHabitActivation] = []
        store.onFormatHabitActivated = { habits.append($0) }

        let context = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        for _ in 0..<3 {
            await store.recordFeedback(DictationFeedbackEvent(
                pastedText: "Please email alice@example.com today.",
                editedText: "Please email Alice@Example.com today.",
                rawTranscript: nil,
                corrections: [],
                context: context,
                capabilities: .correctionDerivedMutations,
                wasEdited: true,
                didEmitWordLearnNotification: false
            ))
        }

        let activation = try XCTUnwrap(habits.first {
            if case .preference(_, .emailCasing, _, _) = $0.kind { return true }
            return false
        })
        let note = MemoryNote.formatHabit(activation)
        XCTAssertEqual(note.text, "Email casing your way")
        XCTAssertNil(note.pair)
        XCTAssertNotNil(note.undoToken)
        XCTAssertFalse(note.text.lowercased().contains("alice"))
        XCTAssertFalse(note.text.lowercased().contains("example.com"))
        XCTAssertFalse(note.noveltyKey.lowercased().contains("alice"))
        XCTAssertFalse(note.noveltyKey.lowercased().contains("example.com"))

        let suiteName = "Resonant.EmailHabitTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let ledger = MemoryWhisperNoveltyLedger(defaults: defaults)

        let notch = NotchCoordinator()
        var undoneID: UUID?
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .bottomPill },
            promptDuration: 5.0,
            feedbackDuration: 5.0,
            whispers: MemoryWhisperHooks(
                onUndoMemoryAsync: { undoneNote, _ in
                    guard let token = undoneNote.undoToken, let id = UUID(uuidString: token) else {
                        return false
                    }
                    undoneID = id
                    return await store.suppressFormatPreferenceConfirmingPersistence(id: id)
                },
                noveltyLedger: ledger
            )
        )
        coordinator.start()
        defer { coordinator.teardown() }

        XCTAssertTrue(coordinator.enqueueMemory(note))
        let persistedKeys = ledger.shownAt.keys.joined(separator: " ").lowercased()
        XCTAssertFalse(persistedKeys.contains("alice"))
        XCTAssertFalse(persistedKeys.contains("example.com"))

        let prompt = try XCTUnwrap(coordinator.activePrompt)
        notch.triggerLearningPromptAction(.undo, for: prompt.id)
        for _ in 0..<200 where coordinator.activePrompt?.feedback != .undone(label: "Undone") {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(coordinator.activePrompt?.feedback, .undone(label: "Undone"))
        let prefID = try XCTUnwrap(undoneID)
        let suppressedPref = store.formatPreferencesByKey.values.first { $0.id == prefID }
        XCTAssertEqual(suppressedPref?.isSuppressed, true)
    }

    func testUndoneDictionaryWordSuppressesCorrectionDerivedBiasPreservingPinnedAndScreenEntities() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-BiasUndo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let storeURL = tempDir.appendingPathComponent("Resonant.store")
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )

        let screenEntityID = UUID()
        let insertedScreenEntity = await dataStore.performBackgroundWrite { context in
            context.insert(LearnedContextEntity(
                id: screenEntityID,
                type: ContextEntityType.customTerm.rawValue,
                value: "Anthropic",
                normalizedValue: "anthropic",
                aliasesJSON: nil,
                spokenFormsJSON: nil,
                appScope: slackSurface.bundleId,
                siteScope: nil,
                surfaceKind: slackSurface.kind.rawValue,
                projectScope: nil,
                confidence: 0.9,
                positiveCount: 4,
                negativeCount: 0,
                source: EvidenceSource.visibleSnippet.rawValue,
                isUserPinned: false,
                isSuppressed: false
            ))
            return true
        }
        XCTAssertEqual(insertedScreenEntity, true)

        let dictionaryStore = DictionaryStore()
        dictionaryStore.setup(store: dataStore)
        let memoryStore = PersonalizationMemoryStore()
        memoryStore.setup(store: dataStore)
        memoryStore.dictionaryPairSuppressionProvider = { [weak dictionaryStore] spoken, written in
            dictionaryStore?.hasSuppressedMapping(spoken: spoken, written: written) ?? false
        }

        for _ in 0..<4 {
            await memoryStore.recordCorrection(
                spoken: "grafanna",
                written: "Grafana",
                spokenIsRealWord: false,
                context: slackContext,
                capabilities: .correctionDerivedMutations
            )
            await memoryStore.recordCorrection(
                spoken: "vercell",
                written: "Vercel",
                spokenIsRealWord: false,
                context: slackContext,
                capabilities: .correctionDerivedMutations
            )
        }
        let controlsBefore = await memoryStore.controlsSnapshot()
        let vercelID = try XCTUnwrap(controlsBefore.entities.first { $0.value == "Vercel" }?.id)
        await memoryStore.setEntityPinned(id: vercelID, isPinned: true)
        await memoryStore.saveChanges()

        XCTAssertTrue(dictionaryStore.recordAutoCorrection(
            spoken: "grafanna",
            written: "Grafana",
            spokenIsRealWord: false,
            writtenIsProperNoun: true
        ))
        XCTAssertTrue(dictionaryStore.recordAutoCorrection(
            spoken: "vercell",
            written: "Vercel",
            spokenIsRealWord: false,
            writtenIsProperNoun: true
        ))

        let controlsNowBefore = await memoryStore.controlsSnapshot()
        let dashboardBefore = await memoryStore.dashboardSnapshot()
        XCTAssertTrue(controlsNowBefore.entities.contains { $0.value == "Grafana" })
        XCTAssertTrue(controlsNowBefore.entities.contains { $0.value == "Vercel" })
        XCTAssertTrue(controlsNowBefore.entities.contains { $0.value == "Anthropic" })
        XCTAssertTrue(dashboardBefore.topEntities.contains { $0.value == "Grafana" })
        XCTAssertTrue(dashboardBefore.topEntities.contains { $0.value == "Vercel" })
        XCTAssertTrue(dashboardBefore.topEntities.contains { $0.value == "Anthropic" })

        let snapBefore = memoryStore.snapshot(for: slackSurface)
        let biasBefore = memoryStore.recognitionBiasTerms(limit: 20)
        XCTAssertTrue(snapBefore.biasTerms.contains("Grafana"))
        XCTAssertTrue(snapBefore.biasTerms.contains("Vercel"))
        XCTAssertTrue(snapBefore.biasTerms.contains("Anthropic"))
        XCTAssertTrue(biasBefore.contains("Grafana"))
        XCTAssertTrue(biasBefore.contains("Vercel"))
        XCTAssertTrue(biasBefore.contains("Anthropic"))

        let undone = await dictionaryStore.suppressAutoLearnedConfirmingPersistence(pairs: [
            WordLearningPair(spoken: "grafanna", written: "Grafana"),
            WordLearningPair(spoken: "vercell", written: "Vercel"),
        ])
        XCTAssertTrue(undone)

        let snapAfter = memoryStore.snapshot(for: slackSurface)
        let biasAfter = memoryStore.recognitionBiasTerms(limit: 20)
        let controlsAfter = await memoryStore.controlsSnapshot()
        let dashboardAfter = await memoryStore.dashboardSnapshot()
        XCTAssertFalse(snapAfter.entities.contains { $0.value == "Grafana" })
        XCTAssertFalse(snapAfter.biasTerms.contains("Grafana"))
        XCTAssertFalse(biasAfter.contains("Grafana"))
        XCTAssertFalse(controlsAfter.entities.contains { $0.value == "Grafana" })
        XCTAssertFalse(dashboardAfter.topEntities.contains { $0.value == "Grafana" })
        XCTAssertTrue(controlsAfter.entities.contains { $0.value == "Vercel" })
        XCTAssertTrue(controlsAfter.entities.contains { $0.value == "Anthropic" })
        XCTAssertTrue(dashboardAfter.topEntities.contains { $0.value == "Vercel" })
        XCTAssertTrue(dashboardAfter.topEntities.contains { $0.value == "Anthropic" })
        XCTAssertTrue(snapAfter.biasTerms.contains("Vercel"))
        XCTAssertTrue(snapAfter.biasTerms.contains("Anthropic"))
        XCTAssertTrue(biasAfter.contains("Vercel"))
        XCTAssertTrue(biasAfter.contains("Anthropic"))

        let queryEngine = WorkspaceQueryEngine(dataStore: dataStore)
        for includeSuppressed in [false, true] {
            let queryResult = await queryEngine.personalizationMemory(
                WorkspaceQueryEngine.PersonalizationMemoryParams(
                    includeSuppressed: includeSuppressed,
                    limit: 50
                )
            )
            XCTAssertFalse(queryResult.terms.contains { $0.value == "Grafana" })
            let vercelTerm = try XCTUnwrap(queryResult.terms.first { $0.value == "Vercel" })
            XCTAssertFalse(vercelTerm.aliases.contains { $0.caseInsensitiveCompare("vercell") == .orderedSame })
            XCTAssertFalse(vercelTerm.spokenForms.contains { $0.caseInsensitiveCompare("vercell") == .orderedSame })
            XCTAssertTrue(queryResult.terms.contains { $0.value == "Anthropic" })
        }

        // Verify relaunch from disk preserves Undo bias exclusion as well as pinned & screen entities.
        let relaunchedDictionary = DictionaryStore()
        relaunchedDictionary.setup(store: dataStore)
        let relaunchedMemory = PersonalizationMemoryStore()
        relaunchedMemory.setup(store: dataStore)
        relaunchedMemory.dictionaryPairSuppressionProvider = { [weak relaunchedDictionary] spoken, written in
            relaunchedDictionary?.hasSuppressedMapping(spoken: spoken, written: written) ?? false
        }

        let snapRelaunch = relaunchedMemory.snapshot(for: slackSurface)
        let biasRelaunch = relaunchedMemory.recognitionBiasTerms(limit: 20)
        let controlsRelaunch = await relaunchedMemory.controlsSnapshot()
        let dashboardRelaunch = await relaunchedMemory.dashboardSnapshot()
        XCTAssertFalse(snapRelaunch.entities.contains { $0.value == "Grafana" })
        XCTAssertFalse(snapRelaunch.biasTerms.contains("Grafana"))
        XCTAssertFalse(biasRelaunch.contains("Grafana"))
        XCTAssertFalse(controlsRelaunch.entities.contains { $0.value == "Grafana" })
        XCTAssertFalse(dashboardRelaunch.topEntities.contains { $0.value == "Grafana" })
        XCTAssertTrue(controlsRelaunch.entities.contains { $0.value == "Vercel" })
        XCTAssertTrue(controlsRelaunch.entities.contains { $0.value == "Anthropic" })
        XCTAssertTrue(dashboardRelaunch.topEntities.contains { $0.value == "Vercel" })
        XCTAssertTrue(dashboardRelaunch.topEntities.contains { $0.value == "Anthropic" })
        XCTAssertTrue(snapRelaunch.biasTerms.contains("Vercel"))
        XCTAssertTrue(snapRelaunch.biasTerms.contains("Anthropic"))
        XCTAssertTrue(biasRelaunch.contains("Vercel"))
        XCTAssertTrue(biasRelaunch.contains("Anthropic"))

        struct InjectedDictionaryReadError: Error {}
        dataStore.preFetchHookForTesting = { operation in
            if operation == "personalization_memory_dictionary_suppression" {
                throw InjectedDictionaryReadError()
            }
        }
        defer { dataStore.preFetchHookForTesting = nil }
        for includeSuppressed in [false, true] {
            let failedFetchResult = await queryEngine.personalizationMemory(
                WorkspaceQueryEngine.PersonalizationMemoryParams(
                    includeSuppressed: includeSuppressed,
                    limit: 50
                )
            )
            XCTAssertFalse(failedFetchResult.terms.contains { $0.value == "Grafana" })
            let vercelTerm = try XCTUnwrap(failedFetchResult.terms.first { $0.value == "Vercel" })
            XCTAssertTrue(vercelTerm.aliases.isEmpty)
            XCTAssertFalse(vercelTerm.spokenForms.contains { $0.caseInsensitiveCompare("vercell") == .orderedSame })
            XCTAssertTrue(failedFetchResult.terms.contains { $0.value == "Anthropic" })
        }
    }

    func testSemanticGuardRejectsNegationPolaritiesAndNumericPunctuationChanges() async throws {
        let store = PersonalizationMemoryStore()
        var activations: [EditExemplarActivation] = []
        store.onEditExemplarLearned = { activations.append($0) }

        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )
        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )

        let rejectedPairs: [(String, String)] = [
            ("We are authorized to proceed.", "We are not authorized to proceed."),
            ("We can ship tomorrow.", "We can't ship tomorrow."),
            ("The balance is -5 today.", "The balance is 5 today."),
            ("The discount is 50% today.", "The discount is 50 today."),
            ("The price is $50 today.", "The price is 50 today."),
            ("The dose is .5 mg today.", "the dose is 5 mg today"),
            ("the dose is 5 mg today", "The dose is .5 mg today."),
            ("The dose is -.5 mg today.", "the dose is -5 mg today"),
            ("Threshold is <5 today.", "threshold is >5 today"),
            ("threshold is >5 today", "Threshold is <5 today."),
            ("Threshold is < 5 today.", "threshold is > 5 today"),
            ("I will send the report on Tuesday.", "I will send the report on Wednesday."),
        ]

        for (before, after) in rejectedPairs {
            await store.recordFeedback(DictationFeedbackEvent(
                pastedText: before,
                editedText: after,
                rawTranscript: nil,
                corrections: [],
                context: slackContext,
                capabilities: .correctionDerivedMutations,
                wasEdited: true,
                didEmitWordLearnNotification: false
            ))
            XCTAssertNil(
                DictationEditExemplarSanitizer.sanitizedCandidate(
                    DictationEditExemplar(original: before, edited: after)
                ),
                "sanitizer should reject '\(before)' -> '\(after)'"
            )
            // Legacy pre-seeded events must also stay excluded from prompt snapshots.
            store.recentEditExemplars.insert(
                PersonalizationMemoryStore.EditExemplarRecord(
                    eventID: UUID(),
                    surfaceKind: slackSurface.kind.rawValue,
                    appScope: slackSurface.bundleId,
                    exemplar: DictationEditExemplar(original: before, edited: after),
                    recordedAt: Date()
                ),
                at: 0
            )
        }
        XCTAssertTrue(activations.isEmpty)
        XCTAssertTrue(store.snapshot(for: slackSurface).editExemplars.isEmpty)
        XCTAssertFalse(EditExemplarSemanticGuard.preservesMeaning(original: "-5", edited: "5"))
        XCTAssertFalse(EditExemplarSemanticGuard.preservesMeaning(original: ".5", edited: "5"))
        XCTAssertFalse(EditExemplarSemanticGuard.preservesMeaning(original: "5", edited: ".5"))
        XCTAssertFalse(EditExemplarSemanticGuard.preservesMeaning(original: "<5", edited: ">5"))
        XCTAssertFalse(EditExemplarSemanticGuard.preservesMeaning(original: "50%", edited: "50"))
        XCTAssertFalse(EditExemplarSemanticGuard.preservesMeaning(original: "$50", edited: "50"))
        let spacedSignPairs: [(String, String)] = [
            ("The temperature is - 5 degrees.", "The temperature is 5 degrees."),
            ("The balance is - $50 today.", "The balance is $50 today."),
            ("The balance is - $ 50 today.", "The balance is $ 50 today."),
            ("The dose is - .5 mg today.", "The dose is .5 mg today."),
            ("The delta is (- 5) today.", "The delta is (5) today."),
        ]
        for (negativeForm, positiveForm) in spacedSignPairs {
            XCTAssertFalse(
                EditExemplarSemanticGuard.preservesMeaning(original: negativeForm, edited: positiveForm),
                "should reject '\(negativeForm)' -> '\(positiveForm)'"
            )
            XCTAssertFalse(
                EditExemplarSemanticGuard.preservesMeaning(original: positiveForm, edited: negativeForm),
                "should reject '\(positiveForm)' -> '\(negativeForm)'"
            )
            XCTAssertNil(
                EditExemplarSemanticGuard.verifiedCandidate(original: negativeForm, edited: positiveForm)
            )
            XCTAssertNil(
                EditExemplarSemanticGuard.verifiedCandidate(original: positiveForm, edited: negativeForm)
            )
        }

        // Style/casing edits with intact decimals, currency, sign, percentage, and filler remain accepted.
        let keptPairs: [(String, String)] = [
            ("The dose is .5 mg today.", "the dose is .5 mg today"),
            ("The price is $50 today.", "the price is $50 today"),
            ("Discount is 50% today.", "discount is 50% today"),
            ("The balance is -5 today.", "the balance is -5 today"),
            ("The temperature is - 5 degrees.", "the temperature is - 5 degrees"),
            ("The meeting - tomorrow is ready.", "The meeting, tomorrow is ready."),
            ("Hey, I will send the report tomorrow morning.", "hey, will send the report tomorrow morning"),
        ]
        for (before, after) in keptPairs {
            XCTAssertNotNil(
                DictationEditExemplarSanitizer.sanitizedCandidate(
                    DictationEditExemplar(original: before, edited: after)
                ),
                "sanitizer should accept '\(before)' -> '\(after)'"
            )
        }
    }

    func testDictionarySetupFailureFailsClosedAcrossBiasExemplarsControlsAndRecovery() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-DictSetupFail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let storeURL = tempDir.appendingPathComponent("Resonant.store")
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )

        let seeded = await dataStore.performBackgroundWrite { context in
            context.insert(DictionaryWord(
                spoken: "grafanna",
                written: "Grafana",
                isAutoLearned: true,
                isSuppressed: true
            ))
            context.insert(LearnedContextEntity(
                id: UUID(),
                type: ContextEntityType.customTerm.rawValue,
                value: "Grafana",
                normalizedValue: "grafana",
                aliasesJSON: "[\"grafanna\"]",
                spokenFormsJSON: nil,
                appScope: slackSurface.bundleId,
                siteScope: nil,
                surfaceKind: slackSurface.kind.rawValue,
                projectScope: nil,
                confidence: 0.9,
                positiveCount: 4,
                negativeCount: 0,
                source: EvidenceSource.correctionMemory.rawValue,
                isUserPinned: false,
                isSuppressed: false
            ))
            context.insert(LearnedContextEntity(
                id: UUID(),
                type: ContextEntityType.customTerm.rawValue,
                value: "Acme",
                normalizedValue: "acme",
                aliasesJSON: "[\"ackme\"]",
                spokenFormsJSON: nil,
                appScope: slackSurface.bundleId,
                siteScope: nil,
                surfaceKind: slackSurface.kind.rawValue,
                projectScope: nil,
                confidence: 0.95,
                positiveCount: 5,
                negativeCount: 0,
                source: EvidenceSource.correctionMemory.rawValue,
                isUserPinned: true,
                isSuppressed: false
            ))
            context.insert(DictationCorrectionEvent(
                appName: "Slack",
                bundleId: slackSurface.bundleId,
                surfaceKind: slackSurface.kind.rawValue,
                pastedTextPreview: "Hey team, I will send it tomorrow.",
                editedTextPreview: "Hey team, I'll send it tomorrow.",
                hadCorrection: true
            ))
            context.insert(LearnedFormatPreference(
                categoryRaw: FormatCorrectionCategory.wordCasing.rawValue,
                scopeKey: FormatCorrectionClassifier.globalScope,
                preferredValue: "Grafana",
                positiveCount: 4,
                confidence: 0.9,
                isSuppressed: false
            ))
            return true
        }
        XCTAssertEqual(seeded, true)

        struct InjectedDictionarySetupError: Error {}
        dataStore.preFetchHookForTesting = { operation in
            if operation == "dictionary_store_setup_async" || operation == "dictionary_store_setup" {
                throw InjectedDictionarySetupError()
            }
        }
        defer { dataStore.preFetchHookForTesting = nil }

        let dictionaryStore = DictionaryStore()
        let memoryStore = PersonalizationMemoryStore()
        memoryStore.dictionaryCasingSuppressionProvider = { [weak dictionaryStore] preferredValue in
            guard let dictionaryStore else { return false }
            return dictionaryStore.isSuppressionStateUnverified
                || dictionaryStore.hasSuppressedCasingMapping(preferredValue: preferredValue)
        }
        memoryStore.dictionaryPairSuppressionProvider = { [weak dictionaryStore] spoken, written in
            dictionaryStore?.hasSuppressedMapping(spoken: spoken, written: written) ?? false
        }
        memoryStore.dictionarySuppressionUnverifiedProvider = { [weak dictionaryStore] in
            dictionaryStore?.isSuppressionStateUnverified ?? false
        }

        await dictionaryStore.setupAsync(store: dataStore)
        await memoryStore.setupAsync(store: dataStore)

        XCTAssertTrue(dictionaryStore.isSuppressionStateUnverified)
        XCTAssertTrue(dictionaryStore.hasSuppressedMapping(spoken: "unrelated", written: "Unrelated"))
        XCTAssertEqual(memoryStore.dictionaryCasingSuppressionProvider?("Grafana"), true)
        XCTAssertNil(memoryStore.formattingPreferences(for: slackSurface).learnedWordCasings["grafana"])
        XCTAssertNil(memoryStore.preferredWordCasing(for: "grafana"))
        XCTAssertFalse(memoryStore.recognitionBiasTerms(limit: 20).contains("Grafana"))
        XCTAssertTrue(memoryStore.recognitionBiasTerms(limit: 20).contains("Acme"))
        let snapFail = memoryStore.snapshot(for: slackSurface)
        XCTAssertTrue(snapFail.editExemplars.isEmpty)
        let pinnedFail = try XCTUnwrap(snapFail.entities.first { $0.value == "Acme" })
        XCTAssertFalse(pinnedFail.spokenForms.contains { $0.caseInsensitiveCompare("ackme") == .orderedSame })
        let controlsFail = await memoryStore.controlsSnapshot()
        let dashboardFail = await memoryStore.dashboardSnapshot()
        XCTAssertFalse(controlsFail.entities.contains { $0.value == "Grafana" })
        XCTAssertFalse(dashboardFail.topEntities.contains { $0.value == "Grafana" })

        // Sync setup must also retain unverified fail-closed state on fetch failure.
        dictionaryStore.setup(store: dataStore)
        XCTAssertTrue(dictionaryStore.isSuppressionStateUnverified)
        XCTAssertTrue(memoryStore.snapshot(for: slackSurface).editExemplars.isEmpty)
        XCTAssertNil(memoryStore.formattingPreferences(for: slackSurface).learnedWordCasings["grafana"])

        // Auto-learning remains blocked while dictionary suppression state is unverified so a repeated
        // correction cannot mint a new unsuppressed entry that wins on recovery.
        XCTAssertFalse(dictionaryStore.recordAutoCorrection(
            spoken: "grafanna",
            written: "Grafana",
            spokenIsRealWord: false
        ))
        await dictionaryStore.saveChanges()

        // New global word-casing edits while unverified must not be persisted as permanently suppressed.
        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: slackSurface.bundleId,
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        memoryStore.recordFormatCorrections(
            pasted: "deploy to vercel",
            edited: "deploy to Vercel",
            context: slackContext,
            capabilities: .correctionDerivedMutations
        )
        await memoryStore.saveChanges()

        // Recovery after transient storage error clears unverified state while keeping suppressed entries excluded.
        dataStore.preFetchHookForTesting = nil
        await dictionaryStore.setupAsync(store: dataStore)
        XCTAssertFalse(dictionaryStore.isSuppressionStateUnverified)
        XCTAssertTrue(dictionaryStore.hasSuppressedMapping(spoken: "grafanna", written: "Grafana"))
        XCTAssertFalse(dictionaryStore.correctionSnapshot().contains { $0.written == "Grafana" })
        XCTAssertFalse(memoryStore.recognitionBiasTerms(limit: 20).contains("Grafana"))
        XCTAssertEqual(memoryStore.formattingPreferences(for: slackSurface).learnedWordCasings["grafana"], "Grafana")
        XCTAssertEqual(memoryStore.preferredWordCasing(for: "grafana"), "Grafana")
        for _ in 0..<2 {
            memoryStore.recordFormatCorrections(
                pasted: "deploy to vercel",
                edited: "deploy to Vercel",
                context: slackContext,
                capabilities: .correctionDerivedMutations
            )
        }
        XCTAssertEqual(memoryStore.preferredWordCasing(for: "vercel"), "Vercel")
        let snapRecovered = memoryStore.snapshot(for: slackSurface)
        XCTAssertEqual(snapRecovered.editExemplars.count, 1)
        let pinnedRecovered = try XCTUnwrap(snapRecovered.entities.first { $0.value == "Acme" })
        XCTAssertTrue(pinnedRecovered.spokenForms.contains { $0.caseInsensitiveCompare("ackme") == .orderedSame })
    }

    func testDirectAICleanupConsumesAuthorizedEditExemplarsAndGatesWhispers() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-DirectExemplars-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let settings = SettingsManager.shared
        let prevHipaa = settings.hipaaMode
        let prevAutoLearn = settings.autoLearnVocabularyEnabled
        let prevCleanup = settings.aiDictationCleanupEnabled
        let prevMode = settings.aiProcessingMode
        let prevConsent = settings.cloudPersonalizationExamplesEnabled
        let prevLocalEndpoint = settings.localAIEndpointURL
        defer {
            settings.localAIEndpointURL = prevLocalEndpoint
            settings.cloudPersonalizationExamplesEnabled = prevConsent
            settings.aiProcessingMode = prevMode
            settings.aiDictationCleanupEnabled = prevCleanup
            settings.autoLearnVocabularyEnabled = prevAutoLearn
            settings.hipaaMode = prevHipaa
        }

        // 1. Verify per-provider direct exemplar authorization truth table.
        settings.hipaaMode = false
        settings.autoLearnVocabularyEnabled = true
        settings.cloudPersonalizationExamplesEnabled = false

        XCTAssertTrue(AIEngineService.allowsDirectCleanupEditExemplars(
            engine: "apple",
            endpointURL: nil,
            settings: settings
        ))
        XCTAssertTrue(AIEngineService.allowsDirectCleanupEditExemplars(
            engine: "local_ai",
            endpointURL: "http://127.0.0.1:11434/v1",
            settings: settings
        ))
        XCTAssertFalse(AIEngineService.allowsDirectCleanupEditExemplars(
            engine: "local_ai",
            endpointURL: "https://remote-llm.example.com/v1",
            settings: settings
        ))
        XCTAssertFalse(AIEngineService.allowsDirectCleanupEditExemplars(
            engine: "byok",
            endpointURL: "https://api.openai.com/v1",
            settings: settings
        ))

        settings.cloudPersonalizationExamplesEnabled = true
        XCTAssertTrue(AIEngineService.allowsDirectCleanupEditExemplars(
            engine: "byok",
            endpointURL: "https://api.openai.com/v1",
            settings: settings
        ))
        XCTAssertTrue(AIEngineService.allowsDirectCleanupEditExemplars(
            engine: "local_ai",
            endpointURL: "https://remote-llm.example.com/v1",
            settings: settings
        ))

        settings.hipaaMode = true
        XCTAssertFalse(AIEngineService.allowsDirectCleanupEditExemplars(
            engine: "apple",
            endpointURL: nil,
            settings: settings
        ))
        XCTAssertFalse(AIEngineService.allowsDirectCleanupEditExemplars(
            engine: "local_ai",
            endpointURL: "http://127.0.0.1:11434/v1",
            settings: settings
        ))

        // 2. Verify direct cleanup embeds sanitized exemplars for message/default when authorized,
        // omits them for email profiles, and honors HIPAA revocation.
        settings.hipaaMode = false
        settings.autoLearnVocabularyEnabled = true
        settings.aiDictationCleanupEnabled = true
        settings.cloudPersonalizationExamplesEnabled = false
        settings.aiProcessingMode = AIProcessingMode.apple.rawValue

        let exemplars = [
            DictationEditExemplar(
                original: "Hey team, I will send alice@example.com the deck tomorrow.",
                edited: "hey team, I'll send alice@example.com the deck tomorrow"
            )
        ]

        var capturedUserPrompt: String?
        let messageRes = await AIEngineService.cleanupDictation(
            transcript: "I will send the deck tomorrow.",
            contextHint: "Slack",
            dictionaryTerms: [],
            styleInstruction: "Keep messages concise.",
            polishLevel: .clean,
            editExemplars: exemplars,
            cleanupProfile: .message,
            settings: settings,
            appleCompletionOverride: { _, user in
                capturedUserPrompt = user
                return "i'll send the deck tomorrow"
            }
        )
        XCTAssertEqual(messageRes?.text, "i'll send the deck tomorrow")
        let messagePrompt = try XCTUnwrap(capturedUserPrompt)
        XCTAssertTrue(messagePrompt.contains("Personal style examples"))
        XCTAssertTrue(messagePrompt.contains("[redacted-email]"))
        XCTAssertFalse(messagePrompt.contains("alice@example.com"))

        capturedUserPrompt = nil
        _ = await AIEngineService.cleanupDictation(
            transcript: "I will send the deck tomorrow.",
            contextHint: "Mail",
            dictionaryTerms: [],
            styleInstruction: "Keep emails polite.",
            polishLevel: .clean,
            editExemplars: exemplars,
            cleanupProfile: .emailFull,
            settings: settings,
            appleCompletionOverride: { _, user in
                capturedUserPrompt = user
                return "I will send the deck tomorrow."
            }
        )
        let emailPrompt = try XCTUnwrap(capturedUserPrompt)
        XCTAssertFalse(emailPrompt.contains("Personal style examples"))

        settings.hipaaMode = true
        capturedUserPrompt = nil
        _ = await AIEngineService.cleanupDictation(
            transcript: "I will send the deck tomorrow.",
            contextHint: "Slack",
            dictionaryTerms: [],
            styleInstruction: "Keep messages concise.",
            polishLevel: .clean,
            editExemplars: exemplars,
            cleanupProfile: .message,
            settings: settings,
            appleCompletionOverride: { _, user in
                capturedUserPrompt = user
                return "I will send the deck tomorrow."
            }
        )
        let hipaaPrompt = try XCTUnwrap(capturedUserPrompt)
        XCTAssertFalse(hipaaPrompt.contains("Personal style examples"))

        // 3. Verify editLearned whispers only fire when direct AI cleanup can consume them.
        let prevBYOKProvider = settings.aiBYOKProvider
        let prevBYOKBaseURL = settings.aiBYOKBaseURL
        let prevBYOKModel = settings.aiBYOKModel
        let prevPolishChat = settings.polishLevelChat
        let prevPolishEmail = settings.polishLevelEmail
        let prevPolishOther = settings.polishLevelOther
        let prevRulesJSON = settings.writingStyleRulesJSON
        defer {
            settings.writingStyleRulesJSON = prevRulesJSON
            settings.polishLevelOther = prevPolishOther
            settings.polishLevelEmail = prevPolishEmail
            settings.polishLevelChat = prevPolishChat
            settings.aiBYOKModel = prevBYOKModel
            settings.aiBYOKBaseURL = prevBYOKBaseURL
            settings.aiBYOKProvider = prevBYOKProvider
        }

        let secretStore = WhisperTestSecretStore()
        let isolatedSettings = SettingsManager(keychainAccess: secretStore.keychainAccess)
        isolatedSettings.hipaaMode = false
        isolatedSettings.autoLearnVocabularyEnabled = true
        isolatedSettings.aiDictationCleanupEnabled = true
        isolatedSettings.cloudPersonalizationExamplesEnabled = false
        isolatedSettings.polishLevelChat = .clean
        isolatedSettings.polishLevelEmail = .clean
        isolatedSettings.polishLevelOther = .clean
        isolatedSettings.writingStyleRules = []
        isolatedSettings.localAIEndpointURL = LocalAIProviderPreset.ollama.defaultEndpointURL

        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )
        let gmailSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Inbox - Gmail",
            browserURL: "https://mail.google.com/mail/u/0/#inbox"
        )

        // With a configured BYOK key, .auto and .byok require cloudPersonalizationExamplesEnabled.
        isolatedSettings.aiBYOKProvider = AIBYOKProvider.openai.rawValue
        isolatedSettings.setBYOKAPIKey("sk-test-byok", for: .openai, customBaseURL: "")
        isolatedSettings.aiProcessingMode = AIProcessingMode.byok.rawValue
        XCTAssertFalse(AIEngineService.canConsumeDirectCleanupEditExemplars(
            settings: isolatedSettings,
            surface: slackSurface,
            appleAvailable: true
        ))
        isolatedSettings.cloudPersonalizationExamplesEnabled = true
        XCTAssertTrue(AIEngineService.canConsumeDirectCleanupEditExemplars(
            settings: isolatedSettings,
            surface: slackSurface,
            appleAvailable: false
        ))

        isolatedSettings.cloudPersonalizationExamplesEnabled = false
        isolatedSettings.aiProcessingMode = AIProcessingMode.auto.rawValue
        XCTAssertFalse(AIEngineService.canConsumeDirectCleanupEditExemplars(
            settings: isolatedSettings,
            surface: slackSurface,
            appleAvailable: true
        ))
        isolatedSettings.cloudPersonalizationExamplesEnabled = true
        XCTAssertTrue(AIEngineService.canConsumeDirectCleanupEditExemplars(
            settings: isolatedSettings,
            surface: slackSurface,
            appleAvailable: false
        ))

        // Without a BYOK key, .auto routes to remote or loopback Local AI or Apple fallback.
        isolatedSettings.setBYOKAPIKey("", for: .openai, customBaseURL: "")
        isolatedSettings.cloudPersonalizationExamplesEnabled = false
        isolatedSettings.localAIEndpointURL = "https://remote-llm.example.com/v1"
        XCTAssertFalse(AIEngineService.canConsumeDirectCleanupEditExemplars(
            settings: isolatedSettings,
            surface: slackSurface,
            appleAvailable: true
        ))
        isolatedSettings.localAIEndpointURL = LocalAIProviderPreset.ollama.defaultEndpointURL
        XCTAssertTrue(AIEngineService.canConsumeDirectCleanupEditExemplars(
            settings: isolatedSettings,
            surface: slackSurface,
            appleAvailable: false
        ))

        // Invalid endpoints/no BYOK in .auto, .localAI, .byok, or .apple reflect appleAvailable.
        isolatedSettings.aiProcessingMode = AIProcessingMode.apple.rawValue
        XCTAssertFalse(AIEngineService.canConsumeDirectCleanupEditExemplars(
            settings: isolatedSettings,
            surface: slackSurface,
            appleAvailable: false
        ))
        XCTAssertTrue(AIEngineService.canConsumeDirectCleanupEditExemplars(
            settings: isolatedSettings,
            surface: slackSurface,
            appleAvailable: true
        ))
        isolatedSettings.localAIEndpointURL = "http://invalid-host"
        for mode in [AIProcessingMode.auto, .localAI, .byok] {
            isolatedSettings.aiProcessingMode = mode.rawValue
            XCTAssertFalse(AIEngineService.canConsumeDirectCleanupEditExemplars(
                settings: isolatedSettings,
                surface: slackSurface,
                appleAvailable: false
            ))
            XCTAssertTrue(AIEngineService.canConsumeDirectCleanupEditExemplars(
                settings: isolatedSettings,
                surface: slackSurface,
                appleAvailable: true
            ))
        }

        // Email surfaces and Verbatim policies (including inherited nil app rules) disable exemplar consumption.
        isolatedSettings.localAIEndpointURL = LocalAIProviderPreset.ollama.defaultEndpointURL
        isolatedSettings.aiProcessingMode = AIProcessingMode.localAI.rawValue
        XCTAssertFalse(AIEngineService.canConsumeDirectCleanupEditExemplars(
            settings: isolatedSettings,
            surface: gmailSurface,
            appleAvailable: true
        ))
        isolatedSettings.polishLevelChat = .verbatim
        XCTAssertFalse(AIEngineService.canConsumeDirectCleanupEditExemplars(
            settings: isolatedSettings,
            surface: slackSurface,
            appleAvailable: true
        ))
        isolatedSettings.polishLevelOther = .verbatim
        isolatedSettings.writingStyleRules = [
            WritingStyleRule(
                id: "app-inherit",
                scope: .app,
                appMatch: "Slack",
                polishLevel: nil,
                enabled: true
            )
        ]
        XCTAssertFalse(AIEngineService.canConsumeDirectCleanupEditExemplars(
            settings: isolatedSettings,
            surface: nil,
            appleAvailable: true
        ))

        let storeURL = tempDir.appendingPathComponent("Resonant.store")
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        let derivedMemoryPaths = MemoryStoragePaths.resolve(forStoreURL: storeURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedMemoryPaths)
            try? FileManager.default.removeItem(at: derivedMemoryPaths.workspaceDirectory)
        }
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: ModelRegistry(
                adapters: [],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: tempDir),
            archiveWriter: ArchiveWriter(appSupportRoot: tempDir),
            recoveryStore: RecoveryStore(rootURL: tempDir)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        appState.configureMemoryWhispers()
        let ledgerSuiteName = "Resonant.DirectExemplarGate.\(UUID().uuidString)"
        let ledgerDefaults = try XCTUnwrap(UserDefaults(suiteName: ledgerSuiteName))
        defer { ledgerDefaults.removePersistentDomain(forName: ledgerSuiteName) }
        appState.wordLearningPromptCoordinator.whispers.noveltyLedger = MemoryWhisperNoveltyLedger(defaults: ledgerDefaults)
        appState.wordLearningPromptCoordinator.start()
        defer {
            appState.wordLearningPromptCoordinator.teardown()
            appState.shutdown()
        }

        settings.hipaaMode = false
        settings.autoLearnVocabularyEnabled = true
        settings.cloudPersonalizationExamplesEnabled = false
        settings.polishLevelChat = .clean
        settings.polishLevelEmail = .clean
        settings.polishLevelOther = .clean
        settings.writingStyleRules = []
        settings.localAIEndpointURL = LocalAIProviderPreset.ollama.defaultEndpointURL

        let unscopedChromeSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "New Tab",
            browserURL: nil
        )

        settings.aiDictationCleanupEnabled = false
        settings.aiProcessingMode = AIProcessingMode.localAI.rawValue
        XCTAssertFalse(appState.canConsumeLearnedEditExemplarsNow(for: slackSurface, appleAvailable: false))

        settings.aiDictationCleanupEnabled = true
        settings.aiProcessingMode = AIProcessingMode.offline.rawValue
        XCTAssertFalse(appState.canConsumeLearnedEditExemplarsNow(for: slackSurface, appleAvailable: false))

        settings.aiProcessingMode = AIProcessingMode.cli.rawValue
        XCTAssertFalse(appState.canConsumeLearnedEditExemplarsNow(for: slackSurface, appleAvailable: false))
        XCTAssertTrue(appState.canConsumeLearnedEditExemplarsNow(for: slackSurface, appleAvailable: true))

        settings.aiProcessingMode = AIProcessingMode.localAI.rawValue
        settings.localAIEndpointURL = "https://remote-llm.example.com/v1"
        XCTAssertFalse(appState.canConsumeLearnedEditExemplarsNow(for: slackSurface, appleAvailable: false))

        settings.localAIEndpointURL = LocalAIProviderPreset.ollama.defaultEndpointURL
        XCTAssertTrue(appState.canConsumeLearnedEditExemplarsNow(for: slackSurface, appleAvailable: false))
        XCTAssertFalse(appState.canConsumeLearnedEditExemplarsNow(for: gmailSurface, appleAvailable: false))
        XCTAssertFalse(appState.canConsumeLearnedEditExemplarsNow(for: unscopedChromeSurface, appleAvailable: false))

        settings.aiProcessingMode = AIProcessingMode.apple.rawValue
        XCTAssertFalse(appState.canConsumeLearnedEditExemplarsNow(for: slackSurface, appleAvailable: false))
        XCTAssertTrue(appState.canConsumeLearnedEditExemplarsNow(for: slackSurface, appleAvailable: true))

        // Verify whisperEditExemplarLearned gates actual pill presentation on eligible cleanup/surface.
        let slackEventID = UUID()
        appState.personalizationMemoryStore.recentEditExemplars = [
            PersonalizationMemoryStore.EditExemplarRecord(
                eventID: slackEventID,
                surfaceKind: slackSurface.kind.rawValue,
                appScope: slackSurface.bundleId,
                surface: slackSurface,
                exemplar: DictationEditExemplar(
                    original: "Hey team, I will send it tomorrow.",
                    edited: "Hey team, I'll send it tomorrow."
                ),
                recordedAt: Date()
            )
        ]
        settings.aiProcessingMode = AIProcessingMode.localAI.rawValue
        settings.polishLevelChat = .verbatim
        appState.whisperEditExemplarLearned(EditExemplarActivation(
            eventID: slackEventID,
            before: "I will send",
            after: "I'll send",
            surfaceName: "Slack"
        ))
        XCTAssertNil(appState.wordLearningPromptCoordinator.activePrompt)
    }

    func testDirectAICleanupRevalidatesLiveMemoryRulesAndDictionaryDuringSlowProbe() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-SlowProbeRevalidate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let settings = SettingsManager.shared
        let prevHipaa = settings.hipaaMode
        let prevAutoLearn = settings.autoLearnVocabularyEnabled
        let prevCleanup = settings.aiDictationCleanupEnabled
        let prevMode = settings.aiProcessingMode
        let prevLocalEndpoint = settings.localAIEndpointURL
        let prevLocalModel = settings.localAIModelName
        let prevPolishChat = settings.polishLevelChat
        let prevPolishEmail = settings.polishLevelEmail
        let prevPolishOther = settings.polishLevelOther
        let prevRulesJSON = settings.writingStyleRulesJSON
        let prevAutoPunctuation = settings.autoPunctuationEnabled
        defer {
            WhisperProbeURLProtocol.handler = nil
            WhisperProbeURLProtocol.errorHandler = nil
            AIEngineService.invalidateProbeCache()
            settings.autoPunctuationEnabled = prevAutoPunctuation
            settings.writingStyleRulesJSON = prevRulesJSON
            settings.polishLevelOther = prevPolishOther
            settings.polishLevelEmail = prevPolishEmail
            settings.polishLevelChat = prevPolishChat
            settings.localAIModelName = prevLocalModel
            settings.localAIEndpointURL = prevLocalEndpoint
            settings.aiProcessingMode = prevMode
            settings.aiDictationCleanupEnabled = prevCleanup
            settings.autoLearnVocabularyEnabled = prevAutoLearn
            settings.hipaaMode = prevHipaa
        }

        settings.hipaaMode = false
        settings.autoLearnVocabularyEnabled = true
        settings.aiDictationCleanupEnabled = true
        settings.aiProcessingMode = AIProcessingMode.localAI.rawValue
        settings.localAIEndpointURL = LocalAIProviderPreset.ollama.defaultEndpointURL
        settings.localAIModelName = "llama3.2"
        settings.polishLevelChat = .clean
        settings.polishLevelEmail = .clean
        settings.polishLevelOther = .clean
        settings.autoPunctuationEnabled = true
        settings.writingStyleRules = []

        let storeURL = tempDir.appendingPathComponent("Resonant.store")
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        let derivedMemoryPaths = MemoryStoragePaths.resolve(forStoreURL: storeURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedMemoryPaths)
            try? FileManager.default.removeItem(at: derivedMemoryPaths.workspaceDirectory)
        }

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: ModelRegistry(
                adapters: [],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: tempDir),
            archiveWriter: ArchiveWriter(appSupportRoot: tempDir),
            recoveryStore: RecoveryStore(rootURL: tempDir)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        appState.configureDictionarySuppressionProviders()
        await appState.dictionaryStore.setupAsync(store: dataStore)
        await appState.personalizationMemoryStore.setupAsync(store: dataStore)
        defer { appState.shutdown() }

        appState.dictionaryStore.add(spoken: "grafanna", written: "Grafana")
        await appState.dictionaryStore.saveChanges()
        XCTAssertTrue(appState.dictionaryStore.cloudDictionaryTerms(limit: 50).contains("Grafana"))

        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        await appState.personalizationMemoryStore.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, I will send it tomorrow.",
            editedText: "Hey team, I'll send it tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true
        ))
        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )
        let capturedExemplars = appState.personalizationMemoryStore.snapshot(for: slackSurface).editExemplars
        let exemplarEventID = try XCTUnwrap(appState.personalizationMemoryStore.recentEditExemplars.first?.eventID)
        XCTAssertEqual(capturedExemplars.count, 1)

        let raw = "grafanna team, please send the deck tomorrow."
        let hot = ContextExtractor.HotContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack"
        )
        var packet = ContextPacketBuilder.build(transcript: raw, hot: hot, cold: nil)
        packet.editExemplars = capturedExemplars
        let result = TranscriptionResult(
            text: raw,
            rawTranscript: raw,
            duration: 3.0,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: hot.appName,
            targetBundleId: hot.bundleId,
            windowTitle: hot.windowTitle,
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: packet
        )

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WhisperProbeURLProtocol.self]
        let mockSession = URLSession(configuration: config)

        let probeEntered = OSAllocatedUnfairLock<Bool>(initialState: false)
        let probeRelease = OSAllocatedUnfairLock<DispatchSemaphore?>(initialState: nil)
        let capturedPostBodies = OSAllocatedUnfairLock<[String]>(initialState: [])

        func installSuspendedProbeHandler(
            completion: String = "Grafana team, please send the deck tomorrow."
        ) -> DispatchSemaphore {
            probeEntered.withLock { $0 = false }
            let sem = DispatchSemaphore(value: 0)
            probeRelease.withLock { $0 = sem }
            let payloadData = (try? JSONSerialization.data(
                withJSONObject: ["choices": [["message": ["content": completion]]]]
            )) ?? Data()
            WhisperProbeURLProtocol.errorHandler = nil
            WhisperProbeURLProtocol.handler = { req in
                if req.url?.path == "/v1/models" {
                    probeEntered.withLock { $0 = true }
                    _ = sem.wait(timeout: .now() + 5)
                    return (200, Data("{\"data\":[{\"id\":\"llama3.2\"}]}".utf8))
                }
                if req.url?.path == "/v1/chat/completions" {
                    let body = WhisperProbeURLProtocol.requestBodyString(from: req)
                    capturedPostBodies.withLock { $0.append(body) }
                    return (200, payloadData)
                }
                return (404, Data())
            }
            return sem
        }

        // Case A: Undoing the captured exemplar and suppressing a dictionary term during a slow probe
        // prevents the subsequent dispatch from sending deleted exemplars or suppressed dictionary words.
        var pipelineA = DictationCleanupPipeline(
            convexClient: appState.convexClient,
            cloudProcessingEnabled: false,
            lowLatencyMode: false,
            isLoggedIn: false,
            hasUnlimitedAccess: false,
            isProEntitlement: false,
            fallbackSenderName: nil,
            recentTexts: []
        )
        pipelineA.polishSettings = settings.dictationPolishSettings
        pipelineA.writingStyleRules = settings.writingStyleRules
        pipelineA.autoPunctuationEnabled = true
        pipelineA.dictionaryTerms = appState.dictionaryStore.knownWrittenForms()
        pipelineA.eligibleDictionaryWrittenForms = appState.dictionaryStore.correctionSnapshot().map(\.written)
        pipelineA.aiDictionaryTerms = appState.dictionaryStore.cloudDictionaryTerms(limit: 50)
        appState.configureDirectAICleanup(
            on: &pipelineA,
            result: result,
            emailMode: .nonEmail,
            aiMode: .localAI,
            session: mockSession
        )

        AIEngineService.invalidateProbeCache()
        let semA = installSuspendedProbeHandler()
        defer { semA.signal() }
        let taskA = Task { @MainActor in
            await pipelineA.resolve(transcript: raw, result: result, emailMode: .nonEmail)
        }
        for _ in 0..<200 where !probeEntered.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(probeEntered.withLock({ $0 }))
        let undone = await appState.personalizationMemoryStore.undoLearnedEditExemplar(eventID: exemplarEventID)
        XCTAssertTrue(undone)
        appState.dictionaryStore.suppress(spoken: "grafanna")
        semA.signal()
        _ = await taskA.value

        let bodiesA = capturedPostBodies.withLock { $0 }
        XCTAssertEqual(bodiesA.count, 1)
        let dispatchedBodyA = try XCTUnwrap(bodiesA.first)
        XCTAssertFalse(dispatchedBodyA.contains("Personal style examples"))
        XCTAssertFalse(dispatchedBodyA.contains("I'll send it tomorrow"))
        XCTAssertFalse(dispatchedBodyA.contains("Grafana"))

        // Case B1: Switching Slack's rule to Verbatim mid-probe aborts AI dispatch entirely.
        capturedPostBodies.withLock { $0.removeAll() }
        AIEngineService.invalidateProbeCache()
        let semB1 = installSuspendedProbeHandler()
        defer { semB1.signal() }
        var pipelineB1 = DictationCleanupPipeline(
            convexClient: appState.convexClient,
            cloudProcessingEnabled: false,
            lowLatencyMode: false,
            isLoggedIn: false,
            hasUnlimitedAccess: false,
            isProEntitlement: false,
            fallbackSenderName: nil,
            recentTexts: []
        )
        pipelineB1.polishSettings = settings.dictationPolishSettings
        pipelineB1.writingStyleRules = settings.writingStyleRules
        pipelineB1.autoPunctuationEnabled = true
        appState.configureDirectAICleanup(
            on: &pipelineB1,
            result: result,
            emailMode: .nonEmail,
            aiMode: .localAI,
            session: mockSession
        )
        let taskB1 = Task { @MainActor in
            await pipelineB1.resolve(transcript: raw, result: result, emailMode: .nonEmail)
        }
        for _ in 0..<200 where !probeEntered.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(probeEntered.withLock({ $0 }))
        settings.writingStyleRules = [
            WritingStyleRule(
                id: "app-slack-verbatim",
                scope: .app,
                appMatch: "Slack",
                polishLevel: "verbatim",
                enabled: true
            )
        ]
        semB1.signal()
        let outcomeB1 = await taskB1.value
        XCTAssertFalse(outcomeB1.cleanup.attempted)
        XCTAssertTrue(capturedPostBodies.withLock({ $0 }).isEmpty)

        // Case B2: Shifting Slack's polish level (.polished -> .clean) mid-probe also aborts dispatch.
        settings.writingStyleRules = [
            WritingStyleRule(
                id: "app-slack-polish",
                scope: .app,
                appMatch: "Slack",
                polishLevel: "polished",
                enabled: true
            )
        ]
        AIEngineService.invalidateProbeCache()
        let semB2 = installSuspendedProbeHandler()
        defer { semB2.signal() }
        var pipelineB2 = DictationCleanupPipeline(
            convexClient: appState.convexClient,
            cloudProcessingEnabled: false,
            lowLatencyMode: false,
            isLoggedIn: false,
            hasUnlimitedAccess: false,
            isProEntitlement: false,
            fallbackSenderName: nil,
            recentTexts: []
        )
        pipelineB2.polishSettings = settings.dictationPolishSettings
        pipelineB2.writingStyleRules = settings.writingStyleRules
        pipelineB2.autoPunctuationEnabled = true
        appState.configureDirectAICleanup(
            on: &pipelineB2,
            result: result,
            emailMode: .nonEmail,
            aiMode: .localAI,
            session: mockSession
        )
        let taskB2 = Task { @MainActor in
            await pipelineB2.resolve(transcript: raw, result: result, emailMode: .nonEmail)
        }
        for _ in 0..<200 where !probeEntered.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(probeEntered.withLock({ $0 }))
        settings.writingStyleRules = [
            WritingStyleRule(
                id: "app-slack-polish",
                scope: .app,
                appMatch: "Slack",
                polishLevel: "clean",
                enabled: true
            )
        ]
        semB2.signal()
        let outcomeB2 = await taskB2.value
        XCTAssertFalse(outcomeB2.cleanup.attempted)
        XCTAssertTrue(capturedPostBodies.withLock({ $0 }).isEmpty)

        // Case C: Same-polish mid-probe rule, dictionary, and learned casing changes must govern post-AI delivery.
        appState.dictionaryStore.add(spoken: "swft", written: "Swift")
        await appState.dictionaryStore.saveChanges()
        for _ in 0..<2 {
            appState.personalizationMemoryStore.recordFormatCorrections(
                pasted: "open the python file",
                edited: "open the Python file",
                context: slackContext,
                capabilities: .correctionDerivedMutations
            )
        }
        XCTAssertEqual(
            appState.personalizationMemoryStore.formattingPreferences(for: slackSurface).learnedWordCasings["python"],
            "Python"
        )
        let controls = await appState.personalizationMemoryStore.controlsSnapshot()
        let pythonPrefID = try XCTUnwrap(
            controls.formatPreferences.first(where: {
                $0.preferredValue == "Python"
            })?.id
        )

        settings.writingStyleRules = [
            WritingStyleRule(
                id: "app-slack-clean",
                scope: .app,
                appMatch: "Slack",
                polishLevel: "clean",
                openingCase: .lowercase,
                trailingPeriod: .omit,
                autoBullets: .defaultRule,
                enabled: true
            )
        ]
        capturedPostBodies.withLock { $0.removeAll() }
        AIEngineService.invalidateProbeCache()
        let semC = installSuspendedProbeHandler(completion: "Hello team, swift and python are ready.")
        defer { semC.signal() }
        let rawC = "hello team, swift and python are ready."
        let resultC = TranscriptionResult(
            text: rawC,
            rawTranscript: rawC,
            duration: 3.0,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: hot.appName,
            targetBundleId: hot.bundleId,
            windowTitle: hot.windowTitle,
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: ContextPacketBuilder.build(transcript: rawC, hot: hot, cold: nil)
        )
        var pipelineC = DictationCleanupPipeline(
            convexClient: appState.convexClient,
            cloudProcessingEnabled: false,
            lowLatencyMode: false,
            isLoggedIn: false,
            hasUnlimitedAccess: false,
            isProEntitlement: false,
            fallbackSenderName: nil,
            recentTexts: []
        )
        pipelineC.polishSettings = settings.dictationPolishSettings
        pipelineC.writingStyleRules = settings.writingStyleRules
        pipelineC.autoPunctuationEnabled = true
        pipelineC.learnedWordCasings = appState.personalizationMemoryStore.formattingPreferences(for: slackSurface).learnedWordCasings
        pipelineC.dictionaryTerms = appState.dictionaryStore.knownWrittenForms()
        pipelineC.eligibleDictionaryWrittenForms = appState.dictionaryStore.correctionSnapshot().map(\.written)
        pipelineC.aiDictionaryTerms = appState.dictionaryStore.cloudDictionaryTerms(limit: 50)
        appState.configureDirectAICleanup(
            on: &pipelineC,
            result: resultC,
            emailMode: .nonEmail,
            aiMode: .localAI,
            session: mockSession
        )
        let taskC = Task { @MainActor in
            await pipelineC.resolve(transcript: rawC, result: resultC, emailMode: .nonEmail)
        }
        for _ in 0..<200 where !probeEntered.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(probeEntered.withLock({ $0 }))
        settings.writingStyleRules = [
            WritingStyleRule(
                id: "app-slack-clean",
                scope: .app,
                appMatch: "Slack",
                polishLevel: "clean",
                openingCase: .sentenceCase,
                trailingPeriod: .always,
                autoBullets: .off,
                enabled: true
            )
        ]
        appState.dictionaryStore.suppress(spoken: "swft")
        await appState.personalizationMemoryStore.setFormatPreferenceSuppressed(id: pythonPrefID, isSuppressed: true)
        semC.signal()
        let outcomeC = await taskC.value
        XCTAssertTrue(outcomeC.cleanup.attempted)
        XCTAssertEqual(outcomeC.cleanup.accepted, true)
        let dispatchedBodyC = try XCTUnwrap(capturedPostBodies.withLock({ $0 }).first)
        XCTAssertTrue(dispatchedBodyC.contains("use sentence-case capitalization"))
        XCTAssertTrue(dispatchedBodyC.contains("end sentences with a period"))
        XCTAssertFalse(dispatchedBodyC.contains("start with a lowercase letter"))
        XCTAssertFalse(dispatchedBodyC.contains("omit the trailing period"))
        XCTAssertFalse(dispatchedBodyC.contains("Swift"))
        XCTAssertEqual(outcomeC.text, "Hello team, swift and python are ready.")

        // Case D: Switching autoBullets to .off at the same polish level mid-probe rejects bulleted AI output.
        settings.writingStyleRules = [
            WritingStyleRule(
                id: "app-slack-clean",
                scope: .app,
                appMatch: "Slack",
                polishLevel: "clean",
                autoBullets: .defaultRule,
                enabled: true
            )
        ]
        capturedPostBodies.withLock { $0.removeAll() }
        AIEngineService.invalidateProbeCache()
        let semD = installSuspendedProbeHandler(
            completion: "- We need to ship the first item\n- The second item\n- The third item tomorrow morning"
        )
        defer { semD.signal() }
        let rawD = "we need to ship the first item the second item and the third item tomorrow morning"
        let resultD = TranscriptionResult(
            text: rawD,
            rawTranscript: rawD,
            duration: 3.0,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: hot.appName,
            targetBundleId: hot.bundleId,
            windowTitle: hot.windowTitle,
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: ContextPacketBuilder.build(transcript: rawD, hot: hot, cold: nil)
        )
        var pipelineD = DictationCleanupPipeline(
            convexClient: appState.convexClient,
            cloudProcessingEnabled: false,
            lowLatencyMode: false,
            isLoggedIn: false,
            hasUnlimitedAccess: false,
            isProEntitlement: false,
            fallbackSenderName: nil,
            recentTexts: []
        )
        pipelineD.polishSettings = settings.dictationPolishSettings
        pipelineD.writingStyleRules = settings.writingStyleRules
        pipelineD.autoPunctuationEnabled = true
        appState.configureDirectAICleanup(
            on: &pipelineD,
            result: resultD,
            emailMode: .nonEmail,
            aiMode: .localAI,
            session: mockSession
        )
        let taskD = Task { @MainActor in
            await pipelineD.resolve(transcript: rawD, result: resultD, emailMode: .nonEmail)
        }
        for _ in 0..<200 where !probeEntered.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(probeEntered.withLock({ $0 }))
        settings.writingStyleRules = [
            WritingStyleRule(
                id: "app-slack-clean",
                scope: .app,
                appMatch: "Slack",
                polishLevel: "clean",
                autoBullets: .off,
                enabled: true
            )
        ]
        semD.signal()
        let outcomeD = await taskD.value
        XCTAssertTrue(outcomeD.cleanup.attempted)
        XCTAssertEqual(outcomeD.cleanup.accepted, false)
        XCTAssertEqual(outcomeD.cleanup.fallbackReason, "disallowed_bullet_list")
        XCTAssertFalse(outcomeD.text.contains("- We need"))
    }

    func testWorkspaceClearClearsPersonalizationInMemoryEvenWhenBackgroundWriteSaveFails() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-WorkspaceClearMemory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        // Verify AppState.clearWorkspace uses infallible clearWorkspaceData() after clearWorkspaceData transaction.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appStateSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/Resonant/App/AppState.swift"),
            encoding: .utf8
        )
        let clearStart = try XCTUnwrap(appStateSource.range(of: "func clearWorkspace() async -> Bool"))
        let clearEnd = try XCTUnwrap(appStateSource.range(of: "private func resumeRuntimeAfterWorkspaceClear(", range: clearStart.upperBound..<appStateSource.endIndex))
        let clearSlice = String(appStateSource[clearStart.lowerBound..<clearEnd.lowerBound])
        XCTAssertTrue(clearSlice.contains("personalizationMemoryStore.clearWorkspaceData()"))
        XCTAssertFalse(clearSlice.contains("personalizationMemoryStore.clearPersonalizationMemory()"))

        let storeURL = tempDir.appendingPathComponent("Resonant.store")
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let memoryStore = PersonalizationMemoryStore()
        await memoryStore.setupAsync(store: dataStore)

        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )
        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        await memoryStore.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, I will send Grafana tomorrow.",
            editedText: "hey team, I'll send Grafana tomorrow",
            rawTranscript: nil,
            corrections: [StoredCorrectionPair(spoken: "grafanna", written: "Grafana", spokenIsRealWord: false)],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true
        ))
        // Add an extra unsaved dirty format preference so dirtyFormatPreferenceIDs is non-empty.
        memoryStore.recordFormatCorrections(
            pasted: "We ship grafana now.",
            edited: "we ship Grafana now",
            context: slackContext,
            capabilities: .correctionDerivedMutations
        )

        struct InjectedBackgroundSaveError: Error {}
        dataStore.preSaveHookForTesting = { operation in
            if operation == "background_write_save" {
                throw InjectedBackgroundSaveError()
            }
        }
        defer { dataStore.preSaveHookForTesting = nil }

        // Simulate AppState.clearWorkspace(): quiesce, wipe central SQLite store, clear memory store, resume.
        await memoryStore.quiesceForWorkspaceClear()
        let wiped = await dataStore.clearWorkspaceData()
        XCTAssertTrue(wiped)
        memoryStore.clearWorkspaceData()
        memoryStore.resumeAfterWorkspaceClear()

        let clearedControls = await memoryStore.controlsSnapshot()
        XCTAssertTrue(clearedControls.entities.isEmpty)
        XCTAssertTrue(clearedControls.styles.isEmpty)
        XCTAssertTrue(clearedControls.formatPreferences.isEmpty)
        XCTAssertTrue(memoryStore.snapshot(for: slackSurface).editExemplars.isEmpty)

        // Even after storage recovers and the resume window settles, zero rows are repersisted or reloaded.
        dataStore.preSaveHookForTesting = nil
        try await Task.sleep(for: .milliseconds(150))
        let reloaded = PersonalizationMemoryStore()
        await reloaded.setupAsync(store: dataStore)
        let reloadedControls = await reloaded.controlsSnapshot()
        XCTAssertTrue(reloadedControls.entities.isEmpty)
        XCTAssertTrue(reloadedControls.styles.isEmpty)
        XCTAssertTrue(reloadedControls.formatPreferences.isEmpty)
        XCTAssertTrue(reloaded.snapshot(for: slackSurface).editExemplars.isEmpty)

        // Standalone Settings reset still requires DB confirmation and rolls back on background_write_save failure.
        await reloaded.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, I will send Grafana tomorrow.",
            editedText: "Hey team, I'll send Grafana tomorrow.",
            rawTranscript: nil,
            corrections: [StoredCorrectionPair(spoken: "grafanna", written: "Grafana", spokenIsRealWord: false)],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true
        ))
        dataStore.preSaveHookForTesting = { operation in
            if operation == "background_write_save" {
                throw InjectedBackgroundSaveError()
            }
        }
        let resetConfirmed = await reloaded.clearPersonalizationMemoryConfirmingPersistence()
        XCTAssertFalse(resetConfirmed)
        XCTAssertFalse(reloaded.snapshot(for: slackSurface).editExemplars.isEmpty)
    }

    func testEditExemplarsEnforceBrowserHostIsolationEmailExclusionAndReloadPersistence() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-BrowserExemplarScope-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let storeURL = tempDir.appendingPathComponent("Resonant.store")
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let memoryStore = PersonalizationMemoryStore()
        await memoryStore.setupAsync(store: dataStore)

        let chromeSlackContext1 = CorrectionObservationContext(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "general | Acme - Slack",
            browserURL: "https://app.slack.com/client/T1/C1",
            contextPacket: nil
        )
        let chromeSlackSurface2 = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "random | Acme - Slack",
            browserURL: "https://app.slack.com/client/T1/C2"
        )
        let chromeDiscordSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "general - Discord",
            browserURL: "https://discord.com/channels/1"
        )
        let chromeDocsSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Q3 Plan - Google Docs",
            browserURL: "https://docs.google.com/document/d/1"
        )
        let chromeUnscopedContext = CorrectionObservationContext(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Untitled Tab",
            browserURL: nil,
            contextPacket: nil
        )
        let chromeUnscopedSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Untitled Tab",
            browserURL: nil
        )
        let chromeGmailContext = CorrectionObservationContext(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Inbox - user@example.com - Gmail",
            browserURL: "https://mail.google.com/mail/u/0/#inbox",
            contextPacket: nil
        )
        let chromeGmailSurface = chromeGmailContext.surface
        let chromeGmailGuideSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Gmail guide",
            browserURL: "https://help.example.com/gmail-guide"
        )
        let nativeSlackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )

        // 1. Chrome Slack edit learns a host+scope exemplar and surfaces ONLY for app.slack.com in Chrome.
        var learnedActivations: [EditExemplarActivation] = []
        memoryStore.onEditExemplarLearned = { learnedActivations.append($0) }
        let slackPair = DictationEditExemplar(
            original: "Hey team, I will send the deck tomorrow.",
            edited: "Hey team, I'll send the deck tomorrow."
        )
        await memoryStore.recordFeedback(DictationFeedbackEvent(
            pastedText: slackPair.original,
            editedText: slackPair.edited,
            rawTranscript: nil,
            corrections: [],
            context: chromeSlackContext1,
            capabilities: .correctionDerivedMutations,
            wasEdited: true
        ))
        XCTAssertEqual(learnedActivations.count, 1)
        XCTAssertEqual(memoryStore.snapshot(for: chromeSlackSurface2).editExemplars, [slackPair])
        XCTAssertEqual(memoryStore.filterActiveEditExemplars([slackPair], for: chromeSlackSurface2), [slackPair])
        for blockedSurface in [chromeDiscordSurface, chromeDocsSurface, chromeUnscopedSurface, chromeGmailSurface, chromeGmailGuideSurface, nativeSlackSurface] {
            XCTAssertTrue(memoryStore.snapshot(for: blockedSurface).editExemplars.isEmpty)
            XCTAssertTrue(memoryStore.filterActiveEditExemplars([slackPair], for: blockedSurface).isEmpty)
        }

        // 2. Gmail and unscoped Chrome edits never record into recentEditExemplars or trigger editLearned whispers.
        learnedActivations.removeAll()
        let gmailPair = DictationEditExemplar(
            original: "Sounds good, I will follow up tomorrow.",
            edited: "Sounds good, I'll follow up tomorrow."
        )
        await memoryStore.recordFeedback(DictationFeedbackEvent(
            pastedText: gmailPair.original,
            editedText: gmailPair.edited,
            rawTranscript: nil,
            corrections: [],
            context: chromeGmailContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true
        ))
        await memoryStore.recordFeedback(DictationFeedbackEvent(
            pastedText: "Please check, I will confirm the numbers.",
            editedText: "Please check, I'll confirm the numbers.",
            rawTranscript: nil,
            corrections: [],
            context: chromeUnscopedContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true
        ))
        XCTAssertTrue(learnedActivations.isEmpty)
        XCTAssertEqual(memoryStore.recentEditExemplars.count, 1)
        XCTAssertTrue(memoryStore.snapshot(for: chromeGmailGuideSurface).editExemplars.isEmpty)

        // 3. Even if a Gmail or legacy browser record exists in memory, title-spoofed browser tabs cannot consume it.
        memoryStore.recentEditExemplars.append(
            PersonalizationMemoryStore.EditExemplarRecord(
                eventID: UUID(),
                surfaceKind: chromeGmailSurface.kind.rawValue,
                appScope: chromeGmailSurface.bundleId,
                surface: chromeGmailSurface,
                exemplar: gmailPair,
                recordedAt: Date()
            )
        )
        memoryStore.recentEditExemplars.append(
            PersonalizationMemoryStore.EditExemplarRecord(
                eventID: UUID(),
                surfaceKind: SurfaceKind.email.rawValue,
                appScope: "com.google.Chrome",
                surface: nil,
                exemplar: DictationEditExemplar(
                    original: "Please review this note now.",
                    edited: "please review this note now"
                ),
                recordedAt: Date()
            )
        )
        XCTAssertTrue(memoryStore.snapshot(for: chromeGmailGuideSurface).editExemplars.isEmpty)
        XCTAssertTrue(memoryStore.filterActiveEditExemplars([gmailPair], for: chromeGmailGuideSurface).isEmpty)

        // 4. Reloading from persisted SwiftData events restores SurfaceDescriptor metadata & host isolation.
        let reloaded = PersonalizationMemoryStore()
        await reloaded.setupAsync(store: dataStore)
        XCTAssertEqual(reloaded.recentEditExemplars.count, 1)
        XCTAssertEqual(reloaded.snapshot(for: chromeSlackSurface2).editExemplars, [slackPair])
        XCTAssertEqual(reloaded.filterActiveEditExemplars([slackPair], for: chromeSlackSurface2), [slackPair])
        for blockedSurface in [chromeDiscordSurface, chromeDocsSurface, chromeUnscopedSurface, chromeGmailSurface, chromeGmailGuideSurface, nativeSlackSurface] {
            XCTAssertTrue(reloaded.snapshot(for: blockedSurface).editExemplars.isEmpty)
            XCTAssertTrue(reloaded.filterActiveEditExemplars([slackPair], for: blockedSurface).isEmpty)
        }
    }

    func testCorporateWebmailExcludedFromEditExemplarsWhilePreservingStyleRouting() async {
        let corpWebmailSurface = SurfaceClassifier.classify(
            appName: "Safari",
            bundleId: "com.apple.Safari",
            windowTitle: "Inbox - Outlook",
            browserURL: "https://portal.corp.example/owa/"
        )
        let corpPortalSurface = SurfaceClassifier.classify(
            appName: "Safari",
            bundleId: "com.apple.Safari",
            windowTitle: "Dashboard - Corp Portal",
            browserURL: "https://portal.corp.example/dashboard"
        )

        // Stricter URL-only writing-style routing stays unchanged while email detection still protects exemplars.
        XCTAssertTrue(EmailContextSupport.isEmailContext(
            appName: corpWebmailSurface.appName,
            bundleId: corpWebmailSurface.bundleId,
            windowTitle: corpWebmailSurface.windowTitle,
            browserURL: corpWebmailSurface.browserURL
        ))
        XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: corpWebmailSurface), .other)
        XCTAssertFalse(PersonalizationMemoryStore.isSurfaceEligibleForEditExemplar(corpWebmailSurface))
        XCTAssertTrue(PersonalizationMemoryStore.isSurfaceEligibleForEditExemplar(corpPortalSurface))

        let memoryStore = PersonalizationMemoryStore()
        let pair = DictationEditExemplar(
            original: "Sounds good, I will send it today.",
            edited: "Sounds good, I'll send it today."
        )
        XCTAssertNil(
            memoryStore.appendEditExemplarIfEligible(
                eventID: UUID(),
                pasted: pair.original,
                edited: pair.edited,
                surface: corpWebmailSurface,
                timestamp: Date(),
                wasEdited: true
            )
        )
        XCTAssertNotNil(
            memoryStore.appendEditExemplarIfEligible(
                eventID: UUID(),
                pasted: pair.original,
                edited: pair.edited,
                surface: corpPortalSurface,
                timestamp: Date(),
                wasEdited: true
            )
        )

        // Even if a persisted/legacy record targets that host, email exemplar suppression blocks snapshot and filter usage.
        XCTAssertTrue(memoryStore.snapshot(for: corpWebmailSurface).editExemplars.isEmpty)
        XCTAssertTrue(memoryStore.filterActiveEditExemplars([pair], for: corpWebmailSurface).isEmpty)
        XCTAssertEqual(memoryStore.snapshot(for: corpPortalSurface).editExemplars, [pair])
        XCTAssertEqual(memoryStore.filterActiveEditExemplars([pair], for: corpPortalSurface), [pair])

        let secretStore = WhisperTestSecretStore()
        let settings = SettingsManager(keychainAccess: secretStore.keychainAccess)
        let prevHipaa = settings.hipaaMode
        let prevAutoLearn = settings.autoLearnVocabularyEnabled
        let prevCleanup = settings.aiDictationCleanupEnabled
        let prevCloudExamples = settings.cloudPersonalizationExamplesEnabled
        let prevPolishOther = settings.polishLevelOther
        let prevRulesJSON = settings.writingStyleRulesJSON
        let prevLocalEndpoint = settings.localAIEndpointURL
        let prevMode = settings.aiProcessingMode
        defer {
            settings.aiProcessingMode = prevMode
            settings.localAIEndpointURL = prevLocalEndpoint
            settings.writingStyleRulesJSON = prevRulesJSON
            settings.polishLevelOther = prevPolishOther
            settings.cloudPersonalizationExamplesEnabled = prevCloudExamples
            settings.aiDictationCleanupEnabled = prevCleanup
            settings.autoLearnVocabularyEnabled = prevAutoLearn
            settings.hipaaMode = prevHipaa
        }

        settings.hipaaMode = false
        settings.autoLearnVocabularyEnabled = true
        settings.aiDictationCleanupEnabled = true
        settings.cloudPersonalizationExamplesEnabled = true
        settings.polishLevelOther = .clean
        settings.writingStyleRules = []
        settings.localAIEndpointURL = LocalAIProviderPreset.ollama.defaultEndpointURL
        settings.aiProcessingMode = AIProcessingMode.localAI.rawValue

        XCTAssertFalse(AIEngineService.canConsumeDirectCleanupEditExemplars(
            settings: settings,
            surface: corpWebmailSurface,
            appleAvailable: true
        ))
        XCTAssertTrue(AIEngineService.canConsumeDirectCleanupEditExemplars(
            settings: settings,
            surface: corpPortalSurface,
            appleAvailable: true
        ))
    }

    func testReloadFiltersNonSemanticEditsBeforeBufferLimit() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("edit-exemplar-reload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }

        let storeURL = tempDir.appendingPathComponent("Resonant.store")
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )
        let baseDate = Date().addingTimeInterval(-3600)
        let bufferLimit = PersonalizationMemoryStore.maxEditExemplarBufferCount
        let seeded = await dataStore.performBackgroundWrite { context in
            context.insert(DictationCorrectionEvent(
                timestamp: baseDate,
                appName: "Slack",
                bundleId: slackSurface.bundleId,
                surfaceKind: slackSurface.kind.rawValue,
                pastedTextPreview: "Hey team, I will send it tomorrow.",
                editedTextPreview: "Hey team, I'll send it tomorrow.",
                hadCorrection: true
            ))
            for offset in 1...bufferLimit {
                context.insert(DictationCorrectionEvent(
                    timestamp: baseDate.addingTimeInterval(TimeInterval(offset)),
                    appName: "Slack",
                    bundleId: slackSurface.bundleId,
                    surfaceKind: slackSurface.kind.rawValue,
                    pastedTextPreview: "Let's meet on Tuesday.",
                    editedTextPreview: "Let's meet on Wednesday.",
                    hadCorrection: true
                ))
            }
            return true
        }
        XCTAssertEqual(seeded, true)

        let syncStore = PersonalizationMemoryStore()
        syncStore.setup(store: dataStore)
        let syncExemplars = syncStore.snapshot(for: slackSurface).editExemplars
        XCTAssertEqual(syncExemplars.count, 1)
        XCTAssertEqual(syncExemplars.first?.edited, "Hey team, I'll send it tomorrow.")

        let asyncStore = PersonalizationMemoryStore()
        await asyncStore.setupAsync(store: dataStore)
        let asyncExemplars = asyncStore.snapshot(for: slackSurface).editExemplars
        XCTAssertEqual(asyncExemplars.count, 1)
        XCTAssertEqual(asyncExemplars.first?.edited, "Hey team, I'll send it tomorrow.")
    }

    func testExemplarReviewSkipsSuppressedAndUnverifiedDictionaryRecords() async {
        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        let store = PersonalizationMemoryStore()
        var reviewCalls = 0
        store.exemplarReviewMode = { .filter }
        store.exemplarReviewer = { _, _ in
            reviewCalls += 1
            return JevExemplarReview(
                policyVersion: JevExemplarReview.currentPolicyVersion,
                model: "jev-test",
                category: .formatting,
                confidence: 0.99,
                meaningPreserved: 0.99,
                reusableStyle: 0.99
            )
        }

        // Unverified dictionary state must block cloud exemplar review.
        store.dictionarySuppressionUnverifiedProvider = { true }
        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, I will send it tomorrow.",
            editedText: "Hey team, I'll send it tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))
        await store.waitForExemplarReviews()
        XCTAssertEqual(store.recentEditExemplars.count, 1)
        XCTAssertEqual(reviewCalls, 0)

        // Suppressed dictionary pairs must also block cloud exemplar review when verified.
        store.dictionarySuppressionUnverifiedProvider = { false }
        store.dictionaryPairSuppressionProvider = { spoken, written in
            spoken.caseInsensitiveCompare("grafana") == .orderedSame
                && written.caseInsensitiveCompare("Grafana") == .orderedSame
        }
        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, I will send grafana tomorrow.",
            editedText: "Hey team, I'll send Grafana tomorrow.",
            rawTranscript: nil,
            corrections: [StoredCorrectionPair(spoken: "grafana", written: "Grafana", spokenIsRealWord: true)],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))
        await store.waitForExemplarReviews()
        XCTAssertEqual(store.recentEditExemplars.count, 2)
        XCTAssertEqual(reviewCalls, 0)

        // Control: non-suppressed edits reach the cloud reviewer normally once verified.
        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, we will ship tomorrow.",
            editedText: "Hey team, we'll ship tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))
        await store.waitForExemplarReviews()
        XCTAssertEqual(store.recentEditExemplars.count, 3)
        XCTAssertEqual(reviewCalls, 1)
    }

    func testMixedEditWithContractionCannotLeakSuppressedPairToReviewWhisperOrPrompt() async {
        let slackSurface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )
        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )

        let pastedMixed = "Hey team, I will google the details tomorrow."
        let editedMixed = "Hey team, I'll Google the details tomorrow."
        let extracted = CorrectionDiffEngine.extractWithSuggestions(
            original: pastedMixed,
            edited: editedMixed
        )
        XCTAssertTrue(extracted.corrections.isEmpty)

        let store = PersonalizationMemoryStore()
        var reviewCalls = 0
        var activations: [EditExemplarActivation] = []
        store.exemplarReviewMode = { .filter }
        store.onEditExemplarLearned = { activations.append($0) }
        store.dictionarySuppressionUnverifiedProvider = { false }
        store.dictionaryPairSuppressionProvider = { spoken, written in
            (spoken.caseInsensitiveCompare("google") == .orderedSame
                && written == "Google")
                || (spoken.caseInsensitiveCompare("google docs") == .orderedSame
                    && written == "Google Docs")
        }
        store.exemplarReviewer = { _, _ in
            reviewCalls += 1
            return JevExemplarReview(
                policyVersion: JevExemplarReview.currentPolicyVersion,
                model: "jev-test",
                category: .formatting,
                confidence: 0.99,
                meaningPreserved: 0.99,
                reusableStyle: 0.99
            )
        }

        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: pastedMixed,
            editedText: editedMixed,
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))
        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, I will open google docs tomorrow.",
            editedText: "Hey team, I'll open Google Docs tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))
        await store.waitForExemplarReviews()

        XCTAssertEqual(reviewCalls, 0)
        XCTAssertTrue(activations.isEmpty)
        XCTAssertTrue(store.snapshot(for: slackSurface).editExemplars.isEmpty)

        // Control: non-suppressed edit reaches review, whisper activation, and snapshot normally.
        await store.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, I will send the details tomorrow.",
            editedText: "Hey team, I'll send the details tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))
        await store.waitForExemplarReviews()

        XCTAssertEqual(reviewCalls, 1)
        XCTAssertEqual(activations.count, 1)
        let snapshotExemplars = store.snapshot(for: slackSurface).editExemplars
        XCTAssertEqual(snapshotExemplars.count, 1)
        XCTAssertEqual(snapshotExemplars.first?.edited, "Hey team, I'll send the details tomorrow.")
    }

    func testExemplarReviewRevalidatesBeforeLaunchAndAfterReviewCompletion() async {
        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        let approvedReview = JevExemplarReview(
            policyVersion: JevExemplarReview.currentPolicyVersion,
            model: "jev-test",
            category: .formatting,
            confidence: 0.99,
            meaningPreserved: 0.99,
            reusableStyle: 0.99
        )

        // 1a. Pre-launch transition to unverified suppression state cancels before calling reviewer.
        let unverifiedStore = PersonalizationMemoryStore()
        var unverifiedCalls = 0
        unverifiedStore.exemplarReviewMode = { .filter }
        unverifiedStore.dictionarySuppressionUnverifiedProvider = { false }
        unverifiedStore.exemplarReviewer = { _, _ in
            unverifiedCalls += 1
            return approvedReview
        }
        let recordedUnverified = await unverifiedStore.recordCorrectionEventReturningExemplar(
            pastedText: "Hey team, I will ship it tomorrow.",
            editedText: "Hey team, I'll ship it tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            wasEdited: true,
            capabilities: .correctionDerivedMutations
        )
        XCTAssertNotNil(recordedUnverified)
        unverifiedStore.dictionarySuppressionUnverifiedProvider = { true }
        await unverifiedStore.waitForExemplarReviews()
        XCTAssertEqual(unverifiedCalls, 0)
        XCTAssertNil(unverifiedStore.recentEditExemplars.first?.review)

        // 1b. Pre-launch transition to suppressed dictionary pair cancels before calling reviewer.
        let suppressedStore = PersonalizationMemoryStore()
        var suppressedCalls = 0
        var suppressedPairActive = false
        suppressedStore.exemplarReviewMode = { .filter }
        suppressedStore.dictionarySuppressionUnverifiedProvider = { false }
        suppressedStore.dictionaryPairSuppressionProvider = { spoken, written in
            suppressedPairActive
                && spoken.caseInsensitiveCompare("google") == .orderedSame
                && written == "Google"
        }
        suppressedStore.exemplarReviewer = { _, _ in
            suppressedCalls += 1
            return approvedReview
        }
        let recordedSuppressed = await suppressedStore.recordCorrectionEventReturningExemplar(
            pastedText: "Hey team, I will google the details tomorrow.",
            editedText: "Hey team, I'll Google the details tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            wasEdited: true,
            capabilities: .correctionDerivedMutations
        )
        XCTAssertNotNil(recordedSuppressed)
        suppressedPairActive = true
        await suppressedStore.waitForExemplarReviews()
        XCTAssertEqual(suppressedCalls, 0)
        XCTAssertNil(suppressedStore.recentEditExemplars.first?.review)

        // 2. Mid-flight transition while reviewer is in flight discards completion and suppresses whisper.
        let inFlightStore = PersonalizationMemoryStore()
        let gate = ExemplarReviewGate()
        var inFlightActivations: [EditExemplarActivation] = []
        inFlightStore.exemplarReviewMode = { .filter }
        inFlightStore.dictionarySuppressionUnverifiedProvider = { false }
        inFlightStore.onEditExemplarLearned = { inFlightActivations.append($0) }
        inFlightStore.exemplarReviewer = { _, _ in
            await gate.enterAndWait()
        }
        await inFlightStore.recordFeedback(DictationFeedbackEvent(
            pastedText: "Hey team, we will ship it tomorrow.",
            editedText: "Hey team, we'll ship it tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            capabilities: .correctionDerivedMutations,
            wasEdited: true,
            didEmitWordLearnNotification: false
        ))
        XCTAssertEqual(inFlightStore.recentEditExemplars.count, 1)
        XCTAssertEqual(inFlightStore.pendingFilteredExemplarNotices.count, 1)
        await gate.waitUntilEntered()
        let entered = await gate.enteredCount
        XCTAssertEqual(entered, 1)
        inFlightStore.dictionarySuppressionUnverifiedProvider = { true }
        await gate.resume(with: approvedReview)
        await inFlightStore.waitForExemplarReviews()

        let finalEntered = await gate.enteredCount
        XCTAssertEqual(finalEntered, 1)
        XCTAssertNil(inFlightStore.recentEditExemplars.first?.review)
        XCTAssertTrue(inFlightActivations.isEmpty)
        XCTAssertTrue(inFlightStore.pendingFilteredExemplarNotices.isEmpty)
    }

    @MainActor
    func testCurlyAndStraightApostrophesMatchSuppressedDictionaryEntries() async throws {
        let pairs = EditExemplarSemanticGuard.alignedChangedTokenPairs(
            original: "Hey team, we will call o\u{2019}neill tomorrow.",
            edited: "Hey team, we\u{2019}ll call O\u{2019}Neill tomorrow."
        )
        XCTAssertTrue(pairs.contains { $0.spoken == "o\u{2019}neill" && $0.written == "O\u{2019}Neill" })
        XCTAssertFalse(pairs.contains { $0.spoken == "will" })

        let dictionaryStore = DictionaryStore()
        dictionaryStore.declineSuggestion(spoken: "o\u{2019}neill", written: "O\u{2019}Neill")
        XCTAssertTrue(dictionaryStore.hasSuppressedMapping(spoken: "o'neill", written: "O'Neill"))
        XCTAssertTrue(dictionaryStore.hasSuppressedMapping(spoken: "o\u{2019}neill", written: "O\u{2019}Neill"))

        let straightStore = DictionaryStore()
        straightStore.declineSuggestion(spoken: "o'neill", written: "O'Neill")
        XCTAssertTrue(straightStore.hasSuppressedMapping(spoken: "o\u{2019}neill", written: "O\u{2019}Neill"))

        let memoryStore = PersonalizationMemoryStore()
        memoryStore.exemplarReviewMode = { .off }
        memoryStore.dictionarySuppressionUnverifiedProvider = { false }
        memoryStore.dictionaryPairSuppressionProvider = { spoken, written in
            dictionaryStore.hasSuppressedMapping(spoken: spoken, written: written)
        }
        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        let straightRecorded = await memoryStore.recordCorrectionEventReturningExemplar(
            pastedText: "Hey team, we will call o'neill tomorrow.",
            editedText: "Hey team, we'll call O'Neill tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            wasEdited: true,
            capabilities: .correctionDerivedMutations
        )
        XCTAssertNotNil(straightRecorded)

        let curlyRecorded = await memoryStore.recordCorrectionEventReturningExemplar(
            pastedText: "Hey team, we will call o\u{2019}neill tomorrow.",
            editedText: "Hey team, we\u{2019}ll call O\u{2019}Neill tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            wasEdited: true,
            capabilities: .correctionDerivedMutations
        )
        XCTAssertNotNil(curlyRecorded)
        XCTAssertTrue(memoryStore.snapshot(for: slackContext.surface).editExemplars.isEmpty)

        // Control: an unsuppressed edit exemplar on the same surface still surfaces in the snapshot.
        let controlRecorded = await memoryStore.recordCorrectionEventReturningExemplar(
            pastedText: "Hey team, we will send the notes tomorrow.",
            editedText: "Hey team, we'll send the notes tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            wasEdited: true,
            capabilities: .correctionDerivedMutations
        )
        XCTAssertNotNil(controlRecorded)
        XCTAssertEqual(memoryStore.snapshot(for: slackContext.surface).editExemplars.count, 1)

        // Auto-learning and learn suggestions stay suppressed across apostrophe variants and SwiftData reload.
        for _ in 0..<3 {
            XCTAssertFalse(dictionaryStore.recordAutoCorrection(
                spoken: "o'neill",
                written: "O'Neill",
                spokenIsRealWord: false,
                writtenIsProperNoun: true
            ))
        }
        XCTAssertTrue(dictionaryStore.hasEntry(spoken: "o'neill"))
        XCTAssertEqual(dictionaryStore.allWords.count, 1)
        XCTAssertEqual(dictionaryStore.applyCorrections(to: "call o'neill back"), "call o'neill back")
        let straightConfirmResult = await dictionaryStore.acceptSuggestionConfirmingPersistence(
            spoken: "o'neill",
            written: "O'Neill"
        )
        XCTAssertFalse(straightConfirmResult)

        for _ in 0..<3 {
            XCTAssertFalse(straightStore.recordAutoCorrection(
                spoken: "o\u{2019}neill",
                written: "O\u{2019}Neill",
                spokenIsRealWord: false,
                writtenIsProperNoun: true
            ))
        }
        XCTAssertTrue(straightStore.hasEntry(spoken: "o\u{2019}neill"))
        XCTAssertEqual(straightStore.allWords.count, 1)
        XCTAssertEqual(straightStore.applyCorrections(to: "call o\u{2019}neill back"), "call o\u{2019}neill back")

        // Persisted suppressed curly entry survives SwiftData setupAsync reload and blocks straight relearning.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-ApostropheSuppress-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }
        let dataStore = DataStore(storeURLOverride: tempDir.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)
        let savedSeed = await dataStore.performBackgroundWrite { context in
            context.insert(DictionaryWord(
                spoken: "o\u{2019}neill",
                written: "O\u{2019}Neill",
                isAutoLearned: true,
                isSuppressed: true
            ))
            return true
        }
        XCTAssertEqual(savedSeed, true)

        let reloadedStore = DictionaryStore()
        await reloadedStore.setupAsync(store: dataStore)
        XCTAssertTrue(reloadedStore.hasEntry(spoken: "o'neill"))
        for _ in 0..<3 {
            XCTAssertFalse(reloadedStore.recordAutoCorrection(
                spoken: "o'neill",
                written: "O'Neill",
                spokenIsRealWord: false,
                writtenIsProperNoun: true
            ))
        }
        XCTAssertEqual(reloadedStore.allWords.count, 1)
        XCTAssertEqual(reloadedStore.applyCorrections(to: "call o'neill back"), "call o'neill back")
        let persistedConfirmResult = await reloadedStore.acceptSuggestionConfirmingPersistence(
            spoken: "o'neill",
            written: "O'Neill"
        )
        XCTAssertFalse(persistedConfirmResult)
    }

    @MainActor
    func testLegacyDuplicateApostropheRowsGiveSuppressionPrecedenceAcrossReloadSyncAndExemplars() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-LegacyDuplicateSuppress-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {}
        }
        let dataStore = DataStore(storeURLOverride: tempDir.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let newer = Date(timeIntervalSince1970: 1_700_001_000)
        let seeded = await dataStore.performBackgroundWrite { context in
            context.insert(DictionaryWord(
                spoken: "o'neill",
                written: "O'Neill",
                createdAt: newer,
                correctedCount: 5,
                isAutoLearned: true,
                isSuppressed: false,
                lastSeenAt: newer
            ))
            context.insert(DictionaryWord(
                spoken: "o\u{2019}neill",
                written: "O\u{2019}Neill",
                createdAt: older,
                correctedCount: 1,
                isAutoLearned: true,
                isSuppressed: true,
                lastSeenAt: older
            ))
            return true
        }
        XCTAssertEqual(seeded, true)

        let reloaded = DictionaryStore()
        await reloaded.setupAsync(store: dataStore)
        XCTAssertTrue(reloaded.hasSuppressedMapping(spoken: "o'neill", written: "O'Neill"))
        XCTAssertTrue(reloaded.hasSuppressedMapping(spoken: "o\u{2019}neill", written: "O\u{2019}Neill"))
        XCTAssertTrue(reloaded.correctionSnapshot().isEmpty)
        XCTAssertEqual(reloaded.applyCorrections(to: "call o'neill back"), "call o'neill back")
        XCTAssertTrue(reloaded.cloudDictionaryTerms().isEmpty)
        XCTAssertTrue(reloaded.vocabularyBoostTerms().isEmpty)

        let memoryStore = PersonalizationMemoryStore()
        memoryStore.exemplarReviewMode = { .off }
        memoryStore.dictionarySuppressionUnverifiedProvider = { false }
        memoryStore.dictionaryPairSuppressionProvider = { spoken, written in
            reloaded.hasSuppressedMapping(spoken: spoken, written: written)
        }
        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil,
            contextPacket: nil
        )
        _ = await memoryStore.recordCorrectionEventReturningExemplar(
            pastedText: "Hey team, we will call o'neill tomorrow.",
            editedText: "Hey team, we'll call O'Neill tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            wasEdited: true,
            capabilities: .correctionDerivedMutations
        )
        _ = await memoryStore.recordCorrectionEventReturningExemplar(
            pastedText: "Hey team, we will call o\u{2019}neill tomorrow.",
            editedText: "Hey team, we\u{2019}ll call O\u{2019}Neill tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            wasEdited: true,
            capabilities: .correctionDerivedMutations
        )
        XCTAssertTrue(memoryStore.snapshot(for: slackContext.surface).editExemplars.isEmpty)

        let control = await memoryStore.recordCorrectionEventReturningExemplar(
            pastedText: "Hey team, we will send the notes tomorrow.",
            editedText: "Hey team, we'll send the notes tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            wasEdited: true,
            capabilities: .correctionDerivedMutations
        )
        XCTAssertNotNil(control)
        XCTAssertEqual(memoryStore.snapshot(for: slackContext.surface).editExemplars.count, 1)

        // Persisted personalization queries must share the same duplicate-apostrophe suppression
        // precedence for both includeSuppressed: false and includeSuppressed: true.
        let seededEntities = await dataStore.performBackgroundWrite { context in
            context.insert(LearnedContextEntity(
                id: UUID(),
                type: ContextEntityType.customTerm.rawValue,
                value: "O'Neill",
                normalizedValue: "o'neill",
                aliasesJSON: #"["o'neill"]"#,
                spokenFormsJSON: #"["O'Neill","o'neill"]"#,
                appScope: slackContext.surface.bundleId,
                siteScope: nil,
                surfaceKind: slackContext.surface.kind.rawValue,
                projectScope: nil,
                confidence: 0.9,
                positiveCount: 4,
                negativeCount: 0,
                source: EvidenceSource.correctionMemory.rawValue,
                isUserPinned: false,
                isSuppressed: false
            ))
            return true
        }
        XCTAssertEqual(seededEntities, true)

        let seedingMemory = PersonalizationMemoryStore()
        seedingMemory.exemplarReviewMode = { .off }
        seedingMemory.dictionarySuppressionUnverifiedProvider = { false }
        await seedingMemory.setupAsync(store: dataStore)
        for _ in 0..<4 {
            await seedingMemory.recordCorrection(
                spoken: "anthropicc",
                written: "Anthropic",
                spokenIsRealWord: false,
                context: slackContext,
                capabilities: .correctionDerivedMutations
            )
        }
        await seedingMemory.saveChanges()
        let persistedEntityStates = await dataStore.fetchMappedInBackground(
            FetchDescriptor<LearnedContextEntity>()
        ) { ($0.value, $0.isSuppressed, $0.positiveCount) }
        XCTAssertTrue(persistedEntityStates.contains { $0.0 == "O'Neill" && !$0.1 && $0.2 >= 4 })
        XCTAssertTrue(persistedEntityStates.contains { $0.0 == "Anthropic" && !$0.1 && $0.2 >= 4 })

        let queryEngine = WorkspaceQueryEngine(dataStore: dataStore)
        for includeSuppressed in [false, true] {
            let queryResult = await queryEngine.personalizationMemory(
                WorkspaceQueryEngine.PersonalizationMemoryParams(
                    includeSuppressed: includeSuppressed,
                    limit: 50
                )
            )
            XCTAssertFalse(queryResult.terms.contains {
                $0.value == "O'Neill"
                    || $0.value.caseInsensitiveCompare("o'neill") == .orderedSame
                    || $0.aliases.contains { $0.caseInsensitiveCompare("o'neill") == .orderedSame }
                    || $0.spokenForms.contains { $0.caseInsensitiveCompare("o'neill") == .orderedSame }
            })
            XCTAssertTrue(queryResult.terms.contains { $0.value == "Anthropic" })
        }

        // Workspace sync carrying both duplicate apostrophe rows likewise gives suppression precedence.
        let straightRow = DictionaryWord(
            spoken: "o'neill",
            written: "O'Neill",
            createdAt: newer,
            correctedCount: 5,
            isAutoLearned: true,
            isSuppressed: false,
            lastSeenAt: newer
        )
        let curlyRow = DictionaryWord(
            spoken: "o\u{2019}neill",
            written: "O\u{2019}Neill",
            createdAt: older,
            correctedCount: 1,
            isAutoLearned: true,
            isSuppressed: true,
            lastSeenAt: older
        )
        let syncedStore = DictionaryStore()
        syncedStore.mergeWorkspaceWords([
            DictionaryStore.WorkspaceWord(word: straightRow),
            DictionaryStore.WorkspaceWord(word: curlyRow),
        ])
        XCTAssertTrue(syncedStore.hasSuppressedMapping(spoken: "o'neill", written: "O'Neill"))
        XCTAssertTrue(syncedStore.correctionSnapshot().isEmpty)
        XCTAssertTrue(syncedStore.cloudDictionaryTerms().isEmpty)
        XCTAssertTrue(syncedStore.vocabularyBoostTerms().isEmpty)
    }

    @MainActor
    func testReconciliationIsOrderIndependentAcrossAllSixThreeRowPermutations() {
        let t50 = Date(timeIntervalSince1970: 1_700_000_050)
        let t100 = Date(timeIntervalSince1970: 1_700_000_100)
        let t200 = Date(timeIntervalSince1970: 1_700_000_200)
        let t300 = Date(timeIntervalSince1970: 1_700_000_300)
        let permutations = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
        let dummyStore = DataStore(
            storeURLOverride: FileManager.default.temporaryDirectory
                .appendingPathComponent("Resonant-ReconcilePermutations-\(UUID().uuidString).store")
        )

        let autoRows = [
            DictionaryWord(
                spoken: "o'neill",
                written: "O'Neill",
                createdAt: t100,
                correctedCount: 1,
                isAutoLearned: true,
                isSuppressed: true,
                lastSeenAt: t100
            ),
            DictionaryWord(
                spoken: "o'neill",
                written: "O'Neil",
                createdAt: t200,
                correctedCount: 2,
                isAutoLearned: true,
                isSuppressed: false,
                lastSeenAt: t200
            ),
            DictionaryWord(
                spoken: "o'neill",
                written: "O'Neill",
                createdAt: t300,
                correctedCount: 5,
                isAutoLearned: true,
                isSuppressed: false,
                lastSeenAt: t300
            ),
        ]
        for permutation in permutations {
            let ordered = permutation.map { autoRows[$0] }
            let setupStore = DictionaryStore()
            setupStore.applySetupSnapshots(
                ordered.map(DictionaryStore.WordSnapshot.init(word:)),
                store: dummyStore
            )
            XCTAssertEqual(setupStore.words["o'neill"]?.written, "O'Neil")
            XCTAssertEqual(setupStore.words["o'neill"]?.isSuppressed, false)

            let syncStore = DictionaryStore()
            syncStore.mergeWorkspaceWords(ordered.map(DictionaryStore.WorkspaceWord.init(word:)))
            XCTAssertEqual(syncStore.words["o'neill"]?.written, "O'Neil")
            XCTAssertEqual(syncStore.words["o'neill"]?.isSuppressed, false)
        }

        let manualRows = [
            DictionaryWord(
                spoken: "o'neill",
                written: "O'Neill",
                createdAt: t100,
                correctedCount: 1,
                isAutoLearned: true,
                isSuppressed: true,
                lastSeenAt: t100
            ),
            DictionaryWord(
                spoken: "o'neill",
                written: "O'Neill",
                createdAt: t50,
                correctedCount: 0,
                isAutoLearned: false,
                isSuppressed: false,
                lastSeenAt: t50
            ),
            DictionaryWord(
                spoken: "o'neill",
                written: "O'Neill",
                createdAt: t300,
                correctedCount: 5,
                isAutoLearned: true,
                isSuppressed: false,
                lastSeenAt: t300
            ),
        ]
        for permutation in permutations {
            let ordered = permutation.map { manualRows[$0] }
            let setupStore = DictionaryStore()
            setupStore.applySetupSnapshots(
                ordered.map(DictionaryStore.WordSnapshot.init(word:)),
                store: dummyStore
            )
            XCTAssertEqual(setupStore.words["o'neill"]?.written, "O'Neill")
            XCTAssertEqual(setupStore.words["o'neill"]?.isAutoLearned, false)
            XCTAssertEqual(setupStore.words["o'neill"]?.isSuppressed, false)

            let syncStore = DictionaryStore()
            syncStore.mergeWorkspaceWords(ordered.map(DictionaryStore.WorkspaceWord.init(word:)))
            XCTAssertEqual(syncStore.words["o'neill"]?.written, "O'Neill")
            XCTAssertEqual(syncStore.words["o'neill"]?.isAutoLearned, false)
            XCTAssertEqual(syncStore.words["o'neill"]?.isSuppressed, false)
        }

        let manualStraight = manualRows[1]
        let curlySuppressed = DictionaryWord(
            spoken: "o\u{2019}neill",
            written: "O\u{2019}Neill",
            createdAt: t200,
            correctedCount: 1,
            isAutoLearned: true,
            isSuppressed: true,
            lastSeenAt: t200
        )
        for ordered in [[manualStraight, curlySuppressed], [curlySuppressed, manualStraight]] {
            let setupStore = DictionaryStore()
            setupStore.applySetupSnapshots(
                ordered.map(DictionaryStore.WordSnapshot.init(word:)),
                store: dummyStore
            )
            XCTAssertEqual(setupStore.words["o'neill"]?.isAutoLearned, false)
            XCTAssertEqual(setupStore.words["o'neill"]?.isSuppressed, false)
            XCTAssertNil(setupStore.words["o\u{2019}neill"])
            XCTAssertFalse(setupStore.hasSuppressedMapping(spoken: "o'neill", written: "O'Neill"))

            let syncStore = DictionaryStore()
            syncStore.mergeWorkspaceWords(ordered.map(DictionaryStore.WorkspaceWord.init(word:)))
            XCTAssertEqual(syncStore.words["o'neill"]?.isAutoLearned, false)
            XCTAssertEqual(syncStore.words["o'neill"]?.isSuppressed, false)
            XCTAssertNil(syncStore.words["o\u{2019}neill"])
            XCTAssertFalse(syncStore.hasSuppressedMapping(spoken: "o'neill", written: "O'Neill"))
        }
    }

    @MainActor
    func testAutoLearnProtectsManualApostropheVariantsAndUnrelatedSuppressions() {
        let manualStore = DictionaryStore()
        manualStore.add(spoken: "o\u{2019}neill", written: "O\u{2019}Neill")
        XCTAssertFalse(manualStore.recordAutoCorrection(
            spoken: "o'neill",
            written: "O'Neil",
            spokenIsRealWord: false,
            writtenIsProperNoun: true
        ))
        XCTAssertEqual(manualStore.words["o\u{2019}neill"]?.written, "O\u{2019}Neill")
        XCTAssertEqual(manualStore.words["o\u{2019}neill"]?.isAutoLearned, false)
        XCTAssertNil(manualStore.words["o'neill"])

        let suppressedCurlyStore = DictionaryStore()
        suppressedCurlyStore.declineSuggestion(spoken: "o\u{2019}neill", written: "O\u{2019}Neill")
        XCTAssertTrue(suppressedCurlyStore.recordAutoCorrection(
            spoken: "o'neill",
            written: "O'Neil",
            spokenIsRealWord: false,
            writtenIsProperNoun: true
        ))
        XCTAssertEqual(suppressedCurlyStore.words["o'neill"]?.written, "O'Neil")
        XCTAssertEqual(suppressedCurlyStore.words["o\u{2019}neill"]?.written, "O\u{2019}Neill")
        XCTAssertEqual(suppressedCurlyStore.words["o\u{2019}neill"]?.isSuppressed, true)
        XCTAssertTrue(suppressedCurlyStore.hasSuppressedMapping(spoken: "o'neill", written: "O'Neill"))
        XCTAssertFalse(suppressedCurlyStore.recordAutoCorrection(
            spoken: "o'neill",
            written: "O'Neill",
            spokenIsRealWord: false,
            writtenIsProperNoun: true
        ))

        XCTAssertTrue(suppressedCurlyStore.recordAutoCorrection(
            spoken: "o'neill",
            written: "O'Neal",
            spokenIsRealWord: false,
            writtenIsProperNoun: true
        ))
        XCTAssertEqual(suppressedCurlyStore.words["o'neill"]?.written, "O'Neal")
        XCTAssertEqual(suppressedCurlyStore.words["o\u{2019}neill"]?.written, "O\u{2019}Neill")
        XCTAssertEqual(suppressedCurlyStore.words["o\u{2019}neill"]?.isSuppressed, true)
        XCTAssertTrue(suppressedCurlyStore.hasSuppressedMapping(spoken: "o'neill", written: "O'Neill"))

        let dualStore = DictionaryStore()
        let suppressedStraight = DictionaryWord(
            spoken: "o'neill",
            written: "O'Neill",
            correctedCount: 1,
            isAutoLearned: true,
            isSuppressed: true
        )
        let activeCurly = DictionaryWord(
            spoken: "o\u{2019}neill",
            written: "O\u{2019}Neil",
            correctedCount: 1,
            isAutoLearned: true,
            isSuppressed: false
        )
        dualStore.mergeWorkspaceWords([
            DictionaryStore.WorkspaceWord(word: suppressedStraight),
            DictionaryStore.WorkspaceWord(word: activeCurly),
        ])
        XCTAssertTrue(dualStore.recordAutoCorrection(
            spoken: "o'neill",
            written: "O'Neal",
            spokenIsRealWord: false,
            writtenIsProperNoun: true
        ))
        XCTAssertEqual(dualStore.words["o\u{2019}neill"]?.written, "O'Neal")
        XCTAssertEqual(dualStore.words["o\u{2019}neill"]?.isSuppressed, false)
        XCTAssertEqual(dualStore.words["o'neill"]?.written, "O'Neill")
        XCTAssertEqual(dualStore.words["o'neill"]?.isSuppressed, true)
        XCTAssertTrue(dualStore.hasSuppressedMapping(spoken: "o'neill", written: "O'Neill"))
        XCTAssertEqual(dualStore.applyCorrections(to: "call o'neill back"), "call O'Neal back")
        XCTAssertEqual(dualStore.applyCorrections(to: "call o\u{2019}neill back"), "call O'Neal back")

        // Explicit conflicting manual mappings stay scoped to their own apostrophe spelling
        // and apply in a single pass without cascading swaps.
        let manualConflictStore = DictionaryStore()
        manualConflictStore.add(spoken: "o'neill", written: "O'Neill")
        manualConflictStore.add(spoken: "o\u{2019}neill", written: "O\u{2019}Neil")
        XCTAssertEqual(
            manualConflictStore.applyCorrections(to: "o'neill and o\u{2019}neill"),
            "O'Neill and O\u{2019}Neil"
        )

        let swapConflictStore = DictionaryStore()
        swapConflictStore.add(spoken: "o'neill", written: "O\u{2019}Neill")
        swapConflictStore.add(spoken: "o\u{2019}neill", written: "O'Neill")
        XCTAssertEqual(
            swapConflictStore.applyCorrections(to: "o'neill and o\u{2019}neill"),
            "O\u{2019}Neill and O'Neill"
        )
    }

    @MainActor
    func testStaleSuggestionDeclineDoesNotSuppressDifferentActiveCorrection() {
        let store = DictionaryStore()
        XCTAssertTrue(store.recordAutoCorrection(
            spoken: "teece",
            written: "Teece",
            spokenIsRealWord: false,
            writtenIsProperNoun: true
        ))
        store.declineSuggestion(spoken: "teece", written: "Thijs")
        XCTAssertEqual(store.words["teece"]?.written, "Teece")
        XCTAssertEqual(store.words["teece"]?.isSuppressed, false)
        XCTAssertFalse(store.hasSuppressedMapping(spoken: "teece", written: "Teece"))
        XCTAssertEqual(store.applyCorrections(to: "ping teece"), "ping Teece")

        XCTAssertTrue(store.recordAutoCorrection(
            spoken: "o'neill",
            written: "O'Neil",
            spokenIsRealWord: false,
            writtenIsProperNoun: true
        ))
        store.declineSuggestion(spoken: "o'neill", written: "O'Neill")
        XCTAssertEqual(store.words["o'neill"]?.written, "O'Neil")
        XCTAssertEqual(store.words["o'neill"]?.isSuppressed, false)
        XCTAssertFalse(store.hasSuppressedMapping(spoken: "o'neill", written: "O'Neill"))

        let variantStore = DictionaryStore()
        let activeExact = DictionaryWord(
            spoken: "o'neill",
            written: "O'Neil",
            correctedCount: 1,
            isAutoLearned: true,
            isSuppressed: false
        )
        let activeCurly = DictionaryWord(
            spoken: "o\u{2019}neill",
            written: "O\u{2019}Neill",
            correctedCount: 1,
            isAutoLearned: true,
            isSuppressed: false
        )
        variantStore.mergeWorkspaceWords([
            DictionaryStore.WorkspaceWord(word: activeExact),
            DictionaryStore.WorkspaceWord(word: activeCurly),
        ])
        variantStore.declineSuggestion(spoken: "o'neill", written: "O'Neill")
        XCTAssertEqual(variantStore.words["o'neill"]?.written, "O'Neil")
        XCTAssertEqual(variantStore.words["o'neill"]?.isSuppressed, false)
        XCTAssertEqual(variantStore.words["o\u{2019}neill"]?.written, "O\u{2019}Neill")
        XCTAssertEqual(variantStore.words["o\u{2019}neill"]?.isSuppressed, true)
    }

    @MainActor
    func testApostropheLookupPreservesPunctuationPrefixedManualEntries() {
        let store = DictionaryStore()
        let apiTrailing = DictionaryWord(
            spoken: "api.",
            written: "API",
            correctedCount: 1,
            isAutoLearned: true,
            isSuppressed: false
        )
        store.mergeWorkspaceWords([DictionaryStore.WorkspaceWord(word: apiTrailing)])
        store.add(spoken: ".net", written: "dotnet")
        store.add(spoken: "net.", written: "netdot")
        store.add(spoken: ".o'neill", written: "dotoneill")
        store.add(spoken: "o'neill.", written: "oneilldot")

        XCTAssertFalse(store.hasEntry(spoken: "net"))
        XCTAssertFalse(store.hasEntry(spoken: "o'neill"))
        XCTAssertFalse(store.hasEntry(spoken: "api"))

        store.recordUncorrected(spoken: "net")
        store.recordUncorrected(spoken: "o'neill")
        store.recordUncorrected(spoken: "api")
        XCTAssertEqual(store.words["api."]?.seenUncorrectedCount, 0)
        XCTAssertEqual(store.words["api."]?.isSuppressed, false)

        _ = store.recordAutoCorrection(
            spoken: "net",
            written: "Net",
            spokenIsRealWord: false,
            writtenIsProperNoun: true
        )
        _ = store.recordAutoCorrection(
            spoken: "o'neill",
            written: "O'Neill",
            spokenIsRealWord: false,
            writtenIsProperNoun: true
        )
        _ = store.recordAutoCorrection(
            spoken: "api",
            written: "Api",
            spokenIsRealWord: false,
            writtenIsProperNoun: true
        )

        store.recordUncorrected(spoken: "net")
        store.recordUncorrected(spoken: "o'neill")
        store.recordUncorrected(spoken: "api")

        XCTAssertEqual(store.words[".net"]?.written, "dotnet")
        XCTAssertEqual(store.words[".net"]?.isAutoLearned, false)
        XCTAssertEqual(store.words["net."]?.written, "netdot")
        XCTAssertEqual(store.words["net."]?.isAutoLearned, false)
        XCTAssertEqual(store.words["net"]?.written, "Net")
        XCTAssertEqual(store.words[".o'neill"]?.written, "dotoneill")
        XCTAssertEqual(store.words[".o'neill"]?.isAutoLearned, false)
        XCTAssertEqual(store.words["o'neill."]?.written, "oneilldot")
        XCTAssertEqual(store.words["o'neill."]?.isAutoLearned, false)
        XCTAssertEqual(store.words["o'neill"]?.written, "O'Neill")
        XCTAssertEqual(store.words["api."]?.written, "API")
        XCTAssertEqual(store.words["api."]?.isSuppressed, false)
        XCTAssertEqual(store.words["api."]?.seenUncorrectedCount, 0)
        XCTAssertEqual(store.words["api"]?.written, "Api")
        XCTAssertEqual(store.words["api"]?.seenUncorrectedCount, 1)

        let declineStore = DictionaryStore()
        declineStore.mergeWorkspaceWords([DictionaryStore.WorkspaceWord(word: apiTrailing)])
        declineStore.add(spoken: ".net", written: "dotnet")
        declineStore.add(spoken: "net.", written: "netdot")
        declineStore.add(spoken: ".o'neill", written: "dotoneill")
        declineStore.add(spoken: "o'neill.", written: "oneilldot")

        declineStore.declineSuggestion(spoken: "net", written: "Net")
        declineStore.declineSuggestion(spoken: "o'neill", written: "O'Neill")
        declineStore.declineSuggestion(spoken: "api", written: "API")

        XCTAssertEqual(declineStore.words[".net"]?.isSuppressed, false)
        XCTAssertEqual(declineStore.words["net."]?.isSuppressed, false)
        XCTAssertEqual(declineStore.words[".o'neill"]?.isSuppressed, false)
        XCTAssertEqual(declineStore.words["o'neill."]?.isSuppressed, false)
        XCTAssertEqual(declineStore.words["api."]?.written, "API")
        XCTAssertEqual(declineStore.words["api."]?.isSuppressed, false)
        XCTAssertEqual(declineStore.words["net"]?.isSuppressed, true)
        XCTAssertEqual(declineStore.words["o'neill"]?.isSuppressed, true)
        XCTAssertEqual(declineStore.words["api"]?.isSuppressed, true)
    }

    @MainActor
    func testDirectLocalAIRejectsEndpointPathDriftDuringProbe() async throws {
        XCTAssertNotEqual(
            LocalAIMeetingRefiner.normalizedEndpointIdentity(of: "https://gateway.example/team-a/v1"),
            LocalAIMeetingRefiner.normalizedEndpointIdentity(of: "https://gateway.example/team-b/v1")
        )
        XCTAssertEqual(
            LocalAIMeetingRefiner.normalizedEndpointIdentity(of: "https://GATEWAY.EXAMPLE:443/team-a/v1/"),
            LocalAIMeetingRefiner.normalizedEndpointIdentity(of: "https://gateway.example/team-a/v1")
        )

        let settings = SettingsManager.shared
        let prevHipaa = settings.hipaaMode
        let prevAutoLearn = settings.autoLearnVocabularyEnabled
        let prevCleanup = settings.aiDictationCleanupEnabled
        let prevMode = settings.aiProcessingMode
        let prevLocalEndpoint = settings.localAIEndpointURL
        let prevLocalModel = settings.localAIModelName
        defer {
            WhisperProbeURLProtocol.handler = nil
            WhisperProbeURLProtocol.errorHandler = nil
            AIEngineService.invalidateProbeCache()
            settings.localAIModelName = prevLocalModel
            settings.localAIEndpointURL = prevLocalEndpoint
            settings.aiProcessingMode = prevMode
            settings.aiDictationCleanupEnabled = prevCleanup
            settings.autoLearnVocabularyEnabled = prevAutoLearn
            settings.hipaaMode = prevHipaa
        }

        settings.hipaaMode = false
        settings.autoLearnVocabularyEnabled = true
        settings.aiDictationCleanupEnabled = true
        settings.aiProcessingMode = AIProcessingMode.localAI.rawValue
        settings.localAIEndpointURL = "https://gateway.example/team-a/v1"
        settings.localAIModelName = "llama3.2"

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WhisperProbeURLProtocol.self]
        let mockSession = URLSession(configuration: config)

        let probeEntered = OSAllocatedUnfairLock<Bool>(initialState: false)
        let probeRelease = OSAllocatedUnfairLock<DispatchSemaphore?>(initialState: nil)
        let completionPaths = OSAllocatedUnfairLock<[String]>(initialState: [])
        let driftUserCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let payloadData = try JSONSerialization.data(
            withJSONObject: ["choices": [["message": ["content": "Cleaned text."]]]]
        )

        func installProbeHandler() -> DispatchSemaphore {
            probeEntered.withLock { $0 = false }
            let sem = DispatchSemaphore(value: 0)
            probeRelease.withLock { $0 = sem }
            WhisperProbeURLProtocol.errorHandler = nil
            WhisperProbeURLProtocol.handler = { req in
                let path = req.url?.path ?? ""
                if path == "/team-a/v1/models" {
                    probeEntered.withLock { $0 = true }
                    _ = sem.wait(timeout: .now() + 5)
                    return (200, Data("{\"data\":[{\"id\":\"llama3.2\"}]}".utf8))
                }
                if path.hasSuffix("/chat/completions") {
                    completionPaths.withLock { $0.append(path) }
                    return (200, payloadData)
                }
                return (404, Data())
            }
            return sem
        }
        defer { probeRelease.withLock { $0?.signal() } }

        // Baseline: unchanged /team-a/v1 endpoint dispatches cleanly.
        AIEngineService.invalidateProbeCache()
        let baselineSem = installProbeHandler()
        baselineSem.signal()
        let baselinePrompts = OSAllocatedUnfairLock<[(String, String?)]>(initialState: [])
        let baselineResult = await AIEngineService.complete(
            system: "Clean.",
            userProvider: { engine, endpointURL in
                baselinePrompts.withLock { $0.append((engine, endpointURL)) }
                return "Clean me."
            },
            task: .dictationCleanup,
            settings: settings,
            session: mockSession,
            appleCompletionOverride: { _, _ in nil }
        )
        XCTAssertNotNil(baselineResult)
        let recordedPrompts = baselinePrompts.withLock { $0 }
        XCTAssertEqual(recordedPrompts.map(\.0), ["local_ai"])
        XCTAssertEqual(recordedPrompts.map(\.1), ["https://gateway.example/team-a/v1"])
        XCTAssertEqual(completionPaths.withLock { $0 }, ["/team-a/v1/chat/completions"])

        // Switching only the endpoint path from /team-a/v1 to /team-b/v1 during probing must abort
        // before invoking userProvider("local_ai", ...) or posting to /team-a/v1/chat/completions.
        AIEngineService.invalidateProbeCache()
        let driftSem = installProbeHandler()
        let driftTask = Task { @MainActor in
            await AIEngineService.complete(
                system: "Clean.",
                userProvider: { _, _ in
                    driftUserCalled.withLock { $0 = true }
                    return "Clean me."
                },
                task: .dictationCleanup,
                settings: settings,
                session: mockSession,
                appleCompletionOverride: { _, _ in nil }
            )
        }
        for _ in 0..<200 where !probeEntered.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(probeEntered.withLock { $0 })
        settings.localAIEndpointURL = "https://gateway.example/team-b/v1"
        driftSem.signal()
        let driftResult = await driftTask.value
        XCTAssertNil(driftResult)
        XCTAssertFalse(driftUserCalled.withLock { $0 })
        XCTAssertEqual(completionPaths.withLock { $0 }, ["/team-a/v1/chat/completions"])
    }

    @MainActor
    func testProbeAutodetectsLMStudioWhenOllamaDefaultHasTrailingSlash() async {
        let settings = SettingsManager.shared
        let prevHipaa = settings.hipaaMode
        let prevMode = settings.aiProcessingMode
        let prevPreset = settings.localAIProviderPreset
        let prevLocalEndpoint = settings.localAIEndpointURL
        defer {
            WhisperProbeURLProtocol.handler = nil
            WhisperProbeURLProtocol.errorHandler = nil
            AIEngineService.invalidateProbeCache()
            settings.localAIEndpointURL = prevLocalEndpoint
            settings.localAIProviderPreset = prevPreset
            settings.aiProcessingMode = prevMode
            settings.hipaaMode = prevHipaa
        }

        AIEngineService.invalidateProbeCache()
        settings.hipaaMode = false
        settings.aiProcessingMode = AIProcessingMode.auto.rawValue
        settings.localAIProviderPreset = LocalAIProviderPreset.ollama.rawValue
        settings.localAIEndpointURL = "http://127.0.0.1:11434/v1/"

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WhisperProbeURLProtocol.self]
        let mockSession = URLSession(configuration: config)

        let probedPorts = OSAllocatedUnfairLock<[Int?]>(initialState: [])
        WhisperProbeURLProtocol.errorHandler = nil
        WhisperProbeURLProtocol.handler = { req in
            probedPorts.withLock { $0.append(req.url?.port) }
            if req.url?.port == 11434 {
                return (503, Data())
            }
            if req.url?.port == 1234, req.url?.path == "/v1/models" {
                return (200, Data("{\"data\":[{\"id\":\"qwen2.5-7b-instruct\"}]}".utf8))
            }
            return (404, Data())
        }

        let capabilities = await AIEngineService.probeCapabilities(
            settings: settings,
            allowCache: false,
            session: mockSession
        )
        XCTAssertTrue(capabilities.localAIReachable)
        XCTAssertEqual(capabilities.localAIPreset, .lmStudio)
        XCTAssertEqual(capabilities.localAIEndpointURL, LocalAIProviderPreset.lmStudio.defaultEndpointURL)
        XCTAssertTrue(capabilities.localAIUsedAutodetectedLoopback)
        XCTAssertEqual(capabilities.detectedLocalModels, ["qwen2.5-7b-instruct"])
        XCTAssertTrue(probedPorts.withLock { $0.contains(11434) && $0.contains(1234) })
    }

    @MainActor
    func testDeletingOrUpdatingManualEntryRemovesShadowedApostropheDuplicateAcrossReloadWhilePreservingDistinctTargets() async throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-ShadowedDuplicates-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: rootDir)
            } catch {}
        }

        @MainActor
        func makeReadyStore(name: String) async throws -> Resonant.DataStore {
            let dir = rootDir.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let store = DataStore(storeURLOverride: dir.appendingPathComponent("Resonant.store"))
            await store.setup()
            XCTAssertTrue(store.isReady)
            return store
        }

        @MainActor
        func fetchRows(
            in store: Resonant.DataStore
        ) async -> [(id: UUID, spoken: String, written: String, isAutoLearned: Bool, isSuppressed: Bool)] {
            await store.fetchMappedInBackground(
                FetchDescriptor<DictionaryWord>()
            ) { ($0.id, $0.spoken, $0.written, $0.isAutoLearned, $0.isSuppressed) }
        }

        let ts = Date(timeIntervalSince1970: 1_700_002_000)

        // 1. Deleting the winning manual entry also deletes its shadowed auto-learned apostrophe duplicate.
        let store1 = try await makeReadyStore(name: "case1-remove")
        let learnedID1 = UUID()
        let manualID1 = UUID()
        let seeded1 = await store1.performBackgroundWrite { context in
            context.insert(DictionaryWord(
                id: learnedID1,
                spoken: "o\u{2019}neill",
                written: "O\u{2019}Neill",
                createdAt: ts,
                correctedCount: 5,
                isAutoLearned: true,
                isSuppressed: false,
                lastSeenAt: ts
            ))
            context.insert(DictionaryWord(
                id: manualID1,
                spoken: "o'neill",
                written: "O'Neill",
                createdAt: ts,
                correctedCount: 0,
                isAutoLearned: false,
                isSuppressed: false,
                lastSeenAt: ts
            ))
            return true
        }
        XCTAssertEqual(seeded1, true)

        let dict1 = DictionaryStore()
        await dict1.setupAsync(store: store1)
        let deleted1 = OSAllocatedUnfairLock<[[UUID]]>(initialState: [])
        dict1.onWordsDeleted = { ids in deleted1.withLock { $0.append(ids) } }
        XCTAssertEqual(dict1.allWords.map(\.id), [manualID1])
        dict1.remove(spoken: "o'neill")
        await dict1.waitForScheduledAndActivePersistence()
        let batches1 = deleted1.withLock { $0 }
        XCTAssertEqual(batches1.count, 1)
        XCTAssertEqual(Set(batches1[0]), Set([manualID1, learnedID1]))
        let rowsAfterDelete1 = await fetchRows(in: store1)
        XCTAssertTrue(rowsAfterDelete1.isEmpty)

        let reloaded1 = DictionaryStore()
        await reloaded1.setupAsync(store: store1)
        XCTAssertTrue(reloaded1.allWords.isEmpty)
        XCTAssertEqual(reloaded1.applyCorrections(to: "call o'neill and o\u{2019}neill"), "call o'neill and o\u{2019}neill")

        // 2. Deleting a duplicated pair preserves another apostrophe variant with a distinct target.
        let store2 = try await makeReadyStore(name: "case2-distinct-target")
        let learnedID2 = UUID()
        let manualID2 = UUID()
        let distinctID2 = UUID()
        let seeded2 = await store2.performBackgroundWrite { context in
            context.insert(DictionaryWord(
                id: learnedID2,
                spoken: "o\u{2019}neill",
                written: "O\u{2019}Neill",
                createdAt: ts,
                correctedCount: 5,
                isAutoLearned: true,
                isSuppressed: false,
                lastSeenAt: ts
            ))
            context.insert(DictionaryWord(
                id: manualID2,
                spoken: "o'neill",
                written: "O'Neill",
                createdAt: ts,
                correctedCount: 0,
                isAutoLearned: false,
                isSuppressed: false,
                lastSeenAt: ts
            ))
            context.insert(DictionaryWord(
                id: distinctID2,
                spoken: "o\u{2019}neill",
                written: "O\u{2019}Neil",
                createdAt: ts,
                correctedCount: 0,
                isAutoLearned: false,
                isSuppressed: false,
                lastSeenAt: ts
            ))
            return true
        }
        XCTAssertEqual(seeded2, true)

        let dict2 = DictionaryStore()
        await dict2.setupAsync(store: store2)
        let deleted2 = OSAllocatedUnfairLock<[[UUID]]>(initialState: [])
        dict2.onWordsDeleted = { ids in deleted2.withLock { $0.append(ids) } }
        dict2.remove(spoken: "o'neill")
        await dict2.waitForScheduledAndActivePersistence()
        let batches2 = deleted2.withLock { $0 }
        XCTAssertEqual(batches2.count, 1)
        XCTAssertEqual(Set(batches2[0]), Set([manualID2, learnedID2]))
        let rowsAfterDelete2 = await fetchRows(in: store2)
        XCTAssertEqual(rowsAfterDelete2.count, 1)
        XCTAssertEqual(rowsAfterDelete2.first?.id, distinctID2)
        XCTAssertEqual(rowsAfterDelete2.first?.written, "O\u{2019}Neil")

        let reloaded2 = DictionaryStore()
        await reloaded2.setupAsync(store: store2)
        XCTAssertEqual(reloaded2.allWords.map(\.id), [distinctID2])
        XCTAssertEqual(reloaded2.applyCorrections(to: "call o\u{2019}neill"), "call O\u{2019}Neil")

        // 3. Updating a manual entry removes its shadowed auto-learned duplicate so the old target never returns.
        let store3 = try await makeReadyStore(name: "case3-update")
        let learnedID3 = UUID()
        let manualID3 = UUID()
        let seeded3 = await store3.performBackgroundWrite { context in
            context.insert(DictionaryWord(
                id: learnedID3,
                spoken: "o\u{2019}neill",
                written: "O\u{2019}Neill",
                createdAt: ts,
                correctedCount: 5,
                isAutoLearned: true,
                isSuppressed: false,
                lastSeenAt: ts
            ))
            context.insert(DictionaryWord(
                id: manualID3,
                spoken: "o'neill",
                written: "O'Neill",
                createdAt: ts,
                correctedCount: 0,
                isAutoLearned: false,
                isSuppressed: false,
                lastSeenAt: ts
            ))
            return true
        }
        XCTAssertEqual(seeded3, true)

        let dict3 = DictionaryStore()
        await dict3.setupAsync(store: store3)
        dict3.update(oldSpoken: "o'neill", spoken: "o'neill", written: "O'Neil")
        await dict3.waitForScheduledAndActivePersistence()
        let rowsAfterUpdate3 = await fetchRows(in: store3)
        XCTAssertEqual(rowsAfterUpdate3.count, 1)
        XCTAssertEqual(rowsAfterUpdate3.first?.id, manualID3)
        XCTAssertEqual(rowsAfterUpdate3.first?.written, "O'Neil")

        let reloaded3 = DictionaryStore()
        await reloaded3.setupAsync(store: store3)
        XCTAssertEqual(reloaded3.allWords.count, 1)
        XCTAssertEqual(reloaded3.applyCorrections(to: "call o\u{2019}neill"), "call O'Neil")

        // 4. Runtime manual add supersedes an eligible apostrophe duplicate, and removing it persists cleanly.
        let store4 = try await makeReadyStore(name: "case4-add-then-remove")
        let learnedID4 = UUID()
        let seeded4 = await store4.performBackgroundWrite { context in
            context.insert(DictionaryWord(
                id: learnedID4,
                spoken: "o\u{2019}neill",
                written: "O\u{2019}Neill",
                createdAt: ts,
                correctedCount: 5,
                isAutoLearned: true,
                isSuppressed: false,
                lastSeenAt: ts
            ))
            return true
        }
        XCTAssertEqual(seeded4, true)

        let dict4 = DictionaryStore()
        await dict4.setupAsync(store: store4)
        dict4.add(spoken: "o'neill", written: "O'Neill")
        await dict4.waitForScheduledAndActivePersistence()
        let rowsAfterAdd4 = await fetchRows(in: store4)
        XCTAssertEqual(rowsAfterAdd4.count, 1)
        XCTAssertEqual(rowsAfterAdd4.first?.spoken, "o'neill")
        XCTAssertEqual(rowsAfterAdd4.first?.isAutoLearned, false)

        dict4.remove(spoken: "o'neill")
        await dict4.waitForScheduledAndActivePersistence()
        let rowsAfterRemove4 = await fetchRows(in: store4)
        XCTAssertTrue(rowsAfterRemove4.isEmpty)

        let reloaded4 = DictionaryStore()
        await reloaded4.setupAsync(store: store4)
        XCTAssertTrue(reloaded4.allWords.isEmpty)
    }

    @MainActor
    func testFailedUpdateAndRemoveDoNotResurrectShadowedDuplicateAndRetryCleanlyOnFlush() async throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-ShadowedSaveFailure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: rootDir)
            } catch {}
        }

        struct InjectedDictionarySaveError: Error {}

        @MainActor
        func makeSeededStore(name: String) async throws -> (store: Resonant.DataStore, learnedID: UUID, manualID: UUID) {
            let dir = rootDir.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let store = DataStore(storeURLOverride: dir.appendingPathComponent("Resonant.store"))
            await store.setup()
            XCTAssertTrue(store.isReady)

            let ts = Date(timeIntervalSince1970: 1_700_003_000)
            let learnedID = UUID()
            let manualID = UUID()
            let seeded = await store.performBackgroundWrite { context in
                context.insert(DictionaryWord(
                    id: learnedID,
                    spoken: "o\u{2019}neill",
                    written: "O\u{2019}Neill",
                    createdAt: ts,
                    correctedCount: 5,
                    isAutoLearned: true,
                    isSuppressed: false,
                    lastSeenAt: ts
                ))
                context.insert(DictionaryWord(
                    id: manualID,
                    spoken: "o'neill",
                    written: "O'Neill",
                    createdAt: ts,
                    correctedCount: 0,
                    isAutoLearned: false,
                    isSuppressed: false,
                    lastSeenAt: ts
                ))
                return true
            }
            XCTAssertEqual(seeded, true)
            return (store, learnedID, manualID)
        }

        // 1. Failed update rolls back both update and duplicate deletion atomically in SwiftData, retains
        // pending state for retry, and persists cleanly on flushForSync() so old target never returns.
        let (store1, learnedID1, manualID1) = try await makeSeededStore(name: "case1-failed-update")
        let dict1 = DictionaryStore()
        await dict1.setupAsync(store: store1)
        let deletedBatches1 = OSAllocatedUnfairLock<[[UUID]]>(initialState: [])
        dict1.onWordsDeleted = { ids in deletedBatches1.withLock { $0.append(ids) } }
        store1.preSaveHookForTesting = { operation in
            if operation == "background_write_save" {
                throw InjectedDictionarySaveError()
            }
        }
        defer { store1.preSaveHookForTesting = nil }

        dict1.update(oldSpoken: "o'neill", spoken: "o'neill", written: "O'Neil")
        await dict1.waitForScheduledAndActivePersistence()

        XCTAssertEqual(deletedBatches1.withLock { $0 }, [[learnedID1]])
        XCTAssertTrue(dict1.dirtyWordIDs.contains(manualID1))
        XCTAssertTrue(dict1.pendingDeletedWordIDs.contains(learnedID1))
        XCTAssertFalse(dict1.canApplySyncedWords)

        // Prior to retry, SwiftData must still reflect the atomic pre-update state rather than a half-applied mix.
        let midRows1 = await store1.fetchMappedInBackground(
            FetchDescriptor<DictionaryWord>()
        ) { ($0.id, $0.written) }
        XCTAssertEqual(midRows1.count, 2)
        XCTAssertEqual(midRows1.first(where: { $0.0 == manualID1 })?.1, "O'Neill")

        store1.preSaveHookForTesting = nil
        try await dict1.flushForSync()
        XCTAssertTrue(dict1.dirtyWordIDs.isEmpty)
        XCTAssertTrue(dict1.pendingDeletedWordIDs.isEmpty)
        XCTAssertTrue(dict1.canApplySyncedWords)

        let reloaded1 = DictionaryStore()
        await reloaded1.setupAsync(store: store1)
        XCTAssertEqual(reloaded1.allWords.map(\.id), [manualID1])
        XCTAssertEqual(reloaded1.applyCorrections(to: "call o\u{2019}neill"), "call O'Neil")

        // 2. Failed remove retains both deleted IDs for retry and deletes both atomically on flushForSync().
        let (store2, learnedID2, manualID2) = try await makeSeededStore(name: "case2-failed-remove")
        let dict2 = DictionaryStore()
        await dict2.setupAsync(store: store2)
        let deletedBatches2 = OSAllocatedUnfairLock<[[UUID]]>(initialState: [])
        dict2.onWordsDeleted = { ids in deletedBatches2.withLock { $0.append(ids) } }
        store2.preSaveHookForTesting = { operation in
            if operation == "background_write_save" {
                throw InjectedDictionarySaveError()
            }
        }
        defer { store2.preSaveHookForTesting = nil }

        dict2.remove(spoken: "o'neill")
        await dict2.waitForScheduledAndActivePersistence()

        let batches2 = deletedBatches2.withLock { $0 }
        XCTAssertEqual(batches2.count, 1)
        XCTAssertEqual(Set(batches2[0]), Set([manualID2, learnedID2]))
        XCTAssertEqual(dict2.pendingDeletedWordIDs, Set([manualID2, learnedID2]))
        XCTAssertFalse(dict2.canApplySyncedWords)

        store2.preSaveHookForTesting = nil
        try await dict2.flushForSync()
        XCTAssertTrue(dict2.pendingDeletedWordIDs.isEmpty)
        XCTAssertTrue(dict2.canApplySyncedWords)

        let reloaded2 = DictionaryStore()
        await reloaded2.setupAsync(store: store2)
        XCTAssertTrue(reloaded2.allWords.isEmpty)
        XCTAssertEqual(reloaded2.applyCorrections(to: "call o'neill and o\u{2019}neill"), "call o'neill and o\u{2019}neill")

        // 3. A failed update followed by a failing workspace import retains the replacement snapshot until
        // flushForSync() succeeds, preventing old rows or duplicates from returning across restart.
        let (store3, _, _) = try await makeSeededStore(name: "case3-failed-import-after-failed-update")
        let dict3 = DictionaryStore()
        await dict3.setupAsync(store: store3)
        store3.preSaveHookForTesting = { operation in
            if operation == "background_write_save" {
                throw InjectedDictionarySaveError()
            }
        }
        defer { store3.preSaveHookForTesting = nil }

        dict3.update(oldSpoken: "o'neill", spoken: "o'neill", written: "O'Neil")
        await dict3.waitForScheduledAndActivePersistence()
        XCTAssertFalse(dict3.canApplySyncedWords)

        let importedID3 = UUID()
        let importedWord3 = DictionaryWord(
            id: importedID3,
            spoken: "kuber netes",
            written: "Kubernetes",
            createdAt: Date(timeIntervalSince1970: 1_700_003_100),
            correctedCount: 0,
            isAutoLearned: false,
            isSuppressed: false,
            lastSeenAt: Date(timeIntervalSince1970: 1_700_003_100)
        )
        dict3.mergeWorkspaceWords([DictionaryStore.WorkspaceWord(word: importedWord3)])
        await dict3.waitForScheduledAndActivePersistence()

        XCTAssertTrue(dict3.hasPendingWorkspaceReplacement)
        XCTAssertFalse(dict3.canApplySyncedWords)
        do {
            try await dict3.flushForSync()
            XCTFail("Expected flushForSync to fail while preSaveHookForTesting throws")
        } catch {}

        store3.preSaveHookForTesting = nil
        try await dict3.flushForSync()
        XCTAssertFalse(dict3.hasPendingWorkspaceReplacement)
        XCTAssertTrue(dict3.canApplySyncedWords)

        let reloaded3 = DictionaryStore()
        await reloaded3.setupAsync(store: store3)
        XCTAssertEqual(reloaded3.allWords.map(\.id), [importedID3])
        XCTAssertEqual(reloaded3.applyCorrections(to: "call o'neill and o\u{2019}neill"), "call o'neill and o\u{2019}neill")
        XCTAssertEqual(reloaded3.applyCorrections(to: "deploy kuber netes"), "deploy Kubernetes")
    }
}

private final class WhisperTestSecretStore: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    var keychainAccess: SettingsManager.KeychainAccess {
        SettingsManager.KeychainAccess(
            readAuthSessionOutcome: { .notFound },
            saveAuthSession: { _ in true },
            readValueOutcome: { [self] key in
                lock.withLock { secrets in
                    secrets[key].map { .found($0) } ?? .notFound
                }
            },
            saveValue: { [self] key, value in
                lock.withLock { $0[key] = value }
                return true
            },
            deleteValue: { [self] key in
                lock.withLock { _ = $0.removeValue(forKey: key) }
                return true
            }
        )
    }
}

private final class WhisperProbeURLProtocol: URLProtocol, @unchecked Sendable {
    private static let state = OSAllocatedUnfairLock<(
        handler: (@Sendable (URLRequest) -> (Int, Data))?,
        errorHandler: (@Sendable (URLRequest) -> Error?)?
    )>(initialState: (nil, nil))

    static var handler: (@Sendable (URLRequest) -> (Int, Data))? {
        get { state.withLock { $0.handler } }
        set { state.withLock { $0.handler = newValue } }
    }

    static var errorHandler: (@Sendable (URLRequest) -> Error?)? {
        get { state.withLock { $0.errorHandler } }
        set { state.withLock { $0.errorHandler = newValue } }
    }

    static func requestBodyString(from request: URLRequest) -> String {
        if let body = request.httpBody, let text = String(data: body, encoding: .utf8) {
            return text
        }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let client else { return }
        if let error = Self.errorHandler?(request) {
            client.urlProtocol(self, didFailWithError: error)
            return
        }
        guard let handler = Self.handler, let url = request.url else { return }
        let (status, body) = handler(request)
        if let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) {
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client.urlProtocol(self, didLoad: body)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor ExemplarReviewGate {
    private(set) var enteredCount = 0
    private var enterWaiter: CheckedContinuation<Void, Never>?
    private var resumeWaiter: CheckedContinuation<JevExemplarReview?, Never>?
    private var hasQueuedResult = false
    private var queuedResult: JevExemplarReview?

    func enterAndWait() async -> JevExemplarReview? {
        enteredCount += 1
        if hasQueuedResult {
            hasQueuedResult = false
            let result = queuedResult
            queuedResult = nil
            enterWaiter?.resume()
            enterWaiter = nil
            return result
        }
        return await withCheckedContinuation { continuation in
            resumeWaiter = continuation
            enterWaiter?.resume()
            enterWaiter = nil
        }
    }

    func waitUntilEntered() async {
        if enteredCount > 0 { return }
        await withCheckedContinuation { continuation in
            if enteredCount > 0 {
                continuation.resume()
            } else {
                enterWaiter = continuation
            }
        }
    }

    func resume(with result: JevExemplarReview?) {
        if let waiter = resumeWaiter {
            resumeWaiter = nil
            waiter.resume(returning: result)
        } else {
            hasQueuedResult = true
            queuedResult = result
        }
    }
}
