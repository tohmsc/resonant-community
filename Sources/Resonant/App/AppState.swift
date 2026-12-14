import AppKit
import ApplicationServices
import AVFoundation
import Defaults
import EventKit
import Foundation
import KeyboardShortcuts
import Observation
import SwiftData
import UserNotifications
import os

let kDefaultMemoDistillPrompt = "Summarize this memo into clear bullets with the key ideas, decisions, and next steps."

@MainActor
@Observable
final class AppState {
    @ObservationIgnored
    private static let log = Logger.resonant("AppState")

    private enum BackgroundCloudWorkDelay {
        // Debounce non-interactive cloud work so it doesn't contend with
        // foreground transforms and dictation cleanup.
        static let journalGeneration: Duration = .seconds(20)
        static let memoEnrichment: Duration = .seconds(10)
    }

    private struct PendingMeetingAutoStop {
        let meeting: MeetingContextDetector.DetectedMeeting?
        let reason: MeetingAutoStopEvaluator.StopReason
        let startedAt: Date
        let graceSeconds: TimeInterval
    }

    private func logEmailSignatureDecision(
        _ decision: EmailSignatureSupport.FooterDecision,
        source: String
    ) {
        let outcome = decision.outcome.rawValue
        let reason = decision.reason.rawValue
        let enabled = decision.enabled.description
        let allowSignature = decision.allowSignature.description
        let emailContext = decision.isEmailContext.description
        let bodyField = decision.isLikelyEmailBodyField.description
        let emptyText = decision.trimmedTextIsEmpty.description
        let textHasFooter = decision.textAlreadyHasFooter.description
        let fieldHasFooter = decision.fieldAlreadyHasFooter.description
        let emailMode = decision.emailMode?.rawValue ?? "nil"
        let fieldRole = decision.fieldRole?.lowercased() ?? "nil"
        let fieldSubrole = decision.fieldSubrole?.lowercased() ?? "nil"
        let footerPasteboard = decision.shouldAppendFooter ? "html_plain_fallback" : "unchanged"

        Self.log.info("email_footer_decision source=\(source, privacy: .public) outcome=\(outcome, privacy: .public) reason=\(reason, privacy: .public) enabled=\(enabled, privacy: .public) allowSignature=\(allowSignature, privacy: .public) mode=\(emailMode, privacy: .public) emailContext=\(emailContext, privacy: .public) bodyField=\(bodyField, privacy: .public) emptyText=\(emptyText, privacy: .public) textHasFooter=\(textHasFooter, privacy: .public) fieldHasFooter=\(fieldHasFooter, privacy: .public) fieldRole=\(fieldRole, privacy: .public) fieldSubrole=\(fieldSubrole, privacy: .public) footerPasteboard=\(footerPasteboard, privacy: .public)")
    }

    // MARK: - No-dependency properties (inline init)

    let modelRegistry: ModelRegistry
    let meetingBackendDownloader = MeetingBackendDownloader()
    let settingsManager      = SettingsManager.shared
    let hotkeyManager        = HotkeyManager()
    let pasteManager: PasteManager
    let dictationMediaController = DictationMediaController()
    let systemOutputAudioController = SystemOutputAudioController()
    let audioRecorder        = AudioRecorder()
    let dictationLivePreview = DictationLivePreviewController()
    let liveFieldStreaming   = LiveFieldStreamingController(overlay: LiveCursorStreamController())
    let audioInputDeviceManager: AudioInputDeviceManager
    let dataStore: DataStore
    let memoManager          = MemoManager()
    let feedManager          = FeedManager()
    let journalManager       = JournalManager()
    let statsTracker         = StatsTracker()
    let streakTracker        = StreakTracker()
    let smartLinkStore       = SmartLinkStore()
    let dictionaryStore      = DictionaryStore()
    let contactNameStore     = ContactNameStore()
    let personalizationMemoryStore = PersonalizationMemoryStore()
    let personalizationOutcomeStore = PersonalizationOutcomeStore()
    let correctionObserver: CorrectionObserver
    let contextExtractor     = ContextExtractor()
    let screenContextBiasSession = ScreenContextBiasSession()
    private var vocabularyBoostEngine: ParakeetVocabularyBoostEngine?
    let vocabularyBoostAttemptRecorder = VocabularyBoostAttemptRecorder(
        onOutcome: { outcome in
            await VocabularyBoostAttemptTelemetry.capture(outcome)
        }
    )
    let vocabularyBoostDownloadController = VocabularyBoostDownloadController(
        isDownloaded: { ParakeetVocabularyBoostEngine.isModelDownloaded },
        download: { try await ParakeetVocabularyBoostEngine.downloadModelIfNeeded() }
    )
    let authManager          = AuthManager()
    let profileAvatarManager = ProfileAvatarManager()
    let personAvatarManager  = PersonAvatarManager()
    let analyticsManager     = AnalyticsManager.shared
    let workspaceSyncEngine: WorkspaceSyncEngine
    let notchCoordinator     = NotchCoordinator()
    @ObservationIgnored var menuBarGlyphHost: StatusItemGlyphHost?
    @ObservationIgnored private var wordLearningPromptPopover: WordLearningPromptPopoverController?
    @ObservationIgnored var statusItemAnchorRectProvider: (@MainActor () -> CGRect?)?
    let cursorPasteHint      = CursorPasteHintController()
    let audioCuePlayer       = AudioCuePlayer()
    let activityStreamWriter: ActivityStreamWriter
    let commandDispatcher    = CommandDispatcher()
    let commandPairingCoordinator = CommandPairingCoordinator()
    @ObservationIgnored private var activeCommandTask: Task<Void, Never>?
    @ObservationIgnored private var activeCommandRunID: String?
    @ObservationIgnored private var activeCommandStepCount: Int = 0
    @ObservationIgnored private var lastCommandReply: (itemId: String, text: String)?
    @ObservationIgnored private var lastCommandTargetApplication: NSRunningApplication?
    let archiveWriter: ArchiveWriter
    let recoveryStore: RecoveryStore
    let meetingPromptNotifier = MeetingPromptNotifier()
    let wordLearnPromptNotifier = WordLearnPromptNotifier()
    let meetingWebhookSender: MeetingWebhookSender
    let calendarHintSource = EventKitMeetingCalendarHintSource()
    let ambientContextCollector: AmbientContextCollector
    let mcpManager: MCPManager
    let remoteMCPManager: RemoteMCPManager
    let localAPIServer: LocalAPIServer
    let memoryStore: MemoryStore
    let memoryReconciler: MemoryReconciler
    let memoryExtractionRouter: MemoryExtractionRouter
    let voiceprintSuggestionService: VoiceprintSuggestionService
    @ObservationIgnored let memoryPendingExtractionQueue = MemoryPendingExtractionQueue()
    let webMainWindowController = WebMainWindowController()
    let onboardingWindowController = OnboardingWindowController()
    let authWindowController = AuthWindowController()
    @ObservationIgnored let billingCheckout = BillingCheckoutModule()
    let microphoneSwitchNotifier = MicrophoneSwitchNotifier()
    let modelDownloadNotifier = ModelDownloadNotifier()
    @ObservationIgnored private var pendingModelReadyNotificationModelID: String?
    @ObservationIgnored private var modelPreparationNotificationGeneration: UInt64 = 0
    @ObservationIgnored private var modelWaitStatusRevealTask: Task<Void, Never>?
    @ObservationIgnored private var modelWaitStatusProgressTask: Task<Void, Never>?
    let meetingCompanionState = MeetingCompanionState()
    let meetingScratchpadWindowController = MeetingScratchpadWindowController()
    let meetingFloatingNotesController = MeetingFloatingNotesWindowController()
    @ObservationIgnored private var meetingSavedDismissTask: Task<Void, Never>?
    @ObservationIgnored private(set) var lastSavedMeetingAutoOpened = false
    /// Every `NotificationCenter` observer registered during launch/setup,
    /// torn down wholesale in `shutdown()` so a re-instantiated AppState (e.g.
    /// in tests) does not accumulate duplicate observers.
    @ObservationIgnored let notificationObservers = NotificationObserverRegistry()

    /// Meeting recorder — only available on macOS 14.2+.
    @ObservationIgnored private(set) var meetingRecorderManager: MeetingRecorderManager?

    // MARK: - Dependency-initialized properties (set in init)

    let postProcessor:    PostProcessor
    let dictationManager: DictationManager
    let convexClient:     ConvexClient
    let hotMicManager:    HotMicManager
    let deliveryPersonalizationRouter: DeliveryPersonalizationRouter
    let personalizationOutcomeSetupCoordinator: PersonalizationOutcomeSetupCoordinator
    let wordLearningPromptCoordinator: WordLearningPromptCoordinator
    @ObservationIgnored let runtimeSupportActions: AppRuntimeSupportActions
    private let premiumFeatureAccessManager: PremiumFeatureAccessManager
    let subscriptionAccess: any SubscriptionAccessing
    @ObservationIgnored let microphoneLidObserver = MicrophoneLidObserver()
    @ObservationIgnored let meetingContextDetector: MeetingContextDetector
    var currentDetectedMeeting: MeetingContextDetector.DetectedMeeting? { meetingContextDetector.currentMeeting }

    // MARK: - Mutable state

    private(set) var indicatorRouter: IndicatorVisualizationRouter?

    var notchWindowManager: NotchWindowManager? {
        (indicatorRouter?.adapter(for: .notch) as? NotchVisualizationAdapter)?.windowManager
    }
    private(set) var hasUserTriggeredOverlay = false
    @ObservationIgnored private var isShowingSpeculativeTriggerOverlay = false
    @ObservationIgnored private var speculativeTriggerOverlayTimeoutTask: Task<Void, Never>?

    /// True once a local speech model has loaded and become ready in this session,
    /// or once the user explicitly invokes capture via the trigger key.
    /// Upon passive launch, the notch and dictation pill stay hidden until ready.
    var isOverlayReadyForPresentation: Bool {
        modelRegistry.hasLoadedLocalModel || modelRegistry.activeIsReady || hasUserTriggeredOverlay
    }
    var isRecording      = false {
        didSet {
            if oldValue && !isRecording && !isMemoryCaptureActive {
                drainPendingMemoryExtractions()
            }
        }
    }
    var lastTranscriptionPreview: String?
    /// Where the most recent dictation landed — lets onboarding celebrate a
    /// real-app delivery ("12 words delivered to Notes") instead of a sandbox.
    var lastDictationTargetAppName: String?
    var lastDictationTargetBundleId: String?
    var currentMode: DictationMode = .dictation
    var recordingStartedAt: Date?
    private var recordingTargetApplication: NSRunningApplication?
    private var recordingSelectionDeliveryTarget: PasteManager.DeliveryTarget?
    private var pendingDeliveryRecoveryGeneration: UInt64 = 0
    var pendingDeliveryRecoveryID: UUID? {
        didSet {
            pendingDeliveryRecoveryGeneration &+= 1
            if oldValue != pendingDeliveryRecoveryID { onDeliveryRecoveryChange?() }
        }
    }
    @ObservationIgnored var onDeliveryRecoveryChange: (() -> Void)?
    private var isPastingRecovery = false
    private struct PendingSelectionTransformUndo {
        let originalText: String
        let deliveredText: String
        let originalRange: SelectionRange?
        let targetApplication: NSRunningApplication?
        let deliveryTarget: PasteManager.DeliveryTarget?
        let windowTitle: String?
        let browserURL: String?
        let expectedSessionID: UUID?
    }

    private struct PendingUnclearSelectionChoice {
        let command: String
        let processedDictation: String
        let selectedText: String
        let rawSelectedText: String
        let selectedRange: SelectionRange?
        let focusedFieldContent: String?
        let targetApplication: NSRunningApplication?
        let deliveryTarget: PasteManager.DeliveryTarget?
        let windowTitle: String?
        let browserURL: String?
        let appName: String?
        let bundleId: String?
        let expectedSessionID: UUID?
        let originatingFinalizationRetirement: CaptureFinalizationRetirement?
    }

    private var recordingPreselectedText: String?
    private var recordingPreselectedRange: SelectionRange?
    private var pendingSelectionTransformUndo: PendingSelectionTransformUndo?
    private var pendingUnclearSelectionChoice: PendingUnclearSelectionChoice?
    private var selectionFollowUpGeneration: UInt64 = 0
    private var selectionFollowUpOwningProcessingGeneration: UInt64?
    @ObservationIgnored private var activeSelectionFollowUpTask: Task<Void, Never>?
    @ObservationIgnored private var notchTargetContextRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var preloadedHotContextTask: Task<ContextExtractor.HotContext, Never>?
    @ObservationIgnored private var preloadedColdContextTask: Task<ContextExtractor.ColdContext, Never>?
    @ObservationIgnored let memoryWhispers = MemoryWhisperWiring()
    @ObservationIgnored let runawayGuard = RunawayGuardWiring()
    @ObservationIgnored var personMergeUndoHistory: [String: PersonMergeUndoSnapshot] = [:]
    @ObservationIgnored var personMergeUndoSequence: UInt64 = 0
    @ObservationIgnored var isPersonIdentityMutationInFlight = false
    @ObservationIgnored var activeSuggestionRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var activeRecipientContextTask: (
        id: UUID,
        task: Task<ActiveRecipientContext?, Never>
    )?
    @ObservationIgnored private var activeLatencyLogger: DictationLatencyLogger?
    @ObservationIgnored private var captureCancellationQuiescenceID: UUID?
    @ObservationIgnored var captureCancellationQuiescenceTask: Task<Void, Never>?
    @ObservationIgnored private var activeCaptureFinalizationRetirement: CaptureFinalizationRetirement?
    @ObservationIgnored private var lowAudioWarningTask: Task<Void, Never>?
    /// When the most recent dictation capture ended *unproductively* (empty /
    /// silent / cancelled). Used to throttle rapid hold-mode re-triggers so a
    /// fumbled Fn+space lock can't oscillate the notch between the no-speech
    /// error and the recording overlay. Cleared once a capture produces text.
    @ObservationIgnored private var lastUnproductiveCaptureEndedAt: Date?
    /// Hotkey-accept → recorder-running for the current dictation, attached to
    /// start and failure analytics so the capture-start deficit stays visible.
    @ObservationIgnored private var lastCaptureStartGapMs: Int?
    @ObservationIgnored var earlyMicrophoneWarmTask: Task<Void, Never>?
    @ObservationIgnored private var captureStartPresentationTask: Task<Void, Never>?
    var dictationSession: DictationSession?
    var activeDictationID: String?
    /// The signed-in session the active dictation was recorded under; its
    /// result is delivered and processed for that account only.
    @ObservationIgnored private var activeDictationAuthSessionID: UUID?
    /// The signed-in session the active memo was recorded under; its cloud
    /// enrichment belongs to that account only.
    @ObservationIgnored private var activeMemoAuthSessionID: UUID?
    /// Tests shorten the memo enrichment delay.
    @ObservationIgnored var memoEnrichmentDelayForTesting: Duration?
    /// Tests read the active memo's owner.
    var activeMemoAuthSessionIDForTesting: UUID? { activeMemoAuthSessionID }
    /// Tests pause a memo start where it pauses the hot mic.
    @ObservationIgnored var pauseHotMicForMemoStartOverrideForTesting: (@MainActor () async -> Void)?
    /// Tests start a memo without opening the microphone.
    @ObservationIgnored var startMemoRecordingOverrideForTesting: (@MainActor (UUID) async throws -> Void)?
    @ObservationIgnored var selectionTransformDirectProviderForTesting: (@MainActor (
        _ command: String,
        _ selectedText: String,
        _ surroundingBefore: String?,
        _ surroundingAfter: String?,
        _ intentMode: SelectionTransformIntentMode,
        _ forceEdit: Bool,
        _ lengthPolicy: CloudProcessingSupport.SelectionTransformLengthPolicy
    ) async -> Result<AIEngineService.SelectionTransformDirectResult, TransformFailure>?)?
    @ObservationIgnored private var activeCaptureResultTask: ActiveCaptureResultTaskHandle?
    @ObservationIgnored private var correctionFlushTask: Task<Void, Never>?
    /// ID of the recovery marker we wrote for the in-flight capture. Used to
    /// scope `clearActiveCapture(id:)` so a delayed cleanup from a previous
    /// session can't wipe a marker written by a newer capture.
    @ObservationIgnored private var activeCaptureRecoveryID: UUID?
    @ObservationIgnored private var activeCaptureShouldPersistAudio: Bool?
    @ObservationIgnored private var hasUnreadableActiveCaptureRecovery = false
    /// Launch recovery owns a leftover marker only until it has run once this
    /// session. After that, a marker it could not clear must never outrank the
    /// user's next recording — the capture gate quarantines it instead.
    @ObservationIgnored private var interruptedCaptureRecoveryDidRun = false
    /// Launch recovery found an owned capture before the Keychain answered
    /// and left it untouched; the capture gate finishes it once the account
    /// is known.
    @ObservationIgnored private var interruptedCaptureRecoveryDeferredForUnknownOwner = false
    /// Launch recovery was stopped (or skipped) because Clear Workspace ran.
    /// If the clear rolls back — or leaves a marker behind — the capture gate
    /// claims the retry instead of treating recovery as still running forever.
    @ObservationIgnored private var interruptedCaptureRecoveryInterruptedByClear = false

    /// The capture marker launch found before any new capture could start.
    /// Launch recovery only ever touches that one: a marker written later
    /// belongs to a live capture (for example a memo started while the model
    /// prepared).
    private enum LaunchInterruptedCaptureTarget: Equatable {
        /// Launch has not looked yet (tests, or before the reservation).
        case unreserved
        /// Nothing was interrupted, or it has been resolved.
        case none
        case marker(UUID)
        case unreadable
    }

    @ObservationIgnored private var launchInterruptedCaptureTarget: LaunchInterruptedCaptureTarget = .unreserved

    func reserveInterruptedCaptureForTesting() async {
        await reserveInterruptedCaptureIfPresent()
    }

    var retryableDictationCaptureForTesting: RetryableDictationCapture? {
        get { retryableDictationCapture }
        set { retryableDictationCapture = newValue }
    }

    var isRetryingDictationForTesting: Bool {
        get { isRetryingDictation }
        set { isRetryingDictation = newValue }
    }

    /// Stands in for the loaded-model check of command mode and its
    /// follow-up window.
    @ObservationIgnored var commandModelReadyOverrideForTesting: Bool?
    private var commandModelIsReady: Bool {
        commandModelReadyOverrideForTesting ?? modelRegistry.activeIsReady
    }

    /// Runs where an aborted start tears down its speculative warm session.
    @ObservationIgnored var onWarmSessionTeardownForTesting: (@MainActor () -> Void)?
    /// Stands in for launch recovery's transcription (no on-device model).
    @ObservationIgnored var transcribeInterruptedCaptureOverrideForTesting: (@MainActor (ActiveCaptureRecovery) async throws -> String)?
    /// Stand in for the hot mic's paused state and its resume.
    @ObservationIgnored var hotMicPausedForTesting: Bool?
    /// Runs as a capture's marker and audio are about to be cleared.
    @ObservationIgnored var beforeClearOwnedActiveCaptureForTesting: (@MainActor () async -> Void)?
    /// Runs as a quarantine is about to judge the marker's owner.
    @ObservationIgnored var beforeQuarantineActiveCaptureDispositionForTesting: (@MainActor () async -> Void)?
    /// Runs before a dictation commit's queued stream write.
    @ObservationIgnored var beforeDictationActivityTaskWriteForTesting: (@MainActor () async -> Void)?
    /// Runs after every attempt to prepare a marker (with its result).
    @ObservationIgnored var afterPrepareActiveCaptureAttemptForTesting: (@MainActor (Bool) async -> Void)?
    @ObservationIgnored var resumeHotMicAfterDictationOverrideForTesting: (@MainActor () async -> Void)?
    /// Runs in `refineMeetingWithLocalAI` after initial entry and immediately before acquiring
    /// `MeetingArtifactCoordinator`'s exclusive lock to snapshot `.original.md`.
    @ObservationIgnored var beforeAcquireMeetingRefinementSnapshotLockForTesting: (@MainActor () async -> Void)?

    /// The capture side of Clear Workspace on its own: marks the clear as
    /// started and joins capture work, without clearing any store (the full
    /// clear also clears app-wide stores tests cannot isolate).
    func beginWorkspaceClearQuiescenceForTesting() async {
        isClearingWorkspace = true
        workspaceClearCount += 1
        await quiesceCaptureForWorkspaceClear()
    }

    func endWorkspaceClearForTesting() {
        isClearingWorkspace = false
    }

    var isClearingWorkspaceForTesting: Bool { isClearingWorkspace }

    /// No new capture can be admitted right after a start check: something
    /// else (a retry, another capture, command mode) took over meanwhile.
    private var canAdmitCaptureAfterPreflight: Bool {
        allowsLocalAudioCapture && !isRecording && !isStartingRecording
            && !isFinishingCapture && !isRetryingDictation && !isInCommandMode
    }

    /// The launch marker `markerID` (or, with nil, the unreadable one) has
    /// been resolved: launch recovery has nothing left to do.
    private func retireLaunchInterruptedCaptureTarget(markerID: UUID?) {
        switch launchInterruptedCaptureTarget {
        case .marker(let id) where id == markerID:
            launchInterruptedCaptureTarget = .none
        case .unreadable where markerID == nil:
            launchInterruptedCaptureTarget = .none
        default:
            break
        }
    }

    /// A capture start waiting on the pending-recovery check (which can
    /// finish a discard on disk). The key may be released, or the start
    /// cancelled, before it returns; the start then never opens the mic.
    struct PendingStartPreflight {
        let id: UUID
        /// Dictation can be promoted to a memo while the check runs.
        var mode: DictationMode
        var releaseRequested = false
        /// Escape (or a cancel) landed during the check. The reservation
        /// stays until the check returns, so no second start (and no second
        /// recovery) begins meanwhile.
        var cancelled = false
        var lockRequested = false
    }

    @ObservationIgnored var activeStartPreflight: PendingStartPreflight?
    /// The hold start the hotkey handed off (it returned before the check).
    @ObservationIgnored private var activeHotkeyStartTask: (id: UUID, task: Task<Void, Never>)?
    /// The one launch-recovery run in flight; concurrent callers join it.
    @ObservationIgnored private var activeInterruptedCaptureRecoveryTask: (id: UUID, task: Task<Bool, Never>)?
    @ObservationIgnored var startDictationRecordingOverrideForTesting: (@MainActor (UUID) async throws -> Void)?
    @ObservationIgnored var pauseHotMicForDictationStartOverrideForTesting: (@MainActor () async -> Void)?
    @ObservationIgnored var startCommandRecordingOverrideForTesting: (@MainActor (UUID) async throws -> Void)?
    /// Stands in for the speculative mic warm on a capture key-down.
    @ObservationIgnored var prepareMicrophoneForCaptureGestureOverrideForTesting: (@MainActor () -> Void)?
    var hasEarlyMicrophoneWarmTaskForTesting: Bool { earlyMicrophoneWarmTask != nil }
    /// Whether the discard queue still holds entries (as of its last drain
    /// or transfer).
    @ObservationIgnored private var hasQueuedPendingDiscards = false

    /// A previous capture's recovery or discard is still owed, so a new
    /// press may be turned away: no speculative mic for it.
    private var hasPendingCaptureRecoveryForPreparation: Bool {
        if activeInterruptedCaptureRecoveryTask != nil || hasQueuedPendingDiscards
            || hasUnreadableActiveCaptureRecovery {
            return true
        }
        guard let activeCaptureRecoveryID else { return false }
        // A failed dictation offered for retry holds the claim but admits.
        return retryableDictationCapture?.captureRecoveryID != activeCaptureRecoveryID
    }

    func waitForActiveHotkeyStartForTesting() async {
        await activeHotkeyStartTask?.task.value
    }

    var hasActiveStartPreflightForTesting: Bool { activeStartPreflight != nil }
    var startPreflightReleaseRequestedForTesting: Bool { activeStartPreflight?.releaseRequested ?? false }

    func bindHotkeyCallbacksForTesting() {
        configureHotkeyCallbacks()
        registerCommandShortcut()
    }
    /// Runs at the start of the pending-recovery check.
    @ObservationIgnored var beforeRejectNewCapturePreflightForTesting: (@MainActor () async -> Void)?
    var isInCommandModeForTesting: Bool { isInCommandMode }
    /// Tests stand in for a Keychain that has (or has not) answered yet.
    @ObservationIgnored var authHydrationIsAuthoritativeOverrideForTesting: Bool?
    /// Whether the stored sign-in state is known: the Keychain answered and
    /// the auth manager has applied what it holds (a restored session, or
    /// signed out).
    private var capturedOwnerAuthStateIsKnown: Bool {
        if let override = authHydrationIsAuthoritativeOverrideForTesting {
            return authManager.isLoggedIn || override
        }
        return authManager.isLoggedIn
            || (settingsManager.hasAuthoritativeAuthHydration && authManager.hasResolvedPersistedSession)
    }
    var isStartingRecordingForTesting: Bool { isStartingRecording }
    /// A failed dictation whose audio survived on disk, offered for one-tap
    /// retry from the notch error strip. Superseded by the next capture.
    private var retryableDictationCapture: RetryableDictationCapture?
    private var isRetryingDictation = false
    private struct MeetingStartRequest {
        let detectedApp: MeetingApp?
        let lifecycleMeeting: MeetingContextDetector.DetectedMeeting?
        let suggestedTitle: String?
        let captureContext: MeetingCaptureContext?
        let recordingOriginOverride: MeetingRecordingOrigin?
        let startOrigin: MeetingStartOrigin?
        let captureModeOverride: MeetingCaptureMode?
        let prepEntryID: UUID?
        let selectedTemplateID: String?
        let allowAutoContinuation: Bool
        let continuationSeed: MeetingContinuationSeed?
    }
    @ObservationIgnored private var activeMeetingStartRequest: MeetingStartRequest?
    private var lastFailedMeetingRequest: MeetingStartRequest?
    private var isRetryingMeeting = false
    private(set) var isClearingWorkspace = false
    /// Bumped when Clear Workspace starts, so long-running work (imports) can
    /// tell its results belong to a workspace that no longer exists.
    private(set) var workspaceClearCount = 0
    /// Import writes (Granola, Wispr Flow…) admitted before a clear began;
    /// Clear Workspace waits for them before deleting the store.
    private(set) var importWritesInFlight = 0
    func beginImportWrite() { importWritesInFlight += 1 }
    func endImportWrite() { importWritesInFlight = max(0, importWritesInFlight - 1) }
    private var hasDetectedRecordingAudio = false
    @ObservationIgnored private var recordingLevelWindow = RecordingLevelWindow()
    @ObservationIgnored private var recordingHintIsNoiseBed = false
    private(set) var isStartingRecording = false {
        didSet {
            if oldValue && !isStartingRecording && !isMemoryCaptureActive {
                drainPendingMemoryExtractions()
            }
        }
    }
    private(set) var liveAudioLevel: Float = 0
    private var microphonePermissionGuidance = DictationMicrophonePermissionGuidancePolicy()
    /// Counts recordings that failed to start, so the onboarding practice step
    /// can count a microphone that never opened as a failed attempt.
    private(set) var recordingStartFailureCount = 0
    private(set) var isFinishingCapture = false {
        didSet {
            if oldValue && !isFinishingCapture && !isMemoryCaptureActive {
                drainPendingMemoryExtractions()
            }
        }
    }
    /// Bumped after MeetingEntry SwiftData writes that happen *outside* a
    /// MeetingsTabView interaction (save pipeline finish, summary land,
    /// rebind-to-calendar). View-driven edits drive their own reload so they
    /// don't bump this. Views `.task(id:)` on this for live refresh without
    /// subscribing to the SwiftData container.
    private(set) var meetingDataVersion: Int = 0
    private(set) var meetingCalendarDataVersion: Int = 0
    private(set) var activeMeetingRefinementIDs: Set<UUID> = []
    private(set) var meetingRefinementErrors: [UUID: String] = [:]
    @ObservationIgnored private(set) var cancelledMeetingRefinementIDs: Set<UUID> = []
    @ObservationIgnored private var distributedRefinementObserver: NSObjectProtocol?
    var pendingAutoOpenMeetingID: UUID?
    private(set) var activeProcessingMeetingID: UUID?
    private(set) var lastSavedMeetingID: UUID?
    let meetingFolderStore = MeetingFolderStore.shared
    let meetingTemplateStore = MeetingTemplateStore.shared
    let meetingAskTemplateStore = MeetingAskTemplateStore.shared
    /// One importer for the app, so the Import screen and Granola sync never overlap.
    @ObservationIgnored lazy var externalImporter = ExternalImporter(appState: self)
    /// Incremental backup sync of completed meetings to Apple Notes.
    @ObservationIgnored lazy var appleNotesSyncManager = AppleNotesSyncManager(
        dataStore: dataStore,
        settingsManager: settingsManager,
        folderStore: meetingFolderStore
    )
    /// 100% offline, login-free Wi-Fi/AWDL peer-to-peer sync with paired iPhones.
    @ObservationIgnored lazy var localMeetingSyncManager: LocalMeetingSyncManager = {
        let manager = LocalMeetingSyncManager(
            settingsManager: settingsManager,
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            feedManager: feedManager,
            dictionaryStore: dictionaryStore,
            meetingRecorderManager: meetingRecorderManager
        )
        manager.onMeetingDeletedByPeer = { [weak self] meetingID in
            guard let self else { return }
            self.cancelMeetingContinuationCompetingTasks(for: meetingID)
            InterruptedMeetingMarkerStore.clearIfMatching(meetingID: meetingID)
            if let recorder = self.meetingRecorderManager,
               recorder.activeSession?.id == meetingID {
                self.meetingNoteAutosaver.stop(for: recorder.notepad)
            }
        }
        return manager
    }()
    /// Test hook to pause tombstoned continuation cleanup while holding per-meeting sync lock.
    @ObservationIgnored var beforeTombstonedContinuationCleanupForTesting: (@Sendable () async -> Void)?
    @ObservationIgnored private var granolaSyncTask: Task<Void, Never>?
    @ObservationIgnored private var activeMeetingInitialFolderID: [UUID: String] = [:]
    @ObservationIgnored private var activeMeetingInitialPinned: [UUID: Bool] = [:]
    private var pendingStopAfterStart = false
    private var pendingDictationStopUptime: TimeInterval?
    @ObservationIgnored private var recordingStartedUptime: TimeInterval?
    @ObservationIgnored private var pendingDictationEffectiveEndUptime: TimeInterval?
    @ObservationIgnored private var recordingStartOwnership = CaptureStartAttemptOwnership()
    @ObservationIgnored var meetingStartOwnership = CaptureStartAttemptOwnership()
    private var startingRecordingWatchdog: Task<Void, Never>?
    @ObservationIgnored private let launchCoordinator = AppLaunchCoordinator()
    @ObservationIgnored private var postOnboardingAIWarmupTask: Task<Void, Never>?
    nonisolated static let modelWarmingNoticeTitle = "Warming up local model…"
    @ObservationIgnored private var dictationFinalizationCommitted = false
    @ObservationIgnored private var memoFinalizationCommitted = false
    @ObservationIgnored private lazy var meetingNoteAutosaver = MeetingNoteAutosaver(dataStore: dataStore)
    @ObservationIgnored private var activeMeetingSummaryTasks: [UUID: MeetingSummaryTaskHandle] = [:]
    @ObservationIgnored private var meetingCalendarPromptRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var meetingCalendarStoreChangeTask: Task<Void, Never>?
    @ObservationIgnored private var meetingBackendAtStart: [UUID: String] = [:]
    /// The signed-in session each meeting started under; its completion
    /// email goes to that account only.
    @ObservationIgnored private var meetingAuthSessionAtStart: [UUID: UUID?] = [:]
    @ObservationIgnored private var continuationPriorEndedAt: [UUID: Date?] = [:]
    @ObservationIgnored private var continuationStartDeletionEpoch: [UUID: UInt64] = [:]
    @ObservationIgnored private var continuationBaselineRevision: [UUID: (updatedAt: Date, sourceDeviceID: String?)] = [:]
    @ObservationIgnored private var activeSessionStartDeletionEpoch: [UUID: UInt64] = [:]
    @ObservationIgnored private var lastAutoStoppedMeetingID: UUID?
    @ObservationIgnored private var lastAutoStoppedAt: Date?
    @ObservationIgnored private var lastAutoStoppedReason: MeetingAutoStopEvaluator.StopReason?
    @ObservationIgnored private var lastAutoStoppedAppName: String?
    @ObservationIgnored private var autoStopShadowTracker = MeetingAutoStopShadowTracker()
    @ObservationIgnored private var lastTrackedLifecycleSignal: MeetingContextDetector.LifecycleSignal?
    @ObservationIgnored private let journalGenerationDebouncer = KeyedTaskDebouncer<Date>()
    @ObservationIgnored private let memoDistillationDebouncer = KeyedTaskDebouncer<UUID>()
    @ObservationIgnored private let memoTitleDebouncer = KeyedTaskDebouncer<UUID>()
    @ObservationIgnored let audioWarmUpRecoveryCoordinator = AudioWarmUpRecoveryCoordinator()
    @ObservationIgnored let systemPowerTransitionCoordinator = SystemPowerTransitionCoordinator()
    @ObservationIgnored private var hasMeetingWarmUpStartupSuppression = false
    @ObservationIgnored var isSystemSleeping = false
    @ObservationIgnored var isShuttingDown = false
    var currentCaptureUsesPersistentPresentation = false
    private(set) var capturedInputDeviceUID: String?
    private var recordingMicrophoneUnavailable = false
    private(set) var activeInputDeviceName: String?
    private(set) var inputRoutingMessage: String?
    private(set) var inputRoutingUsesFallback = false
    /// Name of the user-selected microphone we fell back *from* when it became
    /// unavailable. Lets failure copy explain why capture references the built-in
    /// mic instead of the input the user actually picked.
    private(set) var fallbackUnavailableDeviceName: String?
    /// Whether the previous device scan found no input devices at all — the
    /// "No microphone connected" alert fires only on the transition into that
    /// state, not on every scan while it persists.
    @ObservationIgnored private var lastAudioInputScanFoundNoDevices = false
    private(set) var isLowLatencyReady = false
    private var activeMeetingLifecycleContext: MeetingContextDetector.DetectedMeeting?
    @ObservationIgnored private let meetingNetworkDropMonitor = MeetingNetworkDropMonitor()
    @ObservationIgnored private let meetingExternalCommitCoordinator = MeetingExternalCommitCoordinator()
    @ObservationIgnored private var autoStoppedMeetingIDsForDeferredCommit: Set<UUID> = []
    @ObservationIgnored private var pendingRejoinMeetingTask: Task<Void, Never>?
    @ObservationIgnored private var pendingMeetingAutoStop: PendingMeetingAutoStop? {
        didSet {
            let deadline = pendingMeetingAutoStop.map {
                $0.startedAt.addingTimeInterval($0.graceSeconds)
            }
            let reason = pendingMeetingAutoStop?.reason
            if meetingAutoStopDeadline != deadline { meetingAutoStopDeadline = deadline }
            if meetingAutoStopReason != reason { meetingAutoStopReason = reason }
        }
    }
    /// When the recording stops on its own because the meeting closed; nil
    /// when no stop is pending. Going back into the meeting clears it.
    private(set) var meetingAutoStopDeadline: Date?
    private(set) var meetingAutoStopReason: MeetingAutoStopEvaluator.StopReason?
    /// "Keep recording" on a closing meeting: no auto-stop for it until it's
    /// seen live again.
    @ObservationIgnored private var autoStopWaivedMeeting: MeetingContextDetector.DetectedMeeting?
    @ObservationIgnored private var silenceFailsafeWaivedForSessionID: UUID?
    @ObservationIgnored private var meetingAutoStopMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var pendingMeetingAutoStopRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var approvedMeetingAutoStopReason: MeetingAutoStopEvaluator.StopReason?
    @ObservationIgnored private var approvedMeetingAutoStopCandidate: MeetingContextDetector.MeetingEndCandidate?
    private var currentMeetingSystemTransport: MeetingAudioTransport?
    private var hasWarnedBluetoothThisSession = false
    var onMenuBarRecordingActivityChange: ((Bool) -> Void)?
    var onLanguageSettingsChange: (() -> Void)?
    @ObservationIgnored private var languagePrewarmTask: Task<Void, Never>?
    private(set) var lastSettingsEntryTab: SettingsTab = .dictation
    /// Tab the user came from when they drilled into the current settings tab,
    /// used to render a "Back to ..." link. Cleared automatically on the next
    /// tab change unless the caller re-arms it via `pendingSettingsBackTarget`.
    private(set) var settingsBackTarget: SettingsTab?
    var pendingSettingsBackTarget: SettingsTab?
    var selectedSettingsTab: SettingsTab? = .home {
        didSet {
            settingsBackTarget = pendingSettingsBackTarget
            pendingSettingsBackTarget = nil
            guard let selectedSettingsTab,
                  selectedSettingsTab.isSettingsSidebarTab
            else {
                return
            }
            lastSettingsEntryTab = selectedSettingsTab
        }
    }
    var isShowingSettings = false
    var selectedPersonID: String?
    var pendingSelectedMeetingID: UUID?
    var selectedMemoID: UUID?
    var selectedFeedItemID: UUID?
    var selectedJournalReviewDate: Date?
    var proWalkthroughFeature: ProFeature = .cloudCleanup
    var proWalkthroughPresentationToken = 0
    var availableUpdate: AvailableUpdateInfo?
    @ObservationIgnored var onRelaunchForUpdate: (() -> Void)?
    private(set) var hasPresentedPrimaryWindow = false
    @ObservationIgnored private var hasSyncedInitialAuthState = false
    private var pendingLoginSource = "settings"

    struct AvailableUpdateInfo: Equatable {
        enum Phase: Equatable {
            case available
            case downloading
            case preparingToInstall
            case readyToRestart
        }

        let version: String
        let build: String
        let phase: Phase

        var displayVersion: String {
            if build.isEmpty || build == version {
                return version
            }
            return "\(version) (\(build))"
        }

        var sidebarTitle: String {
            switch phase {
            case .available, .downloading, .preparingToInstall:
                return "Update downloading"
            case .readyToRestart:
                return "Update ready"
            }
        }

        var sidebarSubtitle: String {
            "v\(version)"
        }

        var sidebarHelp: String {
            switch phase {
            case .available, .downloading, .preparingToInstall:
                return "Show update progress"
            case .readyToRestart:
                return "Restart Resonant to install the update"
            }
        }

        var isReadyToRestart: Bool { phase == .readyToRestart }
    }

    func relaunchForAvailableUpdate() {
        onRelaunchForUpdate?()
    }

    var recordingElapsed: TimeInterval {
        guard isRecording, let start = recordingStartedAt else { return 0 }
        return Date().timeIntervalSince(start)
    }

    private(set) var isSettingsMicrophoneMeterActive = false

    static func localCaptureSuppressesMeetingAutomation(
        isRecording: Bool,
        isStartingRecording: Bool,
        isFinishingCapture: Bool,
        isHotMicActive: Bool,
        isSettingsMicrophoneMeterActive: Bool
    ) -> Bool {
        isRecording
            || isStartingRecording
            || isFinishingCapture
            || isHotMicActive
            || isSettingsMicrophoneMeterActive
    }

    var isLocalCaptureSuppressingMeetingAutomation: Bool {
        Self.localCaptureSuppressesMeetingAutomation(
            isRecording: isRecording,
            isStartingRecording: isStartingRecording,
            isFinishingCapture: isFinishingCapture,
            isHotMicActive: hotMicManager.isActive,
            isSettingsMicrophoneMeterActive: isSettingsMicrophoneMeterActive
        )
    }

    func setSettingsMicrophoneMeterActive(_ active: Bool) {
        guard isSettingsMicrophoneMeterActive != active else { return }
        isSettingsMicrophoneMeterActive = active
        if !active {
            refreshMeetingDetectionAfterLocalCaptureIfNeeded()
        }
    }

    private enum MeetingScratchpadProcessingStageID: String {
        case determineLanguage
        case understandContext
        case identifyParticipants
        case resolveSpeakerNames
        case saveMeeting
    }

    private struct MeetingSummaryTaskHandle {
        let token: UUID
        let task: Task<Void, Never>
    }

    // MARK: - Init

    /// - Parameters: the persistence stores, for tests that need them
    ///   isolated (temporary directories); `nil` uses the app's own.
    init(
        audioInputDeviceManager: AudioInputDeviceManager? = nil,
        modelRegistry injectedModelRegistry: ModelRegistry? = nil,
        dataStore injectedDataStore: DataStore? = nil,
        activityStreamWriter injectedActivityStreamWriter: ActivityStreamWriter? = nil,
        archiveWriter injectedArchiveWriter: ArchiveWriter? = nil,
        recoveryStore injectedRecoveryStore: RecoveryStore? = nil,
        pasteManager injectedPasteManager: PasteManager? = nil,
        memoryExtractionTransport injectedMemoryExtractionTransport: (any MemoryHTTPTransport)? = nil,
        memoryExtractionAppleExtractor injectedMemoryExtractionAppleExtractor: AppleIntelligenceMemoryExtractor? = nil,
        memoryExtractionLocalAIProbe injectedMemoryExtractionLocalAIProbe: MemoryExtractionRouter.LocalAIProbe? = nil,
        meetingWebhookSender injectedMeetingWebhookSender: MeetingWebhookSender? = nil
    ) {
        modelRegistry = injectedModelRegistry ?? ModelRegistry()
        pasteManager = injectedPasteManager ?? PasteManager()
        dataStore = injectedDataStore ?? DataStore(storeURLOverride: AppRuntime.developmentStoreOverride())
        activityStreamWriter = injectedActivityStreamWriter ?? ActivityStreamWriter()
        archiveWriter = injectedArchiveWriter ?? ArchiveWriter()
        recoveryStore = injectedRecoveryStore ?? RecoveryStore()
        meetingWebhookSender = injectedMeetingWebhookSender ?? MeetingWebhookSender()
        self.audioInputDeviceManager = audioInputDeviceManager ?? AudioInputDeviceManager()
        // Inline-initialized properties are ready before this body runs.
        if injectedModelRegistry == nil {
            modelRegistry.select(id: settingsManager.selectedModelId, persistSelection: false)
        }
        pasteManager.isOnboardingComplete = { [settingsManager] in settingsManager.onboardingCompleted }
        let outcomeStore = personalizationOutcomeStore
        correctionObserver = CorrectionObserver(
            dictionaryStore: dictionaryStore,
            pasteManager: pasteManager,
            personalizationLearningEngine: personalizationMemoryStore,
            outcomeRecorder: { outcome in
                await outcomeStore.finalize(
                    attemptID: outcome.deliveryAttemptID,
                    with: DeliveryPersonalizationRouter.finalization(for: outcome)
                )
            }
        )
        deliveryPersonalizationRouter = DeliveryPersonalizationRouter(
            outcomeStore: outcomeStore,
            correctionObserver: correctionObserver,
            personalizationMemoryStore: personalizationMemoryStore
        )
        personalizationOutcomeSetupCoordinator = PersonalizationOutcomeSetupCoordinator(
            dataStore: dataStore,
            outcomeStore: outcomeStore,
            controlDataSource: personalizationMemoryStore
        )
        wordLearningPromptCoordinator = WordLearningPromptCoordinator(
            notchCoordinator: notchCoordinator,
            surfaceProvider: { [settingsManager] in
                LearningPromptSurfaceRouter.resolve(
                    style: settingsManager.dictationIndicatorStyle,
                    notchHidden: settingsManager.notchHidden,
                    glassCircleEnabled: settingsManager.glassCircleEnabled && settingsManager.bottomPillLayout == .glass
                )
            },
            onSuggestionPresented: { [analyticsManager] pair, surface in
                analyticsManager.capture("dictionary_learn_prompt_shown", properties: [
                    "written_length": pair.written.count,
                    "surface": surface.analyticsName,
                ])
            },
            onConfirm: { [dictionaryStore, analyticsManager] pair, surface in
                dictionaryStore.add(spoken: pair.spoken, written: pair.written)
                analyticsManager.capture("dictionary_learn_prompt_accepted", properties: [
                    "written_length": pair.written.count,
                    "surface": surface.analyticsName,
                ])
            },
            onDeny: { [dictionaryStore, analyticsManager] pair, surface in
                dictionaryStore.declineSuggestion(spoken: pair.spoken, written: pair.written)
                analyticsManager.capture("dictionary_learn_prompt_declined", properties: [
                    "surface": surface.analyticsName,
                ])
            },
            onUndo: { [dictionaryStore, analyticsManager] pairs, surface in
                for pair in pairs {
                    let spoken = pair.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !spoken.isEmpty {
                        dictionaryStore.suppress(spoken: spoken)
                    } else if let match = dictionaryStore.allWords.first(where: {
                        $0.isAutoLearned && !$0.isSuppressed
                            && $0.written.trimmingCharacters(in: .whitespacesAndNewlines)
                                .caseInsensitiveCompare(pair.written) == .orderedSame
                    }) {
                        dictionaryStore.suppress(spoken: match.spoken)
                    }
                }
                analyticsManager.capture("dictionary_word_auto_learned_undone", properties: [
                    "word_count": pairs.count,
                    "surface": surface.analyticsName,
                ])
            },
            onDismiss: { [analyticsManager] prompt, reason, surface in
                analyticsManager.capture("dictionary_learn_prompt_dismissed", properties: [
                    "kind": prompt.analyticsKind,
                    "reason": reason.rawValue,
                    "surface": surface.analyticsName,
                ])
            }
        )
        postProcessor    = PostProcessor(dictionaryStore: dictionaryStore)
        postProcessor.formattingPreferenceProvider = personalizationMemoryStore
        dictationManager = DictationManager(
            audioRecorder: audioRecorder,
            modelRegistry: modelRegistry,
            postProcessor: postProcessor,
            contextExtractor: contextExtractor,
            personalizationLearningEngine: personalizationMemoryStore
        )
        convexClient     = ConvexClient(authManager: authManager)
        hotMicManager    = HotMicManager(postProcessor: postProcessor)
        runtimeSupportActions = AppRuntimeSupportActions(
            settingsManager: settingsManager,
            hotkeyManager: hotkeyManager,
            pasteManager: pasteManager,
            analyticsManager: analyticsManager
        )
        premiumFeatureAccessManager = PremiumFeatureAccessManager()
        subscriptionAccess = SubscriptionAccessModule(
            authManager: authManager,
            convexClient: convexClient,
            premiumFeatureAccessManager: premiumFeatureAccessManager,
            analyticsManager: analyticsManager
        )
        meetingContextDetector = MeetingContextDetector(
            contextExtractor: contextExtractor,
            settingsManager: settingsManager,
            calendarHintSource: calendarHintSource
        )
        ambientContextCollector = AmbientContextCollector(
            contextExtractor: contextExtractor,
            dataStore: dataStore,
            settingsManager: settingsManager,
            activityStreamWriter: activityStreamWriter
        )
        correctionObserver.ambientFieldContentProvider = ambientContextCollector
        personalizationMemoryStore.exemplarReviewMode = { JevExemplarReviewMode.configured }
        personalizationMemoryStore.exemplarReviewer = { [weak convexClient] exemplar, surface in
            await convexClient?.reviewDictationExemplar(exemplar, surfaceKind: surface)
        }
        personalizationMemoryStore.dictionaryCasingSuppressionProvider = { [weak dictionaryStore] preferredValue in
            dictionaryStore?.hasSuppressedCasingMapping(preferredValue: preferredValue) ?? false
        }
        dictionaryStore.onWordSuppressed = { [weak personalizationMemoryStore] spoken, written in
            personalizationMemoryStore?.suppressMatchingWordCasingPreference(
                spoken: spoken,
                written: written
            )
        }
        mcpManager = MCPManager(dataStore: dataStore)
        remoteMCPManager = RemoteMCPManager(dataStore: dataStore)
        localAPIServer = LocalAPIServer(queryEngine: WorkspaceQueryEngine(dataStore: dataStore))
        let memoryPaths = MemoryStoragePaths.resolve(forStoreURL: dataStore.resolvedStoreURL())
        let voiceprintVault = MeetingVoiceprintVault()
        voiceprintSuggestionService = VoiceprintSuggestionService(vault: voiceprintVault)
        memoryStore = MemoryStore(paths: memoryPaths, voiceprintVault: voiceprintVault)
        let dataStoreRef = dataStore
        let memoryAppSupportRoot = dataStoreRef.appSupportRootOverrideForTesting ?? archiveWriter.appSupportRoot
        memoryReconciler = MemoryReconciler(
            store: memoryStore,
            inventory: SwiftDataMemoryInventoryProvider(
                containerProvider: { await MainActor.run { dataStoreRef.container } },
                appSupportRoot: memoryAppSupportRoot
            )
        )
        let settingsForMemoryExtraction = settingsManager
        memoryExtractionRouter = MemoryExtractionRouter(
            store: memoryStore,
            policyProvider: {
                await MainActor.run {
                    MemoryExtractionPolicySnapshot.from(settings: settingsForMemoryExtraction)
                }
            },
            transport: injectedMemoryExtractionTransport ?? StrictMemoryURLSessionTransport.shared,
            appleExtractor: injectedMemoryExtractionAppleExtractor ?? AppleIntelligenceMemoryExtractor(),
            localAIProbe: injectedMemoryExtractionLocalAIProbe
        )
        let reconcilerForVoiceprints = memoryReconciler
        let suggestionServiceForVoiceprints = voiceprintSuggestionService
        MeetingVoiceprintEnrollmentHelper.defaultPostMutationRefresh = { meetingID, _ in
            await reconcilerForVoiceprints.indexSource(type: .meeting, id: meetingID)
            try? await reconcilerForVoiceprints.refreshResolvedEntities(fenceStaleOnFailure: true)
            await MainActor.run {
                suggestionServiceForVoiceprints.invalidateCache()
            }
        }
        workspaceSyncEngine = WorkspaceSyncEngine(
            dataStore: dataStore,
            settingsManager: settingsManager,
            smartLinkStore: smartLinkStore,
            dictionaryStore: dictionaryStore,
            memoManager: memoManager,
            feedManager: feedManager,
            journalManager: journalManager,
            archiveWriter: archiveWriter
        )

        if #available(macOS 14.2, *) {
            meetingRecorderManager = MeetingRecorderManager()
        }
        billingCheckout.attach(appState: self)
        authManager.onActiveSessionChanged = { [weak self] previousSessionID, currentSessionID in
            self?.handleAuthSessionChanged(previousSessionID: previousSessionID, currentSessionID: currentSessionID)
        }
        // The notch names the mic each dictation records from, read once when it starts.
        notchCoordinator.micInfoProvider = { [weak self] in self?.currentRecordingMicrophoneInfo() }
        commandPairingCoordinator.onPaired = { [weak self] _ in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.showCommandWebhookSettings()
        }
        notchCoordinator.onCancelCommandRun = { [weak self] in
            self?.cancelActiveCommandRun()
        }
        notchCoordinator.onDismissCommandReply = { [weak self] in
            self?.dismissCommandReplyOverlay()
        }
        notchCoordinator.onCopyCommandReply = { [weak self] in
            self?.copyLastCommandReply()
        }
        notchCoordinator.onPasteCommandReply = { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.pasteLastCommandReply()
            }
        }
        notchCoordinator.onOpenCommandReply = { [weak self] itemId in
            self?.openCommandReplyInMain(itemId: itemId)
        }
        audioRecorder.onWarmSessionReadyChange = { [weak self] isReady in
            self?.handleWarmSessionReadyChange(isReady)
        }
        configureRunawayAudioRecorderHooks()
        modelRegistry.onPreparationFinished = { [weak self] completion in
            self?.handleModelPreparationFinished(completion)
        }

        meetingWebhookSender.configure(
            secretProvider: {
                await SettingsManager.shared.resolveMeetingWebhookSecret()
            },
            activeSessionProvider: { [weak self] in
                self?.authManager.activeSessionID
            }
        )

        // Last: closures capturing self require every stored property above
        // to be initialized first.
        correctionObserver.learnSuggestionSink = { [weak self] candidate in
            Task { @MainActor [weak self] in
                await self?.offerToLearnWord(candidate)
            }
        }
        dictionaryStore.onVocabularyTermsChanged = { [weak self] in
            self?.vocabularyBoostInputsDidChange()
        }
        dictionaryStore.onWordDeleted = { [weak self] wordID in
            try self?.localMeetingSyncManager.recordDeletedDictionaryWords([wordID])
        }
        contactNameStore.onVocabularyTermsChanged = { [weak self] in
            self?.vocabularyBoostInputsDidChange()
        }
        personalizationMemoryStore.onRecognitionBiasTermsChanged = { [weak self] in
            self?.vocabularyBoostInputsDidChange()
        }
        screenContextBiasSession.onTermsChanged = { [weak self] in
            self?.vocabularyBoostInputsDidChange()
        }
        personalizationMemoryStore.attachConsumerRuntimeContextProvider { [weak self] in
            self?.personalizationConsumerRuntimeContext ?? .unavailable
        }
        memoManager.onMemoChanged = { [weak self] memoID, isDeleted in
            guard let self else { return }
            if isDeleted {
                self.notifyMemorySourceDeleted(type: .memo, id: memoID)
            } else {
                self.notifyMemorySourceUpdated(type: .memo, id: memoID)
            }
        }
        memoManager.onMemoDeletedAndWait = { [weak self] memoID in
            await self?.retractMemorySource(type: .memo, id: memoID)
        }
        meetingRecorderManager?.onCaptureStateBecameIdle = { [weak self] in
            self?.handleMeetingCaptureStateBecameIdle()
        }
        Task { [weak self, reconciler = memoryReconciler, extractionRouter = memoryExtractionRouter] in
            let checkCaptureActive: @Sendable () async -> Bool = { @MainActor [weak self] in
                guard let self else { return true }
                return self.isMemoryCaptureActive
            }
            await reconciler.attachCaptureOrClearActiveProvider(checkCaptureActive)
            await extractionRouter.attachCaptureActiveProvider(checkCaptureActive)
        }
    }

    // MARK: - Launch

    func launch() async {
        syncSentryRuntimeConfiguration()
        syncProfileAvatar()
        analyticsManager.setup()
        let launchContext = analyticsManager.beginLaunchSession()
        // Cached entitlements gate the first frame; Keychain auth hydration and
        // network sync run after the window is shown so a pending OS keychain
        // prompt never blocks initial launch.
        convexClient.restoreCachedStatusForLaunch(fallbackUserID: settingsManager.userId)
        refreshPremiumFeatureAccess()
        await dataStore.setup()
        guard !isShuttingDown, !Task.isCancelled else { return }

        // Reserve any file-backed capture before hotkeys are wired. Model
        // preparation can take long enough for a memo hotkey to arrive, and a
        // new capture must never overwrite an interrupted capture's sole
        // recovery marker during that launch window.
        await reserveInterruptedCaptureIfPresent()
        guard !isShuttingDown, !Task.isCancelled else { return }

        // Snapshot prior-session orphaned meeting IDs before meeting callbacks
        // are wired so a live recording started during launch cannot be
        // misclassified as an orphan when async recovery runs.
        let launchOrphanedMeetingIDs: Set<UUID>
        if let manager = meetingRecorderManager {
            launchOrphanedMeetingIDs = await manager.snapshotOrphanedSessionIDs(dataStore: dataStore)
        } else {
            launchOrphanedMeetingIDs = []
        }
        guard !isShuttingDown, !Task.isCancelled else { return }

        // Wire persistence-dependent managers
        await memoManager.load(from: dataStore)
        await feedManager.load(from: dataStore)
        await refreshPendingDeliveryRecoveryAsync()
        await journalManager.load(from: dataStore, convexClient: convexClient, settingsManager: settingsManager)
        dictionaryStore.setup(store: dataStore)
        personalizationMemoryStore.setup(store: dataStore)
        await personalizationOutcomeSetupCoordinator.setupOrRetry()
        // Stays ahead of launch recovery so an expired marker is never both
        // purged and recovered.
        await recoveryStore.purgeUnrecoveredCaptures(olderThan: settingsManager.historyRetentionDays)
        guard !isShuttingDown, !Task.isCancelled else { return }

        // Start sleep/lock observers and WindowServer lock probe before wiring
        // hotkeys so post-window Keychain hydration never holds the initial veto.
        observeRunawayLifecycleNotifications()
        setupIndicators()
        wireHotkeys()
        KeyboardShortcuts.onKeyUp(for: .pasteLastDictation) { [weak self] in
            Task { @MainActor in await self?.pasteLastDictationForRecovery() }
        }
        setupCommandShortcutAndWriteTools()
        warnIfFnTriggerCapturedByOS()
        await audioInputDeviceManager.refresh()
        guard !isShuttingDown, !Task.isCancelled else { return }
        refreshAudioInputStatus(rescanHardware: false)
        installVocabularyBoostEngine()
        armVocabularyBoostEligibilityObservation()

        dictationManager.streaming.onPartial = { [weak self] text in
            guard let self, self.isRecording else { return }
            self.noteRunawayGuardTranscriptSpeech(text)
            let streamingToField = self.currentMode == .dictation
                && self.liveFieldStreaming.isActive(for: self.activeDictationID)
            guard streamingToField || self.isLiveTranscriptPreviewEnabled(for: self.currentMode) else { return }
            self.dictationSession?.recordPartial()
            self.dictationLivePreview.onPreviewText?(text)
        }
        dictationLivePreview.onPreviewText = { [weak self] text in
            if !text.isEmpty { self?.dictationSession?.recordPartial() }
            guard let self else { return }
            self.noteRunawayGuardTranscriptSpeech(text)
            if !text.isEmpty,
               self.isRecording,
               self.currentMode == .dictation,
               self.liveFieldStreaming.isActive(for: self.activeDictationID) {
                self.liveFieldStreaming.applyPartial(
                    text,
                    dictationID: self.activeDictationID,
                    pasteManager: self.pasteManager
                )
                return
            }
            // Only surface preview text while the recording strip is up — a
            // late streaming update must never repaint a processing/idle notch.
            guard case .recording(let mode, _, _) = self.notchCoordinator.state,
                  self.isLiveTranscriptPreviewEnabled(for: mode) else { return }
            self.notchCoordinator.recordingLiveText = text.isEmpty ? nil : text
        }
        observeDefault(.liveTranscriptPreviewChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.settingsManager.liveTranscriptPreviewEnabled else { return }
                if self.currentMode == .dictation {
                    self.notchCoordinator.recordingLiveText = nil
                }
                if !(self.settingsManager.liveFieldStreamingEnabled && self.settingsManager.autoPasteEnabled),
                   !self.isRecording || self.currentMode == .dictation {
                    await self.dictationLivePreview.unload()
                }
            }
        }
        observeDefault(.liveFieldStreamingChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.settingsManager.liveFieldStreamingEnabled else { return }
                self.liveFieldStreaming.handleStreamingSettingDisabled()
                if !self.settingsManager.liveTranscriptPreviewEnabled,
                   !self.isRecording || self.currentMode == .dictation {
                    await self.dictationLivePreview.unload()
                }
            }
        }
        observeDefault(.memoLiveTranscriptPreviewChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.settingsManager.memoLiveTranscriptPreviewEnabled else { return }
                if self.currentMode == .memo {
                    self.notchCoordinator.recordingLiveText = nil
                }
                if !self.isRecording || self.currentMode == .memo {
                    await self.dictationLivePreview.unload()
                }
            }
        }

        rewarmIfLowLatency()
        observeDefault(.lowLatencyModeChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.settingsManager.lowLatencyMode {
                    self.activateLowLatencyMode()
                } else {
                    self.deactivateLowLatencyMode()
                }
            }
        }

        observeDefault(.sentryDiagnosticsConfigurationChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncSentryRuntimeConfiguration()
                self?.analyticsManager.syncHIPAAModeState()
                self?.analyticsManager.syncLabsTelemetryProperties()
            }
        }

        observeDefault(.labsFeatureFlagsChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncSentryRuntimeConfiguration()
                self?.analyticsManager.syncLabsTelemetryProperties()
            }
        }

        observeFirstVoiceprint()
        observeDefault(DictionaryStore.didAutoLearnWordNotification) { [weak self] notification in
            let spoken = notification.userInfo?["spoken"] as? String
            let written = notification.userInfo?["written"] as? String
            Task { @MainActor [weak self] in
                self?.analyticsManager.capture("dictionary_word_auto_learned", properties: [
                    "written_length": written?.count ?? 0
                ])
                self?.whisperAutoLearned(spoken: spoken, written: written)
            }
        }

        showPrimaryWindow()
        hasPresentedPrimaryWindow = true
        if let backupURL = dataStore.quarantinedStoreBackupURL {
            analyticsManager.capture("history_store_quarantined")
            notchCoordinator.showNotice(
                NotchOverlayState.Notice(
                    title: "History was reset",
                    detail: "Your data couldn't be opened. A backup was kept as \(backupURL.lastPathComponent).",
                    icon: "exclamationmark.triangle"
                ),
                timeout: .seconds(12)
            )
        }
        analyticsManager.capture("app_launched", properties: [
            "analytics_enabled": settingsManager.analyticsEnabled,
            "extended_telemetry_enabled": settingsManager.effectiveExtendedTelemetryEnabled,
            "cloud_processing_enabled": settingsManager.cloudProcessingEnabled,
            "hot_mic_enabled": settingsManager.hotMicEnabled,
            "hotkey_mode": settingsManager.hotkeyMode.rawValue,
            "is_first_launch": launchContext.isFirstLaunch,
            "onboarding_completed": settingsManager.onboardingCompleted,
            "os_version": ProcessInfo.processInfo.operatingSystemVersionString,
            "was_quarantined": Self.appWasQuarantined(),
            "install_source": Self.installSource(),
            "previous_session_unclean_exit": launchContext.previousSessionUncleanExit,
        ])
        analyticsManager.recordLabsSessionSnapshot(trigger: "app_launched")
        if let previousVersion = launchContext.updatedFromVersion {
            analyticsManager.capture("app_updated", properties: [
                "previous_version": previousVersion,
                "install_source": Self.installSource(),
            ])
        }
        if launchContext.isNewDay {
            var dailyActiveProperties: [String: Any] = [:]
            if let daysSinceInstall = launchContext.daysSinceInstall {
                dailyActiveProperties["days_since_install"] = daysSinceInstall
            }
            analyticsManager.capture("daily_active", properties: dailyActiveProperties)
            analyticsManager.recordLabsSessionSnapshot(trigger: "daily_active")
        }
        guard !isShuttingDown, !Task.isCancelled else { return }
        if !settingsManager.onboardingCompleted {
            // Onboarding owns the launch surface, so recovery never runs here.
            // Release the capture gate's launch reservation before post-window
            // work starts so a first capture over a leftover marker quarantines
            // instead of blocking.
            interruptedCaptureRecoveryDidRun = true
        }

        await localMeetingSyncManager.ensureIdentityHydrated()
        guard !isShuttingDown, !Task.isCancelled else { return }

        launchCoordinator.completePostWindowLaunch(
            wireObserversAndServices: { [weak self] in
                self?.wirePostWindowObserversAndServices()
            },
            runMaintenance: { [weak self] in
                await self?.runDeferredLaunchMaintenance()
            },
            runModelPreparation: { [weak self] in
                await self?.runLaunchModelPreparation()
            },
            runMeetingBootstrap: meetingRecorderManager.map { manager in
                { [weak self] in
                    await self?.runLaunchMeetingBootstrap(
                        manager: manager,
                        orphanedSessionIDs: launchOrphanedMeetingIDs
                    )
                }
            }
        )
    }

    private func wirePostWindowObserversAndServices() {
        observeDefault(.hotMicEnabledChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.analyticsManager.capture("hotmic_toggled", properties: [
                    "enabled": self.settingsManager.hotMicEnabled
                ])
                if self.settingsManager.hotMicEnabled {
                    if Self.shouldDeferHotMicActivationUntilLaunchModelReady(
                        modelIsReady: self.modelRegistry.activeIsReady,
                        onboardingCompleted: self.settingsManager.onboardingCompleted,
                        launchModelPreparationInFlight: self.launchCoordinator.modelPreparationTask != nil
                    ) {
                        return
                    }
                    await self.startHotMic()
                } else {
                    await self.stopHotMic()
                }
            }
        }

        // MCP server
        syncMCPServerState()
        // Once a day: re-register AI apps installed or broken since, and test
        // each connection (drives the light on the title-bar MCP icon).
        mcpManager.startDailyChecks { [weak self] in self?.settingsManager.mcpServerEnabled ?? false }
        observeDefault(.mcpServerEnabledChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncMCPServerState()
            }
        }

        // Local API server
        syncLocalAPIState()
        observeDefault(.localAPIEnabledChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncLocalAPIState()
            }
        }

        // Remote MCP server & tunnel
        syncRemoteMCPState()
        for name: Notification.Name in [.remoteMCPSettingsChanged, .sentryDiagnosticsConfigurationChanged] {
            observeDefault(name) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncRemoteMCPState()
                }
            }
        }

        // Local Offline iPhone P2P Sync server
        localMeetingSyncManager.attachMeetingRecorderManager(meetingRecorderManager)
        syncLocalPhoneSyncState()
        observeDefault(.localPhoneSyncEnabledChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncLocalPhoneSyncState()
            }
        }

        // Ambient context collector
        syncAmbientContextState()
        for name: Notification.Name in [.ambientContextEnabledChanged, .sentryDiagnosticsConfigurationChanged, .contextMetadataEnabledChanged] {
            observeDefault(name) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncAmbientContextState()
                }
            }
        }

        // Meeting recording
        ExternalImporter.fileEarlierImportsOnce(dataStore: dataStore, folders: meetingFolderStore)
        if granolaSyncTask == nil { granolaSyncTask = externalImporter.startGranolaSync() }
        if let manager = meetingRecorderManager {
            wireMeetingRecorder(manager)
            wireMeetingContextDetector()
            syncMeetingDetectionState()
        }

        // Apple Notes backup reconciliation on launch (runs quietly after startup settles)
        if settingsManager.appleNotesSyncEnabled {
            appleNotesSyncManager.scheduleAutoSyncAll(delay: .seconds(3))
        }

        observeDefault(.EKEventStoreChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMeetingCalendarStoreChanged()
            }
        }

        observeDefault(.meetingRecordingEnabledChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleMeetingRecordingEnabledChanged()
            }
        }

        observeDefault(.meetingJoinPromptEnabledChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncMeetingDetectionState()
                if self.settingsManager.meetingRecordingEnabled,
                   self.settingsManager.meetingJoinPromptEnabled {
                    await self.ensureMeetingPromptAuthorization()
                    await self.refreshMeetingDetection()
                } else {
                    self.meetingPromptNotifier.clearPrompt()
                }
                self.syncMeetingCalendarPromptSchedule()
            }
        }

        observeDefault(.meetingCalendarHintsEnabledChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncMeetingDetectionState()
                if self.settingsManager.meetingRecordingEnabled,
                   self.settingsManager.meetingUseCalendarHints {
                    await self.ensureMeetingCalendarAuthorization()
                }
                self.syncMeetingCalendarPromptSchedule()
                await self.refreshMeetingDetection()
            }
        }

        for name: Notification.Name in [.meetingAutoStartEnabledChanged, .meetingAutoStopEnabledChanged] {
            observeDefault(name) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.syncMeetingDetectionState()
                    await self.syncMeetingAutomationSettings()
                }
            }
        }

        // Where a recording meeting shows itself (notch ears or edge tab) can
        // change mid-meeting; only the indicator moves, never the capture.
        for name: Notification.Name in [.meetingIndicatorStyleChanged, .notchHiddenChanged] {
            observeDefault(name) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.applyMeetingIndicatorStyle()
                }
            }
        }

        observeDefault(.meetingTimelineAutoRecordEventIDsChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncMeetingDetectionState()
                await self.refreshMeetingDetection()
            }
        }

        observeDefault(.meetingRefinementDidSave) { [weak self] notification in
            let meetingID = notification.object as? UUID
            Task { @MainActor [weak self] in
                self?.meetingDataVersion &+= 1
                if let meetingID {
                    self?.notifyMemorySourceUpdated(type: .meeting, id: meetingID)
                }
            }
        }
        distributedRefinementObserver = DistributedNotificationCenter.default().addObserver(
            forName: .meetingRefinementDidSave,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let meetingID = (notification.object as? String).flatMap(UUID.init(uuidString:))
            Task { @MainActor [weak self] in
                self?.meetingDataVersion &+= 1
                if let meetingID {
                    self?.notifyMemorySourceUpdated(type: .meeting, id: meetingID)
                }
            }
        }

        observeDefault(.workspaceRoamingSettingsChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.workspaceSyncEngine.markExportNeeded(roamingSettingsChanged: true)
                await self?.workspaceSyncEngine.flushPendingExport()
            }
        }

        audioInputDeviceManager.onSnapshotChanged = { [weak self] in
            self?.refreshAudioInputStatus(rescanHardware: false)
            MicSwitcherPopoverController.shared.refreshOptionsIfExpanded()
        }
        audioInputDeviceManager.onHardwareChange = { [weak self] in
            self?.handleMicrophoneHardwareChange()
        }
        microphoneLidObserver.onChange = { [weak self] in
            self?.audioInputDeviceManager.requestRefresh(hardwareChanged: true)
        }
        microphoneLidObserver.start()
        observeDefault(NSApplication.didBecomeActiveNotification) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshAudioInputStatus()
                self.personAvatarManager.syncContactsAuthorization()
                if self.voiceprintSuggestionService.syncContactsAuthorization() {
                    NotificationCenter.default.post(name: .organizationChanged, object: nil)
                }
            }
        }
    }

    nonisolated static func canUpdateModelWarmingNotchSurface(
        currentState: NotchOverlayState
    ) -> Bool {
        switch currentState {
        case .idle:
            return true
        case .notice(let notice):
            return notice.title == modelWarmingNoticeTitle
        default:
            return false
        }
    }

    nonisolated static func shouldDeferHotMicActivationUntilLaunchModelReady(
        modelIsReady: Bool,
        onboardingCompleted: Bool,
        launchModelPreparationInFlight: Bool
    ) -> Bool {
        !modelIsReady && onboardingCompleted && launchModelPreparationInFlight
    }

    @MainActor
    @discardableResult
    static func executeOnboardedLaunchModelPreparation(
        notchCoordinator: NotchCoordinator,
        isShuttingDown: @escaping @MainActor () -> Bool,
        showWarming: (@MainActor (String?) -> Void)? = nil,
        prepareActive: @escaping @MainActor () async throws -> Void,
        recoverInterruptedCapture: @escaping @MainActor () async -> Bool,
        isActiveModelReady: @escaping @MainActor () -> Bool,
        onError: @escaping @MainActor (Error) -> Void = { _ in },
        failureMessage: @escaping @MainActor (Error) -> String = { _ in "Model failed to load" }
    ) async -> Bool {
        guard !Task.isCancelled, !isShuttingDown() else { return false }
        do {
            if let showWarming, case .idle = notchCoordinator.state {
                showWarming(nil)
            }
            try await prepareActive()
            guard !Task.isCancelled, !isShuttingDown() else { return false }
            let recoveredInterruptedCapture = await recoverInterruptedCapture()
            guard !Task.isCancelled, !isShuttingDown() else { return false }
            if !recoveredInterruptedCapture,
               isActiveModelReady(),
               canUpdateModelWarmingNotchSurface(currentState: notchCoordinator.state) {
                notchCoordinator.showDone("Local model ready", timeout: .seconds(3.5))
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled, !isShuttingDown() else { return false }
            onError(error)
            // Recovery still gets its launch attempt: its history-repair
            // paths work without the model, and skipping it would leave the
            // marker blocking every new capture for the whole session.
            let recoveredInterruptedCapture = await recoverInterruptedCapture()
            guard !Task.isCancelled, !isShuttingDown() else { return false }
            if !recoveredInterruptedCapture,
               canUpdateModelWarmingNotchSurface(currentState: notchCoordinator.state) {
                notchCoordinator.showError(failureMessage(error), subtype: .model)
            }
            return false
        }
    }

    private func runLaunchModelPreparation() async {
        guard !Task.isCancelled, !isShuttingDown else { return }
        if settingsManager.onboardingCompleted {
            let capabilityPrewarmTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, !self.isShuttingDown else { return }
                await AIEngineService.prewarmCapabilityCache(settings: self.settingsManager)
            }
            defer { capabilityPrewarmTask.cancel() }
            let prepared = await Self.executeOnboardedLaunchModelPreparation(
                notchCoordinator: notchCoordinator,
                isShuttingDown: { [weak self] in self?.isShuttingDown ?? true },
                prepareActive: { [weak self] in
                    guard let self else { throw CancellationError() }
                    try await self.modelRegistry.prepareActive(source: .appLaunch, joinInFlight: true)
                },
                recoverInterruptedCapture: { [weak self] in
                    guard let self else { return false }
                    return await self.recoverInterruptedCaptureIfNeeded()
                },
                isActiveModelReady: { [weak self] in
                    self?.modelRegistry.activeIsReady ?? false
                },
                onError: { error in
                    SentryManager.shared.captureException(error, context: ["source": "AppState.launch.prepareActive"])
                },
                failureMessage: { [weak self] error in
                    let failedPhase = self?.modelRegistry.lastFailurePhase
                        ?? (self?.modelRegistry.active?.isDownloaded == false ? .download : .load)
                    return DictationModelDownloadGuidance.preparationFailedMessage(
                        modelName: self?.modelRegistry.active?.displayName,
                        phase: failedPhase,
                        errorMessage: error.localizedDescription
                    )
                }
            )
            guard prepared, !Task.isCancelled, !isShuttingDown else { noteHotMicStartInterruptedByAdmissionLoss(scheduleIfAdmissionReopened: !Task.isCancelled); return }

            await AIEngineService.prewarmAppleDictationIfResolved(settings: settingsManager)
            guard !Task.isCancelled, !isShuttingDown else { return }

            if settingsManager.hotMicEnabled {
                // Let the ready check breathe before hot mic claims the strip.
                try? await Task.sleep(for: .milliseconds(1200))
                guard !Task.isCancelled, !isShuttingDown, settingsManager.hotMicEnabled else { return }
                await restoreHotMicIfModelReadyOrDefer()
            }
        } else {
            // Fresh install: start fetching the ~500 MB speech model now so the
            // early onboarding steps (permissions, trigger key) double as
            // download runway instead of the user staring at a progress bar at
            // the model step. Errors stay silent here — the onboarding model
            // step surfaces downloadError with a retry button.
            let networkIsExpensive = await NetworkPathProbe.currentPathIsExpensive()
            guard !Task.isCancelled, !isShuttingDown else { return }
            switch OnboardingModelPrefetchPolicy.resolve(
                modelIsReady: modelRegistry.activeIsReady,
                modelIsPreparing: modelRegistry.isDownloading,
                networkIsExpensive: networkIsExpensive
            ) {
            case .skip:
                return
            case .deferMetered:
                analyticsManager.capture(
                    OnboardingAnalytics.Event.modelPrefetchDeferredMetered.rawValue,
                    properties: OnboardingAnalytics.properties(
                        context: .preSession(initialStep: "welcome"),
                        additional: ["network_path": "expensive"]
                    )
                )
                return
            case .prepare:
                break
            }
            guard !Task.isCancelled, !isShuttingDown,
                  !modelRegistry.activeIsReady, !modelRegistry.isDownloading else { return }
            do {
                try await modelRegistry.prepareActive(source: .onboardingPrefetch)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, !isShuttingDown else { return }
                SentryManager.shared.captureException(
                    error,
                    context: ["source": "AppState.launch.onboardingModelPrefetch"]
                )
            }
        }
    }

    private func runLaunchMeetingBootstrap(
        manager: MeetingRecorderManager,
        orphanedSessionIDs: Set<UUID>
    ) async {
        guard !Task.isCancelled, !isShuttingDown else { return }
        if settingsManager.meetingRecordingEnabled, settingsManager.meetingJoinPromptEnabled {
            await ensureMeetingPromptAuthorization()
            guard !Task.isCancelled, !isShuttingDown else { return }
        }
        if settingsManager.meetingRecordingEnabled, settingsManager.meetingUseCalendarHints {
            await ensureMeetingCalendarAuthorization()
            guard !Task.isCancelled, !isShuttingDown else { return }
        }
        syncMeetingCalendarPromptSchedule()
        let syncManager = localMeetingSyncManager
        let meetingRecovery = await manager.recoverOrphanedSessions(
            dataStore: dataStore,
            archiveWriter: archiveWriter,
            onlySessionIDs: orphanedSessionIDs,
            serializeMeetingMutation: { meetingID, operation in
                await syncManager.serializeMeetingMutation(for: meetingID, operation)
            },
            meetingSyncGuard: { meetingID, baselineUpdatedAt, baselineSourceDeviceID in
                let hasBlockingTombstone = syncManager.winningMeetingTombstonePredicate(
                    for: meetingID,
                    rowUpdatedAt: baselineUpdatedAt,
                    rowDeletedAt: nil,
                    rowSourceDeviceID: baselineSourceDeviceID
                )
                let initialDeletionEpoch = syncManager.meetingDeletionEpoch(for: meetingID)
                let deletionEpochUnchanged = syncManager.meetingDeletionEpochMatchesPredicate(
                    for: meetingID,
                    expected: initialDeletionEpoch
                )
                let hasSupersedingPendingPeerDeletion = syncManager.pendingPeerDeletionPredicate(
                    for: meetingID,
                    baselineUpdatedAt: baselineUpdatedAt,
                    baselineSourceDeviceID: baselineSourceDeviceID
                )
                return {
                    !hasBlockingTombstone()
                        && deletionEpochUnchanged()
                        && !hasSupersedingPendingPeerDeletion()
                }
            },
            currentDeletionEpoch: { meetingID in
                syncManager.meetingDeletionEpoch(for: meetingID)
            }
        )
        guard !Task.isCancelled, !isShuttingDown else { return }
        await feedManager.reload()
        guard !Task.isCancelled, !isShuttingDown else { return }
        if meetingRecovery.recoveredCount > 0 {
            if let lastRecovered = meetingRecovery.recoveredSessions.last {
                _ = await publishInterruptedMarkerIfStillValid(for: lastRecovered)
            }
            workspaceSyncEngine.markExportNeeded()
            appleNotesSyncManager.scheduleAutoSyncAll()
            let recoveredLabel = meetingRecovery.recoveredCount == 1 ? "meeting" : "meetings"
            notchCoordinator.showNotice(
                NotchOverlayState.Notice(
                    title: "Recovered \(meetingRecovery.recoveredCount) \(recoveredLabel)",
                    detail: "Saved \(meetingRecovery.recoveredWordCount) words to your workspace.",
                    icon: "arrow.counterclockwise"
                ),
                timeout: .seconds(7)
            )
        }
        if InterruptedMeetingMarkerStore.loadValid() != nil, settingsManager.meetingRecordingEnabled {
            await meetingContextDetector.reevaluateDetection()
        }
    }

    @discardableResult
    func publishInterruptedMarkerIfStillValid(
        for recovered: MeetingRecorderManager.RecoveredSessionRecord,
        now: Date = .now,
        defaults: UserDefaults = AppDefaults.suite
    ) async -> Bool {
        guard now.timeIntervalSince(recovered.endedAt) <= InterruptedMeetingMarkerStore.maxAgeSeconds else {
            return false
        }
        let meetingID = recovered.id
        return await localMeetingSyncManager.serializeMeetingMutation(for: meetingID) { @MainActor [weak self] in
            guard let self, !Task.isCancelled, !self.isShuttingDown else {
                return false
            }
            guard !self.localMeetingSyncManager.hasWinningMeetingTombstone(
                for: meetingID,
                overRowUpdatedAt: recovered.syncUpdatedAt ?? recovered.endedAt,
                rowDeletedAt: nil,
                rowSourceDeviceID: recovered.sourceDeviceID
            ) else {
                return false
            }
            if let expectedEpoch = recovered.deletionEpoch,
               self.localMeetingSyncManager.meetingDeletionEpoch(for: meetingID) != expectedEpoch {
                return false
            }
            var descriptor = FetchDescriptor<MeetingEntry>(
                predicate: #Predicate { $0.id == meetingID }
            )
            descriptor.fetchLimit = 1
            let liveEntry: MeetingEntry?
            do {
                liveEntry = try await self.dataStore.fetchInBackgroundChecked(descriptor).first
            } catch {
                return false
            }
            guard !Task.isCancelled, !self.isShuttingDown else {
                return false
            }
            if let expectedEpoch = recovered.deletionEpoch,
               self.localMeetingSyncManager.meetingDeletionEpoch(for: meetingID) != expectedEpoch {
                return false
            }
            guard let live = liveEntry,
                  live.syncDeletedAt == nil,
                  !self.localMeetingSyncManager.hasWinningMeetingTombstone(
                      for: meetingID,
                      overRowUpdatedAt: live.syncUpdatedAt ?? live.endedAt ?? live.startedAt,
                      rowDeletedAt: live.syncDeletedAt,
                      rowSourceDeviceID: live.sourceDeviceID
                  ),
                  live.activeJSONLPath == nil,
                  live.markdownPath == recovered.markdownPath,
                  live.sourceDeviceID == recovered.sourceDeviceID,
                  abs(live.startedAt.timeIntervalSince(recovered.startedAt)) < 0.0005,
                  let liveEndedAt = live.endedAt,
                  abs(liveEndedAt.timeIntervalSince(recovered.endedAt)) < 0.0005 else {
                return false
            }
            switch (live.syncUpdatedAt, recovered.syncUpdatedAt) {
            case (nil, nil):
                break
            case let (lhs?, rhs?):
                guard abs(lhs.timeIntervalSince(rhs)) < 0.0005 else { return false }
            default:
                return false
            }
            let hasPendingDeletion = self.localMeetingSyncManager.pendingPeerDeletionPredicate(
                for: meetingID,
                baselineUpdatedAt: live.syncUpdatedAt ?? liveEndedAt,
                baselineSourceDeviceID: live.sourceDeviceID
            )
            guard !hasPendingDeletion() else {
                return false
            }
            InterruptedMeetingMarkerStore.save(
                meetingID: meetingID,
                endedAt: recovered.endedAt,
                expectedSyncUpdatedAt: recovered.syncUpdatedAt,
                expectedSourceDeviceID: recovered.sourceDeviceID,
                bindRevision: true,
                defaults: defaults
            )
            return true
        }
    }

    func validatedInterruptedMeetingID(
        now: Date = Date(),
        defaults: UserDefaults = AppDefaults.suite
    ) -> UUID? {
        guard let marker = InterruptedMeetingMarkerStore.loadValid(now: now, defaults: defaults) else {
            return nil
        }
        guard let entry = dataStore.meetingEntry(id: marker.meetingID),
              entry.syncDeletedAt == nil else {
            InterruptedMeetingMarkerStore.clearIfMatching(meetingID: marker.meetingID, defaults: defaults)
            return nil
        }
        let rowUpdatedAt = entry.syncUpdatedAt ?? entry.endedAt ?? entry.startedAt
        let hasWinningTombstone = localMeetingSyncManager.hasWinningMeetingTombstone(
            for: marker.meetingID,
            overRowUpdatedAt: rowUpdatedAt,
            rowDeletedAt: entry.syncDeletedAt,
            rowSourceDeviceID: entry.sourceDeviceID
        )
        guard !hasWinningTombstone,
              marker.matches(
                  syncUpdatedAt: entry.syncUpdatedAt,
                  sourceDeviceID: entry.sourceDeviceID,
                  endedAt: entry.endedAt
              ) else {
            InterruptedMeetingMarkerStore.clearIfMatching(meetingID: marker.meetingID, defaults: defaults)
            return nil
        }
        return marker.meetingID
    }

    private func presentMeetingCompanion(
        manager: MeetingRecorderManager,
        detectedMeeting: MeetingContextDetector.DetectedMeeting? = nil,
        onStartDetected: @escaping () -> Void = {},
        onStartNewDetected: (() -> Void)? = nil,
        onStartRoomMode: @escaping () -> Void = {},
        onDismissDetected: @escaping () -> Void = {},
        onClose: (() -> Void)? = nil
    ) {
        meetingScratchpadWindowController.appState = self
        meetingScratchpadWindowController.show(
            state: meetingCompanionState,
            manager: manager,
            notepad: manager.notepad,
            onStop: { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.stopMeetingRecording()
                }
            },
            detectedMeeting: detectedMeeting,
            onStartDetected: onStartDetected,
            onStartNewDetected: onStartNewDetected,
            onStartRoomMode: onStartRoomMode,
            onDismissDetected: onDismissDetected,
            onTogglePause: { [weak self] in
                self?.toggleMeetingPause()
            },
            onAddBookmark: { [weak self] in
                _ = self?.addMeetingBookmark()
            },
            onUpdateTitle: { [weak self, weak manager] newTitle in
                manager?.updateActiveTitle(newTitle)
                let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                self?.meetingCompanionState.title = trimmed.isEmpty ? nil : trimmed
            },
            onSelectTemplate: { [weak manager] templateID in
                manager?.selectTemplate(templateID)
            },
            onOpenSavedMeeting: { [weak self] in
                guard let self, let id = self.lastSavedMeetingID else { return }
                self.openMeetingInWorkspace(id: id)
            },
            microphoneOptions: audioInputDeviceManager.devices,
            selectedMicrophoneUID: settingsManager.meetingUseSelectedMicrophone ? settingsManager.inputDeviceUID : nil,
            onSelectMicrophone: { [weak self] uid in
                Task { @MainActor [weak self] in
                    self?.selectMeetingMicrophone(uid: uid)
                }
            },
            onOpenAudioSettings: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.showPrimaryWindow(selectedTab: .meetingSettings)
                }
            },
            onClose: onClose
        )
    }

    var canRetryLastFailedMeeting: Bool {
        guard lastFailedMeetingRequest != nil else { return false }
        guard !isClearingWorkspace,
              !isSystemSleeping,
              !isShuttingDown,
              !isRecording,
              !isStartingRecording,
              !isFinishingCapture,
              !isRetryingMeeting else {
            return false
        }
        if let manager = meetingRecorderManager,
           manager.isRecording || manager.isStartingSession || manager.isFinalizing {
            return false
        }
        return true
    }

    var hostsMeetingIndicatorInBottomPill: Bool {
        settingsManager.dictationIndicatorStyle == .bottomPill
            && settingsManager.bottomPillLayout == .glass
            && settingsManager.meetingIndicatorStyle.resolved(notchHidden: settingsManager.notchHidden) == .screenEdge
    }

    var hostsDetectedMeetingInGlassCircle: Bool {
        hostsMeetingIndicatorInBottomPill && settingsManager.glassCircleEnabled
    }

    func acceptDetectedMeetingFromIndicator() {
        if let start = meetingScratchpadWindowController.pendingStartDetected {
            start()
            return
        }
        if let detected = currentDetectedMeeting {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.startMeetingRecording(
                    detectedApp: detected.app,
                    lifecycleMeeting: detected,
                    recordingOriginOverride: .promptAccepted,
                    startOrigin: .prompt
                )
            }
        }
    }

    func dismissDetectedMeetingFromIndicator() {
        dismissMeetingErrorOrPrompt()
    }

    func selectMeetingMicrophone(uid: String?) {
        if let uid {
            settingsManager.meetingUseSelectedMicrophone = true
            settingsManager.inputDeviceUID = uid
        } else {
            settingsManager.meetingUseSelectedMicrophone = false
        }
        didChangeInputSelection()

        if let manager = meetingRecorderManager,
           manager.isRecording || manager.isStartingSession {
            manager.switchMicrophoneInput(to: uid)
            if meetingCompanionState.audioHealthSubtype == .microphone {
                meetingCompanionState.updateAudioHealth(nil)
            }
        } else if meetingCompanionState.phase == .error, canRetryLastFailedMeeting {
            Task { @MainActor [weak self] in
                await self?.retryLastFailedMeeting()
            }
        }
    }

    func openActiveMeetingInMainWindow() {
        if let id = meetingRecorderManager?.activeSession?.id
            ?? activeProcessingMeetingID
            ?? lastSavedMeetingID {
            openMeetingInWorkspace(id: id, activate: true)
        } else {
            showPrimaryWindow(selectedTab: .meetings)
        }
    }

    func showMeetingFloatingNotes(activate: Bool = true) {
        guard let manager = meetingRecorderManager,
              manager.isRecording || manager.isFinalizing
        else { return }
        meetingFloatingNotesController.show(appState: self, manager: manager, activate: activate)
    }

    func hideMeetingFloatingNotes() {
        meetingFloatingNotesController.hide()
    }

    func toggleMeetingFloatingNotes() {
        if meetingFloatingNotesController.isVisible && !meetingFloatingNotesController.isOccluded {
            hideMeetingFloatingNotes()
        } else {
            showMeetingFloatingNotes()
        }
    }

    func cancelPendingMeetingSavedDismissal() {
        meetingSavedDismissTask?.cancel()
        meetingSavedDismissTask = nil
    }

    func presentMeetingSavedFeedback(wordCount: Int) {
        scheduleMeetingSavedDismissal(delayMs: 2_400)
        meetingCompanionState.markSaved(wordCount: wordCount)
    }

    func pauseMeetingSavedDismissal() {
        guard meetingCompanionState.phase == .saved else { return }
        cancelPendingMeetingSavedDismissal()
    }

    func resumeMeetingSavedDismissal() {
        guard meetingCompanionState.phase == .saved, meetingSavedDismissTask == nil else { return }
        scheduleMeetingSavedDismissal(delayMs: 1_200)
    }

    func dismissMeetingSavedFeedback() {
        cancelPendingMeetingSavedDismissal()
        lastSavedMeetingAutoOpened = false
        if meetingCompanionState.phase == .saved {
            meetingCompanionState.hide()
        }
    }

    private func scheduleMeetingSavedDismissal(delayMs: Int) {
        cancelPendingMeetingSavedDismissal()
        meetingSavedDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled else { return }
            self.meetingSavedDismissTask = nil
            if self.meetingCompanionState.phase == .saved {
                self.lastSavedMeetingAutoOpened = false
                self.meetingCompanionState.hide()
            }
        }
    }

    func retryLastFailedMeeting() async {
        guard canRetryLastFailedMeeting, let request = lastFailedMeetingRequest else { return }
        isRetryingMeeting = true
        defer { isRetryingMeeting = false }
        lastFailedMeetingRequest = nil
        notchCoordinator.dismissErrorImmediately()
        await startMeetingRecording(
            detectedApp: request.detectedApp,
            lifecycleMeeting: request.lifecycleMeeting,
            suggestedTitle: request.suggestedTitle,
            captureContext: request.captureContext,
            recordingOriginOverride: request.recordingOriginOverride,
            startOrigin: request.startOrigin,
            captureModeOverride: request.captureModeOverride,
            prepEntryID: request.prepEntryID,
            selectedTemplateID: request.selectedTemplateID,
            allowAutoContinuation: request.allowAutoContinuation,
            continuationSeed: request.continuationSeed
        )
    }

    func dismissMeetingErrorOrPrompt() {
        switch meetingCompanionState.phase {
        case .detecting:
            meetingScratchpadWindowController.pendingDismissDetected?()
            meetingScratchpadWindowController.close()
        case .saved:
            dismissMeetingSavedFeedback()
        case .error:
            lastFailedMeetingRequest = nil
            activeMeetingStartRequest = nil
            meetingCompanionState.hide()
            meetingScratchpadWindowController.close()
            if case .error = notchCoordinator.state {
                notchCoordinator.dismissErrorImmediately()
            }
        default:
            if meetingCompanionState.audioHealthMessage != nil {
                meetingCompanionState.updateAudioHealth(nil)
            }
        }
    }

    /// Recovery may keep a marker across launches only this many times before
    /// the capture is quarantined; an unrecoverable file must not turn into a
    /// dictation hotkey that errors forever.
    private static let maxInterruptedCaptureRecoveryAttempts = 3

    /// Runs launch recovery once at a time: a caller arriving while a run
    /// is in flight joins it instead of starting a second one.
    @discardableResult
    private func recoverInterruptedCaptureIfNeeded() async -> Bool {
        if let existing = activeInterruptedCaptureRecoveryTask {
            return await existing.task.value
        }
        // No new run once Clear Workspace or shutdown has begun. A clear may
        // roll back, so the capture gate retries what it skipped.
        if isClearingWorkspace {
            if !interruptedCaptureRecoveryDidRun {
                interruptedCaptureRecoveryInterruptedByClear = true
            }
            return false
        }
        guard !isShuttingDown else { return false }
        let runID = UUID()
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            return await self.performInterruptedCaptureRecovery()
        }
        activeInterruptedCaptureRecoveryTask = (runID, task)
        let result = await task.value
        if activeInterruptedCaptureRecoveryTask?.id == runID {
            activeInterruptedCaptureRecoveryTask = nil
        }
        return result
    }

    private func performInterruptedCaptureRecovery() async -> Bool {
        // Clear Workspace (or shutdown) can start while this runs: from then
        // on nothing is saved, copied or shown, and the run does not count.
        let startingWorkspaceClearCount = workspaceClearCount
        var abortedByLifecycle = false
        let recoveryAbortedByLifecycle: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return true }
            return self.isClearingWorkspace || self.isShuttingDown
                || self.workspaceClearCount != startingWorkspaceClearCount
                || Task.isCancelled
        }
        func abortForLifecycle() -> Bool {
            abortedByLifecycle = true
            if case .processing = notchCoordinator.state {
                notchCoordinator.setState(.idle)
            }
            return false
        }
        // A run that waited for the account to be known has not had its
        // chance yet: the capture gate must not treat it as finished.
        var deferredForUnknownOwner = false
        defer {
            if abortedByLifecycle {
                if !isShuttingDown, !interruptedCaptureRecoveryDidRun {
                    interruptedCaptureRecoveryInterruptedByClear = true
                }
            } else {
                interruptedCaptureRecoveryInterruptedByClear = false
                interruptedCaptureRecoveryDeferredForUnknownOwner = deferredForUnknownOwner
                if !deferredForUnknownOwner { interruptedCaptureRecoveryDidRun = true }
            }
        }
        if recoveryAbortedByLifecycle() { return abortForLifecycle() }
        // Queued discards retry every launch, with or without a marker.
        await drainPendingDiscards(isLifecycleAborted: recoveryAbortedByLifecycle)
        if recoveryAbortedByLifecycle() { return abortForLifecycle() }
        // Launch found nothing interrupted: any marker now belongs to a live
        // capture, never to recovery.
        if launchInterruptedCaptureTarget == .none {
            return false
        }
        let loadResult = await recoveryStore.loadActiveCaptureResult()
        if recoveryAbortedByLifecycle() { return abortForLifecycle() }
        let recovery: ActiveCaptureRecovery
        switch loadResult {
        case .missing:
            if launchInterruptedCaptureTarget != .unreserved {
                launchInterruptedCaptureTarget = .none
            }
            hasUnreadableActiveCaptureRecovery = false
            return false
        case .loaded(let loadedRecovery):
            guard !isRecording, !isStartingRecording, !isFinishingCapture else { return false }
            switch launchInterruptedCaptureTarget {
            case .none:
                return false
            case .marker(let expectedID):
                // Only the marker launch reserved; a newer one is live.
                guard loadedRecovery.id == expectedID else { return false }
            case .unreadable, .unreserved:
                guard retryableDictationCapture?.captureRecoveryID != loadedRecovery.id else { return false }
            }
            hasUnreadableActiveCaptureRecovery = false
            recovery = loadedRecovery
        case .unreadable:
            switch launchInterruptedCaptureTarget {
            case .marker(let expectedID):
                guard activeCaptureRecoveryID == expectedID,
                      !isRecording, !isStartingRecording, !isFinishingCapture else { return false }
            case .unreserved:
                guard !isRecording, !isStartingRecording, !isFinishingCapture else { return false }
            case .unreadable, .none:
                break
            }
            hasUnreadableActiveCaptureRecovery = true
            // A corrupt marker will never become readable; preserve its bytes
            // and any leftover capture audio aside instead of blocking new
            // captures until the user clears workspace data.
            let unreadableResolution = await quarantinePendingActiveCapture(
                reason: "unreadable_marker",
                kind: nil,
                isLifecycleAborted: recoveryAbortedByLifecycle
            )
            if recoveryAbortedByLifecycle() { return abortForLifecycle() }
            if unreadableResolution != .failed, launchInterruptedCaptureTarget != .unreserved {
                launchInterruptedCaptureTarget = .none
            }
            switch unreadableResolution {
            case .quarantined:
                notchCoordinator.showNotice(
                    NotchOverlayState.Notice(
                        title: "Interrupted recording set aside",
                        detail: "Its recovery data could not be read. Any audio was preserved in Application Support › Resonant › recovery › unrecovered.",
                        icon: "exclamationmark.arrow.triangle.2.circlepath"
                    ),
                    timeout: .seconds(7)
                )
                return true
            case .released:
                return false
            case .failed:
                notchCoordinator.showNotice(
                    NotchOverlayState.Notice(
                        title: "Recovery metadata needs attention",
                        detail: "Resonant preserved the recording because its recovery marker could not be read.",
                        icon: "exclamationmark.arrow.triangle.2.circlepath"
                    ),
                    timeout: .seconds(7)
                )
                return true
            }
        }
        activeCaptureRecoveryID = recovery.id
        let audioURL = recovery.audioURL

        if recovery.pendingDisposition != .discard, recovery.ownerSessionID != nil {
            // An owned capture can only be judged against the restored
            // session. Restore it first if launch has not yet.
            if authManager.activeSessionID == nil, !authManager.hasResolvedPersistedSession {
                await authManager.resume()
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
            }
            // Signed out only because the Keychain has not answered yet:
            // neither publish nor discard until the session is known.
            if !capturedOwnerAuthStateIsKnown {
                deferredForUnknownOwner = true
                notchCoordinator.showNotice(
                    NotchOverlayState.Notice(
                        title: "Recovery still pending",
                        detail: "Resonant will finish recovering the interrupted recording once your account is available.",
                        icon: "exclamationmark.arrow.triangle.2.circlepath"
                    ),
                    timeout: .seconds(7)
                )
                return true
            }
        }
        let ownerSuperseded = Self.isAuthSessionSuperseded(
            startingSessionID: recovery.ownerSessionID,
            currentSessionID: authManager.activeSessionID
        )

        // Cancellation that raced an insert is itself a durable transaction,
        // and a capture whose account left must never be saved, replayed or
        // set aside under another one. Finish the rollback (row and mirrors)
        // before any repair, replay or quarantine; remove the sole source
        // only after delete evidence.
        if recovery.pendingDisposition == .discard || ownerSuperseded {
            let discarded = await completeCaptureDiscard(
                recovery,
                clearActiveMarker: true,
                isLifecycleAborted: recoveryAbortedByLifecycle
            )
            if recoveryAbortedByLifecycle() { return abortForLifecycle() }
            guard discarded else {
                notchCoordinator.showNotice(
                    NotchOverlayState.Notice(
                        title: "Cancellation cleanup pending",
                        detail: "The recording is safe; Resonant will retry the cancelled-entry cleanup next launch.",
                        icon: "exclamationmark.arrow.triangle.2.circlepath"
                    ),
                    timeout: .seconds(7)
                )
                return true
            }
            return false
        }

        if (recovery.recoveryAttempts ?? 0) >= Self.maxInterruptedCaptureRecoveryAttempts {
            let exhaustedResolution = await quarantinePendingActiveCapture(
                reason: "attempts_exhausted",
                kind: recovery.kind,
                isLifecycleAborted: recoveryAbortedByLifecycle
            )
            if recoveryAbortedByLifecycle() { return abortForLifecycle() }
            switch exhaustedResolution {
            case .quarantined:
                notchCoordinator.showNotice(
                    NotchOverlayState.Notice(
                        title: "Interrupted recording set aside",
                        detail: "It could not be recovered after several restarts. The audio is preserved in Application Support › Resonant › recovery › unrecovered.",
                        icon: "exclamationmark.arrow.triangle.2.circlepath"
                    ),
                    timeout: .seconds(7)
                )
                return true
            case .released:
                return false
            case .failed:
                // Quarantine could not secure the files — recovery below is
                // the safest remaining option.
                break
            }
        }

        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            await clearOwnedActiveCapture(id: recovery.id, isLifecycleAborted: recoveryAbortedByLifecycle)
            if recoveryAbortedByLifecycle() { return abortForLifecycle() }
            return false
        }

        // Every await below can outlive the owner's session; each one is
        // followed by this check before anything else is written for it.
        func recoveryOwnerSuperseded() -> Bool {
            Self.isAuthSessionSuperseded(
                startingSessionID: recovery.ownerSessionID,
                currentSessionID: authManager.activeSessionID
            )
        }
        /// Discards the capture after its owner left mid-recovery. Returns
        /// true (marker kept) when the cleanup could not finish.
        func discardRecoveryForSupersededOwner() async -> Bool {
            if case .processing = notchCoordinator.state {
                notchCoordinator.setState(.idle)
            }
            let latest: ActiveCaptureRecovery
            let currentResult = await recoveryStore.loadActiveCaptureResult()
            if recoveryAbortedByLifecycle() { return abortForLifecycle() }
            if case .loaded(let current) = currentResult, current.id == recovery.id {
                // The marker may name the entry now.
                latest = current
            } else {
                latest = recovery
            }
            let discarded = await completeCaptureDiscard(
                latest,
                clearActiveMarker: true,
                isLifecycleAborted: recoveryAbortedByLifecycle
            )
            if recoveryAbortedByLifecycle() { return abortForLifecycle() }
            return !discarded
        }

        if recovery.kind == .memo, let pendingEntryID = recovery.pendingEntryID {
            var descriptor = FetchDescriptor<MemoEntry>(
                predicate: #Predicate { $0.id == pendingEntryID }
            )
            descriptor.fetchLimit = 1
            let existingMemo: MemoEntry?
            do {
                existingMemo = try dataStore.fetchForRecovery(descriptor).first
            } catch {
                notchCoordinator.showNotice(
                    NotchOverlayState.Notice(
                        title: "Recovery still pending",
                        detail: "Resonant could not verify memo history yet; no recording was removed.",
                        icon: "exclamationmark.arrow.triangle.2.circlepath"
                    ),
                    timeout: .seconds(7)
                )
                return true
            }
            if let existingMemo {
                let shouldPersistAudio = recovery.shouldPersistAudio == true
                let requiresAudioRepair = shouldPersistAudio
                    && memoManager.audioURL(for: existingMemo) == nil
                if requiresAudioRepair {
                    let memoID = existingMemo.id
                    let memoSupportRoot = memoManager.supportRoot
                    let repairedPath = await Task.detached(priority: .utility) {
                        MemoManager.persistAudioOffMain(
                            from: audioURL,
                            memoID: memoID,
                            removeSourceAfterCopy: false,
                            supportRoot: memoSupportRoot
                        )
                    }.value
                    if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                    if recoveryOwnerSuperseded() {
                        return await discardRecoveryForSupersededOwner()
                    }
                    guard let repairedPath else {
                        notchCoordinator.showNotice(
                            NotchOverlayState.Notice(
                                title: "Recovery still pending",
                                detail: "Your memo text is safe; the audio copy will be retried next launch.",
                                icon: "exclamationmark.arrow.triangle.2.circlepath"
                            ),
                            timeout: .seconds(7)
                        )
                        return true
                    }
                    existingMemo.audioPath = repairedPath
                    guard dataStore.saveChanges() else {
                        return true
                    }
                }
                _ = await archiveWriter.writeMemo(memo: existingMemo)
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                if recoveryOwnerSuperseded() {
                    return await discardRecoveryForSupersededOwner()
                }
                let wroteMemoEvent = await activityStreamWriter.writeMemoEvent(memo: existingMemo)
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                if recoveryOwnerSuperseded() {
                    return await discardRecoveryForSupersededOwner()
                }
                guard wroteMemoEvent else {
                    return true
                }
                workspaceSyncEngine.markExportNeeded()
                await clearOwnedActiveCapture(id: recovery.id, isLifecycleAborted: recoveryAbortedByLifecycle)
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                cleanupTemporaryRecording(at: audioURL)
                return false
            }
        }

        // A crash can land after the SwiftData row commits but before the
        // capture marker is removed. Reuse the intended entry ID to avoid
        // retranscribing/duplicating a durable dictation, and repair a pending
        // audio archive copy in place when necessary.
        if recovery.kind == .dictation, let pendingEntryID = recovery.pendingEntryID {
            var descriptor = FetchDescriptor<DictationEntry>(
                predicate: #Predicate { $0.id == pendingEntryID }
            )
            descriptor.fetchLimit = 1
            let existingEntry: DictationEntry?
            do {
                existingEntry = try dataStore.fetchForRecovery(descriptor).first
            } catch {
                notchCoordinator.showNotice(
                    NotchOverlayState.Notice(
                        title: "Recovery still pending",
                        detail: "Resonant could not verify dictation history yet; no recording was removed.",
                        icon: "exclamationmark.arrow.triangle.2.circlepath"
                    ),
                    timeout: .seconds(7)
                )
                return true
            }
            if let existingEntry {
                let requiresAudioRepair = recovery.shouldPersistAudio == true
                    && !persistedAudioExists(at: existingEntry.audioPath)
                if requiresAudioRepair {
                    let archiveResult = await archiveWriter.writeDictation(
                        entry: existingEntry,
                        rawTranscript: existingEntry.rawTranscript,
                        deliveredText: existingEntry.deliveredText,
                        recordingURL: audioURL
                    )
                    if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                    if recoveryOwnerSuperseded() {
                        return await discardRecoveryForSupersededOwner()
                    }
                    let updated = dataStore.saveChanges()
                    guard archiveResult.didCopyRecordingToArchive && updated else {
                        notchCoordinator.showNotice(
                            NotchOverlayState.Notice(
                                title: "Recovery still pending",
                                detail: "Your dictation text is safe; the audio copy will be retried next launch.",
                                icon: "exclamationmark.arrow.triangle.2.circlepath"
                            ),
                            timeout: .seconds(7)
                        )
                        return true
                    }
                }
                let wroteDictationEvent = await activityStreamWriter.writeRecoveredDictationEvent(
                    entry: existingEntry,
                    includeContextMetadata: settingsManager.contextMetadataEnabled
                )
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                if recoveryOwnerSuperseded() {
                    return await discardRecoveryForSupersededOwner()
                }
                guard wroteDictationEvent else {
                    return true
                }
                scheduleJournalGeneration(for: existingEntry.date, ownerSessionID: recovery.ownerSessionID)
                workspaceSyncEngine.markExportNeeded()
                await clearOwnedActiveCapture(id: recovery.id, isLifecycleAborted: recoveryAbortedByLifecycle)
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                cleanupTemporaryRecording(at: audioURL)
                return false
            }
        }

        // Tests transcribe without an on-device model.
        let transcribeOverride = transcribeInterruptedCaptureOverrideForTesting
        let activeTranscriber = transcribeOverride == nil ? modelRegistry.active : nil
        if let activeTranscriber {
            modelRegistry.retainForUse(activeTranscriber)
        }
        defer {
            if let activeTranscriber {
                modelRegistry.releaseAfterUse(activeTranscriber)
            }
        }

        let activeTranscriberDownloaded: Bool
        if transcribeOverride != nil {
            activeTranscriberDownloaded = true
        } else if let activeTranscriber {
            activeTranscriberDownloaded = await Task.detached(priority: .userInitiated) {
                activeTranscriber.isDownloaded
            }.value
            if recoveryAbortedByLifecycle() { return abortForLifecycle() }
            if recoveryOwnerSuperseded() { return await discardRecoveryForSupersededOwner() }
        } else {
            activeTranscriberDownloaded = false
        }
        guard activeTranscriberDownloaded else {
            notchCoordinator.showNotice(
                NotchOverlayState.Notice(
                    title: "Recovery pending",
                    detail: "An interrupted recording was found, but the local model is not ready yet.",
                    icon: "arrow.counterclockwise"
                ),
                timeout: .seconds(7)
            )
            return true
        }

        // Only a transcription attempt by a loaded model counts against the
        // give-up cap. Launches where the model itself is missing or broken
        // must not retire a recoverable capture.
        if activeTranscriber != nil, modelRegistry.activeIsReady {
            _ = await recoveryStore.noteRecoveryAttempt(id: recovery.id)
            if recoveryAbortedByLifecycle() { return abortForLifecycle() }
        }

        let label = recovery.kind == .memo ? "memo" : "dictation"
        notchCoordinator.setState(.processing(progress: 0, stage: "Recovering \(label)..."))

        do {
            await recordUnsupportedVocabularyBoostAdapterAttemptIfNeeded()
            if recoveryAbortedByLifecycle() { return abortForLifecycle() }
            let language = settingsManager.transcriptionLanguage
            let rawText: String
            if let transcribeOverride {
                rawText = try await transcribeOverride(recovery)
            } else if let activeTranscriber {
                rawText = try await activeTranscriber.transcribe(audioURL: audioURL, language: language)
            } else {
                return true
            }
            if recoveryAbortedByLifecycle() { return abortForLifecycle() }
            var text = await postProcessor.process(rawText, language: language)
            if recoveryAbortedByLifecycle() { return abortForLifecycle() }
            text = await wordBoundaryCheckedText(text, source: rawText).text
            if recoveryAbortedByLifecycle() { return abortForLifecycle() }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedRawText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty, !normalizedRawText.isEmpty {
                // Post-processing must never erase the only recovered evidence.
                text = normalizedRawText
            }

            // The owner's account left while the recording was transcribed:
            // nothing is saved for it; discard instead.
            if recoveryOwnerSuperseded() {
                return await discardRecoveryForSupersededOwner()
            }

            guard !text.isEmpty else {
                // A marker with an intended entry ID proves the original
                // pipeline had non-empty text and began persistence. Never let
                // one model-dependent empty replay destroy that transaction.
                let confirmedSilent: Bool
                if recovery.pendingEntryID != nil {
                    confirmedSilent = false
                } else {
                    let analyzedDiagnostics = await Task.detached(priority: .utility) { () -> DictationAudioAnalyzer.Diagnostics? in
                        do {
                            return try DictationAudioAnalyzer.preTranscriptionGateDiagnostics(audioURL: audioURL)
                        } catch {
                            return nil
                        }
                    }.value
                    if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                    if recoveryOwnerSuperseded() { return await discardRecoveryForSupersededOwner() }
                    if let diagnostics = analyzedDiagnostics {
                        confirmedSilent = DictationAudioAnalyzer.shouldRejectBeforeTranscription(diagnostics)
                    } else {
                        confirmedSilent = false
                    }
                }

                if confirmedSilent {
                    // Deletes the audio, then the marker (unless a clear began).
                    await clearOwnedActiveCapture(id: recovery.id, isLifecycleAborted: recoveryAbortedByLifecycle)
                    if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                    notchCoordinator.showNotice(
                        NotchOverlayState.Notice(
                            title: "Interrupted recording cleared",
                            detail: "Audio analysis confirmed that the capture contained no speech.",
                            icon: "waveform"
                        ),
                        timeout: .seconds(6)
                    )
                } else {
                    notchCoordinator.showNotice(
                        NotchOverlayState.Notice(
                            title: "Recovery still pending",
                            detail: "No words were recovered this time, so the original recording was preserved.",
                            icon: "exclamationmark.arrow.triangle.2.circlepath"
                        ),
                        timeout: .seconds(7)
                    )
                }
                return true
            }

            let captureDiagnostics = await Task.detached(priority: .utility) { () -> DictationCaptureDiagnostics? in
                do {
                    return try TranscriberAudioSupport.captureDiagnostics(from: audioURL)
                } catch {
                    return nil
                }
            }.value
            if recoveryAbortedByLifecycle() { return abortForLifecycle() }
            if recoveryOwnerSuperseded() { return await discardRecoveryForSupersededOwner() }
            let duration = captureDiagnostics?.duration ?? recovery.elapsedDuration

            switch recovery.kind {
            case .memo:
                let memoID = recovery.pendingEntryID ?? UUID()
                let memoDate = recovery.pendingEntryDate ?? recovery.startedAt
                let shouldPersistAudio = recovery.shouldPersistAudio
                    ?? settingsManager.saveAudioEnabled
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                let memoPrepared = await prepareOwnedActiveCaptureForPersistence(
                    id: recovery.id,
                    entryID: memoID,
                    entryDate: memoDate,
                    shouldPersistAudio: shouldPersistAudio,
                    isLifecycleAborted: recoveryAbortedByLifecycle
                )
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                guard memoPrepared else {
                    return true
                }
                if recoveryOwnerSuperseded() {
                    return await discardRecoveryForSupersededOwner()
                }
                let saveResult = await memoManager.save(
                    id: memoID,
                    date: memoDate,
                    text: text,
                    duration: duration,
                    recordingURL: audioURL,
                    shouldPersistAudio: shouldPersistAudio,
                    shouldAbortBeforeCommit: { [weak self] in
                        guard let self else { return true }
                        return recoveryAbortedByLifecycle() || Self.isAuthSessionSuperseded(
                            startingSessionID: recovery.ownerSessionID,
                            currentSessionID: self.authManager.activeSessionID
                        )
                    }
                )
                let memo = saveResult.memo
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                guard !recoveryOwnerSuperseded() else {
                    return await discardRecoveryForSupersededOwner()
                }
                _ = await archiveWriter.writeMemo(memo: memo)
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                let coreCommitted = saveResult.dataStoreCommitted
                    && saveResult.didPersistRequestedAudio
                let activityCommitted: Bool
                if coreCommitted {
                    activityCommitted = await activityStreamWriter.writeMemoEvent(memo: memo)
                } else {
                    activityCommitted = false
                }
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                guard !recoveryOwnerSuperseded() else {
                    return await discardRecoveryForSupersededOwner()
                }
                guard coreCommitted, activityCommitted else {
                    notchCoordinator.showNotice(
                        NotchOverlayState.Notice(
                            title: "Recovery still pending",
                            detail: "The memo recording is safe, but Resonant could not finish saving it yet.",
                            icon: "exclamationmark.arrow.triangle.2.circlepath"
                        ),
                        timeout: .seconds(7)
                    )
                    return true
                }
                feedManager.record(memo)
                workspaceSyncEngine.markExportNeeded()
                await clearOwnedActiveCapture(id: recovery.id, isLifecycleAborted: recoveryAbortedByLifecycle)
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                cleanupTemporaryRecording(at: audioURL)
                selectedSettingsTab = .home
                selectedFeedItemID = memo.id
                analyticsManager.capture("interrupted_capture_recovered", properties: [
                    "kind": recovery.kind.rawValue,
                    "word_count": text.split(separator: " ").count
                ])
                notchCoordinator.showNotice(
                    NotchOverlayState.Notice(
                        title: "Recovered memo saved",
                        detail: "Saved \(text.split(separator: " ").count) words to your workspace.",
                        icon: "arrow.counterclockwise"
                    ),
                    timeout: .seconds(7)
                )
            case .dictation:
                let entryID = recovery.pendingEntryID ?? UUID()
                let entryDate = recovery.pendingEntryDate ?? recovery.startedAt
                let result = TranscriptionResult(
                    text: text,
                    rawTranscript: rawText,
                    duration: duration,
                    captureDiagnostics: captureDiagnostics,
                    recordingURL: audioURL,
                    selectedText: nil,
                    selectedRange: nil,
                    targetApp: recovery.targetAppName,
                    targetBundleId: recovery.targetBundleId,
                    windowTitle: recovery.windowTitle,
                    browserURL: recovery.browserURL,
                    codeFileName: nil,
                    slackRecipient: nil,
                    focusedFieldContent: nil,
                    visibleTextSnippets: nil
                )
                let shouldPersistAudio = recovery.shouldPersistAudio
                    ?? settingsManager.saveAudioEnabled
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                let dictationPrepared = await prepareOwnedActiveCaptureForPersistence(
                    id: recovery.id,
                    entryID: entryID,
                    entryDate: entryDate,
                    shouldPersistAudio: shouldPersistAudio,
                    isLifecycleAborted: recoveryAbortedByLifecycle
                )
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                guard dictationPrepared else {
                    return true
                }
                if recoveryOwnerSuperseded() {
                    return await discardRecoveryForSupersededOwner()
                }
                // Copied only once the save is under way for this account.
                let copiedToClipboard = pasteManager.copy(text: text)
                let entry = DictationEntry.make(
                    id: entryID,
                    text: text,
                    context: result.capturedContext,
                    wordCount: text.split(separator: " ").count,
                    duration: duration,
                    mode: .dictation,
                    date: entryDate,
                    rawTranscript: rawText == text ? nil : rawText,
                    autoPasted: false,
                    copiedToClipboard: copiedToClipboard,
                    autoSent: false
                )
                let committed = await persistCompletedDictation(
                    entry: entry,
                    result: result,
                    resolvedText: text,
                    deliveredText: nil,
                    autoPasted: false,
                    autoSent: false,
                    copiedToClipboard: copiedToClipboard,
                    includeContextMetadata: settingsManager.contextMetadataEnabled,
                    shouldPersistAudio: shouldPersistAudio,
                    authSessionGuard: .requireSession(recovery.ownerSessionID),
                    ownerSessionID: recovery.ownerSessionID,
                    captureRecoveryID: recovery.id,
                    isLifecycleAborted: recoveryAbortedByLifecycle
                ).committed
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                guard !recoveryOwnerSuperseded() else {
                    return await discardRecoveryForSupersededOwner()
                }
                guard committed else {
                    notchCoordinator.showNotice(
                        NotchOverlayState.Notice(
                            title: "Recovery still pending",
                            detail: "The recording is safe, but Resonant could not finish saving it yet.",
                            icon: "exclamationmark.arrow.triangle.2.circlepath"
                        ),
                        timeout: .seconds(7)
                    )
                    return true
                }
                await clearOwnedActiveCapture(id: recovery.id, isLifecycleAborted: recoveryAbortedByLifecycle)
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                selectedSettingsTab = .home
                selectedFeedItemID = entry.id
                analyticsManager.capture("interrupted_capture_recovered", properties: [
                    "kind": recovery.kind.rawValue,
                    "copied_to_clipboard": copiedToClipboard,
                    "word_count": entry.wordCount
                ])
                notchCoordinator.showNotice(
                    NotchOverlayState.Notice(
                        title: "Recovered dictation",
                        detail: copiedToClipboard
                            ? "Copied to clipboard and saved \(entry.wordCount) words to your workspace."
                            : "Saved \(entry.wordCount) words to your workspace.",
                        icon: "arrow.counterclockwise"
                    ),
                    timeout: .seconds(7)
                )
            }

            return true
        } catch {
            // Cancelled by Clear Workspace or shutdown: not a failure.
            if recoveryAbortedByLifecycle() { return abortForLifecycle() }
            if TranscriberAudioSupport.isUnrecoverableEmptyAudioError(error),
               recovery.pendingEntryID == nil {
                let confirmedEmpty = await Task.detached(priority: .utility) {
                    TranscriberAudioSupport.audioFileContainsNoUsableSpeechSamples(at: audioURL)
                }.value
                if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                if Self.isAuthSessionSuperseded(
                    startingSessionID: recovery.ownerSessionID,
                    currentSessionID: authManager.activeSessionID
                ) {
                    if case .processing = notchCoordinator.state {
                        notchCoordinator.setState(.idle)
                    }
                    let discarded = await completeCaptureDiscard(
                        recovery,
                        clearActiveMarker: true,
                        isLifecycleAborted: recoveryAbortedByLifecycle
                    )
                    if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                    return !discarded
                }
                if confirmedEmpty {
                    let cleared = await clearOwnedActiveCapture(
                        id: recovery.id,
                        isLifecycleAborted: recoveryAbortedByLifecycle
                    )
                    if recoveryAbortedByLifecycle() { return abortForLifecycle() }
                    if cleared {
                        notchCoordinator.showNotice(
                            NotchOverlayState.Notice(
                                title: "Interrupted recording cleared",
                                detail: "The interrupted capture contained no usable audio.",
                                icon: "waveform"
                            ),
                            timeout: .seconds(6)
                        )
                    } else {
                        Self.log.warning("Confirmed-empty interrupted capture could not be cleared; will retry next launch")
                        notchCoordinator.showNotice(
                            NotchOverlayState.Notice(
                                title: "Could not clear interrupted \(label)",
                                detail: "The empty capture will be cleaned up on the next launch.",
                                icon: "exclamationmark.arrow.triangle.2.circlepath"
                            ),
                            timeout: .seconds(6)
                        )
                    }
                    return true
                }
            }
            SentryManager.shared.captureException(error, context: ["source": "AppState.recoverInterruptedCaptureIfNeeded"])
            analyticsManager.capture("interrupted_capture_recovery_failed", properties: [
                "kind": recovery.kind.rawValue,
                "error_type": analyticsErrorType(error)
            ])
            // Transcriber/model failures can be transient. Preserve the sole
            // source audio and marker rather than turning one bad launch into
            // permanent data loss.
            notchCoordinator.showNotice(
                NotchOverlayState.Notice(
                    title: "Could not recover interrupted \(label)",
                    detail: "The recording is still safe and recovery will retry next launch.",
                    icon: "exclamationmark.arrow.triangle.2.circlepath"
                ),
                timeout: .seconds(7)
            )
            return true
        }
    }

    private func reserveInterruptedCaptureIfPresent() async {
        switch await recoveryStore.loadActiveCaptureResult() {
        case .missing:
            launchInterruptedCaptureTarget = .none
            hasUnreadableActiveCaptureRecovery = false
            await recoveryStore.purgeOrphanedCaptureFiles(keepingAudioPath: nil)
        case .loaded(let recovery):
            launchInterruptedCaptureTarget = .marker(recovery.id)
            hasUnreadableActiveCaptureRecovery = false
            activeCaptureRecoveryID = recovery.id
            await recoveryStore.purgeOrphanedCaptureFiles(
                keepingAudioPath: recovery.audioPath
            )
        case .unreadable:
            // The unreadable marker may still be the only link to a valid CAF.
            // Do not purge or admit a new capture until the user explicitly
            // clears workspace data or the marker becomes readable.
            launchInterruptedCaptureTarget = .unreadable
            hasUnreadableActiveCaptureRecovery = true
        }
        // Known before the hotkeys are wired, so the first key-down does not
        // warm the mic for a capture the discard queue may turn away.
        hasQueuedPendingDiscards = !(await recoveryStore.loadPendingDiscards()).isEmpty
    }

    private func presentDetectedMeetingCompanion(
        _ detectedMeeting: MeetingContextDetector.DetectedMeeting,
        manager: MeetingRecorderManager,
        continuableMatch: MeetingContinuationMatcher.Match? = nil
    ) {
        meetingCompanionState.showDetected(
            detectedMeeting,
            continuableMeetingID: continuableMatch?.entryID,
            continuableMeetingTitle: continuableMatch?.title
        )
        presentMeetingCompanion(
            manager: manager,
            detectedMeeting: detectedMeeting,
            onStartDetected: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.cancelPendingMeetingSavedDismissal()
                    self.meetingCompanionState.beginStarting(
                        origin: .prompt,
                        title: continuableMatch?.title ?? detectedMeeting.calendarHint?.title,
                        detectedAppName: detectedMeeting.app.name,
                        subtitle: continuableMatch != nil ? "Continuing previous meeting" : "Started from detection prompt"
                    )
                    self.meetingScratchpadWindowController.setExpanded(true)
                    if let continuableMatch {
                        let continued = await self.continueMeetingRecording(
                            meetingID: continuableMatch.entryID,
                            detectedApp: detectedMeeting.app,
                            lifecycleMeeting: detectedMeeting,
                            startOrigin: .prompt
                        )
                        if !continued
                            && self.meetingRecorderManager?.isRecording != true
                            && self.meetingRecorderManager?.isFinalizing != true {
                            await self.startMeetingRecording(
                                detectedApp: detectedMeeting.app,
                                lifecycleMeeting: detectedMeeting,
                                recordingOriginOverride: .promptAccepted,
                                startOrigin: .prompt,
                                allowAutoContinuation: false
                            )
                        }
                    } else {
                        await self.startMeetingRecording(
                            detectedApp: detectedMeeting.app,
                            lifecycleMeeting: detectedMeeting,
                            recordingOriginOverride: .promptAccepted,
                            startOrigin: .prompt
                        )
                    }
                }
            },
            onStartNewDetected: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.cancelPendingMeetingSavedDismissal()
                    self.meetingCompanionState.beginStarting(
                        origin: .prompt,
                        title: detectedMeeting.calendarHint?.title,
                        detectedAppName: detectedMeeting.app.name,
                        subtitle: "Started from detection prompt"
                    )
                    self.meetingScratchpadWindowController.setExpanded(true)
                    await self.startMeetingRecording(
                        detectedApp: detectedMeeting.app,
                        lifecycleMeeting: detectedMeeting,
                        recordingOriginOverride: .promptAccepted,
                        startOrigin: .prompt,
                        allowAutoContinuation: false
                    )
                }
            },
            onStartRoomMode: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.cancelPendingMeetingSavedDismissal()
                    self.meetingCompanionState.beginStarting(
                        origin: .prompt,
                        title: continuableMatch?.title ?? detectedMeeting.calendarHint?.title,
                        detectedAppName: detectedMeeting.app.name,
                        subtitle: "Room Mode · Microphone only"
                    )
                    self.meetingScratchpadWindowController.setExpanded(true)
                    if let continuableMatch {
                        let continued = await self.continueMeetingRecording(
                            meetingID: continuableMatch.entryID,
                            detectedApp: detectedMeeting.app,
                            lifecycleMeeting: detectedMeeting,
                            startOrigin: .prompt,
                            captureModeOverride: .room
                        )
                        if !continued
                            && self.meetingRecorderManager?.isRecording != true
                            && self.meetingRecorderManager?.isFinalizing != true {
                            await self.startMeetingRecording(
                                detectedApp: detectedMeeting.app,
                                lifecycleMeeting: detectedMeeting,
                                recordingOriginOverride: .promptAccepted,
                                startOrigin: .prompt,
                                captureModeOverride: .room,
                                allowAutoContinuation: false
                            )
                        }
                    } else {
                        await self.startMeetingRecording(
                            detectedApp: detectedMeeting.app,
                            lifecycleMeeting: detectedMeeting,
                            recordingOriginOverride: .promptAccepted,
                            startOrigin: .prompt,
                            captureModeOverride: .room
                        )
                    }
                }
            },
            onDismissDetected: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.dismissMeetingPrompt(for: detectedMeeting)
                    self?.meetingScratchpadWindowController.close()
                }
            },
            onClose: { [weak self] in
                // The header X in detection mode should suppress the same
                // re-prompt cycle as the explicit "Not now" button. Without
                // this, closing via X dismisses the panel but leaves the
                // detector free to re-prompt immediately.
                Task { @MainActor [weak self] in
                    self?.dismissMeetingPrompt(for: detectedMeeting)
                    self?.meetingScratchpadWindowController.close()
                }
            }
        )
        meetingScratchpadWindowController.setExpanded(false, animated: false)
    }

    #if DEBUG
    func wireMeetingRecorderForTesting() {
        if let manager = meetingRecorderManager {
            wireMeetingRecorder(manager)
        }
    }
    #endif

    private func wireMeetingRecorder(_ manager: MeetingRecorderManager) {
        manager.onActiveSpeakerLifecycleHint = { [weak self] hint in
            self?.meetingContextDetector.handleActiveSpeakerLifecycleHint(hint)
        }
        // The account a meeting or import belongs to is the one signed in when
        // it was accepted, before any async preparation (a sign-in meanwhile
        // must not inherit it).
        manager.onSessionAccepted = { [weak self] sessionID in
            guard let self else { return }
            if self.meetingAuthSessionAtStart.index(forKey: sessionID) == nil {
                self.meetingAuthSessionAtStart[sessionID] = self.authManager.activeSessionID
            }
        }
        manager.onSessionAborted = { [weak self] sessionID in
            guard let self else { return }
            self.meetingAuthSessionAtStart.removeValue(forKey: sessionID)
            self.meetingBackendAtStart.removeValue(forKey: sessionID)
            let continuationEpoch = self.continuationStartDeletionEpoch.removeValue(forKey: sessionID)
            let activeEpoch = self.activeSessionStartDeletionEpoch.removeValue(forKey: sessionID)
            let expectedDeletionEpoch = continuationEpoch ?? activeEpoch
            let baselineRevision = self.continuationBaselineRevision.removeValue(forKey: sessionID)
            if let priorEndedAt = self.continuationPriorEndedAt.removeValue(forKey: sessionID) {
                self.meetingNoteAutosaver.stop(for: manager.notepad)
                let baselineUpdatedAt = baselineRevision?.updatedAt ?? priorEndedAt ?? .distantPast
                let hasBlockingTombstone = self.localMeetingSyncManager.winningMeetingTombstonePredicate(
                    for: sessionID,
                    rowUpdatedAt: baselineUpdatedAt,
                    rowDeletedAt: nil,
                    rowSourceDeviceID: baselineRevision?.sourceDeviceID
                )
                let deletionEpochUnchanged: @Sendable () -> Bool
                if let expectedDeletionEpoch {
                    deletionEpochUnchanged = self.localMeetingSyncManager.meetingDeletionEpochMatchesPredicate(
                        for: sessionID,
                        expected: expectedDeletionEpoch
                    )
                } else {
                    deletionEpochUnchanged = { true }
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.localMeetingSyncManager.serializeMeetingMutation(for: sessionID) {
                        _ = await self.dataStore.performBackgroundWrite { context in
                            guard !hasBlockingTombstone(), deletionEpochUnchanged() else { return }
                            var descriptor = FetchDescriptor<MeetingEntry>(
                                predicate: #Predicate { $0.id == sessionID }
                            )
                            descriptor.fetchLimit = 1
                            guard let entry = try? context.fetch(descriptor).first,
                                  entry.syncDeletedAt == nil else {
                                return
                            }
                            entry.activeJSONLPath = nil
                            entry.endedAt = priorEndedAt
                        }
                    }
                    self.meetingDataVersion &+= 1
                }
            }
        }
        manager.onCaptureStateBecameIdle = { [weak self] in
            self?.handleMeetingCaptureStateBecameIdle()
        }
        manager.authSessionIDForMeeting = { [weak self] sessionID in
            guard let self else { return nil }
            return self.meetingAuthSessionAtStart[sessionID] ?? nil
        }
        // Cloud transcription for a meeting uses its owner's credentials only:
        // none for a meeting recorded signed out, and none once that session
        // ends (even if another account signs in).
        manager.deepgramCredentialsProvider = { expectedSessionID in
            guard let expectedSessionID else {
                return { nil }
            }
            return { [weak self] in
                await MainActor.run { [weak self] in
                    guard let self,
                          self.authManager.activeSessionID == expectedSessionID,
                          let userID = self.convexClient.resolvedUserID,
                          let token = self.convexClient.resolvedCloudBearerToken else {
                        return nil
                    }
                    return MeetingDeepgramBackend.ConvexCredentials(
                        userID: userID,
                        bearerToken: token,
                        sessionID: expectedSessionID
                    )
                }
            }
        }
        manager.onSessionStarted = { [weak self] session in
            guard let self else { return }
            self.lastFailedMeetingRequest = nil
            self.cancelPendingMeetingAutoStop()
            self.silenceFailsafeWaivedForSessionID = nil
            let backendAtStart = session.transcriptionBackendAtStart
            self.meetingBackendAtStart[session.id] = backendAtStart
            if self.meetingAuthSessionAtStart.index(forKey: session.id) == nil {
                self.meetingAuthSessionAtStart[session.id] = self.authManager.activeSessionID
            }
            self.analyticsManager.capture("meeting_recording_started", properties: [
                "app_name": session.detectedApp?.name ?? "unknown",
                "origin": session.captureContext?.recordingOrigin.rawValue ?? "manual",
                "capture_mode": session.captureMode.rawValue,
                "backend": backendAtStart,
                "is_calendar_backed": session.captureContext?.isCalendarBacked ?? false
            ])

            // Imports don't capture live audio — emit analytics + persist the
            // backend snapshot but skip the recording UX (scratchpad, hot-mic
            // pause, start sound, notch state). The completion path creates
            // the MeetingEntry on its own.
            if session.captureContext?.recordingOrigin == .importedAudio {
                return
            }

            let sessionID = session.id
            let startedAt = session.startedAt
            let isContinuationSession = session.isContinuation
            if isContinuationSession {
                self.cancelMeetingContinuationCompetingTasks(for: sessionID)
            }
            let detectedAppName = session.detectedApp?.name
            let suggestedTitle = session.suggestedTitle
            let jsonlRelativePath = session.jsonlRelativePath
            let captureContext = session.captureContext
            let templateID = session.selectedTemplateID
            let initialNotes = manager.notepad.liveNotes.trimmingCharacters(in: .whitespacesAndNewlines)
            let initialPostMeetingNotes = manager.notepad.postMeetingNotes.trimmingCharacters(in: .whitespacesAndNewlines)
            let initialFolderID = self.activeMeetingInitialFolderID.removeValue(forKey: sessionID)
            let initialPinned = self.activeMeetingInitialPinned.removeValue(forKey: sessionID)
            let initialSpeakers: [MeetingSpeaker] = session.captureMode == .room ? [] : [.you, .them]
            let initialSpeakerAliases = self.meetingSpeakerAliases(
                speakers: initialSpeakers,
                captureContext: captureContext
            )
            let expectedDeletionEpoch = session.priorDeletionEpoch
                ?? self.continuationStartDeletionEpoch[sessionID]
                ?? self.activeSessionStartDeletionEpoch[sessionID]
                ?? self.localMeetingSyncManager.meetingDeletionEpoch(for: sessionID)
            let baselineUpdatedAt: Date?
            let baselineSourceDeviceID: String?
            if isContinuationSession {
                self.continuationStartDeletionEpoch[sessionID] = expectedDeletionEpoch
                let resolvedUpdatedAt = session.priorSyncUpdatedAt
                    ?? self.continuationBaselineRevision[sessionID]?.updatedAt
                    ?? startedAt
                let resolvedSourceDeviceID = session.priorSourceDeviceID
                    ?? self.continuationBaselineRevision[sessionID]?.sourceDeviceID
                self.continuationBaselineRevision[sessionID] = (resolvedUpdatedAt, resolvedSourceDeviceID)
                baselineUpdatedAt = resolvedUpdatedAt
                baselineSourceDeviceID = resolvedSourceDeviceID
            } else {
                baselineUpdatedAt = nil
                baselineSourceDeviceID = nil
            }
            self.activeSessionStartDeletionEpoch[sessionID] = expectedDeletionEpoch
            let hasBlockingTombstone: @Sendable () -> Bool
            let deletionEpochUnchanged: @Sendable () -> Bool
            if isContinuationSession, let baselineUpdatedAt {
                hasBlockingTombstone = self.localMeetingSyncManager.winningMeetingTombstonePredicate(
                    for: sessionID,
                    rowUpdatedAt: baselineUpdatedAt,
                    rowDeletedAt: nil,
                    rowSourceDeviceID: baselineSourceDeviceID
                )
                deletionEpochUnchanged = self.localMeetingSyncManager.meetingDeletionEpochMatchesPredicate(
                    for: sessionID,
                    expected: expectedDeletionEpoch
                )
            } else {
                hasBlockingTombstone = self.localMeetingSyncManager.meetingTombstonePredicate(for: sessionID)
                deletionEpochUnchanged = { true }
            }
            let sessionIsOfflineSyncOnly = session.isOfflineSyncOnly
            let persistStartedSession: @MainActor @Sendable () async -> Void = {
                _ = await self.dataStore.performBackgroundWrite { context in
                    var existingDescriptor = FetchDescriptor<MeetingEntry>(
                        predicate: #Predicate { $0.id == sessionID }
                    )
                    existingDescriptor.fetchLimit = 1
                    let entry: MeetingEntry
                    if let existing = try? context.fetch(existingDescriptor).first {
                        if isContinuationSession {
                            guard existing.syncDeletedAt == nil && !hasBlockingTombstone() && deletionEpochUnchanged() else { return }
                            entry = existing
                            entry.endedAt = nil
                            entry.activeJSONLPath = jsonlRelativePath
                            if entry.detectedApp == nil {
                                entry.detectedApp = detectedAppName
                            }
                            if sessionIsOfflineSyncOnly {
                                entry.offlineSyncOnly = true
                            }
                            let preservedTitle = entry.customTitle
                            entry.applyCaptureContext(captureContext)
                            if let preservedTitle,
                               !preservedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                entry.customTitle = preservedTitle
                            } else if entry.customTitle == nil {
                                entry.customTitle = suggestedTitle
                            }
                        } else {
                            guard existing.isPrepEligible else { return }
                            entry = existing
                            entry.startedAt = startedAt
                            entry.endedAt = nil
                            entry.detectedApp = detectedAppName
                            entry.customTitle = suggestedTitle ?? entry.customTitle
                            entry.activeJSONLPath = jsonlRelativePath
                            entry.applyCaptureContext(captureContext)
                        }
                    } else {
                        if isContinuationSession && (hasBlockingTombstone() || !deletionEpochUnchanged()) {
                            return
                        }
                        entry = MeetingEntry(
                            id: sessionID,
                            startedAt: startedAt,
                            detectedApp: detectedAppName,
                            customTitle: suggestedTitle,
                            durationSeconds: 0,
                            wordCount: 0,
                            activeJSONLPath: jsonlRelativePath
                        )
                        if sessionIsOfflineSyncOnly {
                            entry.offlineSyncOnly = true
                        }
                        context.insert(entry)
                        entry.applyCaptureContext(captureContext)
                    }
                    if !initialNotes.isEmpty {
                        entry.userNotes = initialNotes
                    }
                    if !initialPostMeetingNotes.isEmpty {
                        entry.postMeetingNotes = initialPostMeetingNotes
                    }
                    if let templateID {
                        entry.templateID = templateID
                    }
                    if let initialFolderID, entry.folderID == nil {
                        entry.folderID = initialFolderID
                    }
                    if let initialPinned {
                        entry.isPinned = initialPinned ? true : nil
                    }
                    if entry.speakerAliases.isEmpty {
                        entry.speakerAliases = initialSpeakerAliases
                    }
                }
            }
            if isContinuationSession {
                await self.localMeetingSyncManager.serializeMeetingMutation(for: sessionID) {
                    await persistStartedSession()
                }
            } else {
                await persistStartedSession()
            }
            let activeEntry = self.dataStore.meetingEntry(id: sessionID)
            let canPersistNotes = self.activeSessionNotePersistPredicate(for: session)
            let syncManager = self.localMeetingSyncManager
            if canPersistNotes(),
               activeEntry?.syncDeletedAt == nil,
               activeEntry?.activeJSONLPath == jsonlRelativePath {
                self.meetingNoteAutosaver.configure(
                    sessionID: sessionID,
                    notepad: manager.notepad,
                    expectedActiveJSONLPath: jsonlRelativePath,
                    canPersist: canPersistNotes,
                    serializeMutation: { id, operation in
                        await syncManager.serializeMeetingMutation(for: id, operation)
                    }
                )
            } else {
                self.meetingNoteAutosaver.stop(for: manager.notepad)
            }
            // Webhooks go out only for the meeting's owner while signed in, and never
            // for strictly offline iPhone synced meetings or peer-deleted continuations.
            let ownerSessionID = self.meetingAuthSessionAtStart[session.id] ?? nil
            if self.canFireMeetingWebhooks,
               !session.isOfflineSyncOnly,
               activeEntry?.offlineSyncOnly != true,
               !(isContinuationSession && (hasBlockingTombstone() || !deletionEpochUnchanged())),
               !self.settingsManager.meetingWebhookURL.isEmpty,
               ownerSessionID != nil,
               self.authManager.activeSessionID == ownerSessionID {
                let sender = self.meetingWebhookSender
                let snapshot = activeEntry.map(sender.snapshotEntry)
                let webhookURL = self.settingsManager.meetingWebhookURL
                if let snapshot {
                    Task {
                        await sender.enqueueStarted(
                            session: session,
                            entrySnapshot: snapshot,
                            webhookURL: webhookURL,
                            ownerSessionID: ownerSessionID
                        )
                    }
                }
            }
            self.meetingPromptNotifier.clearPrompt()
            if self.hotMicManager.isActive {
                await self.hotMicManager.pause()
                self.clearHotMicNotchStateIfNeeded()
                self.noteHotMicStartInterruptedByAdmissionLoss()
            }
            await self.dictationMediaController.pausePlaybackIfNeeded(
                enabled: self.settingsManager.pauseMediaWhileRecording
            )
            self.notchCoordinator.meetingDetectedApp = session.detectedApp?.name
            self.notchCoordinator.meetingElapsed = manager.effectiveRecordingElapsed()
            self.meetingCompanionState.markRecording(session: session)
            self.presentMeetingCompanion(manager: manager)
            if self.settingsManager.meetingAutoOpenFloatingNotes,
               session.captureContext?.recordingOrigin != .importedAudio,
               !self.isShuttingDown {
                self.showMeetingFloatingNotes(activate: false)
            }
            self.applyMeetingIndicatorStyle()
        }
        let finalizeMeetingSession: @MainActor (CompletedMeetingSession) async -> Bool = { [weak self] completed in
            guard let self else { return false }
            let meetingOwnerSessionID: UUID? = self.meetingAuthSessionAtStart.removeValue(forKey: completed.id) ?? nil
            self.cancelPendingMeetingAutoStop()
            self.stopMeetingAutoStopMonitor()
            self.silenceFailsafeWaivedForSessionID = nil
            // Capture has stopped: the notch ears go while the notes write up.
            self.applyMeetingIndicatorStyle()
            self.meetingNoteAutosaver.stop(for: manager.notepad)
            self.activeMeetingLifecycleContext = nil
            self.currentMeetingSystemTransport = nil
            self.hasWarnedBluetoothThisSession = false
            self.meetingContextDetector.stopLifecycleTracking()
            self.updateMeetingScratchpadProcessing(
                manager.notepad,
                stage: .determineLanguage,
                status: .complete,
                detail: "Audio capture stopped. Building context now."
            )
            self.updateMeetingScratchpadProcessing(
                manager.notepad,
                stage: .understandContext,
                status: .active,
                detail: "Understanding the shape of the conversation."
            )

            // Run utterances through the standard post-processing pipeline
            // (filler removal, ITN, dictionary corrections, formatting)
            let splitIndex = completed.isContinuation
                ? min(completed.priorUtteranceCount, completed.utterances.count)
                : 0
            let priorUtterances = Array(completed.utterances.prefix(splitIndex))
            let newUtterances = Array(completed.utterances.dropFirst(splitIndex))
            let cleanedNewUtterances = await self.cleanupMeetingUtterances(newUtterances)
            let cleanedUtterances = priorUtterances + cleanedNewUtterances
            self.updateMeetingScratchpadProcessing(
                manager.notepad,
                stage: .understandContext,
                status: .complete,
                detail: "Context understood. Identifying the participants."
            )
            self.updateMeetingScratchpadProcessing(
                manager.notepad,
                stage: .identifyParticipants,
                status: .active,
                detail: "Matching speakers and meeting metadata."
            )
            let persistedSpeakerAliases = completed.speakerAliases.isEmpty
                ? self.dataStore.meetingEntry(id: completed.id)?.speakerAliases ?? [:]
                : completed.speakerAliases
            let speakerAliases = self.meetingSpeakerAliases(
                existing: persistedSpeakerAliases,
                speakers: cleanedUtterances.map(\.speaker),
                captureContext: completed.captureContext
            )
            let cleaned = CompletedMeetingSession(
                id: completed.id,
                startedAt: completed.startedAt,
                endedAt: completed.endedAt,
                detectedApp: completed.detectedApp,
                suggestedTitle: completed.suggestedTitle,
                captureContext: completed.captureContext,
                speakerAliases: speakerAliases,
                utterances: cleanedUtterances,
                liveNotes: completed.liveNotes,
                postMeetingNotes: completed.postMeetingNotes,
                recordingURL: completed.recordingURL,
                shouldDeleteRecordingAfterSave: completed.shouldDeleteRecordingAfterSave,
                bookmarks: completed.bookmarks,
                screenScenes: completed.screenScenes,
                selectedTemplateID: completed.selectedTemplateID,
                pausedDurationSeconds: completed.pausedDurationSeconds,
                isOfflineSyncOnly: completed.isOfflineSyncOnly,
                mobileInput: completed.mobileInput,
                isContinuation: completed.isContinuation,
                priorUtteranceCount: completed.priorUtteranceCount,
                durationSecondsOverride: completed.durationSecondsOverride,
                priorDeletionEpoch: completed.priorDeletionEpoch,
                priorSyncUpdatedAt: completed.priorSyncUpdatedAt,
                priorSourceDeviceID: completed.priorSourceDeviceID
            )
            self.updateMeetingScratchpadProcessing(
                manager.notepad,
                stage: .identifyParticipants,
                status: .complete,
                detail: "Participants identified. Resolving how to refer to people."
            )
            self.updateMeetingScratchpadProcessing(
                manager.notepad,
                stage: .resolveSpeakerNames,
                status: .active,
                detail: "Applying participant names and synthesizing enhanced notes."
            )
            let resolvedTemplate = self.meetingTemplateStore.suggestedTemplate(
                forTitle: cleaned.suggestedTitle,
                attendeeCount: cleaned.captureContext?.attendeeNames.count ?? 0,
                defaultTemplateID: cleaned.selectedTemplateID ?? self.settingsManager.meetingDefaultTemplateID
            )
            let transcriptLines = MeetingTranscriptLine.parseLines(
                from: cleaned.utterances,
                startedAt: cleaned.startedAt,
                speakerAliases: cleaned.speakerAliases
            )
            let existingEntryMetadata = self.dataStore.meetingEntry(id: cleaned.id)
            let resolvedFolderID = existingEntryMetadata?.folderID
            let resolvedPinned = existingEntryMetadata?.isPinned
            let resolvedChatHistoryJSON = existingEntryMetadata?.chatHistoryJSON
            let intelligenceContext = MeetingIntelligenceContext(
                title: MeetingMarkdownExporter.effectiveTitle(
                    appName: cleaned.detectedApp?.name,
                    customTitle: cleaned.suggestedTitle,
                    recordingOrigin: cleaned.captureContext?.recordingOrigin
                ),
                startedAt: cleaned.startedAt,
                durationSeconds: cleaned.durationSeconds,
                appName: cleaned.detectedApp?.name,
                attendees: cleaned.captureContext?.attendeeNames ?? [],
                humanNotes: [cleaned.liveNotes, cleaned.postMeetingNotes]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n"),
                enhancedNotes: existingEntryMetadata?.enhancedNotes,
                transcriptLines: transcriptLines,
                bookmarks: cleaned.bookmarks,
                screenScenes: cleaned.screenScenes
            )
            let instantEnhanced = MeetingIntelligenceService.synthesizeInstantLocal(
                context: intelligenceContext,
                template: resolvedTemplate
            )
            manager.notepad.actionItems = instantEnhanced.actionItems
            self.updateMeetingScratchpadProcessing(
                manager.notepad,
                stage: .resolveSpeakerNames,
                status: .complete,
                detail: "Enhanced notes ready. Saving transcript and notes."
            )
            self.updateMeetingScratchpadProcessing(
                manager.notepad,
                stage: .saveMeeting,
                status: .active
            )

            let isContinuationSession = cleaned.isContinuation
            let meetingID = cleaned.id
            let resolvedTemplateID = resolvedTemplate.id
            let synthesisPayload = FinalizeMeetingSynthesisPayload(
                summaryLine: instantEnhanced.summaryLine,
                enhancedMarkdown: instantEnhanced.markdown,
                engineName: instantEnhanced.engineName,
                actionItems: instantEnhanced.actionItems
            )
            let fallbackMetadata = FinalizeMeetingFallbackMetadata(
                folderID: resolvedFolderID,
                isPinned: resolvedPinned,
                chatHistoryJSON: resolvedChatHistoryJSON,
                summary: existingEntryMetadata?.summary,
                audioPath: existingEntryMetadata?.audioPath,
                refinedTranscriptPath: existingEntryMetadata?.refinedTranscriptPath,
                markdownPath: existingEntryMetadata?.markdownPath,
                originalTranscriptPath: existingEntryMetadata?.originalTranscriptPath,
                offlineSyncOnly: existingEntryMetadata?.offlineSyncOnly == true
            )
            let isActiveOfflineAtDecision = self.localMeetingSyncManager.isActiveOfflineTranscription(meetingID: meetingID)

            let finalizeOutcome: FinalizeMeetingPersistenceOutcome
            if isContinuationSession {
                finalizeOutcome = await self.localMeetingSyncManager.serializeMeetingMutation(for: meetingID) { @MainActor [weak self] () -> FinalizeMeetingPersistenceOutcome in
                    guard let self else { return .failed(resetNotchUI: false) }
                    return await self.persistMeetingFinalization(
                        cleaned: cleaned,
                        resolvedTemplateID: resolvedTemplateID,
                        synthesis: synthesisPayload,
                        fallback: fallbackMetadata,
                        isActiveOfflineTranscriptionAtDecision: isActiveOfflineAtDecision
                    )
                }
            } else {
                finalizeOutcome = await self.persistMeetingFinalization(
                    cleaned: cleaned,
                    resolvedTemplateID: resolvedTemplateID,
                    synthesis: synthesisPayload,
                    fallback: fallbackMetadata,
                    isActiveOfflineTranscriptionAtDecision: isActiveOfflineAtDecision
                )
            }

            let didCopyRecordingToArchive: Bool
            let isOfflineSyncMeeting: Bool
            switch finalizeOutcome {
            case .abortedTombstoned, .abortedSupersededByPeer:
                if cleaned.shouldDeleteRecordingAfterSave, let recordingURL = cleaned.recordingURL {
                    self.cleanupTemporaryRecording(at: recordingURL)
                }
                self.continuationPriorEndedAt.removeValue(forKey: meetingID)
                self.continuationStartDeletionEpoch.removeValue(forKey: meetingID)
                self.continuationBaselineRevision.removeValue(forKey: meetingID)
                self.activeSessionStartDeletionEpoch.removeValue(forKey: meetingID)
                self.meetingBackendAtStart.removeValue(forKey: meetingID)
                self.activeProcessingMeetingID = nil
                self.resumeMediaAfterRecording()
                self.notchCoordinator.isMeetingRecording = false
                self.notchCoordinator.meetingDetectedApp = nil
                self.notchCoordinator.meetingElapsed = 0
                self.cancelPendingMeetingSavedDismissal()
                self.lastSavedMeetingAutoOpened = false
                self.meetingCompanionState.hide()
                manager.notepad.resetProcessing()
                self.meetingScratchpadWindowController.close()
                self.meetingFloatingNotesController.closeAndReset()
                return true
            case .failed(let resetNotchUI):
                self.continuationPriorEndedAt.removeValue(forKey: meetingID)
                self.continuationStartDeletionEpoch.removeValue(forKey: meetingID)
                self.continuationBaselineRevision.removeValue(forKey: meetingID)
                self.activeSessionStartDeletionEpoch.removeValue(forKey: meetingID)
                self.activeProcessingMeetingID = nil
                self.resumeMediaAfterRecording()
                manager.notepad.resetProcessing()
                if resetNotchUI {
                    self.activeMeetingStartRequest = nil
                    self.meetingBackendAtStart.removeValue(forKey: cleaned.id)
                    self.notchCoordinator.isMeetingRecording = false
                    self.notchCoordinator.meetingDetectedApp = nil
                    self.notchCoordinator.meetingElapsed = 0
                    self.cancelPendingMeetingSavedDismissal()
                    self.lastSavedMeetingAutoOpened = false
                    self.meetingCompanionState.hide()
                    self.meetingScratchpadWindowController.close()
                    self.meetingFloatingNotesController.closeAndReset()
                }
                return false
            case .saved(let copiedAudio, let offlineSync):
                didCopyRecordingToArchive = copiedAudio
                isOfflineSyncMeeting = offlineSync
            }
            let wordCount = cleaned.wordCount

            self.meetingDataVersion &+= 1
            if !self.isShuttingDown {
                self.notifyMemorySourceUpdated(type: .meeting, id: meetingID)
            }
            let backendAtStart = self.meetingBackendAtStart.removeValue(forKey: cleaned.id)
                ?? self.settingsManager.meetingTranscriptionBackend.rawValue
            guard let entry = self.dataStore.meetingEntry(id: meetingID) else {
                self.activeProcessingMeetingID = nil
                self.cancelPendingMeetingSavedDismissal()
                self.lastSavedMeetingAutoOpened = false
                self.meetingCompanionState.hide()
                manager.notepad.resetProcessing()
                self.meetingScratchpadWindowController.close()
                self.meetingFloatingNotesController.closeAndReset()
                return false
            }
            if cleaned.shouldDeleteRecordingAfterSave,
               let recordingURL = cleaned.recordingURL,
               didCopyRecordingToArchive {
                self.cleanupTemporaryRecording(at: recordingURL)
            }
            await self.activityStreamWriter.writeMeetingEvent(entry: entry, transcript: cleaned.transcriptText)
            self.feedManager.record(entry)
            self.workspaceSyncEngine.markExportNeeded()
            self.updateMeetingScratchpadProcessing(
                manager.notepad,
                stage: .saveMeeting,
                status: .complete,
                detail: "Meeting saved."
            )
            let wasOpenedForProcessing = (self.activeProcessingMeetingID == meetingID)
            self.activeProcessingMeetingID = nil
            self.resumeMediaAfterRecording()
            self.notchCoordinator.isMeetingRecording = false
            self.notchCoordinator.meetingDetectedApp = nil
            self.notchCoordinator.meetingElapsed = 0
            manager.notepad.resetProcessing()
            self.lastSavedMeetingID = meetingID
            self.meetingScratchpadWindowController.close()
            self.meetingFloatingNotesController.closeAndReset()
            let willAutoOpenSavedMeeting = !self.isShuttingDown
                && self.settingsManager.meetingAutoOpenEnhancedNotes
                && cleaned.captureContext?.recordingOrigin != .importedAudio
                && !self.isClearingWorkspace
            self.lastSavedMeetingAutoOpened = self.lastSavedMeetingAutoOpened || willAutoOpenSavedMeeting
            if !self.isShuttingDown
                && cleaned.captureContext?.recordingOrigin != .importedAudio
                && !self.isClearingWorkspace {
                self.presentMeetingSavedFeedback(wordCount: wordCount)
            } else {
                self.cancelPendingMeetingSavedDismissal()
                self.lastSavedMeetingAutoOpened = false
                self.meetingCompanionState.hide()
            }
            if !self.isShuttingDown {
                _ = await WebUIBridge.prepareSavedMeetingFiling(entry: entry, appState: self)
                if !wasOpenedForProcessing
                    && self.settingsManager.meetingAutoOpenEnhancedNotes
                    && cleaned.captureContext?.recordingOrigin != .importedAudio
                    && !self.isClearingWorkspace {
                    self.openMeetingInWorkspace(id: meetingID, activate: false)
                }
                self.playAudioCue(.stop)
            }
            let speakerCount = Set(cleaned.utterances.map { $0.speaker }).count
            self.analyticsManager.capture("meeting_recording_completed", properties: [
                "app_name": cleaned.detectedApp?.name ?? "unknown",
                "duration_seconds": cleaned.durationSeconds,
                "word_count": wordCount,
                "has_notes": !cleaned.liveNotes.isEmpty,
                "summarization_enabled": self.settingsManager.meetingSummarizationEnabled,
                "origin": cleaned.captureContext?.recordingOrigin.rawValue ?? "manual",
                "backend": backendAtStart,
                "is_calendar_backed": cleaned.captureContext?.isCalendarBacked ?? false,
                "speaker_count": speakerCount,
                "utterance_count": cleaned.utterances.count
            ])
            guard !self.isShuttingDown else {
                return true
            }

            // Strictly offline iPhone synced meetings must NEVER leave the Mac (no completion
            // email via Convex, no webhooks, and no remote AI provider enhancement).
            let wasAutoStopped = self.autoStoppedMeetingIDsForDeferredCommit.remove(meetingID) != nil
            if !isOfflineSyncMeeting {
                let commitDelay: TimeInterval = wasAutoStopped
                    ? MeetingExternalCommitCoordinator.defaultAutoStopCommitDelaySeconds
                    : 0
                let runNonWebhookExternalDispatches: @MainActor () async -> Void = { [weak self] in
                    guard let self else { return }
                    self.sendMeetingCompletionEmailIfNeeded(
                        session: cleaned,
                        entry: entry,
                        expectedSessionID: meetingOwnerSessionID
                    )
                    self.appleNotesSyncManager.scheduleAutoSync(for: meetingID)
                }
                if wasAutoStopped {
                    self.meetingExternalCommitCoordinator.schedule(
                        meetingID: meetingID,
                        delaySeconds: commitDelay,
                        action: runNonWebhookExternalDispatches
                    )
                } else {
                    await runNonWebhookExternalDispatches()
                }

                // Fire webhook if configured (best-effort, non-blocking).
                let ownerSessionID = meetingOwnerSessionID
                if self.canFireMeetingWebhooks,
                   !self.settingsManager.meetingWebhookURL.isEmpty,
                   ownerSessionID != nil,
                   self.authManager.activeSessionID == ownerSessionID {
                    let webhookURL = self.settingsManager.meetingWebhookURL
                    let sender = self.meetingWebhookSender
                    let snapshot = sender.snapshotEntry(entry)
                    Task {
                        await sender.enqueueCompleted(
                            session: cleaned,
                            entrySnapshot: snapshot,
                            webhookURL: webhookURL,
                            ownerSessionID: ownerSessionID,
                            deferSeconds: commitDelay
                        )
                    }
                }
            }

            await self.restoreHotMicIfModelReadyOrDefer()

            // Optional upgrade pass via the unified AI engine (Apple Intelligence / Local AI / BYOK / Claude CLI).
            // Never dispatch remote/cloud summary upgrades for strictly offline iPhone synced meetings.
            let enhancementMode = self.settingsManager.meetingEnhancementMode
            let aiMode = self.settingsManager.aiProcessingModeEnum
            let hasAIProcessor = aiMode != .offline
            if !isOfflineSyncMeeting,
               (enhancementMode != .local || self.settingsManager.meetingSummarizationEnabled) && hasAIProcessor {
                self.startMeetingSummaryTask(
                    for: cleaned,
                    expectedCloudSessionID: nil,
                    ownerSessionID: meetingOwnerSessionID
                )
            }
            return true
        }
        manager.onSessionEnded = { completed in
            _ = await finalizeMeetingSession(completed)
        }
        manager.onSessionEndedDidPersist = { completed in
            await finalizeMeetingSession(completed)
        }
        manager.onImportSessionEnded = { completed in
            await finalizeMeetingSession(completed)
        }
        manager.onError = { [weak self] message in
            guard let self else { return }
            self.cancelPendingMeetingAutoStop()
            self.stopMeetingAutoStopMonitor()
            self.silenceFailsafeWaivedForSessionID = nil
            self.activeMeetingLifecycleContext = nil
            self.currentMeetingSystemTransport = nil
            self.hasWarnedBluetoothThisSession = false
            self.meetingContextDetector.stopLifecycleTracking()
            let classified = MeetingErrorClassifier.classify(message: message)
            let recorder = self.meetingRecorderManager
            let isMidRecording = recorder?.isRecording == true && recorder?.isFinalizing != true
            self.lastFailedMeetingRequest = (classified.isRetryable && !isMidRecording)
                ? self.activeMeetingStartRequest
                : nil
            self.meetingCompanionState.markError(classified.message, subtype: classified.subtype)
            if let recorder {
                self.presentMeetingCompanion(manager: recorder)
            }
            if !self.hostsMeetingIndicatorInBottomPill || isMidRecording {
                self.notchCoordinator.showError(classified.message, subtype: classified.subtype)
            }
            if let activeID = recorder?.activeSession?.id {
                self.meetingBackendAtStart.removeValue(forKey: activeID)
            }
            self.analyticsManager.capture("meeting_recording_error", properties: [
                "error_kind": AnalyticsEventSanitizer.meetingErrorKind(for: classified.message)
            ])
            // If the fatal error landed mid-recording, the session is still
            // alive but the UI hides Stop in `.error` — finalize so the
            // partial transcript is persisted instead of leaving the recorder
            // stuck holding the mic. `stopMeetingRecording` runs the normal
            // pipeline which calls `resumeMediaAfterRecording` itself once
            // the audio tap is fully torn down, so do NOT resume media here
            // — that would unduck system audio while the tap is still live
            // and bleed it into the saved partial transcript.
            if let recorder, recorder.isRecording, !recorder.isFinalizing {
                Task { @MainActor [weak self] in
                    await self?.stopMeetingRecording()
                }
            } else {
                // Startup-time failure: nothing was actively recording so the
                // tap is already inert. Safe to resume media synchronously.
                if let activeID = recorder?.activeSession?.id {
                    self.meetingAuthSessionAtStart.removeValue(forKey: activeID)
                }
                self.resumeMediaAfterRecording()
            }
        }
        manager.onMicrophoneSilent = { [weak self] message in
            guard let self else { return }
            self.meetingCompanionState.updateAudioHealth(message, subtype: .microphone)
            if !self.hostsMeetingIndicatorInBottomPill {
                self.notchCoordinator.showError(message, subtype: .microphone)
            }
        }
        manager.onMicrophoneRecovered = { [weak self] in
            guard let self else { return }
            if self.meetingCompanionState.audioHealthSubtype == .microphone {
                self.meetingCompanionState.updateAudioHealth(nil)
            }
        }
        manager.onSystemAudioSilent = { [weak self] in
            guard let self else { return }
            if !self.hostsMeetingIndicatorInBottomPill {
                self.notchCoordinator.showError(
                    "Not hearing other side — check System Settings › Screen & System Audio",
                    subtype: .meetingSystemAudio
                )
            }
            self.meetingCompanionState.updateAudioHealth(
                "Not hearing the other side. Check System Settings > Screen & System Audio.",
                subtype: .meetingSystemAudio
            )
            self.analyticsManager.capture("meeting_system_audio_silent", properties: [
                "transport_type": self.currentMeetingSystemTransport?.rawValue ?? "unknown",
                "os_version": ProcessInfo.processInfo.operatingSystemVersionString
            ])
        }
        manager.onSystemAudioRecovered = { [weak self] in
            guard let self else { return }
            self.cancelPendingMeetingAutoStop()
            if self.meetingCompanionState.audioHealthSubtype == .meetingSystemAudio
                || self.meetingCompanionState.audioHealthSubtype == nil {
                self.meetingCompanionState.updateAudioHealth(nil)
            }
            self.analyticsManager.capture("meeting_system_audio_recovered")
        }
        manager.onSystemAudioTransportDetected = { [weak self] transport in
            guard let self else { return }
            self.currentMeetingSystemTransport = transport
            self.analyticsManager.capture("meeting_system_audio_transport", properties: [
                "transport_type": transport.rawValue,
                "os_version": ProcessInfo.processInfo.operatingSystemVersionString
            ])
            if transport.shouldWarnBeforeMeeting, !self.hasWarnedBluetoothThisSession {
                self.hasWarnedBluetoothThisSession = true
                self.notchCoordinator.showDone(
                    "Bluetooth output — other side may not be captured. Switch to built-in speakers for better results.",
                    timeout: .seconds(8)
                )
            }
        }
        manager.onWarning = { [weak self] message in
            guard let self else { return }
            let cleaned = MeetingErrorClassifier.stripOSStatusSuffix(message)
            let classified = MeetingErrorClassifier.classify(message: cleaned)
            self.meetingCompanionState.updateAudioHealth(cleaned, subtype: classified.subtype)
        }
    }

    private enum FinalizeMeetingPersistenceOutcome: Sendable {
        case abortedTombstoned
        case abortedSupersededByPeer
        case failed(resetNotchUI: Bool)
        case saved(didCopyRecordingToArchive: Bool, isOfflineSyncMeeting: Bool)
    }

    private struct FinalizeMeetingFallbackMetadata: Sendable {
        let folderID: String?
        let isPinned: Bool?
        let chatHistoryJSON: String?
        let summary: String?
        let audioPath: String?
        let refinedTranscriptPath: String?
        let markdownPath: String?
        let originalTranscriptPath: String?
        let offlineSyncOnly: Bool
    }

    private struct FinalizeMeetingSynthesisPayload: Sendable {
        let summaryLine: String
        let enhancedMarkdown: String
        let engineName: String
        let actionItems: [MeetingActionItem]
    }

    private func cleanUpTombstonedContinuationLocked(
        meetingID: UUID,
        expectedTombstone: LocalMeetingSyncTombstoneStore.Tombstone,
        removeArchiveFiles: Bool,
        writtenMarkdownPath: String?,
        writtenOriginalPath: String?,
        writtenAudioPath: String?
    ) async {
        guard localMeetingSyncManager.meetingTombstone(for: meetingID) == expectedTombstone else {
            return
        }
        if let hook = beforeTombstonedContinuationCleanupForTesting {
            await hook()
        }
        let tombstoneMatches = localMeetingSyncManager.meetingTombstoneMatchesPredicate(
            for: meetingID,
            expected: expectedTombstone
        )
        guard tombstoneMatches() else { return }
        let archiveRootForCleanup = archiveWriter.appSupportRoot
        let markdownToRemove = removeArchiveFiles ? writtenMarkdownPath : nil
        let originalToRemove = removeArchiveFiles ? writtenOriginalPath : nil
        let audioToRemove = removeArchiveFiles ? writtenAudioPath : nil
        let log = Self.log
        await Task.detached(priority: .utility) {
            guard tombstoneMatches() else { return }
            do {
                try DataStore.removeMeetingFiles(
                    meetingID: meetingID,
                    markdownPath: markdownToRemove,
                    originalTranscriptPath: originalToRemove,
                    refinedTranscriptPath: nil,
                    audioPath: audioToRemove,
                    activeJSONLPath: nil,
                    appSupportRoot: archiveRootForCleanup
                )
            } catch {
                log.error("Failed to clean up tombstoned continuation files: \(error.localizedDescription, privacy: .public)")
            }
        }.value
        _ = localMeetingSyncManager.withLockedMatchingTombstone(
            id: meetingID,
            expected: expectedTombstone
        ) {
            if let context = self.dataStore.context {
                if context.hasChanges {
                    _ = self.dataStore.saveChanges()
                }
                var descriptor = FetchDescriptor<MeetingEntry>(
                    predicate: #Predicate { $0.id == meetingID }
                )
                descriptor.fetchLimit = 1
                if let stray = try? context.fetch(descriptor).first {
                    let strayUpdatedAt = stray.syncUpdatedAt ?? stray.endedAt ?? stray.startedAt
                    guard stray.syncDeletedAt != nil || self.localMeetingSyncManager.hasWinningMeetingTombstone(
                        for: meetingID,
                        overRowUpdatedAt: strayUpdatedAt,
                        rowDeletedAt: stray.syncDeletedAt,
                        rowSourceDeviceID: stray.sourceDeviceID
                    ) else {
                        return
                    }
                    context.delete(stray)
                    if !self.dataStore.saveChanges() {
                        context.rollback()
                    }
                }
            }
            self.feedManager.remove(id: meetingID)
        }
    }

    private func persistMeetingFinalization(
        cleaned: CompletedMeetingSession,
        resolvedTemplateID: String,
        synthesis: FinalizeMeetingSynthesisPayload,
        fallback: FinalizeMeetingFallbackMetadata,
        isActiveOfflineTranscriptionAtDecision: Bool
    ) async -> FinalizeMeetingPersistenceOutcome {
        let isContinuationSession = cleaned.isContinuation
        let meetingID = cleaned.id
        let latestExistingEntryMetadata = dataStore.meetingEntry(id: meetingID)
        let baselineUpdatedAt = cleaned.priorSyncUpdatedAt
            ?? continuationBaselineRevision[meetingID]?.updatedAt
            ?? latestExistingEntryMetadata?.syncUpdatedAt
            ?? latestExistingEntryMetadata?.endedAt
            ?? cleaned.startedAt
        let baselineSourceDeviceID = cleaned.priorSourceDeviceID
            ?? continuationBaselineRevision[meetingID]?.sourceDeviceID
            ?? latestExistingEntryMetadata?.sourceDeviceID
        let hasBlockingTombstone: @Sendable () -> Bool = localMeetingSyncManager.winningMeetingTombstonePredicate(
            for: meetingID,
            rowUpdatedAt: baselineUpdatedAt,
            rowDeletedAt: nil,
            rowSourceDeviceID: baselineSourceDeviceID
        )
        let expectedDeletionEpoch = cleaned.priorDeletionEpoch ?? continuationStartDeletionEpoch[meetingID]
        let deletionEpochUnchanged: @Sendable () -> Bool
        if let expectedDeletionEpoch {
            deletionEpochUnchanged = localMeetingSyncManager.meetingDeletionEpochMatchesPredicate(
                for: meetingID,
                expected: expectedDeletionEpoch
            )
        } else {
            deletionEpochUnchanged = { true }
        }

        if isContinuationSession,
           let observedTombstone = localMeetingSyncManager.winningMeetingTombstone(
               for: meetingID,
               overRowUpdatedAt: baselineUpdatedAt,
               rowDeletedAt: nil,
               rowSourceDeviceID: baselineSourceDeviceID
           ) {
            await cleanUpTombstonedContinuationLocked(
                meetingID: meetingID,
                expectedTombstone: observedTombstone,
                removeArchiveFiles: false,
                writtenMarkdownPath: nil,
                writtenOriginalPath: nil,
                writtenAudioPath: nil
            )
            return .abortedTombstoned
        }
        if isContinuationSession && !deletionEpochUnchanged() {
            return .abortedSupersededByPeer
        }

        let resolvedInitialSummary = isContinuationSession
            ? synthesis.summaryLine
            : (latestExistingEntryMetadata?.summary ?? fallback.summary ?? synthesis.summaryLine)
        let previousAudioPath = latestExistingEntryMetadata?.audioPath ?? fallback.audioPath
        let previousRefinedTranscriptPath = latestExistingEntryMetadata?.refinedTranscriptPath ?? fallback.refinedTranscriptPath
        let previousMarkdownPath = latestExistingEntryMetadata?.markdownPath ?? fallback.markdownPath
        let previousOriginalTranscriptPath = latestExistingEntryMetadata?.originalTranscriptPath ?? fallback.originalTranscriptPath
        let latestFolderID = latestExistingEntryMetadata?.folderID ?? fallback.folderID
        let latestPinned = latestExistingEntryMetadata?.isPinned ?? fallback.isPinned
        let latestChatHistoryJSON = latestExistingEntryMetadata?.chatHistoryJSON ?? fallback.chatHistoryJSON
        let isOfflineSyncMeeting = cleaned.isOfflineSyncOnly
            || fallback.offlineSyncOnly
            || latestExistingEntryMetadata?.offlineSyncOnly == true
            || isActiveOfflineTranscriptionAtDecision

        let archiveEntry = MeetingEntry(
            id: cleaned.id,
            startedAt: cleaned.startedAt
        )
        archiveEntry.startedAt = cleaned.startedAt
        archiveEntry.endedAt = cleaned.endedAt
        archiveEntry.detectedApp = cleaned.detectedApp?.name
        archiveEntry.customTitle = cleaned.suggestedTitle
        archiveEntry.durationSeconds = cleaned.durationSeconds
        archiveEntry.wordCount = cleaned.wordCount
        archiveEntry.activeJSONLPath = nil
        archiveEntry.userNotes = cleaned.liveNotes.isEmpty ? nil : cleaned.liveNotes
        archiveEntry.postMeetingNotes = cleaned.postMeetingNotes.isEmpty ? nil : cleaned.postMeetingNotes
        archiveEntry.applyCaptureContext(cleaned.captureContext)
        archiveEntry.speakerAliases = cleaned.speakerAliases
        archiveEntry.templateID = resolvedTemplateID
        archiveEntry.folderID = latestFolderID
        archiveEntry.enhancedNotes = synthesis.enhancedMarkdown
        archiveEntry.enhancedNotesEngine = synthesis.engineName
        archiveEntry.summary = resolvedInitialSummary
        archiveEntry.actionItems = synthesis.actionItems
        archiveEntry.bookmarks = cleaned.bookmarks
        archiveEntry.screenScenes = cleaned.screenScenes
        archiveEntry.chatHistoryJSON = latestChatHistoryJSON
        archiveEntry.isPinned = latestPinned
        let shouldProceedArchiveWrite: (@Sendable () -> Bool)?
        if isContinuationSession {
            shouldProceedArchiveWrite = { !hasBlockingTombstone() && deletionEpochUnchanged() }
        } else {
            shouldProceedArchiveWrite = nil
        }
        let archiveWrite = await archiveWriter.writeMeeting(
            session: cleaned,
            entry: archiveEntry,
            refreshOriginalTranscript: isContinuationSession,
            shouldProceed: shouldProceedArchiveWrite
        )
        let writtenMarkdownPathForCleanup = archiveEntry.markdownPath
        let writtenOriginalPathForCleanup = archiveEntry.originalTranscriptPath
        let writtenAudioPathForCleanup = archiveEntry.audioPath

        let endedAt = cleaned.endedAt
        let detectedApp = cleaned.detectedApp?.name
        let customTitle = cleaned.suggestedTitle
        let durationSeconds = cleaned.durationSeconds
        let wordCount = cleaned.wordCount
        let userNotes = cleaned.liveNotes.isEmpty ? nil : cleaned.liveNotes
        let postMeetingNotes = cleaned.postMeetingNotes.isEmpty ? nil : cleaned.postMeetingNotes
        let audioPath = archiveEntry.audioPath ?? (isContinuationSession ? previousAudioPath : nil)
        let markdownPath = archiveEntry.markdownPath
        let originalTranscriptPath = archiveEntry.originalTranscriptPath
        let captureContext = cleaned.captureContext
        let enhancedMarkdown = synthesis.enhancedMarkdown
        let enhancedEngine = synthesis.engineName
        let initialSummary = resolvedInitialSummary
        let actionItemsJSON = synthesis.actionItems.isEmpty
            ? nil
            : encodeJSONCodable(synthesis.actionItems)
        let bookmarksJSON = encodeJSONCodable(cleaned.bookmarks)
        let screenScenesJSON = encodeJSONCodable(cleaned.screenScenes)
        let localDeviceIDForSession = await localMeetingSyncManager.resolvedLocalDeviceID()
        let isOfflineSyncImport = !isContinuationSession && isOfflineSyncMeeting
        let hasWinningTombstoneForRow = localMeetingSyncManager.winningMeetingTombstoneChecker(for: meetingID)
        let input = cleaned.mobileInput

        if isContinuationSession,
           let observedTombstone = localMeetingSyncManager.winningMeetingTombstone(
               for: meetingID,
               overRowUpdatedAt: baselineUpdatedAt,
               rowDeletedAt: nil,
               rowSourceDeviceID: baselineSourceDeviceID
           ) {
            await cleanUpTombstonedContinuationLocked(
                meetingID: meetingID,
                expectedTombstone: observedTombstone,
                removeArchiveFiles: true,
                writtenMarkdownPath: writtenMarkdownPathForCleanup,
                writtenOriginalPath: writtenOriginalPathForCleanup,
                writtenAudioPath: writtenAudioPathForCleanup
            )
            return .abortedTombstoned
        }
        if isContinuationSession && !deletionEpochUnchanged() {
            await archiveWriter.rollbackNewlyCreatedMeetingFiles(archiveWrite)
            return .abortedSupersededByPeer
        }

        if isContinuationSession,
           cleaned.shouldDeleteRecordingAfterSave,
           !archiveWrite.didCopyRecordingToArchive,
           let recordingURL = cleaned.recordingURL {
            let archiveRootForRecovery = archiveWriter.appSupportRoot
            let preservedURL = await Task.detached(priority: .utility) {
                MeetingRecorderManager.preserveUnarchivedContinuationAudio(
                    from: recordingURL,
                    sessionID: meetingID,
                    suffix: "combined",
                    appSupportRoot: archiveRootForRecovery
                )
            }.value
            if let preservedURL {
                Self.log.error("Failed to copy continued meeting audio to archive; preserved unarchived mix at \(preservedURL.path, privacy: .public)")
            } else {
                Self.log.error("Failed to copy or relocate continued meeting audio from \(recordingURL.path, privacy: .public)")
            }
        }

        // For offline iPhone transcriptions, verify archive durability BEFORE mutating SwiftData.
        // If archiving failed (or the meeting was deleted/tombstoned while transcribing), abort
        // cleanly without clearing `needsRemoteTranscription` or resurrecting a deleted row.
        if isOfflineSyncImport {
            let isOfflineImportTombstoned: Bool
            if let live = dataStore.meetingEntry(id: meetingID), live.syncDeletedAt == nil {
                isOfflineImportTombstoned = hasWinningTombstoneForRow(
                    input?.updatedAt ?? live.syncUpdatedAt ?? live.endedAt ?? live.startedAt,
                    live.syncDeletedAt,
                    input?.sourceDeviceID ?? live.sourceDeviceID
                )
            } else {
                isOfflineImportTombstoned = true
            }
            let archiveMarkdownFailed = markdownPath == nil
            let archiveAudioFailed = cleaned.recordingURL != nil && !archiveWrite.didCopyRecordingToArchive
            if isOfflineImportTombstoned || archiveMarkdownFailed || archiveAudioFailed {
                do {
                    try DataStore.removeMeetingFiles(
                        markdownPath: markdownPath == previousMarkdownPath ? nil : markdownPath,
                        originalTranscriptPath: originalTranscriptPath == previousOriginalTranscriptPath ? nil : originalTranscriptPath,
                        refinedTranscriptPath: nil,
                        audioPath: audioPath == previousAudioPath ? nil : audioPath,
                        activeJSONLPath: nil,
                        appSupportRoot: archiveWriter.appSupportRoot
                    )
                } catch {
                    Self.log.error("Failed to clean up aborted offline meeting files: \(error.localizedDescription, privacy: .public)")
                }
                return .failed(resetNotchUI: false)
            }
        }

        if isContinuationSession && markdownPath == nil {
            if archiveWrite.didCopyRecordingToArchive,
               let audioPath,
               audioPath != previousAudioPath {
                try? DataStore.removeMeetingFiles(
                    markdownPath: nil,
                    originalTranscriptPath: nil,
                    refinedTranscriptPath: nil,
                    audioPath: audioPath,
                    activeJSONLPath: nil,
                    appSupportRoot: archiveWriter.appSupportRoot
                )
            }
            return .failed(resetNotchUI: true)
        }

        let mergeMeeting: @Sendable (ModelContext) -> Bool = { context in
            var descriptor = FetchDescriptor<MeetingEntry>(
                predicate: #Predicate { $0.id == meetingID }
            )
            descriptor.fetchLimit = 1
            let existing = try? context.fetch(descriptor).first
            if isOfflineSyncImport {
                // Never resurrect a meeting that was deleted or tombstoned during transcription,
                // never overwrite a meeting whose audio/transcript was superseded by a newer sync,
                // and merge ONLY transcription-derived fields so newer live title/notes survive.
                guard let entry = existing,
                      entry.syncDeletedAt == nil,
                      entry.needsRemoteTranscription == true,
                      !hasWinningTombstoneForRow(
                          entry.syncUpdatedAt ?? entry.endedAt ?? entry.startedAt,
                          entry.syncDeletedAt,
                          entry.sourceDeviceID
                      ) else {
                    return false
                }
                if let input, !input.matches(entry) { return false }
                entry.wordCount = wordCount
                entry.durationSeconds = durationSeconds > 0 ? durationSeconds : entry.durationSeconds
                entry.activeJSONLPath = nil
                entry.markdownPath = markdownPath
                if entry.originalTranscriptPath == nil {
                    entry.originalTranscriptPath = originalTranscriptPath
                }
                if let archivedAudioPath = audioPath, !archivedAudioPath.isEmpty {
                    entry.audioPath = archivedAudioPath
                    entry.audioOmittedByPolicy = nil
                } else if cleaned.recordingURL == nil {
                    entry.audioPath = nil
                    entry.expectedAudioSHA256 = nil
                    entry.audioOmittedByPolicy = true
                }
                if !cleaned.speakerAliases.isEmpty {
                    var mergedAliases = entry.speakerAliases
                    for (k, v) in cleaned.speakerAliases where mergedAliases[k] == nil {
                        mergedAliases[k] = v
                    }
                    entry.speakerAliases = mergedAliases
                }
                entry.enhancedNotes = enhancedMarkdown
                entry.enhancedNotesEngine = enhancedEngine
                entry.summary = entry.summary ?? initialSummary
                entry.actionItemsJSON = actionItemsJSON ?? entry.actionItemsJSON
                entry.offlineSyncOnly = true
                entry.syncUpdatedAt = Date()
                entry.syncDeletedAt = nil
                entry.sourceDeviceID = localDeviceIDForSession
                entry.needsRemoteTranscription = false
                return true
            }

            let entry: MeetingEntry
            if let existing {
                if isContinuationSession && (existing.syncDeletedAt != nil || hasBlockingTombstone() || !deletionEpochUnchanged()) {
                    return false
                }
                entry = existing
            } else {
                if isContinuationSession && (hasBlockingTombstone() || !deletionEpochUnchanged()) {
                    return false
                }
                entry = MeetingEntry(id: meetingID, startedAt: cleaned.startedAt)
                context.insert(entry)
            }
            entry.startedAt = cleaned.startedAt
            entry.endedAt = endedAt
            entry.detectedApp = detectedApp
            entry.customTitle = customTitle
            entry.durationSeconds = durationSeconds
            entry.wordCount = wordCount
            entry.activeJSONLPath = nil
            entry.userNotes = userNotes
            entry.postMeetingNotes = postMeetingNotes
            entry.audioPath = audioPath
            entry.markdownPath = markdownPath
            if isContinuationSession {
                // Clear stale Part 1 originalTranscriptPath if Part 2 refresh failed so future
                // continuations read the updated markdownPath instead of an outdated original.
                entry.originalTranscriptPath = originalTranscriptPath
                entry.refinedTranscriptPath = nil
                entry.refinedTranscriptModel = nil
                entry.refinedTranscriptUpdatedAt = nil
                entry.preRefinementSummary = nil
                entry.hasPreRefinementSummaryBackup = nil
                if isOfflineSyncMeeting {
                    entry.offlineSyncOnly = true
                }
            } else if entry.originalTranscriptPath == nil {
                entry.originalTranscriptPath = originalTranscriptPath
            }
            entry.applyCaptureContext(captureContext)
            entry.speakerAliases = cleaned.speakerAliases
            entry.templateID = resolvedTemplateID
            entry.folderID = latestFolderID ?? entry.folderID
            entry.enhancedNotes = enhancedMarkdown
            entry.enhancedNotesEngine = enhancedEngine
            entry.summary = initialSummary
            entry.actionItemsJSON = actionItemsJSON
            entry.bookmarksJSON = cleaned.bookmarks.isEmpty ? nil : bookmarksJSON
            entry.screenScenesJSON = cleaned.screenScenes.isEmpty ? nil : screenScenesJSON
            entry.syncUpdatedAt = Date()
            entry.syncDeletedAt = nil
            entry.sourceDeviceID = localDeviceIDForSession
            entry.needsRemoteTranscription = false
            return true
        }
        let didSaveMeetingRow: Bool
        if isOfflineSyncImport {
            // Commit on the same actor as incoming sync edits, with no suspension between
            // the live revision check, field merge and save.
            if let context = dataStore.context, dataStore.saveChanges(), mergeMeeting(context) {
                didSaveMeetingRow = dataStore.saveChanges()
                if !didSaveMeetingRow { context.rollback() }
            } else {
                didSaveMeetingRow = false
            }
        } else {
            didSaveMeetingRow = await dataStore.performBackgroundWrite(mergeMeeting) ?? false
        }

        if !didSaveMeetingRow {
            if isContinuationSession,
               let observedTombstone = localMeetingSyncManager.winningMeetingTombstone(
                   for: meetingID,
                   overRowUpdatedAt: baselineUpdatedAt,
                   rowDeletedAt: nil,
                   rowSourceDeviceID: baselineSourceDeviceID
               ) {
                await cleanUpTombstonedContinuationLocked(
                    meetingID: meetingID,
                    expectedTombstone: observedTombstone,
                    removeArchiveFiles: true,
                    writtenMarkdownPath: writtenMarkdownPathForCleanup,
                    writtenOriginalPath: writtenOriginalPathForCleanup,
                    writtenAudioPath: writtenAudioPathForCleanup
                )
                return .abortedTombstoned
            }
            if isContinuationSession && !deletionEpochUnchanged() {
                await archiveWriter.rollbackNewlyCreatedMeetingFiles(archiveWrite)
                return .abortedSupersededByPeer
            }
            if isOfflineSyncImport {
                do {
                    try DataStore.removeMeetingFiles(
                        markdownPath: markdownPath == previousMarkdownPath ? nil : markdownPath,
                        originalTranscriptPath: originalTranscriptPath == previousOriginalTranscriptPath ? nil : originalTranscriptPath,
                        refinedTranscriptPath: nil,
                        audioPath: audioPath == previousAudioPath ? nil : audioPath,
                        activeJSONLPath: nil,
                        appSupportRoot: archiveWriter.appSupportRoot
                    )
                } catch {
                    Self.log.error("Failed to clean up unsaved offline meeting files: \(error.localizedDescription, privacy: .public)")
                }
            }
            return .failed(resetNotchUI: true)
        }

        continuationPriorEndedAt.removeValue(forKey: meetingID)
        continuationStartDeletionEpoch.removeValue(forKey: meetingID)
        continuationBaselineRevision.removeValue(forKey: meetingID)
        activeSessionStartDeletionEpoch.removeValue(forKey: meetingID)
        if isContinuationSession {
            let archiveRootURL = archiveWriter.appSupportRoot
            if let previousAudioPath, let audioPath, previousAudioPath != audioPath {
                let staleAudioURL = ArchiveWriter.resolveAppSupportPath(
                    previousAudioPath,
                    appSupportRoot: archiveRootURL
                )
                await Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: staleAudioURL)
                }.value
            }
            if previousRefinedTranscriptPath != nil {
                let archivePath = previousMarkdownPath ?? markdownPath
                await Task.detached(priority: .utility) {
                    try? ArchiveWriter.removeRefinedOverlays(
                        archivePath: archivePath,
                        refinedTranscriptPath: previousRefinedTranscriptPath,
                        originalTranscriptPath: previousOriginalTranscriptPath,
                        appSupportRoot: archiveRootURL
                    )
                }.value
            }
            if let savedEntry = dataStore.meetingEntry(id: meetingID) {
                feedManager.record(savedEntry)
            }
        }
        return .saved(
            didCopyRecordingToArchive: archiveWrite.didCopyRecordingToArchive,
            isOfflineSyncMeeting: isOfflineSyncMeeting
        )
    }

    private func wireMeetingContextDetector() {
        meetingContextDetector.onMeetingPrimed = { [weak self] _ in
            guard let self,
                  !self.isRecording,
                  !self.isStartingRecording,
                  !self.settingsManager.hipaaMode
            else {
                return
            }
            await AIEngineService.prewarmCapabilityCache(settings: self.settingsManager)
        }

        meetingContextDetector.onMeetingJoined = { [weak self] detectedMeeting in
            guard let self,
                  let manager = self.meetingRecorderManager,
                  !manager.isStartingSession,
                  !self.isLocalCaptureSuppressingMeetingAutomation
            else {
                return
            }
            if manager.isRecording {
                if self.shouldHandoffActiveMeeting(to: detectedMeeting) {
                    await self.handoffToNewDetectedMeeting(detectedMeeting)
                }
                return
            }
            if manager.isFinalizing {
                self.scheduleMeetingRejoinAfterFinalization(detectedMeeting)
                return
            }
            await self.autoStartDetectedMeeting(detectedMeeting)
        }

        meetingContextDetector.onMeetingDetected = { [weak self] detectedMeeting in
            guard let self,
                  let recorder = self.meetingRecorderManager,
                  !recorder.isRecording,
                  !recorder.isStartingSession,
                  !recorder.isFinalizing,
                  !self.isLocalCaptureSuppressingMeetingAutomation,
                  self.settingsManager.meetingJoinPromptEnabled
            else {
                return
            }

            self.analyticsManager.capture("meeting_detected", properties: [
                "app_name": detectedMeeting.app.name,
                "has_calendar_hint": detectedMeeting.calendarHint != nil
            ])
            let match = await self.meetingContinuationMatch(for: detectedMeeting)
            guard !recorder.isRecording,
                  !recorder.isStartingSession,
                  !recorder.isFinalizing,
                  !self.isLocalCaptureSuppressingMeetingAutomation
            else {
                return
            }
            if let match {
                self.presentDetectedMeetingCompanion(
                    detectedMeeting,
                    manager: recorder,
                    continuableMatch: match
                )
            }
            await self.meetingPromptNotifier.deliverPrompt(
                for: detectedMeeting,
                continuingMeetingID: match?.entryID,
                continuingMeetingTitle: match?.title
            )
        }

        meetingContextDetector.onDetectedMeetingCleared = { [weak self] in
            guard let self,
                  self.meetingContextDetector.currentMeeting == nil,
                  self.meetingCompanionState.phase == .detecting else {
                return
            }
            self.meetingScratchpadWindowController.close()
        }

        meetingContextDetector.onLifecycleMeetingUpdated = { [weak self] updatedMeeting in
            guard let self,
                  let activeMeetingLifecycleContext = self.activeMeetingLifecycleContext,
                  activeMeetingLifecycleContext.matchesLifecycleIdentity(of: updatedMeeting)
            else {
                return
            }

            // The call closed and another one started in the same app (back-
            // to-back calls in one browser): end the old recording rather
            // than let the rejoin buffer merge the two, then start the new one.
            if let pending = self.pendingMeetingAutoStop,
               Self.isStrongAutoStopReason(pending.reason),
               let pendingMeeting = pending.meeting,
               !pendingMeeting.isSameCall(as: updatedMeeting) {
                await self.finishClosedMeetingStop(pending)
                if self.settingsManager.meetingAutoStartEnabled,
                   !updatedMeeting.isPreJoinLobby,
                   MeetingContextDetector.shouldAutoStart(updatedMeeting) {
                    await self.startOrQueueDetectedMeetingAfterStop(
                        updatedMeeting,
                        allowAutoContinuation: false
                    )
                }
                return
            }
            if !activeMeetingLifecycleContext.isSameCall(as: updatedMeeting),
               self.shouldHandoffActiveMeeting(to: updatedMeeting) {
                await self.handoffToNewDetectedMeeting(updatedMeeting)
                return
            }
            self.cancelPendingMeetingAutoStop()
            self.autoStopWaivedMeeting = nil
            self.activeMeetingLifecycleContext = updatedMeeting
            self.lastTrackedLifecycleSignal = .active(updatedMeeting)
            if !self.settingsManager.labsSmartAutoStopEnabled {
                self.autoStopShadowTracker.noteActiveLifecycle()
            }
        }

        meetingContextDetector.shouldEndTrackedMeeting = { [weak self] candidate in
            guard let self else { return false }
            return await self.shouldAutoStopMeeting(for: candidate)
        }

        meetingContextDetector.onMeetingLeft = { [weak self] detectedMeeting, lifecycleSignal in
            guard let self,
                  let manager = self.meetingRecorderManager,
                  manager.isRecording,
                  !manager.isFinalizing,
                  self.settingsManager.meetingAutoStopEnabled
            else {
                return
            }

            guard let activeMeetingLifecycleContext = self.activeMeetingLifecycleContext,
                  activeMeetingLifecycleContext.matchesLifecycleIdentity(of: detectedMeeting)
            else {
                return
            }

            let reason = self.approvedMeetingAutoStopReason
                ?? Self.defaultAutoStopReason(for: lifecycleSignal)
            let approvedCandidate = self.approvedMeetingAutoStopCandidate
            self.approvedMeetingAutoStopReason = nil
            self.approvedMeetingAutoStopCandidate = nil
            self.cancelPendingMeetingAutoStop()
            self.stopMeetingAutoStopMonitor()
            self.silenceFailsafeWaivedForSessionID = nil
            self.analyticsManager.capture(
                "meeting_auto_stopped",
                properties: self.meetingAutoStopAnalyticsProperties(
                    detectedMeeting: detectedMeeting,
                    lifecycleSignal: lifecycleSignal,
                    reason: reason,
                    manager: manager,
                    cameraActive: approvedCandidate?.isCameraActive
                )
            )
            self.recordAutoStopContext(
                sessionID: manager.activeSession?.id,
                reason: reason,
                appName: detectedMeeting.app.name
            )
            self.meetingContextDetector.clearPromptCooldown()
            await self.stopMeetingRecording(isAutoStop: true)
        }
    }

    private func autoStartDetectedMeeting(
        _ detectedMeeting: MeetingContextDetector.DetectedMeeting,
        allowAutoContinuation: Bool = true
    ) async {
        guard let manager = meetingRecorderManager,
              !manager.isRecording,
              !manager.isStartingSession,
              !manager.isFinalizing,
              !isLocalCaptureSuppressingMeetingAutomation
        else {
            return
        }
        analyticsManager.capture("meeting_auto_started", properties: [
            "app_name": detectedMeeting.app.name,
            "has_calendar_hint": detectedMeeting.calendarHint != nil
        ])
        await startMeetingRecording(
            detectedApp: detectedMeeting.app,
            lifecycleMeeting: detectedMeeting,
            recordingOriginOverride: .automatic,
            startOrigin: .automatic,
            allowAutoContinuation: allowAutoContinuation
        )
    }

    private func scheduleMeetingRejoinAfterFinalization(
        _ detectedMeeting: MeetingContextDetector.DetectedMeeting,
        allowAutoContinuation: Bool = true
    ) {
        pendingRejoinMeetingTask?.cancel()
        pendingRejoinMeetingTask = Task { @MainActor [weak self] in
            guard let self, let manager = self.meetingRecorderManager else { return }
            await manager.waitForFinalization()
            guard !Task.isCancelled else { return }
            self.pendingRejoinMeetingTask = nil
            await self.autoStartDetectedMeeting(
                detectedMeeting,
                allowAutoContinuation: allowAutoContinuation
            )
        }
    }

    private func startOrQueueDetectedMeetingAfterStop(
        _ detectedMeeting: MeetingContextDetector.DetectedMeeting,
        allowAutoContinuation: Bool
    ) async {
        guard let manager = meetingRecorderManager,
              !manager.isRecording,
              !manager.isStartingSession,
              !isLocalCaptureSuppressingMeetingAutomation
        else {
            return
        }
        if manager.isFinalizing {
            scheduleMeetingRejoinAfterFinalization(
                detectedMeeting,
                allowAutoContinuation: allowAutoContinuation
            )
            return
        }
        await autoStartDetectedMeeting(
            detectedMeeting,
            allowAutoContinuation: allowAutoContinuation
        )
    }

    private func shouldHandoffActiveMeeting(
        to incoming: MeetingContextDetector.DetectedMeeting,
        now: Date = Date()
    ) -> Bool {
        guard settingsManager.meetingAutoStopEnabled,
              settingsManager.meetingAutoStartEnabled,
              !isLocalCaptureSuppressingMeetingAutomation,
              !incoming.isPreJoinLobby,
              !incoming.isMicOnlyFallback,
              !incoming.isCalendarOnly,
              MeetingContextDetector.shouldAutoStart(incoming),
              let active = activeMeetingLifecycleContext,
              !active.isSameCall(as: incoming)
        else {
            return false
        }

        if pendingMeetingAutoStop != nil {
            return true
        }

        let sameBundle = active.app.bundleID.caseInsensitiveCompare(incoming.app.bundleID) == .orderedSame
        if !sameBundle {
            let incomingHasMic = meetingContextDetector.isBundleIDHoldingMicrophone(incoming.app.bundleID)
            let activeHasMic = meetingContextDetector.isBundleIDHoldingMicrophone(active.app.bundleID)
            return incomingHasMic && !activeHasMic
        }

        if let urlA = MeetingContextDetector.normalizedLifecycleURL(
            active.browserURL ?? active.calendarHint?.conferencingURL
        ),
           let urlB = MeetingContextDetector.normalizedLifecycleURL(
               incoming.browserURL ?? incoming.calendarHint?.conferencingURL
           ),
           urlA != urlB {
            return true
        }

        if let calA = active.calendarHint?.id.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
           let calB = incoming.calendarHint?.id.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
           calA.caseInsensitiveCompare(calB) != .orderedSame {
            if let endDate = active.calendarHint?.endDate {
                return now >= endDate.addingTimeInterval(-120)
            }
            return true
        }

        return false
    }

    private func handoffToNewDetectedMeeting(
        _ newMeeting: MeetingContextDetector.DetectedMeeting
    ) async {
        guard let manager = meetingRecorderManager,
              manager.isRecording,
              !manager.isFinalizing,
              let activeMeeting = activeMeetingLifecycleContext
        else {
            return
        }

        let reason = pendingMeetingAutoStop?.reason ?? .strongLifecycleEnd
        approvedMeetingAutoStopReason = nil
        approvedMeetingAutoStopCandidate = nil
        cancelPendingMeetingAutoStop()
        stopMeetingAutoStopMonitor()
        silenceFailsafeWaivedForSessionID = nil
        meetingContextDetector.recordCompletedMeeting(activeMeeting)
        analyticsManager.capture(
            "meeting_auto_stopped",
            properties: meetingAutoStopAnalyticsProperties(
                detectedMeeting: activeMeeting,
                lifecycleSignal: .strongEndSignal,
                reason: reason,
                manager: manager,
                cameraActive: nil
            )
        )
        recordAutoStopContext(
            sessionID: manager.activeSession?.id,
            reason: reason,
            appName: activeMeeting.app.name
        )
        meetingContextDetector.clearPromptCooldown()
        await stopMeetingRecording(isAutoStop: true)
        await startOrQueueDetectedMeetingAfterStop(
            newMeeting,
            allowAutoContinuation: false
        )
    }

    private static func isCleanAutoStopReason(_ reason: MeetingAutoStopEvaluator.StopReason?) -> Bool {
        guard let reason else { return false }
        switch reason {
        case .strongLifecycleEndWithFarewell,
             .trackedAppAudioEndedWithFarewell,
             .calendarInactivity,
             .aloneInCall:
            return true
        case .strongLifecycleEnd,
             .weakLifecycleInactivity,
             .trackedAppAudioEnded,
             .continuousSilence:
            return false
        }
    }

    private static func isStrongAutoStopReason(_ reason: MeetingAutoStopEvaluator.StopReason) -> Bool {
        reason == .strongLifecycleEnd || reason == .strongLifecycleEndWithFarewell
    }

    private func recordAutoStopContext(
        sessionID: UUID?,
        reason: MeetingAutoStopEvaluator.StopReason,
        appName: String?
    ) {
        lastAutoStoppedMeetingID = sessionID
        lastAutoStoppedAt = Date()
        lastAutoStoppedReason = reason
        lastAutoStoppedAppName = appName
    }

    private func shouldAutoStopMeeting(
        for candidate: MeetingContextDetector.MeetingEndCandidate
    ) async -> Bool {
        guard let manager = meetingRecorderManager,
              manager.isRecording,
              !manager.isFinalizing,
              settingsManager.meetingAutoStopEnabled,
              let activeMeetingLifecycleContext,
              activeMeetingLifecycleContext.matchesLifecycleIdentity(of: candidate.meeting)
        else {
            cancelPendingMeetingAutoStop()
            return false
        }
        if let autoStopWaivedMeeting, autoStopWaivedMeeting.matchesLifecycleIdentity(of: candidate.meeting) {
            return false
        }

        let now = Date()
        let pending = pendingMeetingAutoStop.flatMap {
            ($0.meeting?.matchesLifecycleIdentity(of: candidate.meeting) ?? false) ? $0 : nil
        }
        // A confirmed close keeps counting down even if a later check reads
        // weaker (you switched away from the call's ended page); only seeing
        // the call live again cancels it.
        let closedEarlier = pending.map { Self.isStrongAutoStopReason($0.reason) } ?? false
        let signal: MeetingContextDetector.LifecycleSignal = closedEarlier ? .strongEndSignal : candidate.lifecycleSignal
        lastTrackedLifecycleSignal = signal
        // A close gets the full rejoin buffer, not what's left of an earlier
        // inactivity countdown.
        let pendingStartedAt: Date? = {
            guard let pending else { return nil }
            if case .strongEndSignal = signal, !Self.isStrongAutoStopReason(pending.reason) { return nil }
            return pending.startedAt
        }()
        let silenceWaived = manager.activeSession.map { $0.id == silenceFailsafeWaivedForSessionID } ?? false
        let continuousSilence = silenceWaived ? nil : meetingContinuousSilenceSeconds(manager: manager, now: now)
        let sustainedSilence = silenceWaived ? nil : manager.secondsOfSustainedSilence(now: now)
        let sustainedMicSilence = silenceWaived ? nil : manager.secondsOfSustainedMicSilence(now: now)
        let trackedAppHoldingMic = meetingContextDetector.isBundleIDHoldingMicrophone(candidate.meeting.app.bundleID)
        let trackedAppProducingOutput = meetingContextDetector.trackedAppOutputState(for: candidate.meeting.app.bundleID)
        let isRoomMode = manager.captureMode == .room
        let smartAutoStopEnabled = settingsManager.labsSmartAutoStopEnabled
        let closure = MeetingTranscriptClosureDetector.assess(utterances: manager.liveUtterances, now: now)
        let dropClosure = pendingStartedAt.map {
            MeetingTranscriptClosureDetector.assess(utterances: manager.liveUtterances, now: $0)
        }
        let hasMutualFarewell = closure.hasMutualFarewell || (dropClosure?.hasMutualFarewell ?? false)
        let hasGlitchVeto = closure.hasGlitchVeto || (dropClosure?.hasGlitchVeto ?? false)
        let hadDropAtPendingStart = pendingStartedAt.map {
            meetingNetworkDropMonitor.hadRecentNetworkDrop(within: 15, now: $0)
        } ?? false
        let recentNetworkDrop = meetingNetworkDropMonitor.hadRecentNetworkDrop(within: 15, now: now) || hadDropAtPendingStart
        let snapshot = MeetingAutoStopEvaluator.Snapshot(
            lifecycleSignal: signal,
            cameraActive: candidate.isCameraActive,
            systemAudioSilent: manager.isSystemAudioQuietOrSilent,
            secondsSinceLastUtterance: manager.secondsSinceLastUtterance(now: now),
            secondsSinceLastMicUtterance: manager.secondsSinceLastMicUtterance(now: now),
            recordingDuration: manager.effectiveRecordingElapsed(now: now),
            calendarPastEndGrace: MeetingContextDetector.calendarSuggestsMeetingEnded(candidate.meeting, now: now),
            pendingStopStartedAt: pendingStartedAt,
            now: now,
            isPaused: manager.isPaused,
            trackedAppHoldingMic: trackedAppHoldingMic,
            trackedAppProducingOutput: trackedAppProducingOutput,
            continuousSilenceSeconds: continuousSilence,
            sustainedSilenceSeconds: sustainedSilence,
            sustainedMicSilenceSeconds: sustainedMicSilence,
            isRoomMode: isRoomMode,
            smartAutoStopEnabled: smartAutoStopEnabled,
            recentAudioDeviceSwitch: meetingContextDetector.hadRecentAudioDeviceSwitch(now: now),
            recentNetworkDrop: recentNetworkDrop,
            hasMutualFarewell: hasMutualFarewell,
            hasGlitchVeto: hasGlitchVeto,
            aloneInCall: meetingContextDetector.isAloneInTrackedCall
        )

        if !smartAutoStopEnabled {
            autoStopShadowTracker.recordSpeechActivity(
                micUtteranceAt: manager.lastMicUtteranceAt,
                anyUtteranceAt: manager.lastUtteranceAt
            )
            autoStopShadowTracker.evaluate(
                snapshot: snapshot,
                appName: candidate.meeting.app.name,
                now: now
            )
        }

        switch MeetingAutoStopEvaluator.evaluate(snapshot) {
        case .keepRecording:
            cancelPendingMeetingAutoStop()
            return false
        case .pendingStop(let reason):
            armPendingMeetingAutoStop(
                meeting: candidate.meeting,
                reason: reason,
                startedAt: pendingStartedAt ?? now,
                graceSeconds: MeetingAutoStopEvaluator.effectiveGrace(for: reason, snapshot: snapshot)
            )
            return false
        case .stop(let reason):
            approvedMeetingAutoStopReason = reason
            approvedMeetingAutoStopCandidate = candidate
            return true
        }
    }

    private func meetingContinuousSilenceSeconds(
        manager: MeetingRecorderManager,
        now: Date
    ) -> TimeInterval? {
        guard let silenceDuration = manager.secondsOfContinuousSilence(now: now) else {
            return nil
        }
        if let sinceUtterance = manager.secondsSinceLastUtterance(now: now) {
            return min(silenceDuration, sinceUtterance)
        }
        return min(silenceDuration, manager.effectiveRecordingElapsed(now: now))
    }

    private func armPendingMeetingAutoStop(
        meeting: MeetingContextDetector.DetectedMeeting?,
        reason: MeetingAutoStopEvaluator.StopReason,
        startedAt: Date,
        graceSeconds: TimeInterval? = nil
    ) {
        let resolvedGrace = graceSeconds ?? MeetingAutoStopEvaluator.grace(for: reason)
        let sameMeeting: Bool = {
            switch (pendingMeetingAutoStop?.meeting, meeting) {
            case (nil, nil):
                return true
            case (let lhs?, let rhs?):
                return lhs.matchesLifecycleIdentity(of: rhs)
            default:
                return false
            }
        }()
        if let pendingMeetingAutoStop,
           sameMeeting,
           pendingMeetingAutoStop.startedAt == startedAt,
           pendingMeetingAutoStop.reason == reason,
           pendingMeetingAutoStop.graceSeconds == resolvedGrace {
            if pendingMeetingAutoStopRefreshTask == nil {
                schedulePendingMeetingAutoStopRefresh(startedAt: startedAt, grace: resolvedGrace)
            }
            return
        }

        pendingMeetingAutoStop = PendingMeetingAutoStop(
            meeting: meeting,
            reason: reason,
            startedAt: startedAt,
            graceSeconds: resolvedGrace
        )
        schedulePendingMeetingAutoStopRefresh(startedAt: startedAt, grace: resolvedGrace)
    }

    private func schedulePendingMeetingAutoStopRefresh(startedAt: Date, grace: TimeInterval) {
        pendingMeetingAutoStopRefreshTask?.cancel()
        pendingMeetingAutoStopRefreshTask = Task { @MainActor [weak self] in
            let remaining = max(0.05, startedAt.addingTimeInterval(grace).timeIntervalSinceNow + 0.05)
            let nanoseconds = UInt64(remaining * 1_000_000_000)
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.pendingMeetingAutoStopRefreshTask = nil
            await self?.meetingContextDetector.refreshLifecycleTracking()
            await self?.finishExpiredClosedMeetingStop()
            await self?.evaluateUniversalAutoStopMonitorTick()
        }
    }

    private func startMeetingAutoStopMonitor() {
        meetingAutoStopMonitorTask?.cancel()
        meetingAutoStopMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(6))
                guard let self, !Task.isCancelled else { return }
                await self.evaluateUniversalAutoStopMonitorTick()
            }
        }
    }

    private func stopMeetingAutoStopMonitor() {
        meetingAutoStopMonitorTask?.cancel()
        meetingAutoStopMonitorTask = nil
    }

    private func evaluateUniversalAutoStopMonitorTick(now: Date = Date()) async {
        guard let manager = meetingRecorderManager,
              manager.isRecording,
              !manager.isFinalizing,
              settingsManager.meetingAutoStopEnabled
        else {
            stopMeetingAutoStopMonitor()
            return
        }

        if activeMeetingLifecycleContext == nil,
           let attached = await meetingContextDetector.detectActiveMeetingForLazyAttachment(),
           manager.isRecording,
           !manager.isFinalizing {
            activeMeetingLifecycleContext = attached
            lastTrackedLifecycleSignal = .active(attached)
            meetingContextDetector.beginLifecycleTracking(for: attached)
            await meetingContextDetector.refreshLifecycleTracking()
        }

        guard manager.isRecording, !manager.isFinalizing else { return }
        let smartAutoStopEnabled = settingsManager.labsSmartAutoStopEnabled
        if !smartAutoStopEnabled {
            autoStopShadowTracker.recordSpeechActivity(
                micUtteranceAt: manager.lastMicUtteranceAt,
                anyUtteranceAt: manager.lastUtteranceAt
            )
        }
        if let sessionID = manager.activeSession?.id,
           silenceFailsafeWaivedForSessionID == sessionID {
            return
        }
        if let existing = pendingMeetingAutoStop, existing.reason != .continuousSilence {
            return
        }

        let continuousSilence = meetingContinuousSilenceSeconds(manager: manager, now: now)
        let sustainedSilence = manager.secondsOfSustainedSilence(now: now)
        let sustainedMicSilence = manager.secondsOfSustainedMicSilence(now: now)
        guard continuousSilence != nil || (smartAutoStopEnabled && (sustainedSilence != nil || sustainedMicSilence != nil)) else {
            if pendingMeetingAutoStop?.reason == .continuousSilence {
                cancelPendingMeetingAutoStop()
            }
            return
        }

        let failsafeLifecycleSignal: MeetingContextDetector.LifecycleSignal =
            activeMeetingLifecycleContext.map { .active($0) } ?? .ambiguous
        let trackedAppHoldingMic = activeMeetingLifecycleContext.map {
            meetingContextDetector.isBundleIDHoldingMicrophone($0.app.bundleID)
        } ?? false
        let trackedAppProducingOutput = activeMeetingLifecycleContext.flatMap {
            meetingContextDetector.trackedAppOutputState(for: $0.app.bundleID)
        }
        let isRoomMode = manager.captureMode == .room
        let closure = MeetingTranscriptClosureDetector.assess(utterances: manager.liveUtterances, now: now)
        let snapshot = MeetingAutoStopEvaluator.Snapshot(
            lifecycleSignal: failsafeLifecycleSignal,
            cameraActive: meetingContextDetector.isCameraActive,
            systemAudioSilent: manager.isSystemAudioQuietOrSilent,
            secondsSinceLastUtterance: manager.secondsSinceLastUtterance(now: now),
            secondsSinceLastMicUtterance: manager.secondsSinceLastMicUtterance(now: now),
            recordingDuration: manager.effectiveRecordingElapsed(now: now),
            calendarPastEndGrace: false,
            pendingStopStartedAt: pendingMeetingAutoStop?.reason == .continuousSilence ? pendingMeetingAutoStop?.startedAt : nil,
            now: now,
            isPaused: manager.isPaused,
            trackedAppHoldingMic: trackedAppHoldingMic,
            trackedAppProducingOutput: trackedAppProducingOutput,
            continuousSilenceSeconds: continuousSilence,
            sustainedSilenceSeconds: sustainedSilence,
            sustainedMicSilenceSeconds: sustainedMicSilence,
            isRoomMode: isRoomMode,
            smartAutoStopEnabled: smartAutoStopEnabled,
            recentAudioDeviceSwitch: meetingContextDetector.hadRecentAudioDeviceSwitch(now: now),
            recentNetworkDrop: meetingNetworkDropMonitor.hadRecentNetworkDrop(within: 15, now: now),
            hasMutualFarewell: closure.hasMutualFarewell,
            hasGlitchVeto: closure.hasGlitchVeto,
            aloneInCall: meetingContextDetector.isAloneInTrackedCall
        )

        if !smartAutoStopEnabled {
            autoStopShadowTracker.evaluate(
                snapshot: snapshot,
                appName: activeMeetingLifecycleContext?.app.name,
                now: now,
                failsafeOnly: true
            )
        }

        switch MeetingAutoStopEvaluator.evaluate(snapshot) {
        case .keepRecording:
            if pendingMeetingAutoStop?.reason == .continuousSilence {
                cancelPendingMeetingAutoStop()
            }
        case .pendingStop(let reason) where reason == .continuousSilence:
            armPendingMeetingAutoStop(
                meeting: activeMeetingLifecycleContext,
                reason: .continuousSilence,
                startedAt: pendingMeetingAutoStop?.startedAt ?? now,
                graceSeconds: MeetingAutoStopEvaluator.effectiveGrace(for: reason, snapshot: snapshot)
            )
        case .stop(let reason) where reason == .continuousSilence:
            cancelPendingMeetingAutoStop()
            let isolatedCallReleased = smartAutoStopEnabled
                && !isRoomMode
                && trackedAppProducingOutput == false
                && !trackedAppHoldingMic
            let silenceForMetric: Int
            if isolatedCallReleased {
                silenceForMetric = Int(sustainedMicSilence ?? sustainedSilence ?? continuousSilence ?? 0)
            } else {
                silenceForMetric = Int(smartAutoStopEnabled ? (sustainedSilence ?? continuousSilence ?? 0) : (continuousSilence ?? 0))
            }
            let appName = activeMeetingLifecycleContext?.app.name ?? "unknown"
            self.analyticsManager.capture(
                "meeting_auto_stopped",
                properties: [
                    "app_name": appName,
                    "reason": reason.rawValue,
                    "lifecycle_signal": MeetingAutoStopEvaluator.lifecycleSignalName(failsafeLifecycleSignal),
                    "continuous_silence_seconds": silenceForMetric,
                    "smart_auto_stop_enabled": smartAutoStopEnabled,
                ]
            )
            self.recordAutoStopContext(
                sessionID: manager.activeSession?.id,
                reason: reason,
                appName: appName
            )
            self.meetingContextDetector.clearPromptCooldown()
            await stopMeetingRecording(isAutoStop: true)
        default:
            break
        }
    }

    /// A closed meeting window can read as "ambiguous" on the next check (the
    /// app is still open, the call isn't), which never re-asks to stop. Once
    /// the rejoin buffer for a closed meeting has run out and nothing brought
    /// the meeting back, stop here.
    private func finishExpiredClosedMeetingStop(now: Date = Date()) async {
        guard let pending = pendingMeetingAutoStop,
              Self.isStrongAutoStopReason(pending.reason),
              let pendingMeeting = pending.meeting,
              now.timeIntervalSince(pending.startedAt) >= pending.graceSeconds,
              let manager = meetingRecorderManager,
              manager.isRecording,
              !manager.isFinalizing,
              settingsManager.meetingAutoStopEnabled,
              let activeMeetingLifecycleContext,
              activeMeetingLifecycleContext.matchesLifecycleIdentity(of: pendingMeeting)
        else { return }
        await finishClosedMeetingStop(pending)
    }

    private func finishClosedMeetingStop(_ pending: PendingMeetingAutoStop) async {
        guard let manager = meetingRecorderManager,
              manager.isRecording,
              !manager.isFinalizing,
              let pendingMeeting = pending.meeting else { return }
        let reason = pending.reason
        cancelPendingMeetingAutoStop()
        analyticsManager.capture(
            "meeting_auto_stopped",
            properties: meetingAutoStopAnalyticsProperties(
                detectedMeeting: pendingMeeting,
                lifecycleSignal: .strongEndSignal,
                reason: reason,
                manager: manager,
                cameraActive: nil
            )
        )
        self.recordAutoStopContext(
            sessionID: manager.activeSession?.id,
            reason: reason,
            appName: pendingMeeting.app.name
        )
        self.meetingContextDetector.clearPromptCooldown()
        await stopMeetingRecording(isAutoStop: true)
    }

    /// "Keep recording" on the closing-meeting notice: forget this close.
    func keepRecordingClosedMeeting() {
        if let pending = pendingMeetingAutoStop {
            let remaining = max(
                0,
                Int(ceil(
                    pending.startedAt
                        .addingTimeInterval(pending.graceSeconds)
                        .timeIntervalSince(Date())
                ))
            )
            let appName = pending.meeting?.app.name
                ?? activeMeetingLifecycleContext?.app.name
                ?? "unknown"
            analyticsManager.capture(
                "meeting_auto_stop_kept",
                properties: [
                    "app_name": appName,
                    "reason": pending.reason.rawValue,
                    "smart_auto_stop_enabled": settingsManager.labsSmartAutoStopEnabled,
                    "seconds_remaining": remaining,
                ]
            )
        }
        if let meeting = pendingMeetingAutoStop?.meeting ?? activeMeetingLifecycleContext {
            autoStopWaivedMeeting = meeting
        }
        if pendingMeetingAutoStop?.reason == .continuousSilence,
           let sessionID = meetingRecorderManager?.activeSession?.id {
            silenceFailsafeWaivedForSessionID = sessionID
        }
        lastTrackedLifecycleSignal = nil
        cancelPendingMeetingAutoStop()
    }

    private func cancelPendingMeetingAutoStop() {
        pendingMeetingAutoStopRefreshTask?.cancel()
        pendingMeetingAutoStopRefreshTask = nil
        pendingMeetingAutoStop = nil
        approvedMeetingAutoStopReason = nil
        approvedMeetingAutoStopCandidate = nil
    }

    private static func defaultAutoStopReason(
        for signal: MeetingContextDetector.LifecycleSignal
    ) -> MeetingAutoStopEvaluator.StopReason {
        switch signal {
        case .strongEndSignal:
            return .strongLifecycleEnd
        case .active, .ambiguous, .weakEndSignal:
            return .weakLifecycleInactivity
        }
    }

    private func meetingAutoStopAnalyticsProperties(
        detectedMeeting: MeetingContextDetector.DetectedMeeting,
        lifecycleSignal: MeetingContextDetector.LifecycleSignal,
        reason: MeetingAutoStopEvaluator.StopReason,
        manager: MeetingRecorderManager,
        cameraActive: Bool?
    ) -> [String: Any] {
        let now = Date()
        var properties: [String: Any] = [
            "app_name": detectedMeeting.app.name,
            "reason": reason.rawValue,
            "lifecycle_signal": MeetingAutoStopEvaluator.lifecycleSignalName(lifecycleSignal),
            "system_audio_silent": manager.isSystemAudioSilent,
            "calendar_past_end": MeetingContextDetector.calendarSuggestsMeetingEnded(detectedMeeting, now: now),
            "smart_auto_stop_enabled": settingsManager.labsSmartAutoStopEnabled,
        ]
        if let trackedAppOutput = meetingContextDetector.trackedAppOutputState(for: detectedMeeting.app.bundleID) {
            properties["tracked_app_output_active"] = trackedAppOutput
        }
        if let secondsSinceLastUtterance = manager.secondsSinceLastUtterance(now: now) {
            properties["seconds_since_last_utterance"] = Int(secondsSinceLastUtterance)
        }
        if let cameraActive {
            properties["camera_active"] = cameraActive
        }
        return properties
    }

    private struct ContinuationRowSnapshot: Sendable {
        let id: UUID
        let startedAt: Date
        let endedAt: Date?
        let durationSeconds: Double
        let speakerAliases: MeetingSpeakerAliasMap
        let audioPath: String?
        let markdownPath: String?
        let originalTranscriptPath: String?
        let userNotes: String
        let postMeetingNotes: String
        let bookmarks: [MeetingBookmark]
        let screenScenes: [MeetingScreenScene]
        let customTitle: String?
        let detectedApp: String?
        let captureContext: MeetingCaptureContext?
        let templateID: String?
        let folderID: String?
        let isPinned: Bool?
        let refinedTranscriptPath: String?
        let activeJSONLPath: String?
        let syncUpdatedAt: Date?
        let syncDeletedAt: Date?
        let sourceDeviceID: String?
        let isPrepEligible: Bool
        let needsRemoteTranscription: Bool?
        let offlineSyncOnly: Bool?
    }

    func recentMeetingContinuationCandidates(limit: Int = 50) async -> [MeetingContinuationMatcher.Candidate] {
        var descriptor = FetchDescriptor<MeetingEntry>(
            predicate: #Predicate { $0.syncDeletedAt == nil && $0.activeJSONLPath == nil },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        let hasWinningTombstone = localMeetingSyncManager.anyWinningMeetingTombstoneChecker()
        return await dataStore.fetchMappedInBackground(descriptor) { entry -> MeetingContinuationMatcher.Candidate? in
            let rowUpdatedAt = entry.syncUpdatedAt ?? entry.endedAt ?? entry.startedAt
            guard !hasWinningTombstone(entry.id, rowUpdatedAt, entry.syncDeletedAt, entry.sourceDeviceID) else {
                return nil
            }
            return MeetingContinuationMatcher.Candidate(entry: entry)
        }.compactMap { $0 }
    }

    func recentMeetingContinuationCandidatesSync(limit: Int = 50) -> [MeetingContinuationMatcher.Candidate] {
        guard let context = dataStore.context else { return [] }
        var descriptor = FetchDescriptor<MeetingEntry>(
            predicate: #Predicate { $0.syncDeletedAt == nil && $0.activeJSONLPath == nil },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        let hasWinningTombstone = localMeetingSyncManager.anyWinningMeetingTombstoneChecker()
        return (try? context.fetch(descriptor).compactMap { entry -> MeetingContinuationMatcher.Candidate? in
            let rowUpdatedAt = entry.syncUpdatedAt ?? entry.endedAt ?? entry.startedAt
            guard !hasWinningTombstone(entry.id, rowUpdatedAt, entry.syncDeletedAt, entry.sourceDeviceID) else {
                return nil
            }
            return MeetingContinuationMatcher.Candidate(entry: entry)
        }) ?? []
    }

    func meetingContinuationMatch(
        for detectedMeeting: MeetingContextDetector.DetectedMeeting,
        now: Date = Date()
    ) async -> MeetingContinuationMatcher.Match? {
        let candidates = await recentMeetingContinuationCandidates()
        let interruptedID = validatedInterruptedMeetingID(now: now)
        let target = MeetingContinuationMatcher.Target(
            calendarEventID: detectedMeeting.calendarHint?.id,
            scheduledStartAt: detectedMeeting.calendarHint?.startDate,
            conferencingURL: detectedMeeting.browserURL ?? detectedMeeting.calendarHint?.conferencingURL,
            detectedAppName: detectedMeeting.app.name,
            interruptedMeetingID: interruptedID,
            lastAutoStoppedMeetingID: lastAutoStoppedMeetingID,
            lastAutoStopWasCleanExit: Self.isCleanAutoStopReason(lastAutoStoppedReason),
            now: now
        )
        return MeetingContinuationMatcher.match(target: target, in: candidates)
    }

    func recentContinuableMeeting(now: Date = Date()) async -> MeetingContinuationMatcher.Match? {
        let candidates = await recentMeetingContinuationCandidates()
        let interruptedID = validatedInterruptedMeetingID(now: now)
        return MeetingContinuationMatcher.mostRecentContinuable(
            in: candidates,
            interruptedMeetingID: interruptedID,
            now: now
        )
    }

    func recentContinuableMeetingSync(now: Date = Date()) -> MeetingContinuationMatcher.Match? {
        let candidates = recentMeetingContinuationCandidatesSync()
        let interruptedID = validatedInterruptedMeetingID(now: now)
        return MeetingContinuationMatcher.mostRecentContinuable(
            in: candidates,
            interruptedMeetingID: interruptedID,
            now: now
        )
    }

    func loadContinuationSeed(for meetingID: UUID) async -> MeetingContinuationSeed? {
        if let initialLive = dataStore.meetingEntry(id: meetingID) {
            guard initialLive.syncDeletedAt == nil,
                  !localMeetingSyncManager.hasWinningMeetingTombstone(
                      for: meetingID,
                      overRowUpdatedAt: initialLive.syncUpdatedAt ?? initialLive.endedAt ?? initialLive.startedAt,
                      rowDeletedAt: initialLive.syncDeletedAt,
                      rowSourceDeviceID: initialLive.sourceDeviceID
                  ) else {
                return nil
            }
        }
        let priorDeletionEpoch = localMeetingSyncManager.meetingDeletionEpoch(for: meetingID)
        var descriptor = FetchDescriptor<MeetingEntry>(
            predicate: #Predicate { $0.id == meetingID }
        )
        descriptor.fetchLimit = 1
        let snapshots = await dataStore.fetchMappedInBackground(descriptor) { entry in
            ContinuationRowSnapshot(
                id: entry.id,
                startedAt: entry.startedAt,
                endedAt: entry.endedAt,
                durationSeconds: entry.durationSeconds,
                speakerAliases: entry.speakerAliases,
                audioPath: entry.audioPath,
                markdownPath: entry.markdownPath,
                originalTranscriptPath: entry.originalTranscriptPath,
                userNotes: entry.userNotes ?? "",
                postMeetingNotes: entry.postMeetingNotes ?? "",
                bookmarks: entry.bookmarks,
                screenScenes: entry.screenScenes,
                customTitle: entry.customTitle,
                detectedApp: entry.detectedApp,
                captureContext: entry.captureContext,
                templateID: entry.templateID,
                folderID: entry.folderID,
                isPinned: entry.isPinned,
                refinedTranscriptPath: entry.refinedTranscriptPath,
                activeJSONLPath: entry.activeJSONLPath,
                syncUpdatedAt: entry.syncUpdatedAt,
                syncDeletedAt: entry.syncDeletedAt,
                sourceDeviceID: entry.sourceDeviceID,
                isPrepEligible: entry.isPrepEligible,
                needsRemoteTranscription: entry.needsRemoteTranscription,
                offlineSyncOnly: entry.offlineSyncOnly
            )
        }
        guard let row = snapshots.first,
              row.activeJSONLPath == nil,
              row.syncDeletedAt == nil,
              !row.isPrepEligible,
              row.needsRemoteTranscription != true
        else {
            return nil
        }
        let rowUpdatedAt = row.syncUpdatedAt ?? row.endedAt ?? row.startedAt
        guard !localMeetingSyncManager.hasWinningMeetingTombstone(
            for: meetingID,
            overRowUpdatedAt: rowUpdatedAt,
            rowDeletedAt: row.syncDeletedAt,
            rowSourceDeviceID: row.sourceDeviceID
        ) else {
            return nil
        }

        let appSupportRoot = archiveWriter.appSupportRoot
        let (priorUtterances, priorAudioURL, priorAudioDuration) = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let transcriptCandidates = [row.originalTranscriptPath, row.markdownPath].compactMap { $0 }
            var markdown = ""
            for relPath in transcriptCandidates {
                let candidateURL = ArchiveWriter.resolveAppSupportPath(relPath, appSupportRoot: appSupportRoot)
                if fm.fileExists(atPath: candidateURL.path),
                   let contents = try? String(contentsOf: candidateURL, encoding: .utf8) {
                    markdown = contents
                    break
                }
            }
            let reconstructed = markdown.isEmpty
                ? []
                : MeetingContinuationMatcher.reconstructPriorUtterances(
                    fromMarkdown: markdown,
                    startedAt: row.startedAt,
                    speakerAliases: row.speakerAliases
                )

            var resolvedAudioURL: URL?
            if let rawAudioPath = row.audioPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawAudioPath.isEmpty {
                let directURL = ArchiveWriter.resolveAppSupportPath(rawAudioPath, appSupportRoot: appSupportRoot)
                if fm.fileExists(atPath: directURL.path) {
                    resolvedAudioURL = directURL
                } else {
                    let fallbackAudioURL = appSupportRoot
                        .appendingPathComponent("audio", isDirectory: true)
                        .appendingPathComponent(rawAudioPath)
                    if fm.fileExists(atPath: fallbackAudioURL.path) {
                        resolvedAudioURL = fallbackAudioURL
                    }
                }
            }
            let duration = resolvedAudioURL.flatMap { MeetingAudioRecorder.audioDurationSeconds(at: $0) }
            return (reconstructed, resolvedAudioURL, duration)
        }.value

        let lastUtteranceOffset = priorUtterances.compactMap(\.mediaOffsetSeconds).max() ?? 0
        let priorRecordedSeconds = max(priorAudioDuration ?? 0, row.durationSeconds, lastUtteranceOffset)
        let sanitizedCaptureContext: MeetingCaptureContext? = row.captureContext.map { ctx in
            if ctx.recordingOrigin == .importedAudio || ctx.recordingOrigin == .manualNotes {
                return MeetingCaptureContext(
                    calendarEventID: ctx.calendarEventID,
                    scheduledStartAt: ctx.scheduledStartAt,
                    scheduledEndAt: ctx.scheduledEndAt,
                    organizerName: ctx.organizerName,
                    attendeeNames: ctx.attendeeNames,
                    attendeeEmails: ctx.attendeeEmails,
                    conferencingURL: ctx.conferencingURL,
                    calendarName: ctx.calendarName,
                    title: ctx.title,
                    recordingOrigin: .manual
                )
            }
            return ctx
        }

        guard !localMeetingSyncManager.hasWinningMeetingTombstone(
                  for: meetingID,
                  overRowUpdatedAt: rowUpdatedAt,
                  rowDeletedAt: row.syncDeletedAt,
                  rowSourceDeviceID: row.sourceDeviceID
              ),
              localMeetingSyncManager.meetingDeletionEpoch(for: meetingID) == priorDeletionEpoch else {
            return nil
        }

        return MeetingContinuationSeed(
            meetingID: row.id,
            originalStartedAt: row.startedAt,
            priorEndedAt: row.endedAt,
            priorRecordedSeconds: priorRecordedSeconds,
            priorAudioDurationSeconds: priorAudioDuration,
            priorUtterances: priorUtterances,
            priorSpeakerAliases: row.speakerAliases,
            priorAudioPath: row.audioPath,
            priorAudioURL: priorAudioURL,
            priorUserNotes: row.userNotes,
            priorPostMeetingNotes: row.postMeetingNotes,
            priorBookmarks: row.bookmarks,
            priorScreenScenes: row.screenScenes,
            priorTitle: row.customTitle,
            priorDetectedApp: row.detectedApp,
            priorCaptureContext: sanitizedCaptureContext,
            priorTemplateID: row.templateID,
            priorFolderID: row.folderID,
            priorIsPinned: row.isPinned,
            priorRefinedTranscriptPath: row.refinedTranscriptPath,
            priorOriginalTranscriptPath: row.originalTranscriptPath,
            isOfflineSyncOnly: row.offlineSyncOnly == true,
            priorDeletionEpoch: priorDeletionEpoch,
            priorSyncUpdatedAt: rowUpdatedAt,
            priorSourceDeviceID: row.sourceDeviceID
        )
    }

    private static func mergedCaptureContext(
        prior: MeetingCaptureContext?,
        incoming: MeetingCaptureContext?,
        resolvedTitle: String?
    ) -> MeetingCaptureContext? {
        guard prior != nil || incoming != nil else { return nil }
        func nonEmpty(_ raw: String?) -> String? {
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        let priorNames = prior?.attendeeNames ?? []
        let priorEmails = prior?.attendeeEmails ?? []
        return MeetingCaptureContext(
            calendarEventID: nonEmpty(prior?.calendarEventID) ?? nonEmpty(incoming?.calendarEventID),
            scheduledStartAt: prior?.scheduledStartAt ?? incoming?.scheduledStartAt,
            scheduledEndAt: prior?.scheduledEndAt ?? incoming?.scheduledEndAt,
            organizerName: nonEmpty(prior?.organizerName) ?? nonEmpty(incoming?.organizerName),
            attendeeNames: priorNames.isEmpty ? (incoming?.attendeeNames ?? []) : priorNames,
            attendeeEmails: priorEmails.isEmpty ? (incoming?.attendeeEmails ?? []) : priorEmails,
            conferencingURL: nonEmpty(prior?.conferencingURL) ?? nonEmpty(incoming?.conferencingURL),
            calendarName: nonEmpty(prior?.calendarName) ?? nonEmpty(incoming?.calendarName),
            title: nonEmpty(resolvedTitle) ?? nonEmpty(prior?.title) ?? nonEmpty(incoming?.title),
            recordingOrigin: prior?.recordingOrigin ?? incoming?.recordingOrigin ?? .manual
        )
    }

    @discardableResult
    func continueMeetingRecording(
        meetingID: UUID,
        detectedApp: MeetingApp? = nil,
        lifecycleMeeting: MeetingContextDetector.DetectedMeeting? = nil,
        startOrigin: MeetingStartOrigin = .app,
        captureModeOverride: MeetingCaptureMode? = nil
    ) async -> Bool {
        guard !isClearingWorkspace, !isSystemSleeping, !isShuttingDown else { return false }
        guard !isRecording, !isStartingRecording, !isFinishingCapture else { return false }
        guard let manager = meetingRecorderManager,
              !manager.isRecording,
              !manager.isStartingSession,
              !manager.isFinalizing
        else {
            return false
        }
        guard let seed = await loadContinuationSeed(for: meetingID) else { return false }
        cancelMeetingContinuationCompetingTasks(for: meetingID)
        let currentDetected = lifecycleMeeting ?? meetingContextDetector.currentMeeting
        let matchingCurrentApp: MeetingApp? = {
            guard let current = currentDetected?.app else { return nil }
            guard let priorName = seed.priorDetectedApp?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !priorName.isEmpty else {
                return current
            }
            return current.name.caseInsensitiveCompare(priorName) == .orderedSame ? current : nil
        }()
        let resolvedApp = detectedApp
            ?? matchingCurrentApp
            ?? seed.priorDetectedApp.map { MeetingApp(bundleID: "", name: $0) }
        await startMeetingRecording(
            detectedApp: resolvedApp,
            lifecycleMeeting: lifecycleMeeting,
            suggestedTitle: seed.priorTitle,
            captureContext: seed.priorCaptureContext,
            startOrigin: startOrigin,
            captureModeOverride: captureModeOverride,
            selectedTemplateID: seed.priorTemplateID,
            allowAutoContinuation: false,
            continuationSeed: seed
        )
        return manager.isRecording
    }

    func resolveAutoContinuationSeed(
        targetConferencingURL: String?,
        initialCaptureContext: MeetingCaptureContext,
        resolvedDetectedApp: MeetingApp?,
        resolvedStartOrigin: MeetingStartOrigin,
        now: Date = Date(),
        defaults: UserDefaults = AppDefaults.suite,
        fetchCandidates: (() async -> [MeetingContinuationMatcher.Candidate])? = nil,
        beforeSeedLoadForTesting: (@MainActor (UUID) async -> Void)? = nil
    ) async -> MeetingContinuationSeed? {
        let allowInterruptedAutoMatch = resolvedStartOrigin != .quickStart
            && initialCaptureContext.calendarEventID == nil
        let hasInitialInterruptedMarker = allowInterruptedAutoMatch
            && validatedInterruptedMeetingID(now: now, defaults: defaults) != nil
        let hasSignals = initialCaptureContext.calendarEventID != nil
            || targetConferencingURL != nil
            || resolvedDetectedApp != nil
            || hasInitialInterruptedMarker
        guard hasSignals else { return nil }

        let candidates: [MeetingContinuationMatcher.Candidate]
        if let fetchCandidates {
            candidates = await fetchCandidates()
        } else {
            candidates = await recentMeetingContinuationCandidates()
        }
        let interruptedMeetingID = allowInterruptedAutoMatch
            ? validatedInterruptedMeetingID(now: now, defaults: defaults)
            : nil
        let cleanAutoStopExit = Self.isCleanAutoStopReason(lastAutoStoppedReason)
        let target = MeetingContinuationMatcher.Target(
            calendarEventID: initialCaptureContext.calendarEventID,
            scheduledStartAt: initialCaptureContext.scheduledStartAt,
            conferencingURL: targetConferencingURL,
            detectedAppName: resolvedDetectedApp?.name,
            interruptedMeetingID: interruptedMeetingID,
            lastAutoStoppedMeetingID: lastAutoStoppedMeetingID,
            lastAutoStopWasCleanExit: cleanAutoStopExit,
            now: now
        )
        guard let match = MeetingContinuationMatcher.match(target: target, in: candidates),
              match.strength == .strong || (match.strength == .rejoin && resolvedStartOrigin == .prompt) else {
            return nil
        }

        let matchRequiresInterruptedMarker: Bool
        if match.isInterrupted {
            let targetWithoutInterrupted = MeetingContinuationMatcher.Target(
                calendarEventID: initialCaptureContext.calendarEventID,
                scheduledStartAt: initialCaptureContext.scheduledStartAt,
                conferencingURL: targetConferencingURL,
                detectedAppName: resolvedDetectedApp?.name,
                interruptedMeetingID: nil,
                lastAutoStoppedMeetingID: lastAutoStoppedMeetingID,
                lastAutoStopWasCleanExit: cleanAutoStopExit,
                now: now
            )
            if let fallbackMatch = MeetingContinuationMatcher.match(target: targetWithoutInterrupted, in: candidates),
               fallbackMatch.entryID == match.entryID,
               fallbackMatch.strength == .strong || (fallbackMatch.strength == .rejoin && resolvedStartOrigin == .prompt) {
                matchRequiresInterruptedMarker = false
            } else {
                matchRequiresInterruptedMarker = true
            }
        } else {
            matchRequiresInterruptedMarker = false
        }

        let epochBeforeSeedLoad = localMeetingSyncManager.meetingDeletionEpoch(for: match.entryID)
        if let beforeSeedLoadForTesting {
            await beforeSeedLoadForTesting(match.entryID)
        }
        guard let loaded = await loadContinuationSeed(for: match.entryID) else {
            if match.isInterrupted {
                _ = validatedInterruptedMeetingID(now: now, defaults: defaults)
            }
            return nil
        }
        guard loaded.priorDeletionEpoch == epochBeforeSeedLoad else {
            if match.isInterrupted {
                InterruptedMeetingMarkerStore.clearIfMatching(meetingID: match.entryID, defaults: defaults)
            }
            return nil
        }
        if matchRequiresInterruptedMarker {
            guard validatedInterruptedMeetingID(now: now, defaults: defaults) == match.entryID else {
                return nil
            }
        }
        return loaded.withRequiresInterruptedMarker(matchRequiresInterruptedMarker)
    }

    @MainActor
    func validateContinuationSeedForStart(
        _ seed: MeetingContinuationSeed,
        now: Date = Date(),
        defaults: UserDefaults = AppDefaults.suite
    ) -> Bool {
        let baselineUpdatedAt = seed.priorSyncUpdatedAt ?? seed.priorEndedAt ?? seed.originalStartedAt
        let isSeedTombstoned = localMeetingSyncManager.hasWinningMeetingTombstone(
            for: seed.meetingID,
            overRowUpdatedAt: baselineUpdatedAt,
            rowDeletedAt: nil,
            rowSourceDeviceID: seed.priorSourceDeviceID
        )
        let epochChanged = seed.priorDeletionEpoch.map {
            localMeetingSyncManager.meetingDeletionEpoch(for: seed.meetingID) != $0
        } ?? false
        if isSeedTombstoned || epochChanged {
            if seed.requiresInterruptedMarker {
                InterruptedMeetingMarkerStore.clearIfMatching(meetingID: seed.meetingID, defaults: defaults)
            }
            return false
        }
        guard let live = dataStore.meetingEntry(id: seed.meetingID),
              live.syncDeletedAt == nil,
              live.activeJSONLPath == nil,
              !live.isPrepEligible,
              live.needsRemoteTranscription != true else {
            if seed.requiresInterruptedMarker {
                InterruptedMeetingMarkerStore.clearIfMatching(meetingID: seed.meetingID, defaults: defaults)
            }
            return false
        }
        let liveUpdatedAt = live.syncUpdatedAt ?? live.endedAt ?? live.startedAt
        guard !localMeetingSyncManager.hasWinningMeetingTombstone(
            for: seed.meetingID,
            overRowUpdatedAt: liveUpdatedAt,
            rowDeletedAt: live.syncDeletedAt,
            rowSourceDeviceID: live.sourceDeviceID
        ) else {
            if seed.requiresInterruptedMarker {
                InterruptedMeetingMarkerStore.clearIfMatching(meetingID: seed.meetingID, defaults: defaults)
            }
            return false
        }
        if let expectedUpdatedAt = seed.priorSyncUpdatedAt {
            let revisionMatches = live.sourceDeviceID == seed.priorSourceDeviceID
                && abs(liveUpdatedAt.timeIntervalSince(expectedUpdatedAt)) < 0.001
            if !revisionMatches {
                if seed.requiresInterruptedMarker {
                    _ = validatedInterruptedMeetingID(now: now, defaults: defaults)
                }
                return false
            }
        }
        if seed.requiresInterruptedMarker {
            guard validatedInterruptedMeetingID(now: now, defaults: defaults) == seed.meetingID else {
                return false
            }
        }
        return true
    }

    func startMeetingRecording(
        detectedApp: MeetingApp? = nil,
        lifecycleMeeting: MeetingContextDetector.DetectedMeeting? = nil,
        suggestedTitle: String? = nil,
        captureContext: MeetingCaptureContext? = nil,
        recordingOriginOverride: MeetingRecordingOrigin? = nil,
        startOrigin: MeetingStartOrigin? = nil,
        captureModeOverride: MeetingCaptureMode? = nil,
        prepEntryID: UUID? = nil,
        selectedTemplateID: String? = nil,
        allowAutoContinuation: Bool = true,
        continuationSeed: MeetingContinuationSeed? = nil
    ) async {
        guard !isClearingWorkspace, !isSystemSleeping, !isShuttingDown else { return }
        guard !isRecording, !isStartingRecording, !isFinishingCapture else { return }
        guard let manager = meetingRecorderManager else { return }
        guard !hasMeetingWarmUpStartupSuppression,
              !manager.isRecording,
              !manager.isStartingSession,
              !manager.isFinalizing else {
            showActiveMeetingCompanion()
            return
        }
        pendingRejoinMeetingTask?.cancel()
        pendingRejoinMeetingTask = nil
        cancelPendingMeetingAutoStop()
        stopMeetingAutoStopMonitor()
        silenceFailsafeWaivedForSessionID = nil
        activeMeetingStartRequest = MeetingStartRequest(
            detectedApp: detectedApp,
            lifecycleMeeting: lifecycleMeeting,
            suggestedTitle: suggestedTitle,
            captureContext: captureContext,
            recordingOriginOverride: recordingOriginOverride,
            startOrigin: startOrigin,
            captureModeOverride: captureModeOverride,
            prepEntryID: prepEntryID,
            selectedTemplateID: selectedTemplateID,
            allowAutoContinuation: allowAutoContinuation,
            continuationSeed: continuationSeed
        )
        lastFailedMeetingRequest = nil
        meetingPromptNotifier.clearPrompt()
        let resolvedLifecycleMeeting = lifecycleMeeting ?? meetingContextDetector.currentMeeting
        if let resolvedLifecycleMeeting {
            meetingPromptNotifier.clearCalendarPrompt(for: resolvedLifecycleMeeting)
        }
        let resolvedDetectedApp = detectedApp ?? resolvedLifecycleMeeting?.app
        let initialCaptureContext = captureContext
            ?? resolvedLifecycleMeeting?.calendarHint?.captureContext(
                origin: recordingOriginOverride ?? .manual,
                titleOverride: suggestedTitle
            )
            ?? .adHoc(title: suggestedTitle, recordingOrigin: recordingOriginOverride ?? .manual)
        let sanitizedOrigin = initialCaptureContext.recordingOrigin == .manualNotes
            ? (recordingOriginOverride ?? .manual)
            : initialCaptureContext.recordingOrigin
        // The meeting belongs to the account signed in when it was asked for.
        let startingAuthSessionID = authManager.activeSessionID
        let prepSeed = await resolvePrepSeed(
            calendarEventID: initialCaptureContext.calendarEventID,
            scheduledStartAt: initialCaptureContext.scheduledStartAt,
            explicitEntryID: prepEntryID
        )
        let resolvedTitle = Self.resolvedRecordingTitle(
            prepCustomTitle: prepSeed?.customTitle,
            suggestedTitle: suggestedTitle,
            captureContextTitle: initialCaptureContext.effectiveTitle
        )
        let initialURL = initialCaptureContext.conferencingURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let detectedBrowserURL = resolvedLifecycleMeeting?.browserURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedConferencingURL = (initialURL?.isEmpty == false ? initialURL : nil)
            ?? (detectedBrowserURL?.isEmpty == false ? detectedBrowserURL : nil)
        let resolvedCaptureContext = MeetingCaptureContext(
            calendarEventID: initialCaptureContext.calendarEventID,
            scheduledStartAt: initialCaptureContext.scheduledStartAt,
            scheduledEndAt: initialCaptureContext.scheduledEndAt,
            organizerName: initialCaptureContext.organizerName,
            attendeeNames: initialCaptureContext.attendeeNames,
            attendeeEmails: initialCaptureContext.attendeeEmails,
            conferencingURL: resolvedConferencingURL,
            calendarName: initialCaptureContext.calendarName,
            title: resolvedTitle ?? initialCaptureContext.title,
            recordingOrigin: sanitizedOrigin
        )
        let resolvedTemplateID = selectedTemplateID
            ?? prepSeed?.templateID
            ?? meetingTemplateStore.suggestedTemplate(
                forTitle: resolvedTitle,
                attendeeCount: resolvedCaptureContext.attendeeNames.count,
                defaultTemplateID: settingsManager.meetingDefaultTemplateID
            ).id
        let resolvedStartOrigin = startOrigin
            ?? MeetingStartOrigin(
                recordingOrigin: resolvedCaptureContext.recordingOrigin,
                isCalendarBacked: resolvedCaptureContext.isCalendarBacked
            )

        var activeContinuationSeed = continuationSeed
        if activeContinuationSeed == nil && prepSeed == nil && allowAutoContinuation {
            let targetConferencingURL = resolvedLifecycleMeeting?.browserURL ?? initialCaptureContext.conferencingURL
            if let loaded = await resolveAutoContinuationSeed(
                targetConferencingURL: targetConferencingURL,
                initialCaptureContext: initialCaptureContext,
                resolvedDetectedApp: resolvedDetectedApp,
                resolvedStartOrigin: resolvedStartOrigin
            ) {
                activeContinuationSeed = loaded
                cancelMeetingContinuationCompetingTasks(for: loaded.meetingID)
            }
        }

        // The bridge token closes the gap before MeetingRecorderManager exposes
        // `isStartingSession`. Publish warm invalidation synchronously, then
        // drain the shared lifecycle queue before meeting capture may open it.
        let meetingStartAttemptID = meetingStartOwnership.begin()
        hasMeetingWarmUpStartupSuppression = true
        audioWarmUpRecoveryCoordinator.cancelPendingActivation()
        audioRecorder.teardownWarmSession()
        setLowLatencyWarmActivity(false)
        defer {
            _ = meetingStartOwnership.finish(meetingStartAttemptID)
            hasMeetingWarmUpStartupSuppression = false
            rewarmIfLowLatency()
            handleMeetingCaptureStateBecameIdle()
        }
        await audioRecorder.waitForWarmSessionTeardown()

        guard canContinueAudioStart(
                  ownsStartAttempt: meetingStartOwnership.owns(meetingStartAttemptID)
              ),
              !Task.isCancelled,
              !isRecording,
              !isStartingRecording,
              !isFinishingCapture,
              !manager.isRecording,
              !manager.isStartingSession,
              !manager.isFinalizing else { return }

        if let seed = activeContinuationSeed, !validateContinuationSeedForStart(seed) {
            if continuationSeed != nil {
                return
            }
            activeContinuationSeed = nil
        }

        let effectiveTitle = activeContinuationSeed?.priorTitle ?? resolvedTitle
        let effectiveCaptureContext = activeContinuationSeed.flatMap { seed in
            Self.mergedCaptureContext(
                prior: seed.priorCaptureContext,
                incoming: resolvedCaptureContext,
                resolvedTitle: effectiveTitle
            )
        } ?? resolvedCaptureContext
        let effectiveTemplateID = selectedTemplateID
            ?? activeContinuationSeed?.priorTemplateID
            ?? resolvedTemplateID
        let initialLiveNotes = activeContinuationSeed?.priorUserNotes ?? prepSeed?.userNotes ?? ""
        let initialPostMeetingNotes = activeContinuationSeed?.priorPostMeetingNotes ?? prepSeed?.postMeetingNotes ?? ""

        manager.notepad.clear()
        let targetSessionID = activeContinuationSeed?.meetingID ?? prepSeed?.id ?? UUID()
        meetingAuthSessionAtStart[targetSessionID] = startingAuthSessionID
        if let seed = activeContinuationSeed {
            continuationPriorEndedAt[seed.meetingID] = seed.priorEndedAt
            continuationStartDeletionEpoch[seed.meetingID] = seed.priorDeletionEpoch
                ?? localMeetingSyncManager.meetingDeletionEpoch(for: seed.meetingID)
            continuationBaselineRevision[seed.meetingID] = (
                seed.priorSyncUpdatedAt ?? seed.priorEndedAt ?? seed.originalStartedAt,
                seed.priorSourceDeviceID
            )
        } else {
            if let folderID = prepSeed?.folderID {
                activeMeetingInitialFolderID[targetSessionID] = folderID
            }
            if let pinned = prepSeed?.isPinned, pinned {
                activeMeetingInitialPinned[targetSessionID] = true
            }
        }
        cancelPendingMeetingSavedDismissal()
        lastSavedMeetingAutoOpened = false
        meetingCompanionState.beginStarting(
            origin: resolvedStartOrigin,
            title: effectiveTitle,
            detectedAppName: resolvedDetectedApp?.name,
            subtitle: effectiveCaptureContext.calendarName ?? resolvedLifecycleMeeting?.windowTitle
        )
        presentMeetingCompanion(manager: manager)
        await manager.startSession(
            sessionID: targetSessionID,
            detectedApp: resolvedDetectedApp,
            suggestedTitle: effectiveTitle,
            captureContext: effectiveCaptureContext,
            captureModeOverride: captureModeOverride,
            initialLiveNotes: initialLiveNotes,
            initialPostMeetingNotes: initialPostMeetingNotes,
            selectedTemplateID: effectiveTemplateID,
            continuation: activeContinuationSeed,
            shouldContinue: { [weak self] in
                guard let self else { return false }
                return self.canContinueAudioStart(
                    ownsStartAttempt: self.meetingStartOwnership.owns(meetingStartAttemptID)
                ) && !Task.isCancelled
            }
        )

        guard canContinueAudioStart(
                  ownsStartAttempt: meetingStartOwnership.owns(meetingStartAttemptID)
              ),
              !Task.isCancelled,
              manager.isRecording else {
            meetingAuthSessionAtStart.removeValue(forKey: targetSessionID)
            if manager.isRecording {
                await manager.discardSession()
            }
            return
        }

        if activeContinuationSeed != nil,
           targetSessionID == lastAutoStoppedMeetingID,
           let stoppedAt = lastAutoStoppedAt {
            let secondsSinceAutoStop = Date().timeIntervalSince(stoppedAt)
            if secondsSinceAutoStop <= MeetingContinuationMatcher.autoStopStrongRejoinWindowSeconds {
                analyticsManager.capture(
                    "meeting_resumed_after_auto_stop",
                    properties: [
                        "seconds_since_auto_stop": max(0, Int(round(secondsSinceAutoStop))),
                        "prior_reason": lastAutoStoppedReason?.rawValue ?? "unknown",
                        "app_name": lastAutoStoppedAppName ?? resolvedDetectedApp?.name ?? "unknown",
                        "smart_auto_stop_enabled": settingsManager.labsSmartAutoStopEnabled,
                        "start_origin": resolvedStartOrigin.rawValue,
                    ]
                )
            }
        }
        lastAutoStoppedMeetingID = nil
        lastAutoStoppedAt = nil
        lastAutoStoppedReason = nil
        lastAutoStoppedAppName = nil
        if activeContinuationSeed != nil {
            InterruptedMeetingMarkerStore.clearIfMatching(meetingID: targetSessionID)
        }
        meetingContextDetector.markMeetingRecorded(for: resolvedLifecycleMeeting)

        notchCoordinator.meetingElapsed = manager.effectiveRecordingElapsed()
        activeMeetingLifecycleContext = resolvedLifecycleMeeting
        lastTrackedLifecycleSignal = resolvedLifecycleMeeting.map { .active($0) }
        autoStopShadowTracker.reset(
            sessionID: targetSessionID,
            isRoomMode: manager.captureMode == .room
        )
        silenceFailsafeWaivedForSessionID = nil
        if settingsManager.meetingAutoStopEnabled {
            if let resolvedLifecycleMeeting {
                meetingContextDetector.beginLifecycleTracking(for: resolvedLifecycleMeeting)
                await meetingContextDetector.refreshLifecycleTracking()
            } else {
                meetingContextDetector.stopLifecycleTracking()
            }
            startMeetingAutoStopMonitor()
        } else {
            meetingContextDetector.stopLifecycleTracking()
            stopMeetingAutoStopMonitor()
        }
    }

    func stopMeetingRecording(isAutoStop: Bool = false) async {
        guard let manager = meetingRecorderManager, !manager.isFinalizing else { return }
        let stoppingSession = manager.activeSession
        if !settingsManager.labsSmartAutoStopEnabled,
           manager.isRecording,
           settingsManager.meetingAutoStopEnabled,
           stoppingSession?.captureContext?.recordingOrigin != .importedAudio {
            let stopNow = Date()
            autoStopShadowTracker.recordSpeechActivity(
                micUtteranceAt: manager.lastMicUtteranceAt,
                anyUtteranceAt: manager.lastUtteranceAt
            )
            let shadowSummary = autoStopShadowTracker.finalize(
                stoppedAt: stopNow,
                recordingDuration: manager.effectiveRecordingElapsed(now: stopNow),
                fallbackAppName: activeMeetingLifecycleContext?.app.name ?? stoppingSession?.detectedApp?.name,
                actualStopWasAuto: isAutoStop
            )
            analyticsManager.captureExtended(
                "meeting_auto_stop_shadow",
                properties: shadowSummary.analyticsProperties()
            )
        }
        if isAutoStop, let stoppingSessionID = stoppingSession?.id {
            autoStoppedMeetingIDsForDeferredCommit.insert(stoppingSessionID)
        }
        pendingRejoinMeetingTask?.cancel()
        pendingRejoinMeetingTask = nil
        cancelPendingMeetingAutoStop()
        stopMeetingAutoStopMonitor()
        silenceFailsafeWaivedForSessionID = nil
        meetingContextDetector.recordCompletedMeeting(activeMeetingLifecycleContext)
        activeMeetingStartRequest = nil
        meetingPromptNotifier.clearPrompt()
        activeMeetingLifecycleContext = nil
        lastTrackedLifecycleSignal = nil
        currentMeetingSystemTransport = nil
        hasWarnedBluetoothThisSession = false
        meetingContextDetector.stopLifecycleTracking()
        lastSavedMeetingAutoOpened = false
        if manager.isRecording {
            activeProcessingMeetingID = stoppingSession?.id
            meetingCompanionState.markProcessing(title: stoppingSession?.suggestedTitle)
            beginMeetingScratchpadProcessing(manager.notepad)
            meetingScratchpadWindowController.hideFloatingWindowOnly()
            meetingFloatingNotesController.closeAndReset()
            if let stoppingID = stoppingSession?.id,
               settingsManager.meetingAutoOpenEnhancedNotes,
               stoppingSession?.captureContext?.recordingOrigin != .importedAudio,
               !isShuttingDown,
               !isClearingWorkspace {
                lastSavedMeetingAutoOpened = true
                openMeetingInWorkspace(id: stoppingID, activate: !isAutoStop)
            }
        }
        // The ears come down the moment Stop is pressed: endSession() keeps the
        // session alive while it finalises, and a click on still-visible ears
        // would read as "recording" again.
        if notchCoordinator.isMeetingRecording {
            notchCoordinator.isMeetingRecording = false
            meetingScratchpadWindowController.refreshEdgeTabVisibility()
        }
        await manager.endSession()
        applyMeetingIndicatorStyle()
        rewarmIfLowLatency()
        handleMeetingCaptureStateBecameIdle()
    }

    /// Puts the recording meeting's indicator where Settings › Meetings says:
    /// the ears beside the notch, or the companion's tab on the right screen
    /// edge. UI only; the capture itself is never touched.
    func applyMeetingIndicatorStyle() {
        let isCapturing = meetingRecorderManager?.isRecording == true
        let showsNotch = settingsManager.meetingIndicatorStyle.showsNotchIndicator(
            notchHidden: settingsManager.notchHidden,
            isCapturing: isCapturing
        )
        if notchCoordinator.isMeetingRecording != showsNotch {
            notchCoordinator.isMeetingRecording = showsNotch
        }
        meetingScratchpadWindowController.refreshEdgeTabVisibility()
    }

    func showActiveMeetingCompanion() {
        guard let manager = meetingRecorderManager,
              let session = manager.activeSession
        else { return }
        // While finalising, the session is still around but no longer recording:
        // keep the companion on "Processing" instead of flipping it back.
        if !manager.isFinalizing {
            meetingCompanionState.markRecording(session: session)
        }
        presentMeetingCompanion(manager: manager)
        meetingScratchpadWindowController.setExpanded(true)
    }

    func toggleMeetingPause() {
        guard let manager = meetingRecorderManager, manager.isRecording else { return }
        if manager.isPaused {
            manager.resumeSession()
        } else {
            manager.pauseSession()
        }
    }

    @discardableResult
    func addMeetingBookmark(label: String? = nil) -> MeetingBookmark? {
        meetingRecorderManager?.addBookmark(label: label)
    }

    func openMeetingInWorkspace(id: UUID, activate: Bool = true) {
        openMeeting(id: id, activate: activate)
    }

    func regenerateEnhancedNotes(
        for entry: MeetingEntry,
        templateID: String? = nil
    ) async -> MeetingEnhancedNotes {
        let resolvedTemplate = meetingTemplateStore.template(
            for: templateID ?? entry.templateID ?? settingsManager.meetingDefaultTemplateID
        )
        let transcriptText = entry.markdownPath.flatMap { path -> String? in
            let url = AppSupportPaths.resonantRoot().appendingPathComponent(path)
            guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return MeetingMarkdownExporter.extractTranscript(from: raw)
        } ?? ""
        let lines = MeetingTranscriptLine.parseLines(fromMarkdownTranscript: transcriptText)
        let humanNotes = [entry.userNotes, entry.postMeetingNotes]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        let context = MeetingIntelligenceContext(
            title: entry.displayTitle,
            startedAt: entry.startedAt,
            durationSeconds: entry.durationSeconds,
            appName: entry.detectedApp,
            attendees: entry.attendeeNames,
            humanNotes: humanNotes,
            enhancedNotes: entry.enhancedNotes,
            transcriptLines: lines,
            bookmarks: entry.bookmarks,
            screenScenes: entry.screenScenes
        )

        let aiMode = settingsManager.aiProcessingModeEnum
        let isOfflineOnly = entry.offlineSyncOnly == true
        let result = await MeetingIntelligenceService.enhance(
            context: context,
            template: resolvedTemplate,
            mode: settingsManager.meetingEnhancementMode,
            allowCloud: false,
            allowAppleIntelligence: !isOfflineOnly && aiMode != .offline,
            convexClient: nil,
            directAIEnhancer: isOfflineOnly ? nil : makeDirectMeetingAIEnhancer()
        )

        entry.templateID = result.templateID
        let merged = Self.mergeActionItemsPreservingCompletion(
            existing: entry.actionItems,
            incoming: result.actionItems,
            enhancedNotes: result.markdown
        )
        entry.enhancedNotes = merged.enhancedNotes
        entry.enhancedNotesEngine = result.engineName
        if let mergedItems = merged.items {
            entry.actionItems = mergedItems
        }
        if entry.summary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            entry.summary = result.summaryLine
        }
        entry.syncUpdatedAt = Date()
        entry.sourceDeviceID = await localMeetingSyncManager.resolvedLocalDeviceID()
        _ = dataStore.saveChanges()
        if let markdownPath = entry.markdownPath, !markdownPath.isEmpty {
            _ = await archiveWriter.rewriteMeetingSection(
                markdownPath: markdownPath,
                heading: "Enhanced Notes",
                body: merged.enhancedNotes,
                standaloneActionItems: entry.actionItems,
                standaloneBookmarks: entry.bookmarks
            )
        }
        if !isOfflineOnly {
            appleNotesSyncManager.scheduleAutoSync(for: entry.id)
        }
        notifyMemorySourceUpdated(type: .meeting, id: entry.id)
        return result
    }

    func askMeetingQuestion(
        for entry: MeetingEntry,
        question: String,
        recipe: MeetingAskRecipe? = nil
    ) async -> MeetingChatMessage {
        let userText = (recipe?.prompt ?? question).trimmingCharacters(in: .whitespacesAndNewlines)
        let transcriptText = entry.markdownPath.flatMap { path -> String? in
            let url = AppSupportPaths.resonantRoot().appendingPathComponent(path)
            guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return MeetingMarkdownExporter.extractTranscript(from: raw)
        } ?? ""
        let lines = MeetingTranscriptLine.parseLines(fromMarkdownTranscript: transcriptText)
        let humanNotes = [entry.userNotes, entry.postMeetingNotes]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        let context = MeetingIntelligenceContext(
            title: entry.displayTitle,
            startedAt: entry.startedAt,
            durationSeconds: entry.durationSeconds,
            appName: entry.detectedApp,
            attendees: entry.attendeeNames,
            humanNotes: humanNotes,
            enhancedNotes: entry.enhancedNotes,
            transcriptLines: lines,
            bookmarks: entry.bookmarks,
            screenScenes: entry.screenScenes
        )

        let aiMode = settingsManager.aiProcessingModeEnum
        let baselineReply = await MeetingIntelligenceService.answer(
            question: userText,
            recipe: recipe,
            context: context,
            mode: .local,
            allowCloud: false,
            allowAppleIntelligence: false,
            convexClient: nil
        )
        var reply = baselineReply
        if aiMode != .offline {
            let citationsText = baselineReply.citations
                .map { "[\($0.formattedTimestamp)] \($0.speakerLabel): \($0.excerpt)" }
                .joined(separator: "\n")
            let promptParts = [
                "Meeting: \(context.title)",
                "Question: \(userText)",
                context.humanNotes.isEmpty ? nil : "Human notes:\n\(context.humanNotes)",
                citationsText.isEmpty ? nil : "Top grounded excerpts:\n\(citationsText)",
                context.plainTranscriptText.isEmpty ? nil : "Transcript:\n\(String(context.plainTranscriptText.prefix(14_000)))"
            ].compactMap { $0 }
            if let aiReply = await AIEngineService.complete(
                system: "You answer questions accurately and concisely about a meeting transcript. Use ONLY facts present in the transcript, notes, and cited excerpts. Cite speakers and [m:ss] timestamps when relevant.",
                user: promptParts.joined(separator: "\n\n"),
                task: .transcriptAsk,
                settings: settingsManager,
                maxTokens: 900
            ) {
                reply = MeetingChatMessage(
                    role: .assistant,
                    content: aiReply.text,
                    citations: baselineReply.citations,
                    recipeID: recipe?.rawValue
                )
            }
        }

        var history = entry.chatHistory
        history.append(MeetingChatMessage(role: .user, content: userText, recipeID: recipe?.rawValue))
        history.append(reply)
        entry.chatHistory = Array(history.suffix(60))
        _ = dataStore.saveChanges()
        return reply
    }

    struct MeetingPrepSeed: Sendable, Equatable {
        let id: UUID
        let customTitle: String?
        let userNotes: String
        let postMeetingNotes: String
        let templateID: String?
        let folderID: String?
        let isPinned: Bool
    }

    static func prepSeed(from candidate: MeetingEntry) -> MeetingPrepSeed {
        MeetingPrepSeed(
            id: candidate.id,
            customTitle: candidate.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            userNotes: candidate.userNotes ?? "",
            postMeetingNotes: candidate.postMeetingNotes ?? "",
            templateID: candidate.templateID,
            folderID: candidate.folderID,
            isPinned: candidate.pinned
        )
    }

    static func resolvedRecordingTitle(
        prepCustomTitle: String?,
        suggestedTitle: String?,
        captureContextTitle: String?
    ) -> String? {
        for candidate in [prepCustomTitle, suggestedTitle, captureContextTitle] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
               !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    /// Two scheduled start timestamps belong to the same calendar occurrence
    /// when they match within 15 minutes (covers minor in-place calendar edits
    /// without colliding across distinct occurrences of a recurring series).
    private nonisolated static let prepOccurrenceMatchTolerance: TimeInterval = 15 * 60

    nonisolated static func matchesScheduledOccurrence(
        candidateScheduledStartAt: Date?,
        candidateStartedAt: Date,
        targetScheduledStartAt: Date?
    ) -> Bool {
        switch (candidateScheduledStartAt, targetScheduledStartAt) {
        case let (candidateDate?, targetDate?):
            return abs(candidateDate.timeIntervalSince(targetDate)) <= prepOccurrenceMatchTolerance
        case (nil, let targetDate?):
            return abs(candidateStartedAt.timeIntervalSince(targetDate)) <= prepOccurrenceMatchTolerance
        case (_?, nil):
            return false
        case (nil, nil):
            return true
        }
    }

    private func resolvePrepSeed(
        calendarEventID: String?,
        scheduledStartAt: Date?,
        explicitEntryID: UUID?
    ) async -> MeetingPrepSeed? {
        let descriptor = FetchDescriptor<MeetingEntry>(
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        let entries = await dataStore.fetchInBackground(descriptor)
        guard let candidate = Self.matchingPrepEntry(
            in: entries,
            calendarEventID: calendarEventID,
            scheduledStartAt: scheduledStartAt,
            explicitEntryID: explicitEntryID
        ) else {
            return nil
        }
        return Self.prepSeed(from: candidate)
    }

    static func matchingPrepEntry(
        in entries: [MeetingEntry],
        calendarEventID: String?,
        scheduledStartAt: Date? = nil,
        explicitEntryID: UUID?
    ) -> MeetingEntry? {
        if let explicitEntryID,
           let direct = entries.first(where: { $0.id == explicitEntryID && $0.isPrepEligible }) {
            return direct
        }
        guard let calendarEventID, !calendarEventID.isEmpty else { return nil }
        return entries.first { entry in
            guard entry.isPrepEligible, entry.calendarEventID == calendarEventID else {
                return false
            }
            return Self.matchesScheduledOccurrence(
                candidateScheduledStartAt: entry.scheduledStartAt,
                candidateStartedAt: entry.startedAt,
                targetScheduledStartAt: scheduledStartAt
            )
        }
    }

    func rebindActiveMeeting(to event: MeetingCalendarEvent) async {
        guard let manager = meetingRecorderManager, manager.isRecording else { return }
        let context = event.captureContext(origin: .rebound)
        manager.rebindActiveSession(to: context, suggestedTitle: context.effectiveTitle)
        if let session = manager.activeSession {
            let sessionID = session.id
            let expectedActiveJSONLPath = session.jsonlRelativePath
            let canPersist = activeSessionNotePersistPredicate(for: session)
            let captureContext = context
            await localMeetingSyncManager.serializeMeetingMutation(for: sessionID) { @MainActor [weak self] in
                guard let self, canPersist() else { return }
                _ = await self.dataStore.performBackgroundWrite { context in
                    guard canPersist() else { return }
                    var descriptor = FetchDescriptor<MeetingEntry>(
                        predicate: #Predicate { $0.id == sessionID }
                    )
                    descriptor.fetchLimit = 1
                    guard let entry = try? context.fetch(descriptor).first,
                          entry.syncDeletedAt == nil,
                          entry.activeJSONLPath == expectedActiveJSONLPath else { return }
                    entry.applyCaptureContext(captureContext)
                }
            }
            meetingDataVersion &+= 1
        }
        let reboundLifecycleMeeting = reboundLifecycleMeeting(for: event, activeSession: manager.activeSession)
        activeMeetingLifecycleContext = reboundLifecycleMeeting
        if settingsManager.meetingAutoStopEnabled, let reboundLifecycleMeeting {
            meetingContextDetector.beginLifecycleTracking(for: reboundLifecycleMeeting)
            await meetingContextDetector.refreshLifecycleTracking()
        } else if settingsManager.meetingAutoStopEnabled {
            meetingContextDetector.stopLifecycleTracking()
        }
    }

    @discardableResult
    func importMeetingAudio(for event: MeetingCalendarEvent, url: URL) async -> Bool {
        guard let manager = meetingRecorderManager else { return false }
        return await manager.importAudioFile(url: url, captureContext: event.captureContext(origin: .importedAudio))
    }

    func createAdHocManualNotesMeeting(
        title: String? = nil,
        startedAt: Date = .now
    ) async -> MeetingEntry {
        let normalizedTitle: String? = {
            guard let title else { return nil }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()
        let captureContext = MeetingCaptureContext.adHoc(
            title: normalizedTitle,
            recordingOrigin: .manualNotes
        )
        return await persistManualNotesMeeting(
            title: normalizedTitle,
            startedAt: startedAt,
            endedAt: startedAt,
            durationSeconds: 0,
            captureContext: captureContext
        )
    }

    func createManualNotesMeeting(
        for event: MeetingCalendarEvent,
        calendarEvents: [MeetingCalendarEvent] = []
    ) async -> MeetingEntry {
        let existingDescriptor = FetchDescriptor<MeetingEntry>(
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        let archivedMeetings = await dataStore.fetchInBackground(existingDescriptor)
        if let existing = MeetingTimelineBuilder.existingLinkedMeeting(
            for: event,
            in: archivedMeetings,
            calendarEvents: calendarEvents
        ) {
            return existing
        }

        let captureContext = event.captureContext(origin: .manualNotes)
        return await persistManualNotesMeeting(
            title: event.title,
            startedAt: event.startDate,
            endedAt: event.endDate,
            durationSeconds: max(0, event.endDate.timeIntervalSince(event.startDate)),
            captureContext: captureContext
        )
    }

    private func meetingSpeakerAliases(
        existing: MeetingSpeakerAliasMap = [:],
        speakers: [MeetingSpeaker],
        captureContext: MeetingCaptureContext?
    ) -> MeetingSpeakerAliasMap {
        MeetingSpeakerAliasResolver.mergedAliases(
            existing: existing,
            speakers: speakers,
            captureContext: captureContext,
            userDisplayName: settingsManager.resolvedEmailSignoffName,
            userEmail: settingsManager.userEmail
        )
    }

    func isGeneratingMeetingSummary(for meetingID: UUID) -> Bool {
        activeMeetingSummaryTasks[meetingID] != nil
    }

    /// Regenerates the post-meeting summary breakdown for an existing meeting
    /// using the latest saved speaker aliases and live notes.
    @discardableResult
    func regenerateMeetingSummary(
        for meeting: MeetingEntry,
        style: MeetingSummaryStyle? = nil
    ) async -> Bool {
        guard let markdownPath = meeting.markdownPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !markdownPath.isEmpty else {
            return false
        }

        let meetingID = meeting.id
        cancelMeetingSummaryTask(for: meetingID)

        let preferredTranscriptPath = meeting.refinedTranscriptPath ?? markdownPath
        let url = AppSupportPaths.resonantRoot().appendingPathComponent(preferredTranscriptPath)
        guard let markdown = try? String(contentsOf: url, encoding: .utf8),
              let rawTranscript = MeetingMarkdownExporter.extractTranscript(from: markdown) else {
            return false
        }

        let aliases = MeetingSpeakerAliasResolver.normalized(meeting.speakerAliases)
        let resolvedTranscript = Self.transcriptWithSpeakerAliases(
            fromExtractedMarkdown: rawTranscript,
            aliases: aliases
        )
        let hasUnattributedSpeakers = resolvedTranscript.contains("Speaker ") || resolvedTranscript.contains("Them:")
        let summaryInput = ConvexClient.groundedMeetingSummaryInput(
            transcript: resolvedTranscript,
            liveNotes: meeting.userNotes,
            hasUnattributedSpeakers: hasUnattributedSpeakers
        )
        guard !summaryInput.isEmpty else { return false }

        let targetStyle = style ?? settingsManager.meetingSummaryStyle
        let detectedApp = meeting.detectedApp
        let durationSeconds = meeting.durationSeconds
        let token = UUID()
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            defer {
                if self.activeMeetingSummaryTasks[meetingID]?.token == token {
                    self.activeMeetingSummaryTasks.removeValue(forKey: meetingID)
                    self.meetingDataVersion &+= 1
                }
            }

            guard let summary = await self.convexClient.summarizeMeeting(
                transcript: summaryInput,
                appName: detectedApp,
                durationSeconds: durationSeconds,
                style: targetStyle
            ) else {
                return false
            }

            guard !Task.isCancelled,
                  self.activeMeetingSummaryTasks[meetingID]?.token == token,
                  self.dataStore.meetingEntry(id: meetingID) != nil else {
                return false
            }

            let normalizedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedSummary.isEmpty else { return false }

            _ = await self.archiveWriter.rewriteMeetingSummary(
                markdownPath: markdownPath,
                newSummary: normalizedSummary
            )
            guard !Task.isCancelled,
                  self.activeMeetingSummaryTasks[meetingID]?.token == token else {
                return false
            }
            _ = await self.dataStore.performBackgroundWrite { context in
                var descriptor = FetchDescriptor<MeetingEntry>(
                    predicate: #Predicate { $0.id == meetingID }
                )
                descriptor.fetchLimit = 1
                guard let persisted = try? context.fetch(descriptor).first else { return }
                persisted.summary = normalizedSummary
            }
            self.meetingDataVersion &+= 1
            return true
        }

        activeMeetingSummaryTasks[meetingID] = MeetingSummaryTaskHandle(
            token: token,
            task: Task {
                await withTaskCancellationHandler {
                    _ = await task.value
                } onCancel: {
                    task.cancel()
                }
            }
        )
        meetingDataVersion &+= 1
        return await task.value
    }

    func isRefiningMeeting(for meetingID: UUID) -> Bool {
        activeMeetingRefinementIDs.contains(meetingID)
    }

    func meetingRefinementError(for meetingID: UUID) -> String? {
        meetingRefinementErrors[meetingID]
    }

    func openLocalAIMeetingSettings() {
        isShowingSettings = true
        selectedSettingsTab = .meetingSettings
        if settingsManager.onboardingCompleted {
            webMainWindowController.show(appState: self, route: WebNavigationRoute(screen: "settings", section: "ai"))
        } else {
            onboardingWindowController.show(appState: self)
        }
    }

    /// Runs the user's configured Local / On-Device AI runtime against the meeting's
    /// immutable original transcript, saving the cleaned output to `<stem>.refined.md`
    /// while never modifying `<stem>.original.md`.
    @discardableResult
    func refineMeetingWithLocalAI(for meeting: MeetingEntry) async -> Bool {
        // Snapshot initial SwiftData properties BEFORE the first await so deleting
        // the meeting while a long local LLM request is in flight can never trap.
        let meetingID = meeting.id
        let initialMarkdownPath = meeting.markdownPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let aliases = MeetingSpeakerAliasResolver.normalized(meeting.speakerAliases)
        let userNotes = meeting.userNotes
        let captureContext = meeting.captureContext

        guard let initialMarkdownPath, !initialMarkdownPath.isEmpty else {
            meetingRefinementErrors[meetingID] = LocalAIRefinementError.emptyTranscript.localizedDescription
            return false
        }

        guard !activeMeetingRefinementIDs.contains(meetingID) else { return false }

        cancelledMeetingRefinementIDs.remove(meetingID)
        activeMeetingRefinementIDs.insert(meetingID)
        meetingRefinementErrors.removeValue(forKey: meetingID)
        defer {
            activeMeetingRefinementIDs.remove(meetingID)
            cancelledMeetingRefinementIDs.remove(meetingID)
        }

        if let beforeAcquireSnapshotLock = beforeAcquireMeetingRefinementSnapshotLockForTesting {
            await beforeAcquireSnapshotLock()
        }

        let resolvedRoot = dataStore.appSupportRootOverrideForTesting ?? archiveWriter.appSupportRoot

        struct SnapshotPreparation: Sendable {
            let markdownPath: String
            let originalTranscriptPath: String?
            let rawTranscript: String
        }

        // Acquire the cross-process artifact lock, re-fetch the meeting from SwiftData
        // (aborting if deleted), snapshot `.original.md` (and commit `originalTranscriptPath`
        // if newly created), and read the markdown strictly inside this critical section.
        // Release the lock BEFORE invoking the local AI model.
        let preparation: SnapshotPreparation?
        do {
            preparation = try await MeetingArtifactCoordinator.withExclusiveLock(appSupportRoot: resolvedRoot) {
                guard !self.cancelledMeetingRefinementIDs.contains(meetingID) else {
                    return nil
                }

                struct FreshMeetingSnapshot: Sendable {
                    let markdownPath: String?
                    let originalTranscriptPath: String?
                    let activeJSONLPath: String?
                }

                let descriptor = FetchDescriptor<MeetingEntry>(
                    predicate: #Predicate { $0.id == meetingID }
                )
                let verifiedTargets = await self.dataStore.fetchMappedInBackground(descriptor) { entry in
                    FreshMeetingSnapshot(
                        markdownPath: entry.markdownPath,
                        originalTranscriptPath: entry.originalTranscriptPath,
                        activeJSONLPath: entry.activeJSONLPath
                    )
                }
                guard let verified = verifiedTargets.first(where: { $0.activeJSONLPath == nil }),
                      self.dataStore.meetingEntry(id: meetingID) != nil else {
                    return nil
                }
                guard let liveMarkdownPath = verified.markdownPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !liveMarkdownPath.isEmpty else {
                    self.meetingRefinementErrors[meetingID] = LocalAIRefinementError.emptyTranscript.localizedDescription
                    return nil
                }

                let existingOriginalPath = verified.originalTranscriptPath?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedOriginalPath: String?
                if let existing = existingOriginalPath,
                   !existing.isEmpty,
                   FileManager.default.fileExists(
                       atPath: ArchiveWriter.resolveAppSupportPath(existing, appSupportRoot: resolvedRoot).path
                   ) {
                    resolvedOriginalPath = existing
                } else {
                    resolvedOriginalPath = await self.archiveWriter.ensureImmutableOriginalTranscript(
                        markdownPath: liveMarkdownPath,
                        originalMarkdown: nil
                    )
                }

                if let ensuredOriginal = resolvedOriginalPath,
                   (existingOriginalPath == nil || existingOriginalPath?.isEmpty == true) {
                    let didPersistOriginal: Bool = (await self.dataStore.performBackgroundWrite { context -> Bool in
                        var fetch = FetchDescriptor<MeetingEntry>(
                            predicate: #Predicate { $0.id == meetingID }
                        )
                        fetch.fetchLimit = 1
                        guard let persisted = try? context.fetch(fetch).first,
                              persisted.activeJSONLPath == nil else {
                            return false
                        }
                        if persisted.originalTranscriptPath == nil
                            || persisted.originalTranscriptPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                            persisted.originalTranscriptPath = ensuredOriginal
                        }
                        return true
                    }) ?? false
                    guard didPersistOriginal else {
                        return nil
                    }
                }

                let sourceRelativePath = resolvedOriginalPath ?? liveMarkdownPath
                let sourceURL = ArchiveWriter.resolveAppSupportPath(sourceRelativePath, appSupportRoot: resolvedRoot)
                guard let sourceMarkdown = try? String(contentsOf: sourceURL, encoding: .utf8),
                      let rawTranscript = MeetingMarkdownExporter.extractTranscript(from: sourceMarkdown) else {
                    self.meetingRefinementErrors[meetingID] = LocalAIRefinementError.emptyTranscript.localizedDescription
                    return nil
                }

                return SnapshotPreparation(
                    markdownPath: liveMarkdownPath,
                    originalTranscriptPath: resolvedOriginalPath,
                    rawTranscript: rawTranscript
                )
            }
        } catch {
            if !cancelledMeetingRefinementIDs.contains(meetingID) {
                meetingRefinementErrors[meetingID] = "Could not acquire meeting artifact lock: \(error.localizedDescription)"
            }
            return false
        }

        guard let preparation else {
            return false
        }
        let markdownPath = preparation.markdownPath
        let ensuredOriginalPath = preparation.originalTranscriptPath
        let rawTranscript = preparation.rawTranscript

        let endpointURL = settingsManager.localAIEndpointURL
        if settingsManager.hipaaMode && !LocalAIMeetingRefiner.isLoopbackEndpointURL(endpointURL) {
            meetingRefinementErrors[meetingID] = "HIPAA mode allows only localhost endpoints for local AI refinement."
            return false
        }
        let preset = LocalAIProviderPreset(rawValue: settingsManager.localAIProviderPreset) ?? .ollama
        let config = LocalAIRefinementConfig(
            endpointURL: endpointURL,
            model: settingsManager.localAIModelName,
            apiKey: settingsManager.localAIAPIKey(forEndpoint: endpointURL).nilIfEmpty,
            preset: preset
        )

        let attendeeReference = MeetingSpeakerAliasResolver.candidateAttendeeLabels(
            from: captureContext,
            userDisplayName: settingsManager.resolvedEmailSignoffName,
            userEmail: settingsManager.userEmail
        )

        do {
            // Send the raw markdown transcript with intact `**Speaker** (HH:MM:SS) <!-- speaker: ... -->`
            // headers so timestamps and speaker keys are preserved end-to-end.
            let refined = try await LocalAIMeetingRefiner.refineMeeting(
                originalTranscript: rawTranscript,
                attendees: attendeeReference,
                speakerAliases: aliases,
                liveNotes: userNotes,
                summaryStyle: settingsManager.meetingSummaryStyle,
                config: config,
                authorizeDispatch: { @MainActor [weak self] in
                    guard let self,
                          !self.cancelledMeetingRefinementIDs.contains(meetingID),
                          !Task.isCancelled else {
                        return false
                    }
                    let liveEndpoint = self.settingsManager.localAIEndpointURL
                    guard LocalAIMeetingRefiner.endpointOrigin(of: liveEndpoint)
                        == LocalAIMeetingRefiner.endpointOrigin(of: endpointURL) else {
                        return false
                    }
                    if self.settingsManager.hipaaMode && !LocalAIMeetingRefiner.isLoopbackEndpointURL(liveEndpoint) {
                        return false
                    }
                    return true
                }
            )

            // Guard against the meeting being deleted while the local model was running.
            guard !cancelledMeetingRefinementIDs.contains(meetingID),
                  dataStore.meetingEntry(id: meetingID) != nil else {
                return false
            }

            let refinedSummary = refined.summary
            let modelLabel = refined.modelLabel
            let updatedAt = Date()

            let saved = try await MeetingArtifactCoordinator.withExclusiveLock(appSupportRoot: resolvedRoot) {
                guard !self.cancelledMeetingRefinementIDs.contains(meetingID) else {
                    return false
                }
                struct PostModelMeetingCheck: Sendable {
                    let originalTranscriptPath: String?
                    let refinedTranscriptPath: String?
                    let activeJSONLPath: String?
                }
                let verifyDescriptor = FetchDescriptor<MeetingEntry>(
                    predicate: #Predicate { $0.id == meetingID }
                )
                let verifiedTargets = await self.dataStore.fetchMappedInBackground(verifyDescriptor) { entry in
                    PostModelMeetingCheck(
                        originalTranscriptPath: entry.originalTranscriptPath,
                        refinedTranscriptPath: entry.refinedTranscriptPath,
                        activeJSONLPath: entry.activeJSONLPath
                    )
                }
                guard let freshTarget = verifiedTargets.first(where: { $0.activeJSONLPath == nil }),
                      let liveMeeting = self.dataStore.meetingEntry(id: meetingID),
                      liveMeeting.activeJSONLPath == nil else {
                    return false
                }

                let writeResult = await self.archiveWriter.writeRefinedMeetingTranscript(
                    markdownPath: markdownPath,
                    existingOriginalPath: freshTarget.originalTranscriptPath ?? liveMeeting.originalTranscriptPath ?? ensuredOriginalPath,
                    refinedTranscriptBody: refined.refinedTranscript,
                    modelLabel: modelLabel
                )
                guard let refinedPath = writeResult.refinedRelativePath else {
                    self.meetingRefinementErrors[meetingID] = "Could not write the refined transcript file to the archive."
                    return false
                }

                if self.cancelledMeetingRefinementIDs.contains(meetingID)
                    || self.dataStore.meetingEntry(id: meetingID) == nil {
                    _ = await self.archiveWriter.removeRefinedMeetingTranscript(refinedPath: refinedPath)
                    return false
                }

                let expectedPreviousRefinedPath = (freshTarget.refinedTranscriptPath ?? liveMeeting.refinedTranscriptPath)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                var insertedJournalPath: String?
                if let prev = expectedPreviousRefinedPath, !prev.isEmpty, prev != refinedPath {
                    do {
                        let inserted = try await Task.detached(priority: .utility) {
                            try PendingRefinedOverlayCleanupJournal.record(
                                meetingID: meetingID,
                                path: prev,
                                appSupportRoot: resolvedRoot
                            )
                        }.value
                        if inserted {
                            insertedJournalPath = prev
                        }
                    } catch {
                        _ = await self.archiveWriter.removeRefinedMeetingTranscript(refinedPath: refinedPath)
                        self.meetingRefinementErrors[meetingID] = "Could not record refinement cleanup journal."
                        return false
                    }
                }

                let originalPath = writeResult.originalRelativePath

                struct PersistedRefinementCommit: Sendable {
                    let committed: Bool
                    let previousRefinedPath: String?
                }

                let commitResult: PersistedRefinementCommit = (await self.dataStore.performBackgroundWrite { context -> PersistedRefinementCommit in
                    var descriptor = FetchDescriptor<MeetingEntry>(
                        predicate: #Predicate { $0.id == meetingID }
                    )
                    descriptor.fetchLimit = 1
                    guard let persisted = try? context.fetch(descriptor).first,
                          persisted.activeJSONLPath == nil else {
                        return PersistedRefinementCommit(committed: false, previousRefinedPath: nil)
                    }
                    let previousRefinedPath = persisted.refinedTranscriptPath
                    if let prev = previousRefinedPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !prev.isEmpty,
                       prev != refinedPath,
                       prev != expectedPreviousRefinedPath {
                        try PendingRefinedOverlayCleanupJournal.record(
                            meetingID: meetingID,
                            path: prev,
                            appSupportRoot: resolvedRoot
                        )
                    }
                    if persisted.originalTranscriptPath == nil {
                        persisted.originalTranscriptPath = originalPath
                    }
                    if let refinedSummary, !refinedSummary.isEmpty {
                        if persisted.hasPreRefinementSummaryBackup != true {
                            persisted.preRefinementSummary = persisted.summary
                            persisted.hasPreRefinementSummaryBackup = true
                        }
                        persisted.summary = refinedSummary
                    }
                    persisted.refinedTranscriptPath = refinedPath
                    persisted.refinedTranscriptModel = modelLabel
                    persisted.refinedTranscriptUpdatedAt = updatedAt
                    return PersistedRefinementCommit(committed: true, previousRefinedPath: previousRefinedPath)
                }) ?? PersistedRefinementCommit(committed: false, previousRefinedPath: nil)

                guard commitResult.committed else {
                    _ = await self.archiveWriter.removeRefinedMeetingTranscript(refinedPath: refinedPath)
                    if let insertedJournalPath {
                        await Task.detached(priority: .utility) {
                            try? PendingRefinedOverlayCleanupJournal.remove(
                                meetingID: meetingID,
                                path: insertedJournalPath,
                                appSupportRoot: resolvedRoot
                            )
                        }.value
                    }
                    self.meetingRefinementErrors[meetingID] = "Could not save the refined transcript to the local database."
                    return false
                }

                if let previousRefinedPath = commitResult.previousRefinedPath?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !previousRefinedPath.isEmpty,
                   previousRefinedPath != refinedPath {
                    let removedPrevious = await self.archiveWriter.removeRefinedMeetingTranscript(
                        refinedPath: previousRefinedPath
                    )
                    if removedPrevious {
                        await Task.detached(priority: .utility) {
                            try? PendingRefinedOverlayCleanupJournal.remove(
                                meetingID: meetingID,
                                path: previousRefinedPath,
                                appSupportRoot: resolvedRoot
                            )
                        }.value
                    }
                }
                if let refinedSummary, !refinedSummary.isEmpty {
                    _ = await self.archiveWriter.rewriteMeetingSummary(
                        markdownPath: markdownPath,
                        newSummary: refinedSummary
                    )
                }
                return true
            }

            guard saved else { return false }
            meetingDataVersion &+= 1
            appleNotesSyncManager.scheduleAutoSync(for: meetingID)
            notchCoordinator.showDone("Transcript refined locally")
            return true
        } catch {
            if !cancelledMeetingRefinementIDs.contains(meetingID) {
                meetingRefinementErrors[meetingID] = error.localizedDescription
            }
            return false
        }
    }

    /// Removes only the `.refined.md` overlay and restores the pre-refinement summary
    /// so the meeting displays the immutable original transcript again.
    /// Never modifies or deletes `.original.md`.
    @discardableResult
    func revertMeetingToOriginalTranscript(for meeting: MeetingEntry) async -> Bool {
        let meetingID = meeting.id
        let resolvedRoot = dataStore.appSupportRootOverrideForTesting ?? archiveWriter.appSupportRoot
        let beforeRemoveOverlayHook = dataStore.beforeRemoveMeetingOverlayHookForTesting

        let outcome: (dbCommitted: Bool, finalized: Bool)
        do {
            outcome = try await MeetingArtifactCoordinator.withExclusiveLock(appSupportRoot: resolvedRoot) {
                let allFreshSnapshots = try await self.dataStore.fetchFreshMeetingFileSnapshotsChecked(
                    operation: "revert_meeting_fetch_ownership"
                )
                let ownershipSnapshots = allFreshSnapshots.map(\.artifactOwnershipSnapshot)
                let ownershipState = MeetingArtifactOwnershipState(
                    snapshots: ownershipSnapshots,
                    appSupportRoot: resolvedRoot
                )

                let freshTarget = allFreshSnapshots.first(where: { $0.id == meetingID })
                let refinedPath = freshTarget?.refinedTranscriptPath ?? meeting.refinedTranscriptPath
                var candidateTargetPaths = Set<String>()
                if let trimmedRefined = refinedPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !trimmedRefined.isEmpty {
                    candidateTargetPaths.insert(
                        ArchiveWriter.resolveAppSupportPath(trimmedRefined, appSupportRoot: resolvedRoot)
                            .standardizedFileURL.path
                    )
                }

                let reconcileReport = await Task.detached(priority: .utility) {
                    MeetingArtifactCoordinator.reconcileStagedRemovalsLocked(
                        appSupportRoot: resolvedRoot,
                        ownershipState: ownershipState,
                        excludedMeetingIDs: [meetingID]
                    )
                }.value
                if reconcileReport.blocksOperation(targetingPaths: candidateTargetPaths) {
                    self.meetingRefinementErrors[meetingID] = "Could not reconcile pending transcript cleanup before reverting."
                    return (dbCommitted: false, finalized: false)
                }

                let markdownPath = freshTarget?.markdownPath ?? meeting.markdownPath
                let originalTranscriptPath = freshTarget?.originalTranscriptPath ?? meeting.originalTranscriptPath
                let audioPath = freshTarget?.audioPath ?? meeting.audioPath
                let activeJSONLPath = freshTarget?.activeJSONLPath ?? meeting.activeJSONLPath
                let shouldRestoreSummary = meeting.hasPreRefinementSummaryBackup == true
                let restoredSummary = meeting.preRefinementSummary

                var targetReverts: [StagedRemovalManifest.RevertExpectation] = []
                var insertedJournalPath: String?
                if let currentRefined = refinedPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !currentRefined.isEmpty {
                    let normalizedPreviousRefined = ArchiveWriter.resolveAppSupportPath(
                        currentRefined,
                        appSupportRoot: resolvedRoot
                    ).standardizedFileURL.path
                    targetReverts = [
                        StagedRemovalManifest.RevertExpectation(
                            meetingID: meetingID,
                            previousRefinedPath: normalizedPreviousRefined
                        )
                    ]
                    do {
                        let inserted = try await Task.detached(priority: .utility) {
                            try PendingRefinedOverlayCleanupJournal.record(
                                meetingID: meetingID,
                                path: currentRefined,
                                appSupportRoot: resolvedRoot
                            )
                        }.value
                        if inserted {
                            insertedJournalPath = currentRefined
                        }
                    } catch {
                        self.meetingRefinementErrors[meetingID] = "Could not record overlay cleanup journal."
                        return (dbCommitted: false, finalized: false)
                    }
                }

                // Phase 1: Stage all refined overlays belonging to this meeting (exact-stem,
                // explicit refined path — including legacy external paths without `.refined.md` —
                // and any previously journaled superseded overlays via identity-verified staging),
                // guarding against touching primary meeting artifacts or ANY file owned by another
                // surviving meeting (case-, symlink-, and inode-aware).
                var revertProtectedFiles = ownershipState.protectedFiles(
                    excludingMeetingIDs: [meetingID]
                )
                let addOwnPrimaryProtected: (String?) -> Void = { raw in
                    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !trimmed.isEmpty else { return }
                    revertProtectedFiles.insert(path: trimmed, appSupportRoot: resolvedRoot)
                }
                let derivedOriginal = markdownPath
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .flatMap { $0.isEmpty ? nil : ArchiveWriter.originalTranscriptRelativePath(for: $0) }
                addOwnPrimaryProtected(markdownPath)
                addOwnPrimaryProtected(originalTranscriptPath)
                addOwnPrimaryProtected(derivedOriginal)
                addOwnPrimaryProtected(audioPath)
                addOwnPrimaryProtected(activeJSONLPath)
                let immutableRevertProtectedFiles = revertProtectedFiles

                let staging = StagedFileRemoval(
                    appSupportRoot: resolvedRoot,
                    operation: .revert(targetReverts)
                )
                let stagedResult: (entries: [PendingRefinedOverlayCleanupEntry], protectedFiles: ProtectedFileSet)
                do {
                    stagedResult = try await Task.detached(priority: .utility) {
                        do {
                            let entries = try PendingRefinedOverlayCleanupJournal.entries(
                                forMeetingIDs: [meetingID],
                                appSupportRoot: resolvedRoot
                            )

                            var activeRefinedFiles = DirectoryEntrySet()
                            if let trimmedRefined = refinedPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !trimmedRefined.isEmpty {
                                activeRefinedFiles.insert(path: trimmedRefined, appSupportRoot: resolvedRoot)
                            }
                            var journalOnlyFiles = DirectoryEntrySet()
                            for entry in entries {
                                let trimmed = entry.path.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !trimmed.isEmpty else { continue }
                                let entryURL = ArchiveWriter.resolveAppSupportPath(trimmed, appSupportRoot: resolvedRoot)
                                if !activeRefinedFiles.contains(entryURL) {
                                    journalOnlyFiles.insert(entryURL)
                                }
                            }

                            var overlayURLsByPath: [String: URL] = [:]
                            let discovered = try ArchiveWriter.refinedOverlayURLs(
                                archivePath: markdownPath,
                                refinedTranscriptPath: refinedPath,
                                originalTranscriptPath: originalTranscriptPath,
                                survivingRefinedPaths: immutableRevertProtectedFiles.standardizedPaths,
                                protectedFiles: immutableRevertProtectedFiles,
                                appSupportRoot: resolvedRoot
                            )
                            for url in discovered {
                                let standardized = url.standardizedFileURL.path
                                if !immutableRevertProtectedFiles.contains(url),
                                   !journalOnlyFiles.contains(url) {
                                    overlayURLsByPath[standardized] = url
                                }
                            }
                            if let trimmedRefined = refinedPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !trimmedRefined.isEmpty {
                                let url = ArchiveWriter.resolveAppSupportPath(trimmedRefined, appSupportRoot: resolvedRoot)
                                let standardized = url.standardizedFileURL.path
                                if !immutableRevertProtectedFiles.contains(url) {
                                    overlayURLsByPath[standardized] = url
                                }
                            }
                            for url in overlayURLsByPath.values.sorted(by: { $0.path < $1.path }) {
                                try beforeRemoveOverlayHook?(url)
                                try staging.stageFile(at: url)
                            }
                            for entry in entries {
                                try staging.stageVerifiedJournalEntry(
                                    entry,
                                    protectedFiles: immutableRevertProtectedFiles,
                                    beforeRemoveOverlayHook: beforeRemoveOverlayHook
                                )
                            }
                            return (entries: entries, protectedFiles: immutableRevertProtectedFiles)
                        } catch {
                            staging.rollback()
                            throw error
                        }
                    }.value
                } catch {
                    if let insertedJournalPath {
                        await Task.detached(priority: .utility) {
                            try? PendingRefinedOverlayCleanupJournal.remove(
                                meetingID: meetingID,
                                path: insertedJournalPath,
                                appSupportRoot: resolvedRoot
                            )
                        }.value
                    }
                    self.meetingRefinementErrors[meetingID] = "Could not remove refined transcript files from disk."
                    return (dbCommitted: false, finalized: false)
                }

                // Phase 2: Commit SwiftData update clearing `refinedTranscriptPath`.
                let didCommit: Bool = (await self.dataStore.performBackgroundWrite { context -> Bool in
                    var descriptor = FetchDescriptor<MeetingEntry>(
                        predicate: #Predicate { $0.id == meetingID }
                    )
                    descriptor.fetchLimit = 1
                    guard let persisted = try? context.fetch(descriptor).first else { return false }
                    persisted.refinedTranscriptPath = nil
                    persisted.refinedTranscriptModel = nil
                    persisted.refinedTranscriptUpdatedAt = nil
                    if persisted.hasPreRefinementSummaryBackup == true {
                        persisted.summary = persisted.preRefinementSummary
                        persisted.preRefinementSummary = nil
                        persisted.hasPreRefinementSummaryBackup = nil
                    }
                    return true
                }) ?? false

                guard didCommit else {
                    await Task.detached(priority: .utility) {
                        staging.rollback()
                        if let insertedJournalPath {
                            try? PendingRefinedOverlayCleanupJournal.remove(
                                meetingID: meetingID,
                                path: insertedJournalPath,
                                appSupportRoot: resolvedRoot
                            )
                        }
                    }.value
                    self.meetingRefinementErrors[meetingID] = "Could not update the local database while reverting."
                    return (dbCommitted: false, finalized: false)
                }

                if self.dataStore.simulatePostCommitCrashBeforeFinalizeForTesting?("revert_meeting") == true {
                    return (dbCommitted: true, finalized: false)
                }

                // Phase 3: Finalize staged overlay removal and prune ONLY confirmed-cleaned journal
                // entries BEFORE removing the committed manifest.
                let finalizeResult = await Task.detached(priority: .utility) {
                    staging.finalize(
                        protectedFiles: stagedResult.protectedFiles,
                        journalEntriesToPrune: stagedResult.entries
                    )
                }.value

                if !finalizeResult.succeeded {
                    self.meetingRefinementErrors[meetingID] = "Could not finish removing refined transcript files from disk."
                }

                if shouldRestoreSummary, let markdownPath {
                    if let restoredSummary,
                       !restoredSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        _ = await self.archiveWriter.rewriteMeetingSummary(
                            markdownPath: markdownPath,
                            newSummary: restoredSummary
                        )
                    } else {
                        _ = await self.archiveWriter.removeMeetingSummary(markdownPath: markdownPath)
                    }
                }
                return (dbCommitted: true, finalized: finalizeResult.succeeded)
            }
        } catch {
            meetingRefinementErrors[meetingID] = "Could not revert refined transcript: \(error.localizedDescription)"
            return false
        }

        guard outcome.dbCommitted else {
            return false
        }
        if outcome.finalized {
            meetingRefinementErrors.removeValue(forKey: meetingID)
        }
        meetingDataVersion &+= 1
        appleNotesSyncManager.scheduleAutoSync(for: meetingID)
        notifyMemorySourceUpdated(type: .meeting, id: meetingID)
        return outcome.finalized
    }

    private static func transcriptWithSpeakerAliases(
        fromExtractedMarkdown markdownTranscript: String,
        aliases: MeetingSpeakerAliasMap
    ) -> String {
        var lines: [String] = []
        var currentSpeakerLabel: String?

        for rawLine in markdownTranscript.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            if trimmed.hasPrefix("**"),
               let closeBold = trimmed.range(
                   of: "**",
                   range: trimmed.index(trimmed.startIndex, offsetBy: 2)..<trimmed.endIndex
               ) {
                let fallbackLabel = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<closeBold.lowerBound])
                if let commentStart = trimmed.range(of: "<!-- speaker:"),
                   let commentEnd = trimmed.range(of: "-->", range: commentStart.upperBound..<trimmed.endIndex) {
                    let key = String(trimmed[commentStart.upperBound..<commentEnd.lowerBound])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let speaker = MeetingSpeaker(storageKey: key) {
                        currentSpeakerLabel = speaker.resolvedDisplayLabel(using: aliases)
                    } else {
                        currentSpeakerLabel = aliases[key] ?? fallbackLabel
                    }
                } else {
                    currentSpeakerLabel = fallbackLabel
                }
                continue
            }

            if let label = currentSpeakerLabel {
                lines.append("\(label): \(trimmed)")
            } else {
                lines.append(trimmed)
            }
        }

        return lines.joined(separator: "\n")
    }

    /// - Parameter expectedCloudSessionID: the meeting owner's session, when
    ///   the cloud may enhance it; cloud runs only while that session is
    ///   signed in. `nil` keeps it on-device.
    private func startMeetingSummaryTask(
        for session: CompletedMeetingSession,
        expectedCloudSessionID: UUID? = nil,
        ownerSessionID: UUID? = nil
    ) {
        let meetingID = session.id
        cancelMeetingSummaryTask(for: meetingID)

        let token = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeMeetingSummaryTasks[meetingID]?.token == token {
                    self.activeMeetingSummaryTasks.removeValue(forKey: meetingID)
                    self.meetingDataVersion &+= 1
                }
            }

            let rawTranscript = session.transcriptText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawTranscript.isEmpty else { return }
            let hasUnattributedSpeakers = session.utterances.contains { utterance in
                utterance.speaker != .you && session.speakerAliases[utterance.speaker.storageKey] == nil
            }
            let transcript = ConvexClient.groundedMeetingSummaryInput(
                transcript: rawTranscript,
                liveNotes: session.liveNotes,
                hasUnattributedSpeakers: hasUnattributedSpeakers
            )

            let startedAt = Date()
            let template = self.meetingTemplateStore.template(
                for: session.selectedTemplateID ?? self.settingsManager.meetingDefaultTemplateID
            )
            let lines = MeetingTranscriptLine.parseLines(
                from: session.utterances,
                startedAt: session.startedAt,
                speakerAliases: session.speakerAliases
            )
            let humanNotes = [session.liveNotes, session.postMeetingNotes]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            let context = MeetingIntelligenceContext(
                title: MeetingMarkdownExporter.effectiveTitle(
                    appName: session.detectedApp?.name,
                    customTitle: session.suggestedTitle,
                    recordingOrigin: session.captureContext?.recordingOrigin
                ),
                startedAt: session.startedAt,
                durationSeconds: session.durationSeconds,
                appName: session.detectedApp?.name,
                attendees: session.captureContext?.attendeeNames ?? [],
                humanNotes: humanNotes,
                enhancedNotes: nil,
                transcriptLines: lines,
                bookmarks: session.bookmarks,
                screenScenes: session.screenScenes
            )
            let aiMode = self.settingsManager.aiProcessingModeEnum
            let isOfflineOnlyMeeting = session.isOfflineSyncOnly
                || self.dataStore.meetingEntry(id: session.id)?.offlineSyncOnly == true
            let upgraded = await MeetingIntelligenceService.enhance(
                context: context,
                template: template,
                mode: self.settingsManager.meetingEnhancementMode,
                allowCloud: false,
                allowAppleIntelligence: !isOfflineOnlyMeeting && aiMode != .offline,
                convexClient: nil,
                expectedSessionID: nil,
                directAIEnhancer: isOfflineOnlyMeeting ? nil : self.makeDirectMeetingAIEnhancer()
            )
            let summary = upgraded.markdown
            guard !Task.isCancelled else { return }
            self.analyticsManager.capture("meeting_summary_generated", properties: [
                "app_name": session.detectedApp?.name ?? "unknown",
                "duration_seconds": session.durationSeconds,
                "word_count": session.wordCount,
                "summary_length": summary.count,
                "engine": upgraded.engineName,
                "latency_ms": Int(Date().timeIntervalSince(startedAt) * 1000)
            ])

            do {
                try Task.checkCancellation()
                try await self.persistMeetingSummary(
                    for: session,
                    summary: upgraded.summaryLine,
                    enhancedNotes: upgraded.markdown,
                    enhancedNotesEngine: upgraded.engineName,
                    actionItems: upgraded.actionItems,
                    ownerSessionID: ownerSessionID
                )
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }

        activeMeetingSummaryTasks[meetingID] = MeetingSummaryTaskHandle(token: token, task: task)
    }

    nonisolated static func mergeActionItemsPreservingCompletion(
        existing: [MeetingActionItem],
        incoming: [MeetingActionItem]?,
        enhancedNotes: String
    ) -> (items: [MeetingActionItem]?, enhancedNotes: String) {
        struct QualifiedActionItemKey: Hashable {
            let normalizedText: String
            let normalizedOwner: String
            let normalizedDueDate: String
        }

        func qualifiedKey(for item: MeetingActionItem) -> QualifiedActionItemKey {
            QualifiedActionItemKey(
                normalizedText: MeetingTranscriptSupport.normalizedChecklistComparisonText(
                    MeetingTranscriptSupport.cleanedChecklistItemText(item.text)
                ),
                normalizedOwner: item.owner.map(MeetingTranscriptSupport.normalizedChecklistComparisonText) ?? "",
                normalizedDueDate: item.dueDate.map(MeetingTranscriptSupport.normalizedChecklistComparisonText) ?? ""
            )
        }

        var completedByID: [UUID: Bool] = [:]
        var itemsByMetadataKey: [QualifiedActionItemKey: [MeetingActionItem]] = [:]
        var itemsByNormalizedText: [String: [MeetingActionItem]] = [:]
        for item in existing {
            if completedByID[item.id] != true {
                completedByID[item.id] = item.isCompleted
            }
            let qKey = qualifiedKey(for: item)
            if !qKey.normalizedText.isEmpty {
                itemsByMetadataKey[qKey, default: []].append(item)
                itemsByNormalizedText[qKey.normalizedText, default: []].append(item)
            }
        }

        let mergedItems: [MeetingActionItem]? = incoming.map { incomingItems in
            incomingItems.map { item in
                var copy = item
                if let preserved = completedByID[item.id] {
                    copy.isCompleted = preserved
                    return copy
                }

                let qKey = qualifiedKey(for: item)
                if let candidates = itemsByMetadataKey[qKey], !candidates.isEmpty {
                    if let incomingTS = item.sourceTimestamp {
                        let scored = candidates.compactMap { candidate -> (item: MeetingActionItem, score: Int)? in
                            guard let candidateTS = candidate.sourceTimestamp else { return nil }
                            let score = MeetingTranscriptSupport.timestampSimilarityScore(incomingTS, candidateTS)
                            return score > 0 ? (candidate, score) : nil
                        }
                        if let maxScore = scored.map(\.score).max() {
                            let topMatches = scored.filter { $0.score == maxScore }
                            if Set(topMatches.map(\.item.isCompleted)).count == 1,
                               let winner = topMatches.first {
                                copy.isCompleted = winner.item.isCompleted
                            }
                        } else if candidates.count == 1, candidates[0].sourceTimestamp == nil {
                            copy.isCompleted = candidates[0].isCompleted
                        }
                    } else {
                        let untimestamped = candidates.filter { $0.sourceTimestamp == nil }
                        if !untimestamped.isEmpty, Set(untimestamped.map(\.isCompleted)).count == 1 {
                            copy.isCompleted = untimestamped[0].isCompleted
                        } else if Set(candidates.map(\.isCompleted)).count == 1 {
                            copy.isCompleted = candidates[0].isCompleted
                        }
                    }
                    return copy
                }

                if let textCandidates = itemsByNormalizedText[qKey.normalizedText],
                   textCandidates.count == 1,
                   let onlyCandidate = textCandidates.first,
                   (qKey.normalizedOwner.isEmpty && qKey.normalizedDueDate.isEmpty)
                    || (onlyCandidate.owner?.isEmpty != false && onlyCandidate.dueDate?.isEmpty != false) {
                    if let tsA = item.sourceTimestamp,
                       let tsB = onlyCandidate.sourceTimestamp,
                       MeetingTranscriptSupport.timestampSimilarityScore(tsA, tsB) <= 0 {
                        return copy
                    }
                    copy.isCompleted = onlyCandidate.isCompleted
                }
                return copy
            }
        }

        var updatedEnhanced: String? = enhancedNotes
        let checklistSource = mergedItems ?? existing
        for item in checklistSource {
            _ = MeetingTranscriptSupport.setChecklistState(
                for: item,
                isCompleted: item.isCompleted,
                in: &updatedEnhanced
            )
        }
        return (items: mergedItems, enhancedNotes: updatedEnhanced ?? enhancedNotes)
    }

    struct SummaryArchiveRefreshPayload: Sendable, Equatable {
        let enhancedNotes: String
        let standaloneActionItems: [MeetingActionItem]
        let standaloneBookmarks: [MeetingBookmark]
    }

    nonisolated static func summaryArchiveRefreshPayload(
        preWriteEnhancedNotes: String,
        initialStandaloneActionItems: [MeetingActionItem],
        initialBookmarks: [MeetingBookmark],
        finalEnhancedNotes: String,
        finalStandaloneActionItems: [MeetingActionItem],
        finalBookmarks: [MeetingBookmark]
    ) -> SummaryArchiveRefreshPayload? {
        let needsRefresh = finalEnhancedNotes != preWriteEnhancedNotes
            || finalStandaloneActionItems != initialStandaloneActionItems
            || finalBookmarks != initialBookmarks
        guard needsRefresh else { return nil }
        return SummaryArchiveRefreshPayload(
            enhancedNotes: finalEnhancedNotes,
            standaloneActionItems: finalStandaloneActionItems,
            standaloneBookmarks: finalBookmarks
        )
    }

    func persistMeetingSummaryForTesting(
        for session: CompletedMeetingSession,
        summary: String,
        enhancedNotes: String? = nil,
        enhancedNotesEngine: String? = nil,
        actionItems: [MeetingActionItem]? = nil
    ) async throws {
        try await persistMeetingSummary(
            for: session,
            summary: summary,
            enhancedNotes: enhancedNotes,
            enhancedNotesEngine: enhancedNotesEngine,
            actionItems: actionItems
        )
    }

    private func persistMeetingSummary(
        for session: CompletedMeetingSession,
        summary: String,
        enhancedNotes: String? = nil,
        enhancedNotesEngine: String? = nil,
        actionItems: [MeetingActionItem]? = nil,
        ownerSessionID: UUID? = nil
    ) async throws {
        let meetingID = session.id
        let summaryRevisionAt = Date()
        let normalizedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedEnhanced = (enhancedNotes ?? normalizedSummary).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSummary.isEmpty || !normalizedEnhanced.isEmpty else { return }
        guard let initialLiveEntry = dataStore.meetingEntry(id: meetingID),
              initialLiveEntry.syncDeletedAt == nil,
              !localMeetingSyncManager.hasWinningMeetingTombstone(
                  for: meetingID,
                  overRowUpdatedAt: initialLiveEntry.syncUpdatedAt ?? initialLiveEntry.endedAt ?? initialLiveEntry.startedAt,
                  rowDeletedAt: initialLiveEntry.syncDeletedAt,
                  rowSourceDeviceID: initialLiveEntry.sourceDeviceID
              ) else { return }

        let hasWinningTombstoneForRow = localMeetingSyncManager.winningMeetingTombstoneChecker(for: meetingID)
        let callerCancelled = OSAllocatedUnfairLock(initialState: false)
        let isSummaryWriteStillValid: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self,
                  !Task.isCancelled,
                  !callerCancelled.withLock({ $0 }) else {
                return false
            }
            guard self.meetingRecorderManager?.activeSession?.id != meetingID else { return false }
            guard let live = self.dataStore.meetingEntry(id: meetingID),
                  live.activeJSONLPath == nil,
                  live.syncDeletedAt == nil,
                  !hasWinningTombstoneForRow(
                      live.syncUpdatedAt ?? live.endedAt ?? live.startedAt,
                      live.syncDeletedAt,
                      live.sourceDeviceID
                  ) else {
                return false
            }
            return true
        }

        let didCompleteSummaryWrite = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await localMeetingSyncManager.serializeMeetingMutation(for: meetingID) { @MainActor [weak self] in
                if callerCancelled.withLock({ $0 }) {
                    throw CancellationError()
                }
                try Task.checkCancellation()
                guard let self,
                      isSummaryWriteStillValid(),
                      let existingEntry = self.dataStore.meetingEntry(id: meetingID) else {
                    return false
                }

                let baselineUpdatedAt = existingEntry.syncUpdatedAt ?? existingEntry.endedAt ?? existingEntry.startedAt
                let hasWinningTombstone = self.localMeetingSyncManager.winningMeetingTombstonePredicate(
                    for: meetingID,
                    rowUpdatedAt: baselineUpdatedAt,
                    rowDeletedAt: existingEntry.syncDeletedAt,
                    rowSourceDeviceID: existingEntry.sourceDeviceID
                )
                let hasSupersedingPendingPeerDeletion = self.localMeetingSyncManager.pendingPeerDeletionPredicate(
                    for: meetingID,
                    baselineUpdatedAt: baselineUpdatedAt,
                    baselineSourceDeviceID: existingEntry.sourceDeviceID
                )
                let isSummaryStillValidLocked: @MainActor @Sendable () -> Bool = {
                    isSummaryWriteStillValid() && !hasSupersedingPendingPeerDeletion()
                }
                let summaryStillValidLockedAsync: @Sendable () async -> Bool = {
                    await MainActor.run {
                        isSummaryStillValidLocked()
                    }
                }
                let shouldProceedSyncLocked: @Sendable () -> Bool = {
                    !callerCancelled.withLock { $0 }
                        && !hasWinningTombstone()
                        && !hasSupersedingPendingPeerDeletion()
                }
                guard isSummaryStillValidLocked() else { return false }

                let initialMerge = Self.mergeActionItemsPreservingCompletion(
                    existing: existingEntry.actionItems,
                    incoming: actionItems,
                    enhancedNotes: normalizedEnhanced
                )
                let initialStandaloneActionItems = initialMerge.items ?? existingEntry.actionItems
                let initialBookmarks = existingEntry.bookmarks
                let existingMarkdownPath = existingEntry.markdownPath

                var rewrittenAudioPath: String?
                var rewrittenMarkdownPath: String?
                var rewrittenOriginalTranscriptPath: String?
                var fallbackWriteResult: ArchiveWriter.MeetingWriteResult?

                @MainActor
                func rollbackFallbackFilesIfNeeded() async {
                    guard let writeResult = fallbackWriteResult, writeResult.hasCreatedFiles else {
                        fallbackWriteResult = nil
                        return
                    }
                    fallbackWriteResult = nil
                    await self.archiveWriter.rollbackNewlyCreatedMeetingFiles(writeResult)
                }

                if let markdownPath = existingMarkdownPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !markdownPath.isEmpty {
                    let didRewriteSummary = await self.archiveWriter.rewriteMeetingSummary(
                        markdownPath: markdownPath,
                        newSummary: normalizedSummary,
                        shouldProceed: summaryStillValidLockedAsync
                    )
                    guard isSummaryStillValidLocked() else { return false }
                    let didRewriteEnhanced = await self.archiveWriter.rewriteMeetingSection(
                        markdownPath: markdownPath,
                        heading: "Enhanced Notes",
                        body: initialMerge.enhancedNotes,
                        standaloneActionItems: initialStandaloneActionItems,
                        standaloneBookmarks: initialBookmarks,
                        shouldProceed: summaryStillValidLockedAsync
                    )
                    guard isSummaryStillValidLocked() else { return false }
                    if !didRewriteSummary || !didRewriteEnhanced {
                        let archiveEntry = self.makeSummaryArchiveEntry(
                            from: existingEntry,
                            session: session,
                            summary: normalizedSummary,
                            enhancedNotes: initialMerge.enhancedNotes,
                            enhancedNotesEngine: enhancedNotesEngine,
                            actionItems: initialMerge.items
                        )
                        fallbackWriteResult = await self.archiveWriter.writeMeeting(
                            session: session,
                            entry: archiveEntry,
                            summary: normalizedSummary,
                            shouldProceed: shouldProceedSyncLocked
                        )
                        guard isSummaryStillValidLocked() else {
                            await rollbackFallbackFilesIfNeeded()
                            return false
                        }
                        rewrittenAudioPath = archiveEntry.audioPath
                        rewrittenMarkdownPath = archiveEntry.markdownPath
                        rewrittenOriginalTranscriptPath = archiveEntry.originalTranscriptPath
                    }
                } else {
                    guard isSummaryStillValidLocked() else { return false }
                    let archiveEntry = self.makeSummaryArchiveEntry(
                        from: existingEntry,
                        session: session,
                        summary: normalizedSummary,
                        enhancedNotes: initialMerge.enhancedNotes,
                        enhancedNotesEngine: enhancedNotesEngine,
                        actionItems: initialMerge.items
                    )
                    fallbackWriteResult = await self.archiveWriter.writeMeeting(
                        session: session,
                        entry: archiveEntry,
                        summary: normalizedSummary,
                        shouldProceed: shouldProceedSyncLocked
                    )
                    guard isSummaryStillValidLocked() else {
                        await rollbackFallbackFilesIfNeeded()
                        return false
                    }
                    rewrittenAudioPath = archiveEntry.audioPath
                    rewrittenMarkdownPath = archiveEntry.markdownPath
                    rewrittenOriginalTranscriptPath = archiveEntry.originalTranscriptPath
                }

                if Task.isCancelled {
                    await rollbackFallbackFilesIfNeeded()
                    throw CancellationError()
                }
                guard isSummaryStillValidLocked() else {
                    await rollbackFallbackFilesIfNeeded()
                    return false
                }

                let resolvedAudioPath = rewrittenAudioPath
                let resolvedMarkdownPath = rewrittenMarkdownPath
                let resolvedOriginalTranscriptPath = rewrittenOriginalTranscriptPath
                let preWriteEnhanced = initialMerge.enhancedNotes
                let localDeviceIDForSummary = await self.localMeetingSyncManager.resolvedLocalDeviceID()
                struct SummaryBackgroundWriteOutcome: Sendable {
                    let didCommit: Bool
                    let refreshPayload: SummaryArchiveRefreshPayload?
                }
                let writeOutcome = await self.dataStore.performBackgroundWrite { context -> SummaryBackgroundWriteOutcome in
                    guard !callerCancelled.withLock({ $0 }),
                          !hasSupersedingPendingPeerDeletion() else {
                        return SummaryBackgroundWriteOutcome(didCommit: false, refreshPayload: nil)
                    }
                    var descriptor = FetchDescriptor<MeetingEntry>(
                        predicate: #Predicate { $0.id == meetingID }
                    )
                    descriptor.fetchLimit = 1
                    guard let persisted = try? context.fetch(descriptor).first,
                          persisted.activeJSONLPath == nil,
                          persisted.syncDeletedAt == nil,
                          !hasWinningTombstoneForRow(
                              persisted.syncUpdatedAt ?? persisted.endedAt ?? persisted.startedAt,
                              persisted.syncDeletedAt,
                              persisted.sourceDeviceID
                          ) else {
                        return SummaryBackgroundWriteOutcome(didCommit: false, refreshPayload: nil)
                    }
                    let persistedExistingItems = persisted.actionItems
                    let finalBookmarks = persisted.bookmarks
                    let txMerge = Self.mergeActionItemsPreservingCompletion(
                        existing: persistedExistingItems,
                        incoming: actionItems,
                        enhancedNotes: normalizedEnhanced
                    )
                    persisted.summary = normalizedSummary
                    persisted.enhancedNotes = txMerge.enhancedNotes
                    if let enhancedNotesEngine {
                        persisted.enhancedNotesEngine = enhancedNotesEngine
                    }
                    if let mergedItems = txMerge.items {
                        persisted.actionItemsJSON = mergedItems.isEmpty
                            ? nil
                            : encodeJSONCodable(mergedItems)
                    }
                    persisted.audioPath = resolvedAudioPath ?? persisted.audioPath
                    persisted.markdownPath = resolvedMarkdownPath ?? persisted.markdownPath
                    persisted.originalTranscriptPath = resolvedOriginalTranscriptPath ?? persisted.originalTranscriptPath
                    let existingUpdatedAt = persisted.syncUpdatedAt ?? persisted.endedAt ?? persisted.startedAt
                    persisted.syncUpdatedAt = max(existingUpdatedAt, summaryRevisionAt)
                    persisted.sourceDeviceID = localDeviceIDForSummary
                    let finalItems = txMerge.items ?? persistedExistingItems
                    return SummaryBackgroundWriteOutcome(
                        didCommit: true,
                        refreshPayload: Self.summaryArchiveRefreshPayload(
                            preWriteEnhancedNotes: preWriteEnhanced,
                            initialStandaloneActionItems: initialStandaloneActionItems,
                            initialBookmarks: initialBookmarks,
                            finalEnhancedNotes: txMerge.enhancedNotes,
                            finalStandaloneActionItems: finalItems,
                            finalBookmarks: finalBookmarks
                        )
                    )
                }

                guard let writeOutcome, writeOutcome.didCommit else {
                    await rollbackFallbackFilesIfNeeded()
                    return false
                }

                if let refresh = writeOutcome.refreshPayload,
                   isSummaryStillValidLocked(),
                   let pathToRefresh = (resolvedMarkdownPath ?? existingMarkdownPath)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !pathToRefresh.isEmpty {
                    _ = await self.archiveWriter.rewriteMeetingSection(
                        markdownPath: pathToRefresh,
                        heading: "Enhanced Notes",
                        body: refresh.enhancedNotes,
                        standaloneActionItems: refresh.standaloneActionItems,
                        standaloneBookmarks: refresh.standaloneBookmarks,
                        shouldProceed: summaryStillValidLockedAsync
                    )
                }
                return isSummaryStillValidLocked()
            }
        } onCancel: {
            callerCancelled.withLock { $0 = true }
        }
        guard didCompleteSummaryWrite else { return }
        meetingDataVersion &+= 1

        guard let refreshedEntry = dataStore.meetingEntry(id: meetingID) else { return }

        try Task.checkCancellation()
        let isOfflineOnlySummary = session.isOfflineSyncOnly || refreshedEntry.offlineSyncOnly == true
        let hasDeferredExternalCommit = meetingExternalCommitCoordinator.hasPendingCommit(for: meetingID)
        if !isOfflineOnlySummary && !hasDeferredExternalCommit {
            appleNotesSyncManager.scheduleAutoSync(for: meetingID)
        }
        if !isOfflineOnlySummary,
           canFireMeetingWebhooks,
           !settingsManager.meetingWebhookURL.isEmpty,
           ownerSessionID != nil,
           authManager.activeSessionID == ownerSessionID {
            let webhookURL = settingsManager.meetingWebhookURL
            let sender = meetingWebhookSender
            let snapshot = sender.snapshotEntry(refreshedEntry)
            await sender.enqueueSummaryReady(
                session: session,
                entrySnapshot: snapshot,
                webhookURL: webhookURL,
                summary: normalizedSummary,
                ownerSessionID: ownerSessionID,
                deferSeconds: hasDeferredExternalCommit ? MeetingExternalCommitCoordinator.defaultAutoStopCommitDelaySeconds : 0
            )
        }
    }

    private func makeSummaryArchiveEntry(
        from existingEntry: MeetingEntry,
        session: CompletedMeetingSession,
        summary: String,
        enhancedNotes: String? = nil,
        enhancedNotesEngine: String? = nil,
        actionItems: [MeetingActionItem]? = nil
    ) -> MeetingEntry {
        let archiveEntry = MeetingEntry(id: session.id, startedAt: session.startedAt)
        archiveEntry.endedAt = existingEntry.endedAt ?? session.endedAt
        archiveEntry.detectedApp = existingEntry.detectedApp ?? session.detectedApp?.name
        archiveEntry.customTitle = existingEntry.customTitle ?? session.suggestedTitle
        archiveEntry.durationSeconds = max(existingEntry.durationSeconds, session.durationSeconds)
        archiveEntry.wordCount = max(existingEntry.wordCount, session.wordCount)
        archiveEntry.userNotes = existingEntry.userNotes ?? session.liveNotes.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        archiveEntry.postMeetingNotes = existingEntry.postMeetingNotes ?? session.postMeetingNotes.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        archiveEntry.summary = summary
        archiveEntry.enhancedNotes = enhancedNotes ?? existingEntry.enhancedNotes
        archiveEntry.enhancedNotesEngine = enhancedNotesEngine ?? existingEntry.enhancedNotesEngine
        archiveEntry.actionItems = actionItems ?? existingEntry.actionItems
        archiveEntry.bookmarks = existingEntry.bookmarks.isEmpty ? session.bookmarks : existingEntry.bookmarks
        archiveEntry.templateID = existingEntry.templateID ?? session.selectedTemplateID
        archiveEntry.folderID = existingEntry.folderID
        archiveEntry.isPinned = existingEntry.isPinned
        archiveEntry.audioPath = existingEntry.audioPath
        archiveEntry.markdownPath = existingEntry.markdownPath
        archiveEntry.applyCaptureContext(existingEntry.captureContext ?? session.captureContext)
        archiveEntry.speakerAliases = existingEntry.speakerAliases.isEmpty ? session.speakerAliases : existingEntry.speakerAliases
        return archiveEntry
    }

    private func activeSessionNotePersistPredicate(for session: MeetingSessionInfo) -> @Sendable () -> Bool {
        let sessionID = session.id
        let hasBlockingTombstone: @Sendable () -> Bool
        if session.isContinuation {
            let baselineUpdatedAt = session.priorSyncUpdatedAt
                ?? continuationBaselineRevision[sessionID]?.updatedAt
                ?? session.startedAt
            let baselineSourceDeviceID = session.priorSourceDeviceID
                ?? continuationBaselineRevision[sessionID]?.sourceDeviceID
            hasBlockingTombstone = localMeetingSyncManager.winningMeetingTombstonePredicate(
                for: sessionID,
                rowUpdatedAt: baselineUpdatedAt,
                rowDeletedAt: nil,
                rowSourceDeviceID: baselineSourceDeviceID
            )
        } else {
            hasBlockingTombstone = localMeetingSyncManager.meetingTombstonePredicate(for: sessionID)
        }
        let expectedDeletionEpoch = session.priorDeletionEpoch
            ?? continuationStartDeletionEpoch[sessionID]
            ?? activeSessionStartDeletionEpoch[sessionID]
        if let expectedDeletionEpoch {
            let deletionEpochUnchanged = localMeetingSyncManager.meetingDeletionEpochMatchesPredicate(
                for: sessionID,
                expected: expectedDeletionEpoch
            )
            return { !hasBlockingTombstone() && deletionEpochUnchanged() }
        }
        return { !hasBlockingTombstone() }
    }

    func flushActiveMeetingNotesForShutdownForTesting(
        session: MeetingSessionInfo,
        notepad: MeetingNotepad
    ) {
        meetingNoteAutosaver.stop(for: notepad)
        meetingNoteAutosaver.persistSync(
            sessionID: session.id,
            snapshot: notepad.snapshot,
            expectedActiveJSONLPath: session.jsonlRelativePath,
            canPersist: activeSessionNotePersistPredicate(for: session)
        )
    }

    private func cancelMeetingSummaryTask(for meetingID: UUID) {
        activeMeetingSummaryTasks.removeValue(forKey: meetingID)?.task.cancel()
    }

    private func cancelMeetingContinuationCompetingTasks(for meetingID: UUID) {
        cancelMeetingSummaryTask(for: meetingID)
        cancelledMeetingRefinementIDs.insert(meetingID)
        meetingRefinementErrors.removeValue(forKey: meetingID)
        meetingExternalCommitCoordinator.cancel(meetingID: meetingID)
        Task { await self.meetingWebhookSender.dropPendingForMeeting(meetingID) }
    }

    private func cancelMeetingSummaryTasks(for meetingIDs: [UUID]) {
        for meetingID in meetingIDs {
            cancelMeetingSummaryTask(for: meetingID)
        }
    }

    private func cancelAllMeetingSummaryTasks() {
        let tasks = activeMeetingSummaryTasks.values.map(\.task)
        activeMeetingSummaryTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
    }

    private func cancelAllMeetingSummaryTasksAndWait() async {
        let tasks = activeMeetingSummaryTasks.values.map(\.task)
        activeMeetingSummaryTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
        for task in tasks {
            await task.value
        }
    }

    @discardableResult
    func deleteMeetings(_ meetings: [MeetingEntry]) async -> Bool {
        guard !meetings.isEmpty else { return true }
        let ids = meetings.map(\.id)
        let targetIDSet = Set(ids)
        cancelMeetingSummaryTasks(for: ids)
        cancelledMeetingRefinementIDs.formUnion(ids)
        for id in ids {
            meetingRefinementErrors.removeValue(forKey: id)
        }

        let appSupportRoot = dataStore.appSupportRootOverrideForTesting ?? archiveWriter.appSupportRoot
        let beforeRemoveOverlayHook = dataStore.beforeRemoveMeetingOverlayHookForTesting

        let outcome: (allSucceeded: Bool, deletedIDs: [UUID])
        do {
            outcome = try await MeetingArtifactCoordinator.withExclusiveLock(appSupportRoot: appSupportRoot) {
                let freshSnapshots = try await self.dataStore.fetchFreshMeetingFileSnapshotsChecked(
                    operation: "delete_meetings_fetch_ownership"
                )
                let ownershipSnapshots = freshSnapshots.map(\.artifactOwnershipSnapshot)
                let ownershipState = MeetingArtifactOwnershipState(
                    snapshots: ownershipSnapshots,
                    appSupportRoot: appSupportRoot
                )
                let freshByID = Dictionary(uniqueKeysWithValues: freshSnapshots.map { ($0.id, $0) })

                var candidateTargetPaths = Set<String>()
                for meeting in meetings {
                    let fresh = freshByID[meeting.id]
                    let combinedSnapshot = MeetingArtifactOwnershipSnapshot(
                        id: meeting.id,
                        markdownPath: fresh?.markdownPath ?? meeting.markdownPath,
                        originalTranscriptPath: fresh?.originalTranscriptPath ?? meeting.originalTranscriptPath,
                        refinedTranscriptPath: fresh?.refinedTranscriptPath ?? meeting.refinedTranscriptPath,
                        audioPath: fresh?.audioPath ?? meeting.audioPath,
                        activeJSONLPath: fresh?.activeJSONLPath ?? meeting.activeJSONLPath
                    )
                    candidateTargetPaths.formUnion(
                        MeetingArtifactOwnershipState.standardizedOwnedPaths(
                            for: combinedSnapshot,
                            appSupportRoot: appSupportRoot
                        )
                    )
                    if let localRefined = meeting.refinedTranscriptPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !localRefined.isEmpty {
                        candidateTargetPaths.insert(
                            ArchiveWriter.resolveAppSupportPath(localRefined, appSupportRoot: appSupportRoot)
                                .standardizedFileURL.path
                        )
                    }
                }

                let reconcileReport = await Task.detached(priority: .utility) {
                    MeetingArtifactCoordinator.reconcileStagedRemovalsLocked(
                        appSupportRoot: appSupportRoot,
                        ownershipState: ownershipState,
                        excludedMeetingIDs: targetIDSet
                    )
                }.value
                if reconcileReport.blocksOperation(targetingPaths: candidateTargetPaths) {
                    print(
                        "[AppState] Aborting deleteMeetings due to unresolved staged artifact reconciliation "
                            + "(staging=\(reconcileReport.unresolvedStagingManifestCount), "
                            + "committed=\(reconcileReport.unresolvedCommittedManifestCount), "
                            + "failure=\(reconcileReport.failureReason ?? "none"))"
                    )
                    return (false, [])
                }

                var allSucceeded = true
                var deletedIDs: [UUID] = []

                for meeting in meetings {
                    let meetingID = meeting.id
                    let fresh = freshByID[meetingID]
                    let markdownPath = fresh?.markdownPath ?? meeting.markdownPath
                    let originalTranscriptPath = fresh?.originalTranscriptPath ?? meeting.originalTranscriptPath
                    let refinedTranscriptPath = fresh?.refinedTranscriptPath ?? meeting.refinedTranscriptPath
                    let audioPath = fresh?.audioPath ?? meeting.audioPath
                    let activeJSONLPath = fresh?.activeJSONLPath ?? meeting.activeJSONLPath
                    var extraPaths: [String] = []
                    if let localRefined = meeting.refinedTranscriptPath,
                       localRefined != refinedTranscriptPath {
                        extraPaths.append(localRefined)
                    }
                    let immutableExtraPaths = extraPaths

                    // Because `deleteMeetings` commits rows one-by-one, exclude ONLY previously
                    // committed deletions plus THIS single row being deleted in this commit so all
                    // remaining rows (including later items in `meetings` until their own commit)
                    // stay protected (case-, symlink-, and inode-aware) from having shared
                    // recordings or transcripts staged away.
                    let survivingProtectedFiles = ownershipState.protectedFiles(
                        excludingMeetingIDs: Set(deletedIDs).union([meetingID])
                    )

                    // Phase 1: Stage all meeting files, exact-stem overlays, and journaled
                    // pending-cleanup overlays (preserving `fileIdentity`) for this meeting,
                    // skipping any protected file.
                    let staging = StagedFileRemoval(
                        appSupportRoot: appSupportRoot,
                        operation: .delete(meetingIDs: [meetingID])
                    )
                    let stageResult: Result<[PendingRefinedOverlayCleanupEntry], Error> = await Task.detached(
                        priority: .utility
                    ) {
                        do {
                            let journalEntries = try PendingRefinedOverlayCleanupJournal.entries(
                                forMeetingIDs: [meetingID],
                                appSupportRoot: appSupportRoot
                            )
                            try DataStore.stageMeetingFiles(
                                meetingID: meetingID,
                                markdownPath: markdownPath,
                                originalTranscriptPath: originalTranscriptPath,
                                refinedTranscriptPath: refinedTranscriptPath,
                                audioPath: audioPath,
                                activeJSONLPath: activeJSONLPath,
                                extraActiveOverlayPaths: immutableExtraPaths,
                                pendingCleanupJournalEntries: journalEntries,
                                survivingProtectedFiles: survivingProtectedFiles,
                                staging: staging,
                                appSupportRoot: appSupportRoot,
                                beforeRemoveOverlayHook: beforeRemoveOverlayHook
                            )
                            return .success(journalEntries)
                        } catch {
                            staging.rollback()
                            return .failure(error)
                        }
                    }.value

                    let journalEntries: [PendingRefinedOverlayCleanupEntry]
                    switch stageResult {
                    case .success(let entries):
                        journalEntries = entries
                    case .failure(let error):
                        allSucceeded = false
                        print("[AppState] Failed to remove files for meeting \(meetingID.uuidString): \(error)")
                        continue
                    }

                    // Phase 2: Commit SwiftData deletion (with sync tombstone). Roll back staged files on failure.
                    guard await self.dataStore.delete(
                        meeting,
                        commit: { save in
                            try self.localMeetingSyncManager.commitMeetingDeletions([meetingID], save)
                        }
                    ) else {
                        await Task.detached(priority: .utility) {
                            _ = staging.rollback()
                        }.value
                        allSucceeded = false
                        continue
                    }

                    if self.dataStore.simulatePostCommitCrashBeforeFinalizeForTesting?("delete_meetings") == true {
                        return (false, deletedIDs)
                    }

                    // Phase 3: Finalize staged deletion (marking manifest committed first and
                    // pruning confirmed-cleaned journal entries BEFORE removing the manifest),
                    // then remove voiceprints.
                    let finalizeResult = await Task.detached(priority: .utility) {
                        let result = staging.finalize(
                            protectedFiles: survivingProtectedFiles,
                            journalEntriesToPrune: journalEntries
                        )
                        let vault = MeetingVoiceprintVault()
                        vault.removeAllContributions(forMeetingID: meetingID)
                        return result
                    }.value

                    if !finalizeResult.succeeded {
                        allSucceeded = false
                        print("[AppState] Failed to finalize staged file removal for meeting \(meetingID.uuidString)")
                    }

                    deletedIDs.append(meetingID)
                    await MainActor.run {
                        self.invalidatePersonMergeUndos(forMeetingID: meetingID)
                        self.voiceprintSuggestionService.invalidateCache()
                    }
                }

                return (allSucceeded, deletedIDs)
            }
        } catch {
            print("[AppState] Failed to prepare meeting deletion: \(error)")
            return false
        }

        for meetingID in outcome.deletedIDs {
            InterruptedMeetingMarkerStore.clearIfMatching(meetingID: meetingID)
            MeetingScreenThumbnailStore.deleteSessionDirectory(
                meetingID: meetingID.uuidString.lowercased(),
                appSupportRoot: appSupportRoot
            )
            feedManager.remove(id: meetingID)
            await retractMemorySource(type: .meeting, id: meetingID)
        }
        return outcome.allSucceeded
    }

    func ensureMeetingPromptAuthorization() async {
        guard settingsManager.meetingJoinPromptEnabled else { return }
        _ = await meetingPromptNotifier.requestAuthorizationIfNeeded()
    }

    @discardableResult
    func requestAccessibilityAuthorizationIfNeeded() -> Bool {
        guard !AXIsProcessTrusted() else { return true }

        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary
        let isTrusted = AXIsProcessTrustedWithOptions(options)
        if !isTrusted {
            openAccessibilitySettings()
        }
        return isTrusted
    }

    func ensureMeetingRecordingSetupAuthorization() async {
        let micGranted = await MeetingMicrophoneCapturePermission.ensureMicrophoneAccess()

        let needsAccessibility = settingsManager.meetingJoinPromptEnabled || settingsManager.meetingAutoStartEnabled
        let accessibilityGranted = needsAccessibility ? requestAccessibilityAuthorizationIfNeeded() : nil

        let promptGranted: Bool? = settingsManager.meetingJoinPromptEnabled
            ? await meetingPromptNotifier.requestAuthorizationIfNeeded()
            : nil

        let calendarGranted: Bool? = settingsManager.meetingUseCalendarHints
            ? await meetingContextDetector.requestCalendarAuthorizationIfNeeded(userInitiated: true)
            : nil

        captureMeetingSetupAuthorizationEvent(
            source: "recording_setup",
            micGranted: micGranted,
            accessibilityGranted: accessibilityGranted,
            promptGranted: promptGranted,
            calendarGranted: calendarGranted
        )

        await refreshMeetingDetection()
    }

    func ensureMeetingAutomationSetupAuthorization() async {
        let accessibilityGranted = requestAccessibilityAuthorizationIfNeeded()

        let promptGranted: Bool? = settingsManager.meetingJoinPromptEnabled
            ? await meetingPromptNotifier.requestAuthorizationIfNeeded()
            : nil

        let calendarGranted: Bool? = settingsManager.meetingUseCalendarHints
            ? await meetingContextDetector.requestCalendarAuthorizationIfNeeded(userInitiated: true)
            : nil

        captureMeetingSetupAuthorizationEvent(
            source: "automation_setup",
            micGranted: nil,
            accessibilityGranted: accessibilityGranted,
            promptGranted: promptGranted,
            calendarGranted: calendarGranted
        )

        await refreshMeetingDetection()
    }

    /// After calendar access is granted from the web Settings: reload the
    /// day's meetings and turn on calendar matching for detection.
    func refreshMeetingCalendarAfterAuthorization() async {
        analyticsManager.capture("meeting_calendar_connected", properties: ["source": "web_settings"])
        meetingCalendarDataVersion &+= 1
        syncMeetingCalendarPromptSchedule()
        await refreshMeetingDetection()
    }

    private func captureMeetingSetupAuthorizationEvent(
        source: String,
        micGranted: Bool?,
        accessibilityGranted: Bool?,
        promptGranted: Bool?,
        calendarGranted: Bool?
    ) {
        var properties: [String: Any] = ["source": source]
        if let micGranted { properties["mic_granted"] = micGranted }
        if let accessibilityGranted { properties["accessibility_granted"] = accessibilityGranted }
        if let promptGranted { properties["notification_granted"] = promptGranted }
        if let calendarGranted { properties["calendar_granted"] = calendarGranted }
        let granted = [micGranted, accessibilityGranted, promptGranted, calendarGranted].compactMap { $0 }
        properties["all_granted"] = !granted.isEmpty && granted.allSatisfy { $0 }
        analyticsManager.capture("meeting_setup_authorization_requested", properties: properties)
    }

    func dismissMeetingPrompt(for detectedMeeting: MeetingContextDetector.DetectedMeeting) {
        meetingPromptNotifier.clearPrompt()
        meetingPromptNotifier.clearCalendarPrompt(for: detectedMeeting)
        meetingContextDetector.recordPromptDismissal(for: detectedMeeting)
        if meetingCompanionState.phase == .detecting {
            meetingScratchpadWindowController.close()
        }
        analyticsManager.capture("meeting_prompt_dismissed", properties: [
            "app_name": detectedMeeting.app.name,
            "has_calendar_hint": detectedMeeting.calendarHint != nil
        ])
    }

    @discardableResult
    func ensureMeetingCalendarAuthorization(userInitiated: Bool = false) async -> Bool {
        guard settingsManager.meetingUseCalendarHints else { return false }
        let granted = await meetingContextDetector.requestCalendarAuthorizationIfNeeded(userInitiated: userInitiated)
        if granted, userInitiated { syncMeetingCalendarPromptSchedule() }
        return granted
    }

    func refreshMeetingDetection() async {
        guard shouldRunMeetingContextDetector else { return }
        await meetingContextDetector.reevaluateDetection()
    }

    private func persistManualNotesMeeting(
        title: String?,
        startedAt: Date,
        endedAt: Date?,
        durationSeconds: Double,
        captureContext: MeetingCaptureContext
    ) async -> MeetingEntry {
        let entryID = UUID()
        let normalizedTitle: String? = {
            guard let title else { return nil }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()
        let speakerAliases = meetingSpeakerAliases(
            speakers: [.you, .them],
            captureContext: captureContext
        )
        _ = await dataStore.performBackgroundWrite { context in
            let entry = MeetingEntry(
                id: entryID,
                startedAt: startedAt,
                endedAt: endedAt,
                durationSeconds: durationSeconds,
                wordCount: 0
            )
            entry.applyCaptureContext(captureContext)
            entry.customTitle = normalizedTitle
            entry.speakerAliases = speakerAliases
            context.insert(entry)
        }

        let entry = dataStore.meetingEntry(id: entryID) ?? {
            let fallback = MeetingEntry(
                id: entryID,
                startedAt: startedAt,
                endedAt: endedAt,
                durationSeconds: durationSeconds,
                wordCount: 0
            )
            fallback.applyCaptureContext(captureContext)
            fallback.customTitle = normalizedTitle
            fallback.speakerAliases = speakerAliases
            return fallback
        }()
        feedManager.record(entry)
        return entry
    }

    private func syncMeetingAutomationSettings() async {
        if settingsManager.meetingAutoStopEnabled {
            if let activeMeetingLifecycleContext {
                meetingContextDetector.beginLifecycleTracking(for: activeMeetingLifecycleContext)
                await meetingContextDetector.refreshLifecycleTracking()
            }
        } else {
            meetingContextDetector.stopLifecycleTracking()
        }

        if settingsManager.meetingAutoStartEnabled || settingsManager.meetingJoinPromptEnabled {
            await refreshMeetingDetection()
        }
    }

    private var shouldScheduleMeetingCalendarPrompts: Bool {
        AppRuntime.supportsUserNotifications
            && settingsManager.meetingRecordingEnabled
            && settingsManager.meetingJoinPromptEnabled
            && settingsManager.meetingUseCalendarHints
    }

    private func syncMeetingCalendarPromptSchedule() {
        guard shouldScheduleMeetingCalendarPrompts else {
            meetingCalendarPromptRefreshTask?.cancel()
            meetingCalendarPromptRefreshTask = nil
            meetingPromptNotifier.clearCalendarPrompts()
            return
        }

        guard meetingCalendarPromptRefreshTask == nil else {
            Task { @MainActor [weak self] in
                await self?.refreshMeetingCalendarPrompts()
            }
            return
        }

        meetingCalendarPromptRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshMeetingCalendarPrompts()

            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15 * 60))
                guard !Task.isCancelled else { return }
                await self.refreshMeetingCalendarPrompts()
            }
        }
    }

    private func handleMeetingCalendarStoreChanged() {
        guard settingsManager.meetingUseCalendarHints else {
            return
        }

        meetingCalendarStoreChangeTask?.cancel()
        meetingCalendarStoreChangeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.meetingCalendarDataVersion &+= 1
            self.syncMeetingCalendarPromptSchedule()
            if self.settingsManager.meetingRecordingEnabled {
                await self.refreshMeetingDetection()
            }
        }
    }

    private func refreshMeetingCalendarPrompts() async {
        guard shouldScheduleMeetingCalendarPrompts else { return }
        // Check calendar permission before any notification work. A failed
        // EventKit prompt can itself emit the store-change event that gets us here.
        guard await meetingContextDetector.requestCalendarAuthorizationIfNeeded() else {
            meetingPromptNotifier.clearCalendarPrompts()
            return
        }
        guard await meetingPromptNotifier.requestAuthorizationIfNeeded() else { return }

        let now = Date()
        let ignoredEventIDs = Set(settingsManager.meetingTimelineIgnoredEventIDs)
        let hiddenEventIDs = Set(settingsManager.meetingTimelineHiddenEventIDs)
        let events = await calendarHintSource.calendarEvents(
            from: now,
            to: now.addingTimeInterval(24 * 60 * 60)
        )
        .filter { event in
            guard event.startDate > now else { return false }
            guard event.conferencingURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                return false
            }
            guard !ignoredEventIDs.contains(event.id), !hiddenEventIDs.contains(event.id) else {
                return false
            }
            return true
        }

        await meetingPromptNotifier.scheduleCalendarPrompts(for: events, now: now)
    }

    private var shouldRunMeetingContextDetector: Bool {
        guard meetingRecorderManager != nil, settingsManager.meetingRecordingEnabled else {
            return false
        }
        return settingsManager.meetingJoinPromptEnabled
            || settingsManager.meetingAutoStartEnabled
            || settingsManager.meetingAutoStopEnabled
            || settingsManager.meetingUseCalendarHints
            || !settingsManager.meetingTimelineAutoRecordEventIDs.isEmpty
    }

    private func syncMeetingDetectionState() {
        if shouldRunMeetingContextDetector {
            meetingContextDetector.start()
            meetingNetworkDropMonitor.start()
        } else {
            meetingContextDetector.stop()
            meetingNetworkDropMonitor.stop()
            meetingPromptNotifier.clearPrompt()
        }
    }

    private func handleMeetingRecordingEnabledChanged() async {
        syncMeetingDetectionState()
        guard settingsManager.meetingRecordingEnabled else {
            syncMeetingCalendarPromptSchedule()
            return
        }

        if settingsManager.meetingJoinPromptEnabled {
            await ensureMeetingPromptAuthorization()
        }
        if settingsManager.meetingUseCalendarHints {
            await ensureMeetingCalendarAuthorization()
        }
        syncMeetingCalendarPromptSchedule()
        await refreshMeetingDetection()
    }

    private func refreshMeetingDetectionAfterLocalCaptureIfNeeded() {
        guard !isLocalCaptureSuppressingMeetingAutomation else { return }
        guard shouldRunMeetingContextDetector else { return }
        guard settingsManager.meetingJoinPromptEnabled || settingsManager.meetingAutoStartEnabled else { return }
        Task { @MainActor [weak self] in
            await self?.refreshMeetingDetection()
        }
    }

    private func reboundLifecycleMeeting(
        for event: MeetingCalendarEvent,
        activeSession: MeetingSessionInfo?
    ) -> MeetingContextDetector.DetectedMeeting? {
        if let activeMeetingLifecycleContext {
            return activeMeetingLifecycleContext.replacingCalendarHint(event.hint)
        }

        if let currentMeeting = meetingContextDetector.currentMeeting {
            if let detectedApp = activeSession?.detectedApp,
               currentMeeting.app.bundleID.caseInsensitiveCompare(detectedApp.bundleID) != .orderedSame {
                // Ignore unrelated detector state and fall back to the recording session context below.
            } else {
                return currentMeeting.replacingCalendarHint(event.hint)
            }
        }

        if let detectedApp = activeSession?.detectedApp {
            return MeetingContextDetector.DetectedMeeting(
                app: detectedApp,
                windowTitle: event.title,
                browserURL: event.conferencingURL,
                calendarHint: event.hint,
                autoStartEligible: false
            )
        }

        return nil
    }

    private func beginMeetingScratchpadProcessing(_ notepad: MeetingNotepad) {
        notepad.beginProcessing(stages: [
            (
                MeetingScratchpadProcessingStageID.determineLanguage.rawValue,
                "Stopping audio capture"
            ),
            (
                MeetingScratchpadProcessingStageID.understandContext.rawValue,
                "Understanding the context"
            ),
            (
                MeetingScratchpadProcessingStageID.identifyParticipants.rawValue,
                "Identifying the participants"
            ),
            (
                MeetingScratchpadProcessingStageID.resolveSpeakerNames.rawValue,
                "Thinking about how to refer to people"
            ),
            (
                MeetingScratchpadProcessingStageID.saveMeeting.rawValue,
                "Saving transcript and notes"
            ),
        ])
    }

    private func updateMeetingScratchpadProcessing(
        _ notepad: MeetingNotepad,
        stage: MeetingScratchpadProcessingStageID,
        status: MeetingNotepad.ProcessingStage.Status,
        detail: String? = nil
    ) {
        notepad.updateProcessingStage(id: stage.rawValue, status: status, detail: detail)
    }

    nonisolated static func finalizeCleanedUtterance(
        _ utterance: MeetingUtterance,
        cleanedText: String
    ) -> MeetingUtterance? {
        guard !cleanedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return MeetingUtterance(
            text: cleanedText,
            speaker: utterance.speaker,
            timestamp: utterance.timestamp,
            mediaOffsetSeconds: utterance.mediaOffsetSeconds
        )
    }

    private func cleanupMeetingUtterances(_ utterances: [MeetingUtterance]) async -> [MeetingUtterance] {
        guard !utterances.isEmpty else { return utterances }

        // 1. Echo suppression: remove mic utterances that echo system audio
        var micUtterances = utterances.filter { $0.speaker == .you }
        let systemUtterances = utterances.filter { $0.speaker != .you }
        MeetingEchoSuppressor.suppress(micUtterances: &micUtterances, systemUtterances: systemUtterances)
        let deduped = (micUtterances + systemUtterances).sorted { $0.timestamp < $1.timestamp }

        // 2. Post-processing: filler removal, ITN, dictionary corrections, formatting
        var result = [MeetingUtterance]()
        result.reserveCapacity(deduped.count)
        for u in deduped {
            let processed = await postProcessor.process(u.text, language: settingsManager.transcriptionLanguage)
            let cleaned = await wordBoundaryCheckedText(processed, source: u.text).text
            if let finalized = Self.finalizeCleanedUtterance(u, cleanedText: cleaned) {
                result.append(finalized)
            }
        }
        return result
    }

    private func syncAmbientContextState() {
        // Never before onboarding: the AX grant is explained there as typing
        // delivery, so ambient reads must not begin until the user has at
        // least seen the flow that could have told them.
        if settingsManager.onboardingCompleted
            && settingsManager.ambientContextEnabled
            && settingsManager.contextMetadataEnabled
            && !settingsManager.hipaaMode {
            ambientContextCollector.start()
        } else {
            ambientContextCollector.stop()
        }
    }

    private func syncMCPServerState() {
        if settingsManager.mcpServerEnabled {
            mcpManager.enable()
        } else {
            mcpManager.disable()
        }
    }

    private func syncLocalAPIState() {
        if settingsManager.localAPIEnabled {
            localAPIServer.start()
        } else {
            localAPIServer.stop()
        }
    }

    func syncRemoteMCPState() {
        remoteMCPManager.sync(
            enabled: settingsManager.remoteMCPEnabled,
            mode: settingsManager.remoteMCPMode,
            customPublicURL: settingsManager.remoteMCPCustomURL,
            secretPathEnabled: settingsManager.remoteMCPSecretPathEnabled,
            hipaaMode: settingsManager.hipaaMode
        )
    }

    private func syncLocalPhoneSyncState() {
        localMeetingSyncManager.syncEnabledState()
    }

    struct TerminationReadiness: Sendable, Equatable {
        let allInferenceQuiesced: Bool
    }

    func shutdown() {
        isShuttingDown = true
        clearSpeculativeTriggerOverlayTracking()
        launchCoordinator.cancelAll()
        endModelWaitStatusObservation()
        postOnboardingAIWarmupTask?.cancel()
        postOnboardingAIWarmupTask = nil
        commandPairingCoordinator.stop()
        activeCommandTask?.cancel()
        activeCommandTask = nil
        activeInterruptedCaptureRecoveryTask?.task.cancel()
        disarmRunawayGuard()
        runawayGuard.initialLockProbeTask?.cancel()
        runawayGuard.sleepPowerGate?.stop()
        syncRunawayPreRollVeto()
        retireInFlightAudioStartsForTerminalLifecycle(reason: "shutdown")
        systemPowerTransitionCoordinator.invalidate()
        cancelPendingMeetingSavedDismissal()
        cancelAllMeetingSummaryTasks()
        lastSavedMeetingAutoOpened = false
        meetingFloatingNotesController.closeAndReset(animated: false)
        vocabularyBoostDownloadController.cancel()
        audioWarmUpRecoveryCoordinator.cancelPendingActivation()
        audioRecorder.teardownWarmSession()
        setLowLatencyWarmActivity(false)
        settingsManager.persistAll()
        dataStore.saveChanges()
        // A pending revert can't fire after quit, so give the clipboard back now.
        pasteManager.endRecoveryClipboardHold()
        var properties: [String: Any] = [
            "selected_settings_tab": selectedSettingsTab?.rawValue ?? "unknown",
            "was_recording": isRecording,
            "dictation_count": analyticsManager.currentSessionDictationCount
        ]
        if let sessionDurationMs = analyticsManager.currentSessionDurationMs() {
            properties["session_duration_ms"] = sessionDurationMs
        }
        analyticsManager.markCleanSessionExit()
        analyticsManager.capture("app_quit", properties: properties)
        analyticsManager.flush()
        hotkeyManager.teardown()
        KeyboardShortcuts.removeHandler(for: .pasteLastDictation)
        let hasRecoveryOwnership = activeCaptureRecoveryID != nil
            || hasUnreadableActiveCaptureRecovery
        if DictationShutdownCleanupPolicy.shouldDeleteRecorderArtifacts(
            isRecording: isRecording,
            isStartingRecording: isStartingRecording,
            isFinishingCapture: isFinishingCapture,
            hasRecoveryOwnership: hasRecoveryOwnership
        ) {
            dictationManager.cleanup(preserveRecoveryArtifact: false)
        }
        pendingRejoinMeetingTask?.cancel()
        pendingRejoinMeetingTask = nil
        meetingContextDetector.stop()
        meetingNetworkDropMonitor.stop()
        meetingExternalCommitCoordinator.cancelAll()
        meetingPromptNotifier.clearPrompt()
        pendingModelReadyNotificationModelID = nil
        modelPreparationNotificationGeneration &+= 1
        modelRegistry.onPreparationFinished = nil
        meetingCalendarPromptRefreshTask?.cancel()
        meetingCalendarPromptRefreshTask = nil
        meetingCalendarStoreChangeTask?.cancel()
        meetingCalendarStoreChangeTask = nil
        if let manager = meetingRecorderManager,
           let session = manager.activeSession {
            meetingNoteAutosaver.stop(for: manager.notepad)
            // Synchronous on the main context — `applicationWillTerminate` returns
            // and the process exits immediately afterward, so a fire-and-forget
            // Task would lose the user's last edits.
            meetingNoteAutosaver.persistSync(
                sessionID: session.id,
                snapshot: manager.notepad.snapshot,
                expectedActiveJSONLPath: session.jsonlRelativePath,
                canPersist: activeSessionNotePersistPredicate(for: session)
            )
        }
        meetingRecorderManager?.flushActiveSession()
        workspaceSyncEngine.stop()
        remoteMCPManager.stop()
        localAPIServer.stop()
        localMeetingSyncManager.stop()
        microphoneLidObserver.stop()
        wordLearningPromptCoordinator.teardown()
        memoryWhispers.caretPresenter.unbind()
        wordLearningPromptPopover?.teardown()
        wordLearningPromptPopover = nil
        indicatorRouter?.teardown()
        indicatorRouter = nil
        liveFieldStreaming.teardown()
        if let observer = distributedRefinementObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            distributedRefinementObserver = nil
        }
        notificationObservers.removeAll()
    }

    var needsDeferredTerminationForMeetingFinalization: Bool {
        needsDeferredTermination
    }

    var needsDeferredTermination: Bool {
        meetingRecorderManager?.isRecording == true
            || meetingRecorderManager?.isStartingSession == true
            || meetingRecorderManager?.isFinalizing == true
            || meetingRecorderManager?.isDiscarding == true
            || meetingRecorderManager?.hasUnexitedBackgroundInferenceTasks == true
            || isFinishingCapture
            || hotMicManager.isActive
    }

    func prepareForApplicationTermination(timeout: Duration = .seconds(8)) async -> TerminationReadiness {
        isShuttingDown = true
        launchCoordinator.cancelAll()
        endModelWaitStatusObservation()
        postOnboardingAIWarmupTask?.cancel()
        postOnboardingAIWarmupTask = nil
        cancelAllMeetingSummaryTasks()
        disarmRunawayGuard()
        runawayGuard.initialLockProbeTask?.cancel()
        runawayGuard.sleepPowerGate?.stop()
        syncRunawayPreRollVeto()
        retireInFlightAudioStartsForTerminalLifecycle(reason: "shutdown")
        pendingRejoinMeetingTask?.cancel()
        pendingRejoinMeetingTask = nil
        meetingContextDetector.stop()
        meetingNetworkDropMonitor.stop()

        if let manager = meetingRecorderManager,
           manager.isRecording,
           let activeID = manager.activeSession?.id {
            if let session = manager.activeSession {
                meetingNoteAutosaver.stop(for: manager.notepad)
                let canPersistNotes = activeSessionNotePersistPredicate(for: session)
                meetingNoteAutosaver.persistSync(
                    sessionID: session.id,
                    snapshot: manager.notepad.snapshot,
                    expectedActiveJSONLPath: session.jsonlRelativePath,
                    canPersist: canPersistNotes
                )
                if canPersistNotes() {
                    InterruptedMeetingMarkerStore.save(meetingID: activeID, endedAt: Date())
                }
            }
        }

        let manager = meetingRecorderManager
        let hotMic = hotMicManager
        let reconciler = memoryReconciler

        struct TerminationRaceState {
            var settled = false
            var cleanupTask: Task<Void, Never>?
            var timeoutTask: Task<Void, Never>?
        }
        let raceState = OSAllocatedUnfairLock(initialState: TerminationRaceState())
        let completedCleanly = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let cleanup = Task { @MainActor [weak self] in
                let meetingQuiesced = await manager?.prepareForApplicationTermination(waitForLingeringTasks: true) ?? true
                await self?.meetingExternalCommitCoordinator.flushAllForShutdown()
                while !Task.isCancelled && (self?.isFinishingCapture == true) {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                if hotMic.isActive {
                    await hotMic.stop()
                }
                await reconciler.shutdown()
                let finishingStillActive = self?.isFinishingCapture ?? false
                let hasLingeringInference = manager?.hasUnexitedBackgroundInferenceTasks ?? false
                let result = !Task.isCancelled && meetingQuiesced && !finishingStillActive && !hasLingeringInference
                let outcome: (shouldResume: Bool, timer: Task<Void, Never>?) = raceState.withLock { state in
                    guard !state.settled else { return (false, nil) }
                    state.settled = true
                    let timer = state.timeoutTask
                    state.timeoutTask = nil
                    state.cleanupTask = nil
                    return (true, timer)
                }
                if outcome.shouldResume {
                    outcome.timer?.cancel()
                    continuation.resume(returning: result)
                }
            }

            let timer = Task {
                try? await Task.sleep(for: timeout)
                let outcome: (shouldResume: Bool, cleanup: Task<Void, Never>?) = raceState.withLock { state in
                    guard !state.settled else { return (false, nil) }
                    state.settled = true
                    let task = state.cleanupTask
                    state.cleanupTask = nil
                    state.timeoutTask = nil
                    return (true, task)
                }
                if outcome.shouldResume {
                    outcome.cleanup?.cancel()
                    continuation.resume(returning: false)
                }
            }

            let postRegister = raceState.withLock { state -> (cancelCleanup: Bool, cancelTimer: Bool) in
                if state.settled {
                    return (true, true)
                }
                state.cleanupTask = cleanup
                state.timeoutTask = timer
                return (false, false)
            }
            if postRegister.cancelCleanup { cleanup.cancel() }
            if postRegister.cancelTimer { timer.cancel() }
        }

        AppTerminationGate.markTerminating()
        return TerminationReadiness(allInferenceQuiesced: completedCleanly)
    }

    func waitForMeetingFinalizationBeforeTermination(timeout: Duration = .seconds(15)) async {
        _ = await prepareForApplicationTermination(timeout: timeout)
    }

    /// Registers a default-center observer on the main queue, retained by
    /// `notificationObservers` so `shutdown()` removes it. Use instead of a bare
    /// `NotificationCenter.default.addObserver` whose token would be discarded.
    @discardableResult
    func observeDefault(
        _ name: Notification.Name,
        using block: @escaping @Sendable (Notification) -> Void
    ) -> NSObjectProtocol {
        notificationObservers.observe(name, using: block)
    }

    // MARK: - Indicator setup

    func repositionAllIndicatorsForDisplayChange() {
        indicatorRouter?.repositionActiveVisualization()
        meetingScratchpadWindowController.repositionForDisplayChange()
    }

    private func setupIndicators() {
        guard indicatorRouter == nil else { return }
        let router = IndicatorVisualizationRouter(appState: self, coordinator: notchCoordinator)
        router.setup()
        indicatorRouter = router
        configureIndicatorMicSwitcher()
        cursorPasteHint.indicatorAnchorProvider = { [weak self] in
            self?.dictationIndicatorAnchor()
        }
        cursorPasteHint.surfaceStyleProvider = { [weak self] in
            guard let self else { return .dark }
            return GlassPillFeatureFlag.surfaceStyle(settings: self.settingsManager)
        }
        let promptPopover = WordLearningPromptPopoverController(
            coordinator: notchCoordinator,
            appState: self,
            statusItemRectProvider: { [weak self] in
                self?.statusItemAnchorRectProvider?()
            }
        )
        promptPopover.setup()
        wordLearningPromptPopover = promptPopover
        configureMemoryWhispers()
        wordLearningPromptCoordinator.start()
    }

    // MARK: - Hotkey wiring

    /// Matches the recorder's own key-down arm timeout.
    nonisolated private static let offMainPressArmSeconds: TimeInterval = 3

    private func wireHotkeys() {
        // Kept from the press itself, on the event-tap thread: with Instant-on
        // the microphone is already delivering, so a main-actor stall delays
        // the notch but not the words. The arm expires by itself if the press
        // never becomes a capture.
        let captureSink = audioRecorder.captureSink
        let preRollVeto = runawayGuard.preRollVetoLock
        hotkeyManager.setTriggerDownOffMainHandler {
            preRollVeto.withLock { isVetoed in
                guard !isVetoed else { return }
                captureSink.arm(expiresAfter: Self.offMainPressArmSeconds)
            }
        }
        configureHotkeyCallbacks()
        hotkeyManager.setup(
            triggers: settingsManager.hotkeyTriggers,
            mode: settingsManager.hotkeyMode,
            holdToTalkLockEnabled: settingsManager.hotkeyHoldLockEnabled,
            doubleTapLockEnabled: settingsManager.hotkeyDoubleTapLockEnabled
        )
    }

    func selectPrimaryHotkeyTrigger(_ trigger: HotkeyTrigger) {
        settingsManager.setHotkeyBindings(
            primary: trigger,
            alternates: settingsManager.hotkeyAlternateTriggers
        )
        hotkeyManager.reconfigure(
            triggers: settingsManager.hotkeyTriggers,
            mode: settingsManager.hotkeyMode,
            holdToTalkLockEnabled: settingsManager.hotkeyHoldLockEnabled,
            doubleTapLockEnabled: settingsManager.hotkeyDoubleTapLockEnabled
        )
    }

    /// The capture callbacks the hotkey fires. Hold starts return before
    /// their pending-recovery check so a release reaches `endDictation` /
    /// `endMemo` while it runs; toggle dictation keeps awaiting the whole
    /// start, which its state machine expects.
    private func configureHotkeyCallbacks() {
        hotkeyManager.onCapturePreparation = { [weak self] in self?.prepareMicrophoneForCaptureGesture() }
        hotkeyManager.onCapturePreparationCancelled = { [weak self] in self?.cancelSpeculativeTriggerOverlayIfNeeded() }
        hotkeyManager.onDictationStart = { [weak self] in
            guard let self else { return }
            let triggerUptime = self.hotkeyManager.consumeCaptureGestureUptime()
            if self.settingsManager.hotkeyMode == .hold {
                self.beginHoldDictationStart(triggerUptime: triggerUptime)
            } else {
                await self.startDictation(triggerUptime: triggerUptime)
            }
        }
        hotkeyManager.onDictationEnd = { [weak self] in
            guard let self else { return }
            await self.endDictation(
                triggerUptime: self.hotkeyManager.consumeCaptureStopUptime(),
                effectiveEndUptime: self.hotkeyManager.consumeCaptureEffectiveEndUptime()
            )
        }
        // The memo chord is always a hold.
        hotkeyManager.onMemoStart      = { [weak self] in self?.beginHoldMemoStart() }
        hotkeyManager.onMemoEnd        = { [weak self] in await self?.endMemo() }
        hotkeyManager.onPromoteDictationToMemo = { [weak self] in
            await self?.promoteActiveDictationToMemo() ?? false
        }
        hotkeyManager.onRecordingLock  = { [weak self] in await self?.lockCurrentRecording() }
        hotkeyManager.onCancel         = { [weak self] in await self?.cancelActiveInteraction() }
        // An open mic picker takes Escape for itself; the recording carries on.
        hotkeyManager.escapeInterceptor = { MicSwitcherPopoverController.shared.consumeEscape() }
    }

    func refreshRuntimePermissions() {
        runtimeSupportActions.refreshRuntimePermissions()
    }

    /// macOS may bind fn to a system action ("Show Emoji", "Start Dictation", etc.),
    /// which silently consumes the keystroke before our event tap sees it. Surface a
    /// notch warning at launch so the user knows why fn appears dead.
    private func warnIfFnTriggerCapturedByOS() {
        guard settingsManager.hotkeyTriggers.contains(.fn) else { return }
        Task { @MainActor [weak self] in
            let diagnostics = await Task.detached(priority: .utility) {
                HotkeyDiagnostics.current()
            }.value
            guard !Task.isCancelled,
                  let self,
                  !self.isShuttingDown,
                  self.settingsManager.hotkeyTriggers.contains(.fn),
                  let action = diagnostics.fnSystemAction else {
                return
            }
            Self.log.warning("fn is bound to system action '\(action, privacy: .public)' — keystrokes will be swallowed by macOS")
            // Defer until the notch window is visible.
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled,
                  !self.isShuttingDown,
                  self.settingsManager.hotkeyTriggers.contains(.fn) else {
                return
            }
            self.notchCoordinator.showError(
                "macOS uses fn for \(action). Change it in System Settings → Keyboard, or pick another trigger.",
                subtype: .generic
            )
        }
    }

    var resolvedInputDevice: AudioInputDevice? {
        audioInputDeviceManager.candidates(using: settingsManager).first
    }

    /// `rescanHardware: false` recomputes the routing label from the device list
    /// the hardware listeners already keep current, without touching CoreAudio.
    func refreshAudioInputStatus(rescanHardware: Bool = true) {
        if rescanHardware {
            audioInputDeviceManager.requestRefresh()
        }
        guard audioInputDeviceManager.hasRefreshed else { return }
        settingsManager.rememberMicrophones(audioInputDeviceManager.devices)
        // A newly connected mic or preference edit applies to the next capture.
        // Keep the label truthful about the source that is actually recording.
        guard !isRecording else { return }
        let route = resolvedInputDevice
        let preferredUID: String?
        switch settingsManager.microphoneSelection {
        case .device(let uid): preferredUID = uid
        case .automatic: preferredUID = settingsManager.microphonePriorityUIDs.first
        case .systemDefault:
            // Following macOS onto an iPhone or virtual input is not a preference to report.
            preferredUID = audioInputDeviceManager.devices
                .first { $0.isSystemDefault && !$0.requiresExplicitSelection }?.id
        }
        inputRoutingUsesFallback = preferredUID != nil && preferredUID != route?.id
        fallbackUnavailableDeviceName = inputRoutingUsesFallback
            ? preferredUID.flatMap { settingsManager.microphoneDeviceNames[$0] } : nil
        if let route {
            inputRoutingMessage = inputRoutingUsesFallback
                ? "Using \(route.name) while \(fallbackUnavailableDeviceName ?? "your preferred microphone") is unavailable. Your preference is saved."
                : nil
        } else {
            inputRoutingMessage = audioInputDeviceManager.isLidClosed
                ? "No external microphone available. Open the lid or connect a microphone."
                : "No microphone available. Connect or select a microphone to dictate."
        }
        // Routine fallback stays in the microphone controls; only a missing
        // usable route warrants an interruption.
        if route == nil && !lastAudioInputScanFoundNoDevices {
            let message = inputRoutingMessage!
            presentAudioInputAlertSoon { appState in
                guard appState.resolvedInputDevice == nil,
                      !appState.isRecording,
                      !appState.isStartingRecording else { return }
                appState.notchCoordinator.showError(message, subtype: .microphone)
            }
        }
        lastAudioInputScanFoundNoDevices = route == nil
        activeInputDeviceName = route?.name
    }

    private func handleMicrophoneHardwareChange() {
        beginAudioHardwareRecovery()
        refreshAudioInputStatus(rescanHardware: false)
        hotMicManager.recoverUnavailableInput(
            devices: audioInputDeviceManager.devices, lidClosed: audioInputDeviceManager.isLidClosed
        )
        if isRecording, let uid = capturedInputDeviceUID {
            let current = MicrophoneRoutingPolicy.candidates(
                devices: audioInputDeviceManager.devices, selection: .device(uid),
                priorityUIDs: [], lidClosed: audioInputDeviceManager.isLidClosed
            ).first
            if current?.id != uid {
                // Preserve the in-progress capture. Never replace its file with
                // a new microphone's recording or claim a seamless handoff.
                recordingMicrophoneUnavailable = true
                lowAudioWarningTask?.cancel()
                notchCoordinator.recordingHint = "Microphone unavailable. Finish this recording, then start again to use the next microphone."
            }
        }
        rewarmIfLowLatency()
    }

    /// True when starting a capture right now would fail an upfront requirement
    /// (microphone missing/denied or active model unusable).
    /// Non-blocking errors clear immediately on the next trigger press.
    private func hasBlockingCaptureCondition() -> Bool {
        if !allowsLocalAudioCapture {
            return true
        }
        if startDictationRecordingOverrideForTesting == nil {
            let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            if authStatus == .denied || authStatus == .restricted {
                return true
            }
            if audioInputDeviceManager.hasRefreshed && resolvedInputDevice == nil {
                return true
            }
        }
        let disposition = DictationModelReadinessPolicy.startDisposition(
            hasActiveModel: modelRegistry.active != nil,
            isLoaded: modelRegistry.activeIsReady,
            isDownloaded: modelRegistry.active?.isDownloaded ?? false,
            preparationState: modelRegistry.preparationState
        )
        return disposition == .reject
    }

    private func dismissNonBlockingErrorOnTriggerPress() {
        guard case .error = notchCoordinator.state else { return }
        guard !hasBlockingCaptureCondition() else { return }
        notchCoordinator.dismissErrorImmediately()
    }

    private func unlockOverlayForUserTrigger() {
        if !hasUserTriggeredOverlay {
            hasUserTriggeredOverlay = true
        }
    }

    private func showImmediateTriggerOverlayIfAllowed(mode: DictationMode) {
        unlockOverlayForUserTrigger()
        guard allowsLocalAudioCapture, !runawayGuard.isScreenOrSessionLocked,
              !isRecording, !isStartingRecording,
              !isFinishingCapture, !isRetryingDictation, !isInCommandMode,
              activeStartPreflight == nil else { return }

        isShowingSpeculativeTriggerOverlay = true
        speculativeTriggerOverlayTimeoutTask?.cancel()
        speculativeTriggerOverlayTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.cancelSpeculativeTriggerOverlayIfNeeded()
        }
        notchCoordinator.recordingHint = nil
        notchCoordinator.recordingLiveText = nil
        notchCoordinator.recordingSelectionWordCount = nil
        notchCoordinator.recordingLocked = hotkeyManager.isRecordingLocked
        notchCoordinator.setState(.recording(mode: mode, level: 0, elapsed: 0))
    }

    private func clearSpeculativeTriggerOverlayTracking() {
        isShowingSpeculativeTriggerOverlay = false
        speculativeTriggerOverlayTimeoutTask?.cancel()
        speculativeTriggerOverlayTimeoutTask = nil
    }

    private func cancelSpeculativeTriggerOverlayIfNeeded(ignoringActivePreflight: Bool = false) {
        guard isShowingSpeculativeTriggerOverlay else { return }
        clearSpeculativeTriggerOverlayTracking()
        guard !isRecording, !isStartingRecording, !isFinishingCapture,
              !isInCommandMode, (ignoringActivePreflight || activeStartPreflight == nil) else { return }
        if case .recording = notchCoordinator.state {
            notchCoordinator.recordingLocked = false
            notchCoordinator.setState(.idle)
        }
    }

    private func prepareMicrophoneForCaptureGesture() {
        dismissNonBlockingErrorOnTriggerPress()
        showImmediateTriggerOverlayIfAllowed(mode: hotkeyManager.gestureState.activeMode)
        // No speculative mic while a start is still being checked or a
        // previous capture's recovery or discard is pending: that press may
        // never be admitted.
        guard allowsLocalAudioCapture, !runawayGuard.isScreenOrSessionLocked,
              !isRecording, !isStartingRecording,
              !isFinishingCapture, !isRetryingDictation, !isInCommandMode,
              activeStartPreflight == nil,
              !hasPendingCaptureRecoveryForPreparation,
              meetingRecorderManager?.isRecording != true,
              meetingRecorderManager?.isStartingSession != true,
              meetingRecorderManager?.isFinalizing != true,
              !settingsManager.hotMicEnabled else { return }
        if let prepareOverride = prepareMicrophoneForCaptureGestureOverrideForTesting {
            prepareOverride()
        } else {
            guard let uid = resolvedInputDevice?.id else { return }
            // Use the existing route here; device enumeration stays out of the
            // keyboard callback. Actual capture still validates it and can fall back.
            audioRecorder.prepareStreamingCapture(enabled: modelRegistry.active is any StreamingDictationTranscriber && modelRegistry.activeIsReady)
            audioRecorder.warmUp(selectedInputDeviceUID: uid, intent: .imminentCapture)
            // Keep what the warm mic hears from this key-down on, so words spoken
            // before the recording file starts are spliced in at stop.
            audioRecorder.armPreRoll()
        }
        earlyMicrophoneWarmTask?.cancel()
        earlyMicrophoneWarmTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self,
                  !self.settingsManager.lowLatencyMode,
                  !self.isRecording, !self.isStartingRecording else { return }
            // A chord or cancelled tap may never become an accepted recording.
            self.audioRecorder.teardownWarmSession()
        }
    }

    private func warmConfiguredMicrophone(intent: AudioRecorder.WarmUpIntent = .persistent) {
        // Hardware notifications refresh the snapshot before requesting a
        // rewarm. Capture start separately awaits discovery and validates it.
        settingsManager.rememberMicrophones(audioInputDeviceManager.devices)
        guard let uid = resolvedInputDevice?.id else {
            audioRecorder.teardownWarmSession()
            return
        }
        audioRecorder.warmUp(selectedInputDeviceUID: uid, intent: intent)
    }

    /// Capture-start warm on the already-known route. A CoreAudio device scan
    /// here ran on the main thread between the press and the mic opening
    /// (Sentry APPLE-IOS-X7/X8/X9); `startRecordingWithFallback` re-scans
    /// once, and the pre-roll keeps the user's words while it does.
    private func warmMicrophoneForImminentCapture() {
        guard let uid = resolvedInputDevice?.id else { return }
        audioRecorder.prepareStreamingCapture(enabled: modelRegistry.active is any StreamingDictationTranscriber && modelRegistry.activeIsReady)
        audioRecorder.warmUp(selectedInputDeviceUID: uid, intent: .imminentCapture)
        audioRecorder.armPreRoll()
    }

    /// Shows the recording strip immediately on capture start, regardless of
    /// whether the pre-roll audio buffers or microphone hardware have begun delivering yet.
    private func showCaptureStartingState(mode: DictationMode, startAttemptID: UUID) {
        captureStartPresentationTask?.cancel()
        captureStartPresentationTask = nil
        clearSpeculativeTriggerOverlayTracking()
        notchCoordinator.setState(.recording(mode: mode, level: 0, elapsed: 0))
    }

    /// Device scans can run during launch before the notch window exists, so
    /// alerts about them are delivered on a short delay (same pattern as the
    /// fn-trigger warning).
    private func presentAudioInputAlertSoon(
        _ present: @escaping @MainActor (AppState) -> Void
    ) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard let self else { return }
            present(self)
        }
    }

    /// The mic card beside the indicator lists the available inputs and picks
    /// one through the same path as Settings and the menu bar.
    private func configureIndicatorMicSwitcher() {
        let switcher = MicSwitcherPopoverController.shared
        switcher.optionsProvider = { [weak self] in
            guard let self else { return [] }
            return MicSwitcherPolicy.options(
                devices: self.audioInputDeviceManager.devices,
                selection: self.settingsManager.microphoneSelection,
                capturingUID: self.capturedInputDeviceUID ?? self.resolvedInputDevice?.id,
                lidClosed: self.audioInputDeviceManager.isLidClosed
            )
        }
        switcher.onSelect = { [weak self] uid in
            self?.selectMicrophoneFromIndicator(uid) ?? false
        }
        switcher.fallbackAnchorProvider = { [weak self] in
            self?.dictationIndicatorAnchor()
        }
    }

    /// Saves a pick from the indicator's mic card, but only if the router
    /// could use that mic right now. A mic unplugged (or a built-in mic
    /// behind a lid closed) since the list opened is not saved.
    @discardableResult
    func selectMicrophoneFromIndicator(_ uid: String) -> Bool {
        guard let device = audioInputDeviceManager.devices.first(where: { $0.id == uid }),
              MicrophoneRoutingPolicy.isSelectable(device, lidClosed: audioInputDeviceManager.isLidClosed)
        else { return false }
        settingsManager.microphoneSelection = .device(uid)
        didChangeInputSelection()
        return true
    }

    /// Where the user's chosen dictation indicator is on screen, so warnings
    /// come out of it rather than the pointer. Nil when none is known.
    func dictationIndicatorAnchor() -> (rect: CGRect, edge: FloatingTooltipEdge)? {
        indicatorRouter?.activeIndicatorAnchor()
    }

    func didChangeInputSelection() {
        inputRoutingUsesFallback = false
        inputRoutingMessage = nil
        fallbackUnavailableDeviceName = nil
        refreshAudioInputStatus()
        if settingsManager.lowLatencyMode {
            // Selection restarts are not genuine low-latency disables: keep an
            // active hardware-recovery deadline intact and re-enter through the
            // central activation gate.
            audioRecorder.teardownWarmSession()
            setLowLatencyWarmActivity(false)
            activateLowLatencyMode()
        }
    }

    func setActiveLanguage(_ language: String) {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolved = trimmed.isEmpty ? "auto" : trimmed
        settingsManager.transcriptionLanguage = resolved
        dictationManager.updateCaptureLanguageIfRecording(resolved)
        handleLanguageSettingsChanged()
    }

    @discardableResult
    func cyclePrimedLanguage() -> String {
        let next = settingsManager.cycleActiveLanguage()
        dictationManager.updateCaptureLanguageIfRecording(next)
        handleLanguageSettingsChanged()
        return next
    }

    func handleLanguageSettingsChanged() {
        languagePrewarmTask?.cancel()
        onLanguageSettingsChange?()
        let targetLanguage = settingsManager.transcriptionLanguage
        if let active = modelRegistry.active, active.isLoaded {
            languagePrewarmTask = Task(priority: .utility) {
                await active.prewarm(language: targetLanguage)
            }
        } else {
            languagePrewarmTask = nil
        }
    }

    // MARK: - Vocabulary boost

    /// Runtime truth for the Knowledge UI. The active adapter is read from the
    /// live registry; `settingsManager.selectedModelId` is intentionally absent.
    var vocabularyBoostRuntimeState: VocabularyBoostRuntimeState {
        VocabularyBoostRuntimeState.resolve(
            enabled: settingsManager.vocabularyBoostEnabled,
            liveAdapterSupportsBoosting: modelRegistry.active is any VocabularyBoostSupporting,
            lowLatencyMode: settingsManager.lowLatencyMode,
            selectedLanguage: settingsManager.transcriptionLanguage,
            eligibleTermCount: vocabularyBoostEligibleTermCount,
            helperDownloadState: vocabularyBoostDownloadController.state
        )
    }

    var vocabularyBoostEligibleTermCount: Int {
        ParakeetVocabularyBoostEngine.normalizedTerms(currentVocabularyBoostTerms()).count
    }

    /// Current text-free consumer truth for Personalization Settings. The
    /// memory store invokes this provider once for every snapshot rather than
    /// retaining a launch-time copy of settings, adapter, helper, or access.
    var personalizationConsumerRuntimeContext: PersonalizationConsumerRuntimeContext {
        PersonalizationConsumerRuntimeContext(
            vocabularyBoost: vocabularyBoostRuntimeState,
            cloudCleanup: .resolve(
                cloudProcessingEnabled: settingsManager.cloudProcessingEnabled,
                lowLatencyMode: settingsManager.lowLatencyMode,
                isLoggedIn: authManager.isLoggedIn,
                hasUnlimitedAccess: subscriptionAccess.snapshot.hasUnlimitedAccess,
                polishSettings: settingsManager.dictationPolishSettings
            ),
            formatterGates: PersonalizationFormatterRuntimeGates(
                autoPunctuationEnabled: settingsManager.autoPunctuationEnabled,
                bulletPointsEnabled: settingsManager.bulletPointsEnabled
            )
        )
    }

    private func currentVocabularyBoostTerms() -> [VocabularyBoostTerm] {
        // Dictionary terms first: explicit curation wins under the cap. Learned
        // correction memory follows, then the current screen and Contacts.
        // Context-personalization holdout is deliberately not consulted: it
        // governs packet/profile context, not manual or CTC vocabulary.
        dictionaryStore.vocabularyBoostTerms(
            limit: ParakeetVocabularyBoostEngine.maximumTermCount
        ) + personalizationMemoryStore.recognitionBiasTerms().map {
            VocabularyBoostTerm(text: $0, source: .autoLearned)
        } + screenContextBiasSession.terms.map {
            VocabularyBoostTerm(text: $0, source: .screen)
        } + contactNameStore.importedNames.map {
            VocabularyBoostTerm(text: $0, source: .contact)
        }
    }

    /// Installs recognition-level vocabulary biasing on the Parakeet adapter.
    /// The terms provider is consulted per dictation, so toggling the setting
    /// or editing the dictionary needs no re-wiring. Instant-on affects the
    /// microphone lifecycle and does not disable the user's vocabulary.
    private func installVocabularyBoostEngine() {
        let adapters = modelRegistry.all.compactMap { $0 as? any VocabularyBoostSupporting }
        guard !adapters.isEmpty else { return }
        let engine = ParakeetVocabularyBoostEngine(
            termsProvider: { [weak self] in
                self?.currentVocabularyBoostTerms() ?? []
            },
            runtimeConfigurationProvider: { [weak self] in
                VocabularyBoostEngineRuntimeConfiguration(
                    enabled: self?.settingsManager.vocabularyBoostEnabled ?? false,
                    lowLatencyMode: self?.settingsManager.lowLatencyMode ?? false
                )
            },
            attemptRecorder: vocabularyBoostAttemptRecorder
        )
        vocabularyBoostEngine = engine
        for adapter in adapters {
            adapter.installVocabularyBoostEngine(engine)
        }
        reconcileVocabularyBoostHelperEligibility()
    }

    /// Re-aligns the boost vocabulary with the provider's current terms off
    /// the latency path — call whenever the screen-term set changes, so the
    /// next decode's fingerprint check is a no-op instead of a rebuild.
    private func prewarmVocabularyBoostEngine() {
        reconcileVocabularyBoostHelperEligibility()
        guard let engine = vocabularyBoostEngine else { return }
        let selectedLanguage = settingsManager.transcriptionLanguage
        Task { await engine.prewarm(selectedLanguage: selectedLanguage) }
    }

    /// Every automatic trigger resolves through this exact applicability
    /// contract. The controller owns single-flight execution and cancels only
    /// automatic work when a prerequisite becomes false.
    func reconcileVocabularyBoostHelperEligibility() {
        let applicability = vocabularyBoostRuntimeState.applicability
        Task { @MainActor [weak self] in
            await self?.vocabularyBoostDownloadController.reconcileAutomaticDownload(
                isEligible: applicability.allowsAutomaticHelperDownload,
                cancelInFlightOnLoss: applicability.cancelsInFlightAutomaticDownload
            )
        }
    }

    /// A visible, deliberate prefetch is allowed even when the current runtime
    /// cannot apply vocabulary recognition.
    func downloadVocabularyBoostModelManually() {
        Task { @MainActor [weak self] in
            await self?.vocabularyBoostDownloadController.startManualDownload()
        }
    }

    func retryVocabularyBoostModelDownload() {
        Task { @MainActor [weak self] in
            await self?.vocabularyBoostDownloadController.retry()
        }
    }

    /// Settings and the live adapter are observable. Term-bearing stores use
    /// the callbacks wired in `init`; both paths converge on
    /// `vocabularyBoostInputsDidChange()` so automatic acquisition cannot
    /// silently diverge from the runtime state shown in Settings.
    private func armVocabularyBoostEligibilityObservation() {
        withObservationTracking {
            _ = settingsManager.vocabularyBoostEnabled
            _ = settingsManager.lowLatencyMode
            _ = settingsManager.transcriptionLanguage
            _ = modelRegistry.active?.id
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.armVocabularyBoostEligibilityObservation()
                self.vocabularyBoostInputsDidChange()
            }
        }
    }

    private func vocabularyBoostInputsDidChange() {
        reconcileVocabularyBoostHelperEligibility()
        guard let engine = vocabularyBoostEngine else { return }
        let selectedLanguage = settingsManager.transcriptionLanguage
        Task { await engine.prewarm(selectedLanguage: selectedLanguage) }
    }

    /// Non-Fluid backends never enter the adapter/engine instrumentation, so
    /// AppState closes that branch at each transcription entry point.
    private func recordUnsupportedVocabularyBoostAdapterAttemptIfNeeded() async {
        guard let activeAdapter = modelRegistry.active,
              !(activeAdapter is any VocabularyBoostSupporting) else { return }
        await vocabularyBoostAttemptRecorder.record(
            VocabularyBoostAttemptRouter.unsupportedAdapterOutcome(
                enabled: settingsManager.vocabularyBoostEnabled
            )
        )
    }

    // MARK: - Low-latency mode

    private var shouldSuppressPersistentAudioWarmUp: Bool {
        let manager = meetingRecorderManager
        return PersistentAudioWarmUpPolicy.shouldSuppress(
            hasStartupSuppression: hasMeetingWarmUpStartupSuppression,
            isMeetingStarting: manager?.isStartingSession ?? false,
            isMeetingRecording: manager?.isRecording ?? false,
            isMeetingFinalizing: manager?.isFinalizing ?? false,
            isLocalCaptureActive: isRecording || isStartingRecording || isFinishingCapture,
            isSystemSleeping: isSystemSleeping || runawayGuard.isScreenOrSessionLocked,
            isShuttingDown: isShuttingDown,
            isClearingWorkspace: isClearingWorkspace
        )
    }

    private var allowsLocalAudioCapture: Bool {
        let manager = meetingRecorderManager
        return LocalAudioCaptureAdmissionPolicy.allowsCapture(
            hasMeetingStartupSuppression: hasMeetingWarmUpStartupSuppression,
            isMeetingStarting: manager?.isStartingSession ?? false,
            isMeetingRecording: manager?.isRecording ?? false,
            isMeetingFinalizing: manager?.isFinalizing ?? false,
            isSystemSleeping: isSystemSleeping,
            isShuttingDown: isShuttingDown,
            isClearingWorkspace: isClearingWorkspace
        )
    }

    private func canContinueAudioStart(ownsStartAttempt: Bool) -> Bool {
        AudioStartContinuationPolicy.shouldContinue(
            ownsStartAttempt: ownsStartAttempt,
            isSystemSleeping: isSystemSleeping,
            isShuttingDown: isShuttingDown,
            isClearingWorkspace: isClearingWorkspace
        )
    }

    var allowsBackgroundMicrophoneActivation: Bool {
        let manager = meetingRecorderManager
        return BackgroundMicrophoneActivationPolicy.allowsActivation(
            terminalCaptureAllowed: allowsLocalAudioCapture && !runawayGuard.isScreenOrSessionLocked,
            isLocalCaptureRecording: isRecording,
            isLocalCaptureStarting: isStartingRecording || activeStartPreflight != nil,
            isMeetingStarting: manager?.isStartingSession ?? false,
            isMeetingRecording: manager?.isRecording ?? false,
            isMeetingFinalizing: manager?.isFinalizing ?? false
        )
    }

    private var allowsRuntimeServiceRestoration: Bool {
        !isSystemSleeping && !isShuttingDown && !isClearingWorkspace
    }

    func activateLowLatencyMode() {
        guard settingsManager.lowLatencyMode else {
            setLowLatencyWarmActivity(false)
            return
        }

        if shouldSuppressPersistentAudioWarmUp {
            // A finished dictation hands its session back as the warm one.
            // When a meeting, sleep or shutdown is why warming is suppressed,
            // that session must not keep the microphone open.
            if !isRecording, !isStartingRecording, !isFinishingCapture {
                audioRecorder.teardownWarmSession()
            }
            setLowLatencyWarmActivity(false)
            return
        }

        if audioWarmUpRecoveryCoordinator.deferActivationIfNeeded({ [weak self] in
            self?.rewarmIfLowLatency()
        }) {
            setLowLatencyWarmActivity(false)
            return
        }

        setLowLatencyWarmActivity(false)
        warmConfiguredMicrophone()
    }

    func deactivateLowLatencyMode() {
        audioWarmUpRecoveryCoordinator.cancelPendingActivation()
        audioRecorder.teardownWarmSession()
        setLowLatencyWarmActivity(false)
    }

    private func rewarmIfLowLatency() {
        if settingsManager.lowLatencyMode {
            activateLowLatencyMode()
        }
    }

    private func rewarmAfterFailedRecordingStartIfNeeded() {
        guard FailedLocalCaptureWarmUpPolicy.shouldRequestPersistentWarmUp(
            isLowLatencyEnabled: settingsManager.lowLatencyMode,
            isRecording: isRecording,
            isStartingRecording: isStartingRecording,
            isFinishingCapture: isFinishingCapture
        ) else { return }
        rewarmIfLowLatency()
    }

    func setLowLatencyWarmActivity(_ isActive: Bool) {
        isLowLatencyReady = isActive
        let shouldShowMicrophoneActivity = !isSystemSleeping
            && !isShuttingDown
            && !isClearingWorkspace
            && (isActive || isRecording || isStartingRecording)
        onMenuBarRecordingActivityChange?(shouldShowMicrophoneActivity)
    }

    private func handleWarmSessionReadyChange(_ isReady: Bool) {
        guard isReady,
              settingsManager.lowLatencyMode,
              !shouldSuppressPersistentAudioWarmUp else {
            setLowLatencyWarmActivity(false)
            return
        }
        setLowLatencyWarmActivity(true)
    }

    /// Invalidates queued warm work before publishing the stabilization window.
    /// Both operations are synchronous MainActor state changes; callers may
    /// safely invoke this immediately before their first suspension point.
    private func beginAudioHardwareRecovery() {
        audioRecorder.teardownWarmSession()
        audioWarmUpRecoveryCoordinator.enterRecovery()
        setLowLatencyWarmActivity(false)
    }

    /// Synchronously retires ownership before terminal lifecycle cleanup can
    /// suspend. The async cancellation then joins any recorder/meeting source
    /// that was already inside its hardware start.
    // MARK: - System wake

    func prepareForSystemWake() {
        isSystemSleeping = false
        refreshAudioInputStatus()
        beginAudioHardwareRecovery()
    }

    func finishSystemWakePreparation(
        stillOwnsTransition: SystemPowerTransitionCoordinator.OwnershipCheck
    ) async {
        guard stillOwnsTransition(), allowsRuntimeServiceRestoration else { return }
        let restoredHotMic = await resumeHotMicAfterDictation()
        guard stillOwnsTransition(), allowsRuntimeServiceRestoration else { return }
        if !restoredHotMic {
            await restoreHotMicIfModelReadyOrDefer()
        }
        guard stillOwnsTransition(), allowsRuntimeServiceRestoration else { return }
        rewarmIfLowLatency()
        guard stillOwnsTransition(), allowsRuntimeServiceRestoration else { return }
        await workspaceSyncEngine.start()
        guard stillOwnsTransition(), allowsRuntimeServiceRestoration else { return }
        syncLocalPhoneSyncState()
        syncAmbientContextState()
        syncMeetingDetectionState()
    }

    // MARK: - Hot mic

    func startHotMic() async {
        guard !Task.isCancelled, allowsBackgroundMicrophoneActivation else { noteHotMicStartInterruptedByAdmissionLoss(); return }
        guard !hotMicManager.isActive, !hotMicManager.isPaused else { return }
        guard modelRegistry.activeIsReady else {
            if Self.shouldDeferHotMicActivationUntilLaunchModelReady(
                modelIsReady: false,
                onboardingCompleted: settingsManager.onboardingCompleted,
                launchModelPreparationInFlight: launchCoordinator.modelPreparationTask != nil
            ) {
                return
            }
            showModelNotReadyForUser()
            settingsManager.hotMicEnabled = false
            return
        }

        hotMicManager.onPasteTriggered = { [weak self] text, rawTranscript in
            await self?.handleHotMicPaste(text: text, rawTranscript: rawTranscript)
        }
        hotMicManager.onStateUpdate = { [weak self] level, liveText in
            guard let self, self.hotMicManager.isActive else { return }
            self.notchCoordinator.setState(.hotMic(level: level, liveText: liveText))
        }
        hotMicManager.onFatalError = { [weak self] message in
            guard let self else { return }
            self.notchCoordinator.showError(message, subtype: .generic)
            Task { @MainActor [weak self] in
                await self?.hotMicManager.stop()
                self?.settingsManager.hotMicEnabled = false
            }
        }

        let hotMicEpoch = runawayGuard.hotMicLifecycleEpoch
        do {
            let device = await AudioInputDeviceManager.configuredDevice(using: settingsManager)
            guard allowsBackgroundMicrophoneActivation, settingsManager.hotMicEnabled, modelRegistry.activeIsReady, runawayGuard.hotMicLifecycleEpoch == hotMicEpoch,
                  !hotMicManager.isActive, !hotMicManager.isPaused, !Task.isCancelled else { noteHotMicStartInterruptedByAdmissionLoss(); return }
            guard let device else {
                throw AudioRecorderError.noInputDevice
            }
            try await hotMicManager.start(inputDeviceUID: device.id)
            guard !Task.isCancelled, runawayGuard.hotMicLifecycleEpoch == hotMicEpoch, allowsBackgroundMicrophoneActivation, modelRegistry.activeIsReady else {
                await runawayGuard.retireHotMicAfterAdmissionLossAction(self)
                return
            }
            publishHotMicListeningIfActive()
        } catch {
            guard !Task.isCancelled, runawayGuard.hotMicLifecycleEpoch == hotMicEpoch, allowsBackgroundMicrophoneActivation, modelRegistry.activeIsReady else { noteHotMicStartInterruptedByAdmissionLoss(); return }
            SentryManager.shared.hotMicError(error)
            settingsManager.hotMicEnabled = false
            notchCoordinator.showError("Hot mic failed to start", subtype: .generic)
        }
    }

    // MARK: - Learn-word prompt

    /// A correction that looked like a name fix but was too uncertain to learn
    /// silently — ask the user directly via the active indicator instead of guessing.
    func offerToLearnWord(_ candidate: CorrectionDiffEngine.Candidate) async {
        guard settingsManager.autoLearnVocabularyEnabled else { return }
        guard !dictionaryStore.hasEntry(spoken: candidate.spoken) else { return }
        wordLearningPromptCoordinator.enqueueSuggestion(
            spoken: candidate.spoken,
            written: candidate.written
        )
    }

    func handleWordLearnPromptResponse(_ response: UNNotificationResponse) {
        guard let pair = WordLearnPromptNotifier.pair(
            from: response.notification.request.content.userInfo
        ) else { return }

        switch response.actionIdentifier {
        case WordLearnPromptNotifier.learnActionIdentifier:
            dictionaryStore.add(spoken: pair.spoken, written: pair.written)
            analyticsManager.capture("dictionary_learn_prompt_accepted", properties: [
                "written_length": pair.written.count
            ])
            wordLearningPromptCoordinator.enqueueAutoLearned(
                spoken: pair.spoken,
                written: pair.written
            )
        case WordLearnPromptNotifier.skipActionIdentifier:
            dictionaryStore.declineSuggestion(spoken: pair.spoken, written: pair.written)
            analyticsManager.capture("dictionary_learn_prompt_declined", properties: [:])
        case UNNotificationDefaultActionIdentifier:
            // Tapping the body is not consent to learn — open the dictionary
            // so the user can decide there.
            showPrimaryWindow(selectedTab: .dictionary)
        default:
            break
        }
    }

    private func showModelNotReadyForUser() {
        playAudioCue(.error)
        let activeModel = modelRegistry.active
        let modelName = activeModel?.displayName
        let recentlyChosen = modelRegistry.isPreparingRecentlyChosenModel

        switch modelRegistry.preparationState {
        case .downloading(let progress):
            if let id = activeModel?.id {
                pendingModelReadyNotificationModelID = id
            }
            notchCoordinator.showError(
                DictationModelDownloadGuidance.downloadingMessage(
                    modelName: modelName,
                    progress: progress,
                    recentlyChosen: recentlyChosen
                ),
                subtype: .model
            )
        case .loading:
            if let id = activeModel?.id, recentlyChosen {
                pendingModelReadyNotificationModelID = id
            }
            notchCoordinator.showError(
                DictationModelDownloadGuidance.loadingMessage(
                    modelName: modelName,
                    recentlyChosen: recentlyChosen
                ),
                subtype: .model
            )
        case .failed(let message):
            if let activeModel, !activeModel.isDownloaded {
                pendingModelReadyNotificationModelID = activeModel.id
            }
            let failedPhase = modelRegistry.lastFailurePhase
                ?? (activeModel?.isDownloaded == false ? .download : .load)
            notchCoordinator.showError(
                DictationModelDownloadGuidance.preparationFailedMessage(
                    modelName: modelName,
                    phase: failedPhase,
                    errorMessage: message
                ),
                subtype: .model
            )
            // A failed install must not be a dead end on the hotkey: the toast
            // auto-dismisses in seconds and nothing else retries. Re-kick prep
            // so pressing the key again after the network returns just works.
            Task { try? await modelRegistry.prepareActive(source: .hotkeyRecovery) }
        case .idle:
            if let activeModel, !activeModel.isDownloaded {
                pendingModelReadyNotificationModelID = activeModel.id
                notchCoordinator.showError(
                    DictationModelDownloadGuidance.downloadingMessage(
                        modelName: modelName,
                        progress: nil,
                        recentlyChosen: recentlyChosen
                    ),
                    subtype: .model
                )
            } else {
                notchCoordinator.showError("Local model not ready — open Settings to warm it up.", subtype: .model)
            }
            // Kick off prep so the next press succeeds.
            Task { try? await modelRegistry.prepareActive(source: .hotkeyRecovery) }
        case .ready:
            // activeIsReady is false but state says ready — race after select(). Retry prep silently.
            notchCoordinator.showError("Reloading local model…", subtype: .model)
            Task { try? await modelRegistry.prepareActive(source: .hotkeyRecovery) }
        }
    }

    private func handleModelPreparationFinished(_ completion: ModelPreparationCompletion) {
        guard !isShuttingDown else { return }
        consumeDeferredHotMicRestartAfterModelPreparation(completion)
        modelPreparationNotificationGeneration &+= 1
        let generation = modelPreparationNotificationGeneration

        let wasUserWaiting = pendingModelReadyNotificationModelID == completion.modelID
        if wasUserWaiting {
            pendingModelReadyNotificationModelID = nil
        }
        if completion.succeeded, notchCoordinator.lastIssue?.subtype == .model {
            notchCoordinator.clearLastIssue()
        } else if completion.wasCancelled,
                  let lastIssue = notchCoordinator.lastIssue,
                  lastIssue.subtype == .model,
                  DictationModelDownloadGuidance.isWaitingMessage(lastIssue.message) {
            notchCoordinator.clearLastIssue()
        }
        if completion.succeeded,
           case .warmingWhileListening(let modelID, _) = notchCoordinator.activeModelStatus?.kind,
           modelID == completion.modelID {
            notchCoordinator.clearModelStatus()
        }

        let decision = ModelDownloadNotificationPolicy.decide(
            completion: completion,
            wasUserWaiting: wasUserWaiting,
            onboardingCompleted: settingsManager.onboardingCompleted,
            isActiveModel: modelRegistry.active?.id == completion.modelID
        )

        let isIdleForReadyBanner: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return !self.isRecording && !self.isStartingRecording && !self.isFinishingCapture
                && !self.isInCommandMode && self.activeStartPreflight == nil
        }

        switch decision {
        case .none:
            if completion.succeeded,
               settingsManager.onboardingCompleted,
               completion.source == .settings,
               modelRegistry.active?.id == completion.modelID,
               isIdleForReadyBanner() {
                let readyContent = ModelDownloadNotifier.readyNotificationContent(
                    modelDisplayName: completion.modelDisplayName,
                    didDownload: completion.didDownload
                )
                if let indicatorRouter {
                    indicatorRouter.presentModelReady(
                        title: readyContent.title,
                        detail: readyContent.body,
                        source: completion.source,
                        duration: .seconds(3.0),
                        isQuietSettingsCompletion: true
                    )
                } else if settingsManager.dictationIndicatorStyle == .bottomPill {
                    notchCoordinator.showDone(readyContent.title, timeout: .seconds(3.0))
                }
            }
            return
        case .notifyReady(let modelDisplayName, let didDownload, let showNotchBanner, let deliverSystemNotification):
            let readyContent = ModelDownloadNotifier.readyNotificationContent(
                modelDisplayName: modelDisplayName,
                didDownload: didDownload
            )
            let canShowNotchBanner = showNotchBanner && isIdleForReadyBanner()
            if canShowNotchBanner {
                if let indicatorRouter {
                    indicatorRouter.presentModelReady(
                        title: readyContent.title,
                        detail: readyContent.body,
                        source: completion.source,
                        duration: .seconds(4.5),
                        isQuietSettingsCompletion: false
                    )
                } else if settingsManager.dictationIndicatorStyle == .bottomPill {
                    notchCoordinator.showDone(readyContent.title, timeout: .seconds(3.5))
                } else {
                    notchCoordinator.showNotice(
                        NotchOverlayState.Notice(
                            title: readyContent.title,
                            detail: readyContent.body,
                            icon: "checkmark.circle.fill"
                        ),
                        timeout: .seconds(4.5)
                    )
                }
            }
            let isStillCurrent: @MainActor () -> Bool = { [weak self] in
                guard let self,
                      !self.isShuttingDown,
                      self.modelPreparationNotificationGeneration == generation,
                      self.modelRegistry.active?.id == completion.modelID,
                      self.modelRegistry.activeIsReady,
                      !self.modelRegistry.isDownloading else {
                    return false
                }
                return true
            }
            if !deliverSystemNotification {
                if canShowNotchBanner {
                    playAudioCue(.success)
                    notchCoordinator.voiceOverAnnouncer.announce("\(readyContent.title). \(readyContent.body)")
                }
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let deliveredSystemNotification = await self.modelDownloadNotifier.deliverModelReadyNotice(
                    modelDisplayName: modelDisplayName,
                    didDownload: didDownload,
                    shouldStillDeliver: isStillCurrent
                )
                guard isStillCurrent() else { return }
                // Recheck capture state after the async authorization wait so
                // a newly started recording is never interrupted by a chime or
                // VoiceOver announcement into the live microphone.
                if !deliveredSystemNotification, showNotchBanner, isIdleForReadyBanner() {
                    self.playAudioCue(.success)
                    self.notchCoordinator.voiceOverAnnouncer.announce("\(readyContent.title). \(readyContent.body)")
                }
            }
        case .notifyFailed(let modelDisplayName, let phase, let errorMessage, let showNotchBanner, let deliverSystemNotification):
            let canShowNotchBanner = showNotchBanner
                && !isRecording && !isStartingRecording && !isFinishingCapture
                && !isInCommandMode && activeStartPreflight == nil
            if canShowNotchBanner {
                notchCoordinator.showError(
                    DictationModelDownloadGuidance.preparationFailedMessage(
                        modelName: modelDisplayName,
                        phase: phase,
                        errorMessage: errorMessage
                    ),
                    subtype: .model
                )
            }
            guard deliverSystemNotification else { return }
            let isStillCurrent: @MainActor () -> Bool = { [weak self] in
                guard let self,
                      !self.isShuttingDown,
                      self.modelPreparationNotificationGeneration == generation,
                      self.modelRegistry.active?.id == completion.modelID,
                      !self.modelRegistry.activeIsReady,
                      !self.modelRegistry.isDownloading else {
                    return false
                }
                return true
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.modelDownloadNotifier.deliverModelPreparationFailedNotice(
                    modelDisplayName: modelDisplayName,
                    phase: phase,
                    errorMessage: errorMessage,
                    shouldStillDeliver: isStillCurrent
                )
            }
        }
    }

    func stopHotMic() async {
        await hotMicManager.stop()
        notchCoordinator.setState(.idle)
        playAudioCue(.stop)
    }

    private func pauseHotMicForDictation() async {
        guard hotMicManager.isActive else { hotMicManager.revokePendingMicrophoneStarts(); return }
        await hotMicManager.pause()
    }

    @discardableResult
    func resumeHotMicAfterDictation(allowDeferredRestart: Bool = true) async -> Bool {
        guard allowsBackgroundMicrophoneActivation, !runawayGuard.isLifecycleCancellationInFlight else { return false }
        let isHotMicPaused = hotMicPausedForTesting ?? hotMicManager.isPaused
        guard isHotMicPaused, settingsManager.hotMicEnabled else { return allowDeferredRestart && restartDeferredHotMicAfterCaptureIfNeeded() }
        guard modelRegistry.activeIsReady else { noteHotMicStartInterruptedByAdmissionLoss(); return false }
        let hotMicEpoch = runawayGuard.hotMicLifecycleEpoch
        if let resumeOverride = resumeHotMicAfterDictationOverrideForTesting {
            await resumeOverride()
            guard !Task.isCancelled, runawayGuard.hotMicLifecycleEpoch == hotMicEpoch, allowsBackgroundMicrophoneActivation, modelRegistry.activeIsReady else {
                await runawayGuard.retireHotMicAfterAdmissionLossAction(self)
                return false
            }
            return true
        }
        do {
            try await hotMicManager.resume()
            guard !Task.isCancelled, runawayGuard.hotMicLifecycleEpoch == hotMicEpoch, allowsBackgroundMicrophoneActivation, modelRegistry.activeIsReady else {
                await runawayGuard.retireHotMicAfterAdmissionLossAction(self)
                return false
            }
            return publishHotMicListeningIfActive()
        } catch {
            guard !Task.isCancelled, runawayGuard.hotMicLifecycleEpoch == hotMicEpoch, allowsBackgroundMicrophoneActivation, modelRegistry.activeIsReady else { noteHotMicStartInterruptedByAdmissionLoss(); return false }
            SentryManager.shared.hotMicError(error)
            settingsManager.hotMicEnabled = false
            notchCoordinator.showError("Hot mic failed to resume", subtype: .generic)
            return true
        }
    }

    func retireHotMicAfterAdmissionLoss() async {
        if isShuttingDown || isClearingWorkspace {
            await hotMicManager.stop()
        } else {
            await hotMicManager.pause()
        }
    }

    private func setMeetingMicMutedForDictation(_ muted: Bool) {
        meetingRecorderManager?.setMicMutedForDictation(muted)
    }

    private func pauseMediaForRecordingIfNeeded() {
        guard meetingRecorderManager?.isRecording != true else { return }
        systemOutputAudioController.beginDuckingIfNeeded(
            enabled: settingsManager.duckSystemAudioWhileRecording
        )
    }

    private func resumeMediaAfterRecording() {
        setMeetingMicMutedForDictation(false)
        guard meetingRecorderManager?.isRecording != true else { return }
        Task { [dictationMediaController] in
            await dictationMediaController.resumePlaybackIfNeeded()
        }
        systemOutputAudioController.endDuckingIfNeeded()
    }

    private func handleHotMicPaste(text: String, rawTranscript: String) async {
        // The same delivery check as a normal dictation, against the words
        // the recognizer heard before the hot-mic payload was post-processed.
        let text = await wordBoundaryCheckedText(text, source: rawTranscript).text
        let deliveryTarget = pasteManager.captureDeliveryTarget()
        let targetApplication = deliveryTarget.application
        let includeContextMetadata = settingsManager.contextMetadataEnabled
        let shouldPaste = settingsManager.autoPasteEnabled
        let shouldCopy = settingsManager.copyToClipboardEnabled
        let shouldSend = shouldPaste && settingsManager.autoSendEnabled
        let finalText = applySmartLinksIfNeeded(to: text, source: "hot_mic")
        let hotContext = await contextExtractor.extractHot(from: targetApplication)
        let windowTitle = hotContext.windowTitle.nilIfEmpty
        let browserURL = hotContext.browserURL.nilIfEmpty
        let appName = hotContext.appName.nilIfEmpty ?? targetApplication?.localizedName
        let bundleId = hotContext.bundleId.nilIfEmpty ?? targetApplication?.bundleIdentifier
        let focusedFieldContent = hotContext.focusedFieldContent.nilIfEmpty ?? pasteManager.focusedFieldContent(
            for: targetApplication,
            windowTitle: windowTitle,
            browserURL: browserURL
        )
        let focusedFieldContext = pasteManager.focusedFieldContext(for: targetApplication)
        let signatureEmailMode = CloudProcessingSupport.emailDictationMode(
            transcript: finalText,
            focusedFieldContent: focusedFieldContent,
            focusedFieldContext: focusedFieldContext,
            appName: appName,
            bundleId: bundleId,
            windowTitle: windowTitle,
            browserURL: browserURL,
            fallbackSenderName: settingsManager.resolvedEmailSignoffName
        )
        let deliveryText = EmailSignatureSupport.applyingIfNeeded(
            to: finalText,
            enabled: settingsManager.emailSignatureEnabled,
            appName: appName,
            bundleId: bundleId,
            windowTitle: windowTitle,
            browserURL: browserURL,
            emailMode: signatureEmailMode,
            existingFieldContent: focusedFieldContent,
            focusedFieldContext: focusedFieldContext,
            decisionHandler: { decision in
                self.logEmailSignatureDecision(decision, source: "hot_mic")
            }
        )
        let wordCount = finalText.split(separator: " ").count
        let capturedContext: CapturedContext = includeContextMetadata ? CapturedContext(
            appName: appName,
            bundleId: bundleId
        ) : .empty
        let entry = DictationEntry.make(
            id: UUID(),
            text: finalText,
            context: capturedContext,
            wordCount: wordCount,
            duration: 0,
            mode: .dictation,
            date: Date(),
            deliveredText: deliveryText != finalText ? deliveryText : nil
        )
        entry.deliveryVerification = "pending"
        entry.deliveryRecoveryDismissed = !shouldPaste
        guard await dataStore.save(entry) else {
            let copied = pasteManager.copy(text: deliveryText)
            notchCoordinator.setPasteRecovery(
                makePasteRecoveryContext(
                    text: deliveryText,
                    entryID: entry.id,
                    reason: .couldNotPaste,
                    copiedToClipboard: copied
                )
            )
            notchCoordinator.showError(copied ? "Could not save history. Transcript copied — ⌘V to paste." : "Could not save history or copy the transcript.", subtype: .paste)
            return
        }
        // Not a reminder until delivery resolves it (see handleResult).
        feedManager.record(entry)

        let deliveryOutcome = await pasteManager.deliverWithOutcome(
            text: deliveryText,
            copyToClipboard: shouldCopy,
            autoPaste: shouldPaste,
            autoSend: shouldSend,
            captureReceipt: false,
            targetApplication: targetApplication,
            windowTitle: windowTitle,
            browserURL: browserURL,
            deliveryMode: settingsManager.pasteDeliveryMode,
            deliveryTarget: deliveryTarget
        )
        _ = await deliveryPersonalizationRouter.route(DeliveryPersonalizationRequest(
            deliveryOutcome: deliveryOutcome,
            autoPasteRequested: shouldPaste,
            autoSendRequested: shouldSend,
            copiedToClipboard: deliveryOutcome.copiedToClipboard,
            selectionTransformUsed: false,
            targetApplication: targetApplication,
            surface: SurfaceClassifier.classify(hot: hotContext),
            windowTitle: windowTitle,
            browserURL: browserURL,
            rawTranscript: nil,
            contextPacket: nil,
            personalizationExposure: nil,
            qualityTrace: nil,
            boostAudit: nil,
            confidence: nil,
            appliedStylePolicy: .none,
            transcriptionLanguage: settingsManager.transcriptionLanguage
        ))
        let delivered = shouldSend ? deliveryOutcome.sent : deliveryOutcome.delivered
        let copiedFallback = deliveryOutcome.copiedToClipboard

        entry.autoPasted = shouldPaste && deliveryOutcome.verification == .verified
        entry.autoSent = shouldSend && deliveryOutcome.sent
        entry.copiedToClipboard = deliveryOutcome.copiedToClipboard
        entry.deliveryVerification = deliveryOutcome.verification.rawValue
        entry.deliveryTargetBundleId = includeContextMetadata
            ? (deliveryOutcome.targetBundleIdentifier ?? bundleId) : nil
        entry.deliveryRecoveryDismissed = !deliveryOutcome.verification.needsRecovery
            && !(shouldSend && !deliveryOutcome.sent)
        dataStore.saveChanges()
        feedManager.record(entry)
        updatePendingDeliveryRecovery(afterDelivering: entry)

        analyticsManager.capture("hot_mic_paste", properties: [
            "word_count": wordCount,
            "delivered": delivered,
            "auto_pasted": shouldPaste && deliveryOutcome.verification == .verified,
            "delivery_verification": deliveryOutcome.verification.rawValue,
            "delivery_unconfirmed_reason": deliveryOutcome.unconfirmedReason?.rawValue as Any,
            "delivery_target_bundle_id": entry.deliveryTargetBundleId as Any,
            "auto_sent": shouldSend && deliveryOutcome.sent,
            "copied_fallback": copiedFallback,
            "paste_delivery_mode": settingsManager.pasteDeliveryMode.rawValue
        ])

        if deliveryOutcome.verification == .unverified {
            presentUnconfirmedDelivery(deliveryOutcome, text: deliveryText, entryID: entry.id)
        } else if delivered {
            playAudioCue(.success)
            if shouldPaste {
                cursorPasteHint.showConfirmation(shouldSend ? "Sent" : "Pasted")
            } else {
                notchCoordinator.showHotMicDone(shouldCopy ? "Copied!" : "Saved")
            }
        } else if shouldSend && deliveryOutcome.delivered {
            presentPastedButNotSent(copiedFallback: copiedFallback, text: deliveryText, entryID: entry.id)
        } else {
            handlePasteFailurePresentation(copiedFallback: copiedFallback, text: deliveryText, entryID: entry.id)
        }
    }

    // MARK: - Command shortcut and MCP write tools

    func setupCommandShortcutAndWriteTools() {
        WorkspaceTools.onWriteToolCall = { [weak self] tool, args in
            guard let self else {
                return WorkspaceToolCallResult(toolName: tool.rawValue, payload: .object(["message": .string("App not ready")]), isError: true)
            }
            return await self.handleWriteTool(tool, args: args)
        }

        updateCommandShortcutAvailability()
        observeDefault(.aiCommandsChanged) { [weak self] _ in
            Task { @MainActor in self?.updateCommandShortcutAvailability() }
        }
    }

    private func handleWriteTool(_ tool: WorkspaceWriteTool, args: [String: JSONValue]) async -> WorkspaceToolCallResult {
        await WorkspaceWriteToolHandler(
            executor: DesktopActionExecutor(pasteManager: pasteManager, dataStore: dataStore),
            notchCoordinator: notchCoordinator,
            ambientContextCollector: ambientContextCollector
        ).handle(tool, args: args)
    }

    private func updateCommandShortcutAvailability() {
        if settingsManager.aiCommandsEnabled {
            registerCommandShortcut()
        } else {
            hotkeyManager.onCommandToggle = nil
            hotkeyManager.onCommandStart = nil
            hotkeyManager.onCommandEnd = nil
        }
    }

    private func registerCommandShortcut() {
        // Fn+Shift is detected globally in HotkeyManager's modifier handling.
        // Hold the chord to record a command, release it to process.
        hotkeyManager.onCommandStart = { [weak self] in
            guard let self else { return }
            await self.startCommandMode()
        }
        hotkeyManager.onCommandEnd = { [weak self] in
            guard let self else { return }
            await self.endCommandMode()
        }
    }

    @discardableResult
    func runAICommand(
        prompt: String,
        botId: String? = nil,
        folderPath: String? = nil,
        duration: TimeInterval = 0,
        context: CommandExecutionContext? = nil,
        showOverlay: Bool = false
    ) async -> AIClientLauncher.LaunchOutcome {
        let resolved = settingsManager.resolveCommandRoute(
            prompt: prompt,
            explicitBotId: botId,
            explicitFolderPath: folderPath
        )
        guard !resolved.effectivePrompt.isEmpty else {
            return AIClientLauncher.LaunchOutcome(
                opened: false,
                clientId: resolved.botId,
                clientName: resolved.matchedWebhook?.name ?? resolved.botId,
                method: "empty",
                copiedToClipboard: false,
                message: "No command text provided."
            )
        }

        let matchedWebhook = (resolved.matchedWebhook
            ?? settingsManager.aiCommandWebhooks.first(where: { CommandWebhookDestination.isValidID($0.id) && $0.id == resolved.botId }))
            .flatMap { CommandWebhookDestination.isValidID($0.id) ? $0 : nil }

        let deliveryUUID = UUID()
        let deliveryId = deliveryUUID.uuidString
        var callbackURL: String? = nil
        var callbackToken: String? = nil
        var callbackStream: AsyncStream<CommandStreamEvent>? = nil

        if let webhook = matchedWebhook, webhook.enabled {
            activeCommandRunID = deliveryId
            activeCommandStepCount = 0
            if showOverlay {
                notchCoordinator.setCommandThinking(
                    agentName: webhook.name,
                    preset: webhook.preset.rawValue,
                    note: "Sending to \(webhook.name)…",
                    stepCount: 0,
                    runId: deliveryId
                )
            }
            if CommandWebhookDestination.validateURL(webhook.url)?.isLocalhost == true {
                var secrets: [String] = []
                if let sec = CommandWebhookSecretStore.read(for: webhook.id),
                   !sec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    secrets.append(sec)
                }
                for val in CommandWebhookSecretStore.readExtraHeaders(for: webhook.id).values where !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    secrets.append(val)
                }
                if let reg = try? await commandPairingCoordinator.registerRunCallback(
                    deliveryId: deliveryId,
                    secrets: secrets
                ) {
                    callbackURL = reg.callbackURL
                    callbackToken = reg.callbackToken
                    callbackStream = reg.events
                }
            }
        }

        let agentNameForStream = matchedWebhook?.name ?? resolved.botId
        let presetWireForStream = matchedWebhook?.preset.rawValue
        let outcome = await commandDispatcher.dispatch(
            prompt: prompt,
            explicitBotId: botId,
            explicitFolderPath: folderPath,
            settings: settingsManager,
            context: context,
            deliveryId: deliveryUUID,
            callbackURL: callbackURL,
            callbackToken: callbackToken,
            onEvent: { [weak self] event in
                guard case .step(let note) = event else { return }
                Task { @MainActor [weak self] in
                    guard let self,
                          showOverlay,
                          self.activeCommandRunID == deliveryId,
                          self.isDictationOverlayIdle() else {
                        return
                    }
                    self.activeCommandStepCount += 1
                    self.notchCoordinator.setCommandThinking(
                        agentName: agentNameForStream,
                        preset: presetWireForStream,
                        note: note,
                        stepCount: self.activeCommandStepCount,
                        runId: deliveryId
                    )
                }
            }
        )

        if activeCommandRunID == deliveryId {
            activeCommandRunID = nil
        }

        let entryID = UUID()
        let encodedContext = Self.buildCommandContextJSON(
            replyText: outcome.replyText,
            steps: outcome.steps
        )
        let entry = DictationEntry(
            id: entryID,
            text: resolved.effectivePrompt,
            appName: outcome.clientName,
            bundleId: outcome.clientId,
            windowTitle: resolved.folderPath,
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            wordCount: resolved.effectivePrompt.split(whereSeparator: \.isWhitespace).count,
            duration: duration,
            mode: .command,
            date: Date(),
            audioPath: nil,
            rawTranscript: nil,
            deliveredText: outcome.message,
            selectedText: nil,
            autoPasted: nil,
            copiedToClipboard: outcome.copiedToClipboard ? true : nil,
            autoSent: outcome.deliveredPrompt ? true : nil,
            focusedFieldContent: encodedContext,
            visibleTextSnippetsJSON: nil,
            vocabularyBoostAuditSummary: nil,
            externalID: nil
        )
        let saved = await dataStore.save(entry)
        if saved {
            feedManager.record(entry)
        }

        let finalOutcome = AIClientLauncher.LaunchOutcome(
            opened: outcome.opened,
            clientId: outcome.clientId,
            clientName: outcome.clientName,
            method: outcome.method,
            copiedToClipboard: outcome.copiedToClipboard,
            message: outcome.message,
            replyText: outcome.replyText,
            steps: outcome.steps,
            itemId: entryID.uuidString,
            deliveredPrompt: outcome.deliveredPrompt
        )

        if outcome.opened && outcome.method == "webhook-async", let stream = callbackStream {
            let coordinator = commandPairingCoordinator
            let watchAgentName = outcome.clientName
            let watchPreset = presetWireForStream
            Task { @MainActor [weak self] in
                let timeoutTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(120))
                    coordinator.unregisterRunCallback(deliveryId: deliveryId)
                }
                defer {
                    timeoutTask.cancel()
                    coordinator.unregisterRunCallback(deliveryId: deliveryId)
                }

                var cbSteps: [String] = []
                var deltaAcc = ""
                var explicitReply: String?
                var errMsg: String?

                for await ev in stream {
                    switch ev {
                    case .step(let note):
                        if let norm = CommandWebhookStreamParserHelper.normalizeStepNote(note) {
                            if cbSteps.last != norm && cbSteps.count < 24 {
                                cbSteps.append(norm)
                            }
                            if let self, showOverlay, self.isDictationOverlayIdle() {
                                self.notchCoordinator.setCommandThinking(
                                    agentName: watchAgentName,
                                    preset: watchPreset,
                                    note: norm,
                                    stepCount: cbSteps.count,
                                    runId: deliveryId
                                )
                            }
                        }
                    case .delta(let chunk):
                        deltaAcc.append(chunk)
                        if let self, showOverlay, self.isDictationOverlayIdle(),
                           let norm = CommandWebhookStreamParserHelper.normalizeStepNote(deltaAcc) {
                            self.notchCoordinator.setCommandThinking(
                                agentName: watchAgentName,
                                preset: watchPreset,
                                note: norm,
                                stepCount: cbSteps.count,
                                runId: deliveryId
                            )
                        }
                    case .reply(let r):
                        let trimmed = r.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            explicitReply = trimmed
                        }
                        coordinator.unregisterRunCallback(deliveryId: deliveryId)
                    case .error(let e):
                        errMsg = e
                        coordinator.unregisterRunCallback(deliveryId: deliveryId)
                    case .done:
                        coordinator.unregisterRunCallback(deliveryId: deliveryId)
                    }
                }

                guard let self else { return }
                let trimmedDelta = deltaAcc.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalReply = explicitReply ?? (trimmedDelta.isEmpty ? nil : trimmedDelta)
                let updatedJSON = Self.buildCommandContextJSON(replyText: finalReply, steps: cbSteps)
                if let updatedJSON, let storedEntry = self.dataStore.dictationEntry(id: entryID) {
                    storedEntry.focusedFieldContent = updatedJSON
                    self.dataStore.saveChanges()
                }
                if finalReply != nil || !cbSteps.isEmpty {
                    self.feedManager.updateCommandOutput(
                        id: entryID,
                        replyText: finalReply,
                        steps: cbSteps
                    )
                }
                if showOverlay {
                    if let finalReply {
                        self.presentCommandReplyOverlay(
                            agentName: watchAgentName,
                            preset: watchPreset,
                            text: finalReply,
                            itemId: entryID.uuidString,
                            success: true
                        )
                    } else if let errMsg {
                        self.presentCommandReplyOverlay(
                            agentName: watchAgentName,
                            preset: watchPreset,
                            text: errMsg,
                            itemId: entryID.uuidString,
                            success: false
                        )
                    }
                }
            }
        } else if callbackStream != nil {
            commandPairingCoordinator.unregisterRunCallback(deliveryId: deliveryId)
        }

        return finalOutcome
    }

    func showCommandWebhookSettings() {
        isShowingSettings = true
        selectedSettingsTab = .advanced
        if settingsManager.onboardingCompleted {
            webMainWindowController.show(
                appState: self,
                route: WebNavigationRoute(screen: "settings", section: "commands")
            )
        } else {
            onboardingWindowController.show(appState: self)
        }
    }

    func openCommandReplyInMain(itemId: String?) {
        let resolvedId = itemId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? lastCommandReply?.itemId
        isShowingSettings = false
        selectedSettingsTab = .home
        if settingsManager.onboardingCompleted {
            NSApp.activate(ignoringOtherApps: true)
            webMainWindowController.show(
                appState: self,
                route: WebNavigationRoute(screen: "commands", itemId: resolvedId)
            )
        } else {
            onboardingWindowController.show(appState: self)
        }
    }

    func presentCommandReplyOverlay(
        agentName: String,
        preset: String?,
        text: String,
        itemId: String,
        success: Bool
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastCommandReply = (itemId: itemId, text: trimmed)
        if success && settingsManager.aiCommandReplyMode == .openApp {
            openCommandReplyInMain(itemId: itemId)
            if isDictationOverlayIdle() {
                notchCoordinator.showDone("\(agentName) replied", timeout: .seconds(2.5))
            }
            return
        }
        guard isDictationOverlayIdle() else { return }
        let lineCount = trimmed.split(separator: "\n", omittingEmptySubsequences: false).count
        let isLong = trimmed.count > 180 || lineCount > 2
        notchCoordinator.setCommandReply(
            agentName: agentName,
            preset: preset,
            replyText: trimmed,
            itemId: itemId,
            success: success,
            isLong: isLong
        )
    }

    func cancelActiveCommandRun() {
        if let runID = activeCommandRunID {
            commandPairingCoordinator.unregisterRunCallback(deliveryId: runID)
            activeCommandRunID = nil
        }
        activeCommandTask?.cancel()
        activeCommandTask = nil
        notchCoordinator.clearCommandActivity()
        if case .command = notchCoordinator.state {
            notchCoordinator.setState(.idle)
        }
    }

    func dismissCommandReplyOverlay() {
        notchCoordinator.clearCommandActivity()
        if case .command = notchCoordinator.state {
            notchCoordinator.setState(.idle)
        }
    }

    @discardableResult
    func copyLastCommandReply() -> Bool {
        guard let reply = lastCommandReply?.text else { return false }
        let ok = pasteManager.copy(text: reply)
        dismissCommandReplyOverlay()
        if ok {
            notchCoordinator.showDone("Copied reply", timeout: .seconds(2))
        }
        return ok
    }

    func pasteLastCommandReply() async {
        guard let reply = lastCommandReply?.text else { return }
        let targetApp = lastCommandTargetApplication
        dismissCommandReplyOverlay()
        let outcome = await pasteManager.deliverWithOutcome(
            text: reply,
            copyToClipboard: true,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            targetApplication: targetApp,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: settingsManager.pasteDeliveryMode,
            deliveryTarget: nil
        )
        if outcome.delivered {
            notchCoordinator.showDone("Pasted reply", timeout: .seconds(2))
        } else if outcome.copiedToClipboard {
            notchCoordinator.showNotice(.init(title: "Copied reply", detail: "Press ⌘V to paste.", icon: "doc.on.clipboard"), timeout: .seconds(4))
        }
    }

    private func isDictationOverlayIdle() -> Bool {
        guard !isRecording, !isStartingRecording, !isFinishingCapture else { return false }
        switch notchCoordinator.state {
        case .idle, .command, .done:
            return true
        case .recording, .processing, .notice, .error, .hotMic:
            return false
        }
    }

    static func buildCommandContextJSON(replyText: String?, steps: [String]) -> String? {
        let cleanReply = replyText?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let cleanSteps = steps
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard cleanReply != nil || !cleanSteps.isEmpty else { return nil }
        var obj: [String: Any] = [:]
        if let cleanReply {
            obj["commandReply"] = cleanReply
        }
        if !cleanSteps.isEmpty {
            obj["commandSteps"] = cleanSteps
        }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        return json
    }

    private func activeCommandFolder(from packet: ContextPacket?) -> String? {
        if let label = packet?.surface.projectLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           label.hasPrefix("/") || label.hasPrefix("~") {
            return label
        }
        if let pathValue = packet?.entities.first(where: {
            $0.type == .filePath && ($0.value.hasPrefix("/") || $0.value.hasPrefix("~"))
        })?.value.trimmingCharacters(in: .whitespacesAndNewlines), !pathValue.isEmpty {
            let expanded = (pathValue as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) {
                if isDir.boolValue {
                    return expanded
                }
                let parent = (expanded as NSString).deletingLastPathComponent
                if !parent.isEmpty && parent != "/" {
                    return parent
                }
            }
        }
        return nil
    }

    private(set) var isInCommandMode = false
    private var activeCommandID: UUID?

    func toggleCommandMode() async {
        if isInCommandMode || activeStartPreflight?.mode == .command {
            await endCommandMode()
        } else {
            await startCommandMode()
        }
    }

    func startCommandMode() async {
        dismissNonBlockingErrorOnTriggerPress()
        unlockOverlayForUserTrigger()
        guard allowsLocalAudioCapture, !runawayGuard.isScreenOrSessionLocked else {
            cancelSpeculativeTriggerOverlayIfNeeded()
            return
        }
        guard !isInCommandMode else { return }
        guard !isRecording, !isStartingRecording, !isFinishingCapture, !isRetryingDictation,
              activeStartPreflight == nil else {
            Self.log.info("startCommandMode busy isRecording=\(self.isRecording, privacy: .public) isStarting=\(self.isStartingRecording, privacy: .public) isFinishing=\(self.isFinishingCapture, privacy: .public) hotkeySource=\(self.hotkeyManager.lastTriggerSource, privacy: .public)")
            playAudioCue(.error)
            notchCoordinator.showError("Resonant is busy — try again in a sec.", subtype: .generic)
            cancelSpeculativeTriggerOverlayIfNeeded()
            return
        }
        let preflightID = beginStartPreflight(mode: .command)
        defer {
            if activeStartPreflight?.id == preflightID { activeStartPreflight = nil }
        }
        guard !(await rejectNewCaptureForPendingRecovery()) else {
            await abortStartAfterPreflight(preflightID: preflightID)
            return
        }
        // Released, cancelled, superseded or shut down while the check ran.
        guard canAdmitCaptureAfterPreflight, !runawayGuard.isScreenOrSessionLocked, finishStartPreflight(preflightID) != nil else {
            await abortStartAfterPreflight(preflightID: preflightID)
            return
        }
        guard commandModelIsReady else {
            await abortStartAfterPreflight(preflightID: preflightID)
            showModelNotReadyForUser()
            return
        }
        // Admitted: the key-down's speculative warm hands over to the start.
        earlyMicrophoneWarmTask?.cancel()
        earlyMicrophoneWarmTask = nil

        // Below the entry guards on purpose: a rejected command press (busy,
        // model not ready) must not wipe an in-flight dictation's screen
        // terms. Command decodes share the boost engine with dictation and
        // must never inherit a previous target's terms.
        screenContextBiasSession.begin()
        prewarmVocabularyBoostEngine()
        isInCommandMode = true
        currentMode = .command
        let startAttemptID = beginRecordingStartAttempt()
        let commandID = UUID()
        activeCommandID = commandID
        recordingStartedAt = Date()
        recordingTargetApplication = activeTargetApplication()
        clearSpeculativeTriggerOverlayTracking()
        notchCoordinator.setState(.command(stage: .listening(level: 0, elapsed: 0)))

        setMeetingMicMutedForDictation(true)
        let commandRecordingOverride = startCommandRecordingOverrideForTesting
        if commandRecordingOverride == nil {
            pauseMediaForRecordingIfNeeded()
            await pauseHotMicForDictation()
        }
        guard recordingStartOwnership.owns(startAttemptID) else {
            setMeetingMicMutedForDictation(false)
            return
        }

        audioRecorder.onLevelUpdate = { [weak self] level in
            guard let self, self.isInCommandMode else { return }
            self.liveAudioLevel = level
            self.recordRunawayGuardLevel(level)
            let elapsed = Date().timeIntervalSince(self.recordingStartedAt ?? Date())
            self.notchCoordinator.setState(.command(stage: .listening(level: level, elapsed: elapsed)))
        }

        do {
            if let commandRecordingOverride {
                try await commandRecordingOverride(startAttemptID)
            } else {
                try await startRecordingWithFallback(startAttemptID: startAttemptID)
            }
            guard finishRecordingStartAttempt(startAttemptID), isStartingRecording else {
                setMeetingMicMutedForDictation(false)
                return
            }
            isStartingRecording = false
            isRecording = true
            recordingStartedAt = Date()
            armRunawayGuard(mode: .command)
            notchCoordinator.setState(.command(stage: .listening(level: 0, elapsed: 0)))
            if pendingStopAfterStart {
                pendingStopAfterStart = false
                await endCommandMode()
            }
        } catch is CancellationError {
            guard finishRecordingStartAttempt(startAttemptID) else { return }
            if isStartingRecording {
                await cancelRecording(reason: "start_cancelled", shouldTrackCancellation: false)
            }
            return
        } catch {
            guard finishRecordingStartAttempt(startAttemptID) else { return }
            isStartingRecording = false
            isInCommandMode = false
            currentMode = .dictation
            currentCaptureUsesPersistentPresentation = false
            notchCoordinator.recordingLocked = false
            hotkeyManager.syncRecordingState(isActive: false, isLocked: false, isFinishing: false)
            pendingStopAfterStart = false
            activeCommandID = nil
            liveAudioLevel = 0
            audioRecorder.onLevelUpdate = nil
            recordingStartedAt = nil
            recordingTargetApplication = nil
            resumeMediaAfterRecording()
            await resumeHotMicAfterDictation()
            playAudioCue(.error)
            notchCoordinator.showError("Command mode failed to start", subtype: .generic)
            rewarmAfterFailedRecordingStartIfNeeded()
        }
    }

    func endCommandMode() async {
        guard !hasPendingLifecycleCancellationForCurrentCapture else { return }
        if requestReleaseDuringStartPreflight(mode: .command) { return }
        guard isInCommandMode, currentMode == .command else { return }
        if isStartingRecording {
            pendingStopAfterStart = true
            return
        }
        guard isRecording else {
            await cancelActiveInteraction(reason: "command_end_without_recording")
            return
        }

        isRecording = false
        disarmRunawayGuard()
        let captureCloseDrain = runawayGuard.beginCaptureCloseDrain()
        currentCaptureUsesPersistentPresentation = false
        notchCoordinator.recordingLocked = false
        hotkeyManager.syncRecordingState(isActive: false, isLocked: false, isFinishing: true)
        isFinishingCapture = true
        let finalizationRetirement = beginCaptureFinalizationRetirement()
        liveAudioLevel = 0
        audioRecorder.onLevelUpdate = nil
        notchCoordinator.setState(.command(stage: .thinking(status: "Transcribing command...")))
        let commandID = activeCommandID

        defer {
            captureCloseDrain.complete()
            currentCaptureUsesPersistentPresentation = false
            notchCoordinator.recordingLocked = false
            if captureCancellationQuiescenceID == nil {
                isFinishingCapture = false
                hotkeyManager.syncRecordingState(isActive: false, isLocked: false, isFinishing: false)
                rewarmIfLowLatency()
            } else {
                hotkeyManager.syncRecordingState(isActive: false, isLocked: false, isFinishing: isFinishingCapture)
            }
            isInCommandMode = false
            currentMode = .dictation
            recordingStartedAt = nil
            recordingTargetApplication = nil
            activeCommandID = nil
            completeCaptureFinalizationRetirement(finalizationRetirement)
        }

        do {
            await recordUnsupportedVocabularyBoostAdapterAttemptIfNeeded()
            let result = try await dictationManager.stopAndTranscribe(
                targetApplication: recordingTargetApplication,
                preloadedHotContext: nil,
                fallbackSelectedText: nil,
                fallbackSelectedRange: nil,
                latencyLogger: nil,
                onCaptureStopped: { [weak self] in
                    captureCloseDrain.complete()
                    self?.playAudioCue(.stop)
                    self?.resumeMediaAfterRecording()
                },
                recordingRetention: .ephemeral
            )

            let commandText = await wordBoundaryCheckedText(
                result.text,
                source: result.rawTranscript,
                contextPacket: result.contextPacket
            ).text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !commandText.isEmpty else {
                notchCoordinator.setState(.command(stage: .result(text: "No command heard.", success: false)))
                playAudioCue(.warning)
                await resumeHotMicAfterDictation()
                scheduleReturnToIdle()
                return
            }

            // If cancelRecording fired while we were transcribing, drop the result.
            guard commandID != nil, activeCommandID == commandID else {
                await resumeHotMicAfterDictation()
                return
            }

            // AI Commands were turned off while the chord was held.
            guard settingsManager.aiCommandsEnabled else {
                notchCoordinator.setState(.command(stage: .result(text: "AI Commands are off.", success: false)))
                playAudioCue(.agentFailure)
                await resumeHotMicAfterDictation()
                scheduleReturnToIdle()
                return
            }

            let duration = recordingStartedAt.map { max(0, Date().timeIntervalSince($0)) } ?? 0
            let activeFolder = activeCommandFolder(from: result.contextPacket)
            let commandContext = CommandExecutionContext(
                folderPath: activeFolder,
                appName: result.targetApp ?? recordingTargetApplication?.localizedName,
                bundleId: result.targetBundleId ?? recordingTargetApplication?.bundleIdentifier,
                windowTitle: result.windowTitle,
                selectedText: result.selectedText
            )
            let route = settingsManager.resolveCommandRoute(
                prompt: commandText,
                explicitFolderPath: activeFolder
            )
            if let webhook = route.matchedWebhook {
                lastCommandTargetApplication = recordingTargetApplication
                let initialIsLocal = CommandWebhookDestination.validateURL(webhook.url)?.isLocalhost == true
                notchCoordinator.setCommandThinking(
                    agentName: webhook.name,
                    preset: webhook.preset.rawValue,
                    note: "Sending to \(webhook.name)…",
                    stepCount: 0,
                    runId: ""
                )
                await resumeHotMicAfterDictation()
                activeCommandTask?.cancel()
                activeCommandTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    let outcome = await self.runAICommand(
                        prompt: commandText,
                        folderPath: activeFolder,
                        duration: duration,
                        context: commandContext,
                        showOverlay: true
                    )
                    guard !Task.isCancelled,
                          !self.isRecording, !self.isStartingRecording,
                          !self.isFinishingCapture, !self.isInCommandMode else {
                        return
                    }
                    if outcome.opened {
                        if let reply = outcome.replyText, !reply.isEmpty {
                            self.presentCommandReplyOverlay(
                                agentName: outcome.clientName,
                                preset: webhook.preset.rawValue,
                                text: reply,
                                itemId: outcome.itemId ?? "",
                                success: true
                            )
                            self.playAudioCue(.agentSuccess)
                        } else if outcome.method == "webhook-async" && initialIsLocal {
                            self.playAudioCue(.agentSuccess)
                        } else {
                            self.notchCoordinator.clearCommandActivity()
                            self.notchCoordinator.setState(.command(stage: .result(
                                text: outcome.message ?? "Sent to \(outcome.clientName).",
                                success: true
                            )))
                            self.playAudioCue(.agentSuccess)
                            self.scheduleReturnToIdle()
                        }
                    } else {
                        let msg = outcome.message ?? "Failed sending to \(outcome.clientName)."
                        if msg.lowercased().contains("cancelled") {
                            self.notchCoordinator.setState(.idle)
                        } else {
                            self.notchCoordinator.clearCommandActivity()
                            self.notchCoordinator.setState(.command(stage: .result(
                                text: msg,
                                success: false
                            )))
                            self.playAudioCue(.agentFailure)
                            self.scheduleReturnToIdle()
                        }
                    }
                }
                return
            }

            let outcome = await runAICommand(
                prompt: commandText,
                folderPath: activeFolder,
                duration: duration,
                context: commandContext
            )
            let succeeded = outcome.opened || outcome.copiedToClipboard
            notchCoordinator.setState(.command(stage: .result(
                text: outcome.message ?? "Sent to \(outcome.clientName).",
                success: succeeded
            )))
            playAudioCue(succeeded ? .agentSuccess : .agentFailure)
            await resumeHotMicAfterDictation()
            scheduleReturnToIdle()
        } catch DictationError.emptyTranscription {
            guard activeCommandID == commandID else {
                resumeMediaAfterRecording()
                await resumeHotMicAfterDictation()
                return
            }
            notchCoordinator.setState(.command(stage: .result(text: "No command heard.", success: false)))
            playAudioCue(.warning)
            resumeMediaAfterRecording()
            await resumeHotMicAfterDictation()
            scheduleReturnToIdle()
        } catch {
            guard activeCommandID == commandID else {
                resumeMediaAfterRecording()
                await resumeHotMicAfterDictation()
                return
            }
            notchCoordinator.setState(.command(stage: .result(text: "Command failed.", success: false)))
            playAudioCue(.agentFailure)
            resumeMediaAfterRecording()
            await resumeHotMicAfterDictation()
            scheduleReturnToIdle()
        }
    }

    private func scheduleReturnToIdle() {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            if case .command(stage: .result) = notchCoordinator.state {
                notchCoordinator.setState(.idle)
            }
        }
    }

    func requestRuntimePermissions() {
        runtimeSupportActions.requestRuntimePermissions()
    }

    func showPrimaryWindow(selectedTab: SettingsTab = .home) {
        isShowingSettings = selectedTab.isSettingsTab
        selectedSettingsTab = selectedTab
        if settingsManager.onboardingCompleted {
            webMainWindowController.show(appState: self, route: selectedTab.webRoute)
        } else {
            onboardingWindowController.show(appState: self)
        }
    }

    func showAISettings() {
        isShowingSettings = true
        selectedSettingsTab = .advanced
        if settingsManager.onboardingCompleted {
            webMainWindowController.show(
                appState: self,
                route: WebNavigationRoute(screen: "settings", section: "ai")
            )
        } else {
            onboardingWindowController.show(appState: self)
        }
    }

    func openSettingsAtPreferredTab() {
        isShowingSettings = true
        guard selectedSettingsTab?.isSettingsTab != true else { return }
        selectedSettingsTab = lastSettingsEntryTab.isSettingsSidebarTab ? lastSettingsEntryTab : .dictation
    }

    func openAccountSettings() {
        isShowingSettings = true
        selectedSettingsTab = .account
    }

    func openPerson(id: String) {
        isShowingSettings = false
        selectedPersonID = id
        selectedSettingsTab = .people
        if settingsManager.onboardingCompleted {
            webMainWindowController.show(appState: self, route: WebNavigationRoute(screen: "people", itemId: id))
        }
    }

    func openMeeting(id: UUID, activate: Bool = true) {
        isShowingSettings = false
        pendingSelectedMeetingID = id
        selectedSettingsTab = .meetings
        if settingsManager.onboardingCompleted {
            webMainWindowController.show(
                appState: self,
                route: WebNavigationRoute(screen: "meetings", itemId: id.uuidString),
                activate: activate
            )
        }
    }

    func syncProfileAvatar() {
        profileAvatarManager.sync(
            userId: authManager.isLoggedIn ? authManager.userId : nil,
            remoteURLString: authManager.userAvatarURL
        )
    }

    /// Settings… (`⌘,`) from the menu bar or status item. Raises the main
    /// window without disturbing a Settings page that is already open — a
    /// nested page such as Meeting Advanced keeps its selection and its
    /// "Back to …" target. Only navigates to the preferred sidebar tab when
    /// the window is not already showing Settings.
    func showSettingsFromCommand() {
        guard settingsManager.onboardingCompleted else {
            onboardingWindowController.show(appState: self)
            return
        }
        webMainWindowController.show(appState: self, route: resolveSettingsCommandTab().webRoute)
    }

    func openLabsSettings() {
        guard settingsManager.onboardingCompleted else {
            onboardingWindowController.show(appState: self)
            return
        }
        webMainWindowController.show(
            appState: self,
            route: WebNavigationRoute(screen: "settings", section: "labs")
        )
    }

    func resetBottomPillPosition() {
        settingsManager.bottomPillPosition = BottomPillGeometry.defaultPosition
        indicatorRouter?.syncNow()
    }

    /// Selection half of `showSettingsFromCommand()`: keeps an open Settings
    /// page (and its back target) as is, otherwise selects the preferred
    /// sidebar tab. Returns the tab the window should show.
    @discardableResult
    func resolveSettingsCommandTab() -> SettingsTab {
        openSettingsAtPreferredTab()
        return selectedSettingsTab ?? .dictation
    }

    /// Help & Support from the menu bar or status item. The in-app Support
    /// tab lives in the main window, which is unreachable until onboarding
    /// completes, so fall back to the support contact link before then.
    func openHelpAndSupport() {
        switch AppRuntimeSupportActions.helpDestination(
            onboardingCompleted: settingsManager.onboardingCompleted
        ) {
        case .supportTab:
            showPrimaryWindow(selectedTab: .support)
        case .external(let url):
            runtimeSupportActions.openSupportURL(kind: "help_menu_onboarding", value: url.absoluteString)
        }
    }

    func presentBillingCheckout(source: BillingPaywallSource) {
        billingCheckout.presentPaywall(source: source)
    }

    func openAccountBillingPage(source: String) {
        analyticsManager.capture("account_billing_opened", properties: ["source": source])
        billingCheckout.openAccountBillingPage()
    }

    var canOpenPostHogSettings: Bool {
        runtimeSupportActions.canOpenPostHogSettings
    }

    func openPostHogSettings() {
        guard runtimeSupportActions.openPostHogSettings() else {
            selectedSettingsTab = SettingsTab.support
            return
        }
    }

    func openAccessibilitySettings() {
        runtimeSupportActions.openAccessibilitySettings()
    }

    func openInputMonitoringSettings() {
        runtimeSupportActions.openInputMonitoringSettings()
    }

    func runPasteDiagnosticTest(text: String) async -> PasteDiagnosticReport {
        await runtimeSupportActions.runPasteDiagnosticTest(text: text)
    }

    func recordPasteDiagnosticResult(_ report: PasteDiagnosticReport) {
        runtimeSupportActions.recordPasteDiagnosticResult(report)
    }

    func openSupportURL(kind: String, value: String) {
        runtimeSupportActions.openSupportURL(kind: kind, value: value)
    }

    func setAnalyticsEnabled(_ enabled: Bool) {
        analyticsManager.setAnalyticsEnabled(enabled)
        syncSentryRuntimeConfiguration()
        if enabled {
            syncAnalyticsIdentity()
        }
    }

    func setExtendedTelemetryEnabled(_ enabled: Bool, source: String = "privacy_settings") {
        analyticsManager.setExtendedTelemetryEnabled(enabled, source: source)
        syncSentryRuntimeConfiguration()
    }

    func setCrashDiagnosticsEnabled(_ enabled: Bool) {
        settingsManager.crashDiagnosticsEnabled = enabled
    }

    /// Opt the user in/out of the beta program. Persists the preference locally
    /// and syncs the `beta_tester` person property to PostHog so feature flags
    /// targeting the "Beta Testers" cohort evaluate correctly.
    func setBetaTesterEnabled(_ enabled: Bool) {
        analyticsManager.setBetaTesterEnabled(enabled)
    }

    func trackSettingsTabViewed(_ tab: SettingsTab) {
        runtimeSupportActions.trackSettingsTabViewed(tab)
    }

    func initiateLogin(source: String = "settings") {
        analyticsManager.capture("auth_sign_in_started", properties: ["source": source])
        ensureLoginPresentationAnchor()
        pendingLoginSource = source
        authWindowController.show(appState: self)
    }

    func initiateTrialLogin(source: BillingPaywallSource) {
        analyticsManager.capture("trial_sign_in_started", properties: ["source": source.rawValue])
        billingCheckout.prepareTrialStartAfterSignIn(source: source)
        initiateLogin(source: "billing_checkout")
    }

    func refreshAuthenticationStateFromPersistence(forceCloudSync: Bool = false) async {
        let isInitialSync = !hasSyncedInitialAuthState
        let previousUserId = authManager.userId
        let previousUserEmail = authManager.userEmail
        let previousAuthToken = authManager.authToken
        let previousCloudAuthToken = authManager.cloudAuthToken

        await authManager.resume()
        guard settingsManager.hasAuthoritativeAuthHydration else {
            convexClient.restoreCachedStatusForLaunch(fallbackUserID: settingsManager.userId)
            subscriptionAccess.refresh()
            return
        }
        convexClient.restoreCachedStatusForLaunch()
        subscriptionAccess.refresh()

        let didChange =
            previousUserId != authManager.userId
            || previousUserEmail != authManager.userEmail
            || previousAuthToken != authManager.authToken
            || previousCloudAuthToken != authManager.cloudAuthToken

        if authManager.isLoggedIn {
            authWindowController.dismiss()
        }

        if isInitialSync || didChange || authManager.isLoggedIn {
            syncAnalyticsIdentity()
            syncSentryRuntimeConfiguration()
        }

        if forceCloudSync || didChange || authManager.isLoggedIn {
            await convexClient.syncStatus()
        }
        if authManager.isLoggedIn {
            await authManager.refreshUserProfile()
            syncProfileAvatar()
        } else {
            syncProfileAvatar()
        }

        hasSyncedInitialAuthState = true
        if isInitialSync || forceCloudSync || didChange || authManager.isLoggedIn {
            refreshPremiumFeatureAccess()
        }
    }

    func reopenOnboarding(initialStep: OnboardingStep = .welcome) {
        webMainWindowController.close()
        onboardingWindowController.dismiss()
        onboardingWindowController.show(appState: self, initialStep: initialStep)
    }

    func premiumFeatureDecision(for feature: ProFeature) -> PremiumFeatureAccessDecision {
        subscriptionAccess.decision(for: feature)
    }

    @discardableResult
    func presentPremiumUpgrade(
        for feature: ProFeature,
        source: String,
        reason: PremiumFeatureBlockReason
    ) -> String {
        analyticsManager.capture("premium_upgrade_prompted", properties: [
            "feature": feature.id,
            "reason": reason.analyticsValue,
            "source": source
        ])
        if case .dailyLimitReached = reason {
            presentBillingCheckout(source: .premiumLimit)
        } else {
            openProWalkthrough(feature: feature, source: source)
        }
        return subscriptionAccess.snapshot.premiumFeatureBlockedMessage(for: reason)
    }

    func openProWalkthrough(feature: ProFeature, source: String) {
        proWalkthroughFeature = feature
        proWalkthroughPresentationToken += 1
        analyticsManager.capture("pro_walkthrough_opened", properties: [
            "feature": feature.id,
            "source": source
        ])
        showPrimaryWindow(selectedTab: .pro)
    }

    func recordSuccessfulPremiumFeatureUse(feature: ProFeature, source: String) {
        _ = subscriptionAccess.recordSuccessfulUse(feature: feature, source: source)
    }

    /// Runs launch history retention cleanup, gating downstream memory retraction and
    /// archive day-directory purging strictly on `dataStore.purgeOldEntries` succeeding so a
    /// failed DB/overlay purge never deletes expired day archive files or retracts memory index
    /// entries while SwiftData still retains its meetings.
    @discardableResult
    func runLaunchHistoryRetentionCleanup(retentionDays: Int? = nil) async -> Bool {
        let days = retentionDays ?? settingsManager.historyRetentionDays
        let purgedEntries = await dataStore.purgeOldEntries(
            olderThan: days,
            commitMeetingDeletions: localMeetingSyncManager.commitMeetingDeletions
        )
        guard !Task.isCancelled, !isShuttingDown else { return purgedEntries }
        if purgedEntries {
            do {
                _ = try await memoryReconciler.retractSourcesOlderThan(days: days)
            } catch {
                Self.log.error("Memory retention retraction failed: \(error.localizedDescription, privacy: .public)")
            }
        } else {
            Self.log.error(
                "Skipping launch memory retention retraction and archive purge because purgeOldEntries failed"
            )
        }

        guard !Task.isCancelled, !isShuttingDown else { return purgedEntries }
        refreshPendingDeliveryRecovery()
        let memoLoadVerified = await memoManager.load(from: dataStore)
        guard !Task.isCancelled, !isShuttingDown else { return purgedEntries }
        if purgedEntries && memoLoadVerified {
            await memoManager.purgeOldAudio(olderThan: days)
            guard !Task.isCancelled, !isShuttingDown else { return purgedEntries }
        }
        if purgedEntries {
            await activityStreamWriter.purgeOldFiles(olderThan: days)
            guard !Task.isCancelled, !isShuttingDown else { return purgedEntries }
        }
        // The snapshot table grows by one row every few seconds; only pay for
        // the full fetch when the file mirror is actually missing.
        if await activityStreamWriter.needsAmbientBootstrap() {
            guard !Task.isCancelled, !isShuttingDown else { return purgedEntries }
            await activityStreamWriter.bootstrapAmbientFiles(using: dataStore)
            guard !Task.isCancelled, !isShuttingDown else { return purgedEntries }
        }
        if purgedEntries {
            await archiveWriter.purgeOldArchive(olderThan: days)
        }
        return purgedEntries
    }

    /// Reconciles any crash-interrupted `.staged-delete-*` manifests and orphaned
    /// `PendingRefinedOverlayCleanupJournal` entries under the exclusive artifact lock.
    /// Aborts without modifying any staged files or journal entries if the checked SwiftData
    /// ownership snapshot fetch fails.
    @discardableResult
    func reconcileMeetingArtifactsOnLaunch() async -> ReconcileStagedRemovalsReport {
        let resolvedRoot = dataStore.appSupportRootOverrideForTesting ?? archiveWriter.appSupportRoot
        do {
            return try await MeetingArtifactCoordinator.withExclusiveLock(appSupportRoot: resolvedRoot) {
                let ownershipState = try await self.dataStore.fetchMeetingOwnershipSnapshotChecked(
                    appSupportRoot: resolvedRoot,
                    operation: "reconcile_launch_fetch_ownership"
                )
                return await Task.detached(priority: .utility) {
                    MeetingArtifactCoordinator.reconcileStagedRemovalsLocked(
                        appSupportRoot: resolvedRoot,
                        ownershipState: ownershipState
                    )
                }.value
            }
        } catch {
            Self.log.error("Meeting artifact launch reconciliation failed: \(error.localizedDescription, privacy: .public)")
            return ReconcileStagedRemovalsReport(failureReason: error.localizedDescription)
        }
    }

    /// Network, sync, and retention work that nothing on the first frame or the
    /// first hotkey press depends on. Runs after the window is up.
    private func runDeferredLaunchMaintenance() async {
        guard !Task.isCancelled, !isShuttingDown else { return }
        await Task.detached(priority: .utility) {
            ModelCacheBackupExclusion.excludeExistingDefaultModelDirectories()
        }.value
        guard !Task.isCancelled, !isShuttingDown else { return }
        await refreshAuthenticationStateFromPersistence(forceCloudSync: true)
        guard !Task.isCancelled, !isShuttingDown else { return }

        await workspaceSyncEngine.start()
        guard !Task.isCancelled, !isShuttingDown else { return }
        await personalizationMemoryStore.reconcileSuppressedDictionaryCasings(
            dictionaryStore.unsortedWords
        )
        guard !Task.isCancelled, !isShuttingDown else { return }

        // Recover any pre-commit staged files or finish post-commit deferred unlinks left behind
        // by a previous crash before running launch retention cleanup.
        _ = await reconcileMeetingArtifactsOnLaunch()
        guard !Task.isCancelled, !isShuttingDown else { return }

        // Finish deleting any crash-stranded meeting rows that already have a durable tombstone
        // even when peer-to-peer phone sync is disabled.
        do {
            _ = try await localMeetingSyncManager.reconcileStrandedTombstonedMeetings()
        } catch {
            Self.log.error("Stranded tombstoned meeting launch reconciliation failed: \(error.localizedDescription, privacy: .public)")
        }
        guard !Task.isCancelled, !isShuttingDown else { return }

        // Purge expired history entries on launch, record sync tombstones for purged meetings,
        // and immediately retract purged rows from Unified Memory (even if active capture defers
        // a full reconcile) ONLY when `purgeOldEntries` commits cleanly.
        _ = await runLaunchHistoryRetentionCleanup()
        guard !Task.isCancelled, !isShuttingDown else { return }

        // Remove empty meeting recordings (0s / 0 words)
        let purgedMeetingIDs = await dataStore.purgeEmptyMeetings(
            commitMeetingDeletions: localMeetingSyncManager.commitMeetingDeletions
        )
        guard !Task.isCancelled, !isShuttingDown else { return }
        if !purgedMeetingIDs.isEmpty {
            for id in purgedMeetingIDs {
                feedManager.remove(id: id)
                await retractMemorySource(type: .meeting, id: id)
            }
        }
        await feedManager.reload()

        // Run a checked deterministic memory reconciliation after retention purges,
        // then start bounded periodic reconciliation for imports/offline edits.
        _ = try? await memoryReconciler.reconcileNow()
        await memoryReconciler.startPeriodicReconciliation()
    }

    nonisolated static func shouldEnforceLaunchEntitlementSideEffects(
        hasSyncedInitialAuthState: Bool,
        authHydrationStatus: SettingsManager.CredentialHydrationStatus = .authoritative
    ) -> Bool {
        hasSyncedInitialAuthState && authHydrationStatus == .authoritative
    }

    func refreshPremiumFeatureAccess() {
        subscriptionAccess.refresh()
        guard Self.shouldEnforceLaunchEntitlementSideEffects(
            hasSyncedInitialAuthState: hasSyncedInitialAuthState,
            authHydrationStatus: settingsManager.authHydrationStatus
        ) else {
            return
        }
        enforceProGatedSelections()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.meetingWebhookSender.reconcileDestination(
                currentURL: self.settingsManager.meetingWebhookURL,
                isEnabled: self.canFireMeetingWebhooks
            )
        }
    }

    /// Authoritative check before any meeting webhook send. Webhooks are a
    /// Pro feature — UI gates the toggle, but the runtime check catches the
    /// "was Pro, lapsed mid-session" edge case so we don't fire events the
    /// user shouldn't be entitled to.
    var canFireMeetingWebhooks: Bool {
        settingsManager.meetingWebhookEnabled && subscriptionAccess.snapshot.hasUnlimitedAccess
    }

    var canSendMeetingCompletionEmails: Bool {
        Self.canSendMeetingCompletionEmails(
            isEnabled: settingsManager.meetingTranscriptEmailEnabled,
            userEmail: authManager.userEmail,
            hasUnlimitedAccess: subscriptionAccess.snapshot.hasUnlimitedAccess
        )
    }

    nonisolated static func canSendMeetingCompletionEmails(
        isEnabled: Bool,
        userEmail: String?,
        hasUnlimitedAccess: Bool
    ) -> Bool {
        guard isEnabled, hasUnlimitedAccess else { return false }
        return userEmail?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// Whether a meeting recorded under `recordingSessionID` may email its
    /// transcript now: only to that same signed-in session, never to an
    /// account signed in since (or after a recording made signed out).
    /// Whether work that started under `startingSessionID` has lost its
    /// account: signed out, or another account signed in. Work started
    /// signed out (`nil`) is never superseded by a later sign-in.
    nonisolated static func isAuthSessionSuperseded(
        startingSessionID: UUID?,
        currentSessionID: UUID?
    ) -> Bool {
        startingSessionID != nil && currentSessionID != startingSessionID
    }

    /// Whether a capture recorded under `captureSessionID` may use the cloud
    /// now: only for that same signed-in session. A capture recorded signed
    /// out never goes to the cloud of an account that signed in since.
    nonisolated static func allowsCloudProcessingForCapture(
        captureSessionID: UUID?,
        currentSessionID: UUID?,
        isLoggedIn: Bool
    ) -> Bool {
        isLoggedIn && captureSessionID != nil && currentSessionID == captureSessionID
    }

    /// Which account a capture's in-flight work belongs to.
    enum AuthSessionGuard: Equatable {
        /// The work belongs to this session (`nil`: recorded signed out).
        case requireSession(UUID?)

        func isSuperseded(currentSessionID: UUID?) -> Bool {
            switch self {
            case .requireSession(let expected):
                return AppState.isAuthSessionSuperseded(
                    startingSessionID: expected,
                    currentSessionID: currentSessionID
                )
            }
        }
    }

    /// The task finishing a capture's result. A guarded one is cancelled the
    /// moment its account signs out or another signs in.
    private struct ActiveCaptureResultTaskHandle {
        let id: UUID
        let task: Task<Void, Never>
        let authSessionGuard: AuthSessionGuard?
    }

    /// The signed-in session changed (sign-out, account switch): stop work
    /// that belongs to the previous account before it can deliver or retry.
    private func handleAuthSessionChanged(previousSessionID: UUID?, currentSessionID: UUID?) {
        invalidateSelectionTransformFollowUps(hideCursorHint: true)
        if let activeID = activeDictationID,
           Self.isAuthSessionSuperseded(startingSessionID: activeDictationAuthSessionID, currentSessionID: currentSessionID) {
            liveFieldStreaming.cancelSession(dictationID: activeID)
        }
        if let captureTask = activeCaptureResultTask,
           captureTask.authSessionGuard?.isSuperseded(currentSessionID: currentSessionID) == true {
            captureTask.task.cancel()
            // Also stops what Escape would let finish: the rest of a typed
            // insertion, the auto-send Return and the recovery copy.
            pasteManager.abortActiveDeliveryForSessionChange()
        }
        // Meeting webhooks still queued for the account that left never go out.
        if let previousSessionID {
            Task { @MainActor [weak self] in
                await self?.meetingWebhookSender.dropPendingForEndedSession(previousSessionID)
            }
        }
        if let retryable = retryableDictationCapture,
           Self.isAuthSessionSuperseded(startingSessionID: retryable.authSessionID, currentSessionID: currentSessionID) {
            retryableDictationCapture = nil
            cleanupTemporaryRecording(at: retryable.url)
            if let recoveryID = retryable.captureRecoveryID {
                Task { @MainActor [weak self] in
                    await self?.clearOwnedActiveCapture(id: recoveryID)
                }
            }
        }
    }

    nonisolated static func canSendMeetingCompletionEmail(
        recordingSessionID: UUID?,
        currentSessionID: UUID?,
        isEnabled: Bool,
        userEmail: String?,
        hasUnlimitedAccess: Bool
    ) -> Bool {
        guard let recordingSessionID,
              currentSessionID == recordingSessionID else {
            return false
        }
        return canSendMeetingCompletionEmails(
            isEnabled: isEnabled,
            userEmail: userEmail,
            hasUnlimitedAccess: hasUnlimitedAccess
        )
    }

    private func sendMeetingCompletionEmailIfNeeded(
        session: CompletedMeetingSession,
        entry: MeetingEntry,
        expectedSessionID: UUID?
    ) {
        guard !session.isOfflineSyncOnly, entry.offlineSyncOnly != true else { return }
        guard let expectedSessionID,
              Self.canSendMeetingCompletionEmail(
                  recordingSessionID: expectedSessionID,
                  currentSessionID: authManager.activeSessionID,
                  isEnabled: settingsManager.meetingTranscriptEmailEnabled,
                  userEmail: authManager.userEmail,
                  hasUnlimitedAccess: subscriptionAccess.snapshot.hasUnlimitedAccess
              ),
              let payload = MeetingCompletionEmailBuilder.payload(for: session, entry: entry)
        else {
            return
        }

        let startedAt = Date()
        Task { @MainActor [weak self] in
            guard let self, self.authManager.activeSessionID == expectedSessionID else { return }
            do {
                _ = try await self.convexClient.sendMeetingCompletionEmail(
                    payload: payload,
                    expectedSessionID: expectedSessionID
                )
                guard self.authManager.activeSessionID == expectedSessionID else { return }
                self.analyticsManager.capture("meeting_completion_email_sent", properties: [
                    "meeting_id": payload.meetingId,
                    "duration_seconds": payload.durationSeconds,
                    "word_count": session.wordCount,
                    "has_conferencing_url": payload.conferencingURL != nil,
                    "latency_ms": max(0, Int(Date().timeIntervalSince(startedAt) * 1000))
                ])
            } catch is CancellationError {
                // The account changed before it was sent: nothing failed.
                return
            } catch {
                guard self.authManager.activeSessionID == expectedSessionID else { return }
                Self.log.error("Meeting completion self-email failed: \(error.localizedDescription, privacy: .private)")
                self.notchCoordinator.showError("Transcript email failed", subtype: .generic)
                var failureProperties = AnalyticsEventSanitizer.errorProperties(for: error)
                failureProperties["meeting_id"] = payload.meetingId
                failureProperties["latency_ms"] = max(0, Int(Date().timeIntervalSince(startedAt) * 1000))
                self.analyticsManager.capture("meeting_completion_email_failed", properties: failureProperties)
            }
        }
    }

    /// Drops the user back to the free-tier defaults for any Pro-only selections
    /// (Cohere dictation model, Cohere meeting backend) when their subscription
    /// lapses. UI gates the initial pick — this catches the "was Pro, no longer
    /// is" path so the recorder doesn't try to load weights the user can't use.
    private func enforceProGatedSelections() {
        guard !subscriptionAccess.snapshot.hasUnlimitedAccess else { return }

        if ProGating.isProOnlyModel(id: settingsManager.selectedModelId) {
            settingsManager.selectedModelId = "cohere-transcribe-2-nano-q8"
            modelRegistry.select(id: settingsManager.selectedModelId)
        }

        if ProGating.isProOnlyMeetingBackend(settingsManager.meetingTranscriptionBackend) {
            settingsManager.meetingTranscriptionBackend = .cohere2Nano
        }
    }

    func generateJournal(for date: Date, userInitiated: Bool = false) async -> JournalManager.GenerationOutcome {
        // The whole refresh belongs to the account signed in as it starts.
        let sessionAtStart = authManager.activeSessionID
        guard userInitiated else {
            return await journalManager.generate(
                for: date,
                allowCloud: sessionAtStart != nil,
                expectedSessionID: sessionAtStart
            )
        }

        let decision = premiumFeatureDecision(for: .journalSummaries)
        switch decision {
        case .unlimited:
            return await journalManager.generate(
                for: date,
                allowCloud: sessionAtStart != nil,
                expectedSessionID: sessionAtStart
            )
        case .freeUseAvailable:
            let outcome = await journalManager.generate(
                for: date,
                allowFreeUsage: true,
                allowCloud: sessionAtStart != nil,
                expectedSessionID: sessionAtStart
            )
            if outcome.usedCloudFeatures, authManager.activeSessionID == sessionAtStart {
                recordSuccessfulPremiumFeatureUse(feature: .journalSummaries, source: "journal_refresh")
            }
            return outcome
        case .blocked(let reason):
            _ = presentPremiumUpgrade(for: .journalSummaries, source: "journal_refresh", reason: reason)
            return await journalManager.generate(for: date, allowCloud: false)
        }
    }

    func finishOnboarding(
        analyticsContext: OnboardingAnalytics.SessionContext,
        totalDurationMs: Int? = nil,
        selectedTab: SettingsTab = .home,
        enableAgentAccess: Bool = true
    ) {
        settingsManager.onboardingCompleted = true

        // Agent access is offered as a checkbox on the done step when AI
        // coding tools are detected. The checkbox is authoritative in both
        // directions: unchecking it on a reopened flow must also revoke
        // access, or the recorded opt-out would be a lie.
        let detectedClients = MCPManager.MCPClient.allCases.filter(\.isInstalled)
        let agentAccessEnabled = enableAgentAccess && !detectedClients.isEmpty
        if !detectedClients.isEmpty {
            settingsManager.mcpServerEnabled = enableAgentAccess
            settingsManager.localAPIEnabled = enableAgentAccess
        }

        var properties: [String: Any] = [
            "trigger_key": settingsManager.hotkeyTrigger.rawValue,
            "mcp_auto_enabled": agentAccessEnabled,
            "mcp_opted_out": !enableAgentAccess && !detectedClients.isEmpty,
            "mcp_detected_clients": detectedClients.map(\.rawValue)
        ]
        if let totalDurationMs {
            properties["total_duration_ms"] = totalDurationMs
        }
        analyticsManager.capture(
            OnboardingAnalytics.Event.completed.rawValue,
            properties: OnboardingAnalytics.properties(
                context: analyticsContext,
                additional: properties
            )
        )
        onboardingWindowController.dismiss()
        webMainWindowController.show(appState: self, route: selectedTab.webRoute)
        syncAmbientContextState()
        NotificationCenter.default.post(name: .onboardingCompleted, object: nil)
        postOnboardingAIWarmupTask?.cancel()
        postOnboardingAIWarmupTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, !self.isShuttingDown else { return }
            await AIEngineService.prewarmCapabilityCache(settings: self.settingsManager)
            guard !Task.isCancelled, !self.isShuttingDown else { return }
            await AIEngineService.prewarmAppleDictationIfResolved(settings: self.settingsManager)
        }
    }

    func showTestNotch() {
        notchCoordinator.recordingLocked = false
        notchCoordinator.setState(.recording(mode: .dictation, level: 0.72, elapsed: 0))
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self else { return }
            if case .recording = self.notchCoordinator.state {
                self.notchCoordinator.showDone("Notch test")
            }
        }
    }

    var canReuseLastDictation: Bool {
        latestReusableDictation != nil
    }

    // MARK: - Feed actions

    func copyFeedItemText(_ item: FeedItem) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(item.text, forType: .string)
    }

    func copyLastDictation() {
        guard let item = latestReusableDictation else { return }
        copyFeedItemText(item)
        playAudioCue(.success)
        if shouldKeepNotchSyncedToHold {
            notchCoordinator.setState(.idle)
        } else {
            notchCoordinator.showDone("Copied last")
        }
    }

    func refreshPendingDeliveryRecovery() {
        pendingDeliveryRecoveryGeneration &+= 1
        var descriptor = FetchDescriptor<DictationEntry>(
            predicate: #Predicate { $0.deliveryRecoveryDismissed == false },
            sortBy: [SortDescriptor(\DictationEntry.date, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        pendingDeliveryRecoveryID = dataStore.fetch(descriptor).first?.id
    }

    /// Launch-time lookup off `@MainActor` so SwiftData SQLite I/O cannot stall
    /// startup UI responsiveness (APPLE-IOS-145).
    func refreshPendingDeliveryRecoveryAsync(
        fetchLatestID: (@Sendable () async -> UUID?)? = nil
    ) async {
        pendingDeliveryRecoveryGeneration &+= 1
        let generation = pendingDeliveryRecoveryGeneration
        let fetchedID: UUID?
        if let fetchLatestID {
            fetchedID = await fetchLatestID()
        } else {
            var descriptor = FetchDescriptor<DictationEntry>(
                predicate: #Predicate { $0.deliveryRecoveryDismissed == false },
                sortBy: [SortDescriptor(\DictationEntry.date, order: .reverse)]
            )
            descriptor.fetchLimit = 1
            fetchedID = await dataStore.fetchMappedInBackground(descriptor, map: \.id).first
        }
        guard pendingDeliveryRecoveryGeneration == generation,
              !isClearingWorkspace,
              !isShuttingDown else {
            return
        }
        pendingDeliveryRecoveryID = fetchedID
    }

    /// Per-delivery update without a history query: the entry just delivered
    /// is the newest dictation, so it is the reminder exactly when it still
    /// needs recovery.
    private func updatePendingDeliveryRecovery(afterDelivering entry: DictationEntry) {
        switch DeliveryRecoveryPolicy.pendingReminderUpdate(
            current: pendingDeliveryRecoveryID,
            deliveredEntryID: entry.id,
            deliveredEntryNeedsReminder: entry.deliveryRecoveryDismissed == false
        ) {
        case .unchanged:
            break
        case .point(let id):
            pendingDeliveryRecoveryID = id
        case .requery:
            refreshPendingDeliveryRecovery()
        }
    }

    func copyPendingDictation() {
        guard let id = pendingDeliveryRecoveryID, let entry = dataStore.dictationEntry(id: id) else { return }
        if pasteManager.copy(text: entry.deliveredText ?? entry.text) {
            notchCoordinator.showNotice(.init(title: "Copied to clipboard", detail: "Press ⌘V to paste.", icon: "doc.on.clipboard"), timeout: .seconds(6))
            cursorPasteHint.show()
        }
    }

    func openPendingDictation() {
        guard let id = pendingDeliveryRecoveryID else { return }
        showPrimaryWindow(selectedTab: .home)
        selectedFeedItemID = id
    }

    func dismissPendingDictationRecovery() {
        guard let id = pendingDeliveryRecoveryID, let entry = dataStore.dictationEntry(id: id) else { return }
        let through = entry.date
        let descriptor = FetchDescriptor<DictationEntry>(
            predicate: #Predicate { $0.deliveryRecoveryDismissed == false && $0.date <= through }
        )
        // A reminder represents the latest recoverable dictation. Dismissing
        // it must not resurrect a queue of older, already-seen reminders.
        for pending in dataStore.fetch(descriptor) { pending.deliveryRecoveryDismissed = true }
        dataStore.saveChanges()
        refreshPendingDeliveryRecovery()
    }

    private func makePasteRecoveryContext(
        text: String?,
        entryID: UUID?,
        reason: PasteRecoveryContext.Reason,
        copiedToClipboard: Bool
    ) -> PasteRecoveryContext? {
        let resolvedText: String? = {
            if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
            if let entryID, let entry = dataStore.dictationEntry(id: entryID) {
                let candidate = entry.deliveredText ?? entry.text
                if !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return candidate
                }
            }
            if let pendingID = pendingDeliveryRecoveryID, let entry = dataStore.dictationEntry(id: pendingID) {
                let candidate = entry.deliveredText ?? entry.text
                if !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return candidate
                }
            }
            return latestReusableDictation?.text
        }()
        guard let resolvedText, !resolvedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let holdDeadline: Date? = pasteManager.recoveryClipboardHoldRemaining.map { remaining in
            let seconds = Double(remaining.components.seconds)
                + Double(remaining.components.attoseconds) / 1e18
            return Date().addingTimeInterval(max(0, seconds))
        }
        let onClipboard = copiedToClipboard && pasteManager.recoveryCopyIsOnClipboard
        return PasteRecoveryContext(
            id: UUID(),
            text: resolvedText,
            entryID: entryID ?? pendingDeliveryRecoveryID,
            reason: reason,
            clipboardHoldDeadline: onClipboard ? holdDeadline : nil,
            isCopiedToClipboard: onClipboard,
            didUserExplicitlyCopy: false
        )
    }

    private func presentUnconfirmedDelivery(
        _ outcome: PasteManager.DeliveryOutcome,
        text: String? = nil,
        entryID: UUID? = nil
    ) {
        notchCoordinator.setPasteRecovery(
            makePasteRecoveryContext(
                text: text,
                entryID: entryID,
                reason: .unconfirmed,
                copiedToClipboard: outcome.copiedToClipboard
            )
        )
        notchCoordinator.showError(
            outcome.copiedToClipboard
                ? "Paste unconfirmed. Copied to clipboard — \(recoveryPasteKeys()) to paste."
                : "Paste unconfirmed. Your dictation is saved.",
            subtype: .paste
        )
        if outcome.copiedToClipboard { showRecoveryPasteHint() }
    }

    private func presentPastedButNotSent(
        copiedFallback: Bool,
        text: String? = nil,
        entryID: UUID? = nil
    ) {
        notchCoordinator.setPasteRecovery(
            makePasteRecoveryContext(
                text: text,
                entryID: entryID,
                reason: .pastedNotSent,
                copiedToClipboard: copiedFallback
            )
        )
        playAudioCue(.warning)
        notchCoordinator.showError(
            copiedFallback
                ? "Text was pasted but not sent. \(recoveryPasteKeys()) pastes it again."
                : "Text was pasted but not sent.",
            subtype: .paste
        )
        if copiedFallback { showRecoveryPasteHint() }
    }

    /// ⌘V pastes the dictation only while the recovery copy holds the
    /// clipboard. A borrowed copy reverts after about a second, long before
    /// the notice fades, so name the paste-last-dictation shortcut instead.
    private func recoveryPasteKeys() -> String {
        guard pasteManager.recoveryClipboardHoldRemaining != nil else { return "⌘V" }
        return KeyboardShortcuts.getShortcut(for: .pasteLastDictation).map { "\($0)" } ?? "⌘V now"
    }

    /// Once the clipboard no longer holds the dictation, only the
    /// paste-last-dictation shortcut (or History) can recover it.
    private func historyPasteKeys() -> String {
        KeyboardShortcuts.getShortcut(for: .pasteLastDictation).map { "\($0)" } ?? "the paste-last-dictation shortcut"
    }

    /// A recovery copy the user didn't ask for only borrows the clipboard, so
    /// the hint counts down until their previous clipboard returns.
    /// Shows nothing once the copy is gone (hold expired or user copied),
    /// since ⌘V would no longer paste the dictation.
    private func showRecoveryPasteHint() {
        if let remaining = pasteManager.recoveryClipboardHoldRemaining {
            cursorPasteHint.showClipboardHold(remaining: remaining) { [weak self] in
                self?.handleRecoveryPastedFromKeyboard()
            }
        } else if pasteManager.recoveryCopyIsOnClipboard {
            cursorPasteHint.show(timeout: .seconds(10)) { [weak self] in
                self?.handleRecoveryPastedFromKeyboard()
            }
        }
    }

    /// Permanently copies the active unconfirmed or failed dictation to the
    /// clipboard and updates the pill in-place so the user can paste at leisure.
    func copyActivePasteRecovery() {
        let resolvedText: String? = {
            if let text = notchCoordinator.activePasteRecovery?.text,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
            if let id = pendingDeliveryRecoveryID,
               let entry = dataStore.dictationEntry(id: id) {
                let text = entry.deliveredText ?? entry.text
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return text
                }
            }
            return latestReusableDictation?.text
        }()
        guard let resolvedText,
              !resolvedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        guard pasteManager.copy(text: resolvedText) else { return }
        notchCoordinator.markPasteRecoveryCopied()
        playAudioCue(.success)
        cursorPasteHint.show(timeout: .seconds(12)) { [weak self] in
            self?.handleRecoveryPastedFromKeyboard()
        }
    }

    func handleRecoveryPastedFromKeyboard() {
        pasteManager.recoveryClipboardWasPasted()
        if case .error(_, subtype: .paste) = notchCoordinator.state {
            notchCoordinator.dismissErrorImmediately()
        }
        dismissPendingDictationRecovery()
    }

    func dismissPasteRecovery() {
        cursorPasteHint.hide(animated: true)
        notchCoordinator.dismissErrorImmediately()
        dismissPendingDictationRecovery()
    }

    /// Explicit recovery always pastes once and never posts Return, regardless
    /// of Auto-send. It remains available after the clipboard is overwritten.
    func pasteLastDictationForRecovery() async {
        // The shortcut is most useful right after a paste didn't land — which
        // is exactly when that dictation may still be saving, so wait for it.
        // Only a finishing dictation is worth waiting for, and only the entry
        // it produced may be pasted: never an older one that surfaces after a
        // memo, command, or cancel settles.
        let finishingDictationStartedAt = isFinishingCapture && currentMode == .dictation
            ? recordingStartedAt : nil
        guard !isPastingRecovery, !isRecording, !isStartingRecording,
              !isFinishingCapture || finishingDictationStartedAt != nil,
              !isClearingWorkspace, !isShuttingDown else { return }
        isPastingRecovery = true
        defer { isPastingRecovery = false }
        guard await waitForFinishingCaptureToSettle() else {
            if isFinishingCapture {
                playAudioCue(.warning)
                notchCoordinator.showError("Still saving the last dictation — try again in a moment.", subtype: .generic)
            }
            return
        }
        guard let item = latestReusableDictation,
              finishingDictationStartedAt.map({ item.date >= $0 }) ?? true else { return }
        let entry = dataStore.dictationEntry(id: item.id)
        let recoveredText = entry?.deliveredText ?? item.text
        let target = pasteManager.captureDeliveryTarget()
        let outcome = await pasteManager.deliverWithOutcome(
            text: recoveredText,
            copyToClipboard: settingsManager.copyToClipboardEnabled,
            autoPaste: true, autoSend: false, captureReceipt: false,
            targetApplication: target.application,
            windowTitle: target.windowTitle, browserURL: target.browserURL,
            deliveryMode: settingsManager.pasteDeliveryMode, deliveryTarget: target
        )
        _ = await deliveryPersonalizationRouter.route(DeliveryPersonalizationRequest(
            deliveryOutcome: outcome,
            autoPasteRequested: true,
            autoSendRequested: false,
            copiedToClipboard: outcome.copiedToClipboard,
            selectionTransformUsed: false,
            targetApplication: target.application,
            surface: SurfaceClassifier.classify(
                appName: target.application?.localizedName,
                bundleId: target.application?.bundleIdentifier,
                windowTitle: target.windowTitle,
                browserURL: target.browserURL,
                focusedFieldContent: nil
            ),
            windowTitle: target.windowTitle,
            browserURL: target.browserURL,
            rawTranscript: nil, contextPacket: nil, personalizationExposure: nil,
            qualityTrace: nil, boostAudit: nil, confidence: nil, appliedStylePolicy: .none
        ))
        entry?.deliveryVerification = outcome.verification.rawValue
        entry?.deliveryRecoveryDismissed = !outcome.verification.needsRecovery
        entry?.copiedToClipboard = outcome.copiedToClipboard
        entry?.deliveryTargetBundleId = settingsManager.contextMetadataEnabled
            ? (outcome.targetBundleIdentifier ?? target.application?.bundleIdentifier) : nil
        dataStore.saveChanges()
        refreshPendingDeliveryRecovery()
        if outcome.verification.completesRecoveryPaste {
            notchCoordinator.showDone("Pasted again")
        } else if outcome.verification == .unverified {
            presentUnconfirmedDelivery(outcome, text: recoveredText, entryID: item.id)
        } else {
            handlePasteFailurePresentation(
                copiedFallback: outcome.copiedToClipboard,
                text: recoveredText,
                entryID: item.id
            )
        }
    }

    func retryLastDictation() async {
        await pasteLastDictationForRecovery()
    }

    /// Returns true once no capture is finishing and nothing new has started.
    private func waitForFinishingCaptureToSettle(
        timeout: Duration = .seconds(3)
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while isFinishingCapture, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(25))
        }
        return !isFinishingCapture && !isRecording && !isStartingRecording
            && !isClearingWorkspace && !isShuttingDown
    }

    func saveFeedItemAsMemo(_ item: FeedItem) async {
        guard item.kind == .dictation else { return }
        let ownerSessionID = authManager.activeSessionID
        let saveResult = await memoManager.save(
            text: item.text,
            duration: TimeInterval(item.durationSeconds ?? 0)
        )
        let memo = saveResult.memo
        feedManager.record(memo)
        autoTitleIfEligible(memo: memo, ownerSessionID: ownerSessionID)
    }

    @discardableResult
    func deleteFeedItem(_ item: FeedItem) async -> Bool {
        switch item.kind {
        case .dictation, .command:
            guard let entry = dataStore.dictationEntry(id: item.id) else {
                feedManager.remove(id: item.id)
                refreshPendingDeliveryRecovery()
                return true
            }
            let sessionAtStart = authManager.activeSessionID
            await dataStore.delete(entry)
            await retractMemorySource(type: .dictation, id: item.id)
            feedManager.remove(id: item.id)
            refreshPendingDeliveryRecovery()
            workspaceSyncEngine.markExportNeeded()
            if item.kind == .dictation, await journalManager.hasJournal(on: item.date) {
                _ = await journalManager.generate(
                    for: item.date,
                    allowCloud: sessionAtStart != nil && authManager.activeSessionID == sessionAtStart,
                    expectedSessionID: sessionAtStart
                )
            }
            return true

        case .memo:
            if let memo = memoManager.memo(id: item.id) {
                guard await memoManager.deleteAndWait(memo) else { return false }
            } else {
                let persistedMemo: MemoEntry?
                do {
                    persistedMemo = try dataStore.memoEntryChecked(id: item.id)
                } catch {
                    return false
                }
                if let memo = persistedMemo {
                    guard await dataStore.delete(memo) else { return false }
                    await retractMemorySource(type: .memo, id: item.id)
                }
            }
            feedManager.remove(id: item.id)
            workspaceSyncEngine.markExportNeeded()
            return true

        default:
            return false
        }
    }

    func retranscribeFeedItem(_ item: FeedItem) async throws {
        guard let transcriber = modelRegistry.active, transcriber.isLoaded else {
            throw TranscriberError.notLoaded
        }
        modelRegistry.retainForUse(transcriber)
        defer { modelRegistry.releaseAfterUse(transcriber) }
        guard let audioURL = feedManager.resolveAudioURL(item.audioPath) else {
            throw TranscriberError.transcriptionFailed("Audio file not found")
        }

        let lang = settingsManager.transcriptionLanguage
        await recordUnsupportedVocabularyBoostAdapterAttemptIfNeeded()
        let decodedText = try await Task.detached(priority: .userInitiated) {
            try await transcriber.transcribe(audioURL: audioURL, language: lang)
        }.value
        // No post-processing runs here, so a run the decoder emitted without
        // word boundaries is re-split now, under the delivery check.
        let newText = WordBoundaryGuard.repairedRecognizerText(
            decodedText,
            language: lang,
            knownTerms: dictionaryStore.knownWrittenForms()
        )

        guard !newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TranscriberError.transcriptionFailed("Transcription returned empty text")
        }

        // Update persistence
        switch item.kind {
        case .dictation:
            if let entry = dataStore.dictationEntry(id: item.id) {
                entry.text = newText
                entry.rawTranscript = decodedText
                entry.wordCount = newText.split(separator: " ").count
                dataStore.saveChanges()
                notifyMemorySourceUpdated(type: .dictation, id: item.id)
            }
        case .memo:
            let memoID = item.id
            _ = await dataStore.performBackgroundWrite { context in
                var descriptor = FetchDescriptor<MemoEntry>(
                    predicate: #Predicate { $0.id == memoID }
                )
                descriptor.fetchLimit = 1
                guard let memo = try? context.fetch(descriptor).first else { return }
                memo.text = newText
            }
            notifyMemorySourceUpdated(type: .memo, id: memoID)
        default:
            break
        }

        // Update feed UI
        feedManager.updateText(id: item.id, newText: newText)
    }

    // MARK: - Dictation flow

    private func beginStartPreflight(mode: DictationMode, lockRequested: Bool = false) -> UUID {
        let id = UUID()
        activeStartPreflight = PendingStartPreflight(id: id, mode: mode, lockRequested: lockRequested)
        return id
    }

    /// Ends the start check `id`, returning it only when it is still the
    /// current check and its key was not released (nor the start cancelled)
    /// meanwhile. Only this and the owning start clear the reservation.
    private func finishStartPreflight(_ id: UUID) -> PendingStartPreflight? {
        guard let preflight = activeStartPreflight, preflight.id == id else { return nil }
        activeStartPreflight = nil
        guard !preflight.releaseRequested, !preflight.cancelled else { return nil }
        return preflight
    }

    /// A start still being checked is abandoned (it never opens the mic),
    /// but keeps its reservation until its check returns. True when one was.
    @discardableResult
    func cancelStartPreflightIfPending() -> Bool {
        guard var preflight = activeStartPreflight else { return false }
        preflight.cancelled = true
        preflight.releaseRequested = true
        activeStartPreflight = preflight
        return true
    }

    /// The key was released while a `mode` start was still being checked:
    /// that start must not open the mic. True when one was.
    private func requestReleaseDuringStartPreflight(mode: DictationMode) -> Bool {
        guard var preflight = activeStartPreflight, preflight.mode == mode else { return false }
        preflight.releaseRequested = true
        activeStartPreflight = preflight
        return true
    }

    /// Hotkey sync for a start that ended after its asynchronous check. The
    /// hotkey's own start handler returned long ago, so this must not report
    /// a rejected start: that would cancel a newer press still waiting out
    /// its command-chord grace period.
    private func syncHotkeyManagerAfterPreflightAbort() {
        if isRecording || isStartingRecording {
            hotkeyManager.syncRecordingState(
                isActive: true,
                isLocked: currentCaptureUsesPersistentPresentation
            )
        } else {
            hotkeyManager.syncRecordingState(
                isActive: false,
                isLocked: false,
                isFinishing: isFinishingCapture
            )
        }
    }

    /// A start that will not open the mic after its check: drop any early
    /// microphone warm its press set up, then sync the hotkey.
    private func abortStartAfterPreflight(preflightID: UUID) async {
        // Released first, so background mic admission sees it at once.
        if activeStartPreflight?.id == preflightID {
            activeStartPreflight = nil
        }
        cancelSpeculativeTriggerOverlayIfNeeded()
        earlyMicrophoneWarmTask?.cancel()
        earlyMicrophoneWarmTask = nil
        if !settingsManager.lowLatencyMode, !isRecording, !isStartingRecording {
            audioRecorder.teardownWarmSession()
            onWarmSessionTeardownForTesting?()
        }
        syncHotkeyManagerAfterPreflightAbort()
        // The start paused nothing it keeps: give the hot mic back.
        if !isRecording, !isStartingRecording, !isFinishingCapture, !isRetryingDictation,
           !isInCommandMode, activeStartPreflight == nil {
            await resumeHotMicAfterDictation()
        }
    }

    private func syncHotkeyManagerForRejectedStart() {
        if isRecording || isStartingRecording {
            hotkeyManager.syncRecordingState(
                isActive: true,
                isLocked: currentCaptureUsesPersistentPresentation,
                startRejected: true
            )
        } else {
            hotkeyManager.syncRecordingState(
                isActive: false,
                isLocked: false,
                isFinishing: isFinishingCapture,
                startRejected: true
            )
        }
    }

    func startDictation(triggerUptime: TimeInterval? = nil) async {
        guard let reservation = reserveDictationStart(triggerUptime: triggerUptime) else { return }
        await continueDictationStartAfterPreflightReservation(
            preflightID: reservation.preflightID,
            captureRequestedUptime: reservation.captureRequestedUptime
        )
    }

    /// Starts hands-free (locked) dictation from an indicator click, or locks
    /// an active hold-mode dictation capture already in flight.
    func startHandsFreeDictationFromIndicator() async {
        if isRecording || isStartingRecording || activeStartPreflight != nil {
            await lockCurrentRecording()
            return
        }
        guard let reservation = reserveDictationStart(triggerUptime: nil, lockRequested: true) else { return }
        await continueDictationStartAfterPreflightReservation(
            preflightID: reservation.preflightID,
            captureRequestedUptime: reservation.captureRequestedUptime
        )
    }

    /// Hold-to-talk start from the hotkey. Reserves the start and returns at
    /// once: the hotkey only delivers a release, lock or memo promotion after
    /// its start handler returns, and the pending-recovery check can take a
    /// while. The rest of the start runs in `activeHotkeyStartTask`.
    private func beginHoldDictationStart(triggerUptime: TimeInterval?) {
        guard let reservation = reserveDictationStart(triggerUptime: triggerUptime) else { return }
        runHotkeyStart { appState in
            await appState.continueDictationStartAfterPreflightReservation(
                preflightID: reservation.preflightID,
                captureRequestedUptime: reservation.captureRequestedUptime
            )
        }
    }

    private func runHotkeyStart(_ body: @escaping @MainActor (AppState) async -> Void) {
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeHotkeyStartTask?.id == taskID { self.activeHotkeyStartTask = nil }
            }
            await body(self)
        }
        activeHotkeyStartTask = (taskID, task)
    }

    /// The synchronous part of a dictation start: its entry guards, then
    /// the start-check reservation. Nil when the start is rejected (already
    /// reported to the hotkey).
    private func reserveDictationStart(
        triggerUptime: TimeInterval?,
        lockRequested: Bool = false
    ) -> (preflightID: UUID, captureRequestedUptime: TimeInterval)? {
        dismissNonBlockingErrorOnTriggerPress()
        unlockOverlayForUserTrigger()
        let captureRequestedUptime = triggerUptime ?? ProcessInfo.processInfo.systemUptime
        Self.log.info("startDictation invoked. isRecording=\(self.isRecording, privacy: .public) isStarting=\(self.isStartingRecording, privacy: .public) isFinishing=\(self.isFinishingCapture, privacy: .public) modelReady=\(self.modelRegistry.activeIsReady, privacy: .public) prep=\(String(describing: self.modelRegistry.preparationState), privacy: .public) hotkeySource=\(self.hotkeyManager.lastTriggerSource, privacy: .public)")
        guard allowsLocalAudioCapture, !runawayGuard.isScreenOrSessionLocked else {
            Self.log.info("startDictation rejected — terminal lifecycle or locked screen")
            cancelSpeculativeTriggerOverlayIfNeeded()
            syncHotkeyManagerForRejectedStart()
            return nil
        }
        if isRetryingDictation {
            Self.log.info("startDictation rejected — retry in flight")
            syncHotkeyManagerForRejectedStart()
            playAudioCue(.error)
            notchCoordinator.showError("Resonant is busy — try again in a sec.", subtype: .generic)
            cancelSpeculativeTriggerOverlayIfNeeded()
            return nil
        }
        if isRecording || isStartingRecording || isFinishingCapture || activeStartPreflight != nil {
            syncHotkeyManagerForRejectedStart()
            if DictationRestartThrottlePolicy.shouldSilenceSelfCollision(
                mode: settingsManager.hotkeyMode,
                isRecording: isRecording,
                isStartingRecording: isStartingRecording || activeStartPreflight != nil,
                isFinishingCapture: isFinishingCapture
            ) {
                // A second Fn press while the previous hold capture is still
                // starting/finishing is the same fumble, not real contention —
                // absorb it silently rather than flashing a hard "busy" error that
                // would itself feed the recording<->error overlay oscillation.
                Self.log.info("startDictation absorbed hold-mode self-collision (starting=\(self.isStartingRecording, privacy: .public) finishing=\(self.isFinishingCapture, privacy: .public))")
                cancelSpeculativeTriggerOverlayIfNeeded()
                return nil
            } else {
                Self.log.info("startDictation rejected — already in flight")
                playAudioCue(.error)
                notchCoordinator.showError("Resonant is busy — try again in a sec.", subtype: .generic)
                cancelSpeculativeTriggerOverlayIfNeeded()
                return nil
            }
        }
        // Debounce rapid hold-mode re-triggers that follow an unproductive
        // capture (the fumbled-lock case): without this, each quick re-press
        // produces another too-short/silent capture and the notch flips between
        // the no-speech error and the recording strip.
        if DictationRestartThrottlePolicy.shouldSuppressUnproductiveRestart(
            mode: settingsManager.hotkeyMode,
            millisecondsSinceUnproductiveStop: millisecondsSinceUnproductiveCapture(),
            doubleTapLockEnabled: settingsManager.hotkeyDoubleTapLockEnabled
        ) {
            Self.log.info("startDictation throttled — within hold restart cooldown after unproductive capture")
            cancelSpeculativeTriggerOverlayIfNeeded()
            syncHotkeyManagerForRejectedStart()
            return nil
        }
        return (beginStartPreflight(mode: .dictation, lockRequested: lockRequested), captureRequestedUptime)
    }

    private func continueDictationStartAfterPreflightReservation(
        preflightID: UUID,
        captureRequestedUptime: TimeInterval
    ) async {
        defer {
            if activeStartPreflight?.id == preflightID { activeStartPreflight = nil }
        }
        guard !(await rejectNewCaptureForPendingRecovery()) else {
            await abortStartAfterPreflight(preflightID: preflightID)
            return
        }
        // Released, cancelled, superseded or shut down while the check ran.
        guard canAdmitCaptureAfterPreflight, !runawayGuard.isScreenOrSessionLocked, let finished = finishStartPreflight(preflightID) else {
            await abortStartAfterPreflight(preflightID: preflightID)
            return
        }
        if finished.mode == .memo {
            // The hold became a memo while the check ran.
            await beginMemoRecordingAfterPreflight(lockRequested: finished.lockRequested)
            return
        }
        // The capture belongs to whoever is signed in as it starts (after
        // the check, which can outlast an account switch).
        let captureAuthSessionID = authManager.activeSessionID
        // Capture is model-independent: while the model is merely loading we
        // record now and let stop-time wait for readiness, instead of bouncing
        // the press with an error the user can't act on.
        let modelDisposition = DictationModelReadinessPolicy.startDisposition(
            hasActiveModel: modelRegistry.active != nil,
            isLoaded: modelRegistry.activeIsReady,
            isDownloaded: modelRegistry.active?.isDownloaded ?? false,
            preparationState: modelRegistry.preparationState
        )
        guard modelDisposition != .reject else {
            await abortStartAfterPreflight(preflightID: preflightID)
            analyticsManager.capture("dictation_error", properties: [
                "stage": "start",
                "error_type": "model_not_ready",
                "model": settingsManager.selectedModelId
            ])
            showModelNotReadyForUser()
            return
        }
        if modelDisposition == .proceedAndPrepare {
            Task { try? await modelRegistry.prepareActive(source: .dictationStart) }
        }

        // Speculative warm: build the capture session on the capture queue
        // while the pre-start UI/media work runs, so record-start can promote
        // a ramped session instead of paying device-open latency — the largest
        // share of the capture-start deficit that clips first words. Sessions
        // that don't promote are torn down when the start attempt finishes.
        earlyMicrophoneWarmTask?.cancel()
        earlyMicrophoneWarmTask = nil
        let dictationRecordingOverride = startDictationRecordingOverrideForTesting
        if dictationRecordingOverride == nil {
            warmMicrophoneForImminentCapture()
        }

        // Reaching this point means the new capture was accepted. A rejected or
        // debounced hotkey press must not prematurely finalize the prior text as
        // accepted while its user may still be editing it.
        correctionFlushTask?.cancel()
        correctionFlushTask = Task { await correctionObserver.flushBeforeDictation() }

        currentMode = .dictation
        pendingDictationStopUptime = nil
        pendingDictationEffectiveEndUptime = nil
        let startAttemptID = beginRecordingStartAttempt()
        pendingStopAfterStart = false
        let initiallyLocked = hotkeyManager.isRecordingLocked || finished.lockRequested
        currentCaptureUsesPersistentPresentation = initiallyLocked
        let hotkeyAcceptedAt = Date()
        let captureAcceptedUptime = ProcessInfo.processInfo.systemUptime
        lastCaptureStartGapMs = nil
        recordingStartedAt = hotkeyAcceptedAt
        recordingStartedUptime = captureAcceptedUptime
        recordingSelectionDeliveryTarget = pasteManager.captureDeliveryTarget()
        recordingTargetApplication = recordingSelectionDeliveryTarget?.application
        recordingPreselectedText = nil
        recordingPreselectedRange = nil
        invalidateSelectionTransformFollowUps(hideCursorHint: true)
        notchCoordinator.recordingSelectionWordCount = nil
        notchTargetContextRefreshTask?.cancel()
        notchTargetContextRefreshTask = nil
        preloadedHotContextTask?.cancel()
        preloadedHotContextTask = nil
        preloadedColdContextTask?.cancel()
        preloadedColdContextTask = nil
        cancelActiveRecipientExtraction()
        resetRecordingAudioFeedback()
        notchCoordinator.setTargetContext(
            bundleId: recordingTargetApplication?.bundleIdentifier,
            windowTitle: nil,
            browserURL: nil
        )
        showCaptureStartingState(mode: .dictation, startAttemptID: startAttemptID)
        notchCoordinator.recordingLocked = initiallyLocked

        // Pause media/hot mic after notch is visible — these can be slow
        setMeetingMicMutedForDictation(true)
        if dictationRecordingOverride == nil {
            pauseMediaForRecordingIfNeeded()
        }
        if let pauseOverride = pauseHotMicForDictationStartOverrideForTesting {
            await pauseOverride()
        } else {
            await pauseHotMicForDictation()
        }
        guard recordingStartOwnership.owns(startAttemptID) else {
            setMeetingMicMutedForDictation(false)
            if !settingsManager.lowLatencyMode {
                audioRecorder.teardownWarmSession()
            }
            if !(isRecording || isStartingRecording) {
                hotkeyManager.syncRecordingState(
                    isActive: false,
                    isLocked: false,
                    isFinishing: isFinishingCapture
                )
            }
            return
        }
        refreshNotchTargetContext(for: recordingTargetApplication)
        let session = DictationSession(
            gesture: settingsManager.hotkeyMode.rawValue,
            triggerUptime: captureRequestedUptime
        )
        if currentMode == .dictation {
            dictationSession = session
            activeDictationID = session.id
            activeDictationAuthSessionID = captureAuthSessionID
        } else if currentMode == .memo {
            // Promoted to a memo while the hot mic paused: it keeps its owner.
            activeMemoAuthSessionID = captureAuthSessionID
        }

        audioRecorder.onLevelUpdate = { [weak self] level in self?.handleAudioLevel(level) }
        audioRecorder.onDeadCaptureRestart = { [weak self] recovered in
            guard let self else { return }
            self.handleDeadCaptureRestart(recovered: recovered, mode: self.currentMode)
        }
        do {
            if let dictationRecordingOverride {
                try await dictationRecordingOverride(startAttemptID)
            } else {
                try await startRecordingWithFallback(startAttemptID: startAttemptID)
            }
            // The microphone opened, so any denied-permission guidance starts over.
            microphonePermissionGuidance.reset()
            // If cancellation retired this attempt while we were awaiting,
            // don't mutate or cancel a newer capture that now owns the manager.
            guard finishRecordingStartAttempt(startAttemptID) else {
                setMeetingMicMutedForDictation(false)
                return
            }
            guard isStartingRecording else {
                setMeetingMicMutedForDictation(false)
                // This attempt still owned the start but no longer starts:
                // its owner records go with it.
                activeDictationAuthSessionID = nil
                activeMemoAuthSessionID = nil
                return
            }

            isStartingRecording = false
            isRecording = true
            let activeMode = currentMode
            if activeMode == .dictation {
                session.transition(to: .capturing)
                if let firstAudio = audioRecorder.firstRetainedAudioUptime {
                    session.recordAudio(at: firstAudio)
                }
                if !Self.isAuthSessionSuperseded(
                    startingSessionID: captureAuthSessionID,
                    currentSessionID: authManager.activeSessionID
                ),
                   settingsManager.liveFieldStreamingEnabled,
                   settingsManager.autoPasteEnabled {
                    liveFieldStreaming.beginSession(
                        dictationID: session.id,
                        targetApplication: recordingTargetApplication,
                        windowTitle: recordingSelectionDeliveryTarget?.windowTitle,
                        browserURL: recordingSelectionDeliveryTarget?.browserURL,
                        deliveryMode: settingsManager.pasteDeliveryMode,
                        pasteManager: pasteManager,
                        pinnedDisplayId: { [weak self] in self?.settingsManager.pinnedDisplayId }
                    )
                }
            }
            // Preview shares this capture's audio and loaded model resources.
            // Skip optional inference while the Mac is thermally throttling.
            startLiveTranscriptPreviewIfEligible(for: activeMode)
            recordingStartedAt = Date()
            recordingStartedUptime = ProcessInfo.processInfo.systemUptime
            // Keep the existing admission-to-running metric comparable; the
            // separate trigger metric also includes shortcut recognition delay.
            lastCaptureStartGapMs = Int(max(0, ProcessInfo.processInfo.systemUptime - captureAcceptedUptime) * 1000)
            if hotkeyManager.isRecordingLocked && !currentCaptureUsesPersistentPresentation {
                currentCaptureUsesPersistentPresentation = true
            }
            notchCoordinator.recordingLocked = currentCaptureUsesPersistentPresentation
            notchCoordinator.setState(.recording(mode: activeMode, level: 0, elapsed: 0))
            scheduleLowAudioWarning(mode: activeMode)
            armRunawayGuard(mode: activeMode)
            if activeMode == .dictation {
                analyticsManager.capture("dictation_started", properties: activeDictationAnalyticsProperties([
                    "hotkey_mode": settingsManager.hotkeyMode.rawValue,
                    "model": settingsManager.selectedModelId,
                    "trigger_key": settingsManager.hotkeyTrigger.rawValue,
                    "model_ready_at_start": modelRegistry.activeIsReady,
                    "capture_start_gap_ms": lastCaptureStartGapMs as Any,
                    "trigger_to_capture_ms": Int(max(0, ProcessInfo.processInfo.systemUptime - captureRequestedUptime) * 1000),
                    "warm_session_used": dictationManager.lastDidUseWarmSession
                ]))
            }
            let isLocked = hotkeyManager.isRecordingLocked
            if isLocked && !currentCaptureUsesPersistentPresentation {
                currentCaptureUsesPersistentPresentation = true
            }
            notchCoordinator.recordingLocked = currentCaptureUsesPersistentPresentation
            hotkeyManager.syncRecordingState(isActive: true, isLocked: currentCaptureUsesPersistentPresentation)
            onMenuBarRecordingActivityChange?(true)
            if pendingStopAfterStart {
                pendingStopAfterStart = false
                let deferredStopUptime = pendingDictationStopUptime
                let deferredEffectiveEndUptime = pendingDictationEffectiveEndUptime
                pendingDictationStopUptime = nil
                pendingDictationEffectiveEndUptime = nil
                if currentMode == .memo {
                    await endMemo()
                } else {
                    await endDictation(
                        triggerUptime: deferredStopUptime,
                        effectiveEndUptime: deferredEffectiveEndUptime
                    )
                }
            }
        } catch is CancellationError {
            guard finishRecordingStartAttempt(startAttemptID) else { return }
            if isStartingRecording {
                await cancelRecording(reason: "start_cancelled", shouldTrackCancellation: false)
            }
            return
        } catch {
            guard finishRecordingStartAttempt(startAttemptID) else { return }
            session.transition(to: .failed)
            isStartingRecording = false
            pendingStopAfterStart = false
            pendingDictationStopUptime = nil
            pendingDictationEffectiveEndUptime = nil
            liveAudioLevel = 0
            audioRecorder.onLevelUpdate = nil
            recordingStartedAt = nil
            recordingStartedUptime = nil
            recordingTargetApplication = nil
            currentCaptureUsesPersistentPresentation = false
            notchCoordinator.recordingLocked = false
            clearRecordingAudioFeedback()
            hotkeyManager.syncRecordingState(isActive: false, isLocked: false)
            preloadedHotContextTask?.cancel()
            preloadedHotContextTask = nil
            preloadedColdContextTask?.cancel()
            preloadedColdContextTask = nil
            notchTargetContextRefreshTask?.cancel()
            notchTargetContextRefreshTask = nil
            cancelActiveRecipientExtraction()
            screenContextBiasSession.begin()
            prewarmVocabularyBoostEngine()
            let startFailurePresentation = nextStartFailurePresentation(for: error)
            analyticsManager.capture("dictation_error", properties: activeDictationAnalyticsProperties([
                "stage": "start",
                "error_type": analyticsErrorType(error),
                "model": settingsManager.selectedModelId,
                "presentation": startFailurePresentation.rawValue
            ]))
            activeDictationID = nil
            activeDictationAuthSessionID = nil
            presentRecordingStartFailure(error, presentation: startFailurePresentation)
            resumeMediaAfterRecording()
            await resumeHotMicAfterDictation()
            rewarmAfterFailedRecordingStartIfNeeded()
            analyticsManager.capture("dictation_ready", properties: session.readyMetrics())
            if dictationSession === session { dictationSession = nil }
        }
    }

    private func refreshNotchTargetContext(for targetApplication: NSRunningApplication?) {
        // Reset before the new target's context resolves so a decode never
        // reads the previous dictation's screen terms.
        screenContextBiasSession.begin()
        let screenBiasGeneration = screenContextBiasSession.generation
        guard let targetApplication else { return }

        notchTargetContextRefreshTask?.cancel()
        preloadedHotContextTask?.cancel()
        preloadedColdContextTask?.cancel()
        preloadedColdContextTask = nil
        cancelActiveRecipientExtraction()

        // Preload the hot context once. The stop path awaits this same handle,
        // so the AX work happens during speech instead of after key release.
        let extractor = self.contextExtractor
        let preloadTask: Task<ContextExtractor.HotContext, Never> = Task.detached(priority: .userInitiated) {
            // No AppleScript fallback here: it can throw the "Resonant wants
            // to control Chrome" Automation sheet in the middle of the user's
            // first dictation. The ambient collector makes the same choice.
            await extractor.extractHot(from: targetApplication, allowBrowserAutomationFallback: false)
        }
        preloadedHotContextTask = preloadTask

        let processIdentifier = targetApplication.processIdentifier
        notchTargetContextRefreshTask = Task { [weak self] in
            guard let self else { return }
            let hot = await preloadTask.value
            if Task.isCancelled { return }
            guard recordingTargetApplication?.processIdentifier == processIdentifier else { return }
            guard screenContextBiasSession.bindTarget(
                fingerprint: hot.targetFingerprint,
                ifGeneration: screenBiasGeneration
            ) else {
                return
            }

            if let earlySelectedText = SelectionTransformSupport.normalizedTransformableSelectedText(hot.selectedText) {
                recordingPreselectedText = hot.selectedText
                recordingPreselectedRange = hot.selectedRange
                if settingsManager.selectionTransformEnabled && currentMode == .dictation {
                    let words = earlySelectedText.split(whereSeparator: \.isWhitespace).count
                    notchCoordinator.recordingSelectionWordCount = max(1, words)
                }
                liveFieldStreaming.downgradeToOverlayForSelectionTransform(dictationID: activeDictationID)
            }

            notchCoordinator.setTargetContext(
                bundleId: hot.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? targetApplication.bundleIdentifier
                    : hot.bundleId,
                windowTitle: hot.windowTitle,
                browserURL: hot.browserURL
            )

            // Screen names for decode biasing, published for the vocabulary
            // boost terms provider. Runs on the main actor because the
            // extractor is NSSpellChecker-backed; it happens during speech,
            // off the latency path. The stop-time packet re-extracts with
            // cold context for the cloud pass; this exists because the decode
            // cannot wait for that. AX selections are unbounded (select-all),
            // so cap what this extra pass scans — the stop-time build still
            // sees the full text.
            // The privacy toggles govern this harvest too: with context
            // metadata off or HIPAA mode on, no screen-read entity may reach
            // the decode vocabulary or personalization memory.
            guard settingsManager.contextMetadataEnabled, !settingsManager.hipaaMode else { return }

            var hotForBias = hot
            hotForBias.selectedText = String(hot.selectedText.prefix(2_000))
            let entities = ContextEntityExtractor.extract(
                surface: SurfaceClassifier.classify(hot: hot),
                hot: hotForBias
            )
            guard screenContextBiasSession.updateBase(
                entities: entities,
                ifGeneration: screenBiasGeneration
            ) else {
                return
            }
            // Screen terms usually change the engine's term fingerprint, and
            // a vocabulary rebuild reloads the CTC tokenizer from disk — pay
            // that now, during speech, instead of on the stop→paste path.
            prewarmVocabularyBoostEngine()

            guard !Task.isCancelled, isRecording, currentMode == .dictation else {
                return
            }

            // Recipient AX runs first so the optional cold pane sweep does not
            // contend on the same app's AX tree during speech.
            let targetFingerprint = hot.targetFingerprint
            let recipientTask = targetFingerprint != nil
                ? extractor.makeActiveRecipientExtractionTask(
                    from: targetApplication,
                    hot: hot,
                    knownFirstNames: contactNameStore.knownFirstNames
                )
                : nil
            let recipientTaskID = UUID()
            if let recipientTask {
                activeRecipientContextTask = (recipientTaskID, recipientTask)
            }

            let hotSnapshot = hot
            preloadedColdContextTask = Task.detached(priority: .utility) {
                if let recipientTask {
                    _ = await recipientTask.value
                }
                guard !Task.isCancelled else { return ContextExtractor.ColdContext() }
                return await extractor.extractCold(
                    from: targetApplication,
                    bundleId: hotSnapshot.bundleId,
                    windowTitle: hotSnapshot.windowTitle,
                    browserURL: hotSnapshot.browserURL
                )
            }

            guard let targetFingerprint, let recipientTask else {
                return
            }
            let recipient = await recipientTask.value
            if activeRecipientContextTask?.id == recipientTaskID {
                activeRecipientContextTask = nil
            }
            guard !Task.isCancelled,
                  recordingTargetApplication?.processIdentifier == processIdentifier,
                  let recipient else {
                return
            }

            _ = screenContextBiasSession.publishRecipient(
                recipient,
                ifGeneration: screenBiasGeneration,
                targetFingerprint: targetFingerprint
            )
        }
    }

    private func cancelActiveRecipientExtraction() {
        activeRecipientContextTask?.task.cancel()
        activeRecipientContextTask = nil
    }

    func endDictation(
        triggerUptime: TimeInterval? = nil,
        effectiveEndUptime: TimeInterval? = nil,
        suppressAutoPaste: Bool = false
    ) async {
        guard !hasPendingLifecycleCancellationForCurrentCapture else { return }
        if requestReleaseDuringStartPreflight(mode: .dictation) {
            cancelSpeculativeTriggerOverlayIfNeeded(ignoringActivePreflight: true)
            return
        }
        guard currentMode == .dictation else { return }
        if isStartingRecording {
            pendingDictationStopUptime = pendingDictationStopUptime ?? effectiveEndUptime ?? triggerUptime ?? ProcessInfo.processInfo.systemUptime
            pendingDictationEffectiveEndUptime = pendingDictationEffectiveEndUptime ?? effectiveEndUptime
            pendingStopAfterStart = true
            return
        }
        guard isRecording else { return }
        // Frozen at stop: the failure policy judges how long the key was held,
        // not how long transcription then took.
        let endTiming = Self.resolveDictationEndTiming(
            recordingStartedAt: recordingStartedAt,
            recordingStartedUptime: recordingStartedUptime,
            triggerUptime: triggerUptime,
            effectiveEndUptime: effectiveEndUptime,
            pendingStopUptime: pendingDictationStopUptime,
            pendingEffectiveEndUptime: pendingDictationEffectiveEndUptime
        )
        let pressDurationMs = endTiming.pressDurationMs
        let deliveryTarget = pasteManager.captureDeliveryTarget()
        let selectionDeliveryTarget = recordingSelectionDeliveryTarget
        recordingSelectionDeliveryTarget = nil
        let session = dictationSession
        session?.transition(to: .finalizing, uptime: endTiming.stopUptime)
        pendingDictationStopUptime = nil
        pendingDictationEffectiveEndUptime = nil
        if let firstAudio = audioRecorder.firstRetainedAudioUptime {
            session?.recordAudio(at: firstAudio)
        }
        let captureRecoveryID = activeCaptureRecoveryID
        // Audio retention is a capture-start contract. A Settings toggle while
        // speaking applies to the next capture, so crash recovery and normal
        // finalization always agree on this generation's intent.
        let shouldPersistAudio = activeCaptureShouldPersistAudio
            ?? settingsManager.saveAudioEnabled
        let keepWorkflowVisible = currentCaptureUsesPersistentPresentation || settingsManager.hotkeyMode == .toggle
        isRecording = false
        disarmRunawayGuard()
        let captureCloseDrain = runawayGuard.beginCaptureCloseDrain()
        if suppressAutoPaste {
            liveFieldStreaming.cancelSession(dictationID: activeDictationID)
        } else {
            liveFieldStreaming.markRefining(dictationID: activeDictationID)
        }
        dictationLivePreview.end()
        notchCoordinator.recordingLocked = false
        hotkeyManager.syncRecordingState(isActive: false, isLocked: false, isFinishing: true)
        isFinishingCapture = true
        let finalizationRetirement = beginCaptureFinalizationRetirement()
        dictationFinalizationCommitted = false
        onMenuBarRecordingActivityChange?(settingsManager.lowLatencyMode)
        liveAudioLevel = 0
        audioRecorder.onLevelUpdate = nil
        clearRecordingAudioFeedback()
        let waitingForModel = modelRegistry.active.map { !$0.isLoaded } ?? false
        if waitingForModel {
            notchCoordinator.setState(.processing(progress: 0.05, stage: modelWaitStageLabel()))
        } else {
            notchCoordinator.setState(.processing(progress: 0, stage: "Transcribing…"))
        }
        defer {
            captureCloseDrain.complete()
            dictationFinalizationCommitted = false
            currentCaptureUsesPersistentPresentation = false
            recordingStartedAt = nil
            recordingStartedUptime = nil
            if captureCancellationQuiescenceID == nil {
                isFinishingCapture = false
                hotkeyManager.syncRecordingState(isActive: false, isLocked: false)
                rewarmIfLowLatency()
            }
            if let session, captureCancellationQuiescenceID == nil {
                analyticsManager.capture("dictation_ready", properties: session.readyMetrics())
                if dictationSession === session { dictationSession = nil }
            }
            completeCaptureFinalizationRetirement(finalizationRetirement)
        }
        // The account this capture was recorded under, frozen before any await.
        let captureAuthSessionID = activeDictationAuthSessionID
        // Scopes the post-decode screen-term clear to THIS capture: a next
        // dictation can legally start while this stop is still awaiting, and
        // its freshly captured terms must survive.
        let screenBiasGeneration = screenContextBiasSession.generation
        do {
            let activeRecipientContext = screenContextBiasSession
                .snapshotAndSealRecipient(ifGeneration: screenBiasGeneration)
            let preselected = recordingPreselectedText
            let preselectedRange = recordingPreselectedRange
            recordingPreselectedText = nil
            recordingPreselectedRange = nil
            let latencyLogger = DictationLatencyLogger(
                targetBundleId: recordingTargetApplication?.bundleIdentifier,
                session: session
            )
            activeLatencyLogger = latencyLogger
            let preloadHandle = preloadedHotContextTask
            preloadedHotContextTask = nil
            let preloadColdHandle = preloadedColdContextTask
            preloadedColdContextTask = nil
            // A late-resolving refresh must not repopulate screen terms after
            // the post-decode clear below.
            cancelActiveRecipientExtraction()
            notchTargetContextRefreshTask?.cancel()
            notchTargetContextRefreshTask = nil
            let dictationID = activeDictationID
            await recordUnsupportedVocabularyBoostAdapterAttemptIfNeeded()
            let result = try await dictationManager.stopAndTranscribe(
                targetApplication: recordingTargetApplication,
                preloadedHotContext: preloadHandle,
                preloadedColdContext: preloadColdHandle,
                activeRecipientContext: activeRecipientContext,
                fallbackSelectedText: suppressAutoPaste ? nil : preselected,
                fallbackSelectedRange: suppressAutoPaste ? nil : preselectedRange,
                latencyLogger: latencyLogger,
                onCaptureStopped: { [weak self] in
                    captureCloseDrain.complete()
                    guard let self else { return }
                    if !endTiming.deferStopCue {
                        self.playAudioCue(.stop)
                    }
                    self.resumeMediaAfterRecording()
                    self.refreshMeetingDetectionAfterLocalCaptureIfNeeded()
                },
                onModelWaitBegan: { [weak self] in
                    guard let self,
                          !self.isRecording,
                          !self.isStartingRecording,
                          (dictationID == nil || self.activeDictationID == dictationID) else { return }
                    self.notchCoordinator.setState(
                        .processing(progress: 0.05, stage: self.modelWaitStageLabel())
                    )
                    self.beginModelWaitStatusObservation()
                },
                onModelWaitEnded: { [weak self] in
                    guard let self,
                          !self.isRecording,
                          !self.isStartingRecording,
                          (dictationID == nil || self.activeDictationID == dictationID) else { return }
                    self.endModelWaitStatusObservation()
                    self.notchCoordinator.setState(
                        .processing(progress: 0.15, stage: "Transcribing…")
                    )
                },
                effectiveEndUptime: endTiming.effectiveEndUptime,
                effectiveDuration: endTiming.effectiveDuration
            )
            // The decode (and its vocabulary rescore) is done: this capture's
            // screen terms must not leak into later decodes — command mode,
            // retries, and feed re-transcription share the same boost engine.
            if screenContextBiasSession.end(ifGeneration: screenBiasGeneration) {
                prewarmVocabularyBoostEngine()
            }
            if Self.isAuthSessionSuperseded(
                startingSessionID: captureAuthSessionID,
                currentSessionID: authManager.activeSessionID
            ) {
                // Its account signed out (or another signed in) while it was
                // transcribed: drop it quietly, with no cue, notice or delivery.
                liveFieldStreaming.cancelSession(dictationID: dictationID)
                session?.transition(to: .cancelled)
                result.coldContextTask?.cancel()
                cleanupTemporaryRecording(at: result.recordingURL)
                await clearOwnedActiveCapture(id: captureRecoveryID)
                _ = activeLatencyLogger?.finish(outcome: "cancelled")
                activeLatencyLogger = nil
                recordingTargetApplication = nil
                if dictationID == nil || activeDictationID == dictationID {
                    activeDictationID = nil
                    activeDictationAuthSessionID = nil
                }
                if case .processing = notchCoordinator.state {
                    notchCoordinator.setState(.idle)
                }
                await resumeHotMicAfterDictation()
                return
            }
            if endTiming.deferStopCue && (dictationID == nil || activeDictationID == dictationID) {
                playAudioCue(.stop)
            }
            let resultTaskID = UUID()
            let resultTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.handleResult(
                    result,
                    mode: .dictation,
                    keepWorkflowVisible: keepWorkflowVisible,
                    dictationID: dictationID,
                    captureRecoveryID: captureRecoveryID,
                    shouldPersistAudio: shouldPersistAudio,
                    startingAuthSessionID: captureAuthSessionID,
                    deliveryTarget: deliveryTarget,
                    selectionDeliveryTarget: suppressAutoPaste ? nil : selectionDeliveryTarget,
                    suppressAutoPaste: suppressAutoPaste
                )
            }
            activeCaptureResultTask = ActiveCaptureResultTaskHandle(
                id: resultTaskID,
                task: resultTask,
                authSessionGuard: .requireSession(captureAuthSessionID)
            )
            await resultTask.value
            if activeCaptureResultTask?.id == resultTaskID {
                activeCaptureResultTask = nil
            }
            presentCaptureDropoutNoticeIfNeeded()
        } catch is CancellationError {
            endModelWaitStatusObservation()
            liveFieldStreaming.cancelSession(dictationID: activeDictationID)
            session?.transition(to: .cancelled)
            if screenContextBiasSession.end(ifGeneration: screenBiasGeneration) {
                prewarmVocabularyBoostEngine()
            }
            noteUnproductiveCaptureEnded()
            await clearOwnedActiveCapture(id: captureRecoveryID)
            _ = activeLatencyLogger?.finish(outcome: "cancelled")
            activeLatencyLogger = nil
            resumeMediaAfterRecording()
            recordingTargetApplication = nil
            notchCoordinator.setState(.idle)
            activeDictationID = nil
            activeDictationAuthSessionID = nil
        } catch {
            endModelWaitStatusObservation()
            liveFieldStreaming.cancelSession(dictationID: activeDictationID)
            session?.transition(to: .failed)
            if screenContextBiasSession.end(ifGeneration: screenBiasGeneration) {
                prewarmVocabularyBoostEngine()
            }
            if dictationManager.lastFailureDiscardedRecording {
                await clearOwnedActiveCapture(id: captureRecoveryID)
            }
            resumeMediaAfterRecording()
            let failedCaptureTargetBundleId = recordingTargetApplication?.bundleIdentifier
            recordingTargetApplication = nil
            if Self.isAuthSessionSuperseded(
                startingSessionID: captureAuthSessionID,
                currentSessionID: authManager.activeSessionID
            ) {
                noteUnproductiveCaptureEnded()
                // The failure belongs to an account that is gone: no retry,
                // analytics, Sentry report, cue or error for the new one.
                _ = activeLatencyLogger?.finish(outcome: "cancelled")
                activeLatencyLogger = nil
                if let failedStash = dictationManager.lastFailedRecordingStash {
                    cleanupTemporaryRecording(at: failedStash.url)
                }
                await clearOwnedActiveCapture(id: captureRecoveryID)
                retryableDictationCapture = nil
                activeDictationID = nil
                activeDictationAuthSessionID = nil
                notchCoordinator.setState(.idle)
                await resumeHotMicAfterDictation()
                return
            }
            let captureDiagnostics = dictationManager.lastCaptureDiagnostics
            let durationMs = pressDurationMs
            let disposition = DictationCaptureFailurePolicy.disposition(
                for: error,
                wallClockDurationMs: durationMs,
                captureDiagnostics: captureDiagnostics,
                silenceDiagnostics: dictationManager.lastSilenceDiagnostics
            )
            _ = activeLatencyLogger?.finish(
                outcome: disposition == .silentCancel ? "aborted" : "failure"
            )
            activeLatencyLogger = nil

            // Presentable failures with surviving audio become retryable: the
            // words are on disk, so the error strip offers one-tap Retry
            // instead of asking the user to say everything again.
            if DictationCaptureFailurePolicy.shouldPresentCaptureFailure(disposition),
               let failedStash = dictationManager.lastFailedRecordingStash,
               failedStash.fileStillExists {
                retryableDictationCapture = RetryableDictationCapture(
                    url: failedStash.url,
                    duration: failedStash.duration,
                    captureRecoveryID: captureRecoveryID,
                    shouldPersistAudio: shouldPersistAudio,
                    targetBundleId: failedCaptureTargetBundleId,
                    authSessionID: captureAuthSessionID,
                    suppressAutoPaste: suppressAutoPaste
                )
            } else {
                retryableDictationCapture = nil
            }

            if !DictationCaptureFailurePolicy.shouldPresentCaptureFailure(disposition) {
                if Self.shouldNoteUnproductiveCaptureEnded(
                    effectiveEndUptime: endTiming.effectiveEndUptime,
                    disposition: disposition,
                    suppressPresentation: false
                ) {
                    noteUnproductiveCaptureEnded()
                }
                // Silent cancel — false start or accidental tap.
                var properties: [String: Any] = [
                    "duration_ms": durationMs as Any,
                    "error_type": analyticsErrorType(error),
                    "model": settingsManager.selectedModelId
                ]
                appendCaptureDiagnostics(
                    captureDiagnostics,
                    wallClockDurationMs: durationMs,
                    to: &properties
                )
                analyticsManager.capture("dictation_silent_cancel", properties: activeDictationAnalyticsProperties(properties))
                notchCoordinator.setState(.idle)
            } else if disposition == .userActionRequired {
                if Self.shouldNoteUnproductiveCaptureEnded(
                    effectiveEndUptime: endTiming.effectiveEndUptime,
                    disposition: disposition,
                    suppressPresentation: false
                ) {
                    noteUnproductiveCaptureEnded()
                }
                // Hard error — user needs to fix something.
                var properties: [String: Any] = [
                    "stage": "transcribe",
                    "error_type": analyticsErrorType(error),
                    "model": settingsManager.selectedModelId,
                    "duration_ms": durationMs as Any
                ]
                appendCaptureDiagnostics(
                    captureDiagnostics,
                    wallClockDurationMs: durationMs,
                    to: &properties
                )
                analyticsManager.capture("dictation_error", properties: activeDictationAnalyticsProperties(properties))
                SentryManager.shared.captureException(error, context: ["source": "AppState.endDictation"])
                playAudioCue(.error)
                notchCoordinator.showError(
                    transcriptionFailureMessage(for: error, mode: .dictation),
                    subtype: transcriptionFailureSubtype(for: error)
                )
            } else {
                // Soft audio issue — visible guidance, but no error sound.
                // The 700 ms tap profile was measured before pre-roll lengthened
                // captures by the press-to-file-start gap; judge the same span.
                let suppressPresentation = Self.isLikelyAccidentalTap(
                    error: error,
                    capturedDurationMs: Self.effectiveCapturedDurationMs(
                        captureDiagnostics: captureDiagnostics,
                        preRollRecoveredMilliseconds: audioRecorder.lastPreRollRecoveredMilliseconds,
                        pressDurationMs: durationMs,
                        effectiveEndUptime: endTiming.effectiveEndUptime
                    ),
                    peakDb: dictationManager.lastSilenceDiagnostics?.peakDb,
                    pressDurationMs: durationMs,
                    effectiveEndUptime: endTiming.effectiveEndUptime,
                    doubleTapLockEnabled: settingsManager.hotkeyDoubleTapLockEnabled,
                    voicedDurationSeconds: dictationManager.lastSilenceDiagnostics?.voicedDurationSeconds
                )
                if Self.shouldNoteUnproductiveCaptureEnded(
                    effectiveEndUptime: endTiming.effectiveEndUptime,
                    disposition: disposition,
                    suppressPresentation: suppressPresentation
                ) {
                    noteUnproductiveCaptureEnded()
                }
                // A long recording that stayed at the noise floor is a mic
                // that delivered nothing: name the device and point at the
                // picker instead of reporting a recognition failure.
                let isSilentMicrophone: Bool
                if case .intact = dictationManager.lastCaptureIntegrity {
                    isSilentMicrophone = DictationSilentMicrophonePolicy.isSilentMicrophone(
                        error: error,
                        wallClockDurationMs: durationMs,
                        silenceDiagnostics: dictationManager.lastSilenceDiagnostics
                    )
                } else {
                    isSilentMicrophone = false
                }
                var properties: [String: Any] = [
                    "model": settingsManager.selectedModelId,
                    "error_type": analyticsErrorType(error),
                    "duration_ms": durationMs as Any,
                    "presentation_suppressed": suppressPresentation,
                    "silent_microphone": isSilentMicrophone
                ]
                appendCaptureDiagnostics(
                    captureDiagnostics,
                    wallClockDurationMs: durationMs,
                    to: &properties
                )
                analyticsManager.capture("dictation_audio_unrecognized", properties: activeDictationAnalyticsProperties(properties))
                if suppressPresentation {
                    notchCoordinator.setState(.idle)
                } else if isSilentMicrophone {
                    // The microphone subtype offers the picker, not Retry:
                    // replaying silence cannot produce text.
                    notchCoordinator.showError(
                        DictationMicrophoneGuidance.silentMicrophoneMessage(
                            deviceName: audioRecorder.lastCaptureDeviceName ?? activeMicrophoneName()
                        ),
                        subtype: .microphone
                    )
                } else {
                    let presentation = softAudioFailurePresentation(for: error)
                    notchCoordinator.showError(presentation.message, subtype: presentation.subtype)
                }
            }
            activeDictationID = nil
            activeDictationAuthSessionID = nil
        }
        await resumeHotMicAfterDictation()
    }

    // MARK: - Retry failed dictation

    struct RetryableDictationCapture {
        let url: URL
        let duration: TimeInterval
        let captureRecoveryID: UUID?
        let shouldPersistAudio: Bool
        let targetBundleId: String?
        /// The signed-in session it was recorded under; retried only for it.
        var authSessionID: UUID? = nil
        /// Preserves history-only runaway auto-stop delivery when retried later.
        var suppressAutoPaste: Bool = false
    }

    private struct RetryableCaptureSupersession {
        let capture: RetryableDictationCapture
        let markerSnapshot: RecoveryStore.ActiveCaptureMarkerSnapshot?
    }

    private struct RetryableCaptureSupersessionError: LocalizedError {
        var errorDescription: String? {
            "Could not safely replace the previous recording"
        }
    }

    var canRetryLastFailedDictation: Bool {
        guard let capture = retryableDictationCapture else { return false }
        guard !Self.isAuthSessionSuperseded(
            startingSessionID: capture.authSessionID,
            currentSessionID: authManager.activeSessionID
        ) else { return false }
        guard !isClearingWorkspace,
              !isRecording,
              !isStartingRecording,
              !isFinishingCapture,
              !isRetryingDictation,
              !isInCommandMode,
              activeStartPreflight == nil else {
            return false
        }
        return FileManager.default.fileExists(atPath: capture.url.path)
    }

    /// Re-runs transcription on the last failed dictation's saved audio. The
    /// notch "Retry" action lands here; delivery then follows the normal
    /// result path (paste/copy/persist) against the current frontmost app.
    private func modelWaitStageLabel() -> String {
        let cleanName = DictationModelDownloadGuidance.cleanModelName(modelRegistry.active?.displayName)
        return cleanName.map { "Preparing \($0)…" } ?? "Preparing model…"
    }

    func retryLastFailedDictation() async {
        // Nothing else may own the capture pipeline, including a start still
        // in its check (which may admit a capture that supersedes this clip).
        guard !isClearingWorkspace, !isRecording, !isStartingRecording, !isFinishingCapture,
              !isRetryingDictation, !isInCommandMode, activeStartPreflight == nil else { return }
        // A failed capture of an account that is gone is never retried.
        if let stale = retryableDictationCapture,
           Self.isAuthSessionSuperseded(startingSessionID: stale.authSessionID, currentSessionID: authManager.activeSessionID) {
            retryableDictationCapture = nil
            cleanupTemporaryRecording(at: stale.url)
            await clearOwnedActiveCapture(id: stale.captureRecoveryID)
            return
        }
        guard canRetryLastFailedDictation, let capture = retryableDictationCapture else { return }
        isRetryingDictation = true
        isFinishingCapture = true
        currentMode = .dictation
        dictationFinalizationCommitted = false
        let finalizationRetirement = beginCaptureFinalizationRetirement()
        defer {
            dictationFinalizationCommitted = false
            isRetryingDictation = false
            if captureCancellationQuiescenceID == nil {
                isFinishingCapture = false
            }
            completeCaptureFinalizationRetirement(finalizationRetirement)
        }

        let resultTaskID = UUID()
        let resultTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performRetryLastFailedDictation(capture)
        }
        activeCaptureResultTask = ActiveCaptureResultTaskHandle(
            id: resultTaskID,
            task: resultTask,
            authSessionGuard: .requireSession(capture.authSessionID)
        )
        await withTaskCancellationHandler {
            await resultTask.value
        } onCancel: {
            resultTask.cancel()
        }
        if activeCaptureResultTask?.id == resultTaskID {
            activeCaptureResultTask = nil
        }
    }

    private func performRetryLastFailedDictation(_ capture: RetryableDictationCapture) async {
        let deliveryTarget = pasteManager.captureDeliveryTarget()
        analyticsManager.capture("dictation_retry_started", properties: [
            "model": settingsManager.selectedModelId,
            "duration_ms": Int(capture.duration * 1000)
        ])
        invalidateSelectionTransformFollowUps(hideCursorHint: true)
        notchCoordinator.setState(.processing(progress: 0.05, stage: "Retrying…"))
        let latencyLogger = DictationLatencyLogger(targetBundleId: capture.targetBundleId)
        activeLatencyLogger = latencyLogger

        do {
            await recordUnsupportedVocabularyBoostAdapterAttemptIfNeeded()
            let result = try await dictationManager.retryTranscribeRecordedClip(
                at: capture.url,
                duration: capture.duration,
                targetApplication: activeTargetApplication(),
                latencyLogger: latencyLogger,
                onModelWaitBegan: { [weak self] in
                    guard let self else { return }
                    self.notchCoordinator.setState(
                        .processing(progress: 0.05, stage: self.modelWaitStageLabel())
                    )
                    self.beginModelWaitStatusObservation()
                },
                onModelWaitEnded: { [weak self] in
                    guard let self, !self.isRecording, !self.isStartingRecording else { return }
                    self.endModelWaitStatusObservation()
                    self.notchCoordinator.setState(
                        .processing(progress: 0.15, stage: "Transcribing…")
                    )
                }
            )
            retryableDictationCapture = nil
            if Self.isAuthSessionSuperseded(
                startingSessionID: capture.authSessionID,
                currentSessionID: authManager.activeSessionID
            ) {
                // Its account is gone: drop the retried words quietly.
                result.coldContextTask?.cancel()
                cleanupTemporaryRecording(at: result.recordingURL)
                await clearOwnedActiveCapture(id: capture.captureRecoveryID)
                _ = activeLatencyLogger?.finish(outcome: "cancelled")
                activeLatencyLogger = nil
                notchCoordinator.setState(.idle)
                return
            }
            analyticsManager.capture("dictation_retry_succeeded", properties: [
                "model": settingsManager.selectedModelId
            ])
            await handleResult(
                result,
                mode: .dictation,
                keepWorkflowVisible: true,
                dictationID: nil,
                captureRecoveryID: capture.captureRecoveryID,
                shouldPersistAudio: capture.shouldPersistAudio,
                startingAuthSessionID: capture.authSessionID,
                deliveryTarget: deliveryTarget,
                suppressAutoPaste: capture.suppressAutoPaste
            )
        } catch is CancellationError {
            endModelWaitStatusObservation()
            _ = activeLatencyLogger?.finish(outcome: "cancelled")
            activeLatencyLogger = nil
            notchCoordinator.setState(.idle)
        } catch {
            endModelWaitStatusObservation()
            if Self.isAuthSessionSuperseded(
                startingSessionID: capture.authSessionID,
                currentSessionID: authManager.activeSessionID
            ) {
                // Failed after its account left: nothing to report or retry.
                _ = activeLatencyLogger?.finish(outcome: "cancelled")
                activeLatencyLogger = nil
                retryableDictationCapture = nil
                cleanupTemporaryRecording(at: capture.url)
                await clearOwnedActiveCapture(id: capture.captureRecoveryID)
                notchCoordinator.setState(.idle)
                return
            }
            _ = activeLatencyLogger?.finish(outcome: "failure")
            activeLatencyLogger = nil
            analyticsManager.capture("dictation_retry_failed", properties: [
                "model": settingsManager.selectedModelId,
                "error_type": analyticsErrorType(error)
            ])
            // Keep the stash while the clip survives so the user can retry
            // again (e.g. after switching models) — otherwise fall back to
            // the plain failure presentation.
            if let remaining = retryableDictationCapture,
               !FileManager.default.fileExists(atPath: remaining.url.path) {
                retryableDictationCapture = nil
            }
            playAudioCue(.error)
            notchCoordinator.showError(
                transcriptionFailureMessage(for: error, mode: .dictation),
                subtype: transcriptionFailureSubtype(for: error)
            )
        }
    }

    private func isLiveTranscriptPreviewEnabled(for mode: DictationMode) -> Bool {
        switch mode {
        case .dictation:
            return settingsManager.liveTranscriptPreviewEnabled
        case .memo:
            return settingsManager.memoLiveTranscriptPreviewEnabled
        case .command:
            return false
        }
    }

    private func startLiveTranscriptPreviewIfEligible(for mode: DictationMode) {
        let enabledForMode = isLiveTranscriptPreviewEnabled(for: mode)
            || (mode == .dictation && liveFieldStreaming.isActive(for: activeDictationID))
        guard enabledForMode,
              SystemLoadMonitor.shared.level.allowsLiveTranscriptPreview,
              let buffer = audioRecorder.previewAudioBuffer,
              let adapter = modelRegistry.active as? any LivePreviewCapableTranscriber,
              adapter.isLoaded,
              adapter.supportsLivePreview,
              let decode = adapter.makePreviewDecoder(language: settingsManager.transcriptionLanguage)
        else { return }
        dictationLivePreview.begin(buffer: buffer, decode: decode)
    }

    func promoteActiveDictationToMemo() async -> Bool {
        guard !runawayGuard.isScreenOrSessionLocked,
              !hasPendingLifecycleCancellationForCurrentCapture,
              !isSystemSleeping,
              !isShuttingDown else {
            return false
        }
        if var preflight = activeStartPreflight, preflight.mode == .dictation,
           !preflight.releaseRequested, !preflight.cancelled {
            // Still in its start check: it opens the mic as a memo.
            preflight.mode = .memo
            activeStartPreflight = preflight
            return true
        }
        guard currentMode == .dictation, isStartingRecording || isRecording else {
            return false
        }
        Self.log.info("Promoting active dictation capture to memo (starting=\(self.isStartingRecording, privacy: .public) recording=\(self.isRecording, privacy: .public))")
        liveFieldStreaming.cancelSession(dictationID: activeDictationID)
        disarmRunawayGuard()
        currentMode = .memo
        dictationSession = nil
        activeDictationID = nil
        // The capture keeps its owner as it becomes a memo.
        activeMemoAuthSessionID = activeDictationAuthSessionID
        activeDictationAuthSessionID = nil
        pendingDictationStopUptime = nil
        pendingDictationEffectiveEndUptime = nil

        if isRecording {
            notchCoordinator.setState(.recording(mode: .memo, level: notchCoordinator.audioLevel, elapsed: recordingElapsed))
            if settingsManager.memoLiveTranscriptPreviewEnabled {
                startLiveTranscriptPreviewIfEligible(for: .memo)
            } else {
                dictationLivePreview.end()
                notchCoordinator.recordingLiveText = nil
            }
        } else if isStartingRecording {
            if case .recording = notchCoordinator.state {
                notchCoordinator.setState(.recording(mode: .memo, level: 0, elapsed: 0))
            }
        }
        if let recoveryID = activeCaptureRecoveryID {
            _ = await recoveryStore.updateActiveCaptureKind(id: recoveryID, kind: .memo)
        }
        return true
    }

    func startHandsFreeMemoFromUI() async {
        guard let preflightID = reserveMemoStart(lockRequested: true) else { return }
        await continueMemoStartAfterPreflightReservation(preflightID: preflightID)
    }

    func startMemo() async {
        guard let preflightID = reserveMemoStart() else { return }
        await continueMemoStartAfterPreflightReservation(preflightID: preflightID)
    }

    /// Memo hold from the hotkey: reserves the start and returns at once,
    /// like `beginHoldDictationStart`.
    private func beginHoldMemoStart() {
        guard let preflightID = reserveMemoStart() else { return }
        runHotkeyStart { appState in
            await appState.continueMemoStartAfterPreflightReservation(preflightID: preflightID)
        }
    }

    private func reserveMemoStart(lockRequested: Bool = false) -> UUID? {
        dismissNonBlockingErrorOnTriggerPress()
        unlockOverlayForUserTrigger()
        Self.log.info("startMemo invoked. isRecording=\(self.isRecording, privacy: .public) isStarting=\(self.isStartingRecording, privacy: .public) isFinishing=\(self.isFinishingCapture, privacy: .public) hotkeySource=\(self.hotkeyManager.lastTriggerSource, privacy: .public)")
        guard allowsLocalAudioCapture, !runawayGuard.isScreenOrSessionLocked else {
            Self.log.info("startMemo rejected — terminal lifecycle or locked screen")
            cancelSpeculativeTriggerOverlayIfNeeded()
            syncHotkeyManagerForRejectedStart()
            return nil
        }
        if isRecording || isStartingRecording || isFinishingCapture || isRetryingDictation
            || activeStartPreflight != nil {
            Self.log.info("startMemo rejected — already in flight")
            syncHotkeyManagerForRejectedStart()
            playAudioCue(.error)
            notchCoordinator.showError("Resonant is busy — try again in a sec.", subtype: .generic)
            cancelSpeculativeTriggerOverlayIfNeeded()
            return nil
        }
        return beginStartPreflight(mode: .memo, lockRequested: lockRequested)
    }

    private func continueMemoStartAfterPreflightReservation(preflightID: UUID) async {
        defer {
            if activeStartPreflight?.id == preflightID { activeStartPreflight = nil }
        }
        guard !(await rejectNewCaptureForPendingRecovery()) else {
            await abortStartAfterPreflight(preflightID: preflightID)
            return
        }
        // Released, cancelled, superseded or shut down while the check ran.
        guard canAdmitCaptureAfterPreflight, !runawayGuard.isScreenOrSessionLocked, let finished = finishStartPreflight(preflightID) else {
            await abortStartAfterPreflight(preflightID: preflightID)
            return
        }
        await beginMemoRecordingAfterPreflight(lockRequested: finished.lockRequested)
    }

    /// Opens the mic for a memo once its start check passed (a memo start,
    /// or a dictation hold promoted to a memo during the check).
    private func beginMemoRecordingAfterPreflight(lockRequested: Bool) async {
        // The key-down's speculative warm hands over to this start.
        earlyMicrophoneWarmTask?.cancel()
        earlyMicrophoneWarmTask = nil
        let startRecordingOverride = startMemoRecordingOverrideForTesting
        // Speculative warm — same first-words rationale as startDictation().
        if startRecordingOverride == nil {
            warmMicrophoneForImminentCapture()
        }
        recordingPreselectedText = nil
        recordingPreselectedRange = nil
        notchTargetContextRefreshTask?.cancel()
        notchTargetContextRefreshTask = nil
        preloadedHotContextTask?.cancel()
        preloadedHotContextTask = nil
        preloadedColdContextTask?.cancel()
        preloadedColdContextTask = nil
        cancelActiveRecipientExtraction()

        currentMode = .memo
        // The memo belongs to whoever is signed in as it starts. It becomes
        // the active memo's owner only once this attempt still owns the start,
        // so a superseded attempt never touches a newer memo's owner.
        let captureMemoAuthSessionID = authManager.activeSessionID
        let startAttemptID = beginRecordingStartAttempt()
        pendingStopAfterStart = false
        currentCaptureUsesPersistentPresentation = lockRequested
        recordingStartedAt = Date()
        recordingTargetApplication = activeTargetApplication()
        notchCoordinator.recordingLocked = lockRequested
        resetRecordingAudioFeedback()
        notchCoordinator.setTargetContext(
            bundleId: recordingTargetApplication?.bundleIdentifier,
            windowTitle: nil,
            browserURL: nil
        )
        showCaptureStartingState(mode: .memo, startAttemptID: startAttemptID)

        // Pause media/hot mic after notch is visible — these can be slow
        setMeetingMicMutedForDictation(true)
        if startRecordingOverride == nil {
            pauseMediaForRecordingIfNeeded()
        }
        if let pauseOverride = pauseHotMicForMemoStartOverrideForTesting {
            await pauseOverride()
        } else {
            await pauseHotMicForDictation()
        }
        guard recordingStartOwnership.owns(startAttemptID),
              !runawayGuard.isScreenOrSessionLocked else {
            setMeetingMicMutedForDictation(false)
            if !settingsManager.lowLatencyMode {
                audioRecorder.teardownWarmSession()
            }
            return
        }
        activeMemoAuthSessionID = captureMemoAuthSessionID
        refreshNotchTargetContext(for: recordingTargetApplication)

        audioRecorder.onLevelUpdate = { [weak self] level in self?.handleAudioLevel(level) }
        audioRecorder.onDeadCaptureRestart = { [weak self] recovered in
            self?.handleDeadCaptureRestart(recovered: recovered, mode: .memo)
        }
        do {
            if let startRecordingOverride {
                try await startRecordingOverride(startAttemptID)
            } else {
                try await startRecordingWithFallback(startAttemptID: startAttemptID)
            }
            // The microphone opened, so any denied-permission guidance starts over.
            microphonePermissionGuidance.reset()
            guard finishRecordingStartAttempt(startAttemptID) else {
                setMeetingMicMutedForDictation(false)
                return
            }
            guard isStartingRecording else {
                setMeetingMicMutedForDictation(false)
                activeMemoAuthSessionID = nil
                return
            }

            isStartingRecording = false
            isRecording = true
            startLiveTranscriptPreviewIfEligible(for: .memo)
            recordingStartedAt = Date()
            notchCoordinator.setState(.recording(mode: .memo, level: 0, elapsed: 0))
            scheduleLowAudioWarning(mode: .memo)
            let isLocked = hotkeyManager.isRecordingLocked || lockRequested
            if isLocked && !currentCaptureUsesPersistentPresentation {
                currentCaptureUsesPersistentPresentation = true
                notchCoordinator.recordingLocked = true
            }
            hotkeyManager.syncRecordingState(isActive: true, isLocked: currentCaptureUsesPersistentPresentation)
            onMenuBarRecordingActivityChange?(true)
            if pendingStopAfterStart {
                pendingStopAfterStart = false
                await endMemo()
            }
        } catch is CancellationError {
            guard finishRecordingStartAttempt(startAttemptID) else { return }
            activeMemoAuthSessionID = nil
            if isStartingRecording {
                await cancelRecording(reason: "start_cancelled", shouldTrackCancellation: false)
            }
            return
        } catch {
            guard finishRecordingStartAttempt(startAttemptID) else { return }
            activeMemoAuthSessionID = nil
            isStartingRecording = false
            pendingStopAfterStart = false
            liveAudioLevel = 0
            audioRecorder.onLevelUpdate = nil
            recordingStartedAt = nil
            recordingTargetApplication = nil
            currentCaptureUsesPersistentPresentation = false
            notchCoordinator.recordingLocked = false
            clearRecordingAudioFeedback()
            hotkeyManager.syncRecordingState(isActive: false, isLocked: false)
            preloadedHotContextTask?.cancel()
            preloadedHotContextTask = nil
            preloadedColdContextTask?.cancel()
            preloadedColdContextTask = nil
            notchTargetContextRefreshTask?.cancel()
            notchTargetContextRefreshTask = nil
            cancelActiveRecipientExtraction()
            screenContextBiasSession.begin()
            prewarmVocabularyBoostEngine()
            presentRecordingStartFailure(error, presentation: nextStartFailurePresentation(for: error))
            resumeMediaAfterRecording()
            await resumeHotMicAfterDictation()
            rewarmAfterFailedRecordingStartIfNeeded()
        }
    }

    func endMemo() async {
        guard !hasPendingLifecycleCancellationForCurrentCapture else { return }
        if requestReleaseDuringStartPreflight(mode: .memo) {
            cancelSpeculativeTriggerOverlayIfNeeded(ignoringActivePreflight: true)
            return
        }
        guard currentMode == .memo else { return }
        if isStartingRecording {
            pendingStopAfterStart = true
            return
        }
        guard isRecording else { return }
        let pressDurationMs = currentCaptureDurationMs()
        let captureRecoveryID = activeCaptureRecoveryID
        let shouldPersistAudio = activeCaptureShouldPersistAudio
            ?? settingsManager.saveAudioEnabled
        let keepWorkflowVisible = currentCaptureUsesPersistentPresentation
        let startingAuthSessionID = activeMemoAuthSessionID
        activeMemoAuthSessionID = nil
        isRecording = false
        disarmRunawayGuard()
        let captureCloseDrain = runawayGuard.beginCaptureCloseDrain()
        dictationSession = nil
        liveFieldStreaming.cancelSession(dictationID: nil)
        activeDictationID = nil
        activeDictationAuthSessionID = nil
        dictationLivePreview.end()
        notchCoordinator.recordingLocked = false
        hotkeyManager.syncRecordingState(isActive: false, isLocked: false, isFinishing: true)
        isFinishingCapture = true
        let finalizationRetirement = beginCaptureFinalizationRetirement()
        memoFinalizationCommitted = false
        onMenuBarRecordingActivityChange?(settingsManager.lowLatencyMode)
        liveAudioLevel = 0
        audioRecorder.onLevelUpdate = nil
        clearRecordingAudioFeedback()
        let waitingForModel = modelRegistry.active.map { !$0.isLoaded } ?? false
        if waitingForModel {
            notchCoordinator.setState(.processing(progress: 0.05, stage: modelWaitStageLabel()))
        } else {
            notchCoordinator.setState(.processing(progress: 0, stage: "Saving memo…"))
        }
        defer {
            captureCloseDrain.complete()
            memoFinalizationCommitted = false
            currentCaptureUsesPersistentPresentation = false
            recordingStartedAt = nil
            recordingStartedUptime = nil
            if captureCancellationQuiescenceID == nil {
                isFinishingCapture = false
                hotkeyManager.syncRecordingState(isActive: false, isLocked: false)
                rewarmIfLowLatency()
            }
            completeCaptureFinalizationRetirement(finalizationRetirement)
        }
        let screenBiasGeneration = screenContextBiasSession.generation
        do {
            _ = screenContextBiasSession.snapshotAndSealRecipient(
                ifGeneration: screenBiasGeneration
            )
            let preloadHandle = preloadedHotContextTask
            preloadedHotContextTask = nil
            preloadedColdContextTask?.cancel()
            preloadedColdContextTask = nil
            cancelActiveRecipientExtraction()
            notchTargetContextRefreshTask?.cancel()
            notchTargetContextRefreshTask = nil
            await recordUnsupportedVocabularyBoostAdapterAttemptIfNeeded()
            let result = try await dictationManager.stopAndTranscribe(
                targetApplication: recordingTargetApplication,
                preloadedHotContext: preloadHandle,
                extractColdContext: false,
                onCaptureStopped: { [weak self] in
                    captureCloseDrain.complete()
                    guard let self else { return }
                    self.playAudioCue(.stop)
                    self.resumeMediaAfterRecording()
                    self.refreshMeetingDetectionAfterLocalCaptureIfNeeded()
                },
                onModelWaitBegan: { [weak self] in
                    guard let self,
                          self.currentMode == .memo,
                          !self.isRecording,
                          !self.isStartingRecording else { return }
                    self.notchCoordinator.setState(
                        .processing(progress: 0.05, stage: self.modelWaitStageLabel())
                    )
                },
                onModelWaitEnded: { [weak self] in
                    guard let self,
                          self.currentMode == .memo,
                          !self.isRecording,
                          !self.isStartingRecording else { return }
                    self.notchCoordinator.setState(
                        .processing(progress: 0.15, stage: "Saving memo…")
                    )
                }
            )
            if screenContextBiasSession.end(ifGeneration: screenBiasGeneration) {
                prewarmVocabularyBoostEngine()
            }
            let resultTaskID = UUID()
            let resultTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.handleMemoResult(
                    result,
                    captureRecoveryID: captureRecoveryID,
                    shouldPersistAudio: shouldPersistAudio,
                    keepWorkflowVisible: keepWorkflowVisible,
                    startingAuthSessionID: startingAuthSessionID
                )
            }
            activeCaptureResultTask = ActiveCaptureResultTaskHandle(
                id: resultTaskID,
                task: resultTask,
                authSessionGuard: nil
            )
            await resultTask.value
            if activeCaptureResultTask?.id == resultTaskID {
                activeCaptureResultTask = nil
            }
        } catch is CancellationError {
            if screenContextBiasSession.end(ifGeneration: screenBiasGeneration) {
                prewarmVocabularyBoostEngine()
            }
            await clearOwnedActiveCapture(id: captureRecoveryID)
            resumeMediaAfterRecording()
            recordingTargetApplication = nil
            notchCoordinator.setState(.idle)
        } catch {
            if screenContextBiasSession.end(ifGeneration: screenBiasGeneration) {
                prewarmVocabularyBoostEngine()
            }
            if dictationManager.lastFailureDiscardedRecording {
                await clearOwnedActiveCapture(id: captureRecoveryID)
            }
            resumeMediaAfterRecording()
            recordingTargetApplication = nil
            let captureDiagnostics = dictationManager.lastCaptureDiagnostics
            let durationMs = pressDurationMs
            let disposition = DictationCaptureFailurePolicy.disposition(
                for: error,
                wallClockDurationMs: durationMs,
                captureDiagnostics: captureDiagnostics
            )

            if disposition == .silentCancel {
                notchCoordinator.setState(.idle)
            } else if disposition == .userActionRequired {
                SentryManager.shared.captureException(error, context: ["source": "AppState.endMemo"])
                playAudioCue(.error)
                notchCoordinator.showError(
                    transcriptionFailureMessage(for: error, mode: .memo),
                    subtype: transcriptionFailureSubtype(for: error)
                )
            } else {
                let presentation = softAudioFailurePresentation(for: error)
                notchCoordinator.showError(presentation.message, subtype: presentation.subtype)
            }
        }
        await resumeHotMicAfterDictation()
    }

    /// Tests run the real memo result path.
    func handleMemoResultForTesting(
        _ result: TranscriptionResult,
        captureRecoveryID: UUID? = nil,
        shouldPersistAudio: Bool = false,
        keepWorkflowVisible: Bool = false,
        startingAuthSessionID: UUID?
    ) async {
        await handleMemoResult(
            result,
            captureRecoveryID: captureRecoveryID,
            shouldPersistAudio: shouldPersistAudio,
            keepWorkflowVisible: keepWorkflowVisible,
            startingAuthSessionID: startingAuthSessionID
        )
    }

    private func handleMemoResult(
        _ result: TranscriptionResult,
        captureRecoveryID: UUID?,
        shouldPersistAudio: Bool,
        keepWorkflowVisible: Bool,
        startingAuthSessionID: UUID?
    ) async {
        func clearStaleProcessingNotch() {
            if case .processing = notchCoordinator.state, !isRecording, !isStartingRecording {
                notchCoordinator.setState(.idle)
            }
        }
        guard currentMode == .memo, !Task.isCancelled else {
            clearStaleProcessingNotch()
            result.coldContextTask?.cancel()
            cleanupTemporaryRecording(at: result.recordingURL)
            await clearOwnedActiveCapture(id: captureRecoveryID)
            return
        }

        let memoText = await wordBoundaryCheckedText(
            result.text,
            source: result.rawTranscript,
            contextPacket: result.contextPacket
        ).text
        let memoID = UUID()
        let memoDate = Date()
        guard await prepareOwnedActiveCaptureForPersistence(
            id: captureRecoveryID,
            entryID: memoID,
            entryDate: memoDate,
            shouldPersistAudio: shouldPersistAudio
        ) else {
            clearStaleProcessingNotch()
            result.coldContextTask?.cancel()
            return
        }
        let saveResult = await memoManager.save(
            id: memoID,
            date: memoDate,
            text: memoText,
            duration: result.duration,
            recordingURL: result.recordingURL,
            shouldPersistAudio: shouldPersistAudio
        )
        let memo = saveResult.memo
        guard currentMode == .memo, !Task.isCancelled else {
            clearStaleProcessingNotch()
            result.coldContextTask?.cancel()
            let discardPrepared: Bool
            if let captureRecoveryID {
                discardPrepared = await recoveryStore.markActiveCaptureForDiscard(
                    id: captureRecoveryID
                )
            } else {
                discardPrepared = true
            }
            guard discardPrepared, await memoManager.rollback(memo) else {
                Self.log.error("Memo cancellation rollback remains pending")
                return
            }
            feedManager.remove(id: memo.id)
            await clearOwnedActiveCapture(id: captureRecoveryID)
            cleanupTemporaryRecording(at: result.recordingURL)
            return
        }
        // Persistence has committed and cancellation can no longer be
        // rolled back atomically across the feed/activity/archive sinks.
        // From here to the terminal UI this is one non-cancellable commit.
        memoFinalizationCommitted = true
        _ = await archiveWriter.writeMemo(memo: memo)
        let coreCommitted = saveResult.dataStoreCommitted
            && saveResult.didPersistRequestedAudio
        let activityCommitted: Bool
        if coreCommitted {
            activityCommitted = await activityStreamWriter.writeMemoEvent(memo: memo)
        } else {
            activityCommitted = false
        }
        guard coreCommitted, activityCommitted else {
            Self.log.error(
                "Memo durable handoff incomplete text=\(saveResult.dataStoreCommitted, privacy: .public) audio=\(saveResult.didPersistRequestedAudio, privacy: .public) activity=\(activityCommitted, privacy: .public)"
            )
            notchCoordinator.showNotice(
                NotchOverlayState.Notice(
                    title: "Memo save still pending",
                    detail: "Your recording is safe and will be recovered next launch.",
                    icon: "exclamationmark.arrow.triangle.2.circlepath"
                ),
                timeout: .seconds(7)
            )
            return
        }
        feedManager.record(memo)
        workspaceSyncEngine.markExportNeeded()
        await clearOwnedActiveCapture(id: captureRecoveryID)
        cleanupTemporaryRecording(at: result.recordingURL)
        selectedSettingsTab = .home
        selectedFeedItemID = memo.id
        analyticsManager.capture("memo_saved", properties: [
            "captured_duration_ms": result.captureDiagnostics?.durationMilliseconds as Any,
            "captured_sample_count": result.captureDiagnostics?.sampleCount as Any,
            "duration_ms": Int(result.duration * 1000),
            "duration_seconds": result.duration,
            "save_audio_enabled": shouldPersistAudio,
            "word_count": memoText.split(separator: " ").count
        ])
        playAudioCue(.success)
        if keepWorkflowVisible {
            notchCoordinator.showDone("Memo: \(memo.displayTitle)")
        } else {
            notchCoordinator.setState(.idle)
        }

        autoDistillIfEligible(memo: memo, text: memoText, ownerSessionID: startingAuthSessionID)
        autoTitleIfEligible(memo: memo, ownerSessionID: startingAuthSessionID)
    }

    /// Tests schedule the real memo enrichment (title and distillation) for
    /// an in-memory memo, without the archive and stream writes of
    /// `handleMemoResult`.
    func scheduleMemoEnrichmentForTesting(memo: MemoEntry, text: String, ownerSessionID: UUID?) {
        autoDistillIfEligible(memo: memo, text: text, ownerSessionID: ownerSessionID)
        autoTitleIfEligible(memo: memo, ownerSessionID: ownerSessionID)
    }

    /// Whether `ownerSessionID` (the account a memo was recorded under) may
    /// have it enriched in the cloud now.
    private func canEnrichMemoInCloud(ownerSessionID: UUID?) -> Bool {
        Self.allowsCloudProcessingForCapture(
            captureSessionID: ownerSessionID,
            currentSessionID: authManager.activeSessionID,
            isLoggedIn: authManager.isLoggedIn
        ) && subscriptionAccess.snapshot.hasUnlimitedAccess
    }

    /// - Parameter ownerSessionID: the account the memo was recorded under;
    ///   nothing is sent for any other (or for a memo recorded signed out).
    private func autoTitleIfEligible(memo: MemoEntry, ownerSessionID: UUID?) {
        guard let ownerSessionID, canEnrichMemoInCloud(ownerSessionID: ownerSessionID) else { return }
        let memoID = memo.id
        memoTitleDebouncer.schedule(
            key: memoID,
            delay: memoEnrichmentDelayForTesting ?? BackgroundCloudWorkDelay.memoEnrichment
        ) { [weak self] in
            guard let self else { return }
            guard self.authManager.activeSessionID == ownerSessionID else { return }
            guard let refreshedMemo = self.memoManager.memo(id: memoID) ?? self.dataStore.memoEntry(id: memoID) else {
                return
            }
            await self.memoManager.generateAITitle(
                for: refreshedMemo,
                using: self.convexClient,
                expectedSessionID: ownerSessionID
            )
        }
    }

    /// - Parameter ownerSessionID: the account the memo was recorded under;
    ///   nothing is sent for any other (or for a memo recorded signed out).
    private func autoDistillIfEligible(memo: MemoEntry, text: String, ownerSessionID: UUID?) {
        guard let ownerSessionID, canEnrichMemoInCloud(ownerSessionID: ownerSessionID) else { return }

        let title = memo.displayTitle
        let memoID = memo.id
        let requestText = """
        \(kDefaultMemoDistillPrompt)

        Memo title: \(title)

        Memo transcript:
        \(text)
        """
        memoDistillationDebouncer.schedule(
            key: memoID,
            delay: memoEnrichmentDelayForTesting ?? BackgroundCloudWorkDelay.memoEnrichment
        ) { [weak self] in
            guard let self else { return }
            guard self.authManager.activeSessionID == ownerSessionID else { return }
            guard let refreshedMemo = self.memoManager.memo(id: memoID) ?? self.dataStore.memoEntry(id: memoID) else {
                return
            }
            if refreshedMemo.distilledText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                return
            }
            if let distilled = await self.convexClient.processMemo(
                text: requestText,
                modelRoute: .meetingSummary,
                expectedSessionID: ownerSessionID
            )?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !distilled.isEmpty,
               self.authManager.activeSessionID == ownerSessionID {
                await self.memoManager.updateDistilledText(for: refreshedMemo, distilledText: distilled)
            }
        }
    }

    /// - Parameter ownerSessionID: the account whose entry triggered it.
    ///   The cloud is used only while that account is signed in; otherwise
    ///   (or with no owner) the journal is regenerated on-device.
    private func scheduleJournalGeneration(for date: Date, ownerSessionID: UUID? = nil) {
        let day = Calendar.current.startOfDay(for: date)
        journalGenerationDebouncer.schedule(
            key: day,
            delay: BackgroundCloudWorkDelay.journalGeneration
        ) { [weak self] in
            guard let self else { return }
            guard await self.journalManager.hasJournal(on: day) else { return }
            let canUseCloud = Self.allowsCloudProcessingForCapture(
                captureSessionID: ownerSessionID,
                currentSessionID: self.authManager.activeSessionID,
                isLoggedIn: self.authManager.isLoggedIn
            )
            _ = await self.journalManager.generate(
                for: day,
                allowCloud: canUseCloud,
                expectedSessionID: canUseCloud ? ownerSessionID : nil
            )
        }
    }

    func lockCurrentRecording() async {
        if var preflight = activeStartPreflight, !preflight.releaseRequested, !preflight.cancelled {
            // Still in its start check: it opens the mic locked.
            preflight.lockRequested = true
            activeStartPreflight = preflight
            hotkeyManager.syncRecordingState(isActive: true, isLocked: true)
            return
        }
        guard (isRecording || isStartingRecording), !currentCaptureUsesPersistentPresentation else {
            if !(isRecording || isStartingRecording) {
                hotkeyManager.syncRecordingState(
                    isActive: false,
                    isLocked: false,
                    isFinishing: isFinishingCapture
                )
            }
            return
        }
        currentCaptureUsesPersistentPresentation = true
        notchCoordinator.recordingLocked = true
        hotkeyManager.syncRecordingState(isActive: true, isLocked: true)
    }

    func cancelActiveInteraction(reason: String = "escape") async {
        // A start still being checked is abandoned: it never opens the mic,
        // and keeps its reservation until its check returns.
        let cancelledPreflight = cancelStartPreflightIfPending()
        let hadCommandInteraction =
            isInCommandMode
            || currentMode == .command
            || activeCommandID != nil
            || isCommandPresentationVisible

        activeCommandID = nil

        if isRecording || isStartingRecording || isFinishingCapture {
            await cancelRecording(reason: reason)
            return
        }

        if cancelledPreflight, !hadCommandInteraction {
            cancelSpeculativeTriggerOverlayIfNeeded(ignoringActivePreflight: true)
            hotkeyManager.syncRecordingState(isActive: false, isLocked: false)
            return
        }

        guard hadCommandInteraction else {
            cancelSpeculativeTriggerOverlayIfNeeded(ignoringActivePreflight: true)
            return
        }

        disarmStartingRecordingWatchdog()
        isInCommandMode = false
        currentMode = .dictation
        isStartingRecording = false
        isFinishingCapture = true
        defer {
            isFinishingCapture = false
            hotkeyManager.syncRecordingState(isActive: false, isLocked: false)
            rewarmIfLowLatency()
        }
        pendingStopAfterStart = false
        pendingDictationStopUptime = nil
        pendingDictationEffectiveEndUptime = nil
        liveAudioLevel = 0
        audioRecorder.onLevelUpdate = nil
        recordingStartedAt = nil
        recordingStartedUptime = nil
        recordingTargetApplication = nil
        notchCoordinator.recordingLocked = false
        hotkeyManager.syncRecordingState(isActive: false, isLocked: false, isFinishing: true)
        notchCoordinator.setState(.idle)
        playAudioCue(.stop)
        resumeMediaAfterRecording()
        await dictationManager.cancel()
        await resumeHotMicAfterDictation()
    }

    private var isCommandPresentationVisible: Bool {
        if case .command = notchCoordinator.state {
            return true
        }
        return false
    }

    func cancelRecording(
        reason: String = "user_cancel",
        shouldTrackCancellation: Bool = true
    ) async {
        if cancelStartPreflightIfPending() {
            // A start still being checked is abandoned: it never opens the
            // mic, and keeps its reservation until its check returns.
            if !(isRecording || isStartingRecording || isFinishingCapture) {
                cancelSpeculativeTriggerOverlayIfNeeded(ignoringActivePreflight: true)
                hotkeyManager.syncRecordingState(isActive: false, isLocked: false)
                return
            }
        }
        guard !(currentMode == .memo && memoFinalizationCommitted) else { return }
        guard !(currentMode == .dictation && dictationFinalizationCommitted) else { return }
        guard captureCancellationQuiescenceID == nil else { return }
        if !settingsManager.lowLatencyMode {
            audioRecorder.teardownWarmSession()
        }
        invalidateSelectionTransformFollowUps(hideCursorHint: true)
        guard isRecording || isStartingRecording || isFinishingCapture else {
            cancelSpeculativeTriggerOverlayIfNeeded(ignoringActivePreflight: true)
            return
        }
        let cancelledSession = dictationSession
        cancelledSession?.transition(to: .cancelled)
        // Raise the barrier before the first await. An original stop/finalizer
        // coroutine can otherwise resume, lower `isFinishingCapture`, and admit
        // a new generation while this cancellation is still clearing state.
        let cancellationQuiescenceID = UUID()
        captureCancellationQuiescenceID = cancellationQuiescenceID
        runawayGuard.beginCancellationDrain()
        let pendingFinalizationRetirement = activeCaptureFinalizationRetirement
        disarmStartingRecordingWatchdog()
        disarmRunawayGuard()
        let wasRecording = isRecording
        let cancelledMode = currentMode
        setMeetingMicMutedForDictation(false)
        isRecording = false
        liveFieldStreaming.cancelSession(dictationID: nil)
        dictationLivePreview.end()
        isStartingRecording = false
        isFinishingCapture = true
        var defersCaptureQuiescence = false
        defer {
            if !defersCaptureQuiescence {
                if captureCancellationQuiescenceID == cancellationQuiescenceID {
                    captureCancellationQuiescenceID = nil
                }
                isFinishingCapture = false
                hotkeyManager.syncRecordingState(isActive: false, isLocked: false)
                rewarmIfLowLatency()
                if let cancelledSession {
                    analyticsManager.capture("dictation_ready", properties: cancelledSession.readyMetrics())
                    if dictationSession === cancelledSession { dictationSession = nil }
                }
                runawayGuard.endCancellationDrain()
            }
        }
        isInCommandMode = false
        currentMode = .dictation
        pendingStopAfterStart = false
        pendingDictationStopUptime = nil
        pendingDictationEffectiveEndUptime = nil
        currentCaptureUsesPersistentPresentation = false
        if wasRecording {
            onMenuBarRecordingActivityChange?(settingsManager.lowLatencyMode)
        }
        notchCoordinator.recordingLocked = false
        hotkeyManager.syncRecordingState(isActive: false, isLocked: false, isFinishing: true)
        liveAudioLevel = 0
        audioRecorder.onLevelUpdate = nil
        clearRecordingAudioFeedback()
        let resultTaskID = activeCaptureResultTask?.id
        let resultTask = activeCaptureResultTask?.task
        resultTask?.cancel()
        let cancellationLatencyLogger = activeLatencyLogger
        activeLatencyLogger = nil
        notchCoordinator.setState(.idle)
        // Once stopAndTranscribe has produced a result, that result task owns
        // the terminal recording URL and recovery marker. Cancelling the manager
        // here would delete audio that committed keyboard verification may still
        // hand off to history.
        let pendingManagerQuiescence: Task<Void, Never>?
        let resultTaskOwnsTerminalArtifacts = DictationCancellationJoinPolicy
            .resultTaskOwnsTerminalArtifacts(hasActiveResultTask: resultTask != nil)
        let cancellationRecoveryID = activeCaptureRecoveryID
        let discardPrepared: Bool
        if !resultTaskOwnsTerminalArtifacts, let cancellationRecoveryID {
            discardPrepared = await recoveryStore.markActiveCaptureForDiscard(
                id: cancellationRecoveryID
            )
        } else {
            discardPrepared = !resultTaskOwnsTerminalArtifacts
        }
        if !resultTaskOwnsTerminalArtifacts {
            pendingManagerQuiescence = await dictationManager.cancel()
        } else {
            pendingManagerQuiescence = nil
        }
        if pendingFinalizationRetirement == nil, let resultTask {
            await resultTask.value
            if activeCaptureResultTask?.id == resultTaskID {
                activeCaptureResultTask = nil
            }
        }
        notchTargetContextRefreshTask?.cancel()
        notchTargetContextRefreshTask = nil
        preloadedHotContextTask?.cancel()
        preloadedHotContextTask = nil
        preloadedColdContextTask?.cancel()
        preloadedColdContextTask = nil
        cancelActiveRecipientExtraction()
        screenContextBiasSession.begin()
        prewarmVocabularyBoostEngine()
        recordingTargetApplication = nil
        recordingStartedAt = nil
        recordingStartedUptime = nil
        if cancelledMode == .dictation {
            if shouldTrackCancellation {
                analyticsManager.capture("dictation_cancelled", properties: activeDictationAnalyticsProperties([
                    "reason": reason
                ]))
            }
            activeDictationID = nil
            activeDictationAuthSessionID = nil
        }
        activeMemoAuthSessionID = nil
        activeCommandID = nil

        let pendingCaptureQuiescence: Task<Void, Never>?
        if pendingManagerQuiescence != nil || pendingFinalizationRetirement != nil {
            pendingCaptureQuiescence = Task { @MainActor in
                if let pendingManagerQuiescence {
                    await pendingManagerQuiescence.value
                }
                if let pendingFinalizationRetirement {
                    await pendingFinalizationRetirement.wait()
                }
                if discardPrepared {
                    await self.clearOwnedActiveCapture(id: cancellationRecoveryID)
                }
            }
        } else {
            pendingCaptureQuiescence = nil
        }

        if let pendingCaptureQuiescence {
            defersCaptureQuiescence = true
            scheduleCaptureCancellationQuiescence(
                pendingCaptureQuiescence,
                id: cancellationQuiescenceID,
                latencyLogger: cancellationLatencyLogger
            )
            return
        }

        if discardPrepared {
            await clearOwnedActiveCapture(id: cancellationRecoveryID)
        }

        playAudioCue(.stop)
        resumeMediaAfterRecording()
        await resumeHotMicAfterDictation()
        _ = cancellationLatencyLogger?.finish(outcome: "cancelled")
    }

    private func scheduleCaptureCancellationQuiescence(
        _ pendingCaptureQuiescence: Task<Void, Never>,
        id quiescenceID: UUID,
        latencyLogger: DictationLatencyLogger?
    ) {
        let cancelledSession = dictationSession
        captureCancellationQuiescenceTask = Task { @MainActor [weak self] in
            defer {
                self?.runawayGuard.endCancellationDrain()
            }
            await pendingCaptureQuiescence.value
            guard let self,
                  self.captureCancellationQuiescenceID == quiescenceID else {
                return
            }

            // Only now is it safe to play output audio or re-arm microphone
            // work: the cancelled capture can no longer record either one.
            self.playAudioCue(.stop)
            self.resumeMediaAfterRecording()
            guard self.captureCancellationQuiescenceID == quiescenceID else { return }
            _ = latencyLogger?.finish(outcome: "cancelled")
            self.isFinishingCapture = false
            self.hotkeyManager.syncRecordingState(isActive: false, isLocked: false)
            self.captureCancellationQuiescenceID = nil
            self.captureCancellationQuiescenceTask = nil
            if let cancelledSession {
                self.analyticsManager.capture("dictation_ready", properties: cancelledSession.readyMetrics())
                if self.dictationSession === cancelledSession { self.dictationSession = nil }
            }
            self.rewarmIfLowLatency()
            await self.resumeHotMicAfterDictation()
        }
    }

    private func beginCaptureFinalizationRetirement() -> CaptureFinalizationRetirement {
        let retirement = CaptureFinalizationRetirement()
        activeCaptureFinalizationRetirement = retirement
        return retirement
    }

    private func completeCaptureFinalizationRetirement(
        _ retirement: CaptureFinalizationRetirement
    ) {
        if activeCaptureFinalizationRetirement === retirement {
            activeCaptureFinalizationRetirement = nil
        }
        Task { await retirement.complete() }
    }


    /// Arms a watchdog that auto-cancels recording if `isStartingRecording`
    /// stays true for longer than `timeout`. Protects against audio system hangs
    /// or device contention (e.g. another app holding the mic).
    private func beginRecordingStartAttempt() -> UUID {
        let attemptID = recordingStartOwnership.begin()
        noteRunawayGuardCaptureAttemptStarted()
        isStartingRecording = true
        invalidateSelectionTransformFollowUps(hideCursorHint: true)
        capturedInputDeviceUID = nil
        // A delayed persistent warm must never fire into an accepted local
        // capture. The hardware deadline itself remains intact for finalization.
        audioWarmUpRecoveryCoordinator.cancelPendingActivation()
        armStartingRecordingWatchdog(for: attemptID)
        return attemptID
    }

    /// Retires the watchdog only when this continuation still owns the active
    /// start. A cancelled older coroutine can resume after a new capture begins.
    @discardableResult
    private func finishRecordingStartAttempt(_ attemptID: UUID) -> Bool {
        guard recordingStartOwnership.finish(attemptID) else { return false }
        startingRecordingWatchdog?.cancel()
        startingRecordingWatchdog = nil
        return true
    }

    private func armStartingRecordingWatchdog(
        for attemptID: UUID,
        timeout: Duration = .seconds(10)
    ) {
        startingRecordingWatchdog?.cancel()
        startingRecordingWatchdog = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled,
                  let self,
                  self.isStartingRecording,
                  self.recordingStartOwnership.owns(attemptID) else {
                return
            }
            self.analyticsManager.capture("dictation_error", properties: self.activeDictationAnalyticsProperties([
                "stage": "start",
                "error_type": "start_timeout"
            ]))
            await self.cancelRecording(reason: "start_timeout", shouldTrackCancellation: false)
        }
    }

    func disarmStartingRecordingWatchdog() {
        recordingStartOwnership.cancel()
        startingRecordingWatchdog?.cancel()
        startingRecordingWatchdog = nil
    }

    private func ensureLoginPresentationAnchor() {
        let hasVisibleWindow = NSApplication.shared.windows.contains { window in
            window.isVisible && !window.isMiniaturized
        }

        if !hasVisibleWindow {
            showPrimaryWindow(selectedTab: .account)
        }

        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    // MARK: - Result handling

    private struct DeliveredTextResolution {
        var text: String
        var selectionTransformUsed: Bool
        var cleanup: DictationQualityTrace.Cleanup
        var transform: DictationQualityTrace.Transform
    }

    /// The word-boundary check every path that hands recognized speech to
    /// the user or to storage runs: normal dictation, memos, commands, hot
    /// mic, interrupted-capture recovery and meeting cleanup. `source` is the
    /// recognizer's transcript for `text`, before post-processing and cloud
    /// cleanup. The user's dictionary terms and the names on screen count as
    /// words.
    ///
    /// The check runs off the main actor: on a 10,000-word meeting or memo
    /// it took 12 ms in a release build, 43 ms when cleanup rewrote most of
    /// the text.
    private func wordBoundaryCheckedText(
        _ text: String,
        source: String?,
        contextPacket: ContextPacket? = nil
    ) async -> WordBoundaryGuard.Outcome {
        let language = settingsManager.transcriptionLanguage
        let knownTerms = Self.wordBoundaryTerms(
            dictionaryTerms: dictionaryStore.knownWrittenForms(),
            contextPacket: contextPacket
        )
        return await Task.detached(priority: .userInitiated) {
            WordBoundaryGuard.checkedForDelivery(text, source: source, language: language, knownTerms: knownTerms)
        }.value
    }

    /// Words the delivery check counts as words: the user's dictionary terms
    /// and the names on screen.
    nonisolated static func wordBoundaryTerms(dictionaryTerms: [String], contextPacket: ContextPacket?) -> [String] {
        dictionaryTerms + (contextPacket?.entities.map(\.value) ?? [])
    }

    /// What a dictation delivers, decided from the recognizer's result and
    /// the text cleanup resolved: the delivery check against the raw
    /// transcript. A selection transform is the user's requested rewrite of
    /// other text and is not compared to the transcript. `handleResult`
    /// pastes, stores and reports exactly this text.
    nonisolated static func deliveryWordBoundary(
        resolvedText: String,
        selectionTransformUsed: Bool,
        result: TranscriptionResult,
        language: String?,
        dictionaryTerms: [String]
    ) -> WordBoundaryGuard.Outcome {
        guard !selectionTransformUsed else {
            return WordBoundaryGuard.Outcome(text: resolvedText, restoredSpanCount: 0)
        }
        return WordBoundaryGuard.checkedForDelivery(
            resolvedText,
            source: result.rawTranscript,
            language: language,
            knownTerms: wordBoundaryTerms(dictionaryTerms: dictionaryTerms, contextPacket: result.contextPacket)
        )
    }

    /// Tests run the real dictation result path.
    func handleDictationResultForTesting(
        _ result: TranscriptionResult,
        keepWorkflowVisible: Bool = true,
        captureRecoveryID: UUID? = nil,
        shouldPersistAudio: Bool = false,
        startingAuthSessionID: UUID?,
        suppressAutoPaste: Bool = false
    ) async {
        await handleResult(
            result,
            mode: .dictation,
            keepWorkflowVisible: keepWorkflowVisible,
            captureRecoveryID: captureRecoveryID,
            shouldPersistAudio: shouldPersistAudio,
            startingAuthSessionID: startingAuthSessionID,
            suppressAutoPaste: suppressAutoPaste
        )
    }

    private func handleResult(
        _ result: TranscriptionResult,
        mode: DictationMode,
        keepWorkflowVisible: Bool,
        dictationID: String? = nil,
        captureRecoveryID: UUID?,
        shouldPersistAudio: Bool,
        startingAuthSessionID: UUID?,
        deliveryTarget: PasteManager.DeliveryTarget? = nil,
        selectionDeliveryTarget: PasteManager.DeliveryTarget? = nil,
        suppressAutoPaste: Bool = false
    ) async {
        if let dictationID, let session = dictationSession, session.id == dictationID {
            guard session.claimResultProcessing() else { return }
        }
        // The result belongs to the account it was recorded under
        // (`startingAuthSessionID`). If that account signs out or another
        // signs in before delivery, it is dropped quietly: no paste,
        // clipboard, error or history under the new one.
        func authSessionSuperseded() -> Bool {
            Self.isAuthSessionSuperseded(
                startingSessionID: startingAuthSessionID,
                currentSessionID: authManager.activeSessionID
            )
        }
        func resultIsStillCurrent() -> Bool {
            !Task.isCancelled && !authSessionSuperseded() && (dictationID.map { activeDictationID == $0 } ?? true)
        }
        func clearProcessingNotchIfSuperseded() {
            if (authSessionSuperseded() || (Task.isCancelled && !isRecording && !isStartingRecording)),
               case .processing = notchCoordinator.state {
                notchCoordinator.setState(.idle)
            }
        }
        /// Drops the result before anything was persisted or delivered.
        func dropResult() async {
            liveFieldStreaming.cancelSession(dictationID: dictationID)
            clearProcessingNotchIfSuperseded()
            result.coldContextTask?.cancel()
            cleanupTemporaryRecording(at: result.recordingURL)
            await clearOwnedActiveCapture(id: captureRecoveryID)
            _ = activeLatencyLogger?.finish(outcome: "cancelled")
            activeLatencyLogger = nil
        }
        /// Marks an already-prepared active capture marker for discard before
        /// calling `dropResult()` so a failed marker write never deletes the
        /// sole recording or clears the marker prematurely.
        func dropPreparedUnsavedResult(wasPrepared: Bool) async {
            if wasPrepared, let captureRecoveryID {
                guard await recoveryStore.markActiveCaptureForDiscard(id: captureRecoveryID) else {
                    clearProcessingNotchIfSuperseded()
                    result.coldContextTask?.cancel()
                    _ = activeLatencyLogger?.finish(outcome: "cancelled")
                    activeLatencyLogger = nil
                    return
                }
            }
            await dropResult()
        }
        /// Rolls back an undelivered entry saved for an account that left. If
        /// the row cannot be removed, the discard marker and audio stay, so
        /// launch recovery finishes the rollback.
        func rollBackAbandonedEntry(_ abandoned: DictationEntry, outcome: DictationPersistenceOutcome) async {
            if !outcome.rowDeletedDuringRollback, let captureRecoveryID {
                guard await recoveryStore.markActiveCaptureForDiscard(id: captureRecoveryID) else {
                    clearProcessingNotchIfSuperseded()
                    result.coldContextTask?.cancel()
                    refreshPendingDeliveryRecovery()
                    return
                }
            }
            let rowDeleted = await rollbackPersistedDictation(
                abandoned,
                deleteRow: outcome.rowMayRemainInStore,
                removeArchive: true,
                removeActivity: true
            )
            guard rowDeleted else {
                clearProcessingNotchIfSuperseded()
                result.coldContextTask?.cancel()
                refreshPendingDeliveryRecovery()
                return
            }
            await dropResult()
            refreshPendingDeliveryRecovery()
        }

        // A capture that produced text is productive — clear the throttle so a
        // deliberate follow-up dictation is never debounced.
        lastUnproductiveCaptureEndedAt = nil
        // If cancelRecording fired between stopAndTranscribe returning and us
        // running, activeDictationID has been cleared (or replaced). Drop the
        // result without delivering — the user already cancelled.
        if !resultIsStillCurrent() {
            await dropResult()
            return
        }
        defer {
            if let dictationID, liveFieldStreaming.isActive(for: dictationID) {
                liveFieldStreaming.cancelSession(dictationID: dictationID)
            }
            if dictationID == nil || activeDictationID == dictationID {
                activeDictationID = nil
                activeDictationAuthSessionID = nil
            }
            _ = activeLatencyLogger?.finish(outcome: "aborted")
            activeLatencyLogger = nil
        }
        let capturedApplication = recordingTargetApplication
        recordingTargetApplication = nil

        activeLatencyLogger?.mark("resolveStart")
        let resolvedTextCandidate = await resolveDeliveredText(
            for: result,
            keepWorkflowVisible: keepWorkflowVisible,
            expectedSessionID: startingAuthSessionID,
            expectedDictationID: dictationID,
            deliveryTarget: deliveryTarget,
            selectionDeliveryTarget: selectionDeliveryTarget,
            capturedApplication: capturedApplication,
            suppressSelectionTransform: suppressAutoPaste
        )
        activeLatencyLogger?.mark("resolveEnd")
        guard resultIsStillCurrent() else {
            await dropResult()
            return
        }
        guard let resolvedResolution = resolvedTextCandidate else {
            liveFieldStreaming.cancelSession(dictationID: dictationID)
            if !isRecording, !isStartingRecording, case .processing = notchCoordinator.state {
                notchCoordinator.setState(.idle)
            }
            // Selection transform failed or was blocked. The transcript was
            // already copied to the clipboard by abortSelectionTransform —
            // also keep a history entry so the words stay recoverable.
            let abortedTranscript = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if abortedTranscript.isEmpty {
                await clearOwnedActiveCapture(id: captureRecoveryID)
                result.coldContextTask?.cancel()
                cleanupTemporaryRecording(at: result.recordingURL)
            } else {
                let includeAbortContextMetadata = settingsManager.contextMetadataEnabled
                let abortedEntry = DictationEntry.make(
                    id: UUID(),
                    text: abortedTranscript,
                    context: LocalContextPersistencePolicy.dictationContext(
                        from: result,
                        includeMetadata: settingsManager.contextMetadataEnabled
                    ),
                    wordCount: abortedTranscript.split(separator: " ").count,
                    duration: result.duration,
                    mode: mode,
                    date: Date(),
                    rawTranscript: (result.rawTranscript != abortedTranscript) ? result.rawTranscript : nil,
                    deliveredText: nil,
                    autoPasted: false,
                    copiedToClipboard: true,
                    autoSent: false,
                    vocabularyBoostAuditSummary: result.vocabularyBoostAudit.map {
                        VocabularyBoostAuditSummary(audit: $0)
                    }
                )
                abortedEntry.deliveryVerification = DeliveryVerification.failed.rawValue
                abortedEntry.deliveryRecoveryDismissed = false
                guard await prepareOwnedActiveCaptureForPersistence(
                    id: captureRecoveryID,
                    entryID: abortedEntry.id,
                    entryDate: abortedEntry.date,
                    shouldPersistAudio: shouldPersistAudio
                ) else {
                    result.coldContextTask?.cancel()
                    return
                }
                guard resultIsStillCurrent() else {
                    // The marker names this entry now; mark it discarded so
                    // recovery never writes it under the new account.
                    await dropPreparedUnsavedResult(wasPrepared: true)
                    return
                }
                let persistenceTask = Task { @MainActor in
                    await self.persistCompletedDictation(
                        entry: abortedEntry,
                        result: result,
                        resolvedText: abortedTranscript,
                        deliveredText: nil,
                        autoPasted: false,
                        autoSent: false,
                        copiedToClipboard: true,
                        includeContextMetadata: includeAbortContextMetadata,
                        shouldPersistAudio: shouldPersistAudio,
                        authSessionGuard: .requireSession(startingAuthSessionID),
                        ownerSessionID: startingAuthSessionID,
                        captureRecoveryID: captureRecoveryID
                    )
                }
                let persistenceOutcome = await persistenceTask.value
                guard !authSessionSuperseded() else {
                    // Its account left while it was being saved: roll the
                    // entry back and leave nothing for recovery — unless the
                    // row cannot be removed, which keeps the discard marker.
                    await rollBackAbandonedEntry(abortedEntry, outcome: persistenceOutcome)
                    return
                }
                if persistenceOutcome.committed {
                    await clearOwnedActiveCapture(id: captureRecoveryID)
                }
                refreshPendingDeliveryRecovery()
            }
            return
        }
        let isSelectionTransform = resolvedResolution.selectionTransformUsed
        // Last line of defence before the text is pasted and stored: no run
        // of the dictated words may reach the user fused into one token,
        // whichever local stage or cloud path produced it. The pasted text,
        // the history entry and the activity stream all derive from
        // `resolvedText`, so they carry the same restored words. Smart links
        // and the duplicate-closing pass below only add or remove whole
        // words. A selection transform is the user's requested rewrite of
        // other text and is not compared to the raw transcript.
        let deliveryLanguage = settingsManager.transcriptionLanguage
        let deliveryDictionaryTerms = dictionaryStore.knownWrittenForms()
        let resolvedCandidateText = resolvedResolution.text
        // Off the main actor, like `wordBoundaryCheckedText`.
        let deliveryWordBoundary = await Task.detached(priority: .userInitiated) {
            Self.deliveryWordBoundary(
                resolvedText: resolvedCandidateText,
                selectionTransformUsed: isSelectionTransform,
                result: result,
                language: deliveryLanguage,
                dictionaryTerms: deliveryDictionaryTerms
            )
        }.value
        guard resultIsStillCurrent() else {
            await dropResult()
            return
        }
        let resolvedText = deliveryWordBoundary.text

        let shouldPaste = settingsManager.autoPasteEnabled && !suppressAutoPaste
        let shouldCopy = settingsManager.copyToClipboardEnabled
        // Auto-send would send a rewrite the user has not read yet.
        let shouldSend = shouldPaste && settingsManager.autoSendEnabled && !isSelectionTransform
        let destination = isSelectionTransform ? (selectionDeliveryTarget ?? deliveryTarget) : deliveryTarget
        let targetApplication = destination?.application ?? capturedApplication
        let usesOriginalContext = destination.flatMap { stop in
            selectionDeliveryTarget.map { stop.matches($0) }
        } ?? (destination == nil)
        let destinationAppName = targetApplication?.localizedName ?? (usesOriginalContext ? result.targetApp : nil)
        let destinationBundleID = targetApplication?.bundleIdentifier ?? (usesOriginalContext ? result.targetBundleId : nil)
        let destinationWindowTitle = destination?.windowTitle ?? (usesOriginalContext ? result.windowTitle : nil)
        let destinationURL = destination?.browserURL ?? (usesOriginalContext ? result.browserURL : nil)
        let originalFieldContent = usesOriginalContext ? result.focusedFieldContent : nil
        let linkedText = applySmartLinksIfNeeded(
            to: resolvedText,
            allowSmartLinks: !isSelectionTransform,
            source: "dictation"
        )
        let finalText = isSelectionTransform
            ? linkedText
            : EmailSignatureSupport.removingDuplicateClosingIfNeeded(
                from: linkedText,
                appName: destinationAppName,
                bundleId: destinationBundleID,
                windowTitle: destinationWindowTitle,
                browserURL: destinationURL,
                existingFieldContent: originalFieldContent
            )
        guard !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            liveFieldStreaming.cancelSession(dictationID: dictationID)
            result.coldContextTask?.cancel()
            let rawFallback = result.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawFallback.isEmpty {
                guard resultIsStillCurrent() else {
                    await dropResult()
                    return
                }
                // Post-processing emptied a non-empty transcript — surface it
                // and keep the raw words recoverable instead of showing "Done".
                let copied = pasteManager.copy(text: rawFallback)
                let rawEntry = DictationEntry.make(
                    id: UUID(), text: rawFallback,
                    context: LocalContextPersistencePolicy.dictationContext(from: result, includeMetadata: settingsManager.contextMetadataEnabled),
                    wordCount: rawFallback.split(separator: " ").count,
                    duration: result.duration, mode: mode, date: Date(),
                    autoPasted: false, copiedToClipboard: copied, autoSent: false
                )
                rawEntry.deliveryVerification = DeliveryVerification.failed.rawValue
                rawEntry.deliveryRecoveryDismissed = false
                let preparedRawEntry = await prepareOwnedActiveCaptureForPersistence(
                    id: captureRecoveryID, entryID: rawEntry.id, entryDate: rawEntry.date,
                    shouldPersistAudio: shouldPersistAudio
                )
                guard resultIsStillCurrent() else {
                    await dropPreparedUnsavedResult(wasPrepared: preparedRawEntry)
                    return
                }
                if preparedRawEntry {
                    let persistenceOutcome = await persistCompletedDictation(
                        entry: rawEntry, result: result, resolvedText: rawFallback,
                        deliveredText: nil, autoPasted: false, autoSent: false,
                        copiedToClipboard: copied, includeContextMetadata: settingsManager.contextMetadataEnabled,
                        shouldPersistAudio: shouldPersistAudio,
                        authSessionGuard: .requireSession(startingAuthSessionID),
                        ownerSessionID: startingAuthSessionID,
                        captureRecoveryID: captureRecoveryID
                    )
                    guard resultIsStillCurrent() else {
                        await rollBackAbandonedEntry(rawEntry, outcome: persistenceOutcome)
                        return
                    }
                    if persistenceOutcome.committed { await clearOwnedActiveCapture(id: captureRecoveryID) }
                    refreshPendingDeliveryRecovery()
                }
                guard resultIsStillCurrent() else {
                    await dropResult()
                    return
                }
                analyticsManager.capture("dictation_empty_after_processing", properties: [
                    "mode": mode.rawValue,
                    "copied_fallback": copied,
                    "raw_length": rawFallback.count
                ])
                playAudioCue(.warning)
                notchCoordinator.showError(
                    copied
                        ? "Processing returned empty text. Raw transcript copied — ⌘V to paste."
                        : "Processing returned empty text.",
                    subtype: .generic
                )
            } else {
                cleanupTemporaryRecording(at: result.recordingURL)
                await clearOwnedActiveCapture(id: captureRecoveryID)
                if !resultIsStillCurrent() {
                    notchCoordinator.setState(.idle)
                    return
                }
                if keepWorkflowVisible { notchCoordinator.showDone("Done") }
                else { notchCoordinator.setState(.idle) }
            }
            return
        }
        lastTranscriptionPreview = finalText
        lastDictationTargetAppName = destinationAppName
        lastDictationTargetBundleId = destinationBundleID
        let wordCount = finalText.split(separator: " ").count
        let focusedFieldContext = pasteManager.focusedFieldContext(for: targetApplication)
        let signatureEmailMode = CloudProcessingSupport.emailDictationMode(
            transcript: finalText,
            focusedFieldContent: originalFieldContent,
            focusedFieldContext: focusedFieldContext,
            appName: destinationAppName,
            bundleId: destinationBundleID,
            windowTitle: destinationWindowTitle,
            browserURL: destinationURL,
            fallbackSenderName: settingsManager.resolvedEmailSignoffName
        )
        let deliveryText = EmailSignatureSupport.applyingIfNeeded(
            to: finalText,
            enabled: settingsManager.emailSignatureEnabled,
            appName: destinationAppName,
            bundleId: destinationBundleID,
            windowTitle: destinationWindowTitle,
            browserURL: destinationURL,
            allowSignature: !isSelectionTransform,
            emailMode: signatureEmailMode,
            existingFieldContent: originalFieldContent,
            focusedFieldContext: focusedFieldContext,
            decisionHandler: { decision in
                self.logEmailSignatureDecision(decision, source: "dictation")
            }
        )
        let styleDeliveryStageTrace = StyleDeliveryStageTrace(
            cloudOrSelectionReplacedPostProcessing: isSelectionTransform
                || resolvedResolution.text != result.text,
            smartLinksChangedText: linkedText != resolvedText,
            duplicateClosingChangedText: finalText != linkedText,
            signatureChangedText: deliveryText != finalText
        )

        // Determine if delivered text differs from the stored final text
        let deliveredText: String? = (deliveryText != finalText) ? deliveryText : nil
        // Raw transcript only stored when it differs from the stored final text
        let rawTranscript: String? = (result.rawTranscript != finalText) ? result.rawTranscript : nil
        let includeContextMetadata = settingsManager.contextMetadataEnabled
        let capturedContext = LocalContextPersistencePolicy.dictationContext(
            from: result,
            includeMetadata: includeContextMetadata
        )

        notchCoordinator.setTargetContext(
            bundleId: destinationBundleID,
            windowTitle: destinationWindowTitle,
            browserURL: destinationURL
        )

        let deliveryStage: String
        if shouldPaste {
            deliveryStage = shouldSend ? "Sending…" : "Pasting…"
        } else if shouldCopy {
            deliveryStage = "Copying…"
        } else {
            deliveryStage = "Finishing…"
        }

        if keepWorkflowVisible {
            notchCoordinator.setState(.processing(progress: 0.8, stage: deliveryStage))
        }
        let entry = DictationEntry.make(
            id: UUID(),
            text: finalText,
            context: capturedContext,
            wordCount: wordCount,
            duration: result.duration,
            mode: mode,
            date: Date(),
            rawTranscript: rawTranscript,
            deliveredText: deliveredText,
            autoPasted: false,
            copiedToClipboard: false,
            autoSent: false,
            vocabularyBoostAuditSummary: result.vocabularyBoostAudit.map {
                VocabularyBoostAuditSummary(audit: $0)
            }
        )
        entry.deliveryVerification = "pending"
        entry.deliveryRecoveryDismissed = !shouldPaste
        // Committing the pending row needs the marker to name it first, so a
        // crash recovers this row instead of re-transcribing a duplicate. If
        // the marker can't be written, still deliver: the post-delivery
        // handoff retries it, exactly as before pending rows existed.
        let preparedBeforeDelivery = await prepareOwnedActiveCaptureForPersistence(
            id: captureRecoveryID, entryID: entry.id, entryDate: entry.date,
            shouldPersistAudio: shouldPersistAudio, presentsFailureNotice: false
        )
        guard resultIsStillCurrent() else {
            // Nothing saved or delivered yet. The marker may name this entry:
            // mark it discarded so recovery never writes it.
            await dropPreparedUnsavedResult(wasPrepared: preparedBeforeDelivery)
            return
        }
        /// The marker already names this entry when it was prepared before
        /// delivery; only a failed pre-delivery write is retried here.
        func prepareHandoffIfNeeded() async -> Bool {
            if preparedBeforeDelivery { return true }
            return await prepareOwnedActiveCaptureForPersistence(
                id: captureRecoveryID,
                entryID: entry.id,
                entryDate: entry.date,
                shouldPersistAudio: shouldPersistAudio
            )
        }
        /// Escape before anything reached the target discards the dictation.
        /// A pending row is rolled back the way launch recovery does it, so
        /// no reminder or marker outlives the cancel.
        func discardUndeliveredCapture() async {
            if preparedBeforeDelivery {
                // The marker must say "discard" before the row goes; otherwise
                // launch recovery would replay the persist and resurrect it.
                // If that write fails, keep both for recovery rather than
                // committing half a rollback.
                if let captureRecoveryID {
                    guard await recoveryStore.markActiveCaptureForDiscard(id: captureRecoveryID) else { return }
                }
                // A failed delete keeps the discard marker; launch recovery
                // finishes the rollback.
                guard await rollbackPersistedDictation(
                    entry,
                    deleteRow: true,
                    removeArchive: false,
                    removeActivity: false
                ) else { return }
                if pendingDeliveryRecoveryID == entry.id {
                    refreshPendingDeliveryRecovery()
                }
            }
            cleanupTemporaryRecording(at: result.recordingURL)
            await clearOwnedActiveCapture(id: captureRecoveryID)
        }
        /// Drops the result after the pending row may exist, rolling it back.
        func dropUndeliveredResult() async {
            clearProcessingNotchIfSuperseded()
            result.coldContextTask?.cancel()
            await discardUndeliveredCapture()
            _ = activeLatencyLogger?.finish(outcome: "cancelled")
            activeLatencyLogger = nil
        }
        /// Its account left while the entry was being saved: undo the row,
        /// archive and stream, discard the marker and leave no recovery.
        /// If the row cannot be removed, the discard marker and the audio
        /// stay, so launch recovery finishes the rollback (never replays it).
        func rollbackSupersededDelivery(outcome: DictationPersistenceOutcome) async {
            clearProcessingNotchIfSuperseded()
            let needsRowDelete = outcome.rowMayRemainInStore
                || (preparedBeforeDelivery && !outcome.rowDeletedDuringRollback)
            if !outcome.rowDeletedDuringRollback, let captureRecoveryID {
                guard await recoveryStore.markActiveCaptureForDiscard(id: captureRecoveryID) else {
                    refreshPendingDeliveryRecovery()
                    return
                }
            }
            let rowDeleted = await rollbackPersistedDictation(
                entry,
                deleteRow: needsRowDelete,
                removeArchive: true,
                removeActivity: true
            )
            guard rowDeleted else {
                refreshPendingDeliveryRecovery()
                return
            }
            cleanupTemporaryRecording(at: result.recordingURL)
            await clearOwnedActiveCapture(id: captureRecoveryID)
            refreshPendingDeliveryRecovery()
        }
        if preparedBeforeDelivery {
            guard await dataStore.save(entry) else {
                // Cancelled or signed out meanwhile: never copy this text or
                // show an error for it.
                guard resultIsStillCurrent() else {
                    await dropUndeliveredResult()
                    return
                }
                let copied = pasteManager.copy(text: deliveryText)
                notchCoordinator.setPasteRecovery(
                    makePasteRecoveryContext(
                        text: deliveryText,
                        entryID: entry.id,
                        reason: .couldNotPaste,
                        copiedToClipboard: copied
                    )
                )
                notchCoordinator.showError(copied
                    ? "Could not save history. Transcript copied — ⌘V to paste."
                    : "Could not save history or copy the transcript.", subtype: .paste)
                result.coldContextTask?.cancel()
                return
            }
            feedManager.record(entry)
        }
        // The pending row is not a reminder yet: delivery is about to resolve
        // it, and surfacing it now flashes "Saved" on every normal paste.
        // Relaunch picks it up from history if a crash interrupts delivery.
        guard resultIsStillCurrent() else {
            // Escape (or a sign-out / account switch) landed while the pending
            // row was being written. Nothing was delivered, so honor it like
            // the earlier checks — and roll the row back the way launch
            // recovery does, instead of leaving a marker the next capture
            // would quarantine.
            await dropUndeliveredResult()
            return
        }

        let deliverySession = dictationSession.flatMap { $0.id == dictationID ? $0 : nil }
        deliverySession?.transition(to: .delivering)
        activeLatencyLogger?.mark("pasteStart")
        let deliveryLatencyLogger = activeLatencyLogger
        defer {
            if isSelectionTransform && shouldPaste {
                cursorPasteHint.cancelSelectionEditActivityWatch()
            }
        }
        var streamedOutcome: PasteManager.DeliveryOutcome?
        if liveFieldStreaming.isActive(for: dictationID) {
            switch await liveFieldStreaming.commitFinalText(
                dictationID: dictationID,
                deliveryText: deliveryText,
                targetApplication: targetApplication,
                windowTitle: destinationWindowTitle,
                browserURL: destinationURL,
                stopDeliveryTarget: destination,
                isSelectionTransform: isSelectionTransform,
                copyToClipboard: shouldCopy,
                autoPaste: shouldPaste,
                autoSend: shouldSend,
                captureReceipt: shouldPaste && !shouldSend,
                pasteManager: pasteManager,
                onDispatch: { deliveryLatencyLogger?.mark("pasteDispatched") }
            ) {
            case .deliveredInField(let outcome),
                 .abortedAfterPartialInFieldWrite(let outcome),
                 .cancelledDuringCommit(let outcome):
                streamedOutcome = outcome
            case .fallthroughToStandardDelivery:
                break
            }
        }
        let deliveryOutcome: PasteManager.DeliveryOutcome
        if let streamedOutcome {
            deliveryOutcome = streamedOutcome
        } else {
            deliveryOutcome = await pasteManager.deliverWithOutcome(
                text: deliveryText,
                copyToClipboard: shouldCopy,
                autoPaste: shouldPaste,
                autoSend: shouldSend,
                captureReceipt: shouldPaste && !shouldSend,
                targetApplication: targetApplication,
                windowTitle: destinationWindowTitle,
                browserURL: destinationURL,
                selectedRange: isSelectionTransform ? result.selectedRange : nil,
                expectedSelectedText: isSelectionTransform ? result.exactSelectedText : nil,
                deliveryMode: settingsManager.pasteDeliveryMode,
                deliveryTarget: destination,
                isSelectionTransform: isSelectionTransform,
                // Text is on screen from here; what follows is verification, clipboard handling, and auto-send.
                onDispatch: { [weak self] in
                    deliveryLatencyLogger?.mark("pasteDispatched")
                    if isSelectionTransform && shouldPaste {
                        self?.cursorPasteHint.beginSelectionEditActivityWatch()
                    }
                }
            )
        }
        activeLatencyLogger?.mark("pasteEnd")
        // Its account signed out (or another signed in) during delivery:
        // nothing more runs for it — no personalization, recovery, analytics
        // or history — and the pending row, feed item, marker and audio go.
        if authSessionSuperseded() {
            deliverySession?.transition(to: .cancelled)
            await dropUndeliveredResult()
            return
        }
        // Cancelled (Escape) before anything reached the target: roll back
        // like an undelivered cancel, with no personalization or recovery.
        if !resultIsStillCurrent() && !deliveryOutcome.delivered && !deliveryOutcome.partiallyDelivered {
            deliverySession?.transition(to: .cancelled)
            await dropUndeliveredResult()
            return
        }
        let physicalDeliverySucceeded = shouldSend
            ? deliveryOutcome.sent
            : deliveryOutcome.delivered
        deliverySession?.recordDelivery(evidence: !physicalDeliverySucceeded ? "failed"
            : !shouldPaste ? (shouldCopy ? "copied" : "not_requested")
            : (shouldSend || pasteManager.lastDeliveryVerificationDowngraded) ? "dispatched_unverified" : "verified")
        deliverySession?.transition(to: physicalDeliverySucceeded ? .completed : .failed)
        let deliveryLatencyEvent = activeLatencyLogger?.finish(
            outcome: physicalDeliverySucceeded ? "success" : "failure"
        )
        let qualityTrace = dictationQualityTrace(
            dictationID: dictationID ?? activeDictationID,
            mode: mode,
            result: result,
            targetApplication: targetApplication,
            shouldPaste: shouldPaste,
            shouldCopy: shouldCopy,
            shouldSend: shouldSend,
            resolution: resolvedResolution,
            latencyEvent: deliveryLatencyEvent,
            deliveredText: finalText,
            deliveryWordBoundary: deliveryWordBoundary
        )
        let appliedStylePolicy = StyleDeliveryProvenanceResolver.appliedPolicyAtDelivery(
            provenance: result.styleApplicationProvenance,
            localPostProcessedText: result.text,
            resolvedText: resolvedText,
            requestedDeliveryText: deliveryText,
            stageTrace: styleDeliveryStageTrace,
            deliveryOutcome: deliveryOutcome
        )
        let contextPersonalizationExposure = result.contextPacket?.personalizationExposure?
            .recordingConsumers(
                localRepair: result.contextEntityRepairProvenance,
                cloudSubmission: resolvedResolution.cleanup.contextPersonalizationCloudSubmission
            )
        _ = await deliveryPersonalizationRouter.route(DeliveryPersonalizationRequest(
            deliveryOutcome: deliveryOutcome,
            autoPasteRequested: shouldPaste,
            autoSendRequested: shouldSend,
            copiedToClipboard: deliveryOutcome.copiedToClipboard,
            selectionTransformUsed: isSelectionTransform,
            targetApplication: targetApplication,
            surface: result.contextPacket?.surface ?? SurfaceClassifier.classify(
                appName: result.targetApp ?? targetApplication?.localizedName,
                bundleId: result.targetBundleId ?? targetApplication?.bundleIdentifier,
                windowTitle: result.windowTitle,
                browserURL: result.browserURL,
                focusedFieldContent: result.focusedFieldContent
            ),
            windowTitle: result.windowTitle,
            browserURL: result.browserURL,
            rawTranscript: result.rawTranscript,
            contextPacket: result.contextPacket,
            personalizationExposure: contextPersonalizationExposure,
            qualityTrace: qualityTrace,
            boostAudit: result.vocabularyBoostAudit,
            confidence: qualityTrace.confidence,
            appliedStylePolicy: appliedStylePolicy,
            transcriptionLanguage: result.transcriptionLanguage,
            isStillCurrent: { !authSessionSuperseded() }
        ))
        // Its account left while personalization ran: no recovery, analytics
        // or history for it.
        if authSessionSuperseded() {
            await dropUndeliveredResult()
            return
        }
        let textWasDelivered = deliveryOutcome.delivered
        let textWasSent = deliveryOutcome.sent
        let delivered = shouldSend ? textWasSent : textWasDelivered
        let actualAutoPasted = shouldPaste && deliveryOutcome.verification == .verified
        let actualAutoSent = shouldSend && textWasSent
        let actualCopiedToClipboard = deliveryOutcome.copiedToClipboard
        entry.autoPasted = actualAutoPasted
        entry.autoSent = actualAutoSent
        entry.copiedToClipboard = actualCopiedToClipboard
        entry.deliveryVerification = deliveryOutcome.verification.rawValue
        entry.deliveryTargetBundleId = includeContextMetadata
            ? (deliveryOutcome.targetBundleIdentifier ?? destinationBundleID) : nil
        entry.deliveryRecoveryDismissed = !deliveryOutcome.verification.needsRecovery
            && !(shouldSend && !textWasSent)
        if preparedBeforeDelivery {
            dataStore.saveChanges()
            updatePendingDeliveryRecovery(afterDelivering: entry)
        }
        guard resultIsStillCurrent() else {
            // An account that left gets nothing committed, even if delivered.
            if authSessionSuperseded() {
                await dropUndeliveredResult()
                return
            }
            clearProcessingNotchIfSuperseded()
            if textWasDelivered || deliveryOutcome.partiallyDelivered {
                if deliveryOutcome.partiallyDelivered {
                    let copiedRecovery = deliveryOutcome.copiedToClipboard
                    entry.copiedToClipboard = copiedRecovery
                    analyticsManager.capture("dictation_partial_delivery_committed_after_cancel", properties: [
                        "copied_recovery": copiedRecovery,
                        "mode": mode.rawValue,
                        "word_count": wordCount
                    ])
                } else {
                    analyticsManager.capture("dictation_delivery_committed_after_cancel", properties: [
                        "auto_pasted": actualAutoPasted,
                        "auto_sent": actualAutoSent,
                        "mode": mode.rawValue,
                        "word_count": wordCount
                    ])
                }
                // Delivery is irreversible. Durably hand off history/audio
                // before removing the recovery marker; cancellation owns this
                // outer finalizer until the handoff completes.
                guard await prepareHandoffIfNeeded() else {
                    result.coldContextTask?.cancel()
                    return
                }
                if authSessionSuperseded() {
                    await dropUndeliveredResult()
                    return
                }
                let persistenceTask = Task { @MainActor in
                    await self.persistCompletedDictation(
                        entry: entry,
                        result: result,
                        resolvedText: resolvedText,
                        deliveredText: deliveredText,
                        autoPasted: entry.autoPasted == true,
                        autoSent: entry.autoSent == true,
                        copiedToClipboard: entry.copiedToClipboard == true,
                        includeContextMetadata: includeContextMetadata,
                        shouldPersistAudio: shouldPersistAudio,
                        authSessionGuard: .requireSession(startingAuthSessionID),
                        ownerSessionID: startingAuthSessionID,
                        captureRecoveryID: captureRecoveryID
                    )
                }
                let persistenceOutcome = await persistenceTask.value
                if authSessionSuperseded() {
                    await rollbackSupersededDelivery(outcome: persistenceOutcome)
                    return
                }
                if persistenceOutcome.committed {
                    await clearOwnedActiveCapture(id: captureRecoveryID)
                    if !preparedBeforeDelivery {
                        updatePendingDeliveryRecovery(afterDelivering: entry)
                    }
                }
            } else {
                result.coldContextTask?.cancel()
                await discardUndeliveredCapture()
            }
            _ = activeLatencyLogger?.finish(outcome: "cancelled")
            activeLatencyLogger = nil
            return
        }
        // From here on the resolved delivery outcome owns persistence and
        // recovery cleanup. Escape must not tear down its recorder/file state
        // while terminal analytics and history are being committed.
        dictationFinalizationCommitted = true
        activeLatencyLogger = nil

        // Opportunistically harvest a voice sample for the meeting diarizer, but
        // only once this result has survived cancellation ownership checks.
        PassiveVoiceEnrollment.handleDictationFinished(
            recordingURL: result.recordingURL,
            audioRetentionAllowed: shouldPersistAudio
        )
        whisperRecipientMatchIfRepaired(rawTranscript: result.rawTranscript, finalText: finalText, context: result.contextPacket)

        let progressEvents = statsTracker.record(wordCount: wordCount)
        streakTracker.recordDictation()
        let totalDictationsLifetime = statsTracker.totalDictations
        let isFirstDictation = totalDictationsLifetime == 1

        analyticsManager.capture("dictation_completed", properties: activeDictationAnalyticsProperties([
            "auto_paste_enabled": shouldPaste,
            "auto_send_enabled": shouldSend,
            "auto_pasted": actualAutoPasted,
            "auto_sent": actualAutoSent,
            "captured_duration_ms": result.captureDiagnostics?.durationMilliseconds as Any,
            "captured_sample_count": result.captureDiagnostics?.sampleCount as Any,
            "cloud_processing_enabled": settingsManager.cloudProcessingEnabled,
            "copy_to_clipboard_enabled": shouldCopy,
            "delivery_verification_downgraded": deliveryOutcome.verification.isDispatchedWithoutConfirmation,
            "delivery_verification": deliveryOutcome.verification.rawValue,
            "delivery_unconfirmed_reason": deliveryOutcome.unconfirmedReason?.rawValue as Any,
            "delivery_target_bundle_id": entry.deliveryTargetBundleId as Any,
            "copied_to_clipboard": deliveryOutcome.copiedToClipboard,
            "duration_ms": Int(result.duration * 1000),
            "duration_seconds": result.duration,
            "is_first_dictation": isFirstDictation,
            "mode": mode.rawValue,
            "model": settingsManager.selectedModelId,
            "paste_delivery_mode": settingsManager.pasteDeliveryMode.rawValue,
            "selection_transform_used": isSelectionTransform,
            "total_dictations_lifetime": totalDictationsLifetime,
            "word_count": wordCount
        ]))
        analyticsManager.incrementSessionDictationCount()
        if let audit = result.vocabularyBoostAudit {
            // One event per replacement decision, counts and scores only —
            // the terms themselves never leave the device.
            for decision in audit.decisions {
                analyticsManager.capture("vocabulary_boost_decision", properties: [
                    "outcome": decision.outcome.rawValue,
                    "guarded_term": decision.guarded,
                    "term_source": decision.source.rawValue,
                    "original_was_real_word": decision.originalWasRealWord,
                    "original_score": decision.originalScore,
                    "replacement_score": decision.replacementScore as Any,
                    "mode": mode.rawValue
                ])
            }
        }
        // Usage is counted for the account that recorded it, while signed in.
        if Self.allowsCloudProcessingForCapture(
            captureSessionID: startingAuthSessionID,
            currentSessionID: authManager.activeSessionID,
            isLoggedIn: authManager.isLoggedIn
        ), let usageSessionID = startingAuthSessionID {
            Task { [weak self] in
                guard let self, self.authManager.activeSessionID == usageSessionID else { return }
                await self.convexClient.recordDictationUsage(wordCount: wordCount, expectedSessionID: usageSessionID)
            }
        }
        if isFirstDictation {
            analyticsManager.capture("first_dictation_completed", properties: activeDictationAnalyticsProperties([
                "captured_duration_ms": result.captureDiagnostics?.durationMilliseconds as Any,
                "captured_sample_count": result.captureDiagnostics?.sampleCount as Any,
                "duration_ms": Int(result.duration * 1000),
                "model": settingsManager.selectedModelId,
                "word_count": wordCount
            ]))
        }

        if deliveryOutcome.verification == .unverified {
            presentUnconfirmedDelivery(deliveryOutcome, text: deliveryText, entryID: entry.id)
        } else if delivered {
            let completionMessage: String
            if shouldPaste {
                completionMessage = shouldSend ? "Sent!" : "Pasted!"
            } else if shouldCopy {
                completionMessage = "Copied!"
            } else {
                completionMessage = "Done"
            }
            let cleanupFellBack = resolvedResolution.cleanup.status == .fallbackLocal
                && resolvedResolution.cleanup.attempted
            if keepWorkflowVisible {
                if cleanupFellBack, settingsManager.recoverableDictationIssueNoticesEnabled {
                    notchCoordinator.showNotice(
                        NotchOverlayState.Notice(
                            title: completionMessage,
                            detail: "Cloud cleanup unavailable — used local cleanup.",
                            icon: "icloud.slash"
                        ),
                        timeout: .seconds(5)
                    )
                } else if shouldPaste {
                    // Paste confirmations flash by the cursor, where the user
                    // is already looking, instead of holding the notch open.
                    notchCoordinator.setState(.idle)
                    if isSelectionTransform,
                       let originalSelectedText = result.exactSelectedText,
                       !originalSelectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if cursorPasteHint.consumeSawUserActivitySinceDispatch() {
                            cursorPasteHint.showConfirmation("Selection edited")
                        } else {
                            presentSelectionTransformUndoPill(
                                PendingSelectionTransformUndo(
                                    originalText: originalSelectedText,
                                    deliveredText: deliveryText,
                                    originalRange: result.selectedRange,
                                    targetApplication: targetApplication,
                                    deliveryTarget: destination,
                                    windowTitle: destinationWindowTitle,
                                    browserURL: destinationURL,
                                    expectedSessionID: startingAuthSessionID
                                )
                            )
                        }
                    } else {
                        cursorPasteHint.showConfirmation(shouldSend ? "Sent" : "Pasted")
                    }
                } else {
                    notchCoordinator.showDone(completionMessage)
                }
            } else {
                notchCoordinator.setState(.idle)
            }
            if let event = progressEvents.first {
                notchCoordinator.triggerExpression(event)
            }
        } else {
            let copiedFallback = deliveryOutcome.copiedToClipboard
            entry.copiedToClipboard = actualCopiedToClipboard || copiedFallback
            var properties: [String: Any] = [
                "auto_paste_enabled": shouldPaste,
                "copy_to_clipboard_enabled": shouldCopy,
                "mode": mode.rawValue,
                "copied_fallback": copiedFallback,
                "delivery_outcome": copiedFallback ? "copied_fallback" : "undelivered",
                "failure_severity": copiedFallback ? "recoverable" : "blocking",
                "paste_delivery_mode": settingsManager.pasteDeliveryMode.rawValue,
                "target_bundle_id": (deliveryOutcome.targetBundleIdentifier ?? destinationBundleID) as Any
            ]
            if let failureType = pasteFailureAnalyticsValue() {
                properties["failure_type"] = failureType
            }
            analyticsManager.capture(
                shouldSend && textWasDelivered && !textWasSent
                    ? "dictation_send_failed"
                    : (copiedFallback ? "dictation_delivery_recovered" : "dictation_delivery_failed"),
                properties: properties
            )
            if shouldSend && textWasDelivered && !textWasSent {
                presentPastedButNotSent(copiedFallback: copiedFallback, text: deliveryText, entryID: entry.id)
            } else {
                handlePasteFailurePresentation(copiedFallback: copiedFallback, text: deliveryText, entryID: entry.id)
            }
        }

        guard await prepareHandoffIfNeeded() else {
            result.coldContextTask?.cancel()
            return
        }
        if authSessionSuperseded() {
            await dropUndeliveredResult()
            return
        }
        let persistenceTask = Task { @MainActor in
            await self.persistCompletedDictation(
                entry: entry,
                result: result,
                resolvedText: resolvedText,
                deliveredText: deliveredText,
                autoPasted: entry.autoPasted == true,
                autoSent: entry.autoSent == true,
                copiedToClipboard: entry.copiedToClipboard == true,
                includeContextMetadata: includeContextMetadata,
                shouldPersistAudio: shouldPersistAudio,
                authSessionGuard: .requireSession(startingAuthSessionID),
                ownerSessionID: startingAuthSessionID,
                captureRecoveryID: captureRecoveryID
            )
        }
        let persistenceOutcome = await persistenceTask.value
        if authSessionSuperseded() {
            await rollbackSupersededDelivery(outcome: persistenceOutcome)
            return
        }
        if persistenceOutcome.committed {
            if suppressAutoPaste {
                runawayGuard.lastAutoStopSavedToHistory = true
            }
            await clearOwnedActiveCapture(id: captureRecoveryID)
            // Without a pending row, history only gains this entry now.
            if !preparedBeforeDelivery {
                updatePendingDeliveryRecovery(afterDelivering: entry)
            }
        }
    }

    private func dictationQualityTrace(
        dictationID: String?,
        mode: DictationMode,
        result: TranscriptionResult,
        targetApplication: NSRunningApplication?,
        shouldPaste: Bool,
        shouldCopy: Bool,
        shouldSend: Bool,
        resolution: DeliveredTextResolution,
        latencyEvent: PerformanceExperiments.DictationLatencyEvent?,
        deliveredText: String,
        deliveryWordBoundary: WordBoundaryGuard.Outcome
    ) -> DictationQualityTrace {
        let targetBundleId = result.targetBundleId ?? targetApplication?.bundleIdentifier
        let surfaceKind = result.contextPacket?.surface.kind.rawValue
            ?? SurfaceClassifier.classify(
                appName: result.targetApp ?? targetApplication?.localizedName,
                bundleId: targetBundleId,
                windowTitle: result.windowTitle,
                browserURL: result.browserURL
            ).kind.rawValue
        let confidence = DictationConfidenceEngine.evaluate(DictationConfidenceEngine.Input(
            captureDiagnostics: result.captureDiagnostics,
            recognitionDiagnostics: result.recognitionDiagnostics,
            segmentRecoveryTrace: result.segmentRecoveryTrace,
            rawTranscript: result.rawTranscript,
            postProcessingTrace: result.postProcessingTrace,
            contextPacket: result.contextPacket,
            cleanup: resolution.cleanup,
            transform: resolution.transform,
            selectionTransformUsed: resolution.selectionTransformUsed,
            targetBundleId: targetBundleId,
            windowTitle: result.windowTitle,
            browserURL: result.browserURL,
            pasteDeliveryMode: settingsManager.pasteDeliveryMode,
            shouldPaste: shouldPaste,
            shouldCopy: shouldCopy,
            shouldSend: shouldSend
        ))

        // Text-free word-boundary summary: which layers had to restore or
        // reject fused or split words, and how long the longest delivered
        // token is.
        var wordBoundaryStages = result.postProcessingTrace?.wordBoundaryGuardStages ?? []
        var wordBoundarySpans = result.postProcessingTrace?.wordBoundaryRestoredSpanCount ?? 0
        var wordBoundaryShreds = result.postProcessingTrace?.wordBoundaryShreddedSpanCount ?? 0
        if resolution.cleanup.wordBoundaryCandidateRejected {
            wordBoundaryStages.append("cloud")
            wordBoundarySpans += max(resolution.cleanup.wordBoundaryFusedSpanCount, 1)
        }
        if deliveryWordBoundary.changedText {
            wordBoundaryStages.append("delivery")
            wordBoundarySpans += deliveryWordBoundary.restoredSpanCount
            wordBoundaryShreds += deliveryWordBoundary.shreddedSpanCount
        }

        return DictationQualityTrace(
            dictationID: dictationID,
            mode: mode.rawValue,
            model: settingsManager.selectedModelId,
            targetBundleId: targetBundleId,
            surfaceKind: surfaceKind,
            pasteDeliveryMode: settingsManager.pasteDeliveryMode.rawValue,
            autoPaste: shouldPaste,
            autoSend: shouldSend,
            copyToClipboard: shouldCopy,
            cloudProcessingEnabled: settingsManager.cloudProcessingEnabled,
            lowLatencyMode: settingsManager.lowLatencyMode,
            selectionTransformUsed: resolution.selectionTransformUsed,
            cleanup: resolution.cleanup,
            transform: resolution.transform,
            confidence: confidence,
            boostCounts: result.vocabularyBoostAudit?.counts ?? .zero,
            latencies: DictationQualityTrace.Latencies(event: latencyEvent),
            wordBoundaryRestoredSpanCount: wordBoundarySpans,
            wordBoundaryShreddedSpanCount: wordBoundaryShreds,
            wordBoundaryGuardStages: wordBoundaryStages,
            maxTokenLettersBucket: DictationQualityTrace.tokenLettersBucket(
                WordBoundaryGuard.longestSpacedScriptLetterToken(in: deliveredText)
            )
        )
    }

    // MARK: - Incoming URLs

    func handleIncomingURL(_ url: URL) async {
        analyticsManager.captureMarketingAttribution(from: url, source: "incoming_url")

        if AuthManager.isAuthCompletionHandoffURL(url) {
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        if url.host == AuthManager.callbackHost {
            let didAuthenticate = await authManager.handleCallback(url: url)
            if didAuthenticate {
                await completeSignIn(source: "url_scheme")
            }
            return
        }

        if await billingCheckout.handleReturnURL(url) {
            return
        }

        if let setupLink = SetupDeepLinkParser.parse(url) {
            NSApp.activate(ignoringOtherApps: true)
            await handleSetupDeepLink(setupLink)
            return
        }

        if url.host?.lowercased() == "commands",
           url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() == "connect" {
            NSApp.activate(ignoringOtherApps: true)
            if case .failure(let err) = commandPairingCoordinator.handleDeepLinkURL(url) {
                NSLog("[Commands] Command pairing deep link failed: \(err.message)")
                showCommandWebhookSettings()
            }
            return
        }

        if isOnboardingDeepLink(url) {
            NSApp.activate(ignoringOtherApps: true)
            if isVoiceProfileDeepLink(url) {
                // Voice ID moved out of onboarding — it lives in meeting settings.
                showPrimaryWindow(selectedTab: .meetings)
            } else {
                reopenOnboarding()
            }
            analyticsManager.capture(
                OnboardingAnalytics.Event.deepLinkOpened.rawValue,
                properties: OnboardingAnalytics.properties(
                    context: .preSession(),
                    additional: ["entry_point": "deep_link"]
                )
            )
            return
        }

        return
    }

    private func handleSetupDeepLink(_ setupLink: SetupDeepLink) async {
        // Only redeem setup links against Resonant's hosted server.
        guard SelfHostEndpointConfig.origin(of: setupLink.serverURL)
                == SelfHostEndpointConfig.origin(of: SelfHostEndpointConfig.defaultServerURL)
        else {
            NSLog("[CloudBackup] Ignoring setup link with non-Resonant server: \(setupLink.serverURL)")
            return
        }

        let serverURL = SelfHostEndpointConfig.defaultServerURL
        let client = CloudBackupClient()
        let deviceName = Host.current().localizedName ?? "Mac"
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let macosVersion = ProcessInfo.processInfo.operatingSystemVersionString
        do {
            let health = try await client.checkHealth(baseURL: serverURL)
            guard health.ok && health.d1Connected else { return }
            let redeemed = try await client.redeemDeviceSetupToken(
                baseURL: serverURL,
                token: setupLink.token,
                deviceName: deviceName,
                appVersion: appVersion,
                macosVersion: macosVersion
            )
            guard redeemed.ok else {
                NSLog("[CloudBackup] Setup deep link server returned ok=false; ignoring.")
                return
            }

            if let redeemedDeviceID = redeemed.device?.id, !redeemedDeviceID.isEmpty {
                SelfHostEndpointConfig.saveRegisteredDeviceID(
                    redeemedDeviceID,
                    forServerURL: serverURL,
                    accountEmail: redeemed.accountEmail ?? authManager.userEmail
                )
            }
            if let latest = redeemed.latestBackup {
                WebUIBridge.applyRestoredBundle(latest.bundle, appState: self)
                Defaults[.lastCloudBackupSnapshotID] = latest.id
                Defaults[.lastCloudBackupTimestamp] = latest.createdAt
                Defaults[.lastCloudBackupByteSize] = latest.byteSize
            }
            showPrimaryWindow(selectedTab: .account)
        } catch {
            NSLog("[CloudBackup] Setup deep link redemption failed: \(error.localizedDescription)")
        }
    }

    private func isOnboardingDeepLink(_ url: URL) -> Bool {
        let host = url.host?.lowercased()
        let path = url.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        return host == "onboarding" || path == "onboarding"
    }

    private func isVoiceProfileDeepLink(_ url: URL) -> Bool {
        let pathComponents = url.pathComponents
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() }
            .filter { !$0.isEmpty }
        let routeParts = ([url.host?.lowercased()].compactMap { $0 } + pathComponents)
        return routeParts.contains("voice-profile")
            || routeParts.contains("voice-id")
            || routeParts.contains("voice")
    }

    func signOut(source: String = "settings") async {
        analyticsManager.capture("auth_signed_out", properties: ["source": source])
        pendingLoginSource = "settings"
        authWindowController.dismiss()
        authManager.logout()
        syncProfileAvatar()
        analyticsManager.resetIdentity()
        syncSentryRuntimeConfiguration()
        await convexClient.syncStatus()
        refreshPremiumFeatureAccess()
    }

    @discardableResult
    func clearWorkspace() async -> Bool {
        guard !isClearingWorkspace else { return false }
        isClearingWorkspace = true
        workspaceClearCount += 1
        // A cleared workspace shouldn't quietly fill back up from Granola.
        KeychainHelper.delete(key: ExternalImporter.granolaKeychainKey)
        retireInFlightAudioStartsForTerminalLifecycle(reason: "workspace_clear")
        audioWarmUpRecoveryCoordinator.cancelPendingActivation()
        audioRecorder.teardownWarmSession()
        setLowLatencyWarmActivity(false)
        analyticsManager.capture("workspace_cleared")
        let shouldRestartHotMic = settingsManager.hotMicEnabled

        // Stop every producer before establishing the file/DB clear boundary.
        // Each API below joins work that was admitted before it suspended new
        // writes, so nothing can repopulate a successfully cleared store.
        await ambientContextCollector.stopAndWait(finalizePendingSnapshot: false)
        await quiesceCaptureForWorkspaceClear()
        await hotMicManager.stopAndWait()
        if let meetingRecorderManager {
            await meetingRecorderManager.prepareForWorkspaceClear()
            await meetingNoteAutosaver.stopAndWait(for: meetingRecorderManager.notepad)
        }
        await cancelAllMeetingSummaryTasksAndWait()
        await appleNotesSyncManager.resetForWorkspaceClear()
        await localMeetingSyncManager.stopAndDrain(forWorkspaceClear: true)
        correctionFlushTask?.cancel()
        await correctionFlushTask?.value
        correctionFlushTask = nil
        await personalizationOutcomeSetupCoordinator.quiesceForWorkspaceClear()
        await deliveryPersonalizationRouter.quiesceForWorkspaceClear()
        await PassiveVoiceEnrollment.cancelAndWait()
        await journalGenerationDebouncer.cancelAllAndWait()
        await memoDistillationDebouncer.cancelAllAndWait()
        await memoTitleDebouncer.cancelAllAndWait()
        await dictionaryStore.quiesceForWorkspaceClear()
        await personalizationMemoryStore.quiesceForWorkspaceClear()
        await activityStreamWriter.quiesceForWorkspaceClear()
        await memoryPendingExtractionQueue.clearAll()
        await memoryExtractionRouter.cancelAllInFlight()
        guard await memoryReconciler.quiesceForWorkspaceClear() else {
            await resumeRuntimeAfterWorkspaceClear(
                shouldRestartHotMic: shouldRestartHotMic,
                abortWorkspaceBoundary: true,
                rebuildAmbientMirror: true
            )
            notchCoordinator.showError(
                "Workspace could not be cleared because the memory index is busy in another process.",
                subtype: .generic
            )
            return false
        }
        // Imports stop admitting writes once isClearingWorkspace is set; join
        // any write already under way (bounded, a chunk takes well under a second).
        for _ in 0..<600 where importWritesInFlight > 0 {
            try? await Task.sleep(for: .milliseconds(50))
        }

        guard await workspaceSyncEngine.prepareForWorkspaceClear() else {
            await resumeRuntimeAfterWorkspaceClear(
                shouldRestartHotMic: shouldRestartHotMic,
                abortWorkspaceBoundary: true,
                rebuildAmbientMirror: true
            )
            notchCoordinator.showError(
                "Workspace could not be cleared because an import mirror could not be removed.",
                subtype: .generic
            )
            return false
        }

        guard let recoverySnapshot = await recoveryStore.snapshotActiveCaptureMarker() else {
            await resumeRuntimeAfterWorkspaceClear(
                shouldRestartHotMic: shouldRestartHotMic,
                abortWorkspaceBoundary: true,
                rebuildAmbientMirror: true
            )
            notchCoordinator.showError(
                "Workspace could not be cleared because recovery metadata could not be secured.",
                subtype: .generic
            )
            return false
        }

        guard await prepareCaptureRecoveryForWorkspaceClear() else {
            _ = await recoveryStore.restoreActiveCaptureMarker(recoverySnapshot)
            await refreshActiveCaptureRecoveryReservation()
            await resumeRuntimeAfterWorkspaceClear(
                shouldRestartHotMic: shouldRestartHotMic,
                abortWorkspaceBoundary: true,
                rebuildAmbientMirror: true
            )
            notchCoordinator.showError(
                "Workspace could not be cleared because recovery cleanup could not be prepared.",
                subtype: .generic
            )
            return false
        }

        guard await dataStore.clearWorkspaceData(commitDeletions: localMeetingSyncManager.commitWorkspaceClear) else {
            let markerRestored = await recoveryStore.restoreActiveCaptureMarker(recoverySnapshot)
            await refreshActiveCaptureRecoveryReservation()
            await resumeRuntimeAfterWorkspaceClear(
                shouldRestartHotMic: shouldRestartHotMic,
                abortWorkspaceBoundary: true,
                rebuildAmbientMirror: true
            )
            notchCoordinator.showError(
                markerRestored
                    ? "Workspace could not be cleared. Your existing data was kept."
                    : "Workspace could not be cleared, and recovery metadata needs attention.",
                subtype: .generic
            )
            return false
        }
        await deliveryPersonalizationRouter.completeWorkspaceClear()

        let recoveryFilesCleared = await recoveryStore.purgeOrphanedCaptureFiles(
            keepingAudioPath: nil,
            preservingPendingDiscardAudio: false
        )
        // The whole workspace is gone, so no queued discard is owed anymore.
        let pendingDiscardsCleared = await recoveryStore.clearPendingDiscards()
        if pendingDiscardsCleared {
            hasQueuedPendingDiscards = false
        }
        var recoveryMarkerCleared = false
        if recoveryFilesCleared {
            recoveryMarkerCleared = await recoveryStore.clearActiveCapture()
        }
        if recoveryMarkerCleared {
            launchInterruptedCaptureTarget = .none
            interruptedCaptureRecoveryInterruptedByClear = false
            interruptedCaptureRecoveryDeferredForUnknownOwner = false
            if pendingDiscardsCleared {
                interruptedCaptureRecoveryDidRun = true
            }
        } else if !interruptedCaptureRecoveryDidRun {
            interruptedCaptureRecoveryInterruptedByClear = true
        }
        retryableDictationCapture = nil
        await refreshActiveCaptureRecoveryReservation()

        await personalizationMemoryStore.clearPersonalizationMemory()
        wordLearningPromptCoordinator.clear()
        dictionaryStore.clearWorkspaceData()
        await memoManager.clearWorkspaceData()
        feedManager.clearWorkspaceData()
        pendingDeliveryRecoveryID = nil
        journalManager.clearWorkspaceData()
        await archiveWriter.clearWorkspaceData()
        await activityStreamWriter.clearWorkspaceData()
        await memoryPendingExtractionQueue.clearAll()
        await memoryExtractionRouter.cancelAllInFlightAndWipeBudget()
        let memoryCleared = await memoryReconciler.clearForWorkspaceWipe()
        statsTracker.clearWorkspaceData()
        streakTracker.clearWorkspaceData()
        var voiceEnrollmentCleared = true
        do {
            try MeetingVoiceProfileStore().deleteEnrollment()
        } catch {
            voiceEnrollmentCleared = false
            print("[Privacy] Failed to delete voice enrollment during workspace clear: \(error)")
        }
        var voiceprintVaultCleared = true
        do {
            try MeetingVoiceprintVault().deleteAll()
            invalidatePersonMergeUndos()
            voiceprintSuggestionService.invalidateCache()
        } catch {
            voiceprintVaultCleared = false
            print("[Privacy] Failed to delete voiceprint vault during workspace clear: \(error)")
            _ = await refreshMemoryIdentityResolution()
        }
        await MeetingRecorderManager.sweepOrphanedMeetingAudioDirectoryOffMain(excludingActiveSessionID: nil)
        let recoveryAppSupportRoot = archiveWriter.appSupportRoot
        MeetingScreenThumbnailStore.clearAll(appSupportRoot: recoveryAppSupportRoot)
        let recoveredAudioCleared = await Task.detached(priority: .utility) {
            MeetingRecorderManager.clearRecoveredMeetingAudioDirectory(
                appSupportRoot: recoveryAppSupportRoot
            )
        }.value

        selectedMemoID = nil
        selectedFeedItemID = nil
        selectedJournalReviewDate = nil

        await workspaceSyncEngine.finishWorkspaceClear()
        await resumeRuntimeAfterWorkspaceClear(
            shouldRestartHotMic: shouldRestartHotMic,
            abortWorkspaceBoundary: false,
            rebuildAmbientMirror: false,
            resumeMemoryReconciler: memoryCleared
        )

        let voiceprintsCleared = voiceEnrollmentCleared && voiceprintVaultCleared
        let fullyCleared = recoveryFilesCleared
            && recoveryMarkerCleared
            && pendingDiscardsCleared
            && memoryCleared
            && voiceprintsCleared
            && recoveredAudioCleared
        if fullyCleared {
            notchCoordinator.showDone("Workspace cleared")
        } else if !memoryCleared {
            notchCoordinator.showError(
                "Workspace data was cleared, but part of the local memory index could not be removed. Memory reads remain paused until cleanup succeeds.",
                subtype: .generic
            )
        } else if !voiceprintsCleared {
            notchCoordinator.showError(
                "Workspace data was cleared, but local voiceprint files could not be fully removed. Please try again.",
                subtype: .generic
            )
        } else {
            notchCoordinator.showError(
                "Workspace data was cleared, but one recording could not be removed. Resonant will retry on restart.",
                subtype: .generic
            )
        }
        return fullyCleared
    }

    private func resumeRuntimeAfterWorkspaceClear(
        shouldRestartHotMic: Bool,
        abortWorkspaceBoundary: Bool,
        rebuildAmbientMirror: Bool,
        resumeMemoryReconciler: Bool = true
    ) async {
        activityStreamWriter.resumeAfterWorkspaceClear()
        dictionaryStore.resumeAfterWorkspaceClear()
        personalizationMemoryStore.resumeAfterWorkspaceClear()
        await deliveryPersonalizationRouter.resumeAfterWorkspaceClear()
        personalizationOutcomeSetupCoordinator.resumeAfterWorkspaceClear()

        if abortWorkspaceBoundary {
            await workspaceSyncEngine.abortWorkspaceClear()
            await memoryReconciler.resumeAfterAbortedWorkspaceClear()
            await memoryExtractionRouter.resumeAfterWorkspaceClear()
        } else if resumeMemoryReconciler {
            await memoryReconciler.resumeAfterCompletedWorkspaceClear()
            await memoryExtractionRouter.resumeAfterWorkspaceClear()
        }
        if rebuildAmbientMirror {
            await activityStreamWriter.bootstrapAmbientFiles(using: dataStore)
        }
        meetingRecorderManager?.finishWorkspaceClear()
        isClearingWorkspace = false
        localMeetingSyncManager.finishWorkspaceClear()

        // Sleep/wake owns restoration while asleep, and shutdown is terminal.
        // Internal stores still leave their clear boundary above, but no audio
        // or background producer is resurrected here in either state.
        guard allowsRuntimeServiceRestoration else { return }

        await workspaceSyncEngine.start()
        guard allowsRuntimeServiceRestoration else { return }
        syncLocalPhoneSyncState()
        rewarmIfLowLatency()
        syncAmbientContextState()
        syncMeetingDetectionState()
        if shouldRestartHotMic {
            await restoreHotMicIfModelReadyOrDefer()
        }
    }

    private func quiesceCaptureForWorkspaceClear() async {
        // A start still in its check never opens the mic, and launch recovery
        // stops at its next step (cancelled first, so a start waiting on it
        // wakes at once).
        _ = cancelStartPreflightIfPending()
        activeInterruptedCaptureRecoveryTask?.task.cancel()
        if isRecording || isStartingRecording || isFinishingCapture {
            await cancelRecording(reason: "workspace_clear", shouldTrackCancellation: false)
        }
        if let recovery = activeInterruptedCaptureRecoveryTask {
            _ = await recovery.task.value
            if activeInterruptedCaptureRecoveryTask?.id == recovery.id {
                activeInterruptedCaptureRecoveryTask = nil
            }
        }
        if let hotkeyStart = activeHotkeyStartTask {
            await hotkeyStart.task.value
            if activeHotkeyStartTask?.id == hotkeyStart.id {
                activeHotkeyStartTask = nil
            }
        }
        if let lateRecovery = activeInterruptedCaptureRecoveryTask {
            lateRecovery.task.cancel()
            _ = await lateRecovery.task.value
            if activeInterruptedCaptureRecoveryTask?.id == lateRecovery.id {
                activeInterruptedCaptureRecoveryTask = nil
            }
        }

        if let retirement = activeCaptureFinalizationRetirement {
            await retirement.wait()
        }
        if let result = activeCaptureResultTask {
            await result.task.value
            if activeCaptureResultTask?.id == result.id {
                activeCaptureResultTask = nil
            }
        }
        if let quiescenceTask = captureCancellationQuiescenceTask {
            await quiescenceTask.value
        }
    }

    private func prepareCaptureRecoveryForWorkspaceClear() async -> Bool {
        switch await recoveryStore.loadActiveCaptureResult() {
        case .missing:
            return true
        case .loaded(let recovery):
            return await recoveryStore.markActiveCaptureForDiscard(id: recovery.id)
        case .unreadable:
            // An unreadable marker cannot safely be rewritten. Removing only
            // the marker before the DB clear makes any surviving CAF an orphan
            // that launch cleanup deletes; it can never be interpreted as a
            // persist transaction and resurrect cleared history.
            return await recoveryStore.clearActiveCapture()
        }
    }

    private func refreshActiveCaptureRecoveryReservation() async {
        hasQueuedPendingDiscards = !(await recoveryStore.loadPendingDiscards()).isEmpty
        switch await recoveryStore.loadActiveCaptureResult() {
        case .missing:
            activeCaptureRecoveryID = nil
            activeCaptureShouldPersistAudio = nil
            hasUnreadableActiveCaptureRecovery = false
            switch launchInterruptedCaptureTarget {
            case .marker, .unreadable:
                launchInterruptedCaptureTarget = .none
            case .none, .unreserved:
                break
            }
        case .loaded(let recovery):
            activeCaptureRecoveryID = recovery.id
            activeCaptureShouldPersistAudio = recovery.shouldPersistAudio
            hasUnreadableActiveCaptureRecovery = false
        case .unreadable:
            activeCaptureRecoveryID = nil
            activeCaptureShouldPersistAudio = nil
            hasUnreadableActiveCaptureRecovery = true
        }
    }

    // MARK: - Audio level

    private func handleAudioLevel(_ level: Float) {
        guard isRecording || isStartingRecording else { return }
        liveAudioLevel = level
        updateRecordingAudioFeedback(level: level)
        recordRunawayGuardLevel(level)

        if case .recording(let mode, _, _) = notchCoordinator.state {
            notchCoordinator.setState(.recording(mode: mode, level: level, elapsed: recordingElapsed))
        }
    }

    private func handleDeadCaptureRestart(recovered: Bool, mode: DictationMode) {
        analyticsManager.capture("dictation_capture_restarted", properties: activeDictationAnalyticsProperties([
            "recovered": recovered,
            "mode": mode == .memo ? "memo" : "dictation"
        ]))
        guard recovered, isRecording || isStartingRecording else { return }
        notchCoordinator.recordingHint = "Microphone dropped out and was reconnected. A moment may be missing."
    }

    private func resetRecordingAudioFeedback() {
        recordingMicrophoneUnavailable = false
        lowAudioWarningTask?.cancel()
        lowAudioWarningTask = nil
        hasDetectedRecordingAudio = false
        recordingLevelWindow.reset()
        recordingHintIsNoiseBed = false
        notchCoordinator.recordingHint = nil
    }

    private func clearRecordingAudioFeedback() {
        liveAudioLevel = 0
        recordingMicrophoneUnavailable = false
        lowAudioWarningTask?.cancel()
        lowAudioWarningTask = nil
        notchCoordinator.recordingHint = nil
    }

    private func scheduleLowAudioWarning(mode: DictationMode) {
        lowAudioWarningTask?.cancel()
        lowAudioWarningTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1800))
            await MainActor.run { [weak self] in
                guard let self,
                      self.isRecording || self.isStartingRecording
                else { return }

                if !self.hasDetectedRecordingAudio {
                    self.notchCoordinator.recordingHint = self.lowAudioHint(for: mode)
                } else if self.recordingLevelWindow.indicatesSteadyLoudBed {
                    // A loud steady bed (machinery/AC) trips the absolute
                    // audio-detected bar immediately, so the low-audio hint
                    // never fires there — but no speech dynamics yet means the
                    // user's voice hasn't risen above the room.
                    self.recordingHintIsNoiseBed = true
                    self.notchCoordinator.recordingHint = self.noiseBedHint()
                }
            }
        }
    }

    private func updateRecordingAudioFeedback(level: Float) {
        guard !recordingMicrophoneUnavailable else { return }
        recordingLevelWindow.append(level)
        if recordingHintIsNoiseBed {
            // The bed itself keeps the level above any absolute bar; only
            // speech-like dynamics over the bed clear the noise hint.
            if recordingLevelWindow.indicatesSpeechDynamics {
                recordingHintIsNoiseBed = false
                notchCoordinator.recordingHint = nil
            }
        } else if level >= 0.035 {
            hasDetectedRecordingAudio = true
            if notchCoordinator.recordingHint != nil {
                notchCoordinator.recordingHint = nil
            }
        }
    }

    private func noiseBedHint() -> String {
        let micLabel = activeMicrophoneName() ?? "the mic"
        return "Loud background noise. Speak up or move closer to \(micLabel)."
    }

    private func lowAudioHint(for mode: DictationMode) -> String {
        let prefix = mode == .memo ? "No voice in memo yet" : "No voice yet"
        if let microphoneName = activeMicrophoneName() {
            return "\(prefix). Check \(microphoneName)."
        }
        return "\(prefix). Check microphone."
    }

    private enum AudioCue {
        case start
        case stop
        case lock
        case success
        case warning
        case error
        case agentStart
        case agentSuccess
        case agentFailure
    }

    private func playAudioCue(_ cue: AudioCue) {
        guard !isSystemSleeping, !(cue == .stop && runawayGuard.suppressesStopCue) else { return }
        audioCuePlayer.enabled = settingsManager.soundsEnabled
        audioCuePlayer.volume = Float(settingsManager.soundsVolume)

        switch cue {
        case .start:
            audioCuePlayer.playStart()
        case .stop:
            audioCuePlayer.playStop()
        case .lock:
            audioCuePlayer.playLock()
        case .success:
            audioCuePlayer.playSuccess()
        case .warning:
            audioCuePlayer.playWarning()
        case .error:
            audioCuePlayer.playError()
        case .agentStart:
            audioCuePlayer.playAgentStart()
        case .agentSuccess:
            audioCuePlayer.playAgentSuccess()
        case .agentFailure:
            audioCuePlayer.playAgentFailure()
        }
    }

    private func activeTargetApplication() -> NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        return app
    }

    private func startRecordingWithFallback(startAttemptID: UUID) async throws {
        await audioInputDeviceManager.refresh()
        try Task.checkCancellation()
        guard isStartingRecording,
              canContinueAudioStart(ownsStartAttempt: recordingStartOwnership.owns(startAttemptID)) else {
            throw CancellationError()
        }
        refreshAudioInputStatus(rescanHardware: false)
        Task { await DictationAudioAnalyzer.prefetchVADModelIfNeeded() }

        guard let preferredInputDevice = resolvedInputDevice else { throw AudioRecorderError.noInputDevice }
        let preservedRoutingMessage = inputRoutingUsesFallback ? inputRoutingMessage : nil
        let preservedUsesFallback = inputRoutingUsesFallback
        let preservedUnavailableName = inputRoutingUsesFallback ? fallbackUnavailableDeviceName : nil
        let recordingURL = try audioRecorder.reserveRecoveryCaptureURL()
        let recordingRetention: DictationRecordingRetentionPolicy = currentMode == .command
            ? .ephemeral
            : .recoverable
        let retrySupersession: RetryableCaptureSupersession?
        do {
            retrySupersession = try await beginRetryableCaptureSupersessionIfNeeded()
        } catch {
            cleanupTemporaryRecording(at: recordingURL)
            throw error
        }

        do {
            try await requireActiveCaptureRecoveryMarker(audioURL: recordingURL)
            try await requireCurrentRecordingStartAttempt(
                startAttemptID,
                recordingURL: recordingURL
            )

            var candidate = preferredInputDevice
            var failedCandidateUIDs: Set<String> = []
            var didFallbackFromPreferred = false

            while true {
                do {
                    _ = try await dictationManager.startRecording(
                        selectedInputDeviceUID: candidate.id,
                        outputURL: recordingURL,
                        recordingRetention: recordingRetention
                    )
                    try await requireCurrentRecordingStartAttempt(
                        startAttemptID,
                        recordingURL: recordingURL,
                        cancelStartedCapture: true
                    )
                    capturedInputDeviceUID = candidate.id
                    if didFallbackFromPreferred {
                        recordActiveInput(
                            deviceName: candidate.name,
                            routingMessage: microphoneFallbackRoutingMessage(
                                unavailableDeviceName: preferredInputDevice.name,
                                fallbackDeviceName: candidate.name
                            ),
                            usesFallback: true,
                            unavailableDeviceName: preferredInputDevice.name
                        )
                    } else {
                        recordActiveInput(
                            deviceName: candidate.name,
                            routingMessage: preservedRoutingMessage,
                            usesFallback: preservedUsesFallback,
                            unavailableDeviceName: preservedUnavailableName
                        )
                    }
                    break
                } catch where Self.shouldFallbackToAnotherMicrophone(after: error) {
                    failedCandidateUIDs.insert(candidate.id)
                    try await requireCurrentRecordingStartAttempt(
                        startAttemptID,
                        recordingURL: recordingURL
                    )
                    await audioInputDeviceManager.refresh()
                    try Task.checkCancellation()
                    try await requireCurrentRecordingStartAttempt(
                        startAttemptID,
                        recordingURL: recordingURL
                    )
                    refreshAudioInputStatus(rescanHardware: false)
                    guard let nextCandidate = audioInputDeviceManager.candidates(
                        using: settingsManager,
                        excluding: failedCandidateUIDs
                    ).first else { throw error }
                    candidate = nextCandidate
                    didFallbackFromPreferred = true
                }
            }
            commitRetryableCaptureSupersession(retrySupersession)
        } catch {
            let recoveryID = activeCaptureRecoveryID
            await clearOwnedActiveCapture(id: recoveryID)
            cleanupTemporaryRecording(at: recordingURL)
            await rollbackRetryableCaptureSupersession(retrySupersession)
            throw error
        }
    }

    /// Temporarily removes the failed capture's marker without touching its
    /// audio. The new recorder may then claim the single active marker. The
    /// old marker is restored byte-for-byte if microphone startup fails.
    private func beginRetryableCaptureSupersessionIfNeeded() async throws -> RetryableCaptureSupersession? {
        // A retry in flight owns its clip: never supersede it.
        guard !isRetryingDictation else { throw RetryableCaptureSupersessionError() }
        guard let capture = retryableDictationCapture else { return nil }
        guard FileManager.default.fileExists(atPath: capture.url.path) else {
            retryableDictationCapture = nil
            return nil
        }

        guard let recoveryID = capture.captureRecoveryID else {
            return RetryableCaptureSupersession(capture: capture, markerSnapshot: nil)
        }
        guard case .loaded(let marker) = await recoveryStore.loadActiveCaptureResult(),
              marker.id == recoveryID,
              let snapshot = await recoveryStore.snapshotActiveCaptureMarker(),
              await recoveryStore.clearActiveCapture(id: recoveryID) else {
            throw RetryableCaptureSupersessionError()
        }

        if activeCaptureRecoveryID == recoveryID {
            activeCaptureRecoveryID = nil
            activeCaptureShouldPersistAudio = nil
        }
        return RetryableCaptureSupersession(capture: capture, markerSnapshot: snapshot)
    }

    private func commitRetryableCaptureSupersession(_ supersession: RetryableCaptureSupersession?) {
        guard let supersession else { return }
        if !cleanupTemporaryRecording(at: supersession.capture.url) {
            Self.log.error("Superseded retry recording could not be removed; launch cleanup will retry")
        }
        if retryableDictationCapture?.url.standardizedFileURL
            == supersession.capture.url.standardizedFileURL {
            retryableDictationCapture = nil
        }
    }

    private func rollbackRetryableCaptureSupersession(_ supersession: RetryableCaptureSupersession?) async {
        guard let supersession, let snapshot = supersession.markerSnapshot else { return }
        let restored = await recoveryStore.restoreActiveCaptureMarker(snapshot)
        guard restored else {
            Self.log.error("Could not restore superseded retry recovery marker")
            hasUnreadableActiveCaptureRecovery = true
            return
        }
        activeCaptureRecoveryID = supersession.capture.captureRecoveryID
        activeCaptureShouldPersistAudio = supersession.capture.shouldPersistAudio
        hasUnreadableActiveCaptureRecovery = false
    }

    private func requireCurrentRecordingStartAttempt(
        _ startAttemptID: UUID,
        recordingURL: URL,
        cancelStartedCapture: Bool = false
    ) async throws {
        guard isStartingRecording,
              canContinueAudioStart(
                  ownsStartAttempt: recordingStartOwnership.owns(startAttemptID)
              ) else {
            if cancelStartedCapture,
               let pendingRetirement = await dictationManager.cancel() {
                await pendingRetirement.value
            }
            let recoveryID = activeCaptureRecoveryID
            await clearOwnedActiveCapture(id: recoveryID)
            cleanupTemporaryRecording(at: recordingURL)
            throw CancellationError()
        }
    }

    static func shouldFallbackToAnotherMicrophone(after error: Error) -> Bool {
        if error is CancellationError { return false }
        if let recorderError = error as? AudioRecorderError {
            switch recorderError {
            case .startFailed, .noInputDevice:
                return true
            case .microphonePermissionDenied, .finishFailed:
                return false
            }
        }
        // AVFoundation / CoreAudio device-open failures (for example deviceNotConnected
        // during a USB unplug race) should fall back to the next available mic, while
        // unrelated disk/file errors from the capture sink should fail immediately.
        return isAudioDeviceOpenError(error)
    }

    private static func isAudioDeviceOpenError(_ error: Error) -> Bool {
        let domain = (error as NSError).domain
        return domain == "AVFoundationErrorDomain" || domain == NSOSStatusErrorDomain
    }

    private struct ActiveCaptureRecoveryMarkerError: LocalizedError {
        var errorDescription: String? {
            "Could not secure the recording for recovery"
        }
    }

    private func requireActiveCaptureRecoveryMarker(audioURL: URL) async throws {
        guard await saveActiveCaptureRecoveryMarker(audioURL: audioURL) else {
            if let pendingRetirement = await dictationManager.cancel() {
                await pendingRetirement.value
            }
            throw ActiveCaptureRecoveryMarkerError()
        }
    }

    @discardableResult
    private func saveActiveCaptureRecoveryMarker(audioURL: URL) async -> Bool {
        let shouldPersistAudio = settingsManager.saveAudioEnabled
        activeCaptureShouldPersistAudio = shouldPersistAudio
        // Command mode recordings are short-lived voice commands — skip recovery.
        guard currentMode != .command else { return true }
        let kind: ActiveCaptureRecovery.Kind = currentMode == .memo ? .memo : .dictation
        let id = UUID()
        // The account the capture belongs to; launch recovery discards it
        // instead of publishing it under any other account.
        let ownerSessionID: UUID? = (kind == .memo ? activeMemoAuthSessionID : activeDictationAuthSessionID)
            ?? authManager.activeSessionID
        let recovery = ActiveCaptureRecovery(
            id: id,
            kind: kind,
            startedAt: recordingStartedAt ?? Date(),
            audioPath: audioURL.path,
            targetAppName: recordingTargetApplication?.localizedName,
            targetBundleId: recordingTargetApplication?.bundleIdentifier,
            windowTitle: notchCoordinator.targetWindowTitle,
            browserURL: notchCoordinator.targetBrowserURL,
            shouldPersistAudio: shouldPersistAudio,
            ownerSessionID: ownerSessionID
        )
        // Publish ownership before the actor hop so Escape can see and clear
        // this generation while the atomic write is in flight.
        activeCaptureRecoveryID = id
        let saved = await recoveryStore.saveActiveCapture(recovery)
        guard activeCaptureRecoveryID == id else {
            // Cancellation retired this generation while the write was
            // pending. Reconcile after actor serialization so a late successful
            // write cannot resurrect a stale marker.
            await recoveryStore.clearActiveCapture(id: id)
            return false
        }
        if saved {
            let desiredKind: ActiveCaptureRecovery.Kind = currentMode == .memo ? .memo : .dictation
            if desiredKind != recovery.kind {
                let updated = await recoveryStore.updateActiveCaptureKind(id: id, kind: desiredKind)
                guard activeCaptureRecoveryID == id else {
                    await recoveryStore.clearActiveCapture(id: id)
                    return false
                }
                if !updated {
                    activeCaptureRecoveryID = nil
                    Self.log.error("Could not update active-capture recovery kind after mode promotion")
                    return false
                }
            }
            return true
        } else {
            activeCaptureRecoveryID = nil
            Self.log.error("Could not write active-capture recovery marker")
            return false
        }
    }

    /// Clear the recovery marker only if it still belongs to the capture this
    /// AppState wrote; never wipe a marker written by a later capture.
    private func prepareOwnedActiveCaptureForPersistence(
        id: UUID?,
        entryID: UUID,
        entryDate: Date,
        shouldPersistAudio: Bool,
        presentsFailureNotice: Bool = true,
        isLifecycleAborted: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> Bool {
        guard let id else { return true }
        if isLifecycleAborted?() == true { return false }
        let prepared = await recoveryStore.prepareActiveCaptureForPersistence(
            id: id,
            entryID: entryID,
            entryDate: entryDate,
            shouldPersistAudio: shouldPersistAudio
        )
        if let afterAttempt = afterPrepareActiveCaptureAttemptForTesting {
            await afterAttempt(prepared)
        }
        if prepared, let afterPrepare = afterPrepareActiveCaptureForPersistenceForTesting {
            await afterPrepare()
        }
        guard !prepared else { return true }

        Self.log.error("Could not prepare active-capture recovery transaction")
        // Judged now, not when the attempt began: a clear that started
        // meanwhile owns the screen.
        guard presentsFailureNotice, isLifecycleAborted?() != true else { return false }
        notchCoordinator.showNotice(
            NotchOverlayState.Notice(
                title: "Save still pending",
                detail: "Your recording is safe. Restart Resonant to finish recovering it.",
                icon: "exclamationmark.arrow.triangle.2.circlepath"
            ),
            timeout: .seconds(7)
        )
        return false
    }

    /// Returns true when the capture's audio and marker are gone (or `id`
    /// is nil); false when either could not be removed or another capture
    /// owns the marker.
    @discardableResult
    private func clearOwnedActiveCapture(
        id: UUID?,
        isLifecycleAborted: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> Bool {
        guard let id else { return true }
        // A clear or shutdown that began owns the marker and audio: leave
        // both for it.
        if isLifecycleAborted?() == true { return false }
        if let hook = beforeClearOwnedActiveCaptureForTesting {
            await hook()
        }
        if isLifecycleAborted?() == true { return false }
        let loadResult = await recoveryStore.loadActiveCaptureResult()
        if isLifecycleAborted?() == true { return false }
        switch loadResult {
        case .missing:
            break
        case .loaded(let recovery) where recovery.id == id:
            guard cleanupTemporaryRecording(at: recovery.audioURL) else {
                Self.log.error("Recovery source deletion failed; retaining marker")
                return false
            }
        case .loaded, .unreadable:
            return false
        }
        if isLifecycleAborted?() == true { return false }
        let cleared = await recoveryStore.clearActiveCapture(id: id)
        if cleared, activeCaptureRecoveryID == id {
            activeCaptureRecoveryID = nil
            activeCaptureShouldPersistAudio = nil
        }
        if cleared {
            retireLaunchInterruptedCaptureTarget(markerID: id)
        }
        return cleared
    }

    /// Finishes the discard of a capture whose entry must not be kept: the
    /// history row (or memo), its archive and activity mirrors (even when the
    /// row is already gone), then the audio and the marker or queue file.
    /// Returns false, keeping the marker or queue file for a retry, when any
    /// step fails.
    private func completeCaptureDiscard(
        _ recovery: ActiveCaptureRecovery,
        clearActiveMarker: Bool,
        isLifecycleAborted: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> Bool {
        // Once a clear or shutdown begins, every step below is left to it.
        if isLifecycleAborted?() == true { return false }
        var cleanupSucceeded = true
        let entryDate = recovery.pendingEntryDate ?? recovery.startedAt
        if let pendingEntryID = recovery.pendingEntryID {
            switch recovery.kind {
            case .dictation:
                var descriptor = FetchDescriptor<DictationEntry>(
                    predicate: #Predicate { $0.id == pendingEntryID }
                )
                descriptor.fetchLimit = 1
                let existingEntry: DictationEntry?
                do {
                    existingEntry = try dataStore.fetchForRecovery(descriptor).first
                } catch {
                    return false
                }
                let audioRelativePath = existingEntry?.audioPath
                let mirrorDate = existingEntry?.date ?? entryDate
                var rowDeleted = true
                if let existingEntry {
                    if let override = deleteDictationEntryForRollbackOverrideForTesting {
                        rowDeleted = await override(existingEntry)
                    } else {
                        rowDeleted = await dataStore.delete(existingEntry)
                    }
                }
                if isLifecycleAborted?() == true { return false }
                // A row-less retry still evicts a feed item loaded earlier and retracts from memory.
                if rowDeleted {
                    feedManager.remove(id: pendingEntryID)
                    await retractMemorySource(type: .dictation, id: pendingEntryID)
                }
                // The mirrors may outlive the row (a crash between the two).
                let archiveRemoved = await archiveWriter.removeDictation(
                    id: pendingEntryID,
                    date: mirrorDate,
                    audioRelativePath: audioRelativePath
                )
                if isLifecycleAborted?() == true { return false }
                let activityRemoved = await activityStreamWriter.removeEvent(id: pendingEntryID, date: mirrorDate)
                if isLifecycleAborted?() == true { return false }
                if rowDeleted, pendingDeliveryRecoveryID == pendingEntryID {
                    refreshPendingDeliveryRecovery()
                }
                cleanupSucceeded = rowDeleted && archiveRemoved && activityRemoved
            case .memo:
                var descriptor = FetchDescriptor<MemoEntry>(
                    predicate: #Predicate { $0.id == pendingEntryID }
                )
                descriptor.fetchLimit = 1
                let existingMemo: MemoEntry?
                do {
                    existingMemo = try dataStore.fetchForRecovery(descriptor).first
                } catch {
                    return false
                }
                let audioRelativePath = existingMemo?.audioPath
                let mirrorDate = existingMemo?.date ?? entryDate
                var memoRolledBack: Bool
                if let existingMemo {
                    let memoHadNoAudio = existingMemo.audioPath == nil
                    memoRolledBack = await memoManager.rollback(existingMemo, isLifecycleAborted: isLifecycleAborted)
                    if isLifecycleAborted?() == true { return false }
                    if memoRolledBack, memoHadNoAudio, recovery.shouldPersistAudio == true {
                        // A repair superseded before it saved may have copied
                        // audio the row never named.
                        memoRolledBack = await MemoManager.removePersistedAudioForRecovery(
                            memoID: pendingEntryID,
                            sourceURL: recovery.audioURL,
                            supportRoot: memoManager.supportRoot
                        )
                    }
                } else if recovery.shouldPersistAudio == true {
                    memoRolledBack = await MemoManager.removePersistedAudioForRecovery(
                        memoID: pendingEntryID,
                        sourceURL: recovery.audioURL,
                        supportRoot: memoManager.supportRoot
                    )
                } else {
                    memoRolledBack = true
                }
                if isLifecycleAborted?() == true { return false }
                if memoRolledBack {
                    feedManager.remove(id: pendingEntryID)
                    await retractMemorySource(type: .memo, id: pendingEntryID)
                }
                let archiveRemoved = await archiveWriter.removeDictation(
                    id: pendingEntryID,
                    date: mirrorDate,
                    audioRelativePath: audioRelativePath
                )
                if isLifecycleAborted?() == true { return false }
                let activityRemoved = await activityStreamWriter.removeEvent(id: pendingEntryID, date: mirrorDate)
                if isLifecycleAborted?() == true { return false }
                cleanupSucceeded = memoRolledBack && archiveRemoved && activityRemoved
            }
        }
        guard cleanupSucceeded else { return false }
        if isLifecycleAborted?() == true { return false }
        if clearActiveMarker {
            return await clearOwnedActiveCapture(id: recovery.id, isLifecycleAborted: isLifecycleAborted)
        }
        guard cleanupTemporaryRecording(at: recovery.audioURL) else { return false }
        return await recoveryStore.removePendingDiscard(id: recovery.id)
    }

    /// Retries every queued discard; each stays queued until it completes.
    private func drainPendingDiscards(isLifecycleAborted: (@MainActor @Sendable () -> Bool)? = nil) async {
        if isLifecycleAborted?() == true { return }
        let queued = await recoveryStore.loadPendingDiscards()
        if isLifecycleAborted?() == true { return }
        guard !queued.isEmpty else {
            hasQueuedPendingDiscards = false
            return
        }
        hasQueuedPendingDiscards = true
        for item in queued {
            if isLifecycleAborted?() == true { return }
            _ = await completeCaptureDiscard(item, clearActiveMarker: false, isLifecycleAborted: isLifecycleAborted)
            if isLifecycleAborted?() == true { return }
        }
        hasQueuedPendingDiscards = !(await recoveryStore.loadPendingDiscards()).isEmpty
    }

    private enum ActiveCaptureOwnershipDisposition {
        /// Cancelled, or its account is no longer the signed-in one.
        case discard
        /// Owned, but the Keychain has not answered yet: whether its account
        /// is still signed in is unknown. Neither kept, set aside nor
        /// discarded until it is known.
        case unknownOwner
        /// Recorded signed out, or its account is still signed in.
        case keep
    }

    private func activeCaptureOwnershipDisposition(
        _ recovery: ActiveCaptureRecovery
    ) -> ActiveCaptureOwnershipDisposition {
        if recovery.pendingDisposition == .discard { return .discard }
        guard recovery.ownerSessionID != nil else { return .keep }
        guard capturedOwnerAuthStateIsKnown else {
            return .unknownOwner
        }
        return Self.isAuthSessionSuperseded(
            startingSessionID: recovery.ownerSessionID,
            currentSessionID: authManager.activeSessionID
        ) ? .discard : .keep
    }

    /// Finishes a discard now, or moves it to the durable discard queue.
    /// Releases the capture claim when either worked.
    private func resolveActiveCaptureDiscard(
        _ recovery: ActiveCaptureRecovery,
        isLifecycleAborted: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> Bool {
        if isLifecycleAborted?() == true { return false }
        var resolved = await completeCaptureDiscard(
            recovery,
            clearActiveMarker: true,
            isLifecycleAborted: isLifecycleAborted
        )
        // A clear that began owns the capture: no queue fallback either.
        if isLifecycleAborted?() == true { return false }
        if !resolved {
            resolved = await recoveryStore.transferActiveCaptureToPendingDiscard(id: recovery.id)
            if resolved {
                hasQueuedPendingDiscards = true
            }
        }
        if resolved, activeCaptureRecoveryID == recovery.id {
            activeCaptureRecoveryID = nil
            activeCaptureShouldPersistAudio = nil
        }
        if resolved {
            retireLaunchInterruptedCaptureTarget(markerID: recovery.id)
        }
        return resolved
    }

    func recoverInterruptedCaptureForTesting() async -> Bool {
        await recoverInterruptedCaptureIfNeeded()
    }

    func rejectNewCaptureForPendingRecoveryForTesting() async -> Bool {
        await rejectNewCaptureForPendingRecovery()
    }

    var interruptedCaptureRecoveryDidRunForTesting: Bool {
        get { interruptedCaptureRecoveryDidRun }
        set { interruptedCaptureRecoveryDidRun = newValue }
    }

    /// The capture claim a live recording holds (set when its marker is
    /// written); tests whose marker was written directly set it here.
    var activeCaptureRecoveryIDForTesting: UUID? {
        get { activeCaptureRecoveryID }
        set { activeCaptureRecoveryID = newValue }
    }

    /// Runs right after a capture's marker was prepared to name its entry.
    @ObservationIgnored var afterPrepareActiveCaptureForPersistenceForTesting: (@MainActor () async -> Void)?

    private func rejectNewCaptureForPendingRecovery() async -> Bool {
        if let hook = beforeRejectNewCapturePreflightForTesting {
            await hook()
        }
        await drainPendingDiscards()
        if let retryableDictationCapture,
           retryableDictationCapture.captureRecoveryID == activeCaptureRecoveryID,
           FileManager.default.fileExists(atPath: retryableDictationCapture.url.path) {
            return false
        }
        guard activeCaptureRecoveryID != nil || hasUnreadableActiveCaptureRecovery else {
            return false
        }
        // Recovery waited for the account, or was stopped by a Clear
        // Workspace that did not finish: the gate runs what it skipped.
        let recoveryNeedsGateRetry = interruptedCaptureRecoveryDeferredForUnknownOwner
            || interruptedCaptureRecoveryInterruptedByClear
        switch await recoveryStore.loadActiveCaptureResult() {
        case .loaded(let recovery) where recovery.id == activeCaptureRecoveryID:
            switch activeCaptureOwnershipDisposition(recovery) {
            case .discard where interruptedCaptureRecoveryDidRun || recoveryNeedsGateRetry:
                // A capture owed a discard is never quarantined: that would
                // strand its saved row. Finish the discard now, or move it to
                // the durable discard queue so the next launch retries it.
                if await resolveActiveCaptureDiscard(recovery) {
                    interruptedCaptureRecoveryDeferredForUnknownOwner = false
                    interruptedCaptureRecoveryInterruptedByClear = false
                    interruptedCaptureRecoveryDidRun = true
                    return false
                }
                // Could not finish or durably queue the discard: keep
                // blocking the new capture instead of quarantining and
                // stranding the row.
                analyticsManager.capture("dictation_blocked_pending_recovery", properties: [
                    "recovery_did_run": interruptedCaptureRecoveryDidRun
                ])
                playAudioCue(.warning)
                notchCoordinator.showError(
                    "A previous recording still needs to finish cleaning up before starting a new one.",
                    subtype: .generic
                )
                return true
            case .unknownOwner:
                // Its account may still be signed in: never set it aside or
                // discard it on a guess.
                analyticsManager.capture("dictation_blocked_pending_recovery", properties: [
                    "recovery_did_run": interruptedCaptureRecoveryDidRun
                ])
                playAudioCue(.warning)
                notchCoordinator.showError(
                    "A previous recording is still waiting for your account to finish loading — try again in a moment.",
                    subtype: .generic
                )
                return true
            case .keep where recoveryNeedsGateRetry:
                // Launch recovery did not finish (it waited for the account,
                // or a clear stopped it) and the capture is still owned.
                // Recover it before admitting a new one.
                _ = await recoverInterruptedCaptureIfNeeded()
                if case .missing = await recoveryStore.loadActiveCaptureResult() {
                    return false
                }
            case .discard, .keep:
                break
            }
        case .missing, .unreadable, .loaded:
            if recoveryNeedsGateRetry {
                _ = await recoverInterruptedCaptureIfNeeded()
                if activeCaptureRecoveryID == nil && !hasUnreadableActiveCaptureRecovery {
                    return false
                }
            }
        }
        // Once launch recovery has had its chance, a marker it could not clear
        // must not cost the user their next recording: set the old capture
        // aside and admit the new one.
        if interruptedCaptureRecoveryDidRun,
           await quarantinePendingActiveCapture(reason: "new_capture", kind: nil) != .failed {
            return false
        }
        analyticsManager.capture("dictation_blocked_pending_recovery", properties: [
            "recovery_did_run": interruptedCaptureRecoveryDidRun
        ])
        playAudioCue(.warning)
        notchCoordinator.showError(
            interruptedCaptureRecoveryDidRun
                ? "A previous recording still needs to be saved. Restart Resonant to recover it."
                : "A previous recording is still being recovered — try again in a moment.",
            subtype: .generic
        )
        return true
    }

    private enum PendingCaptureResolution {
        /// Files could not be secured; the marker keeps blocking new captures.
        case failed
        /// Only a stale local claim remained — nothing on disk to set aside.
        case released
        /// Marker (and any audio) moved into `recovery/unrecovered/`.
        case quarantined
    }

    /// Moves the pending marker (and its audio) into `recovery/unrecovered/`
    /// and releases the capture gate. The recording stays on disk for manual
    /// rescue — recovery keeps ownership only while it can still plausibly
    /// finish.
    private func quarantinePendingActiveCapture(
        reason: String,
        kind: ActiveCaptureRecovery.Kind?,
        isLifecycleAborted: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> PendingCaptureResolution {
        if isLifecycleAborted?() == true { return .failed }
        var didQuarantine = false
        if hasUnreadableActiveCaptureRecovery {
            let loadResult = await recoveryStore.loadActiveCaptureResult()
            if isLifecycleAborted?() == true { return .failed }
            switch loadResult {
            case .missing:
                // Marker already gone; only the stale unreadable flag remains.
                break
            case .loaded:
                // The marker reads fine now — release the stale unreadable
                // claim and let normal ownership handling take over.
                break
            case .unreadable:
                guard await recoveryStore.quarantineUnreadableActiveCapture() != nil else {
                    Self.log.error("Could not quarantine pending capture recovery (\(reason, privacy: .public))")
                    return .failed
                }
                didQuarantine = true
            }
        } else if let id = activeCaptureRecoveryID {
            let loadResult = await recoveryStore.loadActiveCaptureResult()
            if isLifecycleAborted?() == true { return .failed }
            switch loadResult {
            case .missing:
                // Marker already gone; only the stale local claim remains.
                break
            case .loaded(let existing) where existing.id != id:
                // A newer capture owns the marker — release the stale claim
                // without touching it.
                break
            case .loaded(let existing):
                if let hook = beforeQuarantineActiveCaptureDispositionForTesting {
                    await hook()
                }
                if isLifecycleAborted?() == true { return .failed }
                switch activeCaptureOwnershipDisposition(existing) {
                case .discard:
                    // Owed a discard: finish it (or queue it durably) instead
                    // of quarantining, which would strand its saved row.
                    return await resolveActiveCaptureDiscard(
                        existing,
                        isLifecycleAborted: isLifecycleAborted
                    ) ? .released : .failed
                case .unknownOwner:
                    // Its account may still be signed in: never set aside.
                    return .failed
                case .keep:
                    guard await recoveryStore.quarantineActiveCapture(id: id) != nil else {
                        Self.log.error("Could not quarantine pending capture recovery (\(reason, privacy: .public))")
                        return .failed
                    }
                    didQuarantine = true
                }
            case .unreadable:
                guard await recoveryStore.quarantineUnreadableActiveCapture() != nil else {
                    Self.log.error("Could not quarantine pending capture recovery (\(reason, privacy: .public))")
                    return .failed
                }
                didQuarantine = true
            }
        } else {
            return .released
        }
        let resolvedClaimID = activeCaptureRecoveryID
        let resolvedUnreadable = hasUnreadableActiveCaptureRecovery
        activeCaptureRecoveryID = nil
        activeCaptureShouldPersistAudio = nil
        hasUnreadableActiveCaptureRecovery = false
        if resolvedUnreadable {
            retireLaunchInterruptedCaptureTarget(markerID: nil)
        } else if let resolvedClaimID {
            retireLaunchInterruptedCaptureTarget(markerID: resolvedClaimID)
        }
        guard didQuarantine else { return .released }
        guard isLifecycleAborted?() != true else { return .quarantined }
        var properties: [String: Any] = ["reason": reason]
        if let kind { properties["kind"] = kind.rawValue }
        analyticsManager.capture("interrupted_capture_quarantined", properties: properties)
        return .quarantined
    }

    /// After a delivered dictation, warn when the mic dropped out mid-recording
    /// and part of the speech never reached the file: the paste "succeeded", but
    /// words are missing and nothing else would tell the user.
    private func presentCaptureDropoutNoticeIfNeeded() {
        let capturedSeconds: TimeInterval
        let wallSeconds: TimeInterval
        switch dictationManager.lastCaptureIntegrity {
        case .intact:
            return
        case .truncated(let captured, let wall), .starved(let captured, let wall):
            capturedSeconds = captured
            wallSeconds = wall
        }
        analyticsManager.capture("dictation_capture_truncated", properties: [
            "captured_ms": Int((capturedSeconds * 1000).rounded()),
            "wall_ms": Int((wallSeconds * 1000).rounded()),
            "model": settingsManager.selectedModelId
        ])
        // A failure strip (delivery or capture) is already telling the story —
        // don't replace it with the softer notice.
        if case .error = notchCoordinator.state { return }
        let micLabel = activeMicrophoneName() ?? "the microphone"
        notchCoordinator.showNotice(
            NotchOverlayState.Notice(
                title: "Microphone dropped out mid-recording",
                detail: "Only \(formattedSeconds(capturedSeconds)) of your \(formattedSeconds(wallSeconds)) recording arrived from \(micLabel) — some words may be missing. Check its connection or USB hub.",
                icon: "mic.slash.fill"
            ),
            timeout: .seconds(7)
        )
    }

    private func startFailureMessage(for error: Error) -> String {
        switch error {
        case AudioRecorderError.microphonePermissionDenied:
            return DictationMicrophoneGuidance.permissionDeniedMessage
        case AudioRecorderError.startFailed:
            if let microphoneName = activeMicrophoneName() {
                return "Could not start \(microphoneName)"
            }
            return "Could not start microphone"
        case AudioRecorderError.noInputDevice:
            return DictationMicrophoneGuidance.noInputDeviceMessage
        default:
            return error.localizedDescription
        }
    }

    /// Advances the denied-microphone guidance for a failed start. Every other
    /// start failure keeps the plain error strip.
    private func nextStartFailurePresentation(
        for error: Error
    ) -> DictationMicrophonePermissionGuidancePolicy.Presentation {
        guard case AudioRecorderError.microphonePermissionDenied = error else { return .strip }
        return microphonePermissionGuidance.recordDenial()
    }

    private func presentRecordingStartFailure(
        _ error: Error,
        presentation: DictationMicrophonePermissionGuidancePolicy.Presentation
    ) {
        recordingStartFailureCount += 1
        if DictationMicrophonePermissionGuidancePolicy.playsErrorSound(presentation) {
            playAudioCue(.error)
        }
        switch presentation {
        case .strip:
            notchCoordinator.showError(startFailureMessage(for: error), subtype: startFailureSubtype(for: error))
        case .guidance:
            // Shown on every further press. System Settings opens only from
            // the strip's action, never on its own.
            notchCoordinator.showError(DictationMicrophoneGuidance.permissionGuidanceMessage, subtype: .microphone)
        }
    }

    private func startFailureSubtype(for error: Error) -> NotchOverlayState.ErrorSubtype {
        switch error {
        case AudioRecorderError.microphonePermissionDenied,
             AudioRecorderError.startFailed,
             AudioRecorderError.noInputDevice:
            return .microphone
        default:
            return Self.isAudioDeviceOpenError(error) ? .microphone : .generic
        }
    }

    private func transcriptionFailureMessage(for error: Error, mode: DictationMode) -> String {
        switch error {
        case DictationError.emptyTranscription:
            return noSpeechDetectedMessage()
        case DictationError.speechDetectedButNoText:
            return speechDetectedButNoTextMessage()
        case DictationError.noModelSelected, TranscriberError.notLoaded, TranscriberError.notDownloaded:
            return "Local model not ready"
        default:
            return mode == .memo ? "Memo failed" : "Transcription failed"
        }
    }

    private func transcriptionFailureSubtype(for error: Error) -> NotchOverlayState.ErrorSubtype {
        switch error {
        case DictationError.noModelSelected, TranscriberError.notLoaded, TranscriberError.notDownloaded:
            return .model
        default:
            return .transcription
        }
    }

    private func noSpeechDetectedMessage() -> String {
        let micName = activeMicrophoneName()
        guard let diag = dictationManager.lastSilenceDiagnostics else {
            if let micName {
                return "No speech recognized from \(micName)."
            }
            return "No speech recognized in the recording."
        }
        let peak = roundedFiniteInt(diag.peakDb)
        let micLabel = micName ?? "microphone"
        // A capture whose file covers a fraction of the wall clock is a device
        // dropout: every content heuristic below would run on the surviving
        // fragment (often a hot 2 ms start pop that reads as "clipping"), so
        // hardware guidance must win before any of them fire.
        if let dropout = captureDropoutGuidanceMessage(micLabel: micLabel) {
            return dropout
        }
        if diag.peakDb.isFinite, diag.peakDb < -50 {
            let level = peak.map { " (peak \($0) dB)" } ?? ""
            return "\(micLabel) isn't picking up sound\(level). Check it's not muted, still connected, or that the right input is selected."
        }
        // A loud/clipping capture must take priority over the segment-count branch:
        // continuous shouting collapses the energy gate to zero segments, which would
        // otherwise misroute it into "speak closer" — the exact opposite of the fix.
        if let clipping = clippingGuidanceMessage(diag, micLabel: micLabel, peak: peak) {
            return clipping
        }
        // A genuinely loud, constant background (AC/fan) raises the noise floor and
        // buries normal speech: zero segments not because the user was quiet but
        // because their voice never clears the noise. Point at the environment.
        if let noise = backgroundNoiseGuidanceMessage(diag, micLabel: micLabel) {
            return noise
        }
        if diag.speechSegmentCount == 0 {
            if let peak {
                return "Recorded audio at \(peak) dB from \(micLabel), but the recognizer didn't produce any text. Try speaking a bit more clearly, or check that the right input is selected."
            }
            return "Recorded audio from \(micLabel), but the recognizer didn't produce any text. Try speaking a bit more clearly, or check that the right input is selected."
        }
        if diag.voicedDurationSeconds < 0.45 {
            return "Speech too brief (\(String(format: "%.2f", diag.voicedDurationSeconds))s) from \(micLabel)."
        }
        if let micName {
            return "No speech recognized from \(micName)."
        }
        return "No speech recognized in the recording."
    }

    private func speechDetectedButNoTextMessage() -> String {
        let micLabel = activeMicrophoneName() ?? "microphone"
        guard let diag = dictationManager.lastSilenceDiagnostics else {
            return "Speech was detected from \(micLabel), but no text was produced."
        }
        if let dropout = captureDropoutGuidanceMessage(micLabel: micLabel) {
            return dropout
        }
        if let clipping = clippingGuidanceMessage(diag, micLabel: micLabel, peak: roundedFiniteInt(diag.peakDb)) {
            return clipping
        }
        if let noise = backgroundNoiseGuidanceMessage(diag, micLabel: micLabel) {
            return noise
        }
        let voiced = String(format: "%.1f", diag.voicedDurationSeconds)
        return "Speech was detected from \(micLabel) (\(voiced)s), but no text was produced."
    }

    /// When the mic stopped delivering audio partway through (flaky USB hub,
    /// dead capture session), name the hardware problem. Returns nil for a
    /// capture that covers the recording, so callers fall through to their
    /// content-based copy.
    private func captureDropoutGuidanceMessage(micLabel: String) -> String? {
        switch dictationManager.lastCaptureIntegrity {
        case .intact:
            return nil
        case .starved(let capturedSeconds, let wallSeconds):
            let capturedMs = Int((capturedSeconds * 1000).rounded())
            return "\(micLabel) delivered almost no audio (\(capturedMs) ms of a \(formattedSeconds(wallSeconds)) recording). The mic or its USB hub may have dropped out — check the connection, or pick another microphone in Settings."
        case .truncated(let capturedSeconds, let wallSeconds):
            return "\(micLabel) delivered only \(formattedSeconds(capturedSeconds)) of a \(formattedSeconds(wallSeconds)) recording — the rest never arrived. Check the mic's connection or USB hub, then try again."
        }
    }

    private func formattedSeconds(_ seconds: TimeInterval) -> String {
        String(format: "%.1fs", seconds)
    }

    /// When the capture is loud enough to be clipping, return guidance to back off
    /// the mic / lower input — never "speak closer". Returns nil for normal levels so
    /// callers fall through to their level-appropriate copy.
    private func clippingGuidanceMessage(
        _ diagnostics: DictationAudioAnalyzer.Diagnostics,
        micLabel: String,
        peak: Int?
    ) -> String? {
        guard diagnostics.indicatesClipping,
              // A few hot milliseconds are a session-start transient, not the
              // user's voice — loudness advice on a stub misleads.
              diagnostics.audioDurationSeconds > DictationCaptureIntegrityPolicy.starvedCapturedSecondsCeiling
        else { return nil }
        let level = peak.map { " (peak \($0) dB)" } ?? ""
        return "\(micLabel) input is very loud and may be clipping\(level). Move the mic farther away or lower your input volume, then try again."
    }

    /// When a loud constant background (AC, fan, traffic) is burying the voice,
    /// return advice to reduce noise / get closer — never "speak up", which the
    /// user is already fighting against. Returns nil when the floor is quiet.
    private func backgroundNoiseGuidanceMessage(
        _ diagnostics: DictationAudioAnalyzer.Diagnostics,
        micLabel: String
    ) -> String? {
        guard diagnostics.warrantsBackgroundNoiseGuidance else { return nil }
        let floor = roundedFiniteInt(diagnostics.noiseFloorDb)
        let level = floor.map { " (noise floor \($0) dB)" } ?? ""
        return "\(micLabel) is picking up loud background noise\(level) that's burying your voice. Move away from the noise source (like an AC or fan), bring the mic closer, or use a headset mic, then try again."
    }

    /// Names both sides of a microphone fallback for the routing banner shown in
    /// the notch and Settings (e.g. after the chosen input is unplugged).
    private func microphoneFallbackRoutingMessage(
        unavailableDeviceName: String?,
        fallbackDeviceName: String?
    ) -> String {
        let unavailable = unavailableDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = fallbackDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let unavailableLabel = (unavailable?.isEmpty == false) ? "\"\(unavailable!)\"" : "Selected microphone"
        if let fallback, !fallback.isEmpty {
            return "\(unavailableLabel) is unavailable. Using \"\(fallback)\"."
        }
        return "\(unavailableLabel) is unavailable. Using system default."
    }

    struct DictationEndTiming: Equatable, Sendable {
        let effectiveEndUptime: TimeInterval?
        let stopUptime: TimeInterval
        let pressDurationMs: Int?
        let effectiveDuration: TimeInterval?
        let deferStopCue: Bool
    }

    nonisolated static func resolveDictationEndTiming(
        recordingStartedAt: Date?,
        recordingStartedUptime: TimeInterval?,
        triggerUptime: TimeInterval?,
        effectiveEndUptime: TimeInterval?,
        pendingStopUptime: TimeInterval?,
        pendingEffectiveEndUptime: TimeInterval?,
        now: Date = Date(),
        nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> DictationEndTiming {
        let resolvedEffectiveEnd = effectiveEndUptime ?? pendingEffectiveEndUptime
        let resolvedStopUptime = resolvedEffectiveEnd ?? triggerUptime ?? pendingStopUptime ?? nowUptime
        let pressDurationMs = DictationCaptureFailurePolicy.pressDurationMs(
            recordingStartedAt: recordingStartedAt,
            stoppedAt: now,
            recordingStartedUptime: recordingStartedUptime,
            effectiveEndUptime: resolvedEffectiveEnd,
            nowUptime: nowUptime
        )
        let effectiveDuration = resolvedEffectiveEnd != nil
            ? pressDurationMs.map { Double($0) / 1000.0 }
            : nil
        let deferStopCue = DictationCaptureFailurePolicy.shouldDeferStopCue(
            effectiveEndUptime: resolvedEffectiveEnd
        )
        return DictationEndTiming(
            effectiveEndUptime: resolvedEffectiveEnd,
            stopUptime: resolvedStopUptime,
            pressDurationMs: pressDurationMs,
            effectiveDuration: effectiveDuration,
            deferStopCue: deferStopCue
        )
    }

    nonisolated static func effectiveCapturedDurationMs(
        captureDiagnostics: DictationCaptureDiagnostics?,
        preRollRecoveredMilliseconds: Int,
        pressDurationMs: Int?,
        effectiveEndUptime: TimeInterval?
    ) -> Int? {
        guard let captureDiagnostics else {
            return effectiveEndUptime != nil ? pressDurationMs : nil
        }
        let adjusted = max(0, captureDiagnostics.durationMilliseconds - preRollRecoveredMilliseconds)
        if effectiveEndUptime != nil, let pressDurationMs {
            return min(adjusted, pressDurationMs)
        }
        return adjusted
    }

    /// A sub-second capture of near-silence is an accidental hotkey brush,
    /// not a failed dictation — 63% of audio_unrecognized events fit this
    /// profile (<700ms, ~-50 dB peak). Showing an error for those is noise.
    /// Longer or louder captures keep the error: a long silent capture is a
    /// real signal that the wrong microphone is selected.
    static func isLikelyAccidentalTap(
        error: Error,
        capturedDurationMs: Int?,
        peakDb: Float?,
        pressDurationMs: Int? = nil,
        effectiveEndUptime: TimeInterval? = nil,
        doubleTapLockEnabled: Bool = false,
        voicedDurationSeconds: TimeInterval? = nil
    ) -> Bool {
        if case AudioRecorderError.finishFailed = error { return false }
        if effectiveEndUptime != nil,
           let pressDurationMs,
           pressDurationMs <= Int((HotkeyManager.doubleTapMaxHoldDuration * 1000).rounded()) {
            return true
        }
        if case DictationError.speechDetectedButNoText = error {
            if doubleTapLockEnabled,
               let pressDurationMs,
               pressDurationMs < DictationCaptureFailurePolicy.shortWallClockThresholdMs,
               (voicedDurationSeconds ?? 0) < 0.30 {
                return true
            }
            return false
        }
        guard let capturedDurationMs, capturedDurationMs < 700 else { return false }
        guard let peakDb, peakDb < -45 else { return false }
        return true
    }

    static func shouldNoteUnproductiveCaptureEnded(
        effectiveEndUptime: TimeInterval?,
        disposition: DictationCaptureFailureDisposition,
        suppressPresentation: Bool
    ) -> Bool {
        let isSuppressedRetroactiveLoneTap =
            effectiveEndUptime != nil
            && (!DictationCaptureFailurePolicy.shouldPresentCaptureFailure(disposition) || suppressPresentation)
        return !isSuppressedRetroactiveLoneTap
    }

    func softAudioFailurePresentation(
        for error: Error
    ) -> (message: String, subtype: NotchOverlayState.ErrorSubtype) {
        if case AudioRecorderError.finishFailed = error {
            let micLabel = activeMicrophoneName() ?? "the microphone"
            if let dropout = captureDropoutGuidanceMessage(micLabel: micLabel) {
                return (dropout, .microphone)
            }
            return ("Recording interrupted — no audio arrived from \(micLabel). Check its connection, then try again.", .microphone)
        }

        if case DictationError.speechDetectedButNoText = error {
            return (speechDetectedButNoTextMessage(), .transcription)
        }

        return (noSpeechDetectedMessage(), .transcription)
    }

    private func activeMicrophoneName() -> String? {
        activeInputDeviceName ?? resolvedInputDevice?.name
    }

    func currentRecordingMicrophoneInfo() -> RecordingMicrophoneInfo? {
        let resolved = resolvedInputDevice
        let name = (isRecording ? audioRecorder.lastCaptureDeviceName : nil)
            ?? activeInputDeviceName
            ?? resolved?.name
        let isSystemDefault: Bool
        if (isRecording || isStartingRecording || isInCommandMode),
           let uid = capturedInputDeviceUID,
           let device = audioInputDeviceManager.device(with: uid) {
            isSystemDefault = device.isSystemDefault
        } else {
            isSystemDefault = resolved?.isSystemDefault ?? false
        }
        return RecordingMicrophoneInfo.make(
            name: name,
            selection: settingsManager.microphoneSelection,
            usesFallback: inputRoutingUsesFallback,
            unavailableDeviceName: fallbackUnavailableDeviceName,
            isSystemDefault: isSystemDefault
        )
    }

    private func currentCaptureDurationMs(now: Date = Date()) -> Int? {
        DictationCaptureFailurePolicy.pressDurationMs(recordingStartedAt: recordingStartedAt, stoppedAt: now)
    }

    private func millisecondsSinceUnproductiveCapture(now: Date = Date()) -> Int? {
        guard let lastUnproductiveCaptureEndedAt else { return nil }
        return max(0, Int(now.timeIntervalSince(lastUnproductiveCaptureEndedAt) * 1000))
    }

    /// Records that the just-finished dictation capture produced no usable text
    /// (empty / silent / cancelled), arming the hold-mode restart throttle.
    private func noteUnproductiveCaptureEnded() {
        lastUnproductiveCaptureEndedAt = Date()
    }

    private func analyticsErrorType(_ error: Error) -> String {
        let normalized = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return String(describing: error) }
        return String(normalized.prefix(120))
    }

    private func roundedFiniteInt(_ value: Float) -> Int? {
        guard value.isFinite else { return nil }
        let rounded = value.rounded()
        guard rounded >= Float(Int.min), rounded <= Float(Int.max) else { return nil }
        return Int(rounded)
    }

    private func roundedFiniteMilliseconds(_ seconds: TimeInterval) -> Int? {
        let milliseconds = (seconds * 1000).rounded()
        guard milliseconds.isFinite,
              milliseconds >= Double(Int.min),
              milliseconds <= Double(Int.max)
        else {
            return nil
        }
        return max(0, Int(milliseconds))
    }

    private func appendCaptureDiagnostics(
        _ captureDiagnostics: DictationCaptureDiagnostics?,
        wallClockDurationMs: Int?,
        to properties: inout [String: Any]
    ) {
        properties["wall_clock_duration_ms"] = wallClockDurationMs as Any
        properties["captured_duration_ms"] = captureDiagnostics?.durationMilliseconds as Any
        properties["captured_sample_count"] = captureDiagnostics?.sampleCount as Any
        properties["warm_session_used"] = dictationManager.lastDidUseWarmSession
        properties["capture_restart_count"] = audioRecorder.lastCaptureRestartCount
        properties["preroll_recovered_ms"] = audioRecorder.lastPreRollRecoveredMilliseconds
        properties["low_latency_mode"] = settingsManager.lowLatencyMode
        if let captureStartGapMs = lastCaptureStartGapMs {
            properties["capture_start_gap_ms"] = captureStartGapMs
        }
        if let gateStage = dictationManager.lastSilenceDiagnosticsReason {
            properties["gate_stage"] = gateStage
        }
        if let inputDeviceName = audioRecorder.lastCaptureDeviceName {
            properties["input_device_name"] = inputDeviceName
        }
        if let inputDeviceIsDefault = audioRecorder.lastCaptureDeviceIsSystemDefault {
            properties["input_device_is_default"] = inputDeviceIsDefault
        }

        if let diagnostics = dictationManager.lastSilenceDiagnostics {
            if let peakDb = roundedFiniteInt(diagnostics.peakDb) {
                properties["audio_peak_db"] = peakDb
            }
            if let meanDb = roundedFiniteInt(diagnostics.meanDb) {
                properties["audio_mean_db"] = meanDb
            }
            if let noiseFloorDb = roundedFiniteInt(diagnostics.noiseFloorDb) {
                properties["audio_noise_floor_db"] = noiseFloorDb
            }
            if let truePeakDb = roundedFiniteInt(diagnostics.truePeakDb) {
                properties["audio_true_peak_db"] = truePeakDb
            }
            properties["audio_clip_ratio"] = diagnostics.clipRatio
            properties["audio_indicates_clipping"] = diagnostics.indicatesClipping
            if let snrDb = roundedFiniteInt(diagnostics.signalToNoiseDb) {
                properties["audio_snr_db"] = snrDb
            }
            properties["audio_indicates_high_background_noise"] = diagnostics.indicatesHighBackgroundNoise
            if let thresholdDb = roundedFiniteInt(diagnostics.thresholdDb) {
                properties["audio_threshold_db"] = thresholdDb
            }
            properties["speech_segment_count"] = diagnostics.speechSegmentCount
            if let voicedDurationMs = roundedFiniteMilliseconds(diagnostics.voicedDurationSeconds) {
                properties["voiced_duration_ms"] = voicedDurationMs
            }
            properties["segmenter_source"] = diagnostics.segmenterSource.rawValue
        }
    }

    private func activeDictationAnalyticsProperties(_ properties: [String: Any]) -> [String: Any] {
        guard let activeDictationID else { return properties }
        var enriched = properties
        enriched["dictation_id"] = activeDictationID
        return enriched
    }

    private func pasteFailureAnalyticsValue() -> String? {
        pasteManager.lastDeliveryFailure?.analyticsValue
    }

    func completeNativeSignIn() async {
        // Consumed now, so a sign-in that replaces this one while it
        // finishes cannot inherit its source.
        let source = pendingLoginSource
        pendingLoginSource = "settings"
        await completeSignIn(source: source)
    }

    /// Finishes the sign-in for the session it created. If that session is
    /// signed out or replaced meanwhile, stop: the newer one finishes itself.
    private func completeSignIn(source: String) async {
        // Every finished sign-in (the URL callback too) retires the pending source.
        pendingLoginSource = "settings"
        guard let sessionID = authManager.activeSessionID else { return }
        authWindowController.dismiss()
        if authManager.userAvatarURL == nil {
            await authManager.refreshUserProfile()
        }
        guard authManager.activeSessionID == sessionID else { return }
        syncProfileAvatar()
        await convexClient.syncStatus()
        guard authManager.activeSessionID == sessionID else { return }
        refreshPremiumFeatureAccess()
        syncAnalyticsIdentity()
        syncSentryRuntimeConfiguration()
        analyticsManager.capture("auth_signed_in", properties: ["source": source])
        await billingCheckout.handleSignInCompleted(source: source, expectedSessionID: sessionID)
    }

    private func syncAnalyticsIdentity() {
        guard let userId = authManager.userId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !userId.isEmpty else {
            if analyticsManager.isIdentifiedUser {
                analyticsManager.resetIdentity()
            }
            return
        }

        let email = authManager.userEmail?.trimmingCharacters(in: .whitespacesAndNewlines)
        analyticsManager.identify(userId: userId, email: email?.isEmpty == false ? email : nil)
    }

    private func syncSentryRuntimeConfiguration() {
        SentryManager.shared.syncConfiguration(
            userId: authManager.userId,
            email: authManager.userEmail
        )
    }

    private enum SelectionEditPipelineResult {
        case replace
        case unclear
        case edited(DeliveredTextResolution)
        case aborted
        case superseded
    }

    private func resolveDeliveredText(
        for result: TranscriptionResult,
        keepWorkflowVisible: Bool,
        expectedSessionID: UUID? = nil,
        expectedDictationID: String? = nil,
        deliveryTarget: PasteManager.DeliveryTarget? = nil,
        selectionDeliveryTarget: PasteManager.DeliveryTarget? = nil,
        capturedApplication: NSRunningApplication? = nil,
        suppressSelectionTransform: Bool = false
    ) async -> DeliveredTextResolution? {
        // The capture's account (`expectedSessionID`) owns any cloud work.
        // Gone already: stop quietly. Recorded signed out (or by another
        // account): never use whoever is signed in now.
        func captureSuperseded() -> Bool {
            Self.isAuthSessionSuperseded(startingSessionID: expectedSessionID, currentSessionID: authManager.activeSessionID)
        }
        guard !captureSuperseded() else { return nil }
        let transcript = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let commandTranscript = SelectionTransformSupport.commandSafeTranscript(
            rawTranscript: result.rawTranscript,
            fallbackProcessed: transcript
        )
        let rawSelectedText = result.selectedText ?? ""
        let hasTransformableSelection = SelectionTransformSupport.hasTransformableSelectedText(rawSelectedText)
        let emailMode = CloudProcessingSupport.emailDictationMode(
            transcript: transcript,
            focusedFieldContent: result.focusedFieldContent,
            appName: result.targetApp,
            bundleId: result.targetBundleId,
            windowTitle: result.windowTitle,
            browserURL: result.browserURL,
            fallbackSenderName: settingsManager.resolvedEmailSignoffName
        )

        // Selection transform branch — highlighted text plus speech.
        guard !suppressSelectionTransform,
              settingsManager.selectionTransformEnabled,
              hasTransformableSelection,
              !commandTranscript.isEmpty
        else {
            return await cloudCleanupOrOriginal(
                transcript: transcript,
                result: result,
                keepWorkflowVisible: keepWorkflowVisible,
                emailMode: emailMode,
                expectedSessionID: expectedSessionID,
                expectedDictationID: expectedDictationID
            )
        }

        let intentDecision = CloudProcessingSupport.selectionIntent(
            transcript: commandTranscript,
            selectedText: rawSelectedText
        )
        analyticsManager.capture("selection_intent_decided", properties: [
            "decision": intentDecision.analyticsValue,
            "reason": intentDecision.reason,
            "command_length": commandTranscript.count,
            "selected_length": rawSelectedText.count
        ])
        let intentMode: SelectionTransformIntentMode
        switch intentDecision {
        case .replace:
            return await cloudCleanupOrOriginal(
                transcript: transcript,
                result: result,
                keepWorkflowVisible: keepWorkflowVisible,
                emailMode: emailMode,
                expectedSessionID: expectedSessionID,
                expectedDictationID: expectedDictationID
            )
        case .edit:
            intentMode = .likelyEdit
        case .ask:
            intentMode = .uncertain
        }

        let pipelineResult = await resolveSelectionEdit(
            command: commandTranscript,
            processedDictation: transcript,
            selectedText: rawSelectedText,
            selectedRange: result.selectedRange,
            focusedFieldContent: result.focusedFieldContent,
            windowTitle: result.windowTitle,
            appName: result.targetApp,
            bundleId: result.targetBundleId,
            browserURL: result.browserURL,
            intentMode: intentMode,
            intentReason: intentDecision.reason,
            forceEdit: false,
            keepWorkflowVisible: keepWorkflowVisible,
            expectedSessionID: expectedSessionID,
            isStillCurrent: { [weak self] in
                guard let self, !Task.isCancelled else { return false }
                guard !Self.isAuthSessionSuperseded(
                    startingSessionID: expectedSessionID,
                    currentSessionID: self.authManager.activeSessionID
                ) else {
                    return false
                }
                if let expectedDictationID {
                    return self.activeDictationID == expectedDictationID
                        && !self.isRecording
                        && !self.isStartingRecording
                }
                return !self.isRecording && !self.isStartingRecording
            }
        )

        switch pipelineResult {
        case .replace:
            return await cloudCleanupOrOriginal(
                transcript: transcript,
                result: result,
                keepWorkflowVisible: keepWorkflowVisible,
                emailMode: emailMode,
                expectedSessionID: expectedSessionID,
                expectedDictationID: expectedDictationID
            )
        case .unclear:
            return keepSelectionForUnclearIntent(
                command: commandTranscript,
                processedDictation: transcript,
                result: result,
                expectedSessionID: expectedSessionID,
                deliveryTarget: deliveryTarget,
                selectionDeliveryTarget: selectionDeliveryTarget,
                capturedApplication: capturedApplication
            )
        case .edited(let resolution):
            return resolution
        case .aborted, .superseded:
            return nil
        }
    }

    private func resolveSelectionEdit(
        command: String,
        processedDictation: String,
        selectedText: String,
        selectedRange: SelectionRange?,
        focusedFieldContent: String?,
        windowTitle: String?,
        appName: String?,
        bundleId: String?,
        browserURL: String?,
        intentMode: SelectionTransformIntentMode,
        intentReason: String,
        forceEdit: Bool,
        keepWorkflowVisible: Bool,
        expectedSessionID: UUID?,
        isStillCurrent: @escaping @MainActor () -> Bool
    ) async -> SelectionEditPipelineResult {
        guard !Task.isCancelled, isStillCurrent() else { return .superseded }
        let abortClipboardText = command.isEmpty ? processedDictation : command

        // Tier 1: Deterministic local fast-path for unambiguous mechanical edits
        // (works offline, signed out, and in HIPAA mode without AI latency).
        if intentMode == .likelyEdit,
           let fastResult = SelectionTransformSupport.applyLocalFastPath(
               command: command,
               selectedText: selectedText
           ) {
            if !fastResult.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                analyticsManager.capture("selection_transform_used", properties: [
                    "tier": "local_fast_path",
                    "fast_path_kind": fastResult.kind,
                    "command_length": command.count,
                    "duration_ms": 0,
                    "selected_length": selectedText.count,
                    "intent_mode": intentMode.rawValue,
                    "intent_reason": intentReason
                ])
                return .edited(DeliveredTextResolution(
                    text: fastResult.text,
                    selectionTransformUsed: true,
                    cleanup: .notApplicable,
                    transform: DictationQualityTrace.Transform(
                        status: .succeeded,
                        attempted: true,
                        succeeded: true,
                        failureReason: nil,
                        clientDurationMs: 0
                    )
                ))
            }
        }

        let transformRouting = CloudProcessingSupport.selectionTransformRouting(
            command: command,
            selectedText: selectedText
        )

        // Tier 2: Direct AI provider (BYOK / Local AI / Apple Intelligence).
        if selectionTransformDirectProviderForTesting != nil || settingsManager.aiProcessingModeEnum != .offline {
            let surrounding = SelectionTransformSupport.surroundingContext(
                focusedFieldContent: focusedFieldContent,
                selectedText: selectedText,
                selectedRange: selectedRange
            )
            let appKey = CloudProcessingSupport.normalizeAppKey(
                appName: appName,
                bundleId: bundleId,
                windowTitle: windowTitle,
                browserURL: browserURL
            )
            let directLengthPolicy = CloudProcessingSupport.selectionTransformLengthPolicy(
                command: command,
                selectedText: selectedText,
                hasUnlimitedAccess: true
            )

            var detailedEditProgressTask: Task<Void, Never>?
            defer {
                detailedEditProgressTask?.cancel()
            }

            if isStillCurrent() {
                notchCoordinator.setState(.processing(
                    progress: 0.55,
                    stage: (intentMode == .uncertain && !forceEdit)
                        ? "Reading your selection..."
                        : CloudProcessingSupport.selectionTransformStage(
                            command: command,
                            route: transformRouting.route
                        )
                ))

                if transformRouting.route == .advanced {
                    detailedEditProgressTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(4))
                        guard !Task.isCancelled, isStillCurrent() else { return }
                        self?.notchCoordinator.setState(.processing(
                            progress: 0.72,
                            stage: "Still refining selection..."
                        ))
                    }
                }
            }

            let directStartedAt = Date()
            activeLatencyLogger?.mark("transformStart")
            let directResult: Result<AIEngineService.SelectionTransformDirectResult, TransformFailure>?
            if let testingProvider = selectionTransformDirectProviderForTesting {
                directResult = await testingProvider(
                    command,
                    selectedText,
                    surrounding.before,
                    surrounding.after,
                    intentMode,
                    forceEdit,
                    directLengthPolicy
                )
            } else {
                directResult = await AIEngineService.transformSelection(
                    command: command,
                    selectedText: selectedText,
                    surroundingBefore: surrounding.before,
                    surroundingAfter: surrounding.after,
                    appKey: appKey,
                    windowTitle: windowTitle,
                    intentMode: intentMode,
                    forceEdit: forceEdit,
                    lengthPolicy: directLengthPolicy,
                    settings: settingsManager
                )
            }
            activeLatencyLogger?.mark("transformEnd")
            guard !Task.isCancelled, isStillCurrent() else { return .superseded }

            if let directResult {
                let durationMs = max(0, Int(Date().timeIntervalSince(directStartedAt) * 1000))
                switch directResult {
                case .success(let direct):
                    switch direct.outcome {
                    case .replace:
                        analyticsManager.capture("selection_intent_resolved", properties: [
                            "outcome": "replace",
                            "tier": "ai_engine",
                            "engine": direct.engineLabel,
                            "duration_ms": durationMs
                        ])
                        return .replace
                    case .unclear:
                        analyticsManager.capture("selection_intent_resolved", properties: [
                            "outcome": "unclear",
                            "tier": "ai_engine",
                            "engine": direct.engineLabel,
                            "duration_ms": durationMs
                        ])
                        return .unclear
                    case .edited(let text):
                        let trimmedCore = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmedCore.isEmpty else {
                            _ = abortSelectionTransform(
                                message: "Selection transform returned empty text. Try rephrasing your instruction.",
                                analyticsReason: "empty_output",
                                transcript: abortClipboardText
                            )
                            return .aborted
                        }
                        let transformed = SelectionTransformSupport.preservingBoundaryWhitespace(
                            of: selectedText,
                            in: trimmedCore
                        )
                        analyticsManager.capture("selection_transform_used", properties: [
                            "tier": "ai_engine",
                            "engine": direct.engineLabel,
                            "command_length": command.count,
                            "duration_ms": durationMs,
                            "selected_length": selectedText.count,
                            "route": transformRouting.route.rawValue,
                            "route_reason": transformRouting.reason,
                            "intent_mode": intentMode.rawValue,
                            "intent_reason": intentReason
                        ])
                        return .edited(DeliveredTextResolution(
                            text: transformed,
                            selectionTransformUsed: true,
                            cleanup: .notApplicable,
                            transform: DictationQualityTrace.Transform(
                                status: .succeeded,
                                attempted: true,
                                succeeded: true,
                                failureReason: nil,
                                clientDurationMs: durationMs
                            )
                        ))
                    }

                case .failure(.sessionSuperseded):
                    return .superseded

                case .failure(let failure):
                    analyticsManager.capture("selection_transform_failed", properties: [
                        "tier": "ai_engine",
                        "reason": String(describing: failure),
                        "command_length": command.count,
                        "duration_ms": durationMs,
                        "selected_length": selectedText.count,
                        "route": transformRouting.route.rawValue,
                        "route_reason": transformRouting.reason,
                        "intent_mode": intentMode.rawValue
                    ])
                    _ = abortSelectionTransform(
                        message: selectionTransformFailureMessage(for: failure),
                        analyticsReason: "failed_\(String(describing: failure))",
                        transcript: abortClipboardText
                    )
                    return .aborted
                }
            }
        }

        guard !Task.isCancelled, isStillCurrent() else { return .superseded }

        // Local-only policy: when no configured/on-device AI engine is available,
        // keep the selection intact on explicit edits and fall back to normal local
        // dictation when intent was uncertain.
        if settingsManager.hipaaMode {
            if intentMode == .likelyEdit {
                _ = abortSelectionTransform(
                    message: selectionTransformFailureMessage(for: .hipaaBlocked),
                    analyticsReason: "hipaa_blocked",
                    transcript: abortClipboardText
                )
                return .aborted
            }
            return .replace
        }

        if intentMode == .likelyEdit {
            _ = abortSelectionTransform(
                message: selectionTransformFailureMessage(for: .aiEngineUnavailable),
                analyticsReason: "ai_engine_unavailable",
                transcript: abortClipboardText
            )
            return .aborted
        }
        return .replace
    }

    private func invalidateSelectionTransformFollowUps(hideCursorHint: Bool = true) {
        let ownedProcessing = selectionFollowUpOwningProcessingGeneration != nil
        selectionFollowUpOwningProcessingGeneration = nil
        selectionFollowUpGeneration &+= 1
        activeSelectionFollowUpTask?.cancel()
        activeSelectionFollowUpTask = nil
        pendingSelectionTransformUndo = nil
        pendingUnclearSelectionChoice = nil
        cursorPasteHint.cancelSelectionEditActivityWatch()
        if hideCursorHint {
            cursorPasteHint.hide(animated: false)
        }
        if ownedProcessing,
           !isRecording,
           !isStartingRecording,
           !isFinishingCapture,
           !isRetryingDictation,
           case .processing = notchCoordinator.state {
            notchCoordinator.setState(.idle)
        }
    }

    private func scheduleSelectionFollowUpTask(
        _ operation: @escaping @MainActor (_ generation: UInt64) async -> Void
    ) {
        selectionFollowUpGeneration &+= 1
        let generation = selectionFollowUpGeneration
        activeSelectionFollowUpTask?.cancel()
        activeSelectionFollowUpTask = Task { @MainActor [weak self] in
            await operation(generation)
            guard let self, self.selectionFollowUpGeneration == generation else { return }
            self.activeSelectionFollowUpTask = nil
        }
    }

    private func presentSelectionTransformUndoPill(_ undo: PendingSelectionTransformUndo) {
        pendingSelectionTransformUndo = undo
        selectionFollowUpGeneration &+= 1
        let undoGeneration = selectionFollowUpGeneration
        let action = pasteManager.selectionPostEditAction(
            originalText: undo.originalText,
            replacedText: undo.deliveredText,
            targetApplication: undo.targetApplication,
            windowTitle: undo.windowTitle,
            browserURL: undo.browserURL,
            deliveryMode: settingsManager.pasteDeliveryMode,
            deliveryTarget: undo.deliveryTarget
        )
        let onInvalidate: @MainActor () -> Void = { [weak self] in
            guard let self, self.selectionFollowUpGeneration == undoGeneration else { return }
            self.pendingSelectionTransformUndo = nil
        }
        switch action {
        case .undo:
            cursorPasteHint.showTransformUndo(
                onUndo: { [weak self] in
                    self?.scheduleSelectionFollowUpTask { generation in
                        await self?.undoLastSelectionTransform(generation: generation)
                    }
                },
                onInvalidate: onInvalidate
            )
        case .copyOriginal:
            cursorPasteHint.showTransformUndo(
                actionTitle: "Copy original",
                actionSystemImage: "doc.on.clipboard",
                onUndo: { [weak self] in
                    self?.copyLastSelectionTransformOriginal(generation: undoGeneration)
                },
                onInvalidate: onInvalidate
            )
        }
    }

    private func abortSelectionTransform(
        message: String,
        analyticsReason: String,
        transcript: String
    ) -> DeliveredTextResolution? {
        guard !Task.isCancelled else { return nil }
        // Never drop the user's words: keep the dictated command recoverable
        // from the clipboard even though the transform itself failed.
        let copied = !transcript.isEmpty && pasteManager.copy(text: transcript)
        analyticsManager.capture("selection_transform_aborted", properties: [
            "environment": AppRuntime.appEnvironment.rawValue,
            "reason": analyticsReason,
            "transcript_copied": copied
        ])
        playAudioCue(.warning)
        notchCoordinator.showError(
            copied ? message + " Your dictation was copied to the clipboard." : message,
            subtype: .generic
        )
        return nil
    }

    /// The model could not tell an instruction from dictation. Typing the words
    /// would replace the selection, so leave the document alone, keep the words
    /// on the clipboard, and offer one-click actions by the cursor.
    private func keepSelectionForUnclearIntent(
        command: String,
        processedDictation: String,
        result: TranscriptionResult,
        expectedSessionID: UUID?,
        deliveryTarget: PasteManager.DeliveryTarget?,
        selectionDeliveryTarget: PasteManager.DeliveryTarget?,
        capturedApplication: NSRunningApplication?
    ) -> DeliveredTextResolution? {
        guard !Task.isCancelled else { return nil }
        let destination = selectionDeliveryTarget ?? deliveryTarget
        let targetApp = destination?.application ?? capturedApplication
        let rawSelectedText = result.selectedText ?? ""
        if SelectionTransformSupport.hasTransformableSelectedText(rawSelectedText) {
            pendingUnclearSelectionChoice = PendingUnclearSelectionChoice(
                command: command,
                processedDictation: processedDictation,
                selectedText: rawSelectedText,
                rawSelectedText: result.exactSelectedText ?? rawSelectedText,
                selectedRange: result.selectedRange,
                focusedFieldContent: result.focusedFieldContent,
                targetApplication: targetApp,
                deliveryTarget: destination,
                windowTitle: destination?.windowTitle ?? result.windowTitle,
                browserURL: destination?.browserURL ?? result.browserURL,
                appName: targetApp?.localizedName ?? result.targetApp,
                bundleId: targetApp?.bundleIdentifier ?? result.targetBundleId,
                expectedSessionID: expectedSessionID,
                originatingFinalizationRetirement: activeCaptureFinalizationRetirement
            )
        }
        let clipboardText = processedDictation.isEmpty ? command : processedDictation
        let copied = !clipboardText.isEmpty && pasteManager.copy(text: clipboardText)
        notchCoordinator.showNotice(
            NotchOverlayState.Notice(
                title: "Not sure that was an edit",
                detail: copied ? "Selection kept. Choose an action or press ⌘V." : "Selection kept.",
                icon: "text.cursor"
            ),
            timeout: .seconds(5)
        )
        selectionFollowUpGeneration &+= 1
        cursorPasteHint.showSelectionDisambiguation(
            onEdit: { [weak self] in
                self?.scheduleSelectionFollowUpTask { generation in
                    await self?.applyUnclearSelectionAsEdit(generation: generation)
                }
            },
            onPaste: { [weak self] in
                self?.scheduleSelectionFollowUpTask { generation in
                    await self?.pasteUnclearSelectionAsDictation(generation: generation)
                }
            }
        )
        return nil
    }

    private func undoLastSelectionTransform(generation: UInt64) async {
        guard !Task.isCancelled, selectionFollowUpGeneration == generation else { return }
        guard let undo = pendingSelectionTransformUndo else { return }
        pendingSelectionTransformUndo = nil
        cursorPasteHint.hide(animated: true)

        guard !Self.isAuthSessionSuperseded(
            startingSessionID: undo.expectedSessionID,
            currentSessionID: authManager.activeSessionID
        ) else {
            return
        }

        let restored = await pasteManager.undoSelectionReplacement(
            originalText: undo.originalText,
            replacedText: undo.deliveredText,
            originalRange: undo.originalRange,
            targetApplication: undo.targetApplication,
            windowTitle: undo.windowTitle,
            browserURL: undo.browserURL,
            deliveryMode: settingsManager.pasteDeliveryMode,
            deliveryTarget: undo.deliveryTarget
        )
        guard !Task.isCancelled,
              selectionFollowUpGeneration == generation,
              !Self.isAuthSessionSuperseded(
                  startingSessionID: undo.expectedSessionID,
                  currentSessionID: authManager.activeSessionID
              ) else {
            return
        }
        if restored {
            analyticsManager.capture("selection_transform_undone", properties: [:])
            cursorPasteHint.showConfirmation("Undone")
        } else {
            let copied = pasteManager.copyPlainText(undo.originalText)
            cursorPasteHint.showConfirmation(copied ? "Original copied" : "Couldn't undo")
        }
    }

    private func copyLastSelectionTransformOriginal(generation: UInt64) {
        guard selectionFollowUpGeneration == generation else { return }
        guard let undo = pendingSelectionTransformUndo else { return }
        pendingSelectionTransformUndo = nil
        cursorPasteHint.hide(animated: true)

        guard !Self.isAuthSessionSuperseded(
            startingSessionID: undo.expectedSessionID,
            currentSessionID: authManager.activeSessionID
        ) else {
            return
        }

        let copied = pasteManager.copyPlainText(undo.originalText)
        cursorPasteHint.showConfirmation(copied ? "Original copied" : "Couldn't copy")
    }

    private func applyUnclearSelectionAsEdit(generation: UInt64) async {
        guard !Task.isCancelled, selectionFollowUpGeneration == generation else { return }
        guard let pending = pendingUnclearSelectionChoice else { return }
        pendingUnclearSelectionChoice = nil
        cursorPasteHint.hide(animated: true)

        if let retirement = pending.originatingFinalizationRetirement {
            await retirement.wait()
        }

        guard !Task.isCancelled,
              selectionFollowUpGeneration == generation,
              !Self.isAuthSessionSuperseded(
                  startingSessionID: pending.expectedSessionID,
                  currentSessionID: authManager.activeSessionID
              ),
              !isRecording,
              !isStartingRecording,
              !isFinishingCapture,
              !isRetryingDictation else {
            return
        }

        selectionFollowUpOwningProcessingGeneration = generation
        defer {
            if selectionFollowUpOwningProcessingGeneration == generation {
                selectionFollowUpOwningProcessingGeneration = nil
                if !isRecording,
                   !isStartingRecording,
                   !isFinishingCapture,
                   !isRetryingDictation,
                   case .processing = notchCoordinator.state {
                    notchCoordinator.setState(.idle)
                }
            }
        }
        notchCoordinator.setState(.processing(progress: 0.55, stage: "Editing selection..."))
        let pipelineResult = await resolveSelectionEdit(
            command: pending.command,
            processedDictation: pending.processedDictation,
            selectedText: pending.selectedText,
            selectedRange: pending.selectedRange,
            focusedFieldContent: pending.focusedFieldContent,
            windowTitle: pending.windowTitle,
            appName: pending.appName,
            bundleId: pending.bundleId,
            browserURL: pending.browserURL,
            intentMode: .likelyEdit,
            intentReason: "user_disambiguation_edit",
            forceEdit: true,
            keepWorkflowVisible: true,
            expectedSessionID: pending.expectedSessionID,
            isStillCurrent: { [weak self] in
                guard let self, !Task.isCancelled else { return false }
                guard self.selectionFollowUpGeneration == generation else { return false }
                return !Self.isAuthSessionSuperseded(
                    startingSessionID: pending.expectedSessionID,
                    currentSessionID: self.authManager.activeSessionID
                ) && !self.isRecording && !self.isStartingRecording && !self.isFinishingCapture && !self.isRetryingDictation
            }
        )

        guard !Task.isCancelled,
              selectionFollowUpGeneration == generation,
              !isRecording,
              !isStartingRecording,
              !isFinishingCapture,
              !isRetryingDictation,
              !Self.isAuthSessionSuperseded(
                  startingSessionID: pending.expectedSessionID,
                  currentSessionID: authManager.activeSessionID
              ) else {
            return
        }

        switch pipelineResult {
        case .edited(let resolution):
            await deliverDirectSelectionText(
                resolution.text,
                expectedSelectedText: pending.rawSelectedText,
                originalSelectedText: pending.rawSelectedText,
                originalRange: pending.selectedRange,
                targetApplication: pending.targetApplication,
                deliveryTarget: pending.deliveryTarget,
                windowTitle: pending.windowTitle,
                browserURL: pending.browserURL,
                isSelectionTransform: true,
                expectedSessionID: pending.expectedSessionID,
                generation: generation
            )
        case .replace:
            let pasteText = pending.processedDictation.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackText = pasteText.isEmpty ? pending.command : pasteText
            await deliverDirectSelectionText(
                fallbackText,
                expectedSelectedText: pending.rawSelectedText,
                originalSelectedText: nil,
                originalRange: pending.selectedRange,
                targetApplication: pending.targetApplication,
                deliveryTarget: pending.deliveryTarget,
                windowTitle: pending.windowTitle,
                browserURL: pending.browserURL,
                isSelectionTransform: false,
                expectedSessionID: pending.expectedSessionID,
                generation: generation
            )
        case .unclear, .superseded:
            notchCoordinator.setState(.idle)
        case .aborted:
            break
        }
    }

    private func pasteUnclearSelectionAsDictation(generation: UInt64) async {
        guard !Task.isCancelled, selectionFollowUpGeneration == generation else { return }
        guard let pending = pendingUnclearSelectionChoice else { return }
        pendingUnclearSelectionChoice = nil
        cursorPasteHint.hide(animated: true)

        guard !Self.isAuthSessionSuperseded(
            startingSessionID: pending.expectedSessionID,
            currentSessionID: authManager.activeSessionID
        ),
        !isRecording,
        !isStartingRecording else {
            return
        }

        let trimmedDictation = pending.processedDictation.trimmingCharacters(in: .whitespacesAndNewlines)
        let pasteText = trimmedDictation.isEmpty ? pending.command : trimmedDictation
        guard !pasteText.isEmpty else { return }

        await deliverDirectSelectionText(
            pasteText,
            expectedSelectedText: pending.rawSelectedText,
            originalSelectedText: nil,
            originalRange: pending.selectedRange,
            targetApplication: pending.targetApplication,
            deliveryTarget: pending.deliveryTarget,
            windowTitle: pending.windowTitle,
            browserURL: pending.browserURL,
            isSelectionTransform: false,
            expectedSessionID: pending.expectedSessionID,
            generation: generation
        )
    }

    private func deliverDirectSelectionText(
        _ text: String,
        expectedSelectedText: String,
        originalSelectedText: String?,
        originalRange: SelectionRange?,
        targetApplication: NSRunningApplication?,
        deliveryTarget: PasteManager.DeliveryTarget?,
        windowTitle: String?,
        browserURL: String?,
        isSelectionTransform: Bool,
        expectedSessionID: UUID?,
        generation: UInt64
    ) async {
        guard !Task.isCancelled,
              selectionFollowUpGeneration == generation,
              !isRecording,
              !isStartingRecording,
              !Self.isAuthSessionSuperseded(
                  startingSessionID: expectedSessionID,
                  currentSessionID: authManager.activeSessionID
              ) else {
            return
        }

        defer {
            if isSelectionTransform {
                cursorPasteHint.cancelSelectionEditActivityWatch()
            }
        }
        let outcome = await pasteManager.deliverSelectionFollowUp(
            text: text,
            expectedSelectedText: expectedSelectedText,
            copyToClipboard: settingsManager.copyToClipboardEnabled,
            targetApplication: targetApplication,
            windowTitle: windowTitle,
            browserURL: browserURL,
            selectedRange: originalRange,
            deliveryMode: settingsManager.pasteDeliveryMode,
            deliveryTarget: deliveryTarget,
            isSelectionTransform: isSelectionTransform,
            onDispatch: { [weak self] in
                if isSelectionTransform {
                    self?.cursorPasteHint.beginSelectionEditActivityWatch()
                }
            }
        )
        guard !Task.isCancelled,
              selectionFollowUpGeneration == generation,
              !isRecording,
              !isStartingRecording,
              !Self.isAuthSessionSuperseded(
                  startingSessionID: expectedSessionID,
                  currentSessionID: authManager.activeSessionID
              ) else {
            return
        }

        if outcome.delivered {
            notchCoordinator.setState(.idle)
            if isSelectionTransform,
               let originalSelectedText,
               !originalSelectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if cursorPasteHint.consumeSawUserActivitySinceDispatch() {
                    cursorPasteHint.showConfirmation("Selection edited")
                } else {
                    presentSelectionTransformUndoPill(
                        PendingSelectionTransformUndo(
                            originalText: originalSelectedText,
                            deliveredText: text,
                            originalRange: originalRange,
                            targetApplication: targetApplication,
                            deliveryTarget: deliveryTarget,
                            windowTitle: windowTitle,
                            browserURL: browserURL,
                            expectedSessionID: expectedSessionID
                        )
                    )
                }
            } else {
                cursorPasteHint.showConfirmation("Pasted")
            }
        } else {
            handlePasteFailurePresentation(copiedFallback: outcome.copiedToClipboard, text: text, entryID: nil)
        }
    }

    private func selectionTransformFailureMessage(for failure: TransformFailure) -> String {
        switch failure {
        case .hipaaBlocked, .aiEngineUnavailable:
            return failure.userMessage
        case .signInRequired:
            if AppRuntime.appEnvironment == .development {
                return "Dev sign-in needed. Sign in again in Settings."
            }
            return failure.userMessage
        case .subscriptionSyncFailed:
            if AppRuntime.appEnvironment == .development {
                return "Selection transform could not verify development cloud access. Sign in again to the development app."
            }
            return failure.userMessage
        case .outputRejected(let reason):
            switch reason {
            case "too-long":
                return "That transform came back unusually long. Try a smaller selection or ask for a shorter rewrite."
            case "command-echo", "assistant-response", "transform-explanation":
                return "Transform returned an invalid replacement. Try rephrasing your instruction."
            default:
                return failure.userMessage
            }
        default:
            return failure.userMessage
        }
    }

    private var latestReusableDictation: FeedItem? {
        feedManager.items.first { item in
            item.kind == .dictation &&
            !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func recordActiveInput(
        deviceName: String?,
        routingMessage: String?,
        usesFallback: Bool,
        unavailableDeviceName: String? = nil
    ) {
        activeInputDeviceName = deviceName
        inputRoutingMessage = routingMessage
        inputRoutingUsesFallback = usesFallback
        fallbackUnavailableDeviceName = usesFallback ? unavailableDeviceName : nil
        if isRecording || isStartingRecording || isInCommandMode {
            notchCoordinator.updateRecordingMicrophone(currentRecordingMicrophoneInfo())
        }
    }

    private func fallbackCopyAfterFailedDelivery(text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return pasteManager.copy(text: text)
    }

    private func handlePasteFailurePresentation(
        copiedFallback: Bool,
        text: String? = nil,
        entryID: UUID? = nil
    ) {
        let reason: PasteRecoveryContext.Reason = switch pasteManager.lastDeliveryFailure {
        case .accessibilityPermissionStale: .accessibilityExpired
        case .accessibilityPermissionRequired: .accessibilityNeeded
        case .partialDelivery: .partialDelivery
        default: .couldNotPaste
        }
        notchCoordinator.setPasteRecovery(
            makePasteRecoveryContext(
                text: text,
                entryID: entryID,
                reason: reason,
                copiedToClipboard: copiedFallback
            )
        )
        if pasteManager.lastDeliveryFailure == .partialDelivery {
            playAudioCue(.warning)
            notchCoordinator.showError(
                copiedFallback
                    ? "Part may already be pasted. Check before pasting the clipboard copy."
                    : "Part may already be pasted. Full text is in History.",
                subtype: .paste
            )
            return
        }
        switch DictationDeliveryFailurePolicy.presentation(
            copiedFallback: copiedFallback,
            recoverableIssueNoticesEnabled: settingsManager.recoverableDictationIssueNoticesEnabled,
            failureNeedsUserAction: pasteManager.lastDeliveryFailure?.needsUserAction ?? false
        ) {
        case .copiedFallbackNotice:
            playAudioCue(.warning)
            notchCoordinator.showError(
                copiedFallbackPasteFailureMessage(),
                subtype: .paste
            )
            showRecoveryPasteHint()

        case .copiedFallbackIssue:
            playAudioCue(.warning)
            notchCoordinator.showError(
                copiedFallbackPasteFailureMessage(),
                subtype: .paste
            )
            showRecoveryPasteHint()

        case .blockingIssue:
            playAudioCue(.error)
            notchCoordinator.showError(pasteFailureMessage(), subtype: .paste)
        }
    }

    // MARK: - Smart model switching & buffering status

    func fallbackDictationModelOption(excluding targetID: String? = nil) -> ModelSwitchFallbackOption? {
        let excluded = targetID ?? modelRegistry.active?.id ?? ""
        if let captureFallback = dictationManager.currentFallbackModelOption,
           captureFallback.id != excluded {
            return captureFallback
        }
        return modelRegistry.bestFallbackModel(
            excluding: excluded,
            preferredID: dictationManager.currentCaptureModelID
        )
    }

    func activeModelDownloadTarget() -> (id: String, name: String, isDownloaded: Bool, sizeLabel: String)? {
        guard let active = modelRegistry.active else { return nil }
        return (
            id: active.id,
            name: ModelSwitchPolicy.cleanName(active.displayName),
            isDownloaded: active.isDownloaded || !active.requiresDownload,
            sizeLabel: ModelSwitchPolicy.formattedSize(bytes: active.downloadSizeBytes)
        )
    }

    @discardableResult
    func switchModelFromIndicator(to id: String) -> Bool {
        let previousCaptureID = dictationManager.currentCaptureModelID ?? modelRegistry.active?.id
        let assessment = modelRegistry.assessSwitch(to: id, preferredFallbackID: previousCaptureID)
        let recordingActive = isRecording || isStartingRecording

        switch assessment {
        case .alreadyActiveReady:
            if !recordingActive {
                if case .error(_, subtype: .model) = notchCoordinator.state {
                    notchCoordinator.dismissErrorImmediately()
                } else {
                    notchCoordinator.clearModelStatus()
                }
            }
            return true

        case .instantReady(let targetID, _):
            if recordingActive, let model = modelRegistry.all.first(where: { $0.id == targetID }) {
                dictationManager.switchCaptureModelIfRecording(to: model)
            } else if dictationManager.isWaitingForModelAtStop {
                dictationManager.requestFallbackTranscriber(id: targetID)
            }
            modelRegistry.select(id: targetID, persistSelection: true, cancellingDownload: true)
            if case .error(_, subtype: .model) = notchCoordinator.state {
                notchCoordinator.dismissErrorImmediately()
                if canRetryLastFailedDictation {
                    Task { await self.retryLastFailedDictation() }
                }
            } else {
                notchCoordinator.clearModelStatus()
            }
            return true

        case .needsWarmLoad(let targetID, let targetName, _):
            if recordingActive {
                if let model = modelRegistry.all.first(where: { $0.id == targetID }) {
                    dictationManager.switchCaptureModelIfRecording(to: model)
                }
                modelRegistry.select(id: targetID, persistSelection: true, cancellingDownload: true)
                notchCoordinator.setModelStatus(
                    PillModelStatus(
                        id: UUID(),
                        kind: .warmingWhileListening(modelID: targetID, modelName: targetName)
                    ),
                    autoDismissAfter: .seconds(3.5)
                )
            } else {
                if dictationManager.isWaitingForModelAtStop {
                    dictationManager.requestFallbackTranscriber(id: targetID)
                }
                modelRegistry.select(id: targetID, persistSelection: true, cancellingDownload: true)
                if case .error(_, subtype: .model) = notchCoordinator.state {
                    notchCoordinator.dismissErrorImmediately()
                    if canRetryLastFailedDictation {
                        Task { await self.retryLastFailedDictation() }
                    }
                }
            }
            return true

        case .needsDownload(let targetID, let targetName, _, let sizeLabel, let fallback):
            if !recordingActive, case .error(_, subtype: .model) = notchCoordinator.state {
                notchCoordinator.dismissErrorImmediately()
            }
            notchCoordinator.setModelStatus(
                PillModelStatus(
                    id: UUID(),
                    kind: .needsDownload(
                        modelID: targetID,
                        modelName: targetName,
                        sizeLabel: sizeLabel,
                        duringRecording: recordingActive,
                        fallback: fallback
                    )
                )
            )
            return true

        case .insufficientDiskSpace(_, let targetName, let message, let fallback):
            if !recordingActive, case .error(_, subtype: .model) = notchCoordinator.state {
                notchCoordinator.dismissErrorImmediately()
            }
            notchCoordinator.setModelStatus(
                PillModelStatus(
                    id: UUID(),
                    kind: .unavailable(
                        modelName: targetName,
                        detail: message,
                        fallback: fallback
                    )
                )
            )
            return true

        case .alreadyPreparing(let targetID, let targetName, let isDownloading, let progress):
            if !recordingActive, case .error(_, subtype: .model) = notchCoordinator.state {
                notchCoordinator.dismissErrorImmediately()
            }
            if dictationManager.isWaitingForModelAtStop || isDownloading {
                let fallback = fallbackDictationModelOption(excluding: targetID)
                notchCoordinator.setModelStatus(
                    PillModelStatus(
                        id: UUID(),
                        kind: .bufferingAtStop(
                            modelID: targetID,
                            modelName: targetName,
                            isDownloading: isDownloading,
                            progress: progress,
                            fallback: fallback
                        )
                    )
                )
            } else if recordingActive {
                notchCoordinator.setModelStatus(
                    PillModelStatus(
                        id: UUID(),
                        kind: .warmingWhileListening(modelID: targetID, modelName: targetName)
                    ),
                    autoDismissAfter: .seconds(3.5)
                )
            }
            return true

        case .unknown:
            return false
        }
    }

    func confirmModelDownloadFromIndicator(id: String) {
        let previousCaptureID = dictationManager.currentCaptureModelID ?? modelRegistry.active?.id
        let assessment = modelRegistry.assessSwitch(to: id, preferredFallbackID: previousCaptureID)
        if case .insufficientDiskSpace(_, let name, let msg, let fallback) = assessment {
            notchCoordinator.setModelStatus(
                PillModelStatus(
                    id: UUID(),
                    kind: .unavailable(modelName: name, detail: msg, fallback: fallback)
                )
            )
            return
        }
        guard let model = modelRegistry.all.first(where: { $0.id == id }) else { return }
        let cleanName = ModelSwitchPolicy.cleanName(model.displayName)
        if isRecording || isStartingRecording {
            // Keep capture pinned on the current warm model while the new model downloads.
            let currentName = dictationManager.currentCaptureModelID
                .flatMap { cid in modelRegistry.all.first(where: { $0.id == cid }) }
                .map { ModelSwitchPolicy.cleanName($0.displayName) }
                ?? modelRegistry.active.map { ModelSwitchPolicy.cleanName($0.displayName) }
            modelRegistry.select(id: id, persistSelection: true, cancellingDownload: true)
            Task { [weak self] in
                try? await self?.modelRegistry.prepareActive(source: .settings)
            }
            notchCoordinator.setModelStatus(
                PillModelStatus(
                    id: UUID(),
                    kind: .downloadingForNext(
                        modelID: id,
                        modelName: cleanName,
                        progress: nil,
                        currentModelName: currentName
                    )
                ),
                autoDismissAfter: .seconds(3.5)
            )
        } else {
            modelRegistry.select(id: id, persistSelection: true, cancellingDownload: true)
            if case .error(_, subtype: .model) = notchCoordinator.state {
                notchCoordinator.dismissErrorImmediately()
            }
            notchCoordinator.clearModelStatus()
            Task { [weak self] in
                try? await self?.modelRegistry.prepareActive(source: .settings)
            }
        }
    }

    func useFallbackModelFromIndicator(id: String, retryPendingAudio: Bool) {
        endModelWaitStatusObservation()
        notchCoordinator.clearModelStatus()
        if dictationManager.isWaitingForModelAtStop {
            dictationManager.requestFallbackTranscriber(id: id)
            modelRegistry.select(id: id, persistSelection: true, cancellingDownload: true)
            return
        }
        modelRegistry.select(id: id, persistSelection: true, cancellingDownload: true)
        if case .error(_, subtype: .model) = notchCoordinator.state {
            notchCoordinator.dismissErrorImmediately()
        }
        if retryPendingAudio && canRetryLastFailedDictation {
            Task { await self.retryLastFailedDictation() }
        }
    }

    private func beginModelWaitStatusObservation() {
        modelWaitStatusRevealTask?.cancel()
        modelWaitStatusRevealTask = nil
        modelWaitStatusProgressTask?.cancel()
        modelWaitStatusProgressTask = nil

        modelWaitStatusRevealTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self,
                  !Task.isCancelled,
                  self.dictationManager.isWaitingForModelAtStop else {
                return
            }
            let statusID = UUID()
            let publish: @MainActor () -> Void = { [weak self] in
                guard let self,
                      self.dictationManager.isWaitingForModelAtStop,
                      let activeModel = self.modelRegistry.active else {
                    return
                }
                let isDownloading = self.modelRegistry.isActivelyDownloadingFiles
                let progress: Double? = isDownloading ? self.modelRegistry.downloadProgress : nil
                let fallback = self.fallbackDictationModelOption(excluding: activeModel.id)
                self.notchCoordinator.setModelStatus(
                    PillModelStatus(
                        id: statusID,
                        kind: .bufferingAtStop(
                            modelID: activeModel.id,
                            modelName: ModelSwitchPolicy.cleanName(activeModel.displayName),
                            isDownloading: isDownloading,
                            progress: progress,
                            fallback: fallback
                        )
                    )
                )
            }
            publish()
            self.modelWaitStatusProgressTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard let self, !Task.isCancelled, self.dictationManager.isWaitingForModelAtStop else {
                        return
                    }
                    publish()
                }
            }
        }
    }

    private func endModelWaitStatusObservation() {
        modelWaitStatusRevealTask?.cancel()
        modelWaitStatusRevealTask = nil
        modelWaitStatusProgressTask?.cancel()
        modelWaitStatusProgressTask = nil
        if case .bufferingAtStop = notchCoordinator.activeModelStatus?.kind {
            notchCoordinator.clearModelStatus()
        }
    }

    private func copiedFallbackPasteFailureMessage() -> String {
        let recovery: String
        if !pasteManager.recoveryCopyIsOnClipboard {
            recovery = "Dictation saved — \(historyPasteKeys()) to paste it, or find it in History"
        } else if pasteManager.recoveryClipboardHoldRemaining == nil {
            recovery = "Copied to clipboard — ⌘V to paste"
        } else {
            recovery = "Dictation saved — \(recoveryPasteKeys()) to paste"
        }
        guard pasteManager.lastDeliveryFailure != nil else { return recovery }
        return pasteFailureMessage() + " \(recovery)."
    }

    private func pasteFailureMessage() -> String {
        switch pasteManager.lastDeliveryFailure {
        case .accessibilityPermissionStale:
            return "Accessibility permission expired after an update. Remove Resonant from Accessibility settings, then re-add it from your Applications folder."
        case .accessibilityPermissionRequired:
            if AppRuntime.hasValidMainBundle {
                return "Accessibility access is missing. Open Accessibility and enable Resonant."
            }
            return "Launch Resonant.app, then enable Accessibility for auto-paste."
        case .targetActivationFailed:
            return "Could not focus the target app. Click the field and try again."
        case .noFrontmostTarget:
            return "No target app focused. Click the field and try again."
        case .deliveryUnverified:
            return "Could not confirm insertion in the target field. Click the composer and try again."
        case .secureInputActive:
            return SecureInputHolder.blockedPasteMessage(holder: SecureInputHolder.current())
        case .partialDelivery:
            return "Direct typing stopped partway through. Part of the text may already be in the target field."
        case .destinationChanged:
            return "Destination changed. Your dictation is saved."
        case .unsuitableFocus:
            return "No editable field is focused. Your dictation is saved."
        default:
            return "Could not auto-paste. Try again or copy the text manually."
        }
    }

    /// Attempts Groq-backed dictation cleanup for Pro users via
    /// `DictationCleanupPipeline`, which owns the full clean → lint → repair
    /// sequence. Falls back to local normalization when cloud processing is
    /// unavailable, disabled, or fails, so this is safe to call unconditionally.
    private func makeDirectMeetingAIEnhancer() -> (@Sendable (_ system: String, _ user: String) async -> (text: String, engineLabel: String)?)? {
        guard settingsManager.aiProcessingModeEnum != .offline else { return nil }
        let aiSettings = settingsManager
        return { system, user in
            await AIEngineService.complete(
                system: system,
                user: user,
                task: .meetingNotes,
                settings: aiSettings,
                maxTokens: 1600
            )
        }
    }

    private func cloudCleanupOrOriginal(
        transcript: String,
        result: TranscriptionResult,
        keepWorkflowVisible: Bool,
        emailMode: CloudProcessingSupport.EmailDictationMode,
        expectedSessionID: UUID? = nil,
        expectedDictationID: String? = nil
    ) async -> DeliveredTextResolution {
        // Cloud cleanup only for the account the capture was recorded under.
        let cloudAllowedForCapture = Self.allowsCloudProcessingForCapture(
            captureSessionID: expectedSessionID,
            currentSessionID: authManager.activeSessionID,
            isLoggedIn: authManager.isLoggedIn
        )
        let aiMode = settingsManager.aiProcessingModeEnum
        var pipeline = DictationCleanupPipeline(
            convexClient: convexClient,
            cloudProcessingEnabled: false,
            lowLatencyMode: settingsManager.lowLatencyMode,
            isLoggedIn: cloudAllowedForCapture,
            hasUnlimitedAccess: subscriptionAccess.snapshot.hasUnlimitedAccess,
            isProEntitlement: subscriptionAccess.snapshot.entitlement.isPro,
            fallbackSenderName: settingsManager.resolvedEmailSignoffName,
            recentTexts: recentCloudContextTexts()
        )
        pipeline.polishSettings = settingsManager.dictationPolishSettings
        pipeline.language = settingsManager.transcriptionLanguage
        pipeline.dictionaryTerms = dictionaryStore.knownWrittenForms()
        pipeline.aiDictionaryTerms = dictionaryStore.cloudDictionaryTerms(limit: 50)
        pipeline.finishingBudget = settingsManager.dictationFinishingMode.budget
        pipeline.expectedSessionID = expectedSessionID
        if settingsManager.aiDictationCleanupEnabled && aiMode != .offline {
            let aiSettings = settingsManager
            pipeline.directAICleanupProvider = { transcript, contextHint, terms in
                await AIEngineService.cleanupDictation(
                    transcript: transcript,
                    contextHint: contextHint,
                    dictionaryTerms: terms,
                    settings: aiSettings
                )
            }
        }
        pipeline.onStage = { [weak self] progress, stage in
            guard let self,
                  !self.isRecording,
                  !self.isStartingRecording,
                  !Self.isAuthSessionSuperseded(
                      startingSessionID: expectedSessionID,
                      currentSessionID: self.authManager.activeSessionID
                  ),
                  (expectedDictationID == nil || self.activeDictationID == expectedDictationID) else { return }
            self.notchCoordinator.setState(.processing(progress: progress, stage: stage))
        }
        pipeline.markLatency = { [activeLatencyLogger] label in
            activeLatencyLogger?.mark(label)
        }
        pipeline.captureAnalytics = { [analyticsManager] event, properties in
            analyticsManager.capture(event, properties: properties)
        }

        let outcome = await pipeline.resolve(
            transcript: transcript,
            result: result,
            emailMode: emailMode
        )
        return DeliveredTextResolution(
            text: outcome.text,
            selectionTransformUsed: false,
            cleanup: outcome.cleanup,
            transform: .notApplicable
        )
    }

    private func applySmartLinksIfNeeded(
        to text: String,
        allowSmartLinks: Bool = true,
        source: String
    ) -> String {
        guard allowSmartLinks else { return text }

        let enabledLinks = smartLinkStore.links.filter(\.isEnabled)
        guard !enabledLinks.isEmpty else { return text }

        let (processedText, matchCount) = SmartLinkProcessor().process(text, links: enabledLinks)
        guard processedText != text else { return text }

        analyticsManager.capture("smart_links_applied", properties: [
            "source": source,
            "link_count": enabledLinks.count,
            "match_count": matchCount
        ])
        return processedText
    }

    private func recentCloudContextTexts(limit: Int = 5) -> [String] {
        var seen = Set<String>()
        var recentTexts: [String] = []

        for item in feedManager.items {
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            let key = text.lowercased()
            guard seen.insert(key).inserted else { continue }

            recentTexts.append(text)
            if recentTexts.count >= limit {
                break
            }
        }

        return recentTexts
    }

    private var shouldKeepNotchSyncedToHold: Bool {
        settingsManager.hotkeyMode == .hold
    }

    @discardableResult
    private func cleanupTemporaryRecording(at url: URL?) -> Bool {
        guard let url else { return true }
        return DictationRecordingFileDeletion.removeIfPresent(url)
    }

    private func persistedAudioExists(at path: String?) -> Bool {
        guard let path = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return false }
        let url: URL
        if path.hasPrefix("file://"), let fileURL = URL(string: path), fileURL.isFileURL {
            url = fileURL
        } else if path.hasPrefix("/") {
            url = URL(fileURLWithPath: path)
        } else {
            url = AppSupportPaths.resonantRoot().appendingPathComponent(path)
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private func persistCompletedDictation(
        entry: DictationEntry,
        result: TranscriptionResult,
        resolvedText: String,
        deliveredText: String?,
        autoPasted: Bool,
        autoSent: Bool,
        copiedToClipboard: Bool,
        includeContextMetadata: Bool,
        shouldPersistAudio: Bool,
        authSessionGuard: AuthSessionGuard? = nil,
        ownerSessionID: UUID? = nil,
        captureRecoveryID: UUID? = nil,
        isLifecycleAborted: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> DictationPersistenceOutcome {
        // A guarded entry belongs to one account: if it signs out (or another
        // signs in) before the commit is done, nothing is kept for it.
        func isSuperseded() -> Bool {
            authSessionGuard?.isSuperseded(currentSessionID: authManager.activeSessionID) ?? false
        }
        // Clear Workspace or shutdown began (launch recovery): stop without
        // publishing. Nothing is rolled back here; the clear owns the stores.
        func isAbortedByLifecycle() -> Bool {
            isLifecycleAborted?() ?? false
        }
        let notSaved = DictationPersistenceOutcome(committed: false, rowMayRemainInStore: false, rowDeletedDuringRollback: false)
        guard !isSuperseded(), !isAbortedByLifecycle() else {
            result.coldContextTask?.cancel()
            return notSaved
        }

        // Cold Accessibility metadata is optional and must not hold the outer
        // capture finalizer indefinitely. It normally finishes while ASR and
        // delivery run; give it one short grace period, then commit core text
        // and requested audio without it.
        if includeContextMetadata, let coldContextTask = result.coldContextTask {
            let cold = await DictationAsyncDeadline.valueIfReady(
                coldContextTask,
                timeoutNanoseconds: 15_000_000
            )
            if let cold {
                if let primaryCodeFile = cold.primaryCodeFile {
                    entry.codeFileName = primaryCodeFile
                }
                if let primarySlack = cold.primarySlackRecipient {
                    entry.slackRecipient = primarySlack
                }
                if !cold.visibleTextSnippets.isEmpty {
                    entry.visibleTextSnippetsJSON = encodeJSONStringArray(cold.visibleTextSnippets)
                }
            } else {
                coldContextTask.cancel()
            }
        }

        // Everything written below is rolled back if the account leaves
        // before the commit is done: the row, the archive and the stream.
        guard !isSuperseded(), !isAbortedByLifecycle() else { return notSaved }
        var wroteArchive = false
        /// Undoes a commit whose account left. A saved row is marked for
        /// discard first; if that or its deletion fails, the outcome says the
        /// row may remain, and the marker keeps recovery from replaying it.
        func rollBackForSupersession(dataStoreCommitted: Bool, removeActivity: Bool) async -> DictationPersistenceOutcome {
            if dataStoreCommitted, let captureRecoveryID {
                guard await recoveryStore.markActiveCaptureForDiscard(id: captureRecoveryID) else {
                    return DictationPersistenceOutcome(committed: false, rowMayRemainInStore: true, rowDeletedDuringRollback: false)
                }
            }
            let rowDeleted = await rollbackPersistedDictation(
                entry,
                deleteRow: dataStoreCommitted,
                removeArchive: wroteArchive,
                removeActivity: removeActivity
            )
            return DictationPersistenceOutcome(
                committed: false,
                rowMayRemainInStore: dataStoreCommitted && !rowDeleted,
                rowDeletedDuringRollback: dataStoreCommitted && rowDeleted
            )
        }
        let archiveResult: ArchiveWriter.DictationWriteResult?
        if shouldPersistAudio {
            // The archive copy establishes the durable audio path that must be
            // included in the SwiftData row before its commit.
            wroteArchive = true
            archiveResult = await archiveWriter.writeDictation(
                entry: entry,
                rawTranscript: result.rawTranscript,
                deliveredText: deliveredText,
                recordingURL: result.recordingURL
            )
        } else {
            archiveResult = nil
        }

        guard !isSuperseded() else {
            return await rollBackForSupersession(dataStoreCommitted: false, removeActivity: false)
        }
        guard !isAbortedByLifecycle() else { return notSaved }
        let dataStoreCommitted = await dataStore.save(entry)
        guard !isSuperseded() else {
            return await rollBackForSupersession(dataStoreCommitted: dataStoreCommitted, removeActivity: false)
        }
        guard !isAbortedByLifecycle() else {
            return DictationPersistenceOutcome(
                committed: false,
                rowMayRemainInStore: dataStoreCommitted,
                rowDeletedDuringRollback: false
            )
        }
        let hasSecuredRequestedAudio = !shouldPersistAudio
            || archiveResult?.didCopyRecordingToArchive == true
        let coreCommitted = dataStoreCommitted && hasSecuredRequestedAudio
        let activityTask = Task { @MainActor in
            if let hook = self.beforeDictationActivityTaskWriteForTesting {
                await hook()
            }
            // Queued: the account or the workspace may have gone meanwhile.
            guard coreCommitted,
                  !(authSessionGuard?.isSuperseded(currentSessionID: self.authManager.activeSessionID) ?? false),
                  isLifecycleAborted?() != true else {
                return false
            }
            return await self.activityStreamWriter.writeDictationEvent(
                result: result,
                resolvedText: resolvedText,
                entry: entry,
                autoPasted: autoPasted,
                autoSent: autoSent,
                copiedToClipboard: copiedToClipboard,
                saveAudioEnabled: shouldPersistAudio,
                includeContextMetadata: includeContextMetadata
            )
        }
        if !shouldPersistAudio, dataStoreCommitted {
            guard !isSuperseded() else {
                // Let the stream append land before removing it, so it cannot
                // reappear after the rollback.
                _ = await activityTask.value
                return await rollBackForSupersession(dataStoreCommitted: true, removeActivity: coreCommitted)
            }
            // Keep the secondary mirror owned by the terminal finalizer. Clear
            // Workspace waits that finalizer, so an old write cannot recreate
            // Markdown after the archive has been removed.
            if !isAbortedByLifecycle() {
                wroteArchive = true
                _ = await archiveWriter.writeDictation(
                    entry: entry,
                    rawTranscript: result.rawTranscript,
                    deliveredText: deliveredText,
                    recordingURL: nil
                )
            }
        }
        // The marker is cleared only after the app's queryable history row is
        // committed. Markdown is a useful backup, but it cannot replace the
        // row users expect to find in Resonant after relaunch.
        let hasDurableText = dataStoreCommitted
        let activityCommitted = await activityTask.value
        guard !isSuperseded() else {
            return await rollBackForSupersession(dataStoreCommitted: dataStoreCommitted, removeActivity: coreCommitted)
        }
        guard !isAbortedByLifecycle() else {
            return DictationPersistenceOutcome(
                committed: false,
                rowMayRemainInStore: dataStoreCommitted,
                rowDeletedDuringRollback: false
            )
        }
        let committed = coreCommitted && activityCommitted
        if dataStoreCommitted {
            notifyMemorySourceUpdated(type: .dictation, id: entry.id)
        }
        if committed {
            feedManager.record(entry)
            scheduleJournalGeneration(for: entry.date, ownerSessionID: ownerSessionID)
            workspaceSyncEngine.markExportNeeded()
            cleanupTemporaryRecording(at: result.recordingURL)
        } else {
            Self.log.error(
                "Dictation durable handoff incomplete text=\(hasDurableText, privacy: .public) audio=\(hasSecuredRequestedAudio, privacy: .public) activity=\(activityCommitted, privacy: .public)"
            )
        }
        return DictationPersistenceOutcome(
            committed: committed,
            rowMayRemainInStore: dataStoreCommitted,
            rowDeletedDuringRollback: false
        )
    }

    /// What a dictation commit left behind.
    private struct DictationPersistenceOutcome {
        /// Fully committed (row, audio, stream).
        let committed: Bool
        /// A history row may still be in the store (committed, or a rollback
        /// that could not delete it).
        let rowMayRemainInStore: Bool
        /// The commit was rolled back and its row deleted.
        let rowDeletedDuringRollback: Bool
    }

    /// Tests make the rollback's row deletion fail.
    @ObservationIgnored var deleteDictationEntryForRollbackOverrideForTesting: ((DictationEntry) async -> Bool)?

    /// Undoes what a dictation commit wrote: its history row (and feed
    /// item), its archive files and its activity-stream event. Returns
    /// whether everything asked for is gone: the row (always true when not
    /// asked to delete it), the archive files and the stream event.
    @discardableResult
    private func rollbackPersistedDictation(
        _ entry: DictationEntry,
        deleteRow: Bool,
        removeArchive: Bool,
        removeActivity: Bool
    ) async -> Bool {
        var rowDeleted = true
        if deleteRow {
            if let override = deleteDictationEntryForRollbackOverrideForTesting {
                rowDeleted = await override(entry)
            } else {
                rowDeleted = await dataStore.delete(entry)
            }
            if rowDeleted {
                feedManager.remove(id: entry.id)
                await retractMemorySource(type: .dictation, id: entry.id)
            }
        }
        var archiveRemoved = true
        if removeArchive {
            archiveRemoved = await archiveWriter.removeDictation(
                id: entry.id,
                date: entry.date,
                audioRelativePath: entry.audioPath
            )
            if archiveRemoved {
                entry.audioPath = nil
            }
        }
        var activityRemoved = true
        if removeActivity {
            activityRemoved = await activityStreamWriter.removeEvent(id: entry.id, date: entry.date)
        }
        return rowDeleted && archiveRemoved && activityRemoved
    }

    /// Homebrew records every cask it installs under its Caskroom, so the
    /// receipt directory tells a brew install from a DMG drag-install.
    private static func installSource() -> String {
        let caskrooms = ["/opt/homebrew/Caskroom/resonant", "/usr/local/Caskroom/resonant"]
        if caskrooms.contains(where: { FileManager.default.fileExists(atPath: $0) }) {
            return "homebrew"
        }
        return Bundle.main.bundlePath.hasPrefix("/Applications/") ? "dmg" : "other"
    }

    /// Checks if the app bundle still carries the com.apple.quarantine xattr,
    /// which means the user downloaded it and macOS flagged it. If true on
    /// first launch, the user had to click through Gatekeeper to get here.
    private static func appWasQuarantined() -> Bool {
        let path = Bundle.main.bundlePath
        let attr = "com.apple.quarantine"
        return getxattr(path, attr, nil, 0, 0, XATTR_NOFOLLOW) > 0
    }

    // MARK: - Debug: Seed Test Meetings

    #if DEBUG
    func seedTestMeetings() async {
        let calendar = Calendar.current
        let now = Date()

        struct FakeMeeting {
            let title: String
            let app: MeetingApp?
            let minutesAgo: Int
            let durationMinutes: Int
            let transcript: [(MeetingSpeaker, String)]
            let notes: String
            let postNotes: String
        }

        let fakeMeetings: [FakeMeeting] = [
            FakeMeeting(
                title: "Q2 Product Roadmap Review",
                app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
                minutesAgo: 45,
                durationMinutes: 52,
                transcript: [
                    (.you, "Let's walk through the Q2 priorities. I've updated the roadmap in Notion with the latest estimates."),
                    (.participant(id: "SPEAKER_0"), "Sounds good. Can we start with the mobile push notification feature? The marketing team is asking about the timeline."),
                    (.you, "Sure. We're targeting mid-April for the beta. The backend work is mostly done, just need to wire up the APNs integration."),
                    (.participant(id: "SPEAKER_1"), "I have a concern about the rate limiting on notifications. We saw some issues in staging last week."),
                    (.you, "Good point. I'll add a task to investigate that. Let's cap it at 10 per hour per user for now."),
                    (.participant(id: "SPEAKER_0"), "That works. What about the analytics dashboard redesign?"),
                    (.participant(id: "SPEAKER_1"), "I've been prototyping some ideas. The current charts are too cluttered. I want to move to a card-based layout."),
                    (.you, "Love it. Can you share the Figma link in Slack after this? I'll review it this afternoon."),
                    (.participant(id: "SPEAKER_0"), "One more thing — the investor demo is on April 15th. We need the onboarding flow polished by then."),
                    (.you, "Noted. I'll prioritize that this sprint."),
                ],
                notes: "- Mobile push beta: mid-April\n- Rate limit: 10/hr/user\n- Review Figma for dashboard redesign\n- Investor demo: April 15",
                postNotes: "Action items sent to #product-updates channel"
            ),
            FakeMeeting(
                title: "Sprint Retrospective",
                app: MeetingApp(bundleID: "com.google.Chrome", name: "Google Meet"),
                minutesAgo: 180,
                durationMinutes: 35,
                transcript: [
                    (.participant(id: "SPEAKER_0"), "Alright, let's start with what went well this sprint."),
                    (.you, "The deployment pipeline improvements saved us a lot of time. We went from 20-minute builds down to 8 minutes."),
                    (.participant(id: "SPEAKER_1"), "Agreed. Also, the pair programming sessions on the auth refactor were really productive."),
                    (.participant(id: "SPEAKER_0"), "What could we improve?"),
                    (.you, "We need better test coverage on the meeting transcription engine. We had two regressions that slipped through."),
                    (.participant(id: "SPEAKER_1"), "I think we should also timebox code reviews to 24 hours. Some PRs sat for three days last sprint."),
                    (.participant(id: "SPEAKER_0"), "Fair. Let's add that to our working agreement. Any blockers for next sprint?"),
                    (.you, "I'm waiting on API credentials from the calendar integration vendor. I'll follow up today."),
                ],
                notes: "- Build time: 20min → 8min\n- Need more tests on transcription engine\n- 24hr code review SLA proposed",
                postNotes: ""
            ),
            FakeMeeting(
                title: "Design Review: Settings Overhaul",
                app: MeetingApp(bundleID: "com.figma.Desktop", name: "Figma"),
                minutesAgo: 1500,
                durationMinutes: 28,
                transcript: [
                    (.you, "I've been iterating on the settings layout. The current tab approach doesn't scale well — we have 9 tabs now."),
                    (.them, "Have you considered a sidebar navigation pattern instead? Like System Settings on macOS."),
                    (.you, "That's exactly what I'm proposing. Let me share my screen. See this prototype — grouped sections with search."),
                    (.them, "Oh this is much cleaner. I like the search. What about discoverability of new features?"),
                    (.you, "I was thinking a subtle badge on new items. Nothing aggressive, just a small blue dot."),
                    (.them, "That works. The color palette looks great too. Are you sticking with the blue and amber?"),
                    (.you, "Yes. Green for success states, amber for warnings, blue for primary actions. No purple."),
                    (.them, "Perfect. When can we get this into a build?"),
                    (.you, "I'll have the sidebar shell ready by end of week. We can migrate tabs one at a time."),
                ],
                notes: "- Sidebar nav replaces tabs\n- Search + grouped sections\n- Blue dot badge for new features\n- Shell ready by EOW",
                postNotes: "Shared Figma link: https://figma.com/file/abc123/settings-redesign"
            ),
            FakeMeeting(
                title: "1:1 with Marcus",
                app: MeetingApp(bundleID: "com.microsoft.teams2", name: "Microsoft Teams"),
                minutesAgo: 2880,
                durationMinutes: 25,
                transcript: [
                    (.you, "Hey Marcus, how's the week going?"),
                    (.them, "Pretty good. I finished the webhook reliability improvements yesterday. Retry logic with exponential backoff."),
                    (.you, "Nice. I saw the PR — clean implementation. How are you feeling about the meeting feature work?"),
                    (.them, "Excited but a bit overwhelmed. The audio processing pipeline is more complex than I expected."),
                    (.you, "That's totally fair. Let's break it down into smaller chunks. What's the next concrete milestone?"),
                    (.them, "Getting the speaker diarization working reliably. Right now it sometimes merges two speakers."),
                    (.you, "Do you need any resources? I can pair with you on the audio buffer logic."),
                    (.them, "That would be great actually. Maybe Thursday afternoon?"),
                    (.you, "Done. I'll block 2-4pm. Anything else on your mind?"),
                    (.them, "Just want to make sure I'm on track for the mid-year review. Any feedback so far?"),
                    (.you, "You're doing great. Your code quality has been consistently high and you're ramping fast on the audio work."),
                ],
                notes: "- Webhook retry logic shipped\n- Speaker diarization needs work\n- Pairing session Thursday 2-4pm",
                postNotes: "Follow up: send Marcus the audio processing reference docs"
            ),
            FakeMeeting(
                title: "Customer Feedback Session — Acme Corp",
                app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
                minutesAgo: 4320,
                durationMinutes: 42,
                transcript: [
                    (.participant(id: "SPEAKER_0"), "Thanks for joining. We've been using Resonant for about three weeks now and have some feedback."),
                    (.you, "Great, we'd love to hear it. What's been working well?"),
                    (.participant(id: "SPEAKER_0"), "The dictation accuracy is impressive. Our legal team especially loves it for drafting contracts."),
                    (.participant(id: "SPEAKER_1"), "I use the meeting transcription daily. Being able to search past meetings has been a game changer."),
                    (.you, "That's wonderful to hear. Any pain points?"),
                    (.participant(id: "SPEAKER_0"), "The meeting recordings sometimes miss the first few seconds of audio."),
                    (.you, "We're aware of that issue and have a fix shipping next week. It's a buffer timing problem."),
                    (.participant(id: "SPEAKER_1"), "Can we get an API to pull transcripts into our internal wiki?"),
                    (.you, "Absolutely. We have a local API that we're expanding. I'll send you the docs."),
                    (.participant(id: "SPEAKER_0"), "One more thing — any plans for team sharing? We'd love to share meeting summaries across our org."),
                    (.you, "It's on our roadmap for Q3. We're designing the sharing model right now."),
                ],
                notes: "- Legal team is a power user segment\n- Audio buffer fix shipping next week\n- API docs to send\n- Team sharing request (Q3 roadmap)",
                postNotes: "Sent API documentation link to sarah@acmecorp.com"
            ),
            FakeMeeting(
                title: "Investor Update Call",
                app: MeetingApp(bundleID: "com.google.Chrome", name: "Google Meet"),
                minutesAgo: 60 * 24 * 4,
                durationMinutes: 30,
                transcript: [
                    (.you, "Good morning everyone. Let me give you a quick update on our progress since last month."),
                    (.participant(id: "SPEAKER_0"), "Looking forward to it. How are the user numbers?"),
                    (.you, "We crossed 2,000 active users last week. Growth is about 15% week over week."),
                    (.participant(id: "SPEAKER_1"), "That's solid. What's driving the growth?"),
                    (.you, "Word of mouth, primarily. Our NPS is 72, which is exceptional for a productivity tool."),
                    (.participant(id: "SPEAKER_0"), "Revenue trajectory?"),
                    (.you, "ARR is at $180K. We expect to hit $300K by end of Q2 with the enterprise tier launch."),
                    (.participant(id: "SPEAKER_1"), "When does the enterprise tier go live?"),
                    (.you, "April 20th. We have three companies in private beta already — all converting to paid."),
                    (.participant(id: "SPEAKER_0"), "Excellent. Keep up the momentum."),
                ],
                notes: "- 2K active users, 15% WoW growth\n- NPS: 72\n- ARR: $180K, targeting $300K EOQ2\n- Enterprise launch April 20",
                postNotes: ""
            ),
            FakeMeeting(
                title: "Bug Triage — Audio Issues",
                app: MeetingApp(bundleID: "com.linear", name: "Linear"),
                minutesAgo: 60 * 5,
                durationMinutes: 18,
                transcript: [
                    (.you, "We have four audio-related bugs from this week. Let's triage them."),
                    (.them, "First one is the recording cutoff on Bluetooth headphones. I can reproduce it consistently."),
                    (.you, "That's P1. It affects a lot of AirPods users. What's the root cause?"),
                    (.them, "The audio session category isn't set correctly when switching from built-in mic to Bluetooth."),
                    (.you, "Okay, let's fix that today. Next one?"),
                    (.them, "Echo detection false positive — it's marking single-speaker meetings as having echo."),
                    (.you, "P2. We can adjust the threshold. The current sensitivity is too aggressive."),
                    (.them, "Last two are edge cases with very long meetings. Memory grows unbounded after about 3 hours."),
                    (.you, "That's the utterance buffer. We need to flush to disk periodically. P1 as well — people do long workshops."),
                ],
                notes: "- P1: Bluetooth audio session fix (today)\n- P2: Echo detection threshold\n- P1: Memory growth in long meetings — flush utterance buffer",
                postNotes: "Created Linear issues: AUD-142, AUD-143, AUD-144"
            ),
        ]

        for fake in fakeMeetings {
            let id = UUID()
            let startDate = calendar.date(byAdding: .minute, value: -fake.minutesAgo, to: now)!
            let endDate = calendar.date(byAdding: .minute, value: fake.durationMinutes, to: startDate)!

            let utterances: [MeetingUtterance] = fake.transcript.enumerated().map { index, pair in
                let offsetSeconds = Double(index) * (Double(fake.durationMinutes * 60) / Double(fake.transcript.count))
                return MeetingUtterance(
                    text: pair.1,
                    speaker: pair.0,
                    timestamp: startDate.addingTimeInterval(offsetSeconds),
                    mediaOffsetSeconds: offsetSeconds
                )
            }

            let session = CompletedMeetingSession(
                id: id,
                startedAt: startDate,
                endedAt: endDate,
                detectedApp: fake.app,
                suggestedTitle: fake.title,
                captureContext: .adHoc(title: fake.title, recordingOrigin: .manual),
                speakerAliases: [:],
                utterances: utterances,
                liveNotes: fake.notes,
                postMeetingNotes: fake.postNotes,
                recordingURL: nil,
                shouldDeleteRecordingAfterSave: false
            )

            let entry = MeetingEntry(
                id: id,
                startedAt: startDate,
                endedAt: endDate,
                detectedApp: fake.app?.name,
                customTitle: fake.title,
                durationSeconds: session.durationSeconds,
                wordCount: session.wordCount,
                userNotes: fake.notes.isEmpty ? nil : fake.notes,
                postMeetingNotes: fake.postNotes.isEmpty ? nil : fake.postNotes
            )

            await archiveWriter.writeMeeting(session: session, entry: entry)
            dataStore.context?.insert(entry)
        }

        dataStore.saveChanges()
    }
    #endif

    // MARK: - Unified Memory

    private var isMemoryCaptureActive: Bool {
        isClearingWorkspace
            || isRecording
            || isStartingRecording
            || isFinishingCapture
            || meetingRecorderManager?.isRecording == true
            || meetingRecorderManager?.isStartingSession == true
            || meetingRecorderManager?.isFinalizing == true
            || meetingRecorderManager?.isDiscarding == true
    }

    func notifyMemorySourceUpdated(type: MemorySourceType, id: UUID) {
        guard !isClearingWorkspace else { return }
        let reconciler = memoryReconciler
        let router = memoryExtractionRouter
        let pendingQueue = memoryPendingExtractionQueue
        let settings = settingsManager
        let isCaptureActiveNow = isMemoryCaptureActive
        let isExtractionEnabled: @Sendable () async -> Bool = {
            await MainActor.run {
                settings.memoryAIExtractionEnabled
                    && settings.aiProcessingModeEnum != .offline
            }
        }
        let checkCaptureActive: @Sendable () async -> Bool = { @MainActor [weak self] in
            guard let self else { return true }
            return self.isMemoryCaptureActive
        }
        let checkClearingWorkspace: @Sendable () async -> Bool = { @MainActor [weak self] in
            guard let self else { return true }
            return self.isClearingWorkspace
        }

        Task.detached(priority: .utility) {
            let token = await pendingQueue.captureAdmissionToken(type: type, id: id)
            if isCaptureActiveNow {
                guard !(await checkClearingWorkspace()) else { return }
                _ = await pendingQueue.enqueue(type: type, id: id, token: token)
                // Guard against capture ending before the detached enqueue ran.
                if !(await checkCaptureActive()) {
                    await Self.drainPendingMemoryExtractionsLoop(
                        pendingQueue: pendingQueue,
                        reconciler: reconciler,
                        router: router,
                        isExtractionEnabled: isExtractionEnabled,
                        isCaptureActive: checkCaptureActive,
                        isClearingWorkspace: checkClearingWorkspace
                    )
                }
                return
            }

            let stepResult = await Self.indexAndMaybeExtractMemorySource(
                type: type,
                id: id,
                reconciler: reconciler,
                router: router,
                isExtractionEnabled: isExtractionEnabled
            )
            switch stepResult {
            case .deferredCaptureActive:
                guard !(await checkClearingWorkspace()) else { return }
                _ = await pendingQueue.enqueue(type: type, id: id, token: token)
                if !(await checkCaptureActive()) {
                    await Self.drainPendingMemoryExtractionsLoop(
                        pendingQueue: pendingQueue,
                        reconciler: reconciler,
                        router: router,
                        isExtractionEnabled: isExtractionEnabled,
                        isCaptureActive: checkCaptureActive,
                        isClearingWorkspace: checkClearingWorkspace
                    )
                }
            case .deferredConcurrencyLimited:
                guard !(await checkClearingWorkspace()) else { return }
                _ = await pendingQueue.enqueue(type: type, id: id, token: token)
                // Guard against the concurrency slot releasing between deferral and enqueue.
                if await router.hasAvailableConcurrencySlot(), !(await checkCaptureActive()) {
                    await Self.drainPendingMemoryExtractionsLoop(
                        pendingQueue: pendingQueue,
                        reconciler: reconciler,
                        router: router,
                        isExtractionEnabled: isExtractionEnabled,
                        isCaptureActive: checkCaptureActive,
                        isClearingWorkspace: checkClearingWorkspace
                    )
                }
            case .completed:
                if !(await pendingQueue.isEmpty()), !(await checkCaptureActive()) {
                    await Self.drainPendingMemoryExtractionsLoop(
                        pendingQueue: pendingQueue,
                        reconciler: reconciler,
                        router: router,
                        isExtractionEnabled: isExtractionEnabled,
                        isCaptureActive: checkCaptureActive,
                        isClearingWorkspace: checkClearingWorkspace
                    )
                }
            }
        }
    }

    /// Drains any incremental memory updates previously deferred due to active audio capture
    /// or extraction concurrency caps, re-fetching fresh canonical state from `MemoryReconciler`
    /// so deleted, refined, or already-enriched sources are handled cleanly.
    func drainPendingMemoryExtractions() {
        guard !isClearingWorkspace, !isMemoryCaptureActive else { return }
        let reconciler = memoryReconciler
        let router = memoryExtractionRouter
        let pendingQueue = memoryPendingExtractionQueue
        let settings = settingsManager
        let isExtractionEnabled: @Sendable () async -> Bool = {
            await MainActor.run {
                settings.memoryAIExtractionEnabled
                    && settings.aiProcessingModeEnum != .offline
            }
        }
        let checkCaptureActive: @Sendable () async -> Bool = { @MainActor [weak self] in
            guard let self else { return true }
            return self.isMemoryCaptureActive
        }
        let checkClearingWorkspace: @Sendable () async -> Bool = { @MainActor [weak self] in
            guard let self else { return true }
            return self.isClearingWorkspace
        }
        Task.detached(priority: .utility) {
            await Self.drainPendingMemoryExtractionsLoop(
                pendingQueue: pendingQueue,
                reconciler: reconciler,
                router: router,
                isExtractionEnabled: isExtractionEnabled,
                isCaptureActive: checkCaptureActive,
                isClearingWorkspace: checkClearingWorkspace
            )
        }
    }

    private enum IncrementalExtractionStepResult: Sendable {
        case completed(MemoryExtractionOutcome?)
        case deferredCaptureActive
        case deferredConcurrencyLimited
    }

    private static func drainPendingMemoryExtractionsLoop(
        pendingQueue: MemoryPendingExtractionQueue,
        reconciler: MemoryReconciler,
        router: MemoryExtractionRouter,
        isExtractionEnabled: @escaping @Sendable () async -> Bool,
        isCaptureActive: @escaping @Sendable () async -> Bool,
        isClearingWorkspace: @escaping @Sendable () async -> Bool
    ) async {
        guard await pendingQueue.beginDrainOrScheduleFollowUp() else { return }

        var pausedForDeferral = false
        while true {
            pausedForDeferral = false
            while let item = await pendingQueue.dequeue() {
                if await isClearingWorkspace() {
                    await pendingQueue.finishDrainPaused()
                    return
                }
                if await isCaptureActive() {
                    _ = await pendingQueue.enqueue(
                        type: item.key.type,
                        id: item.key.id,
                        token: item.token,
                        front: true
                    )
                    pausedForDeferral = true
                    break
                }

                let stepResult = await Self.indexAndMaybeExtractMemorySource(
                    type: item.key.type,
                    id: item.key.id,
                    reconciler: reconciler,
                    router: router,
                    isExtractionEnabled: isExtractionEnabled
                )
                switch stepResult {
                case .deferredCaptureActive, .deferredConcurrencyLimited:
                    if !(await isClearingWorkspace()) {
                        _ = await pendingQueue.enqueue(
                            type: item.key.type,
                            id: item.key.id,
                            token: item.token,
                            front: true
                        )
                    }
                    pausedForDeferral = true
                case .completed:
                    break
                }
                if pausedForDeferral {
                    break
                }
            }

            if pausedForDeferral {
                await pendingQueue.finishDrainPaused()
                // Single race-closing recheck in case capture ended or slot opened right as we paused.
                if !(await isClearingWorkspace()),
                   !(await isCaptureActive()),
                   await router.hasAvailableConcurrencySlot(),
                   !(await pendingQueue.isEmpty()),
                   await pendingQueue.beginDrainOrScheduleFollowUp() {
                    continue
                }
                return
            }

            if !(await pendingQueue.finishDrainPassShouldContinue()) {
                return
            }
        }
    }

    private static func indexAndMaybeExtractMemorySource(
        type: MemorySourceType,
        id: UUID,
        reconciler: MemoryReconciler,
        router: MemoryExtractionRouter,
        isExtractionEnabled: @Sendable () async -> Bool
    ) async -> IncrementalExtractionStepResult {
        let indexOutcome = await reconciler.indexSourceWithOutcome(type: type, id: id)
        let indexed: MemoryReconciler.IndexedSourceResult
        switch indexOutcome {
        case .deferredCaptureActive:
            return .deferredCaptureActive
        case .skippedOrRejected:
            return .completed(nil)
        case .indexed(let result):
            indexed = result
        }
        guard indexed.needsEnrichment else {
            return .completed(nil)
        }
        // Incremental AI extraction runs ONLY on newly indexed/updated sources when opted in.
        // Explicit `rebuildMemoryIndex()` and periodic historical sweeps remain 100% $0 deterministic.
        guard await isExtractionEnabled() else {
            return .completed(nil)
        }
        guard let request = MemoryExtractionRequest.from(
            snapshot: indexed.snapshot,
            workspaceGeneration: indexed.workspaceGeneration
        ) else {
            return .completed(nil)
        }
        let outcome = await router.extractAndCommit(request)
        switch outcome {
        case .deferred(reason: .captureActive):
            return .deferredCaptureActive
        case .deferred(reason: .concurrencyLimited):
            return .deferredConcurrencyLimited
        default:
            return .completed(outcome)
        }
    }

    func notifyMemorySourceDeleted(type: MemorySourceType, id: UUID) {
        let reconciler = memoryReconciler
        let pendingQueue = memoryPendingExtractionQueue
        Task.detached(priority: .utility) {
            await pendingQueue.remove(type: type, id: id)
            try? await reconciler.removeSource(type: type, id: id)
        }
    }

    /// Awaits tombstone recording and SQLite retraction before returning to the caller.
    func retractMemorySource(type: MemorySourceType, id: UUID) async {
        await memoryPendingExtractionQueue.remove(type: type, id: id)
        do {
            try await memoryReconciler.removeSource(type: type, id: id)
        } catch {
            Self.log.error("Memory retraction failed type=\(type.rawValue, privacy: .public) id=\(id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    func memoryStatusSnapshot() async -> MemoryStatusSnapshot {
        let paths = MemoryStoragePaths.resolve(forStoreURL: dataStore.resolvedStoreURL())
        return await Task.detached(priority: .userInitiated) {
            MemoryQueryService(paths: paths).status()
        }.value
    }

    func rebuildMemoryIndex() async throws -> MemoryStatusSnapshot {
        _ = try await memoryReconciler.rebuild()
        return await memoryStatusSnapshot()
    }

    func clearAndPauseMemoryIndex() async throws -> MemoryStatusSnapshot {
        await memoryPendingExtractionQueue.clearAll()
        await memoryExtractionRouter.cancelAllInFlight()
        try await memoryReconciler.clearAndPause()
        return await memoryStatusSnapshot()
    }

    func resumeMemoryIndex() async throws -> MemoryStatusSnapshot {
        _ = try await memoryReconciler.resume()
        return await memoryStatusSnapshot()
    }

    /// Deletes all learned participant voiceprints and refreshes Unified Memory resolved entities.
    /// Rejects without mutating the vault while a workspace clear is in progress.
    /// If identity refresh fails after vault deletion, memory reads are fenced `.stale` and the error is rethrown.
    func resetMeetingVoiceprints(
        vault: MeetingVoiceprintVault = MeetingVoiceprintVault()
    ) async throws {
        guard !isClearingWorkspace else {
            let error = MemoryDatabaseError.workspaceClearInProgress
            Self.log.error("Voiceprint reset rejected while workspace clear is in progress.")
            throw error
        }
        do {
            _ = try await memoryReconciler.resetVoiceprints(vault: vault)
            invalidatePersonMergeUndos()
            voiceprintSuggestionService.invalidateCache()
        } catch {
            Self.log.error("Voiceprint reset / memory identity refresh failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    /// Deletes a single learned participant voiceprint by `personKey` and refreshes Unified Memory resolved entities.
    /// Rejects without mutating the vault while a workspace clear is in progress.
    /// If identity refresh fails after vault deletion, memory reads are fenced `.stale` and the error is rethrown.
    @discardableResult
    func deleteMeetingVoiceprint(
        personKey: String,
        vault: MeetingVoiceprintVault = MeetingVoiceprintVault()
    ) async throws -> Bool {
        guard !isClearingWorkspace else {
            let error = MemoryDatabaseError.workspaceClearInProgress
            Self.log.error("Voiceprint delete rejected while workspace clear is in progress.")
            throw error
        }
        do {
            let deleted = try await memoryReconciler.deleteVoiceprint(personKey: personKey, vault: vault)
            if deleted {
                invalidatePersonMergeUndos(touchingKeys: OrganizationStore.shared.allPersonKeys(for: personKey))
                voiceprintSuggestionService.invalidateCache()
            }
            return deleted
        } catch {
            Self.log.error("Voiceprint delete / memory identity refresh failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    /// Invoked after speaker alias enrollment/rename/clear finishes mutating the voiceprint vault
    /// so Unified Memory re-indexes the meeting and refreshes resolved entities from the updated vault.
    func handleMeetingSpeakerAliasesMutated(meetingID: UUID) async {
        invalidatePersonMergeUndos(forMeetingID: meetingID)
        voiceprintSuggestionService.invalidateCache()
        await memoryReconciler.indexSource(type: .meeting, id: meetingID)
        _ = await refreshMemoryIdentityResolution()
    }

    /// Recomputes Unified Memory resolved entities/aliases immediately after voiceprint
    /// changes or revocation so vault-derived links cannot linger in `resolved_entities`.
    /// Returns `false` (after fencing readers `.stale`) if refresh fails.
    @discardableResult
    func refreshMemoryIdentityResolution() async -> Bool {
        do {
            try await memoryReconciler.refreshResolvedEntities(fenceStaleOnFailure: true)
            return true
        } catch {
            Self.log.error("Memory identity refresh failed (readers fenced stale): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
