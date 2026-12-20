import Foundation

/// Shared menu data resolution and action dispatch used by both forms of the
/// Glass Pill (capsule `BottomDictationPill` and floating `GlassCircle`).
@MainActor
enum GlassPillMenuProvider {
    static let meetingAutoMicOptionID = "__resonant_meeting_auto__"

    static func dictationMicOptions(appState: AppState) -> [MicSwitcherOption] {
        if let provided = MicSwitcherPopoverController.shared.optionsProvider?() {
            return provided
        }
        return MicSwitcherPolicy.options(
            devices: appState.audioInputDeviceManager.devices,
            selection: appState.settingsManager.microphoneSelection,
            capturingUID: appState.capturedInputDeviceUID ?? appState.resolvedInputDevice?.id,
            lidClosed: appState.audioInputDeviceManager.isLidClosed
        )
    }

    static func meetingMicOptions(
        appState: AppState,
        includeAuto: Bool,
        maxRows: Int = GlassPillMenuGeometry.maxRows
    ) -> [MicSwitcherOption] {
        let settings = appState.settingsManager
        let usesSelected = settings.meetingUseSelectedMicrophone
        let selectedUID = settings.inputDeviceUID
        let devices = appState.audioInputDeviceManager.devices.filter {
            !$0.name.trimmingCharacters(in: .whitespaces).isEmpty
        }
        var options: [MicSwitcherOption] = []
        if includeAuto {
            options.append(MicSwitcherOption(
                id: meetingAutoMicOptionID,
                name: "Auto (Detected)",
                isSelected: !usesSelected
            ))
        }
        let maxDevices = max(1, maxRows - options.count)
        var listed = Array(devices.prefix(maxDevices))
        if usesSelected,
           let selectedUID,
           !listed.contains(where: { $0.id == selectedUID }),
           let matched = devices.first(where: { $0.id == selectedUID }) {
            listed[listed.count - 1] = matched
        }
        options.append(contentsOf: listed.map { device in
            MicSwitcherOption(
                id: device.id,
                name: device.name,
                isSelected: usesSelected && device.id == selectedUID
            )
        })
        return options
    }

    static func meetingIssue(
        appState: AppState,
        meetingState: GlassPillMeetingState
    ) -> GlassPillIssue? {
        switch meetingState {
        case .error(let message, let subtype, let canRetry):
            return GlassPillIssue.make(
                message: message,
                subtype: subtype,
                offersRetry: false,
                offersMeetingRetry: canRetry,
                showsDismiss: true,
                download: nil,
                mics: meetingMicOptions(appState: appState, includeAuto: false),
                isRecordingActive: false
            )
        case .recording(_, let isPaused, let healthWarning?, let healthSubtype):
            return GlassPillIssue.make(
                message: healthWarning,
                subtype: healthSubtype,
                offersRetry: false,
                offersMeetingRetry: false,
                showsDismiss: true,
                download: nil,
                mics: meetingMicOptions(appState: appState, includeAuto: false),
                isRecordingActive: !isPaused
            )
        case .starting, .recording(_, _, nil, _), .saving, .saved:
            return nil
        }
    }

    static func modelOptionStatus(
        for status: ModelAvailabilityStatus,
        isDownloaded: Bool = false,
        downloadSizeBytes: Int64 = 0
    ) -> GlassPillModelOption.Status {
        switch status {
        case .ready: .ready
        case .downloaded: .downloaded
        case .loading: .loading
        case .downloading(let progress): .downloading(progress)
        case .needsDownload(let bytes):
            .needsDownload(sizeLabel: ModelSwitchPolicy.formattedSize(bytes: bytes))
        case .failed:
            isDownloaded
                ? .downloaded
                : .needsDownload(sizeLabel: ModelSwitchPolicy.formattedSize(bytes: downloadSizeBytes))
        }
    }

    static func modelOptions(appState: AppState) -> [GlassPillModelOption] {
        let registry = appState.modelRegistry
        let activeID = registry.active?.id
        return GlassPillModelOption.listedWithAvailability(
            registry.all.map { model in
                (
                    id: model.id,
                    name: model.displayName,
                    status: modelOptionStatus(
                        for: registry.availabilityStatus(for: model),
                        isDownloaded: model.isDownloaded,
                        downloadSizeBytes: model.downloadSizeBytes
                    )
                )
            },
            activeID: activeID,
            vendor: { SpeechModelVendor.resolve(modelID: $0) }
        )
    }

    static func issue(
        appState: AppState,
        state: NotchOverlayState,
        downloadState: BottomPillModelDownloadState?,
        meetingState: GlassPillMeetingState? = nil
    ) -> GlassPillIssue? {
        if case .error(let message, let subtype) = state {
            let pasteRecovery = subtype == .paste ? appState.notchCoordinator.activePasteRecovery : nil
            let fallbackModel = subtype == .model ? appState.fallbackDictationModelOption() : nil
            let downloadTarget = subtype == .model ? appState.activeModelDownloadTarget() : nil
            return GlassPillIssue.make(
                message: message,
                subtype: subtype,
                offersRetry: appState.canRetryLastFailedDictation,
                download: downloadState,
                mics: dictationMicOptions(appState: appState),
                pasteRecovery: pasteRecovery,
                fallbackModel: fallbackModel,
                activeModelDownloadTarget: downloadTarget
            )
        }
        if let meetingState {
            return meetingIssue(appState: appState, meetingState: meetingState)
        }
        return nil
    }

