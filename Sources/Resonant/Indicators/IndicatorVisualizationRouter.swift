import AppKit
import Foundation
import Observation

/// Central coordinator that owns one `IndicatorVisualizationAdapter` per
/// `DictationIndicatorStyle`, observes shared state once, and pushes snapshots
/// through the registered adapters instead of routing visualizations through the Notch.
@MainActor
final class IndicatorVisualizationRouter {
    private let appState: AppState
    private let coordinator: NotchCoordinator
    private(set) var adapters: [DictationIndicatorStyle: any IndicatorVisualizationAdapter]

    private var observationGeneration: UInt64 = 0
    private var isStarted = false
    private let spaceObserver = IndicatorSpaceTransitionObserver()
    private var activationPolicyFollowUpTask: Task<Void, Never>?
    private var lastPinnedDisplayId: Int?
    private var hasObservedPinnedDisplayId = false

    init(
        appState: AppState,
        coordinator: NotchCoordinator,
        adapters: [any IndicatorVisualizationAdapter]? = nil
    ) {
        self.appState = appState
        self.coordinator = coordinator
        let resolvedAdapters = adapters ?? Self.makeDefaultAdapters(appState: appState, coordinator: coordinator)
        var map: [DictationIndicatorStyle: any IndicatorVisualizationAdapter] = [:]
        for adapter in resolvedAdapters {
            map[adapter.style] = adapter
        }
        self.adapters = map
    }

    static func makeDefaultAdapters(
        appState: AppState,
        coordinator: NotchCoordinator
    ) -> [any IndicatorVisualizationAdapter] {
        [
            NotchVisualizationAdapter(coordinator: coordinator, appState: appState),
            BottomPillVisualizationAdapter(coordinator: coordinator, appState: appState),
            GlassOrbVisualizationAdapter(coordinator: coordinator, appState: appState),
            CaretDotVisualizationAdapter(coordinator: coordinator, appState: appState),
            BezelSlitVisualizationAdapter(coordinator: coordinator, appState: appState),
            LeftMarginSliverVisualizationAdapter(coordinator: coordinator, appState: appState),
            CornerChamferVisualizationAdapter(coordinator: coordinator, appState: appState),
            WindowCornerPipVisualizationAdapter(coordinator: coordinator, appState: appState),
            MenuBarGlyphVisualizationAdapter(coordinator: coordinator, appState: appState),
        ]
    }

    func adapter(for style: DictationIndicatorStyle) -> (any IndicatorVisualizationAdapter)? {
        adapters[style]
    }

    func register(_ adapter: any IndicatorVisualizationAdapter) {
        if isStarted, let existing = adapters[adapter.style], existing !== adapter {
            existing.teardown()
        }
        adapters[adapter.style] = adapter
        if isStarted {
            adapter.setup()
            syncNow()
        }
    }

    func setup() {
        guard !isStarted else { return }
        isStarted = true

        for style in DictationIndicatorStyle.allCases {
            adapters[style]?.setup()
        }

        spaceObserver.start(
            onTransition: { [weak self] in
                self?.repositionActiveVisualization()
            },
            onScreenChange: { [weak self] in
                self?.repositionActiveVisualization()
            }
        )

        observe()
        syncNow()
    }

    func teardown() {
        guard isStarted else { return }
        isStarted = false
        observationGeneration &+= 1
        lastPinnedDisplayId = nil
        hasObservedPinnedDisplayId = false
        spaceObserver.stop()
        activationPolicyFollowUpTask?.cancel()
        activationPolicyFollowUpTask = nil
        for style in DictationIndicatorStyle.allCases {
            adapters[style]?.teardown()
        }
        MicSwitcherPopoverController.shared.dismissNotice()
    }

    func isStyleVisible(_ style: DictationIndicatorStyle) -> Bool {
        adapters[style]?.isVisible ?? false
    }

