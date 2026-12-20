import AppKit
import Foundation

/// Shared download / loading status payload surfaced by any dictation visualization.
struct IndicatorModelTransferState: Equatable, Sendable {
    let modelName: String
    let statusText: String
    let detailText: String?
    let progress: Double?
    let isLoading: Bool
}

/// Resolves the active local model download or loading state from `AppState`.
@MainActor
enum IndicatorModelTransferResolver {
    static func resolve(appState: AppState) -> IndicatorModelTransferState? {
        resolve(
            onboardingCompleted: appState.settingsManager.onboardingCompleted,
            activeModelDisplayName: appState.modelRegistry.active?.displayName,
            preparationState: appState.modelRegistry.preparationState,
            isDownloading: appState.modelRegistry.isDownloading,
            downloadProgress: appState.modelRegistry.downloadProgress,
            downloadPhase: appState.modelRegistry.downloadPhase,
            activePreparationSource: appState.modelRegistry.activePreparationSource,
            meetingDownloadKind: appState.meetingBackendDownloader.activeKind,
            meetingDownloadProgress: appState.meetingBackendDownloader.progress,
            stagedDownloadModelName: appState.modelRegistry.stagedDownloadModel?.displayName,
            stagedDownloadProgress: appState.modelRegistry.stagedDownloadProgress,
            stagedDownloadPhase: appState.modelRegistry.stagedDownloadPhase,
            stagedDownloadIsLoading: appState.modelRegistry.stagedDownloadIsLoading
        )
    }

    static func resolve(
        onboardingCompleted: Bool,
        activeModelDisplayName: String?,
        preparationState: ModelPreparationState,
        isDownloading: Bool,
        downloadProgress: Double,
        downloadPhase: ModelDownloadProgress.Phase,
        activePreparationSource: ModelPreparationSource?,
        meetingDownloadKind: MeetingBackendKind?,
        meetingDownloadProgress: Double,
        stagedDownloadModelName: String? = nil,
        stagedDownloadProgress: Double = 0,
        stagedDownloadPhase: ModelDownloadProgress.Phase = .preparing,
        stagedDownloadIsLoading: Bool = false
    ) -> IndicatorModelTransferState? {
        if onboardingCompleted {
            let cleanName = DictationModelDownloadGuidance.cleanModelName(activeModelDisplayName) ?? "Speech model"
            switch preparationState {
            case .downloading(let stateProgress):
                let resolvedProgress = min(max(max(stateProgress, downloadProgress), 0), 1)
                let detail: String? = switch downloadPhase {
                case .preparing: "Connecting…"
                case .downloading: nil
                case .finalizing: "Preparing files…"
                }
                return IndicatorModelTransferState(
                    modelName: cleanName,
                    statusText: "Downloading \(cleanName)…",
                    detailText: detail,
                    progress: resolvedProgress,
                    isLoading: false
                )
            case .loading:
                let shouldShowLoading = activePreparationSource != .appLaunch
                    && activePreparationSource != .onboardingPrefetch
                if shouldShowLoading {
                    return IndicatorModelTransferState(
                        modelName: cleanName,
                        statusText: "Loading \(cleanName)…",
                        detailText: nil,
                        progress: nil,
                        isLoading: true
                    )
                }
            case .idle, .ready, .failed:
                if isDownloading {
                    let resolvedProgress = min(max(downloadProgress, 0), 1)
                    return IndicatorModelTransferState(
                        modelName: cleanName,
                        statusText: "Downloading \(cleanName)…",
                        detailText: downloadPhase == .preparing ? "Connecting…" : nil,
                        progress: resolvedProgress,
                        isLoading: false
                    )
                }
            }
            if let stagedDownloadModelName {
                let stagedCleanName = DictationModelDownloadGuidance.cleanModelName(stagedDownloadModelName)
                    ?? stagedDownloadModelName
                if stagedDownloadIsLoading {
                    return IndicatorModelTransferState(
                        modelName: stagedCleanName,
                        statusText: "Loading \(stagedCleanName)…",
                        detailText: nil,
                        progress: nil,
                        isLoading: true
                    )
                }
                let resolvedProgress = min(max(stagedDownloadProgress, 0), 1)
                return IndicatorModelTransferState(
                    modelName: stagedCleanName,
                    statusText: "Downloading \(stagedCleanName)…",
                    detailText: stagedDownloadPhase == .preparing ? "Connecting…" : nil,
                    progress: resolvedProgress,
                    isLoading: false
                )
            }
        }

        if let meetingDownloadKind {
            let cleanName = DictationModelDownloadGuidance.cleanModelName(meetingDownloadKind.displayName)
                ?? meetingDownloadKind.displayName
            let resolvedProgress = min(max(meetingDownloadProgress, 0), 1)
            return IndicatorModelTransferState(
                modelName: cleanName,
                statusText: "Downloading \(cleanName)…",
                detailText: nil,
                progress: resolvedProgress,
                isLoading: false
            )
        }

        return nil
    }
}