    static func modelStatusIssue(appState: AppState) -> GlassPillIssue? {
        appState.notchCoordinator.activeModelStatus.map(GlassPillIssue.makeModelStatus)
    }

    static func listeningFrom(
        appState: AppState,
        meetingState: GlassPillMeetingState
    ) -> GlassPillListeningFrom {
        let manager = appState.meetingRecorderManager
        var healthSubtype: NotchOverlayState.ErrorSubtype?
        var hasHealthWarning = false
        if case .recording(_, _, let warning, let subtype) = meetingState {
            healthSubtype = subtype
            hasHealthWarning = warning != nil
        }
        return GlassPillListeningFrom.resolve(
            micName: manager?.activeMicrophoneName,
            captureMode: manager?.captureMode ?? .onlineCall,
            systemDeviceName: manager?.activeSystemAudioDeviceName,
            detectedAppName: manager?.activeSession?.detectedApp?.name ?? appState.notchCoordinator.meetingDetectedApp,
            healthSubtype: healthSubtype,
            hasHealthWarning: hasHealthWarning
        )
    }

    @discardableResult
    static func pickModel(appState: AppState, option: GlassPillModelOption) -> Bool {
        appState.switchModelFromIndicator(to: option.id)
    }

    /// Applies a microphone choice for either a live/active meeting or dictation.
    /// Returns `(accepted, pendingNameForDictation)`.
    static func pickMic(
        appState: AppState,
        coordinator: NotchCoordinator,
        option: MicSwitcherOption,
        options: [MicSwitcherOption],
        meetingState: GlassPillMeetingState?,
        state: NotchOverlayState,
        requireSwitcherHookForDictation: Bool = false
    ) -> (accepted: Bool, pendingName: String?) {
        if option.isSelected {
            return (true, nil)
        }
        if meetingState != nil, !NotchCoordinator.isDictationFlowState(state) {
            let uid = option.id == meetingAutoMicOptionID ? nil : option.id
            appState.selectMeetingMicrophone(uid: uid)
            return (true, nil)
        }
        let selected: Bool
        if let onSelect = MicSwitcherPopoverController.shared.onSelect {
            selected = onSelect(option.id)
        } else if requireSwitcherHookForDictation {
            selected = false
        } else {
            selected = appState.selectMicrophoneFromIndicator(option.id)
        }
        guard selected else { return (false, nil) }
        let pending = MicSwitcherPolicy.pendingName(
            picking: option,
            options: options,
            recordingName: coordinator.recordingMicInfo?.name
        )
        return (true, pending)
    }

    static func performFix(
        appState: AppState,
        coordinator: NotchCoordinator,
        solution: GlassPillIssue.Solution,
        state: NotchOverlayState,
        meetingState: GlassPillMeetingState? = nil
    ) {
        switch solution.fix {
        case .retry:
            Task { await appState.retryLastFailedDictation() }
        case .retryMeeting:
            Task { await appState.retryLastFailedMeeting() }
        case .startDetectedMeeting:
            appState.acceptDetectedMeetingFromIndicator()
        case .standard:
            if case .error(let message, let subtype) = state {
                appState.performNotchIssueFix(message: message, subtype: subtype)
            } else if let meetingState {
                switch meetingState {
                case .error(let message, let subtype, _):
                    appState.performNotchIssueFix(message: message, subtype: subtype)
                case .recording(_, _, let healthWarning?, let healthSubtype):
                    appState.performNotchIssueFix(message: healthWarning, subtype: healthSubtype)
                case .starting, .recording(_, _, nil, _), .saving, .saved:
                    break
                }
            }
        case .useMic(let id):
            if meetingState != nil, !NotchCoordinator.isDictationFlowState(state) {
                let uid = id == meetingAutoMicOptionID ? nil : id
                appState.selectMeetingMicrophone(uid: uid)
            } else if let onSelect = MicSwitcherPopoverController.shared.onSelect {
                if onSelect(id) {
                    coordinator.dismissErrorImmediately()
                }
            } else if appState.selectMicrophoneFromIndicator(id) {
                coordinator.dismissErrorImmediately()
            }
        case .copyDictation:
            appState.copyActivePasteRecovery()
        case .switchModel(let id, let retryPendingAudio):
            appState.useFallbackModelFromIndicator(id: id, retryPendingAudio: retryPendingAudio)
        case .downloadModel(let id):
            appState.confirmModelDownloadFromIndicator(id: id)
        case .cancelModelSwitch:
            coordinator.clearModelStatus()
        }
    }

    static func dismissIssue(
        appState: AppState,
        coordinator: NotchCoordinator,
        state: NotchOverlayState,
        meetingState: GlassPillMeetingState?
    ) {
        if coordinator.activeModelStatus != nil {
            coordinator.clearModelStatus()
        } else if coordinator.activePasteRecovery != nil, case .error(_, subtype: .paste) = state {
            appState.dismissPasteRecovery()
        } else if meetingState != nil, !NotchCoordinator.isDictationFlowState(state) {
            appState.dismissMeetingErrorOrPrompt()
        } else {
            coordinator.dismissErrorImmediately()
        }
    }

    static func performMeetingQuickAction(
        appState: AppState,
        action: GlassPillMeetingQuickAction
    ) {
        switch action {
        case .togglePause:
            appState.toggleMeetingPause()
        case .flag:
            _ = appState.addMeetingBookmark()
        case .stop:
            Task { @MainActor in await appState.stopMeetingRecording() }
        case .toggleNotes:
            appState.toggleMeetingFloatingNotes()
        }
    }
}
