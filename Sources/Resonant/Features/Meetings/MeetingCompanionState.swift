import Foundation
import Observation

enum MeetingStartOrigin: String, Sendable, Equatable {
    case automatic
    case prompt
    case menuBar
    case notch
    case app
    case meetingsTab
    case calendar
    case quickStart
    case importedAudio
    case notesOnly
    case rebound

    var displayLabel: String {
        switch self {
        case .automatic:
            return "Auto-detected"
        case .prompt:
            return "Started from prompt"
        case .menuBar:
            return "Started from menu bar"
        case .notch:
            return "Started from notch"
        case .app:
            return "Started from app"
        case .meetingsTab:
            return "Started from Meetings"
        case .calendar:
            return "Started from calendar"
        case .quickStart:
            return "Quick start"
        case .importedAudio:
            return "Imported audio"
        case .notesOnly:
            return "Notes only"
        case .rebound:
            return "Rebound to calendar"
        }
    }

    init(recordingOrigin: MeetingRecordingOrigin, isCalendarBacked: Bool) {
        switch recordingOrigin {
        case .automatic:
            self = .automatic
        case .promptAccepted:
            self = .prompt
        case .manual:
            self = isCalendarBacked ? .calendar : .app
        case .importedAudio:
            self = .importedAudio
        case .manualNotes:
            self = .notesOnly
        case .rebound:
            self = .rebound
        }
    }
}

@MainActor
@Observable
final class MeetingCompanionState {
    enum Phase: String, Sendable, Equatable {
        case hidden
        case detecting
        case starting
        case recording
        case processing
        case error
        case saved
    }

    var phase: Phase = .hidden
    var isExpanded = false
    /// When non-nil, the user explicitly collapsed or expanded the companion
    /// panel, so automatic full-screen transitions keep their chosen state.
    var userOverrideExpanded: Bool?
    /// Tracks whether the panel was automatically collapsed because a
    /// full-screen app moved on top, so it can restore when leaving full screen.
    var autoCollapsedForFullScreen = false
    var origin: MeetingStartOrigin = .app
    var title: String?
    var subtitle: String?
    var detectedAppName: String?
    var detectedURL: String?
    var detectedEventID: String?
    var detectedContinuableMeetingID: UUID?
    var detectedContinuableMeetingTitle: String?
    var startedAt: Date?
    var statusDetail: String?
    var audioHealthMessage: String?
    var audioHealthSubtype: NotchOverlayState.ErrorSubtype? = nil
    var errorMessage: String?
    var errorSubtype: NotchOverlayState.ErrorSubtype? = nil
    var lastSavedWordCount: Int?

    var isVisible: Bool {
        phase != .hidden
    }

    func showDetected(
        _ meeting: MeetingContextDetector.DetectedMeeting,
        continuableMeetingID: UUID? = nil,
        continuableMeetingTitle: String? = nil
    ) {
        phase = .detecting
        isExpanded = false
        userOverrideExpanded = nil
        autoCollapsedForFullScreen = false
        origin = .automatic
        let cleanedContinuingTitle = continuableMeetingTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        detectedContinuableMeetingID = continuableMeetingID
        detectedContinuableMeetingTitle = cleanedContinuingTitle
        title = cleanedContinuingTitle ?? meeting.calendarHint?.title ?? meeting.app.name
        subtitle = detectionEvidence(for: meeting)
        detectedAppName = meeting.app.name
        detectedURL = meeting.browserURL?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? meeting.calendarHint?.conferencingURL?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        detectedEventID = meeting.calendarHint.map { "\($0.id)#\(Int($0.startDate.timeIntervalSince1970))" }
        startedAt = nil
        statusDetail = continuableMeetingID != nil ? "Rejoined meeting detected" : "Possible meeting detected"
        audioHealthMessage = nil
        audioHealthSubtype = nil
        errorMessage = nil
        errorSubtype = nil
        lastSavedWordCount = nil
    }

    func beginStarting(
        origin: MeetingStartOrigin,
        title: String?,
        detectedAppName: String?,
        subtitle: String?
    ) {
        phase = .starting
        userOverrideExpanded = nil
        autoCollapsedForFullScreen = false
        isExpanded = true
        self.origin = origin
        self.title = title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.subtitle = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.detectedAppName = detectedAppName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        detectedURL = nil
        detectedEventID = nil
        detectedContinuableMeetingID = nil
        detectedContinuableMeetingTitle = nil
        startedAt = Date()
        statusDetail = "Preparing local transcription"
        audioHealthMessage = nil
        audioHealthSubtype = nil
        errorMessage = nil
        errorSubtype = nil
        lastSavedWordCount = nil
    }

