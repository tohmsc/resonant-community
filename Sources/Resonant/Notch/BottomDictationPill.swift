import AppKit
import CoreText
import Observation
import os
import QuartzCore
import SwiftUI

final class NonActivatingPillPanel: NSPanel {
    var allowsUnconstrainedFrame = false
    var onSendEvent: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        allowsUnconstrainedFrame ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }

    override func sendEvent(_ event: NSEvent) {
        if onSendEvent?(event) == true {
            return
        }
        super.sendEvent(event)
    }
}

private final class PillTrackingContainerView: NSView {
    /// The pointer entered, moved inside, or exited the panel bounds.
    var onPointerMoved: (() -> Void)?

    private var trackingArea: NSTrackingArea?

    func refreshTrackingArea() {
        rebuildTrackingArea()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        rebuildTrackingArea()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        rebuildTrackingArea()
    }

    override func mouseEntered(with event: NSEvent) {
        onPointerMoved?()
    }

    override func mouseExited(with event: NSEvent) {
        onPointerMoved?()
    }

    override func mouseMoved(with event: NSEvent) {
        onPointerMoved?()
    }

    private func rebuildTrackingArea() {
        let shouldBeActive = window?.isVisible == true
        if !shouldBeActive {
            if let trackingArea {
                removeTrackingArea(trackingArea)
                self.trackingArea = nil
            }
            return
        }
        if trackingArea != nil { return }

        // Track the entire panel while visible so moving out of the pill into
        // transparent padding (even while another app is active) still fires
        // exit/move callbacks and restores click-through immediately.
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }
}

struct BottomPillHitRegion: Equatable, Sendable {
    var pill: CGRect = .zero
    var interactiveMenu: CGRect = .zero

    var isEmpty: Bool { pill.isEmpty && interactiveMenu.isEmpty }

    var boundingFrame: CGRect {
        if pill.isEmpty { return interactiveMenu }
        if interactiveMenu.isEmpty { return pill }
        return pill.union(interactiveMenu)
    }

    /// The vertical glass neck connecting `pill` and `interactiveMenu` along their horizontal
    /// overlap only, so points under overhanging menu corners remain click-through.
    var interactiveNeck: CGRect {
        guard !pill.isEmpty, !interactiveMenu.isEmpty else { return .zero }
        let overlapMinX = max(pill.minX, interactiveMenu.minX)
        let overlapMaxX = min(pill.maxX, interactiveMenu.maxX)
        guard overlapMaxX > overlapMinX else { return .zero }
        if pill.minY >= interactiveMenu.maxY {
            return CGRect(
                x: overlapMinX,
                y: interactiveMenu.maxY - 1,
                width: overlapMaxX - overlapMinX,
                height: (pill.minY - interactiveMenu.maxY) + 2
            )
        }
        if interactiveMenu.minY >= pill.maxY {
            return CGRect(
                x: overlapMinX,
                y: pill.maxY - 1,
                width: overlapMaxX - overlapMinX,
                height: (interactiveMenu.minY - pill.maxY) + 2
            )
        }
        return .zero
    }

    func contains(_ canvasPoint: CGPoint, allowsMenu: Bool) -> Bool {
        if !pill.isEmpty, pill.contains(canvasPoint) {
            return true
        }
        if allowsMenu, !interactiveMenu.isEmpty {
            if interactiveMenu.contains(canvasPoint) {
                return true
            }
            let neck = interactiveNeck
            if !neck.isEmpty, neck.contains(canvasPoint) {
                return true
            }
        }
        return false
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
    /// The whisper the Glass pill is still taking back in (its drop's
    /// return, then the pulse), once the prompt itself is gone.
    var renderedWhisperAbsorption: NotchCoordinator.LearningWhisperAbsorption?
    var modelDownloadState: BottomPillModelDownloadState? = nil
    var meetingState: GlassPillMeetingState? = nil
    /// Glass layout: which hover menu is out. Lives here so the controller,
    /// which tracks the pointer for the whole panel, can keep it open.
    let glassHover = GlassPillHoverModel()
    var isDragging = false
    var menuDirection: GlassPillGooShape.DropEdge = .above
    var availableLeftOverhang: CGFloat? = nil
    var availableRightOverhang: CGFloat? = nil
}

/// Dictation at the bottom centre of the screen, for people who'd rather look
/// down than up (or have no notch). Same states as the notch strip: how the
/// hotkey is held, which mic, live words, transcribing, and errors with their
/// fix. Settings › "Show dictation at the bottom of the screen".
@MainActor
final class BottomDictationPillController {
    struct ScreenTopologyEntry: Equatable, Sendable {
        let displayID: CGDirectDisplayID
        let frame: CGRect
        let visibleFrame: CGRect
    }

    static func currentScreenTopology() -> [ScreenTopologyEntry] {
        NSScreen.screens.map { screen in
            ScreenTopologyEntry(
                displayID: screen.displayID,
                frame: screen.frame,
                visibleFrame: screen.visibleFrame
            )
        }
    }

    private struct PillDrag {
        let startMouse: CGPoint
        let startPanelOrigin: CGPoint
        let startPillOrigin: CGPoint
        let pillSize: CGSize
        let startScreenDisplayID: CGDirectDisplayID?
        var moved = false
    }

    private let coordinator: NotchCoordinator
    private unowned let appState: AppState
    private let presentation = BottomPillPresentationModel()
    private let targetScreenCache: NotchScreenCache<Int?, NSScreen?>
    private let screenTopologyCache: NotchScreenCache<Bool, [ScreenTopologyEntry]>

    private var panel: NonActivatingPillPanel?
    private var containerView: PillTrackingContainerView?
    private var hitRegionInHost = BottomPillHitRegion()
    private var pillBodyFrameInHost: CGRect = .zero
    private var pillClampSizeInHost: CGSize = .zero
    private var isAnimatingPanelFrame = false
    private var panelAnimationToken = 0
    private var orderOutTask: Task<Void, Never>?
    private var interactiveWatchdogTask: Task<Void, Never>?
    private var deferredMouseUpRecheckTask: Task<Void, Never>?
    private var globalEntryMonitor: Any?
    private var localEntryMonitor: Any?
    private var isActive = false
    private var isObservingScreenCache = false
    private var isObservingEnvironment = false
    private var lastPinnedDisplayId: Int?
    private var lastScreenDisplayID: CGDirectDisplayID?
    private var lastAppliedPosition: CGPoint?
    private var lastAppliedLayout: BottomPillLayout?
    private var preferPointerTarget = false
    private var preferredPointerDisplayID: CGDirectDisplayID?
    private let spaceObserver = IndicatorSpaceTransitionObserver()
    private var isExternallyDriven = false
    private var externallyActiveForSelection = true
    private var externallyProvidedModelTransfer: IndicatorModelTransferState?
    private var pillDrag: PillDrag?
    private var isDispatchingSyntheticCancel = false
    /// Where the pointer is on screen. Tests put it where they need it.
    var pointerLocationProvider: () -> CGPoint = { NSEvent.mouseLocation }
    var pressedMouseButtonsProvider: () -> Int = { NSEvent.pressedMouseButtons }

    nonisolated static var panelWindowLevel: NSWindow.Level {
        IndicatorOverlayWindowSupport.panelWindowLevel
    }
    nonisolated static let shadowBottomPadding: CGFloat = 12
    nonisolated static let shadowBleed: CGFloat = 12
    nonisolated static let shadowRadius: CGFloat = 4
    nonisolated static let shadowOffsetY: CGFloat = 2
    nonisolated static let insertionOffsetY: CGFloat = 2
    nonisolated static let panelSize = CGSize(width: 600, height: 210)

