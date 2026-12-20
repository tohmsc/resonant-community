import AppKit
import Observation
import SwiftUI

/// Window controller for the experimental floating Glass Circle form of the Glass Pill.
/// Owns a non-activating `490 × 362` Liquid Glass panel centered on the `34 × 34` circle,
/// magnetic drag/throw/snap across displays, 0 ms hover mark swap, fly-through guard,
/// VoiceOver actions, and anchored command reply cards.
@MainActor
final class GlassCircleController {
    let coordinator: NotchCoordinator
    private unowned let appState: AppState
    let presentation = GlassCirclePresentationModel()

    private var panel: GlassCirclePanel?
    private var containerView: GlassCircleContainerView?
    private var hostingView: FirstMouseHostingView<GlassCircleRootView>?
    private var discEventView: GlassCircleDiscEventView?
    private var replyPanel: NonActivatingPillPanel?
    private var replyHostingView: FirstMouseHostingView<GlassCircleCommandReplyContainerView>?

    private var isActive = false
    private var isExternallyDriven = false
    private var externallyActiveForSelection = true
    private var externallyProvidedOverlayReady: Bool?
    private var externallyProvidedModelTransfer: IndicatorModelTransferState?

    private var globalMoveMonitor: Any?
    private var localMoveMonitor: Any?
    private var globalOutsideClickMonitor: Any?
    private var localOutsideClickMonitor: Any?
    private var fullscreenObserverTokens: [NSObjectProtocol] = []
    private var appObserverTokens: [NSObjectProtocol] = []

    private var flyThroughGuard = GlassCircleFlyThroughGuard()
    private var flyThroughTask: Task<Void, Never>?
    private var detentTask: Task<Void, Never>?
    private var idleDimTask: Task<Void, Never>?
    private var springTask: Task<Void, Never>?
    private var bannerOpenTask: Task<Void, Never>?
    private var bannerCloseTask: Task<Void, Never>?
    private var modelReadyTask: Task<Void, Never>?
    var whisperSync = GlassCircleWhisperSync()
    private var interactiveWatchdogTask: Task<Void, Never>?
    private var staleDragRecoveryTask: Task<Void, Never>?
    private var deferredMouseUpRecheckTask: Task<Void, Never>?
    private static let staleDragRecoveryGrace: Duration = .milliseconds(80)

    private let spaceObserver = IndicatorSpaceTransitionObserver()
    private var isObservingSpace = false
    private let screenTopologyCache: NotchScreenCache<Bool, [BottomDictationPillController.ScreenTopologyEntry]>

    private var dragSession: DragSession?
    private var lastAnnouncedVoiceOverKey: String?
    private var lastObservedDictationState: NotchOverlayState = .idle
    private var lastObservedMeetingPhase: MeetingCompanionState.Phase = .hidden
    private var lastObservedMeetingState: GlassPillMeetingState? = nil
    private var lastObservedModelStatusID: UUID? = nil
    private var lastNoiseDropHovered = false
    private var currentScreenDisplayID: CGDirectDisplayID?
    private var cachedReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    private var lastFullscreenOnTop = false
    private var hasEvaluatedFullscreen = false
    private var lastPlacedPositionKey: String?
    private var lastAccessibilityKey: String?

