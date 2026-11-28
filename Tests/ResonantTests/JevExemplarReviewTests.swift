import XCTest
import SwiftData
@testable import Resonant

@MainActor
final class JevExemplarReviewTests: XCTestCase {
    private let style = DictationEditExemplar(
        original: "I will send the report tomorrow.", edited: "i will send the report tomorrow"
    )
    private let surface = SurfaceClassifier.classify(
        appName: "Slack", bundleId: "com.tinyspeck.slackmacgap", windowTitle: nil, browserURL: nil
    )

    private func review(
        _ category: JevExemplarReview.Category = .formatting,
        confidence: Double = 0.99, meaning: Double = 0.99, reusable: Double = 0.99,
        policy: String = JevExemplarReview.currentPolicyVersion
    ) -> JevExemplarReview {
        JevExemplarReview(policyVersion: policy, model: "jev-test", category: category,
                          confidence: confidence, meaningPreserved: meaning, reusableStyle: reusable)
    }

    private func record(_ pair: DictationEditExemplar, in store: PersonalizationMemoryStore,
                        capabilities: LearningCapabilities = .correctionDerivedMutations) async {
        await store.recordCorrectionEvent(
            pastedText: pair.original, editedText: pair.edited, rawTranscript: nil, corrections: [],
            context: CorrectionObservationContext(appName: surface.appName, bundleId: surface.bundleId,
                windowTitle: nil, browserURL: nil, contextPacket: nil),
            wasEdited: true, capabilities: capabilities
        )
    }

    func testPackagedRolloutAndExplicitKillSwitch() {
        XCTAssertEqual(JevExemplarReviewMode.resolve(environmentValue: nil, bundleValue: "shadow"), .shadow)
        XCTAssertEqual(JevExemplarReviewMode.resolve(environmentValue: "off", bundleValue: "shadow"), .off)
        XCTAssertEqual(JevExemplarReviewMode.resolve(environmentValue: "invalid", bundleValue: "shadow"), .off)
        XCTAssertEqual(JevExemplarReviewMode.resolve(environmentValue: nil, bundleValue: nil), .off)
    }

    func testAcceptanceRequiresStyleAndEveryThreshold() {
        XCTAssertTrue(review().acceptsStyleExample)
        XCTAssertTrue(review(.phrasing).acceptsStyleExample)
        for category in [JevExemplarReview.Category.recognition, .contentChange, .uncertain] {
            XCTAssertFalse(review(category).acceptsStyleExample)
        }
        XCTAssertFalse(review(confidence: 0.89).acceptsStyleExample)
        XCTAssertFalse(review(meaning: 0.94).acceptsStyleExample)
        XCTAssertFalse(review(reusable: 0.89).acceptsStyleExample)
        XCTAssertFalse(review(confidence: .nan).acceptsStyleExample)
        XCTAssertFalse(review(meaning: 1.1).acceptsStyleExample)
        XCTAssertFalse(review(policy: "old-policy").acceptsStyleExample)
        XCTAssertEqual(JevExemplarReview.decode(review().json), review())
        XCTAssertNil(JevExemplarReview.decode("{}"))
    }

    func testPrivacyEligibilityTruthTable() {
        for mode in [JevExemplarReviewMode.off, .shadow, .filter] {
            for mask in 0..<32 {
                let cloud = mask & 1 != 0, consent = mask & 2 != 0
                let hipaa = mask & 4 != 0, access = mask & 8 != 0, signedIn = mask & 16 != 0
                XCTAssertEqual(JevExemplarReviewEligibility.allowsRequest(
                    mode: mode, cloudEnabled: cloud, examplesConsent: consent,
                    hipaaMode: hipaa, hasCloudAccess: access, signedIn: signedIn
                ), mode != .off && cloud && consent && !hipaa && access && signedIn)
            }
        }
    }

    func testRedactedFactsCannotBecomeStyleEvidence() {
        XCTAssertNil(JevExemplarReview.sanitizedInput(DictationEditExemplar(
            original: "Send the report to alice@example.com tomorrow.",
            edited: "send the report to bob@example.com tomorrow"
        )))
        XCTAssertNotNil(JevExemplarReview.sanitizedInput(style))
    }

    func testOffDoesNotCallReviewerAndShadowDoesNotChangeSelection() async {
        let store = PersonalizationMemoryStore()
        var calls = 0
        store.exemplarReviewer = { [self] _, _ in calls += 1; return review(.contentChange) }
        await record(style, in: store)
        await store.waitForExemplarReviews()
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(store.snapshot(for: surface).editExemplars, [style])
        store.exemplarReviewMode = { .shadow }
        await record(style, in: store)
        await store.waitForExemplarReviews()
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(store.snapshot(for: surface).editExemplars.count, 2)
        store.exemplarReviewMode = { .filter }
        XCTAssertTrue(store.snapshot(for: surface).editExemplars.isEmpty)
    }

