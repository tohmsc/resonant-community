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
    }

    override func mouseExited(with event: NSEvent) {
        reportPointerInside(false, force: true)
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

        let mouseInWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let mouseInView = convert(mouseInWindow, from: nil)
        let inside = trackingRect.contains(mouseInView)
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways]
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

    nonisolated static var panelWindowLevel: NSWindow.Level {
        IndicatorOverlayWindowSupport.panelWindowLevel
    }
    nonisolated static let shadowBottomPadding: CGFloat = 34
    nonisolated static let shadowBleed: CGFloat = 32
    nonisolated static let shadowRadius: CGFloat = 8
    nonisolated static let shadowOffsetY: CGFloat = 3
    nonisolated static let insertionOffsetY: CGFloat = 6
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
        container.onPointerInsideChange = { [weak self] inside in
            self?.syncIgnoresMouseEvents(pointerInside: inside)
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
                let delayMs = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 180 : 220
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
        return (CGRect(x: visibleFrame.midX - 120, y: origin.y + Self.shadowBottomPadding, width: 240, height: 40), .above)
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

    private func handlePointerMoved() {
        guard let panel, let containerView, let window = containerView.window else { return }
        if appState.settingsManager.pinnedDisplayId == nil {
            let pointerScreen = NSScreen.screens.first(where: {
                NSMouseInRect(NSEvent.mouseLocation, $0.frame, false)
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
            && window.convertToScreen(containerView.convert(localRect, to: nil)).contains(NSEvent.mouseLocation)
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
        let next = nextValue()
        if !next.isEmpty {
            value = next
        }
    }
}

private struct BottomPillOrbView: View {
    let coordinator: NotchCoordinator
    let mode: String
    let customHue: Double
    let isLocked: Bool
    let reactive: Bool

    var body: some View {
        let level = reactive ? CGFloat(coordinator.audioLevel) : 0.12
        let isDimmed = reactive ? coordinator.isAudioInputSilent : false

        ZStack(alignment: .bottomTrailing) {
            OriginalOrbView(
                mode: mode,
                reactiveLevel: level,
                expression: nil,
                customHue: customHue,
                isDimmed: isDimmed
            )
            .frame(width: 20, height: 20)

            Group {
                if isLocked {
                    OriginalRecordingLockBadge()
                } else if originalModeTheme(for: mode) != nil {
                    OriginalModeIconBadge(mode: mode)
                }
            }
            .offset(x: 1, y: 1)
        }
    }
}

private struct BottomPillElapsedTimerView: View {
    let coordinator: NotchCoordinator
    let isLocked: Bool
    let isToggleMode: Bool

    var body: some View {
        let elapsed = coordinator.recordingElapsed
        if (isLocked || isToggleMode) && elapsed >= 1 {
            Text(formatElapsed(elapsed))
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.48))
        }
    }

    private func formatElapsed(_ timeInterval: TimeInterval) -> String {
        let totalSeconds = max(0, Int(timeInterval.rounded(.down)))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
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

    let coordinator: NotchCoordinator
    /// Renders regardless of the setting (snapshots and previews).
    var alwaysShow = false
    var presentation: BottomPillPresentationModel? = nil
    var onPillFrameChange: (CGRect) -> Void = { _ in }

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
        let activeDownloadState: BottomPillModelDownloadState? = presentation != nil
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
                    .combined(with: .scale(scale: 0.92, anchor: .bottom))
                    .combined(with: .offset(y: BottomDictationPillController.insertionOffsetY)),
                removal: .opacity
                    .combined(with: .scale(scale: 0.96, anchor: .bottom))
            )
        let visibilityAnimation: Animation = isVisible
            ? (reduceMotion ? .easeOut(duration: 0.18) : .spring(response: 0.30, dampingFraction: 0.86, blendDuration: 0))
            : (reduceMotion ? .easeOut(duration: 0.16) : .easeOut(duration: 0.2))

        let metrics = Self.metrics(for: appState.settingsManager.bottomPillLayout)

        VStack {
            Spacer(minLength: 0)
            if isVisible {
                VStack(spacing: 8) {
                    if case .command(.thinking) = activeState,
                       appState.settingsManager.bottomPillLayout == .minimal,
                       case .thinking(let agentName, _, let note, let stepCount, _) = coordinator.commandAgentActivity {
                        CommandMinimalThinkingChip(
                            agentName: agentName,
                            note: note,
                            stepCount: stepCount,
                            onCancel: { coordinator.onCancelCommandRun?() }
                        )
                    }

                    BottomPillFrameLayout(minWidth: metrics.minWidth, maxWidth: 520) {
                        content(
                            for: activeState,
                            learningPrompt: activeLearningPrompt,
                            learningCountdown: activeLearningCountdown,
                            isLearningHovered: activeLearningHovered,
                            downloadState: activeDownloadState
                        )
                        .padding(.horizontal, metrics.horizontalPadding)
                        .padding(.vertical, metrics.verticalPadding)
                    }
                    .background {
                        let pillShape = RoundedRectangle(cornerRadius: 18, style: .continuous)
                        let bleed = BottomDictationPillController.shadowBleed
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
                        .allowsHitTesting(false)
                    }
                    .background {
                        ZStack {
                            DarkHudMaterialBackground(cornerRadius: 18)
                            Color.black.opacity(0.42)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(
                                pillBorderColor(for: activeState, learningPrompt: activeLearningPrompt),
                                lineWidth: 0.5
                            )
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
                .environment(\.colorScheme, .dark)
                .transition(pillTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, BottomDictationPillController.shadowBottomPadding)
        .coordinateSpace(.named("bottomPillCanvas"))
        .animation(visibilityAnimation, value: isVisible)
        .animation(
            reduceMotion ? .easeOut(duration: 0.14) : .spring(response: 0.28, dampingFraction: 0.88, blendDuration: 0),
            value: layoutAnimationKey(
                for: activeState,
                learningPrompt: activeLearningPrompt,
                downloadState: activeDownloadState
            )
        )
        .onPreferenceChange(BottomPillFramePreferenceKey.self) { frame in
            onPillFrameChange(frame)
        }
        .onChange(of: isVisible) { _, visible in
            if !visible {
                onPillFrameChange(.zero)
            }
        }
    }

    struct LayoutMetrics: Equatable, Sendable {
        let horizontalPadding: CGFloat
        let verticalPadding: CGFloat
        /// A floor so the pill doesn't jump in width between recording,
        /// transcribing and done.
        let minWidth: CGFloat
        /// Longest the live words may run in a one-row layout.
        let liveTextMaxWidth: CGFloat
    }

    nonisolated static func metrics(for layout: BottomPillLayout) -> LayoutMetrics {
        switch layout {
        case .classic:
            LayoutMetrics(horizontalPadding: 14, verticalPadding: 10, minWidth: 300, liveTextMaxWidth: 420)
        case .compact:
            LayoutMetrics(horizontalPadding: 12, verticalPadding: 8, minWidth: 220, liveTextMaxWidth: 280)
        case .minimal:
            LayoutMetrics(horizontalPadding: 10, verticalPadding: 7, minWidth: 0, liveTextMaxWidth: 240)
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
            BottomPillTextColumnLayout(spacing: 5, maxWidth: metrics.liveTextMaxWidth) {
                if let live {
                    let displayLive = Self.visibleLiveText(
                        live,
                        maxWidth: metrics.liveTextMaxWidth - 8,
                        maxLines: 2
                    )
                    Text(displayLive)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                } else if hint == nil, let selection {
                    selectionLabel(selection, lineLimit: 1)
                }
                if let hint {
                    hintLabel(hint, lineLimit: 2)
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

        case .compact:
            HStack(alignment: .center, spacing: 8) {
                if let hint {
                    BottomPillMaxWidthLayout(maxWidth: metrics.liveTextMaxWidth) {
                        hintLabel(hint, lineLimit: 1)
                    }
                } else if let live {
                    BottomPillMaxWidthLayout(maxWidth: metrics.liveTextMaxWidth) {
                        Text(live)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .lineLimit(1)
                            .truncationMode(.head)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if let selection {
                    BottomPillMaxWidthLayout(maxWidth: metrics.liveTextMaxWidth) {
                        selectionLabel(selection, lineLimit: 1)
                    }
                } else {
                    RecordingMetaLine(hold: holdLabel, hotkey: hotkey, expandsWidth: false)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if let micInfo = coordinator.recordingMicInfo {
                    RecordingMicChip(
                        info: micInfo,
                        isAudioSilent: coordinator.isAudioInputSilent,
                        tooltipEdge: .above,
                        display: .revealThenCollapse
                    )
                    .fixedSize(horizontal: true, vertical: false)
                }
            }

        case .minimal:
            HStack(alignment: .center, spacing: 8) {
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
        case .recording(let mode, _, _): return "recording:\(mode.rawValue)"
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
        } else if case .error(_, subtype: .model) = state, let downloadState {
            modelDownloadContent(downloadState, showWaitHint: true)
        } else {
            switch state {
            case .recording(let mode, _, _):
                let visualMode = orbMode(for: mode)
                let isLocked = coordinator.recordingLocked
                let holdLabel = NotchCoordinator.recordingHoldLabel(
                    mode: mode,
                    locked: isLocked,
                    hotkey: hotkey,
                    hotkeyMode: appState.settingsManager.hotkeyMode
                ) ?? ""

                HStack(alignment: .center, spacing: 10) {
                    BottomPillOrbView(
                        coordinator: coordinator,
                        mode: visualMode,
                        customHue: appState.settingsManager.dictationOrbHue,
                        isLocked: isLocked,
                        reactive: true
                    )
                    .fixedSize()

                    recordingDetails(holdLabel: holdLabel, layout: appState.settingsManager.bottomPillLayout)

                    BottomPillElapsedTimerView(
                        coordinator: coordinator,
                        isLocked: isLocked,
                        isToggleMode: appState.settingsManager.hotkeyMode.normalized == .toggle
                    )
                    .fixedSize()
                }

            case .command(let stage):
                commandContent(stage)

            case .processing(_, let stage):
                HStack(spacing: 10) {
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
                HStack(spacing: 8) {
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

    @ViewBuilder
    private func commandContent(_ stage: NotchOverlayState.CommandStage) -> some View {
        switch stage {
        case .listening:
            let layout = appState.settingsManager.bottomPillLayout
            let holdLabel = NotchCoordinator.recordingHoldLabel(
                mode: .command,
                locked: false,
                hotkey: hotkey,
                hotkeyMode: appState.settingsManager.hotkeyMode
            ) ?? "Command"
            HStack(alignment: .center, spacing: 10) {
                BottomPillOrbView(
                    coordinator: coordinator,
                    mode: "command",
                    customHue: appState.settingsManager.dictationOrbHue,
                    isLocked: false,
                    reactive: true
                )
                .fixedSize()
                switch layout {
                case .classic, .compact:
                    BottomPillTextColumnLayout(spacing: 5, maxWidth: Self.metrics(for: layout).liveTextMaxWidth) {
                        RecordingMetaLine(
                            hold: holdLabel,
                            hotkey: hotkey,
                            micInfo: coordinator.recordingMicInfo,
                            isAudioSilent: coordinator.isAudioInputSilent,
                            tooltipEdge: .above,
                            micDisplay: layout == .classic ? .name : .revealThenCollapse
                        )
                        .layoutValue(key: BottomPillFlexibleMetaRowKey.self, value: true)
                    }
                case .minimal:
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
            let layout = appState.settingsManager.bottomPillLayout
            let metrics = Self.metrics(for: layout)
            HStack(alignment: .center, spacing: 10) {
                BottomPillOrbView(
                    coordinator: coordinator,
                    mode: "command",
                    customHue: appState.settingsManager.dictationOrbHue,
                    isLocked: false,
                    reactive: true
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
                case .compact, .minimal:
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
                            display: layout == .compact ? .revealThenCollapse : .glyph
                        )
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }

        case .thinking(let status):
            let layout = appState.settingsManager.bottomPillLayout
            if case .thinking(let agentName, _, let note, let stepCount, _) = coordinator.commandAgentActivity {
                if layout == .minimal {
                    HStack(alignment: .center, spacing: 8) {
                        BottomPillOrbView(
                            coordinator: coordinator,
                            mode: "command",
                            customHue: appState.settingsManager.dictationOrbHue,
                            isLocked: false,
                            reactive: false
                        )
                        .fixedSize()
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    }
                } else {
                    HStack(alignment: .center, spacing: 8) {
                        BottomPillOrbView(
                            coordinator: coordinator,
                            mode: "command",
                            customHue: appState.settingsManager.dictationOrbHue,
                            isLocked: false,
                            reactive: false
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
                            Button {
                                coordinator.onCancelCommandRun?()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.65))
                                    .frame(width: 20, height: 20)
                                    .background(Color.white.opacity(0.08), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .help("Cancel command run")
                        }
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 10) {
                    BottomPillOrbView(
                        coordinator: coordinator,
                        mode: "command",
                        customHue: appState.settingsManager.dictationOrbHue,
                        isLocked: false,
                        reactive: false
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

    private func modelDownloadContent(
        _ download: BottomPillModelDownloadState,
        showWaitHint: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if download.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.88))
                        .symbolEffect(.pulse, isActive: !reduceMotion)
                }
                Text(download.statusText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.90))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let progress = download.progress {
                    Text("\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.62))
                }
            }
            if let progress = download.progress {
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.14))
                    .frame(height: 3)
                    .overlay(alignment: .leading) {
                        GeometryReader { geo in
                            Capsule(style: .continuous)
                                .fill(Color.white.opacity(0.84))
                                .frame(width: max(3, geo.size.width * CGFloat(min(max(progress, 0), 1))))
                        }
                    }
                    .clipShape(Capsule(style: .continuous))
            }
            if let caption = showWaitHint
                ? "Wait for setup to finish to dictate"
                : download.detailText {
                Text(caption)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.60))
                    .lineLimit(1)
            }
        }
        .frame(minWidth: 220, maxWidth: 300)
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

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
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
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(.white.opacity(0.88))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.white.opacity(0.12), in: Capsule())
            Text(stepCount > 1 ? "\(note) · \(stepCount)" : note)
                .font(.system(size: 11.5, weight: .medium))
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
            .help("Cancel agent run")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background {
            ZStack {
                DarkHudMaterialBackground(cornerRadius: 999)
                Color.black.opacity(0.55)
            }
            .clipShape(Capsule())
        }
        .overlay {
            Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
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
                .help("Dismiss")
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
        .frame(width: min(440, 440))
        .onHover(perform: onHoverChange)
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
