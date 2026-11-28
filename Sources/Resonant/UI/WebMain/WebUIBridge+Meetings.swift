import AppKit
import Foundation

/// Today's meetings, the live meeting (detected, recording, writing up) and
/// its controls, for the main window and the floating companion.
extension WebUIBridge {

    // MARK: Payloads

    struct MeetingEvent: Encodable, Equatable {
        let id: String
        let title: String
        let start: String
        let end: String
        let url: String?
        let attendees: Int
    }

    struct LiveMeeting: Encodable, Equatable {
        /// detecting | starting | recording | processing | saved | error
        let phase: String
        let title: String?
        let appName: String?
        let startedAt: String?
        var status: String? = nil
        var audioHealth: String? = nil
        var error: String? = nil
        var micName: String? = nil
        var notes: String? = nil
        var processing: [Stage]? = nil
        var paused: Bool = false
        /// Recorded time so far, pauses excluded, as of this snapshot.
        var activeSeconds: Double? = nil
        /// A virtual start (now − activeSeconds) so a running clock excludes
        /// earlier pauses; frozen at activeSeconds while paused.
        var clockStartedAt: String? = nil
        /// The calendar occurrence being recorded (same id as `MeetingEvent.id`),
        /// so the UI never matches meetings by title.
        var eventId: String? = nil
        /// Detected meetings can start mic-only (Room Mode).
        var canStartRoomMode: Bool = false
        var mics: [Mic]? = nil
        /// The chosen meeting mic's uid, or nil for the system default.
        var micUid: String? = nil
        /// The physical mic UID currently capturing audio, when recording.
        var activeMicUid: String? = nil
        /// Join URL for a detected meeting, when available.
        var detectUrl: String? = nil
        /// The meeting closed: recording stops at this time unless you go
        /// back in or choose to keep recording.
        var autoStopAt: String? = nil
    }

    struct Mic: Encodable, Equatable {
        let uid: String
        let name: String
    }

    struct Stage: Encodable, Equatable {
        let title: String
        /// pending | active | complete
        let state: String
    }

    struct MeetingsToday: Encodable {
        let calendarAccess: Bool
        let events: [MeetingEvent]
        let live: LiveMeeting?
    }

    // MARK: Params

    private struct EventParams: Decodable {
        var eventId: String?
    }

    private struct SelectMicParams: Decodable {
        var uid: String?
    }

    private struct NotesParams: Decodable {
        var text: String?
        var session: String?
    }

    /// `mode` is required: a missing or null mode is a malformed request, not "close".
    private struct CompanionModeParams: Decodable {
        let mode: String
    }

    // MARK: Dispatch

    func handleMeetings(_ rpc: RPCMethod, params: [String: Any]) async throws -> any Encodable {
        if rpc == .companionMode {
            // Only the host's callback is involved; no app state needed.
            let p = try BridgeParams.decode(CompanionModeParams.self, from: params)
            onCompanionMode?(p.mode)
            return OK(ok: true)
        }
        let appState = try requireAppState()
        switch rpc {
        case .meetingsToday:
            return await meetingsToday(appState: appState)
        case .meetingsRecord:
            let p = try BridgeParams.decode(EventParams.self, from: params)
            await recordMeeting(eventId: p.eventId, appState: appState)
            return await meetingsToday(appState: appState)
        case .meetingsJoinAndRecord:
            let p = try BridgeParams.decode(EventParams.self, from: params)
            return await joinAndRecordMeeting(eventId: p.eventId, appState: appState)
        case .meetingsDismiss:
            appState.meetingScratchpadWindowController.pendingDismissDetected?()
            return await meetingsToday(appState: appState)
        case .meetingsStop:
            await appState.stopMeetingRecording()
            return await meetingsToday(appState: appState)
        case .meetingsJoin:
            let p = try BridgeParams.decode(EventParams.self, from: params)
            guard let id = p.eventId,
                  let event = await todaysEvents(appState: appState).first(where: { $0.occurrenceKey == id }),
                  let url = Self.validatedMeetingURL(event.conferencingURL)
            else { return OK(ok: false) }
            NSWorkspace.shared.open(url)
            return OK(ok: true)
        case .meetingsStartRoom:
            guard appState.meetingCompanionState.phase == .detecting,
                  let start = appState.meetingScratchpadWindowController.webActions?.startRoomMode
            else { return await meetingsToday(appState: appState) }
            start()
            return await meetingsToday(appState: appState)
        case .meetingsKeepRecording:
            appState.keepRecordingClosedMeeting()
            return await meetingsToday(appState: appState)
        case .meetingsPause:
            guard appState.meetingRecorderManager?.isRecording == true else { return await meetingsToday(appState: appState) }
            appState.meetingScratchpadWindowController.webActions?.togglePause()
            return await meetingsToday(appState: appState)
        case .meetingsBookmark:
            guard appState.meetingRecorderManager?.isRecording == true else { return OK(ok: false) }
            appState.meetingScratchpadWindowController.webActions?.addBookmark()
            return OK(ok: true)
        case .meetingsSelectMic:
            let p = try BridgeParams.decode(SelectMicParams.self, from: params)
            let uid = p.uid
            guard uid == nil || appState.audioInputDeviceManager.devices.contains(where: { $0.id == uid }) else {
                throw BridgeError(errorDescription: "That microphone isn’t connected.")
            }
            appState.meetingScratchpadWindowController.webActions?.selectMicrophone(uid)
            return await meetingsToday(appState: appState)
        case .meetingsAudioSettings:
            appState.meetingScratchpadWindowController.webActions?.openAudioSettings()
            return OK(ok: true)
        case .meetingsRecipes:
            return Self.askRecipes.map { AskRecipe(id: $0.rawValue, title: $0.title) }
        case .meetingsAsk:
            return try await handleAsk(params: params)
        case .meetingsNotes:
            let p = try BridgeParams.decode(NotesParams.self, from: params)
            guard let text = p.text,
                  let manager = appState.meetingRecorderManager,
                  manager.isRecording,
                  Self.notesWriteTargetsCurrentRecording(
                      session: p.session,
                      // The page knows the recording by whichever start time the snapshot sent.
                      startTimes: [appState.meetingCompanionState.startedAt, manager.recordingStartedAt]
                  )
            else { return OK(ok: false) }
            manager.notepad.liveNotes = text
            return OK(ok: true)
        default:
            throw BridgeError(errorDescription: "Unknown method \(rpc.rawValue)")
        }
    }

