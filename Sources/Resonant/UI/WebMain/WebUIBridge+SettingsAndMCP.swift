import AppKit
import Foundation
import SwiftData

/// Bridge handlers for full Settings, MCP server controls, Dictionary CRUD,
/// Vault info/reveal, and plain-text clipboard writes.
extension WebUIBridge {

    // MARK: - Payloads

    struct MCPStatus: Encodable, Equatable {
        let enabled: Bool
        let active: Bool
        let scriptPath: String?
        let registeredClients: [String]
        /// Every client Resonant can register with, in display order.
        let knownClients: [String]
        /// The known clients found on this Mac.
        let installedClients: [String]
        /// Every known client with what the page needs to draw it.
        let clients: [ClientInfo]
        /// off | unknown | ok | warn | error (the light on the title-bar icon)
        let health: String
        /// The latest connection check (daily, or from Refresh), if any.
        let lastCheck: MCPCheck?
        let configJson: String
        let codexToml: String
        let claudeCliCommand: String
    }

    struct ClientInfo: Encodable, Equatable {
        let id: String
        let name: String
        let bundleIds: [String]
        let installed: Bool
        /// Resonant writes this app's config itself (otherwise: manual setup).
        let auto: Bool
        let configPath: String?
        let manualHint: String?
        var supportsDeepLink: Bool = false
    }

    struct MCPCheck: Encodable, Equatable {
        struct Client: Encodable, Equatable {
            let id: String
            let name: String
            /// ok | notInstalled | notRegistered | wrongPath | serverFailed
            let state: String
            let detail: String
        }
        let serverOK: Bool
        let toolCount: Int
        let serverDetail: String
        let clients: [Client]
        let checkedAt: String
    }

    struct TemplateOption: Encodable, Equatable {
        let id: String
        let name: String
    }

    struct TriggerOption: Encodable, Equatable {
        let id: String
        let label: String
    }

    struct DisplayOption: Encodable, Equatable {
        let id: Int
        let name: String
        let isPrimary: Bool
    }

    struct LevelColorDTO: Encodable, Equatable {
        let index: Int
        let name: String
        let abbreviation: String
        let minWords: Int
        let hue: Double
        let hex: String
        let unlocked: Bool
    }

    struct PasteDiagnosticReportDTO: Encodable, Equatable {
        let deliveryMode: String
        let targetApplicationName: String?
        let targetBundleId: String?
        let accessibilityTrusted: Bool
        let secureInputActive: Bool
        let blockingModifierFlags: UInt64
        let deliverySucceeded: Bool
        let failureType: String?
    }

    struct FullSettings: Encodable, Equatable {
        let showInDock: Bool
        let launchAtLogin: Bool
        let betaUpdates: Bool
        let dictationAtBottom: Bool
        let hasHardwareNotch: Bool
        let hotkeyTrigger: String
        let hotkeyTriggerLabel: String
        let hotkeyTriggerOptions: [TriggerOption]
        let hotkeyMode: String
        let hotkeyHoldLockEnabled: Bool
        let hotkeyDoubleTapLockEnabled: Bool
        let commandShortcutEnabled: Bool
        let liveTranscriptPreviewEnabled: Bool
        var liveFieldStreamingEnabled: Bool = false
        let transcriptionLanguage: String
        let inputDeviceUID: String?
        let followSystemMicrophone: Bool
        let availableMics: [Mic]
        let memoLiveTranscriptPreviewEnabled: Bool
        let saveAudioEnabled: Bool
        let meetingJoinPromptEnabled: Bool
        let meetingAutoStartEnabled: Bool
        let meetingAutoStopEnabled: Bool
        let meetingUseCalendarHints: Bool
        let meetingUseSelectedMicrophone: Bool
        let meetingSaveAudio: Bool
        let meetingDefaultTemplateID: String
        let templates: [TemplateOption]
        let calendarAuthorized: Bool
        let isLoggedIn: Bool
        let userEmail: String?
        let userDisplayName: String?

        // Migrated extended settings
        var notchHidden: Bool = false
        var notchIdleVisible: Bool = false
        var overlayMode: String = "notch"
        var dictationIndicatorStyle: String = DictationIndicatorStyle.defaultStyle.rawValue
        var bottomPillLayout: String = BottomPillLayout.classic.rawValue
        var glassPillClearGlass: Bool = false
        var glassCircleEnabled: Bool = false
        var glassCircleHideWhenIdle: Bool = false
        var glassCirclePositionPinned: Bool = false
        var isGlassCircleAtHome: Bool = true
        var labsAllIndicatorsEnabled: Bool = false
        var labsMeetingTagsEnabled: Bool = false
        var labsSmartAutoStopEnabled: Bool = false
        var glassOrbSize: String = GlassOrbSize.medium.rawValue
        var glassOrbTint: String = GlassOrbTint.clear.rawValue
        var glassOrbOpacity: Double = 1
        var glassOrbPositionX: Double = Double(GlassOrbGeometry.defaultPosition.x)
        var glassOrbPositionY: Double = Double(GlassOrbGeometry.defaultPosition.y)
        /// Where a recording meeting shows itself (`MeetingIndicatorStyle`).
        var meetingIndicatorStyle: String = MeetingIndicatorStyle.defaultStyle.rawValue
        /// True when this version offers only the glass indicators, so the
        /// Indicators screen shows them without a choice.
        var glassOnlyIndicators: Bool = IndicatorOffering.glassOnly
        var pinnedDisplayId: Int? = nil
        var availableDisplays: [DisplayOption] = []
        var recoverableDictationIssueNoticesEnabled: Bool = true
        var dictationOrbHue: Double = 0.60
        var defaultOrbHue: Double = 0.60
        var soundsEnabled: Bool = true
        var soundsVolume: Double = 0.5
        var currentLevelName: String = "Rookie"
        var currentLevelNumber: Int = 1
        var currentLevelIndex: Int = 0
        var totalWords: Int = 0
        var levelProgress: Double = 0
        var wordsToNextLevel: Int? = nil
        var levelColors: [LevelColorDTO] = []

        var hotkeyAlternateTriggers: [String] = []
        var hotkeyShortcutsLegend: [HotkeyShortcutsLegend.ShortcutRow] = []
        var fnFallbackReason: String? = nil
        var copyToClipboardEnabled: Bool = true
        var autoSendEnabled: Bool = false
        var pasteDeliveryMode: String = "auto"
        var microphoneSelection: String = "systemDefault"
        var microphonePriorityUIDs: [String] = []
        var microphoneDeviceNames: [String: String] = [:]
        var resolvedInputDeviceName: String? = nil
        var inputRoutingMessage: String? = nil
        var isLidClosed: Bool = false
        var pauseMediaWhileRecording: Bool = false
        var duckSystemAudioWhileRecording: Bool = false
        var lowLatencyMode: Bool = false
        var hotMicEnabled: Bool = false
        var hotWord: String = ""

        var autoPunctuationEnabled: Bool = true
        var removeFillersEnabled: Bool = true
        var removeFalseStartsEnabled: Bool = true
        var itnEnabled: Bool = true
        var bulletPointsEnabled: Bool = true
        var vocabularyBoostEnabled: Bool = true
        var polishLevelChat: String = "clean"
        var polishLevelEmail: String = "clean"
        var polishLevelOther: String = "clean"
        var writingStyleRules: [WritingStyleRule] = []
        var dictationFinishingMode: String = "balanced"
        var selectionTransformEnabled: Bool = false
        var emailSignoffName: String? = nil
        var emailSignatureEnabled: Bool = false
        var cloudPersonalizationExamplesEnabled: Bool = false

        var meetingRecordingEnabled: Bool = true
        var meetingSummarizationEnabled: Bool = true
        var meetingSummaryStyle: String = "standard"
        var meetingEnhancementMode: String = "automatic"
        var meetingAutoOpenEnhancedNotes: Bool = false
        var meetingAutoOpenFloatingNotes: Bool = false
        var meetingAutoOpenLiveNotes: Bool = true
        var meetingVoiceprintLearningEnabled: Bool = true
        var meetingWebhookEnabled: Bool = false
        var meetingWebhookURL: String = ""
        var meetingWebhookSecret: String = ""
        var meetingScreenContextEnabled: Bool = false
        var meetingScreenContextMode: String = ScreenContextMode.autoShare.rawValue
        var meetingScreenContextVisualAI: String = ScreenContextVisualAIMode.off.rawValue
        var meetingScreenContextSaveThumbnails: Bool = true
        var screenRecordingAuthorized: Bool = false
        var peopleGravatarLookupEnabled: Bool = true
        var selfEmails: [String] = []
        var detectedSelfEmails: [String] = []
        var sidebarHiddenShortcuts: [String] = []

        var historyRetentionDays: Int = 90
        var contextMetadataEnabled: Bool = true
        var ambientContextEnabled: Bool = true
        var hipaaMode: Bool = false
        var crashDiagnosticsEnabled: Bool = true
        var analyticsEnabled: Bool = true
        var extendedTelemetryEnabled: Bool = false
        var localAPIEnabled: Bool = false
        var localAPIPort: Int = Int(LocalAPIServer.defaultPort)
        var localAPIRunning: Bool = false

        var autoLearnVocabularyEnabled: Bool = true
        var aiCommandsEnabled: Bool = true
        var aiCommandDefaultBotId: String = "claude-code"
        var aiCommandDefaultFolder: String = ""
        var aiCommandFolderBindings: [AICommandFolderBinding] = []
        var aiCommandReplyMode: String = CommandReplyMode.adaptive.rawValue
        /// Welcome cards the user closed (ids chosen by the web UI, e.g. "home", "vault").
        var welcomeCardsDismissed: [String] = []
        /// Up to 2 preferred languages primed for fast switching & model hints.
        var primedLanguages: [String] = []
    }

    struct ClientLaunchResultDTO: Encodable, Equatable {
        let opened: Bool
        let clientId: String
        let clientName: String
        let method: String
        let copiedToClipboard: Bool
        let message: String?
        var replyText: String? = nil
        var steps: [String]? = nil
        var itemId: String? = nil
    }

    struct CommandTargetDTO: Encodable, Equatable {
        let id: String
        let name: String
        let installed: Bool
        let supportsDeepLink: Bool
        var kind: String? = nil
        var preset: String? = nil
        var host: String? = nil
        var hasSecret: Bool? = nil
        var enabled: Bool? = nil
        var triggerPrefix: String? = nil
    }

    struct CommandWebhookDTO: Encodable, Equatable {
        let id: String
        let name: String
        let preset: String
        let url: String
        let host: String?
        let authMode: String
        let authHeaderName: String?
        let signaturePrefix: String?
        let payloadFormat: String
        let triggerPrefix: String?
        let includeContext: Bool
        let extraHeaderNames: [String]
        let enabled: Bool
        let hasSecret: Bool
        let secretHint: String?
    }

