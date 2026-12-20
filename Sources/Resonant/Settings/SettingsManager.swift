import Foundation
import Defaults
import LaunchAtLogin
import Security
import os

// MARK: - Keys

extension Defaults.Keys {
    private static let passwordManagerBundleIds = [
        "com.agilebits.onepassword7",
        "com.1password.1password",
        "com.lastpass.LastPass",
        "com.bitwarden.desktop",
    ]

    // Onboarding
    static let onboardingCompleted   = Key<Bool>("onboardingCompleted", default: false, suite: AppDefaults.suite)
    /// Durable marker used to distinguish a genuine first onboarding session
    /// from a welcome-step resume after the window was closed.
    static let onboardingHasStarted  = Key<Bool>("onboardingHasStarted", default: false, suite: AppDefaults.suite)
    /// Last onboarding step the user reached (analytics key), so closing the
    /// window resumes instead of restarting. Cleared on completion.
    static let onboardingResumeStep  = Key<String>("onboardingResumeStep", default: "", suite: AppDefaults.suite)

    // Hotkey
    static let hotkeyTrigger         = Key<String>("hotkeyTrigger", default: HotkeyTrigger.fn.rawValue, suite: AppDefaults.suite)
    static let hotkeyAlternateTriggers = Key<[String]>("hotkeyAlternateTriggers", default: [], suite: AppDefaults.suite)
    static let hotkeyMode            = Key<String>("hotkeyMode",    default: HotkeyMode.hold.rawValue, suite: AppDefaults.suite)
    static let hotkeyHoldLockEnabled = Key<Bool>("hotkeyHoldLockEnabled", default: true, suite: AppDefaults.suite)
    static let hotkeyDoubleTapLockEnabled = Key<Bool>("hotkeyDoubleTapLockEnabled", default: false, suite: AppDefaults.suite)

    // Model
    static let selectedModelId       = Key<String>("selectedModelId", default: "cohere-transcribe-2-nano-q8", suite: AppDefaults.suite)
    static let transcriptionLanguage = Key<String>("transcriptionLanguage", default: "auto", suite: AppDefaults.suite)
    static let primedLanguages       = Key<[String]>("primedLanguages", default: [], suite: AppDefaults.suite)

    // Text processing
    static let removeFillersEnabled            = Key<Bool>("removeFillersEnabled",            default: true, suite: AppDefaults.suite)
    static let removeFalseStartsEnabled        = Key<Bool>("removeFalseStartsEnabled",        default: true, suite: AppDefaults.suite)
    static let localDisfluencyClassifierEnabled = Key<Bool>("localDisfluencyClassifierEnabled", default: true, suite: AppDefaults.suite)
    static let itnEnabled                = Key<Bool>("itnEnabled",                default: true, suite: AppDefaults.suite)
    static let vocabularyBoostEnabled    = Key<Bool>("vocabularyBoostEnabled",    default: true, suite: AppDefaults.suite)
    static let dictationFinishingMode = Key<String>("dictationFinishingMode", default: DictationFinishingMode.balanced.rawValue, suite: AppDefaults.suite)
    static let liveTranscriptPreviewEnabled = Key<Bool>("liveTranscriptPreviewEnabled", default: true, suite: AppDefaults.suite)
    static let liveFieldStreamingEnabled = Key<Bool>("liveFieldStreamingEnabled", default: false, suite: AppDefaults.suite)
    static let memoLiveTranscriptPreviewEnabled = Key<Bool>("memoLiveTranscriptPreviewEnabled", default: true, suite: AppDefaults.suite)
    static let autoPunctuationEnabled    = Key<Bool>("autoPunctuationEnabled",    default: true, suite: AppDefaults.suite)
    static let bulletPointsEnabled       = Key<Bool>("bulletPointsEnabled",       default: false, suite: AppDefaults.suite)
    static let cloudProcessingEnabled    = Key<Bool>("cloudProcessingEnabled",    default: false, suite: AppDefaults.suite)
    static let polishLevelChat           = Key<String>("polishLevelChat",         default: DictationPolishLevel.clean.rawValue, suite: AppDefaults.suite)
    static let polishLevelEmail          = Key<String>("polishLevelEmail",        default: DictationPolishLevel.clean.rawValue, suite: AppDefaults.suite)
    static let polishLevelOther          = Key<String>("polishLevelOther",        default: DictationPolishLevel.clean.rawValue, suite: AppDefaults.suite)
    static let selectionTransformEnabled = Key<Bool>("selectionTransformEnabled", default: true, suite: AppDefaults.suite)
    static let journalSummarizationEnabled = Key<Bool>("journalSummarizationEnabled", default: true, suite: AppDefaults.suite)
    static let meetingSummarizationEnabled = Key<Bool>("meetingSummarizationEnabled", default: true, suite: AppDefaults.suite)
    static let meetingSummaryStyle         = Key<String>("meetingSummaryStyle",       default: MeetingSummaryStyle.detailedNotes.rawValue, suite: AppDefaults.suite)
    static let localAIRefinementEnabled    = Key<Bool>("localAIRefinementEnabled",    default: false, suite: AppDefaults.suite)
    static let localAIProviderPreset       = Key<String>("localAIProviderPreset",     default: "ollama", suite: AppDefaults.suite)
    static let localAIEndpointURL          = Key<String>("localAIEndpointURL",        default: "http://127.0.0.1:11434/v1", suite: AppDefaults.suite)
    static let legacyLocalAIKeyOrigin         = Key<String?>("legacyLocalAIKeyOrigin",         default: nil,   suite: AppDefaults.suite)
    static let legacyLocalAIKeyOriginCaptured = Key<Bool>("legacyLocalAIKeyOriginCaptured",    default: false, suite: AppDefaults.suite)
    static let localAIModelName            = Key<String>("localAIModelName",          default: "llama3.2", suite: AppDefaults.suite)
    static let aiProcessingMode          = Key<String>("aiProcessingMode",          default: "auto", suite: AppDefaults.suite)
    static let aiDictationCleanupEnabled = Key<Bool>("aiDictationCleanupEnabled",   default: true, suite: AppDefaults.suite)
    static let memoryAIExtractionEnabled = Key<Bool>("memoryAIExtractionEnabled",   default: false, suite: AppDefaults.suite)
    static let aiUseCLIInAuto            = Key<Bool>("aiUseCLIInAuto",              default: true, suite: AppDefaults.suite)
    static let aiBYOKProvider            = Key<String>("aiBYOKProvider",            default: "anthropic", suite: AppDefaults.suite)
    static let aiBYOKModel               = Key<String>("aiBYOKModel",               default: "", suite: AppDefaults.suite)
    static let aiBYOKBaseURL             = Key<String>("aiBYOKBaseURL",             default: "", suite: AppDefaults.suite)
    static let aiPreferredCLI            = Key<String>("aiPreferredCLI",            default: "auto", suite: AppDefaults.suite)
    static let peopleGravatarLookupEnabled = Key<Bool>("peopleGravatarLookupEnabled", default: false, suite: AppDefaults.suite)

    // Output
    static let autoPasteEnabled          = Key<Bool>("autoPasteEnabled",          default: true, suite: AppDefaults.suite)
    static let copyToClipboardEnabled    = Key<Bool>("copyToClipboardEnabled",    default: false, suite: AppDefaults.suite)
    static let autoSendEnabled           = Key<Bool>("autoSendEnabled",           default: false, suite: AppDefaults.suite)
    static let pasteDeliveryMode         = Key<String>("pasteDeliveryMode",       default: PasteDeliveryMode.automatic.rawValue, suite: AppDefaults.suite)
    static let emailSignatureEnabled     = Key<Bool>("emailSignatureEnabled",     default: true, suite: AppDefaults.suite)
    static let emailSignoffName          = Key<String?>("emailSignoffName",       default: nil, suite: AppDefaults.suite)

    // Appearance
    static let soundsEnabled             = Key<Bool>("soundsEnabled",             default: true, suite: AppDefaults.suite)
    static let soundsVolume              = Key<Double>("soundsVolume",            default: 0.6, suite: AppDefaults.suite)
    static let overlayMode               = Key<String>("overlayMode",             default: "notch", suite: AppDefaults.suite)
    static let notchIdleVisible          = Key<Bool>("notchIdleVisible",          default: true, suite: AppDefaults.suite)
    static let notchHidden               = Key<Bool>("notchHidden",               default: false, suite: AppDefaults.suite)
    static let dictationIndicatorAtBottom = Key<Bool>("dictationIndicatorAtBottom", default: true, suite: AppDefaults.suite)
    static let dictationIndicatorStyle = Key<String>("dictationIndicatorStyle", default: "", suite: AppDefaults.suite)
    static let recoverableDictationIssueNoticesEnabled = Key<Bool>("recoverableDictationIssueNoticesEnabled", default: false, suite: AppDefaults.suite)
    static let dictationOrbHue           = Key<Double>("dictationOrbHue",         default: 0.60, suite: AppDefaults.suite)
    static let bottomPillLayout          = Key<String>("bottomPillLayout",        default: BottomPillLayout.classic.rawValue, suite: AppDefaults.suite)
    static let bottomPillPositionX       = Key<Double>("bottomPillPositionX",       default: 0.5, suite: AppDefaults.suite)
    static let bottomPillPositionY       = Key<Double>("bottomPillPositionY",       default: 0.0, suite: AppDefaults.suite)
    static let glassPillClearGlass       = Key<Bool>("glassPillClearGlass",       default: false, suite: AppDefaults.suite)
    static let glassCircleEnabled        = Key<Bool>("glassCircleEnabled",        default: false, suite: AppDefaults.suite)
    static let glassCirclePositionX      = Key<Double>("glassCirclePositionX",    default: 0.5, suite: AppDefaults.suite)
    static let glassCirclePositionY      = Key<Double>("glassCirclePositionY",    default: 0.0, suite: AppDefaults.suite)
    static let glassCircleDisplayID      = Key<Int?>("glassCircleDisplayID",      default: nil, suite: AppDefaults.suite)
    static let glassCircleHideWhenIdle   = Key<Bool>("glassCircleHideWhenIdle",   default: false, suite: AppDefaults.suite)
    static let glassCirclePositionPinned = Key<Bool>("glassCirclePositionPinned", default: false, suite: AppDefaults.suite)
    static let labsAllIndicatorsEnabled  = Key<Bool>("labsAllIndicatorsEnabled",  default: false, suite: AppDefaults.suite)
    static let labsMeetingTagsEnabled    = Key<Bool>("labsMeetingTagsEnabled",    default: false, suite: AppDefaults.suite)
    static let labsSmartAutoStopEnabled  = Key<Bool>("labsSmartAutoStopEnabled",  default: false, suite: AppDefaults.suite)
    static let glassOrbSize              = Key<String>("glassOrbSize",            default: GlassOrbSize.medium.rawValue, suite: AppDefaults.suite)
    static let glassOrbTint              = Key<String>("glassOrbTint",            default: GlassOrbTint.clear.rawValue, suite: AppDefaults.suite)
    static let glassOrbOpacity           = Key<Double>("glassOrbOpacity",         default: 1.0, suite: AppDefaults.suite)
    static let glassOrbPositionX         = Key<Double>("glassOrbPositionX",       default: 0.5, suite: AppDefaults.suite)
    static let glassOrbPositionY         = Key<Double>("glassOrbPositionY",       default: 0.0, suite: AppDefaults.suite)

    // Audio
    static let inputDeviceUID            = Key<String?>("inputDeviceUID",         default: nil, suite: AppDefaults.suite)
    // Hardware preferences stay on this Mac; never include them in workspace sync.
    static let followSystemMicrophone = Key<Bool>("followSystemMicrophone", default: false, suite: AppDefaults.suite)
    static let microphonePriorityUIDs = Key<[String]>("microphonePriorityUIDs", default: [], suite: AppDefaults.suite)
    static let microphoneDeviceNames = Key<[String: String]>("microphoneDeviceNames", default: [:], suite: AppDefaults.suite)
    static let hotMicEnabled             = Key<Bool>("hotMicEnabled",             default: false, suite: AppDefaults.suite)
    static let pauseMediaWhileRecording  = Key<Bool>("pauseMediaWhileRecording",  default: false, suite: AppDefaults.suite)
    static let duckSystemAudioWhileRecording = Key<Bool>("duckSystemAudioWhileRecording", default: true, suite: AppDefaults.suite)
    static let hotWord                   = Key<String>("hotWord",                default: SettingsManager.defaultHotWord, suite: AppDefaults.suite)
    static let lowLatencyMode            = Key<Bool>("lowLatencyMode",            default: false, suite: AppDefaults.suite)
    static let clamshellMicPreSwitchUID  = Key<String?>("clamshellMicPreSwitchUID", default: nil, suite: AppDefaults.suite)
    static let clamshellMicSwitchedToUID = Key<String?>("clamshellMicSwitchedToUID", default: nil, suite: AppDefaults.suite)

    // Meetings
    static let meetingRecordingEnabled   = Key<Bool>("meetingRecordingEnabled",   default: false, suite: AppDefaults.suite)
    static let meetingJoinPromptEnabled  = Key<Bool>("meetingJoinPromptEnabled",  default: true, suite: AppDefaults.suite)
    static let meetingAutoStartEnabled   = Key<Bool>("meetingAutoStartEnabled",   default: true, suite: AppDefaults.suite)
    static let meetingAutoStopEnabled    = Key<Bool>("meetingAutoStopEnabled",    default: true, suite: AppDefaults.suite)
    static let meetingUseCalendarHints   = Key<Bool>("meetingUseCalendarHints",   default: false, suite: AppDefaults.suite)
    static let meetingSaveAudio          = Key<Bool>("meetingSaveAudio",          default: true, suite: AppDefaults.suite)
    static let meetingUseSelectedMicrophone = Key<Bool>("meetingUseSelectedMicrophone", default: false, suite: AppDefaults.suite)
    static let meetingProcessScopedTapsEnabled = Key<Bool>("meetingProcessScopedTapsEnabled", default: false, suite: AppDefaults.suite)
    static let meetingTranscriptionBackend = Key<String>("meetingTranscriptionBackend", default: MeetingBackendKind.cohere2Nano.rawValue, suite: AppDefaults.suite)
    static let meetingEnhancementMode    = Key<String>("meetingEnhancementMode",    default: MeetingEnhancementMode.automatic.rawValue, suite: AppDefaults.suite)
    static let meetingDefaultTemplateID  = Key<String>("meetingDefaultTemplateID",  default: MeetingTemplate.topicsTemplateID, suite: AppDefaults.suite)
    static let meetingAutoOpenEnhancedNotes = Key<Bool>("meetingAutoOpenEnhancedNotes", default: true, suite: AppDefaults.suite)
    static let meetingAutoOpenFloatingNotes = Key<Bool>("meetingAutoOpenFloatingNotes", default: false, suite: AppDefaults.suite)
    static let meetingAutoOpenLiveNotes = Key<Bool>("meetingAutoOpenLiveNotes", default: true, suite: AppDefaults.suite)
    // Where a recording meeting shows itself on this Mac's screen; never synced.
    static let meetingIndicatorStyle     = Key<String>("meetingIndicatorStyle",     default: MeetingIndicatorStyle.defaultStyle.rawValue, suite: AppDefaults.suite)
    static let meetingWebhookURL         = Key<String>("meetingWebhookURL",        default: "", suite: AppDefaults.suite)
    static let meetingScreenContextEnabled = Key<Bool>("meetingScreenContextEnabled", default: false, suite: AppDefaults.suite)
    static let meetingScreenContextMode    = Key<String>("meetingScreenContextMode",    default: ScreenContextMode.autoShare.rawValue, suite: AppDefaults.suite)
    static let meetingScreenContextVisualAI = Key<String>("meetingScreenContextVisualAI", default: ScreenContextVisualAIMode.off.rawValue, suite: AppDefaults.suite)
    static let meetingScreenContextSaveThumbnails = Key<Bool>("meetingScreenContextSaveThumbnails", default: true, suite: AppDefaults.suite)
    static let meetingWebhookEnabled     = Key<Bool>("meetingWebhookEnabled",      default: false, suite: AppDefaults.suite)
    static let meetingTranscriptEmailEnabled = Key<Bool>("meetingTranscriptEmailEnabled", default: false, suite: AppDefaults.suite)
    // Legacy storage only. Runtime reads/writes migrate this value to Keychain.
    static let meetingWebhookSecret      = Key<String>("meetingWebhookSecret",     default: "", suite: AppDefaults.suite)
    static let meetingCalendarHintsAutoEnabled = Key<Bool>("meetingCalendarHintsAutoEnabled", default: false, suite: AppDefaults.suite)
    static let meetingTimelineHiddenEventIDs = Key<[String]>("meetingTimelineHiddenEventIDs", default: [], suite: AppDefaults.suite)
    static let meetingTimelineIgnoredEventIDs = Key<[String]>("meetingTimelineIgnoredEventIDs", default: [], suite: AppDefaults.suite)
    static let meetingTimelineAutoRecordEventIDs = Key<[String]>("meetingTimelineAutoRecordEventIDs", default: [], suite: AppDefaults.suite)
    static let passiveVoiceEnrollmentEnabled = Key<Bool>("passiveVoiceEnrollmentEnabled", default: true, suite: AppDefaults.suite)
    static let sidebarCollapsedSections  = Key<[String]>("sidebarCollapsedSections", default: [], suite: AppDefaults.suite)
    static let sidebarHiddenShortcuts    = Key<[String]>("sidebarHiddenShortcuts", default: [], suite: AppDefaults.suite)

    // Apple Notes meeting backup (device-local — each Mac has its own Notes automation consent and account setup)
    static let appleNotesSyncEnabled     = Key<Bool>("appleNotesSyncEnabled",     default: false, suite: AppDefaults.suite)
    static let appleNotesFolderName      = Key<String>("appleNotesFolderName",    default: "Resonant Meetings", suite: AppDefaults.suite)
    static let appleNotesAccountName     = Key<String>("appleNotesAccountName",   default: "", suite: AppDefaults.suite)
    static let appleNotesIncludeTranscript = Key<Bool>("appleNotesIncludeTranscript", default: true, suite: AppDefaults.suite)
    static let meetingVoiceprintLearningEnabled = Key<Bool>("meetingVoiceprintLearningEnabled", default: true, suite: AppDefaults.suite)

    // MCP
    static let mcpServerEnabled          = Key<Bool>("mcpServerEnabled",          default: false, suite: AppDefaults.suite)
    static let remoteMCPEnabled          = Key<Bool>("remoteMCPEnabled",          default: false, suite: AppDefaults.suite)
    static let remoteMCPMode             = Key<String>("remoteMCPMode",           default: "cloudflare_quick", suite: AppDefaults.suite)
    static let remoteMCPCustomURL        = Key<String>("remoteMCPCustomURL",      default: "", suite: AppDefaults.suite)
    static let remoteMCPSecretPathEnabled = Key<Bool>("remoteMCPSecretPathEnabled", default: false, suite: AppDefaults.suite)

    // Local API
    static let localAPIEnabled           = Key<Bool>("localAPIEnabled",           default: false, suite: AppDefaults.suite)

    // Local Offline iPhone P2P Sync (device-local — enabled by default)
    static let localPhoneSyncEnabled     = Key<Bool>("localPhoneSyncEnabled",     default: true,  suite: AppDefaults.suite)

