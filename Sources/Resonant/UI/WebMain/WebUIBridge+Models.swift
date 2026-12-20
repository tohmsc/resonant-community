import Foundation
import Observation

/// Tracks live downloads of optional speaker diarization models across bridge
/// instances so reopening the window preserves progress.
@MainActor
@Observable
final class SpeakerModelDownloadTracker {
    static let shared = SpeakerModelDownloadTracker()

    private(set) var roomDownloading = false
    private(set) var roomProgress: Double = 0
    private(set) var roomError: String?

    private(set) var recordingDownloading = false
    private(set) var recordingProgress: Double = 0
    private(set) var recordingError: String?

    private(set) var offlineDownloading = false
    private(set) var offlineProgress: Double = 0
    private(set) var offlineError: String?

    func downloadRoom() {
        guard !roomDownloading, !MeetingSpeakerDiarizer.isDownloaded() else { return }
        roomDownloading = true
        roomProgress = 0
        roomError = nil
        Task { @MainActor in
            defer { self.roomDownloading = false }
            do {
                try await MeetingSpeakerDiarizer.downloadModels { progress in
                    Task { @MainActor in
                        self.roomProgress = max(0, min(1, progress))
                    }
                }
                self.roomProgress = 1
            } catch {
                self.roomError = error.localizedDescription
            }
        }
    }

    func downloadRecording() {
        guard !recordingDownloading, !MeetingNemotronDiarizer.isDownloaded() else { return }
        recordingDownloading = true
        recordingProgress = 0
        recordingError = nil
        Task { @MainActor in
            defer { self.recordingDownloading = false }
            do {
                try await MeetingNemotronDiarizer.downloadModels { progress in
                    Task { @MainActor in
                        self.recordingProgress = max(0, min(1, progress))
                    }
                }
                self.recordingProgress = 1
            } catch {
                self.recordingError = error.localizedDescription
            }
        }
    }

    func downloadOffline() {
        guard MeetingOfflineDiarizer.isSupportedOS else {
            offlineError = "Enhanced speaker & voice recognition requires macOS 15 or newer."
            return
        }
        guard !offlineDownloading, !MeetingOfflineDiarizer.isDownloaded() else { return }
        offlineDownloading = true
        offlineProgress = 0
        offlineError = nil
        Task { @MainActor in
            defer { self.offlineDownloading = false }
            do {
                try await MeetingOfflineDiarizer.downloadModels { progress in
                    Task { @MainActor in
                        self.offlineProgress = max(0, min(1, progress))
                    }
                }
                self.offlineProgress = 1
            } catch {
                self.offlineError = error.localizedDescription
            }
        }
    }

    func ensureAllDownloaded() {
        downloadRoom()
        downloadRecording()
        if MeetingOfflineDiarizer.isSupportedOS {
            downloadOffline()
        }
    }
}

/// Bridge handlers and observers for local dictation speech models, meeting
/// transcription models, and speaker diarization models.
extension WebUIBridge {

    // MARK: - Payloads

    struct DictationModelDTO: Encodable, Equatable {
        let id: String
        let displayName: String
        let description: String
        let sizeBytes: Int64
        let sizeLabel: String
        let isActive: Bool
        let isDownloaded: Bool
        let isLoaded: Bool
        let isDownloading: Bool
        let downloadProgress: Double
        let statusText: String?
        let error: String?
        let modelUrl: String?
        let supportedLanguageCount: Int
        let supportsAutoLanguage: Bool
        var maker: String = ""
        var supportedLanguages: [String] = []
    }

    struct MeetingModelDTO: Encodable, Equatable {
        let id: String
        let displayName: String
        let description: String
        let sizeLabel: String
        let isActive: Bool
        let isDefault: Bool
        let isDownloaded: Bool
        let isDownloading: Bool
        let downloadProgress: Double
        let sharesMemory: Bool
        let unavailableReason: String?
        let note: String?
        let error: String?
        var maker: String = ""
        var supportedLanguages: [String] = []
    }

