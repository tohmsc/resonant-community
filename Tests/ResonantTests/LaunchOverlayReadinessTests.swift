import Foundation
import Observation
import XCTest
@testable import Resonant

@MainActor
final class LaunchOverlayReadinessTests: XCTestCase {

    func testHasLoadedLocalModelLatchAndObservation() async throws {
        let first = StubLaunchTranscriber(id: "first-model", displayName: "First Model", downloaded: true, loaded: false)
        first.failLoad = true
        let second = StubLaunchTranscriber(id: "second-model", displayName: "Second Model", downloaded: false, loaded: false)
        let registry = ModelRegistry(
            adapters: [first, second],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        let root = try makeTempDirectory("LaunchOverlayLatch")
        defer { try? FileManager.default.removeItem(at: root) }
        let appState = await makeIsolatedAppState(root: root, modelRegistry: registry)
        defer { appState.shutdown() }

        XCTAssertFalse(registry.hasLoadedLocalModel)
        XCTAssertFalse(appState.isOverlayReadyForPresentation)

        _ = try? await registry.prepareActive(source: .appLaunch)
        XCTAssertFalse(registry.hasLoadedLocalModel)
        XCTAssertFalse(appState.isOverlayReadyForPresentation)

        first.failLoad = false
        let readinessFlippedExpectation = expectation(description: "isOverlayReadyForPresentation observed true")
        withObservationTracking {
            _ = appState.isOverlayReadyForPresentation
        } onChange: {
            readinessFlippedExpectation.fulfill()
        }

        try await registry.prepareActive(source: .appLaunch)
        await fulfillment(of: [readinessFlippedExpectation], timeout: 2.0)

        XCTAssertTrue(registry.hasLoadedLocalModel)
        XCTAssertTrue(appState.isOverlayReadyForPresentation)

        // Switching to an unloaded model mid-session must keep overlays unlocked.
        registry.select(id: second.id, persistSelection: false)
        XCTAssertFalse(registry.activeIsReady)
        XCTAssertTrue(registry.hasLoadedLocalModel)
        XCTAssertTrue(appState.isOverlayReadyForPresentation)

        // Deleting a downloaded model must not re-lock the session latch.
        try registry.deleteDownloadedModel(id: second.id)
        XCTAssertTrue(registry.hasLoadedLocalModel)
        XCTAssertTrue(appState.isOverlayReadyForPresentation)
    }

    func testRegistryStartsReadyWithPreloadedAdapterAndNoteModelLoadedIfReady() async throws {
        let preloaded = StubLaunchTranscriber(id: "preloaded", displayName: "Preloaded", downloaded: true, loaded: true)
        let preloadedRegistry = ModelRegistry(
            adapters: [preloaded],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        XCTAssertTrue(preloadedRegistry.hasLoadedLocalModel)

        let lazy = StubLaunchTranscriber(id: "lazy", displayName: "Lazy", downloaded: true, loaded: false)
        let lazyRegistry = ModelRegistry(
            adapters: [lazy],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        XCTAssertFalse(lazyRegistry.hasLoadedLocalModel)

        let observedLatch = expectation(description: "noteModelLoadedIfReady triggers observation")
        withObservationTracking {
            _ = lazyRegistry.hasLoadedLocalModel
        } onChange: {
            observedLatch.fulfill()
        }

        try await lazy.load()
        lazyRegistry.noteModelLoadedIfReady(lazy)

        await fulfillment(of: [observedLatch], timeout: 2.0)
        XCTAssertTrue(lazyRegistry.hasLoadedLocalModel)
    }

    func testNotchWindowManagerShouldHideOverlayPolicy() {
        XCTAssertTrue(NotchWindowManager.shouldHideOverlay(notchHiddenSetting: false, isOverlayReadyForPresentation: false))
        XCTAssertTrue(NotchWindowManager.shouldHideOverlay(notchHiddenSetting: true, isOverlayReadyForPresentation: false))
        XCTAssertFalse(NotchWindowManager.shouldHideOverlay(notchHiddenSetting: false, isOverlayReadyForPresentation: true))
        XCTAssertTrue(NotchWindowManager.shouldHideOverlay(notchHiddenSetting: true, isOverlayReadyForPresentation: true))

        XCTAssertTrue(
            NotchWindowManager.shouldSuppressNotchOverlay(
                notchHidden: false,
                dictationIndicatorStyle: .notch,
                meetingIndicatorStyle: .notch,
                isMeetingRecording: true,
                isHotMicActive: true,
                isOverlayReadyForPresentation: false
            )
        )
        XCTAssertFalse(
            NotchWindowManager.shouldSuppressNotchOverlay(
                notchHidden: false,
                dictationIndicatorStyle: .notch,
                meetingIndicatorStyle: .notch,
                isMeetingRecording: true,
                isHotMicActive: true,
                isOverlayReadyForPresentation: true
            )
        )
    }

    func testBottomPillAndMicroIndicatorPresentationPolicies() {
        let flowStates: [NotchOverlayState] = [
            .recording(mode: .dictation, level: 0.4, elapsed: 1.0),
            .processing(progress: 0.5, stage: "Transcribing…"),
            .done(text: "Pasted!"),
            .error(message: "Failed", subtype: .generic),
            .command(stage: .listening(level: 0.2, elapsed: 0.5)),
        ]
        let nonFlowStates: [NotchOverlayState] = [
            .idle,
            .notice(NotchOverlayState.Notice(title: "Notice")),
            .hotMic(level: 0.1, liveText: ""),
        ]

        for state in flowStates {
            XCTAssertFalse(
                BottomDictationPillController.shouldPresent(
                    style: .bottomPill,
                    state: state,
                    showsLearningPrompt: false,
                    isOverlayReadyForPresentation: false
                )
            )
            XCTAssertTrue(
                BottomDictationPillController.shouldPresent(
                    style: .bottomPill,
                    state: state,
                    showsLearningPrompt: false,
                    isOverlayReadyForPresentation: true
                )
            )
            XCTAssertFalse(
                BottomDictationPillController.shouldPresent(
                    style: .notch,
                    state: state,
                    showsLearningPrompt: false,
                    isOverlayReadyForPresentation: true
                )
            )
        }

        XCTAssertFalse(
            BottomDictationPillController.shouldPresent(
                style: .bottomPill,
                state: .idle,
                showsLearningPrompt: true,
                isOverlayReadyForPresentation: false
            )
        )
        XCTAssertTrue(
            BottomDictationPillController.shouldPresent(
                style: .bottomPill,
                state: .idle,
                showsLearningPrompt: true,
                isOverlayReadyForPresentation: true
            )
        )

        for state in nonFlowStates {
            XCTAssertFalse(
                BottomDictationPillController.shouldPresent(
                    style: .bottomPill,
                    state: state,
                    showsLearningPrompt: false,
                    isOverlayReadyForPresentation: true
                )
            )
        }

        let microStyles: [DictationIndicatorStyle] = [
            .glassOrb, .caretDot, .bezelSlit, .leftMarginSliver, .cornerChamfer, .windowCornerPip
        ]
        for style in microStyles {
            for state in flowStates {
                XCTAssertFalse(
                    MicroDictationIndicatorController.shouldPresent(
                        style: style,
                        state: state,
                        isOverlayReadyForPresentation: false
                    )
                )
                XCTAssertTrue(
                    MicroDictationIndicatorController.shouldPresent(
                        style: style,
                        state: state,
                        isOverlayReadyForPresentation: true
                    )
                )
            }
            for state in nonFlowStates {
                XCTAssertFalse(
                    MicroDictationIndicatorController.shouldPresent(
                        style: style,
                        state: state,
                        isOverlayReadyForPresentation: true
                    )
                )
            }
        }
        for nonMicroStyle in [DictationIndicatorStyle.notch, .bottomPill, .menuBarGlyph] {
            XCTAssertFalse(
                MicroDictationIndicatorController.shouldPresent(
                    style: nonMicroStyle,
                    state: .recording(mode: .dictation, level: 0.4, elapsed: 1.0),
                    isOverlayReadyForPresentation: true
                )
            )
        }
    }

    func testLiveNotchAndPillControllersStayHiddenUntilLocalModelLoads() async throws {
        try await withSavedIndicatorSettings { settings in
            settings.notchHidden = false
            settings.notchIdleVisible = true
            settings.dictationIndicatorStyle = .notch

            let model = StubLaunchTranscriber(id: "stub-launch", displayName: "Stub Launch", downloaded: true, loaded: false)
            let registry = ModelRegistry(
                adapters: [model],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            let root = try makeTempDirectory("LiveNotchPillGating")
            defer { try? FileManager.default.removeItem(at: root) }

            let appState = await makeIsolatedAppState(root: root, modelRegistry: registry)
            appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
            let notchManager = NotchWindowManager(coordinator: appState.notchCoordinator, appState: appState)
            let pillController = BottomDictationPillController(coordinator: appState.notchCoordinator, appState: appState)

            notchManager.setup()
            pillController.setup()
            defer {
                notchManager.teardown()
                pillController.teardown()
                appState.shutdown()
            }

            XCTAssertFalse(notchManager.isPanelVisibleForTesting)
            XCTAssertFalse(pillController.isPanelVisibleForTesting)

            // Even if errors, notices, or recording states arrive while unloaded,
            // both the notch and the bottom pill remain hidden.
            appState.notchCoordinator.showError("Test error", subtype: .model)
            await flushMainRunLoop()
            XCTAssertFalse(notchManager.isPanelVisibleForTesting)
            XCTAssertFalse(pillController.isPanelVisibleForTesting)

            appState.notchCoordinator.showNotice(NotchOverlayState.Notice(title: "Notice"))
            await flushMainRunLoop()
            XCTAssertFalse(notchManager.isPanelVisibleForTesting)
            XCTAssertFalse(pillController.isPanelVisibleForTesting)

            settings.dictationIndicatorStyle = .bottomPill
            appState.notchCoordinator.setState(.recording(mode: .dictation, level: 0.5, elapsed: 1))
            await flushMainRunLoop()
            XCTAssertFalse(notchManager.isPanelVisibleForTesting)
            XCTAssertFalse(pillController.isPanelVisibleForTesting)

            appState.notchCoordinator.setState(.idle)
            try await registry.prepareActive(source: .appLaunch)
            appState.notchCoordinator.showDone("Local model ready", timeout: .seconds(3.5))
            await flushMainRunLoop()

            XCTAssertTrue(appState.isOverlayReadyForPresentation)
            XCTAssertTrue(pillController.isPanelVisibleForTesting)
            XCTAssertFalse(notchManager.isPanelVisibleForTesting)

            settings.dictationIndicatorStyle = .notch
            await flushMainRunLoop()
            XCTAssertTrue(notchManager.isPanelVisibleForTesting)

            settings.notchHidden = true
            await flushMainRunLoop()
            XCTAssertFalse(notchManager.isPanelVisibleForTesting)

            settings.notchHidden = false
            await flushMainRunLoop()
            XCTAssertTrue(notchManager.isPanelVisibleForTesting)
        }
    }

    func testLiveNotchRespectsNotchHiddenTrueAfterModelLoads() async throws {
        try await withSavedIndicatorSettings { settings in
            settings.notchHidden = true
            settings.notchIdleVisible = true
            settings.dictationIndicatorStyle = .notch

            let model = StubLaunchTranscriber(id: "stub-hidden", displayName: "Stub Hidden", downloaded: true, loaded: false)
            let registry = ModelRegistry(
                adapters: [model],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            let root = try makeTempDirectory("LiveNotchHiddenSetting")
            defer { try? FileManager.default.removeItem(at: root) }

            let appState = await makeIsolatedAppState(root: root, modelRegistry: registry)
            appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
            let notchManager = NotchWindowManager(coordinator: appState.notchCoordinator, appState: appState)
            notchManager.setup()
            defer {
                notchManager.teardown()
                appState.shutdown()
            }

            XCTAssertFalse(notchManager.isPanelVisibleForTesting)
            try await registry.prepareActive(source: .appLaunch)
            appState.notchCoordinator.showDone("Local model ready", timeout: .seconds(3.5))
            await flushMainRunLoop()

            XCTAssertTrue(appState.isOverlayReadyForPresentation)
            XCTAssertFalse(notchManager.isPanelVisibleForTesting)
        }
    }

    func testTriggerKeyShowsRecordingOverlayImmediatelyBeforeModelLoadsAndBeforeCommandGrace() async throws {
        try await withSavedIndicatorSettings { settings in
            settings.notchHidden = false
            settings.notchIdleVisible = true
            settings.dictationIndicatorStyle = .bottomPill
            settings.hotkeyMode = .hold

            let model = StubLaunchTranscriber(id: "stub-unloaded", displayName: "Stub Unloaded", downloaded: true, loaded: false)
            let registry = ModelRegistry(
                adapters: [model],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            let root = try makeTempDirectory("ImmediateTriggerOverlay")
            defer { try? FileManager.default.removeItem(at: root) }

            let appState = await makeIsolatedAppState(root: root, modelRegistry: registry)
            appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
            let pillController = BottomDictationPillController(coordinator: appState.notchCoordinator, appState: appState)
            pillController.setup()
            appState.bindHotkeyCallbacksForTesting()
            appState.hotkeyManager.debugConfigure(
                trigger: .fn,
                mode: .hold,
                holdToTalkLockEnabled: true,
                doubleTapLockEnabled: true
            )
            defer {
                appState.hotkeyManager.teardown()
                pillController.teardown()
                appState.shutdown()
            }

            XCTAssertFalse(appState.isOverlayReadyForPresentation)
            XCTAssertFalse(pillController.isPanelVisibleForTesting)

            // Simulate Fn down when model isn't loaded and command-chord grace (250 ms) is active.
            appState.hotkeyManager.debugSimulateTriggerDown(controlHeld: false)
            XCTAssertTrue(appState.isOverlayReadyForPresentation)
            XCTAssertEqual(
                appState.notchCoordinator.state,
                .recording(mode: .dictation, level: 0, elapsed: 0)
            )

            // Flush ~60 ms — still well inside the 250 ms command-chord grace — to verify pill visibility.
            await flushMainRunLoop()
            XCTAssertTrue(pillController.isPanelVisibleForTesting)

            // Cancel during grace (tap release + intervening key invalidating .gap) clears speculative overlay.
            appState.hotkeyManager.debugSimulateTriggerUp()
            appState.hotkeyManager.debugSimulateOtherKeyDown(keyCode: 0)
            await flushMainRunLoop()
            XCTAssertEqual(appState.notchCoordinator.state, .idle)
        }
    }

    func testStartDictationShowsRecordingImmediatelyWithoutOpeningMicrophoneSpinner() async throws {
        try await withSavedIndicatorSettings { settings in
            settings.hotkeyMode = .hold
            let model = StubLaunchTranscriber(id: "stub-ready", displayName: "Stub Ready", downloaded: true, loaded: true)
            let registry = ModelRegistry(
                adapters: [model],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            let root = try makeTempDirectory("NoOpeningSpinner")
            defer { try? FileManager.default.removeItem(at: root) }

            let appState = await makeIsolatedAppState(root: root, modelRegistry: registry)
            appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
            appState.pauseHotMicForDictationStartOverrideForTesting = {}
            var observedStateWhileOpeningMic: NotchOverlayState?
            var preRollActiveWhileOpeningMic: Bool?
            appState.startDictationRecordingOverrideForTesting = { _ in
                observedStateWhileOpeningMic = appState.notchCoordinator.state
                preRollActiveWhileOpeningMic = appState.audioRecorder.isCapturingPreRoll
            }
            defer { appState.shutdown() }

            await appState.startDictation()
            XCTAssertEqual(preRollActiveWhileOpeningMic, false)
            XCTAssertEqual(
                observedStateWhileOpeningMic,
                .recording(mode: .dictation, level: 0, elapsed: 0)
            )
            await appState.cancelRecording(reason: "test_cleanup", shouldTrackCancellation: false)
        }
    }

    // MARK: - Helpers

    private func flushMainRunLoop() async {
        for _ in 0..<6 {
            await Task.yield()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedAppState(root: URL, modelRegistry: ModelRegistry) async -> AppState {
        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let recoveryStore = RecoveryStore(rootURL: root)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            modelRegistry: modelRegistry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: recoveryStore
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.memoManager.supportRootOverrideForTesting = root
        return appState
    }

    private func withSavedIndicatorSettings(_ body: (SettingsManager) async throws -> Void) async throws {
        let settings = SettingsManager.shared
        let notchHidden = settings.notchHidden
        let notchIdleVisible = settings.notchIdleVisible
        let indicatorStyle = settings.dictationIndicatorStyle
        let indicatorAtBottom = settings.dictationIndicatorAtBottom
        let selectedModelId = settings.selectedModelId
        let hotkeyMode = settings.hotkeyMode
        defer {
            settings.notchHidden = notchHidden
            settings.notchIdleVisible = notchIdleVisible
            settings.dictationIndicatorStyle = indicatorStyle
            settings.dictationIndicatorAtBottom = indicatorAtBottom
            settings.selectedModelId = selectedModelId
            settings.hotkeyMode = hotkeyMode
        }
        try await body(settings)
    }
}

private final class StubLaunchTranscriber: Transcriber, @unchecked Sendable {
    let id: String
    let displayName: String
    let description = "Stub launch transcriber"
    let requiresDownload = true
    let downloadSizeBytes: Int64 = 1
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = []
    let supportsAutoLanguageDetection = true

    private let lock = NSLock()
    private var downloaded: Bool
    private var loaded: Bool
    var failLoad = false

    var isDownloaded: Bool { lock.withLock { downloaded } }
    var isLoaded: Bool { lock.withLock { loaded } }

    init(id: String, displayName: String, downloaded: Bool, loaded: Bool) {
        self.id = id
        self.displayName = displayName
        self.downloaded = downloaded
        self.loaded = loaded
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        onProgress(ModelDownloadProgress(fraction: 1.0, phase: .downloading))
        lock.withLock { downloaded = true }
    }

    func load() async throws {
        if failLoad {
            throw TranscriberError.transcriptionFailed("synthetic load failure")
        }
        lock.withLock { loaded = true }
    }

    func transcribe(audioURL: URL, language: String?) async throws -> String { "" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "" }
    func unload() { lock.withLock { loaded = false } }
    func purgeDownloadedModel() { lock.withLock { downloaded = false; loaded = false } }
}
