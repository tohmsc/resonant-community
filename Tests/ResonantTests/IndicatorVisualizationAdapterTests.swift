import Defaults
import Foundation
import XCTest
@testable import Resonant

@MainActor
final class IndicatorVisualizationAdapterTests: XCTestCase {

    func testDefaultRouterRegistersExplicitAdapterPerStyleAndCapabilities() async throws {
        let root = try makeTempDirectory("AdapterCatalog")
        defer { try? FileManager.default.removeItem(at: root) }
        let appState = await makeIsolatedAppState(root: root)
        defer { appState.shutdown() }

        let router = IndicatorVisualizationRouter(appState: appState, coordinator: appState.notchCoordinator)
        XCTAssertEqual(router.adapters.count, DictationIndicatorStyle.allCases.count)

        for style in DictationIndicatorStyle.allCases {
            let adapter = try XCTUnwrap(router.adapter(for: style), "Missing adapter for \(style.rawValue)")
            XCTAssertEqual(adapter.style, style)
        }

        XCTAssertTrue(router.adapter(for: .notch) is NotchVisualizationAdapter)
        XCTAssertTrue(router.adapter(for: .bottomPill) is BottomPillVisualizationAdapter)
        XCTAssertTrue(router.adapter(for: .glassOrb) is GlassOrbVisualizationAdapter)
        XCTAssertTrue(router.adapter(for: .caretDot) is CaretDotVisualizationAdapter)
        XCTAssertTrue(router.adapter(for: .bezelSlit) is BezelSlitVisualizationAdapter)
        XCTAssertTrue(router.adapter(for: .leftMarginSliver) is LeftMarginSliverVisualizationAdapter)
        XCTAssertTrue(router.adapter(for: .cornerChamfer) is CornerChamferVisualizationAdapter)
        XCTAssertTrue(router.adapter(for: .windowCornerPip) is WindowCornerPipVisualizationAdapter)
        XCTAssertTrue(router.adapter(for: .menuBarGlyph) is MenuBarGlyphVisualizationAdapter)

        XCTAssertEqual(router.adapter(for: .notch)?.capabilities, .topNotchOwner)
        XCTAssertEqual(router.adapter(for: .bottomPill)?.capabilities, .richExternalOwner)
        XCTAssertEqual(router.adapter(for: .menuBarGlyph)?.capabilities, .menuBarOwner)
        for style in DictationIndicatorStyle.allCases where style.usesFloatingMicroPanel {
            XCTAssertEqual(router.adapter(for: style)?.capabilities, .floatingMicroOwner)
        }
    }