    var pointerLocationProvider: () -> CGPoint = { NSEvent.mouseLocation }
    var pressedMouseButtonsProvider: () -> Int = { NSEvent.pressedMouseButtons }
    var currentTimeProvider: () -> TimeInterval = { Date.timeIntervalSinceReferenceDate }
    var eventUptimeProvider: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    lazy var fullScreenAppOnTopProvider: () -> Bool = FullScreenFrontmostDetector.makeNonBlockingProvider { [weak self] in
        self?.refreshFullscreenVisibility()
    }
    var hapticPerformer: () -> Void = {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    private struct DragSession {
        let startMouseScreen: CGPoint
        let startCircleCenter: CGPoint
        let startDisplayID: CGDirectDisplayID?
        var moved = false
        var lastMouseScreen: CGPoint
        var lastTimestamp: TimeInterval
        var velocity: CGPoint = .zero
        var lastSnapTarget: GlassCircleGeometry.SnapTarget = .free
    }

    init(
        coordinator: NotchCoordinator,
        appState: AppState,
        screenTopologyProvider: @escaping () -> [BottomDictationPillController.ScreenTopologyEntry] = BottomDictationPillController.currentScreenTopology
    ) {
        self.coordinator = coordinator
        self.appState = appState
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

    // MARK: - Lifecycle

    func setup() {
        guard !isActive else { return }
        isActive = true
        presentation.hoverModel.onDropStateChanged = { [weak self] in
            guard let self else { return }
            self.presentation.refreshResolvedDropGeometry()
            self.syncPanelMouseAcceptance()
        }
        installNotificationObservers()
        observe()
        refreshFullscreenVisibility()
        syncPresentation()
    }

    func teardown() {
        guard isActive || panel != nil else { return }
        isActive = false
        cancelAllTasks()
        presentation.cancelClockSettleTask()
        lastPlacedPositionKey = nil
        lastAccessibilityKey = nil
        hasEvaluatedFullscreen = false
        setPointerMonitorsInstalled(false)
        setOutsideClickMonitorInstalled(false)
        removeNotificationObservers()
        spaceObserver.stop()
        isObservingSpace = false
        hideCommandReplyPanel()
        presentation.hoverModel.onDropStateChanged = nil
        presentation.clearResolvedDrop()
        presentation.hoverModel.close(immediately: true)
        lastNoiseDropHovered = false
        coordinator.noiseWarning.syncGlassInteraction(activeZone: nil, micMenuShowsNoise: false)
        presentation.isPresented = false
        cancelDragSession()
        setIgnoresMouseEvents(true)
        panel?.orderOut(nil)
        containerView?.refreshTrackingArea()
        panel?.close()
        panel = nil
        containerView = nil
        hostingView = nil
        discEventView = nil
    }

    func setExternallyDriven(_ externallyDriven: Bool) {
        isExternallyDriven = externallyDriven
    }

    func render(snapshot: IndicatorVisualizationSnapshot, isActiveForSelection: Bool) {
        isExternallyDriven = true
        externallyActiveForSelection = isActiveForSelection
        externallyProvidedOverlayReady = snapshot.isOverlayReadyForPresentation
        externallyProvidedModelTransfer = snapshot.modelTransfer
        if !isActive && isActiveForSelection {
            setup()
            return
        }
        syncPresentation()
    }

    func repositionForDisplayChange() {
        screenTopologyCache.invalidate()
        lastPlacedPositionKey = nil
        guard isActive else { return }
        if dragSession == nil && springTask == nil {
            placePanelAtStoredPosition()
        }
        if let panel, panel.isVisible {
            IndicatorOverlayWindowSupport.ensureVisiblePanelOnActiveSpace(
                panel,
                level: BottomDictationPillController.panelWindowLevel,
                observer: spaceObserver,
                recreatePanel: { [weak self] in self?.recreatePanelPreservingContent() },
                retryAction: { [weak self] in self?.repositionForDisplayChange() }
            )
        }
        syncCommandReplyPanel()
        refreshFullscreenVisibility()
    }

    func handleActivationPolicyChange() {
        guard isActive else { return }
        if let panel {
            IndicatorOverlayWindowSupport.reassertPanelAfterActivationPolicyChange(
                panel,
                level: BottomDictationPillController.panelWindowLevel
            )
        }
        syncCommandReplyPanel()
    }

    @discardableResult
    nonisolated static func normalizedModelReadyName(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = " is ready"
        if trimmed.lowercased() == "is ready" {
            return ""
        }
        guard trimmed.lowercased().hasSuffix(suffix) else { return trimmed }
        return String(trimmed.dropLast(suffix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func presentModelReady(
        title: String,
        detail: String? = nil,
        source: ModelPreparationSource = .unknown,
        duration: Duration = .seconds(1.8),
        isQuietSettingsCompletion: Bool = false
    ) -> Bool {
        guard isActive else { return false }
        let cleanTitle = Self.normalizedModelReadyName(title)
        guard !cleanTitle.isEmpty else { return false }
        let now = currentTimeProvider()
        presentation.modelReadyBannerName = cleanTitle
        presentation.downloadFinishedAt = now
        presentation.scheduleClockSettleIfNeeded(nowRef: now)
        syncPresentation()

        modelReadyTask?.cancel()
        modelReadyTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, !Task.isCancelled else { return }
            self.presentation.modelReadyBannerName = nil
            self.modelReadyTask = nil
            self.syncPresentation()
        }
        return true
    }

    func indicatorAnchor() -> (rect: CGRect, edge: FloatingTooltipEdge)? {
        let circleRect = currentCircleScreenRect()
        let edge: FloatingTooltipEdge = activeDropSnapshot().edge == .below ? .below : .above
        return (circleRect, edge)
    }

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    // MARK: - Testing Hooks

    var isPanelVisibleForTesting: Bool { panel?.isVisible ?? false }
    var panelForTesting: NSPanel? { panel }
    var panelFrameForTesting: CGRect? { panel?.frame }
    var circleScreenRectForTesting: CGRect { currentCircleScreenRect() }
    var presentationModelForTesting: GlassCirclePresentationModel { presentation }
    var hasActiveDragSessionForTesting: Bool { dragSession != nil }
    var hasPendingStaleDragRecoveryForTesting: Bool { staleDragRecoveryTask != nil }
    var hasPendingDeferredMouseUpRecheckForTesting: Bool { deferredMouseUpRecheckTask != nil }
    var spaceObserverStartCount: Int { spaceObserver.startCount }

    func refreshFullscreenVisibilityForTesting() {
        refreshFullscreenVisibility()
    }

    func handlePointerMoveForTesting(
        screenPoint: CGPoint,
        timestamp: TimeInterval? = nil,
        anyMouseButtonDown: Bool? = nil
    ) {
        let originalProvider = pointerLocationProvider
        pointerLocationProvider = { screenPoint }
        handlePointerMoved(
            atTimestamp: timestamp ?? eventUptimeProvider(),
            anyMouseButtonDown: anyMouseButtonDown ?? (pressedMouseButtonsProvider() != 0)
        )
        pointerLocationProvider = originalProvider
    }

    func handlePointerEventForTesting(
        type: NSEvent.EventType,
        buttonNumber: Int = 0,
        timestamp: TimeInterval? = nil,
        isGlobal: Bool = true
    ) {
        handlePointerMonitorEvent(
            type: type,
            buttonNumber: buttonNumber,
            timestamp: timestamp ?? eventUptimeProvider(),
            isGlobal: isGlobal
        )
    }

    func simulateDiscMouseDownForTesting(screenPoint: CGPoint? = nil) {
        springTask?.cancel()
        springTask = nil
        flyThroughTask?.cancel()
        flyThroughTask = nil
        staleDragRecoveryTask?.cancel()
        staleDragRecoveryTask = nil

        let center = currentCircleScreenRect()
        let startScreen = screenPoint ?? CGPoint(x: center.midX, y: center.midY)
        dragSession = DragSession(
            startMouseScreen: startScreen,
            startCircleCenter: CGPoint(x: center.midX, y: center.midY),
            startDisplayID: currentScreenDisplayID ?? activeDragScreen(forScreenPoint: startScreen)?.displayID,
            moved: false,
            lastMouseScreen: startScreen,
            lastTimestamp: eventUptimeProvider()
        )
        presentation.isPressing = true
        wakeInkImmediately()
        startInteractiveWatchdogIfNeeded()
        syncPanelMouseAcceptance()
    }

    func simulateClickForTesting() {
        performCircleClick()
    }

    func simulateRightClickForTesting() {
        openPinnedFullMenu()
    }

    func simulateDragForTesting(
        from start: CGPoint,
        to end: CGPoint,
        velocity: CGPoint = .zero,
        immediateSettle: Bool = true
    ) {
        guard let panel else { return }
        let startOrigin = GlassCircleGeometry.panelOrigin(forCircleCenter: start)
        panel.setFrameOrigin(startOrigin)
        let dx = end.x - start.x
        let dy = end.y - start.y
        if hypot(dx, dy) < GlassCircleGeometry.dragSlop {
            performCircleClick()
            return
        }
        guard !appState.settingsManager.glassCirclePositionPinned else { return }
        presentation.dropMode = .none
        presentation.isHoverDropRequested = false
        presentation.clearResolvedDrop()
        presentation.hoverModel.close(immediately: true)
        let targetScreen = activeDragScreen(forScreenPoint: end)
        let visible = targetScreen?.visibleFrame ?? presentation.visibleFrame
        let clampedEnd = GlassCircleGeometry.clampedCenter(end, visibleFrame: visible)
        completeDragRelease(finalCenter: clampedEnd, velocity: velocity, visibleFrame: visible, screen: targetScreen, immediate: immediateSettle)
    }

    // MARK: - Presentation Observation & Sync

    private func observe() {
        guard isActive else { return }
        withObservationTracking {
            let settings = appState.settingsManager
            _ = appState.isOverlayReadyForPresentation
            _ = settings.dictationIndicatorStyle
            _ = settings.bottomPillLayout
            _ = settings.glassCircleEnabled
            _ = settings.glassCirclePosition
            _ = settings.glassCircleDisplayID
            _ = settings.glassCircleHideWhenIdle
            _ = settings.glassCirclePositionPinned
            _ = settings.glassPillClearGlass
            _ = settings.pinnedDisplayId
            _ = settings.meetingIndicatorStyle
            _ = settings.notchHidden
            _ = settings.hotkeyMode
            _ = settings.hotkeyTrigger
            _ = settings.liveTranscriptPreviewEnabled
            _ = settings.onboardingCompleted

            _ = coordinator.state
            _ = coordinator.recordingLocked
            _ = coordinator.observedMicroCalloutTextTuple
            _ = coordinator.recordingMicInfo
            _ = coordinator.isAudioInputSilent
            _ = coordinator.noiseWarning.phase
            _ = presentation.dropMode
            _ = coordinator.commandAgentActivity
            _ = coordinator.activePasteRecovery
            _ = coordinator.activeModelStatus
            coordinator.trackLearningWhisperState()
            _ = appState.modelRegistry.active?.id
            _ = appState.modelRegistry.active?.displayName
            _ = appState.modelRegistry.isDownloading
            _ = appState.modelRegistry.downloadProgress
            _ = appState.modelRegistry.downloadPhase
            _ = appState.modelRegistry.preparationState
            _ = appState.modelRegistry.activePreparationSource
            _ = appState.modelRegistry.stagedDownloadModelID
            _ = appState.modelRegistry.stagedDownloadProgress
            _ = appState.modelRegistry.stagedDownloadPhase
            _ = appState.modelRegistry.stagedDownloadIsLoading
            _ = appState.modelRegistry.stagedDownloadErrorModelID
            _ = appState.meetingBackendDownloader.activeKind
            _ = appState.meetingBackendDownloader.progress

            _ = appState.meetingCompanionState.phase
            _ = appState.meetingCompanionState.origin
            _ = appState.meetingCompanionState.title
            _ = appState.meetingCompanionState.detectedAppName
            _ = appState.meetingCompanionState.detectedContinuableMeetingTitle
            _ = appState.meetingCompanionState.audioHealthMessage
            _ = appState.meetingCompanionState.audioHealthSubtype
            _ = appState.meetingCompanionState.errorMessage
            _ = appState.meetingCompanionState.errorSubtype
            _ = appState.meetingCompanionState.lastSavedWordCount
            _ = appState.meetingFloatingNotesController.isVisible
            _ = appState.canRetryLastFailedMeeting
            _ = appState.canRetryLastFailedDictation
            _ = appState.isCancellingMeetingStart

            if let manager = appState.meetingRecorderManager {
                _ = manager.isRecording
                _ = manager.isStartingSession
                _ = manager.isPaused
                _ = manager.activeMicrophoneName
                _ = manager.activeSystemAudioDeviceName
                _ = manager.captureMode
                if appState.meetingCompanionState.phase == .processing {
                    _ = manager.notepad.processingHeadline
                    _ = manager.notepad.processingStages
                }
            }
            _ = appState.resolvedInputDevice?.id
            _ = appState.resolvedInputDevice?.name
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.syncPresentation()
                self.observe()
            }
        }
    }

    func syncPresentation() {
        let settings = appState.settingsManager
        let now = currentTimeProvider()
        let reduceMotion = cachedReduceMotion
        presentation.hoverModel.reduceMotion = reduceMotion

        let style = settings.dictationIndicatorStyle
        let isStyleAllowed = !isExternallyDriven || externallyActiveForSelection
        let circleSelected = isStyleAllowed
            && style == .bottomPill
            && settings.bottomPillLayout == .glass
            && settings.glassCircleEnabled

        guard isActive && circleSelected else {
            isObservingSpace = false
            spaceObserver.stop()
            if presentation.isPresented { presentation.isPresented = false }
            cancelDragSession()
            if presentation.pendingMicName != nil { presentation.pendingMicName = nil }
            presentation.setDropModeIfChanged(.none)
            presentation.setHoverDropRequestedIfChanged(false)
            presentation.clearResolvedDrop()
            presentation.hoverModel.close(immediately: true)
            setPointerMonitorsInstalled(false)
            setOutsideClickMonitorInstalled(false)
            setIgnoresMouseEvents(true)
            panel?.orderOut(nil)
            containerView?.refreshTrackingArea()
            hideCommandReplyPanel()
            return
        }

        let newState = BottomDictationPill.renderedState(for: coordinator.state)
        let activeModel = appState.modelRegistry.active
        let newVendor = SpeechModelVendor.resolve(modelID: activeModel?.id)
        let newDownload: BottomPillModelDownloadState? = appState.isOverlayReadyForPresentation
            ? (isExternallyDriven
                ? externallyProvidedModelTransfer
                : IndicatorModelTransferResolver.resolve(appState: appState))
            : nil

        let hostsMeeting = BottomDictationPillController.hostsMeetingIndicator(
            dictationStyle: style,
            bottomPillLayout: settings.bottomPillLayout,
            meetingStyle: settings.meetingIndicatorStyle,
            notchHidden: settings.notchHidden
        )
        let companion = appState.meetingCompanionState
        let manager = appState.meetingRecorderManager
        let newMeetingState = BottomDictationPillController.resolveMeetingState(
            hostsMeetingIndicator: hostsMeeting,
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

        // Track phase transitions before overwriting state
        let wasDictatingOverMeeting = presentation.isDictatingDuringMeeting
        let wasLocked = presentation.isLocked
        let wasProcessing = isProcessingState(lastObservedDictationState)
        let nowProcessing = isProcessingState(newState)
        let wasDone = isDoneState(lastObservedDictationState)
        let nowDone = isDoneState(newState)

        let nextSurfaceStyle = GlassPillFeatureFlag.resolveSurfaceStyle(
            localValue: settings.glassPillClearGlass,
            hasExplicitLocalValue: settings.hasExplicitGlassPillClearGlassPreference
        )
        if presentation.surfaceStyle != nextSurfaceStyle { presentation.surfaceStyle = nextSurfaceStyle }
        if presentation.renderedState != newState { presentation.renderedState = newState }
        let nextModelID = activeModel?.id
        if presentation.activeModelID != nextModelID { presentation.activeModelID = nextModelID }
        let nextModelName = activeModel?.displayName ?? "No model"
        if presentation.activeModelName != nextModelName { presentation.activeModelName = nextModelName }
        if presentation.vendor != newVendor { presentation.vendor = newVendor }
        let nextMicName = coordinator.recordingMicInfo?.name ?? appState.resolvedInputDevice?.name ?? "Default Mic"
        if presentation.micName != nextMicName { presentation.micName = nextMicName }
        let nextMicFallback = coordinator.recordingMicInfo?.isFallback ?? false
        if presentation.micFallback != nextMicFallback { presentation.micFallback = nextMicFallback }
        let nextNoisePhase = coordinator.noiseWarning.phase
        if presentation.noiseWarningPhase != nextNoisePhase { presentation.noiseWarningPhase = nextNoisePhase }
        let isListeningState: Bool
        switch newState {
        case .recording, .command(.listening):
            isListeningState = true
        default:
            isListeningState = false
        }
        if !isListeningState, presentation.pendingMicName != nil {
            presentation.pendingMicName = nil
        }
        let nextLocked = coordinator.recordingLocked || settings.hotkeyMode == .toggle
        if presentation.isLocked != nextLocked { presentation.isLocked = nextLocked }
        if presentation.isPositionPinned != settings.glassCirclePositionPinned {
            presentation.isPositionPinned = settings.glassCirclePositionPinned
        }
        let (nextLiveEnabled, nextLiveWords) = coordinator.glassCircleTranscriptChannel(
            liveTranscriptPreviewEnabled: settings.liveTranscriptPreviewEnabled
        )
        if presentation.liveTranscriptEnabled != nextLiveEnabled {
            presentation.liveTranscriptEnabled = nextLiveEnabled
        }
        if presentation.liveWords != nextLiveWords {
            presentation.liveWords = nextLiveWords
        }
        let nextNotesOpen = appState.meetingFloatingNotesController.isVisible
        if presentation.isNotesOpen != nextNotesOpen { presentation.isNotesOpen = nextNotesOpen }
        let nextMeetingPhase: MeetingCompanionState.Phase = hostsMeeting ? companion.phase : .hidden
        if presentation.meetingPhase != nextMeetingPhase { presentation.meetingPhase = nextMeetingPhase }
        if presentation.meetingOrigin != companion.origin { presentation.meetingOrigin = companion.origin }
        if presentation.meetingTitle != companion.title { presentation.meetingTitle = companion.title }
        let nextDetectedApp = companion.detectedAppName ?? appState.notchCoordinator.meetingDetectedApp
        if presentation.detectedAppName != nextDetectedApp { presentation.detectedAppName = nextDetectedApp }
        if presentation.detectedContinuableTitle != companion.detectedContinuableMeetingTitle {
            presentation.detectedContinuableTitle = companion.detectedContinuableMeetingTitle
        }
        if presentation.meetingState != newMeetingState { presentation.meetingState = newMeetingState }
        if presentation.modelDownloadState != newDownload { presentation.modelDownloadState = newDownload }
        let nextModelStatus = coordinator.activeModelStatus
        if presentation.activeModelStatus != nextModelStatus {
            presentation.activeModelStatus = nextModelStatus
        }
        if nextModelStatus?.id != lastObservedModelStatusID {
            lastObservedModelStatusID = nextModelStatus?.id
            if nextModelStatus != nil && presentation.isFixDropSuppressed {
                presentation.isFixDropSuppressed = false
            }
        }

        let hotkey = settings.hotkeyTrigger == .fn ? "fn" : settings.hotkeyTrigger.shortName
        let mode: DictationMode = if case .recording(let m, _, _) = newState { m } else { .command }
        let nextHoldHint = BottomDictationPill.recordingHoldLabel(
            mode: mode,
            locked: coordinator.recordingLocked,
            hotkey: hotkey,
            hotkeyMode: settings.hotkeyMode,
            layout: .glass
        )
        if presentation.holdHint != nextHoldHint { presentation.holdHint = nextHoldHint }

        if let newMeetingState {
            let nextListeningFrom = GlassPillMenuProvider.listeningFrom(appState: appState, meetingState: newMeetingState)
            if presentation.listeningFrom != nextListeningFrom {
                presentation.listeningFrom = nextListeningFrom
            }
        }

        // Transition timestamps
        var scheduledTimestamp = false
        if wasProcessing != nowProcessing {
            presentation.processingFromGather = presentation.isHovered ? 0 : 1
            presentation.processingChangedAt = nowProcessing ? now : nil
        }
        if wasDone != nowDone {
            presentation.dictationDoneAt = nowDone ? now : nil
            if nowDone { scheduledTimestamp = true }
        }
        if wasLocked != presentation.isLocked {
            presentation.latchChangedAt = now
            presentation.latchTargetLocked = presentation.isLocked
            scheduledTimestamp = true
        }
        if wasDictatingOverMeeting && !presentation.isDictatingDuringMeeting && newMeetingState?.isCapturing == true {
            presentation.dictationPulseIntoMeetingAt = now
            scheduledTimestamp = true
        }

        handleMeetingTransition(from: lastObservedMeetingState, to: newMeetingState, now: now)
        if case .recording = newMeetingState, presentation.meetingIgnitionAt != nil {
            scheduledTimestamp = true
        } else if case .saved = newMeetingState, presentation.meetingSavedAt != nil {
            scheduledTimestamp = true
        }
        if lastObservedMeetingPhase != companion.phase, companion.phase == .detecting || companion.phase == .error {
            if presentation.isFixDropSuppressed { presentation.isFixDropSuppressed = false }
        }
        if isErrorState(newState) && !isErrorState(lastObservedDictationState) {
            if presentation.isFixDropSuppressed { presentation.isFixDropSuppressed = false }
        }

        lastObservedDictationState = newState
        lastObservedMeetingPhase = companion.phase
        lastObservedMeetingState = newMeetingState

        syncMemoryWhisper(now: now, reduceMotion: reduceMotion)
        if presentation.whisperAbsorbedAt != nil {
            scheduledTimestamp = true
        }
        if scheduledTimestamp {
            presentation.scheduleClockSettleIfNeeded(nowRef: now)
        }
        presentation.syncHoverLifecycle(appState: appState, reduceMotion: reduceMotion)
        syncCircleNoiseInteraction()

        let shouldShow = !settings.glassCircleHideWhenIdle || presentation.hasActiveWorkOrOverlay
        let overlayReady = isExternallyDriven
            ? (externallyProvidedOverlayReady ?? appState.isOverlayReadyForPresentation)
            : appState.isOverlayReadyForPresentation
        let ready = overlayReady || presentation.meetingPhase == .detecting || presentation.meetingState != nil
        guard shouldShow && ready else {
            lastNoiseDropHovered = false
            coordinator.noiseWarning.syncGlassInteraction(activeZone: nil, micMenuShowsNoise: false)
            isObservingSpace = false
            spaceObserver.stop()
            if presentation.isPresented { presentation.isPresented = false }
            cancelDragSession()
            presentation.setDropModeIfChanged(.none)
            presentation.setHoverDropRequestedIfChanged(false)
            presentation.clearResolvedDrop()
            presentation.hoverModel.close(immediately: true)
            setPointerMonitorsInstalled(false)
            setOutsideClickMonitorInstalled(false)
            setIgnoresMouseEvents(true)
            panel?.orderOut(nil)
            containerView?.refreshTrackingArea()
            hideCommandReplyPanel()
            return
        }

        let panel = ensurePanel()
        if !presentation.isPresented { presentation.isPresented = true }
        let circleDisplayID = settings.glassCircleDisplayID ?? -1
        let pinnedDisplayID = settings.pinnedDisplayId ?? -1
        let positionKey = "\(settings.glassCirclePosition.x),\(settings.glassCirclePosition.y)|\(circleDisplayID)|\(pinnedDisplayID)"
        if dragSession == nil && springTask == nil && (!panel.isVisible || lastPlacedPositionKey != positionKey) {
            lastPlacedPositionKey = positionKey
            placePanelAtStoredPosition()
        }

        if !isExternallyDriven && !isObservingSpace {
            isObservingSpace = true
            spaceObserver.start(
                onTransition: { [weak self] in self?.repositionForDisplayChange() },
                onScreenChange: { [weak self] in self?.repositionForDisplayChange() }
            )
        }
        if !panel.isVisible {
            _ = IndicatorOverlayWindowSupport.presentFloatingPanel(
                panel,
                level: BottomDictationPillController.panelWindowLevel
            )
            containerView?.refreshTrackingArea()
        } else if !panel.isOnActiveSpace {
            IndicatorOverlayWindowSupport.ensureVisiblePanelOnActiveSpace(
                panel,
                level: BottomDictationPillController.panelWindowLevel,
                observer: spaceObserver,
                recreatePanel: { [weak self] in self?.recreatePanelPreservingContent() },
                retryAction: { [weak self] in self?.repositionForDisplayChange() }
            )
            containerView?.refreshTrackingArea()
        } else {
            spaceObserver.resetRehomeBudget()
        }

        setPointerMonitorsInstalled(true)
        setOutsideClickMonitorInstalled(presentation.hoverModel.isPinned)
        syncIdleDimTimer()
        if !hasEvaluatedFullscreen {
            refreshFullscreenVisibility()
        } else {
            let hidden = lastFullscreenOnTop && !presentation.hasActiveWorkOrOverlay
            let wasHidden = presentation.fullscreenIdleHidden
            if wasHidden != hidden {
                presentation.fullscreenIdleHidden = hidden
            }
            if hidden {
                cancelDragSession()
            } else if wasHidden, isActive, presentation.isPresented {
                _ = IndicatorOverlayWindowSupport.presentFloatingPanel(
                    panel,
                    level: BottomDictationPillController.panelWindowLevel
                )
            }
            syncPanelMouseAcceptance()
        }
        syncCommandReplyPanel()
        let a11yKey = "\(newState)|\(newMeetingState.map { String(describing: $0) } ?? "")|\(presentation.activeModelName)|\(presentation.micName)|\(settings.glassCirclePositionPinned)"
        if lastAccessibilityKey != a11yKey {
            lastAccessibilityKey = a11yKey
            updateAccessibilityMetadata()
        }
        announceStateChangeIfNeeded()
    }

    private func handleMeetingTransition(
        from previous: GlassPillMeetingState?,
        to next: GlassPillMeetingState?,
        now: TimeInterval
    ) {
        switch (previous, next) {
        case (_, .starting):
            if case .starting = previous { return }
            presentation.meetingStartingAt = now
            presentation.meetingIgnitionAt = nil
            presentation.meetingWrapUpAt = nil
            presentation.meetingSavedAt = nil
            presentation.meetingBannerDismissed = false
            presentation.meetingBannerActiveUntil = nil
            presentation.isMeetingMenuPinned = false

        case (.starting, .recording), (nil, .recording), (.error, .recording), (.saved, .recording):
            let elapsed = presentation.meetingStartingAt.map { max(0, now - $0) } ?? 0
            if presentation.meetingStartingAt != nil && elapsed >= GlassCircleSwirlEngine.startingSkipThreshold {
                let orbit = GlassCircleSwirlEngine.startingOrbit(elapsed: elapsed)
                presentation.meetingIgnitedFromStarting = true
                presentation.meetingIgnitedTheta0 = orbit.angle
                presentation.meetingIgnitedOmega0 = orbit.angularVelocity
            } else {
                presentation.meetingIgnitedFromStarting = false
                presentation.meetingIgnitedTheta0 = 0
                presentation.meetingIgnitedOmega0 = 0
            }
            presentation.meetingIgnitionAt = now
            presentation.meetingWrapUpAt = nil
            presentation.meetingSavedAt = nil
            presentation.meetingBannerDismissed = false
            scheduleMeetingBanner()

        case (_, .saving):
            if case .saving = previous { return }
            cancelBannerTasks()
            presentation.meetingWrapUpAt = now
            presentation.meetingIgnitionAt = nil
            presentation.isMeetingMenuPinned = false
            presentation.meetingBannerActiveUntil = nil

        case (_, .saved):
            if case .saved = previous { return }
            cancelBannerTasks()
            presentation.meetingSavedAt = now
            presentation.isMeetingMenuPinned = false

        case (_, nil):
            cancelBannerTasks()
            presentation.meetingStartingAt = nil
            presentation.meetingIgnitionAt = nil
            presentation.meetingWrapUpAt = nil
            presentation.meetingSavedAt = nil
            presentation.meetingBannerActiveUntil = nil
            presentation.meetingBannerDismissed = false
            presentation.isMeetingMenuPinned = false

        default:
            break
        }
    }

    private func scheduleMeetingBanner() {
        cancelBannerTasks()
        bannerOpenTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(560))
            guard let self, !Task.isCancelled else { return }
            let now = self.currentTimeProvider()
            self.presentation.meetingBannerActiveUntil = now + 2.8
            self.presentation.syncHoverLifecycle(
                appState: self.appState,
                reduceMotion: self.cachedReduceMotion
            )
            self.syncPanelMouseAcceptance()

            self.bannerCloseTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(2800))
                guard let self, !Task.isCancelled else { return }
                self.presentation.meetingBannerActiveUntil = nil
                self.presentation.syncHoverLifecycle(
                    appState: self.appState,
                    reduceMotion: self.cachedReduceMotion
                )
                self.syncPanelMouseAcceptance()
            }
        }
    }

