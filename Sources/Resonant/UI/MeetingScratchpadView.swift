import SwiftUI

/// Entry wrapper preserving `MeetingCompanionPanelView` for `MeetingScratchpadWindowController`
/// while delegating UI rendering to focused companion components.
struct MeetingCompanionPanelView: View {
    @Bindable var state: MeetingCompanionState
    let manager: MeetingRecorderManager?
    @Bindable var notepad: MeetingNotepad
    let onStop: () -> Void
    let onExpand: () -> Void
    let onCollapse: () -> Void
    let onClose: () -> Void
    let onStartDetected: () -> Void
    var onStartRoomMode: () -> Void = {}
    let onDismissDetected: () -> Void
    var onTogglePause: () -> Void = {}
    var onAddBookmark: () -> Void = {}
    var onUpdateTitle: (String) -> Void = { _ in }
    var onSelectTemplate: (String) -> Void = { _ in }
    var onOpenSavedMeeting: () -> Void = {}
    let microphoneOptions: [AudioInputDevice]
    let selectedMicrophoneUID: String?
    let onSelectMicrophone: (String?) -> Void
    let onOpenAudioSettings: () -> Void

    var body: some View {
        Group {
            if state.phase == .detecting && !state.isExpanded {
                MeetingDetectionToastView(
                    state: state,
                    onStartOnlineCall: onStartDetected,
                    onStartRoomMode: onStartRoomMode,
                    onDismiss: onDismissDetected
                )
            } else if state.isExpanded {
                MeetingCompanionView(
                    state: state,
                    manager: manager,
                    notepad: notepad,
                    onStop: onStop,
                    onCollapse: onCollapse,
                    onClose: onClose,
                    onTogglePause: onTogglePause,
                    onAddBookmark: onAddBookmark,
                    onUpdateTitle: onUpdateTitle,
                    onSelectTemplate: onSelectTemplate,
                    onOpenSavedMeeting: onOpenSavedMeeting,
                    microphoneOptions: microphoneOptions,
                    selectedMicrophoneUID: selectedMicrophoneUID,
                    onSelectMicrophone: onSelectMicrophone,
                    onOpenAudioSettings: onOpenAudioSettings
                )
            } else {
                MeetingLiveAudioPill(
                    state: state,
                    meter: manager?.liveAudioMeter ?? MeetingLiveAudioMeter(),
                    elapsedSeconds: manager?.displayedElapsedSeconds ?? 0,
                    isPaused: manager?.isPaused ?? false,
                    onExpand: onExpand,
                    onTogglePause: onTogglePause,
                    onAddBookmark: onAddBookmark
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
