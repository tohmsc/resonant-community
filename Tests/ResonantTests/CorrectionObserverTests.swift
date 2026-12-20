import ApplicationServices
import os
import SwiftData
import XCTest
@testable import Resonant

@MainActor
final class CorrectionObserverTests: XCTestCase {
    func testReadbackStatusesOnlyAcceptAcceptedAndCorrectedAsEvaluable() {
        XCTAssertTrue(DictationQualityReadbackStatus.accepted.isEvaluable)
        XCTAssertTrue(DictationQualityReadbackStatus.corrected.isEvaluable)
        XCTAssertFalse(DictationQualityReadbackStatus.stale.isEvaluable)
        XCTAssertFalse(DictationQualityReadbackStatus.bypassed.isEvaluable)
        XCTAssertFalse(DictationQualityReadbackStatus.noFieldContent.isEvaluable)
        XCTAssertFalse(DictationQualityReadbackStatus.regionNotFound.isEvaluable)
        XCTAssertFalse(DictationQualityReadbackStatus.observationReplaced.isEvaluable)
        XCTAssertFalse(DictationQualityReadbackStatus.observationCancelled.isEvaluable)
        XCTAssertFalse(DictationQualityReadbackStatus.autoSent.isEvaluable)
    }

    func testStoreRecoveryDeadlineIsStrictlyLaterThanObserverDeadline() {
        XCTAssertGreaterThan(
            PersonalizationOutcomeStore.defaultMaximumObservationAge,
            CorrectionObserver.defaultMaximumObservationAge
        )
    }

    func testEveryRejectedFinalizationFailsClosedForQualityAndMutation() async {
        let deniedResults: [PersonalizationOutcomeFinalizationResult] = [
            .alreadyFinalized,
            .notFound,
            .invalidStatus,
            .persistenceUnavailable,
            .suspended,
        ]

        for deniedResult in deniedResults {
            let dictionaryStore = DictionaryStore()
            let learningEngine = RecordingLearningEngine()
            var qualityStatuses: [DictationQualityReadbackStatus] = []
            var formatCount = 0
            var suggestionCount = 0
            var boostCount = 0
            let observer = CorrectionObserver(
                dictionaryStore: dictionaryStore,
                pasteManager: PasteManager(),
                personalizationLearningEngine: learningEngine,
                qualityRecorder: { _, status, _, _, _, _ in
                    qualityStatuses.append(status)
                },
                boostCorrelationRecorder: { _ in boostCount += 1 },
                outcomeRecorder: { _ in deniedResult }
            )
            observer.formatCorrectionSink = { _, _, _ in formatCount += 1 }
            observer.learnSuggestionSink = { _ in suggestionCount += 1 }
            let provider = StubAmbientFieldProvider(content: "Codex uses grafanna daily")
            observer.ambientFieldContentProvider = provider

            let started = await observer.observe(
                deliveryOutcome: makeWholeFieldOutcome(
                    pastedText: "Codex uses grafanna daily"
                ),
                targetApp: nil,
                boostAudit: makeAppliedCodexAudit(),
                capabilities: .correctionDerivedMutations,
                appliedStylePolicy: AppliedStylePolicy(openingCase: .lowercase)
            )
            XCTAssertTrue(started, "result: \(deniedResult)")
            provider.content = "Model uses Grafana daily"
            await observer.flushBeforeDictation()

            XCTAssertTrue(qualityStatuses.isEmpty, "result: \(deniedResult)")
            XCTAssertEqual(formatCount, 0, "result: \(deniedResult)")
            XCTAssertEqual(suggestionCount, 0, "result: \(deniedResult)")
            XCTAssertEqual(boostCount, 0, "result: \(deniedResult)")
            XCTAssertTrue(learningEngine.events.isEmpty, "result: \(deniedResult)")
            XCTAssertTrue(
                dictionaryStore.correctionSnapshot().isEmpty,
                "result: \(deniedResult)"
            )
        }
    }

    /// "Learn from your edits" covers formatting rules too: a case-only edit
    /// ("iphone" -> "iPhone") has no word correction, yet must not reach the
    /// learning engine (which records formatting rules) while the switch is off.
    func testAutoLearnSwitchAlsoGatesFormattingOnlyEdits() async {
        let settings = SettingsManager.shared
        let original = settings.autoLearnVocabularyEnabled
        defer { settings.autoLearnVocabularyEnabled = original }

        for enabled in [false, true] {
            settings.autoLearnVocabularyEnabled = enabled
            let learningEngine = RecordingLearningEngine()
            var formatCount = 0
            let observer = CorrectionObserver(
                dictionaryStore: DictionaryStore(),
                pasteManager: PasteManager(),
                personalizationLearningEngine: learningEngine,
                qualityRecorder: { _, _, _, _, _, _ in },
                boostCorrelationRecorder: { _ in },
                outcomeRecorder: { _ in .finalized }
            )
            observer.formatCorrectionSink = { _, _, _ in formatCount += 1 }
            let provider = StubAmbientFieldProvider(content: "I just bought a new iphone today")
            observer.ambientFieldContentProvider = provider

            let started = await observer.observe(
                deliveryOutcome: makeWholeFieldOutcome(
                    pastedText: "I just bought a new iphone today"
                ),
                targetApp: nil,
                boostAudit: makeAppliedCodexAudit(),
                capabilities: .correctionDerivedMutations,
                appliedStylePolicy: .none
            )
            XCTAssertTrue(started, "enabled: \(enabled)")
            provider.content = "I just bought a new iPhone today"
            await observer.flushBeforeDictation()

            if enabled {
                XCTAssertEqual(formatCount, 1, "a formatting edit is learned while the switch is on")
                XCTAssertEqual(learningEngine.events.count, 1)
                XCTAssertEqual(learningEngine.events.first?.corrections.count, 0)
            } else {
                XCTAssertEqual(formatCount, 0, "no formatting learning while the switch is off")
                XCTAssertTrue(learningEngine.events.isEmpty, "no feedback reaches the learning engine while off")
            }
        }
    }

    func testRecoveryExpiryWinsBeforeLateCorrectionAndBlocksEveryMutation() async throws {
        let now = Date(timeIntervalSince1970: 2_500_000_000)
        let attemptID = UUID()
        let (directoryURL, dataStore) = try await makeOutcomeDataStore(
            label: "RecoveryExpiryWins"
        )
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let saved = await dataStore.save(PersonalizationOutcome(
            deliveryAttemptID: attemptID,
            createdAt: now.addingTimeInterval(-11),
            finalizedAt: nil,
            status: .pending,
            readbackMethod: .attributedSnapshot,
            surface: .docs,
            targetProfile: .nativeApp,
            readbackEligible: true,
            observable: false,
            exposure: .none
        ))
        XCTAssertTrue(saved)

        let outcomeStore = PersonalizationOutcomeStore(
            maximumObservationAge: 10,
            clock: PersonalizationOutcomeClock(
                now: { now },
                sleep: PersonalizationOutcomeClock.live.sleep
            )
        )
        let setup = await outcomeStore.setup(dataStore: dataStore)
        XCTAssertEqual(setup.sweptExpiredCount, 1)

        let dictionaryStore = DictionaryStore()
        let learningEngine = RecordingLearningEngine()
        var qualityStatuses: [DictationQualityReadbackStatus] = []
        var formatCount = 0
        var suggestionCount = 0
        var boostCount = 0
        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            personalizationLearningEngine: learningEngine,
            qualityRecorder: { _, status, _, _, _, _ in
                qualityStatuses.append(status)
            },
            boostCorrelationRecorder: { _ in boostCount += 1 },
            outcomeRecorder: { outcome in
                await outcomeStore.finalize(
                    attemptID: outcome.deliveryAttemptID,
                    with: DeliveryPersonalizationRouter.finalization(for: outcome)
                )
            }
        )
        observer.formatCorrectionSink = { _, _, _ in formatCount += 1 }
        observer.learnSuggestionSink = { _ in suggestionCount += 1 }
        let provider = StubAmbientFieldProvider(content: "Codex uses grafanna daily")
        observer.ambientFieldContentProvider = provider

        let started = await observer.observe(
            deliveryOutcome: makeWholeFieldOutcome(
                pastedText: "Codex uses grafanna daily",
                attemptID: attemptID
            ),
            targetApp: nil,
            boostAudit: makeAppliedCodexAudit(),
            capabilities: .correctionDerivedMutations,
            appliedStylePolicy: AppliedStylePolicy(openingCase: .lowercase)
        )
        XCTAssertTrue(started)
        provider.content = "Model uses Grafana daily"
        await observer.flushBeforeDictation()