    // MARK: Helpers

    /// A notes write names the recording it was typed in (its start time). A
    /// write from an earlier recording, arriving late, is dropped. (Callers
    /// also require that something is recording.)
    static func notesWriteTargetsCurrentRecording(session: String?, startTimes: [Date?]) -> Bool {
        guard let session else { return true }
        return startTimes.compactMap { $0 }.contains { iso.string(from: $0) == session }
    }

    nonisolated static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    static func meetingEvents(from events: [MeetingCalendarEvent]) -> [MeetingEvent] {
        events.map {
            MeetingEvent(
                id: $0.occurrenceKey,
                title: $0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled meeting" : $0.title,
                start: iso.string(from: $0.startDate),
                end: iso.string(from: $0.endDate),
                url: Self.nonEmpty($0.conferencingURL),
                attendees: $0.attendeeNames.count
            )
        }
    }

    /// The recorder is the source of truth for "recording": closing the
    /// floating companion hides its panel but must not make a live recording
    /// look idle in the main window.
    static func liveMeeting(from companion: MeetingCompanionState, recorderIsRecording: Bool = false, recorderStartedAt: Date? = nil) -> LiveMeeting? {
        switch companion.phase {
        case .hidden:
            guard recorderIsRecording else { return nil }
            return LiveMeeting(
                phase: MeetingCompanionState.Phase.recording.rawValue,
                title: companion.title,
                appName: companion.detectedAppName,
                startedAt: (recorderStartedAt ?? companion.startedAt).map { iso.string(from: $0) }
            )
        default:
            return LiveMeeting(
                phase: companion.phase.rawValue,
                title: companion.title,
                appName: companion.detectedAppName,
                startedAt: companion.startedAt.map { iso.string(from: $0) }
            )
        }
    }

    static func validatedMeetingURL(_ raw: String?) -> URL? {
        guard let trimmed = nonEmpty(raw),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              ["https", "http", "zoommtg", "msteams"].contains(scheme)
        else { return nil }
        return url
    }

    /// Resolves a joinable conferencing URL strictly from the detected meeting's
    /// own browser URL or matched calendar occurrence (never guesses another call).
    static func resolveDetectedMeetingURL(
        detectedURL: String?,
        detectedEventID: String?,
        events: [MeetingCalendarEvent]
    ) -> String? {
        if let url = validatedMeetingURL(detectedURL)?.absoluteString {
            return url
        }
        if let eventID = nonEmpty(detectedEventID),
           let event = events.first(where: { $0.occurrenceKey == eventID }),
           let url = validatedMeetingURL(event.conferencingURL)?.absoluteString {
            return url
        }
        return nil
    }

    private func todaysEvents(appState: AppState, now: Date = Date()) async -> [MeetingCalendarEvent] {
        let source = appState.calendarHintSource
        guard source.authorizationStatus == .authorized else { return [] }
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? now.addingTimeInterval(86_400)
        let hidden = Set(appState.settingsManager.meetingTimelineHiddenEventIDs)
        return await source.calendarEvents(from: start, to: end)
            .filter { !hidden.contains($0.id) && $0.endDate > $0.startDate }
            .sorted { $0.startDate < $1.startDate }
    }

