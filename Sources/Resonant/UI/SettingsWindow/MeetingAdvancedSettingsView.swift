import Defaults
import SwiftUI

/// Sub-page for Meetings advanced settings: transcription model, speaker
/// models, and post-meeting webhooks. Reached via a drill-in row on the main
/// Meetings settings page.
struct MeetingAdvancedSettingsView: View {

    @Environment(AppState.self) private var appState
    @State private var speakerModelDownloaded = MeetingSpeakerDiarizer.isDownloaded()
    @State private var speakerModelDownloading = false
    @State private var speakerModelProgress = 0.0
    @State private var speakerModelError: String?
    @State private var recordingModelDownloaded = MeetingNemotronDiarizer.isDownloaded()
    @State private var recordingModelDownloading = false
    @State private var recordingModelProgress = 0.0
    @State private var recordingModelError: String?
    @State private var offlineDiarizerDownloaded = MeetingOfflineDiarizer.isDownloaded()
    @State private var offlineDiarizerDownloading = false
    @State private var offlineDiarizerProgress = 0.0
    @State private var offlineDiarizerError: String?
    @State private var savedVoiceprintCount = MeetingVoiceprintVault().voiceprintCount
    @State private var voiceprintVaultCorrupt = MeetingVoiceprintVault().isVaultCorrupt
    @State private var voiceProfileEnrolled = MeetingVoiceProfileStore().hasEnrollment

