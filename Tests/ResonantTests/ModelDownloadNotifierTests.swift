import Foundation
import XCTest
@testable import Resonant

final class ModelDownloadNotifierTests: XCTestCase {

    // MARK: - Guidance formatting & round-trip parsing

    func testDownloadingMessageRoundTripsForRecentlyChosenModelWithProgress() {
        let message = DictationModelDownloadGuidance.downloadingMessage(
            modelName: "Cohere Transcribe (Beta)",
            progress: 0.67,
            recentlyChosen: true
        )

        let parsed = DictationModelDownloadGuidance.parseDownloading(message)
        XCTAssertEqual(
            parsed,
            DictationModelDownloadGuidance.DownloadingInfo(
                modelName: "Cohere Transcribe",
                percent: 67,
                recentlyChosen: true
            )
        )
        XCTAssertEqual(
            DictationModelDownloadGuidance.notchTitle(for: parsed!),
            "Cohere Transcribe is still downloading · 67%"
        )
        XCTAssertEqual(
            DictationModelDownloadGuidance.notchDetail(for: parsed!),
            "Can't dictate until your new model finishes. Please wait — we'll notify you when it's done."
        )
        XCTAssertTrue(DictationModelDownloadGuidance.isWaitingMessage(message))
    }

    func testDownloadingMessageRoundTripsForNonRecentlyChosenAndUnnamedModels() {
        let named = DictationModelDownloadGuidance.downloadingMessage(
            modelName: "Parakeet v3",
            progress: 0.25,
            recentlyChosen: false
        )
        XCTAssertEqual(
            DictationModelDownloadGuidance.parseDownloading(named),
            DictationModelDownloadGuidance.DownloadingInfo(
                modelName: "Parakeet v3",
                percent: 25,
                recentlyChosen: false
            )
        )

        let unnamedNew = DictationModelDownloadGuidance.downloadingMessage(
            modelName: nil,
            progress: nil,
            recentlyChosen: true
        )
        let parsedUnnamed = DictationModelDownloadGuidance.parseDownloading(unnamedNew)
        XCTAssertEqual(
            parsedUnnamed,
            DictationModelDownloadGuidance.DownloadingInfo(
                modelName: nil,
                percent: nil,
                recentlyChosen: true
            )
        )
        XCTAssertEqual(
            DictationModelDownloadGuidance.notchTitle(for: parsedUnnamed!),
            "New model still downloading"
        )
    }

    func testLoadingMessageOnlyPromisesNotificationForRecentlyChosenModel() {
        let chosenMessage = DictationModelDownloadGuidance.loadingMessage(
            modelName: "Qwen3 ASR",
            recentlyChosen: true
        )
        let parsedChosen = DictationModelDownloadGuidance.parseLoading(chosenMessage)
        XCTAssertEqual(
            parsedChosen,
            DictationModelDownloadGuidance.LoadingInfo(
                modelName: "Qwen3 ASR",
                recentlyChosen: true
            )
        )
        XCTAssertTrue(chosenMessage.contains("notify you"))
        XCTAssertEqual(
            DictationModelDownloadGuidance.loadingNotchTitle(for: parsedChosen!),
            "Qwen3 ASR is finishing setup"
        )
        XCTAssertTrue(DictationModelDownloadGuidance.isWaitingMessage(chosenMessage))

        let ordinaryMessage = DictationModelDownloadGuidance.loadingMessage(
            modelName: "Parakeet v3",
            recentlyChosen: false
        )
        let parsedOrdinary = DictationModelDownloadGuidance.parseLoading(ordinaryMessage)
        XCTAssertEqual(
            parsedOrdinary,
            DictationModelDownloadGuidance.LoadingInfo(
                modelName: "Parakeet v3",
                recentlyChosen: false
            )
        )
        XCTAssertFalse(
            ordinaryMessage.contains("notify"),
            "Ordinary warm-up copy must not promise a notification when no waiter is registered"
        )
        XCTAssertEqual(
            DictationModelDownloadGuidance.loadingNotchDetail(for: parsedOrdinary!),
            "Dictation will work as soon as it is ready."
        )
    }