    struct FolderPickResultDTO: Encodable, Equatable {
        let path: String?
    }

    struct ClipboardReadResultDTO: Encodable, Equatable {
        let text: String?
    }

    struct DictionaryEntryDTO: Encodable, Equatable {
        let id: String
        let spoken: String
        let written: String
        let autoLearned: Bool
    }

    struct VaultInfo: Encodable, Equatable {
        let workspacePath: String
        let dictationCount: Int
        let meetingCount: Int
        let memoCount: Int
        let historyRetentionDays: Int
        let mcpEnabled: Bool
        let mcpActive: Bool
    }

    // MARK: - Dispatch

    private struct TextParams: Decodable {
        var text: String?
    }

    private struct EnabledParams: Decodable {
        let enabled: Bool
    }

    private struct IDParams: Decodable {
        var id: String?
    }

    private struct DictionaryAddParams: Decodable {
        var spoken: String?
        var written: String?
    }

    private struct MicReorderParams: Decodable {
        let uids: [String]
    }

    private struct MicForgetParams: Decodable {
        let uid: String
    }

    private struct PasteTestParams: Decodable {
        var text: String?
    }

    private struct StepParams: Decodable {
        var step: String?
    }

    private struct ClientOpenParams: Decodable {
        let id: String
        var prompt: String?
        var folderPath: String?
    }

    private struct CommandRunParams: Decodable {
        let prompt: String
        var botId: String?
        var folderPath: String?
    }

    private struct SaveCommandWebhookParams: Decodable {
        var id: String?
        let name: String
        var preset: String?
        let url: String
        var authMode: String?
        var authHeaderName: String?
        var signaturePrefix: String?
        var payloadFormat: String?
        var triggerPrefix: String?
        var includeContext: Bool?
        var extraHeaders: [String: String]?
        var keepExtraHeaderNames: [String]?
        var enabled: Bool?
        var secret: String?
        var clearSecret: Bool?
        var setAsDefault: Bool?
        var pairingSessionId: String?
    }

    private struct CommandPairingStartParams: Decodable {
        let preset: String
        var launchApp: Bool?
    }

    private struct CommandPairingCancelParams: Decodable {
        var sessionId: String?
    }

    private struct CommandWebhookDeleteParams: Decodable {
        let id: String
    }

    private struct CommandWebhookTestParams: Decodable {
        var id: String?
        var draft: SaveCommandWebhookParams?
        var prompt: String?
    }

    static func resolveRevealPath(
        params: [String: Any],
        defaultRoot: URL = AppSupportPaths.resonantRoot(),
        fileManager: FileManager = .default
    ) -> (path: String, isDirectory: Bool)? {
        if let raw = (params["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            let resolved = URL(fileURLWithPath: expanded).standardizedFileURL.path
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: resolved, isDirectory: &isDir) else {
                return nil
            }
            return (resolved, isDir.boolValue)
        }
        return (defaultRoot.path, true)
    }

    func handleSettingsAndMCP(method: String, params: [String: Any]) async throws -> any Encodable {
        let appState = try requireAppState()
        switch method {
        case "clipboard.write":
            guard let text = try BridgeParams.decode(TextParams.self, from: params).text else { return OK(ok: false) }
            NSPasteboard.general.clearContents()
            let wrote = NSPasteboard.general.setString(text, forType: .string)
            return OK(ok: wrote)

        case "clipboard.read":
            return ClipboardReadResultDTO(text: NSPasteboard.general.string(forType: .string))

        case "mcp.status":
            return mcpStatus(appState: appState)

        case "mcp.setEnabled":
            let enabled = try BridgeParams.decode(EnabledParams.self, from: params, errorDescription: "mcp.setEnabled needs enabled").enabled
            appState.settingsManager.mcpServerEnabled = enabled
            return mcpStatus(appState: appState)

        case "mcp.refresh":
            MCPManager.MCPClient.invalidateInstalledClientsCache()
            await appState.mcpManager.refresh()
            return mcpStatus(appState: appState)

        case "mcp.register":
            let id = try BridgeParams.decode(IDParams.self, from: params, errorDescription: "mcp.register needs MCP on and an id").id
            guard appState.settingsManager.mcpServerEnabled, let id else {
                throw BridgeError(errorDescription: "mcp.register needs MCP on and an id")
            }
            MCPManager.MCPClient.invalidateInstalledClientsCache()
            await appState.mcpManager.register(clientID: id)
            return Self.makeMCPCheck(await appState.mcpManager.check())

        case "mcp.check":
            MCPManager.MCPClient.invalidateInstalledClientsCache()
            if appState.settingsManager.mcpServerEnabled { await appState.mcpManager.refresh() }
            let report = await appState.mcpManager.check()
            return Self.makeMCPCheck(report)

        case "settings.full":
            let detected = await appState.calendarHintSource.currentUserEmails()
            return fullSettings(appState: appState, detectedSelfEmails: detected)

        case "settings.update":
            let patch = (params["patch"] as? [String: Any]) ?? params
            let settings = appState.settingsManager
            let prevLabs = settings.currentLabsFlags
            let prevDictationStyle = settings.dictationIndicatorStyle
            let prevBottomPillLayout = settings.bottomPillLayout
            let prevMeetingStyle = settings.meetingIndicatorStyle
            let prevPinnedDisplayId = settings.pinnedDisplayId

            var remainingPatch = patch
            let requestedHipaaMode = remainingPatch.removeValue(forKey: "hipaaMode") as? Bool
            let requestedAnalyticsEnabled = remainingPatch.removeValue(forKey: "analyticsEnabled") as? Bool
            let requestedBetaUpdates = remainingPatch.removeValue(forKey: "betaUpdates") as? Bool
            let requestedExtendedTelemetry = remainingPatch.removeValue(forKey: "extendedTelemetryEnabled") as? Bool

            if let enabled = requestedHipaaMode, settings.hipaaMode != enabled {
                settings.hipaaMode = enabled
            }
            if let enabled = requestedAnalyticsEnabled {
                appState.setAnalyticsEnabled(enabled)
            }
            Self.applySettingsPatch(
                remainingPatch,
                to: settings,
                autoEnableExtendedTelemetry: false
            )
            if let enabled = requestedBetaUpdates {
                appState.setBetaTesterEnabled(enabled)
            }

            let nextLabs = settings.currentLabsFlags
            var didAutoEnableExtended = false
            if let explicitExtended = requestedExtendedTelemetry {
                appState.setExtendedTelemetryEnabled(explicitExtended, source: "privacy_settings")
            } else if SettingsManager.shouldAutoEnableExtendedTelemetry(
                previous: prevLabs,
                next: nextLabs,
                explicitExtendedTelemetryInPatch: false,
                analyticsEnabled: settings.analyticsEnabled,
                hipaaMode: settings.hipaaMode,
                currentExtendedTelemetry: settings.extendedTelemetryEnabled
            ) {
                appState.setExtendedTelemetryEnabled(true, source: "labs_auto_enable")
                didAutoEnableExtended = true
            }

            var anyLabsOrIndicatorChanged = false
            if nextLabs.allIndicators != prevLabs.allIndicators {
                anyLabsOrIndicatorChanged = true
                appState.analyticsManager.recordLabsFeatureFlagChanged(
                    flag: "all_indicators",
                    enabled: nextLabs.allIndicators,
                    autoEnabledExtendedTelemetry: didAutoEnableExtended && !prevLabs.allIndicators && nextLabs.allIndicators
                )
            }
            if nextLabs.clearGlassPill != prevLabs.clearGlassPill {
                anyLabsOrIndicatorChanged = true
                appState.analyticsManager.recordLabsFeatureFlagChanged(
                    flag: "clear_glass_pill",
                    enabled: nextLabs.clearGlassPill,
                    autoEnabledExtendedTelemetry: didAutoEnableExtended && !prevLabs.clearGlassPill && nextLabs.clearGlassPill
                )
            }
            if nextLabs.glassCircle != prevLabs.glassCircle {
                anyLabsOrIndicatorChanged = true
                appState.analyticsManager.recordLabsFeatureFlagChanged(
                    flag: "glass_circle",
                    enabled: nextLabs.glassCircle,
                    autoEnabledExtendedTelemetry: didAutoEnableExtended && !prevLabs.glassCircle && nextLabs.glassCircle
                )
            }
            if nextLabs.liveFieldStreaming != prevLabs.liveFieldStreaming {
                anyLabsOrIndicatorChanged = true
                appState.analyticsManager.recordLabsFeatureFlagChanged(
                    flag: "live_field_streaming",
                    enabled: nextLabs.liveFieldStreaming,
                    autoEnabledExtendedTelemetry: didAutoEnableExtended && !prevLabs.liveFieldStreaming && nextLabs.liveFieldStreaming
                )
            }
            if nextLabs.meetingTags != prevLabs.meetingTags {
                anyLabsOrIndicatorChanged = true
                appState.analyticsManager.recordLabsFeatureFlagChanged(
                    flag: "meeting_tags",
                    enabled: nextLabs.meetingTags,
                    autoEnabledExtendedTelemetry: didAutoEnableExtended && !prevLabs.meetingTags && nextLabs.meetingTags
                )
            }
            if nextLabs.smartAutoStop != prevLabs.smartAutoStop {
                anyLabsOrIndicatorChanged = true
                appState.analyticsManager.recordLabsFeatureFlagChanged(
                    flag: "smart_auto_stop",
                    enabled: nextLabs.smartAutoStop,
                    autoEnabledExtendedTelemetry: didAutoEnableExtended && !prevLabs.smartAutoStop && nextLabs.smartAutoStop
                )
            }
            let nextDictationStyle = settings.dictationIndicatorStyle
            let nextBottomPillLayout = settings.bottomPillLayout
            if nextDictationStyle != prevDictationStyle || nextBottomPillLayout != prevBottomPillLayout {
                anyLabsOrIndicatorChanged = true
                appState.analyticsManager.recordIndicatorSelection(
                    wing: "dictation",
                    style: nextDictationStyle.rawValue,
                    layout: nextDictationStyle == .bottomPill ? nextBottomPillLayout.rawValue : nil,
                    previousStyle: prevDictationStyle.rawValue,
                    source: "settings"
                )
            }
            let nextMeetingStyle = settings.meetingIndicatorStyle
            if nextMeetingStyle != prevMeetingStyle {
                anyLabsOrIndicatorChanged = true
                appState.analyticsManager.recordIndicatorSelection(
                    wing: "meetings",
                    style: nextMeetingStyle.rawValue,
                    layout: nil,
                    previousStyle: prevMeetingStyle.rawValue,
                    source: "settings"
                )
            }
            if anyLabsOrIndicatorChanged {
                appState.analyticsManager.syncLabsTelemetryProperties()
            }
            let detected = await appState.calendarHintSource.currentUserEmails()
            if let rawSelfEmails = patch["selfEmails"] as? [String] {
                try OrganizationStore.shared.replaceSelfEmails(
                    rawSelfEmails,
                    userEmail: appState.settingsManager.userEmail,
                    detectedEmails: detected
                )
            }
            if patch.keys.contains("sidebarHiddenShortcuts") {
                push("feed.changed", payload: nil)
            }
            let needsFullHotkeyReconfigure = patch.keys.contains("hotkeyTrigger")
                || patch.keys.contains("hotkeyAlternateTriggers")
                || patch.keys.contains("hotkeyMode")
                || patch.keys.contains("hotkeyHoldLockEnabled")
            if needsFullHotkeyReconfigure {
                let settings = appState.settingsManager
                appState.hotkeyManager.reconfigure(
                    triggers: settings.hotkeyTriggers,
                    mode: settings.hotkeyMode,
                    holdToTalkLockEnabled: settings.hotkeyHoldLockEnabled,
                    doubleTapLockEnabled: settings.hotkeyDoubleTapLockEnabled
                )
            } else if patch.keys.contains("hotkeyDoubleTapLockEnabled") {
                appState.hotkeyManager.setDoubleTapLockEnabled(appState.settingsManager.hotkeyDoubleTapLockEnabled)
            }
            if patch.keys.contains("microphoneSelection")
                || patch.keys.contains("inputDeviceUID")
                || patch.keys.contains("followSystemMicrophone")
                || patch.keys.contains("meetingUseSelectedMicrophone") {
                appState.didChangeInputSelection()
            }
            if patch.keys.contains("meetingWebhookEnabled") || patch.keys.contains("meetingWebhookURL") {
                let settings = appState.settingsManager
                Task { @MainActor in
                    await appState.meetingWebhookSender.reconcileDestination(
                        currentURL: settings.meetingWebhookURL,
                        isEnabled: settings.meetingWebhookEnabled
                    )
                }
            }
            if (patch["meetingVoiceprintLearningEnabled"] as? Bool == true)
                || (patch["meetingRecordingEnabled"] as? Bool == true) {
                SpeakerModelDownloadTracker.shared.ensureAllDownloaded()
            }
            if patch.keys.contains("transcriptionLanguage") || patch.keys.contains("primedLanguages") {
                appState.handleLanguageSettingsChanged()
            }
            if settings.pinnedDisplayId != prevPinnedDisplayId {
                appState.repositionAllIndicatorsForDisplayChange()
            }
            if let soundsEnabled = patch["soundsEnabled"] as? Bool {
                appState.audioCuePlayer.enabled = soundsEnabled
                appState.audioCuePlayer.volume = Float(settings.soundsVolume)
                if soundsEnabled {
                    appState.audioCuePlayer.prewarm()
                } else {
                    appState.audioCuePlayer.tearDown()
                }
            } else if patch["soundsVolume"] != nil {
                appState.audioCuePlayer.volume = Float(settings.soundsVolume)
            }
            return fullSettings(appState: appState, detectedSelfEmails: detected)

        case "mic.refresh":
            appState.refreshAudioInputStatus()
            await appState.audioInputDeviceManager.refresh()
            return await fullSettingsAsync(appState: appState)

        case "mic.reorder":
            let p = try BridgeParams.decode(MicReorderParams.self, from: params, errorDescription: "mic.reorder needs uids")
            let settings = appState.settingsManager
            var nextOrder = p.uids.filter { settings.microphonePriorityUIDs.contains($0) || appState.audioInputDeviceManager.device(with: $0) != nil }
            for existing in settings.microphonePriorityUIDs where !nextOrder.contains(existing) {
                nextOrder.append(existing)
            }
            settings.microphonePriorityUIDs = nextOrder
            appState.didChangeInputSelection()
            return await fullSettingsAsync(appState: appState)

        case "mic.forget":
            let uid = try BridgeParams.decode(MicForgetParams.self, from: params, errorDescription: "mic.forget needs uid").uid
            let settings = appState.settingsManager
            settings.microphonePriorityUIDs.removeAll { $0 == uid }
            settings.microphoneDeviceNames.removeValue(forKey: uid)
            if settings.inputDeviceUID == uid {
                settings.microphoneSelection = .automatic
            }
            appState.didChangeInputSelection()
            return await fullSettingsAsync(appState: appState)

        case "mic.testStart":
            startMicLevelMonitor(appState: appState)
            return OK(ok: true)

        case "mic.testStop":
            stopMicLevelMonitor()
            return OK(ok: true)

        case "diagnostics.pasteTest":
            let p = try BridgeParams.decode(PasteTestParams.self, from: params)
            let sampleText = (p.text?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Resonant paste test"
            let report = await appState.runtimeSupportActions.runPasteDiagnosticTest(text: sampleText)
            appState.runtimeSupportActions.recordPasteDiagnosticResult(report)
            return PasteDiagnosticReportDTO(
                deliveryMode: report.deliveryMode.rawValue,
                targetApplicationName: report.targetApplicationName,
                targetBundleId: report.targetBundleID,
                accessibilityTrusted: report.accessibilityTrusted,
                secureInputActive: report.secureInputActive,
                blockingModifierFlags: report.blockingModifierFlagsRawValue,
                deliverySucceeded: report.deliverySucceeded,
                failureType: report.failure?.analyticsValue
            )

        case "account.signIn":
            appState.authWindowController.show(appState: appState)
            return OK(ok: true)

        case "account.signOut":
            await appState.signOut(source: "settings")
            return await fullSettingsAsync(appState: appState)

        case "onboarding.reopen":
            let p = try BridgeParams.decode(StepParams.self, from: params)
            let step = p.step.flatMap(OnboardingStep.init(analyticsKey:)) ?? .welcome
            appState.reopenOnboarding(initialStep: step)
            return OK(ok: true)

        case "dictionary.list":
            return dictionaryEntries(appState: appState)

        case "dictionary.add":
            let p = try BridgeParams.decode(DictionaryAddParams.self, from: params)
            let pair = try Self.validatedDictionaryAddPair(
                spoken: p.spoken,
                written: p.written
            )
            appState.dictionaryStore.add(spoken: pair.spoken, written: pair.written)
            return dictionaryEntries(appState: appState)

        case "dictionary.delete":
            let id = (try BridgeParams.decode(IDParams.self, from: params).id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty,
               let word = appState.dictionaryStore.allWords.first(where: {
                   $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame
                       || $0.spoken.caseInsensitiveCompare(id) == .orderedSame
               }) {
                appState.dictionaryStore.remove(spoken: word.spoken)
            }
            return dictionaryEntries(appState: appState)

        case "vault.info":
            return await vaultInfo(appState: appState)

        case "vault.reveal":
            guard let target = Self.resolveRevealPath(params: params) else {
                return OK(ok: false)
            }
            if target.isDirectory {
                let ok = NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: target.path)
                return OK(ok: ok)
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: target.path)])
                return OK(ok: true)
            }