    func testRouterPushesSnapshotsToActiveAdapterAndSyncsCoordinatorCapabilities() async throws {
        try await withSavedIndicatorSettings { settings in
            let root = try makeTempDirectory("AdapterRouterSync")
            defer { try? FileManager.default.removeItem(at: root) }
            let loaded = StubAdapterTranscriber(id: "loaded-model", displayName: "Loaded Model", downloaded: true, loaded: true)
            let registry = ModelRegistry(
                adapters: [loaded],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            let appState = await makeIsolatedAppState(root: root, modelRegistry: registry)
            defer { appState.shutdown() }

            var spies: [DictationIndicatorStyle: SpyVisualizationAdapter] = [:]
            for style in DictationIndicatorStyle.allCases {
                let capabilities: IndicatorVisualizationCapabilities = switch style {
                case .notch: .topNotchOwner
                case .bottomPill: .richExternalOwner
                case .menuBarGlyph: .menuBarOwner
                default: .floatingMicroOwner
                }
                spies[style] = SpyVisualizationAdapter(style: style, capabilities: capabilities)
            }

            let router = IndicatorVisualizationRouter(
                appState: appState,
                coordinator: appState.notchCoordinator,
                adapters: DictationIndicatorStyle.allCases.compactMap { spies[$0] }
            )
            router.setup()
            defer { router.teardown() }

            XCTAssertTrue(spies.values.allSatisfy(\.didSetup))

            for targetStyle in [DictationIndicatorStyle.notch, .bottomPill, .glassOrb, .caretDot, .menuBarGlyph] {
                settings.dictationIndicatorStyle = targetStyle
                router.syncNow()

                for style in DictationIndicatorStyle.allCases {
                    let spy = try XCTUnwrap(spies[style])
                    XCTAssertEqual(spy.lastSnapshot?.activeDictationStyle, targetStyle)
                    XCTAssertEqual(spy.lastIsActiveForSelection, style == targetStyle, "\(style.rawValue) active flag mismatch")
                }

                let expectedCaps = try XCTUnwrap(spies[targetStyle]).capabilities
                XCTAssertEqual(appState.notchCoordinator.dictationAtBottom, expectedCaps.hidesTopNotchDictation)
                XCTAssertEqual(
                    appState.notchCoordinator.dictationUsesMicroIndicator,
                    expectedCaps.hidesTopNotchDictation && !expectedCaps.ownsModelReadyBanner
                )
                XCTAssertEqual(appState.notchCoordinator.dictationMicroIndicatorShowsIssues, expectedCaps.hidesTopNotchIssues)
            }

            // Registering a custom replacement adapter routes future snapshots without affecting siblings.
            let replacement = SpyVisualizationAdapter(style: .glassOrb, capabilities: .floatingMicroOwner)
            let previousOrb = try XCTUnwrap(spies[.glassOrb])
            router.register(replacement)
            XCTAssertTrue(previousOrb.didTeardown)
            XCTAssertTrue(replacement.didSetup)

            settings.dictationIndicatorStyle = .glassOrb
            router.syncNow()
            XCTAssertEqual(replacement.lastIsActiveForSelection, true)
            XCTAssertEqual(try XCTUnwrap(spies[.notch]).lastIsActiveForSelection, false)
        }
    }

    func testModelTransferResolverAndBottomPillDelegationMatch() {
        let cases: [(
            Bool,
            String?,
            ModelPreparationState,
            Bool,
            Double,
            ModelDownloadProgress.Phase,
            ModelPreparationSource?,
            MeetingBackendKind?,
            Double
        )] = [
            (true, "Parakeet TDT (Beta)", .downloading(progress: 0.45), true, 0.45, .downloading, .settings, nil, 0),
            (true, "Parakeet Ultra", .loading, true, 1, .finalizing, .settings, nil, 0),
            (true, "Parakeet Ultra", .loading, true, 1, .finalizing, .appLaunch, nil, 0),
            (true, "Parakeet Ultra", .ready, false, 1, .downloading, nil, .qwen3, 0.65),
            (false, "Parakeet Ultra", .downloading(progress: 0.5), true, 0.5, .downloading, .onboardingDownload, nil, 0),
        ]

        for entry in cases {
            let resolved = IndicatorModelTransferResolver.resolve(
                onboardingCompleted: entry.0,
                activeModelDisplayName: entry.1,
                preparationState: entry.2,
                isDownloading: entry.3,
                downloadProgress: entry.4,
                downloadPhase: entry.5,
                activePreparationSource: entry.6,
                meetingDownloadKind: entry.7,
                meetingDownloadProgress: entry.8
            )
            let pillDelegated = BottomDictationPillController.resolveModelDownloadState(
                onboardingCompleted: entry.0,
                activeModelDisplayName: entry.1,
                preparationState: entry.2,
                isDownloading: entry.3,
                downloadProgress: entry.4,
                downloadPhase: entry.5,
                activePreparationSource: entry.6,
                meetingDownloadKind: entry.7,
                meetingDownloadProgress: entry.8
            )
            XCTAssertEqual(resolved, pillDelegated)
        }
    }

    func testMicroIndicatorCalloutResolvesModelTransferLiveAndIssueStates() {
        let transfer = IndicatorModelTransferState(
            modelName: "Parakeet Ultra",
            statusText: "Downloading Parakeet Ultra…",
            detailText: "Connecting…",
            progress: 0.3,
            isLoading: false
        )

        for style in DictationIndicatorStyle.allCases where style.usesFloatingMicroPanel {
            XCTAssertEqual(
                MicroIndicatorCalloutContent.resolve(
                    state: .idle,
                    style: style,
                    liveText: nil,
                    modelTransfer: transfer
                ),
                .modelTransfer(transfer),
                "\(style.rawValue) should surface idle model transfers in its callout"
            )
        }

        for nonFloatingStyle in [DictationIndicatorStyle.notch, .bottomPill, .menuBarGlyph] {
            XCTAssertNil(
                MicroIndicatorCalloutContent.resolve(
                    state: .idle,
                    style: nonFloatingStyle,
                    liveText: nil,
                    modelTransfer: transfer
                )
            )
        }

        let recording = NotchOverlayState.recording(mode: .dictation, level: 0.4, elapsed: 1.0)
        XCTAssertEqual(
            MicroIndicatorCalloutContent.resolve(state: recording, style: .glassOrb, liveText: "hello world", modelTransfer: transfer),
            .live("hello world")
        )
        let error = NotchOverlayState.error(message: "Permission required", subtype: .microphone)
        XCTAssertEqual(
            MicroIndicatorCalloutContent.resolve(state: error, style: .caretDot, liveText: nil, modelTransfer: transfer),
            .issue(message: "Permission required", subtype: .microphone)
        )
    }

    func testNotchCoordinatorOpensForActiveModelTransferOnlyWhenNotchOwnsDictation() {
        let coordinator = NotchCoordinator()
        let transfer = IndicatorModelTransferState(
            modelName: "Parakeet Ultra",
            statusText: "Loading Parakeet Ultra…",
            detailText: nil,
            progress: nil,
            isLoading: true
        )

        coordinator.applyVisualizationCapabilities(
            style: .notch,
            capabilities: .topNotchOwner,
            modelTransfer: transfer
        )
        XCTAssertEqual(coordinator.activeModelTransfer, transfer)
        XCTAssertEqual(coordinator.presentationStyle(for: .notch), .minimal)
        XCTAssertEqual(coordinator.presentationStyle(for: .panel), .panel)
        let openSize = coordinator.preferredSize(for: .notch)
        XCTAssertGreaterThanOrEqual(openSize.width, 420)
        XCTAssertGreaterThan(openSize.height, 80)

        coordinator.applyVisualizationCapabilities(
            style: .bottomPill,
            capabilities: .richExternalOwner,
            modelTransfer: transfer
        )
        XCTAssertNil(coordinator.activeModelTransfer)
        XCTAssertEqual(coordinator.presentationStyle(for: .panel), .compact)

        coordinator.applyVisualizationCapabilities(
            style: .glassOrb,
            capabilities: .floatingMicroOwner,
            modelTransfer: transfer
        )
        XCTAssertNil(coordinator.activeModelTransfer)
        XCTAssertEqual(coordinator.presentationStyle(for: .panel), .compact)
    }

    func testRouterRoutesModelReadyAndActiveIndicatorAnchorThroughAdapters() async throws {
        try await withSavedIndicatorSettings { settings in
            let root = try makeTempDirectory("AdapterReadyAnchor")
            defer { try? FileManager.default.removeItem(at: root) }
            let loaded = StubAdapterTranscriber(id: "loaded-model", displayName: "Loaded Model", downloaded: true, loaded: true)
            let registry = ModelRegistry(
                adapters: [loaded],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            let appState = await makeIsolatedAppState(root: root, modelRegistry: registry)
            defer { appState.shutdown() }

            let notchSpy = SpyVisualizationAdapter(
                style: .notch,
                capabilities: .topNotchOwner,
                anchor: (CGRect(x: 600, y: 900, width: 180, height: 32), .below),
                handlesModelReady: true
            )
            let pillSpy = SpyVisualizationAdapter(
                style: .bottomPill,
                capabilities: .richExternalOwner,
                anchor: (CGRect(x: 640, y: 40, width: 240, height: 40), .above),
                handlesModelReady: true
            )
            let orbSpy = SpyVisualizationAdapter(
                style: .glassOrb,
                capabilities: .floatingMicroOwner,
                anchor: (CGRect(x: 120, y: 120, width: 32, height: 32), .above),
                handlesModelReady: false
            )
            let statusRect = CGRect(x: 1380, y: 950, width: 38, height: 22)
            appState.menuBarGlyphHost = StatusItemGlyphHost(
                attachGlyph: { _, _ in },
                detachGlyph: { _, _ in },
                anchorRectProvider: { statusRect }
            )
            let menuBarAdapter = MenuBarGlyphVisualizationAdapter(
                coordinator: appState.notchCoordinator,
                appState: appState
            )

            let router = IndicatorVisualizationRouter(
                appState: appState,
                coordinator: appState.notchCoordinator,
                adapters: [notchSpy, pillSpy, orbSpy, menuBarAdapter]
            )
            router.setup()
            defer { router.teardown() }

            // Menu bar glyph anchors at the status item with .below edge, not the notch.
            settings.dictationIndicatorStyle = .menuBarGlyph
            let menuAnchor = router.activeIndicatorAnchor()
            XCTAssertEqual(menuAnchor?.rect, statusRect)
            XCTAssertEqual(menuAnchor?.edge, .below)

            // Bottom pill handles ready banner itself without hitting Notch.
            settings.dictationIndicatorStyle = .bottomPill
            XCTAssertEqual(router.activeIndicatorAnchor()?.rect, pillSpy.anchor?.rect)
            XCTAssertTrue(
                router.presentModelReady(
                    title: "Model ready",
                    detail: nil,
                    source: .settings,
                    isQuietSettingsCompletion: false
                )
            )
            XCTAssertEqual(pillSpy.readyTitles, ["Model ready"])
            XCTAssertEqual(notchSpy.readyTitles, [])

            // Floating style declines ready banner: quiet settings completion suppresses fallback,
            // non-quiet completion falls back cleanly to Notch.
            settings.dictationIndicatorStyle = .glassOrb
            XCTAssertEqual(router.activeIndicatorAnchor()?.rect, orbSpy.anchor?.rect)
            XCTAssertFalse(
                router.presentModelReady(
                    title: "Quiet ready",
                    detail: nil,
                    source: .settings,
                    isQuietSettingsCompletion: true
                )
            )
            XCTAssertEqual(notchSpy.readyTitles, [])

            XCTAssertTrue(
                router.presentModelReady(
                    title: "Download ready",
                    detail: "Done",
                    source: .settings,
                    isQuietSettingsCompletion: false
                )
            )
            XCTAssertEqual(notchSpy.readyTitles, ["Download ready"])
        }
    }

    func testSwitchingFromClassicToGlassDismissesStandaloneAndDeferredNoiseNotices() async throws {
        try await withSavedIndicatorSettings { settings in
            let savedLayout = settings.bottomPillLayout
            let popover = MicSwitcherPopoverController.shared
            let savedHover = popover.onCardHoverChanged
            let savedNoise = popover.noiseAnchorProvider
            let savedFallback = popover.fallbackAnchorProvider
            defer {
                settings.bottomPillLayout = savedLayout
                popover.setIndicatorDragging(false)
                popover.syncNoiseNotice(.clear, info: nil, anchor: nil)
                popover.dismiss()
                popover.onCardHoverChanged = savedHover
                popover.noiseAnchorProvider = savedNoise
                popover.fallbackAnchorProvider = savedFallback
            }

            let root = try makeTempDirectory("AdapterNoiseSurface")
            defer { try? FileManager.default.removeItem(at: root) }
            let loaded = StubAdapterTranscriber(id: "loaded-model", displayName: "Loaded Model", downloaded: true, loaded: true)
            let registry = ModelRegistry(
                adapters: [loaded],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            let appState = await makeIsolatedAppState(root: root, modelRegistry: registry)
            defer { appState.shutdown() }

            let notchAnchor = (CGRect(x: 600, y: 900, width: 180, height: 32), FloatingTooltipEdge.below)
            let pillAnchor = (CGRect(x: 640, y: 40, width: 240, height: 40), FloatingTooltipEdge.above)
            let notchSpy = SpyVisualizationAdapter(
                style: .notch,
                capabilities: .topNotchOwner,
                anchor: notchAnchor,
                handlesModelReady: true
            )
            let pillSpy = SpyVisualizationAdapter(
                style: .bottomPill,
                capabilities: .richExternalOwner,
                anchor: pillAnchor,
                handlesModelReady: true
            )
            let router = IndicatorVisualizationRouter(
                appState: appState,
                coordinator: appState.notchCoordinator,
                adapters: [notchSpy, pillSpy]
            )
            router.setup()
            defer { router.teardown() }

            var hoverEvents: [Bool] = []
            popover.onCardHoverChanged = { hoverEvents.append($0) }
            let info = RecordingMicrophoneInfo(name: "Built-in Mic", reason: nil, isFallback: false)

            settings.dictationIndicatorStyle = .bottomPill
            settings.bottomPillLayout = .classic
            popover.syncNoiseNotice(.announcing, info: info, anchor: pillAnchor)
            router.syncNow()
            XCTAssertTrue(popover.isPresented)
            XCTAssertEqual(popover.anchorScreenRect, pillAnchor.0)

            settings.bottomPillLayout = .glass
            router.syncNow()
            XCTAssertFalse(popover.isPresented)
            XCTAssertFalse(popover.hasNoiseNotice)

            popover.syncNoiseNotice(.clear, info: nil, anchor: nil)
            settings.bottomPillLayout = .classic
            hoverEvents.removeAll()
            popover.beginHover(info, anchorScreenRect: pillAnchor.0, edge: pillAnchor.1, owner: UUID())
            popover.syncNoiseNotice(.announcing, info: info, anchor: pillAnchor)
            XCTAssertEqual(hoverEvents, [true])
            XCTAssertTrue(popover.hasNoiseNotice)

            settings.bottomPillLayout = .glass
            router.syncNow()
            XCTAssertFalse(popover.hasNoiseNotice)
            XCTAssertEqual(hoverEvents, [true, false])
            popover.dismiss()
            XCTAssertFalse(popover.isPresented)

            popover.syncNoiseNotice(.clear, info: nil, anchor: nil)
            settings.bottomPillLayout = .classic
            popover.syncNoiseNotice(.announcing, info: info, anchor: pillAnchor)
            popover.toggleExpanded()
            XCTAssertTrue(popover.isPresented)
            XCTAssertTrue(popover.isExpanded)
            XCTAssertTrue(popover.hasNoiseNotice)

            settings.bottomPillLayout = .glass
            router.syncNow()
            XCTAssertFalse(popover.isPresented)
            XCTAssertFalse(popover.isExpanded)
            XCTAssertFalse(popover.hasNoiseNotice)
        }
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

    private func withSavedIndicatorSettings(_ body: (SettingsManager) async throws -> Void) async throws {
        let settings = SettingsManager.shared
        let indicatorStyle = settings.dictationIndicatorStyle
        let indicatorAtBottom = settings.dictationIndicatorAtBottom
        let notchHidden = settings.notchHidden
        defer {
            settings.dictationIndicatorStyle = indicatorStyle
            settings.dictationIndicatorAtBottom = indicatorAtBottom
            settings.notchHidden = notchHidden
        }
        try await body(settings)
    }
}

@MainActor
private final class SpyVisualizationAdapter: IndicatorVisualizationAdapter {
    let style: DictationIndicatorStyle
    let capabilities: IndicatorVisualizationCapabilities
    var isVisible = false
    var didSetup = false
    var didTeardown = false
    var lastSnapshot: IndicatorVisualizationSnapshot?
    var lastIsActiveForSelection: Bool?
    var anchor: (rect: CGRect, edge: FloatingTooltipEdge)?
    var handlesModelReady: Bool
    var readyTitles: [String] = []

    init(
        style: DictationIndicatorStyle,
        capabilities: IndicatorVisualizationCapabilities,
        anchor: (rect: CGRect, edge: FloatingTooltipEdge)? = nil,
        handlesModelReady: Bool = false
    ) {
        self.style = style
        self.capabilities = capabilities
        self.anchor = anchor
        self.handlesModelReady = handlesModelReady
    }

    func setup() {
        didSetup = true
    }

    func teardown() {
        didTeardown = true
        isVisible = false
    }

    func render(snapshot: IndicatorVisualizationSnapshot, isActiveForSelection: Bool) {
        lastSnapshot = snapshot
        lastIsActiveForSelection = isActiveForSelection
        isVisible = isActiveForSelection
    }

    func indicatorAnchor() -> (rect: CGRect, edge: FloatingTooltipEdge)? {
        anchor
    }

    func repositionForDisplayChange() {}

    func presentModelReady(
        title: String,
        detail: String?,
        source: ModelPreparationSource,
        duration: Duration,
        isQuietSettingsCompletion: Bool
    ) -> Bool {
        guard handlesModelReady else { return false }
        readyTitles.append(title)
        return true
    }
}

private final class StubAdapterTranscriber: Transcriber, @unchecked Sendable {
    let id: String
    let displayName: String
    let description = "Stub adapter transcriber"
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

    func load() async throws {
        lock.withLock { loaded = true }
    }

    func transcribe(audioURL: URL, language: String?) async throws -> String { "" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "" }
    func unload() { lock.withLock { loaded = false } }
    func purgeDownloadedModel() { lock.withLock { downloaded = false; loaded = false } }
}