    struct SpeakerModelDTO: Encodable, Equatable {
        let id: String
        let displayName: String
        let description: String
        let sizeLabel: String
        let isDownloaded: Bool
        let isDownloading: Bool
        let downloadProgress: Double
        let error: String?
    }

    struct ModelsSnapshot: Encodable, Equatable {
        let activeDictationModelId: String?
        let isDictationBusy: Bool
        let dictation: [DictationModelDTO]
        let activeMeetingBackendId: String
        let isMeetingRecording: Bool
        let isMeetingDownloading: Bool
        let meeting: [MeetingModelDTO]
        let speakers: [SpeakerModelDTO]
    }

    struct VoiceProfileStatusDTO: Encodable, Equatable {
        let hasVoiceProfile: Bool
        let isRecording: Bool
        let isSaving: Bool
        let level: Double
        let elapsed: Double
        let progress: Double
        let canStopAndSave: Bool
        let minimumDuration: Double
        let errorMessage: String?
        let voiceprintCount: Int
        let isVaultCorrupt: Bool
        let learningEnabled: Bool
        let saveAudioEnabled: Bool
        let speakerModelReady: Bool
        let selectedInputDeviceAvailable: Bool
        var mergeSuggestionCount: Int = 0
    }

    private struct ModelIDParams: Decodable {
        let id: String
    }

    // MARK: - Dispatch

