import AppKit
import Observation
import QuartzCore
import SwiftUI

/// Sits above the SwiftUI host and takes the Glass Orb's drag, click and
/// hover. Transparent to every other style, and to the halo around the orb.
private final class GlassOrbInteractionView: NSView {
    var isOrbInteractive = false {
        didSet {
            guard isOrbInteractive != oldValue else { return }
            setAccessibilityElement(isOrbInteractive)
        }
    }
    var onPress: (() -> Void)?
    var onDragBegan: ((NSEvent) -> Void)?
    var onDragMoved: ((NSEvent) -> Void)?
    var onDragEnded: ((NSEvent) -> Void)?
    var onPointerMoved: (() -> Void)?

    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(false)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Dictation indicator")
        setAccessibilityHelp("Drag to move. Press to lock hands-free or stop.")
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isOrbInteractive, let window, let superview else { return nil }
        let local = convert(point, from: superview)
        let screenPoint = window.convertPoint(toScreen: convert(local, to: nil))
        return GlassOrbGeometry.contains(screenPoint, panelFrame: window.frame) ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if trackingArea != nil { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) { onPointerMoved?() }
    override func mouseExited(with event: NSEvent) { onPointerMoved?() }
    override func mouseDown(with event: NSEvent) { onDragBegan?(event) }
    override func mouseDragged(with event: NSEvent) { onDragMoved?(event) }
    override func mouseUp(with event: NSEvent) { onDragEnded?(event) }

    override func accessibilityPerformPress() -> Bool {
        guard isOrbInteractive else { return false }
        onPress?()
        return true
    }
}

/// Manages the floating `NSPanel` for the spatially positioned dictation
/// indicators (`glassOrb`, `caretDot`, `bezelSlit`, `leftMarginSliver`,
/// `cornerChamfer`, `windowCornerPip`). Click-through except the Glass Orb
/// (drag, click, hover) and `leftMarginSliver` once hovered.
@MainActor
final class MicroDictationIndicatorController {
    private struct GlassOrbLayout: Equatable {
        let size: GlassOrbSize
        let position: CGPoint
    }

    private struct OrbDrag {
        let startMouse: CGPoint
        let startOrigin: CGPoint
        let startDisplayID: CGDirectDisplayID?
        var moved = false
    }

    private let coordinator: NotchCoordinator
    private unowned let appState: AppState
    private let boundStyle: DictationIndicatorStyle?
    private let presentation = MicroIndicatorPresentationModel()
    private let screenSnapshotsCache: NotchScreenCache<Bool, [MicroScreenSnapshot]>
    private let anchorTracker = MicroAnchorTracker()
    /// Live words (Glass Orb) and errors come out of the indicator itself.
    private let callout = MicroIndicatorCalloutController()
    private let spaceObserver = IndicatorSpaceTransitionObserver()
    private var isObservingSpace = false

    private var panel: NonActivatingPillPanel?
    private var containerView: NSView?
    private var hostingView: NSHostingView<AnyView>?
    private var interactionView: GlassOrbInteractionView?
    private var orderOutTask: Task<Void, Never>?
    private var hoverDebounceTask: Task<Void, Never>?
    private var interactiveWatchdogTask: Task<Void, Never>?
    private var staleOrbDragRecoveryTask: Task<Void, Never>?
    private var deferredMouseUpRecheckTask: Task<Void, Never>?
    private static let staleOrbDragRecoveryGrace: Duration = .milliseconds(80)
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var isActive = false
    private var isExternallyDriven = false
    private var externallyActiveForSelection = true
    private var externallyProvidedModelTransfer: IndicatorModelTransferState?
    private var isObservingScreenCache = false
    private var lastAppliedStyle: DictationIndicatorStyle?
    private var lastPinnedDisplayId: Int?
    private var lastGlassOrbLayout: GlassOrbLayout?
    private var isPointerInSliver = false
    /// Caret Dot, Window Corner Pip, Bezel Slit, Corner Chamfer: the pointer
    /// is on the indicator, so its mic tooltip shows.
    private var isPointerOnMicroIndicator = false
    private var orbDrag: OrbDrag?
    private var orbSettleAnimationGeneration: UInt64 = 0
    /// Where the pointer is on screen. Tests put it where they need it.
    var pointerLocationProvider: () -> CGPoint = { NSEvent.mouseLocation }
    var pressedMouseButtonsProvider: () -> Int = { NSEvent.pressedMouseButtons }
    var reduceMotionProvider: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var onOrbPressForTesting: (() -> Void)?

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    var panelForTesting: NSPanel? { panel }
    var presentationForTesting: MicroIndicatorPresentationModel { presentation }
    var hasActiveOrbDragForTesting: Bool { orbDrag != nil }
    var hasPendingStaleOrbDragRecoveryForTesting: Bool { staleOrbDragRecoveryTask != nil }

    func handlePointerMoveForTesting(immediateExit: Bool = false, anyMouseButtonDown: Bool? = nil) {
        updatePointerHover(
            at: pointerLocationProvider(),
            immediateExit: immediateExit,
            anyMouseButtonDown: anyMouseButtonDown
        )
    }

    func handlePointerEventForTesting(
        type: NSEvent.EventType,
        buttonNumber: Int = 0,
        isGlobal: Bool = true
    ) {
        handlePointerMonitorEvent(type: type, buttonNumber: buttonNumber, isGlobal: isGlobal)
    }

    func beginOrbDragForTesting() {
        beginOrbDrag()
    }

    static func panelSize(
        for style: DictationIndicatorStyle,
        glassOrbSize: GlassOrbSize = .medium
    ) -> CGSize {
        switch style {
        case .glassOrb:
            return GlassOrbGeometry.panelSize(for: glassOrbSize)
        case .caretDot, .windowCornerPip:
            return CGSize(width: 36, height: 36)
        case .bezelSlit:
            return CGSize(width: 72, height: 8)
        case .leftMarginSliver:
            return CGSize(width: 28, height: 42)
        case .cornerChamfer:
            return CGSize(width: 24, height: 24)
        case .notch, .bottomPill, .menuBarGlyph:
            return CGSize(width: 36, height: 36)
        }
    }

    static func panelLevel(for style: DictationIndicatorStyle) -> NSWindow.Level {
        IndicatorOverlayWindowSupport.panelWindowLevel
    }

