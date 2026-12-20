import AppKit
import XCTest
@testable import Resonant

@MainActor
final class IndicatorFullscreenZOrderTests: XCTestCase {

    // MARK: - Collection Behavior & Panel Configuration

    func testFloatingAndActiveSpacePullBehaviorsIncludeCanJoinAllApplications() {
        let floating = IndicatorOverlayWindowSupport.floatingCollectionBehavior
        XCTAssertTrue(floating.contains(.canJoinAllSpaces))
        XCTAssertTrue(floating.contains(.stationary))
        XCTAssertTrue(floating.contains(.fullScreenAuxiliary))
        XCTAssertTrue(floating.contains(.ignoresCycle))
        XCTAssertTrue(floating.contains(.canJoinAllApplications))
        XCTAssertFalse(floating.contains(.moveToActiveSpace))

        let pull = IndicatorOverlayWindowSupport.activeSpacePullCollectionBehavior
        XCTAssertTrue(pull.contains(.moveToActiveSpace))
        XCTAssertTrue(pull.contains(.stationary))
        XCTAssertTrue(pull.contains(.fullScreenAuxiliary))
        XCTAssertTrue(pull.contains(.ignoresCycle))
        XCTAssertTrue(pull.contains(.canJoinAllApplications))
        XCTAssertFalse(pull.contains(.canJoinAllSpaces))
    }

    func testConfigureFloatingPanelSetsFloatingAndPreservesScreenSaverLevelAfterIsFloatingPanel() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Simulate AppKit default where hidesOnDeactivate starts true and level starts normal.
        panel.hidesOnDeactivate = true
        panel.level = .normal