    func handleModels(method: String, params: [String: Any]) async throws -> any Encodable {
        let appState = try requireAppState()

        switch method {
        case "models.list":
            return modelsSnapshot(appState: appState)

        case "models.selectDictation":
            let id = try BridgeParams.decode(ModelIDParams.self, from: params, errorDescription: "models.selectDictation needs id").id
            guard !appState.modelRegistry.isAnyDictationDownloadInFlight else {
                throw BridgeError(errorDescription: "Wait for the current model download to finish before switching.")
            }
            guard let target = appState.modelRegistry.all.first(where: { $0.id == id }) else {
                throw BridgeError(errorDescription: "Unknown dictation model \(id)")
            }
            let hasWorkingActive = appState.modelRegistry.active.map {
                $0.id != id && ($0.isLoaded || $0.isDownloaded)
            } ?? false
            if hasWorkingActive && !target.isLoaded {
                _ = appState.modelRegistry.startStagedDownloadAndSwitch(id: id, source: .settings)
            } else {
                appState.modelRegistry.select(id: id, persistSelection: true)
            }
            let snap = modelsSnapshot(appState: appState)
            push("models.changed", payload: snap)
            return snap

        case "models.downloadDictation":
            let id = try BridgeParams.decode(ModelIDParams.self, from: params, errorDescription: "models.downloadDictation needs id").id
            guard !appState.modelRegistry.isAnyDictationDownloadInFlight else {
                throw BridgeError(errorDescription: "Another speech model is already downloading.")
            }
            guard appState.meetingBackendDownloader.activeKind?.sharedDictationModelID != id else {
                throw BridgeError(errorDescription: "This model is already downloading in Meeting settings.")
            }
            guard appState.modelRegistry.all.contains(where: { $0.id == id }) else {
                throw BridgeError(errorDescription: "Unknown dictation model \(id)")
            }
            if let status = appState.notchCoordinator.activeModelStatus,
               case .needsDownload(let modelID, _, _, _, _) = status.kind,
               modelID == id {
                appState.notchCoordinator.clearModelStatus()
            }
            _ = appState.modelRegistry.startStagedDownloadAndSwitch(id: id, source: .settings)
            let snap = modelsSnapshot(appState: appState)
            push("models.changed", payload: snap)
            return snap

        case "models.deleteDictation":
            let id = try BridgeParams.decode(ModelIDParams.self, from: params, errorDescription: "models.deleteDictation needs id").id
            guard appState.meetingBackendDownloader.activeKind?.sharedDictationModelID != id else {
                throw BridgeError(errorDescription: "Wait for the meeting model download to finish before removing files.")
            }
            guard !(appState.meetingRecorderManager?.isRecording == true
                    && appState.settingsManager.meetingTranscriptionBackend.sharedDictationModelID == id) else {
                throw BridgeError(errorDescription: "Stop the current meeting recording before removing this model.")
            }
            do {
                try appState.modelRegistry.deleteDownloadedModel(id: id, persistFallbackSelection: true)
            } catch let error as ModelRegistryDeleteError {
                throw BridgeError(errorDescription: error.localizedDescription)
            }
            let snap = modelsSnapshot(appState: appState)
            push("models.changed", payload: snap)
            return snap

        case "models.selectMeeting":
            let id = try BridgeParams.decode(ModelIDParams.self, from: params, errorDescription: "models.selectMeeting needs id").id
            guard let kind = MeetingBackendKind(rawValue: id), kind.isListedInPicker else {
                throw BridgeError(errorDescription: "Unknown meeting model \(id)")
            }
            if case .requiresNewerOS(let reason) = kind.unavailability {
                throw BridgeError(errorDescription: reason)
            }
            guard appState.meetingRecorderManager?.isRecording != true else {
                throw BridgeError(errorDescription: "Stop the current meeting recording before switching transcription models.")
            }
            guard appState.meetingBackendDownloader.activeKind == nil else {
                throw BridgeError(errorDescription: "Wait for the current meeting model download to finish.")
            }
            appState.settingsManager.meetingTranscriptionBackend = kind
            appState.meetingBackendDownloader.clearError()
            let snap = modelsSnapshot(appState: appState)
            push("models.changed", payload: snap)
            return snap

        case "models.downloadMeeting":
            let id = try BridgeParams.decode(ModelIDParams.self, from: params, errorDescription: "models.downloadMeeting needs id").id
            guard let kind = MeetingBackendKind(rawValue: id), kind.isListedInPicker else {
                throw BridgeError(errorDescription: "Unknown meeting model \(id)")
            }
            if case .requiresNewerOS(let reason) = kind.unavailability {
                throw BridgeError(errorDescription: reason)
            }
            guard appState.meetingBackendDownloader.activeKind == nil else {
                throw BridgeError(errorDescription: "Another meeting model is already downloading.")
            }
            guard !((appState.modelRegistry.isDownloading && appState.modelRegistry.active?.id == kind.sharedDictationModelID)
                    || appState.modelRegistry.stagedDownloadModelID == kind.sharedDictationModelID) else {
                throw BridgeError(errorDescription: "This model is already downloading in Dictation settings.")
            }
            let downloader = appState.meetingBackendDownloader
            Task { @MainActor [weak appState] in
                await downloader.download(kind)
                guard let appState,
                      downloader.lastError == nil,
                      MeetingBackendDownloader.isDownloaded(kind),
                      appState.notchCoordinator.state == .idle,
                      !appState.isRecording,
                      !appState.isStartingRecording,
                      !appState.isFinishingCapture,
                      !appState.isInCommandMode else { return }
                let cleanName = DictationModelDownloadGuidance.cleanModelName(kind.displayName)
                    ?? kind.displayName
                if let indicatorRouter = appState.indicatorRouter {
                    indicatorRouter.presentModelReady(
                        title: "\(cleanName) is ready",
                        detail: nil,
                        source: .settings,
                        duration: .seconds(3.5),
                        isQuietSettingsCompletion: false
                    )
                } else if appState.settingsManager.dictationIndicatorStyle == .bottomPill {
                    appState.notchCoordinator.showDone("\(cleanName) is ready", timeout: .seconds(3.5))
                }
            }
            return modelsSnapshot(appState: appState)

        case "models.downloadSpeaker":
            let id = try BridgeParams.decode(ModelIDParams.self, from: params, errorDescription: "models.downloadSpeaker needs id").id
            switch id {
            case "room":
                SpeakerModelDownloadTracker.shared.downloadRoom()
            case "recording":
                SpeakerModelDownloadTracker.shared.downloadRecording()
            case "offline":
                SpeakerModelDownloadTracker.shared.downloadOffline()
            default:
                throw BridgeError(errorDescription: "Unknown speaker model \(id)")
            }
            return modelsSnapshot(appState: appState)

        case "models.ensureSpeakers":
            SpeakerModelDownloadTracker.shared.ensureAllDownloaded()
            return modelsSnapshot(appState: appState)

        case "voice.status":
            voiceEnrollmentController?.refresh()
            return voiceStatusSnapshot(appState: appState)

        case "voice.mergeSuggestions":
            return await appState.voiceMergeOverview()

        case "voice.enrollStart":
            SpeakerModelDownloadTracker.shared.ensureAllDownloaded()
            await appState.audioInputDeviceManager.refresh()
            let controller = ensureVoiceEnrollmentController()
            guard let uid = preferredVoiceEnrollmentDeviceUID(appState: appState) else {
                throw BridgeError(errorDescription: "No microphone available for Voice ID enrollment.")
            }
            appState.analyticsManager.capture("voice_profile_recording_started", properties: ["source": "settings"])
            await controller.start(selectedInputDeviceUID: uid)
            startVoiceEnrollmentPolling(appState: appState)
            let snap = voiceStatusSnapshot(appState: appState)
            push("voice.enrollState", payload: snap)
            return snap

        case "voice.enrollSave":
            let controller = ensureVoiceEnrollmentController()
            await controller.stopAndSave()
            voiceEnrollmentPollTask?.cancel()
            voiceEnrollmentPollTask = nil
            if controller.hasEnrollment {
                appState.analyticsManager.capture("voice_profile_saved", properties: ["source": "settings"])
            }
            let snap = voiceStatusSnapshot(appState: appState)
            push("voice.enrollState", payload: snap)
            return snap

        case "voice.enrollCancel":
            voiceEnrollmentPollTask?.cancel()
            voiceEnrollmentPollTask = nil
            await voiceEnrollmentController?.cancel()
            let snap = voiceStatusSnapshot(appState: appState)
            push("voice.enrollState", payload: snap)
            return snap

        case "voice.deleteProfile":
            try MeetingVoiceProfileStore().deleteEnrollment()
            voiceEnrollmentController?.refresh()
            let snap = voiceStatusSnapshot(appState: appState)
            push("voice.enrollState", payload: snap)
            return snap

        case "voice.resetVoiceprints":
            try await appState.resetMeetingVoiceprints()
            let snap = voiceStatusSnapshot(appState: appState)
            push("voice.enrollState", payload: snap)
            return snap

        default:
            throw BridgeError(errorDescription: "Unknown models method \(method)")
        }
    }