    init(
        coordinator: NotchCoordinator,
        appState: AppState,
        boundStyle: DictationIndicatorStyle? = nil
    ) {
        self.coordinator = coordinator
        self.appState = appState
        self.boundStyle = boundStyle
        self.screenSnapshotsCache = NotchScreenCache(
            invalidatingOn: NotchWindowManager.targetScreenInvalidationTriggers
        ) { _ in
            MicroIndicatorAnchorResolver.captureScreenSnapshots()
        }
    }

    private var settings: SettingsManager { appState.settingsManager }

    private var activeStyle: DictationIndicatorStyle {
        boundStyle ?? settings.dictationIndicatorStyle
    }

    private var currentPanelSize: CGSize {
        Self.panelSize(for: activeStyle, glassOrbSize: settings.glassOrbSize)
    }

    func setup(externallyDriven: Bool = false) {
        guard panel == nil else { return }
        isExternallyDriven = externallyDriven
        isActive = true

        let initialSize = currentPanelSize
        let panel = NonActivatingPillPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        IndicatorOverlayWindowSupport.configureFloatingPanel(panel, level: Self.panelLevel(for: activeStyle))
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = false
        panel.hidesOnDeactivate = false
        panel.tabbingMode = .disallowed
        panel.sharingType = .none

        let container = NSView(frame: NSRect(origin: .zero, size: initialSize))
        container.autoresizingMask = [.width, .height]

        let rootView = AnyView(
            MicroDictationIndicatorRootView(
                coordinator: coordinator,
                presentation: presentation,
                onSliverAction: { [weak self] in
                    self?.handleSliverAction()
                }
            )
            .environment(appState)
        )
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)

        let interaction = GlassOrbInteractionView(frame: container.bounds)
        interaction.autoresizingMask = [.width, .height]
        interaction.onPress = { [weak self] in self?.performOrbPress() }
        interaction.onDragBegan = { [weak self] event in self?.beginOrbDrag(with: event) }
        interaction.onDragMoved = { [weak self] event in self?.moveOrbDrag(with: event) }
        interaction.onDragEnded = { [weak self] _ in self?.endOrbDrag() }
        interaction.onPointerMoved = { [weak self] in
            guard let self else { return }
            self.updatePointerHover(at: self.pointerLocationProvider(), immediateExit: false)
        }
        container.addSubview(interaction)
        panel.contentView = container