        IndicatorOverlayWindowSupport.configureFloatingPanel(
            panel,
            level: IndicatorOverlayWindowSupport.panelWindowLevel,
            collectionBehavior: IndicatorOverlayWindowSupport.floatingCollectionBehavior
        )

        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertFalse(panel.hidesOnDeactivate)
        // Crucial: level must remain panelWindowLevel even though setting isFloatingPanel resets level to .floating.
        XCTAssertEqual(panel.level, IndicatorOverlayWindowSupport.panelWindowLevel)
        XCTAssertEqual(panel.level.rawValue, Int(CGWindowLevelForKey(.screenSaverWindow)))
        XCTAssertTrue(panel.level.rawValue > NSWindow.Level.floating.rawValue)
        XCTAssertEqual(panel.collectionBehavior, IndicatorOverlayWindowSupport.floatingCollectionBehavior)
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllApplications))
        XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
    }

    func testPresentFloatingPanelSupportsForcedAttachOnHiddenReplacementPanel() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "No screen available")
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        defer { panel.close() }

        _ = IndicatorOverlayWindowSupport.presentFloatingPanel(
            panel,
            level: IndicatorOverlayWindowSupport.panelWindowLevel,
            collectionBehavior: IndicatorOverlayWindowSupport.floatingCollectionBehavior,
            forceSpaceReattach: true,
            autoReattachWhenOffActiveSpace: false
        )

        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertEqual(panel.level, IndicatorOverlayWindowSupport.panelWindowLevel)
        XCTAssertEqual(panel.collectionBehavior, IndicatorOverlayWindowSupport.floatingCollectionBehavior)
    }

    // MARK: - Space Rehome Budget State Machine

    func testSpaceRehomeBudgetRetriesWithSpacingAndEscalatesToPanelRecreation() {
        var budget = IndicatorSpaceRehomeBudget()

        // Attempt 1 allowed immediately when off active space
        XCTAssertEqual(budget.decide(now: 10.0, isOnActiveSpace: false), .rehome)
        // Within retrySpacings[0] (0.15s) -> throttled
        XCTAssertEqual(budget.decide(now: 10.10, isOnActiveSpace: false), .none)
        // Past 0.15s -> Attempt 2
        XCTAssertEqual(budget.decide(now: 10.16, isOnActiveSpace: false), .rehome)
        // Within retrySpacings[1] (0.35s) -> throttled
        XCTAssertEqual(budget.decide(now: 10.40, isOnActiveSpace: false), .none)
        // Past 0.35s -> Attempt 3
        XCTAssertEqual(budget.decide(now: 10.52, isOnActiveSpace: false), .rehome)
        // Within retrySpacings[2] (0.75s) -> throttled
        XCTAssertEqual(budget.decide(now: 11.00, isOnActiveSpace: false), .none)
        // Past 0.75s after maxRehomeAttempts (3) -> escalate to .recreatePanel
        XCTAssertEqual(budget.decide(now: 11.28, isOnActiveSpace: false), .recreatePanel)
        // Bounded once per off-space episode: further off-space checks before landing return .none
        XCTAssertEqual(budget.decide(now: 12.10, isOnActiveSpace: false), .none)

        // When panel lands on active space, budget returns .none and resets for future spaces
        XCTAssertEqual(budget.decide(now: 12.15, isOnActiveSpace: true), .none)
        XCTAssertEqual(budget.decide(now: 12.20, isOnActiveSpace: false), .rehome)
    }

    func testDriveSpaceRecoveryCallbackScheduleReachesPanelRecreationAutomatically() async {
        XCTAssertEqual(IndicatorSpaceRehomeBudget.followUpDelaysMs, [180, 380, 780])

        let observer = IndicatorSpaceTransitionObserver()
        var rehomeAttempts = 0
        var recreations = 0
        var recreatedExpectationFulfilled = false

        @MainActor
        func step() {
            IndicatorOverlayWindowSupport.driveSpaceRecovery(
                present: { forceReattach in
                    if forceReattach {
                        rehomeAttempts += 1
                    }
                    return false
                },
                observer: observer,
                recreatePanel: {
                    recreations += 1
                    recreatedExpectationFulfilled = true
                },
                retryAction: {
                    step()
                }
            )
        }

        step()
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !recreatedExpectationFulfilled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        observer.stop()

        XCTAssertEqual(rehomeAttempts, IndicatorSpaceRehomeBudget.maxRehomeAttempts)
        XCTAssertEqual(recreations, 1)
        XCTAssertNil(observer.rehomeBudget.nextRetryDelay())
    }

    func testDriveSpaceRecoveryIsSafeAgainstReentrantPresentationCallback() {
        let observer = IndicatorSpaceTransitionObserver()
        defer { observer.stop() }

        var presentCalls = 0
        var reenteredInsidePresent = false

        @MainActor
        func recover() {
            IndicatorOverlayWindowSupport.driveSpaceRecovery(
                present: { forceReattach in
                    presentCalls += 1
                    if !forceReattach && !reenteredInsidePresent {
                        reenteredInsidePresent = true
                        recover()
                    }
                    return false
                },
                observer: observer,
                recreatePanel: {
                    XCTFail("First recovery pass must not immediately recreate panel")
                },
                retryAction: {}
            )
        }

        recover()

        XCTAssertTrue(reenteredInsidePresent)
        // Outer pass calls present(false) and present(true); synchronous inner re-entry is suppressed.
        XCTAssertEqual(presentCalls, 2)
        XCTAssertEqual(observer.rehomeBudget.rehomeAttempts, 1)
    }

    // MARK: - Live Controller & Adapter Configuration Checks

    func testGlassCircleDoesNotRestartSpaceObserverAcrossSyncPresentationTransitions() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "No screen available")
        let root = try makeTempDirectory("ZOrderGlassCircle")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ModelRegistry(
            adapters: [ZOrderStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        registry.select(id: "parakeet-tdt-0.6b-v3", persistSelection: false)
        let appState = await makeIsolatedAppState(root: root, modelRegistry: registry)
        defer { appState.shutdown() }

        let settings = appState.settingsManager
        let savedStyle = settings.dictationIndicatorStyle
        let savedLayout = settings.bottomPillLayout
        let savedCircle = settings.glassCircleEnabled
        let savedHideWhenIdle = settings.glassCircleHideWhenIdle
        defer {
            settings.dictationIndicatorStyle = savedStyle
            settings.bottomPillLayout = savedLayout
            settings.glassCircleEnabled = savedCircle
            settings.glassCircleHideWhenIdle = savedHideWhenIdle
        }
        settings.dictationIndicatorStyle = .bottomPill
        settings.bottomPillLayout = .glass
        settings.glassCircleEnabled = true
        settings.glassCircleHideWhenIdle = false

        let controller = GlassCircleController(coordinator: appState.notchCoordinator, appState: appState)
        controller.setup()
        defer { controller.teardown() }

        let initialStarts = controller.spaceObserverStartCount
        XCTAssertEqual(initialStarts, 1)

        // Drive multiple coordinator state transitions so standalone syncPresentation() runs repeatedly.
        appState.notchCoordinator.setState(.recording(mode: .dictation, level: 0.4, elapsed: 1.2))
        try? await Task.sleep(for: .milliseconds(30))
        appState.notchCoordinator.setState(.processing(progress: 0.5, stage: "Transcribing"))
        try? await Task.sleep(for: .milliseconds(30))
        appState.notchCoordinator.setState(.idle)
        try? await Task.sleep(for: .milliseconds(30))
        appState.notchCoordinator.setState(.recording(mode: .dictation, level: 0.6, elapsed: 2.0))
        try? await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(
            controller.spaceObserverStartCount,
            initialStarts,
            "syncPresentation must not tear down and restart the space observer on every state change"
        )

        if let panel = controller.panelForTesting {
            XCTAssertTrue(panel.isFloatingPanel)
            XCTAssertFalse(panel.hidesOnDeactivate)
            XCTAssertEqual(panel.level, IndicatorOverlayWindowSupport.panelWindowLevel)
            XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllApplications))
            XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        }
    }

    func testDeselectedGlassCircleRemainsHiddenAcrossFullscreenRoundTrip() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "No screen available")
        let root = try makeTempDirectory("ZOrderDeselectedCircle")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ModelRegistry(
            adapters: [ZOrderStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        registry.select(id: "parakeet-tdt-0.6b-v3", persistSelection: false)
        let appState = await makeIsolatedAppState(root: root, modelRegistry: registry)
        defer { appState.shutdown() }

        let settings = appState.settingsManager
        let savedStyle = settings.dictationIndicatorStyle
        let savedLayout = settings.bottomPillLayout
        let savedCircle = settings.glassCircleEnabled
        let savedHideWhenIdle = settings.glassCircleHideWhenIdle
        defer {
            settings.dictationIndicatorStyle = savedStyle
            settings.bottomPillLayout = savedLayout
            settings.glassCircleEnabled = savedCircle
            settings.glassCircleHideWhenIdle = savedHideWhenIdle
        }
        settings.dictationIndicatorStyle = .bottomPill
        settings.bottomPillLayout = .glass
        settings.glassCircleEnabled = true
        settings.glassCircleHideWhenIdle = false

        let controller = GlassCircleController(coordinator: appState.notchCoordinator, appState: appState)
        var fullscreenOnTop = false
        controller.fullScreenAppOnTopProvider = { fullscreenOnTop }
        controller.setup()
        defer { controller.teardown() }

        XCTAssertTrue(controller.isPanelVisibleForTesting)

        fullscreenOnTop = true
        controller.refreshFullscreenVisibilityForTesting()
        XCTAssertTrue(controller.presentationModelForTesting.fullscreenIdleHidden)

        // Deselect glass circle while fullscreenIdleHidden is still true, then leave fullscreen.
        settings.glassCircleEnabled = false
        controller.syncPresentation()
        XCTAssertFalse(controller.presentationModelForTesting.isPresented)
        XCTAssertFalse(controller.isPanelVisibleForTesting)

        fullscreenOnTop = false
        controller.refreshFullscreenVisibilityForTesting()
        XCTAssertFalse(
            controller.isPanelVisibleForTesting,
            "Deselected Glass Circle must stay ordered out when exiting fullscreen"
        )
    }

    func testBottomPillAndNotchAndRouterConfigureFullscreenOverlayPanels() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "No screen available")
        let root = try makeTempDirectory("ZOrderControllers")
        defer { try? FileManager.default.removeItem(at: root) }
        let appState = await makeIsolatedAppState(root: root)
        defer { appState.shutdown() }

        let pillController = BottomDictationPillController(
            coordinator: appState.notchCoordinator,
            appState: appState
        )
        pillController.setup()
        defer { pillController.teardown() }

        appState.notchCoordinator.setState(.recording(mode: .dictation, level: 0.5, elapsed: 0.5))
        if let pillPanel = pillController.panelForTesting {
            XCTAssertTrue(pillPanel.isFloatingPanel)
            XCTAssertFalse(pillPanel.hidesOnDeactivate)
            XCTAssertEqual(pillPanel.level, IndicatorOverlayWindowSupport.panelWindowLevel)
            XCTAssertTrue(pillPanel.collectionBehavior.contains(.canJoinAllApplications))
            XCTAssertTrue(pillPanel.collectionBehavior.contains(.fullScreenAuxiliary))
            XCTAssertTrue(pillPanel.collectionBehavior.contains(.ignoresCycle))
        }

        let notchManager = NotchWindowManager(coordinator: appState.notchCoordinator, appState: appState)
        notchManager.setup()
        defer { notchManager.teardown() }
        if let notchPanel = notchManager.panelForTesting {
            XCTAssertTrue(notchPanel.isFloatingPanel)
            XCTAssertFalse(notchPanel.hidesOnDeactivate)
            XCTAssertEqual(notchPanel.level, IndicatorOverlayWindowSupport.panelWindowLevel)
            XCTAssertTrue(notchPanel.collectionBehavior.contains(.canJoinAllApplications))
            XCTAssertTrue(notchPanel.collectionBehavior.contains(.fullScreenAuxiliary))
            XCTAssertTrue(notchPanel.collectionBehavior.contains(.ignoresCycle))
        }

        let microController = MicroDictationIndicatorController(
            coordinator: appState.notchCoordinator,
            appState: appState,
            boundStyle: .caretDot
        )
        microController.setup()
        defer { microController.teardown() }
        microController.render(
            snapshot: makeSnapshot(style: .caretDot, overlayState: .recording(mode: .dictation, level: 0.3, elapsed: 0.2)),
            isActiveForSelection: true
        )
        if let microPanel = microController.panelForTesting {
            XCTAssertTrue(microPanel.isFloatingPanel)
            XCTAssertFalse(microPanel.hidesOnDeactivate)
            XCTAssertEqual(microPanel.level, IndicatorOverlayWindowSupport.panelWindowLevel)
            XCTAssertTrue(microPanel.collectionBehavior.contains(.canJoinAllApplications))
            XCTAssertTrue(microPanel.collectionBehavior.contains(.fullScreenAuxiliary))
        }

        let router = IndicatorVisualizationRouter(appState: appState, coordinator: appState.notchCoordinator)
        router.setup()
        defer { router.teardown() }
        router.handleActivationPolicyChange()
    }

    // MARK: - Helpers

    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedAppState(root: URL, modelRegistry: ModelRegistry? = nil) async -> AppState {
        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let recoveryStore = RecoveryStore(rootURL: root)
        let registry = modelRegistry ?? ModelRegistry(
            adapters: [],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: recoveryStore
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.memoManager.supportRootOverrideForTesting = root
        return appState
    }

    private func makeSnapshot(
        style: DictationIndicatorStyle,
        overlayState: NotchOverlayState
    ) -> IndicatorVisualizationSnapshot {
        IndicatorVisualizationSnapshot(
            activeDictationStyle: style,
            activeMeetingStyle: .screenEdge,
            overlayState: overlayState,
            isRecordingLocked: false,
            liveText: nil,
            micInfo: nil,
            isAudioInputSilent: false,
            isOverlayReadyForPresentation: true,
            modelTransfer: nil,
            learningPromptSurface: nil,
            isNotchHiddenSetting: false,
            isMeetingRecording: false,
            isHotMicActive: false
        )
    }
}

private final class ZOrderStubTranscriber: Transcriber, @unchecked Sendable {
    let id: String
    let displayName: String
    let description = "Stub Z-order transcriber"
    let requiresDownload = true
    let downloadSizeBytes: Int64 = 1
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = []
    let supportsAutoLanguageDetection = true
    private let lock = NSLock()
    private var downloaded: Bool
    private var loaded: Bool
    var isDownloaded: Bool { lock.withLock { downloaded } }
    var isLoaded: Bool { lock.withLock { loaded } }

    init(id: String, displayName: String, downloaded: Bool, loaded: Bool) {
        self.id = id
        self.displayName = displayName
        self.downloaded = downloaded
        self.loaded = loaded
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        lock.withLock { downloaded = true }
    }
    func load() async throws { lock.withLock { loaded = true } }
    func transcribe(audioURL: URL, language: String?) async throws -> String { "" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "" }
    func unload() { lock.withLock { loaded = false } }
    func purgeDownloadedModel() { lock.withLock { downloaded = false; loaded = false } }
}