    func testFilterRejectsMeaningChangesThatPassTokenOverlap() async {
        let store = PersonalizationMemoryStore()
        store.exemplarReviewMode = { .filter }
        let factual = DictationEditExemplar(
            original: "I will send the report on Tuesday.", edited: "I will send the report on Wednesday."
        )
        XCTAssertNotNil(DictationEditExemplarFilter.candidate(original: factual.original, edited: factual.edited))
        store.exemplarReviewer = { [self] pair, _ in
            review(pair == style ? .formatting : .contentChange)
        }
        await record(factual, in: store)
        await store.waitForExemplarReviews()
        await record(style, in: store)
        await store.waitForExemplarReviews()
        XCTAssertEqual(store.snapshot(for: surface).editExemplars, [style])
    }

    func testUnavailableReviewerAndMissingCapabilitiesFailClosed() async {
        let store = PersonalizationMemoryStore()
        store.exemplarReviewMode = { .filter }
        var calls = 0
        store.exemplarReviewer = { _, _ in calls += 1; return nil }
        await record(style, in: store, capabilities: .none)
        await store.waitForExemplarReviews()
        XCTAssertEqual(calls, 0)
        await record(style, in: store)
        await store.waitForExemplarReviews()
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(store.snapshot(for: surface).editExemplars.isEmpty)
    }

    func testClearingPendingReviewCannotRestoreExample() async {
        let store = PersonalizationMemoryStore()
        store.exemplarReviewMode = { .filter }
        let (started, signal) = AsyncStream<Void>.makeStream()
        store.exemplarReviewer = { [self] _, _ in
            signal.yield(())
            signal.finish()
            // Cancellation makes the reviewer return a late success.
            try? await Task.sleep(for: .seconds(30))
            return review()
        }
        await record(style, in: store)
        for await _ in started { break }
        await store.clearCorrectionEvents()
        XCTAssertTrue(store.snapshot(for: surface).editExemplars.isEmpty)
    }

    func testReviewsPersistAndOldEventsAreNotUploadedOnReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dataStore = Resonant.DataStore(storeURLOverride: directory.appendingPathComponent("test.store"))
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)
        let store = PersonalizationMemoryStore()
        store.setup(store: dataStore)
        store.exemplarReviewMode = { .filter }
        store.exemplarReviewer = { [self] _, _ in review() }
        await record(style, in: store)
        await store.waitForExemplarReviews()
        let events = dataStore.fetch(FetchDescriptor<DictationCorrectionEvent>())
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(JevExemplarReview.decode(events.first?.jevReviewJSON)?.acceptsStyleExample == true)

        let reloaded = PersonalizationMemoryStore()
        reloaded.exemplarReviewMode = { .filter }
        var calls = 0
        reloaded.exemplarReviewer = { [self] _, _ in calls += 1; return review() }
        let reopenedDataStore = Resonant.DataStore(storeURLOverride: directory.appendingPathComponent("test.store"))
        await reopenedDataStore.setup()
        XCTAssertTrue(reopenedDataStore.isReady)
        reloaded.setup(store: reopenedDataStore)
        await reloaded.waitForExemplarReviews()
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(reloaded.snapshot(for: surface).editExemplars, [style])
    }

    func testLegacyStoreMigratesWithUnreviewedExamples() async throws {
        let fixture = try LegacyPersonalizationStoreFixture.makeCopy()
        defer { fixture.remove() }
        let dataStore = Resonant.DataStore(storeURLOverride: fixture.storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)
        XCTAssertNil(dataStore.setupError)
        XCTAssertTrue(dataStore.fetch(FetchDescriptor<DictationCorrectionEvent>()).allSatisfy { $0.jevReviewJSON == nil })
        let store = PersonalizationMemoryStore()
        store.exemplarReviewMode = { .filter }
        store.setup(store: dataStore)
        XCTAssertTrue(store.snapshot(for: surface).editExemplars.isEmpty)
    }

    func testPendingReviewsAreBoundedAndDoNotBlockCorrectionRecording() async {
        let store = PersonalizationMemoryStore()
        store.exemplarReviewMode = { .filter }
        let (started, signal) = AsyncStream<Void>.makeStream()
        var calls = 0
        store.exemplarReviewer = { [self] _, _ in
            calls += 1
            signal.yield(())
            try? await Task.sleep(for: .seconds(30))
            return review()
        }
        // These all return while the provider is still pending.
        for _ in 0..<4 { await record(style, in: store) }
        var starts = 0
        for await _ in started {
            starts += 1
            if starts == 2 { break }
        }
        XCTAssertEqual(calls, 2)
        XCTAssertTrue(store.snapshot(for: surface).editExemplars.isEmpty)
        await store.quiesceForWorkspaceClear()
        signal.finish()
        XCTAssertTrue(store.snapshot(for: surface).editExemplars.isEmpty)
    }
}