        self.panel = panel
        self.containerView = container
        self.hostingView = host
        self.interactionView = interaction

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
        spaceObserver.stop()
        isObservingSpace = false
        orderOutTask?.cancel()
        orderOutTask = nil
        hoverDebounceTask?.cancel()
        hoverDebounceTask = nil
        interactiveWatchdogTask?.cancel()
        interactiveWatchdogTask = nil
        deferredMouseUpRecheckTask?.cancel()
        deferredMouseUpRecheckTask = nil
        staleOrbDragRecoveryTask?.cancel()
        staleOrbDragRecoveryTask = nil
        anchorTracker.stop()
        MicroMicTooltipController.shared.hide()
        callout.teardown()
        setPointerMonitorsInstalled(false)
        if isObservingScreenCache {
            screenSnapshotsCache.stopObserving()
            isObservingScreenCache = false
        }
        lastPinnedDisplayId = nil
        lastAppliedStyle = nil
        lastGlassOrbLayout = nil
        isPointerInSliver = false
        isPointerOnMicroIndicator = false
        orbDrag = nil
        presentation.isPresented = false
        presentation.hasModelTransfer = false
        presentation.isHovered = false
        presentation.isDragging = false
        setIgnoresMouseEvents(true)
        if let panel {
            stopOrbSettleAnimation(panel: panel)
        }
        panel?.close()
        panel = nil
        containerView = nil
        hostingView = nil
        interactionView = nil
    }

    func render(snapshot: IndicatorVisualizationSnapshot, isActiveForSelection: Bool) {
        externallyActiveForSelection = isActiveForSelection
        externallyProvidedModelTransfer = snapshot.modelTransfer
        update()
    }

    func repositionForDisplayChange() {
        screenSnapshotsCache.invalidate()
        guard isActive, let panel, panel.isVisible || presentation.isPresented else { return }
        let style = activeStyle
        guard style.usesFloatingMicroPanel else { return }
        let targetLevel = Self.panelLevel(for: style)
        if orbDrag == nil {
            repositionPanel(panel, style: style)
        }
        IndicatorOverlayWindowSupport.ensureVisiblePanelOnActiveSpace(
            panel,
            level: targetLevel,
            observer: spaceObserver,
            recreatePanel: nil,
            retryAction: { [weak self] in self?.repositionForDisplayChange() }
        )
        if MicroIndicatorPhase.from(presentation.renderedState).isVoiceReactive, orbDrag?.moved != true {
            syncMicTooltip(style: style, panelFrame: panel.frame)
        }
        if orbDrag?.moved != true {
            syncCallout(style: style, panelFrame: panel.frame)
        }
    }

    func handleActivationPolicyChange() {
        guard isActive, let panel, panel.isVisible || presentation.isPresented else { return }
        let style = activeStyle
        guard style.usesFloatingMicroPanel else { return }
        IndicatorOverlayWindowSupport.reassertPanelAfterActivationPolicyChange(
            panel,
            level: Self.panelLevel(for: style)
        )
    }

    @MainActor
    static func shouldPresent(
        style: DictationIndicatorStyle,
        state: NotchOverlayState,
        isOverlayReadyForPresentation: Bool,
        hasModelTransfer: Bool = false
    ) -> Bool {
        guard isOverlayReadyForPresentation, style.usesFloatingMicroPanel else { return false }
        return NotchCoordinator.isDictationFlowState(state) || hasModelTransfer
    }

    private func currentModelTransferState() -> IndicatorModelTransferState? {
        guard appState.isOverlayReadyForPresentation,
              (!isExternallyDriven || externallyActiveForSelection),
              activeStyle.usesFloatingMicroPanel else {
            return nil
        }
        return isExternallyDriven
            ? externallyProvidedModelTransfer
            : IndicatorModelTransferResolver.resolve(appState: appState)
    }

    private func observe() {
        guard isActive else { return }
        withObservationTracking {
            let isReady = appState.isOverlayReadyForPresentation
            let style = activeStyle
            if isReady && style.usesFloatingMicroPanel {
                _ = coordinator.state
                _ = coordinator.recordingMicInfo
                _ = coordinator.observedMicroCalloutTextTuple
                _ = coordinator.activePasteRecovery
                _ = MicSwitcherPopoverController.shared.isPresented
                _ = settings.onboardingCompleted
                _ = appState.modelRegistry.preparationState
                _ = appState.modelRegistry.isDownloading
                _ = appState.modelRegistry.downloadProgress
                _ = appState.modelRegistry.downloadPhase
                _ = appState.modelRegistry.active?.id
                _ = appState.modelRegistry.active?.displayName
                _ = appState.modelRegistry.activePreparationSource
                _ = appState.modelRegistry.stagedDownloadModelID
                _ = appState.modelRegistry.stagedDownloadProgress
                _ = appState.modelRegistry.stagedDownloadPhase
                _ = appState.modelRegistry.stagedDownloadIsLoading
                _ = appState.meetingBackendDownloader.activeKind
                _ = appState.meetingBackendDownloader.progress
                if panel?.isVisible == true || presentation.isPresented {
                    _ = settings.pinnedDisplayId
                }
                if style == .glassOrb {
                    _ = settings.glassOrbSize
                    _ = settings.glassOrbPosition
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
        let style = activeStyle
        if !isExternallyDriven {
            let usesExternal = style.usesExternalDictationSurface
            if coordinator.dictationAtBottom != usesExternal {
                coordinator.dictationAtBottom = usesExternal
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

        let isStyleAllowed = !isExternallyDriven || externallyActiveForSelection
        let transfer = currentModelTransferState()
        if presentation.hasModelTransfer != (transfer != nil) {
            presentation.hasModelTransfer = (transfer != nil)
        }

        let shouldShow = isStyleAllowed && Self.shouldPresent(
            style: style,
            state: coordinator.state,
            isOverlayReadyForPresentation: appState.isOverlayReadyForPresentation,
            hasModelTransfer: transfer != nil
        )
        if shouldShow {
            orderOutTask?.cancel()
            orderOutTask = nil

            let wasVisible = panel.isVisible && presentation.isPresented
            if !isObservingScreenCache {
                screenSnapshotsCache.startObserving()
                isObservingScreenCache = true
            }
            if !isExternallyDriven && !isObservingSpace {
                isObservingSpace = true
                spaceObserver.start(
                    onTransition: { [weak self] in
                        self?.repositionForDisplayChange()
                    },
                    onScreenChange: { [weak self] in
                        self?.repositionForDisplayChange()
                    }
                )
            }

            let styleChanged = (lastAppliedStyle != style)
            lastAppliedStyle = style
            if presentation.style != style {
                presentation.style = style
            }
            let nextState = BottomDictationPill.renderedState(for: coordinator.state)
            if presentation.renderedState != nextState {
                presentation.renderedState = nextState
            }

            let size = currentPanelSize
            if styleChanged || abs(panel.frame.width - size.width) > 0.5 || abs(panel.frame.height - size.height) > 0.5 {
                panel.setContentSize(size)
                hostingView?.frame = NSRect(origin: .zero, size: size)
                interactionView?.frame = NSRect(origin: .zero, size: size)
                anchorTracker.invalidate()
            }
            let targetLevel = Self.panelLevel(for: style)
            if panel.level != targetLevel {
                panel.level = targetLevel
            }
            interactionView?.isOrbInteractive = (style == .glassOrb)

            let pinnedDisplayId = settings.pinnedDisplayId
            let orbLayout: GlassOrbLayout? = style == .glassOrb
                ? GlassOrbLayout(size: settings.glassOrbSize, position: settings.glassOrbPosition)
                : nil
            let pinnedChanged = (lastPinnedDisplayId != pinnedDisplayId)
            let needsReposition = !wasVisible
                || styleChanged
                || pinnedChanged
                || screenSnapshotsCache.currentValue == nil
                || (orbLayout != nil && orbLayout != lastGlassOrbLayout)
            if needsReposition, orbDrag == nil {
                lastPinnedDisplayId = pinnedDisplayId
                lastGlassOrbLayout = orbLayout
                if pinnedChanged && style.tracksDynamicAnchor {
                    anchorTracker.invalidate()
                }
                repositionPanel(panel, style: style)
            }

            let phase = MicroIndicatorPhase.from(nextState)
            let tracksSliverHover = (style == .leftMarginSliver) && phase.isVoiceReactive
            let tracksOrbHover = (style == .glassOrb)
            // The small fixed and tracked styles take no clicks, but pointing
            // at them shows the mic at once (the panel stays click-through).
            let tracksMicHover = Self.showsMicOnHoverOnly(style) && phase.isVoiceReactive
            if tracksSliverHover || tracksOrbHover || tracksMicHover {
                setPointerMonitorsInstalled(true)
                updatePointerHover(at: pointerLocationProvider(), immediateExit: false)
                if tracksSliverHover {
                    let canCaptureSliver = presentation.isPresented
                        && presentation.isHovered
                        && isPointerInSliver
                        && (!panel.ignoresMouseEvents || pressedMouseButtonsProvider() == 0)
                    setIgnoresMouseEvents(!canCaptureSliver)
                }
            } else {
                resetHover()
            }

            if !panel.isVisible {
                IndicatorOverlayWindowSupport.presentFloatingPanel(panel, level: targetLevel)
            } else if !panel.isOnActiveSpace {
                IndicatorOverlayWindowSupport.ensureVisiblePanelOnActiveSpace(
                    panel,
                    level: targetLevel,
                    observer: spaceObserver,
                    recreatePanel: nil,
                    retryAction: { [weak self] in self?.repositionForDisplayChange() }
                )
            } else {
                spaceObserver.resetRehomeBudget()
            }

            if style.tracksDynamicAnchor {
                startDynamicAnchorTracking(for: style, panel: panel)
            } else {
                stopDynamicAnchorTracking()
            }

            // Which mic: a hover tooltip, or kept up while a fallback mic is
            // in use (MicroMicDisplayPolicy). Never on a timer.
            if phase.isVoiceReactive, orbDrag?.moved != true {
                syncMicTooltip(style: style, panelFrame: panel.frame)
            } else {
                MicroMicTooltipController.shared.hide()
            }
            if orbDrag?.moved != true {
                syncCallout(style: style, panelFrame: panel.frame)
            }

            if !presentation.isPresented {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isActive else { return }
                    let currentAllowed = !self.isExternallyDriven || self.externallyActiveForSelection
                    guard currentAllowed,
                          Self.shouldPresent(
                              style: self.activeStyle,
                              state: self.coordinator.state,
                              isOverlayReadyForPresentation: self.appState.isOverlayReadyForPresentation,
                              hasModelTransfer: self.presentation.hasModelTransfer
                          ) else { return }
                    self.presentation.isPresented = true
                    let active = self.activeStyle
                    let phaseNow = MicroIndicatorPhase.from(self.presentation.renderedState)
                    if active == .glassOrb
                        || (active == .leftMarginSliver && phaseNow.isVoiceReactive)
                        || (Self.showsMicOnHoverOnly(active) && phaseNow.isVoiceReactive) {
                        self.updatePointerHover(at: self.pointerLocationProvider(), immediateExit: false)
                    }
                }
            }
        } else {
            if presentation.isPresented {
                presentation.isPresented = false
            }
            spaceObserver.stop()
            isObservingSpace = false
            stopDynamicAnchorTracking()
            staleOrbDragRecoveryTask?.cancel()
            staleOrbDragRecoveryTask = nil
            stopOrbSettleAnimation(panel: panel)
            orbDrag = nil
            presentation.isDragging = false
            resetHover()
            interactionView?.isOrbInteractive = false
            MicroMicTooltipController.shared.hide()
            callout.hide()
            lastPinnedDisplayId = nil

            if isObservingScreenCache {
                screenSnapshotsCache.stopObserving()
                isObservingScreenCache = false
            }

            guard panel.isVisible else { return }
            if orderOutTask == nil {
                let delayMs = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 160 : 210
                orderOutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard let self, !Task.isCancelled else { return }
                    self.orderOutTask = nil
                    guard !self.presentation.isPresented else { return }
                    self.panel?.orderOut(nil)
                }
            }
        }
    }

    private func repositionPanel(_ panel: NonActivatingPillPanel, style: DictationIndicatorStyle) {
        let screens = screenSnapshotsCache.value(for: true)
        guard let origin = MicroIndicatorAnchorResolver.resolveFloatingOrigin(
            for: style,
            panelSize: currentPanelSize,
            pinnedDisplayId: settings.pinnedDisplayId,
            screens: screens,
            glassOrbPosition: settings.glassOrbPosition,
            // The anchor tracker reads the caret/window off the main thread.
            skipAccessibility: style.tracksDynamicAnchor
        ) else { return }
        setPanelOrigin(origin, panel: panel, style: style)
    }

    private func setPanelOrigin(_ origin: CGPoint, panel: NonActivatingPillPanel, style: DictationIndicatorStyle) {
        guard abs(panel.frame.origin.x - origin.x) > 0.5 || abs(panel.frame.origin.y - origin.y) > 0.5 else { return }
        panel.setFrameOrigin(origin)
        // A moving indicator (caret dot, window pip) carries its tooltip along.
        if MicroIndicatorPhase.from(presentation.renderedState).isVoiceReactive, orbDrag?.moved != true {
            syncMicTooltip(style: style, panelFrame: panel.frame)
        }
        if orbDrag?.moved != true {
            syncCallout(style: style, panelFrame: panel.frame)
        }
    }

    // MARK: - Caret dot & window pip tracking

    private func startDynamicAnchorTracking(for style: DictationIndicatorStyle, panel: NonActivatingPillPanel) {
        let kind: MicroAnchorTracker.Kind = (style == .windowCornerPip) ? .windowCorner : .caret
        anchorTracker.start(
            kind: kind,
            window: panel,
            primaryMaxY: { [weak self] in
                MicroIndicatorAnchorResolver.primaryScreenMaxY(from: self?.screenSnapshotsCache.value(for: true) ?? [])
            },
            onRead: { [weak self] read in
                self?.applyTrackedRead(read)
            }
        )
    }

    private func stopDynamicAnchorTracking() {
        anchorTracker.stop()
    }

    private func applyTrackedRead(_ read: MicroTrackedAnchorRead) {
        guard let panel, panel.isVisible else { return }
        let style = activeStyle
        let screens = screenSnapshotsCache.value(for: true)
        let size = currentPanelSize
        let mouseLocation = NSEvent.mouseLocation
        let pinnedScreen = MicroIndicatorAnchorResolver.resolvePinnedScreen(
            pinnedDisplayId: settings.pinnedDisplayId,
            screens: screens
        )
        let targetScreen = MicroIndicatorAnchorResolver.resolveTargetScreen(
            pinnedDisplayId: settings.pinnedDisplayId,
            screens: screens,
            mouseLocation: mouseLocation
        )
        let origin: CGPoint?
        switch style {
        case .caretDot:
            origin = MicroIndicatorAnchorResolver.caretAnchor(
                caretAppKitRect: read.caretRect,
                elementAppKitRect: read.elementRect,
                pointer: mouseLocation,
                panelSize: size,
                screens: screens,
                fallbackScreen: targetScreen,
                pinnedScreen: pinnedScreen
            )?.origin
        case .windowCornerPip:
            origin = MicroIndicatorAnchorResolver.resolvedWindowCornerPipOrigin(
                windowAppKitRect: read.windowRect,
                panelSize: size,
                screens: screens,
                fallbackScreen: targetScreen,
                pinnedScreen: pinnedScreen
            )
        case .notch, .bottomPill, .glassOrb, .bezelSlit, .menuBarGlyph, .leftMarginSliver, .cornerChamfer:
            origin = nil
        }
        guard let origin else { return }
        setPanelOrigin(origin, panel: panel, style: style)
    }

    // MARK: - Callout: live words and errors

    private func syncCallout(style: DictationIndicatorStyle, panelFrame: CGRect) {
        let state = coordinator.state
        var content = MicroIndicatorCalloutContent.resolveForCoordinator(
            coordinator,
            style: style,
            modelTransfer: currentModelTransferState()
        )
        // The mic card takes the indicator's open side while it is up.
        if case .live = content, MicSwitcherPopoverController.shared.isPresented {
            content = nil
        }
        var issue: NotchIssuePresentation?
        if case .error(let message, let subtype) = state {
            var resolved = notchIssuePresentation(
                message: message,
                subtype: subtype,
                offersRetry: appState.canRetryLastFailedDictation
            )
            if subtype == .paste, let recovery = coordinator.activePasteRecovery {
                resolved.title = recovery.headline
                resolved.detail = recovery.detailLine ?? resolved.detail
                if resolved.actionLabel == nil {
                    resolved.actionLabel = recovery.didUserExplicitlyCopy ? "Copied" : "Copy"
                }
            }
            issue = resolved
        }
        let indicator = micAnchorRect(for: style, panelFrame: panelFrame)
        // The passive mic warning keeps the spot next to the indicator; the
        // callout stacks beyond it.
        let anchor = MicroIndicatorCalloutPlacement.anchor(
            indicator: indicator,
            passiveMicCard: MicroMicTooltipController.shared.passiveCardFrame
        )
        callout.sync(
            content,
            anchor: anchor,
            edge: micTooltipEdge(for: style, indicator: indicator),
            issue: issue,
            onAction: { [weak self] in self?.performIssueAction() }
        )
    }

    private func performIssueAction() {
        guard case .error(let message, let subtype) = coordinator.state else { return }
        let issue = notchIssuePresentation(
            message: message,
            subtype: subtype,
            offersRetry: appState.canRetryLastFailedDictation
        )
        if subtype == .paste, issue.actionLabel == nil, coordinator.activePasteRecovery != nil {
            appState.copyActivePasteRecovery()
            return
        }
        if issue.performsRetry {
            Task { await appState.retryLastFailedDictation() }
        } else {
            appState.performNotchIssueFix(message: message, subtype: subtype)
        }
    }

    /// Where the indicator is (or will appear), for hints that should come
    /// out of it: the visible indicator rect and its open side.
    func indicatorAnchor() -> (rect: CGRect, edge: FloatingTooltipEdge)? {
        let style = activeStyle
        guard style.usesFloatingMicroPanel else { return nil }
        let panelFrame: CGRect
        if let panel, panel.isVisible {
            panelFrame = panel.frame
        } else {
            guard let origin = MicroIndicatorAnchorResolver.resolveFloatingOrigin(
                for: style,
                panelSize: currentPanelSize,
                pinnedDisplayId: settings.pinnedDisplayId,
                screens: screenSnapshotsCache.value(for: true),
                glassOrbPosition: settings.glassOrbPosition,
                skipAccessibility: true
            ) else { return nil }
            panelFrame = CGRect(origin: origin, size: currentPanelSize)
        }
        let anchor = micAnchorRect(for: style, panelFrame: panelFrame)
        let edge = micTooltipEdge(for: style, indicator: anchor)
        // Beyond the error card when one is up, so they don't stack.
        if let card = callout.visibleCardFrame {
            return (anchor.union(card), edge)
        }
        return (anchor, edge)
    }

    // MARK: - Which mic is listening

    /// Styles that name their mic only in a tooltip and take no clicks of their own.
    nonisolated static func showsMicOnHoverOnly(_ style: DictationIndicatorStyle) -> Bool {
        switch style {
        case .caretDot, .windowCornerPip, .bezelSlit, .cornerChamfer:
            return true
        case .notch, .bottomPill, .glassOrb, .menuBarGlyph, .leftMarginSliver:
            return false
        }
    }

    private func syncMicTooltip(style: DictationIndicatorStyle, panelFrame: CGRect) {
        let anchor = micAnchorRect(for: style, panelFrame: panelFrame)
        MicroMicTooltipController.shared.sync(
            coordinator.recordingMicInfo,
            anchorScreenRect: anchor,
            edge: micTooltipEdge(for: style, indicator: anchor)
        )
    }

    /// The visible indicator inside its panel (screen coordinates), not the
    /// panel's shadow margin, so the tooltip lines up with what you see.
    private func micAnchorRect(for style: DictationIndicatorStyle, panelFrame: CGRect) -> CGRect {
        switch style {
        case .glassOrb:
            return GlassOrbGeometry.orbRect(inPanelFrame: panelFrame)
        case .caretDot, .windowCornerPip:
            // The 16 pt dot, centred in its panel.
            return panelFrame.insetBy(dx: (panelFrame.width - 16) / 2, dy: (panelFrame.height - 16) / 2)
        case .bezelSlit:
            // 68 x 2.5 pt hairline along the panel's bottom.
            let width = min(68, panelFrame.width)
            return CGRect(x: panelFrame.midX - width / 2, y: panelFrame.minY, width: width, height: 2.5)
        case .leftMarginSliver:
            // The sliver hugs the panel's left edge: 4 pt wide, 22 pt while hovered.
            let width: CGFloat = presentation.isHovered ? 22 : 4
            let height = min(36, panelFrame.height)
            return CGRect(x: panelFrame.minX, y: panelFrame.midY - height / 2, width: width, height: height)
        case .cornerChamfer:
            // 22 pt quarter circle in the panel's bottom-left corner.
            return CGRect(
                x: panelFrame.minX,
                y: panelFrame.minY,
                width: min(22, panelFrame.width),
                height: min(22, panelFrame.height)
            )
        case .notch, .bottomPill, .menuBarGlyph:
            return panelFrame
        }
    }

    private func micTooltipEdge(for style: DictationIndicatorStyle, indicator: CGRect) -> FloatingTooltipEdge {
        let center = CGPoint(x: indicator.midX, y: indicator.midY)
        let snapshots = screenSnapshotsCache.value(for: true)
        let visibleFrame = (snapshots.first { $0.frame.contains(center) } ?? snapshots.first)?.visibleFrame
        return MicroMicDisplayPolicy.tooltipEdge(for: style, indicator: indicator, visibleFrame: visibleFrame)
    }

    // MARK: - Pointer: sliver hover, orb hover

    private var sliverHitRectInScreen: CGRect {
        guard let panel, panel.isVisible else { return .zero }
        let width: CGFloat = presentation.isHovered ? 24 : 6
        return CGRect(
            x: panel.frame.minX,
            y: panel.frame.midY - 19,
            width: width,
            height: 38
        )
    }

    private func setPointerMonitorsInstalled(_ installed: Bool) {
        let globalEvents = IndicatorOverlayWindowSupport.pointerMoveAndMouseUpEventMask
        let localEvents = IndicatorOverlayWindowSupport.pointerMoveAndMouseUpEventMask.union(.mouseExited)
        if installed {
            if globalMouseMonitor == nil {
                globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: globalEvents) { [weak self] event in
                    let type = event.type
                    let buttonNumber = event.buttonNumber
                    MainActor.assumeIsolated {
                        self?.handlePointerMonitorEvent(type: type, buttonNumber: buttonNumber, isGlobal: true)
                    }
                }
            }
            if localMouseMonitor == nil {
                localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: localEvents) { [weak self] event in
                    guard let self else { return event }
                    self.handlePointerMonitorEvent(type: event.type, buttonNumber: event.buttonNumber, isGlobal: false)
                    return event
                }
            }
        } else {
            deferredMouseUpRecheckTask?.cancel()
            deferredMouseUpRecheckTask = nil
            if let globalMouseMonitor {
                NSEvent.removeMonitor(globalMouseMonitor)
                self.globalMouseMonitor = nil
            }
            if let localMouseMonitor {
                NSEvent.removeMonitor(localMouseMonitor)
                self.localMouseMonitor = nil
            }
        }
    }

    private func handlePointerMonitorEvent(type: NSEvent.EventType, buttonNumber: Int, isGlobal: Bool) {
        let pressed = pressedMouseButtonsProvider()
        if orbDrag != nil {
            if type == .leftMouseUp {
                // Never synchronously clear an active orbDrag on a mouse-up monitor event:
                // local monitors run before GlassOrbInteractionView.mouseUp(with:), and an
                // older global mouse-up can arrive after a new local press has started.
                // Only start the grace timer once button 0 is actually released.
                if (pressed & 1) == 0 {
                    scheduleStaleOrbDragRecoveryIfNeeded()
                }
                return
            }
            updatePointerHover(
                at: pointerLocationProvider(),
                immediateExit: false,
                anyMouseButtonDown: pressed != 0
            )
            return
        }
        if pressed == 0 {
            deferredMouseUpRecheckTask?.cancel()
            deferredMouseUpRecheckTask = nil
        }
        updatePointerHover(
            at: pointerLocationProvider(),
            immediateExit: false,
            anyMouseButtonDown: pressed != 0
        )
        if let panel,
           panel.ignoresMouseEvents,
           IndicatorOverlayWindowSupport.shouldDeferMouseUpRecheck(
               for: type,
               buttonNumber: buttonNumber,
               currentPressedButtons: pressed
           ) {
            scheduleDeferredMouseUpRecheck()
        }
    }

    private func scheduleDeferredMouseUpRecheck() {
        deferredMouseUpRecheckTask?.cancel()
        deferredMouseUpRecheckTask = Task { @MainActor [weak self] in
            await IndicatorOverlayWindowSupport.recheckDeferredMouseUp(
                isStillWaiting: { [weak self] in
                    guard let self, let panel = self.panel else { return false }
                    return panel.isVisible
                        && self.presentation.isPresented
                        && self.orbDrag == nil
                        && panel.ignoresMouseEvents
                },
                pressedButtons: { [weak self] in
                    self?.pressedMouseButtonsProvider() ?? 0
                },
                onReleased: { [weak self] in
                    guard let self else { return }
                    self.updatePointerHover(
                        at: self.pointerLocationProvider(),
                        immediateExit: false,
                        anyMouseButtonDown: false
                    )
                }
            )
            guard let self, !Task.isCancelled else { return }
            self.deferredMouseUpRecheckTask = nil
        }
    }

    private func scheduleStaleOrbDragRecoveryIfNeeded() {
        guard orbDrag != nil, staleOrbDragRecoveryTask == nil, (pressedMouseButtonsProvider() & 1) == 0 else { return }
        staleOrbDragRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.staleOrbDragRecoveryGrace)
            guard let self, !Task.isCancelled else { return }
            self.staleOrbDragRecoveryTask = nil
            guard self.orbDrag != nil, (self.pressedMouseButtonsProvider() & 1) == 0 else { return }
            self.orbDrag = nil
            self.presentation.isDragging = false
            self.updatePointerHover(at: self.pointerLocationProvider(), immediateExit: false)
        }
    }

    private func resetHover() {
        deferredMouseUpRecheckTask?.cancel()
        deferredMouseUpRecheckTask = nil
        setPointerMonitorsInstalled(false)
        hoverDebounceTask?.cancel()
        hoverDebounceTask = nil
        isPointerInSliver = false
        isPointerOnMicroIndicator = false
        if presentation.isHovered {
            presentation.isHovered = false
        }
        MicroMicTooltipController.shared.endHover()
        if orbDrag == nil {
            setIgnoresMouseEvents(true)
        }
    }

    private func updatePointerHover(
        at mouseLocation: CGPoint,
        immediateExit: Bool,
        anyMouseButtonDown: Bool? = nil
    ) {
        let style = activeStyle
        if style == .glassOrb {
            updateOrbHover(at: mouseLocation, anyMouseButtonDown: anyMouseButtonDown)
        } else if Self.showsMicOnHoverOnly(style) {
            updateMicHover(at: mouseLocation, style: style)
        } else {
            updateSliverHover(
                at: mouseLocation,
                immediateExit: immediateExit,
                anyMouseButtonDown: anyMouseButtonDown
            )
        }
    }

    /// Caret Dot, Window Corner Pip, Bezel Slit, Corner Chamfer: pointing at
    /// the indicator shows its mic at once; leaving hides it at once.
    private func updateMicHover(at mouseLocation: CGPoint, style: DictationIndicatorStyle) {
        guard let panel, panel.isVisible, presentation.isPresented,
              MicroIndicatorPhase.from(presentation.renderedState).isVoiceReactive else {
            if isPointerOnMicroIndicator {
                isPointerOnMicroIndicator = false
                MicroMicTooltipController.shared.endHover()
            }
            return
        }
        let anchor = micAnchorRect(for: style, panelFrame: panel.frame)
        let inside = MicroMicDisplayPolicy.hoverRect(around: anchor).contains(mouseLocation)
        guard inside != isPointerOnMicroIndicator else { return }
        isPointerOnMicroIndicator = inside
        if inside {
            MicroMicTooltipController.shared.beginHover(
                coordinator.recordingMicInfo,
                anchorScreenRect: anchor,
                edge: micTooltipEdge(for: style, indicator: anchor)
            )
        } else {
            MicroMicTooltipController.shared.endHover()
        }
    }

    private func updateOrbHover(at mouseLocation: CGPoint, anyMouseButtonDown: Bool? = nil) {
        let pressed = pressedMouseButtonsProvider()
        let anyDown = anyMouseButtonDown ?? (pressed != 0)
        if orbDrag != nil {
            if (pressed & 1) == 0 {
                scheduleStaleOrbDragRecoveryIfNeeded()
            } else {
                staleOrbDragRecoveryTask?.cancel()
                staleOrbDragRecoveryTask = nil
            }
            return
        }
        guard let panel, panel.isVisible, presentation.isPresented,
              activeStyle == .glassOrb else {
            if presentation.isHovered {
                presentation.isHovered = false
                MicroMicTooltipController.shared.endHover()
            }
            setIgnoresMouseEvents(true)
            return
        }
        if panel.ignoresMouseEvents && anyDown {
            // Never hijack an external drag (e.g. window resize/selection) passing across the orb.
            return
        }
        let inside = GlassOrbGeometry.contains(mouseLocation, panelFrame: panel.frame)
        setIgnoresMouseEvents(!inside)
        guard presentation.isHovered != inside else { return }
        presentation.isHovered = inside
        if inside {
            // Instant: no hover delay before the mic shows.
            let anchor = micAnchorRect(for: .glassOrb, panelFrame: panel.frame)
            MicroMicTooltipController.shared.beginHover(
                coordinator.recordingMicInfo,
                anchorScreenRect: anchor,
                edge: micTooltipEdge(for: .glassOrb, indicator: anchor)
            )
        } else {
            MicroMicTooltipController.shared.endHover()
        }
    }

    private func updateSliverHover(
        at mouseLocation: CGPoint,
        immediateExit: Bool,
        anyMouseButtonDown: Bool? = nil
    ) {
        let anyDown = anyMouseButtonDown ?? (pressedMouseButtonsProvider() != 0)
        guard let panel,
              panel.isVisible,
              presentation.isPresented,
              activeStyle == .leftMarginSliver,
              MicroIndicatorPhase.from(presentation.renderedState).isVoiceReactive else {
            hoverDebounceTask?.cancel()
            hoverDebounceTask = nil
            isPointerInSliver = false
            presentation.isHovered = false
            MicroMicTooltipController.shared.endHover()
            setIgnoresMouseEvents(true)
            return
        }

        if panel.ignoresMouseEvents && anyDown {
            // Never arm or open the sliver while the user is dragging across from another window.
            hoverDebounceTask?.cancel()
            hoverDebounceTask = nil
            if isPointerInSliver {
                isPointerInSliver = false
                MicroMicTooltipController.shared.endHover()
            }
            if presentation.isHovered {
                presentation.isHovered = false
            }
            return
        }

        let inside = sliverHitRectInScreen.contains(mouseLocation)
        guard isPointerInSliver != inside else { return }
        isPointerInSliver = inside

        // The mic tooltip follows the pointer at once; only the sliver's
        // widening is debounced, so a pass-by doesn't flick it open.
        if inside {
            // Beside the sliver at its widened width, pointing into the screen.
            let height = min(36, panel.frame.height)
            let anchor = CGRect(x: panel.frame.minX, y: panel.frame.midY - height / 2, width: 22, height: height)
            MicroMicTooltipController.shared.beginHover(
                coordinator.recordingMicInfo,
                anchorScreenRect: anchor,
                edge: micTooltipEdge(for: .leftMarginSliver, indicator: anchor)
            )
        } else {
            MicroMicTooltipController.shared.endHover()
        }

        hoverDebounceTask?.cancel()
        hoverDebounceTask = nil
        interactiveWatchdogTask?.cancel()
        interactiveWatchdogTask = nil

        if !inside {
            // Restore click-through immediately when the pointer leaves the sliver,
            // without waiting out the 180 ms visual collapse debounce.
            setIgnoresMouseEvents(true)
        }

        if immediateExit && !inside {
            presentation.isHovered = false
            return
        }

        let delayMs = inside ? 110 : 180
        hoverDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled else { return }
            self.hoverDebounceTask = nil
            guard let panel = self.panel,
                  panel.isVisible,
                  self.presentation.isPresented,
                  self.activeStyle == .leftMarginSliver,
                  MicroIndicatorPhase.from(self.presentation.renderedState).isVoiceReactive else {
                self.isPointerInSliver = false
                self.presentation.isHovered = false
                self.setIgnoresMouseEvents(true)
                return
            }
            if inside && panel.ignoresMouseEvents && self.pressedMouseButtonsProvider() != 0 {
                self.isPointerInSliver = false
                self.presentation.isHovered = false
                self.setIgnoresMouseEvents(true)
                return
            }
            let stillInside = inside && self.sliverHitRectInScreen.contains(self.pointerLocationProvider())
            self.isPointerInSliver = stillInside
            self.presentation.isHovered = stillInside
            self.setIgnoresMouseEvents(!stillInside)
        }
    }

    private func setIgnoresMouseEvents(_ ignores: Bool) {
        if ignores {
            interactiveWatchdogTask?.cancel()
            interactiveWatchdogTask = nil
        } else {
            deferredMouseUpRecheckTask?.cancel()
            deferredMouseUpRecheckTask = nil
        }
        guard let panel else { return }
        let changed = (panel.ignoresMouseEvents != ignores)
        if changed {
            panel.ignoresMouseEvents = ignores
        }
        if panel.acceptsMouseMovedEvents != !ignores {
            panel.acceptsMouseMovedEvents = !ignores
        }
        if !ignores {
            if changed {
                interactionView?.updateTrackingAreas()
            }
            startInteractiveWatchdogIfNeeded()
        }
    }

    private func startInteractiveWatchdogIfNeeded() {
        guard interactiveWatchdogTask == nil else { return }
        interactiveWatchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { break }
                guard let panel = self.panel,
                      panel.isVisible,
                      !panel.ignoresMouseEvents else {
                    self.interactiveWatchdogTask = nil
                    break
                }
                self.updatePointerHover(at: self.pointerLocationProvider(), immediateExit: false)
            }
        }
    }

    // MARK: - Glass Orb drag & press

    private func stopOrbSettleAnimation(panel: NSPanel) {
        orbSettleAnimationGeneration &+= 1
        let currentFrame = panel.frame
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            panel.animator().setFrame(currentFrame, display: false)
        }
        panel.setFrame(currentFrame, display: false)
    }

    private func beginOrbDrag(with event: NSEvent? = nil) {
        guard let panel, activeStyle == .glassOrb else { return }
        stopOrbSettleAnimation(panel: panel)
        deferredMouseUpRecheckTask?.cancel()
        deferredMouseUpRecheckTask = nil
        staleOrbDragRecoveryTask?.cancel()
        staleOrbDragRecoveryTask = nil
        let startMouse = event.map {
            IndicatorOverlayWindowSupport.eventScreenLocation($0, in: panel)
        } ?? pointerLocationProvider()
        let startScreen = MicroIndicatorAnchorResolver.resolveTargetScreen(
            pinnedDisplayId: nil,
            screens: screenSnapshotsCache.value(for: true),
            mouseLocation: CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        )
        orbDrag = OrbDrag(startMouse: startMouse, startOrigin: panel.frame.origin, startDisplayID: startScreen?.displayID)
        startInteractiveWatchdogIfNeeded()
    }

    private func moveOrbDrag(with event: NSEvent) {
        guard var drag = orbDrag, let panel else { return }
        if drag.moved && (pressedMouseButtonsProvider() & 1) == 0 {
            scheduleStaleOrbDragRecoveryIfNeeded()
            return
        }
        let eventScreen = IndicatorOverlayWindowSupport.eventScreenLocation(event, in: panel)
        let mouse = drag.moved ? pointerLocationProvider() : eventScreen
        let dx = mouse.x - drag.startMouse.x
        let dy = mouse.y - drag.startMouse.y
        if !drag.moved {
            guard hypot(dx, dy) >= GlassOrbGeometry.clickSlop else { return }
            drag.moved = true
            presentation.isDragging = true
            MicroMicTooltipController.shared.hide()
            callout.hide()
        }
        orbDrag = drag

        let screens = screenSnapshotsCache.value(for: true)
        guard let dragScreen = MicroIndicatorAnchorResolver.resolveDropScreen(
            rect: CGRect(origin: mouse, size: .zero),
            screens: screens
        ) else { return }
        let halo = GlassOrbGeometry.halo
        let rawPanelOrigin = CGPoint(x: drag.startOrigin.x + dx, y: drag.startOrigin.y + dy)
        let rawOrbOrigin = CGPoint(x: rawPanelOrigin.x + halo, y: rawPanelOrigin.y + halo)
        let orbSize = CGSize(
            width: max(0, panel.frame.size.width - halo * 2),
            height: max(0, panel.frame.size.height - halo * 2)
        )
        let allBounds = screens.map {
            BottomPillGeometry.DragScreenBounds(frame: $0.frame, visibleFrame: $0.visibleFrame)
        }
        let clampedOrbOrigin = BottomPillGeometry.clampedDragOrigin(
            rawOrbOrigin,
            size: orbSize,
            edgeInset: GlassOrbGeometry.edgeInset,
            screen: BottomPillGeometry.DragScreenBounds(
                frame: dragScreen.frame,
                visibleFrame: dragScreen.visibleFrame
            ),
            allScreens: allBounds
        )
        let origin = CGPoint(x: clampedOrbOrigin.x - halo, y: clampedOrbOrigin.y - halo)
        panel.setFrameOrigin(origin)
    }

    private func endOrbDrag() {
        staleOrbDragRecoveryTask?.cancel()
        staleOrbDragRecoveryTask = nil
        guard let drag = orbDrag, let panel else { return }
        orbDrag = nil
        guard drag.moved else {
            performOrbPress()
            return
        }
        presentation.isDragging = false

        let screens = screenSnapshotsCache.value(for: true)
        let halo = GlassOrbGeometry.halo
        let visualOrbRect = panel.frame.insetBy(dx: halo, dy: halo)
        guard let dropScreen = MicroIndicatorAnchorResolver.resolveDropScreen(
            rect: visualOrbRect,
            screens: screens
        ) else { return }
        let visibleFrame = dropScreen.visibleFrame
        let crossedDisplay = drag.startDisplayID.map { dropScreen.displayID != $0 } ?? false
        let wasPinnedToConnectedDisplay = MicroIndicatorAnchorResolver.resolvePinnedScreen(
            pinnedDisplayId: settings.pinnedDisplayId,
            screens: screens
        ) != nil
        var repinnedDisplay = false
        if crossedDisplay && wasPinnedToConnectedDisplay {
            let targetPinnedID = Int(dropScreen.displayID)
            lastPinnedDisplayId = targetPinnedID
            if settings.pinnedDisplayId != targetPinnedID {
                settings.pinnedDisplayId = targetPinnedID
                repinnedDisplay = true
            }
        }
        let size = panel.frame.size
        let travel = GlassOrbGeometry.travelRect(panelSize: size, visibleFrame: visibleFrame)
        let snapped = GlassOrbGeometry.snapped(
            GlassOrbGeometry.normalized(origin: panel.frame.origin, panelSize: size, visibleFrame: visibleFrame),
            travelSize: travel.size
        )
        let target = GlassOrbGeometry.origin(normalized: snapped, panelSize: size, visibleFrame: visibleFrame)

        // Remember the spot first so the settings change doesn't re-place the
        // orb mid-settle.
        lastGlassOrbLayout = GlassOrbLayout(size: settings.glassOrbSize, position: snapped)
        settings.glassOrbPosition = snapped
        if crossedDisplay {
            IndicatorOverlayWindowSupport.presentFloatingPanel(panel, level: Self.panelLevel(for: activeStyle))
        }
        if repinnedDisplay {
            appState.repositionCompanionSurfacesForDisplayChange()
        }

        syncCallout(style: .glassOrb, panelFrame: CGRect(origin: target, size: size))
        if !GlassOrbGeometry.contains(pointerLocationProvider(), panelFrame: CGRect(origin: target, size: size)) {
            setIgnoresMouseEvents(true)
        }
        if reduceMotionProvider() {
            panel.setFrameOrigin(target)
            updateOrbHover(at: pointerLocationProvider())
        } else {
            orbSettleAnimationGeneration &+= 1
            let generation = orbSettleAnimationGeneration
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.2
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1)
                panel.animator().setFrame(NSRect(origin: target, size: size), display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.orbSettleAnimationGeneration == generation else { return }
                    self.updateOrbHover(at: self.pointerLocationProvider())
                }
            })
        }
    }

    private func performOrbPress() {
        onOrbPressForTesting?()
        guard MicroIndicatorPhase.from(coordinator.state).isVoiceReactive else { return }
        handleSliverAction()
    }

    private func handleSliverAction() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let phase = MicroIndicatorPhase.from(coordinator.state)
            if phase == .command {
                await appState.endCommandMode()
                return
            }
            let mode = coordinator.recordingMode
            if mode == .memo {
                if coordinator.recordingLocked {
                    await appState.endMemo()
                } else {
                    await appState.lockCurrentRecording()
                }
                return
            }
            let isToggleMode = appState.settingsManager.hotkeyMode.normalized == .toggle
            if coordinator.recordingLocked || isToggleMode {
                await appState.endDictation()
            } else {
                await appState.lockCurrentRecording()
            }
        }
    }
}