    func markRecording(session: MeetingSessionInfo) {
        phase = .recording
        if let userOverrideExpanded {
            isExpanded = userOverrideExpanded
        } else if autoCollapsedForFullScreen {
            isExpanded = false
        } else {
            isExpanded = true
        }
        title = session.suggestedTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? session.captureContext?.effectiveTitle
            ?? session.detectedApp.map { "Meeting - \($0.name)" }
            ?? title
        subtitle = origin.displayLabel
        detectedAppName = session.detectedApp?.name ?? detectedAppName
        detectedURL = nil
        detectedEventID = nil
        detectedContinuableMeetingID = nil
        detectedContinuableMeetingTitle = nil
        startedAt = session.startedAt
        statusDetail = "Recording locally"
        errorMessage = nil
        errorSubtype = nil
    }

    func markProcessing(title: String?) {
        phase = .processing
        if let userOverrideExpanded {
            isExpanded = userOverrideExpanded
        } else if autoCollapsedForFullScreen {
            isExpanded = false
        } else {
            isExpanded = true
        }
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            self.title = title
        }
        detectedURL = nil
        detectedEventID = nil
        detectedContinuableMeetingID = nil
        detectedContinuableMeetingTitle = nil
        statusDetail = "Wrapping up meeting"
        audioHealthMessage = nil
        audioHealthSubtype = nil
        errorMessage = nil
        errorSubtype = nil
    }

    func markSaved(wordCount: Int) {
        phase = .saved
        isExpanded = false
        userOverrideExpanded = nil
        autoCollapsedForFullScreen = false
        detectedURL = nil
        detectedEventID = nil
        detectedContinuableMeetingID = nil
        detectedContinuableMeetingTitle = nil
        statusDetail = "Meeting saved"
        lastSavedWordCount = wordCount
        audioHealthMessage = nil
        audioHealthSubtype = nil
        errorMessage = nil
        errorSubtype = nil
    }

    func markError(_ message: String, subtype: NotchOverlayState.ErrorSubtype? = nil) {
        phase = .error
        if let userOverrideExpanded {
            isExpanded = userOverrideExpanded
        } else if autoCollapsedForFullScreen {
            isExpanded = false
        } else {
            isExpanded = true
        }
        detectedURL = nil
        detectedEventID = nil
        detectedContinuableMeetingID = nil
        detectedContinuableMeetingTitle = nil
        statusDetail = "Meeting could not start"
        errorMessage = message.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? "Something went wrong."
        errorSubtype = subtype
        audioHealthMessage = nil
        audioHealthSubtype = nil
    }

    func updateAudioHealth(_ message: String?, subtype: NotchOverlayState.ErrorSubtype? = nil) {
        let cleaned = message?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        audioHealthMessage = cleaned
        audioHealthSubtype = cleaned == nil ? nil : subtype
    }

    func applyUserExpandedChoice(_ expanded: Bool) {
        userOverrideExpanded = expanded
        autoCollapsedForFullScreen = false
        isExpanded = expanded
    }

    /// Automatically collapses the side panel to the edge pill when a full-screen
    /// app is on top, and restores it when returning to a non-full-screen space,
    /// unless the user explicitly clicked to collapse or expand it.
    /// Returns `true` when `isExpanded` changed.
    @discardableResult
    func applyFullScreenState(_ isFullScreenAppOnTop: Bool) -> Bool {
        guard userOverrideExpanded == nil else { return false }
        guard phase == .starting || phase == .recording || phase == .processing || phase == .error else {
            return false
        }

        if isFullScreenAppOnTop {
            guard isExpanded else { return false }
            autoCollapsedForFullScreen = true
            isExpanded = false
            return true
        } else {
            guard autoCollapsedForFullScreen, !isExpanded else { return false }
            autoCollapsedForFullScreen = false
            isExpanded = true
            return true
        }
    }

    func hide() {
        phase = .hidden
        isExpanded = false
        userOverrideExpanded = nil
        autoCollapsedForFullScreen = false
        detectedURL = nil
        detectedEventID = nil
        detectedContinuableMeetingID = nil
        detectedContinuableMeetingTitle = nil
        statusDetail = nil
        audioHealthMessage = nil
        audioHealthSubtype = nil
        errorMessage = nil
        errorSubtype = nil
        lastSavedWordCount = nil
    }

    private func detectionEvidence(for meeting: MeetingContextDetector.DetectedMeeting) -> String {
        var parts: [String] = []
        if meeting.calendarHint != nil {
            parts.append("calendar match")
        }
        if meeting.browserURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            parts.append("meeting link")
        }
        if meeting.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            parts.append("active window")
        }
        if parts.isEmpty {
            parts.append(meeting.app.name)
        }
        return parts.joined(separator: " - ")
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