        let records = await outcomeStore.records()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.deliveryAttemptID, attemptID)
        XCTAssertEqual(records.first?.status, .stale)
        XCTAssertTrue(qualityStatuses.isEmpty)
        XCTAssertEqual(formatCount, 0)
        XCTAssertEqual(suggestionCount, 0)
        XCTAssertEqual(boostCount, 0)
        XCTAssertTrue(learningEngine.events.isEmpty)
        XCTAssertTrue(dictionaryStore.correctionSnapshot().isEmpty)
        await outcomeStore.quiesceForWorkspaceClear()
    }

    func testObserverFinalizationWinsAndMutatesExactlyOnce() async throws {
        let attemptID = UUID()
        let (directoryURL, dataStore) = try await makeOutcomeDataStore(
            label: "ObserverFinalizationWins"
        )
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let outcomeStore = PersonalizationOutcomeStore()
        let setup = await outcomeStore.setup(dataStore: dataStore)
        XCTAssertTrue(setup.succeeded)
        let registration = await outcomeStore.register(
            makeOutcomeRegistration(attemptID: attemptID)
        )
        XCTAssertEqual(registration, .insertedPending)

        let dictionaryStore = DictionaryStore()
        let learningEngine = RecordingLearningEngine()
        let finalizationBlocker = BlockingOutcomeRecorder()
        var qualityStatuses: [DictationQualityReadbackStatus] = []
        var formatCount = 0
        var boostCount = 0
        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            personalizationLearningEngine: learningEngine,
            qualityRecorder: { _, status, _, _, _, _ in
                qualityStatuses.append(status)
            },
            boostCorrelationRecorder: { _ in boostCount += 1 },
            outcomeRecorder: { outcome in
                await finalizationBlocker.record()
                return await outcomeStore.finalize(
                    attemptID: outcome.deliveryAttemptID,
                    with: DeliveryPersonalizationRouter.finalization(for: outcome)
                )
            }
        )
        observer.formatCorrectionSink = { _, _, _ in formatCount += 1 }
        let provider = StubAmbientFieldProvider(content: "Codex uses grafanna daily")
        observer.ambientFieldContentProvider = provider

        let started = await observer.observe(
            deliveryOutcome: makeWholeFieldOutcome(
                pastedText: "Codex uses grafanna daily",
                attemptID: attemptID
            ),
            targetApp: nil,
            boostAudit: makeAppliedCodexAudit(),
            capabilities: .correctionDerivedMutations,
            appliedStylePolicy: AppliedStylePolicy(openingCase: .lowercase)
        )
        XCTAssertTrue(started)
        provider.content = "Model uses Grafana daily"
        let flush = Task { @MainActor in
            await observer.flushBeforeDictation()
        }
        await finalizationBlocker.waitUntilEntered()

        let pendingRecords = await outcomeStore.records()
        XCTAssertEqual(pendingRecords.map(\.status), [.pending])
        XCTAssertTrue(qualityStatuses.isEmpty)
        XCTAssertEqual(formatCount, 0)
        XCTAssertEqual(boostCount, 0)
        XCTAssertTrue(learningEngine.events.isEmpty)
        XCTAssertTrue(dictionaryStore.correctionSnapshot().isEmpty)

        finalizationBlocker.release()
        await flush.value
        await observer.flushBeforeDictation()

        let records = await outcomeStore.records()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.deliveryAttemptID, attemptID)
        XCTAssertEqual(records.first?.status, .corrected)
        XCTAssertEqual(qualityStatuses, [.corrected])
        XCTAssertEqual(formatCount, 1)
        XCTAssertEqual(boostCount, 1)
        XCTAssertEqual(learningEngine.events.count, 1)
        XCTAssertTrue(
            dictionaryStore.correctionSnapshot().contains { correction in
                correction.spoken == "grafanna" && correction.written == "Grafana"
            }
        )
        await outcomeStore.quiesceForWorkspaceClear()
    }

    func testObserveRecordsReplacedOutcomeBeforeStartingNextObservation() {
        var capturedStatuses: [DictationQualityReadbackStatus] = []
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            qualityRecorder: { _, status, pastedText, editedText, correctionCount, observationAgeMs in
                capturedStatuses.append(status)
                XCTAssertNil(pastedText)
                XCTAssertNil(editedText)
                XCTAssertNil(correctionCount)
                XCTAssertNotNil(observationAgeMs)
            }
        )

        observer.observe(pastedText: "first", targetApp: nil)
        observer.observe(pastedText: "second", targetApp: nil)

        XCTAssertEqual(capturedStatuses, [.observationReplaced])
    }

    func testCancelRecordsCancelledOutcomeForPendingObservation() async {
        var capturedStatuses: [DictationQualityReadbackStatus] = []
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            qualityRecorder: { _, status, pastedText, editedText, correctionCount, observationAgeMs in
                capturedStatuses.append(status)
                XCTAssertNil(pastedText)
                XCTAssertNil(editedText)
                XCTAssertNil(correctionCount)
                XCTAssertNotNil(observationAgeMs)
            }
        )

        observer.observe(pastedText: "pending", targetApp: nil)
        await observer.cancel()
        await observer.cancel()

        XCTAssertEqual(capturedStatuses, [.observationCancelled])
    }

    func testCancelAndWaitDrainsFlushThroughSuspendedOutcomeCallback() async {
        let blocker = BlockingOutcomeRecorder()
        let completion = CompletionProbe()
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            outcomeRecorder: { _ in
                await blocker.record()
                return .finalized
            }
        )
        let provider = StubAmbientFieldProvider(content: "Alpha beta.")
        observer.ambientFieldContentProvider = provider
        let started = await startSafeObservation(
            observer,
            provider: provider,
            pastedText: "Alpha beta.",
            capabilities: .none
        )
        XCTAssertTrue(started)

        let flush = Task { @MainActor in
            await observer.flushBeforeDictation()
        }
        await blocker.waitUntilEntered()

        let cancellation = Task { @MainActor in
            await observer.cancelAndWait()
            completion.markComplete()
        }
        await observer.waitUntilObservationFlushDrainHasWaiterForTesting()

        XCTAssertEqual(observer.observationFlushDrainWaiterCountForTesting, 1)
        XCTAssertEqual(observer.activeObservationFlushCountForTesting, 1)
        XCTAssertGreaterThan(observer.activeTerminalProcessingCountForTesting, 0)
        XCTAssertFalse(completion.isComplete)

        blocker.release()
        await flush.value
        await cancellation.value

        XCTAssertTrue(completion.isComplete)
        XCTAssertEqual(observer.activeObservationFlushCountForTesting, 0)
        XCTAssertEqual(observer.observationFlushDrainWaiterCountForTesting, 0)
        XCTAssertEqual(observer.activeTerminalProcessingCountForTesting, 0)
        XCTAssertEqual(observer.terminalProcessingDrainWaiterCountForTesting, 0)
    }

    func testCancelAndWaitDrainsDirectValidationOutcomeRecording() async {
        let blocker = BlockingOutcomeRecorder()
        let completion = CompletionProbe()
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            outcomeRecorder: { _ in
                await blocker.record()
                return .finalized
            }
        )
        let invalidOutcome = PasteManager.DeliveryOutcome(
            delivered: true,
            receipt: nil,
            targetProcessIdentifier: 42,
            targetBundleIdentifier: "com.example.editor",
            requestedText: "Alpha beta.",
            effectiveInsertedText: "Alpha beta.",
            targetObservedSettledText: "Alpha beta.",
            deliveryAttribution: nil
        )

        let validation = Task { @MainActor in
            await observer.observe(
                deliveryOutcome: invalidOutcome,
                targetApp: nil,
                capabilities: .none,
                appliedStylePolicy: .none
            )
        }
        await blocker.waitUntilEntered()

        let cancellation = Task { @MainActor in
            await observer.cancelAndWait()
            completion.markComplete()
        }
        await observer.waitUntilObservationAdmissionDrainHasWaiterForTesting()

        XCTAssertEqual(observer.observationAdmissionDrainWaiterCountForTesting, 1)
        XCTAssertEqual(observer.activeObservationAdmissionCountForTesting, 1)
        XCTAssertGreaterThan(observer.activeTerminalProcessingCountForTesting, 0)
        XCTAssertFalse(completion.isComplete)

        blocker.release()
        let validationResult = await validation.value
        XCTAssertFalse(validationResult)
        await cancellation.value

        XCTAssertTrue(completion.isComplete)
        XCTAssertEqual(observer.activeObservationAdmissionCountForTesting, 0)
        XCTAssertEqual(observer.observationAdmissionDrainWaiterCountForTesting, 0)
        XCTAssertEqual(observer.activeTerminalProcessingCountForTesting, 0)
        XCTAssertEqual(observer.terminalProcessingDrainWaiterCountForTesting, 0)
    }

    func testCancelAndWaitJoinsCancelledOverwrittenFlushBeforeClearBoundary() async throws {
        let attemptID = UUID()
        let originalText = "Codex uses grafanna daily"
        let correctedText = "Model uses Grafana daily"
        let (directoryURL, dataStore) = try await makeOutcomeDataStore(
            label: "OverwrittenFlushClear"
        )
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let outcomeStore = PersonalizationOutcomeStore()
        let setup = await outcomeStore.setup(dataStore: dataStore)
        XCTAssertTrue(setup.succeeded)
        let registration = await outcomeStore.register(
            makeOutcomeRegistration(attemptID: attemptID)
        )
        XCTAssertEqual(registration, .insertedPending)

        let dictionaryStore = DictionaryStore()
        let learningEngine = RecordingLearningEngine()
        let completion = CompletionProbe()
        var qualityStatuses: [DictationQualityReadbackStatus] = []
        var formatCount = 0
        var boostCount = 0
        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            personalizationLearningEngine: learningEngine,
            qualityRecorder: { _, status, _, _, _, _ in
                qualityStatuses.append(status)
            },
            boostCorrelationRecorder: { _ in boostCount += 1 },
            outcomeRecorder: { outcome in
                await outcomeStore.finalize(
                    attemptID: outcome.deliveryAttemptID,
                    with: DeliveryPersonalizationRouter.finalization(for: outcome)
                )
            }
        )
        observer.formatCorrectionSink = { _, _, _ in formatCount += 1 }
        let provider = NonCooperativeFlushSnapshotProvider(
            initialContent: originalText,
            terminalContent: correctedText
        )
        observer.ambientFieldContentProvider = provider

        let started = await observer.observe(
            deliveryOutcome: makeWholeFieldOutcome(
                pastedText: originalText,
                attemptID: attemptID
            ),
            targetApp: nil,
            boostAudit: makeAppliedCodexAudit(),
            capabilities: .correctionDerivedMutations,
            appliedStylePolicy: .none
        )
        XCTAssertTrue(started)
        await observer.captureProvisionalSampleForTesting()
        XCTAssertEqual(provider.requestCount, 2)

        // Model AppState retaining only one flush handle: A is cancelled and
        // overwritten while its continuation deliberately ignores cancellation.
        var retainedFlushTask: Task<Void, Never>? = Task { @MainActor in
            await observer.flushBeforeDictation()
        }
        await provider.waitUntilTerminalReadBlocked()

        XCTAssertEqual(provider.requestCount, 3)
        XCTAssertEqual(observer.activeObservationFlushCountForTesting, 1)
        XCTAssertNil(observer.pendingDeliveryAttemptIDForTesting)
        XCTAssertFalse(observer.hasOwnedObservationTasksForTesting)

        retainedFlushTask?.cancel()
        retainedFlushTask = Task { @MainActor in
            await observer.flushBeforeDictation()
        }
        if let retainedFlushTask {
            await retainedFlushTask.value
        }
        retainedFlushTask = nil

        // The no-pending replacement flush exits, but cancelled A remains
        // observer-owned until the non-cooperative read actually returns.
        XCTAssertEqual(observer.activeObservationFlushCountForTesting, 1)
        let clear = Task { @MainActor in
            await observer.cancelAndWait()
            completion.markComplete()
        }
        await observer.waitUntilObservationFlushDrainHasWaiterForTesting()

        XCTAssertFalse(completion.isComplete)
        XCTAssertEqual(observer.activeObservationFlushCountForTesting, 1)
        XCTAssertEqual(observer.observationFlushDrainWaiterCountForTesting, 1)
        XCTAssertEqual(observer.activeTerminalProcessingCountForTesting, 0)

        provider.releaseTerminalRead()
        await clear.value

        let records = await outcomeStore.records()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.deliveryAttemptID, attemptID)
        XCTAssertEqual(records.first?.status, .corrected)
        XCTAssertEqual(qualityStatuses, [.corrected])
        XCTAssertEqual(formatCount, 1)
        XCTAssertEqual(boostCount, 1)
        XCTAssertEqual(learningEngine.events.count, 1)
        XCTAssertTrue(dictionaryStore.correctionSnapshot().contains { correction in
            correction.spoken == "grafanna" && correction.written == "Grafana"
        })

        XCTAssertTrue(completion.isComplete)
        XCTAssertNil(observer.pendingDeliveryAttemptIDForTesting)
        XCTAssertFalse(observer.hasOwnedObservationTasksForTesting)
        XCTAssertEqual(observer.activeObservationFlushCountForTesting, 0)
        XCTAssertEqual(observer.activeObservationAdmissionCountForTesting, 0)
        XCTAssertEqual(observer.activeTerminalProcessingCountForTesting, 0)
        XCTAssertEqual(observer.observationFlushDrainWaiterCountForTesting, 0)
        XCTAssertEqual(observer.observationAdmissionDrainWaiterCountForTesting, 0)
        XCTAssertEqual(observer.terminalProcessingDrainWaiterCountForTesting, 0)

        // Cross the actor's write-suspension boundary and prove no quality or
        // learning sink can run after the observer join has completed.
        let sinkCountsAtClearBoundary = (
            qualityStatuses.count,
            formatCount,
            boostCount,
            learningEngine.events.count,
            dictionaryStore.correctionSnapshot().count
        )
        await outcomeStore.quiesceForWorkspaceClear()
        await outcomeStore.completeWorkspaceClear()
        await observer.cancelAndWait()
        XCTAssertEqual(qualityStatuses.count, sinkCountsAtClearBoundary.0)
        XCTAssertEqual(formatCount, sinkCountsAtClearBoundary.1)
        XCTAssertEqual(boostCount, sinkCountsAtClearBoundary.2)
        XCTAssertEqual(learningEngine.events.count, sinkCountsAtClearBoundary.3)
        XCTAssertEqual(
            dictionaryStore.correctionSnapshot().count,
            sinkCountsAtClearBoundary.4
        )
    }

    func testOlderReceiptAdmissionCannotOverwriteNewerObservationAfterReplacementAwait() async throws {
        let oldAttemptID = UUID()
        let staleCandidateAttemptID = UUID()
        let newestAttemptID = UUID()
        let attemptIDs = [oldAttemptID, staleCandidateAttemptID, newestAttemptID]
        let (directoryURL, dataStore) = try await makeOutcomeDataStore(
            label: "ReceiptAdmissionOrdering"
        )
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let outcomeStore = PersonalizationOutcomeStore()
        let setup = await outcomeStore.setup(dataStore: dataStore)
        XCTAssertTrue(setup.succeeded)
        for attemptID in attemptIDs {
            let registration = await outcomeStore.register(
                makeOutcomeRegistration(attemptID: attemptID)
            )
            XCTAssertEqual(registration, .insertedPending)
        }

        let replacementBlocker = SelectiveOutcomeBlocker(
            blockedAttemptID: oldAttemptID
        )
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            outcomeRecorder: { outcome in
                await replacementBlocker.blockIfNeeded(outcome)
                return await outcomeStore.finalize(
                    attemptID: outcome.deliveryAttemptID,
                    with: DeliveryPersonalizationRouter.finalization(for: outcome)
                )
            }
        )
        let oldFixture = try makeReceiptObservationFixture(text: "old")
        let staleFixture = try makeReceiptObservationFixture(text: "stale candidate")
        let newestFixture = try makeReceiptObservationFixture(text: "newest")

        await observer.observe(
            deliveryReceipt: oldFixture.receipt,
            deliveryAttribution: oldFixture.attribution,
            deliveryAttemptID: oldAttemptID,
            capabilities: .none,
            appliedStylePolicy: .none
        )
        XCTAssertEqual(observer.pendingDeliveryAttemptIDForTesting, oldAttemptID)

        let staleAdmission = Task { @MainActor in
            await observer.observe(
                deliveryReceipt: staleFixture.receipt,
                deliveryAttribution: staleFixture.attribution,
                deliveryAttemptID: staleCandidateAttemptID,
                capabilities: .none,
                appliedStylePolicy: .none
            )
        }
        await replacementBlocker.waitUntilBlocked()

        await observer.observe(
            deliveryReceipt: newestFixture.receipt,
            deliveryAttribution: newestFixture.attribution,
            deliveryAttemptID: newestAttemptID,
            capabilities: .none,
            appliedStylePolicy: .none
        )
        XCTAssertEqual(observer.pendingDeliveryAttemptIDForTesting, newestAttemptID)
        XCTAssertTrue(observer.hasOwnedObservationTasksForTesting)

        replacementBlocker.release()
        await staleAdmission.value

        XCTAssertEqual(observer.pendingDeliveryAttemptIDForTesting, newestAttemptID)
        XCTAssertTrue(observer.hasOwnedObservationTasksForTesting)
        await observer.cancelAndWait()

        let records = await outcomeStore.records()
        let statuses = Dictionary(uniqueKeysWithValues: records.map {
            ($0.deliveryAttemptID, $0.status)
        })
        XCTAssertEqual(records.count, attemptIDs.count)
        XCTAssertEqual(statuses[oldAttemptID], .observationReplaced)
        XCTAssertEqual(statuses[staleCandidateAttemptID], .observationReplaced)
        XCTAssertEqual(statuses[newestAttemptID], .observationCancelled)
        XCTAssertFalse(records.contains { $0.status == .pending })
        XCTAssertNil(observer.pendingDeliveryAttemptIDForTesting)
        XCTAssertFalse(observer.hasOwnedObservationTasksForTesting)
        XCTAssertEqual(observer.activeObservationAdmissionCountForTesting, 0)
        await outcomeStore.quiesceForWorkspaceClear()
    }

    func testBlockedSnapshotAdmissionCannotReplaceNewerReceiptObservation() async throws {
        let staleSnapshotAttemptID = UUID()
        let newestReceiptAttemptID = UUID()
        let attemptIDs = [staleSnapshotAttemptID, newestReceiptAttemptID]
        let (directoryURL, dataStore) = try await makeOutcomeDataStore(
            label: "SnapshotAdmissionOrdering"
        )
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let outcomeStore = PersonalizationOutcomeStore()
        let setup = await outcomeStore.setup(dataStore: dataStore)
        XCTAssertTrue(setup.succeeded)
        for attemptID in attemptIDs {
            let registration = await outcomeStore.register(
                makeOutcomeRegistration(attemptID: attemptID)
            )
            XCTAssertEqual(registration, .insertedPending)
        }

        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            outcomeRecorder: { outcome in
                await outcomeStore.finalize(
                    attemptID: outcome.deliveryAttemptID,
                    with: DeliveryPersonalizationRouter.finalization(for: outcome)
                )
            }
        )
        let snapshotProvider = BlockingSnapshotProvider(content: "snapshot candidate")
        observer.ambientFieldContentProvider = snapshotProvider
        let receiptFixture = try makeReceiptObservationFixture(text: "newest receipt")

        let staleAdmission = Task { @MainActor in
            await observer.observe(
                deliveryOutcome: makeWholeFieldOutcome(
                    pastedText: "snapshot candidate",
                    attemptID: staleSnapshotAttemptID
                ),
                targetApp: nil,
                capabilities: .none,
                appliedStylePolicy: .none
            )
        }
        await snapshotProvider.waitUntilBlocked()

        await observer.observe(
            deliveryReceipt: receiptFixture.receipt,
            deliveryAttribution: receiptFixture.attribution,
            deliveryAttemptID: newestReceiptAttemptID,
            capabilities: .none,
            appliedStylePolicy: .none
        )
        XCTAssertEqual(observer.pendingDeliveryAttemptIDForTesting, newestReceiptAttemptID)

        snapshotProvider.release()
        let staleAdmissionStarted = await staleAdmission.value
        XCTAssertFalse(staleAdmissionStarted)
        XCTAssertEqual(observer.pendingDeliveryAttemptIDForTesting, newestReceiptAttemptID)
        XCTAssertTrue(observer.hasOwnedObservationTasksForTesting)
        await observer.cancelAndWait()

        let records = await outcomeStore.records()
        let statuses = Dictionary(uniqueKeysWithValues: records.map {
            ($0.deliveryAttemptID, $0.status)
        })
        XCTAssertEqual(records.count, attemptIDs.count)
        XCTAssertEqual(statuses[staleSnapshotAttemptID], .observationReplaced)
        XCTAssertEqual(statuses[newestReceiptAttemptID], .observationCancelled)
        XCTAssertFalse(records.contains { $0.status == .pending })
        XCTAssertNil(observer.pendingDeliveryAttemptIDForTesting)
        XCTAssertFalse(observer.hasOwnedObservationTasksForTesting)
        XCTAssertEqual(observer.activeObservationAdmissionCountForTesting, 0)
        await outcomeStore.quiesceForWorkspaceClear()
    }

    func testCancelAndWaitInvalidatesAndJoinsBlockedSnapshotAdmission() async throws {
        let attemptID = UUID()
        let (directoryURL, dataStore) = try await makeOutcomeDataStore(
            label: "SnapshotAdmissionClear"
        )
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let outcomeStore = PersonalizationOutcomeStore()
        let setup = await outcomeStore.setup(dataStore: dataStore)
        XCTAssertTrue(setup.succeeded)
        let registration = await outcomeStore.register(
            makeOutcomeRegistration(attemptID: attemptID)
        )
        XCTAssertEqual(registration, .insertedPending)

        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            outcomeRecorder: { outcome in
                await outcomeStore.finalize(
                    attemptID: outcome.deliveryAttemptID,
                    with: DeliveryPersonalizationRouter.finalization(for: outcome)
                )
            }
        )
        let snapshotProvider = BlockingSnapshotProvider(content: "blocked admission")
        observer.ambientFieldContentProvider = snapshotProvider
        let completion = CompletionProbe()

        let admission = Task { @MainActor in
            await observer.observe(
                deliveryOutcome: makeWholeFieldOutcome(
                    pastedText: "blocked admission",
                    attemptID: attemptID
                ),
                targetApp: nil,
                capabilities: .none,
                appliedStylePolicy: .none
            )
        }
        await snapshotProvider.waitUntilBlocked()
        XCTAssertEqual(observer.activeObservationAdmissionCountForTesting, 1)

        let cancellation = Task { @MainActor in
            await observer.cancelAndWait()
            completion.markComplete()
        }
        await observer.waitUntilObservationAdmissionDrainHasWaiterForTesting()

        XCTAssertFalse(completion.isComplete)
        XCTAssertEqual(observer.observationAdmissionDrainWaiterCountForTesting, 1)
        XCTAssertNil(observer.pendingDeliveryAttemptIDForTesting)
        XCTAssertFalse(observer.hasOwnedObservationTasksForTesting)

        snapshotProvider.release()
        let admissionStarted = await admission.value
        XCTAssertFalse(admissionStarted)
        await cancellation.value

        let records = await outcomeStore.records()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.deliveryAttemptID, attemptID)
        XCTAssertEqual(records.first?.status, .observationReplaced)
        XCTAssertTrue(completion.isComplete)
        XCTAssertEqual(observer.activeObservationAdmissionCountForTesting, 0)
        XCTAssertEqual(observer.observationAdmissionDrainWaiterCountForTesting, 0)
        XCTAssertNil(observer.pendingDeliveryAttemptIDForTesting)
        XCTAssertFalse(observer.hasOwnedObservationTasksForTesting)
        await outcomeStore.quiesceForWorkspaceClear()
    }

    func testPendingObservationCompatibilityInitializerFailsClosed() {
        XCTAssertEqual(
            makeObservation(pastedText: "alpha beta").capabilities,
            .none
        )
    }

    // MARK: - Ambient fallback

    @MainActor
    private final class StubAmbientFieldProvider: AmbientFieldContentProviding {
        var content: String?
        var processIdentifier: pid_t = 42
        var bundleIdentifier: String? = "com.example.editor"
        var targetFingerprint: ContextTargetFingerprint? = CorrectionObserverTests.fingerprint()
        private(set) var requestCount = 0
        var onCorrectionSnapshot: ((Int) -> Void)?

        init(content: String?) {
            self.content = content
        }

        func currentFieldContent(for app: NSRunningApplication?) async -> String? {
            requestCount += 1
            return content
        }

        func correctionHotSnapshot(
            for app: NSRunningApplication?
        ) async -> CorrectionHotSnapshot? {
            requestCount += 1
            onCorrectionSnapshot?(requestCount)
            guard let content else { return nil }
            return CorrectionHotSnapshot(
                fullFieldContent: content,
                processIdentifier: processIdentifier,
                bundleIdentifier: bundleIdentifier,
                isSensitiveInput: targetFingerprint?.isSensitiveInput,
                targetFingerprint: targetFingerprint
            )
        }
    }

    @MainActor
    private final class BlockingSnapshotProvider: AmbientFieldContentProviding {
        private let content: String
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseContinuation: CheckedContinuation<Void, Never>?
        private(set) var didBlock = false

        init(content: String) {
            self.content = content
        }

        func correctionHotSnapshot(
            for app: NSRunningApplication?
        ) async -> CorrectionHotSnapshot? {
            didBlock = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { continuation in
                releaseContinuation = continuation
            }
            return CorrectionHotSnapshot(
                fullFieldContent: content,
                processIdentifier: 42,
                bundleIdentifier: "com.example.editor",
                isSensitiveInput: false,
                targetFingerprint: CorrectionObserverTests.fingerprint()
            )
        }

        func waitUntilBlocked() async {
            guard !didBlock else { return }
            await withCheckedContinuation { continuation in
                entryWaiters.append(continuation)
            }
        }

        func release() {
            releaseContinuation?.resume()
            releaseContinuation = nil
        }
    }

    /// The first read establishes the no-receipt baseline and the second seeds
    /// a provisional digest. The third models production's detached AX
    /// extraction: caller cancellation does not resume or abort it, so only the
    /// explicit release can finish flush A.
    @MainActor
    private final class NonCooperativeFlushSnapshotProvider: AmbientFieldContentProviding {
        private let initialContent: String
        private let terminalContent: String
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseContinuation: CheckedContinuation<Void, Never>?
        private(set) var requestCount = 0
        private(set) var terminalReadIsBlocked = false

        init(initialContent: String, terminalContent: String) {
            self.initialContent = initialContent
            self.terminalContent = terminalContent
        }

        func correctionHotSnapshot(
            for app: NSRunningApplication?
        ) async -> CorrectionHotSnapshot? {
            requestCount += 1
            if requestCount == 3 {
                terminalReadIsBlocked = true
                let waiters = entryWaiters
                entryWaiters.removeAll()
                waiters.forEach { $0.resume() }
                // Deliberately do not inspect Task.isCancelled.
                await withCheckedContinuation { continuation in
                    releaseContinuation = continuation
                }
            }
            return Self.snapshot(
                requestCount <= 2 ? initialContent : terminalContent
            )
        }

        func waitUntilTerminalReadBlocked() async {
            guard !terminalReadIsBlocked else { return }
            await withCheckedContinuation { continuation in
                entryWaiters.append(continuation)
            }
        }

        func releaseTerminalRead() {
            releaseContinuation?.resume()
            releaseContinuation = nil
        }

        private static func snapshot(_ content: String) -> CorrectionHotSnapshot {
            CorrectionHotSnapshot(
                fullFieldContent: content,
                processIdentifier: 42,
                bundleIdentifier: "com.example.editor",
                isSensitiveInput: false,
                targetFingerprint: CorrectionObserverTests.fingerprint()
            )
        }
    }

    @MainActor
    private final class SelectiveOutcomeBlocker {
        private let blockedAttemptID: UUID
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseContinuation: CheckedContinuation<Void, Never>?
        private(set) var didBlock = false

        init(blockedAttemptID: UUID) {
            self.blockedAttemptID = blockedAttemptID
        }

        func blockIfNeeded(_ outcome: CorrectionObservationOutcome) async {
            guard outcome.deliveryAttemptID == blockedAttemptID, !didBlock else {
                return
            }
            didBlock = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { continuation in
                releaseContinuation = continuation
            }
        }

        func waitUntilBlocked() async {
            guard !didBlock else { return }
            await withCheckedContinuation { continuation in
                entryWaiters.append(continuation)
            }
        }

        func release() {
            releaseContinuation?.resume()
            releaseContinuation = nil
        }
    }

    @MainActor
    private final class RecordingLearningEngine: PersonalizationLearningEngine {
        private(set) var events: [DictationFeedbackEvent] = []

        func snapshot(for surface: SurfaceDescriptor) -> PersonalizationMemorySnapshot {
            .empty
        }

        func profile(for surface: SurfaceDescriptor) -> VersionedPersonalizationProfile {
            PersonalizationProfileBuilder.build(
                surface: surface,
                snapshot: .empty,
                styleSampleCount: 0,
                seed: "correction-observer-tests",
                holdoutRate: 0
            )
        }

        func recordFeedback(_ event: DictationFeedbackEvent) async {
            events.append(event)
        }
    }

    @MainActor
    private final class BlockingOutcomeRecorder {
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseContinuation: CheckedContinuation<Void, Never>?
        private(set) var didEnter = false

        func record() async {
            didEnter = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { continuation in
                releaseContinuation = continuation
            }
        }

        func waitUntilEntered() async {
            guard !didEnter else { return }
            await withCheckedContinuation { continuation in
                entryWaiters.append(continuation)
            }
        }

        func release() {
            releaseContinuation?.resume()
            releaseContinuation = nil
        }
    }

    @MainActor
    private final class CompletionProbe {
        private(set) var isComplete = false

        func markComplete() {
            isComplete = true
        }
    }

    private func makeObservation(pastedText: String) -> CorrectionObserver.PendingObservation {
        CorrectionObserver.PendingObservation(
            pastedText: pastedText,
            targetApp: nil,
            windowTitle: nil,
            browserURL: nil,
            rawTranscript: nil,
            contextPacket: nil,
            qualityTrace: nil,
            timestamp: Date()
        )
    }

    private struct ReceiptObservationFixture {
        let receipt: PasteManager.DeliveryReceipt
        let attribution: PasteManager.DeliveryAttribution
    }

    private func makeReceiptObservationFixture(
        text: String
    ) throws -> ReceiptObservationFixture {
        let baseline = "prefix old suffix"
        let selectedRange = (baseline as NSString).range(of: "old")
        let postDeliveryField = (baseline as NSString).replacingCharacters(
            in: selectedRange,
            with: text
        )
        let insertion = try XCTUnwrap(PasteManager.makeUTF16InsertionAnchor(
            baselineValue: baseline,
            selectedRange: SelectionRange(
                location: selectedRange.location,
                length: selectedRange.length
            ),
            postDeliveryValue: postDeliveryField
        ))
        let attribution = try XCTUnwrap(PasteManager.makeDeliveryAttribution(
            targetProcessIdentifier: 42,
            targetBundleIdentifier: "com.example.editor",
            targetFingerprint: Self.fingerprint(),
            anchor: insertion.anchor,
            preDeliveryFieldUTF16Length: (baseline as NSString).length
        ))
        let receipt = PasteManager.DeliveryReceipt(
            targetProcessIdentifier: 42,
            targetBundleIdentifier: "com.example.editor",
            targetObservedInsertedText: text,
            anchor: insertion.anchor,
            element: AXUIElementCreateSystemWide(),
            windowTitle: nil,
            browserURL: nil
        )
        return ReceiptObservationFixture(
            receipt: receipt,
            attribution: attribution
        )
    }

    @discardableResult
    private func startSafeObservation(
        _ observer: CorrectionObserver,
        provider: StubAmbientFieldProvider,
        pastedText: String,
        capabilities: LearningCapabilities = .correctionDerivedMutations,
        boostAudit: VocabularyBoostAudit? = nil
    ) async -> Bool {
        provider.content = pastedText
        return await observer.observe(
            deliveryOutcome: makeWholeFieldOutcome(pastedText: pastedText),
            targetApp: nil,
            boostAudit: boostAudit,
            capabilities: capabilities,
            appliedStylePolicy: .none
        )
    }

    private func makeWholeFieldOutcome(
        pastedText: String,
        attemptID: UUID = UUID()
    ) -> PasteManager.DeliveryOutcome {
        let insertion = PasteManager.makeUTF16InsertionAnchor(
            baselineValue: "",
            selectedRange: nil,
            postDeliveryValue: pastedText
        )!
        let attribution = PasteManager.makeDeliveryAttribution(
            targetProcessIdentifier: 42,
            targetBundleIdentifier: "com.example.editor",
            targetFingerprint: Self.fingerprint(),
            anchor: insertion.anchor,
            preDeliveryFieldUTF16Length: 0
        )!
        let outcome = PasteManager.DeliveryOutcome(
            delivered: true,
            receipt: nil,
            targetProcessIdentifier: 42,
            targetBundleIdentifier: "com.example.editor",
            deliveryAttemptID: attemptID,
            effectiveInsertedText: pastedText,
            targetObservedSettledText: pastedText,
            deliveryAttribution: attribution
        )
        return outcome
    }

    private func makeAppliedCodexAudit() -> VocabularyBoostAudit {
        VocabularyBoostAudit(decisions: [
            VocabularyBoostAudit.Decision(
                outcome: .applied,
                term: "Codex",
                originalText: "code ex",
                guarded: false,
                originalWasRealWord: false,
                originalScore: 0,
                replacementScore: 1,
                similarity: 1
            )
        ])
    }

    private func makeOutcomeRegistration(
        attemptID: UUID
    ) -> PersonalizationOutcomeRegistration {
        PersonalizationOutcomeRegistration(
            deliveryAttemptID: attemptID,
            routeFacts: PersonalizationDeliveryRouteFacts(
                delivered: true,
                partiallyDelivered: false,
                autoPasted: true,
                autoSent: false,
                copiedToClipboard: false,
                selectionTransformUsed: false
            ),
            readbackMethod: .attributedSnapshot,
            surface: .docs,
            targetProfile: .nativeApp,
            exposure: .none
        )
    }

    private func makeOutcomeDataStore(
        label: String
    ) async throws -> (URL, Resonant.DataStore) {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        let dataStore = Resonant.DataStore(
            storeURLOverride: directoryURL.appendingPathComponent("Resonant.store")
        )
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)
        XCTAssertNil(dataStore.setupError)
        return (directoryURL, dataStore)
    }

    private static func fingerprint(
        selectedRange: String? = "0:0"
    ) -> ContextTargetFingerprint {
        ContextTargetFingerprint(
            role: "AXTextArea",
            subrole: "AXStandardTextArea",
            isSensitiveInput: false,
            identifierToken: "field-id",
            titleToken: "title-token",
            descriptionToken: "description-token",
            placeholderToken: "placeholder-token",
            helpToken: "help-token",
            frameBucket: "1:2:3:4",
            selectedRangeBucket: selectedRange
        )
    }

    func testContentOnlyAmbientFallbackFailsClosed() async {
        var capturedStatuses: [DictationQualityReadbackStatus] = []
        var capturedEditedText: String?
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            qualityRecorder: { _, status, _, editedText, _, _ in
                capturedStatuses.append(status)
                capturedEditedText = editedText
            }
        )
        let provider = StubAmbientFieldProvider(content: "ask John Smythe about it")
        observer.ambientFieldContentProvider = provider

        await observer.processWithAmbientFallback(
            makeObservation(pastedText: "ask jon smythe about it"),
            fallbackStatus: .bypassed
        )

        XCTAssertEqual(provider.requestCount, 0)
        XCTAssertEqual(capturedStatuses, [.regionNotFound])
        XCTAssertNil(capturedEditedText)
    }

    func testAttributedHotSnapshotRecordsAcceptedWhenTextUnchanged() async {
        var capturedStatuses: [DictationQualityReadbackStatus] = []
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            qualityRecorder: { _, status, _, _, _, _ in
                capturedStatuses.append(status)
            },
            outcomeRecorder: { _ in .finalized }
        )
        let provider = StubAmbientFieldProvider(content: "exactly what was pasted")
        observer.ambientFieldContentProvider = provider

        let started = await startSafeObservation(
            observer,
            provider: provider,
            pastedText: "exactly what was pasted",
            capabilities: .none
        )
        XCTAssertTrue(started)
        await observer.flushBeforeDictation()

        XCTAssertEqual(capturedStatuses, [.accepted])
        XCTAssertEqual(provider.requestCount, 2)
    }

    func testAmbientFallbackFallsThroughToOriginalStatus() async {
        var capturedStatuses: [DictationQualityReadbackStatus] = []
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            qualityRecorder: { _, status, _, _, _, _ in
                capturedStatuses.append(status)
            }
        )
        let provider = StubAmbientFieldProvider(content: nil)
        observer.ambientFieldContentProvider = provider

        await observer.processWithAmbientFallback(
            makeObservation(pastedText: "anything"),
            fallbackStatus: .bypassed
        )

        XCTAssertEqual(capturedStatuses, [.regionNotFound])
        XCTAssertEqual(provider.requestCount, 0)
    }

    func testAmbientFallbackWithoutProviderRecordsOriginalStatus() async {
        var capturedStatuses: [DictationQualityReadbackStatus] = []
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            qualityRecorder: { _, status, _, _, _, _ in
                capturedStatuses.append(status)
            }
        )

        await observer.processWithAmbientFallback(
            makeObservation(pastedText: "anything"),
            fallbackStatus: .noFieldContent
        )

        XCTAssertEqual(capturedStatuses, [.regionNotFound])
    }

    func testAnchoredRegionRequiresClosedBoundariesOrExplicitWholeFieldOwnership() throws {
        let baseline = "prefix old suffix"
        let oldRange = (baseline as NSString).range(of: "old")
        let closedInsertion = try XCTUnwrap(PasteManager.makeUTF16InsertionAnchor(
            baselineValue: baseline,
            selectedRange: SelectionRange(
                location: oldRange.location,
                length: oldRange.length
            ),
            postDeliveryValue: "prefix hello suffix"
        ))

        XCTAssertEqual(
            CorrectionObserver.evaluableAnchoredRegion(
                original: "hello",
                fieldContent: "prefix hullo suffix",
                anchor: closedInsertion.anchor,
                ownership: .closedBoundaries
            ),
            "hullo"
        )

        let openInsertion = try XCTUnwrap(PasteManager.makeUTF16InsertionAnchor(
            baselineValue: "prefix ",
            selectedRange: nil,
            postDeliveryValue: "prefix hello"
        ))
        XCTAssertFalse(openInsertion.anchor.hasClosedBoundaries)
        XCTAssertEqual(
            CorrectionObserver.evaluableAnchoredRegion(
                original: "hello",
                fieldContent: "prefix hello",
                anchor: openInsertion.anchor,
                ownership: .weakOpenBoundary
            ),
            "hello"
        )
        XCTAssertNil(CorrectionObserver.evaluableAnchoredRegion(
            original: "hello",
            fieldContent: "prefix hullo",
            anchor: openInsertion.anchor,
            ownership: .weakOpenBoundary
        ))
        XCTAssertNil(CorrectionObserver.evaluableAnchoredRegion(
            original: "hello",
            fieldContent: "prefix hello continued suffix",
            anchor: closedInsertion.anchor,
            ownership: .closedBoundaries
        ))

        let rewriteInsertion = try XCTUnwrap(PasteManager.makeUTF16InsertionAnchor(
            baselineValue: "prefix old words suffix",
            selectedRange: SelectionRange(location: 7, length: 9),
            postDeliveryValue: "prefix ship now suffix"
        ))
        XCTAssertNil(CorrectionObserver.evaluableAnchoredRegion(
            original: "ship now",
            fieldContent: "prefix wait here suffix",
            anchor: rewriteInsertion.anchor,
            ownership: .closedBoundaries
        ))

        let wholeFieldBaseline = "replace me"
        let wholeFieldInsertion = try XCTUnwrap(PasteManager.makeUTF16InsertionAnchor(
            baselineValue: wholeFieldBaseline,
            selectedRange: SelectionRange(
                location: 0,
                length: (wholeFieldBaseline as NSString).length
            ),
            postDeliveryValue: "hello"
        ))
        let wholeFieldAttribution = try XCTUnwrap(PasteManager.makeDeliveryAttribution(
            targetProcessIdentifier: 42,
            targetBundleIdentifier: "com.example.editor",
            targetFingerprint: Self.fingerprint(),
            anchor: wholeFieldInsertion.anchor,
            preDeliveryFieldUTF16Length: (wholeFieldBaseline as NSString).length
        ))
        let wholeFieldOwnership = CorrectionObserver.receiptRegionOwnership(
            anchor: wholeFieldInsertion.anchor,
            deliveryAttribution: wholeFieldAttribution
        )
        XCTAssertEqual(wholeFieldOwnership, .explicitlyOwnedWholeField)
        XCTAssertEqual(
            CorrectionObserver.evaluableAnchoredRegion(
                original: "hello",
                fieldContent: "hullo",
                anchor: wholeFieldInsertion.anchor,
                ownership: wholeFieldOwnership
            ),
            "hullo"
        )
        XCTAssertEqual(
            CorrectionObserver.receiptRegionOwnership(
                anchor: openInsertion.anchor,
                deliveryAttribution: PasteManager.makeDeliveryAttribution(
                    targetProcessIdentifier: 42,
                    targetBundleIdentifier: "com.example.editor",
                    targetFingerprint: Self.fingerprint(),
                    anchor: openInsertion.anchor,
                    preDeliveryFieldUTF16Length: ("prefix " as NSString).length
                )
            ),
            .weakOpenBoundary
        )
    }

    func testPendingObservationActuallyExpiresWithoutRetainingReadback() async {
        var capturedStatuses: [DictationQualityReadbackStatus] = []
        let expired = expectation(description: "observation expired")
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            readbackDelay: .seconds(60),
            maximumObservationAge: 0.02,
            qualityRecorder: { _, status, _, _, _, _ in
                capturedStatuses.append(status)
                expired.fulfill()
            }
        )

        observer.observe(pastedText: "private field content", targetApp: nil)
        await fulfillment(of: [expired], timeout: 5)

        XCTAssertEqual(capturedStatuses, [.stale])
    }

    func testStaleExpiryReadbackCannotClearReplacementObservation() async {
        var capturedStatuses: [DictationQualityReadbackStatus] = []
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            readbackDelay: .seconds(60),
            maximumObservationAge: 120,
            qualityRecorder: { _, status, _, _, _, _ in
                capturedStatuses.append(status)
            },
            outcomeRecorder: { _ in .finalized }
        )
        let provider = NonCooperativeFlushSnapshotProvider(
            initialContent: "Alpha beta.", terminalContent: "Alpha beta."
        )
        observer.ambientFieldContentProvider = provider

        let started = await observer.observe(
            deliveryOutcome: makeWholeFieldOutcome(pastedText: "Alpha beta."),
            targetApp: nil,
            capabilities: .correctionDerivedMutations,
            appliedStylePolicy: .none
        )
        XCTAssertTrue(started)
        // Drive the sample and expiry directly. Wall-clock deadlines raced
        // both the old observation and its replacement on loaded CI runners.
        await observer.captureProvisionalSampleForTesting()
        let expiry = Task { await observer.expirePendingObservationForTesting() }
        await provider.waitUntilTerminalReadBlocked()
        XCTAssertEqual(provider.requestCount, 3)

        observer.observe(pastedText: "Replacement observation", targetApp: nil)
        let replacementID = observer.pendingObservationIDForTesting
        XCTAssertNotNil(replacementID)
        provider.releaseTerminalRead()
        await expiry.value
        XCTAssertEqual(observer.pendingObservationIDForTesting, replacementID)
        XCTAssertTrue(observer.hasOwnedObservationTasksForTesting)
        await observer.cancel()

        XCTAssertEqual(capturedStatuses, [.observationReplaced, .observationCancelled])
    }

    func testReceiptReadbackNeverFallsBackToAmbientOrFocusedField() async {
        var capturedStatuses: [DictationQualityReadbackStatus] = []
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            qualityRecorder: { _, status, _, _, _, _ in
                capturedStatuses.append(status)
            }
        )
        let provider = StubAmbientFieldProvider(content: "unrelated focused field")
        observer.ambientFieldContentProvider = provider
        let receipt = PasteManager.DeliveryReceipt(
            targetProcessIdentifier: ProcessInfo.processInfo.processIdentifier,
            targetBundleIdentifier: nil,
            targetObservedInsertedText: "dictated text",
            anchor: PasteManager.UTF16InsertionAnchor(
                replacedRange: SelectionRange(location: 0, length: 0),
                prefix: "",
                suffix: ""
            ),
            element: AXUIElementCreateSystemWide(),
            windowTitle: nil,
            browserURL: nil
        )

        observer.observe(deliveryReceipt: receipt)
        await observer.flushBeforeDictation()

        XCTAssertEqual(capturedStatuses, [.bypassed])
        XCTAssertEqual(provider.requestCount, 0)
    }

    func testTimerReadbackIsProvisionalAndTerminalFlushReadsFreshText() async {
        var capturedStatuses: [DictationQualityReadbackStatus] = []
        let sampled = expectation(description: "timer read the provisional sample")
        let learningEngine = RecordingLearningEngine()
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            personalizationLearningEngine: learningEngine,
            readbackDelay: .milliseconds(40),
            qualityRecorder: { _, status, _, _, _, _ in
                capturedStatuses.append(status)
            },
            outcomeRecorder: { _ in .finalized }
        )
        let provider = StubAmbientFieldProvider(content: "Alpha beta.")
        provider.onCorrectionSnapshot = { if $0 == 2 { sampled.fulfill() } }
        observer.ambientFieldContentProvider = provider

        let started = await startSafeObservation(
            observer,
            provider: provider,
            pastedText: "Alpha beta."
        )
        XCTAssertTrue(started)
        await fulfillment(of: [sampled], timeout: 5)

        XCTAssertTrue(capturedStatuses.isEmpty)
        XCTAssertEqual(learningEngine.events.count, 0)
        XCTAssertEqual(provider.requestCount, 2)

        provider.content = "Alpha beta!"
        await observer.flushBeforeDictation()

        XCTAssertEqual(provider.requestCount, 3)
        XCTAssertEqual(capturedStatuses, [.corrected])
        XCTAssertEqual(learningEngine.events.first?.editedText, "Alpha beta!")
        XCTAssertTrue(learningEngine.events.first?.wasEdited == true)
    }

    func testStableDigestSamplesFinalizeStandaloneCorrectionBeforeExpiry() async {
        var capturedStatuses: [DictationQualityReadbackStatus] = []
        let learningEngine = RecordingLearningEngine()
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            personalizationLearningEngine: learningEngine,
            readbackDelay: .seconds(60),
            maximumObservationAge: 90,
            qualityRecorder: { _, status, _, _, _, _ in
                capturedStatuses.append(status)
            },
            outcomeRecorder: { _ in .finalized }
        )
        let provider = StubAmbientFieldProvider(content: "Alpha beta.")
        observer.ambientFieldContentProvider = provider

        let started = await startSafeObservation(
            observer,
            provider: provider,
            pastedText: "Alpha beta."
        )
        XCTAssertTrue(started)
        provider.content = "Alpha beta!"
        // Drive both digest samples explicitly. Timer scheduling is covered
        // separately; a loaded runner may reach expiry before a second tick.
        await observer.captureProvisionalSampleForTesting()
        await observer.captureProvisionalSampleForTesting()

        XCTAssertEqual(capturedStatuses, [.corrected])
        XCTAssertEqual(learningEngine.events.first?.editedText, "Alpha beta!")
        XCTAssertGreaterThanOrEqual(provider.requestCount, 4)
    }

    func testStableReceiptDigestAllowsExplicitWholeFieldOwnedCorrectionOnNextDictation() async {
        var capturedStatuses: [DictationQualityReadbackStatus] = []
        let fieldContent = "hullo"
        let fingerprint = Self.fingerprint()
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            readbackDelay: .seconds(60),
            receiptReadback: { _ in
                CorrectionReceiptSnapshot(
                    fullFieldContent: fieldContent,
                    processIdentifier: 42,
                    bundleIdentifier: "com.example.editor",
                    isSensitiveInput: false,
                    targetFingerprint: fingerprint
                )
            },
            qualityRecorder: { _, status, _, _, _, _ in
                capturedStatuses.append(status)
            }
        )
        let receipt = PasteManager.DeliveryReceipt(
            targetProcessIdentifier: 42,
            targetBundleIdentifier: "com.example.editor",
            targetObservedInsertedText: "hello",
            anchor: PasteManager.UTF16InsertionAnchor(
                replacedRange: SelectionRange(location: 0, length: 0),
                prefix: "",
                suffix: ""
            ),
            element: AXUIElementCreateSystemWide(),
            windowTitle: nil,
            browserURL: nil
        )
        let attribution = PasteManager.makeDeliveryAttribution(
            targetProcessIdentifier: 42,
            targetBundleIdentifier: "com.example.editor",
            targetFingerprint: fingerprint,
            anchor: receipt.anchor,
            preDeliveryFieldUTF16Length: 0
        )
        XCTAssertEqual(attribution?.wholeFieldOwned, true)
        XCTAssertEqual(
            CorrectionObserver.receiptRegionOwnership(
                anchor: receipt.anchor,
                deliveryAttribution: attribution
            ),
            .explicitlyOwnedWholeField
        )

        observer.observe(
            deliveryReceipt: receipt,
            deliveryAttribution: attribution
        )
        await observer.captureProvisionalSampleForTesting()
        await observer.flushBeforeDictation()

        XCTAssertEqual(fieldContent, "hullo")
        XCTAssertEqual(capturedStatuses, [.corrected])
    }

    func testLateEditFinalizesEarlyOnceFieldStabilizes() async {
        var capturedStatuses: [DictationQualityReadbackStatus] = []
        let learningEngine = RecordingLearningEngine()
        let observer = CorrectionObserver(
            dictionaryStore: DictionaryStore(),
            pasteManager: PasteManager(),
            personalizationLearningEngine: learningEngine,
            readbackDelay: .seconds(60),
            maximumObservationAge: 120,
            qualityRecorder: { _, status, _, _, _, _ in
                capturedStatuses.append(status)
            },
            outcomeRecorder: { _ in .finalized }
        )
        let provider = StubAmbientFieldProvider(content: "Alpha beta.")
        observer.ambientFieldContentProvider = provider

        let started = await startSafeObservation(
            observer,
            provider: provider,
            pastedText: "Alpha beta."
        )
        XCTAssertTrue(started)

        // Establish the unedited digest before changing the field.
        await observer.captureProvisionalSampleForTesting()
        provider.content = "Alpha beta!"

        await observer.captureProvisionalSampleForTesting()
        XCTAssertTrue(capturedStatuses.isEmpty)
        await observer.captureProvisionalSampleForTesting()

        XCTAssertEqual(capturedStatuses, [.corrected])
        XCTAssertEqual(learningEngine.events.first?.editedText, "Alpha beta!")

        // A subsequent expiry signal must not double-finalize the observation.
        await observer.expirePendingObservationForTesting()
        XCTAssertEqual(capturedStatuses, [.corrected])
        XCTAssertFalse(observer.hasOwnedObservationTasksForTesting)
    }

    func testNearMissNameFeedsSuggestionSinkNotDictionary() async {
        let dictionaryStore = DictionaryStore()
        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            outcomeRecorder: { _ in .finalized }
        )
        var suggestions: [CorrectionDiffEngine.Candidate] = []
        observer.learnSuggestionSink = { suggestions.append($0) }

        let provider = StubAmbientFieldProvider(content: "I met teece today")
        observer.ambientFieldContentProvider = provider

        let started = await startSafeObservation(
            observer,
            provider: provider,
            pastedText: "I met teece today"
        )
        XCTAssertTrue(started)
        provider.content = "I met Thijs today"
        await observer.flushBeforeDictation()

        XCTAssertEqual(suggestions.count, 1)
        XCTAssertEqual(suggestions.first?.spoken, "teece")
        XCTAssertEqual(suggestions.first?.written, "Thijs")
        XCTAssertFalse(dictionaryStore.hasEntry(spoken: "teece"))
    }

    func testSuggestionSinkSkipsPairsAlreadyTracked() async {
        let dictionaryStore = DictionaryStore()
        dictionaryStore.declineSuggestion(spoken: "teece", written: "Thijs")
        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            outcomeRecorder: { _ in .finalized }
        )
        var suggestionCount = 0
        observer.learnSuggestionSink = { _ in suggestionCount += 1 }

        let provider = StubAmbientFieldProvider(content: "I met teece today")
        observer.ambientFieldContentProvider = provider

        let started = await startSafeObservation(
            observer,
            provider: provider,
            pastedText: "I met teece today"
        )
        XCTAssertTrue(started)
        provider.content = "I met Thijs today"
        await observer.flushBeforeDictation()

        XCTAssertEqual(suggestionCount, 0)
    }

    func testChangedTextWithNoSafeWordPairIsCorrectedWithoutNegativeReinforcement() async {
        var capturedStatuses: [DictationQualityReadbackStatus] = []
        let dictionaryStore = DictionaryStore()
        dictionaryStore.recordAutoCorrection(
            spoken: "grafanna",
            written: "Grafana",
            spokenIsRealWord: false,
            writtenIsProperNoun: true
        )
        XCTAssertTrue(dictionaryStore.correctionSnapshot().contains { $0.spoken == "grafanna" })

        let learningEngine = RecordingLearningEngine()
        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            personalizationLearningEngine: learningEngine,
            qualityRecorder: { _, status, _, _, _, _ in
                capturedStatuses.append(status)
            },
            outcomeRecorder: { _ in .finalized }
        )
        let provider = StubAmbientFieldProvider(content: "grafanna grafanna.")
        observer.ambientFieldContentProvider = provider

        let started = await startSafeObservation(
            observer,
            provider: provider,
            pastedText: "grafanna grafanna."
        )
        XCTAssertTrue(started)
        provider.content = "grafanna grafanna!"
        await observer.flushBeforeDictation()

        XCTAssertEqual(capturedStatuses, [.corrected])
        XCTAssertEqual(learningEngine.events.first?.corrections, [])
        XCTAssertTrue(learningEngine.events.first?.wasEdited == true)
        XCTAssertTrue(dictionaryStore.correctionSnapshot().contains { $0.spoken == "grafanna" })
    }

    func testDuplicateCorrectionInSingleObservationDoesNotReachThresholdTwo() async {
        let dictionaryStore = DictionaryStore()
        let learningEngine = RecordingLearningEngine()
        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            personalizationLearningEngine: learningEngine,
            outcomeRecorder: { _ in .finalized }
        )
        let provider = StubAmbientFieldProvider(content: "labs labs labs are here")
        observer.ambientFieldContentProvider = provider

        let started = await startSafeObservation(
            observer,
            provider: provider,
            pastedText: "labs labs labs are here"
        )
        XCTAssertTrue(started)
        provider.content = "Alabs Alabs Alabs are here"
        await observer.flushBeforeDictation()

        let entry = dictionaryStore.allWords.first { $0.spoken.lowercased() == "labs" }
        XCTAssertEqual(entry?.correctedCount, 1)
        XCTAssertEqual(entry?.seenUncorrectedCount, 0)
        XCTAssertEqual(entry?.spokenIsRealWord, true)
        XCTAssertFalse(dictionaryStore.correctionSnapshot().contains { $0.spoken == "labs" })
        // Personalization memory must also receive only one confirmation per
        // unique pair from a single observation.
        XCTAssertEqual(learningEngine.events.count, 1)
        XCTAssertEqual(learningEngine.events.first?.corrections.count, 1)
    }

    func testExplicitTranscriptionLanguageFlowsIntoSingleWordDiff() async {
        let dictionaryStore = DictionaryStore()
        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            outcomeRecorder: { _ in .finalized }
        )
        let provider = StubAmbientFieldProvider(content: "gehe")
        observer.ambientFieldContentProvider = provider

        let started = await observer.observe(
            deliveryOutcome: makeWholeFieldOutcome(pastedText: "gehe"),
            targetApp: nil,
            capabilities: .correctionDerivedMutations,
            appliedStylePolicy: .none,
            transcriptionLanguage: "de"
        )
        XCTAssertTrue(started)
        provider.content = "Gehex"
        await observer.flushBeforeDictation()

        let entry = dictionaryStore.allWords.first { $0.spoken.lowercased() == "gehe" }
        XCTAssertEqual(entry?.correctedCount, 1)
        XCTAssertEqual(entry?.spokenIsRealWord, true)
        XCTAssertFalse(dictionaryStore.correctionSnapshot().contains { $0.spoken == "gehe" })
    }

    func testPositionalUncorrectedAccountingPreservesCaseDowncaseEvidence() async {
        let dictionaryStore = DictionaryStore()
        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            outcomeRecorder: { _ in .finalized }
        )
        let provider = StubAmbientFieldProvider(content: "use vibe Vibe often")
        observer.ambientFieldContentProvider = provider

        for _ in 0..<3 {
            provider.content = "use vibe Vibe often"
            let started = await startSafeObservation(
                observer,
                provider: provider,
                pastedText: "use vibe Vibe often"
            )
            XCTAssertTrue(started)
            provider.content = "use vibe vibe often"
            await observer.flushBeforeDictation()
        }

        let entry = dictionaryStore.allWords.first { $0.spoken.lowercased() == "vibe" }
        XCTAssertEqual(entry?.correctedCount, 3)
        XCTAssertEqual(entry?.seenUncorrectedCount, 0)
        XCTAssertTrue(dictionaryStore.correctionSnapshot().contains { $0.spoken == "vibe" })
    }

    func testUnlearnedDistantRewriteDoesNotCountAsUncorrectedEvidence() async {
        let dictionaryStore = DictionaryStore()
        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            outcomeRecorder: { _ in .finalized }
        )
        let provider = StubAmbientFieldProvider(content: "the labs are open and the labs are listed")
        observer.ambientFieldContentProvider = provider

        for _ in 0..<2 {
            provider.content = "the labs are open and the labs are listed"
            let started = await startSafeObservation(
                observer,
                provider: provider,
                pastedText: "the labs are open and the labs are listed"
            )
            XCTAssertTrue(started)
            provider.content = "the Alabs are open and the facilities are listed"
            await observer.flushBeforeDictation()
        }

        let entry = dictionaryStore.allWords.first { $0.spoken.lowercased() == "labs" }
        XCTAssertEqual(entry?.correctedCount, 2)
        XCTAssertEqual(entry?.seenUncorrectedCount, 0)
        XCTAssertTrue(dictionaryStore.correctionSnapshot().contains { $0.spoken == "labs" })
    }

    func testUntouchedDuplicateTokenStillCountsAsUncorrectedEvidence() async {
        let dictionaryStore = DictionaryStore()
        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            outcomeRecorder: { _ in .finalized }
        )
        let provider = StubAmbientFieldProvider(content: "the labs and labs are here")
        observer.ambientFieldContentProvider = provider

        for _ in 0..<2 {
            provider.content = "the labs and labs are here"
            let started = await startSafeObservation(
                observer,
                provider: provider,
                pastedText: "the labs and labs are here"
            )
            XCTAssertTrue(started)
            provider.content = "the Alabs and labs are here"
            await observer.flushBeforeDictation()
        }

        let entry = dictionaryStore.allWords.first { $0.spoken.lowercased() == "labs" }
        XCTAssertEqual(entry?.correctedCount, 2)
        XCTAssertEqual(entry?.seenUncorrectedCount, 2)
        // Ratio is 2/4 = 0.5 < 0.6 standard ratio, so the real-word proper noun stays inactive.
        XCTAssertFalse(dictionaryStore.correctionSnapshot().contains { $0.spoken == "labs" })
    }

    func testProvisionalSamplingTransitionsFromIdleToStabilizationOnLateEdit() async {
        let dictionaryStore = DictionaryStore()
        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            readbackDelay: .seconds(60),
            maximumObservationAge: 120,
            outcomeRecorder: { _ in .finalized }
        )
        let provider = StubAmbientFieldProvider(content: "I use grafanna daily")
        observer.ambientFieldContentProvider = provider

        let started = await startSafeObservation(
            observer,
            provider: provider,
            pastedText: "I use grafanna daily"
        )
        XCTAssertTrue(started)

        // Unedited first sample stays on the sparse idle cadence.
        let idleOutcome = await observer.captureProvisionalSampleOutcomeForTesting()
        XCTAssertEqual(idleOutcome, .continueIdle)

        // Once an edit appears, provisional sampling shifts to fast stabilization,
        // and the next matching read finalizes early (.stop).
        provider.content = "I use Grafana daily"
        let editOutcome = await observer.captureProvisionalSampleOutcomeForTesting()
        XCTAssertEqual(editOutcome, .confirmStabilization)

        let settledOutcome = await observer.captureProvisionalSampleOutcomeForTesting()
        XCTAssertEqual(settledOutcome, .stop)
        XCTAssertTrue(dictionaryStore.correctionSnapshot().contains { $0.written == "Grafana" })
    }

    func testFirstProvisionalSampleRequestsStabilizationWhenEditIsAlreadyPresent() async {
        let dictionaryStore = DictionaryStore()
        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            readbackDelay: .seconds(60),
            maximumObservationAge: 120,
            outcomeRecorder: { _ in .finalized }
        )
        let provider = StubAmbientFieldProvider(content: "I use grafanna daily")
        observer.ambientFieldContentProvider = provider

        let started = await startSafeObservation(
            observer,
            provider: provider,
            pastedText: "I use grafanna daily"
        )
        XCTAssertTrue(started)

        // User edits immediately before the very first 3s sample arrives.
        provider.content = "I use Grafana daily"
        let editOutcome = await observer.captureProvisionalSampleOutcomeForTesting()
        XCTAssertEqual(editOutcome, .confirmStabilization)

        // The following stabilization probe matches the digest and finalizes early.
        let settledOutcome = await observer.captureProvisionalSampleOutcomeForTesting()
        XCTAssertEqual(settledOutcome, .stop)
        XCTAssertTrue(dictionaryStore.correctionSnapshot().contains { $0.written == "Grafana" })
    }

    func testSensitiveEmailCorrectionsAreNotSuggestedOrAutoLearned() async {
        let settings = SettingsManager.shared
        let original = settings.autoLearnVocabularyEnabled
        settings.autoLearnVocabularyEnabled = true
        defer { settings.autoLearnVocabularyEnabled = original }

        let dictionaryStore = DictionaryStore()
        let memoryStore = PersonalizationMemoryStore()
        var suggestionPairs: [(spoken: String, written: String)] = []
        var exemplarActivations: [EditExemplarActivation] = []
        memoryStore.onEditExemplarLearned = { exemplarActivations.append($0) }

        let autoLearnNotifications = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(
            forName: DictionaryStore.didAutoLearnWordNotification,
            object: nil,
            queue: nil
        ) { _ in
            autoLearnNotifications.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            personalizationLearningEngine: memoryStore,
            outcomeRecorder: { _ in .finalized }
        )
        observer.learnSuggestionSink = { candidate in
            suggestionPairs.append((candidate.spoken, candidate.written))
        }
        let provider = StubAmbientFieldProvider(content: "Please email alic@example.com today.")
        observer.ambientFieldContentProvider = provider

        for _ in 0..<3 {
            provider.content = "Please email alic@example.com today."
            let started = await startSafeObservation(
                observer,
                provider: provider,
                pastedText: "Please email alic@example.com today."
            )
            XCTAssertTrue(started)
            provider.content = "Please email alice@example.com today."
            await observer.flushBeforeDictation()
        }

        XCTAssertTrue(dictionaryStore.allWords.isEmpty)
        XCTAssertTrue(suggestionPairs.isEmpty)
        XCTAssertEqual(autoLearnNotifications.withLock { $0 }, 0)
        XCTAssertTrue(exemplarActivations.isEmpty)

        // Control: non-sensitive corrections on the same observer still learn normally.
        provider.content = "We use grafanna daily."
        let controlStarted = await startSafeObservation(
            observer,
            provider: provider,
            pastedText: "We use grafanna daily."
        )
        XCTAssertTrue(controlStarted)
        provider.content = "We use Grafana daily."
        await observer.flushBeforeDictation()
        XCTAssertTrue(dictionaryStore.allWords.contains { $0.written == "Grafana" })
    }

    func testSuggestionSinkAndDeclineStayBlockedWhenDictionarySetupFails() async throws {
        let settings = SettingsManager.shared
        let prevAutoLearn = settings.autoLearnVocabularyEnabled
        let prevHipaa = settings.hipaaMode
        settings.autoLearnVocabularyEnabled = true
        settings.hipaaMode = false
        defer {
            settings.autoLearnVocabularyEnabled = prevAutoLearn
            settings.hipaaMode = prevHipaa
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-SuggestFail-\(UUID().uuidString)", isDirectory: true)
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

        let seeded = await dataStore.performBackgroundWrite { context in
            context.insert(DictionaryWord(
                spoken: "teece",
                written: "Thijs",
                isAutoLearned: true,
                isSuppressed: true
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
        await dictionaryStore.setupAsync(store: dataStore)
        XCTAssertTrue(dictionaryStore.isSuppressionStateUnverified)
        XCTAssertTrue(dictionaryStore.isAutoLearningBlocked)

        let observer = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: PasteManager(),
            outcomeRecorder: { _ in .finalized }
        )
        var suggestionCount = 0
        observer.learnSuggestionSink = { _ in suggestionCount += 1 }
        let provider = StubAmbientFieldProvider(content: "I met teece today")
        observer.ambientFieldContentProvider = provider

        let started = await startSafeObservation(
            observer,
            provider: provider,
            pastedText: "I met teece today"
        )
        XCTAssertTrue(started)
        provider.content = "I met Thijs today"
        await observer.flushBeforeDictation()
        XCTAssertEqual(suggestionCount, 0)

        let appState = AppState(audioInputDeviceManager: AudioInputDeviceManager(
            deviceProvider: { [] },
            lidStateProvider: { false },
            observeHardware: false
        ))
        defer {
            appState.wordLearningPromptCoordinator.teardown()
            appState.shutdown()
        }
        XCTAssertTrue(appState.shouldOfferLearnedWordSuggestion())
        appState.dictionaryStore.isSuppressionStateUnverified = true
        XCTAssertFalse(appState.shouldOfferLearnedWordSuggestion())
        await appState.offerToLearnWord(CorrectionDiffEngine.Candidate(
            spoken: "teece",
            written: "Thijs",
            spokenIsRealWord: false,
            writtenIsProperNoun: true,
            isCaseDowncase: false
        ))
        XCTAssertNil(appState.wordLearningPromptCoordinator.activePrompt)
        XCTAssertEqual(appState.wordLearningPromptCoordinator.pendingCountForTesting, 0)
        appState.dictionaryStore.isSuppressionStateUnverified = false

        appState.dictionaryStore.isWorkspaceWriteSuspended = true
        XCTAssertFalse(appState.shouldOfferLearnedWordSuggestion())
        appState.dictionaryStore.isWorkspaceWriteSuspended = false

        // Declining while blocked must not recreate an entry in memory or create a duplicate row on disk.
        dictionaryStore.declineSuggestion(spoken: "teece", written: "Thijs")
        await dictionaryStore.saveChanges()
        XCTAssertFalse(dictionaryStore.hasEntry(spoken: "teece"))

        dataStore.preFetchHookForTesting = nil
        let persistedCount = await dataStore.performBackgroundWrite { context in
            try context.fetch(FetchDescriptor<DictionaryWord>())
                .filter { $0.spoken.lowercased() == "teece" }
                .count
        }
        XCTAssertEqual(persistedCount, 1)

        // After storage recovers, the original declined entry stays loaded and continues blocking suggestions.
        await dictionaryStore.setupAsync(store: dataStore)
        XCTAssertFalse(dictionaryStore.isSuppressionStateUnverified)
        XCTAssertTrue(dictionaryStore.hasEntry(spoken: "teece"))

        let recoveredStarted = await startSafeObservation(
            observer,
            provider: provider,
            pastedText: "I met teece today"
        )
        XCTAssertTrue(recoveredStarted)
        provider.content = "I met Thijs today"
        await observer.flushBeforeDictation()
        XCTAssertEqual(suggestionCount, 0)
    }

    func testExistingSuggestionConfirmAndQueuedPromptAreRejectedWhenDictionarySetupFails() async throws {
        let settings = SettingsManager.shared
        let prevAutoLearn = settings.autoLearnVocabularyEnabled
        let prevHipaa = settings.hipaaMode
        settings.autoLearnVocabularyEnabled = true
        settings.hipaaMode = false
        defer {
            settings.autoLearnVocabularyEnabled = prevAutoLearn
            settings.hipaaMode = prevHipaa
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-ConfirmFail-\(UUID().uuidString)", isDirectory: true)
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

        let seeded = await dataStore.performBackgroundWrite { context in
            context.insert(DictionaryWord(
                spoken: "teece",
                written: "Thijs",
                isAutoLearned: true,
                isSuppressed: true
            ))
            return true
        }
        XCTAssertEqual(seeded, true)

        let appState = AppState(audioInputDeviceManager: AudioInputDeviceManager(
            deviceProvider: { [] },
            lidStateProvider: { false },
            observeHardware: false
        ))
        defer {
            appState.wordLearningPromptCoordinator.teardown()
            appState.shutdown()
        }
        appState.wordLearningPromptCoordinator.start()
        XCTAssertTrue(appState.wordLearningPromptCoordinator.enqueueSuggestion(
            spoken: "teece",
            written: "Thijs"
        ))
        let promptID = try XCTUnwrap(appState.wordLearningPromptCoordinator.activePrompt?.id)

        struct InjectedDictionarySetupError: Error {}
        dataStore.preFetchHookForTesting = { operation in
            if operation == "dictionary_store_setup_async" || operation == "dictionary_store_setup" {
                throw InjectedDictionarySetupError()
            }
        }
        defer { dataStore.preFetchHookForTesting = nil }

        // Reload fails after the prompt is already displayed; confirming must recede without
        // showing "Saved" or creating a duplicate unsuppressed entry.
        await appState.dictionaryStore.setupAsync(store: dataStore)
        XCTAssertTrue(appState.dictionaryStore.isSuppressionStateUnverified)
        XCTAssertTrue(appState.dictionaryStore.isAutoLearningBlocked)

        appState.wordLearningPromptCoordinator.handleAction(.confirm, promptID: promptID)
        await appState.wordLearningPromptCoordinator.waitForPendingConfirmForTesting()
        XCTAssertNil(appState.wordLearningPromptCoordinator.activePrompt)
        XCTAssertFalse(appState.dictionaryStore.hasEntry(spoken: "teece"))
        let acceptedWhileFailed = await appState.acceptLearnedWordSuggestionConfirmingPersistence(
            WordLearningPair(spoken: "teece", written: "Thijs")
        )
        XCTAssertFalse(acceptedWhileFailed)
        await appState.dictionaryStore.saveChanges()

        dataStore.preFetchHookForTesting = nil
        let persistedRows = await dataStore.performBackgroundWrite { context in
            try context.fetch(FetchDescriptor<DictionaryWord>())
                .filter { $0.spoken.lowercased() == "teece" }
                .map(\.isSuppressed)
        }
        XCTAssertEqual(persistedRows, [true])

        // A queued suggestion enqueued before setup fails is skipped rather than presented when flushed later.
        let queuedAppState = AppState(audioInputDeviceManager: AudioInputDeviceManager(
            deviceProvider: { [] },
            lidStateProvider: { false },
            observeHardware: false
        ))
        defer {
            queuedAppState.wordLearningPromptCoordinator.teardown()
            queuedAppState.shutdown()
        }
        XCTAssertTrue(queuedAppState.wordLearningPromptCoordinator.enqueueSuggestion(
            spoken: "savior",
            written: "Xavier"
        ))
        XCTAssertEqual(queuedAppState.wordLearningPromptCoordinator.pendingCountForTesting, 1)
        queuedAppState.dictionaryStore.isSuppressionStateUnverified = true
        queuedAppState.wordLearningPromptCoordinator.start()
        XCTAssertNil(queuedAppState.wordLearningPromptCoordinator.activePrompt)
        XCTAssertEqual(queuedAppState.wordLearningPromptCoordinator.pendingCountForTesting, 0)

        // Recovery keeps the original suppressed entry loaded and continues blocking acceptSuggestion.
        await appState.dictionaryStore.setupAsync(store: dataStore)
        XCTAssertFalse(appState.dictionaryStore.isSuppressionStateUnverified)
        XCTAssertTrue(appState.dictionaryStore.hasEntry(spoken: "teece"))
        let acceptedAfterRecovery = await appState.acceptLearnedWordSuggestionConfirmingPersistence(
            WordLearningPair(spoken: "teece", written: "Thijs")
        )
        XCTAssertFalse(acceptedAfterRecovery)
    }

    func testSuggestionConfirmAwaitsPersistenceAndRollsBackOnSaveFailure() async throws {
        let settings = SettingsManager.shared
        let prevAutoLearn = settings.autoLearnVocabularyEnabled
        let prevHipaa = settings.hipaaMode
        settings.autoLearnVocabularyEnabled = true
        settings.hipaaMode = false
        defer {
            settings.autoLearnVocabularyEnabled = prevAutoLearn
            settings.hipaaMode = prevHipaa
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-ConfirmPersist-\(UUID().uuidString)", isDirectory: true)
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

        struct InjectedDictionarySaveError: Error {}

        let failingAppState = AppState(audioInputDeviceManager: AudioInputDeviceManager(
            deviceProvider: { [] },
            lidStateProvider: { false },
            observeHardware: false
        ))
        defer {
            failingAppState.wordLearningPromptCoordinator.teardown()
            failingAppState.shutdown()
        }
        await failingAppState.dictionaryStore.setupAsync(store: dataStore)
        XCTAssertFalse(failingAppState.dictionaryStore.isSuppressionStateUnverified)
        failingAppState.wordLearningPromptCoordinator.start()
        XCTAssertTrue(failingAppState.wordLearningPromptCoordinator.enqueueSuggestion(
            spoken: "teece",
            written: "Thijs"
        ))
        let failingPromptID = try XCTUnwrap(failingAppState.wordLearningPromptCoordinator.activePrompt?.id)

        dataStore.preSaveHookForTesting = { _ in
            throw InjectedDictionarySaveError()
        }
        defer { dataStore.preSaveHookForTesting = nil }

        failingAppState.wordLearningPromptCoordinator.handleAction(.confirm, promptID: failingPromptID)
        await failingAppState.wordLearningPromptCoordinator.waitForPendingConfirmForTesting()

        XCTAssertNil(failingAppState.wordLearningPromptCoordinator.activePrompt)
        XCTAssertFalse(failingAppState.dictionaryStore.hasEntry(spoken: "teece"))

        dataStore.preSaveHookForTesting = nil
        let persistedAfterFailure = await dataStore.performBackgroundWrite { context in
            try context.fetch(FetchDescriptor<DictionaryWord>())
                .filter { $0.spoken.lowercased() == "teece" }
                .count
        }
        XCTAssertEqual(persistedAfterFailure, 0)

        // Control: when SwiftData persistence succeeds, the prompt shows "Saved" and persists on disk.
        let succeedingAppState = AppState(audioInputDeviceManager: AudioInputDeviceManager(
            deviceProvider: { [] },
            lidStateProvider: { false },
            observeHardware: false
        ))
        defer {
            succeedingAppState.wordLearningPromptCoordinator.teardown()
            succeedingAppState.shutdown()
        }
        await succeedingAppState.dictionaryStore.setupAsync(store: dataStore)
        succeedingAppState.wordLearningPromptCoordinator.start()
        XCTAssertTrue(succeedingAppState.wordLearningPromptCoordinator.enqueueSuggestion(
            spoken: "teece",
            written: "Thijs"
        ))
        let succeedingPromptID = try XCTUnwrap(
            succeedingAppState.wordLearningPromptCoordinator.activePrompt?.id
        )

        succeedingAppState.wordLearningPromptCoordinator.handleAction(
            .confirm,
            promptID: succeedingPromptID
        )
        await succeedingAppState.wordLearningPromptCoordinator.waitForPendingConfirmForTesting()

        XCTAssertEqual(
            succeedingAppState.wordLearningPromptCoordinator.activePrompt?.feedback,
            .confirmed(label: "Saved")
        )
        XCTAssertTrue(succeedingAppState.dictionaryStore.hasEntry(spoken: "teece"))
        let persistedAfterSuccess = await dataStore.performBackgroundWrite { context in
            try context.fetch(FetchDescriptor<DictionaryWord>())
                .filter { $0.spoken.lowercased() == "teece" }
                .map { "\($0.written)|\($0.isSuppressed)" }
        }
        XCTAssertEqual(persistedAfterSuccess, ["Thijs|false"])
    }

    @MainActor
    func testSuggestionConfirmAndUndoPreserveConcurrentEditsAndRemovals() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Resonant-ConcurrentPersist-\(UUID().uuidString)", isDirectory: true)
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

        struct InjectedDictionarySaveError: Error {}

        let appState = AppState(audioInputDeviceManager: AudioInputDeviceManager(
            deviceProvider: { [] },
            lidStateProvider: { false },
            observeHardware: false
        ))
        defer {
            dataStore.preSaveHookForTesting = nil
            appState.wordLearningPromptCoordinator.teardown()
            appState.shutdown()
        }
        await appState.dictionaryStore.setupAsync(store: dataStore)
        appState.wordLearningPromptCoordinator.start()

        // 1. Concurrent add() replacement during a failing confirm save must not roll back the new entry.
        XCTAssertTrue(appState.wordLearningPromptCoordinator.enqueueSuggestion(
            spoken: "teece",
            written: "Thijs"
        ))
        let replacePromptID = try XCTUnwrap(appState.wordLearningPromptCoordinator.activePrompt?.id)
        let replaceGate = SaveHookGate()
        dataStore.preSaveHookForTesting = { _ in try replaceGate.enterAndWait() }

        appState.wordLearningPromptCoordinator.handleAction(.confirm, promptID: replacePromptID)
        await replaceGate.waitUntilEntered()
        dataStore.preSaveHookForTesting = nil
        appState.dictionaryStore.add(spoken: "teece", written: "Thys")
        replaceGate.resume(error: InjectedDictionarySaveError())

        await appState.wordLearningPromptCoordinator.waitForPendingConfirmForTesting()
        await appState.dictionaryStore.waitForScheduledAndActivePersistence()

        XCTAssertNil(appState.wordLearningPromptCoordinator.activePrompt)
        XCTAssertEqual(appState.dictionaryStore.words["teece"]?.written, "Thys")
        let persistedAfterReplace = await dataStore.performBackgroundWrite { context in
            try context.fetch(FetchDescriptor<DictionaryWord>())
                .filter { $0.spoken.lowercased() == "teece" }
                .map { "\($0.written)|\($0.isSuppressed)" }
        }
        XCTAssertEqual(persistedAfterReplace, ["Thys|false"])

        // 2. Concurrent remove() during a succeeding confirm save dismisses "Saved" and deletes from disk.
        appState.wordLearningPromptCoordinator.clear()
        XCTAssertTrue(appState.wordLearningPromptCoordinator.enqueueSuggestion(
            spoken: "grafanna",
            written: "Grafana"
        ))
        let deletePromptID = try XCTUnwrap(appState.wordLearningPromptCoordinator.activePrompt?.id)
        let deleteGate = SaveHookGate()
        dataStore.preSaveHookForTesting = { _ in try deleteGate.enterAndWait() }

        appState.wordLearningPromptCoordinator.handleAction(.confirm, promptID: deletePromptID)
        await deleteGate.waitUntilEntered()
        dataStore.preSaveHookForTesting = nil
        appState.dictionaryStore.remove(spoken: "grafanna")
        deleteGate.resume(error: nil)

        await appState.wordLearningPromptCoordinator.waitForPendingConfirmForTesting()
        await appState.dictionaryStore.waitForScheduledAndActivePersistence()

        XCTAssertNil(appState.wordLearningPromptCoordinator.activePrompt)
        XCTAssertFalse(appState.dictionaryStore.hasEntry(spoken: "grafanna"))
        let persistedAfterDelete = await dataStore.performBackgroundWrite { context in
            try context.fetch(FetchDescriptor<DictionaryWord>())
                .filter { $0.spoken.lowercased() == "grafanna" }
                .count
        }
        XCTAssertEqual(persistedAfterDelete, 0)

        // 3. Concurrent add() during a failing undo save preserves the manual entry instead of rolling back.
        appState.dictionaryStore.recordAutoCorrection(
            spoken: "api",
            written: "API",
            spokenIsRealWord: false
        )
        let seededSave = await appState.dictionaryStore.saveChanges()
        XCTAssertTrue(seededSave)

        let undoGate = SaveHookGate()
        dataStore.preSaveHookForTesting = { _ in try undoGate.enterAndWait() }
        let undoTask = Task { @MainActor in
            await appState.dictionaryStore.suppressAutoLearnedConfirmingPersistence(
                pairs: [WordLearningPair(spoken: "api", written: "API")]
            )
        }
        await undoGate.waitUntilEntered()
        dataStore.preSaveHookForTesting = nil
        appState.dictionaryStore.add(spoken: "api", written: "APIs")
        undoGate.resume(error: InjectedDictionarySaveError())

        let undoResult = await undoTask.value
        await appState.dictionaryStore.waitForScheduledAndActivePersistence()

        XCTAssertFalse(undoResult)
        XCTAssertEqual(appState.dictionaryStore.words["api"]?.written, "APIs")
        XCTAssertEqual(appState.dictionaryStore.words["api"]?.isSuppressed, false)
        let persistedAfterUndoRace = await dataStore.performBackgroundWrite { context in
            try context.fetch(FetchDescriptor<DictionaryWord>())
                .filter { $0.spoken.lowercased() == "api" }
                .map { "\($0.written)|\($0.isSuppressed)" }
        }
        XCTAssertEqual(persistedAfterUndoRace, ["APIs|false"])
    }

    @MainActor
    func testNotificationConfirmedSuggestionShowsSavedFeedbackWithoutUndo() throws {
        let notch = NotchCoordinator()
        notch.silenceCheckSleep = nil
        var undoCalls = 0
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .glassCircle },
            promptDuration: 5,
            feedbackDuration: 1,
            onUndo: { _, _ in undoCalls += 1 }
        )
        coordinator.start()
        defer { coordinator.teardown() }

        let pair = WordLearningPair(spoken: "teece", written: "Thijs")
        XCTAssertTrue(coordinator.presentConfirmedSuggestion(pair))
        let idlePrompt = try XCTUnwrap(coordinator.activePrompt)
        XCTAssertEqual(idlePrompt.kind, .confirmSuggestion(pair: pair))
        XCTAssertEqual(idlePrompt.feedback, .confirmed(label: "Saved"))
        XCTAssertFalse(idlePrompt.isUndoable)
        coordinator.handleAction(.undo, promptID: idlePrompt.id)
        XCTAssertEqual(undoCalls, 0)
        XCTAssertEqual(coordinator.activePrompt?.feedback, .confirmed(label: "Saved"))

        // If the matching suggestion prompt is already onscreen, confirm it in-place without making it undoable.
        coordinator.clear()
        XCTAssertTrue(coordinator.enqueueSuggestion(spoken: "grafanna", written: "Grafana"))
        let shownID = try XCTUnwrap(coordinator.activePrompt?.id)
        let matchingPair = WordLearningPair(spoken: "grafanna", written: "Grafana")
        XCTAssertTrue(coordinator.presentConfirmedSuggestion(matchingPair))
        let updated = try XCTUnwrap(coordinator.activePrompt)
        XCTAssertEqual(updated.id, shownID)
        XCTAssertEqual(updated.kind, .confirmSuggestion(pair: matchingPair))
        XCTAssertEqual(updated.feedback, .confirmed(label: "Saved"))
        XCTAssertFalse(updated.isUndoable)
        coordinator.handleAction(.undo, promptID: updated.id)
        XCTAssertEqual(undoCalls, 0)
    }
}

private final class SaveHookGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = false
    private var released = false
    private var injectedError: Error?
    private var enterWaiter: CheckedContinuation<Void, Never>?

    func enterAndWait() throws {
        let waiter: CheckedContinuation<Void, Never>?
        condition.lock()
        entered = true
        waiter = enterWaiter
        enterWaiter = nil
        condition.unlock()

        waiter?.resume()

        condition.lock()
        while !released {
            condition.wait()
        }
        let error = injectedError
        condition.unlock()
        if let error {
            throw error
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { continuation in
            condition.lock()
            if entered {
                condition.unlock()
                continuation.resume()
            } else {
                enterWaiter = continuation
                condition.unlock()
            }
        }
    }

    func resume(error: Error? = nil) {
        condition.lock()
        injectedError = error
        released = true
        condition.broadcast()
        condition.unlock()
    }
}