    func makeSnapshot() -> IndicatorVisualizationSnapshot {
        let settings = appState.settingsManager
        let activeStyle = settings.dictationIndicatorStyle
        let transfer = IndicatorModelTransferResolver.resolve(appState: appState)
        let learningSurface: LearningPromptSurface? = if coordinator.activeLearningPrompt != nil {
            LearningPromptSurfaceRouter.resolve(
                style: activeStyle,
                notchHidden: settings.notchHidden,
                glassCircleEnabled: settings.glassCircleEnabled && settings.bottomPillLayout == .glass
            )
        } else {
            nil
        }

        return IndicatorVisualizationSnapshot(
            activeDictationStyle: activeStyle,
            activeMeetingStyle: settings.meetingIndicatorStyle,
            overlayState: coordinator.state,
            isRecordingLocked: coordinator.recordingLocked,
            liveText: coordinator.recordingLiveText,
            micInfo: coordinator.recordingMicInfo,
            isAudioInputSilent: coordinator.isAudioInputSilent,
            isOverlayReadyForPresentation: appState.isOverlayReadyForPresentation,
            modelTransfer: transfer,
            learningPromptSurface: learningSurface,
            isNotchHiddenSetting: settings.notchHidden,
            isMeetingRecording: coordinator.isMeetingRecording,
            isHotMicActive: coordinator.isHotMicActive
        )
    }

    func syncNow() {
        let snapshot = makeSnapshot()
        let activeStyle = snapshot.activeDictationStyle
        let activeCapabilities = adapters[activeStyle]?.capabilities ?? .floatingMicroOwner

        coordinator.applyVisualizationCapabilities(
            style: activeStyle,
            capabilities: activeCapabilities,
            modelTransfer: snapshot.isOverlayReadyForPresentation ? snapshot.modelTransfer : nil
        )

        for style in DictationIndicatorStyle.allCases where style != activeStyle {
            adapters[style]?.render(snapshot: snapshot, isActiveForSelection: false)
        }
        adapters[activeStyle]?.render(snapshot: snapshot, isActiveForSelection: true)
        if MicSwitcherPopoverController.shared.hasNoiseNotice {
            appState.syncNoiseNoticeSurface(indicatorAnchor: activeIndicatorAnchor())
        }

        let currentPinned = appState.settingsManager.pinnedDisplayId
        if hasObservedPinnedDisplayId && lastPinnedDisplayId != currentPinned {
            lastPinnedDisplayId = currentPinned
            repositionActiveVisualization()
        } else {
            lastPinnedDisplayId = currentPinned
            hasObservedPinnedDisplayId = true
        }
    }

    func activeIndicatorAnchor() -> (rect: CGRect, edge: FloatingTooltipEdge)? {
        let activeStyle = appState.settingsManager.dictationIndicatorStyle
        if let activeAnchor = adapters[activeStyle]?.indicatorAnchor() {
            return activeAnchor
        }
        if activeStyle != .notch {
            return adapters[.notch]?.indicatorAnchor()
        }
        return nil
    }

    func repositionActiveVisualization() {
        lastPinnedDisplayId = appState.settingsManager.pinnedDisplayId
        hasObservedPinnedDisplayId = true
        let activeStyle = appState.settingsManager.dictationIndicatorStyle
        adapters[activeStyle]?.repositionForDisplayChange()
        repositionCompanionSurfacesForDisplayChange()
    }

    func handleDragRepinnedDisplayChange() {
        lastPinnedDisplayId = appState.settingsManager.pinnedDisplayId
        hasObservedPinnedDisplayId = true
        repositionCompanionSurfacesForDisplayChange()
    }

    func repositionCompanionSurfacesForDisplayChange() {
        if appState.settingsManager.dictationIndicatorStyle != .notch {
            adapters[.notch]?.repositionForDisplayChange()
        }
        appState.meetingScratchpadWindowController.repositionForDisplayChange()
    }

