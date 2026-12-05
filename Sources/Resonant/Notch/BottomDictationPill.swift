import AppKit
import CoreText
import Observation
import SwiftUI

final class NonActivatingPillPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class PillTrackingContainerView: NSView {
    var onPointerInsideChange: ((Bool) -> Void)?
    /// The pointer moved inside the tracked rect, or left it.
    var onPointerMoved: (() -> Void)?
    /// Where the pointer is on screen. Tests put it where they need it.
    var pointerLocation: () -> CGPoint = { NSEvent.mouseLocation }

    private var trackingArea: NSTrackingArea?
    private var trackingRect: CGRect = .zero
    private(set) var isPointerInside = false

    func setTrackingRect(_ rect: CGRect) {
        let shouldTrack = !rect.isEmpty && window?.isVisible == true
        let hasArea = trackingArea != nil
        guard rectsDiffer(trackingRect, rect) || hasArea != shouldTrack else { return }
        trackingRect = rect
        rebuildTrackingArea()
    }

    func refreshTrackingArea(forceReport: Bool = false) {
        rebuildTrackingArea(forceReport: forceReport)
    }

    func clearPointerInsideState() { isPointerInside = false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        rebuildTrackingArea()
    }

    override func mouseEntered(with event: NSEvent) {
        reportPointerInside(true)
        onPointerMoved?()
    }

    override func mouseExited(with event: NSEvent) {
        // An exit for a rect that has since grown under the pointer (a menu
        // came out) is stale: it must not turn the panel click-through while
        // the pointer is clearly still on the pill or its menu.
        reportPointerInside(isPointerInTrackingRect(inset: 1), force: true)
        onPointerMoved?()
    }

    override func mouseMoved(with event: NSEvent) {
        onPointerMoved?()
    }

    private func isPointerInTrackingRect(inset: CGFloat = 0) -> Bool {
        guard !trackingRect.isEmpty, let window else { return false }
        let mouseInWindow = window.convertPoint(fromScreen: pointerLocation())
        return trackingRect.insetBy(dx: inset, dy: inset).contains(convert(mouseInWindow, from: nil))
    }

    private func rebuildTrackingArea(forceReport: Bool = false) {
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
        guard !trackingRect.isEmpty, let window, window.isVisible else {
            reportPointerInside(false, force: forceReport)
            return
        }

        let inside = isPointerInTrackingRect()
        // Moves inside the rect too: they place the pointer on the pill's
        // parts and its menu, also while another app is frontmost.
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .mouseMoved, .activeAlways]
        if inside {
            options.insert(.assumeInside)
        }
        let area = NSTrackingArea(
            rect: trackingRect,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
        reportPointerInside(inside, force: forceReport)
    }

    private func reportPointerInside(_ inside: Bool, force: Bool = false) {
        guard force || isPointerInside != inside else { return }
        isPointerInside = inside
        onPointerInsideChange?(inside)
    }

    private func rectsDiffer(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) > 0.5
            || abs(lhs.minY - rhs.minY) > 0.5
            || abs(lhs.width - rhs.width) > 0.5
            || abs(lhs.height - rhs.height) > 0.5
    }
}

typealias BottomPillModelDownloadState = IndicatorModelTransferState

@MainActor
@Observable
final class BottomPillPresentationModel {
    var isPresented = false
    var renderedState: NotchOverlayState = .idle
    var renderedLearningPrompt: WordLearningPrompt?
    var renderedLearningCountdown: WordLearningCountdown?
    var renderedLearningHovered = false
    var modelDownloadState: BottomPillModelDownloadState? = nil
    /// Glass layout: which hover menu is out. Lives here so the controller,
    /// which tracks the pointer for the whole panel, can keep it open.
    let glassHover = GlassPillHoverModel()
}

/// Dictation at the bottom centre of the screen, for people who'd rather look
/// down than up (or have no notch). Same states as the notch strip: how the
/// hotkey is held, which mic, live words, transcribing, and errors with their
/// fix. Settings › "Show dictation at the bottom of the screen".
@MainActor
final class BottomDictationPillController {
    private let coordinator: NotchCoordinator
    private unowned let appState: AppState
    private let presentation = BottomPillPresentationModel()
    private let targetScreenCache: NotchScreenCache<Int?, NSScreen?>

    private var panel: NonActivatingPillPanel?
    private var containerView: PillTrackingContainerView?
    private var pillFrameInHost: CGRect = .zero
    private var orderOutTask: Task<Void, Never>?
    private var globalEntryMonitor: Any?
    private var localEntryMonitor: Any?
    private var isActive = false
    private var isObservingScreenCache = false
    private var lastPinnedDisplayId: Int?
    private var lastScreenDisplayID: CGDirectDisplayID?
    private var preferPointerTarget = false
    private let spaceObserver = IndicatorSpaceTransitionObserver()
    private var isExternallyDriven = false
    private var externallyActiveForSelection = true
    private var externallyProvidedModelTransfer: IndicatorModelTransferState?
    /// Where the pointer is on screen. Tests put it where they need it.
    var pointerLocationProvider: () -> CGPoint = { NSEvent.mouseLocation }

    nonisolated static var panelWindowLevel: NSWindow.Level {
        IndicatorOverlayWindowSupport.panelWindowLevel
    }
    nonisolated static let shadowBottomPadding: CGFloat = 12
    nonisolated static let shadowBleed: CGFloat = 12
    nonisolated static let shadowRadius: CGFloat = 4
    nonisolated static let shadowOffsetY: CGFloat = 2
    nonisolated static let insertionOffsetY: CGFloat = 2
    nonisolated static let panelSize = CGSize(width: 600, height: 210)

    init(coordinator: NotchCoordinator, appState: AppState) {
        self.coordinator = coordinator
        self.appState = appState
        self.targetScreenCache = NotchScreenCache(
            invalidatingOn: NotchWindowManager.targetScreenInvalidationTriggers
        ) { pinnedDisplayId in
            Self.resolveTargetScreen(pinnedDisplayId: pinnedDisplayId, preferPointer: false)
        }
    }

    nonisolated static func screenIndex(
        forQuartzWindowBounds cgRect: CGRect,
        primaryScreenMaxY: CGFloat,
        screenFrames: [CGRect]
    ) -> Int? {
        IndicatorOverlayWindowSupport.screenIndex(
            forQuartzWindowBounds: cgRect,
            primaryScreenMaxY: primaryScreenMaxY,
            screenFrames: screenFrames
        )
    }

    static func resolveTargetScreen(pinnedDisplayId: Int?, preferPointer: Bool = false) -> NSScreen? {
        IndicatorOverlayWindowSupport.resolveTargetScreen(
            pinnedDisplayId: pinnedDisplayId,
            preferPointer: preferPointer
        )
    }

    static func resolveModelDownloadState(
        onboardingCompleted: Bool,
        activeModelDisplayName: String?,
        preparationState: ModelPreparationState,
        isDownloading: Bool,
        downloadProgress: Double,
        downloadPhase: ModelDownloadProgress.Phase,
        activePreparationSource: ModelPreparationSource?,
        meetingDownloadKind: MeetingBackendKind?,
        meetingDownloadProgress: Double
    ) -> BottomPillModelDownloadState? {
        IndicatorModelTransferResolver.resolve(
            onboardingCompleted: onboardingCompleted,
            activeModelDisplayName: activeModelDisplayName,
            preparationState: preparationState,
            isDownloading: isDownloading,
            downloadProgress: downloadProgress,
            downloadPhase: downloadPhase,
            activePreparationSource: activePreparationSource,
            meetingDownloadKind: meetingDownloadKind,
            meetingDownloadProgress: meetingDownloadProgress
        )
    }

    private func currentModelDownloadState() -> BottomPillModelDownloadState? {
        IndicatorModelTransferResolver.resolve(appState: appState)
    }

    static func panelOrigin(
        for visibleFrame: CGRect,
        panelSize: CGSize = BottomDictationPillController.panelSize,
        bottomMargin: CGFloat = 0
    ) -> CGPoint {
        CGPoint(
            x: round(visibleFrame.midX - panelSize.width / 2),
            y: round(visibleFrame.minY + bottomMargin)
        )
    }

    static func pillRectInAppKitView(
        pillFrameInTopLeftHost: CGRect,
        containerHeight: CGFloat
    ) -> CGRect {
        guard !pillFrameInTopLeftHost.isEmpty else { return .zero }
        return CGRect(
            x: pillFrameInTopLeftHost.minX,
            y: containerHeight - pillFrameInTopLeftHost.maxY,
            width: pillFrameInTopLeftHost.width,
            height: pillFrameInTopLeftHost.height
        )
    }

    /// A point on screen in the pill's canvas (the hosting view, origin top
    /// left): the space the pill reports its frame and its parts in.
    nonisolated static func canvasPoint(
        mouseInScreen: CGPoint,
        panelFrame: CGRect,
        containerHeight: CGFloat
    ) -> CGPoint {
        CGPoint(x: mouseInScreen.x - panelFrame.minX, y: containerHeight - (mouseInScreen.y - panelFrame.minY))
    }

    struct PointerMoveOutcome: Equatable, Sendable {
        let ignoresMouseEvents: Bool
        let shouldRefreshTrackingArea: Bool
        let shouldClearPointerInside: Bool
        let shouldHideTooltips: Bool
    }

    nonisolated static func evaluatePointerMove(
        currentlyIgnoringMouseEvents: Bool,
        pointerInsidePill: Bool,
        forcesInteractiveForError: Bool
    ) -> PointerMoveOutcome {
        if currentlyIgnoringMouseEvents {
            if pointerInsidePill {
                return PointerMoveOutcome(
                    ignoresMouseEvents: false,
                    shouldRefreshTrackingArea: true,
                    shouldClearPointerInside: false,
                    shouldHideTooltips: false
                )
            }
            return PointerMoveOutcome(
                ignoresMouseEvents: true,
                shouldRefreshTrackingArea: false,
                shouldClearPointerInside: false,
                shouldHideTooltips: false
            )
        } else {
            if !pointerInsidePill && !forcesInteractiveForError {
                return PointerMoveOutcome(
                    ignoresMouseEvents: true,
                    shouldRefreshTrackingArea: false,
                    shouldClearPointerInside: true,
                    shouldHideTooltips: true
                )
            }
            return PointerMoveOutcome(
                ignoresMouseEvents: false,
                shouldRefreshTrackingArea: false,
                shouldClearPointerInside: !pointerInsidePill,
                shouldHideTooltips: false
            )
        }
    }

    func setup(externallyDriven: Bool = false) {
        guard panel == nil else { return }
        isExternallyDriven = externallyDriven
        isActive = true

        let panel = NonActivatingPillPanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = Self.panelWindowLevel
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.tabbingMode = .disallowed
        panel.collectionBehavior = IndicatorOverlayWindowSupport.floatingCollectionBehavior
        panel.sharingType = .none // like the notch: never in screen shares

        let container = PillTrackingContainerView(frame: NSRect(origin: .zero, size: Self.panelSize))
        container.autoresizingMask = [.width, .height]
        container.pointerLocation = { [weak self] in self?.pointerLocationProvider() ?? NSEvent.mouseLocation }
        container.onPointerInsideChange = { [weak self] inside in
            self?.syncIgnoresMouseEvents(pointerInside: inside)
        }
        container.onPointerMoved = { [weak self] in
            self?.handlePointerMoved()
        }

        let rootView = BottomDictationPill(
            coordinator: coordinator,
            presentation: presentation,
            onPillFrameChange: { [weak self] frame in
                self?.handlePillFrameChange(frame)
            }
        )
        .environment(appState)

        let host = FirstMouseHostingView(rootView: rootView)
        host.sizingOptions = []
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        panel.contentView = container

        self.containerView = container
        self.panel = panel

        update()
        if !externallyDriven {
            observe()
        }
    }