        case "mcp.openClient":
            let p = try BridgeParams.decode(ClientOpenParams.self, from: params, errorDescription: "mcp.openClient needs id")
            let promptText = p.prompt ?? AIClientLauncher.defaultChatPrompt
            let outcome = AIClientLauncher.open(
                clientId: p.id,
                prompt: promptText,
                folderPath: p.folderPath
            )
            return ClientLaunchResultDTO(
                opened: outcome.opened,
                clientId: outcome.clientId,
                clientName: outcome.clientName,
                method: outcome.method,
                copiedToClipboard: outcome.copiedToClipboard,
                message: outcome.message
            )

        case "commands.targets":
            let webhooks = appState.settingsManager.aiCommandWebhooks
                .filter { CommandWebhookDestination.isValidID($0.id) }
                .map { webhook in
                CommandTargetDTO(
                    id: webhook.id,
                    name: webhook.name,
                    installed: webhook.enabled,
                    supportsDeepLink: true,
                    kind: "webhook",
                    preset: webhook.preset.rawValue,
                    host: webhook.host,
                    hasSecret: CommandWebhookSecretStore.hasSecret(for: webhook.id),
                    enabled: webhook.enabled,
                    triggerPrefix: webhook.triggerPrefix
                )
            }
            let installedIDs = Set(MCPManager.MCPClient.allCases.filter(\.isInstalled).map(\.id))
            let locals = AIClientLauncher.commandTargets.map { target in
                CommandTargetDTO(
                    id: target.id,
                    name: target.name,
                    installed: installedIDs.contains(target.id),
                    supportsDeepLink: target.supportsPromptDeepLink,
                    kind: "local"
                )
            }
            return webhooks + locals

        case "commands.webhooks.list":
            return Self.commandWebhookDTOs(from: appState.settingsManager.aiCommandWebhooks)