    init(
        coordinator: NotchCoordinator,
        appState: AppState,
        screenTopologyProvider: @escaping () -> [ScreenTopologyEntry] = BottomDictationPillController.currentScreenTopology
    ) {
        self.coordinator = coordinator
        self.appState = appState
        self.targetScreenCache = NotchScreenCache(
            invalidatingOn: NotchWindowManager.targetScreenInvalidationTriggers
        ) { pinnedDisplayId in
            Self.resolveTargetScreen(pinnedDisplayId: pinnedDisplayId, preferPointer: false)
        }
        self.screenTopologyCache = NotchScreenCache(
            invalidatingOn: [
                (NotificationCenter.default, NSApplication.didChangeScreenParametersNotification),
                (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification),
                (NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification),
            ]
        ) { _ in
            screenTopologyProvider()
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
        let shouldHideTooltips: Bool
    }

    nonisolated static func evaluatePointerMove(
        currentlyIgnoringMouseEvents: Bool,
        pointerInsidePill: Bool
    ) -> PointerMoveOutcome {
        if currentlyIgnoringMouseEvents {
            if pointerInsidePill {
                return PointerMoveOutcome(
                    ignoresMouseEvents: false,
                    shouldRefreshTrackingArea: true,
                    shouldHideTooltips: false
                )
            }
            return PointerMoveOutcome(
                ignoresMouseEvents: true,
                shouldRefreshTrackingArea: false,
                shouldHideTooltips: false
            )
        } else {
            if !pointerInsidePill {
                return PointerMoveOutcome(
                    ignoresMouseEvents: true,
                    shouldRefreshTrackingArea: false,
                    shouldHideTooltips: true
                )
            }
            return PointerMoveOutcome(
                ignoresMouseEvents: false,
                shouldRefreshTrackingArea: false,
                shouldHideTooltips: false
            )
        }
    }

    private func makeConfiguredPanel() -> NonActivatingPillPanel {
        let panel = NonActivatingPillPanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        IndicatorOverlayWindowSupport.configureFloatingPanel(panel, level: Self.panelWindowLevel)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = false
        panel.hidesOnDeactivate = false
        panel.tabbingMode = .disallowed
        panel.sharingType = .none // like the notch: never in screen shares
        panel.allowsUnconstrainedFrame = true
        panel.onSendEvent = { [weak self] event in
            self?.handlePanelEvent(event) ?? false
        }
        return panel
    }

    private func recreatePanelPreservingContent() {
        guard let oldPanel = panel, let container = containerView else { return }
        let frame = oldPanel.frame
        let wasMouseIgnored = oldPanel.ignoresMouseEvents
        oldPanel.onSendEvent = nil
        oldPanel.contentView = nil
        oldPanel.orderOut(nil)
        oldPanel.close()

        let replacement = makeConfiguredPanel()
        replacement.contentView = container
        replacement.setFrame(frame, display: true)
        replacement.ignoresMouseEvents = wasMouseIgnored
        self.panel = replacement
        _ = IndicatorOverlayWindowSupport.presentFloatingPanel(
            replacement,
            level: Self.panelWindowLevel,
            forceSpaceReattach: true
        )
        container.refreshTrackingArea()
        updateTrackingRect()
    }

    func setup(externallyDriven: Bool = false) {
        guard panel == nil else { return }
        isExternallyDriven = externallyDriven
        isActive = true

        let panel = makeConfiguredPanel()

        let container = PillTrackingContainerView(frame: NSRect(origin: .zero, size: Self.panelSize))
        container.autoresizingMask = [.width, .height]
        container.onPointerMoved = { [weak self] in
            self?.handlePointerMoved()
        }

        presentation.glassHover.onOpenStateChanged = { [weak self] in
            self?.syncInteractiveMouseAcceptance()
        }

        let rootView = Self.pillRootView(
            coordinator: coordinator,
            presentation: presentation,
            appState: appState,
            onPillFrameChange: { [weak self] _ in },
            onPillBodyFrameChange: { [weak self] frame in
                self?.handlePillBodyFrameChange(frame)
            },
            onPillClampSizeChange: { [weak self] size in
                self?.handlePillClampSizeChange(size)
            },
            onHitRegionChange: { [weak self] region in
                self?.handleHitRegionChange(region)
            }
        )

        let host = FirstMouseHostingView(rootView: rootView)
        host.sizingOptions = []
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        panel.contentView = container

        self.containerView = container
        self.panel = panel

        if !isObservingScreenCache {
            targetScreenCache.startObserving()
            screenTopologyCache.startObserving()
            isObservingScreenCache = true
        }
        update()
        if !externallyDriven {
            observe()
        }
    }

    /// The view the panel hosts: the shipping pill, bound to `appState`.
    /// The indicator capture harness (Tests/ResonantTests/IndicatorCapture)
    /// hosts exactly this, so the clips in Settings show the real pill.
    static func pillRootView(
        coordinator: NotchCoordinator,
        presentation: BottomPillPresentationModel,
        appState: AppState,
        alwaysShow: Bool = false,
        onPillFrameChange: @escaping (CGRect) -> Void = { _ in },
        onPillBodyFrameChange: @escaping (CGRect) -> Void = { _ in },
        onPillClampSizeChange: @escaping (CGSize) -> Void = { _ in },
        onHitRegionChange: @escaping (BottomPillHitRegion) -> Void = { _ in }
    ) -> some View {
        BottomDictationPill(
            coordinator: coordinator,
            alwaysShow: alwaysShow,
            presentation: presentation,
            onPillFrameChange: onPillFrameChange,
            onPillBodyFrameChange: onPillBodyFrameChange,
            onPillClampSizeChange: onPillClampSizeChange,
            onHitRegionChange: onHitRegionChange
        )
        .environment(appState)
    }

    func teardown() {
        isActive = false
        isExternallyDriven = false
        externallyActiveForSelection = true
        externallyProvidedModelTransfer = nil
        if pillDrag?.moved == true {
            NSCursor.arrow.set()
        }
        pillDrag = nil
        isDispatchingSyntheticCancel = false
        panelAnimationToken &+= 1
        isAnimatingPanelFrame = false
        orderOutTask?.cancel()
        orderOutTask = nil
        interactiveWatchdogTask?.cancel()
        interactiveWatchdogTask = nil
        deferredMouseUpRecheckTask?.cancel()
        deferredMouseUpRecheckTask = nil
        isObservingEnvironment = false
        spaceObserver.stop()
        if isObservingScreenCache {
            targetScreenCache.stopObserving()
            screenTopologyCache.stopObserving()
            isObservingScreenCache = false
        }
        lastPinnedDisplayId = nil
        lastScreenDisplayID = nil
        lastAppliedPosition = nil
        lastAppliedLayout = nil
        preferPointerTarget = false
        preferredPointerDisplayID = nil
        FloatingTooltipPresenter.shared.hideAll()
        presentation.isPresented = false
        setDragging(false)
        presentation.menuDirection = .above
        presentation.availableLeftOverhang = nil
        presentation.availableRightOverhang = nil
        presentation.renderedLearningPrompt = nil
        presentation.renderedLearningCountdown = nil
        presentation.renderedLearningHovered = false
        presentation.modelDownloadState = nil
        presentation.meetingState = nil
        presentation.glassHover.onOpenStateChanged = nil
        presentation.glassHover.close(immediately: true)
        setEntryMonitorsInstalled(false)
        setIgnoresMouseEvents(true)
        containerView?.refreshTrackingArea()
        panel?.onSendEvent = nil
        panel?.close()
        panel = nil
        containerView = nil
        hitRegionInHost = BottomPillHitRegion()
        pillBodyFrameInHost = .zero
        pillClampSizeInHost = .zero
    }

    func render(snapshot: IndicatorVisualizationSnapshot, isActiveForSelection: Bool) {
        externallyActiveForSelection = isActiveForSelection
        externallyProvidedModelTransfer = snapshot.modelTransfer
        update()
    }

    func repositionForDisplayChange() {
        preferPointerTarget = false
        preferredPointerDisplayID = nil
        targetScreenCache.invalidate()
        screenTopologyCache.invalidate()
        syncVisiblePanelScreenAndZOrder()
    }

    nonisolated static func hostsMeetingIndicator(
        dictationStyle: DictationIndicatorStyle,
        bottomPillLayout: BottomPillLayout,
        meetingStyle: MeetingIndicatorStyle,
        notchHidden: Bool
    ) -> Bool {
        dictationStyle == .bottomPill
            && bottomPillLayout == .glass
            && meetingStyle.resolved(notchHidden: notchHidden) == .screenEdge
    }

    nonisolated static func resolveMeetingState(
        hostsMeetingIndicator: Bool,
        phase: MeetingCompanionState.Phase,
        title: String?,
        errorMessage: String?,
        errorSubtype: NotchOverlayState.ErrorSubtype?,
        audioHealthMessage: String?,
        audioHealthSubtype: NotchOverlayState.ErrorSubtype?,
        isRecorderStarting: Bool,
        isRecorderRecording: Bool,
        isRecorderPaused: Bool,
        canRetryFailedMeeting: Bool,
        lastSavedWordCount: Int? = nil,
        alreadyOpened: Bool = false,
        isStartCancelled: Bool = false
    ) -> GlassPillMeetingState? {
        guard hostsMeetingIndicator else { return nil }

        switch phase {
        case .error:
            let message = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .error(
                message: (message?.isEmpty == false ? message! : "Couldn't start meeting recording"),
                subtype: errorSubtype,
                canRetry: canRetryFailedMeeting
            )
        case .recording:
            return .recording(
                title: title,
                isPaused: isRecorderPaused,
                healthWarning: audioHealthMessage,
                healthSubtype: audioHealthSubtype
            )
        case .starting:
            guard !isStartCancelled else { return nil }
            if isRecorderRecording {
                return .recording(
                    title: title,
                    isPaused: isRecorderPaused,
                    healthWarning: audioHealthMessage,
                    healthSubtype: audioHealthSubtype
                )
            }
            return .starting(title: title)
        case .processing:
            if isRecorderRecording {
                return .recording(
                    title: title,
                    isPaused: isRecorderPaused,
                    healthWarning: audioHealthMessage,
                    healthSubtype: audioHealthSubtype
                )
            }
            return .saving(title: title)
        case .saved:
            if isRecorderRecording {
                return .recording(
                    title: title,
                    isPaused: isRecorderPaused,
                    healthWarning: audioHealthMessage,
                    healthSubtype: audioHealthSubtype
                )
            }
            return .saved(title: title, wordCount: lastSavedWordCount ?? 0, alreadyOpened: alreadyOpened)
        case .hidden, .detecting:
            guard !isStartCancelled else { return nil }
            if isRecorderRecording {
                return .recording(
                    title: title,
                    isPaused: isRecorderPaused,
                    healthWarning: audioHealthMessage,
                    healthSubtype: audioHealthSubtype
                )
            }
            if isRecorderStarting {
                return .starting(title: title)
            }
            return nil
        }
    }

    private func currentMeetingState() -> GlassPillMeetingState? {
        let settings = appState.settingsManager
        let hosts = Self.hostsMeetingIndicator(
            dictationStyle: settings.dictationIndicatorStyle,
            bottomPillLayout: settings.bottomPillLayout,
            meetingStyle: settings.meetingIndicatorStyle,
            notchHidden: settings.notchHidden
        )
        let companion = appState.meetingCompanionState
        let manager = appState.meetingRecorderManager
        return Self.resolveMeetingState(
            hostsMeetingIndicator: hosts,
            phase: companion.phase,
            title: companion.title,
            errorMessage: companion.errorMessage,
            errorSubtype: companion.errorSubtype,
            audioHealthMessage: companion.audioHealthMessage,
            audioHealthSubtype: companion.audioHealthSubtype,
            isRecorderStarting: manager?.isStartingSession == true,
            isRecorderRecording: manager?.isRecording == true,
            isRecorderPaused: manager?.isPaused == true,
            canRetryFailedMeeting: appState.canRetryLastFailedMeeting,
            lastSavedWordCount: companion.lastSavedWordCount,
            alreadyOpened: appState.lastSavedMeetingAutoOpened,
            isStartCancelled: appState.isCancellingMeetingStart
        )
    }

    @MainActor
    static func shouldPresent(
        style: DictationIndicatorStyle,
        state: NotchOverlayState,
        showsLearningPrompt: Bool,
        isOverlayReadyForPresentation: Bool,
        hasModelDownloadState: Bool = false,
        hasActiveMeeting: Bool = false,
        hasModelStatus: Bool = false
    ) -> Bool {
        guard style == .bottomPill, (isOverlayReadyForPresentation || hasActiveMeeting) else { return false }
        return NotchCoordinator.isDictationFlowState(state)
            || showsLearningPrompt
            || hasModelDownloadState
            || hasActiveMeeting
            || hasModelStatus
    }

    var isPanelVisibleForTesting: Bool {
        panel?.isVisible ?? false
    }

    var panelForTesting: NSPanel? { panel }
    var isPresentedForTesting: Bool { presentation.isPresented }
    var glassHoverForTesting: GlassPillHoverModel { presentation.glassHover }
    var pillFrameInHostForTesting: CGRect { hitRegionInHost.boundingFrame }
    var hitRegionInHostForTesting: BottomPillHitRegion { hitRegionInHost }
    var pillBodyFrameInHostForTesting: CGRect { pillBodyFrameInHost }
    var menuDirectionForTesting: GlassPillGooShape.DropEdge { presentation.menuDirection }
    var isDraggingForTesting: Bool { presentation.isDragging }

    private func observe() {
        guard isActive else { return }
        withObservationTracking {
            let isReady = appState.isOverlayReadyForPresentation
            let style = appState.settingsManager.dictationIndicatorStyle
            if style == .bottomPill {
                _ = appState.settingsManager.bottomPillLayout
                _ = appState.settingsManager.bottomPillPosition
                _ = appState.settingsManager.meetingIndicatorStyle
                _ = appState.settingsManager.notchHidden
                _ = appState.meetingCompanionState.phase
                _ = appState.meetingCompanionState.title
                _ = appState.meetingCompanionState.audioHealthMessage
                _ = appState.meetingCompanionState.audioHealthSubtype
                _ = appState.meetingCompanionState.errorMessage
                _ = appState.meetingCompanionState.errorSubtype
                _ = appState.meetingCompanionState.lastSavedWordCount
                _ = appState.canRetryLastFailedMeeting
                _ = appState.isCancellingMeetingStart
                _ = appState.meetingFloatingNotesController.isVisible
                if let meetingRecorder = appState.meetingRecorderManager {
                    _ = meetingRecorder.isRecording
                    _ = meetingRecorder.isStartingSession
                    _ = meetingRecorder.isPaused
                    _ = meetingRecorder.activeMicrophoneName
                    _ = meetingRecorder.activeSystemAudioDeviceName
                    _ = meetingRecorder.captureMode
                    if appState.meetingCompanionState.phase == .processing {
                        _ = meetingRecorder.notepad.processingHeadline
                        _ = meetingRecorder.notepad.processingStages
                    }
                }
                if panel?.isVisible == true || presentation.isPresented {
                    _ = appState.settingsManager.pinnedDisplayId
                }
            }
            if isReady && style == .bottomPill {
                _ = coordinator.state
                _ = coordinator.commandAgentActivity
                _ = coordinator.activeLearningPrompt
                _ = coordinator.learningPromptSurface
                _ = coordinator.learningPromptCountdown
                _ = coordinator.isLearningPromptHovered
                _ = coordinator.learningWhisperAbsorption
                _ = coordinator.activePasteRecovery
                _ = coordinator.activeModelStatus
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
        let nextMeetingState = (effectiveStyle == .bottomPill && isStyleAllowed) ? currentMeetingState() : nil
        if presentation.meetingState != nextMeetingState {
            presentation.meetingState = nextMeetingState
        }
        let showsLearning = (effectiveStyle == .bottomPill)
            && isStyleAllowed
            && coordinator.showsLearningPromptInBottomPill
        // The Glass pill stays a moment longer for the whisper's return.
        let whisperAbsorption = (effectiveStyle == .bottomPill && isStyleAllowed) ? glassWhisperAbsorption : nil
        let shouldShow = isStyleAllowed && Self.shouldPresent(
            style: effectiveStyle,
            state: coordinator.state,
            showsLearningPrompt: showsLearning || whisperAbsorption != nil,
            isOverlayReadyForPresentation: isOverlayReady,
            hasModelDownloadState: downloadState != nil,
            hasActiveMeeting: nextMeetingState != nil,
            hasModelStatus: coordinator.activeModelStatus != nil
        )
        if shouldShow {
            orderOutTask?.cancel()
            orderOutTask = nil

            let wasVisible = panel.isVisible && presentation.isPresented
            if !isObservingScreenCache {
                targetScreenCache.startObserving()
                screenTopologyCache.startObserving()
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
            if presentation.renderedWhisperAbsorption != whisperAbsorption {
                presentation.renderedWhisperAbsorption = whisperAbsorption
            }

            let pinnedDisplayId = appState.settingsManager.pinnedDisplayId
            let position = appState.settingsManager.bottomPillPosition
            let layout = appState.settingsManager.bottomPillLayout
            let pinnedChanged = (lastPinnedDisplayId != pinnedDisplayId)
            let positionChanged = (lastAppliedPosition != position)
            let layoutChanged = (lastAppliedLayout != layout)
            if pinnedChanged || (positionChanged && BottomPillGeometry.isDefaultPosition(position)) {
                preferPointerTarget = false
                preferredPointerDisplayID = nil
                targetScreenCache.invalidate()
            }
            let resolvedTarget = targetScreenGeometry(pinnedDisplayId: pinnedDisplayId)
            if pillDrag == nil,
               !wasVisible
                || pinnedChanged
                || positionChanged
                || layoutChanged
                || resolvedTarget?.displayID != lastScreenDisplayID {
                lastPinnedDisplayId = pinnedDisplayId
                lastAppliedPosition = position
                lastAppliedLayout = layout
                if let resolvedTarget {
                    if let displayID = resolvedTarget.displayID {
                        lastScreenDisplayID = displayID
                    }
                    repositionPanel(
                        panel,
                        visibleFrame: resolvedTarget.visibleFrame,
                        animated: wasVisible && positionChanged && !pinnedChanged
                    )
                }
            }

            let wasPanelVisible = panel.isVisible
            if !wasPanelVisible {
                IndicatorOverlayWindowSupport.presentFloatingPanel(panel, level: Self.panelWindowLevel)
            } else if !panel.isOnActiveSpace {
                IndicatorOverlayWindowSupport.ensureVisiblePanelOnActiveSpace(
                    panel,
                    level: Self.panelWindowLevel,
                    observer: spaceObserver,
                    recreatePanel: { [weak self] in self?.recreatePanelPreservingContent() },
                    retryAction: { [weak self] in self?.syncVisiblePanelScreenAndZOrder() }
                )
            } else {
                IndicatorOverlayWindowSupport.configureFloatingPanel(panel, level: Self.panelWindowLevel)
                spaceObserver.resetRehomeBudget()
            }

            updateTrackingRect()
            syncInteractiveMouseAcceptance()

            if !presentation.isPresented {
                if wasPanelVisible {
                    presentation.isPresented = true
                    updateTrackingRect()
                    syncInteractiveMouseAcceptance()
                } else {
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
                                  showsLearningPrompt: self.coordinator.showsLearningPromptInBottomPill
                                      || self.glassWhisperAbsorption != nil,
                                  isOverlayReadyForPresentation: self.appState.isOverlayReadyForPresentation,
                                  hasModelDownloadState: self.presentation.modelDownloadState != nil,
                                  hasActiveMeeting: self.presentation.meetingState != nil,
                                  hasModelStatus: self.coordinator.activeModelStatus != nil
                              )
                        else { return }
                        self.presentation.isPresented = true
                        self.updateTrackingRect()
                        self.syncInteractiveMouseAcceptance()
                    }
                }
            }
        } else {
            if let drag = pillDrag {
                pillDrag = nil
                if drag.moved {
                    finishPillDrag(drag, animated: false, restorePointerTracking: false)
                } else {
                    setDragging(false)
                }
            }
            if isObservingEnvironment {
                isObservingEnvironment = false
                spaceObserver.stop()
            }
            preferPointerTarget = false
            preferredPointerDisplayID = nil
            if coordinator.isLearningPromptHovered && coordinator.learningPromptSurface == .bottomPill {
                coordinator.setLearningPromptHovered(false)
            }
            if presentation.isPresented {
                presentation.isPresented = false
            }
            presentation.glassHover.close(immediately: true)
            setEntryMonitorsInstalled(false)
            setIgnoresMouseEvents(true)
            containerView?.refreshTrackingArea()
            FloatingTooltipPresenter.shared.hideAll()

            guard panel.isVisible else {
                hitRegionInHost = BottomPillHitRegion()
                presentation.renderedLearningPrompt = nil
                presentation.renderedLearningCountdown = nil
                presentation.renderedLearningHovered = false
                presentation.renderedWhisperAbsorption = nil
                return
            }
            if orderOutTask == nil {
                let delayMs = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 110 : 150
                orderOutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard let self, !Task.isCancelled else { return }
                    self.orderOutTask = nil
                    guard !self.presentation.isPresented else { return }
                    self.setIgnoresMouseEvents(true)
                    self.panel?.orderOut(nil)
                    self.containerView?.refreshTrackingArea()
                    self.hitRegionInHost = BottomPillHitRegion()
                    self.pillBodyFrameInHost = .zero
                    self.presentation.renderedLearningPrompt = nil
                    self.presentation.renderedLearningCountdown = nil
                    self.presentation.renderedLearningHovered = false
                    self.presentation.renderedWhisperAbsorption = nil
                }
            }
        }
    }

    private func installEnvironmentObserversIfNeeded() {
        guard !isObservingEnvironment else { return }
        isObservingEnvironment = true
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
        if pillDrag == nil {
            let pinnedDisplayId = appState.settingsManager.pinnedDisplayId
            repositionPanel(panel, pinnedDisplayId: pinnedDisplayId)
        }
        IndicatorOverlayWindowSupport.ensureVisiblePanelOnActiveSpace(
            panel,
            level: Self.panelWindowLevel,
            observer: spaceObserver,
            recreatePanel: { [weak self] in self?.recreatePanelPreservingContent() },
            retryAction: { [weak self] in self?.syncVisiblePanelScreenAndZOrder() }
        )
    }

    func handleActivationPolicyChange() {
        guard isActive, let panel else { return }
        IndicatorOverlayWindowSupport.reassertPanelAfterActivationPolicyChange(
            panel,
            level: Self.panelWindowLevel
        )
        syncVisiblePanelScreenAndZOrder()
    }

    private func hasConnectedPinnedDisplay(_ pinnedDisplayId: Int?) -> Bool {
        guard let pinnedDisplayId else { return false }
        let cgId = CGDirectDisplayID(pinnedDisplayId)
        return screenTopologyCache.value(for: true).contains { $0.displayID == cgId }
    }

    private func targetScreenGeometry(pinnedDisplayId: Int?) -> (displayID: CGDirectDisplayID?, visibleFrame: CGRect)? {
        if let pinnedDisplayId {
            let cgId = CGDirectDisplayID(pinnedDisplayId)
            if let pinned = screenTopologyCache.value(for: true).first(where: { $0.displayID == cgId }) {
                return (pinned.displayID, pinned.visibleFrame)
            }
        }
        if preferPointerTarget && !hasConnectedPinnedDisplay(pinnedDisplayId) {
            let screens = screenTopologyCache.value(for: true)
            if let preferredPointerDisplayID,
               let match = screens.first(where: { $0.displayID == preferredPointerDisplayID }) {
                return (match.displayID, match.visibleFrame)
            }
            let mouseLocation = pointerLocationProvider()
            if let match = screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
                preferredPointerDisplayID = match.displayID
                return (match.displayID, match.visibleFrame)
            }
            if let fallback = Self.resolveTargetScreen(pinnedDisplayId: nil, preferPointer: true) {
                return (fallback.displayID, fallback.visibleFrame)
            }
            return nil
        }
        guard let screen = targetScreenCache.value(for: pinnedDisplayId) else { return nil }
        return (screen.displayID, screen.visibleFrame)
    }