    func handleActivationPolicyChange() {
        let activeStyle = appState.settingsManager.dictationIndicatorStyle
        adapters[activeStyle]?.handleActivationPolicyChange()
        if activeStyle != .notch {
            adapters[.notch]?.handleActivationPolicyChange()
        }
        activationPolicyFollowUpTask?.cancel()
        activationPolicyFollowUpTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.isStarted else { return }
            let styleNow = self.appState.settingsManager.dictationIndicatorStyle
            self.adapters[styleNow]?.handleActivationPolicyChange()
            if styleNow != .notch {
                self.adapters[.notch]?.handleActivationPolicyChange()
            }
        }
    }

    @discardableResult
    func presentModelReady(
        title: String,
        detail: String?,
        source: ModelPreparationSource,
        duration: Duration = .seconds(3.5),
        isQuietSettingsCompletion: Bool = false
    ) -> Bool {
        let activeStyle = appState.settingsManager.dictationIndicatorStyle
        if adapters[activeStyle]?.presentModelReady(
            title: title,
            detail: detail,
            source: source,
            duration: duration,
            isQuietSettingsCompletion: isQuietSettingsCompletion
        ) == true {
            return true
        }
        guard !isQuietSettingsCompletion else {
            return false
        }
        return adapters[.notch]?.presentModelReady(
            title: title,
            detail: detail,
            source: source,
            duration: duration,
            isQuietSettingsCompletion: isQuietSettingsCompletion
        ) ?? false
    }

    private func observe() {
        let generation = observationGeneration
        withObservationTracking {
            let settings = appState.settingsManager
            _ = settings.dictationIndicatorStyle
            _ = settings.meetingIndicatorStyle
            _ = settings.notchHidden
            _ = settings.notchIdleVisible
            _ = settings.overlayMode
            _ = settings.pinnedDisplayId
            _ = settings.bottomPillLayout
            _ = settings.bottomPillPosition
            _ = settings.glassPillClearGlass
            _ = settings.glassCircleEnabled
            _ = settings.glassCirclePosition
            _ = settings.glassCircleDisplayID
            _ = settings.glassCircleHideWhenIdle
            _ = settings.glassCirclePositionPinned
            _ = settings.glassOrbSize
            _ = settings.glassOrbTint
            _ = settings.glassOrbOpacity
            _ = settings.glassOrbPosition
            _ = settings.onboardingCompleted

            _ = appState.isOverlayReadyForPresentation
            _ = appState.modelRegistry.isDownloading
            _ = appState.modelRegistry.downloadProgress
            _ = appState.modelRegistry.downloadPhase
            _ = appState.modelRegistry.preparationState
            _ = appState.modelRegistry.active?.id
            _ = appState.modelRegistry.active?.displayName
            _ = appState.modelRegistry.activePreparationSource
            _ = appState.modelRegistry.stagedDownloadModelID
            _ = appState.modelRegistry.stagedDownloadProgress
            _ = appState.modelRegistry.stagedDownloadPhase
            _ = appState.modelRegistry.stagedDownloadIsLoading
            _ = appState.meetingBackendDownloader.activeKind
            _ = appState.meetingBackendDownloader.progress

            _ = coordinator.state
            _ = coordinator.recordingLocked
            _ = coordinator.observedMicroCalloutTextTuple
            _ = coordinator.recordingMicInfo
            _ = coordinator.isAudioInputSilent
            coordinator.trackLearningWhisperState()
            _ = coordinator.learningPromptCountdown
            _ = coordinator.activePasteRecovery
            _ = coordinator.activeModelStatus
            _ = coordinator.isMeetingRecording
            _ = coordinator.isHotMicActive
            _ = appState.meetingCompanionState.phase
            _ = appState.meetingCompanionState.errorMessage
            _ = appState.meetingCompanionState.audioHealthMessage
            _ = appState.meetingFloatingNotesController.isVisible
            if let meetingRecorder = appState.meetingRecorderManager {
                _ = meetingRecorder.isRecording
                _ = meetingRecorder.isStartingSession
                _ = meetingRecorder.isPaused
            }
            _ = MicSwitcherPopoverController.shared.isPresented
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted, self.observationGeneration == generation else { return }
                self.syncNow()
                self.observe()
            }
        }
    }
}