    private func cancelBannerTasks() {
        bannerOpenTask?.cancel()
        bannerOpenTask = nil
        bannerCloseTask?.cancel()
        bannerCloseTask = nil
    }

    // MARK: - Panel & Views

    private func makeConfiguredPanel() -> GlassCirclePanel {
        let frame = NSRect(origin: .zero, size: GlassCircleMetrics.panelSize)
        let panel = GlassCirclePanel(
            contentRect: frame,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        IndicatorOverlayWindowSupport.configureFloatingPanel(
            panel,
            level: BottomDictationPillController.panelWindowLevel
        )
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.sharingType = .none
        panel.animationBehavior = .none
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = false
        return panel
    }

    private func recreatePanelPreservingContent() {
        guard let oldPanel = panel, let container = containerView else { return }
        let frame = oldPanel.frame
        let wasMouseIgnored = oldPanel.ignoresMouseEvents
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
            level: BottomDictationPillController.panelWindowLevel,
            forceSpaceReattach: true
        )
        container.refreshTrackingArea()
        syncPanelMouseAcceptance()
    }

    private func ensurePanel() -> GlassCirclePanel {
        if let panel { return panel }
        let panel = makeConfiguredPanel()

        let container = GlassCircleContainerView(frame: NSRect(origin: .zero, size: GlassCircleMetrics.panelSize))
        container.wantsLayer = true
        container.onPointerMoved = { [weak self] timestamp in
            guard let self else { return }
            self.handlePointerMoved(
                atTimestamp: timestamp,
                anyMouseButtonDown: self.pressedMouseButtonsProvider() != 0
            )
        }

        let root = GlassCircleRootView(
            coordinator: coordinator,
            appState: appState,
            presentation: presentation
        )
        let hosting = FirstMouseHostingView(rootView: root)
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)

