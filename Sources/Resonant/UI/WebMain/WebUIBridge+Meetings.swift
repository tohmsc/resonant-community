import AppKit
import Foundation

/// Today's meetings, the live meeting (detected, recording, writing up) and
/// its controls, for the main window and the floating companion.
extension WebUIBridge {

    nonisolated static func parseFallbackCalendarOccurrence(_ rawEventId: String) -> (baseID: String, startDate: Date)? {
        let trimmed = rawEventId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("#") {
            let parts = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let baseID = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !baseID.isEmpty else { return nil }
            let tsString = String(parts[1])
            guard let ts = Int64(tsString), ts >= 0, ts <= 4_102_444_800 else { return nil }
            return (baseID: baseID, startDate: Date(timeIntervalSince1970: TimeInterval(ts)))
        }
        return (baseID: trimmed, startDate: .distantPast)
    }

    @MainActor
    static func fallbackCalendarMeeting(forOccurrenceKey eventId: String) -> MeetingContextDetector.DetectedMeeting? {
        guard let parsed = parseFallbackCalendarOccurrence(eventId) else {
            return nil
        }
        let endDate = (parsed.startDate == .distantPast ? Date() : parsed.startDate).addingTimeInterval(3_600)
        let fallbackHint = MeetingCalendarHint(
            id: parsed.baseID,
            title: "Scheduled meeting",
            startDate: parsed.startDate,
            endDate: endDate,
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: nil,
            calendarName: nil,
            searchableText: ""
        )
        return MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(
                bundleID: MeetingContextDetector.calendarOnlyBundleID,
                name: "Scheduled meeting"
            ),
            windowTitle: fallbackHint.title,
            browserURL: nil,
            calendarHint: fallbackHint,
            autoStartEligible: false
        )
    }

    @MainActor
    static func calendarMeeting(from event: MeetingCalendarEvent) -> MeetingContextDetector.DetectedMeeting {
        MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(
                bundleID: MeetingContextDetector.calendarOnlyBundleID,
                name: "Scheduled meeting"
            ),
            windowTitle: event.title,
            browserURL: event.conferencingURL,
            calendarHint: event.hint,
            autoStartEligible: false
        )
    }

    @MainActor
    static func dismissCalendarOccurrence(
        _ eventId: String,
        loadEvents: @MainActor () async -> [MeetingCalendarEvent],
        applyDismissal: @MainActor (MeetingContextDetector.DetectedMeeting, String, Bool) -> Void
    ) async {
        // Record occurrence-based dismissal and cancel matching auto-start synchronously
        // before suspending on EventKit lookup, then enrich with URL/endDate afterward.
        let dismissedSynchronously: Bool
        if let immediate = fallbackCalendarMeeting(forOccurrenceKey: eventId) {
            applyDismissal(immediate, eventId, true)
            dismissedSynchronously = true
        } else {
            dismissedSynchronously = false
        }
        if let event = await loadEvents().first(where: { $0.occurrenceKey == eventId }) {
            applyDismissal(calendarMeeting(from: event), eventId, !dismissedSynchronously)
        }
    }

    // MARK: Payloads

    struct MeetingEvent: Encodable, Equatable {
        let id: String
        let title: String
        let start: String
        let end: String
        let url: String?
        let attendees: Int
        var recordedMeetingId: String? = nil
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
        /// While recording: true when the call's system audio is captured
        /// alongside the mic, false for mic-only (Room Mode).
        var systemAudio: Bool? = nil
        var notes: String? = nil
        var processing: [Stage]? = nil
        var paused: Bool = false
        /// Recorded time so far, pauses excluded, as of this snapshot.
        var activeSeconds: Double? = nil
        /// A virtual start (now − activeSeconds) so a running clock excludes
        /// earlier pauses; frozen at activeSeconds while paused.
        var clockStartedAt: String? = nil
        /// The saved/active meeting entry id for this session when recording or starting.
        var meetingId: String? = nil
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
        /// Matching earlier meeting when resuming/rejoining a detected call.
        var continuingMeetingId: String? = nil
        var continuingMeetingTitle: String? = nil
        /// The meeting closed: recording stops at this time unless you go
        /// back in or choose to keep recording.
        var autoStopAt: String? = nil
        var autoStopReason: String? = nil
        /// Companion saved-state filing summary & triage prompt.
        var savedMeetingId: String? = nil
        var savedFolderId: String? = nil
        var savedFolderName: String? = nil
        var savedFiledReason: String? = nil
        var savedSuggestions: [OrganizationSuggester.Suggestion]? = nil
        var savedFolders: [FolderSummary]? = nil
        var savedFilingDismissed: Bool? = nil
        var savedCompanyId: String? = nil
        var savedCompanyName: String? = nil
        var savedCompanyDomain: String? = nil
        var savedRuleCompanyHasOffer: Bool = false
        var aiEngineId: String? = nil
        var aiEngineLabel: String? = nil
        var screenContextEnabled: Bool = false
        var screenShareActive: Bool = false
        var screenCapturePaused: Bool = false
        var screenSharePresenter: String? = nil
        var screenSceneCount: Int = 0
        var latestScreenScene: LiveScreenScenePreview? = nil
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

    struct ContinuableMeeting: Encodable, Equatable {
        let id: String
        let title: String
        let endedAt: String
        let interrupted: Bool
    }

    struct MeetingsToday: Encodable {
        let calendarAccess: Bool
        let events: [MeetingEvent]
        let live: LiveMeeting?
        var recentContinuable: ContinuableMeeting? = nil
    }

    // MARK: Params

    private struct EventParams: Decodable {
        var eventId: String?
        var forceNew: Bool?
    }

    private struct ContinueParams: Decodable {
        let meetingId: String
    }

    private struct SetEventHiddenParams: Decodable {
        let eventId: String
        let hidden: Bool
    }

    private struct SelectMicParams: Decodable {
        var uid: String?
    }

    private struct NotesParams: Decodable {
        var text: String?
        var session: String?
    }

    private struct CaptureScreenParams: Decodable {
        var label: String?
    }

    private struct CaptureScreenResult: Encodable, Equatable {
        let ok: Bool
        let scene: MeetingScreenScene?
        let error: String?
    }

    private struct ScreenImageParams: Decodable {
        let meetingId: String
        let sceneId: String
    }

    private struct ScreenImageResult: Encodable, Equatable {
        let dataUrl: String?
    }

    private struct ScreenPermissionResult: Encodable, Equatable {
        let authorized: Bool
    }

    private struct SetScreenCapturePausedParams: Decodable {
        let paused: Bool
    }

    private struct SetScreenCapturePausedResult: Encodable, Equatable {
        let ok: Bool
        let paused: Bool
    }

    /// `mode` is required: a missing or null mode is a malformed request, not "close".
    private struct CompanionModeParams: Decodable {
        let mode: String
    }

    private struct FileSavedParams: Decodable {
        var meetingId: String?
        var folderId: String?
        var newFolderName: String?
        var dismiss: Bool?
        var createRuleCompanyId: String?
    }

    private struct SaveAskRecipeParams: Decodable {
        var id: String?
        var title: String
        var prompt: String
    }

    private struct DeleteAskRecipeParams: Decodable {
        var id: String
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
            await recordMeeting(eventId: p.eventId, forceNew: p.forceNew == true, appState: appState)
            return await meetingsToday(appState: appState)
        case .meetingsJoinAndRecord:
            let p = try BridgeParams.decode(EventParams.self, from: params)
            return await joinAndRecordMeeting(eventId: p.eventId, forceNew: p.forceNew == true, appState: appState)
        case .meetingsContinue:
            let p = try BridgeParams.decode(ContinueParams.self, from: params, errorDescription: "meetings.continue needs a valid meetingId")
            guard let meetingID = UUID(uuidString: p.meetingId.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw BridgeError(errorDescription: "Invalid meeting id")
            }
            let matchingDetected: MeetingContextDetector.DetectedMeeting? = (
                appState.meetingCompanionState.phase == .detecting
                    && appState.meetingCompanionState.detectedContinuableMeetingID == meetingID
            )
                ? (appState.meetingScratchpadWindowController.pendingDetectedMeeting ?? appState.currentDetectedMeeting)
                : nil
            let started = await appState.continueMeetingRecording(
                meetingID: meetingID,
                detectedApp: matchingDetected?.app,
                lifecycleMeeting: matchingDetected,
                startOrigin: matchingDetected != nil ? .prompt : .app
            )
            if !started, appState.meetingRecorderManager?.isRecording != true {
                throw BridgeError(errorDescription: "Could not continue this meeting recording.")
            }
            return await meetingsToday(appState: appState)
        case .meetingsDismiss:
            let p = try BridgeParams.decode(EventParams.self, from: params)
            let trimmedEventId = p.eventId?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let eventId = trimmedEventId, !eventId.isEmpty {
                await Self.dismissCalendarOccurrence(
                    eventId,
                    loadEvents: { await self.todaysEvents(appState: appState) },
                    applyDismissal: { meeting, key, recordAnalytics in
                        appState.dismissCalendarMeetingPrompt(
                            meeting,
                            occurrenceKey: key,
                            recordAnalytics: recordAnalytics
                        )
                    }
                )
            } else if let dismissDetected = appState.meetingScratchpadWindowController.pendingDismissDetected {
                dismissDetected()
            } else {
                appState.dismissMeetingErrorOrPrompt()
            }
            return await meetingsToday(appState: appState)
        case .meetingsSetEventHidden:
            let p = try BridgeParams.decode(
                SetEventHiddenParams.self,
                from: params,
                errorDescription: "meetings.setEventHidden needs eventId and hidden"
            )
            try Self.applyCalendarEventHidden(
                eventID: p.eventId,
                hidden: p.hidden,
                to: appState.settingsManager,
                activeEventID: Self.activeLiveCalendarEventID(for: appState)
            )
            appState.syncMeetingCalendarPromptSchedule()
            push("meeting.changed", payload: nil)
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
            if appState.meetingCompanionState.phase == .error {
                await appState.retryLastFailedMeeting()
            } else {
                appState.keepRecordingClosedMeeting()
            }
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
            if let openSettings = appState.meetingScratchpadWindowController.webActions?.openAudioSettings {
                openSettings()
            } else {
                appState.showPrimaryWindow(selectedTab: .meetingSettings)
            }
            return OK(ok: true)
        case .meetingsRecipes:
            return Self.askRecipeDTOs(from: appState.meetingAskTemplateStore)
        case .meetingsSaveRecipe:
            let p = try BridgeParams.decode(SaveAskRecipeParams.self, from: params, errorDescription: "meetings.saveRecipe needs title and prompt")
            let trimmedTitle = p.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedPrompt = p.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTitle.isEmpty, !trimmedPrompt.isEmpty else {
                throw BridgeError(errorDescription: "Enter both a template title and prompt.")
            }
            let store = appState.meetingAskTemplateStore
            if let id = Self.nonEmpty(p.id),
               var existing = store.customTemplates.first(where: { $0.id == id }) {
                existing.title = trimmedTitle
                existing.prompt = trimmedPrompt
                store.updateCustomTemplate(existing)
            } else {
                store.addTemplate(title: trimmedTitle, prompt: trimmedPrompt)
            }
            push("meeting.changed", payload: nil)
            return Self.askRecipeDTOs(from: store)
        case .meetingsDeleteRecipe:
            let p = try BridgeParams.decode(DeleteAskRecipeParams.self, from: params, errorDescription: "meetings.deleteRecipe needs id")
            appState.meetingAskTemplateStore.deleteCustomTemplate(id: p.id)
            push("meeting.changed", payload: nil)
            return Self.askRecipeDTOs(from: appState.meetingAskTemplateStore)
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
            if let activeSession = manager.activeSession {
                let outcome = await appState.persistActiveSessionLiveNotes(text, for: activeSession)
                guard outcome != .blocked else { return OK(ok: false) }
                guard manager.isRecording, manager.activeSession?.id == activeSession.id else {
                    return OK(ok: false)
                }
            }
            manager.notepad.liveNotes = text
            push("meeting.changed", payload: nil)
            return OK(ok: true)
        case .meetingsFileSaved:
            let p = try BridgeParams.decode(FileSavedParams.self, from: params)
            guard let meetingID = Self.nonEmpty(p.meetingId) ?? appState.lastSavedMeetingID?.uuidString else {
                return await meetingsToday(appState: appState)
            }
            try Self.applyFileSaved(
                meetingID: meetingID,
                folderID: p.folderId,
                newFolderName: p.newFolderName,
                dismiss: p.dismiss == true,
                createRuleCompanyId: p.createRuleCompanyId,
                folders: appState.meetingFolderStore,
                assigner: DataStoreMeetingFolderAssigner(appState: appState),
                orgStore: OrganizationStore.shared,
                ledger: MeetingAutoFileLedger.shared
            )
            NotificationCenter.default.post(name: .organizationChanged, object: nil)
            push("meeting.changed", payload: nil)
            return await meetingsToday(appState: appState)
        case .memoRecord:
            await appState.startHandsFreeMemoFromUI()
            return recordingState(of: appState)
        case .memoStop:
            if (appState.isRecording || appState.isStartingRecording) && appState.currentMode == .memo {
                await appState.endMemo()
            }
            return recordingState(of: appState)
        case .meetingsCaptureScreenNow:
            let p = try BridgeParams.decode(CaptureScreenParams.self, from: params)
            guard let manager = appState.meetingRecorderManager else {
                return CaptureScreenResult(ok: false, scene: nil, error: "Meeting recorder unavailable.")
            }
            let outcome = await manager.captureScreenNow(label: p.label)
            if outcome.ok {
                push("meeting.changed", payload: nil)
            }
            return CaptureScreenResult(ok: outcome.ok, scene: outcome.scene, error: outcome.error)
        case .meetingsScreenImage:
            let p = try BridgeParams.decode(
                ScreenImageParams.self,
                from: params,
                errorDescription: "meetings.screenImage needs meetingId and sceneId"
            )
            let dataUrl = MeetingScreenThumbnailStore.readDataURL(
                meetingID: p.meetingId,
                sceneID: p.sceneId,
                appSupportRoot: appState.archiveWriter.appSupportRoot
            )
            return ScreenImageResult(dataUrl: dataUrl)
        case .meetingsRequestScreenPermission:
            let authorized = MeetingScreenContextObserver.isAuthorized
                || MeetingScreenContextObserver.requestPermission()
            return ScreenPermissionResult(authorized: authorized)
        case .meetingsSetScreenCapturePaused:
            let p = try BridgeParams.decode(SetScreenCapturePausedParams.self, from: params)
            if let manager = appState.meetingRecorderManager {
                manager.setScreenCaptureUserPaused(p.paused)
                push("meeting.changed", payload: nil)
                return SetScreenCapturePausedResult(ok: true, paused: p.paused)
            }
            return SetScreenCapturePausedResult(ok: false, paused: false)
        default:
            throw BridgeError(errorDescription: "Unknown method \(rpc.rawValue)")
        }
    }

    // MARK: Helpers

    /// Atomically applies a companion `meetings.fileSaved` request (dismiss,
    /// new-project creation, existing-project filing, suggestion dismissal, and
    /// optional company auto-file rule), rolling back partial mutations on error.
    static func applyFileSaved(
        meetingID: String,
        folderID: String?,
        newFolderName: String?,
        dismiss: Bool,
        createRuleCompanyId: String?,
        folders: MeetingFolderStore,
        assigner: MeetingFolderAssigning,
        orgStore: OrganizationStore,
        ledger: MeetingAutoFileLedger
    ) throws {
        if dismiss {
            try orgStore.dismissFilingSuggestion(meetingId: meetingID)
            return
        }
        let companyID = Self.nonEmpty(createRuleCompanyId)

        func commitManualFiling(targetFolderID: String, previousFolders: [MeetingFolder]?) throws {
            try ledger.reloadIfLoadFailed()
            try orgStore.reloadIfLoadFailed()
            let previousLedger = ledger.handled
            let previousOrgState = orgStore.state
            var ledgerMutated = false
            var orgStoreMutated = false
            do {
                try ledger.markHandledOrThrow([meetingID])
                ledgerMutated = true
                try orgStore.recordManualFiling(
                    meetingId: meetingID,
                    dismissSuggestion: true,
                    ruleCompanyId: companyID,
                    ruleFolderId: targetFolderID,
                    notify: false
                )
                orgStoreMutated = true
                try assigner.assign(folderID: targetFolderID, toMeeting: meetingID)
            } catch {
                var steps: [(String, () throws -> Void)] = []
                if orgStoreMutated {
                    steps.append(("organization state", { try orgStore.restoreState(previousOrgState) }))
                }
                if ledgerMutated {
                    steps.append(("auto-file ledger", { try ledger.restoreHandled(previousLedger) }))
                }
                if let previousFolders {
                    steps.append(("meeting folders", { try folders.restoreFolders(previousFolders) }))
                }
                try Self.rollbackOrThrow(steps, originalError: error)
            }
        }

        if let rawNewName = Self.nonEmpty(newFolderName) {
            try folders.reloadIfLoadFailed()
            try ledger.reloadIfLoadFailed()
            try orgStore.reloadIfLoadFailed()
            let name = rawNewName.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !name.isEmpty else { throw OrganizationError.emptyName }
            if let clash = folders.folders.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                throw OrganizationError.duplicateName(clash.name)
            }
            _ = try assigner.folderID(forMeeting: meetingID)
            let previousFolders = folders.folders
            let folder = try folders.addFolderOrThrow(
                id: nil,
                name: name,
                origin: "user",
                iconName: "folder.fill",
                colorHex: "#5E6AD2"
            )
            try commitManualFiling(targetFolderID: folder.id, previousFolders: previousFolders)
        } else if let fid = Self.nonEmpty(folderID) {
            try folders.reloadIfLoadFailed()
            try ledger.reloadIfLoadFailed()
            try orgStore.reloadIfLoadFailed()
            guard let folder = folders.folder(for: fid) else { throw OrganizationError.unknownFolder }
            _ = try assigner.folderID(forMeeting: meetingID)
            try commitManualFiling(targetFolderID: folder.id, previousFolders: nil)
        } else if let cid = companyID {
            do {
                if let existingFolderID = try assigner.folderID(forMeeting: meetingID) {
                    try orgStore.setEntityRule(kind: .company, value: cid, folderId: existingFolderID)
                }
            } catch OrganizationError.notAMeeting {
                // Ignore if the saved meeting was deleted before rule creation.
            }
        }
    }

    /// A notes write names the recording it was typed in (its start time). A
    /// write from an earlier recording, arriving late, is dropped. (Callers
    /// also require that something is recording.)
    static func notesWriteTargetsCurrentRecording(session: String?, startTimes: [Date?]) -> Bool {
        guard let session else { return true }
        return startTimes.compactMap { $0 }.contains { iso.string(from: $0) == session }
    }

    private static func askRecipeDTOs(from store: MeetingAskTemplateStore) -> [AskRecipe] {
        store.allTemplates.map {
            AskRecipe(id: $0.id, title: $0.title, prompt: $0.prompt, isBuiltIn: $0.isBuiltIn)
        }
    }

    nonisolated static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    static func meetingEvents(
        from events: [MeetingCalendarEvent],
        candidates: [MeetingContinuationMatcher.Candidate] = []
    ) -> [MeetingEvent] {
        events.map {
            MeetingEvent(
                id: $0.occurrenceKey,
                title: $0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled meeting" : $0.title,
                start: iso.string(from: $0.startDate),
                end: iso.string(from: $0.endDate),
                url: Self.nonEmpty($0.conferencingURL),
                attendees: $0.attendeeNames.count,
                recordedMeetingId: MeetingContinuationMatcher.recordedMeetingID(for: $0, in: candidates)?.uuidString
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

    static func activeLiveCalendarEventID(for appState: AppState) -> String? {
        if let key = appState.meetingRecorderManager?.activeSession?.captureContext?.calendarOccurrenceKey {
            return key
        }
        switch appState.meetingCompanionState.phase {
        case .starting:
            return appState.activeStartingCalendarOccurrenceKey
        case .processing:
            return appState.activeProcessingCalendarOccurrenceKey
        default:
            return nil
        }
    }

    static func activeLiveMeetingID(
        activeSessionID: UUID?,
        processingMeetingID: UUID?,
        lastSavedMeetingID: UUID?,
        companionPhase: MeetingCompanionState.Phase
    ) -> UUID? {
        if let activeSessionID {
            return activeSessionID
        }
        switch companionPhase {
        case .processing:
            return processingMeetingID
        case .saved:
            return lastSavedMeetingID
        default:
            return nil
        }
    }

    static func activeLiveMeetingID(for appState: AppState) -> UUID? {
        activeLiveMeetingID(
            activeSessionID: appState.meetingRecorderManager?.activeSession?.id,
            processingMeetingID: appState.activeProcessingMeetingID,
            lastSavedMeetingID: appState.lastSavedMeetingID,
            companionPhase: appState.meetingCompanionState.phase
        )
    }

    static func isMatchingCalendarEvent(_ eventID: String, activeEventID: String?) -> Bool {
        guard let activeEventID, !activeEventID.isEmpty else { return false }
        return eventID == activeEventID
            || activeEventID.hasPrefix("\(eventID)#")
            || eventID.hasPrefix("\(activeEventID)#")
    }

    static func applyCalendarEventHidden(
        eventID: String,
        hidden: Bool,
        to settings: SettingsManager,
        now: Date = Date(),
        activeEventID: String? = nil
    ) throws {
        let trimmed = eventID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BridgeError(errorDescription: "meetings.setEventHidden needs an eventId")
        }
        if hidden, isMatchingCalendarEvent(trimmed, activeEventID: activeEventID) {
            throw BridgeError(
                errorDescription: "Cannot remove an actively recording or saving calendar meeting from Today"
            )
        }
        let cutoff = Int(now.timeIntervalSince1970) - 30 * 86_400
        var next = Set(
            settings.meetingTimelineHiddenEventIDs.filter { entry in
                if entry == trimmed { return true }
                guard let hashIndex = entry.lastIndex(of: "#"),
                      let epoch = Int(entry[entry.index(after: hashIndex)...])
                else {
                    return true
                }
                return epoch >= cutoff
            }
        )
        if hidden {
            next.insert(trimmed)
        } else {
            next.remove(trimmed)
        }
        settings.meetingTimelineHiddenEventIDs = Array(next).sorted()
    }

    private func todaysEvents(appState: AppState, now: Date = Date()) async -> [MeetingCalendarEvent] {
        let source = appState.calendarHintSource
        guard source.authorizationStatus == .authorized else { return [] }
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? now.addingTimeInterval(86_400)
        let hidden = Set(appState.settingsManager.meetingTimelineHiddenEventIDs)
        return await source.calendarEvents(from: start, to: end)
            .filter { !$0.isHidden(in: hidden) && $0.endDate > $0.startDate }
            .sorted { $0.startDate < $1.startDate }
    }

    private func meetingsToday(appState: AppState) async -> MeetingsToday {
        let access = appState.calendarHintSource.authorizationStatus == .authorized
        let initialRecorder = appState.meetingRecorderManager
        let initiallyLive = Self.liveMeeting(
            from: appState.meetingCompanionState,
            recorderIsRecording: initialRecorder?.isRecording ?? false,
            recorderStartedAt: initialRecorder?.recordingStartedAt
        ) != nil
        async let eventsTask = todaysEvents(appState: appState)
        async let candidatesTask = appState.recentMeetingContinuationCandidates()
        async let capabilitiesTask: AICapabilities? = initiallyLive
            ? await AIEngineService.probeCapabilities(settings: appState.settingsManager, allowCache: true)
            : nil
        let events = await eventsTask
        let candidates = await candidatesTask
        let recorder = appState.meetingRecorderManager
        var live = Self.liveMeeting(
            from: appState.meetingCompanionState,
            recorderIsRecording: (recorder?.isRecording == true) && !appState.isCancellingMeetingStart,
            recorderStartedAt: recorder?.recordingStartedAt
        )
        if live != nil {
            let companion = appState.meetingCompanionState
            let manager = appState.meetingRecorderManager
            let capabilities: AICapabilities
            if let preloaded = await capabilitiesTask {
                capabilities = preloaded
            } else {
                capabilities = await AIEngineService.probeCapabilities(settings: appState.settingsManager, allowCache: true)
            }
            let resolvedAI = AIEngineResolver.resolve(
                mode: appState.settingsManager.aiProcessingModeEnum,
                task: .meetingNotes,
                capabilities: capabilities
            )
            live?.aiEngineId = resolvedAI.engineId
            live?.aiEngineLabel = resolvedAI.label
            live?.meetingId = Self.activeLiveMeetingID(for: appState)?.uuidString
            live?.status = companion.statusDetail
            live?.audioHealth = companion.audioHealthMessage
            live?.error = companion.errorMessage
            live?.micName = manager?.activeMicrophoneName
            live?.screenContextEnabled = appState.settingsManager.meetingScreenContextEnabled
            live?.screenShareActive = manager?.screenShareActive ?? false
            live?.screenCapturePaused = manager?.screenCaptureUserPaused ?? false
            live?.screenSharePresenter = manager?.screenSharePresenter
            live?.screenSceneCount = manager?.liveScreenScenes.count ?? 0
            live?.latestScreenScene = manager?.liveScreenScenes.last?.toLivePreview()
            if let manager, manager.isRecording {
                live?.systemAudio = manager.captureMode == .onlineCall
            }
            live?.notes = manager?.notepad.liveNotes
            live?.paused = manager?.isPaused ?? false
            if let manager, manager.isRecording {
                let now = Date()
                let active = manager.effectiveRecordingElapsed(now: now)
                live?.activeSeconds = active.rounded()
                live?.clockStartedAt = Self.iso.string(from: now.addingTimeInterval(-active))
            }
            if let resolvedEventID = Self.activeLiveCalendarEventID(for: appState) {
                live?.eventId = resolvedEventID
            }
            let actions = appState.meetingScratchpadWindowController.webActions
            live?.canStartRoomMode = companion.phase == .detecting && actions?.startRoomMode != nil
            live?.mics = appState.audioInputDeviceManager.devices.map { Mic(uid: $0.id, name: $0.name) }
            live?.micUid = appState.settingsManager.meetingUseSelectedMicrophone ? appState.settingsManager.inputDeviceUID : nil
            live?.activeMicUid = manager?.activeMicrophoneUID
            if manager?.isRecording == true, let deadline = appState.meetingAutoStopDeadline {
                live?.autoStopAt = Self.iso.string(from: deadline)
                live?.autoStopReason = appState.meetingAutoStopReason?.rawValue
            }
            if companion.phase == .detecting {
                live?.detectUrl = Self.resolveDetectedMeetingURL(
                    detectedURL: companion.detectedURL,
                    detectedEventID: companion.detectedEventID,
                    events: events
                )
                live?.continuingMeetingId = companion.detectedContinuableMeetingID?.uuidString
                live?.continuingMeetingTitle = companion.detectedContinuableMeetingTitle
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
            if companion.phase == .saved,
               let savedID = appState.lastSavedMeetingID,
               let entry = appState.dataStore.meetingEntry(id: savedID) {
                let orgStore = OrganizationStore.shared
                let foldersReady = (try? appState.meetingFolderStore.reloadIfLoadFailed()) != nil
                let orgReady = (try? orgStore.reloadIfLoadFailed()) != nil
                let folders = appState.meetingFolderStore.folders
                let folderByID = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let detectedSelf = await appState.calendarHintSource.currentUserEmails()
                let selfEmails = orgStore.effectiveSelfEmails(userEmail: appState.settingsManager.userEmail, detectedEmails: detectedSelf)
                let feedMeetings = Self.items(from: appState.feedManager.items.filter { $0.kind == .meeting })
                let own = orgStore.effectiveOwnDomains(selfEmails: selfEmails, meetings: feedMeetings.map(\.people))
                let companyByEmail = Self.resolvedCompanyByEmail(in: feedMeetings, selfEmails: selfEmails, ownDomains: own, orgStore: orgStore)
                let people = MeetingPerson.pair(names: entry.attendeeNames, emails: entry.attendeeEmails)
                    .filter { !orgStore.isSelf($0, selfEmails: selfEmails) }
                let resolvedCompanies = people.compactMap { p -> OrganizationStore.ResolvedCompany? in
                    if let email = OrganizationStore.normalizeEmail(p.email), let co = companyByEmail[email] { return co }
                    return orgStore.company(for: p, selfEmails: selfEmails, ownDomains: own)
                }
                let uniqueCompanyIDs = Array(Set(resolvedCompanies.map(\.id)))
                let primaryCompany = uniqueCompanyIDs.count == 1 ? resolvedCompanies.first : nil

                live?.savedMeetingId = entry.id.uuidString
                live?.savedFilingDismissed = orgReady && orgStore.state.dismissedFilingSuggestions.contains(entry.id.uuidString)
                live?.savedFolders = folders.map { f in
                    FolderSummary(id: f.id, name: f.name, count: 0, builtIn: f.isBuiltIn, origin: f.origin, emoji: f.emoji)
                }
                if let fid = entry.folderID, let folder = folderByID[fid] {
                    live?.savedFolderId = folder.id
                    live?.savedFolderName = folder.name
                    live?.savedFiledReason = orgReady ? orgStore.state.filedByRuleMeetings[entry.id.uuidString] : nil
                } else if orgReady && foldersReady {
                    let peopleByItem = Dictionary(feedMeetings.map { ($0.id, $0.people) }, uniquingKeysWith: { first, _ in first })
                    var itemIDsByFolderID: [String: [String]] = [:]
                    for meeting in feedMeetings {
                        for folderID in meeting.folderIds {
                            itemIDsByFolderID[folderID, default: []].append(meeting.id)
                        }
                    }
                    let members = folders.enumerated().map { offset, folder in
                        OrganizationSuggester.FolderMembers(
                            id: folder.id, name: folder.name, order: offset,
                            itemIDs: itemIDsByFolderID[folder.id] ?? [],
                            origin: folder.origin
                        )
                    }
                    live?.savedSuggestions = OrganizationSuggester.suggestions(
                        forItem: entry.id.uuidString,
                        title: entry.displayTitle,
                        people: people,
                        folders: members,
                        peopleByItem: peopleByItem,
                        ownDomains: own,
                        companyByEmail: companyByEmail,
                        excludedCompanyEmails: orgStore.excludedEmails(),
                        selfEmails: selfEmails,
                        templates: MeetingFolder.projectTemplates,
                        dismissedItemIDs: Set(orgStore.state.dismissedFilingSuggestions),
                        limit: 2
                    )
                }
                if let primaryCompany {
                    live?.savedCompanyId = primaryCompany.id
                    live?.savedCompanyName = primaryCompany.name
                    live?.savedCompanyDomain = primaryCompany.primaryDomain
                    let hasRule = orgStore.state.rules.contains { $0.kind == .company && $0.value.caseInsensitiveCompare(primaryCompany.id) == .orderedSame }
                    live?.savedRuleCompanyHasOffer = orgReady && !hasRule && !orgStore.state.dismissedRuleOffers.contains(primaryCompany.id)
                }
            }
        }
        let recentContinuable: ContinuableMeeting?
        if recorder?.isRecording != true && appState.meetingCompanionState.phase != .processing {
            let interruptedID = appState.validatedInterruptedMeetingID()
            recentContinuable = MeetingContinuationMatcher.mostRecentContinuable(
                in: candidates,
                interruptedMeetingID: interruptedID
            ).map { match in
                ContinuableMeeting(
                    id: match.entryID.uuidString,
                    title: match.title,
                    endedAt: Self.iso.string(from: match.endedAt),
                    interrupted: match.isInterrupted
                )
            }
        } else {
            recentContinuable = nil
        }
        return MeetingsToday(
            calendarAccess: access,
            events: Self.meetingEvents(from: events, candidates: candidates),
            live: live,
            recentContinuable: recentContinuable
        )
    }

    private func joinAndRecordMeeting(
        eventId: String?,
        forceNew: Bool = false,
        appState: AppState
    ) async -> MeetingsToday {
        let events = await todaysEvents(appState: appState)
        if let eventId {
            if let event = events.first(where: { $0.occurrenceKey == eventId }),
               let url = Self.validatedMeetingURL(event.conferencingURL) {
                NSWorkspace.shared.open(url)
            }
            await recordMeeting(eventId: eventId, forceNew: forceNew, appState: appState)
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
            await recordMeeting(eventId: nil, forceNew: forceNew, appState: appState)
        }
        return await meetingsToday(appState: appState)
    }

    private func recordMeeting(
        eventId: String?,
        forceNew: Bool = false,
        appState: AppState
    ) async {
        // A detected meeting starts through the detection prompt so it keeps
        // its app, calendar hint and lifecycle tracking.
        if eventId == nil, appState.meetingCompanionState.phase == .detecting {
            if !forceNew, let start = appState.meetingScratchpadWindowController.pendingStartDetected {
                start()
                return
            }
            if forceNew, let startNew = appState.meetingScratchpadWindowController.pendingStartNewDetected {
                startNew()
                return
            }
            if forceNew, let detected = appState.currentDetectedMeeting {
                await appState.startMeetingRecording(
                    detectedApp: detected.app,
                    lifecycleMeeting: detected,
                    recordingOriginOverride: .promptAccepted,
                    startOrigin: .prompt,
                    allowAutoContinuation: false
                )
                return
            }
        }
        if let eventId, let event = await todaysEvents(appState: appState).first(where: { $0.occurrenceKey == eventId }) {
            await appState.startMeetingRecording(
                suggestedTitle: event.title,
                captureContext: event.captureContext(origin: .manual),
                startOrigin: .calendar,
                allowAutoContinuation: !forceNew
            )
        } else {
            let formatter = DateFormatter()
            formatter.setLocalizedDateFormatFromTemplate("MMM d, h:mm a")
            let title = "Meeting · \(formatter.string(from: Date()))"
            await appState.startMeetingRecording(
                suggestedTitle: title,
                captureContext: .adHoc(title: title, recordingOrigin: .manual),
                startOrigin: .quickStart,
                allowAutoContinuation: !forceNew
            )
        }
    }
}