    // BYOK (bring your own key) — Pro feature, persists provider + toggle in Defaults; API key lives in Keychain
    // static let byokEnabled               = Key<Bool>("byokEnabled",               default: false, suite: AppDefaults.suite)
    // static let byokProvider              = Key<String>("byokProvider",            default: "anthropic", suite: AppDefaults.suite)

    // Ambient context
    static let ambientContextEnabled     = Key<Bool>("ambientContextEnabled",     default: true, suite: AppDefaults.suite)
    static let ambientExcludedBundleIds  = Key<[String]>("ambientExcludedBundleIds", default: passwordManagerBundleIds, suite: AppDefaults.suite)

    // Privacy
    static let saveAudioEnabled          = Key<Bool>("saveAudioEnabled",          default: true, suite: AppDefaults.suite)
    static let historyRetentionDays      = Key<Int>("historyRetentionDays",       default: 90, suite: AppDefaults.suite)
    static let contextMetadataEnabled    = Key<Bool>("contextMetadataEnabled",    default: true, suite: AppDefaults.suite)
    static let hipaaMode                 = Key<Bool>("hipaaMode",                 default: false, suite: AppDefaults.suite)
    /// Device-local consent. Intentionally omitted from WorkspaceSyncEngine's
    /// roaming settings snapshot and codec.
    static let cloudPersonalizationExamplesEnabled = Key<Bool>(
        "cloudPersonalizationExamplesEnabled",
        default: false,
        suite: AppDefaults.suite
    )

    // Display
    static let pinnedDisplayId           = Key<Int?>("pinnedDisplayId",           default: nil, suite: AppDefaults.suite)

    // Beta — opt-in flag synced to PostHog as the `beta_tester` person property.
    // PostHog cohort "Beta Testers" (ID 95985) auto-includes matching users.
    // Feature flags targeting that cohort gate beta-only functionality.
    static let betaTesterEnabled         = Key<Bool>("betaTesterEnabled",         default: false, suite: AppDefaults.suite)

    // Misc
    static let launchAtLogin             = Key<Bool>("launchAtLogin",             default: false, suite: AppDefaults.suite)
    /// Device-local preference. Intentionally omitted from WorkspaceSyncEngine's
    /// roaming settings snapshot so Dock visibility can vary per Mac.
    static let showInDock                = Key<Bool>("showInDock",                default: true,  suite: AppDefaults.suite)
    static let crashDiagnosticsEnabled   = Key<Bool>("crashDiagnosticsEnabled",   default: true, suite: AppDefaults.suite)
    static let analyticsEnabled          = Key<Bool>("analyticsEnabled",          default: true, suite: AppDefaults.suite)
    static let extendedTelemetryEnabled  = Key<Bool>("extendedTelemetryEnabled",  default: false, suite: AppDefaults.suite)
    static let authToken                 = Key<String?>("authToken",              default: nil, suite: AppDefaults.suite)
    static let userId                    = Key<String?>("userId",                 default: nil, suite: AppDefaults.suite)
    static let userEmail                 = Key<String?>("userEmail",              default: nil, suite: AppDefaults.suite)
    static let userDisplayName           = Key<String?>("userDisplayName",        default: nil, suite: AppDefaults.suite)
    static let userAvatarURL             = Key<String?>("userAvatarURL",          default: nil, suite: AppDefaults.suite)
    static let postHogSettingsURL        = Key<String?>("postHogSettingsURL",     default: nil, suite: AppDefaults.suite)

    // UI State
    static let feedBannerDismissed       = Key<Bool>("feedBannerDismissed",       default: false, suite: AppDefaults.suite)
    static let memoBannerDismissed       = Key<Bool>("memoBannerDismissed",       default: false, suite: AppDefaults.suite)
    static let journalBannerDismissed    = Key<Bool>("journalBannerDismissed",    default: false, suite: AppDefaults.suite)
    static let smartLinksIntroSeen       = Key<Bool>("smartLinksIntroSeen",       default: false, suite: AppDefaults.suite)
    static let memosIntroSeen            = Key<Bool>("memosIntroSeen",            default: false, suite: AppDefaults.suite)
    static let journalIntroSeen          = Key<Bool>("journalIntroSeen",          default: false, suite: AppDefaults.suite)
    static let journalRedesignEnabled    = Key<Bool>("journalRedesignEnabled",    default: false, suite: AppDefaults.suite)
    static let proIntroSeen              = Key<Bool>("proIntroSeen",              default: false, suite: AppDefaults.suite)
    static let progressionIntroSeen     = Key<Bool>("progressionIntroSeen",     default: false, suite: AppDefaults.suite)
    static let dictionaryIntroSeen      = Key<Bool>("dictionaryIntroSeen",      default: false, suite: AppDefaults.suite)
    static let hasUsedTrial              = Key<Bool>("hasUsedTrial",              default: false, suite: AppDefaults.suite)
    static let archiveInfoSeen           = Key<Bool>("archiveInfoSeen",           default: false, suite: AppDefaults.suite)
    /// Welcome cards in the main window (home, vault, folders, …) the user has closed.
    static let welcomeCardsDismissed     = Key<[String]>("welcomeCardsDismissed",  default: [], suite: AppDefaults.suite)

    // Auto-learn vocabulary & AI Voice Commands
    static let autoLearnVocabularyEnabled  = Key<Bool>("autoLearnVocabularyEnabled", default: true, suite: AppDefaults.suite)
    static let aiCommandsEnabled           = Key<Bool>("aiCommandsEnabled",           default: true, suite: AppDefaults.suite)
    static let aiCommandDefaultBotId       = Key<String>("aiCommandDefaultBotId",     default: "claude-code", suite: AppDefaults.suite)
    static let aiCommandDefaultFolder      = Key<String>("aiCommandDefaultFolder",    default: "", suite: AppDefaults.suite)
    static let aiCommandFolderBindingsJSON = Key<String>("aiCommandFolderBindingsJSON", default: "[]", suite: AppDefaults.suite)
    static let aiCommandWebhooksJSON       = Key<String>("aiCommandWebhooksJSON",      default: "[]", suite: AppDefaults.suite)
    static let writingStyleRulesJSON       = Key<String>("writingStyleRulesJSON",      default: "[]", suite: AppDefaults.suite)
    static let aiCommandReplyMode          = Key<String>("aiCommandReplyMode",         default: CommandReplyMode.adaptive.rawValue, suite: AppDefaults.suite)
}

struct AICommandFolderBinding: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var folderPath: String
    var botId: String

    init(id: String = UUID().uuidString, folderPath: String, botId: String) {
        self.id = id
        self.folderPath = folderPath
        self.botId = botId
    }
}

// MARK: - Manager

/// Stored-property @Observable wrapper around Defaults — required for @Bindable compatibility.
@MainActor
@Observable
final class SettingsManager {

    nonisolated private static let log = Logger.resonant("SettingsManager")

    static let shared = SettingsManager()
    nonisolated static let defaultHotWord = "paste it"

    nonisolated static func effectiveCloudPersonalizationExamplesConsent(
        explicitConsent: Bool,
        hipaaMode: Bool
    ) -> Bool {
        explicitConsent && !hipaaMode
    }

    /// Used during initialization and exposed for deterministic migration
    /// tests. HIPAA mode revokes stored consent instead of merely making it
    /// dormant, so turning HIPAA mode off never silently restores sharing.
    @discardableResult
    nonisolated static func normalizeStoredCloudPersonalizationExamplesConsent() -> Bool {
        let normalized = effectiveCloudPersonalizationExamplesConsent(
            explicitConsent: Defaults[.cloudPersonalizationExamplesEnabled],
            hipaaMode: Defaults[.hipaaMode]
        )
        if Defaults[.cloudPersonalizationExamplesEnabled] != normalized {
            Defaults[.cloudPersonalizationExamplesEnabled] = normalized
        }
        return normalized
    }

    enum KeychainReadOutcome<Value>: @unchecked Sendable {
        case found(Value)
        case notFound
        case unreadable(OSStatus)
    }

    enum CredentialHydrationStatus: Equatable, Sendable {
        case pending
        case authoritative
        case unreadable
    }

    struct InspectedMeetingWebhookSecret: Equatable, Sendable {
        let secret: String
        let shouldMigrateLegacyToKeychain: Bool
        let shouldClearLegacyDefaults: Bool
        let isAuthoritative: Bool

        init(
            secret: String,
            shouldMigrateLegacyToKeychain: Bool,
            shouldClearLegacyDefaults: Bool,
            isAuthoritative: Bool = true
        ) {
            self.secret = secret
            self.shouldMigrateLegacyToKeychain = shouldMigrateLegacyToKeychain
            self.shouldClearLegacyDefaults = shouldClearLegacyDefaults
            self.isAuthoritative = isAuthoritative
        }
    }

    struct PersistedAuthState: Equatable, Sendable {
        let authToken: String?
        let cloudAuthToken: String?
        let refreshToken: String?
        let shouldClearLegacyDefaultsAuthToken: Bool
        let shouldPersistUnifiedSessionImmediately: Bool
        let isAuthoritative: Bool

        init(
            authToken: String?,
            cloudAuthToken: String?,
            refreshToken: String?,
            shouldClearLegacyDefaultsAuthToken: Bool,
            shouldPersistUnifiedSessionImmediately: Bool,
            isAuthoritative: Bool = true
        ) {
            self.authToken = authToken
            self.cloudAuthToken = cloudAuthToken
            self.refreshToken = refreshToken
            self.shouldClearLegacyDefaultsAuthToken = shouldClearLegacyDefaultsAuthToken
            self.shouldPersistUnifiedSessionImmediately = shouldPersistUnifiedSessionImmediately
            self.isAuthoritative = isAuthoritative
        }
    }

    nonisolated static let defaultsBackedKeys: Set<String> = [
        "onboardingCompleted",
        "hotkeyTrigger",
        "hotkeyAlternateTriggers",
        "hotkeyMode",
        "hotkeyHoldLockEnabled",
        "hotkeyDoubleTapLockEnabled",
        "selectedModelId",
        "transcriptionLanguage",
        "primedLanguages",
        "removeFillersEnabled",
        "removeFalseStartsEnabled",
        "localDisfluencyClassifierEnabled",
        "itnEnabled",
        "liveFieldStreamingEnabled",
        "memoLiveTranscriptPreviewEnabled",
        "autoPunctuationEnabled",
        "bulletPointsEnabled",
        "cloudProcessingEnabled",
        "selectionTransformEnabled",
        "journalSummarizationEnabled",
        "meetingSummarizationEnabled",
        "meetingSummaryStyle",
        "localAIRefinementEnabled",
        "localAIProviderPreset",
        "localAIEndpointURL",
        "localAIModelName",
        "aiProcessingMode",
        "aiDictationCleanupEnabled",
        "memoryAIExtractionEnabled",
        "aiUseCLIInAuto",
        "aiBYOKProvider",
        "aiBYOKModel",
        "aiBYOKBaseURL",
        "aiPreferredCLI",
        "peopleGravatarLookupEnabled",
        "autoPasteEnabled",
        "copyToClipboardEnabled",
        "autoSendEnabled",
        "pasteDeliveryMode",
        "emailSignatureEnabled",
        "emailSignoffName",
        "soundsEnabled",
        "soundsVolume",

        "overlayMode",
        "notchIdleVisible",
        "notchHidden",
        "dictationIndicatorAtBottom",
        "dictationIndicatorStyle",
        "recoverableDictationIssueNoticesEnabled",
        "dictationOrbHue",
        "bottomPillLayout",
        "bottomPillPositionX",
        "bottomPillPositionY",
        "glassPillClearGlass",
        "glassCircleEnabled",
        "glassCirclePositionX",
        "glassCirclePositionY",
        "glassCircleDisplayID",
        "glassCircleHideWhenIdle",
        "glassCirclePositionPinned",
        "labsAllIndicatorsEnabled",
        "labsMeetingTagsEnabled",
        "labsSmartAutoStopEnabled",
        "glassOrbSize",
        "glassOrbTint",
        "glassOrbOpacity",
        "glassOrbPositionX",
        "glassOrbPositionY",
        "inputDeviceUID",
        "hotMicEnabled",
        "pauseMediaWhileRecording",
        "duckSystemAudioWhileRecording",
        "hotWord",
        "aiCommandsEnabled",
        "aiCommandDefaultBotId",
        "aiCommandDefaultFolder",
        "aiCommandFolderBindingsJSON",
        "aiCommandWebhooksJSON",
        "writingStyleRulesJSON",
        "aiCommandReplyMode",
        "autoLearnVocabularyEnabled",
        "lowLatencyMode",
        "followSystemMicrophone",
        "microphonePriorityUIDs",
        "microphoneDeviceNames",
        "saveAudioEnabled",
        "historyRetentionDays",
        "contextMetadataEnabled",
        "hipaaMode",
        "cloudPersonalizationExamplesEnabled",
        "pinnedDisplayId",
        "launchAtLogin",
        "showInDock",
        "crashDiagnosticsEnabled",
        "analyticsEnabled",
        "extendedTelemetryEnabled",
        "userId",
        "userEmail",
        "userDisplayName",
        "userAvatarURL",
        "postHogSettingsURL",
        "feedBannerDismissed",
        "memoBannerDismissed",
        "journalBannerDismissed",
        "smartLinksIntroSeen",
        "memosIntroSeen",
        "journalIntroSeen",
        "journalRedesignEnabled",
        "proIntroSeen",
        "progressionIntroSeen",
        "dictionaryIntroSeen",
        "hasUsedTrial",
        "archiveInfoSeen",
        "welcomeCardsDismissed",
        "meetingRecordingEnabled",
        "meetingJoinPromptEnabled",
        "meetingAutoStartEnabled",
        "meetingAutoStopEnabled",
        "meetingUseCalendarHints",
        "meetingSaveAudio",
        "meetingUseSelectedMicrophone",
        "meetingProcessScopedTapsEnabled",
        "meetingTranscriptionBackend",
        "meetingEnhancementMode",
        "meetingDefaultTemplateID",
        "meetingAutoOpenEnhancedNotes",
        "meetingAutoOpenFloatingNotes",
        "meetingAutoOpenLiveNotes",
        "meetingIndicatorStyle",
        "meetingWebhookURL",
        "meetingWebhookEnabled",
        "meetingTranscriptEmailEnabled",
        "meetingScreenContextEnabled",
        "meetingScreenContextMode",
        "meetingScreenContextVisualAI",
        "meetingScreenContextSaveThumbnails",
        "meetingTimelineHiddenEventIDs",
        "meetingTimelineIgnoredEventIDs",
        "meetingTimelineAutoRecordEventIDs",
        "sidebarCollapsedSections",
        "sidebarHiddenShortcuts",
        "appleNotesSyncEnabled",
        "appleNotesFolderName",
        "appleNotesAccountName",
        "appleNotesIncludeTranscript",
        "mcpServerEnabled",
        "remoteMCPEnabled",
        "remoteMCPMode",
        "remoteMCPCustomURL",
        "remoteMCPSecretPathEnabled",
        "localAPIEnabled",
        "localPhoneSyncEnabled",
        // "byokEnabled",
        // "byokProvider",
        "ambientContextEnabled",
        "ambientExcludedBundleIds",
        "betaTesterEnabled",
    ]

    // Onboarding
    var onboardingCompleted: Bool        { didSet { Defaults[.onboardingCompleted]  = onboardingCompleted } }

    // Hotkey
    var hotkeyTrigger: HotkeyTrigger {
        didSet {
            let normalizedPrimary = Self.normalizedHotkeyPrimary(hotkeyTrigger)
            if normalizedPrimary != hotkeyTrigger {
                hotkeyTrigger = normalizedPrimary
                return
            }
            Defaults[.hotkeyTrigger] = hotkeyTrigger.rawValue
            let normalizedAlternates = Self.normalizedHotkeyAlternates(hotkeyAlternateTriggers, excluding: hotkeyTrigger)
            if normalizedAlternates != hotkeyAlternateTriggers {
                hotkeyAlternateTriggers = normalizedAlternates
            }
        }
    }
    var hotkeyAlternateTriggers: [HotkeyTrigger] {
        didSet {
            let normalizedAlternates = Self.normalizedHotkeyAlternates(hotkeyAlternateTriggers, excluding: hotkeyTrigger)
            if normalizedAlternates != hotkeyAlternateTriggers {
                hotkeyAlternateTriggers = normalizedAlternates
                return
            }
            Defaults[.hotkeyAlternateTriggers] = normalizedAlternates.map(\.rawValue)
        }
    }
    var hotkeyMode: HotkeyMode           { didSet { Defaults[.hotkeyMode]            = hotkeyMode.rawValue } }
    var hotkeyHoldLockEnabled: Bool      { didSet { Defaults[.hotkeyHoldLockEnabled] = hotkeyHoldLockEnabled } }
    var hotkeyDoubleTapLockEnabled: Bool { didSet { Defaults[.hotkeyDoubleTapLockEnabled] = hotkeyDoubleTapLockEnabled } }

    // Model
    var selectedModelId: String          { didSet { Defaults[.selectedModelId]       = selectedModelId } }
    var transcriptionLanguage: String {
        didSet {
            Defaults[.transcriptionLanguage] = transcriptionLanguage
            NotificationCenter.default.post(name: .languageSettingsChanged, object: nil)
        }
    }
    var primedLanguages: [String] {
        didSet {
            let normalized = Self.normalizePrimedLanguages(primedLanguages)
            if normalized != primedLanguages {
                primedLanguages = normalized
                return
            }
            Defaults[.primedLanguages] = normalized
            NotificationCenter.default.post(name: .languageSettingsChanged, object: nil)
        }
    }

    var activePrimedLanguageFallback: String? {
        primedLanguages.first
    }

    /// Cycles the active dictation language across Auto and the user's primed languages.
    @discardableResult
    func cycleActiveLanguage() -> String {
        let cycle = ["auto"] + primedLanguages
        guard cycle.count > 1 else { return transcriptionLanguage }
        let normalizedCurrent = transcriptionLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let next: String
        if let idx = cycle.firstIndex(of: normalizedCurrent) {
            next = cycle[(idx + 1) % cycle.count]
        } else {
            next = cycle[1]
        }
        transcriptionLanguage = next
        return next
    }

    // Text processing
    var removeFillersEnabled: Bool             { didSet { Defaults[.removeFillersEnabled]             = removeFillersEnabled } }
    var removeFalseStartsEnabled: Bool         { didSet { Defaults[.removeFalseStartsEnabled]         = removeFalseStartsEnabled } }
    var localDisfluencyClassifierEnabled: Bool { didSet { Defaults[.localDisfluencyClassifierEnabled] = localDisfluencyClassifierEnabled } }
    var itnEnabled: Bool                 { didSet { Defaults[.itnEnabled]               = itnEnabled } }
    /// Recognition-level biasing toward dictionary/learned words (Parakeet +
    /// CTC helper model). On by default, but automatic acquisition remains
    /// lazy until the live adapter, language, latency, and term gates can use
    /// the optional 98 MB helper. Every attempt still fails open to the
    /// original decode while assets are absent.
    var vocabularyBoostEnabled: Bool     { didSet { Defaults[.vocabularyBoostEnabled]   = vocabularyBoostEnabled } }
    /// Shared deadline for optional cloud cleanup and quality repair.
    var dictationFinishingMode: DictationFinishingMode {
        didSet { Defaults[.dictationFinishingMode] = dictationFinishingMode.rawValue }
    }