    private func ensureVoiceEnrollmentController() -> MeetingVoiceProfileEnrollmentController {
        if let existing = voiceEnrollmentController { return existing }
        let created = MeetingVoiceProfileEnrollmentController()
        voiceEnrollmentController = created
        return created
    }

    private func preferredVoiceEnrollmentDeviceUID(appState: AppState) -> String? {
        MicrophoneRoutingPolicy.candidates(
            devices: appState.audioInputDeviceManager.devices,
            selection: appState.settingsManager.meetingUseSelectedMicrophone
                ? appState.settingsManager.microphoneSelection : .systemDefault,
            priorityUIDs: appState.settingsManager.microphonePriorityUIDs,
            lidClosed: appState.audioInputDeviceManager.isLidClosed
        ).first?.id
    }

    func voiceStatusSnapshot(appState: AppState) -> VoiceProfileStatusDTO {
        let controller = voiceEnrollmentController
        let hasProfile = controller?.hasEnrollment ?? MeetingVoiceProfileStore().hasEnrollment
        let vault = MeetingVoiceprintVault()
        let count = vault.voiceprintCount
        let corrupt = vault.isVaultCorrupt
        let levelNormalized = controller.map { Self.perceptualMicLevel($0.level) } ?? 0
        let suggestionCount = Set(appState.voiceprintSuggestionService.cachedSuggestionsByPersonKey().values.map(\.id)).count
        return VoiceProfileStatusDTO(
            hasVoiceProfile: hasProfile,
            isRecording: controller?.isRecording ?? false,
            isSaving: controller?.isSaving ?? false,
            level: levelNormalized,
            elapsed: controller?.elapsed ?? 0,
            progress: controller?.progress ?? 0,
            canStopAndSave: controller?.canStopAndSave ?? false,
            minimumDuration: MeetingVoiceProfileEnrollmentController.minimumDuration,
            errorMessage: controller?.errorMessage,
            voiceprintCount: count,
            isVaultCorrupt: corrupt,
            learningEnabled: appState.settingsManager.meetingVoiceprintLearningEnabled,
            saveAudioEnabled: appState.settingsManager.saveAudioEnabled,
            speakerModelReady: MeetingSpeakerDiarizer.isDownloaded(),
            selectedInputDeviceAvailable: preferredVoiceEnrollmentDeviceUID(appState: appState) != nil,
            mergeSuggestionCount: suggestionCount
        )
    }