    func testPreparationFailureMessageDistinguishesDownloadFromLoad() {
        let downloadMsg = DictationModelDownloadGuidance.preparationFailedMessage(
            modelName: "Parakeet Ultra",
            phase: .download,
            errorMessage: "Offline"
        )
        XCTAssertEqual(
            DictationModelDownloadGuidance.parsePreparationFailurePhase(downloadMsg),
            .download
        )
        XCTAssertFalse(DictationModelDownloadGuidance.isWaitingMessage(downloadMsg))

        let loadMsg = DictationModelDownloadGuidance.preparationFailedMessage(
            modelName: "Parakeet Ultra",
            phase: .load,
            errorMessage: "CoreML error"
        )
        XCTAssertEqual(
            DictationModelDownloadGuidance.parsePreparationFailurePhase(loadMsg),
            .load
        )
        XCTAssertFalse(DictationModelDownloadGuidance.isWaitingMessage(loadMsg))
    }

    // MARK: - Completion notification policy

    func testNotifiesWhenUserWasWaitingAndModelBecomesReady() {
        let completion = ModelPreparationCompletion(
            modelID: "parakeet-ultra-0.6b",
            modelDisplayName: "Parakeet Ultra",
            source: .settings,
            didDownload: true,
            wasCancelled: false,
            errorMessage: nil
        )

        let decision = ModelDownloadNotificationPolicy.decide(
            completion: completion,
            wasUserWaiting: true,
            onboardingCompleted: true,
            isActiveModel: true
        )

        XCTAssertEqual(
            decision,
            .notifyReady(
                modelDisplayName: "Parakeet Ultra",
                didDownload: true,
                showNotchBanner: true,
                deliverSystemNotification: true
            )
        )
    }

    func testNotifiesWhenSettingsDownloadFinishesEvenWithoutHotkeyPress() {
        let completion = ModelPreparationCompletion(
            modelID: "cohere-transcribe-03-2026",
            modelDisplayName: "Cohere Transcribe (Beta)",
            source: .settings,
            didDownload: true,
            wasCancelled: false,
            errorMessage: nil
        )

        let decision = ModelDownloadNotificationPolicy.decide(
            completion: completion,
            wasUserWaiting: false,
            onboardingCompleted: true,
            isActiveModel: true
        )

        XCTAssertEqual(
            decision,
            .notifyReady(
                modelDisplayName: "Cohere Transcribe",
                didDownload: true,
                showNotchBanner: true,
                deliverSystemNotification: true
            )
        )
    }

    func testDoesNotNotifyForAlreadyDownloadedSettingsSwitchWhenUserWasNotWaiting() {
        let completion = ModelPreparationCompletion(
            modelID: "parakeet-tdt-0.6b-v3",
            modelDisplayName: "Parakeet v3",
            source: .settings,
            didDownload: false,
            wasCancelled: false,
            errorMessage: nil
        )

        let decision = ModelDownloadNotificationPolicy.decide(
            completion: completion,
            wasUserWaiting: false,
            onboardingCompleted: true,
            isActiveModel: true
        )

        XCTAssertEqual(decision, .none)
    }

    func testAppLaunchSkipsDuplicateNotchBannerWhenUserWasWaiting() {
        let completion = ModelPreparationCompletion(
            modelID: "parakeet-ultra-0.6b",
            modelDisplayName: "Parakeet Ultra",
            source: .appLaunch,
            didDownload: true,
            wasCancelled: false,
            errorMessage: nil
        )

        let decision = ModelDownloadNotificationPolicy.decide(
            completion: completion,
            wasUserWaiting: true,
            onboardingCompleted: true,
            isActiveModel: true
        )

        XCTAssertEqual(
            decision,
            .notifyReady(
                modelDisplayName: "Parakeet Ultra",
                didDownload: true,
                showNotchBanner: false,
                deliverSystemNotification: true
            )
        )
    }

    func testWaitingUserDuringOnboardingGetsInAppFeedbackWithoutSystemNotificationPrompt() {
        let completion = ModelPreparationCompletion(
            modelID: "parakeet-tdt-0.6b-v3",
            modelDisplayName: "Parakeet v3",
            source: .onboardingDownload,
            didDownload: true,
            wasCancelled: false,
            errorMessage: nil
        )

        let decision = ModelDownloadNotificationPolicy.decide(
            completion: completion,
            wasUserWaiting: true,
            onboardingCompleted: false,
            isActiveModel: true
        )

        XCTAssertEqual(
            decision,
            .notifyReady(
                modelDisplayName: "Parakeet v3",
                didDownload: true,
                showNotchBanner: true,
                deliverSystemNotification: false
            )
        )
    }