    func teardown() {
        isActive = false
        isExternallyDriven = false
        externallyActiveForSelection = true
        externallyProvidedModelTransfer = nil
        orderOutTask?.cancel()
        orderOutTask = nil
        spaceObserver.stop()
        if isObservingScreenCache {
            targetScreenCache.stopObserving()
            isObservingScreenCache = false
        }
        lastPinnedDisplayId = nil
        lastScreenDisplayID = nil
        preferPointerTarget = false
        FloatingTooltipPresenter.shared.hideAll()
        presentation.isPresented = false
        presentation.renderedLearningPrompt = nil
        presentation.renderedLearningCountdown = nil
        presentation.renderedLearningHovered = false
        presentation.modelDownloadState = nil
        presentation.glassHover.close(immediately: true)
        containerView?.setTrackingRect(.zero)
        setIgnoresMouseEvents(true)
        setEntryMonitorsInstalled(false)
        panel?.close()
        panel = nil
        containerView = nil
        pillFrameInHost = .zero
    }

    func render(snapshot: IndicatorVisualizationSnapshot, isActiveForSelection: Bool) {
        externallyActiveForSelection = isActiveForSelection
        externallyProvidedModelTransfer = snapshot.modelTransfer
        update()
    }

    func repositionForDisplayChange() {
        preferPointerTarget = false
        targetScreenCache.invalidate()
        syncVisiblePanelScreenAndZOrder()
    }

    @MainActor
    static func shouldPresent(
        style: DictationIndicatorStyle,
        state: NotchOverlayState,
        showsLearningPrompt: Bool,
        isOverlayReadyForPresentation: Bool,
        hasModelDownloadState: Bool = false
    ) -> Bool {
        guard isOverlayReadyForPresentation, style == .bottomPill else { return false }
        return NotchCoordinator.isDictationFlowState(state) || showsLearningPrompt || hasModelDownloadState
    }

    var isPanelVisibleForTesting: Bool {
        panel?.isVisible ?? false
    }

    var panelForTesting: NSPanel? { panel }
    var glassHoverForTesting: GlassPillHoverModel { presentation.glassHover }
    var pillFrameInHostForTesting: CGRect { pillFrameInHost }

    private func observe() {
        guard isActive else { return }
        withObservationTracking {
            let isReady = appState.isOverlayReadyForPresentation
            let style = appState.settingsManager.dictationIndicatorStyle
            if isReady && style == .bottomPill {
                _ = coordinator.state
                _ = coordinator.commandAgentActivity
                _ = coordinator.activeLearningPrompt
                _ = coordinator.learningPromptSurface
                _ = coordinator.learningPromptCountdown
                _ = coordinator.isLearningPromptHovered
                _ = appState.settingsManager.onboardingCompleted
                _ = appState.modelRegistry.preparationState
                _ = appState.modelRegistry.isDownloading
                _ = appState.modelRegistry.downloadProgress
                _ = appState.modelRegistry.downloadPhase
                _ = appState.modelRegistry.active?.id
                _ = appState.modelRegistry.active?.displayName
                _ = appState.modelRegistry.activePreparationSource
                _ = appState.meetingBackendDownloader.activeKind
                _ = appState.meetingBackendDownloader.progress
                if panel?.isVisible == true || presentation.isPresented {
                    _ = appState.settingsManager.pinnedDisplayId
                }
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.update()
                self.observe()
            }
        }
    }

    private func update() {
        let style = appState.settingsManager.dictationIndicatorStyle
        if !isExternallyDriven {
            let usesExternalSurface = style.usesExternalDictationSurface
            if coordinator.dictationAtBottom != usesExternalSurface {
                coordinator.dictationAtBottom = usesExternalSurface
            }
            let usesMicro = style != .notch && style != .bottomPill
            if coordinator.dictationUsesMicroIndicator != usesMicro {
                coordinator.dictationUsesMicroIndicator = usesMicro
            }
            let microShowsIssues = style.usesFloatingMicroPanel
            if coordinator.dictationMicroIndicatorShowsIssues != microShowsIssues {
                coordinator.dictationMicroIndicatorShowsIssues = microShowsIssues
            }
        }
        guard let panel else { return }

        let isOverlayReady = appState.isOverlayReadyForPresentation
        let isStyleAllowed = !isExternallyDriven || externallyActiveForSelection
        let downloadState: BottomPillModelDownloadState? = if isOverlayReady && isStyleAllowed {
            isExternallyDriven
                ? externallyProvidedModelTransfer
                : (style == .bottomPill ? currentModelDownloadState() : nil)
        } else {
            nil
        }
        if presentation.modelDownloadState != downloadState {
            presentation.modelDownloadState = downloadState
        }

        let effectiveStyle: DictationIndicatorStyle = isExternallyDriven
            ? (externallyActiveForSelection ? .bottomPill : style)
            : style
        let showsLearning = (effectiveStyle == .bottomPill)
            && isStyleAllowed
            && coordinator.showsLearningPromptInBottomPill
        let shouldShow = isStyleAllowed && Self.shouldPresent(
            style: effectiveStyle,
            state: coordinator.state,
            showsLearningPrompt: showsLearning,
            isOverlayReadyForPresentation: isOverlayReady,
            hasModelDownloadState: downloadState != nil
        )
        if shouldShow {
            orderOutTask?.cancel()
            orderOutTask = nil

            let wasVisible = panel.isVisible && presentation.isPresented
            if !isObservingScreenCache {
                targetScreenCache.startObserving()
                isObservingScreenCache = true
            }
            if !isExternallyDriven {
                installEnvironmentObserversIfNeeded()
            }

            let nextState = BottomDictationPill.renderedState(for: coordinator.state)
            if presentation.renderedState != nextState {
                presentation.renderedState = nextState
            }
            if showsLearning {
                presentation.renderedLearningPrompt = coordinator.activeLearningPrompt
                presentation.renderedLearningCountdown = coordinator.learningPromptCountdown
                presentation.renderedLearningHovered = coordinator.isLearningPromptHovered
            } else {
                presentation.renderedLearningPrompt = nil
                presentation.renderedLearningCountdown = nil
                presentation.renderedLearningHovered = false
            }

            let pinnedDisplayId = appState.settingsManager.pinnedDisplayId
            let resolvedScreen = currentTargetScreen(pinnedDisplayId: pinnedDisplayId)
            if !wasVisible
                || lastPinnedDisplayId != pinnedDisplayId
                || targetScreenCache.currentValue == nil
                || resolvedScreen?.displayID != lastScreenDisplayID {
                lastPinnedDisplayId = pinnedDisplayId
                repositionPanel(panel, pinnedDisplayId: pinnedDisplayId)
            }

            panel.collectionBehavior = IndicatorOverlayWindowSupport.floatingCollectionBehavior
            panel.level = Self.panelWindowLevel
            if !panel.isVisible {
                panel.orderFrontRegardless()
            }

            updateTrackingRect()
            syncIgnoresMouseEvents(pointerInside: containerView?.isPointerInside ?? false)

            if !presentation.isPresented {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isActive else { return }
                    let currentAllowed = !self.isExternallyDriven || self.externallyActiveForSelection
                    let currentStyle = self.isExternallyDriven
                        ? (self.externallyActiveForSelection ? .bottomPill : self.appState.settingsManager.dictationIndicatorStyle)
                        : self.appState.settingsManager.dictationIndicatorStyle
                    guard currentAllowed,
                          Self.shouldPresent(
                              style: currentStyle,
                              state: self.coordinator.state,
                              showsLearningPrompt: self.coordinator.showsLearningPromptInBottomPill,
                              isOverlayReadyForPresentation: self.appState.isOverlayReadyForPresentation,
                              hasModelDownloadState: self.presentation.modelDownloadState != nil
                          )
                    else { return }
                    self.presentation.isPresented = true
                    self.updateTrackingRect()
                }
            }
        } else {
            spaceObserver.stop()
            preferPointerTarget = false
            if isObservingScreenCache {
                targetScreenCache.stopObserving()
                isObservingScreenCache = false
            }
            if coordinator.isLearningPromptHovered && coordinator.learningPromptSurface == .bottomPill {
                coordinator.setLearningPromptHovered(false)
            }
            containerView?.setTrackingRect(.zero)
            setIgnoresMouseEvents(true)
            setEntryMonitorsInstalled(false)
            presentation.glassHover.close(immediately: true)
            FloatingTooltipPresenter.shared.hideAll()
            if presentation.isPresented {
                presentation.isPresented = false
            }

            guard panel.isVisible else {
                presentation.renderedLearningPrompt = nil
                presentation.renderedLearningCountdown = nil
                presentation.renderedLearningHovered = false
                return
            }
            if orderOutTask == nil {
                let delayMs = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 110 : 130
                orderOutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard let self, !Task.isCancelled else { return }
                    self.orderOutTask = nil
                    guard !self.presentation.isPresented else { return }
                    self.panel?.orderOut(nil)
                    self.pillFrameInHost = .zero
                    self.presentation.renderedLearningPrompt = nil
                    self.presentation.renderedLearningCountdown = nil
                    self.presentation.renderedLearningHovered = false
                }
            }
        }
    }

    private func installEnvironmentObserversIfNeeded() {
        spaceObserver.start(
            onTransition: { [weak self] in
                self?.repositionForDisplayChange()
            },
            onScreenChange: { [weak self] in
                self?.repositionForDisplayChange()
            }
        )
    }

    private func syncVisiblePanelScreenAndZOrder() {
        guard isActive, let panel, panel.isVisible || presentation.isPresented else { return }
        let pinnedDisplayId = appState.settingsManager.pinnedDisplayId
        repositionPanel(panel, pinnedDisplayId: pinnedDisplayId)
        panel.collectionBehavior = IndicatorOverlayWindowSupport.floatingCollectionBehavior
        panel.level = Self.panelWindowLevel
        panel.orderFrontRegardless()
    }

    private func currentTargetScreen(pinnedDisplayId: Int?) -> NSScreen? {
        if preferPointerTarget && pinnedDisplayId == nil {
            return Self.resolveTargetScreen(pinnedDisplayId: nil, preferPointer: true)
        }
        return targetScreenCache.value(for: pinnedDisplayId)
    }

    private func repositionPanel(_ panel: NonActivatingPillPanel, pinnedDisplayId: Int?) {
        let screen = currentTargetScreen(pinnedDisplayId: pinnedDisplayId)
        if let screen {
            lastScreenDisplayID = screen.displayID
        }
        guard let visibleFrame = screen?.visibleFrame else { return }
        let origin = Self.panelOrigin(for: visibleFrame, panelSize: Self.panelSize)
        if abs(panel.frame.origin.x - origin.x) > 0.5 || abs(panel.frame.origin.y - origin.y) > 0.5 {
            panel.setFrameOrigin(origin)
            containerView?.refreshTrackingArea()
        }
    }

    /// The pill on screen (or where it appears, at the bottom centre of its
    /// screen), so recovery hints come out of it, not the pointer.
    func indicatorAnchor() -> (rect: CGRect, edge: FloatingTooltipEdge)? {
        if let panel, let containerView, panel.isVisible, !pillFrameInHost.isEmpty {
            let local = Self.pillRectInAppKitView(
                pillFrameInTopLeftHost: pillFrameInHost,
                containerHeight: containerView.bounds.height
            )
            return (local.offsetBy(dx: panel.frame.minX, dy: panel.frame.minY), .above)
        }
        let screen = currentTargetScreen(pinnedDisplayId: appState.settingsManager.pinnedDisplayId)
        guard let visibleFrame = screen?.visibleFrame else { return nil }
        let origin = Self.panelOrigin(for: visibleFrame)
        let layout = appState.settingsManager.bottomPillLayout
        let metrics = BottomDictationPill.metrics(for: layout)
        return (
            CGRect(
                x: visibleFrame.midX - metrics.steadyWidth / 2,
                y: origin.y + Self.shadowBottomPadding,
                width: metrics.steadyWidth,
                height: metrics.steadyHeight
            ),
            .above
        )
    }

    private func handlePillFrameChange(_ frame: CGRect) {
        pillFrameInHost = frame
        updateTrackingRect()
    }

    private func updateTrackingRect() {
        guard let panel, let containerView else { return }
        guard panel.isVisible, presentation.isPresented, !pillFrameInHost.isEmpty else {
            containerView.setTrackingRect(.zero)
            setIgnoresMouseEvents(!forcesInteractive)
            setEntryMonitorsInstalled(false)
            return
        }

        let localRect = Self.pillRectInAppKitView(
            pillFrameInTopLeftHost: pillFrameInHost,
            containerHeight: containerView.bounds.height
        )
        containerView.setTrackingRect(localRect)
        setEntryMonitorsInstalled(true)
    }

    /// A window with ignoresMouseEvents = true gets no tracking-area events,
    /// so the tracking area alone can never turn hover on. While the pill is
    /// visible, global + local mouse-moved monitors detect when the pointer
    /// enters the pill rect (whether Resonant is background or frontmost) and
    /// flip the panel interactive + refresh the tracking area with `.assumeInside`,
    /// and restore click-through if the pointer leaves without `mouseExited`.
    private func setEntryMonitorsInstalled(_ installed: Bool) {
        if installed {
            if globalEntryMonitor == nil {
                globalEntryMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handlePointerMoved() }
                }
            }
            if localEntryMonitor == nil {
                localEntryMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
                    MainActor.assumeIsolated { self?.handlePointerMoved() }
                    return event
                }
            }
        } else {
            if let monitor = globalEntryMonitor {
                NSEvent.removeMonitor(monitor)
                globalEntryMonitor = nil
            }
            if let monitor = localEntryMonitor {
                NSEvent.removeMonitor(monitor)
                localEntryMonitor = nil
            }
        }
    }

    /// The pointer moved, anywhere on screen. Decides whether the panel
    /// takes the mouse, and tells the Glass layout where the pointer is.
    func handlePointerMoved() {
        guard let panel, let containerView, let window = containerView.window else { return }
        let mouseLocation = pointerLocationProvider()
        if appState.settingsManager.pinnedDisplayId == nil {
            let pointerScreen = NSScreen.screens.first(where: {
                NSMouseInRect(mouseLocation, $0.frame, false)
            })
            if let pointerScreen, pointerScreen.displayID != lastScreenDisplayID {
                preferPointerTarget = true
                targetScreenCache.invalidate()
                repositionPanel(panel, pinnedDisplayId: nil)
                panel.level = Self.panelWindowLevel
                panel.orderFrontRegardless()
            }
        }
        let localRect = Self.pillRectInAppKitView(
            pillFrameInTopLeftHost: pillFrameInHost,
            containerHeight: containerView.bounds.height
        )
        let inside = !localRect.isEmpty
            && window.convertToScreen(containerView.convert(localRect, to: nil)).contains(mouseLocation)
        let outcome = Self.evaluatePointerMove(
            currentlyIgnoringMouseEvents: panel.ignoresMouseEvents,
            pointerInsidePill: inside,
            forcesInteractiveForError: forcesInteractive
        )
        if outcome.shouldClearPointerInside {
            containerView.clearPointerInsideState()
        }
        setIgnoresMouseEvents(outcome.ignoresMouseEvents)
        if outcome.shouldHideTooltips {
            FloatingTooltipPresenter.shared.hideAll()
        }
        if outcome.shouldRefreshTrackingArea {
            containerView.refreshTrackingArea(forceReport: true)
        }
        // A part of the pill under the pointer opens its menu now, on the
        // same event that made the panel take the mouse; the menu's frame
        // then joins `pillFrameInHost`, so the way up to its rows is inside.
        presentation.glassHover.pointerMoved(
            to: panel.isVisible && presentation.isPresented
                ? Self.canvasPoint(
                    mouseInScreen: pointerLocationProvider(),
                    panelFrame: panel.frame,
                    containerHeight: containerView.bounds.height
                )
                : nil
        )
    }

    private var forcesInteractive: Bool {
        forcesInteractiveForError || coordinator.showsLearningPromptInBottomPill
    }

    private var forcesInteractiveForError: Bool {
        guard case .error(let message, let subtype) = coordinator.state else { return false }
        if subtype == .model, presentation.modelDownloadState != nil {
            return false
        }
        let issue = notchIssuePresentation(
            message: message,
            subtype: subtype,
            offersRetry: appState.canRetryLastFailedDictation
        )
        return issue.actionLabel != nil
    }

    private func syncIgnoresMouseEvents(pointerInside: Bool) {
        setIgnoresMouseEvents(!(pointerInside || forcesInteractive))
    }

    private func setIgnoresMouseEvents(_ ignores: Bool) {
        if ignores {
            FloatingTooltipPresenter.shared.hideAll()
        }
        guard let panel, panel.ignoresMouseEvents != ignores else { return }
        panel.ignoresMouseEvents = ignores
    }
}

