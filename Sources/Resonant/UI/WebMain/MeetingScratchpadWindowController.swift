import AppKit

@MainActor
final class MeetingScratchpadWindowController {

    private weak var companionState: MeetingCompanionState?

    weak var appState: AppState?
    private lazy var webCompanion = WebMeetingCompanionController()

    private(set) var pendingStartDetected: (() -> Void)?
    private(set) var pendingStartNewDetected: (() -> Void)?
    private(set) var pendingDismissDetected: (() -> Void)?
    private(set) var pendingDetectedMeeting: MeetingContextDetector.DetectedMeeting?

    struct WebActions {
        var startRoomMode: (() -> Void)?
        var togglePause: () -> Void
        var addBookmark: () -> Void
        var selectMicrophone: (String?) -> Void
        var openAudioSettings: () -> Void
    }
    private(set) var webActions: WebActions?

    var isVisible: Bool { webCompanion.isVisible }

    func tearDownWebCompanionIfHidden() {
        webCompanion.tearDownIfHidden()
    }

    func show(
        state: MeetingCompanionState,
        manager: MeetingRecorderManager?,
        notepad: MeetingNotepad,
        onStop: @escaping () -> Void,
        detectedMeeting: MeetingContextDetector.DetectedMeeting? = nil,
        onStartDetected: @escaping () -> Void = {},
        onStartNewDetected: (() -> Void)? = nil,
        onStartRoomMode: @escaping () -> Void = {},
        onDismissDetected: @escaping () -> Void = {},
        onTogglePause: @escaping () -> Void = {},
        onAddBookmark: @escaping () -> Void = {},
        onUpdateTitle: @escaping (String) -> Void = { _ in },
        onSelectTemplate: @escaping (String) -> Void = { _ in },
        onOpenSavedMeeting: @escaping () -> Void = {},
        microphoneOptions: [AudioInputDevice] = [],
        selectedMicrophoneUID: String? = nil,
        onSelectMicrophone: @escaping (String?) -> Void = { _ in },
        onOpenAudioSettings: @escaping () -> Void = {},
        onClose: (() -> Void)? = nil
    ) {
        if state.phase == .processing || state.phase == .saved || state.phase == .hidden {
            hideFloatingWindowOnly()
            return
        }

        companionState = state
        if state.phase == .detecting {
            pendingDetectedMeeting = detectedMeeting
            pendingStartDetected = onStartDetected
            pendingStartNewDetected = onStartNewDetected
            pendingDismissDetected = onDismissDetected
        } else {
            pendingDetectedMeeting = nil
            pendingStartDetected = nil
            pendingStartNewDetected = nil
            pendingDismissDetected = nil
        }

        let resolvedOnClose: () -> Void = onClose ?? { [weak self] in self?.close() }
        webActions = WebActions(
            startRoomMode: state.phase == .detecting ? onStartRoomMode : nil,
            togglePause: onTogglePause,
            addBookmark: onAddBookmark,
            selectMicrophone: onSelectMicrophone,
            openAudioSettings: onOpenAudioSettings
        )

        guard let appState else { return }
        if appState.hostsMeetingIndicatorInBottomPill && (state.phase != .detecting || appState.hostsDetectedMeetingInGlassCircle) {
            hideFloatingWindowOnly(clearPendingDetection: state.phase != .detecting)
            return
        }
        let mode: WebMeetingCompanionController.Mode = (state.phase == .detecting || state.phase == .error)
            ? .detect
            : (state.userOverrideExpanded == true ? .panel : .dock)
        let webOnClose: () -> Void = { [weak self] in
            guard let self else { return }
            let phase = self.companionState?.phase
            if phase == .recording || phase == .starting || self.appState?.meetingRecorderManager?.isRecording == true {
                self.setExpanded(false, userInitiated: true)
            } else {
                resolvedOnClose()
            }
        }
        webCompanion.show(
            appState: appState,
            mode: mode,
            onClose: webOnClose,
            onOpenMain: { [weak self] in
                guard let appState = self?.appState else { return }
                if let id = appState.meetingRecorderManager?.activeSession?.id
                    ?? appState.activeProcessingMeetingID
                    ?? appState.lastSavedMeetingID {
                    appState.openMeetingInWorkspace(id: id, activate: true)
                } else {
                    appState.showPrimaryWindow(selectedTab: .meetings)
                }
            },
            onUserExpandedChoice: { [weak self] expanded in
                self?.companionState?.applyUserExpandedChoice(expanded)
            }
        )
    }

    func setExpanded(_ expanded: Bool, animated: Bool = true, userInitiated: Bool = false) {
        if userInitiated {
            companionState?.applyUserExpandedChoice(expanded)
        } else {
            companionState?.isExpanded = expanded
        }
        if appState?.hostsMeetingIndicatorInBottomPill == true && (companionState?.phase != .detecting || appState?.hostsDetectedMeetingInGlassCircle == true) {
            return
        }
        let showsDetectCard = companionState?.phase == .detecting || companionState?.phase == .error
        webCompanion.setMode(expanded ? .panel : (showsDetectCard ? .detect : .dock), animated: animated)
    }

    /// Re-applies the meeting indicator style to the edge tab (hidden while
    /// the notch carries a recording meeting). The panel and detect card stay.
    func refreshEdgeTabVisibility() {
        webCompanion.refreshTabVisibility()
    }

    func repositionForDisplayChange() {
        webCompanion.repositionForDisplayChange()
    }

    func hideFloatingWindowOnly(clearPendingDetection: Bool = true) {
        if clearPendingDetection {
            pendingDetectedMeeting = nil
            pendingStartDetected = nil
            pendingStartNewDetected = nil
            pendingDismissDetected = nil
        }
        webActions = nil
        webCompanion.close()
    }

    func close() {
        hideFloatingWindowOnly()
        companionState?.hide()
    }
}