    func startVoiceEnrollmentPolling(appState: AppState) {
        voiceEnrollmentPollTask?.cancel()
        voiceEnrollmentPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, !self.lifecycle.isTornDown, self.lifecycle.isVisible else { break }
                guard let appState = self.appState else { break }
                let snap = self.voiceStatusSnapshot(appState: appState)
                self.push("voice.enrollState", payload: snap)
                if !snap.isRecording && !snap.isSaving { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    // MARK: - Observation

    func observeModels(generation: UInt64) {
        guard lifecycle.isCurrent(generation: generation), let appState else { return }
        let tracker = SpeakerModelDownloadTracker.shared
        withObservationTracking {
            _ = appState.modelRegistry.active?.id
            _ = appState.modelRegistry.isDownloading
            _ = appState.modelRegistry.downloadProgress
            _ = appState.modelRegistry.downloadPhase
            _ = appState.modelRegistry.downloadError
            _ = appState.modelRegistry.preparationState
            _ = appState.modelRegistry.stagedDownloadModelID
            _ = appState.modelRegistry.stagedDownloadProgress
            _ = appState.modelRegistry.stagedDownloadPhase
            _ = appState.modelRegistry.stagedDownloadIsLoading
            _ = appState.modelRegistry.stagedDownloadErrorModelID
            _ = appState.modelRegistry.stagedDownloadError
            _ = appState.settingsManager.meetingTranscriptionBackend
            _ = appState.meetingBackendDownloader.activeKind
            _ = appState.meetingBackendDownloader.progress
            _ = appState.meetingBackendDownloader.lastError
            _ = appState.meetingBackendDownloader.lastErrorKind
            _ = appState.meetingRecorderManager?.isRecording
            _ = tracker.roomDownloading
            _ = tracker.roomProgress
            _ = tracker.roomError
            _ = tracker.recordingDownloading
            _ = tracker.recordingProgress
            _ = tracker.recordingError
            _ = tracker.offlineDownloading
            _ = tracker.offlineProgress
            _ = tracker.offlineError
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.lifecycle.isCurrent(generation: generation), let appState = self.appState else { return }
                let isDownloading = appState.modelRegistry.isDownloading
                    || appState.meetingBackendDownloader.activeKind != nil
                    || tracker.roomDownloading
                    || tracker.recordingDownloading
                    || tracker.offlineDownloading
                let elapsedSincePush = Date().timeIntervalSince(self.lastModelPushAt)
                if isDownloading && elapsedSincePush < 0.2 {
                    if self.modelsThrottleTask == nil {
                        let remainingMs = max(20, Int((0.2 - elapsedSincePush) * 1000))
                        self.modelsThrottleTask = Task { @MainActor [weak self] in
                            try? await Task.sleep(for: .milliseconds(remainingMs))
                            guard !Task.isCancelled,
                                  let self,
                                  self.lifecycle.isCurrent(generation: generation),
                                  let appState = self.appState else { return }
                            self.modelsThrottleTask = nil
                            self.lastModelPushAt = Date()
                            self.push("models.changed", payload: self.modelsSnapshot(appState: appState))
                        }
                    }
                } else {
                    self.modelsThrottleTask?.cancel()
                    self.modelsThrottleTask = nil
                    self.lastModelPushAt = Date()
                    self.push("models.changed", payload: self.modelsSnapshot(appState: appState))
                }
                self.observeModels(generation: generation)
            }
        }
    }

    // MARK: - Builders

    func modelsSnapshot(appState: AppState) -> ModelsSnapshot {
        let tracker = SpeakerModelDownloadTracker.shared
        return Self.makeModelsSnapshot(
            registry: appState.modelRegistry,
            activeMeetingBackend: appState.settingsManager.meetingTranscriptionBackend,
            isMeetingRecording: appState.meetingRecorderManager?.isRecording == true,
            meetingDownloadingKind: appState.meetingBackendDownloader.activeKind,
            meetingDownloadProgress: appState.meetingBackendDownloader.progress,
            meetingDownloadError: appState.meetingBackendDownloader.lastError,
            meetingDownloadErrorKind: appState.meetingBackendDownloader.lastErrorKind,
            roomSpeakerDownloaded: MeetingSpeakerDiarizer.isDownloaded(),
            roomSpeakerDownloading: tracker.roomDownloading,
            roomSpeakerProgress: tracker.roomProgress,
            roomSpeakerError: tracker.roomError,
            recordingSpeakerDownloaded: MeetingNemotronDiarizer.isDownloaded(),
            recordingSpeakerDownloading: tracker.recordingDownloading,
            recordingSpeakerProgress: tracker.recordingProgress,
            recordingSpeakerError: tracker.recordingError,
            offlineSpeakerSupported: MeetingOfflineDiarizer.isSupportedOS,
            offlineSpeakerDownloaded: MeetingOfflineDiarizer.isDownloaded(),
            offlineSpeakerDownloading: tracker.offlineDownloading,
            offlineSpeakerProgress: tracker.offlineProgress,
            offlineSpeakerError: tracker.offlineError
        )
    }

    static func makeModelsSnapshot(
        registry: ModelRegistry,
        activeMeetingBackend: MeetingBackendKind,
        isMeetingRecording: Bool,
        meetingDownloadingKind: MeetingBackendKind?,
        meetingDownloadProgress: Double,
        meetingDownloadError: String?,
        meetingDownloadErrorKind: MeetingBackendKind? = nil,
        roomSpeakerDownloaded: Bool,
        roomSpeakerDownloading: Bool,
        roomSpeakerProgress: Double,
        roomSpeakerError: String?,
        recordingSpeakerDownloaded: Bool,
        recordingSpeakerDownloading: Bool,
        recordingSpeakerProgress: Double,
        recordingSpeakerError: String?,
        offlineSpeakerSupported: Bool = MeetingOfflineDiarizer.isSupportedOS,
        offlineSpeakerDownloaded: Bool = false,
        offlineSpeakerDownloading: Bool = false,
        offlineSpeakerProgress: Double = 0,
        offlineSpeakerError: String? = nil,
        meetingDownloadedLookup: @MainActor (MeetingBackendKind) -> Bool = { MeetingBackendDownloader.isDownloaded($0) }
    ) -> ModelsSnapshot {
        let activeID = registry.active?.id
        let stagedID = registry.stagedDownloadModelID
        let dictationDTOs: [DictationModelDTO] = registry.all.map { model in
            let isActive = model.id == activeID
            let downloadingViaDictation = isActive && registry.isDownloading
            let downloadingViaStaged = stagedID == model.id
            let downloadingViaMeeting = meetingDownloadingKind?.sharedDictationModelID == model.id
            let isDownloadingThis = downloadingViaDictation || downloadingViaStaged || downloadingViaMeeting
            let progress: Double = if downloadingViaDictation {
                max(0, min(1, registry.downloadProgress))
            } else if downloadingViaStaged {
                registry.stagedDownloadIsLoading ? 1 : max(0, min(1, registry.stagedDownloadProgress))
            } else if downloadingViaMeeting {
                max(0, min(1, meetingDownloadProgress))
            } else {
                model.isDownloaded ? 1 : 0
            }
            let statusText: String? = if downloadingViaDictation {
                registry.preparationStatusText
            } else if downloadingViaStaged {
                registry.stagedDownloadIsLoading ? "Loading local model…" : registry.stagedDownloadPhase.statusText
            } else if downloadingViaMeeting {
                "Downloading local model…"
            } else {
                nil
            }
            let rowError: String? = if isActive {
                registry.downloadError
            } else if registry.stagedDownloadErrorModelID == model.id {
                registry.stagedDownloadError
            } else {
                nil
            }
            return DictationModelDTO(
                id: model.id,
                displayName: model.displayName,
                description: model.description,
                sizeBytes: model.downloadSizeBytes,
                sizeLabel: formatModelSize(model.downloadSizeBytes),
                isActive: isActive,
                isDownloaded: model.isDownloaded,
                isLoaded: model.isLoaded,
                isDownloading: isDownloadingThis,
                downloadProgress: progress,
                statusText: statusText,
                error: rowError,
                modelUrl: model.modelURL?.absoluteString,
                supportedLanguageCount: model.supportedLanguageCodes.count,
                supportsAutoLanguage: model.supportsAutoLanguageDetection,
                maker: Self.modelMaker(forModelID: model.id),
                supportedLanguages: model.supportedLanguageCodes.sorted()
            )
        }

        var languagesByModelID: [String: [String]] = [:]
        for model in registry.all {
            languagesByModelID[model.id] = model.supportedLanguageCodes.sorted()
        }

        let listedMeetingKinds = MeetingBackendKind.allCases.filter(\.isListedInPicker)
        let meetingDTOs: [MeetingModelDTO] = listedMeetingKinds.map { kind in
            let isActive = kind == activeMeetingBackend
            let downloadingViaMeeting = meetingDownloadingKind == kind
            let downloadingViaActiveDictation = registry.isActivelyDownloadingFiles && activeID != nil && kind.sharedDictationModelID == activeID
            let downloadingViaStagedDictation = stagedID != nil && !registry.stagedDownloadIsLoading && kind.sharedDictationModelID == stagedID
            let isDownloadingThis = downloadingViaMeeting || downloadingViaActiveDictation || downloadingViaStagedDictation
            let isDownloaded = meetingDownloadedLookup(kind)
            let progress: Double = if downloadingViaMeeting {
                max(0, min(1, meetingDownloadProgress))
            } else if downloadingViaActiveDictation {
                max(0, min(1, registry.downloadProgress))
            } else if downloadingViaStagedDictation {
                max(0, min(1, registry.stagedDownloadProgress))
            } else {
                isDownloaded ? 1 : 0
            }
            let unavailableReason: String?
            if case .requiresNewerOS(let reason) = kind.unavailability {
                unavailableReason = reason
            } else {
                unavailableReason = nil
            }
            let supportedLangs = kind.sharedDictationModelID.flatMap { languagesByModelID[$0] } ?? []
            return MeetingModelDTO(
                id: kind.rawValue,
                displayName: kind.displayName,
                description: meetingBackendDescription(kind),
                sizeLabel: MeetingBackendDownloader.downloadSizeText(kind),
                isActive: isActive,
                isDefault: kind == .cohere2Nano,
                isDownloaded: isDownloaded,
                isDownloading: isDownloadingThis,
                downloadProgress: progress,
                sharesMemory: kind == .parakeet || kind == .parakeetUltra || kind == .cohere2Nano || kind == .cohere2,
                unavailableReason: unavailableReason,
                note: kind == .cohere
                    ? "Uses your macOS system locale (falls back to English when unsupported)."
                    : nil,
                error: meetingDownloadingKind == nil && meetingDownloadErrorKind == kind ? meetingDownloadError : nil,
                maker: Self.meetingBackendMaker(kind),
                supportedLanguages: supportedLangs
            )
        }

        var speakers: [SpeakerModelDTO] = [
            SpeakerModelDTO(
                id: "room",
                displayName: "Room speaker model",
                description: "Separates speakers live during in-person Room Mode meetings.",
                sizeLabel: "~40 MB",
                isDownloaded: roomSpeakerDownloaded,
                isDownloading: roomSpeakerDownloading,
                downloadProgress: roomSpeakerDownloading ? max(0, min(1, roomSpeakerProgress)) : (roomSpeakerDownloaded ? 1 : 0),
                error: roomSpeakerError
            ),
            SpeakerModelDTO(
                id: "recording",
                displayName: "Call & recording speaker model",
                description: "NVIDIA Nemotron 3. Separates up to 8 speakers on calls and imported recordings.",
                sizeLabel: "~190 MB",
                isDownloaded: recordingSpeakerDownloaded,
                isDownloading: recordingSpeakerDownloading,
                downloadProgress: recordingSpeakerDownloading ? max(0, min(1, recordingSpeakerProgress)) : (recordingSpeakerDownloaded ? 1 : 0),
                error: recordingSpeakerError
            ),
        ]
        if offlineSpeakerSupported {
            speakers.append(
                SpeakerModelDTO(
                    id: "offline",
                    displayName: "Enhanced speaker & voice recognition",
                    description: "Pyannote + WeSpeaker VBx. Unlimited speakers and eliminates long-call drift on Zoom, Teams, Meet, and imported audio.",
                    sizeLabel: "~50 MB",
                    isDownloaded: offlineSpeakerDownloaded,
                    isDownloading: offlineSpeakerDownloading,
                    downloadProgress: offlineSpeakerDownloading ? max(0, min(1, offlineSpeakerProgress)) : (offlineSpeakerDownloaded ? 1 : 0),
                    error: offlineSpeakerError
                )
            )
        }

        let dictationSharedBusy = meetingDownloadingKind?.sharedDictationModelID != nil
        let meetingSharedBusy = (registry.isActivelyDownloadingFiles
                && activeID != nil
                && listedMeetingKinds.contains(where: { $0.sharedDictationModelID == activeID }))
            || (stagedID != nil
                && !registry.stagedDownloadIsLoading
                && listedMeetingKinds.contains(where: { $0.sharedDictationModelID == stagedID }))

        return ModelsSnapshot(
            activeDictationModelId: activeID,
            isDictationBusy: registry.isAnyDictationDownloadInFlight || dictationSharedBusy,
            dictation: dictationDTOs,
            activeMeetingBackendId: activeMeetingBackend.rawValue,
            isMeetingRecording: isMeetingRecording,
            isMeetingDownloading: meetingDownloadingKind != nil || meetingSharedBusy,
            meeting: meetingDTOs,
            speakers: speakers
        )
    }

    static func formatModelSize(_ bytes: Int64) -> String {
        ModelFileManifest.formatApproximateByteSize(bytes)
    }

    static func meetingBackendDescription(_ kind: MeetingBackendKind) -> String {
        switch kind {
        case .parakeet:
            return "Best latency (~5 s captions). Shares weights with dictation."
        case .parakeetUltra:
            return "Higher accuracy across English and 25 languages at Parakeet speed."
        case .nemotron35Lite:
            return "Ultra-fast English with 40 ms word timings on Apple Silicon."
        case .qwen3:
            return "30 languages with strong multilingual accuracy (~7 s caption lag)."
        case .cohere:
            return "14 languages with highest local accuracy on supported languages."
        case .cohere2Nano:
            return CohereTranscribe2Adapter.Variant.nano.meetingDescription
        case .cohere2NanoANE:
            return "14 languages with auto-detect and 10 ms word timings in ~60 MB RAM on Neural Engine."
        case .cohere2:
            return CohereTranscribe2Adapter.Variant.large.meetingDescription
        case .deepgram:
            return "Cloud transcription through Deepgram Nova-3."
        }
    }

    static func modelMaker(forModelID id: String) -> String {
        let lower = id.lowercased()
        if lower.contains("parakeet") || lower.contains("nemotron") { return "nvidia" }
        if lower.contains("qwen") { return "qwen" }
        if lower.contains("cohere") { return "cohere" }
        if lower.contains("deepgram") { return "deepgram" }
        if lower.contains("apple") { return "apple" }
        return "fluid"
    }

    static func meetingBackendMaker(_ kind: MeetingBackendKind) -> String {
        switch kind {
        case .parakeet, .parakeetUltra, .nemotron35Lite: return "nvidia"
        case .qwen3: return "qwen"
        case .cohere, .cohere2Nano, .cohere2NanoANE, .cohere2: return "cohere"
        case .deepgram: return "deepgram"
        }
    }
}
