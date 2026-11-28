import AppKit
import ApplicationServices
import Defaults
import EventKit
import Foundation
import KeyboardShortcuts
import Observation
import SwiftData
import UserNotifications
import os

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
        let meeting: MeetingContextDetector.DetectedMeeting
        let reason: MeetingAutoStopEvaluator.StopReason
        let startedAt: Date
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

    let modelRegistry        = ModelRegistry()
    let meetingBackendDownloader = MeetingBackendDownloader()
    let settingsManager      = SettingsManager.shared
    let hotkeyManager        = HotkeyManager()
    let pasteManager: PasteManager
    let dictationMediaController = DictationMediaController()
    let systemOutputAudioController = SystemOutputAudioController()
    let audioRecorder        = AudioRecorder()
    let dictationLivePreview = DictationLivePreviewController()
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
    @ObservationIgnored private var bottomDictationPill: BottomDictationPillController?
    let cursorPasteHint      = CursorPasteHintController()
    let audioCuePlayer       = AudioCuePlayer()
    let activityStreamWriter: ActivityStreamWriter
    let commandRouter        = CommandRouter()
    let dispatchLearningStore = DispatchLearningStore()
    let dispatchTrialStore   = DispatchTrialStore()
    let patternInferenceEngine = PatternInferenceEngine()
    let archiveWriter: ArchiveWriter
    let recoveryStore: RecoveryStore
    let meetingPromptNotifier = MeetingPromptNotifier()
    let wordLearnPromptNotifier = WordLearnPromptNotifier()
    let meetingWebhookSender = MeetingWebhookSender()
    let calendarHintSource = EventKitMeetingCalendarHintSource()
    let ambientContextCollector: AmbientContextCollector
    let mcpManager: MCPManager
    let localAPIServer: LocalAPIServer
    let settingsWindowController  = SettingsWindowController()
    let onboardingWindowController = OnboardingWindowController()
    let authWindowController = AuthWindowController()
    let enjoymentPromptWindowController = EnjoymentPromptWindowController()
    @ObservationIgnored let billingCheckout = BillingCheckoutModule()
    let microphoneSwitchNotifier = MicrophoneSwitchNotifier()
    let meetingCompanionState = MeetingCompanionState()
    let meetingScratchpadWindowController = MeetingScratchpadWindowController()
    /// Every `NotificationCenter` observer registered during launch/setup,
    /// torn down wholesale in `shutdown()` so a re-instantiated AppState (e.g.
    /// in tests) does not accumulate duplicate observers.
    @ObservationIgnored private let notificationObservers = NotificationObserverRegistry()

    /// Meeting recorder — only available on macOS 14.2+.
    @ObservationIgnored private(set) var meetingRecorderManager: MeetingRecorderManager?

    // MARK: - Dependency-initialized properties (set in init)

    let postProcessor:    PostProcessor
    let dictationManager: DictationManager
    let convexClient:     ConvexClient
    let hotMicManager:    HotMicManager
    let deliveryPersonalizationRouter: DeliveryPersonalizationRouter
    let personalizationOutcomeSetupCoordinator: PersonalizationOutcomeSetupCoordinator
    @ObservationIgnored private let runtimeSupportActions: AppRuntimeSupportActions
    private let premiumFeatureAccessManager: PremiumFeatureAccessManager
    let subscriptionAccess: any SubscriptionAccessing
    @ObservationIgnored let microphoneLidObserver = MicrophoneLidObserver()
    @ObservationIgnored private let meetingContextDetector: MeetingContextDetector

    // MARK: - Mutable state

    private(set) var notchWindowManager: NotchWindowManager?
    var isRecording      = false
    var lastTranscriptionPreview: String?
    /// Where the most recent dictation landed — lets onboarding celebrate a
    /// real-app delivery ("12 words delivered to Notes") instead of a sandbox.
    var lastDictationTargetAppName: String?
    var lastDictationTargetBundleId: String?
    var currentMode: DictationMode = .dictation
    var recordingStartedAt: Date?
    private var recordingTargetApplication: NSRunningApplication?
    private var recordingSelectionDeliveryTarget: PasteManager.DeliveryTarget?
    var pendingDeliveryRecoveryID: UUID? {
        didSet {
            if oldValue != pendingDeliveryRecoveryID { onDeliveryRecoveryChange?() }
        }
    }
    @ObservationIgnored var onDeliveryRecoveryChange: (() -> Void)?
    private var isPastingRecovery = false
    private var recordingPreselectedText: String?
    private var recordingPreselectedRange: SelectionRange?
    @ObservationIgnored private var notchTargetContextRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var preloadedHotContextTask: Task<ContextExtractor.HotContext, Never>?
    @ObservationIgnored private var activeRecipientContextTask: (
        id: UUID,
        task: Task<ActiveRecipientContext?, Never>
    )?
    @ObservationIgnored private var activeLatencyLogger: DictationLatencyLogger?
    @ObservationIgnored private var captureCancellationQuiescenceID: UUID?
    @ObservationIgnored private var captureCancellationQuiescenceTask: Task<Void, Never>?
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
    @ObservationIgnored private var earlyMicrophoneWarmTask: Task<Void, Never>?
    @ObservationIgnored private var captureStartPresentationTask: Task<Void, Never>?
    /// The follow-up window scheduled after a command; it clears its own
    /// handle once it runs (never a newer one's).
    @ObservationIgnored private var commandFollowUpTask: (id: UUID, task: Task<Void, Never>)?
    private var dictationSession: DictationSession?
    private var activeDictationID: String?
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
    @ObservationIgnored private var activeCaptureResultTask: ActiveCaptureResultTaskHandle?
    @ObservationIgnored private var correctionFlushTask: Task<Void, Never>?
    @ObservationIgnored private var pendingLearnedWordNotices: [String] = []
    @ObservationIgnored private var learnedWordNoticeFlushTask: Task<Void, Never>?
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

    func scheduleCommandFollowUpForTesting(parentCommand: String) {
        scheduleCommandFollowUp(parentCommand: parentCommand, parentContext: nil)
    }

    var hasCommandFollowUpTaskForTesting: Bool { commandFollowUpTask != nil }
    @ObservationIgnored var commandFollowUpDelayForTesting: Duration?

    private func cancelPendingCommandFollowUp() {
        commandFollowUpTask?.task.cancel()
        commandFollowUpTask = nil
    }

    func startCommandFollowUpWindowForTesting(parentCommand: String) async {
        await startCommandFollowUpWindow(parentCommand: parentCommand, parentContext: nil)
    }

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
    private struct PendingStartPreflight {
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

    @ObservationIgnored private var activeStartPreflight: PendingStartPreflight?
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
    private var isStartingRecording = false
    private var microphonePermissionGuidance = DictationMicrophonePermissionGuidancePolicy()
    /// Counts recordings that failed to start, so the onboarding practice step
    /// can count a microphone that never opened as a failed attempt.
    private(set) var recordingStartFailureCount = 0
    private(set) var isFinishingCapture = false
    /// Bumped after MeetingEntry SwiftData writes that happen *outside* a
    /// MeetingsTabView interaction (save pipeline finish, summary land,
    /// rebind-to-calendar). View-driven edits drive their own reload so they
    /// don't bump this. Views `.task(id:)` on this for live refresh without
    /// subscribing to the SwiftData container.
    private(set) var meetingDataVersion: Int = 0
    private(set) var meetingCalendarDataVersion: Int = 0
    private(set) var activeMeetingRefinementIDs: Set<UUID> = []
    private(set) var meetingRefinementErrors: [UUID: String] = [:]
    @ObservationIgnored private var cancelledMeetingRefinementIDs: Set<UUID> = []
    @ObservationIgnored private var distributedRefinementObserver: NSObjectProtocol?
    var pendingAutoOpenMeetingID: UUID?
    private(set) var lastSavedMeetingID: UUID?
    let meetingFolderStore = MeetingFolderStore.shared
    let meetingTemplateStore = MeetingTemplateStore.shared
    /// One importer for the app, so the Import screen and Granola sync never overlap.
    @ObservationIgnored lazy var externalImporter = ExternalImporter(appState: self)
    @ObservationIgnored private var granolaSyncTask: Task<Void, Never>?
    @ObservationIgnored private var activeMeetingInitialFolderID: [UUID: String] = [:]
    @ObservationIgnored private var activeMeetingInitialPinned: [UUID: Bool] = [:]
    private var pendingStopAfterStart = false
    private var pendingDictationStopUptime: TimeInterval?
    @ObservationIgnored private var recordingStartedUptime: TimeInterval?
    @ObservationIgnored private var pendingDictationEffectiveEndUptime: TimeInterval?
    @ObservationIgnored private var recordingStartOwnership = CaptureStartAttemptOwnership()
    @ObservationIgnored private var meetingStartOwnership = CaptureStartAttemptOwnership()
    private var startingRecordingWatchdog: Task<Void, Never>?
    @ObservationIgnored private var launchMaintenanceTask: Task<Void, Never>?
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
    @ObservationIgnored private let journalGenerationDebouncer = KeyedTaskDebouncer<Date>()
    @ObservationIgnored private let memoDistillationDebouncer = KeyedTaskDebouncer<UUID>()
    @ObservationIgnored private let memoTitleDebouncer = KeyedTaskDebouncer<UUID>()
    @ObservationIgnored private let audioWarmUpRecoveryCoordinator = AudioWarmUpRecoveryCoordinator()
    @ObservationIgnored private let systemPowerTransitionCoordinator = SystemPowerTransitionCoordinator()
    @ObservationIgnored private var hasMeetingWarmUpStartupSuppression = false
    @ObservationIgnored private var isSystemSleeping = false
    @ObservationIgnored private var isShuttingDown = false
    private var currentCaptureUsesPersistentPresentation = false
    private var capturedInputDeviceUID: String?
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
    @ObservationIgnored private var pendingMeetingAutoStop: PendingMeetingAutoStop? {
        didSet {
            let deadline = pendingMeetingAutoStop.map {
                $0.startedAt.addingTimeInterval(MeetingAutoStopEvaluator.pendingStopGrace)
            }
            if meetingAutoStopDeadline != deadline { meetingAutoStopDeadline = deadline }
        }
    }
    /// When the recording stops on its own because the meeting closed; nil
    /// when no stop is pending. Going back into the meeting clears it.
    private(set) var meetingAutoStopDeadline: Date?
    /// "Keep recording" on a closing meeting: no auto-stop for it until it's
    /// seen live again.
    @ObservationIgnored private var autoStopWaivedMeeting: MeetingContextDetector.DetectedMeeting?
    @ObservationIgnored private var pendingMeetingAutoStopRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var approvedMeetingAutoStopReason: MeetingAutoStopEvaluator.StopReason?
    @ObservationIgnored private var approvedMeetingAutoStopCandidate: MeetingContextDetector.MeetingEndCandidate?
    private var currentMeetingSystemTransport: MeetingAudioTransport?
    private var hasWarnedBluetoothThisSession = false
    var onMenuBarRecordingActivityChange: ((Bool) -> Void)?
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
    /// Optional anchor id to scroll to within the active settings tab.
    /// Set when the user picks a result from the settings search; tab views
    /// observe this and clear it after performing the scroll.
    var settingsScrollAnchor: String?
    var selectedMemoID: UUID?
    var selectedFeedItemID: UUID?
    var selectedJournalReviewDate: Date?
    var isHomeSearchOpen = false
    var homeSearchText = ""
    var homeSearchKindFilter = FeedKindFilter.all
    var homeSearchTimeFilter = FeedTimeFilter.allTime
    private(set) var workspaceCloudUploadState: WorkspaceCloudUploadState = .idle(
        lastSyncedAt: Defaults[.workspaceCloudTextLastSyncedAt]
    )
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

    private static let minimumMeetingScratchpadProcessingDuration: TimeInterval = 1.2

    // MARK: - Init

    /// - Parameters: the persistence stores, for tests that need them
    ///   isolated (temporary directories); `nil` uses the app's own.
    init(
        audioInputDeviceManager: AudioInputDeviceManager? = nil,
        dataStore injectedDataStore: DataStore? = nil,
        activityStreamWriter injectedActivityStreamWriter: ActivityStreamWriter? = nil,
        archiveWriter injectedArchiveWriter: ArchiveWriter? = nil,
        recoveryStore injectedRecoveryStore: RecoveryStore? = nil,
        pasteManager injectedPasteManager: PasteManager? = nil
    ) {
        pasteManager = injectedPasteManager ?? PasteManager()
        dataStore = injectedDataStore ?? DataStore(storeURLOverride: AppRuntime.developmentStoreOverride())
        activityStreamWriter = injectedActivityStreamWriter ?? ActivityStreamWriter()
        archiveWriter = injectedArchiveWriter ?? ArchiveWriter()
        recoveryStore = injectedRecoveryStore ?? RecoveryStore()
        self.audioInputDeviceManager = audioInputDeviceManager ?? AudioInputDeviceManager()
        // Inline-initialized properties are ready before this body runs.
        modelRegistry.select(id: settingsManager.selectedModelId, persistSelection: false)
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
        localAPIServer = LocalAPIServer(queryEngine: WorkspaceQueryEngine(dataStore: dataStore))
        workspaceSyncEngine = WorkspaceSyncEngine(
            dataStore: dataStore,
            settingsManager: settingsManager,
            smartLinkStore: smartLinkStore,
            dictionaryStore: dictionaryStore,
            memoManager: memoManager,
            feedManager: feedManager,
            journalManager: journalManager,
            archiveWriter: archiveWriter,
            convexClient: convexClient
        )
        workspaceSyncEngine.onCloudUploadStateChange = { [weak self] state in
            self?.workspaceCloudUploadState = state
        }

        if #available(macOS 14.2, *) {
            meetingRecorderManager = MeetingRecorderManager()
        }
        billingCheckout.attach(appState: self)
        authManager.onActiveSessionChanged = { [weak self] previousSessionID, currentSessionID in
            self?.handleAuthSessionChanged(previousSessionID: previousSessionID, currentSessionID: currentSessionID)
        }
        // The notch names the mic each dictation records from, read once when it starts.
        notchCoordinator.micInfoProvider = { [weak self] in self?.currentRecordingMicrophoneInfo() }
        audioRecorder.onWarmSessionReadyChange = { [weak self] isReady in
            self?.handleWarmSessionReadyChange(isReady)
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

        // Reserve any file-backed capture before hotkeys are wired. Model
        // preparation can take long enough for a memo hotkey to arrive, and a
        // new capture must never overwrite an interrupted capture's sole
        // recovery marker during that launch window.
        await reserveInterruptedCaptureIfPresent()

        // Wire persistence-dependent managers
        await memoManager.load(from: dataStore)
        await feedManager.load(from: dataStore)
        refreshPendingDeliveryRecovery()
        await journalManager.load(from: dataStore, convexClient: convexClient, settingsManager: settingsManager)
        dictionaryStore.setup(store: dataStore)
        personalizationMemoryStore.setup(store: dataStore)
        await personalizationOutcomeSetupCoordinator.setupOrRetry()
        // Stays ahead of launch recovery so an expired marker is never both
        // purged and recovered.
        await recoveryStore.purgeUnrecoveredCaptures(olderThan: settingsManager.historyRetentionDays)

        setupNotch()
        wireHotkeys()
        KeyboardShortcuts.onKeyUp(for: .pasteLastDictation) { [weak self] in
            Task { @MainActor in await self?.pasteLastDictationForRecovery() }
        }
        setupDispatch()
        warnIfFnTriggerCapturedByOS()
        await audioInputDeviceManager.refresh()
        refreshAudioInputStatus(rescanHardware: false)
        installVocabularyBoostEngine()
        armVocabularyBoostEligibilityObservation()

        dictationManager.streaming.onPartial = { [weak self] text in
            guard let self, self.isRecording, self.isLiveTranscriptPreviewEnabled(for: self.currentMode) else { return }
            self.dictationSession?.recordPartial()
            self.dictationLivePreview.onPreviewText?(text)
        }
        dictationLivePreview.onPreviewText = { [weak self] text in
            if !text.isEmpty { self?.dictationSession?.recordPartial() }
            guard let self else { return }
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
                if !self.isRecording || self.currentMode == .dictation {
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
            }
        }

        observeDefault(DictionaryStore.didAutoLearnWordNotification) { [weak self] notification in
            let written = notification.userInfo?["written"] as? String
            Task { @MainActor [weak self] in
                self?.analyticsManager.capture("dictionary_word_auto_learned", properties: [
                    "written_length": written?.count ?? 0
                ])
                self?.showOrQueueLearnedWordNotice(written: written)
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
        launchMaintenanceTask = Task { @MainActor [weak self] in
            await self?.runDeferredLaunchMaintenance()
        }
        analyticsManager.capture("app_launched", properties: [
            "analytics_enabled": settingsManager.analyticsEnabled,
            "cloud_processing_enabled": settingsManager.cloudProcessingEnabled,
            "hot_mic_enabled": settingsManager.hotMicEnabled,
            "hotkey_mode": settingsManager.hotkeyMode.rawValue,
            "is_first_launch": launchContext.isFirstLaunch,
            "onboarding_completed": settingsManager.onboardingCompleted,
            "os_version": ProcessInfo.processInfo.operatingSystemVersionString,
            "was_quarantined": Self.appWasQuarantined(),
            "install_source": Self.installSource(),
        ])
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
        }
        if settingsManager.onboardingCompleted {
            do {
                showModelWarming(detail: nil)
                try await modelRegistry.prepareActive(source: .appLaunch) { stage, progress in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if case .notice = self.notchCoordinator.state {
                            self.showModelWarming(detail: Self.warmingDetail(stage: stage, progress: progress))
                        }
                    }
                }
                let recoveredInterruptedCapture = await recoverInterruptedCaptureIfNeeded()
                // Never over a capture that started while the model prepared.
                if !recoveredInterruptedCapture, !isRecording, !isStartingRecording,
                   !isFinishingCapture, !isInCommandMode, activeStartPreflight == nil {
                    notchCoordinator.showDone("Local model ready", timeout: .seconds(3.5))
                }

                if settingsManager.hotMicEnabled {
                    // Let the ready check breathe before hot mic claims the strip.
                    try? await Task.sleep(for: .milliseconds(1200))
                    await startHotMic()
                }
            } catch {
                SentryManager.shared.captureException(error, context: ["source": "AppState.launch.prepareActive"])
                // Recovery still gets its launch attempt: its history-repair
                // paths work without the model, and skipping it would leave the
                // marker blocking every new capture for the whole session.
                _ = await recoverInterruptedCaptureIfNeeded()
                notchCoordinator.showError("Model failed to load", subtype: .model)
            }
        } else {
            // Onboarding owns the launch surface, so recovery never runs here.
            // Release the capture gate's launch reservation — a first capture
            // over a leftover marker quarantines it instead of blocking.
            interruptedCaptureRecoveryDidRun = true
            // Fresh install: start fetching the ~500 MB speech model now so the
            // early onboarding steps (permissions, trigger key) double as
            // download runway instead of the user staring at a progress bar at
            // the model step. Errors stay silent here — the onboarding model
            // step surfaces downloadError with a retry button.
            Task { [weak self] in
                guard let self else { return }
                let networkIsExpensive = await NetworkPathProbe.currentPathIsExpensive()
                switch OnboardingModelPrefetchPolicy.resolve(
                    modelIsReady: self.modelRegistry.activeIsReady,
                    modelIsPreparing: self.modelRegistry.isDownloading,
                    networkIsExpensive: networkIsExpensive
                ) {
                case .skip:
                    return
                case .deferMetered:
                    self.analyticsManager.capture(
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
                guard !self.modelRegistry.activeIsReady, !self.modelRegistry.isDownloading else { return }
                do {
                    try await self.modelRegistry.prepareActive(source: .onboardingPrefetch)
                } catch {
                    SentryManager.shared.captureException(
                        error,
                        context: ["source": "AppState.launch.onboardingModelPrefetch"]
                    )
                }
            }
        }

        observeDefault(.hotMicEnabledChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.analyticsManager.capture("hotmic_toggled", properties: [
                    "enabled": self.settingsManager.hotMicEnabled
                ])
                if self.settingsManager.hotMicEnabled {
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
            if settingsManager.meetingRecordingEnabled, settingsManager.meetingJoinPromptEnabled {
                await ensureMeetingPromptAuthorization()
            }
            if settingsManager.meetingRecordingEnabled, settingsManager.meetingUseCalendarHints {
                await ensureMeetingCalendarAuthorization()
            }
            syncMeetingCalendarPromptSchedule()
            let meetingRecovery = await manager.recoverOrphanedSessions(dataStore: dataStore, archiveWriter: archiveWriter)
            await feedManager.reload()
            if meetingRecovery.recoveredCount > 0 {
                workspaceSyncEngine.markExportNeeded()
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

        observeDefault(.meetingTimelineAutoRecordEventIDsChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncMeetingDetectionState()
                await self.refreshMeetingDetection()
            }
        }

        observeDefault(.meetingRefinementDidSave) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.meetingDataVersion &+= 1
            }
        }
        distributedRefinementObserver = DistributedNotificationCenter.default().addObserver(
            forName: .meetingRefinementDidSave,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.meetingDataVersion &+= 1
            }
        }

        observeDefault(.workspaceRoamingSettingsChanged) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.workspaceSyncEngine.markExportNeeded(roamingSettingsChanged: true)
                await self?.workspaceSyncEngine.flushPendingExport()
            }
        }

        // Release audio hardware on sleep so macOS can actually sleep
        let wsCenter = NSWorkspace.shared.notificationCenter
        notificationObservers.observe(
            NSWorkspace.willSleepNotification, center: wsCenter
        ) { [weak self] _ in
            // NotificationObserverRegistry delivers on OperationQueue.main.
            // Publish the sleep veto synchronously; only awaited cleanup moves
            // into a Task so no finalizer can rewarm in the handoff gap.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.prepareForSystemSleep()
                self.systemPowerTransitionCoordinator.enqueue { [weak self] stillOwnsTransition in
                    await self?.finishSystemSleepPreparation(
                        stillOwnsTransition: stillOwnsTransition
                    )
                }
            }
        }
        notificationObservers.observe(
            NSWorkspace.didWakeNotification, center: wsCenter
        ) { [weak self] _ in
            // Generation invalidation and the recovery deadline must be visible
            // in this notification turn, before any runnable finalizer.
            MainActor.assumeIsolated {
                guard let self, !self.isShuttingDown else { return }
                self.prepareForSystemWake()
                self.systemPowerTransitionCoordinator.enqueue { [weak self] stillOwnsTransition in
                    await self?.finishSystemWakePreparation(
                        stillOwnsTransition: stillOwnsTransition
                    )
                }
            }
        }

        audioInputDeviceManager.onSnapshotChanged = { [weak self] in
            self?.refreshAudioInputStatus(rescanHardware: false)
        }
        audioInputDeviceManager.onHardwareChange = { [weak self] in
            self?.handleMicrophoneHardwareChange()
        }
        microphoneLidObserver.onChange = { [weak self] in
            self?.audioInputDeviceManager.requestRefresh(hardwareChanged: true)
        }
        microphoneLidObserver.start()
        observeDefault(NSApplication.didBecomeActiveNotification) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshAudioInputStatus() }
        }
    }

    private func presentMeetingCompanion(
        manager: MeetingRecorderManager,
        onStartDetected: @escaping () -> Void = {},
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
            onStartDetected: onStartDetected,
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
                    guard let self else { return }
                    if let uid {
                        self.settingsManager.meetingUseSelectedMicrophone = true
                        self.settingsManager.inputDeviceUID = uid
                    } else {
                        self.settingsManager.meetingUseSelectedMicrophone = false
                    }
                    self.didChangeInputSelection()
                    manager.switchMicrophoneInput(to: uid)
                    let name = uid.flatMap { self.audioInputDeviceManager.device(with: $0)?.name } ?? "system default"
                    self.meetingCompanionState.updateAudioHealth("Switching meeting microphone to \(name).")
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
        guard transcribeOverride != nil || activeTranscriber != nil else {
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

        if let activeTranscriber {
            modelRegistry.retainForUse(activeTranscriber)
        }
        defer {
            if let activeTranscriber {
                modelRegistry.releaseAfterUse(activeTranscriber)
            }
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
                } else if let diagnostics = try? DictationAudioAnalyzer.preTranscriptionGateDiagnostics(
                    audioURL: audioURL
                ) {
                    confirmedSilent = DictationAudioAnalyzer
                        .shouldRejectBeforeTranscription(diagnostics)
                } else {
                    confirmedSilent = false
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

            let captureDiagnostics = try? TranscriberAudioSupport.captureDiagnostics(from: audioURL)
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
        manager: MeetingRecorderManager
    ) {
        meetingCompanionState.showDetected(detectedMeeting)
        presentMeetingCompanion(
            manager: manager,
            onStartDetected: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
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
                        startOrigin: .prompt
                    )
                }
            },
            onStartRoomMode: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.meetingCompanionState.beginStarting(
                        origin: .prompt,
                        title: detectedMeeting.calendarHint?.title,
                        detectedAppName: detectedMeeting.app.name,
                        subtitle: "Room Mode · Microphone only"
                    )
                    self.meetingScratchpadWindowController.setExpanded(true)
                    await self.startMeetingRecording(
                        detectedApp: detectedMeeting.app,
                        lifecycleMeeting: detectedMeeting,
                        recordingOriginOverride: .promptAccepted,
                        startOrigin: .prompt,
                        captureModeOverride: .room
                    )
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

    private func wireMeetingRecorder(_ manager: MeetingRecorderManager) {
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
            self?.meetingAuthSessionAtStart.removeValue(forKey: sessionID)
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
            self.cancelPendingMeetingAutoStop()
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
            _ = await self.dataStore.performBackgroundWrite { context in
                var existingDescriptor = FetchDescriptor<MeetingEntry>(
                    predicate: #Predicate { $0.id == sessionID }
                )
                existingDescriptor.fetchLimit = 1
                let entry: MeetingEntry
                if let existing = try? context.fetch(existingDescriptor).first {
                    guard existing.isPrepEligible else { return }
                    entry = existing
                    entry.startedAt = startedAt
                    entry.endedAt = nil
                    entry.detectedApp = detectedAppName
                    entry.customTitle = suggestedTitle ?? entry.customTitle
                    entry.activeJSONLPath = jsonlRelativePath
                } else {
                    entry = MeetingEntry(
                        id: sessionID,
                        startedAt: startedAt,
                        detectedApp: detectedAppName,
                        customTitle: suggestedTitle,
                        durationSeconds: 0,
                        wordCount: 0,
                        activeJSONLPath: jsonlRelativePath
                    )
                    context.insert(entry)
                }
                entry.applyCaptureContext(captureContext)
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
            let activeEntry = self.dataStore.meetingEntry(id: sessionID)
            self.meetingNoteAutosaver.configure(
                sessionID: sessionID,
                notepad: manager.notepad
            )
            // Webhooks go out only for the meeting's owner while signed in.
            let ownerSessionID = self.meetingAuthSessionAtStart[session.id] ?? nil
            if self.canFireMeetingWebhooks,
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
            }
            await self.dictationMediaController.pausePlaybackIfNeeded(
                enabled: self.settingsManager.pauseMediaWhileRecording
            )
            self.notchCoordinator.isMeetingRecording = false
            self.notchCoordinator.meetingDetectedApp = nil
            self.notchCoordinator.meetingElapsed = 0
            self.meetingCompanionState.markRecording(session: session)
            self.presentMeetingCompanion(manager: manager)
        }
        manager.onSessionEnded = { [weak self] completed in
            guard let self else { return }
            let meetingOwnerSessionID: UUID? = self.meetingAuthSessionAtStart.removeValue(forKey: completed.id) ?? nil
            self.cancelPendingMeetingAutoStop()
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
            let cleanedUtterances = await self.cleanupMeetingUtterances(completed.utterances)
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
                selectedTemplateID: completed.selectedTemplateID,
                pausedDurationSeconds: completed.pausedDurationSeconds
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
                bookmarks: cleaned.bookmarks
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
            archiveEntry.templateID = resolvedTemplate.id
            archiveEntry.folderID = resolvedFolderID
            archiveEntry.enhancedNotes = instantEnhanced.markdown
            archiveEntry.enhancedNotesEngine = instantEnhanced.engineName
            archiveEntry.summary = existingEntryMetadata?.summary ?? instantEnhanced.summaryLine
            archiveEntry.actionItems = instantEnhanced.actionItems
            archiveEntry.bookmarks = cleaned.bookmarks
            archiveEntry.chatHistoryJSON = resolvedChatHistoryJSON
            archiveEntry.isPinned = resolvedPinned
            let archiveWrite = await self.archiveWriter.writeMeeting(session: cleaned, entry: archiveEntry)
            let meetingID = cleaned.id
            let endedAt = cleaned.endedAt
            let detectedApp = cleaned.detectedApp?.name
            let customTitle = cleaned.suggestedTitle
            let durationSeconds = cleaned.durationSeconds
            let wordCount = cleaned.wordCount
            let userNotes = cleaned.liveNotes.isEmpty ? nil : cleaned.liveNotes
            let postMeetingNotes = cleaned.postMeetingNotes.isEmpty ? nil : cleaned.postMeetingNotes
            let audioPath = archiveEntry.audioPath
            let markdownPath = archiveEntry.markdownPath
            let originalTranscriptPath = archiveEntry.originalTranscriptPath
            let captureContext = cleaned.captureContext
            let enhancedMarkdown = instantEnhanced.markdown
            let enhancedEngine = instantEnhanced.engineName
            let initialSummary = existingEntryMetadata?.summary ?? instantEnhanced.summaryLine
            let actionItemsJSON = instantEnhanced.actionItems.isEmpty
                ? nil
                : encodeJSONCodable(instantEnhanced.actionItems)
            let bookmarksJSON = encodeJSONCodable(cleaned.bookmarks)
            _ = await self.dataStore.performBackgroundWrite { context in
                var descriptor = FetchDescriptor<MeetingEntry>(
                    predicate: #Predicate { $0.id == meetingID }
                )
                descriptor.fetchLimit = 1
                let entry: MeetingEntry
                if let existing = try? context.fetch(descriptor).first {
                    entry = existing
                } else {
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
                if entry.originalTranscriptPath == nil {
                    entry.originalTranscriptPath = originalTranscriptPath
                }
                entry.applyCaptureContext(captureContext)
                entry.speakerAliases = cleaned.speakerAliases
                entry.templateID = resolvedTemplate.id
                entry.folderID = resolvedFolderID ?? entry.folderID
                entry.enhancedNotes = enhancedMarkdown
                entry.enhancedNotesEngine = enhancedEngine
                entry.summary = initialSummary
                entry.actionItemsJSON = actionItemsJSON
                entry.bookmarksJSON = cleaned.bookmarks.isEmpty ? nil : bookmarksJSON
            }
            self.meetingDataVersion &+= 1
            let backendAtStart = self.meetingBackendAtStart.removeValue(forKey: cleaned.id)
                ?? self.settingsManager.meetingTranscriptionBackend.rawValue
            guard let entry = self.dataStore.meetingEntry(id: meetingID) else {
                manager.notepad.resetProcessing()
                self.meetingScratchpadWindowController.close()
                return
            }
            let didCopyRecordingToArchive = archiveWrite.didCopyRecordingToArchive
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
            await self.ensureMinimumMeetingScratchpadProcessingDuration(manager.notepad)
            self.resumeMediaAfterRecording()
            self.notchCoordinator.isMeetingRecording = false
            self.notchCoordinator.meetingDetectedApp = nil
            self.notchCoordinator.meetingElapsed = 0
            manager.notepad.resetProcessing()
            self.lastSavedMeetingID = meetingID
            self.meetingCompanionState.markSaved(wordCount: wordCount)
            self.presentMeetingCompanion(manager: manager)
            if self.settingsManager.meetingAutoOpenEnhancedNotes
                && cleaned.captureContext?.recordingOrigin != .importedAudio
                && !self.isShuttingDown
                && !self.isClearingWorkspace {
                self.openMeetingInWorkspace(id: meetingID)
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard self?.meetingCompanionState.phase == .saved else { return }
                self?.meetingScratchpadWindowController.close()
            }
            self.playAudioCue(.stop)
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

            self.sendMeetingCompletionEmailIfNeeded(
                session: cleaned,
                entry: entry,
                expectedSessionID: meetingOwnerSessionID
            )

            // Fire webhook if configured (best-effort, non-blocking). The completed
            // event intentionally goes out immediately so downstream workflows can
            // start from the transcript before the async summary arrives.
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
                        ownerSessionID: ownerSessionID
                    )
                }
            }

            if self.settingsManager.hotMicEnabled && !self.hotMicManager.isActive {
                await self.startHotMic()
            }

            // Optional upgrade pass via the unified AI engine (Apple Intelligence / Local AI / BYOK / Claude CLI).
            let enhancementMode = self.settingsManager.meetingEnhancementMode
            let aiMode = self.settingsManager.aiProcessingModeEnum
            let hasAIProcessor = aiMode != .offline
            if (enhancementMode != .local || self.settingsManager.meetingSummarizationEnabled) && hasAIProcessor {
                self.startMeetingSummaryTask(
                    for: cleaned,
                    expectedCloudSessionID: nil,
                    ownerSessionID: meetingOwnerSessionID
                )
            }
        }
        manager.onError = { [weak self] message in
            guard let self else { return }
            self.cancelPendingMeetingAutoStop()
            self.activeMeetingLifecycleContext = nil
            self.currentMeetingSystemTransport = nil
            self.hasWarnedBluetoothThisSession = false
            self.meetingContextDetector.stopLifecycleTracking()
            self.meetingCompanionState.markError(message)
            if let recorder = self.meetingRecorderManager {
                self.presentMeetingCompanion(manager: recorder)
            }
            self.notchCoordinator.showError(message, subtype: .generic)
            if let activeID = self.meetingRecorderManager?.activeSession?.id {
                self.meetingBackendAtStart.removeValue(forKey: activeID)
            }
            self.analyticsManager.capture("meeting_recording_error", properties: [
                "error_message": String(message.prefix(120))
            ])
            // If the fatal error landed mid-recording, the session is still
            // alive but the UI hides Stop in `.error` — finalize so the
            // partial transcript is persisted instead of leaving the recorder
            // stuck holding the mic. `stopMeetingRecording` runs the normal
            // pipeline which calls `resumeMediaAfterRecording` itself once
            // the audio tap is fully torn down, so do NOT resume media here
            // — that would unduck system audio while the tap is still live
            // and bleed it into the saved partial transcript.
            let recorder = self.meetingRecorderManager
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
        manager.onSystemAudioSilent = { [weak self] in
            guard let self else { return }
            self.notchCoordinator.showError(
                "Not hearing other side — check System Settings › Screen & System Audio",
                subtype: .meetingSystemAudio
            )
            self.meetingCompanionState.updateAudioHealth(
                "Not hearing the other side. Check System Settings > Screen & System Audio."
            )
            self.analyticsManager.capture("meeting_system_audio_silent", properties: [
                "transport_type": self.currentMeetingSystemTransport?.rawValue ?? "unknown",
                "os_version": ProcessInfo.processInfo.operatingSystemVersionString
            ])
        }
        manager.onSystemAudioRecovered = { [weak self] in
            guard let self else { return }
            self.cancelPendingMeetingAutoStop()
            self.meetingCompanionState.updateAudioHealth(nil)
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
            self.meetingCompanionState.updateAudioHealth(message)
            self.notchCoordinator.showDone(message)
        }
    }

    private func wireMeetingContextDetector() {
        meetingContextDetector.onMeetingJoined = { [weak self] detectedMeeting in
            guard let self,
                  let manager = self.meetingRecorderManager,
                  !manager.isRecording,
                  !manager.isStartingSession,
                  !manager.isFinalizing,
                  !self.isLocalCaptureSuppressingMeetingAutomation
            else {
                return
            }

            self.analyticsManager.capture("meeting_auto_started", properties: [
                "app_name": detectedMeeting.app.name,
                "has_calendar_hint": detectedMeeting.calendarHint != nil
            ])
            await self.startMeetingRecording(
                detectedApp: detectedMeeting.app,
                lifecycleMeeting: detectedMeeting,
                recordingOriginOverride: .automatic,
                startOrigin: .automatic
            )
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
            await self.meetingPromptNotifier.deliverPrompt(for: detectedMeeting)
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
            // than let the rejoin buffer merge the two.
            if let pending = self.pendingMeetingAutoStop,
               pending.reason == .strongLifecycleEnd,
               !pending.meeting.isSameCall(as: updatedMeeting) {
                await self.finishClosedMeetingStop(pending)
                return
            }
            self.cancelPendingMeetingAutoStop()
            self.autoStopWaivedMeeting = nil
            self.activeMeetingLifecycleContext = updatedMeeting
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
            await self.stopMeetingRecording()
        }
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
        let pending = pendingMeetingAutoStop.flatMap { $0.meeting.matchesLifecycleIdentity(of: candidate.meeting) ? $0 : nil }
        // A confirmed close keeps counting down even if a later check reads
        // weaker (you switched away from the call's ended page); only seeing
        // the call live again cancels it.
        let closedEarlier = pending?.reason == .strongLifecycleEnd
        let signal: MeetingContextDetector.LifecycleSignal = closedEarlier ? .strongEndSignal : candidate.lifecycleSignal
        // A close gets the full rejoin buffer, not what's left of an earlier
        // inactivity countdown.
        let pendingStartedAt: Date? = {
            guard let pending else { return nil }
            if case .strongEndSignal = signal, pending.reason != .strongLifecycleEnd { return nil }
            return pending.startedAt
        }()
        let snapshot = MeetingAutoStopEvaluator.Snapshot(
            lifecycleSignal: signal,
            cameraActive: candidate.isCameraActive,
            systemAudioSilent: manager.isSystemAudioSilent,
            secondsSinceLastUtterance: manager.secondsSinceLastUtterance(now: now),
            recordingDuration: manager.effectiveRecordingElapsed(now: now),
            calendarPastEndGrace: MeetingContextDetector.calendarSuggestsMeetingEnded(candidate.meeting, now: now),
            pendingStopStartedAt: pendingStartedAt,
            now: now,
            isPaused: manager.isPaused
        )

        switch MeetingAutoStopEvaluator.evaluate(snapshot) {
        case .keepRecording:
            cancelPendingMeetingAutoStop()
            return false
        case .pendingStop(let reason):
            armPendingMeetingAutoStop(
                meeting: candidate.meeting,
                reason: reason,
                startedAt: pendingStartedAt ?? now
            )
            return false
        case .stop(let reason):
            approvedMeetingAutoStopReason = reason
            approvedMeetingAutoStopCandidate = candidate
            return true
        }
    }

    private func armPendingMeetingAutoStop(
        meeting: MeetingContextDetector.DetectedMeeting,
        reason: MeetingAutoStopEvaluator.StopReason,
        startedAt: Date
    ) {
        if let pendingMeetingAutoStop,
           pendingMeetingAutoStop.meeting.matchesLifecycleIdentity(of: meeting),
           pendingMeetingAutoStop.startedAt == startedAt,
           pendingMeetingAutoStop.reason == reason {
            if pendingMeetingAutoStopRefreshTask == nil {
                schedulePendingMeetingAutoStopRefresh()
            }
            return
        }

        pendingMeetingAutoStop = PendingMeetingAutoStop(
            meeting: meeting,
            reason: reason,
            startedAt: startedAt
        )
        schedulePendingMeetingAutoStopRefresh()
    }

    private func schedulePendingMeetingAutoStopRefresh() {
        pendingMeetingAutoStopRefreshTask?.cancel()
        pendingMeetingAutoStopRefreshTask = Task { @MainActor [weak self] in
            let nanoseconds = UInt64(MeetingAutoStopEvaluator.pendingStopGrace * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            self?.pendingMeetingAutoStopRefreshTask = nil
            await self?.meetingContextDetector.refreshLifecycleTracking()
            await self?.finishExpiredClosedMeetingStop()
        }
    }

    /// A closed meeting window can read as "ambiguous" on the next check (the
    /// app is still open, the call isn't), which never re-asks to stop. Once
    /// the rejoin buffer for a closed meeting has run out and nothing brought
    /// the meeting back, stop here.
    private func finishExpiredClosedMeetingStop(now: Date = Date()) async {
        guard let pending = pendingMeetingAutoStop,
              pending.reason == .strongLifecycleEnd,
              now.timeIntervalSince(pending.startedAt) >= MeetingAutoStopEvaluator.pendingStopGrace,
              let manager = meetingRecorderManager,
              manager.isRecording,
              !manager.isFinalizing,
              settingsManager.meetingAutoStopEnabled,
              let activeMeetingLifecycleContext,
              activeMeetingLifecycleContext.matchesLifecycleIdentity(of: pending.meeting)
        else { return }
        await finishClosedMeetingStop(pending)
    }

    private func finishClosedMeetingStop(_ pending: PendingMeetingAutoStop) async {
        guard let manager = meetingRecorderManager, manager.isRecording, !manager.isFinalizing else { return }
        cancelPendingMeetingAutoStop()
        analyticsManager.capture(
            "meeting_auto_stopped",
            properties: meetingAutoStopAnalyticsProperties(
                detectedMeeting: pending.meeting,
                lifecycleSignal: .strongEndSignal,
                reason: .strongLifecycleEnd,
                manager: manager,
                cameraActive: nil
            )
        )
        await stopMeetingRecording()
    }

    /// "Keep recording" on the closing-meeting notice: forget this close.
    func keepRecordingClosedMeeting() {
        autoStopWaivedMeeting = pendingMeetingAutoStop?.meeting ?? activeMeetingLifecycleContext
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
            "calendar_past_end": MeetingContextDetector.calendarSuggestsMeetingEnded(detectedMeeting, now: now)
        ]
        if let secondsSinceLastUtterance = manager.secondsSinceLastUtterance(now: now) {
            properties["seconds_since_last_utterance"] = Int(secondsSinceLastUtterance)
        }
        if let cameraActive {
            properties["camera_active"] = cameraActive
        }
        return properties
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
        selectedTemplateID: String? = nil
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
        cancelPendingMeetingAutoStop()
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
        let resolvedCaptureContext = MeetingCaptureContext(
            calendarEventID: initialCaptureContext.calendarEventID,
            scheduledStartAt: initialCaptureContext.scheduledStartAt,
            scheduledEndAt: initialCaptureContext.scheduledEndAt,
            organizerName: initialCaptureContext.organizerName,
            attendeeNames: initialCaptureContext.attendeeNames,
            attendeeEmails: initialCaptureContext.attendeeEmails,
            conferencingURL: initialCaptureContext.conferencingURL,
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

        manager.notepad.clear()
        let targetSessionID = prepSeed?.id ?? UUID()
        meetingAuthSessionAtStart[targetSessionID] = startingAuthSessionID
        if let folderID = prepSeed?.folderID {
            activeMeetingInitialFolderID[targetSessionID] = folderID
        }
        if let pinned = prepSeed?.isPinned, pinned {
            activeMeetingInitialPinned[targetSessionID] = true
        }
        meetingCompanionState.beginStarting(
            origin: resolvedStartOrigin,
            title: resolvedTitle,
            detectedAppName: resolvedDetectedApp?.name,
            subtitle: resolvedCaptureContext.calendarName ?? resolvedLifecycleMeeting?.windowTitle
        )
        presentMeetingCompanion(manager: manager)
        await manager.startSession(
            sessionID: targetSessionID,
            detectedApp: resolvedDetectedApp,
            suggestedTitle: resolvedTitle,
            captureContext: resolvedCaptureContext,
            captureModeOverride: captureModeOverride,
            initialLiveNotes: prepSeed?.userNotes ?? "",
            initialPostMeetingNotes: prepSeed?.postMeetingNotes ?? "",
            selectedTemplateID: resolvedTemplateID,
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

        // Tuck the settings window into the Dock once recording is live —
        // the floating scratchpad companion takes over for note-taking, so
        // the heavy settings UI just gets in the user's way.
        settingsWindowController.miniaturize()

        notchCoordinator.meetingElapsed = manager.recordingElapsed
        activeMeetingLifecycleContext = resolvedLifecycleMeeting
        if settingsManager.meetingAutoStopEnabled, let resolvedLifecycleMeeting {
            meetingContextDetector.beginLifecycleTracking(for: resolvedLifecycleMeeting)
            await meetingContextDetector.refreshLifecycleTracking()
        } else {
            meetingContextDetector.stopLifecycleTracking()
        }
    }

    func stopMeetingRecording() async {
        guard let manager = meetingRecorderManager, !manager.isFinalizing else { return }
        cancelPendingMeetingAutoStop()
        meetingPromptNotifier.clearPrompt()
        activeMeetingLifecycleContext = nil
        currentMeetingSystemTransport = nil
        hasWarnedBluetoothThisSession = false
        meetingContextDetector.stopLifecycleTracking()
        if manager.isRecording {
            meetingCompanionState.markProcessing(title: manager.activeSession?.suggestedTitle)
            presentMeetingCompanion(manager: manager)
            beginMeetingScratchpadProcessing(manager.notepad)
        }
        await manager.endSession()
        rewarmIfLowLatency()
    }

    func showActiveMeetingCompanion() {
        guard let manager = meetingRecorderManager,
              let session = manager.activeSession
        else { return }
        meetingCompanionState.markRecording(session: session)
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

    func openMeetingInWorkspace(id: UUID) {
        pendingAutoOpenMeetingID = id
        showPrimaryWindow(selectedTab: .meetings)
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
            bookmarks: entry.bookmarks
        )

        let aiMode = settingsManager.aiProcessingModeEnum
        let result = await MeetingIntelligenceService.enhance(
            context: context,
            template: resolvedTemplate,
            mode: settingsManager.meetingEnhancementMode,
            allowCloud: false,
            allowAppleIntelligence: aiMode != .offline,
            convexClient: nil,
            directAIEnhancer: makeDirectMeetingAIEnhancer()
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
            bookmarks: entry.bookmarks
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
    private static let prepOccurrenceMatchTolerance: TimeInterval = 15 * 60

    static func matchesScheduledOccurrence(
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
            let captureContext = context
            _ = await dataStore.performBackgroundWrite { context in
                var descriptor = FetchDescriptor<MeetingEntry>(
                    predicate: #Predicate { $0.id == sessionID }
                )
                descriptor.fetchLimit = 1
                guard let entry = try? context.fetch(descriptor).first else { return }
                entry.applyCaptureContext(captureContext)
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

    func createManualNotesMeeting(for event: MeetingCalendarEvent) async -> MeetingEntry {
        let existingDescriptor = FetchDescriptor<MeetingEntry>(
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        if let existing = (await dataStore.fetchInBackground(existingDescriptor)).first(where: {
            $0.activeJSONLPath == nil
                && $0.calendarEventID == event.id
                && Self.matchesScheduledOccurrence(
                    candidateScheduledStartAt: $0.scheduledStartAt,
                    candidateStartedAt: $0.startedAt,
                    targetScheduledStartAt: event.startDate
                )
        }) {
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
        settingsScrollAnchor = SettingsAnchor.meetingLocalAI
    }

    /// Runs the user's configured Local / On-Device AI runtime against the meeting's
    /// immutable original transcript, saving the cleaned output to `<stem>.refined.md`
    /// while never modifying `<stem>.original.md`.
    @discardableResult
    func refineMeetingWithLocalAI(for meeting: MeetingEntry) async -> Bool {
        // Snapshot all SwiftData properties BEFORE the first await so deleting
        // the meeting while a long local LLM request is in flight can never trap.
        let meetingID = meeting.id
        let markdownPath = meeting.markdownPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingOriginalPath = meeting.originalTranscriptPath
        let aliases = MeetingSpeakerAliasResolver.normalized(meeting.speakerAliases)
        let userNotes = meeting.userNotes
        let captureContext = meeting.captureContext

        guard let markdownPath, !markdownPath.isEmpty else {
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

        // Always snapshot the immutable original BEFORE reading/refining so repeated
        // refinements never drift or lose the unedited original transcript.
        let ensuredOriginalPath = await archiveWriter.ensureImmutableOriginalTranscript(
            markdownPath: markdownPath,
            originalMarkdown: nil
        )
        let sourceRelativePath = existingOriginalPath ?? ensuredOriginalPath ?? markdownPath
        let sourceURL = AppSupportPaths.resonantRoot().appendingPathComponent(sourceRelativePath)
        guard let sourceMarkdown = try? String(contentsOf: sourceURL, encoding: .utf8),
              let rawTranscript = MeetingMarkdownExporter.extractTranscript(from: sourceMarkdown) else {
            meetingRefinementErrors[meetingID] = LocalAIRefinementError.emptyTranscript.localizedDescription
            return false
        }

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

            let writeResult = await archiveWriter.writeRefinedMeetingTranscript(
                markdownPath: markdownPath,
                existingOriginalPath: existingOriginalPath ?? ensuredOriginalPath,
                refinedTranscriptBody: refined.refinedTranscript,
                modelLabel: refined.modelLabel
            )
            guard let refinedPath = writeResult.refinedRelativePath else {
                meetingRefinementErrors[meetingID] = "Could not write the refined transcript file to the archive."
                return false
            }

            // Re-check after the async file write in case the user deleted the meeting mid-save.
            if cancelledMeetingRefinementIDs.contains(meetingID) || dataStore.meetingEntry(id: meetingID) == nil {
                _ = await archiveWriter.removeRefinedMeetingTranscript(refinedPath: refinedPath)
                return false
            }

            let originalPath = writeResult.originalRelativePath
            let refinedSummary = refined.summary
            let modelLabel = refined.modelLabel
            let updatedAt = Date()

            if let refinedSummary, !refinedSummary.isEmpty {
                _ = await archiveWriter.rewriteMeetingSummary(
                    markdownPath: markdownPath,
                    newSummary: refinedSummary
                )
            }

            _ = await dataStore.performBackgroundWrite { context in
                var descriptor = FetchDescriptor<MeetingEntry>(
                    predicate: #Predicate { $0.id == meetingID }
                )
                descriptor.fetchLimit = 1
                guard let persisted = try? context.fetch(descriptor).first else { return }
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
            }
            meetingDataVersion &+= 1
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
    func revertMeetingToOriginalTranscript(for meeting: MeetingEntry) async {
        let meetingID = meeting.id
        let refinedPath = meeting.refinedTranscriptPath
        let markdownPath = meeting.markdownPath
        let shouldRestoreSummary = meeting.hasPreRefinementSummaryBackup == true
        let restoredSummary = meeting.preRefinementSummary

        if let refinedPath {
            _ = await archiveWriter.removeRefinedMeetingTranscript(refinedPath: refinedPath)
        }
        if shouldRestoreSummary, let markdownPath {
            if let restoredSummary,
               !restoredSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                _ = await archiveWriter.rewriteMeetingSummary(
                    markdownPath: markdownPath,
                    newSummary: restoredSummary
                )
            } else {
                _ = await archiveWriter.removeMeetingSummary(markdownPath: markdownPath)
            }
        }
        _ = await dataStore.performBackgroundWrite { context in
            var descriptor = FetchDescriptor<MeetingEntry>(
                predicate: #Predicate { $0.id == meetingID }
            )
            descriptor.fetchLimit = 1
            guard let persisted = try? context.fetch(descriptor).first else { return }
            persisted.refinedTranscriptPath = nil
            persisted.refinedTranscriptModel = nil
            persisted.refinedTranscriptUpdatedAt = nil
            if persisted.hasPreRefinementSummaryBackup == true {
                persisted.summary = persisted.preRefinementSummary
                persisted.preRefinementSummary = nil
                persisted.hasPreRefinementSummaryBackup = nil
            }
        }
        meetingRefinementErrors.removeValue(forKey: meetingID)
        meetingDataVersion &+= 1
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
                bookmarks: session.bookmarks
            )
            let aiMode = self.settingsManager.aiProcessingModeEnum
            let upgraded = await MeetingIntelligenceService.enhance(
                context: context,
                template: template,
                mode: self.settingsManager.meetingEnhancementMode,
                allowCloud: false,
                allowAppleIntelligence: aiMode != .offline,
                convexClient: nil,
                expectedSessionID: nil,
                directAIEnhancer: self.makeDirectMeetingAIEnhancer()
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
                normalizedText: MeetingsTabView.normalizedChecklistComparisonText(
                    MeetingsTabView.cleanedChecklistItemText(item.text)
                ),
                normalizedOwner: item.owner.map(MeetingsTabView.normalizedChecklistComparisonText) ?? "",
                normalizedDueDate: item.dueDate.map(MeetingsTabView.normalizedChecklistComparisonText) ?? ""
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
                            let score = MeetingsTabView.timestampSimilarityScore(incomingTS, candidateTS)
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
                       MeetingsTabView.timestampSimilarityScore(tsA, tsB) <= 0 {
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
            _ = MeetingsTabView.setChecklistState(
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

    private func persistMeetingSummary(
        for session: CompletedMeetingSession,
        summary: String,
        enhancedNotes: String? = nil,
        enhancedNotesEngine: String? = nil,
        actionItems: [MeetingActionItem]? = nil,
        ownerSessionID: UUID? = nil
    ) async throws {
        let meetingID = session.id
        let normalizedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedEnhanced = (enhancedNotes ?? normalizedSummary).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSummary.isEmpty || !normalizedEnhanced.isEmpty else { return }
        guard let existingEntry = dataStore.meetingEntry(id: meetingID) else { return }

        let initialMerge = Self.mergeActionItemsPreservingCompletion(
            existing: existingEntry.actionItems,
            incoming: actionItems,
            enhancedNotes: normalizedEnhanced
        )
        let initialStandaloneActionItems = initialMerge.items ?? existingEntry.actionItems
        let initialBookmarks = existingEntry.bookmarks

        var rewrittenAudioPath: String?
        var rewrittenMarkdownPath: String?

        try Task.checkCancellation()
        guard dataStore.meetingEntry(id: meetingID) != nil else { return }

        if let markdownPath = existingEntry.markdownPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !markdownPath.isEmpty {
            let didRewriteSummary = await archiveWriter.rewriteMeetingSummary(
                markdownPath: markdownPath,
                newSummary: normalizedSummary
            )
            let didRewriteEnhanced = await archiveWriter.rewriteMeetingSection(
                markdownPath: markdownPath,
                heading: "Enhanced Notes",
                body: initialMerge.enhancedNotes,
                standaloneActionItems: initialStandaloneActionItems,
                standaloneBookmarks: initialBookmarks
            )
            if !didRewriteSummary || !didRewriteEnhanced {
                let archiveEntry = makeSummaryArchiveEntry(
                    from: existingEntry,
                    session: session,
                    summary: normalizedSummary,
                    enhancedNotes: initialMerge.enhancedNotes,
                    enhancedNotesEngine: enhancedNotesEngine,
                    actionItems: initialMerge.items
                )
                _ = await archiveWriter.writeMeeting(session: session, entry: archiveEntry, summary: normalizedSummary)
                rewrittenAudioPath = archiveEntry.audioPath
                rewrittenMarkdownPath = archiveEntry.markdownPath
            }
        } else {
            let archiveEntry = makeSummaryArchiveEntry(
                from: existingEntry,
                session: session,
                summary: normalizedSummary,
                enhancedNotes: initialMerge.enhancedNotes,
                enhancedNotesEngine: enhancedNotesEngine,
                actionItems: initialMerge.items
            )
            _ = await archiveWriter.writeMeeting(session: session, entry: archiveEntry, summary: normalizedSummary)
            rewrittenAudioPath = archiveEntry.audioPath
            rewrittenMarkdownPath = archiveEntry.markdownPath
        }

        try Task.checkCancellation()
        guard dataStore.meetingEntry(id: meetingID) != nil else { return }

        let resolvedAudioPath = rewrittenAudioPath
        let resolvedMarkdownPath = rewrittenMarkdownPath
        let preWriteEnhanced = initialMerge.enhancedNotes
        struct SummaryBackgroundWriteOutcome: Sendable {
            let refreshPayload: SummaryArchiveRefreshPayload?
        }
        let writeOutcome = await dataStore.performBackgroundWrite { context -> SummaryBackgroundWriteOutcome in
            var descriptor = FetchDescriptor<MeetingEntry>(
                predicate: #Predicate { $0.id == meetingID }
            )
            descriptor.fetchLimit = 1
            guard let persisted = try? context.fetch(descriptor).first else {
                return SummaryBackgroundWriteOutcome(refreshPayload: nil)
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
            if let mergedItems = txMerge.items,
               let json = encodeJSONCodable(mergedItems) {
                persisted.actionItemsJSON = json
            }
            persisted.audioPath = resolvedAudioPath ?? persisted.audioPath
            persisted.markdownPath = resolvedMarkdownPath ?? persisted.markdownPath
            let finalItems = txMerge.items ?? persistedExistingItems
            return SummaryBackgroundWriteOutcome(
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

        if let refresh = writeOutcome?.refreshPayload,
           let pathToRefresh = (resolvedMarkdownPath ?? existingEntry.markdownPath)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pathToRefresh.isEmpty {
            _ = await archiveWriter.rewriteMeetingSection(
                markdownPath: pathToRefresh,
                heading: "Enhanced Notes",
                body: refresh.enhancedNotes,
                standaloneActionItems: refresh.standaloneActionItems,
                standaloneBookmarks: refresh.standaloneBookmarks
            )
        }
        meetingDataVersion &+= 1

        guard let refreshedEntry = dataStore.meetingEntry(id: meetingID) else { return }

        try Task.checkCancellation()
        if canFireMeetingWebhooks,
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
                ownerSessionID: ownerSessionID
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

    private func cancelMeetingSummaryTask(for meetingID: UUID) {
        activeMeetingSummaryTasks.removeValue(forKey: meetingID)?.task.cancel()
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

    func deleteMeetings(_ meetings: [MeetingEntry]) async {
        guard !meetings.isEmpty else { return }
        let ids = meetings.map(\.id)
        cancelMeetingSummaryTasks(for: ids)
        cancelledMeetingRefinementIDs.formUnion(ids)
        for id in ids {
            meetingRefinementErrors.removeValue(forKey: id)
        }
        let snapshots = meetings.map {
            (
                markdownPath: $0.markdownPath,
                originalTranscriptPath: $0.originalTranscriptPath,
                refinedTranscriptPath: $0.refinedTranscriptPath,
                audioPath: $0.audioPath,
                activeJSONLPath: $0.activeJSONLPath
            )
        }
        await Task.detached(priority: .utility) {
            let vault = MeetingVoiceprintVault()
            for id in ids {
                vault.removeAllContributions(forMeetingID: id)
            }
            for item in snapshots {
                DataStore.removeMeetingFiles(
                    markdownPath: item.markdownPath,
                    originalTranscriptPath: item.originalTranscriptPath,
                    refinedTranscriptPath: item.refinedTranscriptPath,
                    audioPath: item.audioPath,
                    activeJSONLPath: item.activeJSONLPath
                )
            }
        }.value
        for meeting in meetings {
            await dataStore.delete(meeting)
            feedManager.remove(id: meeting.id)
        }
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
        } else {
            meetingContextDetector.stop()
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
            return MeetingContextDetector.DetectedMeeting(
                app: activeMeetingLifecycleContext.app,
                windowTitle: activeMeetingLifecycleContext.windowTitle,
                browserURL: activeMeetingLifecycleContext.browserURL,
                calendarHint: event.hint,
                autoStartEligible: activeMeetingLifecycleContext.autoStartEligible
            )
        }

        if let currentMeeting = meetingContextDetector.currentMeeting {
            if let detectedApp = activeSession?.detectedApp,
               currentMeeting.app.bundleID.caseInsensitiveCompare(detectedApp.bundleID) != .orderedSame {
                // Ignore unrelated detector state and fall back to the recording session context below.
            } else {
                return MeetingContextDetector.DetectedMeeting(
                    app: currentMeeting.app,
                    windowTitle: currentMeeting.windowTitle,
                    browserURL: currentMeeting.browserURL,
                    calendarHint: event.hint,
                    autoStartEligible: currentMeeting.autoStartEligible
                )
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

    private func ensureMinimumMeetingScratchpadProcessingDuration(_ notepad: MeetingNotepad) async {
        guard let startedAt = notepad.processingStartedAt else { return }
        let elapsed = Date().timeIntervalSince(startedAt)
        let minimumDuration = Self.minimumMeetingScratchpadProcessingDuration
        guard elapsed < minimumDuration else { return }
        try? await Task.sleep(for: .seconds(minimumDuration - elapsed))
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

    func shutdown() {
        isShuttingDown = true
        cancelPendingCommandFollowUp()
        activeInterruptedCaptureRecoveryTask?.task.cancel()
        retireInFlightAudioStartsForTerminalLifecycle(reason: "shutdown")
        systemPowerTransitionCoordinator.invalidate()
        cancelAllMeetingSummaryTasks()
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
        Task { await hotMicManager.stop() }
        meetingContextDetector.stop()
        meetingPromptNotifier.clearPrompt()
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
            meetingNoteAutosaver.persistSync(sessionID: session.id, snapshot: manager.notepad.snapshot)
        }
        meetingRecorderManager?.flushActiveSession()
        Task { await meetingRecorderManager?.teardown() }
        workspaceSyncEngine.stop()
        localAPIServer.stop()
        microphoneLidObserver.stop()
        notchWindowManager?.teardown()
        bottomDictationPill?.teardown()
        if let observer = distributedRefinementObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            distributedRefinementObserver = nil
        }
        notificationObservers.removeAll()
    }

    /// Registers a default-center observer on the main queue, retained by
    /// `notificationObservers` so `shutdown()` removes it. Use instead of a bare
    /// `NotificationCenter.default.addObserver` whose token would be discarded.
    @discardableResult
    private func observeDefault(
        _ name: Notification.Name,
        using block: @escaping @Sendable (Notification) -> Void
    ) -> NSObjectProtocol {
        notificationObservers.observe(name, using: block)
    }

    // MARK: - Notch setup

    private func setupNotch() {
        guard notchWindowManager == nil else { return }
        let manager = NotchWindowManager(coordinator: notchCoordinator, appState: self)
        manager.setup()
        notchWindowManager = manager
        let pill = BottomDictationPillController(coordinator: notchCoordinator, appState: self)
        pill.setup()
        bottomDictationPill = pill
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
        hotkeyManager.setTriggerDownOffMainHandler {
            captureSink.arm(expiresAfter: Self.offMainPressArmSeconds)
        }
        configureHotkeyCallbacks()
        hotkeyManager.setup(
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
    }

    func refreshRuntimePermissions() {
        runtimeSupportActions.refreshRuntimePermissions()
    }

    /// macOS may bind fn to a system action ("Show Emoji", "Start Dictation", etc.),
    /// which silently consumes the keystroke before our event tap sees it. Surface a
    /// notch warning at launch so the user knows why fn appears dead.
    private func warnIfFnTriggerCapturedByOS() {
        guard settingsManager.hotkeyTriggers.contains(.fn) else { return }
        let diagnostics = HotkeyDiagnostics.current()
        guard let action = diagnostics.fnSystemAction else { return }
        Self.log.warning("fn is bound to system action '\(action, privacy: .public)' — keystrokes will be swallowed by macOS")
        Task { @MainActor [weak self] in
            // Defer until the notch window is visible.
            try? await Task.sleep(for: .milliseconds(800))
            guard let self else { return }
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
                guard appState.resolvedInputDevice == nil, !appState.isRecording else { return }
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

    private func prepareMicrophoneForCaptureGesture() {
        // No speculative mic while a start is still being checked or a
        // previous capture's recovery or discard is pending: that press may
        // never be admitted.
        guard allowsLocalAudioCapture, !isRecording, !isStartingRecording,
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

    /// Shows the recording strip as soon as the user's words are being kept —
    /// the pre-roll is collecting — rather than when the recording file starts.
    /// Until then the notch says the mic is opening.
    private func showCaptureStartingState(mode: DictationMode, startAttemptID: UUID) {
        captureStartPresentationTask?.cancel()
        if audioRecorder.isCapturingPreRoll {
            notchCoordinator.setState(.recording(mode: mode, level: 0, elapsed: 0))
            return
        }
        let openingState = NotchOverlayState.processing(progress: 0, stage: "Opening microphone…")
        notchCoordinator.setState(openingState)
        captureStartPresentationTask = Task { [weak self] in
            for _ in 0..<80 {
                try? await Task.sleep(for: .milliseconds(25))
                guard !Task.isCancelled, let self,
                      self.isStartingRecording,
                      self.recordingStartOwnership.owns(startAttemptID),
                      self.notchCoordinator.state == openingState else { return }
                if self.audioRecorder.isCapturingPreRoll {
                    self.notchCoordinator.recordingLocked = self.currentCaptureUsesPersistentPresentation
                    self.notchCoordinator.setState(.recording(mode: self.currentMode, level: 0, elapsed: 0))
                    return
                }
            }
        }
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
            isSystemSleeping: isSystemSleeping,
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

    private var allowsBackgroundMicrophoneActivation: Bool {
        let manager = meetingRecorderManager
        return BackgroundMicrophoneActivationPolicy.allowsActivation(
            terminalCaptureAllowed: allowsLocalAudioCapture,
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

    private func setLowLatencyWarmActivity(_ isActive: Bool) {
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
    private func retireInFlightAudioStartsForTerminalLifecycle(reason: String) {
        meetingStartOwnership.cancel()

        if isStartingRecording {
            disarmStartingRecordingWatchdog()
            Task { @MainActor [weak self] in
                await self?.cancelRecording(
                    reason: reason,
                    shouldTrackCancellation: false
                )
            }
        }

        if let manager = meetingRecorderManager, manager.isStartingSession {
            Task { @MainActor [weak manager] in
                guard let manager,
                      manager.isStartingSession,
                      manager.isRecording else { return }
                await manager.discardSession()
            }
        }
    }

    // MARK: - System sleep/wake

    private func prepareForSystemSleep() {
        isSystemSleeping = true
        retireInFlightAudioStartsForTerminalLifecycle(reason: "system_sleep")
        audioWarmUpRecoveryCoordinator.cancelPendingActivation()
        audioRecorder.teardownWarmSession()
        setLowLatencyWarmActivity(false)
    }

    private func finishSystemSleepPreparation(
        stillOwnsTransition: SystemPowerTransitionCoordinator.OwnershipCheck
    ) async {
        guard stillOwnsTransition(), isSystemSleeping, !isShuttingDown else { return }
        // `pause()` intentionally ignores a startup that has not become active
        // yet. Sleep needs the stronger boundary: publish lifecycle
        // invalidation synchronously and join any suspended start/resume before
        // the transition may finish.
        await hotMicManager.stopAndWait()
        guard stillOwnsTransition(), isSystemSleeping, !isShuttingDown else { return }
        await workspaceSyncEngine.stopAndWait()
        guard stillOwnsTransition(), isSystemSleeping, !isShuttingDown else { return }
        meetingContextDetector.stop()
    }

    private func prepareForSystemWake() {
        isSystemSleeping = false
        refreshAudioInputStatus()
        beginAudioHardwareRecovery()
    }

    private func finishSystemWakePreparation(
        stillOwnsTransition: SystemPowerTransitionCoordinator.OwnershipCheck
    ) async {
        guard stillOwnsTransition(), allowsRuntimeServiceRestoration else { return }
        await resumeHotMicAfterDictation()
        guard stillOwnsTransition(), allowsRuntimeServiceRestoration else { return }
        if settingsManager.hotMicEnabled,
           !hotMicManager.isActive,
           !hotMicManager.isPaused {
            await startHotMic()
        }
        guard stillOwnsTransition(), allowsRuntimeServiceRestoration else { return }
        rewarmIfLowLatency()
        guard stillOwnsTransition(), allowsRuntimeServiceRestoration else { return }
        await workspaceSyncEngine.start()
        guard stillOwnsTransition(), allowsRuntimeServiceRestoration else { return }
        syncAmbientContextState()
        syncMeetingDetectionState()
    }

    // MARK: - Hot mic

    func startHotMic() async {
        guard allowsBackgroundMicrophoneActivation else { return }
        guard !hotMicManager.isActive, !hotMicManager.isPaused else { return }
        guard modelRegistry.activeIsReady else {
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

        do {
            let device = await AudioInputDeviceManager.configuredDevice(using: settingsManager)
            guard allowsBackgroundMicrophoneActivation, settingsManager.hotMicEnabled,
                  !hotMicManager.isActive, !hotMicManager.isPaused, !Task.isCancelled else { return }
            guard let device else {
                throw AudioRecorderError.noInputDevice
            }
            try await hotMicManager.start(inputDeviceUID: device.id)
            guard allowsBackgroundMicrophoneActivation else {
                await retireHotMicAfterAdmissionLoss()
                return
            }
            notchCoordinator.setState(.hotMic(level: 0, liveText: ""))
        } catch {
            guard allowsLocalAudioCapture else { return }
            SentryManager.shared.hotMicError(error)
            settingsManager.hotMicEnabled = false
            notchCoordinator.showError("Hot mic failed to start", subtype: .generic)
        }
    }

    private func showModelWarming(detail: String?) {
        notchCoordinator.setState(.notice(NotchOverlayState.Notice(
            title: "Warming up local model…",
            detail: detail,
            icon: "hourglass"
        )))
    }

    private static func warmingDetail(stage: String, progress: Double) -> String {
        let pct = Int((progress * 100).rounded())
        let trimmed = stage.trimmingCharacters(in: CharacterSet(charactersIn: "…. "))
        if pct > 0 && pct < 100 {
            return "\(trimmed) · \(pct)%"
        }
        return trimmed
    }

    /// Surfaces a just-promoted auto-learned dictionary word so learning is
    /// visible instead of silent. Promotions often fire during
    /// `flushBeforeDictation` at the start of the next capture, and the notice
    /// must never replace an active recording/processing strip — so when the
    /// notch is busy the notice queues and shows once it returns to idle.
    private func showOrQueueLearnedWordNotice(written: String?) {
        guard let written = written?.trimmingCharacters(in: .whitespacesAndNewlines),
              !written.isEmpty else { return }
        if case .idle = notchCoordinator.state {
            showLearnedWordNotice(words: [written])
            return
        }
        guard pendingLearnedWordNotices.count < 5,
              !pendingLearnedWordNotices.contains(written) else { return }
        pendingLearnedWordNotices.append(written)
        scheduleLearnedWordNoticeFlush()
    }

    private func scheduleLearnedWordNoticeFlush() {
        guard learnedWordNoticeFlushTask == nil else { return }
        learnedWordNoticeFlushTask = Task { @MainActor [weak self] in
            defer { self?.learnedWordNoticeFlushTask = nil }
            // Poll briefly for an idle notch; a learned-word notice that is a
            // minute stale is noise, so give up quietly after that.
            for _ in 0..<30 {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                guard case .idle = self.notchCoordinator.state else { continue }
                let words = self.pendingLearnedWordNotices
                self.pendingLearnedWordNotices.removeAll()
                if !words.isEmpty {
                    self.showLearnedWordNotice(words: words)
                }
                return
            }
            self?.pendingLearnedWordNotices.removeAll()
        }
    }

    private func showLearnedWordNotice(words: [String]) {
        guard let first = words.first else { return }
        let title = words.count == 1
            ? "Learned “\(first)”"
            : "Learned \(words.count) words"
        let detail = words.count == 1
            ? "Now applied automatically. Manage in Settings → Dictionary."
            : "\(words.map { "“\($0)”" }.joined(separator: ", ")) — now applied automatically."
        notchCoordinator.showNotice(
            NotchOverlayState.Notice(
                title: title,
                detail: detail,
                icon: "character.book.closed.fill"
            ),
            timeout: .seconds(4)
        )
    }

    // MARK: - Learn-word prompt

    /// A correction that looked like a name fix but was too uncertain to learn
    /// silently — ask the user via notification instead of guessing.
    func offerToLearnWord(_ candidate: CorrectionDiffEngine.Candidate) async {
        guard !dictionaryStore.hasEntry(spoken: candidate.spoken) else { return }
        guard wordLearnPromptNotifier.shouldPrompt(spoken: candidate.spoken) else { return }
        let outcome = await wordLearnPromptNotifier.deliverPrompt(
            spoken: candidate.spoken,
            written: candidate.written
        )
        // Only a prompt the user could actually see counts as shown — the event
        // used to fire ahead of delivery and over-counted suppressed prompts.
        guard outcome == .delivered else { return }
        analyticsManager.capture("dictionary_learn_prompt_shown", properties: [
            "written_length": candidate.written.count
        ])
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
            showOrQueueLearnedWordNotice(written: pair.written)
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
        switch modelRegistry.preparationState {
        case .downloading(let progress):
            let pct = Int((progress * 100).rounded())
            notchCoordinator.showError("Local model warming up… \(pct)%", subtype: .model)
        case .loading:
            notchCoordinator.showError("Local model warming up…", subtype: .model)
        case .failed(let message):
            notchCoordinator.showError("Local model failed: \(message)", subtype: .model)
            // A failed install must not be a dead end on the hotkey: the toast
            // auto-dismisses in seconds and nothing else retries. Re-kick prep
            // so pressing the key again after the network returns just works.
            Task { try? await modelRegistry.prepareActive(source: .hotkeyRecovery) }
        case .idle:
            notchCoordinator.showError("Local model not ready — open Settings to warm it up.", subtype: .model)
            // Kick off prep so the next press succeeds.
            Task { try? await modelRegistry.prepareActive(source: .hotkeyRecovery) }
        case .ready:
            // activeIsReady is false but state says ready — race after select(). Retry prep silently.
            notchCoordinator.showError("Reloading local model…", subtype: .model)
            Task { try? await modelRegistry.prepareActive(source: .hotkeyRecovery) }
        }
    }

    func stopHotMic() async {
        await hotMicManager.stop()
        notchCoordinator.setState(.idle)
        playAudioCue(.stop)
    }

    private func pauseHotMicForDictation() async {
        guard hotMicManager.isActive else { return }
        await hotMicManager.pause()
    }

    private func resumeHotMicAfterDictation() async {
        guard allowsBackgroundMicrophoneActivation else { return }
        let isHotMicPaused = hotMicPausedForTesting ?? hotMicManager.isPaused
        guard isHotMicPaused, settingsManager.hotMicEnabled else { return }
        if let resumeOverride = resumeHotMicAfterDictationOverrideForTesting {
            await resumeOverride()
            guard allowsBackgroundMicrophoneActivation else {
                await retireHotMicAfterAdmissionLoss()
                return
            }
            return
        }
        do {
            try await hotMicManager.resume()
            guard allowsBackgroundMicrophoneActivation else {
                await retireHotMicAfterAdmissionLoss()
                return
            }
            notchCoordinator.setState(.hotMic(level: 0, liveText: ""))
        } catch {
            guard allowsLocalAudioCapture else { return }
            SentryManager.shared.hotMicError(error)
            settingsManager.hotMicEnabled = false
            notchCoordinator.showError("Hot mic failed to resume", subtype: .generic)
        }
    }

    private func retireHotMicAfterAdmissionLoss() async {
        if isShuttingDown || isClearingWorkspace {
            await hotMicManager.stop()
        } else {
            await hotMicManager.pause()
        }
    }

    private func pauseMediaForRecordingIfNeeded() {
        dictationMediaController.beginPausePlaybackIfNeeded(
            enabled: settingsManager.pauseMediaWhileRecording
        )
        systemOutputAudioController.beginDuckingIfNeeded(
            enabled: settingsManager.duckSystemAudioWhileRecording
        )
    }

    private func resumeMediaAfterRecording() {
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
            presentUnconfirmedDelivery(deliveryOutcome)
        } else if delivered {
            playAudioCue(.success)
            if shouldPaste {
                cursorPasteHint.showConfirmation(shouldSend ? "Sent" : "Pasted")
            } else {
                notchCoordinator.showHotMicDone(shouldCopy ? "Copied!" : "Saved")
            }
        } else if shouldSend && deliveryOutcome.delivered {
            presentPastedButNotSent(copiedFallback: copiedFallback)
        } else {
            handlePasteFailurePresentation(copiedFallback: copiedFallback)
        }
    }

    // MARK: - Dispatch (voice command mode)

    func setupDispatch() {
        commandRouter.configure(
            pasteManager: pasteManager,
            dataStore: dataStore,
            convexClient: convexClient,
            learningStore: dispatchLearningStore,
            cloudFallbackEnabled: settingsManager.dispatchCloudFallbackEnabled
        )
        commandRouter.voiceFeedback.enabled = settingsManager.dispatchTTSEnabled

        Task {
            await commandRouter.voiceFeedback.initialize()
        }

        // Wire MCP write tools to the action executor
        WorkspaceTools.onWriteToolCall = { [weak self] tool, args in
            guard let self else {
                return WorkspaceToolCallResult(toolName: tool, payload: .object(["message": .string("App not ready")]), isError: true)
            }
            return await self.handleMCPWriteTool(tool: tool, args: args)
        }

        if settingsManager.isCommandShortcutAvailable {
            registerCommandShortcut()
            patternInferenceEngine.startObserving()
        }

        observeDefault(.dispatchEnabledChanged) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.settingsManager.isCommandShortcutAvailable {
                    self.registerCommandShortcut()
                    self.patternInferenceEngine.startObserving()
                } else {
                    self.unregisterCommandShortcut()
                    self.patternInferenceEngine.stopObserving()
                }
            }
        }

        Defaults.observe(.dispatchTTSEnabled) { [weak self] change in
            Task { @MainActor in
                self?.commandRouter.voiceFeedback.enabled = change.newValue
            }
        }.tieToLifetime(of: self)

        Defaults.observe(.dispatchCloudFallbackEnabled) { [weak self] change in
            Task { @MainActor in
                self?.commandRouter.cloudFallbackEnabled = change.newValue
            }
        }.tieToLifetime(of: self)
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

    private func unregisterCommandShortcut() {
        hotkeyManager.onCommandToggle = nil
        hotkeyManager.onCommandStart = nil
        hotkeyManager.onCommandEnd = nil
    }

    private var isInCommandMode = false
    private var activeCommandID: UUID?

    func toggleCommandMode() async {
        if isInCommandMode || activeStartPreflight?.mode == .command {
            await endCommandMode()
        } else {
            await startCommandMode()
        }
    }

    func startCommandMode() async {
        guard allowsLocalAudioCapture else { return }
        guard !isInCommandMode else { return }
        guard !isRecording, !isStartingRecording, !isFinishingCapture, !isRetryingDictation,
              activeStartPreflight == nil else {
            Self.log.info("startCommandMode busy isRecording=\(self.isRecording, privacy: .public) isStarting=\(self.isStartingRecording, privacy: .public) isFinishing=\(self.isFinishingCapture, privacy: .public) hotkeySource=\(self.hotkeyManager.lastTriggerSource, privacy: .public)")
            dispatchTrialStore.recordSystemFailure(
                label: .commandBusy,
                message: "Command mode could not start because Resonant was busy.",
                targetApplicationName: activeTargetApplication()?.localizedName
            )
            playAudioCue(.error)
            notchCoordinator.showError("Resonant is busy — try again in a sec.", subtype: .generic)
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
        guard canAdmitCaptureAfterPreflight, finishStartPreflight(preflightID) != nil else {
            await abortStartAfterPreflight(preflightID: preflightID)
            return
        }
        guard commandModelIsReady else {
            await abortStartAfterPreflight(preflightID: preflightID)
            dispatchTrialStore.recordSystemFailure(
                label: .modelNotReady,
                message: "Command mode could not start because the active model was not ready.",
                targetApplicationName: activeTargetApplication()?.localizedName
            )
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
        notchCoordinator.setState(.command(stage: .thinking(status: "Opening microphone...")))

        let commandRecordingOverride = startCommandRecordingOverrideForTesting
        if commandRecordingOverride == nil {
            pauseMediaForRecordingIfNeeded()
            await pauseHotMicForDictation()
        }
        guard recordingStartOwnership.owns(startAttemptID) else { return }

        audioRecorder.onLevelUpdate = { [weak self] level in
            guard let self, self.isInCommandMode else { return }
            let elapsed = Date().timeIntervalSince(self.recordingStartedAt ?? Date())
            self.notchCoordinator.setState(.command(stage: .listening(level: level, elapsed: elapsed)))
        }

        do {
            if let commandRecordingOverride {
                try await commandRecordingOverride(startAttemptID)
            } else {
                try await startRecordingWithFallback(startAttemptID: startAttemptID)
            }
            guard finishRecordingStartAttempt(startAttemptID), isStartingRecording else { return }
            isStartingRecording = false
            isRecording = true
            recordingStartedAt = Date()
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
            dispatchTrialStore.recordSystemFailure(
                label: .micStartFailed,
                message: "Command mode failed to start: \(error.localizedDescription)",
                targetApplicationName: recordingTargetApplication?.localizedName
            )
            isStartingRecording = false
            isInCommandMode = false
            currentMode = .dictation
            pendingStopAfterStart = false
            activeCommandID = nil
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
        isFinishingCapture = true
        let finalizationRetirement = beginCaptureFinalizationRetirement()
        audioRecorder.onLevelUpdate = nil
        notchCoordinator.setState(.command(stage: .thinking(status: "Transcribing command...")))
        let commandID = activeCommandID

        defer {
            if captureCancellationQuiescenceID == nil {
                isFinishingCapture = false
                rewarmIfLowLatency()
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
                dispatchTrialStore.recordSystemFailure(
                    label: .emptyTranscript,
                    message: "No command transcript was produced.",
                    targetApplicationName: recordingTargetApplication?.localizedName
                )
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

            if let trialOutcome = DispatchTrialStore.outcome(fromSpokenCommand: commandText) {
                if let record = dispatchTrialStore.markOutcome(outcome: trialOutcome) {
                    notchCoordinator.setState(.command(stage: .result(
                        text: "Marked trial \(trialOutcome.displayName.lowercased()).",
                        success: trialOutcome == .worked
                    )))
                    analyticsManager.capture("dispatch_trial_outcome", properties: [
                        "outcome": trialOutcome.rawValue,
                        "scenario_id": record.scenarioID ?? "ad_hoc"
                    ])
                } else {
                    notchCoordinator.setState(.command(stage: .result(
                        text: "No Dispatch trial to mark.",
                        success: false
                    )))
                }
                playAudioCue(trialOutcome == .worked ? .agentSuccess : .agentFailure)
                await resumeHotMicAfterDictation()
                scheduleReturnToIdle()
                return
            }

            let trialID = dispatchTrialStore.startCommandTrace(
                transcript: commandText,
                contextPacket: result.contextPacket,
                targetApplicationName: recordingTargetApplication?.localizedName,
                recordingStartedAt: recordingStartedAt
            )
            let commandProcessingStartedAt = Date()

            analyticsManager.capture("dispatch_command", properties: [
                "command_length": commandText.count,
                "target_app": recordingTargetApplication?.localizedName ?? "unknown"
            ])

            var commandPresentation = DispatchCommandPresentationState(heardText: commandText)
            let updateCommandProgress: DispatchCommandProgressHandler = { [weak self] progress in
                guard let self, self.activeCommandID == commandID, self.currentMode == .command else { return }
                self.dispatchTrialStore.recordProgress(progress, trialID: trialID)
                self.notchCoordinator.setState(.command(stage: .thinking(
                    status: commandPresentation.status(after: progress)
                )))
            }

            notchCoordinator.setState(.command(stage: .thinking(status: commandPresentation.initialStatus())))
            playAudioCue(.agentStart)

            let commandResult = await commandRouter.processCommand(
                transcribedText: commandText,
                contextPacket: result.contextPacket,
                onProgress: updateCommandProgress
            )

            // Check again after cloud round-trip — cancel may have fired during processCommand.
            guard activeCommandID == commandID else {
                await resumeHotMicAfterDictation()
                return
            }

            let success = commandResult.actionResult?.success ?? false
            dispatchTrialStore.finishCommandTrace(
                trialID: trialID,
                result: commandResult,
                totalLatencyMs: max(0, Int(Date().timeIntervalSince(commandProcessingStartedAt) * 1000))
            )
            scheduleDispatchTrialVerification(trialID: trialID)
            let handledCorrection = DispatchLearningStore.correctionKind(for: commandText) != nil
            notchCoordinator.setState(.command(stage: .result(
                text: commandPresentation.resultStatus(commandResult.feedback),
                success: success
            )))

            if success {
                playAudioCue(.agentSuccess)
            } else {
                playAudioCue(.agentFailure)
            }

            if !success, commandResult.recovery != nil {
                if settingsManager.dispatchTTSEnabled {
                    commandRouter.speakResult(commandResult) { [weak self] in
                        Task { @MainActor in
                            self?.scheduleCommandFollowUp(
                                parentCommand: commandText,
                                parentContext: result.contextPacket
                            )
                        }
                    }
                } else {
                    scheduleCommandFollowUp(parentCommand: commandText, parentContext: result.contextPacket)
                }
            } else if success, settingsManager.dispatchTTSEnabled {
                commandRouter.speakResult(commandResult) { [weak self] in
                    Task { @MainActor in
                        await self?.resumeHotMicAfterDictation()
                    }
                }
            } else if success {
                await resumeHotMicAfterDictation()
            } else if settingsManager.dispatchTTSEnabled {
                commandRouter.speakResult(commandResult) { [weak self] in
                    Task { @MainActor in
                        await self?.resumeHotMicAfterDictation()
                    }
                }
            } else {
                await resumeHotMicAfterDictation()
            }

            if success || (!success && commandResult.recovery == nil) || handledCorrection {
                scheduleReturnToIdle()
            }

        } catch DictationError.emptyTranscription {
            guard activeCommandID == commandID else {
                resumeMediaAfterRecording()
                await resumeHotMicAfterDictation()
                return
            }
            dispatchTrialStore.recordSystemFailure(
                label: .emptyTranscript,
                message: "No command transcript was produced.",
                targetApplicationName: recordingTargetApplication?.localizedName
            )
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
            dispatchTrialStore.recordSystemFailure(
                label: .transcriptionFailed,
                message: "Command transcription or processing failed: \(error.localizedDescription)",
                targetApplicationName: recordingTargetApplication?.localizedName
            )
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

    private func scheduleDispatchTrialVerification(trialID: UUID) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            _ = self?.dispatchTrialStore.recordAutomaticVerification(trialID: trialID)
        }
    }

    private func scheduleCommandFollowUp(parentCommand: String, parentContext: ContextPacket?) {
        commandFollowUpTask?.task.cancel()
        let taskID = UUID()
        let delay = commandFollowUpDelayForTesting ?? .milliseconds(160)
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.commandFollowUpTask?.id == taskID {
                    self?.commandFollowUpTask = nil
                }
            }
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            // Running now: no longer pending.
            if self.commandFollowUpTask?.id == taskID {
                self.commandFollowUpTask = nil
            }
            await self.startCommandFollowUpWindow(
                parentCommand: parentCommand,
                parentContext: parentContext
            )
        }
        commandFollowUpTask = (id: taskID, task: task)
    }

    private func startCommandFollowUpWindow(parentCommand: String, parentContext: ContextPacket?) async {
        guard allowsLocalAudioCapture else {
            await resumeHotMicAfterDictation()
            scheduleReturnToIdle()
            return
        }
        // Another capture (or a start still in its check, or a retry) owns
        // the mic.
        guard !isRecording, !isStartingRecording, !isFinishingCapture, !isInCommandMode,
              !isRetryingDictation, activeStartPreflight == nil else {
            await resumeHotMicAfterDictation()
            scheduleReturnToIdle()
            return
        }
        guard commandModelIsReady else {
            await resumeHotMicAfterDictation()
            scheduleReturnToIdle()
            return
        }

        screenContextBiasSession.begin()
        isInCommandMode = true
        currentMode = .command
        let startAttemptID = beginRecordingStartAttempt()
        let commandID = UUID()
        activeCommandID = commandID
        recordingStartedAt = Date()
        recordingTargetApplication = activeTargetApplication()

        var followUpWindow = DispatchFollowUpWindowState(
            openedAt: Date(),
            openWindow: dispatchLearningStore.followUpOpenWindow,
            trailingSilence: dispatchLearningStore.recommendedFollowUpTrailingSilence
        )

        notchCoordinator.setState(.command(stage: .awaitingFollowUp(
            level: 0,
            elapsed: 0,
            status: "Opening microphone..."
        )))

        let followUpRecordingOverride = startCommandRecordingOverrideForTesting
        if followUpRecordingOverride == nil {
            pauseMediaForRecordingIfNeeded()
            await pauseHotMicForDictation()
        }
        guard recordingStartOwnership.owns(startAttemptID) else { return }

        audioRecorder.onLevelUpdate = { [weak self] level in
            guard let self,
                  self.activeCommandID == commandID,
                  self.isInCommandMode,
                  self.currentMode == .command,
                  !followUpWindow.hasRequestedFinish else {
                return
            }

            let update = followUpWindow.observe(level: level, at: Date())
            self.notchCoordinator.setState(.command(stage: .awaitingFollowUp(
                level: update.level,
                elapsed: update.elapsed,
                status: update.status
            )))

            if update.shouldFinish {
                Task { @MainActor [weak self] in
                    await self?.finishCommandFollowUpWindow(
                        commandID: commandID,
                        parentCommand: parentCommand,
                        parentContext: parentContext,
                        observation: update.observation
                    )
                }
            }
        }

        do {
            if let followUpRecordingOverride {
                try await followUpRecordingOverride(startAttemptID)
            } else {
                try await startRecordingWithFallback(startAttemptID: startAttemptID)
            }
            guard finishRecordingStartAttempt(startAttemptID),
                  activeCommandID == commandID,
                  isStartingRecording else { return }
            isStartingRecording = false
            isRecording = true
            recordingStartedAt = Date()
            followUpWindow = DispatchFollowUpWindowState(
                openedAt: Date(),
                openWindow: dispatchLearningStore.followUpOpenWindow,
                trailingSilence: dispatchLearningStore.recommendedFollowUpTrailingSilence
            )
            notchCoordinator.setState(.command(stage: .awaitingFollowUp(
                level: 0,
                elapsed: 0,
                status: followUpWindow.currentStatus
            )))
        } catch is CancellationError {
            guard finishRecordingStartAttempt(startAttemptID) else { return }
            if isStartingRecording {
                await cancelRecording(reason: "start_cancelled", shouldTrackCancellation: false)
            }
            return
        } catch {
            guard finishRecordingStartAttempt(startAttemptID) else { return }
            audioRecorder.onLevelUpdate = nil
            isStartingRecording = false
            isRecording = false
            isInCommandMode = false
            currentMode = .dictation
            activeCommandID = nil
            recordingStartedAt = nil
            recordingTargetApplication = nil
            resumeMediaAfterRecording()
            await resumeHotMicAfterDictation()
            scheduleReturnToIdle()
            rewarmAfterFailedRecordingStartIfNeeded()
        }
    }

    private func finishCommandFollowUpWindow(
        commandID: UUID,
        parentCommand: String,
        parentContext: ContextPacket?,
        observation: DispatchFollowUpWindowState.Observation
    ) async {
        guard activeCommandID == commandID,
              isInCommandMode,
              currentMode == .command,
              !isFinishingCapture else { return }

        disarmStartingRecordingWatchdog()
        isRecording = false
        isStartingRecording = false
        isFinishingCapture = true
        let finalizationRetirement = beginCaptureFinalizationRetirement()
        audioRecorder.onLevelUpdate = nil

        defer {
            if captureCancellationQuiescenceID == nil {
                isFinishingCapture = false
                rewarmIfLowLatency()
            }
            isInCommandMode = false
            currentMode = .dictation
            recordingStartedAt = nil
            recordingTargetApplication = nil
            activeCommandID = nil
            completeCaptureFinalizationRetirement(finalizationRetirement)
        }

        guard observation.heardSpeech else {
            await dictationManager.cancel()
            notchCoordinator.setState(.idle)
            resumeMediaAfterRecording()
            await resumeHotMicAfterDictation()
            return
        }

        notchCoordinator.setState(.command(stage: .thinking(status: "Transcribing follow-up...")))

        do {
            await recordUnsupportedVocabularyBoostAdapterAttemptIfNeeded()
            let result = try await dictationManager.stopAndTranscribe(
                targetApplication: recordingTargetApplication,
                preloadedHotContext: nil,
                fallbackSelectedText: nil,
                fallbackSelectedRange: nil,
                latencyLogger: nil,
                onCaptureStopped: { [weak self] in
                    self?.playAudioCue(.stop)
                    self?.resumeMediaAfterRecording()
                },
                recordingRetention: .ephemeral
            )

            let followUpText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !followUpText.isEmpty else {
                notchCoordinator.setState(.command(stage: .result(text: "No follow-up heard.", success: false)))
                await resumeHotMicAfterDictation()
                scheduleReturnToIdle()
                return
            }

            if let speechTurn = observation.speechTurn(completedAt: Date()) {
                dispatchLearningStore.recordSpeechTurn(
                    utteranceDuration: speechTurn.utteranceDuration,
                    trailingSilence: speechTurn.trailingSilence
                )
            }

            analyticsManager.capture("dispatch_follow_up", properties: [
                "command_length": followUpText.count,
                "parent_command_length": parentCommand.count
            ])

            let routedCommand = DispatchCommandPresentationState.followUpCommandText(
                parentCommand: parentCommand,
                followUpText: followUpText
            )
            await processFollowUpDispatchCommand(
                displayText: followUpText,
                routedCommand: routedCommand,
                contextPacket: result.contextPacket ?? parentContext
            )
        } catch {
            notchCoordinator.setState(.command(stage: .result(text: "Follow-up failed.", success: false)))
            playAudioCue(.agentFailure)
            resumeMediaAfterRecording()
            await resumeHotMicAfterDictation()
            scheduleReturnToIdle()
        }
    }

    private func processFollowUpDispatchCommand(
        displayText: String,
        routedCommand: String,
        contextPacket: ContextPacket?
    ) async {
        let trialID = dispatchTrialStore.startCommandTrace(
            transcript: displayText,
            routedCommand: routedCommand,
            contextPacket: contextPacket,
            targetApplicationName: recordingTargetApplication?.localizedName,
            recordingStartedAt: nil
        )
        let commandProcessingStartedAt = Date()
        var commandPresentation = DispatchCommandPresentationState(heardText: displayText)
        let updateCommandProgress: DispatchCommandProgressHandler = { [weak self] progress in
            guard let self, self.activeCommandID != nil, self.currentMode == .command else { return }
            self.dispatchTrialStore.recordProgress(progress, trialID: trialID)
            self.notchCoordinator.setState(.command(stage: .thinking(
                status: commandPresentation.status(after: progress)
            )))
        }

        notchCoordinator.setState(.command(stage: .thinking(status: commandPresentation.initialStatus())))
        playAudioCue(.agentStart)

        let commandResult = await commandRouter.processCommand(
            transcribedText: routedCommand,
            contextPacket: contextPacket,
            onProgress: updateCommandProgress
        )

        guard activeCommandID != nil, currentMode == .command else {
            await resumeHotMicAfterDictation()
            return
        }

        let success = commandResult.actionResult?.success ?? false
        dispatchTrialStore.finishCommandTrace(
            trialID: trialID,
            result: commandResult,
            totalLatencyMs: max(0, Int(Date().timeIntervalSince(commandProcessingStartedAt) * 1000))
        )
        scheduleDispatchTrialVerification(trialID: trialID)
        let handledCorrection = DispatchLearningStore.correctionKind(for: displayText) != nil
        notchCoordinator.setState(.command(stage: .result(
            text: commandPresentation.resultStatus(commandResult.feedback),
            success: success
        )))

        if success {
            playAudioCue(.agentSuccess)
            if handledCorrection, settingsManager.dispatchTTSEnabled {
                commandRouter.speakResult(commandResult) { [weak self] in
                    Task { @MainActor in
                        await self?.resumeHotMicAfterDictation()
                    }
                }
                scheduleReturnToIdle()
            } else if handledCorrection {
                await resumeHotMicAfterDictation()
                scheduleReturnToIdle()
            } else if settingsManager.dispatchTTSEnabled {
                commandRouter.speakResult(commandResult) { [weak self] in
                    Task { @MainActor in
                        await self?.resumeHotMicAfterDictation()
                    }
                }
                scheduleReturnToIdle()
            } else {
                await resumeHotMicAfterDictation()
                scheduleReturnToIdle()
            }
        } else if commandResult.recovery != nil {
            playAudioCue(.agentFailure)
            if settingsManager.dispatchTTSEnabled {
                commandRouter.speakResult(commandResult) { [weak self] in
                    Task { @MainActor in
                        self?.scheduleCommandFollowUp(
                            parentCommand: routedCommand,
                            parentContext: contextPacket
                        )
                    }
                }
            } else {
                scheduleCommandFollowUp(parentCommand: routedCommand, parentContext: contextPacket)
            }
        } else {
            playAudioCue(.agentFailure)
            if settingsManager.dispatchTTSEnabled {
                commandRouter.speakResult(commandResult) { [weak self] in
                    Task { @MainActor in
                        await self?.resumeHotMicAfterDictation()
                    }
                }
            } else {
                await resumeHotMicAfterDictation()
            }
            scheduleReturnToIdle()
        }
    }

    // MARK: - MCP write tool handler

    private func handleMCPWriteTool(tool: String, args: [String: JSONValue]) async -> WorkspaceToolCallResult {
        let executor = ActionExecutor(
            pasteManager: pasteManager,
            dataStore: dataStore,
            voiceFeedback: commandRouter.voiceFeedback
        )

        let action: CommandAction
        switch tool {
        case "type_text":
            let text = args["text"]?.stringValue ?? ""
            let appHint = args["app_hint"]?.stringValue
            action = .typeText(text: text, appHint: appHint)

        case "open_url":
            let url = args["url"]?.stringValue ?? ""
            action = .openURL(url: url)

        case "open_app":
            let name = args["name"]?.stringValue ?? ""
            action = .openApp(name: name)

        case "notify_user":
            let message = args["message"]?.stringValue ?? ""
            let speak = args["speak"]?.boolValue ?? false
            notchCoordinator.showNotice(.init(title: message))
            if speak && settingsManager.dispatchTTSEnabled {
                commandRouter.voiceFeedback.speak(message)
            }
            return WorkspaceToolCallResult(
                toolName: tool,
                payload: .object(["status": .string("notified"), "message": .string(message)]),
                isError: false
            )

        case "record_notification_hint":
            guard let appName = args["app_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !appName.isEmpty else {
                return WorkspaceToolCallResult(
                    toolName: tool,
                    payload: .object(["message": .string("Missing required parameter: app_name")]),
                    isError: true
                )
            }
            let title = args["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = args["body"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard title?.isEmpty == false || body?.isEmpty == false else {
                return WorkspaceToolCallResult(
                    toolName: tool,
                    payload: .object(["message": .string("Provide at least one of title or body")]),
                    isError: true
                )
            }
            let receivedAt = args["received_at"]?.stringValue.flatMap(WorkspaceQueryEngine.parseDate) ?? Date()
            ambientContextCollector.recordNotificationHint(
                AmbientContextCollector.NotificationHint(
                    appName: appName,
                    bundleId: args["bundle_id"]?.stringValue,
                    title: title?.isEmpty == false ? title : nil,
                    body: body?.isEmpty == false ? body : nil,
                    url: args["url"]?.stringValue,
                    receivedAt: receivedAt
                )
            )
            return WorkspaceToolCallResult(
                toolName: tool,
                payload: .object([
                    "status": .string("recorded"),
                    "app": .string(appName)
                ]),
                isError: false
            )

        case "run_command":
            let command = args["command"]?.stringValue ?? ""
            let result = await commandRouter.processCommand(transcribedText: command, contextPacket: nil)
            return WorkspaceToolCallResult(
                toolName: tool,
                payload: .object([
                    "status": .string(result.actionResult?.success == true ? "success" : "failed"),
                    "feedback": .string(result.feedback)
                ]),
                isError: !(result.actionResult?.success ?? false)
            )

        case "dispatch_test_run":
            return await DispatchTestRunner.run(
                args: args,
                commandRouter: commandRouter,
                learningStore: dispatchLearningStore,
                defaultCloudFallbackEnabled: settingsManager.dispatchCloudFallbackEnabled
            )

        case "dispatch_trial_next":
            let privacy: DispatchDiagnosticPrivacy = args["include_sensitive"]?.boolValue == true ? .raw : .redacted
            let record: DispatchTrialRecord
            if let scenarioID = args["scenario_id"]?.stringValue,
               let scenarioRecord = dispatchTrialStore.beginScenario(id: scenarioID) {
                record = scenarioRecord
            } else {
                record = dispatchTrialStore.beginNextScenario()
            }
            return WorkspaceToolCallResult(
                toolName: tool,
                payload: .object([
                    "trial": DispatchTrialStore.payloadForTool(record, privacy: privacy),
                    "say": .string(record.prompt),
                    "log_path": .string(privacy.isRedacted ? "[redacted]" : dispatchTrialStore.logURL.path)
                ]),
                isError: false
            )

        case "dispatch_trial_outcome":
            guard let rawOutcome = args["outcome"]?.stringValue,
                  let outcome = DispatchTrialOutcome(rawValue: rawOutcome) else {
                return WorkspaceToolCallResult(
                    toolName: tool,
                    payload: .object(["message": .string("Missing or invalid outcome.")]),
                    isError: true
                )
            }
            let trialID = args["trial_id"]?.stringValue.flatMap(UUID.init(uuidString:))
            guard let record = dispatchTrialStore.markOutcome(
                trialID: trialID,
                outcome: outcome,
                notes: args["notes"]?.stringValue
            ) else {
                return WorkspaceToolCallResult(
                    toolName: tool,
                    payload: .object(["message": .string("No Dispatch trial available to mark.")]),
                    isError: true
                )
            }
            return WorkspaceToolCallResult(
                toolName: tool,
                payload: .object([
                    "status": .string("recorded"),
                    "trial": DispatchTrialStore.payloadForTool(
                        record,
                        privacy: args["include_sensitive"]?.boolValue == true ? .raw : .redacted
                    )
                ]),
                isError: false
            )

        case "dispatch_trials":
            let privacy: DispatchDiagnosticPrivacy = args["include_sensitive"]?.boolValue == true ? .raw : .redacted
            return WorkspaceToolCallResult(
                toolName: tool,
                payload: dispatchTrialStore.payload(
                    limit: args["limit"]?.intValue ?? 20,
                    includeScenarios: args["include_scenarios"]?.boolValue ?? true,
                    privacy: privacy
                ),
                isError: false
            )

        case "dispatch_traces":
            let limit = args["limit"]?.intValue ?? 50
            let privacy: DispatchDiagnosticPrivacy = args["include_sensitive"]?.boolValue == true ? .raw : .redacted
            return WorkspaceToolCallResult(
                toolName: tool,
                payload: DispatchTraceInspector.payload(
                    store: DispatchTraceStore(),
                    limit: limit,
                    privacy: privacy
                ),
                isError: false
            )

        case "dispatch_log":
            let limit = args["limit"]?.intValue ?? 20
            let privacy: DispatchDiagnosticPrivacy = args["include_sensitive"]?.boolValue == true ? .raw : .redacted
            return WorkspaceToolCallResult(
                toolName: tool,
                payload: DispatchLearningInspector.logPayload(
                    store: dispatchLearningStore,
                    limit: limit,
                    privacy: privacy
                ),
                isError: false
            )

        case "dispatch_bindings":
            let limit = args["limit"]?.intValue ?? 20
            let privacy: DispatchDiagnosticPrivacy = args["include_sensitive"]?.boolValue == true ? .raw : .redacted
            return WorkspaceToolCallResult(
                toolName: tool,
                payload: DispatchLearningInspector.bindingsPayload(
                    store: dispatchLearningStore,
                    limit: limit,
                    privacy: privacy
                ),
                isError: false
            )

        case "dispatch_replay_fixtures":
            let limit = args["limit"]?.intValue ?? 20
            let failuresOnly = args["failures_only"]?.boolValue ?? true
            let privacy: DispatchDiagnosticPrivacy = args["include_sensitive"]?.boolValue == true ? .raw : .redacted
            return WorkspaceToolCallResult(
                toolName: tool,
                payload: DispatchRouteReplayFixtureBuilder.payload(
                    from: dispatchLearningStore.recentLogs(limit: min(max(limit, 1), 100)),
                    failuresOnly: failuresOnly,
                    privacy: privacy
                ),
                isError: false
            )

        default:
            return WorkspaceToolCallResult(
                toolName: tool,
                payload: .object(["message": .string("Unknown write tool: \(tool)")]),
                isError: true
            )
        }

        let result = await executor.execute(action)
        return WorkspaceToolCallResult(
            toolName: tool,
            payload: .object([
                "status": .string(result.success ? "success" : "failed"),
                "summary": .string(result.summary),
                "detail": result.detail.map { .string($0) } ?? .null
            ]),
            isError: !result.success
        )
    }

    func requestRuntimePermissions() {
        runtimeSupportActions.requestRuntimePermissions()
    }

    func showPrimaryWindow(selectedTab: SettingsTab = .home) {
        isShowingSettings = selectedTab.isSettingsTab
        selectedSettingsTab = selectedTab
        if settingsManager.onboardingCompleted {
            settingsWindowController.show(appState: self, selectedTab: selectedTab)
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
    }

    func openMeeting(id: UUID) {
        isShowingSettings = false
        pendingSelectedMeetingID = id
        selectedSettingsTab = .meetings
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
        settingsWindowController.show(appState: self, selectedTab: resolveSettingsCommandTab())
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
        if enabled {
            syncAnalyticsIdentity()
        }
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

    func reopenOnboarding(initialStep: OnboardingView.OnboardingStep = .welcome) {
        settingsWindowController.close()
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

    /// Network, sync, and retention work that nothing on the first frame or the
    /// first hotkey press depends on. Runs after the window is up.
    private func runDeferredLaunchMaintenance() async {
        await Task.detached(priority: .utility) {
            ModelCacheBackupExclusion.excludeExistingDefaultModelDirectories()
        }.value
        Task { @MainActor [weak self] in
            await self?.refreshAuthenticationStateFromPersistence(forceCloudSync: true)
        }

        await workspaceSyncEngine.start()
        await personalizationMemoryStore.reconcileSuppressedDictionaryCasings(
            dictionaryStore.allWords
        )

        // Purge expired history entries on launch
        await dataStore.purgeOldEntries(olderThan: settingsManager.historyRetentionDays)
        refreshPendingDeliveryRecovery()
        let memoLoadVerified = await memoManager.load(from: dataStore)
        if memoLoadVerified {
            await memoManager.purgeOldAudio(olderThan: settingsManager.historyRetentionDays)
        }
        await activityStreamWriter.purgeOldFiles(olderThan: settingsManager.historyRetentionDays)
        // The snapshot table grows by one row every few seconds; only pay for
        // the full fetch when the file mirror is actually missing.
        if await activityStreamWriter.needsAmbientBootstrap() {
            await activityStreamWriter.bootstrapAmbientFiles(using: dataStore)
        }
        await archiveWriter.purgeOldArchive(olderThan: settingsManager.historyRetentionDays)

        // Remove empty meeting recordings (0s / 0 words)
        let purgedMeetingIDs = await dataStore.purgeEmptyMeetings()
        for id in purgedMeetingIDs { feedManager.remove(id: id) }
        await feedManager.reload()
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

    /// Surfaces the "Are you enjoying Resonant?" upsell when the engagement
    /// thresholds in `EnjoymentPromptWindowController.shouldPresent` are met.
    /// Skipped while a recording, meeting, or onboarding flow is in front so
    /// we never steal focus from in-progress capture.
    func maybePresentEnjoymentPrompt(source: String) {
        guard !isRecording, !isStartingRecording, !isFinishingCapture else { return }
        guard !(meetingRecorderManager?.isRecording ?? false) else { return }
        guard settingsManager.onboardingCompleted else { return }
        guard enjoymentPromptWindowController.shouldPresent(appState: self) else { return }
        enjoymentPromptWindowController.present(appState: self, source: source)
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
                self.analyticsManager.capture("meeting_completion_email_failed", properties: [
                    "meeting_id": payload.meetingId,
                    "latency_ms": max(0, Int(Date().timeIntervalSince(startedAt) * 1000)),
                    "error": String(describing: error)
                ])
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
            settingsManager.selectedModelId = "parakeet-tdt-0.6b-v3"
            modelRegistry.select(id: settingsManager.selectedModelId)
        }

        if ProGating.isProOnlyMeetingBackend(settingsManager.meetingTranscriptionBackend) {
            settingsManager.meetingTranscriptionBackend = .parakeet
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
        settingsWindowController.show(appState: self, selectedTab: selectedTab)
        syncAmbientContextState()
        NotificationCenter.default.post(name: .onboardingCompleted, object: nil)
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
        var descriptor = FetchDescriptor<DictationEntry>(
            predicate: #Predicate { $0.deliveryRecoveryDismissed == false },
            sortBy: [SortDescriptor(\DictationEntry.date, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        pendingDeliveryRecoveryID = dataStore.fetch(descriptor).first?.id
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

    private func presentUnconfirmedDelivery(_ outcome: PasteManager.DeliveryOutcome) {
        notchCoordinator.showNotice(.init(
            title: "Dictation saved",
            detail: outcome.copiedToClipboard
                ? "Paste unconfirmed · \(recoveryPasteKeys()) if needed."
                : "Paste unconfirmed · Open History to copy.",
            icon: "doc.on.clipboard"
        ), timeout: .seconds(6))
        if outcome.copiedToClipboard { showRecoveryPasteHint() }
    }

    private func presentPastedButNotSent(copiedFallback: Bool) {
        playAudioCue(.warning)
        notchCoordinator.showError(
            copiedFallback
                ? "Text was pasted but not sent. \(recoveryPasteKeys()) pastes it again."
                : "Text was pasted but not sent.",
            subtype: .generic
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

    /// A recovery copy the user didn't ask for only borrows the clipboard, so
    /// the hint counts down until their previous clipboard returns.
    /// Shows nothing once the copy is gone (hold expired or user copied),
    /// since ⌘V would no longer paste the dictation.
    private func showRecoveryPasteHint() {
        if let remaining = pasteManager.recoveryClipboardHoldRemaining {
            cursorPasteHint.showClipboardHold(remaining: remaining) { [weak self] in
                self?.pasteManager.recoveryClipboardWasPasted()
            }
        } else if pasteManager.recoveryCopyIsOnClipboard {
            cursorPasteHint.show()
        }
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
        let target = pasteManager.captureDeliveryTarget()
        let outcome = await pasteManager.deliverWithOutcome(
            text: entry?.deliveredText ?? item.text,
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
            presentUnconfirmedDelivery(outcome)
        } else {
            handlePasteFailurePresentation(copiedFallback: outcome.copiedToClipboard)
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

    func deleteFeedItem(_ item: FeedItem) async {
        switch item.kind {
        case .dictation:
            guard let entry = dataStore.dictationEntry(id: item.id) else {
                feedManager.remove(id: item.id)
                refreshPendingDeliveryRecovery()
                return
            }
            let sessionAtStart = authManager.activeSessionID
            await dataStore.delete(entry)
            feedManager.remove(id: item.id)
            refreshPendingDeliveryRecovery()
            workspaceSyncEngine.markExportNeeded()
            if await journalManager.hasJournal(on: item.date) {
                _ = await journalManager.generate(
                    for: item.date,
                    allowCloud: sessionAtStart != nil && authManager.activeSessionID == sessionAtStart,
                    expectedSessionID: sessionAtStart
                )
            }

        case .memo:
            if let memo = memoManager.memo(id: item.id) {
                memoManager.delete(memo)
            } else if let memo = dataStore.memoEntry(id: item.id) {
                await dataStore.delete(memo)
            }
            feedManager.remove(id: item.id)
            workspaceSyncEngine.markExportNeeded()

        default:
            break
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
        default:
            break
        }

        // Update feed UI
        feedManager.updateText(id: item.id, newText: newText)
    }

    // MARK: - Dictation flow

    private func beginStartPreflight(mode: DictationMode) -> UUID {
        // A reserved start owns the next capture: no command follow-up may
        // open the mic under it.
        cancelPendingCommandFollowUp()
        let id = UUID()
        activeStartPreflight = PendingStartPreflight(id: id, mode: mode)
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
    private func cancelStartPreflightIfPending() -> Bool {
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
        earlyMicrophoneWarmTask?.cancel()
        earlyMicrophoneWarmTask = nil
        if !settingsManager.lowLatencyMode, !isRecording, !isStartingRecording {
            audioRecorder.teardownWarmSession()
            onWarmSessionTeardownForTesting?()
        }
        syncHotkeyManagerAfterPreflightAbort()
        // The start paused nothing it keeps: give the hot mic back (a command
        // follow-up the start cancelled would otherwise have resumed it).
        if !isRecording, !isStartingRecording, !isFinishingCapture, !isRetryingDictation,
           !isInCommandMode, commandFollowUpTask == nil, activeStartPreflight == nil {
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
        triggerUptime: TimeInterval?
    ) -> (preflightID: UUID, captureRequestedUptime: TimeInterval)? {
        let captureRequestedUptime = triggerUptime ?? ProcessInfo.processInfo.systemUptime
        Self.log.info("startDictation invoked. isRecording=\(self.isRecording, privacy: .public) isStarting=\(self.isStartingRecording, privacy: .public) isFinishing=\(self.isFinishingCapture, privacy: .public) modelReady=\(self.modelRegistry.activeIsReady, privacy: .public) prep=\(String(describing: self.modelRegistry.preparationState), privacy: .public) hotkeySource=\(self.hotkeyManager.lastTriggerSource, privacy: .public)")
        guard allowsLocalAudioCapture else {
            Self.log.info("startDictation rejected — terminal lifecycle state")
            syncHotkeyManagerForRejectedStart()
            return nil
        }
        if isRetryingDictation {
            Self.log.info("startDictation rejected — retry in flight")
            syncHotkeyManagerForRejectedStart()
            playAudioCue(.error)
            notchCoordinator.showError("Resonant is busy — try again in a sec.", subtype: .generic)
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
                return nil
            } else {
                Self.log.info("startDictation rejected — already in flight")
                playAudioCue(.error)
                notchCoordinator.showError("Resonant is busy — try again in a sec.", subtype: .generic)
                return nil
            }
        }
        // Debounce rapid hold-mode re-triggers that follow an unproductive
        // capture (the fumbled-lock case): without this, each quick re-press
        // produces another too-short/silent capture and the notch flips between
        // the no-speech error and the recording strip.
        if DictationRestartThrottlePolicy.shouldSuppressUnproductiveRestart(
            mode: settingsManager.hotkeyMode,
            millisecondsSinceUnproductiveStop: millisecondsSinceUnproductiveCapture()
        ) {
            Self.log.info("startDictation throttled — within hold restart cooldown after unproductive capture")
            syncHotkeyManagerForRejectedStart()
            return nil
        }
        return (beginStartPreflight(mode: .dictation), captureRequestedUptime)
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
        guard canAdmitCaptureAfterPreflight, let finished = finishStartPreflight(preflightID) else {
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
        if let manager = meetingRecorderManager,
           manager.isRecording || manager.isStartingSession || manager.isFinalizing {
            await abortStartAfterPreflight(preflightID: preflightID)
            playAudioCue(.error)
            notchCoordinator.showError("Meeting is recording. Stop it to dictate.", subtype: .generic)
            return
        }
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
        notchTargetContextRefreshTask?.cancel()
        notchTargetContextRefreshTask = nil
        preloadedHotContextTask?.cancel()
        preloadedHotContextTask = nil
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
        if dictationRecordingOverride == nil {
            pauseMediaForRecordingIfNeeded()
        }
        if let pauseOverride = pauseHotMicForDictationStartOverrideForTesting {
            await pauseOverride()
        } else {
            await pauseHotMicForDictation()
        }
        guard recordingStartOwnership.owns(startAttemptID) else {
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
            guard finishRecordingStartAttempt(startAttemptID) else { return }
            guard isStartingRecording else {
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

            let earlySelectedText = hot.selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !earlySelectedText.isEmpty {
                recordingPreselectedText = earlySelectedText
                recordingPreselectedRange = hot.selectedRange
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

            // Recipient AX is a separately cancellable sibling of the hot
            // preload. It is useful only for dictation and only when context
            // metadata is enabled; memo and privacy-disabled captures never
            // enter the focused-ancestor walk.
            guard currentMode == .dictation,
                  settingsManager.contextMetadataEnabled,
                  let targetFingerprint = hot.targetFingerprint,
                  let recipientTask = extractor.makeActiveRecipientExtractionTask(
                      from: targetApplication,
                      hot: hot
                  ) else {
                return
            }
            let recipientTaskID = UUID()
            activeRecipientContextTask = (recipientTaskID, recipientTask)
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
        effectiveEndUptime: TimeInterval? = nil
    ) async {
        if requestReleaseDuringStartPreflight(mode: .dictation) { return }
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
        dictationLivePreview.end()
        notchCoordinator.recordingLocked = false
        hotkeyManager.syncRecordingState(isActive: false, isLocked: false, isFinishing: true)
        isFinishingCapture = true
        let finalizationRetirement = beginCaptureFinalizationRetirement()
        dictationFinalizationCommitted = false
        onMenuBarRecordingActivityChange?(settingsManager.lowLatencyMode)
        audioRecorder.onLevelUpdate = nil
        clearRecordingAudioFeedback()
        if keepWorkflowVisible {
            notchCoordinator.setState(.processing(progress: 0, stage: "Transcribing…"))
        } else {
            notchCoordinator.setState(.idle)
        }
        defer {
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
                activeRecipientContext: activeRecipientContext,
                fallbackSelectedText: preselected,
                fallbackSelectedRange: preselectedRange,
                latencyLogger: latencyLogger,
                onCaptureStopped: { [weak self] in
                    if !endTiming.deferStopCue {
                        self?.playAudioCue(.stop)
                    }
                    self?.resumeMediaAfterRecording()
                    self?.refreshMeetingDetectionAfterLocalCaptureIfNeeded()
                },
                onModelWaitBegan: { [weak self] in
                    guard let self, keepWorkflowVisible else { return }
                    self.notchCoordinator.setState(
                        .processing(progress: 0.05, stage: "Preparing model…")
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
                if keepWorkflowVisible, case .processing = notchCoordinator.state {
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
                    selectionDeliveryTarget: selectionDeliveryTarget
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
            session?.transition(to: .failed)
            if screenContextBiasSession.end(ifGeneration: screenBiasGeneration) {
                prewarmVocabularyBoostEngine()
            }
            noteUnproductiveCaptureEnded()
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
                    authSessionID: captureAuthSessionID
                )
            } else {
                retryableDictationCapture = nil
            }

            if !DictationCaptureFailurePolicy.shouldPresentCaptureFailure(disposition) {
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
                    effectiveEndUptime: endTiming.effectiveEndUptime
                )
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
                    self?.notchCoordinator.setState(
                        .processing(progress: 0.05, stage: "Preparing model…")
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
                deliveryTarget: deliveryTarget
            )
        } catch is CancellationError {
            _ = activeLatencyLogger?.finish(outcome: "cancelled")
            activeLatencyLogger = nil
            notchCoordinator.setState(.idle)
        } catch {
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
        guard isLiveTranscriptPreviewEnabled(for: mode),
              SystemLoadMonitor.shared.level.allowsLiveTranscriptPreview,
              let buffer = audioRecorder.previewAudioBuffer,
              let adapter = modelRegistry.active as? FluidAudioAdapter,
              adapter.isLoaded,
              let decode = adapter.makePreviewDecoder()
        else { return }
        dictationLivePreview.begin(buffer: buffer, decode: decode)
    }

    func promoteActiveDictationToMemo() async -> Bool {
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

    private func reserveMemoStart() -> UUID? {
        Self.log.info("startMemo invoked. isRecording=\(self.isRecording, privacy: .public) isStarting=\(self.isStartingRecording, privacy: .public) isFinishing=\(self.isFinishingCapture, privacy: .public) hotkeySource=\(self.hotkeyManager.lastTriggerSource, privacy: .public)")
        guard allowsLocalAudioCapture else {
            Self.log.info("startMemo rejected — terminal lifecycle state")
            syncHotkeyManagerForRejectedStart()
            return nil
        }
        if isRecording || isStartingRecording || isFinishingCapture || isRetryingDictation
            || activeStartPreflight != nil {
            Self.log.info("startMemo rejected — already in flight")
            syncHotkeyManagerForRejectedStart()
            playAudioCue(.error)
            notchCoordinator.showError("Resonant is busy — try again in a sec.", subtype: .generic)
            return nil
        }
        return beginStartPreflight(mode: .memo)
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
        guard canAdmitCaptureAfterPreflight, let finished = finishStartPreflight(preflightID) else {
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
        if startRecordingOverride == nil {
            pauseMediaForRecordingIfNeeded()
        }
        if let pauseOverride = pauseHotMicForMemoStartOverrideForTesting {
            await pauseOverride()
        } else {
            await pauseHotMicForDictation()
        }
        guard recordingStartOwnership.owns(startAttemptID) else {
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
            guard finishRecordingStartAttempt(startAttemptID) else { return }
            guard isStartingRecording else {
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
            audioRecorder.onLevelUpdate = nil
            recordingStartedAt = nil
            recordingTargetApplication = nil
            currentCaptureUsesPersistentPresentation = false
            notchCoordinator.recordingLocked = false
            clearRecordingAudioFeedback()
            hotkeyManager.syncRecordingState(isActive: false, isLocked: false)
            preloadedHotContextTask?.cancel()
            preloadedHotContextTask = nil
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
        if requestReleaseDuringStartPreflight(mode: .memo) { return }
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
        dictationSession = nil
        activeDictationID = nil
        activeDictationAuthSessionID = nil
        dictationLivePreview.end()
        notchCoordinator.recordingLocked = false
        hotkeyManager.syncRecordingState(isActive: false, isLocked: false, isFinishing: true)
        isFinishingCapture = true
        let finalizationRetirement = beginCaptureFinalizationRetirement()
        memoFinalizationCommitted = false
        onMenuBarRecordingActivityChange?(settingsManager.lowLatencyMode)
        audioRecorder.onLevelUpdate = nil
        clearRecordingAudioFeedback()
        if keepWorkflowVisible {
            notchCoordinator.setState(.processing(progress: 0, stage: "Saving memo…"))
        } else {
            notchCoordinator.setState(.idle)
        }
        defer {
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
            cancelActiveRecipientExtraction()
            notchTargetContextRefreshTask?.cancel()
            notchTargetContextRefreshTask = nil
            await recordUnsupportedVocabularyBoostAdapterAttemptIfNeeded()
            let result = try await dictationManager.stopAndTranscribe(
                targetApplication: recordingTargetApplication,
                preloadedHotContext: preloadHandle,
                extractColdContext: false,
                onCaptureStopped: { [weak self] in
                    self?.playAudioCue(.stop)
                    self?.resumeMediaAfterRecording()
                    self?.refreshMeetingDetectionAfterLocalCaptureIfNeeded()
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
        guard currentMode == .memo, !Task.isCancelled else {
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
            || commandRouter.isProcessing
            || isCommandPresentationVisible

        commandRouter.cancelCurrentCommand()
        cancelPendingCommandFollowUp()

        activeCommandID = nil

        if isRecording || isStartingRecording || isFinishingCapture {
            await cancelRecording(reason: reason)
            return
        }

        if cancelledPreflight, !hadCommandInteraction {
            hotkeyManager.syncRecordingState(isActive: false, isLocked: false)
            return
        }

        guard hadCommandInteraction else { return }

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
        commandRouter.cancelCurrentCommand()
        cancelPendingCommandFollowUp()
        guard isRecording || isStartingRecording || isFinishingCapture else { return }
        let cancelledSession = dictationSession
        cancelledSession?.transition(to: .cancelled)
        // Raise the barrier before the first await. An original stop/finalizer
        // coroutine can otherwise resume, lower `isFinishingCapture`, and admit
        // a new generation while this cancellation is still clearing state.
        let cancellationQuiescenceID = UUID()
        captureCancellationQuiescenceID = cancellationQuiescenceID
        let pendingFinalizationRetirement = activeCaptureFinalizationRetirement
        disarmStartingRecordingWatchdog()
        let wasRecording = isRecording
        let cancelledMode = currentMode
        isRecording = false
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
        isStartingRecording = true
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

    private func disarmStartingRecordingWatchdog() {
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
        startingAuthSessionID: UUID?
    ) async {
        await handleResult(
            result,
            mode: .dictation,
            keepWorkflowVisible: keepWorkflowVisible,
            captureRecoveryID: captureRecoveryID,
            shouldPersistAudio: shouldPersistAudio,
            startingAuthSessionID: startingAuthSessionID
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
        selectionDeliveryTarget: PasteManager.DeliveryTarget? = nil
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
            if authSessionSuperseded(), keepWorkflowVisible, case .processing = notchCoordinator.state {
                notchCoordinator.setState(.idle)
            }
        }
        /// Drops the result before anything was persisted or delivered.
        func dropResult() async {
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
            expectedSessionID: startingAuthSessionID
        )
        activeLatencyLogger?.mark("resolveEnd")
        guard resultIsStillCurrent() else {
            await dropResult()
            return
        }
        guard let resolvedResolution = resolvedTextCandidate else {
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

        let shouldPaste = settingsManager.autoPasteEnabled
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
        let finalText = EmailSignatureSupport.removingDuplicateClosingIfNeeded(
            from: linkedText,
            appName: destinationAppName,
            bundleId: destinationBundleID,
            windowTitle: destinationWindowTitle,
            browserURL: destinationURL,
            existingFieldContent: originalFieldContent
        )
        guard !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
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
        let deliveryOutcome = await pasteManager.deliverWithOutcome(
            text: deliveryText,
            copyToClipboard: shouldCopy,
            autoPaste: shouldPaste,
            autoSend: shouldSend,
            captureReceipt: shouldPaste && !shouldSend,
            targetApplication: targetApplication,
            windowTitle: destinationWindowTitle,
            browserURL: destinationURL,
            selectedRange: isSelectionTransform ? result.selectedRange : nil,
            deliveryMode: settingsManager.pasteDeliveryMode,
            deliveryTarget: destination,
            // The text is on screen from here; what follows inside the
            // delivery is verification, clipboard handling and auto-send.
            onDispatch: { deliveryLatencyLogger?.mark("pasteDispatched") }
        )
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
            presentUnconfirmedDelivery(deliveryOutcome)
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
                    cursorPasteHint.showConfirmation(
                        isSelectionTransform ? "Selection edited" : (shouldSend ? "Sent" : "Pasted")
                    )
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
                presentPastedButNotSent(copiedFallback: copiedFallback)
            } else {
                handlePasteFailurePresentation(copiedFallback: copiedFallback)
            }
        }

        maybePresentEnjoymentPrompt(source: "dictation_completed")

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

    func clearWorkspace() async {
        guard !isClearingWorkspace else { return }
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
            return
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
            return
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
            return
        }

        guard await dataStore.clearWorkspaceData() else {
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
            return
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
        dictionaryStore.clearWorkspaceData()
        await memoManager.clearWorkspaceData()
        feedManager.clearWorkspaceData()
        pendingDeliveryRecoveryID = nil
        journalManager.clearWorkspaceData()
        await archiveWriter.clearWorkspaceData()
        await activityStreamWriter.clearWorkspaceData()
        statsTracker.clearWorkspaceData()
        streakTracker.clearWorkspaceData()
        try? MeetingVoiceProfileStore().deleteEnrollment()
        try? MeetingVoiceprintVault().deleteAll()
        MeetingRecorderManager.sweepOrphanedMeetingAudioDirectory(excludingActiveSessionID: nil)

        selectedMemoID = nil
        selectedFeedItemID = nil
        selectedJournalReviewDate = nil

        await workspaceSyncEngine.finishWorkspaceClear()
        await resumeRuntimeAfterWorkspaceClear(
            shouldRestartHotMic: shouldRestartHotMic,
            abortWorkspaceBoundary: false,
            rebuildAmbientMirror: false
        )

        if recoveryFilesCleared, recoveryMarkerCleared, pendingDiscardsCleared {
            notchCoordinator.showDone("Workspace cleared")
        } else {
            notchCoordinator.showError(
                "Workspace data was cleared, but one recording could not be removed. Resonant will retry on restart.",
                subtype: .generic
            )
        }
    }

    private func resumeRuntimeAfterWorkspaceClear(
        shouldRestartHotMic: Bool,
        abortWorkspaceBoundary: Bool,
        rebuildAmbientMirror: Bool
    ) async {
        activityStreamWriter.resumeAfterWorkspaceClear()
        dictionaryStore.resumeAfterWorkspaceClear()
        personalizationMemoryStore.resumeAfterWorkspaceClear()
        await deliveryPersonalizationRouter.resumeAfterWorkspaceClear()
        personalizationOutcomeSetupCoordinator.resumeAfterWorkspaceClear()

        if abortWorkspaceBoundary {
            await workspaceSyncEngine.abortWorkspaceClear()
        }
        if rebuildAmbientMirror {
            await activityStreamWriter.bootstrapAmbientFiles(using: dataStore)
        }
        meetingRecorderManager?.finishWorkspaceClear()
        isClearingWorkspace = false

        // Sleep/wake owns restoration while asleep, and shutdown is terminal.
        // Internal stores still leave their clear boundary above, but no audio
        // or background producer is resurrected here in either state.
        guard allowsRuntimeServiceRestoration else { return }

        await workspaceSyncEngine.start()
        guard allowsRuntimeServiceRestoration else { return }
        rewarmIfLowLatency()
        syncAmbientContextState()
        syncMeetingDetectionState()
        if shouldRestartHotMic, settingsManager.hotMicEnabled {
            await startHotMic()
        }
    }

    private func quiesceCaptureForWorkspaceClear() async {
        // A start still in its check never opens the mic, and launch recovery
        // stops at its next step (cancelled first, so a start waiting on it
        // wakes at once).
        _ = cancelStartPreflightIfPending()
        cancelPendingCommandFollowUp()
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

    func uploadWorkspaceToCloud(enableBackgroundSync: Bool = true) async {
        guard AppFeatureVisibility.cloudSync else {
            settingsManager.workspaceCloudUploadEnabled = false
            workspaceCloudUploadState = .idle(lastSyncedAt: Defaults[.workspaceCloudTextLastSyncedAt])
            return
        }
        guard subscriptionAccess.snapshot.hasUnlimitedAccess else {
            workspaceCloudUploadState = .failed("Workspace cloud sync requires Pro or an active trial.")
            return
        }
        await workspaceSyncEngine.uploadWorkspaceTextToCloud(enableBackgroundSync: enableBackgroundSync)
    }

    func deleteWorkspaceCloudData() async {
        let wasCloudUploadEnabled = settingsManager.workspaceCloudUploadEnabled
        settingsManager.workspaceCloudUploadEnabled = false
        workspaceCloudUploadState = .deleting
        let result = await convexClient.deleteWorkspaceCloudData()
        switch result {
        case .success(let deleted):
            Defaults[.workspaceCloudTextLastSyncedAt] = nil
            workspaceCloudUploadState = .deleted(
                deletedCount: deleted.dictations + deleted.memos + deleted.meetings,
                deletedAt: Date()
            )
        case .failure(let error):
            settingsManager.workspaceCloudUploadEnabled = wasCloudUploadEnabled
            workspaceCloudUploadState = .failed(error.localizedDescription)
        }
    }

    // MARK: - Audio level

    private func handleAudioLevel(_ level: Float) {
        guard isRecording || isStartingRecording else { return }
        updateRecordingAudioFeedback(level: level)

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
        let preferredInputDeviceUID = preferredInputDevice.id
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

            do {
                _ = try await dictationManager.startRecording(
                    selectedInputDeviceUID: preferredInputDeviceUID,
                    outputURL: recordingURL,
                    recordingRetention: recordingRetention
                )
                try await requireCurrentRecordingStartAttempt(
                    startAttemptID,
                    recordingURL: recordingURL,
                    cancelStartedCapture: true
                )
                capturedInputDeviceUID = preferredInputDeviceUID
                recordActiveInput(
                    deviceName: preferredInputDevice.name,
                    routingMessage: preservedRoutingMessage,
                    usesFallback: preservedUsesFallback,
                    unavailableDeviceName: preservedUnavailableName
                )
            } catch let error as AudioRecorderError
                where shouldFallbackToAnotherMicrophone(after: error) {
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
                guard let fallback = audioInputDeviceManager.candidates(
                    using: settingsManager, excluding: [preferredInputDeviceUID]
                ).first else { throw error }
                _ = try await dictationManager.startRecording(
                    selectedInputDeviceUID: fallback.id,
                    outputURL: recordingURL,
                    recordingRetention: recordingRetention
                )
                try await requireCurrentRecordingStartAttempt(
                    startAttemptID,
                    recordingURL: recordingURL,
                    cancelStartedCapture: true
                )
                capturedInputDeviceUID = fallback.id
                let fallbackDeviceName = fallback.name
                let selectedDeviceName = preferredInputDevice.name
                recordActiveInput(
                    deviceName: fallbackDeviceName,
                    routingMessage: microphoneFallbackRoutingMessage(
                        unavailableDeviceName: selectedDeviceName,
                        fallbackDeviceName: fallbackDeviceName
                    ),
                    usesFallback: true,
                    unavailableDeviceName: preferredInputDevice.name
                )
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

    private func shouldFallbackToAnotherMicrophone(after error: AudioRecorderError) -> Bool {
        switch error {
        case .startFailed, .noInputDevice:
            return true
        case .microphonePermissionDenied, .finishFailed:
            return false
        }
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
                // A row-less retry still evicts a feed item loaded earlier.
                if rowDeleted {
                    feedManager.remove(id: pendingEntryID)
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
            return .generic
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
        let fallbackPrefix = inputFallbackPrefix()
        guard let diag = dictationManager.lastSilenceDiagnostics else {
            if let fallbackPrefix {
                return fallbackPrefix
            }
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
            return prefixed(fallbackPrefix, dropout)
        }
        if diag.peakDb.isFinite, diag.peakDb < -50 {
            let level = peak.map { " (peak \($0) dB)" } ?? ""
            return prefixed(fallbackPrefix, "\(micLabel) isn't picking up sound\(level). Check it's not muted, still connected, or that the right input is selected.")
        }
        // A loud/clipping capture must take priority over the segment-count branch:
        // continuous shouting collapses the energy gate to zero segments, which would
        // otherwise misroute it into "speak closer" — the exact opposite of the fix.
        if let clipping = clippingGuidanceMessage(diag, micLabel: micLabel, peak: peak) {
            return prefixed(fallbackPrefix, clipping)
        }
        // A genuinely loud, constant background (AC/fan) raises the noise floor and
        // buries normal speech: zero segments not because the user was quiet but
        // because their voice never clears the noise. Point at the environment.
        if let noise = backgroundNoiseGuidanceMessage(diag, micLabel: micLabel) {
            return prefixed(fallbackPrefix, noise)
        }
        if diag.speechSegmentCount == 0 {
            if let peak {
                return prefixed(fallbackPrefix, "Recorded audio at \(peak) dB from \(micLabel), but the recognizer didn't produce any text. Try speaking a bit more clearly, or check that the right input is selected.")
            }
            return prefixed(fallbackPrefix, "Recorded audio from \(micLabel), but the recognizer didn't produce any text. Try speaking a bit more clearly, or check that the right input is selected.")
        }
        if diag.voicedDurationSeconds < 0.45 {
            return prefixed(fallbackPrefix, "Speech too brief (\(String(format: "%.2f", diag.voicedDurationSeconds))s) from \(micLabel).")
        }
        if let fallbackPrefix {
            return fallbackPrefix
        }
        if let micName {
            return "No speech recognized from \(micName)."
        }
        return "No speech recognized in the recording."
    }

    private func speechDetectedButNoTextMessage() -> String {
        let micLabel = activeMicrophoneName() ?? "microphone"
        let fallbackPrefix = inputFallbackPrefix()
        guard let diag = dictationManager.lastSilenceDiagnostics else {
            return prefixed(fallbackPrefix, "Speech was detected from \(micLabel), but no text was produced.")
        }
        if let dropout = captureDropoutGuidanceMessage(micLabel: micLabel) {
            return prefixed(fallbackPrefix, dropout)
        }
        if let clipping = clippingGuidanceMessage(diag, micLabel: micLabel, peak: roundedFiniteInt(diag.peakDb)) {
            return prefixed(fallbackPrefix, clipping)
        }
        if let noise = backgroundNoiseGuidanceMessage(diag, micLabel: micLabel) {
            return prefixed(fallbackPrefix, noise)
        }
        let voiced = String(format: "%.1f", diag.voicedDurationSeconds)
        return prefixed(fallbackPrefix, "Speech was detected from \(micLabel) (\(voiced)s), but no text was produced.")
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

    /// Leads a failure message with the mic-fallback explanation when capture has
    /// dropped to the built-in mic, so the user understands why the error names a
    /// different microphone than the one they selected.
    private func prefixed(_ prefix: String?, _ message: String) -> String {
        guard let prefix else { return message }
        return "\(prefix) \(message)"
    }

    /// A short sentence naming the unavailable selection, shown when capture has
    /// fallen back to the built-in mic. nil when no fallback is active.
    private func inputFallbackPrefix() -> String? {
        guard inputRoutingUsesFallback else { return nil }
        let name = fallbackUnavailableDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let name, !name.isEmpty {
            return "Your selected microphone (\"\(name)\") isn't available."
        }
        return "Your selected microphone isn't available."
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
        effectiveEndUptime: TimeInterval? = nil
    ) -> Bool {
        if case AudioRecorderError.finishFailed = error { return false }
        if effectiveEndUptime != nil,
           let pressDurationMs,
           pressDurationMs <= Int((HotkeyManager.doubleTapMaxHoldDuration * 1000).rounded()) {
            return true
        }
        if case DictationError.speechDetectedButNoText = error { return false }
        guard let capturedDurationMs, capturedDurationMs < 700 else { return false }
        guard let peakDb, peakDb < -45 else { return false }
        return true
    }

    private func softAudioFailurePresentation(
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

    private func resolveDeliveredText(
        for result: TranscriptionResult,
        keepWorkflowVisible: Bool,
        expectedSessionID: UUID? = nil
    ) async -> DeliveredTextResolution? {
        // The capture's account (`expectedSessionID`) owns any cloud work.
        // Gone already: stop quietly. Recorded signed out (or by another
        // account): never use whoever is signed in now.
        func captureSuperseded() -> Bool {
            Self.isAuthSessionSuperseded(startingSessionID: expectedSessionID, currentSessionID: authManager.activeSessionID)
        }
        guard !captureSuperseded() else { return nil }
        let transcript = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedText = result.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let emailMode = CloudProcessingSupport.emailDictationMode(
            transcript: transcript,
            focusedFieldContent: result.focusedFieldContent,
            appName: result.targetApp,
            bundleId: result.targetBundleId,
            windowTitle: result.windowTitle,
            browserURL: result.browserURL,
            fallbackSenderName: settingsManager.resolvedEmailSignoffName
        )

        // Selection transform branch — highlighted text plus speech. The cloud
        // model decides with the selection in view whether the speech edits it
        // or replaces it; a local keyword match only hints "likely edit".
        guard settingsManager.selectionTransformEnabled,
              !selectedText.isEmpty,
              !transcript.isEmpty
        else {
            return await cloudCleanupOrOriginal(
                transcript: transcript,
                result: result,
                keepWorkflowVisible: keepWorkflowVisible,
                emailMode: emailMode,
                expectedSessionID: expectedSessionID
            )
        }

        let intentDecision = CloudProcessingSupport.selectionIntent(
            transcript: transcript,
            selectedText: selectedText
        )
        analyticsManager.capture("selection_intent_decided", properties: [
            "decision": intentDecision.analyticsValue,
            "reason": intentDecision.reason,
            "command_length": transcript.count,
            "selected_length": selectedText.count
        ])
        let intentMode: SelectionTransformIntentMode
        switch intentDecision {
        case .replace:
            return await cloudCleanupOrOriginal(
                transcript: transcript,
                result: result,
                keepWorkflowVisible: keepWorkflowVisible,
                emailMode: emailMode,
                expectedSessionID: expectedSessionID
            )
        case .edit:
            intentMode = .likelyEdit
        case .ask:
            intentMode = .uncertain
        }

        // Someone is signed in who did not record this capture: no cloud
        // transform, and no upgrade prompt or error on their behalf.
        if authManager.isLoggedIn, !Self.allowsCloudProcessingForCapture(
            captureSessionID: expectedSessionID,
            currentSessionID: authManager.activeSessionID,
            isLoggedIn: true
        ) {
            return await cloudCleanupOrOriginal(
                transcript: transcript,
                result: result,
                keepWorkflowVisible: keepWorkflowVisible,
                emailMode: emailMode,
                expectedSessionID: expectedSessionID
            )
        }

        let premiumDecision = premiumFeatureDecision(for: .selectionTransform)
        switch premiumDecision {
        case .blocked(let reason):
            // An open phrasing may be plain dictation, so it is not worth an
            // upgrade prompt or an error. Type it as before.
            guard intentMode == .likelyEdit else {
                return await cloudCleanupOrOriginal(
                    transcript: transcript,
                    result: result,
                    keepWorkflowVisible: keepWorkflowVisible,
                    emailMode: emailMode,
                    expectedSessionID: expectedSessionID
                )
            }
            if case .dailyLimitReached = reason {
                _ = presentPremiumUpgrade(
                    for: .selectionTransform,
                    source: "selection_transform_blocked",
                    reason: reason
                )
            }
            return abortSelectionTransform(
                message: selectionTransformBlockedMessage(for: reason),
                analyticsReason: "blocked_\(reason.analyticsValue)",
                transcript: transcript
            )
        case .unlimited, .freeUseAvailable:
            break
        }

        // A capture recorded signed out never goes to the cloud of an
        // account signed in since: type it with local processing only.
        guard Self.allowsCloudProcessingForCapture(
            captureSessionID: expectedSessionID,
            currentSessionID: authManager.activeSessionID,
            isLoggedIn: authManager.isLoggedIn
        ) else {
            return await cloudCleanupOrOriginal(
                transcript: transcript,
                result: result,
                keepWorkflowVisible: keepWorkflowVisible,
                emailMode: emailMode,
                expectedSessionID: expectedSessionID
            )
        }

        if authManager.isLoggedIn && !subscriptionAccess.snapshot.hasUnlimitedAccess {
            await convexClient.syncStatus()
            guard !Task.isCancelled else { return nil }
            guard !captureSuperseded() else { return nil }
            refreshPremiumFeatureAccess()
        }

        let transformRouting = CloudProcessingSupport.selectionTransformRouting(
            command: transcript,
            selectedText: selectedText
        )
        var detailedEditProgressTask: Task<Void, Never>?
        defer {
            detailedEditProgressTask?.cancel()
        }

        if keepWorkflowVisible {
            notchCoordinator.setState(.processing(
                progress: 0.55,
                stage: intentMode == .uncertain
                    ? "Reading your selection..."
                    : CloudProcessingSupport.selectionTransformStage(
                        command: transcript,
                        route: transformRouting.route
                    )
            ))

            if transformRouting.route == .advanced {
                detailedEditProgressTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(4))
                    guard !Task.isCancelled else { return }
                    self?.notchCoordinator.setState(.processing(
                        progress: 0.72,
                        stage: "Still refining selection..."
                    ))
                }
            }
        }

        let transformStartedAt = Date()
        activeLatencyLogger?.mark("transformStart")
        let transformResult = await convexClient.transformSelection(
            command: transcript,
            selectedText: selectedText,
            windowTitle: result.windowTitle,
            appName: result.targetApp,
            bundleId: result.targetBundleId,
            browserURL: result.browserURL,
            dictionaryTerms: dictionaryStore.cloudDictionaryTerms(),
            recentTexts: recentCloudContextTexts(),
            allowFreeUsage: premiumDecision.consumesDailyUseOnSuccess,
            routing: transformRouting,
            intentMode: intentMode,
            expectedSessionID: expectedSessionID
        )
        activeLatencyLogger?.mark("transformEnd")
        guard !Task.isCancelled else { return nil }
        // Its account left during the transform: no clipboard, error or notice.
        guard !captureSuperseded() else { return nil }

        switch transformResult {
        case .success(.replace):
            analyticsManager.capture("selection_intent_resolved", properties: [
                "outcome": "replace",
                "duration_ms": max(0, Int(Date().timeIntervalSince(transformStartedAt) * 1000))
            ])
            return await cloudCleanupOrOriginal(
                transcript: transcript,
                result: result,
                keepWorkflowVisible: keepWorkflowVisible,
                emailMode: emailMode,
                expectedSessionID: expectedSessionID
            )

        case .success(.unclear):
            analyticsManager.capture("selection_intent_resolved", properties: [
                "outcome": "unclear",
                "duration_ms": max(0, Int(Date().timeIntervalSince(transformStartedAt) * 1000))
            ])
            return keepSelectionForUnclearIntent(transcript: transcript)

        case .success(.edited(let text)):
            let transformed = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
            guard !transformed.isEmpty else {
                return abortSelectionTransform(
                    message: "Selection transform returned empty text. Try rephrasing your instruction.",
                    analyticsReason: "empty_output",
                    transcript: transcript
                )
            }
            analyticsManager.capture("selection_transform_used", properties: [
                "command_length": transcript.count,
                "duration_ms": max(0, Int(Date().timeIntervalSince(transformStartedAt) * 1000)),
                "selected_length": selectedText.count,
                "route": transformRouting.route.rawValue,
                "route_reason": transformRouting.reason,
                "intent_mode": intentMode.rawValue,
                "intent_reason": intentDecision.reason
            ])
            if premiumDecision.consumesDailyUseOnSuccess {
                recordSuccessfulPremiumFeatureUse(feature: .selectionTransform, source: "selection_transform")
            }
            return DeliveredTextResolution(
                text: transformed,
                selectionTransformUsed: true,
                cleanup: .notApplicable,
                transform: DictationQualityTrace.Transform(
                    status: .succeeded,
                    attempted: true,
                    succeeded: true,
                    failureReason: nil,
                    clientDurationMs: max(0, Int(Date().timeIntervalSince(transformStartedAt) * 1000))
                )
            )

        case .failure(.sessionSuperseded):
            // The account changed mid-transform: nothing to report or paste.
            return nil
        case .failure(let failure):
            analyticsManager.capture("selection_transform_failed", properties: [
                "reason": String(describing: failure),
                "command_length": transcript.count,
                "duration_ms": max(0, Int(Date().timeIntervalSince(transformStartedAt) * 1000)),
                "selected_length": selectedText.count,
                "route": transformRouting.route.rawValue,
                "route_reason": transformRouting.reason,
                "intent_mode": intentMode.rawValue
            ])
            // Without an answer about intent, an open phrasing is typed as
            // before. A rejected or truncated edit means the model did read it
            // as an instruction, so the selection stays untouched.
            if intentMode == .uncertain {
                if case .outputRejected = failure {} else {
                    return await cloudCleanupOrOriginal(
                        transcript: transcript,
                        result: result,
                        keepWorkflowVisible: keepWorkflowVisible,
                        emailMode: emailMode,
                        expectedSessionID: expectedSessionID
                    )
                }
            }
            return abortSelectionTransform(
                message: selectionTransformFailureMessage(for: failure),
                analyticsReason: "failed_\(String(describing: failure))",
                transcript: transcript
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
    /// would replace the selection, so leave the document alone and keep the
    /// words one paste away.
    private func keepSelectionForUnclearIntent(transcript: String) -> DeliveredTextResolution? {
        guard !Task.isCancelled else { return nil }
        let copied = pasteManager.copy(text: transcript)
        notchCoordinator.showNotice(
            NotchOverlayState.Notice(
                title: "Not sure that was an edit",
                detail: copied ? "Selection kept. Words copied — ⌘V to paste." : "Selection kept.",
                icon: "text.cursor"
            ),
            timeout: .seconds(5)
        )
        return nil
    }

    private func selectionTransformBlockedMessage(for reason: PremiumFeatureBlockReason) -> String {
        switch reason {
        case .signInRequired:
            if AppRuntime.appEnvironment == .development {
                return "Dev sign-in needed. Sign in again in Settings."
            }
            return "Sign in to transform selected text."
        case .dailyLimitReached:
            return subscriptionAccess.snapshot.premiumFeatureBlockedMessage(for: reason)
        }
    }

    private func selectionTransformFailureMessage(for failure: TransformFailure) -> String {
        switch failure {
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

    private func handlePasteFailurePresentation(copiedFallback: Bool) {
        if pasteManager.lastDeliveryFailure == .partialDelivery {
            notchCoordinator.showNotice(.init(
                title: "Dictation saved",
                detail: copiedFallback
                    ? "Part may already be pasted. Check before pasting the clipboard copy."
                    : "Part may already be pasted. Full text is in History.",
                icon: "doc.on.clipboard"
            ), timeout: .seconds(8))
            return
        }
        switch DictationDeliveryFailurePolicy.presentation(
            copiedFallback: copiedFallback,
            recoverableIssueNoticesEnabled: settingsManager.recoverableDictationIssueNoticesEnabled
        ) {
        case .copiedFallbackNotice:
            notchCoordinator.showNotice(
                NotchOverlayState.Notice(
                    title: pasteManager.recoveryClipboardHoldRemaining == nil ? "Copied to clipboard" : "Dictation saved",
                    detail: "Press \(recoveryPasteKeys()) to paste.",
                    icon: "doc.on.clipboard"
                ),
                timeout: .seconds(6)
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

    private func copiedFallbackPasteFailureMessage() -> String {
        let recovery = pasteManager.recoveryClipboardHoldRemaining == nil
            ? "Copied to clipboard — ⌘V to paste"
            : "Dictation saved — \(recoveryPasteKeys()) to paste"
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
            return "Secure Keyboard Entry is active. Close password prompts or terminal sessions, then try again."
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
        expectedSessionID: UUID? = nil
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
        if keepWorkflowVisible {
            pipeline.onStage = { [weak self] progress, stage in
                self?.notchCoordinator.setState(.processing(progress: progress, stage: stage))
            }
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
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
