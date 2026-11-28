import Defaults
import SwiftUI

/// Settings tab for meeting recording configuration.
/// Recordings can stay manual or follow conservative join/leave automation.
struct MeetingSettingsView: View {

    @Environment(AppState.self) private var appState
    @State private var isTestingLocalAI = false
    @State private var discoveredLocalModels: [String] = []
    @State private var localAIConnectionStatus: String?
    @State private var localAIConnectionError: String?

    /// Derived "When a meeting starts" mode. Maps to the underlying
    /// join-prompt / auto-start booleans so existing meeting automation
    /// keeps working without a schema migration.
    private enum MeetingStartMode: String, CaseIterable, Identifiable {
        case off
        case prompt
        case auto

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .off:    "Off"
            case .prompt: "Prompt me"
            case .auto:   "Auto-record"
            }
        }

        var detail: String {
            switch self {
            case .off:
                "Recording only starts when you start it manually."
            case .prompt:
                "Resonant asks before starting whenever it detects a call."
            case .auto:
                "Resonant starts recording as soon as it detects a call."
            }
        }
    }

    var body: some View {
        @Bindable var settings = appState.settingsManager

        content(settings: settings)
            .onChange(of: settings.meetingRecordingEnabled) { oldValue, enabled in
                guard enabled != oldValue else { return }
                appState.analyticsManager.capture("meeting_setting_changed", properties: [
                    "setting": "recording_enabled",
                    "enabled": enabled
                ])
                if enabled,
                   !Defaults[.meetingCalendarHintsAutoEnabled] {
                    Defaults[.meetingCalendarHintsAutoEnabled] = true
                    settings.meetingUseCalendarHints = true
                }
                guard enabled else { return }
                Task {
                    await appState.ensureMeetingRecordingSetupAuthorization()
                }
            }
    }

    // MARK: - Page

    @ViewBuilder
    private func content(settings: SettingsManager) -> some View {
        @Bindable var settings = settings

        SettingsPage(title: "Meetings") {
            SettingsCardSection("Recording") {
                recordingSection(settings: settings)
            }
            .id(SettingsAnchor.meetingRecording)

            SettingsCardSection("Audio") {
                recordingDependentContent(
                    isEnabled: settings.meetingRecordingEnabled,
                    disabledMessage: "Enable meeting recording to change the microphone used for calls."
                ) {
                    audioSection(settings: settings)
                }
            }

            SettingsCardSection(
                "Voice ID",
                footer: "A short local voice sample helps in-room meetings tell when you are speaking. Stored on this Mac only."
            ) {
                SettingsSectionBody {
                    VoiceProfileEnrollmentView(analyticsSource: "meeting_settings")
                }
            }

            SettingsCardSection("How it works") {
                SettingsSectionBody {
                    howItWorksSection
                }
            }
            .id(SettingsAnchor.meetingHowItWorks)

            SettingsCardSection("Automation") {
                recordingDependentContent(
                    isEnabled: settings.meetingRecordingEnabled,
                    disabledMessage: "Enable meeting recording before changing join prompts, auto-start, or auto-stop."
                ) {
                    automationSection(settings: settings)
                }
            }
            .id(SettingsAnchor.meetingAutomation)

            SettingsCardSection("AI Features") {
                recordingDependentContent(
                    isEnabled: settings.meetingRecordingEnabled,
                    disabledMessage: "Enable meeting recording before changing post-meeting AI features."
                ) {
                    aiFeaturesSection(settings: settings)
                }
            }
            .id(SettingsAnchor.meetingAIFeatures)

            SettingsCardSection(
                "Local / On-Device AI",
                footer: "Use your own local compute (Ollama, LM Studio, mlx-lm, llama.cpp, or a private HTTPS endpoint) to refine meeting transcripts and summaries without cloud processing. Resonant always keeps an immutable read-only original transcript (.original.md) in your vault."
            ) {
                localAISection(settings: settings)
            }
            .id(SettingsAnchor.meetingLocalAI)

            SettingsCardSection("Privacy") {
                recordingDependentContent(
                    isEnabled: settings.meetingRecordingEnabled,
                    disabledMessage: "Enable meeting recording before changing meeting retention options."
                ) {
                    privacySection(settings: settings)
                }
            }
            .id(SettingsAnchor.meetingPrivacy)

            SettingsCardSection(
                "Advanced",
                footer: "Most people can leave these alone. Webhooks send meeting events to your own HTTPS endpoint."
            ) {
                SettingsDrillInRow(
                    title: "Advanced settings",
                    detail: "Transcription engine, model downloads, and post-meeting delivery.",
                    systemImage: "slider.horizontal.3"
                ) {
                    appState.pendingSettingsBackTarget = .meetingSettings
                    appState.selectedSettingsTab = .meetingAdvanced
                }
            }
        }
    }

    @ViewBuilder
    private func recordingDependentContent<Content: View>(
        isEnabled: Bool,
        disabledMessage: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
                .disabled(!isEnabled)
                .opacity(isEnabled ? 1 : 0.55)

            if !isEnabled {
                SettingsRowDivider()
                SettingsSectionBody {
                    Text(disabledMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private func recordingSection(settings: SettingsManager) -> some View {
        @Bindable var settings = settings
        SettingsToggleRow("Meeting recording", isOn: $settings.meetingRecordingEnabled)

        SettingsRowDivider()
        SettingsSectionBody {
            Text(settings.meetingRecordingEnabled
                ? "Start recordings from the notch menu, or opt into the automation options below."
                : "Turn on meeting recording to start calls manually or use join/leave automation.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var howItWorksSection: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 250), spacing: 10, alignment: .topLeading)],
            alignment: .leading,
            spacing: 8
        ) {
            HowItWorksRow(icon: "hand.tap.fill", text: "Start from the notch or settings")
            HowItWorksRow(icon: "mic.fill", text: "Mic and system audio recorded separately")
            HowItWorksRow(icon: "cpu", text: "Transcription runs on-device by default")
            HowItWorksRow(icon: "lock.shield.fill", text: "Audio stays local unless you choose a cloud model")
            HowItWorksRow(icon: "doc.text.fill", text: "Saved as markdown in your workspace")
        }
    }

    @ViewBuilder
    private func audioSection(settings: SettingsManager) -> some View {
        @Bindable var settings = settings
        let systemDefault = MicrophoneRoutingPolicy.candidates(
            devices: appState.audioInputDeviceManager.devices, selection: .systemDefault,
            priorityUIDs: settings.microphonePriorityUIDs, lidClosed: appState.audioInputDeviceManager.isLidClosed
        ).first?.name ?? "System Default"
        let selectedDevice = appState.audioInputDeviceManager.device(with: settings.inputDeviceUID)?.name

        SettingsPickerRow(
            "Your voice",
            detail: "Microphone that captures your side of the call.",
            selection: Binding(
                get: { settings.meetingUseSelectedMicrophone ? settings.microphoneSelection : .systemDefault },
                set: { selection in
                    settings.meetingUseSelectedMicrophone = selection != .systemDefault
                    if selection != .systemDefault { settings.microphoneSelection = selection }
                    appState.didChangeInputSelection()
                }
            )
        ) {
            Text("Automatic (priority order)").tag(MicrophoneSelection.automatic)
            Text("\(systemDefault) (Mac default)").tag(MicrophoneSelection.systemDefault)
            if let uid = settings.inputDeviceUID, selectedDevice == nil {
                Text("\(settings.microphoneDeviceNames[uid] ?? "Selected microphone") (Disconnected)")
                    .tag(MicrophoneSelection.device(uid))
            }
            ForEach(appState.audioInputDeviceManager.devices) { device in
                Text(device.isSystemDefault ? "\(device.name) (Mac default)" : device.name)
                    .tag(MicrophoneSelection.device(device.id))
            }
        }

        if settings.meetingUseSelectedMicrophone, settings.inputDeviceUID != nil,
           selectedDevice == nil {
            SettingsRowDivider()
            SettingsSectionBody {
                SettingsCallout(
                    "That microphone is unavailable right now. Resonant will use the next available microphone in your priority order until it comes back.",
                    tone: .warning
                )
            }
        }

        SettingsRowDivider()
        SettingsValueRow(
            "Other person's audio",
            detail: "Captured automatically from system output — whatever your Mac is playing during the call."
        ) {
            SettingsStatusPill(
                title: "Automatic",
                systemImage: "speaker.wave.2.fill",
                tint: .secondary
            )
        }
    }

    @ViewBuilder
    private func automationSection(settings: SettingsManager) -> some View {
        @Bindable var settings = settings

        let startModeBinding = Binding<MeetingStartMode>(
            get: {
                if settings.meetingJoinPromptEnabled { return .prompt }
                if settings.meetingAutoStartEnabled  { return .auto }
                return .off
            },
            set: { newValue in
                let previous: MeetingStartMode
                if settings.meetingJoinPromptEnabled       { previous = .prompt }
                else if settings.meetingAutoStartEnabled   { previous = .auto }
                else                                       { previous = .off }
                guard newValue != previous else { return }

                switch newValue {
                case .off:
                    settings.meetingJoinPromptEnabled = false
                    settings.meetingAutoStartEnabled  = false
                case .prompt:
                    settings.meetingAutoStartEnabled  = false
                    settings.meetingJoinPromptEnabled = true
                case .auto:
                    settings.meetingJoinPromptEnabled = false
                    settings.meetingAutoStartEnabled  = true
                }

                appState.analyticsManager.capture("meeting_setting_changed", properties: [
                    "setting": "start_mode",
                    "value": newValue.rawValue
                ])

                if newValue != .off {
                    Task {
                        await appState.ensureMeetingAutomationSetupAuthorization()
                    }
                }
            }
        )

        let currentMode = startModeBinding.wrappedValue

        SettingsPickerRow(
            "When a meeting starts",
            detail: currentMode.detail,
            selection: startModeBinding,
            presentation: .segmented
        ) {
            ForEach(MeetingStartMode.allCases) { mode in
                Text(mode.displayName).tag(mode)
            }
        }

        SettingsRowDivider()
        SettingsToggleRow(
            "Use calendar to improve detection",
            detail: "Cross-reference Apple Calendar events so scheduled meetings are recognized sooner.",
            isOn: $settings.meetingUseCalendarHints
        )
        .onChange(of: settings.meetingUseCalendarHints) { oldValue, isEnabled in
            guard isEnabled != oldValue else { return }
            appState.analyticsManager.capture("meeting_setting_changed", properties: [
                "setting": "calendar_hints_enabled",
                "enabled": isEnabled
            ])
            Task {
                if isEnabled {
                    await appState.ensureMeetingCalendarAuthorization(userInitiated: true)
                }
                await appState.refreshMeetingDetection()
            }
        }

        SettingsRowDivider()
        SettingsToggleRow(
            "Stop recording when the meeting ends",
            detail: "Reacts to app quit, end-of-meeting signals, or the scheduled end time.",
            isOn: $settings.meetingAutoStopEnabled
        )
        .onChange(of: settings.meetingAutoStopEnabled) { oldValue, isEnabled in
            guard isEnabled != oldValue else { return }
            appState.analyticsManager.capture("meeting_setting_changed", properties: [
                "setting": "auto_stop_enabled",
                "enabled": isEnabled
            ])
        }
    }

    @ViewBuilder
    private func aiFeaturesSection(settings: SettingsManager) -> some View {
        @Bindable var settings = settings
        let userHasPro = appState.subscriptionAccess.snapshot.hasUnlimitedAccess
        let summaryControlsEnabled = userHasPro && settings.cloudProcessingEnabled
        let signedInEmail = appState.authManager.userEmail?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSignedInEmail = signedInEmail?.isEmpty == false
        let transcriptEmailControlsEnabled = userHasPro && hasSignedInEmail
        let transcriptEmailDetail: String = {
            if !userHasPro {
                return "Unlock Pro to email completed meeting transcripts to yourself."
            } else if hasSignedInEmail {
                return "After recording, send the transcript and meeting link only to \(signedInEmail ?? "your account email")."
            } else {
                return "Sign in to email completed meeting transcripts to yourself."
            }
        }()

        SettingsPickerRow(
            "Note enhancement",
            detail: settings.meetingEnhancementMode.description,
            selection: $settings.meetingEnhancementMode
        ) {
            ForEach(MeetingEnhancementMode.allCases, id: \.self) { mode in
                Text(mode.displayName).tag(mode)
            }
        }

        SettingsRowDivider()
        SettingsPickerRow(
            "Default template",
            detail: "Structured sections applied right when a meeting finishes (auto-detects 1:1s, standups, and interviews).",
            selection: $settings.meetingDefaultTemplateID
        ) {
            ForEach(appState.meetingTemplateStore.allTemplates) { template in
                Text(template.name).tag(template.id)
            }
        }

        SettingsRowDivider()
        SettingsToggleRow(
            "Auto-open enhanced notes after meeting",
            detail: "Opens Resonant directly to your enhanced notes as soon as recording stops.",
            isOn: $settings.meetingAutoOpenEnhancedNotes
        )

        SettingsRowDivider()
        SettingsValueRow(
            "Meeting summaries",
            detail: "Generate a summary with key decisions and action items as soon as the call ends."
        ) {
            HStack(spacing: 8) {
                ProBadge()
                Toggle("", isOn: $settings.meetingSummarizationEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(!summaryControlsEnabled)
            }
        }

        if settings.meetingSummarizationEnabled {
            SettingsRowDivider()
            SettingsPickerRow(
                "Summary style",
                detail: settings.meetingSummaryStyle.detail,
                selection: $settings.meetingSummaryStyle
            ) {
                ForEach(MeetingSummaryStyle.allCases) { style in
                    Text(style.displayName).tag(style)
                }
            }
            .disabled(!summaryControlsEnabled)
            .onChange(of: settings.meetingSummaryStyle) { oldValue, newValue in
                guard newValue != oldValue else { return }
                appState.analyticsManager.capture("meeting_setting_changed", properties: [
                    "setting": "summary_style",
                    "value": newValue.rawValue
                ])
            }
        }

        SettingsRowDivider()
        SettingsValueRow(
            "Email transcript to me",
            detail: transcriptEmailDetail
        ) {
            HStack(spacing: 8) {
                ProBadge()
                Toggle("", isOn: $settings.meetingTranscriptEmailEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(!transcriptEmailControlsEnabled)
            }
        }
        .onChange(of: settings.meetingTranscriptEmailEnabled) { oldValue, isEnabled in
            guard isEnabled != oldValue else { return }
            appState.analyticsManager.capture("meeting_setting_changed", properties: [
                "setting": "transcript_email_enabled",
                "enabled": isEnabled
            ])
        }

        if !userHasPro {
            SettingsRowDivider()
            SettingsSectionBody {
                Button {
                    appState.openProWalkthrough(feature: .meetingSummaries, source: "meeting_summary_section")
                } label: {
                    Label("Unlock with Resonant Pro", systemImage: "sparkles")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private func localAISection(settings: SettingsManager) -> some View {
        @Bindable var settings = settings
        let presetBinding = Binding<LocalAIProviderPreset>(
            get: { LocalAIProviderPreset(rawValue: settings.localAIProviderPreset) ?? .ollama },
            set: { newPreset in
                let oldPreset = LocalAIProviderPreset(rawValue: settings.localAIProviderPreset) ?? .ollama
                settings.localAIProviderPreset = newPreset.rawValue
                if newPreset != oldPreset {
                    let currentEndpoint = settings.localAIEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    if currentEndpoint.isEmpty || currentEndpoint == oldPreset.defaultEndpointURL {
                        settings.localAIEndpointURL = newPreset.defaultEndpointURL
                    }
                    let currentModel = settings.localAIModelName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if currentModel.isEmpty || currentModel == oldPreset.defaultModel {
                        settings.localAIModelName = newPreset.defaultModel
                    }
                    discoveredLocalModels = []
                    localAIConnectionStatus = nil
                    localAIConnectionError = nil
                }
            }
        )

        SettingsToggleRow(
            "Refine transcripts with Local AI",
            detail: "Connect directly to your own OpenAI-compatible local AI server. Works without Resonant Pro or cloud processing.",
            isOn: $settings.localAIRefinementEnabled
        )

        if settings.localAIRefinementEnabled {
            SettingsRowDivider()
            SettingsPickerRow(
                "Provider",
                detail: presetBinding.wrappedValue.detail,
                selection: presetBinding
            ) {
                ForEach(LocalAIProviderPreset.allCases) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }

            SettingsRowDivider()
            SettingsTextFieldRow(
                "Endpoint URL",
                detail: "Localhost (http://127.0.0.1:...) or private https:// base URL.",
                placeholder: presetBinding.wrappedValue.defaultEndpointURL,
                text: $settings.localAIEndpointURL,
                isMonospaced: true
            )

            SettingsRowDivider()
            SettingsTextFieldRow(
                "Model",
                detail: "Model ID served by your local runtime.",
                placeholder: presetBinding.wrappedValue.defaultModel,
                text: $settings.localAIModelName,
                isMonospaced: true
            )

            SettingsRowDivider()
            SettingsSecureFieldRow(
                "API key",
                detail: "Optional bearer token stored securely in macOS Keychain.",
                placeholder: "Optional",
                text: $settings.localAIAPIKey,
                isMonospaced: true
            )

            SettingsRowDivider()
            SettingsValueRow(
                "Connection",
                detail: localAIConnectionStatus ?? "Verify your local runtime is reachable and discover installed models."
            ) {
                Button {
                    testLocalAIConnection(settings: settings)
                } label: {
                    if isTestingLocalAI {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Testing…")
                        }
                    } else {
                        Label("Test Connection", systemImage: "bolt.horizontal.circle")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isTestingLocalAI)
            }

            if let error = localAIConnectionError {
                SettingsRowDivider()
                SettingsSectionBody {
                    SettingsCallout(error, tone: .warning)
                }
            }

            if !discoveredLocalModels.isEmpty {
                SettingsRowDivider()
                SettingsSectionBody {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Detected models")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 110), spacing: 6)],
                            alignment: .leading,
                            spacing: 6
                        ) {
                            ForEach(discoveredLocalModels.prefix(12), id: \.self) { modelID in
                                let isSelected = settings.localAIModelName == modelID
                                Button {
                                    settings.localAIModelName = modelID
                                } label: {
                                    Text(modelID)
                                        .font(.system(size: 11, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(
                                            Capsule(style: .continuous)
                                                .fill(isSelected ? SettingsPalette.accentFill : SettingsPalette.mutedCardBackground)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
    }

    private func testLocalAIConnection(settings: SettingsManager) {
        let endpoint = settings.localAIEndpointURL
        if settings.hipaaMode && !LocalAIMeetingRefiner.isLoopbackEndpointURL(endpoint) {
            discoveredLocalModels = []
            localAIConnectionStatus = nil
            localAIConnectionError = "HIPAA mode allows only localhost endpoints (http://127.0.0.1 or localhost)."
            isTestingLocalAI = false
            return
        }
        isTestingLocalAI = true
        localAIConnectionError = nil
        localAIConnectionStatus = nil
        Task {
            do {
                let models = try await LocalAIMeetingRefiner.testConnectionAndFetchModels(
                    endpointURL: endpoint,
                    apiKey: nil,
                    authorizeAndKey: { @MainActor in
                        guard !Task.isCancelled else { return .denied }
                        let liveEndpoint = settings.localAIEndpointURL
                        guard LocalAIMeetingRefiner.endpointOrigin(of: liveEndpoint)
                                == LocalAIMeetingRefiner.endpointOrigin(of: endpoint),
                              LocalAIMeetingRefiner.isAllowedEndpointURL(endpoint),
                              (!settings.hipaaMode || LocalAIMeetingRefiner.isLoopbackEndpointURL(endpoint)) else {
                            return .denied
                        }
                        let liveKey = settings.localAIAPIKey(forEndpoint: endpoint)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        return .allowed(apiKey: liveKey.isEmpty ? nil : liveKey)
                    }
                )
                discoveredLocalModels = models
                if models.isEmpty {
                    localAIConnectionStatus = "Connected. No models listed — enter your model name manually."
                } else {
                    localAIConnectionStatus = "Connected · \(models.count) \(models.count == 1 ? "model" : "models") available."
                    if settings.localAIModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let first = models.first {
                        settings.localAIModelName = first
                    }
                }
            } catch {
                discoveredLocalModels = []
                localAIConnectionError = error.localizedDescription
            }
            isTestingLocalAI = false
        }
    }

    @ViewBuilder
    private func privacySection(settings: SettingsManager) -> some View {
        @Bindable var settings = settings
        SettingsToggleRow(
            "Save meeting audio",
            detail: "When disabled, only the text transcript is kept.",
            isOn: $settings.meetingSaveAudio
        )
    }
}

// MARK: - Local helpers

private struct HowItWorksRow: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}