    private func meetingsToday(appState: AppState) async -> MeetingsToday {
        let access = appState.calendarHintSource.authorizationStatus == .authorized
        let events = await todaysEvents(appState: appState)
        let recorder = appState.meetingRecorderManager
        var live = Self.liveMeeting(
            from: appState.meetingCompanionState,
            recorderIsRecording: recorder?.isRecording ?? false,
            recorderStartedAt: recorder?.recordingStartedAt
        )
        if live != nil {
            let companion = appState.meetingCompanionState
            let manager = appState.meetingRecorderManager
            live?.status = companion.statusDetail
            live?.audioHealth = companion.audioHealthMessage
            live?.error = companion.errorMessage
            live?.micName = manager?.activeMicrophoneName
            live?.notes = manager?.notepad.liveNotes
            live?.paused = manager?.isPaused ?? false
            if let manager, manager.isRecording {
                let now = Date()
                let active = manager.effectiveRecordingElapsed(now: now)
                live?.activeSeconds = active.rounded()
                live?.clockStartedAt = Self.iso.string(from: now.addingTimeInterval(-active))
            }
            if let context = manager?.activeSession?.captureContext,
               let eventID = context.calendarEventID, let start = context.scheduledStartAt {
                live?.eventId = "\(eventID)#\(Int(start.timeIntervalSince1970))"
            }
            let actions = appState.meetingScratchpadWindowController.webActions
            live?.canStartRoomMode = companion.phase == .detecting && actions?.startRoomMode != nil
            live?.mics = appState.audioInputDeviceManager.devices.map { Mic(uid: $0.id, name: $0.name) }
            live?.micUid = appState.settingsManager.meetingUseSelectedMicrophone ? appState.settingsManager.inputDeviceUID : nil
            live?.activeMicUid = manager?.activeMicrophoneUID
            if manager?.isRecording == true, let deadline = appState.meetingAutoStopDeadline {
                live?.autoStopAt = Self.iso.string(from: deadline)
            }
            if companion.phase == .detecting {
                live?.detectUrl = Self.resolveDetectedMeetingURL(
                    detectedURL: companion.detectedURL,
                    detectedEventID: companion.detectedEventID,
                    events: events
                )
            }
            if let notepad = manager?.notepad, notepad.isProcessing {
                live?.processing = notepad.processingStages.map { stage in
                    let state: String
                    switch stage.status {
                    case .pending: state = "pending"
                    case .active: state = "active"
                    case .complete: state = "complete"
                    }
                    return Stage(title: stage.title, state: state)
                }
            }
        }
        return MeetingsToday(
            calendarAccess: access,
            events: Self.meetingEvents(from: events),
            live: live
        )
    }

    private func joinAndRecordMeeting(eventId: String?, appState: AppState) async -> MeetingsToday {
        let events = await todaysEvents(appState: appState)
        if let eventId {
            if let event = events.first(where: { $0.occurrenceKey == eventId }),
               let url = Self.validatedMeetingURL(event.conferencingURL) {
                NSWorkspace.shared.open(url)
            }
            await recordMeeting(eventId: eventId, appState: appState)
        } else {
            let companion = appState.meetingCompanionState
            if let detectUrl = Self.resolveDetectedMeetingURL(
                detectedURL: companion.detectedURL,
                detectedEventID: companion.detectedEventID,
                events: events
            ),
               let url = Self.validatedMeetingURL(detectUrl) {
                NSWorkspace.shared.open(url)
            }
            await recordMeeting(eventId: nil, appState: appState)
        }
        return await meetingsToday(appState: appState)
    }

    private func recordMeeting(eventId: String?, appState: AppState) async {
        // A detected meeting starts through the detection prompt so it keeps
        // its app, calendar hint and lifecycle tracking.
        if eventId == nil, appState.meetingCompanionState.phase == .detecting,
           let start = appState.meetingScratchpadWindowController.pendingStartDetected {
            start()
            return
        }
        if let eventId, let event = await todaysEvents(appState: appState).first(where: { $0.occurrenceKey == eventId }) {
            await appState.startMeetingRecording(
                suggestedTitle: event.title,
                captureContext: event.captureContext(origin: .manual),
                startOrigin: .calendar
            )
        } else {
            let formatter = DateFormatter()
            formatter.setLocalizedDateFormatFromTemplate("MMM d, h:mm a")
            let title = "Meeting · \(formatter.string(from: Date()))"
            await appState.startMeetingRecording(
                suggestedTitle: title,
                captureContext: .adHoc(title: title, recordingOrigin: .manual),
                startOrigin: .quickStart
            )
        }
    }
}