    func testNotifiesFailureOnlyWhenUserWasWaitingAndPreservesPhase() {
        let downloadFailure = ModelPreparationCompletion(
            modelID: "parakeet-ultra-0.6b",
            modelDisplayName: "Parakeet Ultra",
            source: .settings,
            didDownload: true,
            wasCancelled: false,
            failedPhase: .download,
            errorMessage: "The Internet connection appears to be offline."
        )

        XCTAssertEqual(
            ModelDownloadNotificationPolicy.decide(
                completion: downloadFailure,
                wasUserWaiting: true,
                onboardingCompleted: true,
                isActiveModel: true
            ),
            .notifyFailed(
                modelDisplayName: "Parakeet Ultra",
                phase: .download,
                errorMessage: "The Internet connection appears to be offline.",
                showNotchBanner: true,
                deliverSystemNotification: true
            )
        )
        XCTAssertEqual(
            ModelDownloadNotificationPolicy.decide(
                completion: downloadFailure,
                wasUserWaiting: false,
                onboardingCompleted: true,
                isActiveModel: true
            ),
            .none
        )

        let loadFailure = ModelPreparationCompletion(
            modelID: "parakeet-ultra-0.6b",
            modelDisplayName: "Parakeet Ultra",
            source: .settings,
            didDownload: true,
            wasCancelled: false,
            failedPhase: .load,
            errorMessage: "CoreML compile failed"
        )
        XCTAssertEqual(
            ModelDownloadNotificationPolicy.decide(
                completion: loadFailure,
                wasUserWaiting: true,
                onboardingCompleted: true,
                isActiveModel: true
            ),
            .notifyFailed(
                modelDisplayName: "Parakeet Ultra",
                phase: .load,
                errorMessage: "CoreML compile failed",
                showNotchBanner: true,
                deliverSystemNotification: true
            )
        )
    }

    func testSuppressesNotificationDuringOnboardingOrCancellationOrInactiveModel() {
        let onboarding = ModelPreparationCompletion(
            modelID: "parakeet-tdt-0.6b-v3",
            modelDisplayName: "Parakeet v3",
            source: .onboardingDownload,
            didDownload: true,
            wasCancelled: false,
            errorMessage: nil
        )
        XCTAssertEqual(
            ModelDownloadNotificationPolicy.decide(
                completion: onboarding,
                wasUserWaiting: false,
                onboardingCompleted: false,
                isActiveModel: true
            ),
            .none
        )

        let cancelled = ModelPreparationCompletion(
            modelID: "parakeet-ultra-0.6b",
            modelDisplayName: "Parakeet Ultra",
            source: .settings,
            didDownload: true,
            wasCancelled: true,
            errorMessage: "Cancelled"
        )
        XCTAssertEqual(
            ModelDownloadNotificationPolicy.decide(
                completion: cancelled,
                wasUserWaiting: true,
                onboardingCompleted: true,
                isActiveModel: true
            ),
            .none
        )

        let stale = ModelPreparationCompletion(
            modelID: "parakeet-ultra-0.6b",
            modelDisplayName: "Parakeet Ultra",
            source: .settings,
            didDownload: true,
            wasCancelled: false,
            errorMessage: nil
        )
        XCTAssertEqual(
            ModelDownloadNotificationPolicy.decide(
                completion: stale,
                wasUserWaiting: true,
                onboardingCompleted: true,
                isActiveModel: false
            ),
            .none
        )
    }

    // MARK: - Notifier identifiers & copy

    func testNotificationIdentifierAndCopy() {
        XCTAssertTrue(ModelDownloadNotifier.handlesNotification(identifier: ModelDownloadNotifier.requestIdentifier))
        XCTAssertFalse(ModelDownloadNotifier.handlesNotification(identifier: MicrophoneSwitchNotifier.requestIdentifier))

        let readyDownloaded = ModelDownloadNotifier.readyNotificationContent(
            modelDisplayName: "Cohere Transcribe (Beta)",
            didDownload: true
        )
        XCTAssertEqual(readyDownloaded.title, "Cohere Transcribe is ready")
        XCTAssertEqual(readyDownloaded.body, "Download finished — you can start dictating now.")

        let readyLoadedOnly = ModelDownloadNotifier.readyNotificationContent(
            modelDisplayName: "Parakeet v3",
            didDownload: false
        )
        XCTAssertEqual(readyLoadedOnly.title, "Parakeet v3 is ready")
        XCTAssertEqual(readyLoadedOnly.body, "You can start dictating now.")

        let downloadFailed = ModelDownloadNotifier.failedNotificationContent(
            modelDisplayName: "Parakeet Ultra",
            phase: .download,
            errorMessage: "Timed out"
        )
        XCTAssertEqual(downloadFailed.title, "Parakeet Ultra download failed")
        XCTAssertEqual(downloadFailed.body, "Open Speech Models in Resonant to try again.")

        let loadFailed = ModelDownloadNotifier.failedNotificationContent(
            modelDisplayName: "Parakeet Ultra",
            phase: .load,
            errorMessage: "CoreML error"
        )
        XCTAssertEqual(loadFailed.title, "Parakeet Ultra couldn't finish setup")
        XCTAssertEqual(loadFailed.body, "Open Speech Models in Resonant to try again.")
    }