    private func referencePillSize() -> CGSize {
        let metrics = BottomDictationPill.metrics(for: appState.settingsManager.bottomPillLayout)
        return CGSize(width: metrics.steadyWidth, height: metrics.steadyHeight)
    }

    private func effectiveClampSize(fallback: CGSize? = nil) -> CGSize? {
        let bodySize = !pillBodyFrameInHost.isEmpty ? pillBodyFrameInHost.size : (fallback ?? .zero)
        let width = max(bodySize.width, pillClampSizeInHost.width)
        let height = max(bodySize.height, pillClampSizeInHost.height)
        guard width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    private func currentPanelVisibleFrame() -> CGRect? {
        if let lastScreenDisplayID,
           let match = screenTopologyCache.value(for: true).first(where: { $0.displayID == lastScreenDisplayID }) {
            return match.visibleFrame
        }
        return targetScreenGeometry(pinnedDisplayId: appState.settingsManager.pinnedDisplayId)?.visibleFrame
    }

    private func repositionPanel(_ panel: NonActivatingPillPanel, pinnedDisplayId: Int?) {
        guard let target = targetScreenGeometry(pinnedDisplayId: pinnedDisplayId) else { return }
        if let displayID = target.displayID {
            lastScreenDisplayID = displayID
        }
        repositionPanel(panel, visibleFrame: target.visibleFrame)
    }

    private func repositionPanel(
        _ panel: NonActivatingPillPanel,
        visibleFrame: CGRect,
        animated: Bool = false
    ) {
        let placement = BottomPillGeometry.resolvePlacement(
            normalized: appState.settingsManager.bottomPillPosition,
            referencePillSize: referencePillSize(),
            actualPillSize: effectiveClampSize(),
            panelSize: Self.panelSize,
            visibleFrame: visibleFrame
        )
        applyResolvedPlacement(
            placement,
            to: panel,
            currentPillRectForFlip: currentVisiblePillRect(in: panel),
            animated: animated
        )
    }

    private func currentVisiblePillRect(in panel: NonActivatingPillPanel) -> CGRect? {
        guard panel.isVisible, let containerView, !pillBodyFrameInHost.isEmpty else { return nil }
        let local = Self.pillRectInAppKitView(
            pillFrameInTopLeftHost: pillBodyFrameInHost,
            containerHeight: containerView.bounds.height
        )
        guard !local.isEmpty else { return nil }
        return local.offsetBy(dx: panel.frame.minX, dy: panel.frame.minY)
    }

    private func cancelInFlightPanelAnimation(
        on panel: NonActivatingPillPanel,
        origin: CGPoint? = nil
    ) {
        panelAnimationToken &+= 1
        let targetOrigin = origin ?? panel.frame.origin
        if isAnimatingPanelFrame {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                panel.animator().setFrame(NSRect(origin: targetOrigin, size: Self.panelSize), display: true)
            }
            isAnimatingPanelFrame = false
        } else if origin != nil {
            panel.setFrameOrigin(targetOrigin)
        }
    }

    private func applyResolvedPlacement(
        _ placement: BottomPillGeometry.ResolvedPlacement,
        to panel: NonActivatingPillPanel,
        currentPillRectForFlip: CGRect?,
        animated: Bool
    ) {
        if presentation.availableLeftOverhang != placement.availableLeftOverhang {
            presentation.availableLeftOverhang = placement.availableLeftOverhang
        }
        if presentation.availableRightOverhang != placement.availableRightOverhang {
            presentation.availableRightOverhang = placement.availableRightOverhang
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let didFlipDirection = presentation.menuDirection != placement.menuDirection
        if didFlipDirection {
            let preFlipOrigin: CGPoint = if animated && !reduceMotion, let currentPillRectForFlip {
                BottomPillGeometry.panelOrigin(
                    forPillRect: currentPillRectForFlip,
                    panelSize: Self.panelSize,
                    menuDirection: placement.menuDirection
                )
            } else {
                placement.panelOrigin
            }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                presentation.menuDirection = placement.menuDirection
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cancelInFlightPanelAnimation(on: panel, origin: preFlipOrigin)
            panel.contentView?.layoutSubtreeIfNeeded()
            CATransaction.commit()
        }

        let didMove = abs(panel.frame.origin.x - placement.panelOrigin.x) > 0.5
            || abs(panel.frame.origin.y - placement.panelOrigin.y) > 0.5
        if didMove {
            if animated && !reduceMotion {
                panelAnimationToken &+= 1
                let expectedToken = panelAnimationToken
                isAnimatingPanelFrame = true
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.2
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1)
                    panel.animator().setFrame(NSRect(origin: placement.panelOrigin, size: Self.panelSize), display: true)
                } completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.isActive,
                              self.pillDrag == nil,
                              self.panelAnimationToken == expectedToken else { return }
                        self.isAnimatingPanelFrame = false
                        self.containerView?.refreshTrackingArea()
                        self.handlePointerMoved()
                    }
                }
            } else {
                cancelInFlightPanelAnimation(on: panel, origin: placement.panelOrigin)
                containerView?.refreshTrackingArea()
                syncInteractiveMouseAcceptance()
            }
        } else {
            if isAnimatingPanelFrame {
                cancelInFlightPanelAnimation(on: panel, origin: placement.panelOrigin)
            }
            if didFlipDirection {
                containerView?.refreshTrackingArea()
                syncInteractiveMouseAcceptance()
            }
        }
    }

    /// The pill on screen (or where it appears), so recovery hints come out of it, not the pointer.
    func indicatorAnchor() -> (rect: CGRect, edge: FloatingTooltipEdge)? {
        let edge: FloatingTooltipEdge = presentation.menuDirection == .below ? .below : .above
        let bounding = hitRegionInHost.boundingFrame
        if let panel, let containerView, panel.isVisible {
            let hostFrame = !pillBodyFrameInHost.isEmpty ? pillBodyFrameInHost : bounding
            if !hostFrame.isEmpty {
                let local = Self.pillRectInAppKitView(
                    pillFrameInTopLeftHost: hostFrame,
                    containerHeight: containerView.bounds.height
                )
                return (local.offsetBy(dx: panel.frame.minX, dy: panel.frame.minY), edge)
            }
        }
        guard let visibleFrame = targetScreenGeometry(pinnedDisplayId: appState.settingsManager.pinnedDisplayId)?.visibleFrame else {
            return nil
        }
        let placement = BottomPillGeometry.resolvePlacement(
            normalized: appState.settingsManager.bottomPillPosition,
            referencePillSize: referencePillSize(),
            panelSize: Self.panelSize,
            visibleFrame: visibleFrame
        )
        return (
            placement.pillRect,
            placement.menuDirection == .below ? .below : .above
        )
    }

    private func handleHitRegionChange(_ region: BottomPillHitRegion) {
        hitRegionInHost = region
        updateTrackingRect()
        syncInteractiveMouseAcceptance()
    }

    private func handlePillBodyFrameChange(_ frame: CGRect) {
        let sizeChanged = abs(pillBodyFrameInHost.width - frame.width) > 0.5
            || abs(pillBodyFrameInHost.height - frame.height) > 0.5
        pillBodyFrameInHost = frame
        guard sizeChanged, pillDrag == nil, let panel, panel.isVisible, !frame.isEmpty,
              let visibleFrame = currentPanelVisibleFrame() else {
            return
        }
        repositionPanel(panel, visibleFrame: visibleFrame, animated: false)
    }

    private func handlePillClampSizeChange(_ size: CGSize) {
        let sizeChanged = abs(pillClampSizeInHost.width - size.width) > 0.5
            || abs(pillClampSizeInHost.height - size.height) > 0.5
        pillClampSizeInHost = size
        guard sizeChanged, pillDrag == nil, let panel, panel.isVisible,
              size.width > 0, size.height > 0,
              let visibleFrame = currentPanelVisibleFrame() else {
            return
        }
        repositionPanel(panel, visibleFrame: visibleFrame, animated: false)
    }

    private func updateTrackingRect() {
        guard let panel, let containerView else { return }
        guard panel.isVisible, presentation.isPresented, !hitRegionInHost.isEmpty else {
            setIgnoresMouseEvents(true)
            setEntryMonitorsInstalled(false)
            containerView.refreshTrackingArea()
            return
        }

        containerView.refreshTrackingArea()
        setEntryMonitorsInstalled(true)
    }

    /// A window with ignoresMouseEvents = true gets no tracking-area events,
    /// so the tracking area alone can never turn hover on. While the pill is
    /// visible, global + local mouse monitors detect when the pointer enters
    /// the visible pill (whether Resonant is background or frontmost) and flip
    /// the panel interactive + enable `acceptsMouseMovedEvents` + refresh the
    /// full-panel tracking area, and restore click-through the moment it leaves.
    private func setEntryMonitorsInstalled(_ installed: Bool) {
        let moveEvents = IndicatorOverlayWindowSupport.pointerMoveAndMouseUpEventMask
        if installed {
            if globalEntryMonitor == nil {
                globalEntryMonitor = NSEvent.addGlobalMonitorForEvents(matching: moveEvents) { [weak self] event in
                    let type = event.type
                    let buttonNumber = event.buttonNumber
                    MainActor.assumeIsolated {
                        self?.handlePointerEvent(type: type, buttonNumber: buttonNumber)
                    }
                }
            }
            if localEntryMonitor == nil {
                localEntryMonitor = NSEvent.addLocalMonitorForEvents(matching: moveEvents) { [weak self] event in
                    let type = event.type
                    let buttonNumber = event.buttonNumber
                    MainActor.assumeIsolated {
                        self?.handlePointerEvent(type: type, buttonNumber: buttonNumber)
                    }
                    return event
                }
            }
        } else {
            deferredMouseUpRecheckTask?.cancel()
            deferredMouseUpRecheckTask = nil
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

    func handlePointerEvent(type: NSEvent.EventType, buttonNumber: Int = 0) {
        let pressed = pressedMouseButtonsProvider()
        if pressed == 0 {
            deferredMouseUpRecheckTask?.cancel()
            deferredMouseUpRecheckTask = nil
        }
        handlePointerMoved(anyMouseButtonDown: pressed != 0)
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
                    return panel.isVisible && self.presentation.isPresented && panel.ignoresMouseEvents
                },
                pressedButtons: { [weak self] in
                    self?.pressedMouseButtonsProvider() ?? 0
                },
                onReleased: { [weak self] in
                    self?.handlePointerMoved(anyMouseButtonDown: false)
                }
            )
            guard let self, !Task.isCancelled else { return }
            self.deferredMouseUpRecheckTask = nil
        }
    }

    /// The pointer moved, anywhere on screen. Decides whether the panel
    /// takes the mouse, and tells the Glass layout where the pointer is.
    func handlePointerMoved(anyMouseButtonDown: Bool? = nil) {
        guard pillDrag == nil else { return }
        guard let panel, let containerView else { return }
        let mouseLocation = pointerLocationProvider()
        let screens = screenTopologyCache.value(for: true)
        let hasConnectedPinnedDisplay = appState.settingsManager.pinnedDisplayId.map { id in
            let cgId = CGDirectDisplayID(id)
            return screens.contains { $0.displayID == cgId }
        } ?? false
        if !hasConnectedPinnedDisplay {
            let pointerScreen = screens.first(where: {
                NSMouseInRect(mouseLocation, $0.frame, false)
            })
            if let pointerScreen, pointerScreen.displayID != lastScreenDisplayID {
                preferPointerTarget = true
                preferredPointerDisplayID = pointerScreen.displayID
                lastScreenDisplayID = pointerScreen.displayID
                repositionPanel(panel, visibleFrame: pointerScreen.visibleFrame)
                IndicatorOverlayWindowSupport.presentFloatingPanel(panel, level: Self.panelWindowLevel)
            }
        }
        let anyDown = anyMouseButtonDown ?? (pressedMouseButtonsProvider() != 0)
        syncInteractiveMouseAcceptance(anyMouseButtonDown: anyDown)
        let suppressingExternalDrag = panel.ignoresMouseEvents && anyDown
        // A part of the pill under the pointer opens its menu now, on the
        // same event that made the panel take the mouse; the menu's frame
        // then joins `hitRegionInHost`, so the way up to its rows is inside.
        presentation.glassHover.pointerMoved(
            to: panel.isVisible && presentation.isPresented && !suppressingExternalDrag
                ? Self.canvasPoint(
                    mouseInScreen: mouseLocation,
                    panelFrame: panel.frame,
                    containerHeight: containerView.bounds.height
                )
                : nil
        )
    }

    /// The whisper the Glass layout is still taking back in. The classic
    /// card has no drop to return and no mark to pulse.
    private var glassWhisperAbsorption: NotchCoordinator.LearningWhisperAbsorption? {
        guard appState.settingsManager.bottomPillLayout == .glass else { return nil }
        return coordinator.learningWhisperAbsorptionForBottomPill
    }

    private func isPointerInsideInteractiveRegion(at screenPoint: CGPoint) -> Bool {
        guard let panel,
              let containerView,
              panel.isVisible,
              presentation.isPresented,
              !hitRegionInHost.isEmpty,
              panel.frame.contains(screenPoint) else {
            return false
        }
        let canvas = Self.canvasPoint(
            mouseInScreen: screenPoint,
            panelFrame: panel.frame,
            containerHeight: containerView.bounds.height
        )
        return hitRegionInHost.contains(canvas, allowsMenu: presentation.glassHover.isOpen)
    }

    func syncInteractiveMouseAcceptance(anyMouseButtonDown: Bool? = nil) {
        guard pillDrag == nil else { return }
        guard let panel else { return }
        let anyDown = anyMouseButtonDown ?? (pressedMouseButtonsProvider() != 0)
        let inside = isPointerInsideInteractiveRegion(at: pointerLocationProvider())
        if panel.ignoresMouseEvents && anyDown {
            // Never hijack an external drag (e.g. window resize/text selection)
            // as it passes over the indicator.
            return
        }
        let outcome = Self.evaluatePointerMove(
            currentlyIgnoringMouseEvents: panel.ignoresMouseEvents,
            pointerInsidePill: inside
        )
        setIgnoresMouseEvents(outcome.ignoresMouseEvents)
        if outcome.shouldHideTooltips {
            FloatingTooltipPresenter.shared.hideAll()
        }
        if outcome.shouldRefreshTrackingArea {
            containerView?.refreshTrackingArea()
        }
    }

    private func setIgnoresMouseEvents(_ ignores: Bool) {
        if ignores {
            FloatingTooltipPresenter.shared.hideAll()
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
                containerView?.refreshTrackingArea()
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
                guard let panel = self.panel, panel.isVisible, !panel.ignoresMouseEvents else {
                    self.interactiveWatchdogTask = nil
                    break
                }
                self.syncInteractiveMouseAcceptance()
            }
        }
    }

    // MARK: - Dragging

    nonisolated static func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }

    private func resolveDragScreen(at point: CGPoint, fallbackRect: CGRect? = nil) -> ScreenTopologyEntry? {
        let screens = screenTopologyCache.value(for: true)
        if let hovered = screens.first(where: { NSMouseInRect(point, $0.frame, false) }) {
            return hovered
        }
        if let fallbackRect {
            let center = CGPoint(x: fallbackRect.midX, y: fallbackRect.midY)
            if let matched = screens.first(where: { NSMouseInRect(center, $0.frame, false) }) {
                return matched
            }
            if let best = screens.max(by: { lhs, rhs in
                let a = lhs.frame.intersection(fallbackRect)
                let b = rhs.frame.intersection(fallbackRect)
                let areaA = a.isNull ? 0 : a.width * a.height
                let areaB = b.isNull ? 0 : b.width * b.height
                return areaA < areaB
            }) {
                let overlap = best.frame.intersection(fallbackRect)
                if !overlap.isNull, overlap.width * overlap.height > 0 {
                    return best
                }
            }
        }
        if let nearest = screens.min(by: {
            Self.squaredDistance(from: point, to: $0.frame) < Self.squaredDistance(from: point, to: $1.frame)
        }) {
            return nearest
        }
        if let lastScreenDisplayID,
           let matched = screens.first(where: { $0.displayID == lastScreenDisplayID }) {
            return matched
        }
        return screens.first
    }

    private func eventScreenLocation(_ event: NSEvent, in panel: NonActivatingPillPanel) -> CGPoint {
        CGPoint(
            x: panel.frame.minX + event.locationInWindow.x,
            y: panel.frame.minY + event.locationInWindow.y
        )
    }

    private func setDragging(_ dragging: Bool) {
        if presentation.isDragging != dragging {
            presentation.isDragging = dragging
        }
        MicSwitcherPopoverController.shared.setIndicatorDragging(dragging)
    }

    private func handlePanelEvent(_ event: NSEvent) -> Bool {
        if isDispatchingSyntheticCancel {
            return false
        }

        switch event.type {
        case .leftMouseDown:
            if pillDrag != nil {
                pillDrag = nil
                setDragging(false)
                NSCursor.arrow.set()
            }
            guard let panel, let containerView,
                  panel.isVisible, presentation.isPresented else {
                return false
            }
            let bodyRect: CGRect = if !pillBodyFrameInHost.isEmpty {
                Self.pillRectInAppKitView(
                    pillFrameInTopLeftHost: pillBodyFrameInHost,
                    containerHeight: containerView.bounds.height
                )
            } else if !presentation.glassHover.isOpen {
                Self.pillRectInAppKitView(
                    pillFrameInTopLeftHost: hitRegionInHost.pill,
                    containerHeight: containerView.bounds.height
                )
            } else {
                .zero
            }
            guard !bodyRect.isEmpty, bodyRect.contains(event.locationInWindow) else {
                return false
            }
            let startMouse = eventScreenLocation(event, in: panel)
            let startPillOrigin = CGPoint(
                x: panel.frame.minX + bodyRect.minX,
                y: panel.frame.minY + bodyRect.minY
            )
            let startDisplayID = lastScreenDisplayID ?? resolveDragScreen(
                at: startMouse,
                fallbackRect: CGRect(origin: startPillOrigin, size: bodyRect.size)
            )?.displayID
            pillDrag = PillDrag(
                startMouse: startMouse,
                startPanelOrigin: panel.frame.origin,
                startPillOrigin: startPillOrigin,
                pillSize: bodyRect.size,
                startScreenDisplayID: startDisplayID
            )
            return false

        case .leftMouseDragged:
            guard var drag = pillDrag, let panel else { return false }
            let liveMouse = pointerLocationProvider()
            if !drag.moved {
                let eventMouse = eventScreenLocation(event, in: panel)
                let distance = max(
                    hypot(eventMouse.x - drag.startMouse.x, eventMouse.y - drag.startMouse.y),
                    hypot(liveMouse.x - drag.startMouse.x, liveMouse.y - drag.startMouse.y)
                )
                guard distance >= BottomPillGeometry.clickSlop else { return false }
                drag.moved = true
                pillDrag = drag
                cancelInFlightPanelAnimation(on: panel)
                cancelPendingPressedControl(on: panel)
                setDragging(true)
                presentation.glassHover.close(immediately: true)
                FloatingTooltipPresenter.shared.hideAll()
                NSCursor.closedHand.set()
            }

            let dx = liveMouse.x - drag.startMouse.x
            let dy = liveMouse.y - drag.startMouse.y
            let desiredPillOrigin = CGPoint(
                x: drag.startPillOrigin.x + dx,
                y: drag.startPillOrigin.y + dy
            )
            let desiredPillRect = CGRect(origin: desiredPillOrigin, size: drag.pillSize)
            if let dragScreen = resolveDragScreen(at: liveMouse, fallbackRect: desiredPillRect) {
                let allBounds = screenTopologyCache.value(for: true).map {
                    BottomPillGeometry.DragScreenBounds(frame: $0.frame, visibleFrame: $0.visibleFrame)
                }
                let clampedPillOrigin = BottomPillGeometry.clampedDragPillOrigin(
                    desiredPillOrigin,
                    pillSize: drag.pillSize,
                    screen: BottomPillGeometry.DragScreenBounds(
                        frame: dragScreen.frame,
                        visibleFrame: dragScreen.visibleFrame
                    ),
                    allScreens: allBounds
                )
                let newPanelOrigin = CGPoint(
                    x: drag.startPanelOrigin.x + (clampedPillOrigin.x - drag.startPillOrigin.x),
                    y: drag.startPanelOrigin.y + (clampedPillOrigin.y - drag.startPillOrigin.y)
                )
                panel.setFrameOrigin(newPanelOrigin)
            } else {
                panel.setFrameOrigin(CGPoint(
                    x: round(drag.startPanelOrigin.x + dx),
                    y: round(drag.startPanelOrigin.y + dy)
                ))
            }
            NSCursor.closedHand.set()
            return true

        case .leftMouseUp:
            guard let drag = pillDrag else { return false }
            pillDrag = nil
            guard drag.moved else {
                return false
            }
            finishPillDrag(drag, animated: true)
            return true

        default:
            return false
        }
    }

    private func cancelPendingPressedControl(on panel: NonActivatingPillPanel) {
        isDispatchingSyntheticCancel = true
        defer { isDispatchingSyntheticCancel = false }
        let offBounds = NSPoint(x: -10_000, y: -10_000)
        for type in [NSEvent.EventType.leftMouseDragged, .leftMouseUp] {
            if let synthetic = NSEvent.mouseEvent(
                with: type,
                location: offBounds,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: type == .leftMouseDragged ? 1 : 0
            ) {
                panel.sendEvent(synthetic)
            }
        }
    }

    private func finishPillDrag(
        _ drag: PillDrag,
        animated: Bool,
        restorePointerTracking: Bool = true
    ) {
        setDragging(false)
        NSCursor.arrow.set()
        guard let panel else { return }

        let fallbackOrigin = CGPoint(
            x: panel.frame.origin.x - drag.startPanelOrigin.x + drag.startPillOrigin.x,
            y: panel.frame.origin.y - drag.startPanelOrigin.y + drag.startPillOrigin.y
        )
        let currentPillRect = currentVisiblePillRect(in: panel)
            ?? CGRect(origin: fallbackOrigin, size: drag.pillSize)
        let currentPillCenter = CGPoint(x: currentPillRect.midX, y: currentPillRect.midY)

        let wasPinnedToConnectedDisplay = hasConnectedPinnedDisplay(appState.settingsManager.pinnedDisplayId)
        let pointerDropScreen: ScreenTopologyEntry?
        if !wasPinnedToConnectedDisplay {
            let livePointer = pointerLocationProvider()
            pointerDropScreen = screenTopologyCache.value(for: true).first {
                NSMouseInRect(livePointer, $0.frame, false)
            }
        } else {
            pointerDropScreen = nil
        }
        guard let dropScreen = pointerDropScreen
            ?? resolveDragScreen(at: currentPillCenter, fallbackRect: currentPillRect) else {
            if restorePointerTracking {
                containerView?.refreshTrackingArea()
                handlePointerMoved()
            }
            return
        }

        let crossedDisplay = drag.startScreenDisplayID != nil && dropScreen.displayID != drag.startScreenDisplayID
        var repinnedDisplay = false
        lastScreenDisplayID = dropScreen.displayID
        if crossedDisplay && wasPinnedToConnectedDisplay {
            let targetPinnedID = Int(dropScreen.displayID)
            lastPinnedDisplayId = targetPinnedID
            preferPointerTarget = false
            preferredPointerDisplayID = nil
            targetScreenCache.invalidate()
            if appState.settingsManager.pinnedDisplayId != targetPinnedID {
                appState.settingsManager.pinnedDisplayId = targetPinnedID
                repinnedDisplay = true
            }
        } else if !wasPinnedToConnectedDisplay {
            preferPointerTarget = true
            preferredPointerDisplayID = dropScreen.displayID
            targetScreenCache.invalidate()
        }

        let refSize = referencePillSize()
        let refOrigin = BottomPillGeometry.referenceOrigin(
            forActualPillRect: currentPillRect,
            referencePillSize: refSize,
            visibleFrame: dropScreen.visibleFrame
        )
        let travel = BottomPillGeometry.travelRect(
            pillSize: refSize,
            visibleFrame: dropScreen.visibleFrame
        )
        let raw = BottomPillGeometry.normalized(
            pillOrigin: refOrigin,
            pillSize: refSize,
            visibleFrame: dropScreen.visibleFrame
        )
        let snapped = BottomPillGeometry.snapped(raw, travelSize: travel.size)

        lastAppliedPosition = snapped
        lastAppliedLayout = appState.settingsManager.bottomPillLayout
        appState.settingsManager.bottomPillPosition = snapped

        let placement = BottomPillGeometry.resolvePlacement(
            normalized: snapped,
            referencePillSize: refSize,
            actualPillSize: effectiveClampSize(fallback: currentPillRect.size),
            panelSize: Self.panelSize,
            visibleFrame: dropScreen.visibleFrame
        )
        applyResolvedPlacement(
            placement,
            to: panel,
            currentPillRectForFlip: currentPillRect,
            animated: animated
        )
        if crossedDisplay {
            IndicatorOverlayWindowSupport.presentFloatingPanel(panel, level: Self.panelWindowLevel)
        }
        if repinnedDisplay {
            appState.repositionCompanionSurfacesForDisplayChange()
        }

        if restorePointerTracking {
            containerView?.refreshTrackingArea()
            handlePointerMoved()
        }
    }
}