        // Centered 40 x 40 circular hit target over the circle only; drop menus
        // lie >= 10 pt outside r=20 so they deliver straight to SwiftUI buttons.
        let discFrame = NSRect(
            x: GlassCircleMetrics.circleCenterInPanel.x - GlassCircleMetrics.hitRadius,
            y: GlassCircleMetrics.circleCenterInPanel.y - GlassCircleMetrics.hitRadius,
            width: GlassCircleMetrics.hitRadius * 2,
            height: GlassCircleMetrics.hitRadius * 2
        )
        let discView = GlassCircleDiscEventView(frame: discFrame)
        discView.onLeftDown = { [weak self] event in self?.handleDiscMouseDown(event) }
        discView.onLeftDragged = { [weak self] event in self?.handleDiscMouseDragged(event) }
        discView.onLeftUp = { [weak self] event in self?.handleDiscMouseUp(event) }
        discView.onRightDown = { [weak self] _ in self?.openPinnedFullMenu() }
        discView.onAccessibilityPress = { [weak self] in
            self?.performCircleClick()
            return true
        }
        container.addSubview(discView)

        panel.contentView = container
        self.panel = panel
        self.containerView = container
        self.hostingView = hosting
        self.discEventView = discView
        updateAccessibilityMetadata()
        return panel
    }

    // MARK: - Pointer Tracking & Fly-Through

    private func setPointerMonitorsInstalled(_ installed: Bool) {
        let moveEvents = IndicatorOverlayWindowSupport.pointerMoveAndMouseUpEventMask
        if installed {
            if globalMoveMonitor == nil {
                globalMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: moveEvents) { [weak self] event in
                    let type = event.type
                    let buttonNumber = event.buttonNumber
                    let timestamp = event.timestamp
                    MainActor.assumeIsolated {
                        self?.handlePointerMonitorEvent(
                            type: type,
                            buttonNumber: buttonNumber,
                            timestamp: timestamp,
                            isGlobal: true
                        )
                    }
                }
            }
            if localMoveMonitor == nil {
                localMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: moveEvents) { [weak self] event in
                    let type = event.type
                    let buttonNumber = event.buttonNumber
                    let timestamp = event.timestamp
                    MainActor.assumeIsolated {
                        self?.handlePointerMonitorEvent(
                            type: type,
                            buttonNumber: buttonNumber,
                            timestamp: timestamp,
                            isGlobal: false
                        )
                    }
                    return event
                }
            }
        } else {
            deferredMouseUpRecheckTask?.cancel()
            deferredMouseUpRecheckTask = nil
            if let m = globalMoveMonitor {
                NSEvent.removeMonitor(m)
                globalMoveMonitor = nil
            }
            if let m = localMoveMonitor {
                NSEvent.removeMonitor(m)
                localMoveMonitor = nil
            }
            flyThroughTask?.cancel()
            flyThroughTask = nil
            flyThroughGuard.reset()
        }
    }

    private func handlePointerMonitorEvent(
        type: NSEvent.EventType,
        buttonNumber: Int,
        timestamp: TimeInterval,
        isGlobal: Bool
    ) {
        let pressed = pressedMouseButtonsProvider()
        if dragSession != nil {
            if type == .leftMouseUp {
                // Never synchronously clear an active dragSession on a mouse-up monitor event:
                // local monitors run before GlassCircleDiscEventView.mouseUp(with:), and an
                // older global mouse-up can arrive after a new local press has started.
                // Only start the grace timer once button 0 is actually released.
                if (pressed & 1) == 0 {
                    scheduleStaleDragRecoveryIfNeeded()
                }
                return
            }
            handlePointerMoved(atTimestamp: timestamp, anyMouseButtonDown: pressed != 0)
            return
        }
        if pressed == 0 {
            deferredMouseUpRecheckTask?.cancel()
            deferredMouseUpRecheckTask = nil
        }
        handlePointerMoved(atTimestamp: timestamp, anyMouseButtonDown: pressed != 0)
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
                        && !self.isHiddenInFullscreen
                        && self.dragSession == nil
                        && panel.ignoresMouseEvents
                },
                pressedButtons: { [weak self] in
                    self?.pressedMouseButtonsProvider() ?? 0
                },
                onReleased: { [weak self] in
                    guard let self else { return }
                    self.handlePointerMoved(
                        atTimestamp: self.eventUptimeProvider(),
                        anyMouseButtonDown: false
                    )
                }
            )
            guard let self, !Task.isCancelled else { return }
            self.deferredMouseUpRecheckTask = nil
        }
    }

    private func setOutsideClickMonitorInstalled(_ installed: Bool) {
        if installed {
            if globalOutsideClickMonitor == nil {
                globalOutsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleAnyMouseDownForUnpin() }
                }
            }
            if localOutsideClickMonitor == nil {
                localOutsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                    MainActor.assumeIsolated { self?.handleAnyMouseDownForUnpin() }
                    return event
                }
            }
        } else {
            if let m = globalOutsideClickMonitor {
                NSEvent.removeMonitor(m)
                globalOutsideClickMonitor = nil
            }
            if let m = localOutsideClickMonitor {
                NSEvent.removeMonitor(m)
                localOutsideClickMonitor = nil
            }
        }
    }

    private func handleAnyMouseDownForUnpin() {
        guard presentation.hoverModel.isPinned, let panel else { return }
        let mouseScreen = pointerLocationProvider()
        let topLeft = topLeftPointInPanel(fromScreen: mouseScreen, panelFrame: panel.frame)
        let dropSnapshot = activeDropSnapshot()
        if !GlassCirclePointerRegions.interactiveContains(
            pointInPanelTopLeft: topLeft,
            dropRectInPanelTopLeft: dropSnapshot.targetRectInPanelTopLeft,
            edge: dropSnapshot.edge
        ) {
            unpinMenu()
        }
    }

    private func unpinMenu() {
        presentation.setDropModeIfChanged(.none)
        presentation.setHoverDropRequestedIfChanged(false)
        presentation.isMeetingMenuPinned = false
        presentation.hoverModel.unpinAndClose()
        presentation.syncHoverLifecycle(
            appState: appState,
            reduceMotion: cachedReduceMotion
        )
        setOutsideClickMonitorInstalled(false)
        syncPanelMouseAcceptance()
    }

    private var isHiddenInFullscreen: Bool {
        presentation.fullscreenIdleHidden && !presentation.hasActiveWorkOrOverlay
    }

    func handlePointerMoved(
        atTimestamp timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime,
        anyMouseButtonDown: Bool = false
    ) {
        guard let panel, panel.isVisible, presentation.isPresented else { return }
        if dragSession != nil {
            if (pressedMouseButtonsProvider() & 1) == 0 {
                scheduleStaleDragRecoveryIfNeeded()
            } else {
                staleDragRecoveryTask?.cancel()
                staleDragRecoveryTask = nil
            }
            return
        }
        if isHiddenInFullscreen {
            cancelDragSession()
            setIgnoresMouseEvents(true)
            return
        }
        let mouseScreen = pointerLocationProvider()
        let topLeft = topLeftPointInPanel(fromScreen: mouseScreen, panelFrame: panel.frame)
        let dx = topLeft.x - GlassCircleMetrics.circleCenterInPanel.x
        let dy = topLeft.y - GlassCircleMetrics.circleCenterInPanel.y
        let dist = hypot(dx, dy)
        let inDisc = GlassCirclePointerRegions.discContains(topLeft)
        let initialSnapshot = activeDropSnapshot()
        let inKeepOpen = GlassCirclePointerRegions.keepOpenContains(
            pointInPanelTopLeft: topLeft,
            dropRectInPanelTopLeft: initialSnapshot.targetRectInPanelTopLeft,
            edge: initialSnapshot.edge
        )

        // Fast idle bailout: avoid writing @Observable state or hitting AppKit when
        // the pointer is simply moving across unrelated desktop apps while idle.
        if dist > GlassCircleMetrics.pointerProximity,
           !inDisc,
           !inKeepOpen,
           presentation.whisper == nil,
           presentation.pointerOffsetFromCenterInPanel == nil,
           presentation.pointerDistanceFromCenter == .infinity,
           !presentation.isHovered,
           !presentation.isHoverDropRequested,
           presentation.dropMode == .none,
           !presentation.hoverModel.isOpen,
           !presentation.hoverModel.isPinned,
           flyThroughTask == nil,
           !anyMouseButtonDown,
           panel.ignoresMouseEvents {
            _ = flyThroughGuard.evaluate(
                inDisc: false,
                screenPoint: mouseScreen,
                timestamp: timestamp,
                anyMouseButtonDown: false
            )
            return
        }

        // Update sheen & rim angle only within 89 pt proximity
        if dist <= GlassCircleMetrics.pointerProximity {
            presentation.setPointerProximity(offset: CGPoint(x: dx, y: dy), distance: dist)
        } else {
            presentation.setPointerProximity(offset: nil, distance: .infinity)
        }

        // Hover reveal / wake at 0 ms
        presentation.syncHoverMark(to: inDisc)
        if inDisc {
            wakeInkImmediately()
        }

        // Fly-through guard governs whether entering opens the hover drop
        let action = flyThroughGuard.evaluate(
            inDisc: inDisc,
            screenPoint: mouseScreen,
            timestamp: timestamp,
            anyMouseButtonDown: anyMouseButtonDown
        )
        switch action {
        case .none:
            break
        case .openNow:
            flyThroughTask?.cancel()
            flyThroughTask = nil
            openHoverDropIfAllowed()
        case .scheduleOpen(let delay):
            flyThroughTask?.cancel()
            flyThroughTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled else { return }
                self.flyThroughTask = nil
                guard self.pressedMouseButtonsProvider() == 0,
                      self.dragSession == nil,
                      let panel = self.panel else { return }
                let nowScreen = self.pointerLocationProvider()
                let nowTopLeft = self.topLeftPointInPanel(fromScreen: nowScreen, panelFrame: panel.frame)
                if GlassCirclePointerRegions.discContains(nowTopLeft) {
                    self.openHoverDropIfAllowed()
                }
            }
        case .cancelPending:
            flyThroughTask?.cancel()
            flyThroughTask = nil
        }

        let currentSnapshot = activeDropSnapshot()
        let keepOpenNow = GlassCirclePointerRegions.keepOpenContains(
            pointInPanelTopLeft: topLeft,
            dropRectInPanelTopLeft: currentSnapshot.targetRectInPanelTopLeft,
            edge: currentSnapshot.edge
        )

        syncWhisperHover(dropRect: currentSnapshot.targetRectInPanelTopLeft, pointer: topLeft)
        presentation.hoverModel.pointerUpdated(insideKeepOpenRegion: keepOpenNow)
        if !keepOpenNow && !presentation.hoverModel.isPinned {
            let hadHoverDrop = presentation.isHoverDropRequested || presentation.dropMode != .none
            presentation.setHoverDropRequestedIfChanged(false)
            presentation.setDropModeIfChanged(.none)
            if hadHoverDrop {
                presentation.syncHoverLifecycle(
                    appState: appState,
                    reduceMotion: cachedReduceMotion
                )
            }
        }
        syncCircleNoiseInteraction(pointerTopLeft: topLeft)
        syncPanelMouseAcceptance(
            anyMouseButtonDown: anyMouseButtonDown,
            knownMouseScreen: mouseScreen
        )
    }

    private func openHoverDropIfAllowed() {
        guard !presentation.hoverModel.isPinned else { return }
        if case .recording = presentation.meetingState,
           !NotchCoordinator.isDictationFlowState(presentation.renderedState) {
            presentation.meetingBannerDismissed = true
        }
        presentation.setHoverDropRequestedIfChanged(true)
        presentation.syncHoverLifecycle(
            appState: appState,
            reduceMotion: cachedReduceMotion
        )
        syncCircleNoiseInteraction()
        syncPanelMouseAcceptance()
    }

    private func syncCircleNoiseInteraction(pointerTopLeft: CGPoint? = nil) {
        let snapshot = activeDropSnapshot()
        if snapshot.content == .noise, let dropRect = snapshot.targetRectInPanelTopLeft {
            let resolvedPointer: CGPoint?
            if let pointerTopLeft {
                resolvedPointer = pointerTopLeft
            } else if let panel {
                resolvedPointer = topLeftPointInPanel(
                    fromScreen: pointerLocationProvider(),
                    panelFrame: panel.frame
                )
            } else {
                resolvedPointer = nil
            }
            lastNoiseDropHovered = resolvedPointer.map { dropRect.contains($0) } ?? false
        } else {
            lastNoiseDropHovered = false
        }
        if presentation.dropMode == .mics {
            let micShowsNoise: Bool
            if case .mics(let options, let pendingName, let isNoisy, _) = snapshot.content {
                micShowsNoise = GlassPillMenuContent.micsShowsNoiseFooter(
                    options: options,
                    pendingName: pendingName,
                    isNoisy: isNoisy
                )
            } else {
                micShowsNoise = false
            }
            coordinator.noiseWarning.syncGlassInteraction(activeZone: .mic, micMenuShowsNoise: micShowsNoise)
        } else if presentation.dropMode != .none || presentation.isHoverDropRequested {
            coordinator.noiseWarning.syncGlassInteraction(activeZone: .model, micMenuShowsNoise: false)
        } else {
            coordinator.noiseWarning.syncGlassInteraction(
                activeZone: lastNoiseDropHovered ? .waveform : nil,
                micMenuShowsNoise: false
            )
        }
    }

    private func activeDropSnapshot() -> GlassCirclePresentationModel.ResolvedDropGeometry {
        guard presentation.hoverModel.isOpen else {
            return GlassCirclePresentationModel.ResolvedDropGeometry(
                content: nil,
                placement: nil,
                edge: presentation.edge,
                targetRectInPanelTopLeft: nil
            )
        }
        return presentation.resolvedDropGeometry
    }

    private func scheduleStaleDragRecoveryIfNeeded() {
        guard dragSession != nil, staleDragRecoveryTask == nil, (pressedMouseButtonsProvider() & 1) == 0 else { return }
        staleDragRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.staleDragRecoveryGrace)
            guard let self, !Task.isCancelled else { return }
            self.staleDragRecoveryTask = nil
            guard self.dragSession != nil, (self.pressedMouseButtonsProvider() & 1) == 0 else { return }
            self.cancelDragSession()
            self.syncPanelMouseAcceptance()
        }
    }

    private func cancelDragSession() {
        staleDragRecoveryTask?.cancel()
        staleDragRecoveryTask = nil
        guard dragSession != nil || presentation.isPressing || presentation.isDragging else { return }
        dragSession = nil
        presentation.isPressing = false
        presentation.isDragging = false
        presentation.dragVelocity = .zero
    }

    private func syncPanelMouseAcceptance(
        anyMouseButtonDown: Bool? = nil,
        knownMouseScreen: CGPoint? = nil
    ) {
        let anyDown: Bool
        if let anyMouseButtonDown {
            anyDown = anyMouseButtonDown
        } else {
            anyDown = pressedMouseButtonsProvider() != 0
        }
        guard let panel, panel.isVisible, presentation.isPresented, !isHiddenInFullscreen else {
            cancelDragSession()
            setIgnoresMouseEvents(true)
            return
        }
        if dragSession != nil {
            let pressed = pressedMouseButtonsProvider()
            if (pressed & 1) == 0 {
                scheduleStaleDragRecoveryIfNeeded()
            } else {
                staleDragRecoveryTask?.cancel()
                staleDragRecoveryTask = nil
            }
            setIgnoresMouseEvents(false)
            return
        }
        if panel.ignoresMouseEvents && anyDown {
            return
        }
        let mouseScreen = knownMouseScreen ?? pointerLocationProvider()
        let topLeft = topLeftPointInPanel(fromScreen: mouseScreen, panelFrame: panel.frame)
        let dropSnapshot = activeDropSnapshot()
        let inInteractive = GlassCirclePointerRegions.interactiveContains(
            pointInPanelTopLeft: topLeft,
            dropRectInPanelTopLeft: dropSnapshot.interactiveTargetRectInPanelTopLeft,
            edge: dropSnapshot.edge
        )
        setIgnoresMouseEvents(!inInteractive)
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
                guard let panel = self.panel,
                      panel.isVisible,
                      !panel.ignoresMouseEvents else {
                    self.interactiveWatchdogTask = nil
                    break
                }
                self.syncPanelMouseAcceptance()
            }
        }
    }

    // MARK: - Click, Right-Click & Drag Handling

    private func handleDiscMouseDown(_ event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            openPinnedFullMenu()
            return
        }
        springTask?.cancel()
        springTask = nil
        flyThroughTask?.cancel()
        flyThroughTask = nil
        deferredMouseUpRecheckTask?.cancel()
        deferredMouseUpRecheckTask = nil
        staleDragRecoveryTask?.cancel()
        staleDragRecoveryTask = nil

        let mouseScreen = IndicatorOverlayWindowSupport.eventScreenLocation(event, in: panel)
        let center = currentCircleScreenRect()
        dragSession = DragSession(
            startMouseScreen: mouseScreen,
            startCircleCenter: CGPoint(x: center.midX, y: center.midY),
            startDisplayID: currentScreenDisplayID ?? activeDragScreen(forScreenPoint: mouseScreen)?.displayID,
            moved: false,
            lastMouseScreen: mouseScreen,
            lastTimestamp: event.timestamp
        )
        presentation.isPressing = true
        wakeInkImmediately()
        startInteractiveWatchdogIfNeeded()
    }

    private func handleDiscMouseDragged(_ event: NSEvent) {
        guard var session = dragSession, let panel else { return }
        if session.moved && (pressedMouseButtonsProvider() & 1) == 0 {
            scheduleStaleDragRecoveryIfNeeded()
            return
        }
        let eventScreen = IndicatorOverlayWindowSupport.eventScreenLocation(event, in: panel)
        let mouseScreen = session.moved ? pointerLocationProvider() : eventScreen
        let totalDx = mouseScreen.x - session.startMouseScreen.x
        let totalDy = mouseScreen.y - session.startMouseScreen.y

        if appState.settingsManager.glassCirclePositionPinned {
            let stillPressed = hypot(totalDx, totalDy) < GlassCircleGeometry.dragSlop
            if presentation.isPressing != stillPressed {
                presentation.isPressing = stillPressed
            }
            return
        }

        if !session.moved {
            guard hypot(totalDx, totalDy) >= GlassCircleGeometry.dragSlop else { return }
            session.moved = true
            presentation.isPressing = false
            presentation.isDragging = true
            presentation.dropMode = .none
            presentation.isHoverDropRequested = false
            presentation.isMeetingMenuPinned = false
            presentation.clearResolvedDrop()
            presentation.hoverModel.unpinAndClose(immediately: true)
            lastNoiseDropHovered = false
            coordinator.noiseWarning.syncGlassInteraction(activeZone: nil, micMenuShowsNoise: false)
            setOutsideClickMonitorInstalled(false)
        }

        let dt = event.timestamp - session.lastTimestamp
        if dt > 0.001 && dt < 0.25 {
            let instVx = (mouseScreen.x - session.lastMouseScreen.x) / CGFloat(dt)
            let instVy = (mouseScreen.y - session.lastMouseScreen.y) / CGFloat(dt)
            // Exponential smoothing so release throw isn't noisy
            session.velocity = CGPoint(
                x: session.velocity.x * 0.45 + instVx * 0.55,
                y: session.velocity.y * 0.45 + instVy * 0.55
            )
        }
        session.lastMouseScreen = mouseScreen
        session.lastTimestamp = event.timestamp
        presentation.dragVelocity = session.velocity

        let rawCenter = CGPoint(
            x: session.startCircleCenter.x + totalDx,
            y: session.startCircleCenter.y + totalDy
        )
        let pointerScreen = activeDragScreen(forScreenPoint: mouseScreen)
        let visible = pointerScreen?.visibleFrame ?? presentation.visibleFrame
        let clampedCenter: CGPoint
        if let pointerScreen {
            let allBounds = NSScreen.screens.map {
                BottomPillGeometry.DragScreenBounds(frame: $0.frame, visibleFrame: $0.visibleFrame)
            }
            let rawOrigin = CGPoint(
                x: rawCenter.x - GlassCircleMetrics.radius,
                y: rawCenter.y - GlassCircleMetrics.radius
            )
            let clampedOrigin = BottomPillGeometry.clampedDragOrigin(
                rawOrigin,
                size: CGSize(width: GlassCircleMetrics.diameter, height: GlassCircleMetrics.diameter),
                edgeInset: GlassCircleMetrics.edgeInset,
                screen: BottomPillGeometry.DragScreenBounds(
                    frame: pointerScreen.frame,
                    visibleFrame: pointerScreen.visibleFrame
                ),
                allScreens: allBounds,
                roundCoordinates: false
            )
            clampedCenter = CGPoint(
                x: clampedOrigin.x + GlassCircleMetrics.radius,
                y: clampedOrigin.y + GlassCircleMetrics.radius
            )
        } else {
            clampedCenter = GlassCircleGeometry.clampedCenter(rawCenter, visibleFrame: visible)
        }

        let rawNorm = GlassCircleGeometry.normalized(center: clampedCenter, visibleFrame: visible)
        let snappedNow = GlassCircleGeometry.snappedNormalized(rawNorm, visibleFrame: visible)
        if snappedNow.target != .free && snappedNow.target != session.lastSnapTarget {
            triggerDetentFeedback()
        }
        session.lastSnapTarget = snappedNow.target
        dragSession = session

        applyCircleCenter(clampedCenter, visibleFrame: visible, panel: panel)
    }

    private func handleDiscMouseUp(_ event: NSEvent) {
        staleDragRecoveryTask?.cancel()
        staleDragRecoveryTask = nil
        presentation.isPressing = false
        guard let session = dragSession else {
            syncPanelMouseAcceptance()
            return
        }
        dragSession = nil

        guard session.moved, let panel else {
            let mouseScreen = IndicatorOverlayWindowSupport.eventScreenLocation(event, in: panel)
            if !appState.settingsManager.glassCirclePositionPinned
                || hypot(mouseScreen.x - session.startMouseScreen.x, mouseScreen.y - session.startMouseScreen.y) < GlassCircleGeometry.dragSlop {
                performCircleClick()
            }
            syncPanelMouseAcceptance()
            return
        }

        let currentRect = GlassCircleGeometry.circleFrameOnScreen(panelOrigin: panel.frame.origin)
        let currentCenter = CGPoint(x: currentRect.midX, y: currentRect.midY)
        let releaseScreen = activeDragScreen(forScreenPoint: currentCenter)
        let visible = releaseScreen?.visibleFrame ?? presentation.visibleFrame
        completeDragRelease(
            finalCenter: currentCenter,
            velocity: session.velocity,
            visibleFrame: visible,
            screen: releaseScreen,
            startDisplayID: session.startDisplayID,
            immediate: false
        )
    }

    private func completeDragRelease(
        finalCenter: CGPoint,
        velocity: CGPoint,
        visibleFrame: CGRect,
        screen: NSScreen?,
        startDisplayID: CGDirectDisplayID? = nil,
        immediate: Bool
    ) {
        let projection = GlassCircleGeometry.projectedReleaseTarget(
            center: finalCenter,
            velocity: velocity,
            visibleFrame: visibleFrame
        )
        let previousDisplayID = appState.settingsManager.glassCircleDisplayID
        let newDisplayID = screen.map { Int($0.displayID) }
        currentScreenDisplayID = screen?.displayID

        appState.settingsManager.glassCirclePosition = projection.normalized
        var crossedDisplay = false
        var repinnedDisplay = false
        if let newDisplayID {
            appState.settingsManager.glassCircleDisplayID = newDisplayID
            crossedDisplay = startDisplayID.map { Int($0) != newDisplayID } ?? false
            let hasConnectedPinnedDisplay = appState.settingsManager.pinnedDisplayId.map { pinnedId in
                NSScreen.screens.contains { Int($0.displayID) == pinnedId }
            } ?? false
            if crossedDisplay,
               hasConnectedPinnedDisplay,
               let pinnedDisplayId = appState.settingsManager.pinnedDisplayId,
               pinnedDisplayId != newDisplayID {
                appState.settingsManager.pinnedDisplayId = newDisplayID
                repinnedDisplay = true
            }
        }
        AnalyticsManager.shared.recordGlassCircleMoved(
            snapTarget: projection.target.rawValue,
            displayChanged: previousDisplayID != nil && previousDisplayID != newDisplayID
        )
        if crossedDisplay, let panel {
            IndicatorOverlayWindowSupport.presentFloatingPanel(
                panel,
                level: BottomDictationPillController.panelWindowLevel
            )
        }
        if repinnedDisplay {
            appState.repositionCompanionSurfacesForDisplayChange()
        }

        presentation.isDragging = false
        presentation.dragVelocity = .zero

        if immediate || cachedReduceMotion {
            if let panel {
                applyCircleCenter(projection.center, visibleFrame: visibleFrame, panel: panel)
            }
            if projection.target != .free {
                triggerDetentFeedback()
            }
            presentation.syncHoverLifecycle(appState: appState, reduceMotion: cachedReduceMotion)
            syncIdleDimTimer()
            syncPanelMouseAcceptance()
            return
        }

        animateSpring(
            from: finalCenter,
            initialVelocity: velocity,
            to: projection.center,
            visibleFrame: visibleFrame,
            tuning: GlassPillSpring.Tuning(response: 0.36, damping: 0.80),
            midWayRiseScale: nil
        ) { [weak self] in
            guard let self else { return }
            if projection.target != .free {
                self.triggerDetentFeedback()
            }
            self.presentation.syncHoverLifecycle(
                appState: self.appState,
                reduceMotion: self.cachedReduceMotion
            )
            self.syncIdleDimTimer()
            self.syncPanelMouseAcceptance()
        }
    }

    private func triggerDetentFeedback() {
        hapticPerformer()
        presentation.isRimDetentLit = true
        detentTask?.cancel()
        detentTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled else { return }
            self.presentation.isRimDetentLit = false
            self.detentTask = nil
        }
    }

    private func performCircleClick() {
        wakeInkImmediately()
        // If Full Menu was pinned, clicking outside or clicking closes? Keep click intuitive:
        if presentation.hoverModel.isPinned && presentation.dropMode != .none {
            unpinMenu()
            return
        }

        let state = presentation.renderedState
        if case .error = state {
            presentation.isFixDropSuppressed.toggle()
            presentation.syncHoverLifecycle(appState: appState, reduceMotion: cachedReduceMotion)
            return
        }

        if !NotchCoordinator.isDictationFlowState(state) {
            if presentation.activeModelStatus != nil {
                presentation.isFixDropSuppressed.toggle()
                presentation.syncHoverLifecycle(appState: appState, reduceMotion: cachedReduceMotion)
                return
            }
            if presentation.meetingPhase == .detecting {
                appState.acceptDetectedMeetingFromIndicator()
                return
            }
            if let meetingState = presentation.meetingState {
                switch meetingState {
                case .error:
                    presentation.isFixDropSuppressed.toggle()
                    presentation.syncHoverLifecycle(appState: appState, reduceMotion: cachedReduceMotion)
                    return
                case .recording(_, _, let warning, _) where warning != nil:
                    presentation.isFixDropSuppressed.toggle()
                    presentation.syncHoverLifecycle(appState: appState, reduceMotion: cachedReduceMotion)
                    return
                case .recording:
                    presentation.isMeetingMenuPinned.toggle()
                    presentation.setDropModeIfChanged(presentation.isMeetingMenuPinned ? .meetingMenu : .none)
                    presentation.setHoverDropRequestedIfChanged(presentation.isMeetingMenuPinned)
                    presentation.syncHoverLifecycle(appState: appState, reduceMotion: cachedReduceMotion)
                    setOutsideClickMonitorInstalled(presentation.isMeetingMenuPinned)
                    syncPanelMouseAcceptance()
                    return
                case .saving, .saved:
                    appState.openActiveMeetingInMainWindow()
                    return
                case .starting:
                    return
                }
            }
        }

        // Dictation states
        switch state {
        case .idle, .done, .notice, .hotMic, .error:
            AnalyticsManager.shared.recordGlassCircleClickDictate(action: "start")
            Task { @MainActor [weak self] in
                await self?.appState.startHandsFreeDictationFromIndicator()
            }
        case .recording, .command(.listening):
            if presentation.isLocked {
                AnalyticsManager.shared.recordGlassCircleClickDictate(action: "stop")
                Task { @MainActor [weak self] in
                    await self?.stopActiveDictationOrCommand()
                }
            } else {
                AnalyticsManager.shared.recordGlassCircleClickDictate(action: "lock")
                Task { @MainActor [weak self] in
                    await self?.appState.lockCurrentRecording()
                }
            }
        case .processing, .command(.thinking), .command(.result):
            break
        }
    }

    private func stopActiveDictationOrCommand() async {
        switch coordinator.state {
        case .command:
            await appState.endCommandMode()
        case .recording(let mode, _, _) where mode == .memo:
            await appState.endMemo()
        default:
            await appState.endDictation()
        }
    }

    private func openPinnedFullMenu() {
        guard isActive else { return }
        wakeInkImmediately()
        presentation.dropMode = .fullMenu
        presentation.isHoverDropRequested = true
        presentation.isMeetingMenuPinned = false
        presentation.syncHoverLifecycle(
            appState: appState,
            reduceMotion: cachedReduceMotion
        )
        setOutsideClickMonitorInstalled(true)
        syncPanelMouseAcceptance()
    }

    // MARK: - Reset & Position Placement

    private func handleResetNotification(source: String) {
        let wasVisible = panel?.isVisible == true && presentation.isPresented
        let startRect = currentCircleScreenRect()
        let startCenter = CGPoint(x: startRect.midX, y: startRect.midY)
        let startDisplayID = currentScreenDisplayID

        appState.settingsManager.resetGlassCirclePosition(postNotification: false)
        unpinMenu()

        guard isActive else { return }
        let targetScreen = resolvedTargetScreen()
        let visible = targetScreen?.visibleFrame ?? presentation.visibleFrame
        let targetDisplayID = targetScreen?.displayID
        currentScreenDisplayID = targetDisplayID
        let homeCenter = GlassCircleGeometry.center(
            normalized: GlassCircleGeometry.defaultNormalizedPosition,
            visibleFrame: visible
        )

        guard wasVisible, let panel else {
            placePanelAtStoredPosition()
            return
        }

        let reduceMotion = cachedReduceMotion
        let sameDisplay = (startDisplayID == nil || targetDisplayID == nil || startDisplayID == targetDisplayID)
        springTask?.cancel()
        springTask = nil

        if reduceMotion {
            springTask = Task { @MainActor [weak self] in
                guard let self else { return }
                withAnimation(.linear(duration: 0.11)) {
                    self.presentation.resetOpacityOverride = 0
                }
                try? await Task.sleep(for: .milliseconds(110))
                guard !Task.isCancelled else { return }
                self.applyCircleCenter(homeCenter, visibleFrame: visible, panel: panel)
                withAnimation(.linear(duration: 0.11)) {
                    self.presentation.resetOpacityOverride = 1
                }
                try? await Task.sleep(for: .milliseconds(110))
                guard !Task.isCancelled else { return }
                self.presentation.resetOpacityOverride = nil
                self.springTask = nil
            }
            return
        }

        if sameDisplay {
            animateSpring(
                from: startCenter,
                initialVelocity: .zero,
                to: homeCenter,
                visibleFrame: visible,
                tuning: GlassPillSpring.Tuning(response: 0.50, damping: 0.86),
                midWayRiseScale: 1.04
            ) { [weak self] in
                self?.presentation.resetScaleOverride = nil
            }
        } else {
            springTask = Task { @MainActor [weak self] in
                guard let self else { return }
                withAnimation(.easeOut(duration: 0.12)) {
                    self.presentation.resetOpacityOverride = 0
                }
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                self.presentation.resetScaleOverride = 0.84
                self.applyCircleCenter(homeCenter, visibleFrame: visible, panel: panel)
                withAnimation(.spring(response: 0.22, dampingFraction: 0.72)) {
                    self.presentation.resetOpacityOverride = 1
                    self.presentation.resetScaleOverride = 1.0
                }
                try? await Task.sleep(for: .milliseconds(240))
                guard !Task.isCancelled else { return }
                self.presentation.resetOpacityOverride = nil
                self.presentation.resetScaleOverride = nil
                self.springTask = nil
            }
        }
    }

    private func animateSpring(
        from start: CGPoint,
        initialVelocity: CGPoint,
        to target: CGPoint,
        visibleFrame: CGRect,
        tuning: GlassPillSpring.Tuning,
        midWayRiseScale: CGFloat?,
        onComplete: @escaping @MainActor () -> Void
    ) {
        springTask?.cancel()
        springTask = Task { @MainActor [weak self] in
            guard let self, let panel = self.panel else { return }
            var sx = GlassPillSpring(value: Double(start.x), velocity: Double(initialVelocity.x))
            var sy = GlassPillSpring(value: Double(start.y), velocity: Double(initialVelocity.y))
            let totalDist = max(1, hypot(target.x - start.x, target.y - start.y))
            let stepDt = 1.0 / 60.0
            let maxFrames = 180

            for _ in 0..<maxFrames {
                guard !Task.isCancelled else { return }
                sx.step(toward: Double(target.x), tuning, dt: stepDt)
                sy.step(toward: Double(target.y), tuning, dt: stepDt)
                let nowPoint = CGPoint(x: sx.value, y: sy.value)
                self.applyCircleCenter(nowPoint, visibleFrame: visibleFrame, panel: panel)
                if let peak = midWayRiseScale {
                    let covered = hypot(nowPoint.x - start.x, nowPoint.y - start.y) / totalDist
                    let t = min(max(covered, 0), 1)
                    self.presentation.resetScaleOverride = 1 + (peak - 1) * CGFloat(sin(t * .pi))
                }
                let settledX = abs(Double(target.x) - sx.value) < 0.25 && abs(sx.velocity) < 2.0
                let settledY = abs(Double(target.y) - sy.value) < 0.25 && abs(sy.velocity) < 2.0
                if settledX && settledY { break }
                try? await Task.sleep(for: .milliseconds(16))
            }
            guard !Task.isCancelled else { return }
            self.applyCircleCenter(target, visibleFrame: visibleFrame, panel: panel)
            self.presentation.resetScaleOverride = nil
            self.springTask = nil
            onComplete()
        }
    }

    private func resolvedTargetScreen() -> NSScreen? {
        let screens = NSScreen.screens
        let pinnedID = appState.settingsManager.pinnedDisplayId
        if let pinnedID, let matched = screens.first(where: { Int($0.displayID) == pinnedID }) {
            return matched
        }
        if let storedID = appState.settingsManager.glassCircleDisplayID,
           let matched = screens.first(where: { Int($0.displayID) == storedID }) {
            return matched
        }
        return IndicatorOverlayWindowSupport.resolveTargetScreen(pinnedDisplayId: pinnedID)
    }

    private func screenContaining(point: CGPoint) -> NSScreen? {
        NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) })
    }

    private func activeDragScreen(forScreenPoint point: CGPoint) -> NSScreen? {
        if let hit = screenContaining(point: point) {
            return hit
        }
        return NSScreen.screens.min(by: {
            BottomDictationPillController.squaredDistance(from: point, to: $0.frame)
                < BottomDictationPillController.squaredDistance(from: point, to: $1.frame)
        }) ?? resolvedTargetScreen()
    }

    private func placePanelAtStoredPosition() {
        guard let screen = resolvedTargetScreen() else { return }
        currentScreenDisplayID = screen.displayID
        let visible = screen.visibleFrame
        let norm = appState.settingsManager.glassCirclePosition
        let center = GlassCircleGeometry.center(normalized: norm, visibleFrame: visible)
        if let panel {
            applyCircleCenter(center, visibleFrame: visible, panel: panel)
        } else {
            let origin = GlassCircleGeometry.panelOrigin(forCircleCenter: center)
            let circleRect = GlassCircleGeometry.circleFrameOnScreen(panelOrigin: origin)
            updateDropPlacement(circleCenter: CGPoint(x: circleRect.midX, y: circleRect.midY), visibleFrame: visible, origin: origin, circleRect: circleRect)
        }
    }

    private func applyCircleCenter(_ center: CGPoint, visibleFrame: CGRect, panel: GlassCirclePanel) {
        let origin = GlassCircleGeometry.panelOrigin(forCircleCenter: center)
        if abs(panel.frame.origin.x - origin.x) > 0.25 || abs(panel.frame.origin.y - origin.y) > 0.25 {
            panel.setFrameOrigin(origin)
        }
        let actualOrigin = panel.frame.origin
        let circleRect = GlassCircleGeometry.circleFrameOnScreen(panelOrigin: actualOrigin)
        updateDropPlacement(circleCenter: CGPoint(x: circleRect.midX, y: circleRect.midY), visibleFrame: visibleFrame, origin: actualOrigin, circleRect: circleRect)
        syncCommandReplyPanel()
        if dragSession == nil {
            syncPanelMouseAcceptance()
        }
    }

    private func updateDropPlacement(
        circleCenter: CGPoint,
        visibleFrame: CGRect,
        origin: CGPoint,
        circleRect: CGRect
    ) {
        presentation.visibleFrame = visibleFrame
        presentation.panelOrigin = origin
        presentation.circleFrameOnScreen = circleRect
        presentation.edge = GlassCircleDropLayout.edge(circleCenter: circleCenter, visibleFrame: visibleFrame)
        presentation.lean = GlassCircleDropLayout.lean(circleCenter: circleCenter, visibleFrame: visibleFrame)
        presentation.refreshResolvedDropGeometry()
    }

    private func currentCircleScreenRect() -> CGRect {
        if let panel, panel.isVisible {
            return GlassCircleGeometry.circleFrameOnScreen(panelOrigin: panel.frame.origin)
        }
        let visible = resolvedTargetScreen()?.visibleFrame ?? presentation.visibleFrame
        let center = GlassCircleGeometry.center(normalized: appState.settingsManager.glassCirclePosition, visibleFrame: visible)
        let origin = GlassCircleGeometry.panelOrigin(forCircleCenter: center)
        return GlassCircleGeometry.circleFrameOnScreen(panelOrigin: origin)
    }

    private func topLeftPointInPanel(fromScreen screenPoint: CGPoint, panelFrame: CGRect) -> CGPoint {
        CGPoint(
            x: screenPoint.x - panelFrame.minX,
            y: GlassCircleMetrics.panelSize.height - (screenPoint.y - panelFrame.minY)
        )
    }

    // MARK: - Idle Dim, Fullscreen & Command Reply Popover

    private func wakeInkImmediately() {
        idleDimTask?.cancel()
        idleDimTask = nil
        if presentation.isInkDimmed {
            presentation.isInkDimmed = false
        }
        syncIdleDimTimer()
    }

    private func syncIdleDimTimer() {
        if presentation.hasActiveWorkOrOverlay {
            idleDimTask?.cancel()
            idleDimTask = nil
            if presentation.isInkDimmed {
                presentation.isInkDimmed = false
            }
            return
        }
        guard !presentation.isInkDimmed, idleDimTask == nil else { return }
        idleDimTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled else { return }
            self.idleDimTask = nil
            if !self.presentation.hasActiveWorkOrOverlay {
                self.presentation.isInkDimmed = true
            }
        }
    }

    private func refreshFullscreenVisibility() {
        let onTop = fullScreenAppOnTopProvider()
        lastFullscreenOnTop = onTop
        hasEvaluatedFullscreen = true
        let hidden = onTop && !presentation.hasActiveWorkOrOverlay
        let wasHidden = presentation.fullscreenIdleHidden
        if wasHidden != hidden {
            withAnimation(.easeOut(duration: 0.20)) {
                presentation.fullscreenIdleHidden = hidden
            }
        }
        if hidden {
            cancelDragSession()
        } else if wasHidden, isActive, presentation.isPresented, let panel {
            _ = IndicatorOverlayWindowSupport.presentFloatingPanel(
                panel,
                level: BottomDictationPillController.panelWindowLevel
            )
        }
        syncPanelMouseAcceptance()
    }

    private func syncCommandReplyPanel() {
        guard isActive,
              presentation.isPresented,
              case .command(.result) = presentation.renderedState,
              case .reply(let agentName, _, let replyText, let itemId, let success, let isLong) = coordinator.commandAgentActivity,
              let anchor = indicatorAnchor() else {
            hideCommandReplyPanel()
            return
        }

        let card = GlassCircleCommandReplyContainerView(
            agentName: agentName,
            replyText: replyText,
            success: success,
            isLong: isLong,
            onCopy: { [coordinator] in coordinator.onCopyCommandReply?() },
            onPaste: { [coordinator] in coordinator.onPasteCommandReply?() },
            onOpen: { [coordinator] in coordinator.onOpenCommandReply?(itemId) },
            onDismiss: { [coordinator] in coordinator.onDismissCommandReply?() },
            onHoverChange: { [coordinator] hovered in coordinator.setCommandReplyHovered(hovered) }
        )
        let panel: NonActivatingPillPanel
        if let existing = replyPanel {
            panel = existing
            replyHostingView?.rootView = card
        } else {
            let p = NonActivatingPillPanel(
                contentRect: .zero,
                styleMask: [.nonactivatingPanel, .borderless],
                backing: .buffered,
                defer: false
            )
            IndicatorOverlayWindowSupport.configureFloatingPanel(
                p,
                level: IndicatorOverlayWindowSupport.calloutWindowLevel
            )
            p.isReleasedWhenClosed = false
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = false
            p.sharingType = .none
            let h = FirstMouseHostingView(rootView: card)
            p.contentView = h
            replyPanel = p
            replyHostingView = h
            panel = p
        }

        let fitted = replyHostingView?.fittingSize ?? CGSize(width: 340, height: 140)
        let bleed: CGFloat = 10
        let cardSize = CGSize(width: max(180, ceil(fitted.width) - bleed * 2), height: max(60, ceil(fitted.height) - bleed * 2))
        let screen = screenContaining(point: CGPoint(x: anchor.rect.midX, y: anchor.rect.midY)) ?? resolvedTargetScreen()
        let clampRect = (screen?.visibleFrame ?? presentation.visibleFrame).insetBy(dx: 8, dy: 8)
        let origin = FloatingTooltipPlacement.cardOrigin(
            cardSize: cardSize,
            anchor: anchor.rect,
            edge: anchor.edge,
            clampRect: clampRect,
            gap: 8
        )
        let frame = CGRect(
            x: origin.x - bleed,
            y: origin.y - bleed,
            width: ceil(fitted.width),
            height: ceil(fitted.height)
        )
        panel.setFrame(frame, display: true)
        if !panel.isVisible || !panel.isOnActiveSpace {
            IndicatorOverlayWindowSupport.presentFloatingPanel(
                panel,
                level: IndicatorOverlayWindowSupport.calloutWindowLevel
            )
        }
    }

    private func hideCommandReplyPanel() {
        replyPanel?.orderOut(nil)
        replyPanel?.close()
        replyPanel = nil
        replyHostingView = nil
    }

    // MARK: - Accessibility

    private func updateAccessibilityMetadata() {
        guard let discEventView else { return }
        let stateDescription: String = {
            if let meeting = presentation.meetingState, !NotchCoordinator.isDictationFlowState(presentation.renderedState) {
                switch meeting {
                case .starting: return "Starting meeting"
                case .recording(_, let isPaused, _, _): return isPaused ? "Meeting paused" : "Recording meeting"
                case .saving: return "Saving meeting"
                case .saved: return "Meeting saved"
                case .error(let msg, _, _): return "Meeting problem: \(msg)"
                }
            }
            switch presentation.renderedState {
            case .idle: return "Ready"
            case .recording(let m, _, _):
                return m == .memo ? "Listening for memo" : "Listening for dictation"
            case .processing: return "Transcribing"
            case .done: return "Done"
            case .error(let msg, _): return "Problem: \(msg)"
            case .command(.listening): return "Listening for command"
            case .command(.thinking): return "Thinking"
            case .command(.result): return "Command ready"
            case .notice(let n): return n.title
            case .hotMic: return "Hot mic active"
            }
        }()
        let modelClause = presentation.vendor.displayName.map { "\(presentation.activeModelName) by \($0)" } ?? presentation.activeModelName
        let pinClause = appState.settingsManager.glassCirclePositionPinned ? " Position pinned." : ""
        discEventView.setAccessibilityLabel("Resonant. \(stateDescription). \(modelClause), \(presentation.micName).\(pinClause)")

        var actions: [NSAccessibilityCustomAction] = []
        let isRecordingDictation = NotchCoordinator.isDictationFlowState(presentation.renderedState)
        actions.append(NSAccessibilityCustomAction(name: isRecordingDictation ? "Stop dictation" : "Start dictation") { [weak self] in
            self?.performCircleClick()
            return true
        })
        actions.append(NSAccessibilityCustomAction(name: "Show menu") { [weak self] in
            self?.openPinnedFullMenu()
            return true
        })
        let isCapturingMeeting = presentation.meetingState?.isCapturing == true
        actions.append(NSAccessibilityCustomAction(name: isCapturingMeeting ? "Stop meeting" : "Record meeting") { [weak self] in
            guard let self else { return false }
            Task { @MainActor in
                if isCapturingMeeting {
                    await self.appState.stopMeetingRecording()
                } else {
                    await self.appState.startMeetingRecording(startOrigin: .quickStart)
                }
            }
            return true
        })

        if !appState.settingsManager.glassCirclePositionPinned {
            let placements: [(String, GlassCircleGeometry.SnapTarget)] = [
                ("Move to Top Left", .topLeft),
                ("Move to Top Right", .topRight),
                ("Move to Bottom Left", .bottomLeft),
                ("Move to Bottom Right", .bottomRight),
                ("Move to Bottom Center", .bottomCenter),
            ]
            for (title, snap) in placements {
                actions.append(NSAccessibilityCustomAction(name: title) { [weak self] in
                    guard let self,
                          let panel = self.panel,
                          !self.appState.settingsManager.glassCirclePositionPinned else {
                        return false
                    }
                    let screen = self.resolvedTargetScreen()
                    let visible = screen?.visibleFrame ?? self.presentation.visibleFrame
                    let norm = GlassCircleGeometry.normalized(for: snap)
                    let center = GlassCircleGeometry.center(normalized: norm, visibleFrame: visible)
                    self.appState.settingsManager.glassCirclePosition = norm
                    let pinnedConnected = self.appState.settingsManager.pinnedDisplayId.map { id in
                        NSScreen.screens.contains { Int($0.displayID) == id }
                    } ?? false
                    if let screen, !pinnedConnected {
                        self.appState.settingsManager.glassCircleDisplayID = Int(screen.displayID)
                    }
                    self.applyCircleCenter(center, visibleFrame: visible, panel: panel)
                    return true
                })
            }
        }
        discEventView.setAccessibilityCustomActions(actions)
    }

    private func announceStateChangeIfNeeded() {
        let message: String? = {
            if let meeting = presentation.meetingState, !NotchCoordinator.isDictationFlowState(presentation.renderedState) {
                switch meeting {
                case .starting: return "Starting meeting recording"
                case .recording(_, let isPaused, _, _): return isPaused ? "Meeting paused" : "Recording meeting"
                case .saving: return "Saving meeting"
                case .saved(_, let words, _): return words > 0 ? "Meeting saved" : "Meeting ended, no speech captured"
                case .error(let msg, _, _): return "Meeting problem: \(msg)"
                }
            }
            switch presentation.renderedState {
            case .recording(let mode, _, _):
                return mode == .memo ? "Recording memo" : "Dictation started"
            case .processing:
                return "Transcribing"
            case .done(let text):
                return !text.isEmpty ? "Dictation inserted" : "Done"
            case .error(let msg, _):
                return "Dictation error: \(msg)"
            case .command(.listening):
                return "Listening for command"
            case .command(.thinking):
                return "Running command"
            default:
                return nil
            }
        }()
        let key = message ?? ""
        guard key != lastAnnouncedVoiceOverKey else { return }
        lastAnnouncedVoiceOverKey = key
        if let message {
            VoiceOverAnnouncer.shared.announce(message)
        }
    }

    // MARK: - Observers & Cleanup

    private func installNotificationObservers() {
        let resetObs = NotificationCenter.default.addObserver(
            forName: .glassCirclePositionResetRequested,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let source = (notification.object as? String) ?? "notification"
            Task { @MainActor [weak self] in
                if source != "menu_bar" && source != "settings" {
                    AnalyticsManager.shared.recordGlassCircleReset(source: source)
                }
                self?.handleResetNotification(source: source)
            }
        }
        appObserverTokens.append(resetObs)

        let activeAppObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshFullscreenVisibility() }
        }
        let activeSpaceObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshFullscreenVisibility() }
        }
        let reduceMotionObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cachedReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                self.presentation.hoverModel.reduceMotion = self.cachedReduceMotion
            }
        }
        fullscreenObserverTokens = [activeAppObs, activeSpaceObs, reduceMotionObs]
    }

    private func removeNotificationObservers() {
        for token in appObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        appObserverTokens.removeAll()
        for token in fullscreenObserverTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        fullscreenObserverTokens.removeAll()
    }

    private func cancelAllTasks() {
        flyThroughTask?.cancel()
        flyThroughTask = nil
        detentTask?.cancel()
        detentTask = nil
        idleDimTask?.cancel()
        idleDimTask = nil
        springTask?.cancel()
        springTask = nil
        cancelBannerTasks()
        modelReadyTask?.cancel()
        modelReadyTask = nil
        cancelWhisperMorph()
        interactiveWatchdogTask?.cancel()
        interactiveWatchdogTask = nil
        deferredMouseUpRecheckTask?.cancel()
        deferredMouseUpRecheckTask = nil
        staleDragRecoveryTask?.cancel()
        staleDragRecoveryTask = nil
    }

    private func isProcessingState(_ state: NotchOverlayState) -> Bool {
        if case .processing = state { return true }
        return false
    }

    private func isDoneState(_ state: NotchOverlayState) -> Bool {
        switch state {
        case .done, .command(.result): return true
        default: return false
        }
    }

    private func isErrorState(_ state: NotchOverlayState) -> Bool {
        if case .error = state { return true }
        return false
    }
}