private struct BottomPillFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        // The pill, plus anything that grows out of it (the Glass layout's
        // hover menu): the pointer counts as inside across all of it.
        let next = nextValue()
        if !next.isEmpty {
            value = value.isEmpty ? next : value.union(next)
        }
    }
}

private struct BottomPillOrbView: View {
    let coordinator: NotchCoordinator
    let mode: String
    let customHue: Double
    let isLocked: Bool
    let reactive: Bool
    var size: CGFloat = 20
    var showListeningModeBadge: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let level = reactive ? CGFloat(coordinator.audioLevel) : 0.12
        let isDimmed = reactive ? coordinator.isAudioInputSilent : false
        let isCompactOrb = size <= 18
        let lockSize: CGFloat = isCompactOrb ? 10 : 11
        let badgeOffset: CGFloat = isCompactOrb ? 2 : 1
        let lockAnimation: Animation = reduceMotion
            ? .easeOut(duration: 0.14)
            : .spring(response: 0.24, dampingFraction: 0.7)
        let showsModeBadge = originalModeTheme(for: mode) != nil
            && (showListeningModeBadge || mode != "listening")

        ZStack(alignment: .bottomTrailing) {
            OriginalOrbView(
                mode: mode,
                reactiveLevel: level,
                expression: nil,
                customHue: customHue,
                isDimmed: isDimmed
            )
            .frame(width: size, height: size)

            ZStack {
                if isLocked {
                    OriginalRecordingLockBadge(size: lockSize)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .scale(scale: 0.5).combined(with: .opacity)
                        )
                } else if showsModeBadge {
                    OriginalModeIconBadge(mode: mode)
                        .transition(.opacity)
                }
            }
            .offset(x: badgeOffset, y: badgeOffset)
            .animation(lockAnimation, value: isLocked)
        }
    }
}

private struct BottomPillElapsedTimerView: View {
    let coordinator: NotchCoordinator
    let isLocked: Bool
    let isToggleMode: Bool

    /// White at 60 % everywhere but on the Glass pill's clear glass.
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        let elapsed = coordinator.recordingElapsed
        if isLocked || (isToggleMode && elapsed >= 1) {
            Text(formatElapsed(elapsed))
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(palette.timer)
        }
    }

    private func formatElapsed(_ timeInterval: TimeInterval) -> String {
        let totalSeconds = max(0, Int(timeInterval.rounded(.down)))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// The orb-sized progress ring for a model download; spins while a model loads.
private struct BottomPillTransferRing: View {
    /// 0...1 for a download; nil while loading (no known length).
    let progress: Double?
    var size: CGFloat = 18

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSpinning = false

    var body: some View {
        let lineWidth: CGFloat = 2
        // A sliver stays visible at 0% so the ring reads as started.
        let fraction = progress.map { CGFloat(min(max($0, 0.03), 1)) } ?? 0.28
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.16), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(Color.white.opacity(0.88), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90 + (progress == nil && isSpinning ? 360 : 0)))
                .animation(
                    progress == nil
                        ? (reduceMotion ? nil : .linear(duration: 0.9).repeatForever(autoreverses: false))
                        : (reduceMotion ? nil : .easeOut(duration: 0.3)),
                    value: progress == nil ? (isSpinning ? 1 : 0) : fraction
                )
        }
        .padding(lineWidth / 2 + 1)
        .frame(width: size, height: size)
        .onAppear { isSpinning = true }
    }
}

private struct BottomPillProcessingProgressView: View {
    let coordinator: NotchCoordinator

    var body: some View {
        let progress = coordinator.processingProgress
        if progress > 0 {
            Text("\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.55))
        }
    }
}

struct BottomDictationPill: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The system's appearance. The pill forces dark below, except on
    /// clear glass, where the ink follows this.
    @Environment(\.colorScheme) private var systemColorScheme

    let coordinator: NotchCoordinator
    /// Renders regardless of the setting (snapshots and previews).
    var alwaysShow = false
    var presentation: BottomPillPresentationModel? = nil
    var onPillFrameChange: (CGRect) -> Void = { _ in }

    /// Glass layout: which hover menu is out, and a mic picked from it.
    @State private var ownGlassHover = GlassPillHoverModel()
    @State private var glassPendingMicName: String?

    /// The controller's when there is one: it tracks the pointer across the
    /// whole panel. Our own in previews and snapshots.
    private var glassHover: GlassPillHoverModel { presentation?.glassHover ?? ownGlassHover }

    static func renderedState(for state: NotchOverlayState) -> NotchOverlayState {
        switch state {
        case .recording(let mode, _, _):
            return .recording(mode: mode, level: 0, elapsed: 0)
        case .command(.listening):
            return .command(stage: .listening(level: 0, elapsed: 0))
        case .command(.awaitingFollowUp(_, _, let status)):
            return .command(stage: .awaitingFollowUp(level: 0, elapsed: 0, status: status))
        case .processing(_, let stage):
            return .processing(progress: 0, stage: stage)
        case .idle, .done, .notice, .error, .hotMic, .command(.thinking), .command(.result):
            return state
        }
    }

    private var currentDownloadState: BottomPillModelDownloadState? {
        presentation != nil
            ? presentation?.modelDownloadState
            : BottomDictationPillController.resolveModelDownloadState(
                onboardingCompleted: appState.settingsManager.onboardingCompleted,
                activeModelDisplayName: appState.modelRegistry.active?.displayName,
                preparationState: appState.modelRegistry.preparationState,
                isDownloading: appState.modelRegistry.isDownloading,
                downloadProgress: appState.modelRegistry.downloadProgress,
                downloadPhase: appState.modelRegistry.downloadPhase,
                activePreparationSource: appState.modelRegistry.activePreparationSource,
                meetingDownloadKind: appState.meetingBackendDownloader.activeKind,
                meetingDownloadProgress: appState.meetingBackendDownloader.progress
            )
    }