private struct BottomPillFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        // Any interactive surface growing out of the pill (Glass menus/quick bar/issues).
        let next = nextValue()
        if !next.isEmpty {
            value = value.isEmpty ? next : value.union(next)
        }
    }
}

private struct BottomPillResolvedHitRegionKey: PreferenceKey {
    static let defaultValue = BottomPillHitRegion()

    static func reduce(value: inout BottomPillHitRegion, nextValue: () -> BottomPillHitRegion) {
        let next = nextValue()
        if !next.isEmpty {
            value = next
        }
    }
}

private struct BottomPillBodyFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isEmpty {
            value = value.isEmpty ? next : value.union(next)
        }
    }
}

private struct BottomPillResolvedBodyFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isEmpty {
            value = value.isEmpty ? next : value.union(next)
        }
    }
}

private struct BottomPillResolvedClampSizeKey: PreferenceKey {
    static let defaultValue: CGSize = .zero

    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0, next.height > 0 {
            value = CGSize(width: max(value.width, next.width), height: max(value.height, next.height))
        }
    }
}

private struct BottomPillResolvedPointerMapKey: PreferenceKey {
    static let defaultValue = GlassPillPointerMap()

    static func reduce(value: inout GlassPillPointerMap, nextValue: () -> GlassPillPointerMap) {
        value.merge(nextValue())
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
        let elapsedSeconds = coordinator.liveMeter.recordingElapsedSeconds
        if isLocked || (isToggleMode && elapsedSeconds >= 1) {
            Text(formatElapsedSeconds(elapsedSeconds))
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(palette.timer)
        }
    }