// MARK: - AppKit Hit-Testing & Event Views

private final class GlassCircleDiscEventView: NSView {
    var onLeftDown: ((NSEvent) -> Void)?
    var onLeftDragged: ((NSEvent) -> Void)?
    var onLeftUp: ((NSEvent) -> Void)?
    var onRightDown: ((NSEvent) -> Void)?
    var onAccessibilityPress: (() -> Bool)?

    private var customAccessibilityActions: [NSAccessibilityCustomAction] = []
    private var accessibilityTitle: String = "Resonant"

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        return hypot(local.x - center.x, local.y - center.y) <= GlassCircleMetrics.hitRadius ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        onLeftDown?(event)
    }

    override func mouseDragged(with event: NSEvent) {
        onLeftDragged?(event)
    }

    override func mouseUp(with event: NSEvent) {
        onLeftUp?(event)
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightDown?(event)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    func setAccessibilityLabel(_ label: String) {
        accessibilityTitle = label
    }

    func setAccessibilityCustomActions(_ actions: [NSAccessibilityCustomAction]) {
        customAccessibilityActions = actions
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { accessibilityTitle }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? { customAccessibilityActions }

    override func accessibilityPerformPress() -> Bool {
        onAccessibilityPress?() ?? false
    }
}

private struct GlassCircleCommandReplyContainerView: View {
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
        CommandReplyPillCard(
            agentName: agentName,
            replyText: replyText,
            success: success,
            isLong: isLong,
            onCopy: onCopy,
            onPaste: onPaste,
            onOpen: onOpen,
            onDismiss: onDismiss,
            onHoverChange: onHoverChange
        )
        .frame(width: 320)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(red: 0.094, green: 0.086, blue: 0.078).opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.28), radius: 8, y: 3)
        .padding(10)
    }
}