        case "commands.webhooks.save":
            let p = try BridgeParams.decode(SaveCommandWebhookParams.self, from: params, errorDescription: "commands.webhooks.save needs name and url")
            let trimmedName = p.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else {
                throw BridgeError(errorDescription: "Enter a connection name.")
            }
            guard CommandWebhookDestination.validateURL(p.url) != nil else {
                throw BridgeError(errorDescription: "Webhook URL must use https:// (or http://localhost).")
            }
            var list = appState.settingsManager.aiCommandWebhooks
            let resolvedID: String
            let existing: CommandWebhookDestination?
            if let rawID = p.id?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
                guard CommandWebhookDestination.isValidID(rawID) else {
                    throw BridgeError(errorDescription: "Invalid webhook identifier.")
                }
                guard let matched = list.first(where: { $0.id == rawID }) else {
                    throw BridgeError(errorDescription: "Webhook destination not found.")
                }
                resolvedID = rawID
                existing = matched
            } else {
                resolvedID = CommandWebhookDestination.makeID()
                existing = nil
            }

            let authMode = p.authMode.flatMap(CommandWebhookAuthMode.init(rawValue:)) ?? .bearer
            let newOrigin = CommandWebhookDestination.endpointOrigin(of: p.url)
            let oldOrigin = existing.flatMap { CommandWebhookDestination.endpointOrigin(of: $0.url) }
            let originChanged = existing != nil && newOrigin != oldOrigin
            let horizontalWS = CharacterSet(charactersIn: " \t")
            let suppliedSecretTrimmed = p.secret?.trimmingCharacters(in: horizontalWS) ?? ""
            let pairingSecret: String? = if p.clearSecret != true && suppliedSecretTrimmed.isEmpty,
                                            let sid = p.pairingSessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
                                            !sid.isEmpty {
                appState.commandPairingCoordinator.consumePairingSecret(sessionId: sid, forWebhookURL: p.url)
            } else {
                nil
            }
            let effectiveSecretTrimmed = !suppliedSecretTrimmed.isEmpty ? suppliedSecretTrimmed : (pairingSecret ?? "")
            if originChanged && authMode != .none && (p.clearSecret == true || effectiveSecretTrimmed.isEmpty) {
                throw BridgeError(errorDescription: "Endpoint changed. Enter a new webhook key before saving.")
            }

            let previousHeaders = (existing != nil && !originChanged)
                ? CommandWebhookSecretStore.readExtraHeaders(for: resolvedID)
                : [:]
            let mergedHeaders = Self.mergedCommandWebhookHeaders(
                previous: previousHeaders,
                keepNames: originChanged ? [] : (p.keepExtraHeaderNames ?? []),
                supplied: p.extraHeaders ?? [:]
            )
            let destination = Self.makeCommandWebhookDestination(
                id: resolvedID,
                from: p,
                name: trimmedName,
                extraHeaderNames: mergedHeaders.keys.sorted()
            )
            let candidateSecret: String? = (p.secret?.trimmingCharacters(in: horizontalWS).isEmpty == false)
                ? p.secret
                : pairingSecret
            if case .failure(let headerError) = CommandWebhookSender.validateHeadersAndAuth(
                destination: destination,
                secret: candidateSecret,
                extraHeaders: mergedHeaders,
                requireSecret: false
            ) {
                throw BridgeError(errorDescription: headerError.message)
            }

            if p.clearSecret == true || (originChanged && authMode == .none) {
                guard CommandWebhookSecretStore.delete(for: resolvedID) else {
                    throw BridgeError(errorDescription: "Could not delete webhook secret from Keychain.")
                }
            } else if !effectiveSecretTrimmed.isEmpty {
                guard CommandWebhookSecretStore.save(secret: candidateSecret ?? effectiveSecretTrimmed, for: resolvedID) else {
                    throw BridgeError(errorDescription: "Could not save webhook secret in Keychain.")
                }
            }

            guard CommandWebhookSecretStore.saveExtraHeaders(mergedHeaders, for: resolvedID) else {
                throw BridgeError(errorDescription: "Could not save webhook headers in Keychain.")
            }

            if let idx = list.firstIndex(where: { $0.id == resolvedID }) {
                list[idx] = destination
            } else {
                list.append(destination)
            }
            appState.settingsManager.aiCommandWebhooks = list
            if p.setAsDefault == true {
                appState.settingsManager.aiCommandDefaultBotId = resolvedID
            }
            if let sid = p.pairingSessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
                appState.commandPairingCoordinator.clearPendingSessionIfMatching(sid)
            }
            return Self.commandWebhookDTOs(from: appState.settingsManager.aiCommandWebhooks)

        case "commands.webhooks.delete":
            let p = try BridgeParams.decode(CommandWebhookDeleteParams.self, from: params, errorDescription: "commands.webhooks.delete needs id")
            let trimmedID = p.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard CommandWebhookDestination.isValidID(trimmedID) else {
                throw BridgeError(errorDescription: "Invalid webhook identifier.")
            }
            guard CommandWebhookSecretStore.delete(for: trimmedID),
                  CommandWebhookSecretStore.deleteExtraHeaders(for: trimmedID) else {
                throw BridgeError(errorDescription: "Could not remove webhook credentials from Keychain.")
            }
            appState.settingsManager.aiCommandWebhooks = appState.settingsManager.aiCommandWebhooks.filter { $0.id != trimmedID }
            if appState.settingsManager.aiCommandDefaultBotId == trimmedID {
                appState.settingsManager.aiCommandDefaultBotId = "claude-code"
            }
            let filteredBindings = appState.settingsManager.aiCommandFolderBindings.filter { $0.botId != trimmedID }
            if filteredBindings.count != appState.settingsManager.aiCommandFolderBindings.count {
                appState.settingsManager.aiCommandFolderBindings = filteredBindings
            }
            return Self.commandWebhookDTOs(from: appState.settingsManager.aiCommandWebhooks)

        case "commands.webhooks.test":
            let p = try BridgeParams.decode(CommandWebhookTestParams.self, from: params)
            let samplePrompt = (p.prompt?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? "Test command from Resonant"
            let destination: CommandWebhookDestination
            let secret: String?
            let extraHeaders: [String: String]
            let horizontalWS = CharacterSet(charactersIn: " \t")
            if let draft = p.draft {
                let draftName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedName = draftName.isEmpty ? "Webhook Test" : draftName
                let rawDraftID = draft.id?.trimmingCharacters(in: .whitespacesAndNewlines)
                let existing = rawDraftID.flatMap { id in
                    CommandWebhookDestination.isValidID(id)
                        ? appState.settingsManager.aiCommandWebhooks.first(where: { $0.id == id })
                        : nil
                }
                let authMode = draft.authMode.flatMap(CommandWebhookAuthMode.init(rawValue:)) ?? .bearer
                let originChanged = existing.map {
                    CommandWebhookDestination.endpointOrigin(of: draft.url) != CommandWebhookDestination.endpointOrigin(of: $0.url)
                } ?? false
                let draftSecretTrimmed = draft.secret?.trimmingCharacters(in: horizontalWS) ?? ""
                if originChanged && authMode != .none && (draft.clearSecret == true || draftSecretTrimmed.isEmpty) {
                    return CommandWebhookTestResult(
                        ok: false,
                        statusCode: nil,
                        latencyMs: 0,
                        message: "Endpoint changed. Enter a new webhook key before testing.",
                        responsePreview: nil
                    )
                }
                let previousHeaders = (existing != nil && !originChanged)
                    ? CommandWebhookSecretStore.readExtraHeaders(for: existing!.id)
                    : [:]
                extraHeaders = Self.mergedCommandWebhookHeaders(
                    previous: previousHeaders,
                    keepNames: originChanged ? [] : (draft.keepExtraHeaderNames ?? []),
                    supplied: draft.extraHeaders ?? [:]
                )
                destination = Self.makeCommandWebhookDestination(
                    id: existing?.id ?? CommandWebhookDestination.makeID(),
                    from: draft,
                    name: resolvedName,
                    extraHeaderNames: extraHeaders.keys.sorted()
                )
                if draft.clearSecret == true {
                    secret = nil
                } else if !draftSecretTrimmed.isEmpty {
                    secret = draft.secret
                } else if let sid = draft.pairingSessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !sid.isEmpty,
                          let pairedSecret = appState.commandPairingCoordinator.peekPairingSecret(sessionId: sid, forWebhookURL: draft.url) {
                    secret = pairedSecret
                } else if !originChanged, let existing {
                    secret = CommandWebhookSecretStore.read(for: existing.id)
                } else {
                    secret = nil
                }
            } else if let id = p.id?.trimmingCharacters(in: .whitespacesAndNewlines),
                      CommandWebhookDestination.isValidID(id),
                      let existing = appState.settingsManager.aiCommandWebhooks.first(where: { $0.id == id }) {
                destination = existing
                secret = CommandWebhookSecretStore.read(for: existing.id)
                extraHeaders = CommandWebhookSecretStore.readExtraHeaders(for: existing.id)
                if !existing.extraHeaderNames.isEmpty && extraHeaders.isEmpty {
                    throw BridgeError(errorDescription: "Saved headers for \(existing.name) could not be read from Keychain.")
                }
            } else {
                throw BridgeError(errorDescription: "Webhook destination not found.")
            }
            return await appState.commandDispatcher.webhookSender.send(
                destination: destination,
                prompt: samplePrompt,
                secret: secret,
                extraHeaders: extraHeaders,
                hipaaMode: appState.settingsManager.hipaaMode,
                context: nil
            )

        case "commands.pickFolder":
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.prompt = "Select Folder"
            let url = try await presentFilePanel(panel)
            return FolderPickResultDTO(path: url?.path)

        case "commands.run":
            let p = try BridgeParams.decode(CommandRunParams.self, from: params, errorDescription: "commands.run needs prompt")
            let outcome = await appState.runAICommand(
                prompt: p.prompt,
                botId: p.botId,
                folderPath: p.folderPath,
                showOverlay: false
            )
            return ClientLaunchResultDTO(
                opened: outcome.opened,
                clientId: outcome.clientId,
                clientName: outcome.clientName,
                method: outcome.method,
                copiedToClipboard: outcome.copiedToClipboard,
                message: outcome.message,
                replyText: outcome.replyText,
                steps: outcome.steps.isEmpty ? nil : outcome.steps,
                itemId: outcome.itemId
            )

        case "commands.pairing.start":
            let p = try BridgeParams.decode(CommandPairingStartParams.self, from: params, errorDescription: "commands.pairing.start needs preset")
            let preset = CommandWebhookPreset(rawValue: p.preset) ?? .custom
            let sessionInfo = try await appState.commandPairingCoordinator.startPairing(preset: preset)
            let preferCallbackLink = !CommandPairingCoordinator.deepLinkTargetsCurrentBundle()
            let fullInstructions = CommandPairingCoordinator.buildAgentSetupInstructions(
                preset: preset,
                callbackURL: sessionInfo.callbackUrl,
                deepLinkURL: sessionInfo.deepLinkUrl,
                compact: false,
                preferCallbackLink: preferCallbackLink
            )
            let compactInstructions = CommandPairingCoordinator.buildAgentSetupInstructions(
                preset: preset,
                callbackURL: sessionInfo.callbackUrl,
                deepLinkURL: sessionInfo.deepLinkUrl,
                compact: true,
                preferCallbackLink: preferCallbackLink
            )
            let pb = NSPasteboard.general
            pb.clearContents()
            let copied = pb.setString(fullInstructions, forType: .string)
            var launchedApp = false
            var launchMethod: String? = copied ? "clipboard" : nil
            var launchMessage: String? = nil
            if p.launchApp == true && (preset == .grokbot || preset == .openclaw) {
                let launch = AIClientLauncher.open(
                    clientId: preset.rawValue,
                    prompt: compactInstructions,
                    copyFallbackToClipboard: false
                )
                launchedApp = launch.opened
                if launch.opened {
                    launchMethod = launch.method
                    launchMessage = copied
                        ? "Opened \(launch.clientName) — setup instructions copied too."
                        : "Opened \(launch.clientName)."
                } else {
                    launchMessage = copied
                        ? "\(launch.clientName) app unavailable. Full setup instructions copied to clipboard."
                        : launch.message
                }
            }
            if launchMessage == nil {
                launchMessage = copied ? "Setup instructions copied to clipboard." : "Setup instructions ready."
            }
            return CommandPairingStartResult(
                sessionId: sessionInfo.sessionId,
                nonce: sessionInfo.nonce,
                preset: sessionInfo.preset,
                callbackUrl: sessionInfo.callbackUrl,
                deepLinkUrl: sessionInfo.deepLinkUrl,
                instructions: fullInstructions,
                expiresAt: sessionInfo.expiresAt,
                launchedApp: launchedApp,
                launchMethod: launchMethod,
                copiedToClipboard: copied,
                launchMessage: launchMessage
            )

        case "commands.pairing.pending":
            return appState.commandPairingCoordinator.pendingPairingState()

        case "commands.pairing.cancel":
            let p = (try? BridgeParams.decode(CommandPairingCancelParams.self, from: params)) ?? CommandPairingCancelParams(sessionId: nil)
            appState.commandPairingCoordinator.cancelPairing(sessionId: p.sessionId)
            return OK(ok: true)

        default:
            throw BridgeError(errorDescription: "Unknown method \(method)")
        }
    }

    private func startMicLevelMonitor(appState: AppState) {
        stopMicLevelMonitor()
        let monitor = MicrophoneInputLevelMonitor()
        micMonitor = monitor
        let uid = appState.resolvedInputDevice?.id
        micTestTask = Task { @MainActor [weak self, weak appState] in
            async let runTask: Void = monitor.run(deviceUID: uid) { active in
                appState?.setSettingsMicrophoneMeterActive(active)
            }
            struct MicTestLevelPayload: Encodable {
                let level: Double
                let status: String
            }
            var lastQuantizedMilli = -1
            var lastStatusRaw: String?
            while !Task.isCancelled {
                guard let self, !self.lifecycle.isTornDown, self.lifecycle.isVisible else { break }
                let perceptual = Self.perceptualMicLevel(monitor.level)
                let quantizedMilli = Int((perceptual * 1000).rounded())
                let statusRaw = monitor.status.rawValue
                if quantizedMilli != lastQuantizedMilli || statusRaw != lastStatusRaw {
                    lastQuantizedMilli = quantizedMilli
                    lastStatusRaw = statusRaw
                    self.push("mic.testLevel", payload: MicTestLevelPayload(
                        level: perceptual,
                        status: statusRaw
                    ))
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            monitor.stop()
            _ = await runTask
        }
    }

    private func stopMicLevelMonitor() {
        micTestTask?.cancel()
        micTestTask = nil
        micMonitor?.stop()
        micMonitor = nil
    }

    // MARK: - Builders

    static func validatedDictionaryAddPair(spoken: String?, written: String?) throws -> (spoken: String, written: String) {
        let trimmedWritten = (written ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedWritten.isEmpty else {
            throw BridgeError(errorDescription: "Enter a word or phrase.")
        }
        let rawSpoken = (spoken ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSpoken = rawSpoken.isEmpty ? trimmedWritten.lowercased() : rawSpoken
        guard resolvedSpoken != trimmedWritten else {
            throw BridgeError(errorDescription: "Enter a different “When I say” form when the written form is already lowercase.")
        }
        return (resolvedSpoken, trimmedWritten)
    }

    static func claudeCliCommand(scriptPath: String? = nil) -> String {
        let resolved = scriptPath ?? MCPManager.scriptURL.path
        let pathArg = resolved.contains(" ") ? "\"\(resolved)\"" : resolved
        return "claude mcp add -s user \(MCPManager.serverKey) -- \(pathArg)"
    }

    static func makeMCPStatus(
        enabled: Bool,
        active: Bool,
        scriptPath: String?,
        registeredClients: [String],
        installedClients: [String] = [],
        clients: [ClientInfo] = [],
        health: String = "unknown",
        lastCheck: MCPCheck? = nil,
        configJson: String? = nil,
        codexToml: String? = nil,
        scriptURLPath: String? = nil
    ) -> MCPStatus {
        let resolvedScriptURLPath = scriptURLPath ?? MCPManager.scriptURL.path
        return MCPStatus(
            enabled: enabled,
            active: active,
            scriptPath: scriptPath,
            registeredClients: registeredClients,
            knownClients: MCPManager.MCPClient.allCases.map(\.rawValue),
            installedClients: installedClients,
            clients: clients,
            health: health,
            lastCheck: lastCheck,
            configJson: configJson ?? MCPManager.configSnippet,
            codexToml: codexToml ?? MCPManager.codexConfigSnippet,
            claudeCliCommand: claudeCliCommand(scriptPath: resolvedScriptURLPath)
        )
    }

    func mcpStatus(appState: AppState) -> MCPStatus {
        let manager = appState.mcpManager
        let infos = MCPManager.MCPClient.allCases.map { client in
            ClientInfo(
                id: client.id, name: client.rawValue, bundleIds: client.bundleIds, installed: client.isInstalled,
                auto: client.canAutoRegister,
                configPath: client.configURL.map { ($0.path as NSString).abbreviatingWithTildeInPath },
                manualHint: client.manualHint,
                supportsDeepLink: AIClientLauncher.supportsPromptDeepLink(clientId: client.id)
            )
        }
        return Self.makeMCPStatus(
            enabled: appState.settingsManager.mcpServerEnabled,
            active: manager.isActive,
            scriptPath: manager.installedScriptPath ?? (manager.isActive ? MCPManager.scriptURL.path : nil),
            registeredClients: manager.registeredClients.map(\.rawValue),
            installedClients: infos.filter(\.installed).map(\.name),
            clients: infos,
            health: manager.health.rawValue,
            lastCheck: manager.lastReport.map { Self.makeMCPCheck($0, now: manager.lastCheckedAt ?? Date()) }
        )
    }

    static func makeMCPCheck(_ report: MCPManager.CheckReport, now: Date = Date()) -> MCPCheck {
        MCPCheck(
            serverOK: report.serverOK,
            toolCount: report.toolCount,
            serverDetail: report.serverDetail,
            clients: report.clients.map { .init(id: $0.client.id, name: $0.client.rawValue, state: $0.state.rawValue, detail: $0.detail) },
            checkedAt: ISO8601DateFormatter().string(from: now)
        )
    }

    static func hotkeyTriggerOptions(current: HotkeyTrigger) -> [TriggerOption] {
        let presets: [HotkeyTrigger] = [
            .fn,
            .rightOption,
            .custom(keyCode: 54),  // Right Command
            .custom(keyCode: 60),  // Right Shift
            .custom(keyCode: 62),  // Right Control
            .custom(keyCode: 58),  // Left Option
            .custom(keyCode: 59),  // Left Control
            .custom(keyCode: 105), // F13
            .custom(keyCode: 107), // F14
            .custom(keyCode: 113), // F15
        ]
        var ordered = presets
        if current.isAllowedAsGlobalTrigger, !ordered.contains(current) {
            ordered.insert(current, at: 0)
        }
        return ordered.map { TriggerOption(id: $0.rawValue, label: $0.displayName) }
    }

    static func displayOptions(from raw: [(id: Int, name: String, isPrimary: Bool)]) -> [DisplayOption] {
        let baseNames: [String] = raw.enumerated().map { index, item in
            let trimmed = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Display \(index + 1)" : trimmed
        }
        var totalCounts: [String: Int] = [:]
        for base in baseNames {
            totalCounts[base.lowercased(), default: 0] += 1
        }
        var seenCounts: [String: Int] = [:]
        return zip(raw, baseNames).map { item, base in
            let key = base.lowercased()
            let finalName: String
            if (totalCounts[key] ?? 0) > 1 {
                let occurrence = (seenCounts[key] ?? 0) + 1
                seenCounts[key] = occurrence
                finalName = "\(base) (\(occurrence))"
            } else {
                finalName = base
            }
            return DisplayOption(id: item.id, name: finalName, isPrimary: item.isPrimary)
        }
    }

    static func currentDisplayOptions() -> [DisplayOption] {
        let raw = NSScreen.screens.enumerated().map { index, screen in
            (id: Int(screen.displayID), name: screen.localizedName, isPrimary: index == 0)
        }
        return displayOptions(from: raw)
    }

    static func makeFullSettings(
        settings: SettingsManager,
        mics: [Mic],
        templates: [TemplateOption],
        calendarAuthorized: Bool,
        isLoggedIn: Bool,
        hasHardwareNotch: Bool = false,
        commandShortcutEnabled: Bool? = nil,
        totalWords: Int = 0,
        levelProgress: Double = 0,
        wordsToNextLevel: Int? = nil,
        currentLevel: LevelSystem.Level = LevelSystem.levels[0],
        resolvedInputDeviceName: String? = nil,
        inputRoutingMessage: String? = nil,
        isLidClosed: Bool = false,
        localAPIPort: Int = Int(LocalAPIServer.defaultPort),
        localAPIRunning: Bool = false,
        selfEmails: [String] = [],
        detectedSelfEmails: [String] = [],
        availableDisplays: [DisplayOption] = []
    ) -> FullSettings {
        let resolvedCommand = commandShortcutEnabled ?? settings.aiCommandsEnabled
        let legend = HotkeyShortcutsLegend.shortcutRows(
            mode: settings.hotkeyMode,
            triggerKeycap: settings.hotkeyTrigger.keycapName,
            holdLockEnabled: settings.hotkeyHoldLockEnabled,
            doubleTapLockEnabled: settings.hotkeyDoubleTapLockEnabled,
            commandShortcutEnabled: resolvedCommand
        )
        let fnReason = settings.hotkeyTrigger == .fn ? HotkeyDiagnostics.current().fnFallbackReason : nil
        let levelIndex = LevelSystem.levels.firstIndex(where: { $0.name == currentLevel.name }) ?? 0
        let levelColors = LevelSystem.levels.enumerated().map { idx, lvl in
            LevelColorDTO(
                index: idx,
                name: lvl.name,
                abbreviation: lvl.abbreviation,
                minWords: lvl.minWords,
                hue: lvl.hue,
                hex: lvl.color,
                unlocked: idx <= levelIndex
            )
        }
        let micSel: String = {
            switch settings.microphoneSelection {
            case .automatic: return "automatic"
            case .systemDefault: return "systemDefault"
            case .device(let uid): return uid
            }
        }()

        return FullSettings(
            showInDock: settings.showInDock,
            launchAtLogin: settings.launchAtLogin,
            betaUpdates: settings.betaTesterEnabled,
            dictationAtBottom: settings.dictationIndicatorAtBottom,
            hasHardwareNotch: hasHardwareNotch,
            hotkeyTrigger: settings.hotkeyTrigger.rawValue,
            hotkeyTriggerLabel: settings.hotkeyTrigger.displayName,
            hotkeyTriggerOptions: hotkeyTriggerOptions(current: settings.hotkeyTrigger),
            hotkeyMode: settings.hotkeyMode.rawValue,
            hotkeyHoldLockEnabled: settings.hotkeyHoldLockEnabled,
            hotkeyDoubleTapLockEnabled: settings.hotkeyDoubleTapLockEnabled,
            commandShortcutEnabled: resolvedCommand,
            liveTranscriptPreviewEnabled: settings.liveTranscriptPreviewEnabled,
            liveFieldStreamingEnabled: settings.liveFieldStreamingEnabled,
            transcriptionLanguage: settings.transcriptionLanguage,
            inputDeviceUID: settings.inputDeviceUID,
            followSystemMicrophone: settings.followSystemMicrophone,
            availableMics: mics,
            memoLiveTranscriptPreviewEnabled: settings.memoLiveTranscriptPreviewEnabled,
            saveAudioEnabled: settings.saveAudioEnabled,
            meetingJoinPromptEnabled: settings.meetingJoinPromptEnabled,
            meetingAutoStartEnabled: settings.meetingAutoStartEnabled,
            meetingAutoStopEnabled: settings.meetingAutoStopEnabled,
            meetingUseCalendarHints: settings.meetingUseCalendarHints,
            meetingUseSelectedMicrophone: settings.meetingUseSelectedMicrophone,
            meetingSaveAudio: settings.meetingSaveAudio,
            meetingDefaultTemplateID: settings.meetingDefaultTemplateID,
            templates: templates,
            calendarAuthorized: calendarAuthorized,
            isLoggedIn: isLoggedIn,
            userEmail: settings.userEmail,
            userDisplayName: settings.userDisplayName,
            notchHidden: settings.notchHidden,
            notchIdleVisible: settings.notchIdleVisible,
            overlayMode: settings.overlayMode.rawValue,
            dictationIndicatorStyle: settings.dictationIndicatorStyle.rawValue,
            bottomPillLayout: settings.bottomPillLayout.rawValue,
            glassPillClearGlass: settings.glassPillClearGlass,
            glassCircleEnabled: settings.glassCircleEnabled,
            glassCircleHideWhenIdle: settings.glassCircleHideWhenIdle,
            glassCirclePositionPinned: settings.glassCirclePositionPinned,
            isGlassCircleAtHome: settings.isGlassCircleAtHome,
            labsAllIndicatorsEnabled: settings.labsAllIndicatorsEnabled,
            labsMeetingTagsEnabled: settings.labsMeetingTagsEnabled,
            labsSmartAutoStopEnabled: settings.labsSmartAutoStopEnabled,
            glassOrbSize: settings.glassOrbSize.rawValue,
            glassOrbTint: settings.glassOrbTint.rawValue,
            glassOrbOpacity: settings.glassOrbOpacity,
            glassOrbPositionX: Double(settings.glassOrbPosition.x),
            glassOrbPositionY: Double(settings.glassOrbPosition.y),
            meetingIndicatorStyle: settings.meetingIndicatorStyle.rawValue,
            glassOnlyIndicators: settings.isGlassOnlyIndicators,
            pinnedDisplayId: settings.pinnedDisplayId,
            availableDisplays: availableDisplays,
            recoverableDictationIssueNoticesEnabled: settings.recoverableDictationIssueNoticesEnabled,
            dictationOrbHue: settings.dictationOrbHue,
            defaultOrbHue: 0.60,
            soundsEnabled: settings.soundsEnabled,
            soundsVolume: settings.soundsVolume,
            currentLevelName: currentLevel.name,
            currentLevelNumber: levelIndex + 1,
            currentLevelIndex: levelIndex,
            totalWords: totalWords,
            levelProgress: levelProgress,
            wordsToNextLevel: wordsToNextLevel,
            levelColors: levelColors,
            hotkeyAlternateTriggers: settings.hotkeyAlternateTriggers.map(\.rawValue),
            hotkeyShortcutsLegend: legend,
            fnFallbackReason: fnReason,
            copyToClipboardEnabled: settings.copyToClipboardEnabled,
            autoSendEnabled: settings.autoSendEnabled,
            pasteDeliveryMode: settings.pasteDeliveryMode.rawValue,
            microphoneSelection: micSel,
            microphonePriorityUIDs: settings.microphonePriorityUIDs,
            microphoneDeviceNames: settings.microphoneDeviceNames,
            resolvedInputDeviceName: resolvedInputDeviceName,
            inputRoutingMessage: inputRoutingMessage,
            isLidClosed: isLidClosed,
            pauseMediaWhileRecording: settings.pauseMediaWhileRecording,
            duckSystemAudioWhileRecording: settings.duckSystemAudioWhileRecording,
            lowLatencyMode: settings.lowLatencyMode,
            hotMicEnabled: settings.hotMicEnabled,
            hotWord: settings.hotWord,
            autoPunctuationEnabled: settings.autoPunctuationEnabled,
            removeFillersEnabled: settings.removeFillersEnabled,
            removeFalseStartsEnabled: settings.removeFalseStartsEnabled,
            itnEnabled: settings.itnEnabled,
            bulletPointsEnabled: settings.bulletPointsEnabled,
            vocabularyBoostEnabled: settings.vocabularyBoostEnabled,
            polishLevelChat: settings.polishLevelChat.rawValue,
            polishLevelEmail: settings.polishLevelEmail.rawValue,
            polishLevelOther: settings.polishLevelOther.rawValue,
            writingStyleRules: settings.writingStyleRules,
            dictationFinishingMode: settings.dictationFinishingMode.rawValue,
            selectionTransformEnabled: settings.selectionTransformEnabled,
            emailSignoffName: settings.emailSignoffName,
            emailSignatureEnabled: settings.emailSignatureEnabled,
            cloudPersonalizationExamplesEnabled: settings.cloudPersonalizationExamplesEnabled,
            meetingRecordingEnabled: settings.meetingRecordingEnabled,
            meetingSummarizationEnabled: settings.meetingSummarizationEnabled,
            meetingSummaryStyle: settings.meetingSummaryStyle.rawValue,
            meetingEnhancementMode: settings.meetingEnhancementMode.rawValue,
            meetingAutoOpenEnhancedNotes: settings.meetingAutoOpenEnhancedNotes,
            meetingAutoOpenFloatingNotes: settings.meetingAutoOpenFloatingNotes,
            meetingAutoOpenLiveNotes: settings.meetingAutoOpenLiveNotes,
            meetingVoiceprintLearningEnabled: settings.meetingVoiceprintLearningEnabled,
            meetingWebhookEnabled: settings.meetingWebhookEnabled,
            meetingWebhookURL: settings.meetingWebhookURL,
            meetingWebhookSecret: settings.meetingWebhookSecret,
            meetingScreenContextEnabled: settings.meetingScreenContextEnabled,
            meetingScreenContextMode: settings.meetingScreenContextMode,
            meetingScreenContextVisualAI: settings.meetingScreenContextVisualAI,
            meetingScreenContextSaveThumbnails: settings.meetingScreenContextSaveThumbnails,
            screenRecordingAuthorized: MeetingScreenContextObserver.isAuthorized,
            peopleGravatarLookupEnabled: settings.peopleGravatarLookupEnabled,
            selfEmails: selfEmails,
            detectedSelfEmails: detectedSelfEmails,
            sidebarHiddenShortcuts: settings.sidebarHiddenShortcuts,
            historyRetentionDays: settings.historyRetentionDays,
            contextMetadataEnabled: settings.contextMetadataEnabled,
            ambientContextEnabled: settings.ambientContextEnabled,
            hipaaMode: settings.hipaaMode,
            crashDiagnosticsEnabled: settings.crashDiagnosticsEnabled,
            analyticsEnabled: settings.analyticsEnabled,
            extendedTelemetryEnabled: settings.effectiveExtendedTelemetryEnabled,
            localAPIEnabled: settings.localAPIEnabled,
            localAPIPort: localAPIPort,
            localAPIRunning: localAPIRunning,
            autoLearnVocabularyEnabled: settings.autoLearnVocabularyEnabled,
            aiCommandsEnabled: settings.aiCommandsEnabled,
            aiCommandDefaultBotId: settings.aiCommandDefaultBotId,
            aiCommandDefaultFolder: settings.aiCommandDefaultFolder,
            aiCommandFolderBindings: settings.aiCommandFolderBindings,
            aiCommandReplyMode: settings.aiCommandReplyMode.rawValue,
            welcomeCardsDismissed: settings.welcomeCardsDismissed,
            primedLanguages: settings.primedLanguages
        )
    }

    func fullSettingsAsync(appState: AppState) async -> FullSettings {
        let detected = await appState.calendarHintSource.currentUserEmails()
        return fullSettings(appState: appState, detectedSelfEmails: detected)
    }

    func fullSettings(appState: AppState, detectedSelfEmails: Set<String> = []) -> FullSettings {
        let mics = appState.audioInputDeviceManager.devices.map { Mic(uid: $0.id, name: $0.name) }
        let templates = appState.meetingTemplateStore.allTemplates.map { TemplateOption(id: $0.id, name: $0.name) }
        let hasHardwareNotch = appState.notchWindowManager?.currentTargetScreenHasHardwareNotch
            ?? NotchWindowManager.targetScreenHasHardwareNotch(pinnedDisplayId: appState.settingsManager.pinnedDisplayId)
        let localPort = appState.localAPIServer.port > 0 ? Int(appState.localAPIServer.port) : Int(LocalAPIServer.defaultPort)
        try? OrganizationStore.shared.reloadIfLoadFailed()
        let effectiveSelf = OrganizationStore.shared.effectiveSelfEmails(
            userEmail: appState.settingsManager.userEmail,
            detectedEmails: detectedSelfEmails
        ).sorted()
        return Self.makeFullSettings(
            settings: appState.settingsManager,
            mics: mics,
            templates: templates,
            calendarAuthorized: appState.calendarHintSource.authorizationStatus == .authorized,
            isLoggedIn: appState.authManager.isLoggedIn,
            hasHardwareNotch: hasHardwareNotch,
            totalWords: appState.statsTracker.totalWords,
            levelProgress: appState.statsTracker.levelProgress,
            wordsToNextLevel: appState.statsTracker.wordsToNextLevel,
            currentLevel: appState.statsTracker.currentLevel,
            resolvedInputDeviceName: appState.isRecording ? appState.activeInputDeviceName : appState.resolvedInputDevice?.name,
            inputRoutingMessage: appState.inputRoutingMessage,
            isLidClosed: appState.audioInputDeviceManager.isLidClosed,
            localAPIPort: localPort,
            localAPIRunning: appState.localAPIServer.isRunning,
            selfEmails: effectiveSelf,
            detectedSelfEmails: detectedSelfEmails.sorted(),
            availableDisplays: Self.currentDisplayOptions()
        )
    }

    /// Bottom Pill layout and Glass Orb options. Unknown values are ignored;
    /// numbers are clamped to what the orb can draw.
    static func applyIndicatorCustomizationPatch(_ patch: [String: Any], to settings: SettingsManager) {
        if patch.keys.contains("pinnedDisplayId") {
            let raw = patch["pinnedDisplayId"]
            if raw == nil || raw is NSNull {
                settings.pinnedDisplayId = nil
                settings.glassCircleDisplayID = nil
            } else if raw is Bool {
                // Ignore booleans (ObjC bridges Bool to NSNumber).
            } else if let intVal = raw as? Int, intVal > 0 {
                settings.pinnedDisplayId = intVal
            } else if let numVal = raw as? NSNumber {
                let d = numVal.doubleValue
                if d.isFinite, d > 0, d.rounded() == d, d <= Double(Int.max) {
                    settings.pinnedDisplayId = Int(d)
                }
            }
        }
        if let raw = patch["bottomPillLayout"] as? String, let layout = BottomPillLayout(rawValue: raw) {
            settings.bottomPillLayout = layout
        }
        if let v = patch["glassPillClearGlass"] as? Bool { settings.glassPillClearGlass = v }
        if let v = patch["glassCircleEnabled"] as? Bool { settings.glassCircleEnabled = v }
        if let v = patch["glassCircleHideWhenIdle"] as? Bool { settings.glassCircleHideWhenIdle = v }
        if let v = patch["glassCirclePositionPinned"] as? Bool { settings.glassCirclePositionPinned = v }
        if patch["resetGlassCirclePosition"] as? Bool == true {
            settings.resetGlassCirclePosition(postNotification: false)
            AnalyticsManager.shared.recordGlassCircleReset(source: "settings")
            NotificationCenter.default.post(name: .glassCirclePositionResetRequested, object: "settings")
        }
        if let raw = patch["glassOrbSize"] as? String, let size = GlassOrbSize(rawValue: raw) {
            settings.glassOrbSize = size
        }
        if let raw = patch["glassOrbTint"] as? String, let tint = GlassOrbTint(rawValue: raw) {
            settings.glassOrbTint = tint
        }
        if let value = patch["glassOrbOpacity"] as? Double, value.isFinite {
            settings.glassOrbOpacity = GlassOrbGeometry.clampedOpacity(value)
        }
        let x = patch["glassOrbPositionX"] as? Double
        let y = patch["glassOrbPositionY"] as? Double
        if x != nil || y != nil {
            let current = settings.glassOrbPosition
            settings.glassOrbPosition = GlassOrbGeometry.clampedNormalized(
                CGPoint(x: x ?? Double(current.x), y: y ?? Double(current.y))
            )
        }
    }

    static func applySettingsPatch(
        _ patch: [String: Any],
        to settings: SettingsManager,
        autoEnableExtendedTelemetry: Bool = true
    ) {
        let prevLabs = settings.currentLabsFlags
        if let v = patch["hipaaMode"] as? Bool, settings.hipaaMode != v {
            settings.hipaaMode = v
        }
        if let v = patch["analyticsEnabled"] as? Bool {
            settings.analyticsEnabled = v
            if !v { settings.extendedTelemetryEnabled = false }
        }
        if let v = patch["labsAllIndicatorsEnabled"] as? Bool {
            settings.labsAllIndicatorsEnabled = v
        }
        if let v = patch["labsMeetingTagsEnabled"] as? Bool {
            settings.labsMeetingTagsEnabled = v
        }
        if let v = patch["labsSmartAutoStopEnabled"] as? Bool {
            settings.labsSmartAutoStopEnabled = v
        }
        if let v = patch["showInDock"] as? Bool { settings.showInDock = v }
        if let v = patch["launchAtLogin"] as? Bool { settings.launchAtLogin = v }
        if let v = patch["betaUpdates"] as? Bool { settings.betaTesterEnabled = v }
        if let raw = patch["dictationIndicatorStyle"] as? String {
            if let style = DictationIndicatorStyle(rawValue: raw) {
                settings.dictationIndicatorStyle = style
            }
        } else if let v = patch["dictationAtBottom"] as? Bool {
            settings.dictationIndicatorAtBottom = v
        }
        applyIndicatorCustomizationPatch(patch, to: settings)
        if let raw = patch["hotkeyTrigger"] as? String,
           let trigger = HotkeyTrigger(rawValue: raw),
           trigger.isAllowedAsGlobalTrigger {
            settings.hotkeyTrigger = trigger
        }
        if let rawList = patch["hotkeyAlternateTriggers"] as? [String] {
            let resolved = rawList.compactMap(HotkeyTrigger.init(rawValue:)).filter(\.isAllowedAsGlobalTrigger)
            settings.hotkeyAlternateTriggers = resolved
        }
        if let raw = patch["hotkeyMode"] as? String,
           let mode = HotkeyMode(rawValue: raw) {
            settings.hotkeyMode = mode
        }
        if let v = patch["hotkeyHoldLockEnabled"] as? Bool { settings.hotkeyHoldLockEnabled = v }
        if let v = patch["hotkeyDoubleTapLockEnabled"] as? Bool { settings.hotkeyDoubleTapLockEnabled = v }
        if let v = patch["liveTranscriptPreviewEnabled"] as? Bool { settings.liveTranscriptPreviewEnabled = v }
        if let v = patch["liveFieldStreamingEnabled"] as? Bool { settings.liveFieldStreamingEnabled = v }
        if let raw = patch["transcriptionLanguage"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty { settings.transcriptionLanguage = trimmed }
        }
        if let rawList = patch["primedLanguages"] as? [String] {
            settings.primedLanguages = SettingsManager.normalizePrimedLanguages(rawList)
        }
        if let selectionRaw = patch["microphoneSelection"] as? String {
            let trimmed = selectionRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            switch trimmed {
            case "automatic":
                settings.microphoneSelection = .automatic
            case "systemDefault":
                settings.microphoneSelection = .systemDefault
            default:
                if !trimmed.isEmpty {
                    settings.microphoneSelection = .device(trimmed)
                }
            }
        } else if patch.keys.contains("inputDeviceUID") {
            if patch["inputDeviceUID"] is NSNull {
                let explicitFollow = patch["followSystemMicrophone"] as? Bool
                settings.microphoneSelection = explicitFollow == false ? .automatic : .systemDefault
            } else if let raw = patch["inputDeviceUID"] as? String {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    let explicitFollow = patch["followSystemMicrophone"] as? Bool
                    settings.microphoneSelection = explicitFollow == false ? .automatic : .systemDefault
                } else {
                    settings.microphoneSelection = .device(trimmed)
                }
            }
        } else if let follow = patch["followSystemMicrophone"] as? Bool {
            settings.followSystemMicrophone = follow
        }
        if let v = patch["memoLiveTranscriptPreviewEnabled"] as? Bool { settings.memoLiveTranscriptPreviewEnabled = v }
        if let v = patch["saveAudioEnabled"] as? Bool { settings.saveAudioEnabled = v }
        if let v = patch["meetingJoinPromptEnabled"] as? Bool { settings.meetingJoinPromptEnabled = v }
        if let v = patch["meetingAutoStartEnabled"] as? Bool { settings.meetingAutoStartEnabled = v }
        if let v = patch["meetingAutoStopEnabled"] as? Bool { settings.meetingAutoStopEnabled = v }
        if let v = patch["meetingUseCalendarHints"] as? Bool { settings.meetingUseCalendarHints = v }
        if let v = patch["meetingUseSelectedMicrophone"] as? Bool { settings.meetingUseSelectedMicrophone = v }
        if let v = patch["meetingSaveAudio"] as? Bool { settings.meetingSaveAudio = v }
        if let raw = patch["meetingIndicatorStyle"] as? String,
           let style = MeetingIndicatorStyle(rawValue: raw) {
            settings.meetingIndicatorStyle = style
        }
        if let raw = patch["meetingDefaultTemplateID"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { settings.meetingDefaultTemplateID = trimmed }
        }
        if let days = patch["historyRetentionDays"] as? Int, days > 0 {
            settings.historyRetentionDays = days
        }
        if let v = patch["notchHidden"] as? Bool { settings.notchHidden = v }
        if let v = patch["notchIdleVisible"] as? Bool { settings.notchIdleVisible = v }
        if let raw = patch["overlayMode"] as? String, let mode = OverlayMode(rawValue: raw) { settings.overlayMode = mode }
        if let v = patch["recoverableDictationIssueNoticesEnabled"] as? Bool { settings.recoverableDictationIssueNoticesEnabled = v }
        if let hue = patch["dictationOrbHue"] as? Double, hue.isFinite {
            settings.dictationOrbHue = min(max(hue, 0), 1)
        }
        if let v = patch["soundsEnabled"] as? Bool { settings.soundsEnabled = v }
        if let vol = patch["soundsVolume"] as? Double, vol.isFinite {
            settings.soundsVolume = min(max(vol, 0), 1)
        }
        if let v = patch["copyToClipboardEnabled"] as? Bool { settings.copyToClipboardEnabled = v }
        if let v = patch["autoSendEnabled"] as? Bool { settings.autoSendEnabled = v }
        if let raw = patch["pasteDeliveryMode"] as? String, let mode = PasteDeliveryMode(rawValue: raw) {
            settings.pasteDeliveryMode = mode
        }
        if let v = patch["pauseMediaWhileRecording"] as? Bool { settings.pauseMediaWhileRecording = v }
        if let v = patch["duckSystemAudioWhileRecording"] as? Bool { settings.duckSystemAudioWhileRecording = v }
        if let v = patch["lowLatencyMode"] as? Bool { settings.lowLatencyMode = v }
        if let v = patch["hotMicEnabled"] as? Bool { settings.hotMicEnabled = v }
        if let v = patch["hotWord"] as? String { settings.hotWord = v }
        if let v = patch["autoPunctuationEnabled"] as? Bool { settings.autoPunctuationEnabled = v }
        if let v = patch["removeFillersEnabled"] as? Bool { settings.removeFillersEnabled = v }
        if let v = patch["removeFalseStartsEnabled"] as? Bool { settings.removeFalseStartsEnabled = v }
        if let v = patch["itnEnabled"] as? Bool { settings.itnEnabled = v }
        if let v = patch["bulletPointsEnabled"] as? Bool { settings.bulletPointsEnabled = v }
        if let v = patch["vocabularyBoostEnabled"] as? Bool { settings.vocabularyBoostEnabled = v }
        if let raw = patch["polishLevelChat"] as? String, let lvl = DictationPolishLevel(rawValue: raw) { settings.polishLevelChat = lvl }
        if let raw = patch["polishLevelEmail"] as? String, let lvl = DictationPolishLevel(rawValue: raw) { settings.polishLevelEmail = lvl }
        if let raw = patch["polishLevelOther"] as? String, let lvl = DictationPolishLevel(rawValue: raw) { settings.polishLevelOther = lvl }
        if let rawRules = patch["writingStyleRules"],
           let decodedRules = WritingStyleRuleEngine.decode(jsonObject: rawRules) {
            settings.writingStyleRules = decodedRules
        }
        if let raw = patch["dictationFinishingMode"] as? String, let mode = DictationFinishingMode(rawValue: raw) {
            settings.dictationFinishingMode = mode
        }
        if let v = patch["selectionTransformEnabled"] as? Bool { settings.selectionTransformEnabled = v }
        if patch.keys.contains("emailSignoffName") {
            settings.emailSignoffName = patch["emailSignoffName"] as? String
        }
        if let v = patch["emailSignatureEnabled"] as? Bool { settings.emailSignatureEnabled = v }
        if let v = patch["cloudPersonalizationExamplesEnabled"] as? Bool { settings.cloudPersonalizationExamplesEnabled = v }
        if let v = patch["meetingRecordingEnabled"] as? Bool { settings.meetingRecordingEnabled = v }
        if let v = patch["meetingSummarizationEnabled"] as? Bool { settings.meetingSummarizationEnabled = v }
        if let raw = patch["meetingSummaryStyle"] as? String, let style = MeetingSummaryStyle(rawValue: raw) {
            settings.meetingSummaryStyle = style
        }
        if let raw = patch["meetingEnhancementMode"] as? String, let mode = MeetingEnhancementMode(rawValue: raw) {
            settings.meetingEnhancementMode = mode
        }
        if let v = patch["meetingAutoOpenEnhancedNotes"] as? Bool { settings.meetingAutoOpenEnhancedNotes = v }
        if let v = patch["meetingAutoOpenFloatingNotes"] as? Bool { settings.meetingAutoOpenFloatingNotes = v }
        if let v = patch["meetingAutoOpenLiveNotes"] as? Bool { settings.meetingAutoOpenLiveNotes = v }
        if let v = patch["meetingVoiceprintLearningEnabled"] as? Bool { settings.meetingVoiceprintLearningEnabled = v }
        if let v = patch["meetingWebhookEnabled"] as? Bool { settings.meetingWebhookEnabled = v }
        if let v = patch["meetingWebhookURL"] as? String { settings.meetingWebhookURL = v }
        if let v = patch["meetingWebhookSecret"] as? String { settings.meetingWebhookSecret = v }
        if let v = patch["meetingScreenContextEnabled"] as? Bool { settings.meetingScreenContextEnabled = v }
        if let raw = patch["meetingScreenContextMode"] as? String {
            settings.meetingScreenContextMode = ScreenContextMode.fromWire(raw).rawValue
        }
        if let raw = patch["meetingScreenContextVisualAI"] as? String {
            settings.meetingScreenContextVisualAI = ScreenContextVisualAIMode.fromWire(raw).rawValue
        }
        if let v = patch["meetingScreenContextSaveThumbnails"] as? Bool { settings.meetingScreenContextSaveThumbnails = v }
        if let v = patch["peopleGravatarLookupEnabled"] as? Bool { settings.peopleGravatarLookupEnabled = v }
        if let arr = patch["sidebarHiddenShortcuts"] as? [String] {
            settings.sidebarHiddenShortcuts = arr.filter { $0 != "home" }
        }
        if let arr = patch["sidebarCollapsedSections"] as? [String] {
            settings.sidebarCollapsedSections = arr
        }
        if let v = patch["contextMetadataEnabled"] as? Bool { settings.contextMetadataEnabled = v }
        if let v = patch["ambientContextEnabled"] as? Bool { settings.ambientContextEnabled = v }
        if let v = patch["crashDiagnosticsEnabled"] as? Bool { settings.crashDiagnosticsEnabled = v }
        if let v = patch["extendedTelemetryEnabled"] as? Bool {
            settings.extendedTelemetryEnabled = v && settings.analyticsEnabled && !settings.hipaaMode
        }
        if let v = patch["localAPIEnabled"] as? Bool { settings.localAPIEnabled = v }
        if let v = patch["autoLearnVocabularyEnabled"] as? Bool { settings.autoLearnVocabularyEnabled = v }
        if let v = patch["aiCommandsEnabled"] as? Bool { settings.aiCommandsEnabled = v }
        if let v = patch["aiCommandDefaultBotId"] as? String {
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { settings.aiCommandDefaultBotId = trimmed }
        }
        if let v = patch["aiCommandDefaultFolder"] as? String {
            settings.aiCommandDefaultFolder = v.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let rawBindings = patch["aiCommandFolderBindings"] as? [[String: Any]] {
            settings.aiCommandFolderBindings = rawBindings.compactMap { entry in
                guard let folderPath = entry["folderPath"] as? String,
                      let botId = entry["botId"] as? String else { return nil }
                let trimmedFolder = folderPath.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedBot = botId.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedFolder.isEmpty, !trimmedBot.isEmpty else { return nil }
                let id = (entry["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
                return AICommandFolderBinding(id: id, folderPath: trimmedFolder, botId: trimmedBot)
            }
        }
        if let rawReplyMode = patch["aiCommandReplyMode"] as? String,
           let replyMode = CommandReplyMode(rawValue: rawReplyMode) {
            settings.aiCommandReplyMode = replyMode
        }
        if let rawIDs = patch["welcomeCardsDismissed"] as? [String] {
            settings.welcomeCardsDismissed = normalizedWelcomeCardIDs(rawIDs)
        }
        let nextLabs = settings.currentLabsFlags
        if autoEnableExtendedTelemetry,
           SettingsManager.shouldAutoEnableExtendedTelemetry(
               previous: prevLabs,
               next: nextLabs,
               explicitExtendedTelemetryInPatch: patch["extendedTelemetryEnabled"] is Bool,
               analyticsEnabled: settings.analyticsEnabled,
               hipaaMode: settings.hipaaMode,
               currentExtendedTelemetry: settings.extendedTelemetryEnabled
           ) {
            settings.extendedTelemetryEnabled = true
        }
    }

    /// Short, unique ids only: the list is UI state, not a place to stash data.
    static func normalizedWelcomeCardIDs(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var ids: [String] = []
        for value in raw {
            let id = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id.count <= 40, seen.insert(id).inserted else { continue }
            ids.append(id)
            if ids.count == 32 { break }
        }
        return ids
    }

    static func makeDictionaryEntries(from words: [DictionaryWord]) -> [DictionaryEntryDTO] {
        words
            .filter { !$0.isSuppressed }
            .map {
                DictionaryEntryDTO(
                    id: $0.id.uuidString,
                    spoken: $0.spoken,
                    written: $0.written,
                    autoLearned: $0.isAutoLearned
                )
            }
    }

    func dictionaryEntries(appState: AppState) -> [DictionaryEntryDTO] {
        Self.makeDictionaryEntries(from: appState.dictionaryStore.allWords)
    }

    static func makeVaultInfo(
        workspacePath: String,
        dictationCount: Int,
        meetingCount: Int,
        memoCount: Int,
        historyRetentionDays: Int,
        mcpEnabled: Bool,
        mcpActive: Bool
    ) -> VaultInfo {
        VaultInfo(
            workspacePath: workspacePath,
            dictationCount: dictationCount,
            meetingCount: meetingCount,
            memoCount: memoCount,
            historyRetentionDays: historyRetentionDays,
            mcpEnabled: mcpEnabled,
            mcpActive: mcpActive
        )
    }

    private func vaultInfo(appState: AppState) async -> VaultInfo {
        let store = appState.dataStore
        async let dictations = store.countInBackground(FetchDescriptor<DictationEntry>())
        async let meetings = store.fetchMappedInBackground(FetchDescriptor<MeetingEntry>()) { $0.activeJSONLPath == nil }
            .lazy.filter { $0 }.count
        async let memos = store.countInBackground(FetchDescriptor<MemoEntry>())
        return Self.makeVaultInfo(
            workspacePath: AppSupportPaths.resonantRoot().path(percentEncoded: false),
            dictationCount: await dictations,
            meetingCount: await meetings,
            memoCount: await memos,
            historyRetentionDays: appState.settingsManager.historyRetentionDays,
            mcpEnabled: appState.settingsManager.mcpServerEnabled,
            mcpActive: appState.mcpManager.isActive
        )
    }

    private static func commandWebhookDTOs(from webhooks: [CommandWebhookDestination]) -> [CommandWebhookDTO] {
        webhooks.filter { CommandWebhookDestination.isValidID($0.id) }.map { w in
            let hint = CommandWebhookSecretStore.maskedHint(for: w.id)
            let storedHeaderNames = CommandWebhookSecretStore.readExtraHeaders(for: w.id).keys.sorted()
            let headerNames = storedHeaderNames.isEmpty ? w.extraHeaderNames.sorted() : storedHeaderNames
            return CommandWebhookDTO(
                id: w.id,
                name: w.name,
                preset: w.preset.rawValue,
                url: w.url,
                host: w.host,
                authMode: w.authMode.rawValue,
                authHeaderName: w.authHeaderName,
                signaturePrefix: w.signaturePrefix,
                payloadFormat: w.payloadFormat.rawValue,
                triggerPrefix: w.triggerPrefix,
                includeContext: w.includeContext,
                extraHeaderNames: headerNames,
                enabled: w.enabled,
                hasSecret: hint != nil,
                secretHint: hint
            )
        }
    }

    private static func mergedCommandWebhookHeaders(
        previous: [String: String],
        keepNames: [String],
        supplied: [String: String]
    ) -> [String: String] {
        let horizontalWS = CharacterSet(charactersIn: " \t")
        var merged: [String: String] = [:]
        for rawKeep in keepNames {
            let trimmedKeep = rawKeep.trimmingCharacters(in: horizontalWS)
            guard !trimmedKeep.isEmpty else { continue }
            if let value = previous[trimmedKeep] ?? previous.first(where: { $0.key.caseInsensitiveCompare(trimmedKeep) == .orderedSame })?.value {
                let existingKey = merged.keys.first(where: { $0.caseInsensitiveCompare(trimmedKeep) == .orderedSame })
                if let existingKey { merged.removeValue(forKey: existingKey) }
                merged[trimmedKeep] = value
            }
        }
        for (rawKey, rawVal) in supplied {
            let k = rawKey.trimmingCharacters(in: horizontalWS)
            let v = rawVal.trimmingCharacters(in: horizontalWS)
            if !k.isEmpty && !v.isEmpty {
                let existingKey = merged.keys.first(where: { $0.caseInsensitiveCompare(k) == .orderedSame })
                if let existingKey { merged.removeValue(forKey: existingKey) }
                merged[k] = v
            }
        }
        return merged
    }

    private static func makeCommandWebhookDestination(
        id: String,
        from params: SaveCommandWebhookParams,
        name: String,
        extraHeaderNames: [String]
    ) -> CommandWebhookDestination {
        let preset = params.preset.flatMap(CommandWebhookPreset.init(rawValue:)) ?? .custom
        let authMode = params.authMode.flatMap(CommandWebhookAuthMode.init(rawValue:)) ?? .bearer
        let payloadFormat = params.payloadFormat.flatMap(CommandWebhookPayloadFormat.init(rawValue:)) ?? .text
        let authHeader = params.authHeaderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = params.triggerPrefix?.trimmingCharacters(in: .whitespacesAndNewlines)
        return CommandWebhookDestination(
            id: id,
            name: name,
            preset: preset,
            url: params.url.trimmingCharacters(in: .whitespacesAndNewlines),
            authMode: authMode,
            authHeaderName: authHeader?.isEmpty == true ? nil : authHeader,
            signaturePrefix: params.signaturePrefix,
            payloadFormat: payloadFormat,
            triggerPrefix: prefix?.isEmpty == true ? nil : prefix,
            includeContext: params.includeContext ?? false,
            extraHeaderNames: extraHeaderNames,
            enabled: params.enabled ?? true
        )
    }
}