    private func formatElapsedSeconds(_ rawSeconds: Int) -> String {
        let totalSeconds = max(0, rawSeconds)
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
    var onPillBodyFrameChange: (CGRect) -> Void = { _ in }
    var onPillClampSizeChange: (CGSize) -> Void = { _ in }
    var onHitRegionChange: (BottomPillHitRegion) -> Void = { _ in }

    /// Glass layout: which hover menu is out, and a mic picked from it.
    @State private var ownGlassHover = GlassPillHoverModel()
    @State private var glassPendingMicName: String?
    @State private var modelAvailabilityCache = GlassPillModelAvailabilityCache()
    @State private var modelMenuOpenToken = 0
    @State private var collapsedGlassIssueKey: String?
    /// The whisper whose spoken form has already resolved into the written
    /// one (`MemoryWhisperTimeline.morphAt` after it came out).
    @State private var whisperMorphedPromptID: UUID?

    /// The controller's when there is one: it tracks the pointer across the
    /// whole panel. Our own in previews and snapshots.
    private var glassHover: GlassPillHoverModel { presentation?.glassHover ?? ownGlassHover }
    private var pillMenuDirection: GlassPillGooShape.DropEdge { presentation?.menuDirection ?? .above }
    private var pillTooltipEdge: FloatingTooltipEdge { pillMenuDirection == .below ? .below : .above }
    private var isDraggingPill: Bool { presentation?.isDragging ?? false }

    static func renderedState(for state: NotchOverlayState) -> NotchOverlayState {
        switch state {
        case .recording(let mode, _, _):
            return .recording(mode: mode, level: 0, elapsed: 0)
        case .command(.listening):
            return .command(stage: .listening(level: 0, elapsed: 0))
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

    private var currentUnpresentedMeetingState: GlassPillMeetingState? {
        let settings = appState.settingsManager
        let companion = appState.meetingCompanionState
        let manager = appState.meetingRecorderManager
        return BottomDictationPillController.resolveMeetingState(
            hostsMeetingIndicator: BottomDictationPillController.hostsMeetingIndicator(
                dictationStyle: settings.dictationIndicatorStyle,
                bottomPillLayout: settings.bottomPillLayout,
                meetingStyle: settings.meetingIndicatorStyle,
                notchHidden: settings.notchHidden
            ),
            phase: companion.phase,
            title: companion.title,
            errorMessage: companion.errorMessage,
            errorSubtype: companion.errorSubtype,
            audioHealthMessage: companion.audioHealthMessage,
            audioHealthSubtype: companion.audioHealthSubtype,
            isRecorderStarting: manager?.isStartingSession == true,
            isRecorderRecording: manager?.isRecording == true,
            isRecorderPaused: manager?.isPaused == true,
            canRetryFailedMeeting: appState.canRetryLastFailedMeeting,
            lastSavedWordCount: companion.lastSavedWordCount,
            alreadyOpened: appState.lastSavedMeetingAutoOpened,
            isStartCancelled: appState.isCancellingMeetingStart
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
        let activeMeetingState = presentation != nil
            ? presentation?.meetingState
            : currentUnpresentedMeetingState
        let isGlass = appState.settingsManager.bottomPillLayout == .glass
        // Glass shows a learning prompt as a whisper: its own row, with the
        // prompt on a drop above it, and stays for the drop's return.
        let whisperAbsorption: NotchCoordinator.LearningWhisperAbsorption? = isGlass
            ? (presentation != nil
                ? presentation?.renderedWhisperAbsorption
                : coordinator.learningWhisperAbsorptionForBottomPill)
            : nil
        let glassWhisperPrompt: WordLearningPrompt? = (isGlass && !NotchCoordinator.isDictationFlowState(activeState))
            ? (activeLearningPrompt ?? whisperAbsorption?.prompt)
            : nil
        let showsGlassWhisper = glassWhisperPrompt != nil
        let glassWhisper: GlassPillWhisper? = glassWhisperPrompt.map { prompt in
            GlassPillWhisper(
                prompt.whisper,
                isMorphed: reduceMotion || activeLearningPrompt == nil || whisperMorphedPromptID == prompt.id,
                isHovered: activeLearningPrompt != nil && activeLearningHovered
            )
        }
        // What takes the pill over as a card: never a prompt on Glass.
        let cardLearningPrompt: WordLearningPrompt? = isGlass ? nil : activeLearningPrompt
        let displayedMeetingState: GlassPillMeetingState? = (isGlass
            && !NotchCoordinator.isDictationFlowState(activeState)
            && !showsGlassWhisper
            && activeDownloadState == nil)
            ? activeMeetingState
            : nil
        let hasActiveMeeting = activeMeetingState != nil
        let settingAllows = alwaysShow
            || ((appState.isOverlayReadyForPresentation || hasActiveMeeting)
                && appState.settingsManager.dictationIndicatorStyle == .bottomPill)
        let isVisible: Bool = if let presentation {
            settingAllows && presentation.isPresented
        } else {
            settingAllows
                && (NotchCoordinator.isDictationFlowState(coordinator.state)
                    || coordinator.showsLearningPromptInBottomPill
                    || showsGlassWhisper
                    || activeDownloadState != nil
                    || displayedMeetingState != nil
                    || coordinator.activeModelStatus != nil)
        }
        let menuDirection = pillMenuDirection
        let isBelow = menuDirection == .below
        let tooltipEdge = pillTooltipEdge
        let isDragging = isDraggingPill
        let transitionAnchor: UnitPoint = isBelow ? .top : .bottom
        let insertionOffset: CGFloat = isBelow
            ? -(isGlass ? 6 : BottomDictationPillController.insertionOffsetY)
            : (isGlass ? 6 : BottomDictationPillController.insertionOffsetY)
        let removalOffset: CGFloat = isBelow ? -(isGlass ? 4 : 0) : (isGlass ? 4 : 0)
        let pillTransition: AnyTransition = reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .opacity
                    .combined(with: .scale(scale: isGlass ? 0.84 : 0.90, anchor: transitionAnchor))
                    .combined(with: .offset(y: insertionOffset)),
                removal: .opacity
                    .combined(with: .scale(scale: isGlass ? 0.86 : 0.92, anchor: transitionAnchor))
                    .combined(with: .offset(y: removalOffset))
            )
        let visibilityAnimation: Animation = isVisible
            ? (reduceMotion ? .easeOut(duration: 0.10) : .spring(response: isGlass ? 0.22 : 0.20, dampingFraction: isGlass ? 0.66 : 0.72, blendDuration: 0))
            : (reduceMotion ? .easeOut(duration: 0.09) : .spring(response: 0.14, dampingFraction: 0.94, blendDuration: 0))

        let metrics = Self.metrics(for: appState.settingsManager.bottomPillLayout)
        // Glass sizes itself: each of its rows has its own golden-ratio width.
        let useSteady = !isGlass && Self.usesSteadyFrame(
            for: activeState,
            showsLearningPrompt: activeLearningPrompt != nil,
            showsModelDownload: activeDownloadState != nil
        )
        let isCard = isCardSurface(
            for: activeState,
            learningPrompt: cardLearningPrompt,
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
            activity: coordinator.commandAgentActivity,
            meetingState: displayedMeetingState,
            hasModelStatus: coordinator.activeModelStatus != nil && activeDownloadState == nil && activeLearningPrompt == nil,
            hasWhisper: showsGlassWhisper
        ) ? GlassPillFeatureFlag.surfaceStyle(settings: appState.settingsManager) : .dark
        let glassPalette = GlassPillPalette.resolve(surfaceStyle: glassSurfaceStyle, colorScheme: systemColorScheme)

        GeometryReader { canvasProxy in
            let canvasSize = canvasProxy.size
            let activeGlassMenu: GlassPillMenuContent? = isGlass
                ? glassMenuContent(for: activeState, meetingState: displayedMeetingState, whisper: glassWhisper)
                : nil
            VStack(spacing: 0) {
                if !isBelow {
                    Spacer(minLength: 0)
                }
                if isVisible {
                    VStack(spacing: 8) {
                        if !isBelow,
                           case .command(.thinking) = activeState,
                           appState.settingsManager.bottomPillLayout.hidesCommandThinkingDetail,
                           case .thinking(let agentName, _, let note, let stepCount, _) = coordinator.commandAgentActivity {
                            CommandMinimalThinkingChip(
                                agentName: agentName,
                                note: note,
                                stepCount: stepCount,
                                tooltipEdge: tooltipEdge,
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
                                downloadState: activeDownloadState,
                                activeMeetingState: activeMeetingState,
                                displayedMeetingState: displayedMeetingState,
                                showsGlassWhisper: showsGlassWhisper,
                                whisperPulseStartsAt: activeLearningPrompt == nil ? whisperAbsorption?.pulseStartsAt : nil
                            )
                            .frame(minHeight: (useSteady || isCard) ? nil : metrics.orbSize)
                            .padding(.leading, leadingPadding)
                            .padding(.trailing, trailingPadding)
                            .padding(.vertical, verticalPadding)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: surfaceCornerRadius, style: .continuous))
                        .modifier(
                            MeetingCompletionCapsuleModifier(
                                appState: appState,
                                activeState: activeState,
                                displayedMeetingState: displayedMeetingState,
                                isGlass: isGlass
                            )
                        )
                        .background {
                            // Liquid Glass casts its own shadow.
                            let castsShadow = !(isGlass && GlassPillSurface.usesSystemGlass)
                            if castsShadow {
                                let pillShape = RoundedRectangle(cornerRadius: surfaceCornerRadius, style: .continuous)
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
                        }
                        .background {
                            if isGlass {
                                GeometryReader { proxy in
                                    let placement = glassMenuGeometry(
                                        activeGlassMenu,
                                        pillSize: proxy.size,
                                        meetingState: displayedMeetingState
                                    ).map(GlassPillMenuPlacement.init)
                                    // Ticks only while a menu is actively moving out, across, or back in.
                                    TimelineView(.animation(paused: placement == nil || !glassHover.isAnimating)) { context in
                                        GlassPillSurface(
                                            cornerRadius: surfaceCornerRadius,
                                            blob: placement.map {
                                                glassHover.frame(toward: $0, at: context.date.timeIntervalSinceReferenceDate).blob
                                            },
                                            style: glassSurfaceStyle,
                                            margins: menuDirection == .below ? .pillBelow : .pill,
                                            edge: menuDirection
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
                            if isGlass, let menu = activeGlassMenu {
                                glassMenuOverlay(menu, state: activeState, meetingState: displayedMeetingState)
                            }
                        }
                        .background {
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: BottomPillBodyFramePreferenceKey.self,
                                    value: proxy.frame(in: .named(Self.pillLocalSpace))
                                )
                            }
                        }
                        .background {
                            if isGlass {
                                GeometryReader { proxy in
                                    Color.clear.preference(
                                        key: GlassPillPointerMapKey.self,
                                        value: GlassPillPointerMap(pill: proxy.frame(in: .named(Self.pillLocalSpace)))
                                    )
                                }
                            }
                        }

                        if isBelow,
                           case .command(.thinking) = activeState,
                           appState.settingsManager.bottomPillLayout.hidesCommandThinkingDetail,
                           case .thinking(let agentName, _, let note, let stepCount, _) = coordinator.commandAgentActivity {
                            CommandMinimalThinkingChip(
                                agentName: agentName,
                                note: note,
                                stepCount: stepCount,
                                tooltipEdge: tooltipEdge,
                                onCancel: { coordinator.onCancelCommandRun?() }
                            )
                            // Drawn for a dark surface whatever the pill is on.
                            .environment(\.colorScheme, .dark)
                        }
                    }
                    .coordinateSpace(.named(Self.pillLocalSpace))
                    .backgroundPreferenceValue(GlassPillPointerMapKey.self) { localMap in
                        GeometryReader { boxProxy in
                            let boxSize = boxProxy.size
                            let resolved: GlassPillPointerMap = {
                                guard canvasSize.width > 0, canvasSize.height > 0, boxSize.width > 0, boxSize.height > 0 else {
                                    return GlassPillPointerMap()
                                }
                                let origin = Self.restingPillOrigin(
                                    canvasSize: canvasSize,
                                    boxSize: boxSize,
                                    menuDirection: menuDirection
                                )
                                return localMap.offsetBy(dx: origin.x, dy: origin.y)
                            }()
                            Color.clear.preference(key: BottomPillResolvedPointerMapKey.self, value: resolved)
                        }
                    }
                    .backgroundPreferenceValue(BottomPillFramePreferenceKey.self) { localFrame in
                        GeometryReader { boxProxy in
                            let boxSize = boxProxy.size
                            let resolved: BottomPillHitRegion = {
                                guard canvasSize.width > 0, canvasSize.height > 0, boxSize.width > 0, boxSize.height > 0 else {
                                    return BottomPillHitRegion()
                                }
                                let origin = Self.restingPillOrigin(
                                    canvasSize: canvasSize,
                                    boxSize: boxSize,
                                    menuDirection: menuDirection
                                )
                                let pillRect = CGRect(origin: origin, size: boxSize)
                                let menuRect = localFrame.isEmpty ? .zero : localFrame.offsetBy(dx: origin.x, dy: origin.y)
                                return BottomPillHitRegion(pill: pillRect, interactiveMenu: menuRect)
                            }()
                            Color.clear.preference(key: BottomPillResolvedHitRegionKey.self, value: resolved)
                        }
                    }
                    .backgroundPreferenceValue(BottomPillBodyFramePreferenceKey.self) { localBodyFrame in
                        GeometryReader { boxProxy in
                            let boxSize = boxProxy.size
                            let resolved: CGRect = {
                                guard canvasSize.width > 0, canvasSize.height > 0, boxSize.width > 0, boxSize.height > 0 else {
                                    return .zero
                                }
                                let origin = Self.restingPillOrigin(
                                    canvasSize: canvasSize,
                                    boxSize: boxSize,
                                    menuDirection: menuDirection
                                )
                                let target = localBodyFrame.isEmpty
                                    ? CGRect(origin: .zero, size: boxSize)
                                    : localBodyFrame
                                return target.offsetBy(dx: origin.x, dy: origin.y)
                            }()
                            Color.clear.preference(key: BottomPillResolvedBodyFrameKey.self, value: resolved)
                            Color.clear.preference(key: BottomPillResolvedClampSizeKey.self, value: boxSize)
                        }
                    }
                    .scaleEffect(isDragging && !reduceMotion ? 1.03 : 1)
                    .animation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0), value: isDragging)
                    // Dark, as ever, unless the pill is on clear glass: then its
                    // glass and ink follow the system's appearance.
                    .environment(\.colorScheme, glassSurfaceStyle == .clear ? systemColorScheme : .dark)
                    .environment(\.glassPillPalette, glassPalette)
                    .environment(coordinator.noiseWarning)
                    .transition(pillTransition)
                }
                if isBelow {
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isBelow ? .top : .bottom)
            .padding(isBelow ? .top : .bottom, BottomDictationPillController.shadowBottomPadding)
            .coordinateSpace(.named(Self.canvasSpace))
            .animation(visibilityAnimation, value: isVisible)
            .animation(
                reduceMotion ? .easeOut(duration: 0.10) : .spring(response: 0.22, dampingFraction: 0.72, blendDuration: 0),
                value: layoutAnimationKey(
                    for: activeState,
                    learningPrompt: activeLearningPrompt,
                    downloadState: activeDownloadState,
                    meetingState: displayedMeetingState
                )
            )
            .onPreferenceChange(BottomPillResolvedHitRegionKey.self) { region in
                onPillFrameChange(region.boundingFrame)
                onHitRegionChange(region)
            }
            .onPreferenceChange(BottomPillResolvedBodyFrameKey.self) { frame in
                onPillBodyFrameChange(frame)
            }
            .onPreferenceChange(BottomPillResolvedClampSizeKey.self) { size in
                onPillClampSizeChange(size)
            }
            .onPreferenceChange(BottomPillResolvedPointerMapKey.self) { map in
                glassHover.setPointerMap(map)
            }
            .onChange(of: reduceMotion, initial: true) { _, reduce in
                // The pointer can open a menu before any part reports a hover.
                glassHover.reduceMotion = reduce
            }
            .onChange(of: isVisible) { _, visible in
                if !visible {
                    onPillFrameChange(.zero)
                    onPillBodyFrameChange(.zero)
                    onPillClampSizeChange(.zero)
                    onHitRegionChange(BottomPillHitRegion())
                    glassHover.close(immediately: true)
                }
            }
            .onChange(
                of: Self.glassMenuScope(
                    for: activeState,
                    activity: coordinator.commandAgentActivity,
                    showsCard: cardLearningPrompt != nil || activeDownloadState != nil,
                    meetingState: displayedMeetingState,
                    hasModelStatus: coordinator.activeModelStatus != nil,
                    showsWhisper: showsGlassWhisper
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
                openGlassIssueIfNeeded(for: activeState, meetingState: displayedMeetingState)
                if glassHover.zone == nil {
                    glassHover.setResting(glassRestingZone(
                        for: activeState,
                        showsCard: cardLearningPrompt != nil || activeDownloadState != nil,
                        isDragging: isDragging,
                        showsWhisper: isGlass && activeLearningPrompt != nil
                    ))
                }
            }
            .onChange(of: glassIssueKey(for: activeState, meetingState: displayedMeetingState)) { _, key in
                // Each new problem brings its fix out once, by itself.
                collapsedGlassIssueKey = nil
                guard key != nil else { return }
                glassHover.close(immediately: true)
                openGlassIssueIfNeeded(for: activeState, meetingState: displayedMeetingState)
            }
            .onChange(of: coordinator.activeModelStatus?.id) { _, newID in
                guard newID != nil, isGlass else { return }
                glassHover.reduceMotion = reduceMotion
                if let kind = Self.glassRowKind(for: activeState, activity: coordinator.commandAgentActivity),
                   kind == .listening || kind == .working {
                    glassHover.open(.waveform)
                } else if !NotchCoordinator.isDictationFlowState(activeState),
                          activeLearningPrompt == nil,
                          !showsGlassWhisper,
                          activeDownloadState == nil,
                          displayedMeetingState == nil {
                    collapsedGlassIssueKey = nil
                    glassHover.open(.mic)
                }
            }
            .onChange(of: glassHover.zone) { oldZone, newZone in
                if oldZone == .model, newZone != .model {
                    modelMenuOpenToken &+= 1
                }
            }
            .onChange(
                of: glassRestingZone(
                    for: activeState,
                    showsCard: cardLearningPrompt != nil || activeDownloadState != nil,
                    isDragging: isDragging,
                    showsWhisper: isGlass && activeLearningPrompt != nil
                ),
                initial: true
            ) { _, zone in
                // "Show words as you speak": your words stream above the
                // waveform by themselves while you talk, no hover needed.
                glassHover.reduceMotion = reduceMotion
                glassHover.setResting(zone)
            }
            .onChange(of: activeGlassMenu?.size) { _, _ in
                // The bubble or drop widens smoothly as words arrive or Copy flips to Copied.
                glassHover.resize()
            }
            .task(id: isGlass ? activeLearningPrompt?.id : nil) {
                // A whisper comes out as what was heard, muted, and resolves
                // into what is written a beat later.
                guard isGlass, let promptID = activeLearningPrompt?.id else { return }
                if await MemoryWhisperTimeline.waitForMorph() { whisperMorphedPromptID = promptID }
            }
        }
    }

    static let canvasSpace = "bottomPillCanvas"
    static let pillLocalSpace = "bottomPillLocal"

    nonisolated static func restingPillOrigin(
        canvasSize: CGSize,
        boxSize: CGSize,
        menuDirection: GlassPillGooShape.DropEdge = .above
    ) -> CGPoint {
        let y: CGFloat = menuDirection == .below
            ? BottomDictationPillController.shadowBottomPadding
            : canvasSize.height - BottomDictationPillController.shadowBottomPadding - boxSize.height
        return CGPoint(
            x: (canvasSize.width - boxSize.width) / 2,
            y: y
        )
    }

    enum MeetingMenuScope: Equatable, Sendable {
        case starting
        case recording
        case warning
        case saving
        case error
    }

    /// What a Glass hover menu is tied to. A change closes it.
    enum GlassMenuScope: Equatable, Sendable {
        case row(GlassRowKind)
        case meeting(MeetingMenuScope)
        /// A memory whisper has the pill, from its swell to its absorb.
        case whisper
        case none
    }

    static func glassMenuScope(
        for state: NotchOverlayState,
        activity: CommandAgentActivity?,
        showsCard: Bool,
        meetingState: GlassPillMeetingState? = nil,
        hasModelStatus: Bool = false,
        showsWhisper: Bool = false
    ) -> GlassMenuScope {
        // A whisper keeps the pill to itself until its drop is back in.
        if showsWhisper, !NotchCoordinator.isDictationFlowState(state) { return .whisper }
        // Word prompts and downloads take the pill outside a dictation flow.
        if showsCard, !NotchCoordinator.isDictationFlowState(state) { return .none }
        if let kind = glassRowKind(for: state, activity: activity) {
            return .row(kind)
        }
        if let meetingState {
            switch meetingState {
            case .starting:
                return .meeting(.starting)
            case .recording(_, _, let healthWarning, _):
                return .meeting(healthWarning != nil ? .warning : .recording)
            case .saving:
                return .meeting(.saving)
            case .saved:
                return .none
            case .error:
                return .meeting(.error)
            }
        }
        if hasModelStatus {
            return .row(.issue)
        }
        return .none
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
             .command(stage: .thinking), .command(stage: .result):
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
    private struct VisibleLiveTextCacheKey: Hashable {
        let text: String
        let widthQuarterPoints: Int
        let maxLines: Int
        let fontSizeQuarterPoints: Int
        let weightRawValue: CGFloat
    }

    private struct VisibleLiveTextCache {
        var entries: [(key: VisibleLiveTextCacheKey, value: String)] = []
    }

    private static let visibleLiveTextCache = OSAllocatedUnfairLock<VisibleLiveTextCache>(
        uncheckedState: VisibleLiveTextCache()
    )

    static func visibleLiveText(
        _ text: String,
        maxWidth: CGFloat,
        maxLines: Int = 2,
        font: NSFont? = nil
    ) -> String {
        let resolvedFont = font ?? NSFont.systemFont(ofSize: 12, weight: .medium)
        let cacheKey = VisibleLiveTextCacheKey(
            text: text,
            widthQuarterPoints: Int((maxWidth * 4).rounded()),
            maxLines: maxLines,
            fontSizeQuarterPoints: Int((resolvedFont.pointSize * 4).rounded()),
            weightRawValue: (resolvedFont.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any])?[.weight] as? CGFloat ?? 0
        )
        if let cached = visibleLiveTextCache.withLock({ state -> String? in
            if let hit = state.entries.firstIndex(where: { $0.key == cacheKey }) {
                let entry = state.entries[hit]
                if hit != state.entries.count - 1 {
                    state.entries.remove(at: hit)
                    state.entries.append(entry)
                }
                return entry.value
            }
            return nil
        }) {
            return cached
        }

        let computed = computeVisibleLiveText(
            text,
            maxWidth: maxWidth,
            maxLines: maxLines,
            font: resolvedFont
        )
        visibleLiveTextCache.withLock { state in
            if state.entries.count >= 64 {
                state.entries.removeFirst()
            }
            state.entries.append((cacheKey, computed))
        }
        return computed
    }

    private static func computeVisibleLiveText(
        _ text: String,
        maxWidth: CGFloat,
        maxLines: Int,
        font resolvedFont: NSFont
    ) -> String {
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
        let hint = Self.trimmedNonEmpty(coordinator.effectiveRecordingHint)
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
                    tooltipEdge: pillTooltipEdge,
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
                        RecordingMetaLine(
                            hold: holdLabel,
                            hotkey: hotkey,
                            tooltipEdge: pillTooltipEdge,
                            expandsWidth: false
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let micInfo = coordinator.recordingMicInfo {
                    RecordingMicChip(
                        info: micInfo,
                        isAudioSilent: coordinator.isAudioInputSilent,
                        tooltipEdge: pillTooltipEdge,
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
                        tooltipEdge: pillTooltipEdge,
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
            case .confirmed, .undone:
                return Color.white.opacity(0.24)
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
        downloadState: BottomPillModelDownloadState?,
        meetingState: GlassPillMeetingState? = nil
    ) -> String {
        if !NotchCoordinator.isDictationFlowState(state) {
            if let learningPrompt {
                let phase = learningPrompt.feedback.isActive ? "active" : "feedback"
                return "learning:\(learningPrompt.id):\(phase)"
            }
            if let downloadState {
                let hasFallback = appState.meetingBackendDownloader.activeKind == nil
                    && appState.modelRegistry.stagedDownloadModelID == nil
                    && appState.fallbackDictationModelOption() != nil
                return "download:\(downloadState.modelName):\(downloadState.isLoading):\(hasFallback)"
            }
            if let meetingState {
                switch meetingState {
                case .starting: return "meeting:starting"
                case .recording(_, let isPaused, let healthWarning, _):
                    return "meeting:recording:\(isPaused):\(healthWarning != nil)"
                case .saving:
                    return "meeting:saving"
                case .saved(_, let wordCount, let alreadyOpened):
                    return "meeting:saved:\(wordCount > 0):\(alreadyOpened)"
                case .error: return "meeting:error"
                }
            }
            if let modelStatus = coordinator.activeModelStatus {
                return "idleModelStatus:\(modelStatus.id)"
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
        case .error(_, let subtype):
            let hasPasteCopy = subtype == .paste && coordinator.activePasteRecovery != nil
            return "error:\(subtype):\(hasPasteCopy)"
        case .hotMic: return "hotMic"
        case .command(let stage):
            switch stage {
            case .listening: return "command:listening"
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
        downloadState: BottomPillModelDownloadState?,
        activeMeetingState: GlassPillMeetingState? = nil,
        displayedMeetingState: GlassPillMeetingState? = nil,
        showsGlassWhisper: Bool = false,
        whisperPulseStartsAt: Date? = nil
    ) -> some View {
        if !NotchCoordinator.isDictationFlowState(state) {
            if showsGlassWhisper {
                glassWhisperRow(pulseStartsAt: whisperPulseStartsAt)
            } else if let learningPrompt {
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
            } else if let displayedMeetingState {
                glassMeetingContent(displayedMeetingState)
            } else if let modelStatus = coordinator.activeModelStatus {
                if appState.settingsManager.bottomPillLayout == .glass {
                    glassIdleModelStatusContent()
                } else {
                    nonGlassModelStatusRow(modelStatus)
                }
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
                glassContent(for: state, activeMeetingState: activeMeetingState)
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
                                tooltipEdge: pillTooltipEdge,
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
        case .recording, .command(.listening):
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
        activity: CommandAgentActivity?,
        meetingState: GlassPillMeetingState? = nil,
        hasModelStatus: Bool = false,
        hasWhisper: Bool = false
    ) -> Bool {
        guard layout == .glass else { return false }
        if NotchCoordinator.isDictationFlowState(state) {
            return glassRowKind(for: state, activity: activity) != nil
        }
        // A whisper's row is a Glass row like any other: it is drawn in the
        // palette's ink, so it sits on clear glass when that is on.
        return meetingState != nil || hasModelStatus || hasWhisper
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
    private func glassContent(
        for state: NotchOverlayState,
        activeMeetingState: GlassPillMeetingState? = nil
    ) -> some View {
        let activeModel = appState.modelRegistry.active
        let vendor = SpeechModelVendor.resolve(modelID: activeModel?.id)
        let modelTooltip = Self.glassModelTooltip(modelName: activeModel?.displayName, vendor: vendor)
        let gap = GlassPillMetrics.gap
        let showsMeetingBadge = activeMeetingState?.isCapturing == true
        let _ = glassHover.keepsOwnGlyph.remove(.model)

        if case .command(.thinking(let status)) = state {
            // The agent is working now, not the speech model.
            HStack(spacing: gap) {
                GlassPillModelDisc(
                    mark: .symbol(GlassPillStateSlot.Glyph.command.symbolName),
                    accent: originalModeAccentColor(for: "command"),
                    isWorking: true,
                    showsMeetingBadge: showsMeetingBadge
                )
                glassWorkingBars(accent: originalModeAccentColor(for: "command"))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status)
        } else {
            // One disc across listening, working, done and a problem, so the
            // maker's logo can turn into the Resonant mark and back in place.
            let isProcessing = if case .processing = state { true } else { false }
            let isPreparingModel = activeModel != nil
                && !(activeModel?.isLoaded ?? true)
                && appState.modelRegistry.preparationState.isPreparing
                && !isProcessing
            let tailTransition: AnyTransition = reduceMotion
                ? .opacity
                : .asymmetric(
                    insertion: .opacity,
                    removal: .opacity.animation(.easeOut(duration: 0.08))
                )
            HStack(spacing: gap) {
                glassModelDisc(
                    vendor: vendor,
                    label: modelTooltip,
                    isWorking: isProcessing,
                    isPreparingModel: isPreparingModel,
                    showsMeetingBadge: showsMeetingBadge
                )

                ZStack(alignment: .center) {
                    switch state {
                    case .recording(let mode, _, _):
                        HStack(spacing: gap) {
                            glassListeningRow(mode: mode, status: nil, vendor: vendor)
                        }
                        .transition(tailTransition)

                    case .command(.listening):
                        HStack(spacing: gap) {
                            glassListeningRow(mode: .command, status: nil, vendor: vendor)
                        }
                        .transition(tailTransition)

                    case .processing(_, let stage):
                        glassWorkingBars(accent: vendor.accent(for: glassRowPalette))
                            .overlay {
                                AlwaysActiveHoverOverlay { hovering, _ in glassHoverChanged(.waveform, hovering) }
                            }
                            .glassPillZone(.waveform, in: Self.pillLocalSpace)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(stage)
                            .transition(tailTransition)

                    case .done(let text):
                        HStack(spacing: gap) {
                            glassDoneRow(text: text, success: true)
                        }
                        .transition(tailTransition)

                    case .command(.result(let text, let success)):
                        HStack(spacing: gap) {
                            glassDoneRow(text: text, success: success)
                        }
                        .transition(tailTransition)

                    case .error:
                        HStack(spacing: gap) {
                            glassIssueRow(for: state)
                        }
                        .transition(tailTransition)

                    default:
                        EmptyView()
                    }
                }
            }
        }
    }

    nonisolated static func meetingSavedLabel(wordCount: Int) -> String {
        wordCount > 0 ? "Meeting saved" : "No speech captured"
    }

    @ViewBuilder
    private func glassMeetingContent(_ meetingState: GlassPillMeetingState) -> some View {
        let gap = GlassPillMetrics.gap
        switch meetingState {
        case .starting:
            let _ = {
                glassHover.keepsOwnGlyph.insert(.model)
                glassHover.keepsOwnGlyph.insert(.mic)
            }()
            HStack(spacing: gap) {
                GlassPillMeetingRecordDisc(phase: .starting)
                glassWorkingBars(accent: GlassPillMeetingColors.crimson)
                GlassPillMeetingStopButton {
                    Task { @MainActor in await appState.stopMeetingRecording() }
                }
            }

        case .recording(_, let isPaused, let healthWarning, _):
            let _ = {
                glassHover.keepsOwnGlyph.insert(.model)
                glassHover.keepsOwnGlyph.insert(.mic)
            }()
            HStack(spacing: gap) {
                GlassPillMeetingRecordDisc(
                    phase: isPaused ? .paused : .recording,
                    morphsOnHover: false,
                    onHover: { hovering in glassHoverChanged(.model, hovering) },
                    onTap: {
                        glassHover.reduceMotion = reduceMotion
                        if glassHover.isOpen, glassHover.zone == .model {
                            glassHover.close()
                        } else {
                            glassHover.open(.model)
                        }
                    }
                )
                .glassPillZone(.model, in: Self.pillLocalSpace)

                if isPaused {
                    GlassPillRestingBars()
                } else {
                    GlassPillWaveform(
                        mode: .live,
                        accent: GlassPillMeetingColors.micAccent,
                        levelAndAccent: { [weak manager = appState.meetingRecorderManager] in
                            guard let meter = manager?.liveAudioMeter else {
                                return (0, GlassPillMeetingColors.micAccent)
                            }
                            let mic = Double(meter.micLevel)
                            let system = Double(meter.systemLevel)
                            let peak = max(mic, system)
                            let accent = system > mic && system > 0.02
                                ? GlassPillMeetingColors.systemAccent
                                : GlassPillMeetingColors.micAccent
                            return (peak, accent)
                        }
                    )
                    .frame(width: GlassPillMetrics.waveformWidth)
                }

                if let manager = appState.meetingRecorderManager {
                    GlassPillMeetingElapsedLabel(manager: manager)
                }

                Group {
                    if let healthWarning {
                        GlassPillIssueSlot(
                            message: healthWarning,
                            onHover: { hovering in glassHoverChanged(.mic, hovering) },
                            onToggle: { toggleGlassIssue() }
                        )
                    } else {
                        TimelineView(.animation(paused: glassHover.zone != .mic || !glassHover.isAnimating)) { _ in
                            GlassPillMeetingMicSlot(
                                isWarning: false,
                                glyphOpacity: glassHover.sourceOpacity(for: .mic),
                                onHover: { hovering in glassHoverChanged(.mic, hovering) },
                                onOpenMenu: {
                                    glassHover.reduceMotion = reduceMotion
                                    glassHover.open(.mic)
                                }
                            )
                        }
                    }
                }
                .glassPillZone(.mic, in: Self.pillLocalSpace)
            }

        case .saving:
            let _ = {
                glassHover.keepsOwnGlyph.insert(.model)
                glassHover.keepsOwnGlyph.insert(.mic)
            }()
            HStack(spacing: gap) {
                GlassPillMeetingRecordDisc(phase: .saving)
                glassWorkingBars(accent: glassRowPalette.ink)
            }
            .overlay {
                AlwaysActiveHoverOverlay { hovering, _ in glassHoverChanged(.waveform, hovering) }
            }
            .glassPillZone(.waveform, in: Self.pillLocalSpace)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Saving meeting")
            .accessibilityHint("Opens meeting in Resonant")
            .accessibilityAddTraits(.isButton)

        case .saved(_, let wordCount, let alreadyOpened):
            let _ = {
                glassHover.keepsOwnGlyph.insert(.model)
                glassHover.keepsOwnGlyph.insert(.mic)
            }()
            let label = Self.meetingSavedLabel(wordCount: wordCount)
            HStack(spacing: gap) {
                GlassPillMeetingSavedDisc(hasCapturedSpeech: wordCount > 0)
                glassText(label, maxWidth: 160)
                if wordCount > 0 && !alreadyOpened {
                    Image(systemName: "arrow.up.forward")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(glassRowPalette.detail)
                }
            }
            .padding(.trailing, GlassPillMetrics.textTrailingPadding)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(label)
            .accessibilityHint("Opens meeting in Resonant")
            .accessibilityAddTraits(.isButton)

        case .error:
            let _ = {
                glassHover.keepsOwnGlyph.insert(.model)
                glassHover.keepsOwnGlyph.insert(.mic)
            }()
            let issue = meetingIssue(for: meetingState)
            HStack(spacing: gap) {
                GlassPillMeetingRecordDisc(phase: .error)
                GlassPillRestingBars()
                GlassPillIssueSlot(
                    message: issue?.message ?? "Something went wrong",
                    onHover: { hovering in glassHoverChanged(.mic, hovering) },
                    onToggle: { toggleGlassIssue() }
                )
                .glassPillZone(.mic, in: Self.pillLocalSpace)
            }
        }
    }

    // MARK: Glass problems

    private static let meetingAutoMicOptionID = GlassPillMenuProvider.meetingAutoMicOptionID

    private func meetingMicOptions(
        includeAuto: Bool,
        maxRows: Int = GlassPillMenuGeometry.maxRows
    ) -> [MicSwitcherOption] {
        GlassPillMenuProvider.meetingMicOptions(appState: appState, includeAuto: includeAuto, maxRows: maxRows)
    }

    private func meetingIssue(for meetingState: GlassPillMeetingState) -> GlassPillIssue? {
        GlassPillMenuProvider.meetingIssue(appState: appState, meetingState: meetingState)
    }

    /// The problem as the Glass pill tells it, with its default fix.
    private func glassIssue(
        for state: NotchOverlayState,
        meetingState: GlassPillMeetingState? = nil
    ) -> GlassPillIssue? {
        GlassPillMenuProvider.issue(
            appState: appState,
            state: state,
            downloadState: currentDownloadState,
            meetingState: meetingState
        )
    }

    /// Changes whenever a new problem arrives in the Glass layout.
    private func glassIssueKey(
        for state: NotchOverlayState,
        meetingState: GlassPillMeetingState? = nil
    ) -> String? {
        guard appState.settingsManager.bottomPillLayout == .glass else { return nil }
        if case .error(let message, let subtype) = state {
            return "dictation|\(message)|\(String(describing: subtype))"
        }
        if let meetingState {
            switch meetingState {
            case .error(let message, let subtype, let canRetry):
                return "meetingError|\(message)|\(String(describing: subtype))|\(canRetry)"
            case .recording(_, _, let healthWarning?, let healthSubtype):
                return "meetingWarning|\(healthWarning)|\(String(describing: healthSubtype))"
            case .starting, .recording(_, _, nil, _), .saving, .saved:
                return nil
            }
        }
        if !NotchCoordinator.isDictationFlowState(state),
           let modelStatus = coordinator.activeModelStatus {
            return "modelStatus|\(modelStatus.id.uuidString)"
        }
        return nil
    }

    private func openGlassIssueIfNeeded(
        for state: NotchOverlayState,
        meetingState: GlassPillMeetingState? = nil
    ) {
        guard glassIssueKey(for: state, meetingState: meetingState) != nil else { return }
        glassHover.reduceMotion = reduceMotion
        glassHover.open(.mic)
    }

    private func toggleGlassIssue(
        for state: NotchOverlayState? = nil,
        meetingState: GlassPillMeetingState? = nil
    ) {
        glassHover.reduceMotion = reduceMotion
        let key = state.flatMap { glassIssueKey(for: $0, meetingState: meetingState) }
        if glassHover.isOpen, glassHover.zone == .mic {
            if let key {
                collapsedGlassIssueKey = key
            }
            glassHover.setResting(nil)
            glassHover.close()
        } else {
            collapsedGlassIssueKey = nil
            glassHover.open(.mic)
        }
    }

    private func performGlassFix(
        _ solution: GlassPillIssue.Solution,
        state: NotchOverlayState,
        meetingState: GlassPillMeetingState? = nil
    ) {
        switch solution.fix {
        case .copyDictation:
            GlassPillMenuProvider.performFix(
                appState: appState,
                coordinator: coordinator,
                solution: solution,
                state: state,
                meetingState: meetingState
            )
        case .downloadModel, .switchModel:
            GlassPillMenuProvider.performFix(
                appState: appState,
                coordinator: coordinator,
                solution: solution,
                state: state,
                meetingState: meetingState
            )
            if coordinator.activeModelStatus == nil {
                glassHover.close()
            }
        default:
            glassHover.close()
            GlassPillMenuProvider.performFix(
                appState: appState,
                coordinator: coordinator,
                solution: solution,
                state: state,
                meetingState: meetingState
            )
        }
    }

    /// The pill as it always is, with no voice to draw and a hazard in the
    /// right disc. Exactly as wide as the listening pill.
    @ViewBuilder
    private func glassIssueRow(for state: NotchOverlayState) -> some View {
        let issue = glassIssue(for: state)
        GlassPillRestingBars()
        if case .error(_, subtype: .paste) = state,
           let recovery = coordinator.activePasteRecovery {
            GlassPillCopyButton(copied: recovery.didUserExplicitlyCopy) {
                appState.copyActivePasteRecovery()
            }
            .overlay {
                InstantPillTooltip(
                    title: recovery.didUserExplicitlyCopy ? "Copied to clipboard" : "Copy dictation",
                    edge: pillTooltipEdge
                )
            }
            GlassPillIssueSlot(
                message: issue?.message ?? recovery.headline,
                onHover: { hovering in glassHoverChanged(.mic, hovering) },
                onToggle: { toggleGlassIssue(for: state) }
            )
            .glassPillZone(.mic, in: Self.pillLocalSpace)
        } else {
            GlassPillIssueSlot(
                message: issue?.message ?? "Something went wrong",
                onHover: { hovering in glassHoverChanged(.mic, hovering) },
                onToggle: { toggleGlassIssue(for: state) }
            )
            .glassPillZone(.mic, in: Self.pillLocalSpace)
        }
    }

    @ViewBuilder
    private func glassIdleModelStatusContent() -> some View {
        let activeModel = appState.modelRegistry.active
        let vendor = SpeechModelVendor.resolve(modelID: activeModel?.id)
        let modelTooltip = Self.glassModelTooltip(modelName: activeModel?.displayName, vendor: vendor)
        let issue = GlassPillMenuProvider.modelStatusIssue(appState: appState)
        let _ = glassHover.keepsOwnGlyph.remove(.model)

        HStack(spacing: GlassPillMetrics.gap) {
            glassModelDisc(vendor: vendor, label: modelTooltip)
            GlassPillRestingBars()
            GlassPillIssueSlot(
                message: issue?.message ?? "Model update",
                onHover: { hovering in glassHoverChanged(.mic, hovering) },
                onToggle: { toggleGlassIssue(for: .idle) }
            )
            .glassPillZone(.mic, in: Self.pillLocalSpace)
        }
    }

    /// The pill while a memory whisper is out: Resonant's own mark where
    /// the model's logo usually is, and a still waveform. As wide as the
    /// listening pill. Nothing on it opens a menu; the whisper is the drop.
    private func glassWhisperRow(pulseStartsAt: Date?) -> some View {
        HStack(spacing: GlassPillMetrics.gap) {
            GlassPillModelDisc(
                mark: .resonant(pulseStartsAt: pulseStartsAt),
                label: "Resonant"
            )
            GlassPillRestingBars()
            Color.clear
                .frame(width: GlassPillMetrics.disc, height: GlassPillMetrics.disc)
                .accessibilityHidden(true)
        }
    }

    private func glassModelDisc(
        vendor: SpeechModelVendor,
        label: String?,
        isWorking: Bool = false,
        isPreparingModel: Bool = false,
        showsMeetingBadge: Bool = false
    ) -> some View {
        // Ticks only while the model menu is actively animating: its mark is then
        // in flight to or from its row, and the disc must not show a second.
        TimelineView(.animation(paused: glassHover.zone != .model || !glassHover.isAnimating)) { _ in
            GlassPillModelDisc(
                mark: .vendor(vendor),
                accent: vendor.accent(for: glassRowPalette),
                isWorking: isWorking,
                isPreparingModel: isPreparingModel,
                showsMeetingBadge: showsMeetingBadge,
                label: label,
                markOpacity: glassHover.sourceOpacity(for: .model),
                onHover: { hovering in glassHoverChanged(.model, hovering) }
            )
        }
        .glassPillZone(.model, in: Self.pillLocalSpace)
    }

    /// The menu that stays out by itself right now, if any (see
    /// `GlassPillHoverModel.setResting`).
    private func glassRestingZone(
        for state: NotchOverlayState,
        showsCard: Bool,
        isDragging: Bool = false,
        showsWhisper: Bool = false
    ) -> GlassPillZone? {
        let rowKind = Self.glassRowKind(for: state, activity: coordinator.commandAgentActivity)
        if Self.glassWhisperRests(
            isGlass: appState.settingsManager.bottomPillLayout == .glass,
            showsWhisper: showsWhisper,
            isDictationFlow: NotchCoordinator.isDictationFlowState(state),
            isDragging: isDragging
        ) {
            return .waveform
        }
        if appState.settingsManager.bottomPillLayout == .glass, !isDragging, !showsCard {
            if rowKind == .issue,
               glassIssue(for: state)?.staysOpen == true,
               collapsedGlassIssueKey != glassIssueKey(for: state) {
                return .mic
            }
            if (rowKind == .listening || rowKind == .working),
               coordinator.activeModelStatus != nil {
                return .waveform
            }
            // A loud room: said over the waveform for a moment, then gone.
            if rowKind == .listening, coordinator.noiseWarning.isAnnouncing { return .waveform }
            if rowKind == nil,
               !NotchCoordinator.isDictationFlowState(state),
               coordinator.activeModelStatus != nil,
               collapsedGlassIssueKey != glassIssueKey(for: state) {
                return .mic
            }
        }
        return Self.glassRestingZone(
            isGlass: appState.settingsManager.bottomPillLayout == .glass,
            liveTranscriptPreviewEnabled: appState.settingsManager.liveTranscriptPreviewEnabled,
            rowKind: rowKind,
            showsCard: showsCard,
            liveText: coordinator.recordingLiveText,
            isDragging: isDragging
        )
    }

    /// The live words bubble's width, while it is the menu that is out.
    private func glassWordsWidth(
        from menu: GlassPillMenuContent?,
        hasMeetingState: Bool
    ) -> CGFloat {
        guard !hasMeetingState,
              glassHover.zone == .waveform,
              case .words(let text, _)? = menu
        else { return 0 }
        return GlassPillMenuContent.wordsSize(text).width
    }

    /// A memory whisper comes out by itself, above the middle of the pill,
    /// for as long as its prompt is active. Once the prompt is gone nothing
    /// rests there, so the drop flows back in.
    nonisolated static func glassWhisperRests(
        isGlass: Bool,
        showsWhisper: Bool,
        isDictationFlow: Bool,
        isDragging: Bool = false
    ) -> Bool {
        isGlass && showsWhisper && !isDictationFlow && !isDragging
    }

    /// Your words stream above the waveform by themselves when the glass
    /// pill is listening, "Show words as you speak" is on, and there are
    /// words. Off, the pill stays quiet until you hover it.
    nonisolated static func glassRestingZone(
        isGlass: Bool,
        liveTranscriptPreviewEnabled: Bool,
        rowKind: GlassRowKind?,
        showsCard: Bool = false,
        liveText: String?,
        isDragging: Bool = false
    ) -> GlassPillZone? {
        guard isGlass, !isDragging, liveTranscriptPreviewEnabled, !showsCard, rowKind == .listening,
              let liveText, !liveText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return .waveform
    }

    /// The end of what you've said, for the one-row words bubble: whole
    /// words from the newest back, about twice what the bubble shows (the
    /// rest has already dissolved off its left edge). Never an ellipsis.
    static func streamingTail(
        _ text: String,
        maxWidth: CGFloat = 2 * GlassPillMenuContent.wordsMaxWidth
    ) -> String {
        let normalized = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard GlassPillMenuContent.wordsTextWidth(normalized) > maxWidth else { return normalized }
        let words = normalized.split(separator: " ")
        // Fewest words dropped from the start that make it fit.
        var low = 1
        var high = words.count
        while low < high {
            let mid = (low + high) / 2
            if GlassPillMenuContent.wordsTextWidth(words[mid...].joined(separator: " ")) <= maxWidth {
                high = mid
            } else {
                low = mid + 1
            }
        }
        if low < words.count {
            return words[low...].joined(separator: " ")
        }
        // One word wider than everything: keep its end.
        let chars = Array(words.last.map(String.init) ?? normalized)
        var count = chars.count
        while count > 1, GlassPillMenuContent.wordsTextWidth(String(chars.suffix(count))) > maxWidth {
            count -= max(1, count / 8)
        }
        return String(chars.suffix(max(1, count)))
    }

    private func glassHoverChanged(_ zone: GlassPillZone, _ hovering: Bool) {
        glassHover.reduceMotion = reduceMotion
        glassHover.hover(zone, hovering)
    }

    /// What the menu that is out (or flowing back in) holds. Each part of
    /// the pill answers its own question: the logo, which model; the
    /// waveform, what you've said; the mic, which mic.
    private func glassMenuContent(
        for state: NotchOverlayState,
        meetingState: GlassPillMeetingState? = nil,
        whisper: GlassPillWhisper? = nil
    ) -> GlassPillMenuContent? {
        guard appState.settingsManager.bottomPillLayout == .glass,
              let zone = glassHover.zone else { return nil }
        // A whisper is the only thing the pill says while it is out.
        if let whisper, !NotchCoordinator.isDictationFlowState(state) {
            return .whisper(whisper)
        }
        if let kind = Self.glassRowKind(for: state, activity: coordinator.commandAgentActivity) {
            switch zone {
            case .model:
                let options = modelAvailabilityCache.options(
                    for: appState.modelRegistry,
                    openToken: modelMenuOpenToken
                )
                return options.isEmpty ? nil : .models(options)

            case .mic:
                if kind == .issue { return glassIssue(for: state).map { .issue($0) } }
                guard kind == .listening else { return nil }
                let options = MicSwitcherPopoverController.shared.optionsProvider?() ?? []
                let liveNoisy = coordinator.noiseWarning.isActive
                let reservesNoise = glassHover.micMenuShowsNoise(liveIsNoisy: liveNoisy)
                return options.isEmpty
                    ? nil
                    : .mics(
                        options,
                        pendingName: glassPendingMicName,
                        isNoisy: reservesNoise && liveNoisy,
                        reservesNoteSpace: reservesNoise
                    )

            case .waveform:
                if kind == .listening || kind == .working,
                   let modelIssue = GlassPillMenuProvider.modelStatusIssue(appState: appState) {
                    return .issue(modelIssue)
                }
                guard kind == .listening else { return nil }
                // Your words only when "Show words as you speak" is on; off,
                // the waveform keeps to how to stop.
                if appState.settingsManager.liveTranscriptPreviewEnabled,
                   let live = Self.trimmedNonEmpty(coordinator.recordingLiveText) {
                    return .words(Self.streamingTail(live), isHint: false)
                }
                if coordinator.noiseWarning.isAnnouncing || glassHover.isReturning(.noise) { return .noise }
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
        if let meetingState, !NotchCoordinator.isDictationFlowState(state) {
            switch zone {
            case .model:
                guard case .recording(_, let isPaused, _, _) = meetingState else { return nil }
                return .meetingQuickBar(
                    isPaused: isPaused,
                    isNotesOpen: appState.meetingFloatingNotesController.isVisible
                )
            case .mic:
                if let issue = meetingIssue(for: meetingState) {
                    return .issue(issue)
                }
                guard case .recording = meetingState else { return nil }
                let options = meetingMicOptions(
                    includeAuto: true,
                    maxRows: GlassPillMenuContent.maxMeetingMicRows
                )
                let listeningFrom = currentMeetingListeningFrom(meetingState: meetingState)
                return .meetingMics(options, listeningFrom: listeningFrom)
            case .waveform:
                guard case .saving = meetingState else { return nil }
                let notepad = appState.meetingRecorderManager?.notepad
                let activeStage = notepad?.processingStages.first(where: { $0.status == .active })?.title
                    ?? notepad?.processingHeadline
                    ?? "Saving meeting…"
                return Self.trimmedNonEmpty(activeStage).map { .words($0, isHint: true) }
            }
        }
        if !NotchCoordinator.isDictationFlowState(state), coordinator.activeModelStatus != nil {
            switch zone {
            case .model:
                let options = modelAvailabilityCache.options(
                    for: appState.modelRegistry,
                    openToken: modelMenuOpenToken
                )
                return options.isEmpty ? nil : .models(options)
            case .mic, .waveform:
                return GlassPillMenuProvider.modelStatusIssue(appState: appState).map { .issue($0) }
            }
        }
        return nil
    }

    private func currentMeetingListeningFrom(meetingState: GlassPillMeetingState) -> GlassPillListeningFrom {
        GlassPillMenuProvider.listeningFrom(appState: appState, meetingState: meetingState)
    }

    private func glassMenuGeometry(
        _ content: GlassPillMenuContent?,
        pillSize: CGSize,
        meetingState: GlassPillMeetingState? = nil
    ) -> GlassPillMenuGeometry? {
        guard let content, let zone = glassHover.zone else { return nil }
        let centred: Bool = switch content {
        case .issue, .words, .noise, .whisper: true
        case .models, .meetingQuickBar, .mics, .meetingMics: false
        }
        let trailingOffset: CGFloat = (!centred && meetingState?.showsTrailingStop == true)
            ? (GlassPillMetrics.disc + GlassPillMetrics.gap)
            : 0
        return GlassPillMenuGeometry(
            zone: zone,
            pillSize: pillSize,
            menuSize: content.size,
            centred: centred,
            trailingOffset: trailingOffset,
            availableLeftOverhang: presentation?.availableLeftOverhang,
            availableRightOverhang: presentation?.availableRightOverhang,
            menuCentred: content.prefersCentredMenu
        )
    }

    private func glassMenuOverlay(
        _ content: GlassPillMenuContent,
        state: NotchOverlayState,
        meetingState: GlassPillMeetingState? = nil
    ) -> some View {
        GeometryReader { proxy in
            if let geometry = glassMenuGeometry(content, pillSize: proxy.size, meetingState: meetingState) {
                let placement = GlassPillMenuPlacement(geometry)
                let isOpen = glassHover.isOpen
                let carriesSource = glassHover.zone.map(glassHover.carriesSource) ?? true
                let _ = glassHover.showing(content)
                TimelineView(.animation(paused: !glassHover.isAnimating)) { context in
                    let frame = glassHover.frame(toward: placement, at: context.date.timeIntervalSinceReferenceDate)
                    // The menu the drop is sliding away from dissolves out
                    // under the one it is sliding to.
                    if let outgoing = glassHover.outgoing, frame.outgoingOpacity > 0.001 {
                        GlassPillMenuHost(
                            blob: frame.blob,
                            opacity: frame.outgoingOpacity,
                            edge: pillMenuDirection,
                            pillHeight: proxy.size.height
                        ) {
                            GlassPillMenuView(
                                content: outgoing,
                                liveAudioMeter: appState.meetingRecorderManager?.liveAudioMeter
                            )
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                    GlassPillMenuHost(
                        blob: frame.blob,
                        opacity: frame.contentOpacity,
                        carriesSource: carriesSource,
                        edge: pillMenuDirection,
                        pillHeight: proxy.size.height
                    ) {
                        GlassPillMenuView(
                            content: content,
                            liveAudioMeter: appState.meetingRecorderManager?.liveAudioMeter,
                            onPickModel: { option in
                                // Picked: the menu flows back into the pill unless a prompt needs confirmation.
                                if GlassPillMenuProvider.pickModel(appState: appState, option: option) {
                                    if coordinator.activeModelStatus != nil {
                                        glassHover.reduceMotion = reduceMotion
                                        if let kind = Self.glassRowKind(for: state, activity: coordinator.commandAgentActivity),
                                           kind == .listening || kind == .working {
                                            glassHover.open(.waveform)
                                        } else {
                                            glassHover.open(.mic)
                                        }
                                    } else {
                                        glassHover.close()
                                    }
                                }
                            },
                            onMeetingAction: { action in
                                glassHover.close()
                                GlassPillMenuProvider.performMeetingQuickAction(appState: appState, action: action)
                            },
                            onPickMic: { option in
                                let micOptions: [MicSwitcherOption]
                                switch content {
                                case .mics(let options, _, _, _):
                                    micOptions = options
                                case .meetingMics(let options, _):
                                    micOptions = options
                                default:
                                    return
                                }
                                let result = GlassPillMenuProvider.pickMic(
                                    appState: appState,
                                    coordinator: coordinator,
                                    option: option,
                                    options: micOptions,
                                    meetingState: meetingState,
                                    state: state,
                                    requireSwitcherHookForDictation: true
                                )
                                guard result.accepted else { return }
                                if !option.isSelected && (meetingState == nil || NotchCoordinator.isDictationFlowState(state)) {
                                    glassPendingMicName = result.pendingName
                                }
                                glassHover.close()
                            },
                            onFix: { solution in performGlassFix(solution, state: state, meetingState: meetingState) },
                            onDismissIssue: {
                                glassHover.close()
                                GlassPillMenuProvider.dismissIssue(
                                    appState: appState,
                                    coordinator: coordinator,
                                    state: state,
                                    meetingState: meetingState
                                )
                            },
                            onWhisperAction: { action in
                                guard case .whisper(let whisper) = content else { return }
                                coordinator.triggerLearningPromptAction(
                                    action.promptAction,
                                    for: whisper.whisper.promptID
                                )
                            }
                        )
                    }
                }
                .allowsHitTesting(isOpen)

                // Where the menu rests: what counts as "over the menu", for
                // keeping it open and for the panel's own pointer tracking.
                let rect = geometry.menuRect
                let displayedMinY = pillMenuDirection == .below ? (proxy.size.height - rect.maxY) : rect.minY
                Color.clear
                    .frame(width: rect.width, height: rect.height + GlassPillMenuGeometry.gap)
                    .overlay {
                        AlwaysActiveHoverOverlay { hovering, _ in
                            glassHover.hoverMenu(hovering)
                            // Resting on a whisper holds it, and brings out Undo.
                            if case .whisper = content, coordinator.showsLearningPromptInBottomPill {
                                coordinator.setLearningPromptHovered(hovering)
                            }
                        }
                    }
                    .background {
                        GeometryReader { menuProxy in
                            let menuFrame = isOpen ? menuProxy.frame(in: .named(Self.pillLocalSpace)) : .zero
                            let menuBodyFrame = isOpen
                                ? CGRect(
                                    x: menuFrame.minX,
                                    y: pillMenuDirection == .below
                                        ? menuFrame.minY + GlassPillMenuGeometry.gap
                                        : menuFrame.minY,
                                    width: menuFrame.width,
                                    height: max(0, menuFrame.height - GlassPillMenuGeometry.gap)
                                )
                                : .zero
                            let interactiveFrame = (isOpen && content.isInteractive) ? menuBodyFrame : .zero
                            Color.clear
                                .preference(key: BottomPillFramePreferenceKey.self, value: interactiveFrame)
                                .preference(key: GlassPillPointerMapKey.self, value: GlassPillPointerMap(menu: menuFrame))
                        }
                    }
                    .offset(
                        x: rect.minX,
                        y: pillMenuDirection == .below ? displayedMinY - GlassPillMenuGeometry.gap : displayedMinY
                    )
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
        let hint = Self.trimmedNonEmpty(coordinator.effectiveRecordingHint)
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
        .glassPillZone(.waveform, in: Self.pillLocalSpace)

        BottomPillElapsedTimerView(
            coordinator: coordinator,
            isLocked: isLocked,
            isToggleMode: appState.settingsManager.hotkeyMode.normalized == .toggle
        )
        .fixedSize()

        TimelineView(.animation(paused: glassHover.zone != .mic || !glassHover.isAnimating)) { _ in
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
        .glassPillZone(.mic, in: Self.pillLocalSpace)
        .onChange(of: glassHover.interactiveZone, initial: true) { _, zone in
            syncGlassNoiseInteraction(zone: zone)
        }
        .onChange(of: glassPendingMicName) { _, _ in
            syncGlassNoiseInteraction(zone: glassHover.interactiveZone)
        }
    }

    private func syncGlassNoiseInteraction(zone: GlassPillZone?) {
        let micShowsNoise: Bool
        if zone == .mic {
            let options = MicSwitcherPopoverController.shared.optionsProvider?() ?? []
            let liveNoisy = coordinator.noiseWarning.isActive
            let reserves = glassHover.micMenuShowsNoise(liveIsNoisy: liveNoisy)
            micShowsNoise = GlassPillMenuContent.micsShowsNoiseFooter(
                options: options,
                pendingName: glassPendingMicName,
                isNoisy: reserves && liveNoisy
            )
        } else {
            micShowsNoise = false
        }
        coordinator.noiseWarning.syncGlassInteraction(
            activeZone: zone,
            micMenuShowsNoise: micShowsNoise
        )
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
                recordingDetails(holdLabel: holdLabel, layout: layout)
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
                                InstantPillTooltip(title: "Cancel command run", edge: pillTooltipEdge)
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
                    tooltipEdge: pillTooltipEdge,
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
        let fallback = (!showWaitHint
                && appState.meetingBackendDownloader.activeKind == nil
                && appState.modelRegistry.stagedDownloadModelID == nil)
            ? appState.fallbackDictationModelOption()
            : nil
        return HStack(alignment: .center, spacing: metrics.rowSpacing) {
            HStack(alignment: .center, spacing: metrics.rowSpacing) {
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
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(download.statusText)
            .accessibilityValue(Self.modelDownloadAccessibilityValue(progress: download.progress, caption: caption))

            if let fallback {
                pillRowActionButton(label: "Use \(fallback.name)") {
                    appState.useFallbackModelFromIndicator(id: fallback.id, retryPendingAudio: false)
                }
            }
        }
        // Hugs its content; in Classic it still starts at the pill's leading edge.
        .frame(
            minWidth: max(0, metrics.minWidth - metrics.leadingPadding - metrics.trailingPadding),
            alignment: .leading
        )
    }

    nonisolated static func modelDownloadAccessibilityValue(progress: Double?, caption: String?) -> String {
        let percent = progress.map { "\(Int((min(max($0, 0), 1) * 100).rounded())) percent" }
        return [percent, caption].compactMap { $0 }.joined(separator: ", ")
    }

    @ViewBuilder
    private func nonGlassModelStatusRow(_ status: PillModelStatus) -> some View {
        let issue = GlassPillIssue.makeModelStatus(status)
        let metrics = Self.metrics(for: appState.settingsManager.bottomPillLayout)
        HStack(spacing: 10) {
            Group {
                switch status.kind {
                case .warmingWhileListening, .bufferingAtStop, .downloadingForNext:
                    BottomPillTransferRing(progress: issue.progress, size: metrics.orbSize)
                case .needsDownload:
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.88))
                case .unavailable:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.88))
                }
            }
            .fixedSize()

            BottomPillMaxWidthLayout(maxWidth: 300) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(issue.message)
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

            if let progress = issue.progress {
                Text("\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.60))
                    .frame(minWidth: 30, alignment: .trailing)
            }

            HStack(spacing: 6) {
                if let primary = issue.solution {
                    pillRowActionButton(label: primary.label, icon: primary.icon) {
                        GlassPillMenuProvider.performFix(
                            appState: appState,
                            coordinator: coordinator,
                            solution: primary,
                            state: coordinator.state
                        )
                    }
                }
                if let secondary = issue.secondarySolution {
                    pillRowActionButton(label: secondary.label, icon: secondary.icon) {
                        GlassPillMenuProvider.performFix(
                            appState: appState,
                            coordinator: coordinator,
                            solution: secondary,
                            state: coordinator.state
                        )
                    }
                }
                if issue.showsDismiss {
                    pillRowDismissButton {
                        coordinator.clearModelStatus()
                    }
                }
            }
        }
    }

    private func errorRow(_ issue: NotchIssuePresentation, state: NotchOverlayState) -> some View {
        let pasteRecovery: PasteRecoveryContext? = if case .error(_, subtype: .paste) = state {
            coordinator.activePasteRecovery
        } else {
            nil
        }
        let fallbackModel: ModelSwitchFallbackOption? = if case .error(_, subtype: .model) = state {
            appState.fallbackDictationModelOption()
        } else {
            nil
        }
        let titleText = pasteRecovery?.headline ?? issue.title
        let detailText = pasteRecovery?.detailLine ?? issue.detail

        return HStack(spacing: 10) {
            Image(systemName: issue.icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(issue.tint)
                .fixedSize()
            BottomPillMaxWidthLayout(maxWidth: 340) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(titleText)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let detailText {
                        Text(detailText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.66))
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack(spacing: 6) {
                if let pasteRecovery {
                    pillRowActionButton(
                        label: pasteRecovery.didUserExplicitlyCopy ? "Copied" : "Copy",
                        icon: pasteRecovery.didUserExplicitlyCopy ? "checkmark" : "doc.on.clipboard"
                    ) {
                        appState.copyActivePasteRecovery()
                    }
                } else if let fallbackModel {
                    pillRowActionButton(label: "Use \(fallbackModel.name)") {
                        appState.useFallbackModelFromIndicator(
                            id: fallbackModel.id,
                            retryPendingAudio: appState.canRetryLastFailedDictation
                        )
                    }
                }
                if let action = issue.actionLabel {
                    pillRowActionButton(label: action) {
                        if issue.performsRetry {
                            Task { await appState.retryLastFailedDictation() }
                        } else if case .error(let message, let subtype) = state {
                            appState.performNotchIssueFix(message: message, subtype: subtype)
                        }
                    }
                }
                if pasteRecovery != nil {
                    pillRowDismissButton {
                        appState.dismissPasteRecovery()
                    }
                } else if fallbackModel != nil {
                    pillRowDismissButton {
                        coordinator.dismissErrorImmediately()
                    }
                }
            }
        }
    }

    private func pillRowActionButton(
        label: String,
        icon: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 10, weight: .semibold))
                }
                Text(label)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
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
        }
        .buttonStyle(.plain)
        .fixedSize()
        .clickableCursor()
    }

    private func pillRowDismissButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.82))
                .frame(width: 24, height: 24)
                .contentShape(Circle())
                .background(Circle().fill(Color.white.opacity(0.12)))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.20), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .clickableCursor()
        .accessibilityLabel("Dismiss")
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
    var tooltipEdge: FloatingTooltipEdge = .above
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
                InstantPillTooltip(title: "Cancel agent run", edge: tooltipEdge)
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

struct CommandReplyPillCard: View {
    let agentName: String
    let replyText: String
    let success: Bool
    let isLong: Bool
    var tooltipEdge: FloatingTooltipEdge = .above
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
                    InstantPillTooltip(title: "Dismiss", edge: tooltipEdge)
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
    var subtitle: String? = nil
    var edge: FloatingTooltipEdge = .above

    @State private var token = UUID()

    var body: some View {
        AlwaysActiveHoverOverlay { hovering, screenRect in
            if hovering, !screenRect.isEmpty {
                FloatingTooltipPresenter.shared.show(
                    title: title,
                    subtitle: subtitle,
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

private struct MeetingCompletionCapsuleModifier: ViewModifier {
    let appState: AppState
    let activeState: NotchOverlayState
    let displayedMeetingState: GlassPillMeetingState?
    let isGlass: Bool

    func body(content: Content) -> some View {
        if isGlass, !NotchCoordinator.isDictationFlowState(activeState) {
            switch displayedMeetingState {
            case .saved:
                content
                    .contentShape(Capsule())
                    .onTapGesture {
                        appState.openActiveMeetingInMainWindow()
                        appState.dismissMeetingSavedFeedback()
                    }
                    .clickableCursor()
                    .overlay {
                        AlwaysActiveHoverOverlay { hovering, _ in
                            if hovering {
                                appState.pauseMeetingSavedDismissal()
                            } else {
                                appState.resumeMeetingSavedDismissal()
                            }
                        }
                    }
            case .saving:
                content
                    .contentShape(Capsule())
                    .onTapGesture {
                        appState.openActiveMeetingInMainWindow()
                    }
                    .clickableCursor()
            case .starting, .recording, .error, nil:
                content
            }
        } else {
            content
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