    private let voiceProfileRefreshTimer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    var body: some View {
        @Bindable var settings = appState.settingsManager

        SettingsPage(
            title: "Meeting advanced",
            subtitle: "Transcription engine, model downloads, and post-meeting delivery."
        ) {
            SettingsBackLink(target: .meetingSettings) {
                appState.selectedSettingsTab = .meetingSettings
            }

            SettingsCardSection("Transcription model") {
                recordingDependentContent(
                    isEnabled: settings.meetingRecordingEnabled,
                    disabledMessage: "Enable meeting recording to choose or download meeting transcription models."
                ) {
                    transcriptionModelSection(settings: settings)
                }
            }
            .id(SettingsAnchor.meetingTranscriptionModel)

            SettingsCardSection("Speaker models") {
                recordingDependentContent(
                    isEnabled: settings.meetingRecordingEnabled,
                    disabledMessage: "Enable meeting recording to download speaker models."
                ) {
                    speakerModelSection(settings: settings)
                }
            }
            .id(SettingsAnchor.meetingSpeakerModel)

            SettingsCardSection(
                "Webhooks",
                footer: "Send meeting events to your own HTTPS endpoint after a recording finishes."
            ) {
                recordingDependentContent(
                    isEnabled: settings.meetingRecordingEnabled,
                    disabledMessage: "Enable meeting recording before configuring post-meeting webhooks."
                ) {
                    webhookSection(settings: settings)
                }
            }
            .id(SettingsAnchor.meetingWebhooks)
        }
        .onAppear {
            speakerModelDownloaded = MeetingSpeakerDiarizer.isDownloaded()
            recordingModelDownloaded = MeetingNemotronDiarizer.isDownloaded()
            offlineDiarizerDownloaded = MeetingOfflineDiarizer.isDownloaded()
            let vault = MeetingVoiceprintVault()
            savedVoiceprintCount = vault.voiceprintCount
            voiceprintVaultCorrupt = vault.isVaultCorrupt
            voiceProfileEnrolled = MeetingVoiceProfileStore().hasEnrollment
        }
        .onReceive(voiceProfileRefreshTimer) { _ in
            let current = MeetingVoiceProfileStore().hasEnrollment
            if current != voiceProfileEnrolled {
                voiceProfileEnrolled = current
            }
            let vault = MeetingVoiceprintVault()
            let currentCount = vault.voiceprintCount
            if currentCount != savedVoiceprintCount {
                savedVoiceprintCount = currentCount
            }
            let currentCorrupt = vault.isVaultCorrupt
            if currentCorrupt != voiceprintVaultCorrupt {
                voiceprintVaultCorrupt = currentCorrupt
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

    @ViewBuilder
    private func transcriptionModelSection(settings: SettingsManager) -> some View {
        @Bindable var settings = settings
        let listedKinds = MeetingBackendKind.allCases.filter(\.isListedInPicker)
        let downloader = appState.meetingBackendDownloader
        let kind = settings.meetingTranscriptionBackend
        let isRecording = appState.meetingRecorderManager?.isRecording == true
        let isDownloaded = MeetingBackendDownloader.isDownloaded(kind)
        let isDownloading = downloader.activeKind == kind
        let userHasPro = appState.subscriptionAccess.snapshot.hasUnlimitedAccess
        let backendBinding = Binding<MeetingBackendKind>(
            get: { settings.meetingTranscriptionBackend },
            set: { newValue in
                // OS-gated backends are listed but disabled; ignore taps on them.
                if newValue.unavailability != nil { return }
                if ProGating.isProOnlyMeetingBackend(newValue), !userHasPro {
                    appState.openProWalkthrough(feature: .cohereModel, source: "meeting_backend_picker")
                    return
                }
                settings.meetingTranscriptionBackend = newValue
            }
        )

        Group {
            SettingsPickerRow(
                "Transcription model",
                detail: Self.backendDescription(kind),
                selection: backendBinding
            ) {
                ForEach(listedKinds, id: \.self) { kind in
                    Text(backendPickerLabel(kind, locked: ProGating.isProOnlyMeetingBackend(kind) && !userHasPro))
                        .tag(kind)
                        .help(Self.backendHelp(kind))
                }
            }
            .disabled(isRecording || downloader.activeKind != nil)

            SettingsRowDivider()
            SettingsValueRow("Model status", detail: Self.backendHelp(kind)) {
                downloadStatusRow(
                    kind: kind,
                    isDownloaded: isDownloaded,
                    isDownloading: isDownloading,
                    progress: isDownloading ? downloader.progress : 0
                )
            }

            if let error = downloader.lastError, downloader.activeKind == nil {
                SettingsRowDivider()
                SettingsSectionBody {
                    SettingsCallout(error, tone: .warning)
                }
            }

            if kind == .parakeet {
                SettingsRowDivider()
                SettingsValueRow(
                    "Model memory sharing",
                    detail: "Shares Parakeet TDT v3 and Silero VAD weights across dictation, mic, and system channels."
                ) {
                    SettingsStatusPill(
                        title: "Shared",
                        systemImage: "memorychip",
                        tint: SettingsPalette.semanticGreen
                    )
                }
            }

            if kind == .cohere {
                SettingsRowDivider()
                SettingsSectionBody {
                    SettingsCallout(
                        "Cohere has no auto language detection. Meetings transcribe using your current system locale and fall back to English when unsupported.",
                        systemImage: "globe"
                    )
                }
            }

            if kind == .deepgram, userHasPro {
                SettingsRowDivider()
                SettingsSectionBody {
                    SettingsCallout(
                        "Deepgram sends speech segments through Resonant's Convex backend for cloud transcription. No provider API key is stored on this Mac.",
                        systemImage: "cloud"
                    )
                }
            }

            if !userHasPro {
                SettingsRowDivider()
                SettingsButtonRow(
                    "Pro transcription",
                    detail: "Higher-accuracy meeting transcription models are included with Resonant Pro.",
                    buttonTitle: "Unlock with Pro",
                    systemImage: "sparkles"
                ) {
                    appState.openProWalkthrough(feature: .cohereModel, source: "meeting_backend_picker_hint")
                }
            }

            if isRecording {
                SettingsRowDivider()
                SettingsSectionBody {
                    Text("Stop the current recording to switch transcription models.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onChange(of: settings.meetingTranscriptionBackend) { _, _ in
            appState.meetingBackendDownloader.clearError()
        }
    }

    @ViewBuilder
    private func speakerModelSection(settings: SettingsManager) -> some View {
        @Bindable var bindableSettings = settings
        let saveAudioEnabled = settings.saveAudioEnabled

        SettingsValueRow(
            "Room speaker model",
            detail: "Speaker separation for live Room Mode. Also used for imported audio when the recording model isn't downloaded."
        ) {
            HStack(spacing: 8) {
                if speakerModelDownloading {
                    ProgressView(value: speakerModelProgress)
                        .progressViewStyle(.linear)
                        .frame(width: 120)
                    Text("\(Int(speakerModelProgress * 100))%")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else if speakerModelDownloaded {
                    SettingsStatusPill(
                        title: "Ready",
                        detail: "Room Mode",
                        systemImage: "checkmark.circle.fill",
                        tint: .green
                    )
                } else {
                    Button("Download") {
                        Task { await downloadSpeakerModel() }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                }
            }
        }

        if let speakerModelError {
            SettingsRowDivider()
            SettingsSectionBody {
                SettingsCallout(speakerModelError, tone: .warning)
            }
        }

        SettingsRowDivider()
        SettingsValueRow(
            "Call & recording speaker model",
            detail: "NVIDIA Nemotron 3. Separates remote speakers on calls, settles speaker labels when a meeting ends (Room Mode too), and labels imported recordings. Up to 8 speakers. ~190 MB."
        ) {
            HStack(spacing: 8) {
                if recordingModelDownloading {
                    ProgressView(value: recordingModelProgress)
                        .progressViewStyle(.linear)
                        .frame(width: 120)
                    Text("\(Int(recordingModelProgress * 100))%")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else if recordingModelDownloaded {
                    SettingsStatusPill(
                        title: "Ready",
                        detail: "Calls & imports",
                        systemImage: "checkmark.circle.fill",
                        tint: .green
                    )
                } else {
                    Button("Download") {
                        Task { await downloadRecordingModel() }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                }
            }
        }

        if let recordingModelError {
            SettingsRowDivider()
            SettingsSectionBody {
                SettingsCallout(recordingModelError, tone: .warning)
            }
        }

        if MeetingOfflineDiarizer.isSupportedOS {
            SettingsRowDivider()
            SettingsValueRow(
                "Enhanced speaker & voice recognition",
                detail: "Pyannote + WeSpeaker VBx. Unlimited speakers and eliminates long-call drift on Zoom, Teams, Meet, and imported audio. ~50 MB."
            ) {
                HStack(spacing: 8) {
                    if offlineDiarizerDownloading {
                        ProgressView(value: offlineDiarizerProgress)
                            .progressViewStyle(.linear)
                            .frame(width: 120)
                        Text("\(Int(offlineDiarizerProgress * 100))%")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else if offlineDiarizerDownloaded {
                        SettingsStatusPill(
                            title: "Ready",
                            detail: "Calls & imports",
                            systemImage: "checkmark.circle.fill",
                            tint: .green
                        )
                    } else {
                        Button("Download") {
                            Task { await downloadOfflineDiarizer() }
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                    }
                }
            }

            if let offlineDiarizerError {
                SettingsRowDivider()
                SettingsSectionBody {
                    SettingsCallout(offlineDiarizerError, tone: .warning)
                }
            }

            SettingsRowDivider()
            SettingsToggleRow(
                "Learn participant voiceprints",
                detail: "Optional. Stores local voiceprints on this Mac from corroborated calls and manual speaker labels so returning speakers are recognized automatically.",
                isOn: $bindableSettings.meetingVoiceprintLearningEnabled
            )
        }

        SettingsRowDivider()
        SettingsValueRow(
            "Your voice",
            detail: voiceProfileDetail(saveAudioEnabled: saveAudioEnabled)
        ) {
            SettingsStatusPill(
                title: voiceProfileStatusTitle(saveAudioEnabled: saveAudioEnabled),
                detail: voiceProfileStatusDetail,
                systemImage: voiceProfileStatusIcon(saveAudioEnabled: saveAudioEnabled),
                tint: voiceProfileStatusTint(saveAudioEnabled: saveAudioEnabled)
            )
        }

        if savedVoiceprintCount > 0 || voiceprintVaultCorrupt {
            SettingsRowDivider()
            SettingsValueRow(
                "Participant voiceprints",
                detail: voiceprintVaultCorrupt
                    ? "Stored participant voiceprints file appears damaged. Reset to clear it."
                    : "Saved locally on this Mac from corroborated calls and manual speaker labels (\(savedVoiceprintCount) \(savedVoiceprintCount == 1 ? "person" : "people"))."
            ) {
                Button("Reset") {
                    try? MeetingVoiceprintVault().deleteAll()
                    savedVoiceprintCount = 0
                    voiceprintVaultCorrupt = false
                }
                .controlSize(.small)
            }
        }
    }

    private func voiceProfileDetail(saveAudioEnabled: Bool) -> String {
        if voiceProfileEnrolled, speakerModelDownloaded {
            return "Captured from your dictations. Room Mode can label your audio as \"You\"."
        }
        if voiceProfileEnrolled {
            return "Voice sample saved locally. Download the Room speaker model before meetings can label your audio as \"You\"."
        }
        if saveAudioEnabled {
            return "Picked up automatically the next time you dictate for 12 seconds or more."
        }
        return "Automatic enrollment is paused while saved audio recordings are off."
    }

    private func voiceProfileStatusTitle(saveAudioEnabled: Bool) -> String {
        if voiceProfileEnrolled {
            return "Enrolled"
        }
        return saveAudioEnabled ? "Pending" : "Paused"
    }

    private var voiceProfileStatusDetail: String? {
        guard voiceProfileEnrolled else { return nil }
        return speakerModelDownloaded ? "Ready" : "Needs model"
    }

    private func voiceProfileStatusIcon(saveAudioEnabled: Bool) -> String {
        if voiceProfileEnrolled {
            return speakerModelDownloaded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        }
        return saveAudioEnabled ? "ellipsis.circle" : "pause.circle"
    }

    private func voiceProfileStatusTint(saveAudioEnabled: Bool) -> Color {
        if voiceProfileEnrolled {
            return speakerModelDownloaded ? .green : .orange
        }
        return .secondary
    }

    @MainActor
    private func downloadSpeakerModel() async {
        guard !speakerModelDownloaded, !speakerModelDownloading else { return }
        speakerModelDownloading = true
        speakerModelProgress = 0
        speakerModelError = nil
        defer { speakerModelDownloading = false }

        do {
            try await MeetingSpeakerDiarizer.downloadModels(onProgress: { progress in
                Task { @MainActor in
                    speakerModelProgress = progress
                }
            })
            speakerModelProgress = 1
            speakerModelDownloaded = MeetingSpeakerDiarizer.isDownloaded()
        } catch {
            speakerModelError = error.localizedDescription
        }
    }

    @MainActor
    private func downloadRecordingModel() async {
        guard !recordingModelDownloaded, !recordingModelDownloading else { return }
        recordingModelDownloading = true
        recordingModelProgress = 0
        recordingModelError = nil
        defer { recordingModelDownloading = false }

        do {
            try await MeetingNemotronDiarizer.downloadModels(onProgress: { progress in
                Task { @MainActor in
                    recordingModelProgress = progress
                }
            })
            recordingModelProgress = 1
            recordingModelDownloaded = MeetingNemotronDiarizer.isDownloaded()
        } catch {
            recordingModelError = error.localizedDescription
        }
    }

    @MainActor
    private func downloadOfflineDiarizer() async {
        guard !offlineDiarizerDownloaded, !offlineDiarizerDownloading else { return }
        offlineDiarizerDownloading = true
        offlineDiarizerProgress = 0
        offlineDiarizerError = nil
        defer { offlineDiarizerDownloading = false }

        do {
            try await MeetingOfflineDiarizer.downloadModels(onProgress: { progress in
                Task { @MainActor in
                    offlineDiarizerProgress = progress
                }
            })
            offlineDiarizerProgress = 1
            offlineDiarizerDownloaded = MeetingOfflineDiarizer.isDownloaded()
        } catch {
            offlineDiarizerError = error.localizedDescription
        }
    }

    private func backendPickerLabel(_ kind: MeetingBackendKind, locked: Bool) -> String {
        let base = kind == .parakeet ? "\(kind.displayName) (Default)" : kind.displayName
        // OS gate takes precedence over the Pro badge: an unselectable backend
        // should explain why it can't be picked at all.
        if case .requiresNewerOS(let reason) = kind.unavailability {
            return "\(base) \u{2022} \(reason)"
        }
        return locked ? "\(base) \u{2022} Pro" : base
    }

    @ViewBuilder
    private func downloadStatusRow(
        kind: MeetingBackendKind,
        isDownloaded: Bool,
        isDownloading: Bool,
        progress: Double
    ) -> some View {
        HStack(spacing: 8) {
            if isDownloading {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .frame(width: 120)
                Text("\(Int(progress * 100))%")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } else if isDownloaded {
                SettingsStatusPill(
                    title: "Ready",
                    detail: MeetingBackendDownloader.downloadSizeText(kind),
                    systemImage: "checkmark.circle.fill",
                    tint: .green
                )
            } else {
                Button("Download \(MeetingBackendDownloader.downloadSizeText(kind))") {
                    Task { await appState.meetingBackendDownloader.download(kind) }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private static func backendDescription(_ kind: MeetingBackendKind) -> String {
        switch kind {
        case .parakeet:
            return "Best latency. ~5 s captions. English-leaning multilingual."
        case .parakeetUltra:
            return "Higher accuracy than Parakeet v3 across English and 25 languages at the same speed."
        case .nemotron35Lite:
            return "Ultra-fast English with 40 ms word timings (GPU/ANE)."
        case .qwen3:
            return "30 languages. Captions trail by ~7 s on dual-channel meetings."
        case .cohere:
            return "14 languages. Highest accuracy on supported codes; captions trail by ~8 s."
        case .deepgram:
            return "Cloud transcription through Deepgram Nova-3. No local model download."
        }
    }

    private static func backendHelp(_ kind: MeetingBackendKind) -> String {
        switch kind {
        case .parakeet: return "Parakeet TDT v3 — streaming, ~500 MB"
        case .parakeetUltra: return "Parakeet Ultra — higher-accuracy v3, ~630 MB"
        case .nemotron35Lite: return "Nemotron 3.5 Transcribe Lite — fast English batch, ~1.3 GB (requires macOS 15)"
        case .qwen3: return "Qwen3 ASR — batch, ~1.7 GB (requires macOS 15)"
        case .cohere: return "Cohere Transcribe — batch, ~2 GB (requires macOS 15)"
        case .deepgram: return "Deepgram Nova-3 — cloud API"
        }
    }

    @ViewBuilder
    private func webhookSection(settings: SettingsManager) -> some View {
        @Bindable var settings = settings
        let userHasPro = appState.subscriptionAccess.snapshot.hasUnlimitedAccess

        SettingsValueRow(
            "Post-meeting webhook",
            detail: "Send meeting transcript and metadata after a recording finishes."
        ) {
            HStack(spacing: 8) {
                ProBadge()
                Toggle("", isOn: $settings.meetingWebhookEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(!userHasPro)
            }
        }
        .onChange(of: settings.meetingWebhookEnabled) { oldValue, isEnabled in
            guard isEnabled != oldValue else { return }
            appState.analyticsManager.capture("meeting_setting_changed", properties: [
                "setting": "webhook_enabled",
                "enabled": isEnabled
            ])
            reconcileWebhookDestination(settings: settings)
        }

        if !userHasPro {
            SettingsRowDivider()
            SettingsButtonRow(
                "Webhook access",
                detail: "Post-meeting webhooks are included with Resonant Pro.",
                buttonTitle: "Unlock with Pro",
                systemImage: "sparkles"
            ) {
                appState.openProWalkthrough(feature: .meetingWebhook, source: "meeting_webhook_section")
            }
        }

        if settings.meetingWebhookEnabled, userHasPro {
            SettingsRowDivider()
            SettingsTextFieldRow(
                "Webhook URL",
                detail: "HTTPS endpoint called when the meeting is ready.",
                placeholder: "https://your-webhook-url.com/endpoint",
                text: $settings.meetingWebhookURL,
                isMonospaced: true
            )
            .onChange(of: settings.meetingWebhookURL) { oldValue, newValue in
                guard oldValue != newValue else { return }
                reconcileWebhookDestination(settings: settings)
            }

            SettingsRowDivider()
            SettingsSecureFieldRow(
                "Signing secret",
                detail: "Optional shared secret used to verify requests.",
                placeholder: "Optional",
                text: $settings.meetingWebhookSecret,
                isMonospaced: true
            )
            .task {
                await settings.hydrateMeetingWebhookSecretIfNeeded()
            }

            SettingsRowDivider()
            MeetingWebhookDeliveryLogView()
        }
    }

    private func reconcileWebhookDestination(settings: SettingsManager) {
        Task { @MainActor in
            await appState.meetingWebhookSender.reconcileDestination(
                currentURL: settings.meetingWebhookURL,
                isEnabled: appState.canFireMeetingWebhooks
            )
        }
    }
}