    var body: some View {
        let activeState = presentation?.renderedState ?? coordinator.state
        let activeLearningPrompt = presentation != nil
            ? presentation?.renderedLearningPrompt
            : (coordinator.showsLearningPromptInBottomPill ? coordinator.activeLearningPrompt : nil)
        let activeLearningCountdown = presentation != nil
            ? presentation?.renderedLearningCountdown
            : coordinator.learningPromptCountdown
        let activeLearningHovered = presentation != nil
            ? (presentation?.renderedLearningHovered ?? false)
            : coordinator.isLearningPromptHovered
        let activeDownloadState = currentDownloadState
        let settingAllows = alwaysShow
            || (appState.isOverlayReadyForPresentation
                && appState.settingsManager.dictationIndicatorStyle == .bottomPill)
        let isVisible: Bool = if let presentation {
            settingAllows && presentation.isPresented
        } else {
            settingAllows
                && (NotchCoordinator.isDictationFlowState(coordinator.state)
                    || coordinator.showsLearningPromptInBottomPill
                    || activeDownloadState != nil)
        }
        let pillTransition: AnyTransition = reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .opacity
                    .combined(with: .scale(scale: 0.97, anchor: .bottom))
                    .combined(with: .offset(y: BottomDictationPillController.insertionOffsetY)),
                removal: .opacity
                    .combined(with: .scale(scale: 0.97, anchor: .bottom))
            )
        let visibilityAnimation: Animation = isVisible
            ? (reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.16, dampingFraction: 0.94, blendDuration: 0))
            : (reduceMotion ? .easeOut(duration: 0.10) : .easeOut(duration: 0.11))

        let metrics = Self.metrics(for: appState.settingsManager.bottomPillLayout)
        let isGlass = appState.settingsManager.bottomPillLayout == .glass
        // Glass sizes itself: each of its rows has its own golden-ratio width.
        let useSteady = !isGlass && Self.usesSteadyFrame(
            for: activeState,
            showsLearningPrompt: activeLearningPrompt != nil,
            showsModelDownload: activeDownloadState != nil
        )
        let isCard = isCardSurface(
            for: activeState,
            learningPrompt: activeLearningPrompt,
            downloadState: activeDownloadState
        )
        let leadingPadding: CGFloat = isCard ? 12 : metrics.leadingPadding
        let trailingPadding: CGFloat = isCard ? 12 : metrics.trailingPadding
        let verticalPadding: CGFloat = useSteady ? 0 : (isCard ? 10 : metrics.verticalPadding)
        let surfaceCornerRadius: CGFloat = isCard && !isGlass ? 16 : metrics.cornerRadius
        // Clear glass only under the Glass layout's own rows, whose ink
        // follows the palette. Cards and downloads are drawn in white, so
        // they keep dark glass, as does everything while the beta is off.
        let glassSurfaceStyle: GlassPillSurfaceStyle = !isCard && Self.drawsGlassRow(
            layout: appState.settingsManager.bottomPillLayout,
            state: activeState,
            activity: coordinator.commandAgentActivity
        ) ? GlassPillFeatureFlag.surfaceStyle(settings: appState.settingsManager) : .dark
        let glassPalette = GlassPillPalette.resolve(surfaceStyle: glassSurfaceStyle, colorScheme: systemColorScheme)

        VStack {
            Spacer(minLength: 0)
            if isVisible {
                VStack(spacing: 8) {
                    if case .command(.thinking) = activeState,
                       appState.settingsManager.bottomPillLayout.hidesCommandThinkingDetail,
                       case .thinking(let agentName, _, let note, let stepCount, _) = coordinator.commandAgentActivity {
                        CommandMinimalThinkingChip(
                            agentName: agentName,
                            note: note,
                            stepCount: stepCount,
                            onCancel: { coordinator.onCancelCommandRun?() }
                        )
                        // Drawn for a dark surface whatever the pill is on.
                        .environment(\.colorScheme, .dark)
                    }

                    BottomPillFrameLayout(
                        minWidth: metrics.minWidth,
                        maxWidth: 520,
                        fixedWidth: useSteady ? metrics.steadyWidth : nil,
                        fixedHeight: useSteady ? metrics.steadyHeight : nil
                    ) {
                        content(
                            for: activeState,
                            learningPrompt: activeLearningPrompt,
                            learningCountdown: activeLearningCountdown,
                            isLearningHovered: activeLearningHovered,
                            downloadState: activeDownloadState
                        )
                        .frame(minHeight: (useSteady || isCard) ? nil : metrics.orbSize)
                        .padding(.leading, leadingPadding)
                        .padding(.trailing, trailingPadding)
                        .padding(.vertical, verticalPadding)
                    }
                    .background {
                        let pillShape = RoundedRectangle(cornerRadius: surfaceCornerRadius, style: .continuous)
                        let bleed = BottomDictationPillController.shadowBleed
                        // Liquid Glass casts its own shadow.
                        let castsShadow = !(isGlass && GlassPillSurface.usesSystemGlass)
                        ZStack {
                            pillShape
                                .fill(Color.black)
                                .shadow(
                                    color: .black.opacity(0.26),
                                    radius: BottomDictationPillController.shadowRadius,
                                    x: 0,
                                    y: BottomDictationPillController.shadowOffsetY
                                )
                                .padding(bleed)
                        }
                        .mask {
                            ZStack {
                                Color.white
                                pillShape
                                    .padding(bleed)
                                    .blendMode(.destinationOut)
                            }
                            .compositingGroup()
                        }
                        .padding(-bleed)
                        .opacity(castsShadow ? 1 : 0)
                        .allowsHitTesting(false)
                    }
                    .background {
                        if isGlass {
                            let menu = glassMenuContent(for: activeState)
                            GeometryReader { proxy in
                                let placement = glassMenuGeometry(menu, pillSize: proxy.size).map(GlassPillMenuPlacement.init)
                                // Ticks only while a menu is out or flowing back in.
                                TimelineView(.animation(paused: placement == nil)) { context in
                                    GlassPillSurface(
                                        cornerRadius: surfaceCornerRadius,
                                        blob: placement.map {
                                            glassHover.frame(toward: $0, at: context.date.timeIntervalSinceReferenceDate).blob
                                        },
                                        style: glassSurfaceStyle
                                    )
                                }
                            }
                        } else {
                            ZStack {
                                DarkHudMaterialBackground(cornerRadius: surfaceCornerRadius)
                                Color.black.opacity(0.42)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: surfaceCornerRadius, style: .continuous))
                        }
                    }
                    .overlay {
                        if !isGlass {
                            RoundedRectangle(cornerRadius: surfaceCornerRadius, style: .continuous)
                                .strokeBorder(
                                    pillBorderColor(for: activeState, learningPrompt: activeLearningPrompt),
                                    lineWidth: 0.5
                                )
                        }
                    }
                    .overlay {
                        if isGlass, let menu = glassMenuContent(for: activeState) {
                            glassMenuOverlay(menu, state: activeState)
                        }
                    }
                    .background {
                        if isGlass {
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: GlassPillPointerMapKey.self,
                                    value: GlassPillPointerMap(pill: proxy.frame(in: .named(Self.canvasSpace)))
                                )
                            }
                        }
                    }
                }
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: BottomPillFramePreferenceKey.self,
                            value: proxy.frame(in: .named("bottomPillCanvas"))
                        )
                    }
                }
                // Dark, as ever, unless the pill is on clear glass: then its
                // glass and ink follow the system's appearance.
                .environment(\.colorScheme, glassSurfaceStyle == .clear ? systemColorScheme : .dark)
                .environment(\.glassPillPalette, glassPalette)
                .transition(pillTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, BottomDictationPillController.shadowBottomPadding)
        .coordinateSpace(.named("bottomPillCanvas"))
        .animation(visibilityAnimation, value: isVisible)
        .animation(
            reduceMotion ? .easeOut(duration: 0.10) : .spring(response: 0.16, dampingFraction: 0.94, blendDuration: 0),
            value: layoutAnimationKey(
                for: activeState,
                learningPrompt: activeLearningPrompt,
                downloadState: activeDownloadState
            )
        )
        .onPreferenceChange(BottomPillFramePreferenceKey.self) { frame in
            onPillFrameChange(frame)
        }
        .onPreferenceChange(GlassPillPointerMapKey.self) { map in
            glassHover.setPointerMap(map)
        }
        .onChange(of: reduceMotion, initial: true) { _, reduce in
            // The pointer can open a menu before any part reports a hover.
            glassHover.reduceMotion = reduce
        }
        .onChange(of: isVisible) { _, visible in
            if !visible {
                onPillFrameChange(.zero)
                glassHover.close(immediately: true)
            }
        }
        .onChange(
            of: Self.glassMenuScope(
                for: activeState,
                activity: coordinator.commandAgentActivity,
                showsCard: activeLearningPrompt != nil || activeDownloadState != nil
            )
        ) { _, scope in
            // A menu belongs to the row it opened on: it goes when listening
            // turns into transcribing or a card takes the pill. It stays
            // through what happens while you listen (hands-free on or off,
            // the first words, a hint), or it would shut under the pointer.
            glassHover.close(immediately: true)
            if scope != .row(.listening) {
                glassPendingMicName = nil
            }
            openGlassIssueIfNeeded(for: activeState)
        }
        .onChange(of: glassIssueKey(for: activeState)) { _, key in
            // Each new problem brings its fix out once, by itself.
            guard key != nil else { return }
            glassHover.close(immediately: true)
            openGlassIssueIfNeeded(for: activeState)
        }
    }

    static let canvasSpace = "bottomPillCanvas"

    /// What a Glass hover menu is tied to. A change closes it.
    enum GlassMenuScope: Equatable, Sendable {
        case row(GlassRowKind)
        case none
    }

    static func glassMenuScope(
        for state: NotchOverlayState,
        activity: CommandAgentActivity?,
        showsCard: Bool
    ) -> GlassMenuScope {
        // Word prompts and downloads take the pill outside a dictation flow.
        if showsCard, !NotchCoordinator.isDictationFlowState(state) { return .none }
        return glassRowKind(for: state, activity: activity).map(GlassMenuScope.row) ?? .none
    }

    struct LayoutMetrics: Equatable, Sendable {
        let leadingPadding: CGFloat
        let trailingPadding: CGFloat
        let verticalPadding: CGFloat
        /// A floor so the pill doesn't jump in width between recording,
        /// transcribing and done.
        let minWidth: CGFloat
        /// Steady pill dimensions locked across standard dictation phases
        /// (holding, speaking, locked, processing, done, command listening)
        /// so the capsule size stays rock-steady instead of hopping per word.
        let steadyWidth: CGFloat
        let steadyHeight: CGFloat
        /// Longest the live words may run in a one-row layout.
        let liveTextMaxWidth: CGFloat
        let cornerRadius: CGFloat
        let orbSize: CGFloat
        let rowSpacing: CGFloat
        let detailSpacing: CGFloat
    }

    nonisolated static func metrics(for layout: BottomPillLayout) -> LayoutMetrics {
        switch layout {
        case .classic:
            LayoutMetrics(
                leadingPadding: 14,
                trailingPadding: 14,
                verticalPadding: 10,
                minWidth: 300,
                steadyWidth: 360,
                steadyHeight: 54,
                liveTextMaxWidth: 420,
                cornerRadius: 18,
                orbSize: 20,
                rowSpacing: 10,
                detailSpacing: 8
            )
        case .compact:
            LayoutMetrics(
                leadingPadding: 8,
                trailingPadding: 10,
                verticalPadding: 6,
                minWidth: 168,
                steadyWidth: 236,
                steadyHeight: 30,
                liveTextMaxWidth: 280,
                cornerRadius: 15,
                orbSize: 18,
                rowSpacing: 7,
                detailSpacing: 6
            )
        case .minimal:
            LayoutMetrics(
                leadingPadding: 7,
                trailingPadding: 7,
                verticalPadding: 6,
                minWidth: 0,
                steadyWidth: 118,
                steadyHeight: 30,
                liveTextMaxWidth: 240,
                cornerRadius: 15,
                orbSize: 18,
                rowSpacing: 7,
                detailSpacing: 6
            )
        case .glass:
            LayoutMetrics(
                leadingPadding: GlassPillMetrics.inset,
                trailingPadding: GlassPillMetrics.inset,
                verticalPadding: GlassPillMetrics.inset,
                minWidth: 0,
                steadyWidth: GlassPillMetrics.listeningWidth,
                steadyHeight: GlassPillMetrics.height,
                liveTextMaxWidth: 240,
                cornerRadius: GlassPillMetrics.cornerRadius,
                orbSize: GlassPillMetrics.disc,
                rowSpacing: GlassPillMetrics.gap,
                detailSpacing: GlassPillMetrics.gap
            )
        }
    }

    static func recordingHoldLabel(
        mode: DictationMode,
        locked: Bool,
        hotkey: String,
        hotkeyMode: HotkeyMode,
        layout: BottomPillLayout
    ) -> String? {
        if layout == .compact && locked {
            switch mode {
            case .dictation:
                return "\(hotkey) to stop"
            case .memo:
                return "Memo · \(hotkey) to stop"
            case .command:
                return "Command · \(hotkey) to stop"
            }
        }
        return NotchCoordinator.recordingHoldLabel(
            mode: mode,
            locked: locked,
            hotkey: hotkey,
            hotkeyMode: hotkeyMode
        )
    }

    /// True for standard dictation phases that share a single locked pill size;
    /// false for expanded/interactive overlays (errors, replies, prompts, downloads).
    nonisolated static func usesSteadyFrame(
        for state: NotchOverlayState,
        showsLearningPrompt: Bool,
        showsModelDownload: Bool
    ) -> Bool {
        guard !showsLearningPrompt, !showsModelDownload else { return false }
        switch state {
        case .recording, .processing, .done, .command(stage: .listening):
            return true
        case .idle, .notice, .hotMic, .error,
             .command(stage: .awaitingFollowUp), .command(stage: .thinking), .command(stage: .result):
            return false
        }
    }

    private var hotkey: String {
        let trigger = appState.settingsManager.hotkeyTrigger
        return trigger == .fn ? "fn" : trigger.shortName
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Keeps the newest words readable across `maxLines` wrapped lines within `maxWidth`.
    /// Returns the normalized text untouched when it already fits; otherwise trims from the
    /// start at a word boundary and prefixes `"…"` so multi-line live text never depends on
    /// single-line head truncation or loses the latest words.
    static func visibleLiveText(
        _ text: String,
        maxWidth: CGFloat,
        maxLines: Int = 2,
        font: NSFont? = nil
    ) -> String {
        let resolvedFont = font ?? NSFont.systemFont(ofSize: 12, weight: .medium)
        let normalized = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !normalized.isEmpty, maxWidth > 0, maxLines > 0 else { return normalized }

        if wrappedLineCount(for: normalized, maxWidth: maxWidth, font: resolvedFont) <= maxLines {
            return normalized
        }

        let words = normalized.split(separator: " ")
        if words.count > 1 {
            var low = 1
            var high = words.count - 1
            var best: String?
            while low <= high {
                let mid = (low + high) / 2
                let candidate = "\u{2026}" + words[mid...].joined(separator: " ")
                if wrappedLineCount(for: candidate, maxWidth: maxWidth, font: resolvedFont) <= maxLines {
                    best = candidate
                    high = mid - 1
                } else {
                    low = mid + 1
                }
            }
            if let best {
                return best
            }
        }

        let chars = Array(normalized)
        guard chars.count > 1 else { return normalized }
        var low = 1
        var high = chars.count - 1
        var best = "\u{2026}" + String(chars.suffix(1))
        while low <= high {
            let mid = (low + high) / 2
            let candidate = "\u{2026}" + String(chars[mid...])
            if wrappedLineCount(for: candidate, maxWidth: maxWidth, font: resolvedFont) <= maxLines {
                best = candidate
                high = mid - 1
            } else {
                low = mid + 1
            }
        }
        return best
    }

    private static func wrappedLineCount(for text: String, maxWidth: CGFloat, font: NSFont) -> Int {
        guard !text.isEmpty, maxWidth > 0 else { return 0 }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraph,
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        // Small safety inset so CoreText and SwiftUI's Text rounding never disagree by a line.
        let effectiveWidth = max(1, maxWidth - 4)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: effectiveWidth, height: 10_000), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        let lineCount = CFArrayGetCount(CTFrameGetLines(frame))
        let visibleRange = CTFrameGetVisibleStringRange(frame)
        if visibleRange.location + visibleRange.length < attributed.length {
            return lineCount + 1
        }
        return lineCount
    }

    private func hintLabel(_ hint: String, lineLimit: Int) -> some View {
        Label(hint, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.orange.opacity(0.95))
            .multilineTextAlignment(.leading)
            .lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func selectionLabel(_ label: String, lineLimit: Int) -> some View {
        Label(label, systemImage: "text.cursor")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color(red: 0.72, green: 0.87, blue: 1.0).opacity(0.95))
            .lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Everything between the orb and the timer while recording.
    ///
    /// Hierarchy: the orb carries state and level; then what you said; then
    /// how to stop; then which mic. Classic shows all of it on two rows.
    /// Compact keeps one row: words replace the hold hint once you speak,
    /// and the mic shows its name for a moment before folding to its glyph.
    /// Minimal leaves the orb, the mic glyph and the timer. A warning hint
    /// always wins the text slot.
    @ViewBuilder
    private func recordingDetails(holdLabel: String, layout: BottomPillLayout) -> some View {
        let live = Self.trimmedNonEmpty(coordinator.recordingLiveText)
        let hint = Self.trimmedNonEmpty(coordinator.recordingHint)
        let selection = Self.trimmedNonEmpty(coordinator.recordingSelectionLabel)
        let metrics = Self.metrics(for: layout)

        switch layout {
        case .classic:
            BottomPillTextColumnLayout(spacing: 3, maxWidth: metrics.liveTextMaxWidth) {
                if let live {
                    let displayLive = Self.visibleLiveText(
                        live,
                        maxWidth: 220,
                        maxLines: 1
                    )
                    Text(displayLive)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .multilineTextAlignment(.leading)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if hint == nil, let selection {
                    selectionLabel(selection, lineLimit: 1)
                }
                if let hint {
                    hintLabel(hint, lineLimit: 1)
                }
                RecordingMetaLine(
                    hold: holdLabel,
                    hotkey: hotkey,
                    micInfo: coordinator.recordingMicInfo,
                    isAudioSilent: coordinator.isAudioInputSilent,
                    tooltipEdge: .above,
                    micDisplay: .name
                )
                .layoutValue(key: BottomPillFlexibleMetaRowKey.self, value: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .compact:
            HStack(alignment: .center, spacing: metrics.detailSpacing) {
                Group {
                    if let hint {
                        hintLabel(hint, lineLimit: 1)
                    } else if let live {
                        Text(live)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .lineLimit(1)
                            .truncationMode(.head)
                    } else if let selection {
                        selectionLabel(selection, lineLimit: 1)
                    } else {
                        RecordingMetaLine(hold: holdLabel, hotkey: hotkey, expandsWidth: false)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let micInfo = coordinator.recordingMicInfo {
                    RecordingMicChip(
                        info: micInfo,
                        isAudioSilent: coordinator.isAudioInputSilent,
                        tooltipEdge: .above,
                        display: .glyphUnlessProblem,
                        hasProblem: micInfo.isFallback || hint != nil
                    )
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .minimal, .glass:
            HStack(alignment: .center, spacing: metrics.detailSpacing) {
                if let hint {
                    BottomPillMaxWidthLayout(maxWidth: metrics.liveTextMaxWidth) {
                        hintLabel(hint, lineLimit: 1)
                    }
                }
                if let micInfo = coordinator.recordingMicInfo {
                    RecordingMicChip(
                        info: micInfo,
                        isAudioSilent: coordinator.isAudioInputSilent,
                        tooltipEdge: .above,
                        display: .glyph
                    )
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func issue(for state: NotchOverlayState) -> NotchIssuePresentation? {
        guard case .error(let message, let subtype) = state else { return nil }
        return notchIssuePresentation(message: message, subtype: subtype, offersRetry: appState.canRetryLastFailedDictation)
    }

    private func orbMode(for mode: DictationMode) -> String {
        switch mode {
        case .dictation: return "listening"
        case .memo: return "memo"
        case .command: return "command"
        }
    }

    private func isCardSurface(
        for state: NotchOverlayState,
        learningPrompt: WordLearningPrompt?,
        downloadState: BottomPillModelDownloadState?
    ) -> Bool {
        // A model download keeps the pill's own padding and corners.
        if !NotchCoordinator.isDictationFlowState(state) {
            return learningPrompt != nil
        }
        if case .error(_, subtype: .model) = state, downloadState != nil {
            return false
        }
        if case .error = state {
            // Glass keeps its own shape for a problem; the fix comes out as a drop.
            return appState.settingsManager.bottomPillLayout != .glass
        }
        if case .command(.result) = state,
           case .reply = coordinator.commandAgentActivity {
            return true
        }
        return false
    }

    private func pillBorderColor(
        for state: NotchOverlayState,
        learningPrompt: WordLearningPrompt?
    ) -> Color {
        if !NotchCoordinator.isDictationFlowState(state), let learningPrompt {
            switch learningPrompt.feedback {
            case .confirmed:
                return Color(red: 0.24, green: 0.84, blue: 0.56).opacity(0.34)
            case .undone:
                return Color(red: 0.96, green: 0.66, blue: 0.24).opacity(0.34)
            case .active:
                return Color.white.opacity(0.16)
            }
        }
        switch state {
        case .recording(.command, _, _), .command:
            return originalModeAccentColor(for: "command").opacity(0.32)
        default:
            return Color.white.opacity(0.14)
        }
    }

    private func layoutAnimationKey(
        for state: NotchOverlayState,
        learningPrompt: WordLearningPrompt?,
        downloadState: BottomPillModelDownloadState?
    ) -> String {
        if !NotchCoordinator.isDictationFlowState(state) {
            if let learningPrompt {
                let phase = learningPrompt.feedback.isActive ? "active" : "feedback"
                return "learning:\(learningPrompt.id):\(phase)"
            }
            if let downloadState {
                return "download:\(downloadState.modelName):\(downloadState.isLoading)"
            }
        }
        if case .error(_, subtype: .model) = state, let downloadState {
            return "download:\(downloadState.modelName):\(downloadState.isLoading)"
        }
        switch state {
        case .idle: return "idle"
        case .recording(let mode, _, _):
            let hasLive = Self.trimmedNonEmpty(coordinator.recordingLiveText) != nil
            return "recording:\(mode.rawValue):\(coordinator.recordingLocked):\(hasLive)"
        case .processing: return "processing"
        case .done: return "done"
        case .notice: return "notice"
        case .error: return "error"
        case .hotMic: return "hotMic"
        case .command(let stage):
            switch stage {
            case .listening: return "command:listening"
            case .awaitingFollowUp: return "command:awaitingFollowUp"
            case .thinking: return "command:thinking"
            case .result:
                if case .reply(_, _, _, _, _, let isLong) = coordinator.commandAgentActivity {
                    return "command:reply:\(isLong)"
                }
                return "command:result"
            }
        }
    }

    @ViewBuilder
    private func content(
        for state: NotchOverlayState,
        learningPrompt: WordLearningPrompt?,
        learningCountdown: WordLearningCountdown?,
        isLearningHovered: Bool,
        downloadState: BottomPillModelDownloadState?
    ) -> some View {
        if !NotchCoordinator.isDictationFlowState(state) {
            if let learningPrompt {
                WordLearningPromptCardView(
                    prompt: learningPrompt,
                    countdown: learningCountdown,
                    isHovered: isLearningHovered,
                    style: .bottomPill,
                    onAction: { action in
                        coordinator.triggerLearningPromptAction(action, for: learningPrompt.id)
                    },
                    onHoverChange: { hovered in
                        coordinator.setLearningPromptHovered(hovered)
                    }
                )
            } else if let downloadState {
                modelDownloadContent(downloadState, showWaitHint: false)
            } else {
                EmptyView()
            }
        } else if case .error(_, subtype: .model) = state, let downloadState,
                  appState.settingsManager.bottomPillLayout != .glass {
            modelDownloadContent(downloadState, showWaitHint: true)
        } else {
            let layout = appState.settingsManager.bottomPillLayout
            let metrics = Self.metrics(for: layout)
            if layout == .glass, Self.glassRowKind(for: state, activity: coordinator.commandAgentActivity) != nil {
                glassContent(for: state)
            } else {
            switch state {
            case .recording(let mode, _, _):
                let visualMode = orbMode(for: mode)
                let isLocked = coordinator.recordingLocked
                let holdLabel = Self.recordingHoldLabel(
                    mode: mode,
                    locked: isLocked,
                    hotkey: hotkey,
                    hotkeyMode: appState.settingsManager.hotkeyMode,
                    layout: layout
                ) ?? ""

                HStack(alignment: .center, spacing: metrics.rowSpacing) {
                    BottomPillOrbView(
                        coordinator: coordinator,
                        mode: visualMode,
                        customHue: appState.settingsManager.dictationOrbHue,
                        isLocked: isLocked,
                        reactive: true,
                        size: metrics.orbSize,
                        showListeningModeBadge: layout == .classic
                    )
                    .fixedSize()

                    recordingDetails(holdLabel: holdLabel, layout: layout)

                    HStack(spacing: 6) {
                        if layout != .minimal, !appState.settingsManager.primedLanguages.isEmpty {
                            BottomPillLanguageChip(
                                activeCode: appState.settingsManager.transcriptionLanguage,
                                tooltipEdge: .above,
                                compact: layout == .compact
                            ) {
                                _ = appState.cyclePrimedLanguage()
                            }
                            .fixedSize()
                        }

                        BottomPillElapsedTimerView(
                            coordinator: coordinator,
                            isLocked: isLocked,
                            isToggleMode: appState.settingsManager.hotkeyMode.normalized == .toggle
                        )
                        .frame(minWidth: (isLocked || appState.settingsManager.hotkeyMode.normalized == .toggle) ? 32 : 0, alignment: .trailing)
                    }
                }

            case .command(let stage):
                commandContent(stage)

            case .processing(_, let stage):
                HStack(spacing: metrics.rowSpacing) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text(stage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.84))
                        .lineLimit(1)
                    BottomPillProcessingProgressView(coordinator: coordinator)
                }

            case .done(let text):
                HStack(spacing: metrics.detailSpacing) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.82))
                    Text(text)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)
                }

            case .error:
                if let issue = issue(for: state) {
                    errorRow(issue, state: state)
                }

            default:
                EmptyView()
            }
            }
        }
    }

    // MARK: Glass layout

    /// What the Glass layout draws in its own row. Command replies, word
    /// prompts and model downloads keep their cards, on the glass. A problem
    /// keeps the pill's shape: a hazard in the right disc, its fix in a drop.
    enum GlassRowKind: Equatable, Sendable {
        case listening
        case working
        case done
        case issue
    }

    static func glassRowKind(
        for state: NotchOverlayState,
        activity: CommandAgentActivity?
    ) -> GlassRowKind? {
        switch state {
        case .recording, .command(.listening), .command(.awaitingFollowUp):
            return .listening
        case .processing, .command(.thinking):
            return .working
        case .done:
            return .done
        case .command(.result):
            if case .reply = activity { return nil }
            return .done
        case .error:
            return .issue
        case .idle, .notice, .hotMic:
            return nil
        }
    }

    /// True when the pill's content is one of the Glass layout's own rows
    /// (`glassContent`), the only content drawn in `GlassPillPalette` ink.
    static func drawsGlassRow(
        layout: BottomPillLayout,
        state: NotchOverlayState,
        activity: CommandAgentActivity?
    ) -> Bool {
        layout == .glass
            && NotchCoordinator.isDictationFlowState(state)
            && glassRowKind(for: state, activity: activity) != nil
    }

    /// The colours of a Glass row. Only `glassContent` and what it calls
    /// read this, and a Glass row is always on the glass the flag asks for.
    private var glassRowPalette: GlassPillPalette {
        .resolve(
            surfaceStyle: GlassPillFeatureFlag.surfaceStyle(settings: appState.settingsManager),
            colorScheme: systemColorScheme
        )
    }

    /// "Parakeet v3 · NVIDIA": the model's name, then who made it.
    static func glassModelTooltip(modelName: String?, vendor: SpeechModelVendor) -> String? {
        let name = trimmedNonEmpty(modelName)
        guard let maker = vendor.displayName else { return name }
        guard let name else { return maker }
        return name.localizedCaseInsensitiveContains(maker) ? name : "\(name) · \(maker)"
    }

    private func glassText(_ text: String, color: Color? = nil, maxWidth: CGFloat = 240) -> some View {
        BottomPillMaxWidthLayout(maxWidth: maxWidth) {
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(color ?? glassRowPalette.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func glassContent(for state: NotchOverlayState) -> some View {
        let activeModel = appState.modelRegistry.active
        let vendor = SpeechModelVendor.resolve(modelID: activeModel?.id)
        let modelTooltip = Self.glassModelTooltip(modelName: activeModel?.displayName, vendor: vendor)
        let gap = GlassPillMetrics.gap

        if case .command(.thinking(let status)) = state {
            // The agent is working now, not the speech model.
            HStack(spacing: gap) {
                GlassPillModelDisc(
                    mark: .symbol(GlassPillStateSlot.Glyph.command.symbolName),
                    accent: originalModeAccentColor(for: "command"),
                    isWorking: true
                )
                glassWorkingBars(accent: originalModeAccentColor(for: "command"))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status)
        } else {
            // One disc across listening, working, done and a problem, so the
            // maker's logo can turn into the Resonant mark and back in place.
            let isProcessing = if case .processing = state { true } else { false }
            HStack(spacing: gap) {
                glassModelDisc(vendor: vendor, label: modelTooltip, isWorking: isProcessing)

                switch state {
                case .recording(let mode, _, _):
                    glassListeningRow(mode: mode, status: nil, vendor: vendor)

                case .command(.listening):
                    glassListeningRow(mode: .command, status: nil, vendor: vendor)

                case .command(.awaitingFollowUp(_, _, let status)):
                    glassListeningRow(mode: .command, status: status, vendor: vendor)

                case .processing(_, let stage):
                    glassWorkingBars(accent: vendor.accent(for: glassRowPalette))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(stage)

                case .done(let text):
                    glassDoneRow(text: text, success: true)

                case .command(.result(let text, let success)):
                    glassDoneRow(text: text, success: success)

                case .error:
                    glassIssueRow(for: state)

                default:
                    EmptyView()
                }
            }
        }
    }

    // MARK: Glass problems

    /// The problem as the Glass pill tells it, with its default fix.
    private func glassIssue(for state: NotchOverlayState) -> GlassPillIssue? {
        guard case .error(let message, let subtype) = state else { return nil }
        return GlassPillIssue.make(
            message: message,
            subtype: subtype,
            offersRetry: appState.canRetryLastFailedDictation,
            download: currentDownloadState,
            mics: MicSwitcherPopoverController.shared.optionsProvider?() ?? []
        )
    }

    /// Changes whenever a new problem arrives in the Glass layout.
    private func glassIssueKey(for state: NotchOverlayState) -> String? {
        guard appState.settingsManager.bottomPillLayout == .glass,
              case .error(let message, let subtype) = state else { return nil }
        return "\(message)|\(String(describing: subtype))"
    }

    private func openGlassIssueIfNeeded(for state: NotchOverlayState) {
        guard glassIssueKey(for: state) != nil else { return }
        glassHover.reduceMotion = reduceMotion
        glassHover.open(.mic)
    }

    private func toggleGlassIssue() {
        glassHover.reduceMotion = reduceMotion
        if glassHover.isOpen, glassHover.zone == .mic {
            glassHover.close()
        } else {
            glassHover.open(.mic)
        }
    }

    private func performGlassFix(_ solution: GlassPillIssue.Solution, state: NotchOverlayState) {
        glassHover.close()
        switch solution.fix {
        case .retry:
            Task { await appState.retryLastFailedDictation() }
        case .standard:
            if case .error(let message, let subtype) = state {
                appState.performNotchIssueFix(message: message, subtype: subtype)
            }
        case .useMic(let id):
            if MicSwitcherPopoverController.shared.onSelect?(id) == true {
                coordinator.dismissErrorImmediately()
            }
        }
    }

    /// The pill as it always is, with no voice to draw and a hazard in the
    /// right disc. Exactly as wide as the listening pill.
    @ViewBuilder
    private func glassIssueRow(for state: NotchOverlayState) -> some View {
        let issue = glassIssue(for: state)
        GlassPillRestingBars()
        GlassPillIssueSlot(
            message: issue?.message ?? "Something went wrong",
            onHover: { hovering in glassHoverChanged(.mic, hovering) },
            onToggle: { toggleGlassIssue() }
        )
    }

    private func glassModelDisc(vendor: SpeechModelVendor, label: String?, isWorking: Bool = false) -> some View {
        // Ticks only while the model menu is out: its mark is then in
        // flight to or from its row, and the disc must not show a second.
        TimelineView(.animation(paused: glassHover.zone != .model)) { _ in
            GlassPillModelDisc(
                mark: .vendor(vendor),
                accent: vendor.accent(for: glassRowPalette),
                isWorking: isWorking,
                label: label,
                markOpacity: glassHover.sourceOpacity(for: .model),
                onHover: { hovering in glassHoverChanged(.model, hovering) }
            )
        }
        .glassPillZone(.model, in: Self.canvasSpace)
    }

    private func glassHoverChanged(_ zone: GlassPillZone, _ hovering: Bool) {
        glassHover.reduceMotion = reduceMotion
        glassHover.hover(zone, hovering)
    }

    /// What the menu that is out (or flowing back in) holds. Each part of
    /// the pill answers its own question: the logo, which model; the
    /// waveform, what you've said; the mic, which mic.
    private func glassMenuContent(for state: NotchOverlayState) -> GlassPillMenuContent? {
        guard appState.settingsManager.bottomPillLayout == .glass,
              let zone = glassHover.zone,
              let kind = Self.glassRowKind(for: state, activity: coordinator.commandAgentActivity) else { return nil }
        switch zone {
        case .model:
            let registry = appState.modelRegistry
            let options = GlassPillModelOption.listed(
                registry.all.map { (id: $0.id, name: $0.displayName, isDownloaded: $0.isDownloaded || !$0.requiresDownload) },
                activeID: registry.active?.id,
                vendor: { SpeechModelVendor.resolve(modelID: $0) }
            )
            return options.isEmpty ? nil : .models(options)

        case .mic:
            if kind == .issue { return glassIssue(for: state).map { .issue($0) } }
            guard kind == .listening else { return nil }
            let options = MicSwitcherPopoverController.shared.optionsProvider?() ?? []
            return options.isEmpty ? nil : .mics(options, pendingName: glassPendingMicName)

        case .waveform:
            guard kind == .listening else { return nil }
            if let live = Self.trimmedNonEmpty(coordinator.recordingLiveText) {
                let width = GlassPillMenuGeometry.width - 2 * GlassPillMenuContent.wordsInset
                return .words(
                    Self.visibleLiveText(live, maxWidth: width, maxLines: 2, font: GlassPillMenuContent.wordsFont),
                    isHint: false
                )
            }
            let mode: DictationMode = if case .recording(let mode, _, _) = state { mode } else { .command }
            let hold = Self.recordingHoldLabel(
                mode: mode,
                locked: coordinator.recordingLocked,
                hotkey: hotkey,
                hotkeyMode: appState.settingsManager.hotkeyMode,
                layout: .glass
            )
            return Self.trimmedNonEmpty(hold).map { .words($0, isHint: true) }
        }
    }

    private func glassMenuGeometry(_ content: GlassPillMenuContent?, pillSize: CGSize) -> GlassPillMenuGeometry? {
        guard let content, let zone = glassHover.zone else { return nil }
        var centred = false
        if case .issue = content { centred = true }
        return GlassPillMenuGeometry(zone: zone, pillSize: pillSize, menuSize: content.size, centred: centred)
    }

    private func glassMenuOverlay(_ content: GlassPillMenuContent, state: NotchOverlayState) -> some View {
        GeometryReader { proxy in
            if let geometry = glassMenuGeometry(content, pillSize: proxy.size) {
                let placement = GlassPillMenuPlacement(geometry)
                let isOpen = glassHover.isOpen
                let carriesSource = glassHover.zone.map(glassHover.carriesSource) ?? true
                let _ = glassHover.showing(content)
                TimelineView(.animation) { context in
                    let frame = glassHover.frame(toward: placement, at: context.date.timeIntervalSinceReferenceDate)
                    // The menu the drop is sliding away from dissolves out
                    // under the one it is sliding to.
                    if let outgoing = glassHover.outgoing, frame.outgoingOpacity > 0.001 {
                        GlassPillMenuHost(blob: frame.blob, opacity: frame.outgoingOpacity) {
                            GlassPillMenuView(content: outgoing)
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                    GlassPillMenuHost(blob: frame.blob, opacity: frame.contentOpacity, carriesSource: carriesSource) {
                        GlassPillMenuView(
                            content: content,
                            onPickModel: { option in
                                // Picked: the menu flows back into the pill.
                                if option.isActive {
                                    glassHover.close()
                                    return
                                }
                                guard !appState.modelRegistry.isDownloading else { return }
                                appState.modelRegistry.select(id: option.id, persistSelection: true)
                                glassHover.close()
                            },
                            onPickMic: { option in
                                guard case .mics(let options, _) = content else { return }
                                if option.isSelected {
                                    glassHover.close()
                                    return
                                }
                                guard MicSwitcherPopoverController.shared.onSelect?(option.id) == true else { return }
                                glassPendingMicName = MicSwitcherPolicy.pendingName(
                                    picking: option,
                                    options: options,
                                    recordingName: coordinator.recordingMicInfo?.name
                                )
                                glassHover.close()
                            },
                            onFix: { solution in performGlassFix(solution, state: state) }
                        )
                    }
                }
                .allowsHitTesting(isOpen)

                // Where the menu rests: what counts as "over the menu", for
                // keeping it open and for the panel's own pointer tracking.
                let rect = geometry.menuRect
                Color.clear
                    .frame(width: rect.width, height: rect.height + GlassPillMenuGeometry.gap)
                    .overlay {
                        AlwaysActiveHoverOverlay { hovering, _ in glassHover.hoverMenu(hovering) }
                    }
                    .background {
                        GeometryReader { menuProxy in
                            let frame = isOpen ? menuProxy.frame(in: .named(Self.canvasSpace)) : .zero
                            Color.clear
                                .preference(key: BottomPillFramePreferenceKey.self, value: frame)
                                .preference(key: GlassPillPointerMapKey.self, value: GlassPillPointerMap(menu: frame))
                        }
                    }
                    .offset(x: rect.minX, y: rect.minY)
                    .allowsHitTesting(false)
            }
        }
    }

    private func glassWorkingBars(accent: Color) -> some View {
        GlassPillWaveform(mode: .working, accent: accent)
            .frame(width: GlassPillMetrics.workingWaveformWidth, alignment: .leading)
            .clipped()
            .mask {
                LinearGradient(
                    stops: [.init(color: .black, location: 0.55), .init(color: .clear, location: 1)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            }
            .padding(.trailing, GlassPillMetrics.workingTrailingPadding)
    }

    @ViewBuilder
    private func glassListeningRow(
        mode: DictationMode,
        status: String?,
        vendor: SpeechModelVendor
    ) -> some View {
        let isLocked = coordinator.recordingLocked
        let hint = Self.trimmedNonEmpty(coordinator.recordingHint)
        let glyph: GlassPillStateSlot.Glyph = if isLocked {
            .lock
        } else {
            switch mode {
            case .dictation: .mic
            case .memo: .memo
            case .command: .command
            }
        }
        // The mic menu carries a mic up to its row. When the pill shows
        // another glyph there (the lock, a mode), the pill keeps it.
        let _ = {
            if glyph == .mic {
                glassHover.keepsOwnGlyph.remove(.mic)
            } else {
                glassHover.keepsOwnGlyph.insert(.mic)
            }
        }()
        // A warning takes the waveform's place: there is no voice to draw.
        Group {
            if let hint {
                glassText(hint, color: glassRowPalette.warning)
            } else if let status = Self.trimmedNonEmpty(status) {
                glassText(status)
            } else {
                GlassPillWaveform(
                    mode: .live,
                    accent: vendor.accent(for: glassRowPalette),
                    level: { [coordinator] in Double(coordinator.audioLevel) }
                )
                .frame(width: GlassPillMetrics.waveformWidth)
            }
        }
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in glassHoverChanged(.waveform, hovering) }
        }
        .glassPillZone(.waveform, in: Self.canvasSpace)

        BottomPillElapsedTimerView(
            coordinator: coordinator,
            isLocked: isLocked,
            isToggleMode: appState.settingsManager.hotkeyMode.normalized == .toggle
        )
        .fixedSize()

        TimelineView(.animation(paused: glassHover.zone != .mic)) { _ in
            GlassPillRecordingSlot(
                coordinator: coordinator,
                glyph: glyph,
                hasProblem: hint != nil,
                glyphOpacity: glassHover.sourceOpacity(for: .mic),
                onHover: { hovering in glassHoverChanged(.mic, hovering) },
                onOpenMenu: {
                    glassHover.reduceMotion = reduceMotion
                    glassHover.open(.mic)
                }
            )
        }
        .glassPillZone(.mic, in: Self.canvasSpace)
    }

    @ViewBuilder
    private func glassDoneRow(text: String, success: Bool) -> some View {
        if let text = Self.trimmedNonEmpty(text) {
            glassText(text, maxWidth: success ? 240 : 340)
        }
        GlassPillStateSlot(glyph: success ? .check : .warning)
    }

    @ViewBuilder
    private func commandContent(_ stage: NotchOverlayState.CommandStage) -> some View {
        let layout = appState.settingsManager.bottomPillLayout
        let metrics = Self.metrics(for: layout)
        switch stage {
        case .listening:
            let holdLabel = NotchCoordinator.recordingHoldLabel(
                mode: .command,
                locked: false,
                hotkey: hotkey,
                hotkeyMode: appState.settingsManager.hotkeyMode
            ) ?? "Command"
            HStack(alignment: .center, spacing: metrics.rowSpacing) {
                BottomPillOrbView(
                    coordinator: coordinator,
                    mode: "command",
                    customHue: appState.settingsManager.dictationOrbHue,
                    isLocked: false,
                    reactive: true,
                    size: metrics.orbSize
                )
                .fixedSize()
                switch layout {
                case .classic:
                    BottomPillTextColumnLayout(spacing: 5, maxWidth: metrics.liveTextMaxWidth) {
                        RecordingMetaLine(
                            hold: holdLabel,
                            hotkey: hotkey,
                            micInfo: coordinator.recordingMicInfo,
                            isAudioSilent: coordinator.isAudioInputSilent,
                            tooltipEdge: .above,
                            micDisplay: .name
                        )
                        .layoutValue(key: BottomPillFlexibleMetaRowKey.self, value: true)
                    }
                case .compact:
                    HStack(alignment: .center, spacing: metrics.detailSpacing) {
                        RecordingMetaLine(hold: holdLabel, hotkey: hotkey, expandsWidth: false)
                            .fixedSize(horizontal: true, vertical: false)
                        if let micInfo = coordinator.recordingMicInfo {
                            RecordingMicChip(
                                info: micInfo,
                                isAudioSilent: coordinator.isAudioInputSilent,
                                tooltipEdge: .above,
                                display: .glyphUnlessProblem,
                                hasProblem: micInfo.isFallback
                            )
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                case .minimal, .glass:
                    if let micInfo = coordinator.recordingMicInfo {
                        RecordingMicChip(
                            info: micInfo,
                            isAudioSilent: coordinator.isAudioInputSilent,
                            tooltipEdge: .above,
                            display: .glyph
                        )
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }

        case .awaitingFollowUp(_, _, let status):
            HStack(alignment: .center, spacing: metrics.rowSpacing) {
                BottomPillOrbView(
                    coordinator: coordinator,
                    mode: "command",
                    customHue: appState.settingsManager.dictationOrbHue,
                    isLocked: false,
                    reactive: true,
                    size: metrics.orbSize
                )
                .fixedSize()
                switch layout {
                case .classic:
                    BottomPillTextColumnLayout(spacing: 5, maxWidth: metrics.liveTextMaxWidth) {
                        Text(status)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        RecordingMetaLine(
                            hold: "Command · listening",
                            hotkey: hotkey,
                            micInfo: coordinator.recordingMicInfo,
                            isAudioSilent: coordinator.isAudioInputSilent,
                            tooltipEdge: .above
                        )
                        .layoutValue(key: BottomPillFlexibleMetaRowKey.self, value: true)
                    }
                case .compact, .minimal, .glass:
                    // The follow-up question is the point, so it stays in
                    // every layout; on one row.
                    BottomPillMaxWidthLayout(maxWidth: metrics.liveTextMaxWidth) {
                        Text(status)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .lineLimit(1)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let micInfo = coordinator.recordingMicInfo {
                        RecordingMicChip(
                            info: micInfo,
                            isAudioSilent: coordinator.isAudioInputSilent,
                            tooltipEdge: .above,
                            display: layout == .compact ? .glyphUnlessProblem : .glyph,
                            hasProblem: micInfo.isFallback
                        )
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }

        case .thinking(let status):
            if case .thinking(let agentName, _, let note, let stepCount, _) = coordinator.commandAgentActivity {
                if layout == .minimal {
                    HStack(alignment: .center, spacing: metrics.detailSpacing) {
                        BottomPillOrbView(
                            coordinator: coordinator,
                            mode: "command",
                            customHue: appState.settingsManager.dictationOrbHue,
                            isLocked: false,
                            reactive: false,
                            size: metrics.orbSize
                        )
                        .fixedSize()
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    }
                } else {
                    HStack(alignment: .center, spacing: metrics.detailSpacing) {
                        BottomPillOrbView(
                            coordinator: coordinator,
                            mode: "command",
                            customHue: appState.settingsManager.dictationOrbHue,
                            isLocked: false,
                            reactive: false,
                            size: metrics.orbSize
                        )
                        .fixedSize()
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text(agentName)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.12), in: Capsule())
                            .fixedSize()
                        Text(stepCount > 1 ? "\(note) · Step \(stepCount)" : note)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if coordinator.onCancelCommandRun != nil {
                            let cancelSize: CGFloat = layout == .classic ? 20 : 18
                            Button {
                                coordinator.onCancelCommandRun?()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: layout == .classic ? 10 : 9, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.65))
                                    .frame(width: cancelSize, height: cancelSize)
                                    .background(Color.white.opacity(0.08), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .overlay {
                                InstantPillTooltip(title: "Cancel command run", edge: .above)
                            }
                        }
                    }
                }
            } else {
                HStack(alignment: .center, spacing: metrics.rowSpacing) {
                    BottomPillOrbView(
                        coordinator: coordinator,
                        mode: "command",
                        customHue: appState.settingsManager.dictationOrbHue,
                        isLocked: false,
                        reactive: false,
                        size: metrics.orbSize
                    )
                    .fixedSize()
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text(status)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.86))
                        .lineLimit(1)
                }
            }

        case .result(let text, let success):
            if case .reply(let agentName, _, let replyText, let itemId, let replySuccess, let isLong) = coordinator.commandAgentActivity {
                CommandReplyPillCard(
                    agentName: agentName,
                    replyText: replyText,
                    success: replySuccess,
                    isLong: isLong,
                    onCopy: { coordinator.onCopyCommandReply?() },
                    onPaste: { coordinator.onPasteCommandReply?() },
                    onOpen: { coordinator.onOpenCommandReply?(itemId) },
                    onDismiss: { coordinator.onDismissCommandReply?() },
                    onHoverChange: { hovered in coordinator.setCommandReplyHovered(hovered) }
                )
            } else {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: success ? "checkmark" : "exclamationmark.triangle.fill")
                        .font(.system(size: success ? 10 : 12, weight: .bold))
                        .foregroundStyle(success ? Color.white.opacity(0.85) : Color.orange.opacity(0.95))
                        .fixedSize()
                    BottomPillMaxWidthLayout(maxWidth: 420) {
                        Text(text)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    /// A model download reads as the pill it interrupts: a progress ring where
    /// the orb sits, the status on one row, the percentage in the timer's slot.
    private func modelDownloadContent(
        _ download: BottomPillModelDownloadState,
        showWaitHint: Bool
    ) -> some View {
        let metrics = Self.metrics(for: appState.settingsManager.bottomPillLayout)
        let caption = showWaitHint ? "Wait for setup to finish to dictate" : download.detailText
        return HStack(alignment: .center, spacing: metrics.rowSpacing) {
            BottomPillTransferRing(progress: download.progress, size: metrics.orbSize)
                .fixedSize()
            BottomPillMaxWidthLayout(maxWidth: metrics.liveTextMaxWidth) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(download.statusText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let caption {
                        Text(caption)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.60))
                            .lineLimit(1)
                    }
                }
            }
            if let progress = download.progress {
                Text("\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.60))
                    // Wide enough for "100%", so the pill keeps its width as digits change.
                    .frame(minWidth: 30, alignment: .trailing)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: progress)
            }
        }
        // Hugs its content; in Classic it still starts at the pill's leading edge.
        .frame(
            minWidth: max(0, metrics.minWidth - metrics.leadingPadding - metrics.trailingPadding),
            alignment: .leading
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(download.statusText)
        .accessibilityValue(Self.modelDownloadAccessibilityValue(progress: download.progress, caption: caption))
    }

    nonisolated static func modelDownloadAccessibilityValue(progress: Double?, caption: String?) -> String {
        let percent = progress.map { "\(Int((min(max($0, 0), 1) * 100).rounded())) percent" }
        return [percent, caption].compactMap { $0 }.joined(separator: ", ")
    }

    private func errorRow(_ issue: NotchIssuePresentation, state: NotchOverlayState) -> some View {
        HStack(spacing: 10) {
            Image(systemName: issue.icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(issue.tint)
                .fixedSize()
            BottomPillMaxWidthLayout(maxWidth: 340) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(issue.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let detail = issue.detail {
                        Text(detail)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.66))
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let action = issue.actionLabel {
                Button(action) {
                    if issue.performsRetry {
                        Task { await appState.retryLastFailedDictation() }
                    } else if case .error(let message, let subtype) = state {
                        appState.performNotchIssueFix(message: message, subtype: subtype)
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.14))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.5)
                )
                .fixedSize()
                .clickableCursor()
            }
        }
    }
}

private struct BottomPillFlexibleMetaRowKey: LayoutValueKey {
    static let defaultValue = false
}

/// Sizes the bottom pill to its content's natural width clamped to `[minWidth, maxWidth]`,
/// always proposing a finite width cap so multi-line text wraps and expands vertically
/// instead of measuring as a single unwrapped line under `fixedSize(horizontal: true)`.
private struct BottomPillFrameLayout: Layout {
    let minWidth: CGFloat
    let maxWidth: CGFloat
    var fixedWidth: CGFloat? = nil
    var fixedHeight: CGFloat? = nil

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        if let fixedWidth, let fixedHeight {
            let cap = proposal.width.map { min($0, fixedWidth) } ?? fixedWidth
            return CGSize(width: cap, height: fixedHeight)
        }
        let proposedCap = proposal.width.map { min($0, maxWidth) } ?? maxWidth
        let cap = max(minWidth, proposedCap)
        let fitted = subview.sizeThatFits(ProposedViewSize(width: cap, height: nil))
        let width = min(max(fitted.width, minWidth), cap)
        if abs(width - fitted.width) > 0.5 {
            let finalSize = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            return CGSize(width: width, height: finalSize.height)
        }
        return CGSize(width: width, height: fitted.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: CGPoint(x: bounds.midX, y: bounds.midY),
            anchor: .center,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

private struct BottomPillLanguageChip: View {
    let activeCode: String
    let tooltipEdge: FloatingTooltipEdge
    var compact: Bool = false
    let onCycle: () -> Void

    @State private var isHovered = false
    @State private var anchorScreenRect: CGRect = .zero
    @State private var hoverToken = UUID()

    private var badgeText: String {
        let trimmed = activeCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "auto" {
            return "AUTO"
        }
        let base = trimmed.split(separator: "-").first.map(String.init) ?? trimmed
        return base.uppercased()
    }

    private var fullLanguageName: String {
        let trimmed = activeCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "auto" {
            return "Auto-detect"
        }
        let base = trimmed.split(separator: "-").first.map(String.init) ?? trimmed
        return Locale(identifier: "en_US_POSIX").localizedString(forLanguageCode: base)
            ?? Locale.current.localizedString(forLanguageCode: base)
            ?? base.uppercased()
    }

    var body: some View {
        Button(action: onCycle) {
            Text(badgeText)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.86))
                .frame(width: compact ? 32 : 34, height: compact ? 20 : 22)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(isHovered ? 0.16 : 0.08))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(isHovered ? 0.28 : 0.14), lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .overlay {
            AlwaysActiveHoverOverlay { hovering, screenRect in
                if hovering {
                    anchorScreenRect = screenRect
                }
                isHovered = hovering
                if hovering {
                    FloatingTooltipPresenter.shared.show(
                        title: "Language: \(fullLanguageName)",
                        subtitle: "Click to switch for this dictation",
                        isFallback: false,
                        anchorScreenRect: anchorScreenRect,
                        preferredEdge: tooltipEdge,
                        token: hoverToken
                    )
                } else {
                    FloatingTooltipPresenter.shared.hide(token: hoverToken)
                }
            }
        }
        .accessibilityLabel("Dictation language: \(fullLanguageName)")
        .onChange(of: activeCode) { _, _ in
            if isHovered, !anchorScreenRect.isEmpty {
                FloatingTooltipPresenter.shared.show(
                    title: "Language: \(fullLanguageName)",
                    subtitle: "Click to switch for this dictation",
                    isFallback: false,
                    anchorScreenRect: anchorScreenRect,
                    preferredEdge: tooltipEdge,
                    token: hoverToken
                )
            }
        }
        .onDisappear {
            isHovered = false
            FloatingTooltipPresenter.shared.hide(token: hoverToken)
        }
    }
}

/// True max-width wrapper: hugs content narrower than `maxWidth`, and proposes a finite
/// `min(proposal.width, maxWidth)` when wider so text wraps or truncates without bloating.
private struct BottomPillMaxWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let cap = proposal.width.map { min($0, maxWidth) } ?? maxWidth
        guard cap > 0 else { return .zero }
        let fitted = subview.sizeThatFits(ProposedViewSize(width: cap, height: proposal.height))
        return CGSize(width: min(fitted.width, cap), height: fitted.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

/// Vertical stack for Classic rows: text/hint rows measure at a finite capped width so
/// multi-line text gets its true wrapped height, while the trailing metadata row
/// (`RecordingMetaLine`) contributes its compact natural width during sizing and stretches
/// across the full column width when placed.
private struct BottomPillTextColumnLayout: Layout {
    let spacing: CGFloat
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let availableWidth = proposal.width.map { min($0, maxWidth) } ?? maxWidth
        guard availableWidth > 0 else { return .zero }

        var columnWidth: CGFloat = 0
        var totalHeight: CGFloat = 0

        for (index, subview) in subviews.enumerated() {
            let size: CGSize
            if subview[BottomPillFlexibleMetaRowKey.self] {
                let natural = subview.sizeThatFits(.unspecified)
                if natural.width > availableWidth {
                    size = subview.sizeThatFits(ProposedViewSize(width: availableWidth, height: nil))
                } else {
                    size = natural
                }
            } else {
                size = subview.sizeThatFits(ProposedViewSize(width: availableWidth, height: nil))
            }
            columnWidth = max(columnWidth, min(size.width, availableWidth))
            totalHeight += size.height
            if index > 0 {
                totalHeight += spacing
            }
        }

        return CGSize(width: columnWidth, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let rowWidth = min(bounds.width, maxWidth)
        var y = bounds.minY

        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(ProposedViewSize(width: rowWidth, height: nil))
            subview.place(
                at: CGPoint(x: bounds.minX, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: rowWidth, height: size.height)
            )
            y += size.height
            if index < subviews.count - 1 {
                y += spacing
            }
        }
    }
}

private struct CommandMinimalThinkingChip: View {
    let agentName: String
    let note: String
    let stepCount: Int
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(agentName)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white.opacity(0.88))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.white.opacity(0.12), in: Capsule())
            Text(stepCount > 1 ? "\(note) · \(stepCount)" : note)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 18, height: 18)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .overlay {
                InstantPillTooltip(title: "Cancel agent run", edge: .above)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background {
            ZStack {
                DarkHudMaterialBackground(cornerRadius: 999)
                Color.black.opacity(0.42)
            }
            .clipShape(Capsule())
        }
        .overlay {
            Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
        }
        .frame(maxWidth: 360)
    }
}

private struct CommandReplyPillCard: View {
    let agentName: String
    let replyText: String
    let success: Bool
    let isLong: Bool
    let onCopy: () -> Void
    let onPaste: () -> Void
    let onOpen: () -> Void
    let onDismiss: () -> Void
    let onHoverChange: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(agentName)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(success ? .white : Color.orange.opacity(0.95))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        (success ? Color.white.opacity(0.12) : Color.orange.opacity(0.18)),
                        in: Capsule()
                    )
                Text(success ? "Replied" : "Error")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.66))
                Spacer(minLength: 8)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 22, height: 22)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .overlay {
                    InstantPillTooltip(title: "Dismiss", edge: .above)
                }
            }

            if isLong {
                ScrollView {
                    Text(replyText)
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxHeight: 92)
            } else {
                Text(replyText)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 6) {
                Spacer(minLength: 0)
                if success {
                    Button("Copy", action: onCopy)
                        .buttonStyle(CommandCardButtonStyle(prominent: false))
                    Button("Paste", action: onPaste)
                        .buttonStyle(CommandCardButtonStyle(prominent: false))
                }
                Button("Open in Resonant", action: onOpen)
                    .buttonStyle(CommandCardButtonStyle(prominent: isLong))
            }
        }
        .frame(width: 440)
        .onHover(perform: onHoverChange)
    }
}

/// Immediate custom-window tooltip for bottom-pill controls (CLAUDE.md: zero delay).
struct InstantPillTooltip: View {
    let title: String
    var edge: FloatingTooltipEdge = .above

    @State private var token = UUID()

    var body: some View {
        AlwaysActiveHoverOverlay { hovering, screenRect in
            if hovering, !screenRect.isEmpty {
                FloatingTooltipPresenter.shared.show(
                    title: title,
                    subtitle: nil,
                    isFallback: false,
                    anchorScreenRect: screenRect,
                    preferredEdge: edge,
                    token: token
                )
            } else {
                FloatingTooltipPresenter.shared.hide(token: token)
            }
        }
        .onDisappear {
            FloatingTooltipPresenter.shared.hide(token: token)
        }
    }
}

private struct CommandCardButtonStyle: ButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(prominent ? Color.black.opacity(0.9) : Color.white.opacity(0.88))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                prominent
                    ? Color.white.opacity(configuration.isPressed ? 0.85 : 0.96)
                    : Color.white.opacity(configuration.isPressed ? 0.16 : 0.09),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
    }
}