    // MARK: - ModelRegistry completion callback & recent-selection tracking

    @MainActor
    func testRegistryMarksSettingsDownloadAndFiresCompletionAfterSettling() async throws {
        let model = QuickDownloadTranscriber(id: "new-model", displayName: "New Model (Beta)")
        let registry = ModelRegistry(
            adapters: [model],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )

        XCTAssertFalse(registry.isPreparingRecentlyChosenModel)

        var capturedCompletion: ModelPreparationCompletion?
        var wasDownloadingDuringCallback: Bool?
        var stateDuringCallback: ModelPreparationState?
        registry.onPreparationFinished = { completion in
            capturedCompletion = completion
            wasDownloadingDuringCallback = registry.isDownloading
            stateDuringCallback = registry.preparationState
        }

        try await registry.prepareActive(source: .settings)

        XCTAssertEqual(registry.lastUserSelectedModelID, "new-model")
        XCTAssertTrue(registry.isPreparingRecentlyChosenModel)
        XCTAssertEqual(wasDownloadingDuringCallback, false)
        XCTAssertEqual(stateDuringCallback, .ready)
        XCTAssertEqual(
            capturedCompletion,
            ModelPreparationCompletion(
                modelID: "new-model",
                modelDisplayName: "New Model (Beta)",
                source: .settings,
                didDownload: true,
                wasCancelled: false,
                failedPhase: nil,
                errorMessage: nil
            )
        )
    }

    @MainActor
    func testRegistryReportsLoadFailurePhaseDistinctlyFromDownloadFailure() async {
        let loadFailureModel = QuickDownloadTranscriber(
            id: "bad-load",
            displayName: "Bad Load Model",
            shouldFailLoad: true
        )
        let registry = ModelRegistry(
            adapters: [loadFailureModel],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )

        var captured: ModelPreparationCompletion?
        registry.onPreparationFinished = { captured = $0 }

        _ = try? await registry.prepareActive(source: .settings)

        XCTAssertEqual(captured?.failedPhase, .load)
        XCTAssertEqual(registry.lastFailurePhase, .load)
        XCTAssertEqual(captured?.wasCancelled, false)
        XCTAssertNotNil(captured?.errorMessage)

        registry.select(id: "bad-load", persistSelection: false)
        XCTAssertNil(registry.lastFailurePhase)
    }

    @MainActor
    func testRegistryDoesNotMarkNonPersistedLaunchSelectionAsRecentlyChosen() {
        let model = QuickDownloadTranscriber(id: "launch-model", displayName: "Launch Model")
        let registry = ModelRegistry(
            adapters: [model],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )

        registry.select(id: "launch-model", persistSelection: false)
        XCTAssertNil(registry.lastUserSelectedModelID)
        XCTAssertFalse(registry.isPreparingRecentlyChosenModel)
    }
}

private final class QuickDownloadTranscriber: Transcriber, @unchecked Sendable {
    let id: String
    let displayName: String
    let description = "Quick test transcriber"
    let requiresDownload = true
    let downloadSizeBytes: Int64 = 1
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = []
    let supportsAutoLanguageDetection = true

    private let lock = NSLock()
    private let shouldFailLoad: Bool
    private var downloaded = false
    private var loaded = false

    var isLoaded: Bool { lock.withLock { loaded } }
    var isDownloaded: Bool { lock.withLock { downloaded } }

    init(id: String, displayName: String, shouldFailLoad: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.shouldFailLoad = shouldFailLoad
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        onProgress(ModelDownloadProgress(fraction: 0.5, phase: .downloading))
        lock.withLock { downloaded = true }
        onProgress(ModelDownloadProgress(fraction: 1.0, phase: .downloading))
    }

    func load() async throws {
        if shouldFailLoad {
            throw TranscriberError.transcriptionFailed("synthetic load failure")
        }
        lock.withLock { loaded = true }
    }

    func transcribe(audioURL: URL, language: String?) async throws -> String { "" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "" }
    func unload() { lock.withLock { loaded = false } }
    func purgeDownloadedModel() { lock.withLock { downloaded = false; loaded = false } }
}