/// Declares how a dictation visualization interacts with shared surfaces such as
/// the top notch, model-ready banners, word-learning prompts, and hover mic cards.
struct IndicatorVisualizationCapabilities: Equatable, Sendable {
    let hidesTopNotchDictation: Bool
    let hidesTopNotchIssues: Bool
    let ownsModelReadyBanner: Bool
    let ownsLearningPrompt: Bool
    let supportsHoverMicSwitcher: Bool

    static let topNotchOwner = IndicatorVisualizationCapabilities(
        hidesTopNotchDictation: false,
        hidesTopNotchIssues: false,
        ownsModelReadyBanner: true,
        ownsLearningPrompt: true,
        supportsHoverMicSwitcher: false
    )

    static let richExternalOwner = IndicatorVisualizationCapabilities(
        hidesTopNotchDictation: true,
        hidesTopNotchIssues: true,
        ownsModelReadyBanner: true,
        ownsLearningPrompt: true,
        supportsHoverMicSwitcher: true
    )

    static let floatingMicroOwner = IndicatorVisualizationCapabilities(
        hidesTopNotchDictation: true,
        hidesTopNotchIssues: true,
        ownsModelReadyBanner: false,
        ownsLearningPrompt: false,
        supportsHoverMicSwitcher: true
    )

    static let menuBarOwner = IndicatorVisualizationCapabilities(
        hidesTopNotchDictation: true,
        hidesTopNotchIssues: false,
        ownsModelReadyBanner: false,
        ownsLearningPrompt: false,
        supportsHoverMicSwitcher: false
    )
}

/// Immutable state snapshot pushed by `IndicatorVisualizationRouter` to every
/// registered visualization adapter whenever relevant state or settings change.
struct IndicatorVisualizationSnapshot {
    let activeDictationStyle: DictationIndicatorStyle
    let activeMeetingStyle: MeetingIndicatorStyle
    let overlayState: NotchOverlayState
    let isRecordingLocked: Bool
    let liveText: String?
    let micInfo: RecordingMicrophoneInfo?
    let isAudioInputSilent: Bool
    let isOverlayReadyForPresentation: Bool
    let modelTransfer: IndicatorModelTransferState?
    let learningPromptSurface: LearningPromptSurface?
    let isNotchHiddenSetting: Bool
    let isMeetingRecording: Bool
    let isHotMicActive: Bool

    @MainActor
    var isDictationFlowActive: Bool {
        NotchCoordinator.isDictationFlowState(overlayState)
    }
}

/// Narrow AppKit status-item seam used by `MenuBarGlyphVisualizationAdapter` so
/// status-bar rendering stays decoupled from `AppDelegate` internals.
@MainActor
struct StatusItemGlyphHost {
    let attachGlyph: @MainActor (MenuBarMicroGlyphView, CGSize) -> Void
    let detachGlyph: @MainActor (_ glyph: MenuBarMicroGlyphView, _ restoreIcon: Bool) -> Void
    let anchorRectProvider: @MainActor () -> CGRect?
}

/// Standardized interface implemented by every dictation indicator visualization
/// (Notch, Bottom Pill, Floating Micro variants, and Menu Bar Glyph).
@MainActor
protocol IndicatorVisualizationAdapter: AnyObject {
    var style: DictationIndicatorStyle { get }
    var capabilities: IndicatorVisualizationCapabilities { get }
    var isVisible: Bool { get }

    func setup()
    func teardown()
    func render(snapshot: IndicatorVisualizationSnapshot, isActiveForSelection: Bool)
    func indicatorAnchor() -> (rect: CGRect, edge: FloatingTooltipEdge)?
    func repositionForDisplayChange()
    func handleActivationPolicyChange()
    func presentModelReady(
        title: String,
        detail: String?,
        source: ModelPreparationSource,
        duration: Duration,
        isQuietSettingsCompletion: Bool
    ) -> Bool
}

extension IndicatorVisualizationAdapter {
    func handleActivationPolicyChange() {}

    func presentModelReady(
        title: String,
        detail: String?,
        source: ModelPreparationSource,
        duration: Duration,
        isQuietSettingsCompletion: Bool
    ) -> Bool {
        false
    }
}