    /// Whether live recognition updates are shown in the notch.
    var liveTranscriptPreviewEnabled: Bool {
        didSet {
            Defaults[.liveTranscriptPreviewEnabled] = liveTranscriptPreviewEnabled
            NotificationCenter.default.post(name: .liveTranscriptPreviewChanged, object: nil)
        }
    }
    /// Opt-in Beta: live recognition updates are typed into the focused text
    /// field (or at the caret) while speaking. Off by default; the default
    /// live preview is on the indicator.
    var liveFieldStreamingEnabled: Bool {
        didSet {
            Defaults[.liveFieldStreamingEnabled] = liveFieldStreamingEnabled
            NotificationCenter.default.post(name: .liveFieldStreamingChanged, object: nil)
            NotificationCenter.default.post(name: .labsFeatureFlagsChanged, object: nil)
        }
    }
    /// Whether live recognition updates are shown while recording a memo.
    var memoLiveTranscriptPreviewEnabled: Bool {
        didSet {
            Defaults[.memoLiveTranscriptPreviewEnabled] = memoLiveTranscriptPreviewEnabled
            NotificationCenter.default.post(name: .memoLiveTranscriptPreviewChanged, object: nil)
        }
    }
    var autoPunctuationEnabled: Bool     { didSet { Defaults[.autoPunctuationEnabled]   = autoPunctuationEnabled } }
    var bulletPointsEnabled: Bool        { didSet { Defaults[.bulletPointsEnabled]      = bulletPointsEnabled } }
    var cloudProcessingEnabled: Bool {
        didSet {
            Defaults[.cloudProcessingEnabled] = cloudProcessingEnabled
            NotificationCenter.default.post(name: .cloudProcessingEnabledChanged, object: nil)
        }
    }
    /// Per-surface cleanup latitude (chat / email / everything else).
    var polishLevelChat: DictationPolishLevel  { didSet { Defaults[.polishLevelChat]  = polishLevelChat.rawValue } }
    var polishLevelEmail: DictationPolishLevel { didSet { Defaults[.polishLevelEmail] = polishLevelEmail.rawValue } }
    var polishLevelOther: DictationPolishLevel { didSet { Defaults[.polishLevelOther] = polishLevelOther.rawValue } }
    var dictationPolishSettings: DictationPolishSettings {
        DictationPolishSettings(chat: polishLevelChat, email: polishLevelEmail, other: polishLevelOther)
    }
    var selectionTransformEnabled: Bool  { didSet { Defaults[.selectionTransformEnabled] = selectionTransformEnabled } }
    var journalSummarizationEnabled: Bool { didSet { Defaults[.journalSummarizationEnabled] = journalSummarizationEnabled } }
    var meetingSummarizationEnabled: Bool {
        didSet {
            Defaults[.meetingSummarizationEnabled] = meetingSummarizationEnabled
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingSummaryStyle: MeetingSummaryStyle {
        didSet { Defaults[.meetingSummaryStyle] = meetingSummaryStyle.rawValue }
    }
    var localAIRefinementEnabled: Bool {
        didSet { Defaults[.localAIRefinementEnabled] = localAIRefinementEnabled }
    }
    var localAIProviderPreset: String {
        didSet { Defaults[.localAIProviderPreset] = localAIProviderPreset }
    }
    var localAIEndpointURL: String {
        didSet { Defaults[.localAIEndpointURL] = localAIEndpointURL }
    }
    var localAIModelName: String {
        didSet { Defaults[.localAIModelName] = localAIModelName }
    }
    var peopleGravatarLookupEnabled: Bool {
        didSet { Defaults[.peopleGravatarLookupEnabled] = peopleGravatarLookupEnabled }
    }
    private func readKeychainSecret(forKey key: String) -> String? {
        switch keychainAccess.readValueOutcome(key) {
        case .found(let value):
            return value
        case .notFound, .unreadable:
            return nil
        }
    }

    func localAIAPIKey(forEndpoint endpointURL: String) -> String {
        guard let origin = LocalAIMeetingRefiner.endpointOrigin(of: endpointURL) else {
            return ""
        }
        return readKeychainSecret(forKey: Self.localAIAPIKeyKey(forOrigin: origin)) ?? ""
    }

    func setLocalAIAPIKey(_ value: String, forEndpoint endpointURL: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            _ = keychainAccess.deleteValue(Self.legacyLocalAIAPIKeyKey)
            if let origin = LocalAIMeetingRefiner.endpointOrigin(of: endpointURL) {
                _ = keychainAccess.deleteValue(Self.localAIAPIKeyKey(forOrigin: origin))
            }
            return
        }
        guard let origin = LocalAIMeetingRefiner.endpointOrigin(of: endpointURL) else {
            return
        }
        _ = keychainAccess.saveValue(Self.localAIAPIKeyKey(forOrigin: origin), trimmed)
    }

    var localAIAPIKey: String {
        get { localAIAPIKey(forEndpoint: localAIEndpointURL) }
        set { setLocalAIAPIKey(newValue, forEndpoint: localAIEndpointURL) }
    }
    private nonisolated static func localAIAPIKeyKey(forOrigin origin: String) -> String {
        "localAIAPIKey.\(origin)"
    }
    private nonisolated static let legacyLocalAIAPIKeyKey = "localAIAPIKey"

    private func migrateLegacyLocalAIKeyIfNeeded() {
        // Pin the pre-upgrade destination BEFORE touching Keychain so if Keychain is unreadable on
        // launch 1 and the user switches endpoints before restart, launch 2 never sends A's key to B.
        if !Defaults[.legacyLocalAIKeyOriginCaptured] {
            Defaults[.legacyLocalAIKeyOrigin] = LocalAIMeetingRefiner.endpointOrigin(of: localAIEndpointURL)
            Defaults[.legacyLocalAIKeyOriginCaptured] = true
        }

        switch keychainAccess.readValueOutcome(Self.legacyLocalAIAPIKeyKey) {
        case .unreadable:
            return
        case .notFound:
            Defaults[.legacyLocalAIKeyOrigin] = nil
            return
        case .found(let rawLegacy):
            let legacyTrimmed = rawLegacy.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !legacyTrimmed.isEmpty else {
                _ = keychainAccess.deleteValue(Self.legacyLocalAIAPIKeyKey)
                Defaults[.legacyLocalAIKeyOrigin] = nil
                return
            }
            guard let pinnedOrigin = Defaults[.legacyLocalAIKeyOrigin] else {
                return
            }
            let scopedKey = Self.localAIAPIKeyKey(forOrigin: pinnedOrigin)
            switch keychainAccess.readValueOutcome(scopedKey) {
            case .found(let existing) where !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                _ = keychainAccess.deleteValue(Self.legacyLocalAIAPIKeyKey)
                Defaults[.legacyLocalAIKeyOrigin] = nil
            case .notFound, .found:
                if keychainAccess.saveValue(scopedKey, legacyTrimmed) {
                    _ = keychainAccess.deleteValue(Self.legacyLocalAIAPIKeyKey)
                    Defaults[.legacyLocalAIKeyOrigin] = nil
                }
            case .unreadable:
                break
            }
        }
    }
    // Output
    var autoPasteEnabled: Bool           { didSet { Defaults[.autoPasteEnabled]         = autoPasteEnabled } }
    var copyToClipboardEnabled: Bool     { didSet { Defaults[.copyToClipboardEnabled]   = copyToClipboardEnabled } }
    var autoSendEnabled: Bool            { didSet { Defaults[.autoSendEnabled]           = autoSendEnabled } }
    var pasteDeliveryMode: PasteDeliveryMode { didSet { Defaults[.pasteDeliveryMode]     = pasteDeliveryMode.rawValue } }
    var emailSignatureEnabled: Bool      { didSet { Defaults[.emailSignatureEnabled]    = emailSignatureEnabled } }
    var emailSignoffName: String?        { didSet { Defaults[.emailSignoffName]         = emailSignoffName?.trimmedNilIfEmpty } }

    // Appearance
    var overlayMode: OverlayMode         { didSet { Defaults[.overlayMode]              = overlayMode.rawValue } }
    var soundsEnabled: Bool              { didSet { Defaults[.soundsEnabled]            = soundsEnabled } }
    var soundsVolume: Double             { didSet { Defaults[.soundsVolume]             = soundsVolume } }

    var notchIdleVisible: Bool {
        didSet {
            Defaults[.notchIdleVisible] = notchIdleVisible
            NotificationCenter.default.post(name: .notchIdleVisibleChanged, object: nil)
        }
    }

    @ObservationIgnored private var isSyncingDictationIndicator = false

    /// Dictation shows in a pill at the bottom centre of the screen instead of
    /// the notch. Meetings, Hot Mic and commands stay at the notch.
    var dictationIndicatorAtBottom: Bool {
        didSet {
            Defaults[.dictationIndicatorAtBottom] = dictationIndicatorAtBottom
            if !isSyncingDictationIndicator {
                isSyncingDictationIndicator = true
                defer { isSyncingDictationIndicator = false }
                let target: DictationIndicatorStyle = dictationIndicatorAtBottom ? .bottomPill : .notch
                if dictationIndicatorStyle != target {
                    dictationIndicatorStyle = target
                }
            }
        }
    }

    /// Which visual indicator represents active dictation, memos, and commands.
    /// Everything except `.notch` keeps the top notch compact and delegates the
    /// live dictation indicator to either the bottom pill, menu bar, or micro panel.
    var dictationIndicatorStyle: DictationIndicatorStyle {
        didSet {
            // Only the offered indicator can be chosen, whoever asks.
            let offered = IndicatorOffering.dictationStyle(
                dictationIndicatorStyle,
                labsAllIndicatorsEnabled: labsAllIndicatorsEnabled
            )
            guard dictationIndicatorStyle == offered else {
                dictationIndicatorStyle = offered
                return
            }
            Defaults[.dictationIndicatorStyle] = dictationIndicatorStyle.rawValue
            if !isSyncingDictationIndicator {
                isSyncingDictationIndicator = true
                defer { isSyncingDictationIndicator = false }
                let expectedBottom = (dictationIndicatorStyle == .bottomPill)
                if dictationIndicatorAtBottom != expectedBottom {
                    dictationIndicatorAtBottom = expectedBottom
                }
            }
            NotificationCenter.default.post(name: .dictationIndicatorStyleChanged, object: nil)
        }
    }
    /// Copies the indicator choices to `…BeforeGlass` keys the first time a
    /// glass-only build runs, before anything overwrites them.
    private static func rememberIndicatorChoicesBeforeGlass(
        style: String,
        labsAllIndicatorsEnabled: Bool
    ) {
        guard IndicatorOffering.isGlassOnly(labsAllIndicatorsEnabled: labsAllIndicatorsEnabled) else { return }
        let suite = AppDefaults.suite
        guard suite.object(forKey: "indicatorChoicesBeforeGlassSaved") == nil else { return }
        suite.set(style, forKey: "dictationIndicatorStyleBeforeGlass")
        suite.set(Defaults[.bottomPillLayout], forKey: "bottomPillLayoutBeforeGlass")
        suite.set(Defaults[.meetingIndicatorStyle], forKey: "meetingIndicatorStyleBeforeGlass")
        suite.set(true, forKey: "indicatorChoicesBeforeGlassSaved")
    }

    /// Resolves the dictation indicator style at launch:
    /// - An explicit saved `dictationIndicatorStyle` always wins.
    /// - Legacy installs that persisted `dictationIndicatorAtBottom` before styles existed keep that choice.
    /// - Fresh installs (neither key saved) default to `.bottomPill`.
    static func resolvedInitialDictationIndicatorStyle(
        storedStyleRaw: String,
        storedLegacyAtBottom: Bool?
    ) -> DictationIndicatorStyle {
        if let explicit = DictationIndicatorStyle(rawValue: storedStyleRaw) {
            return explicit
        }
        if let legacyAtBottom = storedLegacyAtBottom {
            return legacyAtBottom ? .bottomPill : .notch
        }
        return .defaultStyle
    }

    var notchHidden: Bool {
        didSet {
            Defaults[.notchHidden] = notchHidden
            NotificationCenter.default.post(name: .notchHiddenChanged, object: nil)
        }
    }

    var recoverableDictationIssueNoticesEnabled: Bool {
        didSet { Defaults[.recoverableDictationIssueNoticesEnabled] = recoverableDictationIssueNoticesEnabled }
    }

    var dictationOrbHue: Double          { didSet { Defaults[.dictationOrbHue]        = dictationOrbHue } }

    /// Bottom Pill sub-option: how much the pill shows while recording.
    var bottomPillLayout: BottomPillLayout {
        didSet {
            let offered = IndicatorOffering.pillLayout(
                bottomPillLayout,
                labsAllIndicatorsEnabled: labsAllIndicatorsEnabled
            )
            guard bottomPillLayout == offered else {
                bottomPillLayout = offered
                return
            }
            Defaults[.bottomPillLayout] = bottomPillLayout.rawValue
        }
    }

    /// Beta, off by default: the Glass pill on clear glass, with ink that
    /// follows the system appearance, instead of dark glass. Kept on this
    /// Mac only. See `GlassPillFeatureFlag` for what else can turn it on.
    var glassPillClearGlass: Bool {
        didSet {
            Defaults[.glassPillClearGlass] = glassPillClearGlass
            NotificationCenter.default.post(name: .labsFeatureFlagsChanged, object: nil)
        }
    }

    /// Labs beta flag: shrinks the Glass Pill to a floating draggable circle.
    /// Off by default; device-local.
    var glassCircleEnabled: Bool {
        didSet {
            Defaults[.glassCircleEnabled] = glassCircleEnabled
            NotificationCenter.default.post(name: .labsFeatureFlagsChanged, object: nil)
            NotificationCenter.default.post(name: .sentryDiagnosticsConfigurationChanged, object: nil)
        }
    }

    /// Where the Glass Circle sits on its display, normalized 0–1 inside travel.
    /// (0.5, 0.0) is bottom centre, above the Dock.
    var glassCirclePosition: CGPoint {
        didSet {
            let clamped = GlassOrbGeometry.clampedNormalized(glassCirclePosition)
            if clamped != glassCirclePosition {
                glassCirclePosition = clamped
                return
            }
            Defaults[.glassCirclePositionX] = Double(clamped.x)
            Defaults[.glassCirclePositionY] = Double(clamped.y)
        }
    }

    /// The display ID the Glass Circle was last dropped on, or `nil` to follow the active screen.
    var glassCircleDisplayID: Int? {
        didSet { Defaults[.glassCircleDisplayID] = glassCircleDisplayID }
    }

    /// Optional quiet mode: hides the Glass Circle when idle.
    var glassCircleHideWhenIdle: Bool {
        didSet { Defaults[.glassCircleHideWhenIdle] = glassCircleHideWhenIdle }
    }

    /// Locks the Glass Circle at its current spot on screen so accidental drags do not move it.
    var glassCirclePositionPinned: Bool {
        didSet { Defaults[.glassCirclePositionPinned] = glassCirclePositionPinned }
    }

    var glassPillForm: GlassPillForm {
        (glassCircleEnabled && dictationIndicatorStyle == .bottomPill && bottomPillLayout == .glass)
            ? .circle
            : .capsule
    }

    var isGlassCircleAtHome: Bool {
        abs(glassCirclePosition.x - 0.5) < 0.002
            && abs(glassCirclePosition.y - 0.0) < 0.002
            && (glassCircleDisplayID == nil || glassCircleDisplayID == pinnedDisplayId)
    }

    func resetGlassCirclePosition(postNotification: Bool = true) {
        glassCirclePosition = GlassOrbGeometry.defaultPosition
        glassCircleDisplayID = nil
        if postNotification {
            NotificationCenter.default.post(name: .glassCirclePositionResetRequested, object: nil)
        }
    }

    /// Labs beta flag: unlocks all dictation/meeting indicators and pill layouts.
    /// Off by default; device-local.
    var labsAllIndicatorsEnabled: Bool {
        didSet {
            Defaults[.labsAllIndicatorsEnabled] = labsAllIndicatorsEnabled
            if isGlassOnlyIndicators {
                if dictationIndicatorStyle != .bottomPill {
                    dictationIndicatorStyle = .bottomPill
                }
                if bottomPillLayout != .glass {
                    bottomPillLayout = .glass
                }
                if meetingIndicatorStyle != .screenEdge {
                    meetingIndicatorStyle = .screenEdge
                }
            }
            NotificationCenter.default.post(name: .labsFeatureFlagsChanged, object: nil)
            NotificationCenter.default.post(name: .sentryDiagnosticsConfigurationChanged, object: nil)
        }
    }

    /// Labs beta flag: unlocks #tags and tag controls on meetings.
    /// Off by default; device-local.
    var labsMeetingTagsEnabled: Bool {
        didSet {
            Defaults[.labsMeetingTagsEnabled] = labsMeetingTagsEnabled
            NotificationCenter.default.post(name: .labsFeatureFlagsChanged, object: nil)
            NotificationCenter.default.post(name: .sentryDiagnosticsConfigurationChanged, object: nil)
        }
    }

    /// Labs beta flag: uses per-app audio ownership and speech-gated silence tracking for meeting auto-stop.
    /// Off by default; device-local.
    var labsSmartAutoStopEnabled: Bool {
        didSet {
            Defaults[.labsSmartAutoStopEnabled] = labsSmartAutoStopEnabled
            NotificationCenter.default.post(name: .labsFeatureFlagsChanged, object: nil)
            NotificationCenter.default.post(name: .sentryDiagnosticsConfigurationChanged, object: nil)
        }
    }

    var isGlassOnlyIndicators: Bool {
        IndicatorOffering.isGlassOnly(labsAllIndicatorsEnabled: labsAllIndicatorsEnabled)
    }

    var hasAnyLabsFeatureEnabled: Bool {
        labsAllIndicatorsEnabled || glassPillClearGlass || glassCircleEnabled || liveFieldStreamingEnabled || labsMeetingTagsEnabled || labsSmartAutoStopEnabled
    }

    struct LabsFlagsSnapshot: Equatable, Sendable {
        let allIndicators: Bool
        let clearGlassPill: Bool
        let glassCircle: Bool
        let liveFieldStreaming: Bool
        let meetingTags: Bool
        let smartAutoStop: Bool

        init(
            allIndicators: Bool,
            clearGlassPill: Bool,
            glassCircle: Bool = false,
            liveFieldStreaming: Bool,
            meetingTags: Bool = false,
            smartAutoStop: Bool = false
        ) {
            self.allIndicators = allIndicators
            self.clearGlassPill = clearGlassPill
            self.glassCircle = glassCircle
            self.liveFieldStreaming = liveFieldStreaming
            self.meetingTags = meetingTags
            self.smartAutoStop = smartAutoStop
        }

        var anyEnabled: Bool {
            allIndicators || clearGlassPill || glassCircle || liveFieldStreaming || meetingTags || smartAutoStop
        }
    }

    var currentLabsFlags: LabsFlagsSnapshot {
        LabsFlagsSnapshot(
            allIndicators: labsAllIndicatorsEnabled,
            clearGlassPill: glassPillClearGlass,
            glassCircle: glassCircleEnabled,
            liveFieldStreaming: liveFieldStreamingEnabled,
            meetingTags: labsMeetingTagsEnabled,
            smartAutoStop: labsSmartAutoStopEnabled
        )
    }

    nonisolated static func shouldAutoEnableExtendedTelemetry(
        previous: LabsFlagsSnapshot,
        next: LabsFlagsSnapshot,
        explicitExtendedTelemetryInPatch: Bool,
        analyticsEnabled: Bool,
        hipaaMode: Bool,
        currentExtendedTelemetry: Bool
    ) -> Bool {
        guard !explicitExtendedTelemetryInPatch,
              !hipaaMode,
              analyticsEnabled,
              !currentExtendedTelemetry
        else {
            return false
        }
        return (!previous.allIndicators && next.allIndicators)
            || (!previous.clearGlassPill && next.clearGlassPill)
            || (!previous.glassCircle && next.glassCircle)
            || (!previous.liveFieldStreaming && next.liveFieldStreaming)
            || (!previous.meetingTags && next.meetingTags)
            || (!previous.smartAutoStop && next.smartAutoStop)
    }

    /// True once the toggle has been used on this Mac. Until then the key
    /// is absent and a remote flag may decide.
    var hasExplicitGlassPillClearGlassPreference: Bool {
        Self.hasExplicitGlassPillClearGlassPreference(in: AppDefaults.suite)
    }

    /// Looks in what is stored, not at what `object(forKey:)` answers:
    /// Defaults registers every key's default with the suite, so that
    /// answers `false` for a key nobody has ever written.
    nonisolated static func hasExplicitGlassPillClearGlassPreference(
        in suite: UserDefaults,
        domain: String = AppRuntime.defaultsSuiteName
    ) -> Bool {
        suite.persistentDomain(forName: domain)?["glassPillClearGlass"] != nil
    }

    /// Where the bottom pill sits on its screen, as a fraction (0–1) of the
    /// travel inside the visible frame: (0.5, 0) is bottom-centre, (0, 1) top-left.
    var bottomPillPosition: CGPoint {
        didSet {
            let clamped = BottomPillGeometry.clampedNormalized(bottomPillPosition)
            if clamped != bottomPillPosition {
                bottomPillPosition = clamped
                return
            }
            Defaults[.bottomPillPositionX] = Double(clamped.x)
            Defaults[.bottomPillPositionY] = Double(clamped.y)
        }
    }

    // Glass Orb customization (only read while the Glass Orb style is active).
    var glassOrbSize: GlassOrbSize {
        didSet { Defaults[.glassOrbSize] = glassOrbSize.rawValue }
    }
    var glassOrbTint: GlassOrbTint {
        didSet { Defaults[.glassOrbTint] = glassOrbTint.rawValue }
    }
    /// 0.35–1. The orb's resting opacity; it goes fully opaque on hover.
    var glassOrbOpacity: Double {
        didSet { Defaults[.glassOrbOpacity] = glassOrbOpacity }
    }
    /// Where the orb sits on its screen, as a fraction (0–1) of the travel
    /// inside the visible frame: (0, 0) is bottom-left, (1, 1) top-right.
    var glassOrbPosition: CGPoint {
        didSet {
            Defaults[.glassOrbPositionX] = Double(glassOrbPosition.x)
            Defaults[.glassOrbPositionY] = Double(glassOrbPosition.y)
        }
    }

    // Audio
    var inputDeviceUID: String?          { didSet { Defaults[.inputDeviceUID]           = inputDeviceUID } }
    var followSystemMicrophone: Bool { didSet { Defaults[.followSystemMicrophone] = followSystemMicrophone } }
    var microphonePriorityUIDs: [String] { didSet { Defaults[.microphonePriorityUIDs] = microphonePriorityUIDs } }
    var microphoneDeviceNames: [String: String] { didSet { Defaults[.microphoneDeviceNames] = microphoneDeviceNames } }

    var microphoneSelection: MicrophoneSelection {
        get {
            if let inputDeviceUID { return .device(inputDeviceUID) }
            return followSystemMicrophone ? .systemDefault : .automatic
        }
        set {
            switch newValue {
            case .automatic:
                inputDeviceUID = nil
                followSystemMicrophone = false
            case .systemDefault:
                inputDeviceUID = nil
                followSystemMicrophone = true
            case .device(let uid):
                inputDeviceUID = uid
            }
        }
    }

    func rememberMicrophones(_ devices: [AudioInputDevice]) {
        let priorities = MicrophoneRoutingPolicy.remembering(devices: devices, priorityUIDs: microphonePriorityUIDs)
        if priorities != microphonePriorityUIDs { microphonePriorityUIDs = priorities }
        var names = microphoneDeviceNames
        for device in devices { names[device.id] = device.name }
        if names != microphoneDeviceNames { microphoneDeviceNames = names }
    }

    var hotMicEnabled: Bool {
        didSet {
            Defaults[.hotMicEnabled] = hotMicEnabled
            NotificationCenter.default.post(name: .hotMicEnabledChanged, object: nil)
        }
    }
    var pauseMediaWhileRecording: Bool {
        didSet {
            Defaults[.pauseMediaWhileRecording] = pauseMediaWhileRecording
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var duckSystemAudioWhileRecording: Bool {
        didSet {
            Defaults[.duckSystemAudioWhileRecording] = duckSystemAudioWhileRecording
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var hotWord: String                  { didSet { Defaults[.hotWord]                 = hotWord } }
    var autoLearnVocabularyEnabled: Bool {
        didSet {
            Defaults[.autoLearnVocabularyEnabled] = autoLearnVocabularyEnabled
            NotificationCenter.default.post(name: .autoLearnVocabularyChanged, object: nil)
        }
    }

    var aiCommandsEnabled: Bool {
        didSet {
            Defaults[.aiCommandsEnabled] = aiCommandsEnabled
            NotificationCenter.default.post(name: .aiCommandsChanged, object: nil)
        }
    }

    var aiCommandDefaultBotId: String {
        didSet {
            Defaults[.aiCommandDefaultBotId] = aiCommandDefaultBotId
        }
    }

    var aiCommandDefaultFolder: String {
        didSet {
            Defaults[.aiCommandDefaultFolder] = aiCommandDefaultFolder
        }
    }

    var aiCommandFolderBindingsJSON: String {
        didSet {
            Defaults[.aiCommandFolderBindingsJSON] = aiCommandFolderBindingsJSON
        }
    }

    var aiCommandFolderBindings: [AICommandFolderBinding] {
        get {
            guard let data = aiCommandFolderBindingsJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([AICommandFolderBinding].self, from: data)
            else { return [] }
            return decoded
        }
        set {
            if let encoded = try? JSONEncoder().encode(newValue),
               let json = String(data: encoded, encoding: .utf8)
            {
                aiCommandFolderBindingsJSON = json
            }
        }
    }

    var aiCommandWebhooksJSON: String {
        didSet {
            Defaults[.aiCommandWebhooksJSON] = aiCommandWebhooksJSON
        }
    }

    var aiCommandWebhooks: [CommandWebhookDestination] {
        get {
            guard let data = aiCommandWebhooksJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([CommandWebhookDestination].self, from: data)
            else { return [] }
            return decoded
        }
        set {
            if let encoded = try? JSONEncoder().encode(newValue),
               let json = String(data: encoded, encoding: .utf8)
            {
                aiCommandWebhooksJSON = json
            }
        }
    }

    var writingStyleRulesJSON: String {
        didSet {
            Defaults[.writingStyleRulesJSON] = writingStyleRulesJSON
        }
    }

    var writingStyleRules: [WritingStyleRule] {
        get { WritingStyleRuleEngine.decode(json: writingStyleRulesJSON) }
        set { writingStyleRulesJSON = WritingStyleRuleEngine.encode(newValue) }
    }

    var aiCommandReplyMode: CommandReplyMode {
        didSet {
            Defaults[.aiCommandReplyMode] = aiCommandReplyMode.rawValue
        }
    }

    nonisolated static func normalizedCommandFolderPath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var expanded = (trimmed as NSString).expandingTildeInPath
        while expanded.count > 1, expanded.hasSuffix("/") {
            expanded.removeLast()
        }
        return expanded
    }

    func resolveCommandTarget(
        explicitBotId: String? = nil,
        explicitFolderPath: String? = nil
    ) -> (botId: String, folderPath: String?) {
        let route = resolveCommandRoute(
            prompt: "",
            explicitBotId: explicitBotId,
            explicitFolderPath: explicitFolderPath
        )
        return (route.botId, route.folderPath)
    }

    func resolveCommandRoute(
        prompt: String,
        explicitBotId: String? = nil,
        explicitFolderPath: String? = nil
    ) -> (
        botId: String,
        folderPath: String?,
        effectivePrompt: String,
        matchedWebhook: CommandWebhookDestination?
    ) {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedExplicitFolder = explicitFolderPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDefaultFolder = aiCommandDefaultFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeFolder = (trimmedExplicitFolder?.isEmpty == false)
            ? trimmedExplicitFolder
            : (trimmedDefaultFolder.isEmpty ? nil : trimmedDefaultFolder)
        let webhooks = aiCommandWebhooks.filter { CommandWebhookDestination.isValidID($0.id) }

        if let explicitBotId, !explicitBotId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmedId = explicitBotId.trimmingCharacters(in: .whitespacesAndNewlines)
            return (
                botId: trimmedId,
                folderPath: activeFolder,
                effectivePrompt: trimmedPrompt,
                matchedWebhook: webhooks.first(where: { $0.id == trimmedId })
            )
        }

        if let prefixMatch = CommandSpokenPrefixMatcher.match(prompt: trimmedPrompt, webhooks: webhooks) {
            return (
                botId: prefixMatch.destination.id,
                folderPath: activeFolder,
                effectivePrompt: prefixMatch.strippedPrompt,
                matchedWebhook: prefixMatch.destination
            )
        }

        if let activeFolder {
            let expandedTarget = Self.normalizedCommandFolderPath(activeFolder)
            if !expandedTarget.isEmpty {
                let matched = aiCommandFolderBindings
                    .compactMap { binding -> (AICommandFolderBinding, String)? in
                        let expanded = Self.normalizedCommandFolderPath(binding.folderPath)
                        guard !expanded.isEmpty else { return nil }
                        return (binding, expanded)
                    }
                    .filter { _, expanded in
                        if expanded == "/" {
                            return expandedTarget.hasPrefix("/")
                        }
                        return expandedTarget == expanded || expandedTarget.hasPrefix(expanded + "/")
                    }
                    .max { $0.1.count < $1.1.count }
                if let matched {
                    return (
                        botId: matched.0.botId,
                        folderPath: activeFolder,
                        effectivePrompt: trimmedPrompt,
                        matchedWebhook: webhooks.first(where: { $0.id == matched.0.botId })
                    )
                }
            }
        }

        let fallbackBot = aiCommandDefaultBotId.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedId = fallbackBot.isEmpty ? "claude-code" : fallbackBot
        return (
            botId: resolvedId,
            folderPath: activeFolder,
            effectivePrompt: trimmedPrompt,
            matchedWebhook: webhooks.first(where: { $0.id == resolvedId })
        )
    }
    var lowLatencyMode: Bool {
        didSet {
            Defaults[.lowLatencyMode] = lowLatencyMode
            NotificationCenter.default.post(name: .lowLatencyModeChanged, object: nil)
        }
    }
    // Privacy
    var saveAudioEnabled: Bool           { didSet { Defaults[.saveAudioEnabled]         = saveAudioEnabled } }
    var historyRetentionDays: Int        { didSet { Defaults[.historyRetentionDays]     = historyRetentionDays } }
    var contextMetadataEnabled: Bool {
        didSet {
            Defaults[.contextMetadataEnabled] = contextMetadataEnabled
            NotificationCenter.default.post(name: .contextMetadataEnabledChanged, object: nil)
        }
    }
    var hipaaMode: Bool {
        didSet {
            Defaults[.hipaaMode] = hipaaMode
            if hipaaMode {
                cloudPersonalizationExamplesEnabled = false
                Defaults[.cloudPersonalizationExamplesEnabled] = false
                if extendedTelemetryEnabled {
                    extendedTelemetryEnabled = false
                }
                Defaults[.extendedTelemetryEnabled] = false
            }
            NotificationCenter.default.post(name: .sentryDiagnosticsConfigurationChanged, object: nil)
        }
    }
    var cloudPersonalizationExamplesEnabled: Bool {
        didSet {
            if hipaaMode && cloudPersonalizationExamplesEnabled {
                cloudPersonalizationExamplesEnabled = false
                Defaults[.cloudPersonalizationExamplesEnabled] = false
                return
            }
            Defaults[.cloudPersonalizationExamplesEnabled] = cloudPersonalizationExamplesEnabled
        }
    }
    var effectiveCloudPersonalizationExamplesEnabled: Bool {
        Self.effectiveCloudPersonalizationExamplesConsent(
            explicitConsent: cloudPersonalizationExamplesEnabled,
            hipaaMode: hipaaMode
        )
    }

    // Display
    var pinnedDisplayId: Int?            { didSet { Defaults[.pinnedDisplayId]          = pinnedDisplayId } }

    // Beta
    var betaTesterEnabled: Bool {
        didSet {
            Defaults[.betaTesterEnabled] = betaTesterEnabled
            NotificationCenter.default.post(name: .betaTesterEnabledChanged, object: nil)
        }
    }

    // Misc
    struct LaunchAtLoginAccess: Sendable {
        let read: @Sendable () -> Bool
        let write: @MainActor @Sendable (Bool) -> Void

        /// Registering with Service Management can take seconds; doing it on
        /// the main thread froze the "Open at login" switch. Writes run in
        /// order on their own queue; the stored setting changes at once.
        private static let writeQueue = DispatchQueue(label: "com.resonance.resonant.launch-at-login", qos: .userInitiated)

        static let system = Self(
            // Reads queue behind pending writes, so a status check can't
            // report the state from before the switch was flipped.
            read: { writeQueue.sync { LaunchAtLogin.isEnabled } },
            write: { enabled in
                writeQueue.async {
                    if LaunchAtLogin.isEnabled != enabled {
                        LaunchAtLogin.isEnabled = enabled
                    }
                }
            }
        )
    }

    struct KeychainAccess: Sendable {
        let readAuthSessionOutcome: @Sendable () -> KeychainReadOutcome<KeychainAuthSession>
        let saveAuthSession: @Sendable (KeychainAuthSession?) -> Bool
        let readValueOutcome: @Sendable (String) -> KeychainReadOutcome<String>
        let saveValue: @Sendable (String, String) -> Bool
        let deleteValue: @Sendable (String) -> Bool

        init(
            readAuthSessionOutcome: @escaping @Sendable () -> KeychainReadOutcome<KeychainAuthSession>,
            saveAuthSession: @escaping @Sendable (KeychainAuthSession?) -> Bool,
            readValueOutcome: @escaping @Sendable (String) -> KeychainReadOutcome<String>,
            saveValue: @escaping @Sendable (String, String) -> Bool,
            deleteValue: @escaping @Sendable (String) -> Bool
        ) {
            self.readAuthSessionOutcome = readAuthSessionOutcome
            self.saveAuthSession = saveAuthSession
            self.readValueOutcome = readValueOutcome
            self.saveValue = saveValue
            self.deleteValue = deleteValue
        }

        init(
            readAuthSession: @escaping @Sendable () -> KeychainAuthSession?,
            saveAuthSession: @escaping @Sendable (KeychainAuthSession?) -> Bool,
            readValue: @escaping @Sendable (String) -> String?,
            saveValue: @escaping @Sendable (String, String) -> Bool,
            deleteValue: @escaping @Sendable (String) -> Bool
        ) {
            self.readAuthSessionOutcome = {
                readAuthSession().map { .found($0) } ?? .notFound
            }
            self.saveAuthSession = saveAuthSession
            self.readValueOutcome = { key in
                readValue(key).map { .found($0) } ?? .notFound
            }
            self.saveValue = saveValue
            self.deleteValue = deleteValue
        }

        static let system = Self(
            readAuthSessionOutcome: { SettingsManager.readAuthSessionOutcomeFromKeychain() },
            saveAuthSession: { KeychainHelper.saveAuthSession($0) },
            readValueOutcome: { SettingsManager.readStringOutcomeFromKeychain(key: $0) },
            saveValue: { KeychainHelper.save(key: $0, value: $1) },
            deleteValue: { KeychainHelper.delete(key: $0) }
        )
    }

    /// Serializes Keychain mutations across MainActor setters and background
    /// migration tasks so an older migration can never overwrite a newer write.
    private nonisolated final class RevisionedWriteGate: @unchecked Sendable {
        private let lock = NSLock()
        private var latestCommittedRevision: UInt64 = 0

        func commit(revision: UInt64, operation: () -> Bool) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if revision > latestCommittedRevision {
                latestCommittedRevision = revision
            }
            return operation()
        }

        func migrateIfUnchanged(expectedRevision: UInt64, operation: () -> Bool) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard latestCommittedRevision == expectedRevision else { return false }
            return operation()
        }
    }

    @ObservationIgnored private let launchAtLoginAccess: LaunchAtLoginAccess
    @ObservationIgnored private let keychainAccess: KeychainAccess
    @ObservationIgnored private let authSessionWriteGate = RevisionedWriteGate()
    @ObservationIgnored private let meetingWebhookSecretWriteGate = RevisionedWriteGate()
    @ObservationIgnored private var launchAtLoginRevision: UInt64 = 0
    @ObservationIgnored private var isApplyingLaunchAtLoginStatus = false

    var launchAtLogin: Bool {
        didSet {
            launchAtLoginRevision &+= 1
            Defaults[.launchAtLogin] = launchAtLogin
            if !isApplyingLaunchAtLoginStatus {
                launchAtLoginAccess.write(launchAtLogin)
            }
        }
    }
    var showInDock: Bool {
        didSet {
            Defaults[.showInDock] = showInDock
            NotificationCenter.default.post(name: .showInDockChanged, object: nil)
        }
    }
    var crashDiagnosticsEnabled: Bool {
        didSet {
            Defaults[.crashDiagnosticsEnabled] = crashDiagnosticsEnabled
            NotificationCenter.default.post(name: .sentryDiagnosticsConfigurationChanged, object: nil)
        }
    }
    var analyticsEnabled: Bool {
        didSet {
            Defaults[.analyticsEnabled] = analyticsEnabled
            if !analyticsEnabled {
                if extendedTelemetryEnabled {
                    extendedTelemetryEnabled = false
                }
                Defaults[.extendedTelemetryEnabled] = false
            }
            NotificationCenter.default.post(name: .sentryDiagnosticsConfigurationChanged, object: nil)
        }
    }
    var extendedTelemetryEnabled: Bool {
        didSet {
            if hipaaMode || !analyticsEnabled {
                if extendedTelemetryEnabled {
                    extendedTelemetryEnabled = false
                }
                Defaults[.extendedTelemetryEnabled] = false
                return
            }
            Defaults[.extendedTelemetryEnabled] = extendedTelemetryEnabled
            NotificationCenter.default.post(name: .sentryDiagnosticsConfigurationChanged, object: nil)
        }
    }
    var effectiveExtendedTelemetryEnabled: Bool {
        extendedTelemetryEnabled && analyticsEnabled && !hipaaMode
    }
    var authToken: String? {
        didSet {
            guard !isApplyingHydratedAuthSession else { return }
            authSessionMutationRevision &+= 1
            hasExplicitAuthSessionMutation = true
            hasHydratedPersistedAuthState = true
            authHydrationStatus = .authoritative
            persistAuthSession()
        }
    }
    var cloudAuthToken: String? {
        didSet {
            guard !isApplyingHydratedAuthSession else { return }
            authSessionMutationRevision &+= 1
            hasExplicitAuthSessionMutation = true
            hasHydratedPersistedAuthState = true
            authHydrationStatus = .authoritative
            persistAuthSession()
        }
    }
    var refreshToken: String? {
        didSet {
            guard !isApplyingHydratedAuthSession else { return }
            authSessionMutationRevision &+= 1
            hasExplicitAuthSessionMutation = true
            hasHydratedPersistedAuthState = true
            authHydrationStatus = .authoritative
            persistAuthSession()
        }
    }
    var userId: String?                  { didSet { Defaults[.userId]                   = userId } }
    var userEmail: String?               { didSet { Defaults[.userEmail]               = userEmail } }
    var userDisplayName: String?         { didSet { Defaults[.userDisplayName]         = userDisplayName?.trimmedNilIfEmpty } }
    var userAvatarURL: String?           { didSet { Defaults[.userAvatarURL]           = userAvatarURL?.trimmedNilIfEmpty } }
    var postHogSettingsURL: String?      { didSet { Defaults[.postHogSettingsURL]      = postHogSettingsURL } }

    // UI State
    var feedBannerDismissed: Bool        { didSet { Defaults[.feedBannerDismissed]     = feedBannerDismissed } }
    var memoBannerDismissed: Bool        { didSet { Defaults[.memoBannerDismissed]     = memoBannerDismissed } }
    var journalBannerDismissed: Bool     { didSet { Defaults[.journalBannerDismissed]  = journalBannerDismissed } }
    var smartLinksIntroSeen: Bool        { didSet { Defaults[.smartLinksIntroSeen]     = smartLinksIntroSeen } }
    var memosIntroSeen: Bool             { didSet { Defaults[.memosIntroSeen]          = memosIntroSeen } }
    var journalIntroSeen: Bool           { didSet { Defaults[.journalIntroSeen]        = journalIntroSeen } }
    var journalRedesignEnabled: Bool     { didSet { Defaults[.journalRedesignEnabled]  = journalRedesignEnabled } }
    var proIntroSeen: Bool               { didSet { Defaults[.proIntroSeen]            = proIntroSeen } }
    var progressionIntroSeen: Bool      { didSet { Defaults[.progressionIntroSeen]   = progressionIntroSeen } }
    var dictionaryIntroSeen: Bool       { didSet { Defaults[.dictionaryIntroSeen]    = dictionaryIntroSeen } }
    var hasUsedTrial: Bool               { didSet { Defaults[.hasUsedTrial]             = hasUsedTrial } }
    var archiveInfoSeen: Bool            { didSet { Defaults[.archiveInfoSeen]          = archiveInfoSeen } }
    var welcomeCardsDismissed: [String]  { didSet { Defaults[.welcomeCardsDismissed]    = welcomeCardsDismissed } }

    // Meetings
    var meetingRecordingEnabled: Bool {
        didSet {
            Defaults[.meetingRecordingEnabled] = meetingRecordingEnabled
            NotificationCenter.default.post(name: .meetingRecordingEnabledChanged, object: nil)
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingJoinPromptEnabled: Bool {
        didSet {
            Defaults[.meetingJoinPromptEnabled] = meetingJoinPromptEnabled
            NotificationCenter.default.post(name: .meetingJoinPromptEnabledChanged, object: nil)
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingAutoStartEnabled: Bool {
        didSet {
            Defaults[.meetingAutoStartEnabled] = meetingAutoStartEnabled
            NotificationCenter.default.post(name: .meetingAutoStartEnabledChanged, object: nil)
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingAutoStopEnabled: Bool {
        didSet {
            Defaults[.meetingAutoStopEnabled] = meetingAutoStopEnabled
            NotificationCenter.default.post(name: .meetingAutoStopEnabledChanged, object: nil)
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingScreenContextEnabled: Bool {
        didSet {
            Defaults[.meetingScreenContextEnabled] = meetingScreenContextEnabled
            NotificationCenter.default.post(name: .meetingScreenContextChanged, object: nil)
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingScreenContextMode: String {
        didSet {
            Defaults[.meetingScreenContextMode] = meetingScreenContextMode
            NotificationCenter.default.post(name: .meetingScreenContextChanged, object: nil)
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingScreenContextVisualAI: String {
        didSet {
            Defaults[.meetingScreenContextVisualAI] = meetingScreenContextVisualAI
            NotificationCenter.default.post(name: .meetingScreenContextChanged, object: nil)
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingScreenContextSaveThumbnails: Bool {
        didSet {
            Defaults[.meetingScreenContextSaveThumbnails] = meetingScreenContextSaveThumbnails
            NotificationCenter.default.post(name: .meetingScreenContextChanged, object: nil)
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingUseCalendarHints: Bool {
        didSet {
            Defaults[.meetingUseCalendarHints] = meetingUseCalendarHints
            NotificationCenter.default.post(name: .meetingCalendarHintsEnabledChanged, object: nil)
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingSaveAudio: Bool {
        didSet {
            Defaults[.meetingSaveAudio] = meetingSaveAudio
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingVoiceprintLearningEnabled: Bool {
        didSet {
            Defaults[.meetingVoiceprintLearningEnabled] = meetingVoiceprintLearningEnabled
        }
    }
    var meetingUseSelectedMicrophone: Bool {
        didSet {
            Defaults[.meetingUseSelectedMicrophone] = meetingUseSelectedMicrophone
        }
    }
    var meetingProcessScopedTapsEnabled: Bool {
        didSet {
            Defaults[.meetingProcessScopedTapsEnabled] = meetingProcessScopedTapsEnabled
        }
    }
    var meetingTranscriptionBackend: MeetingBackendKind {
        didSet {
            Defaults[.meetingTranscriptionBackend] = meetingTranscriptionBackend.rawValue
        }
    }
    var meetingEnhancementMode: MeetingEnhancementMode {
        didSet {
            Defaults[.meetingEnhancementMode] = meetingEnhancementMode.rawValue
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingDefaultTemplateID: String {
        didSet {
            Defaults[.meetingDefaultTemplateID] = meetingDefaultTemplateID
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingAutoOpenEnhancedNotes: Bool {
        didSet {
            Defaults[.meetingAutoOpenEnhancedNotes] = meetingAutoOpenEnhancedNotes
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingAutoOpenFloatingNotes: Bool {
        didSet {
            Defaults[.meetingAutoOpenFloatingNotes] = meetingAutoOpenFloatingNotes
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingAutoOpenLiveNotes: Bool {
        didSet {
            Defaults[.meetingAutoOpenLiveNotes] = meetingAutoOpenLiveNotes
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    /// Where a recording meeting shows itself: the right-edge tab or the notch.
    /// A display preference for this Mac, so it doesn't roam with the workspace.
    var meetingIndicatorStyle: MeetingIndicatorStyle {
        didSet {
            let offered = IndicatorOffering.meetingStyle(
                meetingIndicatorStyle,
                labsAllIndicatorsEnabled: labsAllIndicatorsEnabled
            )
            guard meetingIndicatorStyle == offered else {
                meetingIndicatorStyle = offered
                return
            }
            Defaults[.meetingIndicatorStyle] = meetingIndicatorStyle.rawValue
            guard meetingIndicatorStyle != oldValue else { return }
            NotificationCenter.default.post(name: .meetingIndicatorStyleChanged, object: nil)
        }
    }
    var meetingWebhookURL: String {
        didSet {
            Defaults[.meetingWebhookURL] = meetingWebhookURL
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingWebhookEnabled: Bool {
        didSet {
            Defaults[.meetingWebhookEnabled] = meetingWebhookEnabled
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingTranscriptEmailEnabled: Bool {
        didSet {
            Defaults[.meetingTranscriptEmailEnabled] = meetingTranscriptEmailEnabled
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingWebhookSecret: String {
        didSet {
            guard !isNormalizingMeetingWebhookSecret else { return }
            meetingWebhookSecretMutationRevision &+= 1
            hasExplicitMeetingWebhookSecretMutation = true
            hasHydratedMeetingWebhookSecret = true
            meetingWebhookSecretHydrationStatus = .authoritative
            persistMeetingWebhookSecret()
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
    }
    var meetingTimelineHiddenEventIDs: [String] {
        didSet {
            Defaults[.meetingTimelineHiddenEventIDs] = meetingTimelineHiddenEventIDs
        }
    }
    var meetingTimelineIgnoredEventIDs: [String] {
        didSet {
            Defaults[.meetingTimelineIgnoredEventIDs] = meetingTimelineIgnoredEventIDs
        }
    }
    var meetingTimelineAutoRecordEventIDs: [String] {
        didSet {
            Defaults[.meetingTimelineAutoRecordEventIDs] = meetingTimelineAutoRecordEventIDs
            NotificationCenter.default.post(name: .meetingTimelineAutoRecordEventIDsChanged, object: nil)
        }
    }

    // Sidebar UI preferences
    var sidebarCollapsedSections: [String] {
        didSet {
            Defaults[.sidebarCollapsedSections] = sidebarCollapsedSections
        }
    }
    var sidebarHiddenShortcuts: [String] {
        didSet {
            Defaults[.sidebarHiddenShortcuts] = sidebarHiddenShortcuts
        }
    }

    // Apple Notes meeting backup
    nonisolated static let defaultAppleNotesFolderName = "Resonant Meetings"

    var appleNotesSyncEnabled: Bool {
        didSet {
            Defaults[.appleNotesSyncEnabled] = appleNotesSyncEnabled
            NotificationCenter.default.post(name: .appleNotesSyncSettingsChanged, object: nil)
        }
    }
    var appleNotesFolderName: String {
        didSet {
            Defaults[.appleNotesFolderName] = appleNotesFolderName
            NotificationCenter.default.post(name: .appleNotesSyncSettingsChanged, object: nil)
        }
    }
    var appleNotesAccountName: String {
        didSet {
            Defaults[.appleNotesAccountName] = appleNotesAccountName
            NotificationCenter.default.post(name: .appleNotesSyncSettingsChanged, object: nil)
        }
    }
    var appleNotesIncludeTranscript: Bool {
        didSet {
            Defaults[.appleNotesIncludeTranscript] = appleNotesIncludeTranscript
            NotificationCenter.default.post(name: .appleNotesSyncSettingsChanged, object: nil)
        }
    }

    /// Trimmed folder name guaranteed to be non-empty.
    var resolvedAppleNotesFolderName: String {
        let trimmed = appleNotesFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultAppleNotesFolderName : trimmed
    }

    /// Trimmed account name, or `nil` when targeting Apple Notes's default account.
    var resolvedAppleNotesAccountName: String? {
        let trimmed = appleNotesAccountName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MCP
    var mcpServerEnabled: Bool {
        didSet {
            Defaults[.mcpServerEnabled] = mcpServerEnabled
            NotificationCenter.default.post(name: .mcpServerEnabledChanged, object: nil)
        }
    }
    var remoteMCPEnabled: Bool {
        didSet {
            Defaults[.remoteMCPEnabled] = remoteMCPEnabled
            NotificationCenter.default.post(name: .remoteMCPSettingsChanged, object: nil)
        }
    }
    var remoteMCPMode: String {
        didSet {
            Defaults[.remoteMCPMode] = remoteMCPMode
            NotificationCenter.default.post(name: .remoteMCPSettingsChanged, object: nil)
        }
    }
    var remoteMCPCustomURL: String {
        didSet {
            Defaults[.remoteMCPCustomURL] = remoteMCPCustomURL
            NotificationCenter.default.post(name: .remoteMCPSettingsChanged, object: nil)
        }
    }
    var remoteMCPSecretPathEnabled: Bool {
        didSet {
            Defaults[.remoteMCPSecretPathEnabled] = remoteMCPSecretPathEnabled
            NotificationCenter.default.post(name: .remoteMCPSettingsChanged, object: nil)
        }
    }

    // Local API
    var localAPIEnabled: Bool {
        didSet {
            Defaults[.localAPIEnabled] = localAPIEnabled
            NotificationCenter.default.post(name: .localAPIEnabledChanged, object: nil)
        }
    }

    // Local Offline iPhone P2P Sync
    var localPhoneSyncEnabled: Bool {
        didSet {
            Defaults[.localPhoneSyncEnabled] = localPhoneSyncEnabled
            NotificationCenter.default.post(name: .localPhoneSyncEnabledChanged, object: nil)
        }
    }

    var aiProcessingMode: String {
        didSet { Defaults[.aiProcessingMode] = aiProcessingMode }
    }
    var aiDictationCleanupEnabled: Bool {
        didSet { Defaults[.aiDictationCleanupEnabled] = aiDictationCleanupEnabled }
    }
    var memoryAIExtractionEnabled: Bool {
        didSet { Defaults[.memoryAIExtractionEnabled] = memoryAIExtractionEnabled }
    }
    var aiUseCLIInAuto: Bool {
        didSet { Defaults[.aiUseCLIInAuto] = aiUseCLIInAuto }
    }
    var aiBYOKProvider: String {
        didSet { Defaults[.aiBYOKProvider] = aiBYOKProvider }
    }
    var aiBYOKModel: String {
        didSet { Defaults[.aiBYOKModel] = aiBYOKModel }
    }
    var aiBYOKBaseURL: String {
        didSet { Defaults[.aiBYOKBaseURL] = aiBYOKBaseURL }
    }
    var aiPreferredCLI: String {
        didSet { Defaults[.aiPreferredCLI] = aiPreferredCLI }
    }
    private nonisolated static func byokAPIKeyKey(for provider: AIBYOKProvider, customOrigin: String?) -> String? {
        switch provider {
        case .anthropic, .openai, .gemini, .openrouter:
            return "aiBYOKAPIKey.\(provider.rawValue)"
        case .custom:
            guard let customOrigin else { return nil }
            return "aiBYOKAPIKey.custom.\(customOrigin)"
        }
    }

    func byokAPIKey(for provider: AIBYOKProvider, customBaseURL: String? = nil) -> String {
        let resolvedCustomOrigin = provider == .custom
            ? LocalAIMeetingRefiner.endpointOrigin(of: customBaseURL ?? aiBYOKBaseURL)
            : nil
        guard let key = Self.byokAPIKeyKey(for: provider, customOrigin: resolvedCustomOrigin) else {
            return ""
        }
        return readKeychainSecret(forKey: key) ?? ""
    }

    func setBYOKAPIKey(_ value: String, for provider: AIBYOKProvider, customBaseURL: String? = nil) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCustomOrigin = provider == .custom
            ? LocalAIMeetingRefiner.endpointOrigin(of: customBaseURL ?? aiBYOKBaseURL)
            : nil
        if trimmed.isEmpty {
            if let key = Self.byokAPIKeyKey(for: provider, customOrigin: resolvedCustomOrigin) {
                _ = keychainAccess.deleteValue(key)
            }
            if provider == .custom {
                _ = keychainAccess.deleteValue("aiBYOKAPIKey.custom")
            }
            if provider == aiBYOKProviderEnum {
                _ = keychainAccess.deleteValue(Self.legacyBYOKAPIKeyKey)
            }
            return
        }
        guard let key = Self.byokAPIKeyKey(for: provider, customOrigin: resolvedCustomOrigin) else {
            return
        }
        _ = keychainAccess.saveValue(key, trimmed)
    }

    var aiBYOKAPIKey: String {
        get { byokAPIKey(for: aiBYOKProviderEnum) }
        set { setBYOKAPIKey(newValue, for: aiBYOKProviderEnum) }
    }
    private nonisolated static let legacyBYOKAPIKeyKey = "aiBYOKAPIKey"

    var aiProcessingModeEnum: AIProcessingMode {
        AIProcessingMode(rawValue: aiProcessingMode) ?? .auto
    }

    var aiBYOKProviderEnum: AIBYOKProvider {
        AIBYOKProvider(rawValue: aiBYOKProvider) ?? .anthropic
    }

    var aiPreferredCLIEnum: AISubscriptionCLI {
        AISubscriptionCLI(rawValue: aiPreferredCLI) ?? .auto
    }

    // BYOK
    /*
    var byokEnabled: Bool {
        didSet { Defaults[.byokEnabled] = byokEnabled }
    }
    var byokProvider: BYOKProvider {
        didSet { Defaults[.byokProvider] = byokProvider.rawValue }
    }
    var byokAPIKey: String {
        get { KeychainHelper.read(key: Self.byokAPIKeyKey) ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                KeychainHelper.delete(key: Self.byokAPIKeyKey)
            } else {
                KeychainHelper.save(key: Self.byokAPIKeyKey, value: trimmed)
            }
        }
    }
    private static let byokAPIKeyKey = "byokAPIKey"
    */

    nonisolated static let meetingWebhookSecretKey = "meetingWebhookSecret"
    @ObservationIgnored private var isNormalizingMeetingWebhookSecret = false
    @ObservationIgnored private var authSessionMutationRevision: UInt64 = 0
    @ObservationIgnored private var isApplyingHydratedAuthSession = false
    @ObservationIgnored private var hasExplicitAuthSessionMutation = false
    @ObservationIgnored private var hasHydratedPersistedAuthState = false
    @ObservationIgnored private(set) var authHydrationStatus: CredentialHydrationStatus = .pending
    @ObservationIgnored private var persistedAuthHydrationTask: Task<Void, Never>?
    @ObservationIgnored private var meetingWebhookSecretMutationRevision: UInt64 = 0
    @ObservationIgnored private var hasExplicitMeetingWebhookSecretMutation = false
    @ObservationIgnored private var hasHydratedMeetingWebhookSecret = false
    @ObservationIgnored private(set) var meetingWebhookSecretHydrationStatus: CredentialHydrationStatus = .pending
    @ObservationIgnored private var meetingWebhookSecretHydrationTask: Task<Void, Never>?

    var hasAuthoritativeAuthHydration: Bool {
        authHydrationStatus == .authoritative
    }

    // Ambient context
    var ambientContextEnabled: Bool {
        didSet {
            Defaults[.ambientContextEnabled] = ambientContextEnabled
            NotificationCenter.default.post(name: .ambientContextEnabledChanged, object: nil)
        }
    }
    var ambientExcludedBundleIds: [String] {
        didSet { Defaults[.ambientExcludedBundleIds] = ambientExcludedBundleIds }
    }

    init(
        launchAtLoginAccess: LaunchAtLoginAccess = .system,
        keychainAccess: KeychainAccess = .system
    ) {
        self.launchAtLoginAccess = launchAtLoginAccess
        self.keychainAccess = keychainAccess
        let initialHIPAAMode = Defaults[.hipaaMode]
        let initialAnalyticsEnabled = Defaults[.analyticsEnabled]
        let initialExtendedTelemetryEnabled = Defaults[.extendedTelemetryEnabled] && initialAnalyticsEnabled && !initialHIPAAMode
        if Defaults[.extendedTelemetryEnabled] != initialExtendedTelemetryEnabled {
            Defaults[.extendedTelemetryEnabled] = initialExtendedTelemetryEnabled
        }
        let initialLabsAllIndicatorsEnabled = Defaults[.labsAllIndicatorsEnabled]
        let initialCloudPersonalizationExamplesEnabled =
            Self.normalizeStoredCloudPersonalizationExamplesConsent()
        let initialHotkeyTrigger = Self.normalizedHotkeyPrimary(
            HotkeyTrigger(rawValue: Defaults[.hotkeyTrigger]) ?? .fn
        )
        let initialHotkeyAlternateTriggers = Self.normalizedHotkeyAlternates(
            Defaults[.hotkeyAlternateTriggers].compactMap(HotkeyTrigger.init(rawValue:)),
            excluding: initialHotkeyTrigger
        )
        onboardingCompleted      = Defaults[.onboardingCompleted]
        hotkeyTrigger            = initialHotkeyTrigger
        hotkeyAlternateTriggers  = initialHotkeyAlternateTriggers
        if Defaults[.hotkeyTrigger] != initialHotkeyTrigger.rawValue {
            Defaults[.hotkeyTrigger] = initialHotkeyTrigger.rawValue
        }
        let normalizedAlternateRawValues = initialHotkeyAlternateTriggers.map(\.rawValue)
        if Defaults[.hotkeyAlternateTriggers] != normalizedAlternateRawValues {
            Defaults[.hotkeyAlternateTriggers] = normalizedAlternateRawValues
        }
        hotkeyMode               = (HotkeyMode(rawValue: Defaults[.hotkeyMode]) ?? .hold).normalized
        hotkeyHoldLockEnabled    = Defaults[.hotkeyHoldLockEnabled]
        hotkeyDoubleTapLockEnabled = Defaults[.hotkeyDoubleTapLockEnabled]
        selectedModelId          = Defaults[.selectedModelId]
        transcriptionLanguage   = Defaults[.transcriptionLanguage]
        let initialPrimedLanguages = Self.normalizePrimedLanguages(Defaults[.primedLanguages])
        primedLanguages          = initialPrimedLanguages
        if Defaults[.primedLanguages] != initialPrimedLanguages {
            Defaults[.primedLanguages] = initialPrimedLanguages
        }
        removeFillersEnabled             = Defaults[.removeFillersEnabled]
        removeFalseStartsEnabled         = Defaults[.removeFalseStartsEnabled]
        localDisfluencyClassifierEnabled = Defaults[.localDisfluencyClassifierEnabled]
        itnEnabled               = Defaults[.itnEnabled]
        vocabularyBoostEnabled   = Defaults[.vocabularyBoostEnabled]
        dictationFinishingMode = DictationFinishingMode(rawValue: Defaults[.dictationFinishingMode]) ?? .balanced
        liveTranscriptPreviewEnabled = Defaults[.liveTranscriptPreviewEnabled]
        liveFieldStreamingEnabled = Defaults[.liveFieldStreamingEnabled]
        memoLiveTranscriptPreviewEnabled = Defaults[.memoLiveTranscriptPreviewEnabled]
        autoPunctuationEnabled   = Defaults[.autoPunctuationEnabled]
        bulletPointsEnabled      = Defaults[.bulletPointsEnabled]
        cloudProcessingEnabled   = Defaults[.cloudProcessingEnabled]
        polishLevelChat          = DictationPolishLevel(rawValue: Defaults[.polishLevelChat]) ?? .clean
        polishLevelEmail         = DictationPolishLevel(rawValue: Defaults[.polishLevelEmail]) ?? .clean
        polishLevelOther         = DictationPolishLevel(rawValue: Defaults[.polishLevelOther]) ?? .clean
        journalSummarizationEnabled = Defaults[.journalSummarizationEnabled]
        meetingSummarizationEnabled = Defaults[.meetingSummarizationEnabled]
        meetingSummaryStyle = MeetingSummaryStyle(rawValue: Defaults[.meetingSummaryStyle]) ?? .detailedNotes
        localAIRefinementEnabled = Defaults[.localAIRefinementEnabled]
        localAIProviderPreset = Defaults[.localAIProviderPreset]
        localAIEndpointURL = Defaults[.localAIEndpointURL]
        localAIModelName = Defaults[.localAIModelName]
        aiProcessingMode = Defaults[.aiProcessingMode]
        aiDictationCleanupEnabled = Defaults[.aiDictationCleanupEnabled]
        memoryAIExtractionEnabled = Defaults[.memoryAIExtractionEnabled]
        aiUseCLIInAuto = Defaults[.aiUseCLIInAuto]
        aiBYOKProvider = Defaults[.aiBYOKProvider]
        aiBYOKModel = Defaults[.aiBYOKModel]
        aiBYOKBaseURL = Defaults[.aiBYOKBaseURL]
        aiPreferredCLI = Defaults[.aiPreferredCLI]
        peopleGravatarLookupEnabled = Defaults[.peopleGravatarLookupEnabled]
        selectionTransformEnabled = Defaults[.selectionTransformEnabled]
        autoPasteEnabled         = Defaults[.autoPasteEnabled]
        copyToClipboardEnabled   = Defaults[.copyToClipboardEnabled]
        autoSendEnabled          = Defaults[.autoSendEnabled]
        pasteDeliveryMode        = PasteDeliveryMode(rawValue: Defaults[.pasteDeliveryMode]) ?? .automatic
        emailSignatureEnabled    = Defaults[.emailSignatureEnabled]
        emailSignoffName         = Defaults[.emailSignoffName]
        overlayMode              = OverlayMode(rawValue: Defaults[.overlayMode]) ?? .notch
        soundsEnabled            = Defaults[.soundsEnabled]
        soundsVolume             = Defaults[.soundsVolume]

        notchIdleVisible         = Defaults[.notchIdleVisible]
        notchHidden              = Defaults[.notchHidden]
        labsAllIndicatorsEnabled = initialLabsAllIndicatorsEnabled
        labsMeetingTagsEnabled   = Defaults[.labsMeetingTagsEnabled]
        labsSmartAutoStopEnabled = Defaults[.labsSmartAutoStopEnabled]
        let storedLegacyAtBottom = AppDefaults.suite.object(forKey: "dictationIndicatorAtBottom") as? Bool
        let storedIndicatorStyleRaw = Defaults[.dictationIndicatorStyle]
        let resolvedIndicatorStyle = Self.resolvedInitialDictationIndicatorStyle(
            storedStyleRaw: storedIndicatorStyleRaw,
            storedLegacyAtBottom: storedLegacyAtBottom
        )
        // What you had picked before this version is kept aside, once, so it
        // can come back if the other indicators do.
        Self.rememberIndicatorChoicesBeforeGlass(
            style: storedIndicatorStyleRaw.isEmpty ? resolvedIndicatorStyle.rawValue : storedIndicatorStyleRaw,
            labsAllIndicatorsEnabled: initialLabsAllIndicatorsEnabled
        )
        let offeredIndicatorStyle = IndicatorOffering.dictationStyle(
            resolvedIndicatorStyle,
            labsAllIndicatorsEnabled: initialLabsAllIndicatorsEnabled
        )
        dictationIndicatorStyle = offeredIndicatorStyle
        dictationIndicatorAtBottom = (offeredIndicatorStyle == .bottomPill)
        recoverableDictationIssueNoticesEnabled = Defaults[.recoverableDictationIssueNoticesEnabled]
        dictationOrbHue          = Defaults[.dictationOrbHue]
        bottomPillLayout         = IndicatorOffering.pillLayout(
            BottomPillLayout(rawValue: Defaults[.bottomPillLayout]) ?? .classic,
            labsAllIndicatorsEnabled: initialLabsAllIndicatorsEnabled
        )
        bottomPillPosition       = BottomPillGeometry.clampedNormalized(
            CGPoint(x: Defaults[.bottomPillPositionX], y: Defaults[.bottomPillPositionY])
        )
        glassPillClearGlass      = Defaults[.glassPillClearGlass]
        glassCircleEnabled       = Defaults[.glassCircleEnabled]
        glassCirclePosition      = GlassOrbGeometry.clampedNormalized(
            CGPoint(x: Defaults[.glassCirclePositionX], y: Defaults[.glassCirclePositionY])
        )
        glassCircleDisplayID     = Defaults[.glassCircleDisplayID]
        glassCircleHideWhenIdle  = Defaults[.glassCircleHideWhenIdle]
        glassCirclePositionPinned = Defaults[.glassCirclePositionPinned]
        glassOrbSize             = GlassOrbSize(rawValue: Defaults[.glassOrbSize]) ?? .medium
        glassOrbTint             = GlassOrbTint(rawValue: Defaults[.glassOrbTint]) ?? .clear
        glassOrbOpacity          = GlassOrbGeometry.clampedOpacity(Defaults[.glassOrbOpacity])
        glassOrbPosition         = GlassOrbGeometry.clampedNormalized(
            CGPoint(x: Defaults[.glassOrbPositionX], y: Defaults[.glassOrbPositionY])
        )
        let restoredMicrophoneUID = MicrophoneRoutingPolicy.restoredSelection(
            selectedUID: Defaults[.inputDeviceUID],
            clamshellUID: Defaults[.clamshellMicSwitchedToUID],
            previousUID: Defaults[.clamshellMicPreSwitchUID]
        )
        inputDeviceUID = restoredMicrophoneUID
        Defaults[.inputDeviceUID] = restoredMicrophoneUID
        Defaults[.clamshellMicSwitchedToUID] = nil
        Defaults[.clamshellMicPreSwitchUID] = nil
        followSystemMicrophone = Defaults[.followSystemMicrophone]
        microphonePriorityUIDs = Defaults[.microphonePriorityUIDs]
        microphoneDeviceNames = Defaults[.microphoneDeviceNames]
        hotMicEnabled            = Defaults[.hotMicEnabled]
        pauseMediaWhileRecording = Defaults[.pauseMediaWhileRecording]
        duckSystemAudioWhileRecording = Defaults[.duckSystemAudioWhileRecording]
        hotWord                  = Defaults[.hotWord]
        autoLearnVocabularyEnabled = Defaults[.autoLearnVocabularyEnabled]
        aiCommandsEnabled          = Defaults[.aiCommandsEnabled]
        aiCommandDefaultBotId      = Defaults[.aiCommandDefaultBotId]
        aiCommandDefaultFolder     = Defaults[.aiCommandDefaultFolder]
        aiCommandFolderBindingsJSON = Defaults[.aiCommandFolderBindingsJSON]
        aiCommandWebhooksJSON      = Defaults[.aiCommandWebhooksJSON]
        writingStyleRulesJSON      = Defaults[.writingStyleRulesJSON]
        aiCommandReplyMode         = CommandReplyMode(rawValue: Defaults[.aiCommandReplyMode]) ?? .adaptive
        lowLatencyMode           = Defaults[.lowLatencyMode]
        saveAudioEnabled         = Defaults[.saveAudioEnabled]
        historyRetentionDays     = Defaults[.historyRetentionDays]
        contextMetadataEnabled   = Defaults[.contextMetadataEnabled]
        hipaaMode                = initialHIPAAMode
        cloudPersonalizationExamplesEnabled = initialCloudPersonalizationExamplesEnabled
        pinnedDisplayId          = Defaults[.pinnedDisplayId]
        betaTesterEnabled        = Defaults[.betaTesterEnabled]
        launchAtLogin            = Defaults[.launchAtLogin]
        showInDock               = Defaults[.showInDock]
        crashDiagnosticsEnabled  = Defaults[.crashDiagnosticsEnabled]
        analyticsEnabled         = initialAnalyticsEnabled
        extendedTelemetryEnabled = initialExtendedTelemetryEnabled
        authToken                = nil
        cloudAuthToken           = nil
        refreshToken             = nil
        userId                   = Defaults[.userId]
        userEmail                = Defaults[.userEmail]
        userDisplayName          = Defaults[.userDisplayName]
        userAvatarURL            = Defaults[.userAvatarURL]
        postHogSettingsURL       = Defaults[.postHogSettingsURL]
        feedBannerDismissed      = Defaults[.feedBannerDismissed]
        memoBannerDismissed      = Defaults[.memoBannerDismissed]
        journalBannerDismissed   = Defaults[.journalBannerDismissed]
        smartLinksIntroSeen      = Defaults[.smartLinksIntroSeen]
        memosIntroSeen           = Defaults[.memosIntroSeen]
        journalIntroSeen         = Defaults[.journalIntroSeen]
        journalRedesignEnabled   = Defaults[.journalRedesignEnabled]
        proIntroSeen             = Defaults[.proIntroSeen]
        progressionIntroSeen    = Defaults[.progressionIntroSeen]
        dictionaryIntroSeen     = Defaults[.dictionaryIntroSeen]
        hasUsedTrial             = Defaults[.hasUsedTrial]
        archiveInfoSeen          = Defaults[.archiveInfoSeen]
        welcomeCardsDismissed    = Defaults[.welcomeCardsDismissed]
        meetingRecordingEnabled  = Defaults[.meetingRecordingEnabled]
        meetingJoinPromptEnabled = Defaults[.meetingJoinPromptEnabled]
        meetingAutoStartEnabled  = Defaults[.meetingAutoStartEnabled]
        meetingAutoStopEnabled   = Defaults[.meetingAutoStopEnabled]
        meetingScreenContextEnabled = Defaults[.meetingScreenContextEnabled]
        meetingScreenContextMode = Defaults[.meetingScreenContextMode]
        meetingScreenContextVisualAI = Defaults[.meetingScreenContextVisualAI]
        meetingScreenContextSaveThumbnails = Defaults[.meetingScreenContextSaveThumbnails]
        meetingUseCalendarHints  = Defaults[.meetingUseCalendarHints]
        meetingSaveAudio         = Defaults[.meetingSaveAudio]
        meetingVoiceprintLearningEnabled = Defaults[.meetingVoiceprintLearningEnabled]
        meetingUseSelectedMicrophone = Defaults[.meetingUseSelectedMicrophone]
        meetingProcessScopedTapsEnabled = Defaults[.meetingProcessScopedTapsEnabled]
        let persistedBackend = MeetingBackendKind(rawValue: Defaults[.meetingTranscriptionBackend]) ?? .cohere2Nano
        meetingTranscriptionBackend = persistedBackend.isAvailable ? persistedBackend : .cohere2Nano
        meetingEnhancementMode   = MeetingEnhancementMode(rawValue: Defaults[.meetingEnhancementMode]) ?? .automatic
        meetingDefaultTemplateID = Defaults[.meetingDefaultTemplateID]
        meetingAutoOpenEnhancedNotes = Defaults[.meetingAutoOpenEnhancedNotes]
        meetingAutoOpenFloatingNotes = Defaults[.meetingAutoOpenFloatingNotes]
        meetingAutoOpenLiveNotes = Defaults[.meetingAutoOpenLiveNotes]
        meetingIndicatorStyle    = IndicatorOffering.meetingStyle(
            MeetingIndicatorStyle(rawValue: Defaults[.meetingIndicatorStyle]) ?? .defaultStyle,
            labsAllIndicatorsEnabled: initialLabsAllIndicatorsEnabled
        )
        meetingWebhookURL        = Defaults[.meetingWebhookURL]
        meetingWebhookEnabled    = Defaults[.meetingWebhookEnabled]
        meetingTranscriptEmailEnabled = Defaults[.meetingTranscriptEmailEnabled]
        meetingWebhookSecret     = Defaults[.meetingWebhookSecret].trimmingCharacters(in: .whitespacesAndNewlines)
        meetingTimelineHiddenEventIDs = Defaults[.meetingTimelineHiddenEventIDs]
        meetingTimelineIgnoredEventIDs = Defaults[.meetingTimelineIgnoredEventIDs]
        meetingTimelineAutoRecordEventIDs = Defaults[.meetingTimelineAutoRecordEventIDs]
        sidebarCollapsedSections = Defaults[.sidebarCollapsedSections]
        sidebarHiddenShortcuts   = Defaults[.sidebarHiddenShortcuts]
        appleNotesSyncEnabled    = Defaults[.appleNotesSyncEnabled]
        appleNotesFolderName     = Defaults[.appleNotesFolderName]
        appleNotesAccountName    = Defaults[.appleNotesAccountName]
        appleNotesIncludeTranscript = Defaults[.appleNotesIncludeTranscript]
        mcpServerEnabled         = Defaults[.mcpServerEnabled]
        remoteMCPEnabled         = Defaults[.remoteMCPEnabled]
        remoteMCPMode            = Defaults[.remoteMCPMode]
        remoteMCPCustomURL       = Defaults[.remoteMCPCustomURL]
        remoteMCPSecretPathEnabled = Defaults[.remoteMCPSecretPathEnabled]
        localAPIEnabled          = Defaults[.localAPIEnabled]
        localPhoneSyncEnabled    = Defaults[.localPhoneSyncEnabled]
        // byokEnabled              = Defaults[.byokEnabled]
        // byokProvider             = BYOKProvider(rawValue: Defaults[.byokProvider]) ?? .anthropic
        ambientContextEnabled    = Defaults[.ambientContextEnabled]
        ambientExcludedBundleIds = Defaults[.ambientExcludedBundleIds]
        migrateLegacyLocalAIKeyIfNeeded()
    }

    /// `SMAppService.status` is an XPC round trip to smd, which is slow right
    /// after login, so read it off the main actor (APPLE-IOS-35).
    @discardableResult
    func synchronizeLaunchAtLoginState() -> Task<Void, Never> {
        launchAtLoginRevision &+= 1
        let revision = launchAtLoginRevision
        let readStatus = launchAtLoginAccess.read
        return Task { @MainActor [weak self] in
            let isEnabled = await Task.detached(priority: .utility) { readStatus() }.value
            guard let self, !Task.isCancelled, launchAtLoginRevision == revision else { return }
            // A status read only refreshes the displayed/persisted value. It
            // must not perform a second status query or register on main.
            isApplyingLaunchAtLoginStatus = true
            defer { isApplyingLaunchAtLoginStatus = false }
            if launchAtLogin != isEnabled {
                launchAtLogin = isEnabled
            } else {
                Defaults[.launchAtLogin] = isEnabled
            }
        }
    }

    func persistUserDefaultsBackedValues() {
        Defaults[.onboardingCompleted] = onboardingCompleted
        Defaults[.hotkeyTrigger] = hotkeyTrigger.rawValue
        Defaults[.hotkeyAlternateTriggers] = hotkeyAlternateTriggers.map(\.rawValue)
        Defaults[.hotkeyMode] = hotkeyMode.rawValue
        Defaults[.hotkeyHoldLockEnabled] = hotkeyHoldLockEnabled
        Defaults[.hotkeyDoubleTapLockEnabled] = hotkeyDoubleTapLockEnabled
        Defaults[.selectedModelId] = selectedModelId
        Defaults[.transcriptionLanguage] = transcriptionLanguage
        Defaults[.primedLanguages] = primedLanguages
        Defaults[.removeFillersEnabled] = removeFillersEnabled
        Defaults[.removeFalseStartsEnabled] = removeFalseStartsEnabled
        Defaults[.localDisfluencyClassifierEnabled] = localDisfluencyClassifierEnabled
        Defaults[.itnEnabled] = itnEnabled
        Defaults[.liveFieldStreamingEnabled] = liveFieldStreamingEnabled
        Defaults[.memoLiveTranscriptPreviewEnabled] = memoLiveTranscriptPreviewEnabled
        Defaults[.autoPunctuationEnabled] = autoPunctuationEnabled
        Defaults[.bulletPointsEnabled] = bulletPointsEnabled
        Defaults[.cloudProcessingEnabled] = cloudProcessingEnabled
        Defaults[.selectionTransformEnabled] = selectionTransformEnabled
        Defaults[.journalSummarizationEnabled] = journalSummarizationEnabled
        Defaults[.meetingSummarizationEnabled] = meetingSummarizationEnabled
        Defaults[.meetingSummaryStyle] = meetingSummaryStyle.rawValue
        Defaults[.localAIRefinementEnabled] = localAIRefinementEnabled
        Defaults[.localAIProviderPreset] = localAIProviderPreset
        Defaults[.localAIEndpointURL] = localAIEndpointURL
        Defaults[.localAIModelName] = localAIModelName
        Defaults[.aiProcessingMode] = aiProcessingMode
        Defaults[.aiDictationCleanupEnabled] = aiDictationCleanupEnabled
        Defaults[.memoryAIExtractionEnabled] = memoryAIExtractionEnabled
        Defaults[.aiUseCLIInAuto] = aiUseCLIInAuto
        Defaults[.aiBYOKProvider] = aiBYOKProvider
        Defaults[.aiBYOKModel] = aiBYOKModel
        Defaults[.aiBYOKBaseURL] = aiBYOKBaseURL
        Defaults[.aiPreferredCLI] = aiPreferredCLI
        Defaults[.peopleGravatarLookupEnabled] = peopleGravatarLookupEnabled
        Defaults[.autoPasteEnabled] = autoPasteEnabled
        Defaults[.copyToClipboardEnabled] = copyToClipboardEnabled
        Defaults[.autoSendEnabled] = autoSendEnabled
        Defaults[.pasteDeliveryMode] = pasteDeliveryMode.rawValue
        Defaults[.emailSignatureEnabled] = emailSignatureEnabled
        Defaults[.emailSignoffName] = emailSignoffName?.trimmedNilIfEmpty
        Defaults[.overlayMode] = overlayMode.rawValue
        Defaults[.soundsEnabled] = soundsEnabled
        Defaults[.soundsVolume] = soundsVolume

        Defaults[.notchIdleVisible] = notchIdleVisible
        Defaults[.notchHidden] = notchHidden
        Defaults[.dictationIndicatorAtBottom] = dictationIndicatorAtBottom
        Defaults[.dictationIndicatorStyle] = dictationIndicatorStyle.rawValue
        Defaults[.recoverableDictationIssueNoticesEnabled] = recoverableDictationIssueNoticesEnabled
        Defaults[.dictationOrbHue] = dictationOrbHue
        Defaults[.bottomPillLayout] = bottomPillLayout.rawValue
        Defaults[.bottomPillPositionX] = Double(bottomPillPosition.x)
        Defaults[.bottomPillPositionY] = Double(bottomPillPosition.y)
        // Written only once chosen: while the key is absent a remote flag
        // may still decide (`GlassPillFeatureFlag`).
        if glassPillClearGlass || hasExplicitGlassPillClearGlassPreference {
            Defaults[.glassPillClearGlass] = glassPillClearGlass
        }
        Defaults[.glassCircleEnabled] = glassCircleEnabled
        Defaults[.glassCirclePositionX] = Double(glassCirclePosition.x)
        Defaults[.glassCirclePositionY] = Double(glassCirclePosition.y)
        Defaults[.glassCircleDisplayID] = glassCircleDisplayID
        Defaults[.glassCircleHideWhenIdle] = glassCircleHideWhenIdle
        Defaults[.glassCirclePositionPinned] = glassCirclePositionPinned
        Defaults[.labsAllIndicatorsEnabled] = labsAllIndicatorsEnabled
        Defaults[.labsMeetingTagsEnabled] = labsMeetingTagsEnabled
        Defaults[.labsSmartAutoStopEnabled] = labsSmartAutoStopEnabled
        Defaults[.glassOrbSize] = glassOrbSize.rawValue
        Defaults[.glassOrbTint] = glassOrbTint.rawValue
        Defaults[.glassOrbOpacity] = glassOrbOpacity
        Defaults[.glassOrbPositionX] = Double(glassOrbPosition.x)
        Defaults[.glassOrbPositionY] = Double(glassOrbPosition.y)
        Defaults[.inputDeviceUID] = inputDeviceUID
        Defaults[.hotMicEnabled] = hotMicEnabled
        Defaults[.pauseMediaWhileRecording] = pauseMediaWhileRecording
        Defaults[.duckSystemAudioWhileRecording] = duckSystemAudioWhileRecording
        Defaults[.hotWord] = hotWord
        Defaults[.autoLearnVocabularyEnabled] = autoLearnVocabularyEnabled
        Defaults[.aiCommandsEnabled] = aiCommandsEnabled
        Defaults[.aiCommandDefaultBotId] = aiCommandDefaultBotId
        Defaults[.aiCommandDefaultFolder] = aiCommandDefaultFolder
        Defaults[.aiCommandFolderBindingsJSON] = aiCommandFolderBindingsJSON
        Defaults[.aiCommandWebhooksJSON] = aiCommandWebhooksJSON
        Defaults[.writingStyleRulesJSON] = writingStyleRulesJSON
        Defaults[.aiCommandReplyMode] = aiCommandReplyMode.rawValue
        Defaults[.lowLatencyMode] = lowLatencyMode
        Defaults[.followSystemMicrophone] = followSystemMicrophone
        Defaults[.microphonePriorityUIDs] = microphonePriorityUIDs
        Defaults[.microphoneDeviceNames] = microphoneDeviceNames
        Defaults[.saveAudioEnabled] = saveAudioEnabled
        Defaults[.historyRetentionDays] = historyRetentionDays
        Defaults[.contextMetadataEnabled] = contextMetadataEnabled
        Defaults[.hipaaMode] = hipaaMode
        Defaults[.cloudPersonalizationExamplesEnabled] = effectiveCloudPersonalizationExamplesEnabled
        Defaults[.pinnedDisplayId] = pinnedDisplayId
        Defaults[.betaTesterEnabled] = betaTesterEnabled
        Defaults[.launchAtLogin] = launchAtLogin
        Defaults[.showInDock] = showInDock
        Defaults[.crashDiagnosticsEnabled] = crashDiagnosticsEnabled
        Defaults[.analyticsEnabled] = analyticsEnabled
        Defaults[.extendedTelemetryEnabled] = extendedTelemetryEnabled
        Defaults[.userId] = userId
        Defaults[.userEmail] = userEmail
        Defaults[.userDisplayName] = userDisplayName?.trimmedNilIfEmpty
        Defaults[.userAvatarURL] = userAvatarURL?.trimmedNilIfEmpty
        Defaults[.postHogSettingsURL] = postHogSettingsURL
        Defaults[.feedBannerDismissed] = feedBannerDismissed
        Defaults[.memoBannerDismissed] = memoBannerDismissed
        Defaults[.journalBannerDismissed] = journalBannerDismissed
        Defaults[.smartLinksIntroSeen] = smartLinksIntroSeen
        Defaults[.memosIntroSeen] = memosIntroSeen
        Defaults[.journalIntroSeen] = journalIntroSeen
        Defaults[.journalRedesignEnabled] = journalRedesignEnabled
        Defaults[.proIntroSeen] = proIntroSeen
        Defaults[.progressionIntroSeen] = progressionIntroSeen
        Defaults[.dictionaryIntroSeen] = dictionaryIntroSeen
        Defaults[.hasUsedTrial] = hasUsedTrial
        Defaults[.archiveInfoSeen] = archiveInfoSeen
        Defaults[.welcomeCardsDismissed] = welcomeCardsDismissed
        Defaults[.meetingRecordingEnabled] = meetingRecordingEnabled
        Defaults[.meetingJoinPromptEnabled] = meetingJoinPromptEnabled
        Defaults[.meetingAutoStartEnabled] = meetingAutoStartEnabled
        Defaults[.meetingAutoStopEnabled] = meetingAutoStopEnabled
        Defaults[.meetingScreenContextEnabled] = meetingScreenContextEnabled
        Defaults[.meetingScreenContextMode] = meetingScreenContextMode
        Defaults[.meetingScreenContextVisualAI] = meetingScreenContextVisualAI
        Defaults[.meetingScreenContextSaveThumbnails] = meetingScreenContextSaveThumbnails
        Defaults[.meetingUseCalendarHints] = meetingUseCalendarHints
        Defaults[.meetingSaveAudio] = meetingSaveAudio
        Defaults[.meetingVoiceprintLearningEnabled] = meetingVoiceprintLearningEnabled
        Defaults[.meetingUseSelectedMicrophone] = meetingUseSelectedMicrophone
        Defaults[.meetingProcessScopedTapsEnabled] = meetingProcessScopedTapsEnabled
        Defaults[.meetingTranscriptionBackend] = meetingTranscriptionBackend.rawValue
        Defaults[.meetingEnhancementMode] = meetingEnhancementMode.rawValue
        Defaults[.meetingDefaultTemplateID] = meetingDefaultTemplateID
        Defaults[.meetingAutoOpenEnhancedNotes] = meetingAutoOpenEnhancedNotes
        Defaults[.meetingAutoOpenFloatingNotes] = meetingAutoOpenFloatingNotes
        Defaults[.meetingAutoOpenLiveNotes] = meetingAutoOpenLiveNotes
        Defaults[.meetingIndicatorStyle] = meetingIndicatorStyle.rawValue
        Defaults[.meetingWebhookURL] = meetingWebhookURL
        Defaults[.meetingWebhookEnabled] = meetingWebhookEnabled
        Defaults[.meetingTranscriptEmailEnabled] = meetingTranscriptEmailEnabled
        persistMeetingWebhookSecret()
        Defaults[.meetingTimelineHiddenEventIDs] = meetingTimelineHiddenEventIDs
        Defaults[.meetingTimelineIgnoredEventIDs] = meetingTimelineIgnoredEventIDs
        Defaults[.meetingTimelineAutoRecordEventIDs] = meetingTimelineAutoRecordEventIDs
        Defaults[.sidebarCollapsedSections] = sidebarCollapsedSections
        Defaults[.sidebarHiddenShortcuts] = sidebarHiddenShortcuts
        Defaults[.appleNotesSyncEnabled] = appleNotesSyncEnabled
        Defaults[.appleNotesFolderName] = appleNotesFolderName
        Defaults[.appleNotesAccountName] = appleNotesAccountName
        Defaults[.appleNotesIncludeTranscript] = appleNotesIncludeTranscript
        Defaults[.mcpServerEnabled] = mcpServerEnabled
        Defaults[.remoteMCPEnabled] = remoteMCPEnabled
        Defaults[.remoteMCPMode] = remoteMCPMode
        Defaults[.remoteMCPCustomURL] = remoteMCPCustomURL
        Defaults[.remoteMCPSecretPathEnabled] = remoteMCPSecretPathEnabled
        Defaults[.localAPIEnabled] = localAPIEnabled
        Defaults[.localPhoneSyncEnabled] = localPhoneSyncEnabled
        // Defaults[.byokEnabled] = byokEnabled
        // Defaults[.byokProvider] = byokProvider.rawValue
        Defaults[.ambientContextEnabled] = ambientContextEnabled
        Defaults[.ambientExcludedBundleIds] = ambientExcludedBundleIds
    }

    /// Runs at quit. The login item is not re-synced here: `launchAtLogin`'s
    /// setter already registers every change, and the status query blocked
    /// quit and update relaunches on smd (APPLE-IOS-35). It would also re-add
    /// a login item the user removed in System Settings while we ran.
    func persistAll() {
        persistUserDefaultsBackedValues()
        persistAuthSession()
    }

    var hotkeyTriggers: [HotkeyTrigger] {
        [hotkeyTrigger] + hotkeyAlternateTriggers
    }

    func setHotkeyBindings(primary: HotkeyTrigger, alternates: [HotkeyTrigger]) {
        hotkeyTrigger = primary
        hotkeyAlternateTriggers = alternates
    }

    func addHotkeyAlternateTrigger(_ trigger: HotkeyTrigger) {
        hotkeyAlternateTriggers.append(trigger)
    }

    func removeHotkeyAlternateTrigger(_ trigger: HotkeyTrigger) {
        hotkeyAlternateTriggers.removeAll { $0 == trigger }
    }

    private func currentAuthSession() -> KeychainAuthSession? {
        Self.makeAuthSession(
            authToken: authToken,
            cloudAuthToken: cloudAuthToken,
            refreshToken: refreshToken
        )
    }

    var resolvedEmailSignoffName: String? {
        emailSignoffName?.trimmedNilIfEmpty ?? userDisplayName?.trimmedNilIfEmpty
    }

    @discardableResult
    private func persistAuthSession() -> Bool {
        guard hasHydratedPersistedAuthState else { return false }
        let session = currentAuthSession()
        // Never delete Keychain credentials on shutdown when empty state may reflect a denied/failed read.
        if session == nil && !hasExplicitAuthSessionMutation {
            return true
        }
        let revision = authSessionMutationRevision
        return authSessionWriteGate.commit(revision: revision) {
            keychainAccess.saveAuthSession(session)
        }
    }

    /// Applies auth/cloud/refresh session fields atomically in one batched Keychain write.
    @discardableResult
    func applyAuthSession(
        authToken: String?,
        cloudAuthToken: String?,
        refreshToken: String?,
        rollbackOnPersistenceFailure: Bool = false
    ) -> Bool {
        let previousAuthToken = self.authToken
        let previousCloudAuthToken = self.cloudAuthToken
        let previousRefreshToken = self.refreshToken
        let previousHasExplicit = hasExplicitAuthSessionMutation
        let previousHasHydrated = hasHydratedPersistedAuthState
        let previousStatus = authHydrationStatus

        isApplyingHydratedAuthSession = true
        self.authToken = authToken
        self.cloudAuthToken = cloudAuthToken
        self.refreshToken = refreshToken
        isApplyingHydratedAuthSession = false

        authSessionMutationRevision &+= 1
        hasExplicitAuthSessionMutation = true
        hasHydratedPersistedAuthState = true
        authHydrationStatus = .authoritative
        let persisted = persistAuthSession()
        if !persisted && rollbackOnPersistenceFailure {
            isApplyingHydratedAuthSession = true
            self.authToken = previousAuthToken
            self.cloudAuthToken = previousCloudAuthToken
            self.refreshToken = previousRefreshToken
            isApplyingHydratedAuthSession = false
            hasExplicitAuthSessionMutation = previousHasExplicit
            hasHydratedPersistedAuthState = previousHasHydrated
            authHydrationStatus = previousStatus
        }
        return persisted
    }

    /// Reads persisted Keychain credentials off the main actor so a pending OS
    /// keychain prompt cannot block primary window creation on launch.
    func hydratePersistedAuthStateIfNeeded() async {
        guard authHydrationStatus != .authoritative else { return }
        if let existingTask = persistedAuthHydrationTask {
            await existingTask.value
            return
        }

        let startRevision = authSessionMutationRevision
        let legacyDefaultsAuthToken = Defaults[.authToken]
        let hasStoredIdentityHint = userId?.trimmedNilIfEmpty != nil
            || userEmail?.trimmedNilIfEmpty != nil
            || userDisplayName?.trimmedNilIfEmpty != nil
            || Self.normalizedAuthValue(legacyDefaultsAuthToken) != nil
        let readUnifiedSessionOutcome = keychainAccess.readAuthSessionOutcome
        let readLegacyKeyOutcome = keychainAccess.readValueOutcome
        let saveAuthSession = keychainAccess.saveAuthSession
        let writeGate = authSessionWriteGate

        let task = Task { @MainActor [weak self] in
            let resolved = await Task.detached(priority: .utility) {
                Self.loadPersistedAuthStateOutcome(
                    legacyDefaultsAuthToken: legacyDefaultsAuthToken,
                    shouldProbeLegacyKeychainKeysWhenUnifiedMissing: hasStoredIdentityHint,
                    readUnifiedSessionOutcome: readUnifiedSessionOutcome,
                    readLegacyKeyOutcome: readLegacyKeyOutcome
                )
            }.value
            guard let self else { return }
            defer { self.persistedAuthHydrationTask = nil }
            guard self.authSessionMutationRevision == startRevision else {
                self.hasHydratedPersistedAuthState = true
                self.authHydrationStatus = .authoritative
                return
            }

            guard resolved.isAuthoritative else {
                self.authHydrationStatus = .unreadable
                return
            }

            self.isApplyingHydratedAuthSession = true
            self.authToken = resolved.authToken
            self.cloudAuthToken = resolved.cloudAuthToken
            self.refreshToken = resolved.refreshToken
            self.isApplyingHydratedAuthSession = false
            self.hasHydratedPersistedAuthState = true
            self.authHydrationStatus = .authoritative

            if resolved.shouldPersistUnifiedSessionImmediately {
                let authToSave = resolved.authToken
                let cloudToSave = resolved.cloudAuthToken
                let refreshToSave = resolved.refreshToken
                let didPersist = await Task.detached(priority: .utility) {
                    writeGate.migrateIfUnchanged(expectedRevision: startRevision) {
                        saveAuthSession(
                            Self.makeAuthSession(
                                authToken: authToSave,
                                cloudAuthToken: cloudToSave,
                                refreshToken: refreshToSave
                            )
                        )
                    }
                }.value
                if didPersist,
                   self.authSessionMutationRevision == startRevision,
                   resolved.shouldClearLegacyDefaultsAuthToken {
                    Defaults[.authToken] = nil
                } else if !didPersist, self.authSessionMutationRevision == startRevision {
                    Self.log.warning("Failed to migrate auth session to keychain")
                }
            } else if resolved.shouldClearLegacyDefaultsAuthToken {
                Defaults[.authToken] = nil
            }
        }
        persistedAuthHydrationTask = task
        await task.value
    }

    func hydrateMeetingWebhookSecretIfNeeded(force: Bool = false) async {
        guard meetingWebhookSecretHydrationStatus != .authoritative else { return }
        if let existingTask = meetingWebhookSecretHydrationTask {
            await existingTask.value
            return
        }

        let legacyDefaultsValue = Defaults[.meetingWebhookSecret]
        let hasConfiguredWebhook = meetingWebhookEnabled
            || !meetingWebhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !legacyDefaultsValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard force || hasConfiguredWebhook else { return }

        let startRevision = meetingWebhookSecretMutationRevision
        let readValueOutcome = keychainAccess.readValueOutcome
        let saveValue = keychainAccess.saveValue
        let writeGate = meetingWebhookSecretWriteGate

        let task = Task { @MainActor [weak self] in
            let inspected = await Task.detached(priority: .utility) {
                Self.inspectMeetingWebhookSecretOutcome(
                    legacyDefaultsValue: legacyDefaultsValue,
                    readKeychainOutcome: { readValueOutcome(Self.meetingWebhookSecretKey) }
                )
            }.value
            guard let self else { return }
            defer { self.meetingWebhookSecretHydrationTask = nil }
            guard self.meetingWebhookSecretMutationRevision == startRevision else {
                self.hasHydratedMeetingWebhookSecret = true
                self.meetingWebhookSecretHydrationStatus = .authoritative
                return
            }

            guard inspected.isAuthoritative else {
                self.meetingWebhookSecretHydrationStatus = .unreadable
                return
            }

            self.isNormalizingMeetingWebhookSecret = true
            self.meetingWebhookSecret = inspected.secret
            self.isNormalizingMeetingWebhookSecret = false
            self.hasHydratedMeetingWebhookSecret = true
            self.meetingWebhookSecretHydrationStatus = .authoritative

            if inspected.shouldMigrateLegacyToKeychain {
                let secretToSave = inspected.secret
                let didPersist = await Task.detached(priority: .utility) {
                    writeGate.migrateIfUnchanged(expectedRevision: startRevision) {
                        saveValue(Self.meetingWebhookSecretKey, secretToSave)
                    }
                }.value
                if didPersist,
                   self.meetingWebhookSecretMutationRevision == startRevision,
                   inspected.shouldClearLegacyDefaults {
                    Defaults[.meetingWebhookSecret] = ""
                } else if !didPersist, self.meetingWebhookSecretMutationRevision == startRevision {
                    Self.log.warning("Failed to migrate meeting webhook secret to keychain")
                }
            } else if inspected.shouldClearLegacyDefaults {
                Defaults[.meetingWebhookSecret] = ""
            }
        }
        meetingWebhookSecretHydrationTask = task
        await task.value
    }

    func resolveMeetingWebhookSecret() async -> MeetingWebhookSender.SecretResolution {
        await hydrateMeetingWebhookSecretIfNeeded(force: true)
        switch meetingWebhookSecretHydrationStatus {
        case .authoritative:
            return .available(meetingWebhookSecret)
        case .unreadable, .pending:
            return .unavailable("Webhook signing secret is currently unreadable from Keychain.")
        }
    }

    private func persistMeetingWebhookSecret() {
        guard hasHydratedMeetingWebhookSecret else { return }
        let trimmed = meetingWebhookSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != meetingWebhookSecret {
            isNormalizingMeetingWebhookSecret = true
            defer { isNormalizingMeetingWebhookSecret = false }
            meetingWebhookSecret = trimmed
        }
        // Never delete a Keychain webhook secret on shutdown unless explicitly cleared by a setter mutation.
        if trimmed.isEmpty && !hasExplicitMeetingWebhookSecretMutation {
            return
        }

        let revision = meetingWebhookSecretMutationRevision
        if trimmed.isEmpty {
            if meetingWebhookSecretWriteGate.commit(revision: revision, operation: {
                keychainAccess.deleteValue(Self.meetingWebhookSecretKey)
            }) {
                Defaults[.meetingWebhookSecret] = ""
            } else {
                Self.log.warning("Failed to delete meeting webhook secret from keychain")
            }
        } else {
            if meetingWebhookSecretWriteGate.commit(revision: revision, operation: {
                keychainAccess.saveValue(Self.meetingWebhookSecretKey, trimmed)
            }) {
                Defaults[.meetingWebhookSecret] = ""
            } else {
                Self.log.warning("Failed to save meeting webhook secret to keychain")
            }
        }
    }

    nonisolated static func inspectMeetingWebhookSecretOutcome(
        legacyDefaultsValue: String?,
        readKeychainOutcome: () -> KeychainReadOutcome<String>
    ) -> InspectedMeetingWebhookSecret {
        switch readKeychainOutcome() {
        case .unreadable:
            return InspectedMeetingWebhookSecret(
                secret: "",
                shouldMigrateLegacyToKeychain: false,
                shouldClearLegacyDefaults: false,
                isAuthoritative: false
            )
        case .found(let rawValue):
            let keychainValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !keychainValue.isEmpty {
                return InspectedMeetingWebhookSecret(
                    secret: keychainValue,
                    shouldMigrateLegacyToKeychain: false,
                    shouldClearLegacyDefaults: true,
                    isAuthoritative: true
                )
            }
        case .notFound:
            break
        }

        guard let legacyValue = legacyDefaultsValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !legacyValue.isEmpty else {
            return InspectedMeetingWebhookSecret(
                secret: "",
                shouldMigrateLegacyToKeychain: false,
                shouldClearLegacyDefaults: true,
                isAuthoritative: true
            )
        }

        return InspectedMeetingWebhookSecret(
            secret: legacyValue,
            shouldMigrateLegacyToKeychain: true,
            shouldClearLegacyDefaults: true,
            isAuthoritative: true
        )
    }

    nonisolated static func inspectMeetingWebhookSecret(
        legacyDefaultsValue: String?,
        readKeychain: () -> String? = { KeychainHelper.read(key: meetingWebhookSecretKey) }
    ) -> InspectedMeetingWebhookSecret {
        inspectMeetingWebhookSecretOutcome(
            legacyDefaultsValue: legacyDefaultsValue,
            readKeychainOutcome: { readKeychain().map { .found($0) } ?? .notFound }
        )
    }

    nonisolated static func loadPersistedAuthState(
        legacyDefaultsAuthToken: String?,
        shouldProbeLegacyKeychainKeysWhenUnifiedMissing: Bool,
        readUnifiedSession: () -> KeychainAuthSession? = { KeychainHelper.readAuthSession() },
        readLegacyKey: (String) -> String? = { KeychainHelper.read(key: $0) }
    ) -> PersistedAuthState {
        loadPersistedAuthStateOutcome(
            legacyDefaultsAuthToken: legacyDefaultsAuthToken,
            shouldProbeLegacyKeychainKeysWhenUnifiedMissing: shouldProbeLegacyKeychainKeysWhenUnifiedMissing,
            readUnifiedSessionOutcome: { readUnifiedSession().map { .found($0) } ?? .notFound },
            readLegacyKeyOutcome: { key in readLegacyKey(key).map { .found($0) } ?? .notFound }
        )
    }

    nonisolated static func loadPersistedAuthStateOutcome(
        legacyDefaultsAuthToken: String?,
        shouldProbeLegacyKeychainKeysWhenUnifiedMissing: Bool,
        readUnifiedSessionOutcome: () -> KeychainReadOutcome<KeychainAuthSession>,
        readLegacyKeyOutcome: (String) -> KeychainReadOutcome<String>
    ) -> PersistedAuthState {
        let unauthoritative = PersistedAuthState(
            authToken: nil,
            cloudAuthToken: nil,
            refreshToken: nil,
            shouldClearLegacyDefaultsAuthToken: false,
            shouldPersistUnifiedSessionImmediately: false,
            isAuthoritative: false
        )
        let normalizedLegacyDefaultsAuthToken = normalizedAuthValue(legacyDefaultsAuthToken)

        let unifiedSession: KeychainAuthSession?
        switch readUnifiedSessionOutcome() {
        case .unreadable:
            return unauthoritative
        case .found(let session):
            unifiedSession = session
        case .notFound:
            unifiedSession = nil
        }

        if let unifiedSession {
            let normalizedUnifiedAuthToken = normalizedAuthValue(unifiedSession.authToken)
                ?? normalizedAuthValue(unifiedSession.cloudAuthToken)
            let normalizedUnifiedCloudToken = normalizedCloudToken(
                unifiedSession.cloudAuthToken,
                authToken: normalizedUnifiedAuthToken
            )
            let normalizedUnifiedRefreshToken = normalizedAuthValue(unifiedSession.refreshToken)

            let legacyAuthToken: String?
            if normalizedUnifiedAuthToken == nil && normalizedLegacyDefaultsAuthToken == nil {
                switch readLegacyKeyOutcome("authToken") {
                case .unreadable: return unauthoritative
                case .found(let value): legacyAuthToken = value
                case .notFound: legacyAuthToken = nil
                }
            } else {
                legacyAuthToken = nil
            }

            let legacyCloudAuthToken: String?
            if normalizedUnifiedCloudToken == nil {
                switch readLegacyKeyOutcome("cloudAuthToken") {
                case .unreadable: return unauthoritative
                case .found(let value): legacyCloudAuthToken = value
                case .notFound: legacyCloudAuthToken = nil
                }
            } else {
                legacyCloudAuthToken = nil
            }

            let legacyRefreshToken: String?
            if normalizedUnifiedRefreshToken == nil {
                switch readLegacyKeyOutcome("refreshToken") {
                case .unreadable: return unauthoritative
                case .found(let value): legacyRefreshToken = value
                case .notFound: legacyRefreshToken = nil
                }
            } else {
                legacyRefreshToken = nil
            }

            return resolvePersistedAuthState(
                unifiedSession: unifiedSession,
                legacyDefaultsAuthToken: legacyDefaultsAuthToken,
                legacyAuthToken: legacyAuthToken,
                legacyCloudAuthToken: legacyCloudAuthToken,
                legacyRefreshToken: legacyRefreshToken
            )
        }

        guard shouldProbeLegacyKeychainKeysWhenUnifiedMissing else {
            return resolvePersistedAuthState(
                unifiedSession: nil,
                legacyDefaultsAuthToken: legacyDefaultsAuthToken,
                legacyAuthToken: nil,
                legacyCloudAuthToken: nil,
                legacyRefreshToken: nil
            )
        }

        let legacyAuthToken: String?
        if normalizedLegacyDefaultsAuthToken == nil {
            switch readLegacyKeyOutcome("authToken") {
            case .unreadable: return unauthoritative
            case .found(let value): legacyAuthToken = value
            case .notFound: legacyAuthToken = nil
            }
        } else {
            legacyAuthToken = nil
        }

        let legacyCloudAuthToken: String?
        switch readLegacyKeyOutcome("cloudAuthToken") {
        case .unreadable: return unauthoritative
        case .found(let value): legacyCloudAuthToken = value
        case .notFound: legacyCloudAuthToken = nil
        }

        let legacyRefreshToken: String?
        switch readLegacyKeyOutcome("refreshToken") {
        case .unreadable: return unauthoritative
        case .found(let value): legacyRefreshToken = value
        case .notFound: legacyRefreshToken = nil
        }

        return resolvePersistedAuthState(
            unifiedSession: nil,
            legacyDefaultsAuthToken: legacyDefaultsAuthToken,
            legacyAuthToken: legacyAuthToken,
            legacyCloudAuthToken: legacyCloudAuthToken,
            legacyRefreshToken: legacyRefreshToken
        )
    }

    private nonisolated static func readKeychainDataOutcome(key: String) -> KeychainReadOutcome<Data> {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: AppRuntime.keychainServiceName,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return .notFound
        }
        guard status == errSecSuccess else {
            return .unreadable(status)
        }
        guard let data = result as? Data else {
            return .unreadable(errSecDecode)
        }
        return .found(data)
    }

    private nonisolated static func readAuthSessionOutcomeFromKeychain() -> KeychainReadOutcome<KeychainAuthSession> {
        switch readKeychainDataOutcome(key: "authSession") {
        case .notFound:
            return .notFound
        case .unreadable(let status):
            return .unreadable(status)
        case .found(let data):
            guard let session = try? JSONDecoder().decode(KeychainAuthSession.self, from: data) else {
                return .unreadable(errSecDecode)
            }
            return .found(session)
        }
    }

    private nonisolated static func readStringOutcomeFromKeychain(key: String) -> KeychainReadOutcome<String> {
        switch readKeychainDataOutcome(key: key) {
        case .notFound:
            return .notFound
        case .unreadable(let status):
            return .unreadable(status)
        case .found(let data):
            guard let value = String(data: data, encoding: .utf8) else {
                return .unreadable(errSecDecode)
            }
            return .found(value)
        }
    }

    nonisolated static func resolvePersistedAuthState(
        unifiedSession: KeychainAuthSession?,
        legacyDefaultsAuthToken: String?,
        legacyAuthToken: String?,
        legacyCloudAuthToken: String?,
        legacyRefreshToken: String?
    ) -> PersistedAuthState {
        let normalizedLegacyDefaultsAuthToken = normalizedAuthValue(legacyDefaultsAuthToken)
        let normalizedLegacyAuthToken = normalizedAuthValue(legacyAuthToken)
        let normalizedLegacyCloudToken = normalizedCloudToken(legacyCloudAuthToken, authToken: nil)
        let normalizedLegacyRefreshToken = normalizedAuthValue(legacyRefreshToken)

        if let unifiedSession {
            let normalizedUnifiedAuthToken = normalizedAuthValue(unifiedSession.authToken)
                ?? normalizedAuthValue(unifiedSession.cloudAuthToken)
            let normalizedUnifiedCloudToken = normalizedCloudToken(
                unifiedSession.cloudAuthToken,
                authToken: normalizedUnifiedAuthToken
            )
            let normalizedUnifiedRefreshToken = normalizedAuthValue(unifiedSession.refreshToken)

            let normalizedAuthToken = normalizedUnifiedAuthToken
                ?? normalizedLegacyDefaultsAuthToken
                ?? normalizedLegacyAuthToken
                ?? normalizedLegacyCloudToken
            let mergedCloudToken = normalizedUnifiedCloudToken
                ?? normalizedLegacyCloudToken
                ?? normalizedCloudToken(nil, authToken: normalizedAuthToken)
            let mergedRefreshToken = normalizedUnifiedRefreshToken
                ?? normalizedLegacyRefreshToken

            let shouldPersistUnifiedSessionImmediately =
                normalizedAuthToken != normalizedUnifiedAuthToken
                || mergedCloudToken != normalizedUnifiedCloudToken
                || mergedRefreshToken != normalizedUnifiedRefreshToken

            return PersistedAuthState(
                authToken: normalizedAuthToken,
                cloudAuthToken: mergedCloudToken,
                refreshToken: mergedRefreshToken,
                shouldClearLegacyDefaultsAuthToken: normalizedLegacyDefaultsAuthToken != nil,
                shouldPersistUnifiedSessionImmediately: shouldPersistUnifiedSessionImmediately
            )
        }

        let normalizedAuthToken = normalizedLegacyDefaultsAuthToken
            ?? normalizedLegacyAuthToken
            ?? normalizedLegacyCloudToken

        return PersistedAuthState(
            authToken: normalizedAuthToken,
            cloudAuthToken: normalizedCloudToken(legacyCloudAuthToken, authToken: normalizedAuthToken),
            refreshToken: normalizedLegacyRefreshToken,
            shouldClearLegacyDefaultsAuthToken: normalizedLegacyDefaultsAuthToken != nil,
            shouldPersistUnifiedSessionImmediately: normalizedAuthToken != nil
                || normalizedLegacyCloudToken != nil
                || normalizedLegacyRefreshToken != nil
        )
    }

    private nonisolated static func normalizedAuthValue(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private nonisolated static func normalizedCloudToken(_ cloudAuthToken: String?, authToken: String?) -> String? {
        ConvexClient.convexBearerToken(from: normalizedAuthValue(cloudAuthToken))
            ?? ConvexClient.convexBearerToken(from: normalizedAuthValue(authToken))
    }

    private nonisolated static func makeAuthSession(
        authToken: String?,
        cloudAuthToken: String?,
        refreshToken: String?
    ) -> KeychainAuthSession? {
        let session = KeychainAuthSession(
            authToken: normalizedAuthValue(authToken),
            cloudAuthToken: normalizedCloudToken(cloudAuthToken, authToken: authToken),
            refreshToken: normalizedAuthValue(refreshToken)
        )
        return session.isEmpty ? nil : session
    }

    private nonisolated static func normalizedHotkeyPrimary(_ trigger: HotkeyTrigger) -> HotkeyTrigger {
        trigger.isAllowedAsGlobalTrigger ? trigger : .fn
    }

    private nonisolated static func normalizedHotkeyAlternates(_ triggers: [HotkeyTrigger], excluding primary: HotkeyTrigger) -> [HotkeyTrigger] {
        HotkeyTrigger.deduplicated(triggers.filter { $0 != primary })
    }

    nonisolated static func normalizePrimedLanguages(_ codes: [String]) -> [String] {
        var result: [String] = []
        for raw in codes {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty, trimmed != "auto", !result.contains(trimmed) else { continue }
            result.append(trimmed)
            if result.count == 2 { break }
        }
        return result
    }
}

private extension String {
    var trimmedNilIfEmpty: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Notification Names

extension Notification.Name {
    static let betaTesterEnabledChanged = Notification.Name("betaTesterEnabledChanged")
    static let labsFeatureFlagsChanged = Notification.Name("labsFeatureFlagsChanged")
    static let showInDockChanged = Notification.Name("showInDockChanged")
    static let hotMicEnabledChanged = Notification.Name("hotMicEnabledChanged")
    static let aiCommandsChanged = Notification.Name("aiCommandsChanged")
    static let autoLearnVocabularyChanged = Notification.Name("autoLearnVocabularyChanged")
    static let lowLatencyModeChanged = Notification.Name("lowLatencyModeChanged")
    static let liveTranscriptPreviewChanged = Notification.Name("liveTranscriptPreviewChanged")
    static let liveFieldStreamingChanged = Notification.Name("liveFieldStreamingChanged")
    static let memoLiveTranscriptPreviewChanged = Notification.Name("memoLiveTranscriptPreviewChanged")
    static let sentryDiagnosticsConfigurationChanged = Notification.Name("sentryDiagnosticsConfigurationChanged")
    static let meetingRecordingEnabledChanged = Notification.Name("meetingRecordingEnabledChanged")
    static let meetingJoinPromptEnabledChanged = Notification.Name("meetingJoinPromptEnabledChanged")
    static let meetingAutoStartEnabledChanged = Notification.Name("meetingAutoStartEnabledChanged")
    static let meetingAutoStopEnabledChanged = Notification.Name("meetingAutoStopEnabledChanged")
    static let meetingScreenContextChanged = Notification.Name("meetingScreenContextChanged")
    static let meetingIndicatorStyleChanged = Notification.Name("meetingIndicatorStyleChanged")
    static let meetingCalendarHintsEnabledChanged = Notification.Name("meetingCalendarHintsEnabledChanged")
    static let meetingTimelineAutoRecordEventIDsChanged = Notification.Name("meetingTimelineAutoRecordEventIDsChanged")
    static let appleNotesSyncSettingsChanged = Notification.Name("appleNotesSyncSettingsChanged")
    static let appleNotesSyncStateChanged = Notification.Name("appleNotesSyncStateChanged")
    static let mcpServerEnabledChanged = Notification.Name("mcpServerEnabledChanged")
    static let remoteMCPSettingsChanged = Notification.Name("remoteMCPSettingsChanged")
    static let remoteMCPStateChanged = Notification.Name("remoteMCPStateChanged")
    static let localAPIEnabledChanged = Notification.Name("localAPIEnabledChanged")
    static let localPhoneSyncEnabledChanged = Notification.Name("localPhoneSyncEnabledChanged")
    static let localSyncStateChanged = Notification.Name("localSyncStateChanged")
    static let notchIdleVisibleChanged = Notification.Name("notchIdleVisibleChanged")
    static let notchHiddenChanged = Notification.Name("notchHiddenChanged")
    static let dictationIndicatorStyleChanged = Notification.Name("dictationIndicatorStyleChanged")
    static let glassCirclePositionResetRequested = Notification.Name("glassCirclePositionResetRequested")
    static let ambientContextEnabledChanged = Notification.Name("ambientContextEnabledChanged")
    static let contextMetadataEnabledChanged = Notification.Name("contextMetadataEnabledChanged")
    static let cloudProcessingEnabledChanged = Notification.Name("cloudProcessingEnabledChanged")
    static let workspaceRoamingSettingsChanged = Notification.Name("workspaceRoamingSettingsChanged")
    static let languageSettingsChanged = Notification.Name("languageSettingsChanged")
    static let onboardingCompleted = Notification.Name("onboardingCompleted")
}
