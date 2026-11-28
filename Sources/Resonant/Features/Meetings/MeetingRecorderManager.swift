@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import Observation
import os
import SwiftData

/// Orchestrates meeting recording: detection → transcription → session storage → markdown export.
/// Owns the detector, transcription engine, session writer, and notepad.
/// Callbacks wired by AppState — same pattern as HotMicManager/DictationManager.
@MainActor
@Observable
final class MeetingRecorderManager {
    struct RecoveryResult: Sendable, Equatable {
        var recoveredCount = 0
        var missingCount = 0
        var recoveredWordCount = 0
    }

    // MARK: - Callbacks (wired by AppState)

    /// Fired synchronously when a session or audio import is accepted, before
    /// any async model or backend preparation starts.
    var onSessionAccepted: ((UUID) -> Void)?
    /// Fired if an accepted session or import fails before `onSessionEnded`.
    var onSessionAborted: ((UUID) -> Void)?
    /// The signed-in session that owns an accepted meeting (`nil`: recorded
    /// signed out). Read right after `onSessionAccepted`.
    var authSessionIDForMeeting: ((UUID) -> UUID?)?
    /// Cloud transcription credentials bound to a meeting's owner session.
    var deepgramCredentialsProvider: ((UUID?) -> MeetingDeepgramBackend.CredentialsProvider)?
    var onSessionStarted: ((MeetingSessionInfo) async -> Void)?
    var onSessionEnded: ((CompletedMeetingSession) async -> Void)?
    var onError: ((String) -> Void)?
    var onWarning: ((String) -> Void)?
    var onSystemAudioSilent: (() -> Void)?
    var onSystemAudioRecovered: (() -> Void)?
    var onSystemAudioTransportDetected: ((MeetingAudioTransport) -> Void)?

    // MARK: - Observable State

    var isRecording: Bool { lifecycle.isRecording }
    var isFinalizing: Bool { lifecycle.isFinalizing }
    var isDiscarding: Bool { lifecycle.isDiscarding }
    /// Set synchronously before the first `await` inside `startSession()` so
    /// that other entry points (e.g. `startDictation`) can detect an in-flight
    /// meeting startup and refuse to grab the mic during the race window.
    var isStartingSession: Bool { lifecycle.isStartingSession }
    var activeSession: MeetingSessionInfo? { lifecycle.activeSession }
    var recordingStartedAt: Date? { lifecycle.recordingStartedAt }
    private(set) var liveUtterances: [MeetingUtterance] = []
    private(set) var activeMicrophoneUID: String?
    private(set) var activeMicrophoneName: String?
    private(set) var activeMicrophoneUsesSystemDefault = true
    private(set) var lastUtteranceAt: Date?
    private(set) var systemAudioSilentSince: Date?
    private(set) var systemAudioStatus = "System audio"
    private(set) var captureMode: MeetingCaptureMode = .onlineCall
    private(set) var isPaused = false
    private(set) var pausedDurationSeconds: TimeInterval = 0
    private(set) var selectedTemplateID: String?
    private(set) var displayedElapsedSeconds: TimeInterval = 0
    let liveAudioMeter = MeetingLiveAudioMeter()

    /// Cap on the in-memory live transcript. The full transcript is always on
    /// disk via `MeetingSessionWriter`; this buffer is only what the panel renders.
    /// 500 ≈ ~30-40 minutes of two-speaker conversation; older lines drop off the
    /// view but persist in the JSONL.
    private static let liveUtteranceLimit = 500

    let notepad = MeetingNotepad()

    var recordingElapsed: TimeInterval {
        effectiveRecordingElapsed()
    }

    func effectiveRecordingElapsed(now: Date = Date()) -> TimeInterval {
        guard isRecording, let start = recordingStartedAt else { return 0 }
        let activePause = isPaused ? (pauseStartedAt.map { max(0, now.timeIntervalSince($0)) } ?? 0) : 0
        return max(0, now.timeIntervalSince(start) - pausedDurationSeconds - activePause)
    }

    var isSystemAudioSilent: Bool {
        systemAudioSilentSince != nil
    }

    func secondsSinceLastUtterance(now: Date = Date()) -> TimeInterval? {
        guard let lastUtteranceAt else { return nil }
        return max(0, now.timeIntervalSince(lastUtteranceAt))
    }

    // MARK: - Private

    private var engine: MeetingTranscriptionEngine?
    private var sessionWriter: MeetingSessionWriter?
    private var pendingWriterTask: Task<Void, Never>?
    private var audioRecorder: MeetingAudioRecorder?
    private var elapsedTimerTask: Task<Void, Never>?
    private var lifecycle = MeetingSessionLifecycle()
    private var workspaceClearPrepared = false
    private var pauseStartedAt: Date?
    private var pauseStartedUptime: TimeInterval?
    private var startupCompletedPauseIntervals: [(start: TimeInterval, end: TimeInterval)] = []
    private var engineHasStarted = false
    private var sessionRecordsSavedAudio = false
    private var activeSpeakerObserver: MeetingActiveSpeakerObserver?
    private let liveEchoFilter = MeetingLiveEchoFilter()
    private var runningInputSignalSource: CoreAudioMeetingAudioSignalSource?
    private var microphoneAutoRouteTask: Task<Void, Never>?
    private var lastObservedRunningInputUIDs: Set<String> = []
    private var lastAutoMicrophoneSwitchAt: Date?
    private var micSilenceStartedAt: Date?
    private var isEvaluatingAutoMicrophoneSwitch = false

    private static let autoSwitchMicActiveThreshold: Float = 0.005
    private static let micSilenceReRouteDelaySeconds: TimeInterval = 6
    private static let autoMicrophoneSwitchCooldownSeconds: TimeInterval = 3

    private let log = Logger.resonant("MeetingRecorderManager")

    // MARK: - Init

    init() {}

    // MARK: - Session Lifecycle

    func seedNotepadForSessionStart(
        initialLiveNotes: String,
        initialPostMeetingNotes: String
    ) {
        notepad.onChange = nil
        notepad.clear()
        if !initialLiveNotes.isEmpty || !initialPostMeetingNotes.isEmpty {
            notepad.replace(
                liveNotes: initialLiveNotes,
                postMeetingNotes: initialPostMeetingNotes
            )
        }
    }

    func startSession(
        sessionID: UUID = UUID(),
        detectedApp: MeetingApp? = nil,
        suggestedTitle: String? = nil,
        captureContext: MeetingCaptureContext? = nil,
        captureModeOverride: MeetingCaptureMode? = nil,
        initialLiveNotes: String = "",
        initialPostMeetingNotes: String = "",
        selectedTemplateID: String? = nil,
        shouldContinue: @escaping @MainActor @Sendable () -> Bool = { true }
    ) async {
        guard !workspaceClearPrepared, shouldContinue() else { return }
        guard lifecycle.beginStartingSession() else { return }
        defer { lifecycle.finishStartingSession() }
        // Accepted: its owner is recorded now, before any await, and any
        // cloud transcription is bound to that owner.
        onSessionAccepted?(sessionID)
        let ownerAuthSessionID = authSessionIDForMeeting?(sessionID)
        let deepgramProvider = deepgramCredentialsProvider?(ownerAuthSessionID)
        var didStartRecording = false
        defer {
            if !didStartRecording {
                onSessionAborted?(sessionID)
            }
        }

        let now = Date()
        let sessionStartedUptime = ProcessInfo.processInfo.systemUptime
        let transcriptionBackendAtStart = SettingsManager.shared.meetingTranscriptionBackend.rawValue
        let resolvedCaptureMode = captureModeOverride ?? MeetingCaptureMode.resolve(
            detectedApp: detectedApp,
            captureContext: captureContext
        )

        // Create JSONL writer
        let writer: MeetingSessionWriter
        do {
            writer = try MeetingSessionWriter(sessionID: sessionID)
        } catch {
            log.error("Failed to create session writer: \(error.localizedDescription)")
            onError?("Could not start meeting recording.")
            return
        }
        sessionWriter = writer

        let saveAudio = SettingsManager.shared.meetingSaveAudio
        sessionRecordsSavedAudio = saveAudio
        if saveAudio {
            do {
                let recorder = try MeetingAudioRecorder(sessionID: sessionID, startedUptime: sessionStartedUptime)
                recorder.onCaptureFailed = { [weak self] message in
                    Task { @MainActor [weak self] in
                        self?.onWarning?(message)
                    }
                }
                audioRecorder = recorder
            } catch {
                log.warning("Meeting audio capture unavailable: \(error.localizedDescription)")
                audioRecorder = nil
                let detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                let message = detail.isEmpty
                    ? "Meeting audio could not be saved. Continuing with transcript only."
                    : "Meeting audio could not be saved: \(detail). Continuing with transcript only."
                onWarning?(message)
            }
        } else if MeetingOfflineDiarizer.isDownloaded() {
            // Capture an ephemeral unmixed stem for post-meeting VBx diarization only;
            // deleted unconditionally in endSession()/discardSession() with no retained audio.
            let targetChannel: MeetingAudioRecorder.Channel = resolvedCaptureMode.usesRoomMicrophoneDiarization
                ? .mic
                : .system
            do {
                audioRecorder = try MeetingAudioRecorder(
                    sessionID: sessionID,
                    startedUptime: sessionStartedUptime,
                    channelsToRecord: [targetChannel]
                )
            } catch {
                log.warning("Ephemeral speaker-refinement audio unavailable: \(error.localizedDescription)")
                audioRecorder = nil
            }
        } else {
            audioRecorder = nil
        }

        let jsonlRelativePath = await writer.relativePath
        guard shouldContinue(), !workspaceClearPrepared else {
            lifecycle.markStartFailed()
            sessionRecordsSavedAudio = false
            _ = await writer.close()
            await writer.deleteFile()
            sessionWriter = nil
            await audioRecorder?.discard()
            audioRecorder = nil
            return
        }

        let info = MeetingSessionInfo(
            id: sessionID,
            startedAt: now,
            detectedApp: detectedApp,
            suggestedTitle: (
                suggestedTitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? captureContext?.effectiveTitle
            ),
            captureContext: captureContext,
            captureMode: resolvedCaptureMode,
            transcriptionBackendAtStart: transcriptionBackendAtStart,
            jsonlRelativePath: jsonlRelativePath,
            jsonlURL: AppSupportPaths.resonantRoot()
                .appendingPathComponent(jsonlRelativePath),
            selectedTemplateID: selectedTemplateID
        )

        lifecycle.markRecordingStarted(info)
        liveUtterances = []
        activeMicrophoneUID = nil
        activeMicrophoneName = nil
        activeMicrophoneUsesSystemDefault = true
        lastUtteranceAt = nil
        systemAudioSilentSince = nil
        captureMode = resolvedCaptureMode
        systemAudioStatus = resolvedCaptureMode == .room ? "Room audio" : "System audio"
        isPaused = false
        pausedDurationSeconds = 0
        pauseStartedAt = nil
        pauseStartedUptime = nil
        startupCompletedPauseIntervals = []
        engineHasStarted = false
        displayedElapsedSeconds = 0
        self.selectedTemplateID = selectedTemplateID
        liveEchoFilter.reset()
        liveAudioMeter.reset()
        seedNotepadForSessionStart(
            initialLiveNotes: initialLiveNotes,
            initialPostMeetingNotes: initialPostMeetingNotes
        )

        // Start transcription engine
        let transcriptionEngine = MeetingTranscriptionEngine()
        transcriptionEngine.onUtterance = { [weak self, weak writer] utterance in
            if let self {
                if resolvedCaptureMode == .onlineCall {
                    if utterance.speaker == .you {
                        if self.liveEchoFilter.shouldSuppressMicUtterance(utterance) {
                            return
                        }
                    } else {
                        self.liveEchoFilter.recordSystemUtterance(utterance)
                    }
                }
                self.lastUtteranceAt = Date()
                self.liveUtterances.append(utterance)
                self.log.info("Live meeting utterance appended speaker=\(utterance.speaker.storageKey, privacy: .public) words=\(utterance.text.split(separator: " ").count, privacy: .public) live_count=\(self.liveUtterances.count, privacy: .public)")
                let limit = Self.liveUtteranceLimit
                if self.liveUtterances.count > limit {
                    self.liveUtterances.removeFirst(self.liveUtterances.count - limit)
                }
            }
            guard let writer else { return }
            let previous = self?.pendingWriterTask
            let appendTask = Task {
                await previous?.value
                await writer.append(utterance)
            }
            self?.pendingWriterTask = appendTask
        }
        transcriptionEngine.onFatalError = { [weak self] message in
            self?.onError?(message)
        }
        transcriptionEngine.onSystemAudioSilent = { [weak self] in
            if self?.systemAudioSilentSince == nil {
                self?.systemAudioSilentSince = Date()
            }
            self?.onSystemAudioSilent?()
        }
        transcriptionEngine.onSystemAudioRecovered = { [weak self] in
            self?.systemAudioSilentSince = nil
            self?.onSystemAudioRecovered?()
        }
        transcriptionEngine.onWarning = { [weak self] message in
            self?.onWarning?(message)
        }
        transcriptionEngine.onMicrophoneInputChanged = { [weak self] uid, name, usesSystemDefault in
            guard let self else { return }
            self.activeMicrophoneUID = uid
            self.activeMicrophoneName = name
            self.activeMicrophoneUsesSystemDefault = usesSystemDefault
            if let uid {
                self.lastObservedRunningInputUIDs.insert(uid)
            }
            self.micSilenceStartedAt = nil
            // Device names usually carry the owner's name; a hash still tells routes apart.
            self.log.notice("Meeting microphone route active name=\(name, privacy: .private(mask: .hash)) system_default=\(usesSystemDefault, privacy: .public)")
        }
        engine = transcriptionEngine

        let initialRunningUIDs: [String]
        var preStartCompletedPauses: [(start: TimeInterval, end: TimeInterval)] = []
        do {
            let settings = SettingsManager.shared
            initialRunningUIDs = await Task.detached(priority: .userInitiated) {
                CoreAudioMeetingAudioSignalSource.runningInputDeviceUIDs()
            }.value
            let microphone = await AudioInputDeviceManager.resolveMeetingMicrophone(
                using: settings,
                runningDeviceUIDs: initialRunningUIDs
            )
            guard !workspaceClearPrepared, shouldContinue(), !Task.isCancelled else {
                await discardSession()
                return
            }
            guard let microphone else { throw MeetingAudioCaptureError.noInputDevice }
            let meetingInputDeviceUID = microphone.id
            activeMicrophoneUID = microphone.id
            activeMicrophoneName = microphone.name
            activeMicrophoneUsesSystemDefault = microphone.isSystemDefault
            try await transcriptionEngine.start(
                inputDeviceUID: meetingInputDeviceUID,
                audioRecorder: audioRecorder,
                captureMode: resolvedCaptureMode,
                sessionStartedAt: now,
                sessionStartedUptime: sessionStartedUptime,
                initiallyPaused: isPaused,
                initialPauseStartedUptime: pauseStartedUptime,
                completedInitialPauseIntervals: startupCompletedPauseIntervals,
                liveAudioMeter: liveAudioMeter,
                deepgramCredentialsProvider: deepgramProvider
            )
            engineHasStarted = true
            preStartCompletedPauses = startupCompletedPauseIntervals
            startupCompletedPauseIntervals = []
            if transcriptionEngine.isPaused != isPaused {
                transcriptionEngine.setPaused(isPaused)
            }
            if workspaceClearPrepared || !shouldContinue() {
                await discardSession()
                return
            }
            if let transport = transcriptionEngine.systemTransport {
                systemAudioStatus = transport.displayLabel
                onSystemAudioTransportDetected?(transport)
            }
        } catch {
            let shouldReportFailure = shouldContinue() && !workspaceClearPrepared
            log.error("Failed to start transcription: \(error.localizedDescription)")
            lifecycle.markStartFailed()
            stopMicrophoneAutoRoutingMonitor()
            activeMicrophoneUID = nil
            activeMicrophoneName = nil
            activeMicrophoneUsesSystemDefault = true
            lastUtteranceAt = nil
            systemAudioSilentSince = nil
            systemAudioStatus = "System audio"
            captureMode = .onlineCall
            isPaused = false
            pausedDurationSeconds = 0
            pauseStartedAt = nil
            pauseStartedUptime = nil
            startupCompletedPauseIntervals = []
            engineHasStarted = false
            sessionRecordsSavedAudio = false
            activeSpeakerObserver?.stop()
            activeSpeakerObserver = nil
            self.selectedTemplateID = nil
            displayedElapsedSeconds = 0
            liveEchoFilter.reset()
            liveAudioMeter.reset()
            await transcriptionEngine.teardown()
            engine = nil
            if let writer = sessionWriter {
                _ = await writer.close()
                await writer.deleteFile()
            }
            sessionWriter = nil
            await audioRecorder?.discard()
            audioRecorder = nil
            if shouldReportFailure {
                let detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                onError?(detail.isEmpty ? "Could not start meeting transcription." : detail)
            }
            return
        }

        startMicrophoneAutoRoutingMonitor(initialRunningUIDs: initialRunningUIDs)

        if resolvedCaptureMode == .onlineCall {
            let observer = MeetingActiveSpeakerObserver(
                startedUptime: sessionStartedUptime,
                excludedLocalNames: [
                    SettingsManager.shared.resolvedEmailSignoffName,
                    SettingsManager.shared.userDisplayName,
                    NSFullUserName(),
                ],
                initiallyPaused: isPaused,
                initialPauseStartedUptime: pauseStartedUptime,
                completedInitialPauseIntervals: preStartCompletedPauses
            )
            observer.start(
                detectedApp: detectedApp,
                browserURL: captureContext?.conferencingURL
            )
            activeSpeakerObserver = observer
        } else {
            activeSpeakerObserver = nil
        }

        // Elapsed timer for live pill & companion header
        elapsedTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isRecording else { break }
                if !self.isPaused {
                    self.displayedElapsedSeconds = self.effectiveRecordingElapsed()
                    await self.checkSilentMicrophoneAutoReRouteIfNeeded()
                } else {
                    self.micSilenceStartedAt = nil
                }
            }
        }

        log.info("Meeting session started: \(sessionID.uuidString)")
        didStartRecording = true
        await onSessionStarted?(info)
    }

    func pauseSession() {
        guard isRecording, !isPaused else { return }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        isPaused = true
        pauseStartedAt = Date()
        pauseStartedUptime = nowUptime
        displayedElapsedSeconds = effectiveRecordingElapsed()
        engine?.setPaused(true)
        activeSpeakerObserver?.setPaused(true, uptime: nowUptime)
        liveAudioMeter.setPaused(true)
        log.info("Meeting recording paused")
    }

    func resumeSession() {
        guard isRecording, isPaused else { return }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        if let pauseStartedAt {
            pausedDurationSeconds += max(0, Date().timeIntervalSince(pauseStartedAt))
        }
        if !engineHasStarted, let pauseStart = pauseStartedUptime {
            startupCompletedPauseIntervals.append((start: pauseStart, end: nowUptime))
        }
        pauseStartedAt = nil
        pauseStartedUptime = nil
        isPaused = false
        displayedElapsedSeconds = effectiveRecordingElapsed()
        engine?.setPaused(false)
        activeSpeakerObserver?.setPaused(false, uptime: nowUptime)
        liveAudioMeter.setPaused(false)
        log.info("Meeting recording resumed")
    }

    @discardableResult
    func addBookmark(label: String? = nil) -> MeetingBookmark? {
        guard isRecording else { return nil }
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLabel = (trimmed?.isEmpty == false) ? trimmed! : "Moment"
        let bookmark = MeetingBookmark(
            timestampSeconds: effectiveRecordingElapsed(),
            label: resolvedLabel
        )
        notepad.bookmarks.append(bookmark)
        return bookmark
    }

    func updateActiveTitle(_ title: String?) {
        _ = lifecycle.updateActiveTitle(title)
    }

    func selectTemplate(_ templateID: String?) {
        selectedTemplateID = templateID
        _ = lifecycle.updateActiveTemplateID(templateID)
    }

    func endSession() async {
        guard let session = lifecycle.beginEndingSession() else {
            // Defensive cleanup even if state is inconsistent
            return
        }

        let stopDate = Date()
        if isPaused, let pauseStartedAt {
            pausedDurationSeconds += max(0, stopDate.timeIntervalSince(pauseStartedAt))
        }
        let totalPaused = pausedDurationSeconds
        let currentTemplateID = session.selectedTemplateID ?? selectedTemplateID

        // Stop elapsed timer, active-speaker observer & auto-routing monitor
        let uiObservations = activeSpeakerObserver?.stopAndSnapshot() ?? []
        activeSpeakerObserver = nil
        let captureModeAtStop = captureMode
        let saveAudio = sessionRecordsSavedAudio
        sessionRecordsSavedAudio = false
        stopMicrophoneAutoRoutingMonitor()
        elapsedTimerTask?.cancel()
        elapsedTimerTask = nil

        let targetChannel: MeetingAudioRecorder.Channel = captureModeAtStop.usesRoomMicrophoneDiarization
            ? .mic
            : .system
        let recorderLeadingSilence = audioRecorder?.recordedLeadingSilenceSeconds(for: targetChannel) ?? 0

        // Teardown transcription engine (strict order: stops capture and drains trailing speech/ASR)
        if let transcriptionEngine = engine {
            await transcriptionEngine.teardown(discard: false)
        }
        let utteranceSpans = engine?.utteranceSpans ?? []
        let speakerTimeline = engine?.finishedSpeakerTimeline
        engine = nil

        // Wait for every queued writer append before closing the JSONL file handle
        await pendingWriterTask?.value
        pendingWriterTask = nil

        // Close session writer and get utterances
        var utterances: [MeetingUtterance]
        if let writer = sessionWriter {
            utterances = await writer.close()
        } else {
            utterances = []
        }

        let expectedAudio = saveAudio && audioRecorder != nil
        let finishedRecording = await audioRecorder?.finishWithStems(retainMix: saveAudio)
        defer { finishedRecording?.cleanupStems() }
        let recordingURL = saveAudio ? finishedRecording?.mixURL : nil
        let shouldDeleteRecordingAfterSave = recordingURL != nil
        if expectedAudio && recordingURL == nil {
            // Init succeeded but finish() dropped the file — the recorder's
            // onCaptureFailed already fired for write/mix errors. This branch
            // also catches the "no samples captured" case, where the user gets
            // no warning otherwise.
            onWarning?("Meeting audio was not saved. Recording captured no audio.")
        }

        let droppedTargetChannel = finishedRecording?.droppedWriteChannels.contains(targetChannel) ?? false
        let refined = await refineSpeakersAfterSession(
            sessionID: session.id,
            utterances: utterances,
            spans: utteranceSpans,
            captureMode: captureModeAtStop,
            captureContext: session.captureContext,
            targetChannel: targetChannel,
            stemURL: droppedTargetChannel ? nil : finishedRecording?.stemURL(for: targetChannel),
            stemDroppedWrites: droppedTargetChannel,
            leadingSilence: max(recorderLeadingSilence, speakerTimeline?.leadingSilenceSeconds ?? 0),
            liveTimeline: speakerTimeline,
            uiObservations: uiObservations
        )
        // Delete temporary unmixed stems immediately after diarization completes,
        // before `onSessionEnded` clears `activeJSONLPath` or persists to disk.
        finishedRecording?.cleanupStems()
        utterances = refined.utterances

        let completed = CompletedMeetingSession(
            id: session.id,
            startedAt: session.startedAt,
            endedAt: stopDate,
            detectedApp: session.detectedApp,
            suggestedTitle: session.suggestedTitle,
            captureContext: session.captureContext,
            speakerAliases: refined.speakerAliases,
            utterances: utterances,
            liveNotes: notepad.liveNotes,
            postMeetingNotes: notepad.postMeetingNotes,
            recordingURL: recordingURL,
            shouldDeleteRecordingAfterSave: shouldDeleteRecordingAfterSave,
            bookmarks: notepad.bookmarks,
            selectedTemplateID: currentTemplateID,
            pausedDurationSeconds: totalPaused
        )

        log.info("Meeting session ended: \(session.id.uuidString) — \(utterances.count) utterances, \(completed.wordCount) words")

        notepad.onChange = nil
        lifecycle.detachFinalizedSession()
        activeMicrophoneUID = nil
        activeMicrophoneName = nil
        activeMicrophoneUsesSystemDefault = true
        lastUtteranceAt = nil
        systemAudioSilentSince = nil
        systemAudioStatus = "System audio"
        captureMode = .onlineCall
        isPaused = false
        pausedDurationSeconds = 0
        pauseStartedAt = nil
        pauseStartedUptime = nil
        startupCompletedPauseIntervals = []
        engineHasStarted = false
        selectedTemplateID = nil
        displayedElapsedSeconds = 0
        liveEchoFilter.reset()
        liveAudioMeter.reset()
        // Drop the live transcript snapshot now that `completed` owns it; the
        // notepad is intentionally NOT cleared here because `onSessionEnded`
        // drives the post-meeting processing UI through `notepad.processingStages`,
        // which `notepad.clear()` would wipe. Stale notes/transcript bleeding
        // into the next session's detection prompt is suppressed in the View
        // (`MeetingScratchpadView` hides notes/transcript while phase == .detecting),
        // and `startSession` calls `notepad.clear()` before the next meeting boots.
        liveUtterances = []

        await onSessionEnded?(completed)

        // Hold `isFinalizing` true through the callback so a fast restart
        // (manual or auto-detect) cannot interleave a new session with the
        // old one's persistence/UI mutations. `startMeetingRecording` gates
        // on this flag.
        lifecycle.finishFinalizingSession()

        // Clean up JSONL after successful finalization
        if let writer = sessionWriter {
            await writer.deleteFile()
        }
        sessionWriter = nil
        audioRecorder = nil
    }

    /// Manual discard — stop without saving.
    func discardSession() async {
        guard let discardedSession = lifecycle.beginDiscardingSession() else { return }
        // A discarded session never ends: drop its owner record.
        defer { onSessionAborted?(discardedSession.id) }

        // Detach all session-owned resources synchronously before suspending so
        // no concurrent or subsequent session can ever share or lose them.
        activeSpeakerObserver?.stop()
        activeSpeakerObserver = nil
        sessionRecordsSavedAudio = false
        stopMicrophoneAutoRoutingMonitor()
        elapsedTimerTask?.cancel()
        elapsedTimerTask = nil

        let discardedEngine = engine
        discardedEngine?.onUtterance = nil
        engine = nil
        let discardedWriterTask = pendingWriterTask
        pendingWriterTask = nil
        let discardedWriter = sessionWriter
        sessionWriter = nil
        let discardedRecorder = audioRecorder
        audioRecorder = nil

        notepad.onChange = nil
        liveUtterances = []
        activeMicrophoneUID = nil
        activeMicrophoneName = nil
        activeMicrophoneUsesSystemDefault = true
        lastUtteranceAt = nil
        systemAudioSilentSince = nil
        systemAudioStatus = "System audio"
        captureMode = .onlineCall
        isPaused = false
        pausedDurationSeconds = 0
        pauseStartedAt = nil
        pauseStartedUptime = nil
        startupCompletedPauseIntervals = []
        engineHasStarted = false
        selectedTemplateID = nil
        displayedElapsedSeconds = 0
        liveEchoFilter.reset()
        liveAudioMeter.reset()
        notepad.clear()

        if let discardedEngine {
            await discardedEngine.teardown(discard: true)
        }

        discardedWriterTask?.cancel()
        await discardedWriterTask?.value

        if let discardedWriter {
            _ = await discardedWriter.close()
            await discardedWriter.deleteFile()
        }
        await discardedRecorder?.discard()

        lifecycle.finishDiscardingSession()
        log.info("Meeting session discarded")
    }

    /// Closes the meeting persistence boundary before workspace deletion.
    /// Existing start/finalization/discard work is allowed to settle, then any live
    /// recording is discarded without invoking `onSessionEnded`. New sessions
    /// remain gated until `finishWorkspaceClear()` is called.
    func prepareForWorkspaceClear() async {
        workspaceClearPrepared = true

        while lifecycle.isStartingSession || lifecycle.isFinalizing || lifecycle.isDiscarding {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if lifecycle.isRecording {
            await discardSession()
        }
        Self.sweepOrphanedMeetingAudioDirectory(excludingActiveSessionID: nil)
    }

    func finishWorkspaceClear() {
        workspaceClearPrepared = false
    }

    // MARK: - Audio File Import

    /// Import a pre-recorded audio file and transcribe it through the meeting pipeline.
    /// Returns `true` if the import produced a completed session, `false` on any failure.
    @discardableResult
    func importAudioFile(url: URL, captureContext: MeetingCaptureContext? = nil) async -> Bool {
        guard !workspaceClearPrepared else { return false }
        guard lifecycle.beginImport() else {
            onError?("Cannot import while a meeting is recording.")
            return false
        }

        let backendKindAtStart = SettingsManager.shared.meetingTranscriptionBackend
        let transcriptionBackendAtStart = backendKindAtStart.rawValue
        let importedTitle = url.deletingPathExtension()
            .lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
        let resolvedCaptureContext = captureContext ?? .adHoc(
            title: importedTitle,
            recordingOrigin: .importedAudio
        )
        let startedAt = resolvedCaptureContext.scheduledStartAt ?? Date()
        log.info("Importing audio file: \(url.lastPathComponent)")

        let sessionID = UUID()
        onSessionAccepted?(sessionID)
        let ownerAuthSessionID = authSessionIDForMeeting?(sessionID)
        let deepgramProvider = deepgramCredentialsProvider?(ownerAuthSessionID)
        var didDeliverEnded = false
        defer {
            if !didDeliverEnded {
                onSessionAborted?(sessionID)
            }
        }
        let writer: MeetingSessionWriter
        do {
            writer = try MeetingSessionWriter(sessionID: sessionID)
        } catch {
            log.error("Failed to create session writer for import: \(error.localizedDescription)")
            onError?("Could not start import.")
            lifecycle.finishImport()
            return false
        }

        do {
            guard MeetingBackendDownloader.isDownloaded(backendKindAtStart) else {
                throw MeetingTranscriptionBackendError.modelNotDownloaded(backendKindAtStart)
            }
            let backend = MeetingBackendFactory.make(
                backendKindAtStart,
                deepgramCredentialsProvider: deepgramProvider
            )
            try await backend.prepare { [weak self] status in
                self?.log.info("Import backend: \(status)")
            }
            defer { Task { await backend.tearDown() } }
            let vad = try await MeetingSharedModelStore.shared.acquireVadManager()
            defer { Task { await MeetingSharedModelStore.shared.releaseVadManager() } }
            let preparedImport = await prepareImportDiarizer(url: url, captureContext: resolvedCaptureContext)
            let diarizer = preparedImport.attributor
            let offlineTimeline = preparedImport.offlineTimeline
            let importYouKey = preparedImport.youSpeakerKey
            defer { diarizer?.cleanup() }

            let bufferStream = try Self.decodeAudioFile(url: url)
            let importedAudioDuration = try Self.audioDuration(url: url)
            let jsonlRelativePath = await writer.relativePath
            let info = MeetingSessionInfo(
                id: sessionID,
                startedAt: startedAt,
                detectedApp: nil,
                suggestedTitle: resolvedCaptureContext.effectiveTitle ?? importedTitle,
                captureContext: resolvedCaptureContext,
                captureMode: .importedAudio,
                transcriptionBackendAtStart: transcriptionBackendAtStart,
                jsonlRelativePath: jsonlRelativePath,
                jsonlURL: AppSupportPaths.resonantRoot()
                    .appendingPathComponent(jsonlRelativePath)
            )

            let spansBox = ImportedSpansBox()
            let transcriber = MeetingStreamingTranscriber(
                backend: backend,
                locale: MeetingTranscriptionEngine.locale(
                    forTranscriptionLanguage: SettingsManager.shared.transcriptionLanguage
                ),
                language: SettingsManager.shared.transcriptionLanguage,
                vadManager: vad,
                speaker: MeetingSpeaker.participant(id: "SPEAKER_0"),
                diarizer: diarizer
            ) { segment in
                let timestamp = startedAt.addingTimeInterval(segment.start)
                let utteranceID = UUID()
                spansBox.append(MeetingUtteranceSpan(
                    utteranceID: utteranceID,
                    channel: .system,
                    text: segment.text,
                    timestamp: timestamp,
                    start: segment.start,
                    end: max(segment.start, segment.end),
                    words: segment.words
                ))
                await writer.append(MeetingUtterance(
                    id: utteranceID,
                    text: segment.text,
                    speaker: segment.speaker,
                    timestamp: timestamp,
                    mediaOffsetSeconds: segment.start
                ))
            }

            await onSessionStarted?(info)
            await transcriber.run(stream: bufferStream)

            var utterances = await writer.close()
            let importAliases: MeetingSpeakerAliasMap
            if let offlineTimeline {
                let recordedSpans = spansBox.snapshot()
                let resolved = await resolveImportSpeakersAndAliases(
                    sessionID: sessionID,
                    utterances: utterances,
                    spans: recordedSpans,
                    timeline: offlineTimeline,
                    youSpeakerKey: importYouKey,
                    captureContext: resolvedCaptureContext
                )
                utterances = resolved.utterances
                importAliases = resolved.speakerAliases
            } else {
                importAliases = [:]
            }
            let endedAt = resolvedCaptureContext.scheduledEndAt.flatMap { $0 >= startedAt ? $0 : nil }
                ?? startedAt.addingTimeInterval(importedAudioDuration)

            let completed = CompletedMeetingSession(
                id: sessionID,
                startedAt: startedAt,
                endedAt: endedAt,
                detectedApp: nil,
                suggestedTitle: resolvedCaptureContext.effectiveTitle ?? importedTitle,
                captureContext: resolvedCaptureContext,
                speakerAliases: importAliases,
                utterances: utterances,
                liveNotes: "",
                postMeetingNotes: "",
                recordingURL: SettingsManager.shared.meetingSaveAudio ? url : nil,
                shouldDeleteRecordingAfterSave: false
            )

            log.info("Import complete: \(utterances.count) utterances, \(completed.wordCount) words")
            didDeliverEnded = true
            await onSessionEnded?(completed)

            // Match live session finalization: keep the lifecycle gate closed
            // until persistence/UI callbacks finish so another session cannot
            // interleave with import completion.
            lifecycle.finishImport()
            await writer.deleteFile()
            return true
        } catch {
            lifecycle.finishImport()
            log.error("Import failed: \(error.localizedDescription)")
            onError?("Import failed: \(error.localizedDescription)")
            _ = await writer.close()
            await writer.deleteFile()
            return false
        }
    }

    /// Post-meeting speaker refinement pipeline:
    /// 1. Prefers global Pyannote + WeSpeaker VBx (`MeetingOfflineDiarizer`) over the
    ///    unmixed channel stem when downloaded, matching Voice ID in Room Mode.
    /// 2. Falls back to the live Nemotron 3 timeline with word-level splitting.
    /// 3. Fuses WeSpeaker voiceprint similarity, Accessibility active-speaker hints,
    ///    and calendar attendees to resolve real participant names locally.
    private func refineSpeakersAfterSession(
        sessionID: UUID,
        utterances: [MeetingUtterance],
        spans: [MeetingUtteranceSpan],
        captureMode: MeetingCaptureMode,
        captureContext: MeetingCaptureContext?,
        targetChannel: MeetingAudioRecorder.Channel,
        stemURL: URL?,
        stemDroppedWrites: Bool,
        leadingSilence: TimeInterval,
        liveTimeline: MeetingTranscriptionEngine.FinishedSpeakerTimeline?,
        uiObservations: [MeetingActiveSpeakerObserver.Observation]
    ) async -> (utterances: [MeetingUtterance], speakerAliases: MeetingSpeakerAliasMap) {
        defer { liveTimeline?.diarizer.cleanup() }

        if stemDroppedWrites {
            log.warning("Audio stem had dropped writes; skipping offline VBx refinement to prevent timeline drift")
        }

        let userDisplayName = SettingsManager.shared.resolvedEmailSignoffName
        let extraLocalNames = [
            SettingsManager.shared.resolvedEmailSignoffName,
            SettingsManager.shared.userDisplayName,
            NSFullUserName(),
        ].compactMap { $0 }
        let userEmail = SettingsManager.shared.userEmail
        let voiceprintLearningEnabled = SettingsManager.shared.meetingVoiceprintLearningEnabled
        let vault = MeetingVoiceprintVault()
        let clearGeneration = vault.currentClearGeneration()

        let remoteAttendeeCount = MeetingSpeakerIdentityFusion.calendarCandidates(
            from: captureContext,
            userDisplayName: userDisplayName,
            userEmail: userEmail,
            additionalLocalNames: extraLocalNames
        ).count

        var offlineTimeline: MeetingOfflineDiarizer.Timeline?
        var explicitYouKey: String?

        if !stemDroppedWrites, MeetingOfflineDiarizer.isDownloaded(), let stemURL {
            do {
                let offlineDiarizer = MeetingOfflineDiarizer()
                let attendeeBound: Int? = if remoteAttendeeCount > 0 {
                    captureMode.usesRoomMicrophoneDiarization ? remoteAttendeeCount + 1 : remoteAttendeeCount
                } else {
                    nil
                }
                let computedTimeline = try await offlineDiarizer.diarize(
                    audioURL: stemURL,
                    leadingSilenceOffset: leadingSilence,
                    remoteAttendeeCount: attendeeBound
                )
                offlineTimeline = computedTimeline

                if captureMode.usesRoomMicrophoneDiarization {
                    explicitYouKey = await matchEnrolledLocalSpeaker(
                        in: computedTimeline.speakerEmbeddings,
                        using: offlineDiarizer
                    )
                }
            } catch {
                log.warning("Post-meeting offline VBx diarization failed, falling back to Nemotron timeline: \(error.localizedDescription)")
            }
        }

        let allowSingleSpeakerCalendarFallback = captureMode == .onlineCall
        let result = await Task.detached(priority: .userInitiated) {
            var relabelResult: MeetingSpeakerRelabeler.RelabelResult?
            var clusterEmbeddings: [String: [Float]] = [:]
            var cleanSpeechDurations: [String: Double] = [:]

            if let offlineTimeline {
                let relabeled = MeetingSpeakerRelabeler.relabelAndSplit(
                    utterances: utterances,
                    spans: spans,
                    channel: targetChannel,
                    keepsYou: captureMode.usesRoomMicrophoneDiarization,
                    youSpeakerKey: explicitYouKey,
                    speakerScores: { start, end in
                        offlineTimeline.speakerDistribution(from: start, to: end)
                    }
                )
                relabelResult = relabeled

                for (rawKey, storageKey) in relabeled.rawKeyToStorageKey where storageKey != MeetingSpeaker.you.storageKey {
                    if let embedding = offlineTimeline.speakerEmbeddings[rawKey] {
                        clusterEmbeddings[storageKey] = embedding
                    }
                    cleanSpeechDurations[storageKey] = offlineTimeline.cleanSpeechDuration(for: rawKey)
                }
            } else if let liveTimeline {
                relabelResult = MeetingSpeakerRelabeler.relabelAndSplit(
                    utterances: utterances,
                    spans: spans,
                    channel: liveTimeline.channel,
                    keepsYou: liveTimeline.keepsYou,
                    speakerScores: { start, end in
                        let probs = liveTimeline.diarizer.speakerProbabilities(from: start, to: end)
                        var rawScores: [String: Float] = [:]
                        for (speaker, score) in probs where score > 0 {
                            if case .participant(let id) = speaker {
                                rawScores[id] = score
                            }
                        }
                        if rawScores.isEmpty,
                           let dominant = liveTimeline.diarizer.dominantSpeakerIndex(from: start, to: end) {
                            rawScores["SPEAKER_\(dominant)"] = 1.0
                        }
                        return rawScores
                    }
                )
            }

            let finalUtterances = relabelResult?.utterances ?? utterances
            let remoteKeys: [String] = Array(Set(finalUtterances.compactMap { utterance -> String? in
                guard case .participant = utterance.speaker else { return nil }
                return utterance.speaker.storageKey
            })).sorted()

            guard !remoteKeys.isEmpty else {
                return (utterances: finalUtterances, speakerAliases: [String: String](), usedOffline: offlineTimeline != nil)
            }

            var mediaSpansByCluster: [String: [(start: TimeInterval, end: TimeInterval)]] = [:]
            if let channelSpans = relabelResult?.channelSpansByStorageKey {
                for (storageKey, channelSpanList) in channelSpans {
                    mediaSpansByCluster[storageKey] = channelSpanList.map {
                        (start: leadingSilence + $0.start, end: leadingSilence + $0.end)
                    }
                }
            }

            if voiceprintLearningEnabled {
                let savedClusters: [MeetingVoiceprintVault.MeetingClusterEmbedding] = remoteKeys.compactMap { key in
                    guard let embedding = clusterEmbeddings[key] else { return nil }
                    return MeetingVoiceprintVault.MeetingClusterEmbedding(
                        storageKey: key,
                        embedding: embedding,
                        cleanSpeechSeconds: cleanSpeechDurations[key] ?? 0
                    )
                }
                if !savedClusters.isEmpty {
                    try? vault.saveMeetingClusterEmbeddings(
                        savedClusters,
                        meetingID: sessionID,
                        expectedClearGeneration: clearGeneration
                    )
                }
            }

            let fusion = MeetingSpeakerIdentityFusion.fuse(
                remoteClusterKeys: remoteKeys,
                clusterEmbeddings: clusterEmbeddings,
                cleanSpeechDurations: cleanSpeechDurations,
                mediaSpansByCluster: mediaSpansByCluster,
                uiObservations: uiObservations,
                captureContext: captureContext,
                userDisplayName: userDisplayName,
                userEmail: userEmail,
                additionalLocalNames: extraLocalNames,
                vault: vault,
                allowSingleSpeakerCalendarFallback: allowSingleSpeakerCalendarFallback,
                allowAutoEnrollment: voiceprintLearningEnabled
            )

            if voiceprintLearningEnabled {
                for enrollment in fusion.autoEnrollments {
                    _ = try? vault.enrollOrUpdate(
                        personKey: enrollment.candidate.personKey,
                        displayName: enrollment.candidate.displayName,
                        email: enrollment.candidate.email,
                        embedding: enrollment.embedding,
                        speechSeconds: enrollment.speechSeconds,
                        sourceMeetingID: sessionID,
                        expectedClearGeneration: clearGeneration
                    )
                }
            }

            return (utterances: finalUtterances, speakerAliases: fusion.resolvedAliases, usedOffline: offlineTimeline != nil)
        }.value

        if result.usedOffline, let offlineTimeline {
            let changed = result.utterances.count != utterances.count
                || zip(utterances, result.utterances).contains { $0.speaker != $1.speaker }
            log.info(
                "Post-meeting VBx diarization speakers=\(offlineTimeline.speakerCount, privacy: .public) changed=\(changed, privacy: .public) utterances=\(result.utterances.count, privacy: .public)"
            )
        } else if let liveTimeline {
            let changed = result.utterances.count != utterances.count
                || zip(utterances, result.utterances).contains { $0.speaker != $1.speaker }
            log.info(
                "Final Nemotron 3 speaker check speakers=\(liveTimeline.diarizer.speakerCount, privacy: .public) changed=\(changed, privacy: .public) of=\(utterances.count, privacy: .public)"
            )
        }

        return (result.utterances, result.speakerAliases)
    }

    private func matchEnrolledLocalSpeaker(
        in embeddings: [String: [Float]],
        using offlineDiarizer: MeetingOfflineDiarizer
    ) async -> String? {
        guard !embeddings.isEmpty else { return nil }
        let store = MeetingVoiceProfileStore()
        guard store.hasEnrollment else { return nil }

        let rootURL = store.rootURL
        let fileName = store.enrollmentFileName
        guard let samples = try? await Task.detached(priority: .userInitiated, operation: {
            try MeetingVoiceProfileStore(rootURL: rootURL, enrollmentFileName: fileName)
                .loadEnrollmentSamples()
        }).value,
        let localEmbedding = try? await offlineDiarizer.embedAudio(samples: samples) else {
            return nil
        }

        let ranked = embeddings
            .map { (key: $0.key, similarity: MeetingVoiceprintVault.cosineSimilarity(localEmbedding, $0.value)) }
            .sorted { $0.similarity > $1.similarity }

        guard let best = ranked.first, best.similarity >= 0.68 else { return nil }
        let runnerUp = ranked.dropFirst().first?.similarity ?? 0
        guard ranked.count < 2 || (best.similarity - runnerUp) >= 0.06 else { return nil }
        return best.key
    }

    /// Prefers whole-file Pyannote + WeSpeaker VBx (`MeetingOfflineDiarizer`),
    /// then Nemotron 3, then streaming Sortformer.
    private func prepareImportDiarizer(
        url: URL,
        captureContext: MeetingCaptureContext?
    ) async -> (attributor: (any MeetingSpeakerAttributing)?, offlineTimeline: MeetingOfflineDiarizer.Timeline?, youSpeakerKey: String?) {
        if MeetingOfflineDiarizer.isDownloaded() {
            let offlineDiarizer = MeetingOfflineDiarizer()
            let attendeeCount = MeetingSpeakerIdentityFusion.calendarCandidates(
                from: captureContext,
                userDisplayName: SettingsManager.shared.resolvedEmailSignoffName,
                userEmail: SettingsManager.shared.userEmail,
                additionalLocalNames: [
                    SettingsManager.shared.resolvedEmailSignoffName,
                    SettingsManager.shared.userDisplayName,
                    NSFullUserName(),
                ].compactMap { $0 }
            ).count
            do {
                let timeline = try await offlineDiarizer.diarize(
                    audioURL: url,
                    leadingSilenceOffset: 0,
                    remoteAttendeeCount: attendeeCount > 0 ? attendeeCount + 1 : nil
                )
                let youKey = await matchEnrolledLocalSpeaker(
                    in: timeline.speakerEmbeddings,
                    using: offlineDiarizer
                )
                let attributor = MeetingOfflineTimelineAttributor(
                    timeline: timeline,
                    youSpeakerKey: youKey
                )
                return (attributor, timeline, youKey)
            } catch {
                log.warning("Import offline VBx diarization failed, falling back to Nemotron 3: \(error.localizedDescription)")
            }
        }

        if MeetingNemotronDiarizer.isDownloaded() {
            let diarizer = MeetingNemotronDiarizer()
            do {
                try await diarizer.prepare()
                try await diarizer.diarize(Self.decodeAudioFile(url: url))
                return (diarizer, nil, nil)
            } catch {
                diarizer.cleanup()
                log.warning("Import Nemotron 3 diarization failed, falling back to Sortformer: \(error.localizedDescription)")
            }
        }

        let diarizer = MeetingSpeakerDiarizer()
        do {
            try await diarizer.prepare(allowDownload: false)
            return (diarizer, nil, nil)
        } catch {
            diarizer.cleanup()
            log.warning("Import speaker diarization unavailable: \(error.localizedDescription)")
            onWarning?(MeetingSpeakerDiarizer.unavailableWarningMessage())
            return (nil, nil, nil)
        }
    }

    private func resolveImportSpeakersAndAliases(
        sessionID: UUID,
        utterances: [MeetingUtterance],
        spans: [MeetingUtteranceSpan],
        timeline: MeetingOfflineDiarizer.Timeline,
        youSpeakerKey: String?,
        captureContext: MeetingCaptureContext?
    ) async -> (utterances: [MeetingUtterance], speakerAliases: MeetingSpeakerAliasMap) {
        let userDisplayName = SettingsManager.shared.resolvedEmailSignoffName
        let extraLocalNames = [
            SettingsManager.shared.resolvedEmailSignoffName,
            SettingsManager.shared.userDisplayName,
            NSFullUserName(),
        ].compactMap { $0 }
        let userEmail = SettingsManager.shared.userEmail
        let voiceprintLearningEnabled = SettingsManager.shared.meetingVoiceprintLearningEnabled
        let vault = MeetingVoiceprintVault()
        let clearGeneration = vault.currentClearGeneration()

        return await Task.detached(priority: .userInitiated) {
            // Re-attribute every imported utterance by timeline overlap against the
            // offline diarization result so backends with their own labels (e.g.
            // Deepgram) never suffer string-key collisions against VBx cluster IDs.
            let relabeled = MeetingSpeakerRelabeler.relabelAndSplit(
                utterances: utterances,
                spans: spans,
                channel: .system,
                keepsYou: youSpeakerKey != nil,
                youSpeakerKey: youSpeakerKey,
                speakerScores: { start, end in
                    timeline.speakerDistribution(from: start, to: end)
                }
            )
            let alignedUtterances = relabeled.utterances
            let remoteKeys: [String] = Array(Set(alignedUtterances.compactMap { utterance -> String? in
                guard case .participant = utterance.speaker else { return nil }
                return utterance.speaker.storageKey
            })).sorted()
            guard !remoteKeys.isEmpty else { return (alignedUtterances, [:]) }

            var clusterEmbeddings: [String: [Float]] = [:]
            var cleanSpeechDurations: [String: Double] = [:]
            for (rawKey, storageKey) in relabeled.rawKeyToStorageKey where storageKey != MeetingSpeaker.you.storageKey {
                if let embedding = timeline.speakerEmbeddings[rawKey] {
                    clusterEmbeddings[storageKey] = embedding
                }
                cleanSpeechDurations[storageKey] = timeline.cleanSpeechDuration(for: rawKey)
            }

            if voiceprintLearningEnabled {
                let savedClusters: [MeetingVoiceprintVault.MeetingClusterEmbedding] = remoteKeys.compactMap { key in
                    guard let embedding = clusterEmbeddings[key] else { return nil }
                    return MeetingVoiceprintVault.MeetingClusterEmbedding(
                        storageKey: key,
                        embedding: embedding,
                        cleanSpeechSeconds: cleanSpeechDurations[key] ?? 0
                    )
                }
                if !savedClusters.isEmpty {
                    try? vault.saveMeetingClusterEmbeddings(
                        savedClusters,
                        meetingID: sessionID,
                        expectedClearGeneration: clearGeneration
                    )
                }
            }

            let fusion = MeetingSpeakerIdentityFusion.fuse(
                remoteClusterKeys: remoteKeys,
                clusterEmbeddings: clusterEmbeddings,
                cleanSpeechDurations: cleanSpeechDurations,
                mediaSpansByCluster: [:],
                uiObservations: [],
                captureContext: captureContext,
                userDisplayName: userDisplayName,
                userEmail: userEmail,
                additionalLocalNames: extraLocalNames,
                vault: vault,
                allowSingleSpeakerCalendarFallback: false,
                allowAutoEnrollment: voiceprintLearningEnabled
            )
            if voiceprintLearningEnabled {
                for enrollment in fusion.autoEnrollments {
                    _ = try? vault.enrollOrUpdate(
                        personKey: enrollment.candidate.personKey,
                        displayName: enrollment.candidate.displayName,
                        email: enrollment.candidate.email,
                        embedding: enrollment.embedding,
                        speechSeconds: enrollment.speechSeconds,
                        sourceMeetingID: sessionID,
                        expectedClearGeneration: clearGeneration
                    )
                }
            }
            return (alignedUtterances, fusion.resolvedAliases)
        }.value
    }

    /// Decode an audio file to a stream of 16kHz mono Float32 buffers.
    private static func decodeAudioFile(url: URL) throws -> AsyncStream<AVAudioPCMBuffer> {
        let file = try AVAudioFile(forReading: url)
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        )!

        return AsyncStream { continuation in
            Task.detached(priority: .userInitiated) {
                guard let converter = AVAudioConverter(from: file.processingFormat, to: targetFormat) else {
                    continuation.finish()
                    return
                }

                let sourceFrameCapacity: AVAudioFrameCount = 8192
                let ratio = targetFormat.sampleRate / file.processingFormat.sampleRate
                let outputCapacity = AVAudioFrameCount(Double(sourceFrameCapacity) * ratio) + 64

                while file.framePosition < file.length {
                    guard let outputBuffer = AVAudioPCMBuffer(
                        pcmFormat: targetFormat,
                        frameCapacity: outputCapacity
                    ) else { break }

                    var error: NSError?
                    nonisolated(unsafe) var didProvideInput = false

                    converter.convert(to: outputBuffer, error: &error) { _, outStatus in
                        if didProvideInput {
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                        guard let readBuffer = AVAudioPCMBuffer(
                            pcmFormat: file.processingFormat,
                            frameCapacity: sourceFrameCapacity
                        ) else {
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                        do {
                            try file.read(into: readBuffer)
                            guard readBuffer.frameLength > 0 else {
                                outStatus.pointee = .endOfStream
                                return nil
                            }
                            didProvideInput = true
                            outStatus.pointee = .haveData
                            return readBuffer
                        } catch {
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                    }

                    if let error {
                        print("[MeetingRecorderManager] Audio decode error: \(error)")
                        break
                    }

                    if outputBuffer.frameLength > 0 {
                        continuation.yield(outputBuffer)
                    } else {
                        break
                    }
                }

                continuation.finish()
            }
        }
    }

    private static func audioDuration(url: URL) throws -> TimeInterval {
        let file = try AVAudioFile(forReading: url)
        guard file.processingFormat.sampleRate > 0 else { return 0 }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    // MARK: - Shutdown

    /// Called synchronously from AppState.shutdown(). Flushes the JSONL file handle.
    /// The JSONL remains on disk for crash recovery on next launch.
    func flushActiveSession() {
        guard let writer = sessionWriter else { return }
        Task.detached(priority: .utility) {
            await writer.flush()
        }
    }

    func teardown() async {
        if isRecording {
            await endSession()
        }
    }

    // MARK: - Crash Recovery

    func recoverOrphanedSessions(
        dataStore: DataStore,
        archiveWriter: ArchiveWriter
    ) async -> RecoveryResult {
        let descriptor = FetchDescriptor<MeetingEntry>(
            predicate: #Predicate { $0.activeJSONLPath != nil }
        )
        let orphans = await dataStore.fetchInBackground(descriptor)
        var result = RecoveryResult()

        if !orphans.isEmpty {
            log.info("Found \(orphans.count) orphaned meeting session(s) — recovering")
        }

        for entry in orphans {
            guard let path = entry.activeJSONLPath else { continue }
            let entryID = entry.id
            let url = AppSupportPaths.resonantRoot().appendingPathComponent(path)

            if FileManager.default.fileExists(atPath: url.path) {
                let utterances = MeetingSessionWriter.reconstruct(from: url)

                let completed = CompletedMeetingSession(
                    id: entry.id,
                    startedAt: entry.startedAt,
                    endedAt: recoveredEndDate(for: entry, url: url),
                    detectedApp: entry.detectedApp.map { MeetingApp(bundleID: "", name: $0) },
                    suggestedTitle: entry.customTitle,
                    captureContext: entry.captureContext,
                    speakerAliases: entry.speakerAliases,
                    utterances: utterances,
                    liveNotes: entry.userNotes ?? "",
                    postMeetingNotes: entry.postMeetingNotes ?? "",
                    recordingURL: nil,
                    shouldDeleteRecordingAfterSave: false,
                    bookmarks: entry.bookmarks,
                    selectedTemplateID: entry.templateID
                )

                let recoveredEntry = MeetingEntry(
                    id: entryID,
                    startedAt: entry.startedAt,
                    endedAt: completed.endedAt,
                    detectedApp: entry.detectedApp,
                    customTitle: entry.customTitle,
                    durationSeconds: completed.durationSeconds,
                    wordCount: completed.wordCount,
                    markdownPath: entry.markdownPath,
                    audioPath: entry.audioPath,
                    activeJSONLPath: nil,
                    userNotes: entry.userNotes,
                    postMeetingNotes: entry.postMeetingNotes,
                    summary: entry.summary,
                    calendarEventID: entry.calendarEventID,
                    scheduledStartAt: entry.scheduledStartAt,
                    scheduledEndAt: entry.scheduledEndAt,
                    organizerName: entry.organizerName,
                    attendeeNamesJSON: entry.attendeeNamesJSON,
                    attendeeEmailsJSON: entry.attendeeEmailsJSON,
                    speakerAliasesJSON: entry.speakerAliasesJSON,
                    conferencingURL: entry.conferencingURL,
                    calendarName: entry.calendarName,
                    recordingOriginRaw: entry.recordingOriginRaw,
                    templateID: entry.templateID,
                    folderID: entry.folderID,
                    enhancedNotes: entry.enhancedNotes,
                    enhancedNotesEngine: entry.enhancedNotesEngine,
                    actionItemsJSON: entry.actionItemsJSON,
                    bookmarksJSON: entry.bookmarksJSON,
                    chatHistoryJSON: entry.chatHistoryJSON,
                    isPinned: entry.isPinned
                )

                await archiveWriter.writeMeeting(session: completed, entry: recoveredEntry)
                let recoveredAudioPath = recoveredEntry.audioPath
                let recoveredMarkdownPath = recoveredEntry.markdownPath
                _ = await dataStore.performBackgroundWrite { context in
                    var descriptor = FetchDescriptor<MeetingEntry>(
                        predicate: #Predicate { $0.id == entryID }
                    )
                    descriptor.fetchLimit = 1
                    guard let persisted = try? context.fetch(descriptor).first else { return }
                    persisted.endedAt = completed.endedAt
                    persisted.wordCount = completed.wordCount
                    persisted.durationSeconds = completed.durationSeconds
                    persisted.activeJSONLPath = nil
                    persisted.audioPath = recoveredAudioPath
                    persisted.markdownPath = recoveredMarkdownPath
                }
                await Self.removeFileOffMain(url)
                // TODO: rebuild a mixed audio file from the mic/system stems
                // when `meetingSaveAudio` was on. For now we drop the audio
                // (transcript already recovered) and clean the stems so they
                // don't leak on disk.
                Self.removeOrphanedMeetingAudioStems(sessionID: entryID)

                log.info("Recovered orphaned session: \(entry.id.uuidString) — \(utterances.count) utterances")
                result.recoveredCount += 1
                result.recoveredWordCount += completed.wordCount
            } else {
                // JSONL gone — stub the entry
                _ = await dataStore.performBackgroundWrite { context in
                    var descriptor = FetchDescriptor<MeetingEntry>(
                        predicate: #Predicate { $0.id == entryID }
                    )
                    descriptor.fetchLimit = 1
                    guard let persisted = try? context.fetch(descriptor).first else { return }
                    persisted.endedAt = persisted.startedAt
                    persisted.durationSeconds = 0
                    persisted.activeJSONLPath = nil
                }
                Self.removeOrphanedMeetingAudioStems(sessionID: entryID)
                log.warning("Orphaned session JSONL missing: \(entry.id.uuidString)")
                result.missingCount += 1
            }
        }

        if !lifecycle.isStartingSession, !lifecycle.isFinalizing, !lifecycle.isDiscarding {
            Self.sweepOrphanedMeetingAudioDirectory(excludingActiveSessionID: activeSession?.id)
        }
        return result
    }

    // MARK: - Audio Levels (for notch display)

    var micLevel: Float {
        liveAudioMeter.micLevel
    }

    var systemLevel: Float {
        liveAudioMeter.systemLevel
    }

    private nonisolated static func removeFileOffMain(_ url: URL) async {
        await Task.detached(priority: .utility) {
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
        }.value
    }

    /// Removes any orphaned WAV files under `meetings-active/audio/` that do not
    /// belong to the live active session (for example, crashes after `activeJSONLPath`
    /// was cleared or before a `MeetingEntry` row existed), plus stale FluidAudio
    /// and voiceprint vault temp files.
    static func sweepOrphanedMeetingAudioDirectory(
        excludingActiveSessionID: UUID? = nil,
        audioRootDirectory: URL? = nil
    ) {
        MeetingOfflineDiarizer.sweepStaleFluidAudioTempFiles()
        MeetingVoiceprintVault().sweepTemporaryFiles()
        let root = audioRootDirectory ?? AppSupportPaths.resonantRoot()
            .appendingPathComponent("meetings-active/audio", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let excludedPrefix = excludingActiveSessionID.map { "\($0.uuidString.lowercased())-" }
        for file in files {
            if let excludedPrefix, file.lastPathComponent.lowercased().hasPrefix(excludedPrefix) {
                continue
            }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Removes the per-channel mic/system/mix WAV files that `MeetingAudioRecorder`
    /// writes under `meetings-active/audio/` for an in-progress meeting. Called
    /// from crash recovery so a killed app doesn't leak audio stems on disk.
    private static func removeOrphanedMeetingAudioStems(sessionID: UUID) {
        let baseName = sessionID.uuidString.lowercased()
        let root = AppSupportPaths.resonantRoot()
            .appendingPathComponent("meetings-active/audio", isDirectory: true)
        for suffix in ["-mic.wav", "-system.wav", "-mix.wav"] {
            let url = root.appendingPathComponent(baseName + suffix)
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    func rebindActiveSession(
        to captureContext: MeetingCaptureContext,
        suggestedTitle: String? = nil
    ) {
        _ = lifecycle.rebindActiveSession(
            to: captureContext,
            suggestedTitle: suggestedTitle
        )
    }

    func switchMicrophoneInput(to inputDeviceUID: String?) {
        activeMicrophoneUID = inputDeviceUID
        activeMicrophoneName = nil
        activeMicrophoneUsesSystemDefault = inputDeviceUID == nil
        micSilenceStartedAt = nil
        if let inputDeviceUID {
            lastObservedRunningInputUIDs.insert(inputDeviceUID)
        }
        engine?.switchMicrophoneInput(to: inputDeviceUID)
    }

    private func startMicrophoneAutoRoutingMonitor(initialRunningUIDs: [String]) {
        stopMicrophoneAutoRoutingMonitor()
        var baseline = Set(initialRunningUIDs)
        if let activeMicrophoneUID {
            baseline.insert(activeMicrophoneUID)
        }
        lastObservedRunningInputUIDs = baseline
        lastAutoMicrophoneSwitchAt = nil
        micSilenceStartedAt = nil

        let signalSource = CoreAudioMeetingAudioSignalSource()
        runningInputSignalSource = signalSource
        let postStartRunningUIDs = signalSource.currentRunningInputDeviceUIDs()
        microphoneAutoRouteTask = Task { [weak self] in
            if Set(postStartRunningUIDs) != baseline {
                await self?.evaluateAutoMicrophoneSwitch(
                    runningDeviceUIDs: postStartRunningUIDs,
                    micIsSilent: false
                )
            }
            for await runningUIDs in signalSource.runningInputDeviceUIDSignals {
                guard let self, !Task.isCancelled else { break }
                await self.evaluateAutoMicrophoneSwitch(
                    runningDeviceUIDs: runningUIDs,
                    micIsSilent: false
                )
            }
        }
    }

    private func stopMicrophoneAutoRoutingMonitor() {
        microphoneAutoRouteTask?.cancel()
        microphoneAutoRouteTask = nil
        runningInputSignalSource = nil
        lastObservedRunningInputUIDs.removeAll()
        lastAutoMicrophoneSwitchAt = nil
        micSilenceStartedAt = nil
        isEvaluatingAutoMicrophoneSwitch = false
    }

    private func checkSilentMicrophoneAutoReRouteIfNeeded() async {
        let settings = SettingsManager.shared
        guard isRecording, !isPaused, !settings.meetingUseSelectedMicrophone else {
            micSilenceStartedAt = nil
            return
        }

        if micLevel > Self.autoSwitchMicActiveThreshold {
            micSilenceStartedAt = nil
            return
        }

        let now = Date()
        if let silenceStart = micSilenceStartedAt {
            guard now.timeIntervalSince(silenceStart) >= Self.micSilenceReRouteDelaySeconds else { return }
            let runningUIDs = await Task.detached(priority: .utility) {
                CoreAudioMeetingAudioSignalSource.runningInputDeviceUIDs()
            }.value
            await evaluateAutoMicrophoneSwitch(runningDeviceUIDs: runningUIDs, micIsSilent: true)
        } else {
            micSilenceStartedAt = now
        }
    }

    private func evaluateAutoMicrophoneSwitch(
        runningDeviceUIDs: [String],
        micIsSilent: Bool
    ) async {
        let settings = SettingsManager.shared
        guard isRecording,
              !isPaused,
              !settings.meetingUseSelectedMicrophone,
              !isEvaluatingAutoMicrophoneSwitch
        else {
            return
        }

        if let lastSwitch = lastAutoMicrophoneSwitchAt,
           Date().timeIntervalSince(lastSwitch) < Self.autoMicrophoneSwitchCooldownSeconds {
            return
        }

        let previousRunning = lastObservedRunningInputUIDs
        lastObservedRunningInputUIDs = Set(runningDeviceUIDs)

        isEvaluatingAutoMicrophoneSwitch = true
        defer { isEvaluatingAutoMicrophoneSwitch = false }

        guard let target = await AudioInputDeviceManager.resolveAutoSwitchMeetingMicrophone(
            using: settings,
            currentMicrophoneUID: activeMicrophoneUID,
            previousRunningDeviceUIDs: previousRunning,
            currentRunningDeviceUIDs: runningDeviceUIDs,
            micIsSilent: micIsSilent
        ),
        isRecording,
        !isPaused,
        !settings.meetingUseSelectedMicrophone,
        target.id != activeMicrophoneUID
        else {
            return
        }

        lastAutoMicrophoneSwitchAt = Date()
        micSilenceStartedAt = nil
        activeMicrophoneUID = target.id
        activeMicrophoneName = target.name
        activeMicrophoneUsesSystemDefault = target.isSystemDefault
        lastObservedRunningInputUIDs.insert(target.id)
        log.notice("Auto-routing meeting microphone to active input silent_trigger=\(micIsSilent, privacy: .public)")
        engine?.switchMicrophoneInput(to: target.id)
    }

    private func recoveredEndDate(for entry: MeetingEntry, url: URL) -> Date {
        if let endedAt = entry.endedAt {
            return endedAt
        }

        if let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
           let modifiedAt = values.contentModificationDate,
           modifiedAt >= entry.startedAt {
            return modifiedAt
        }

        return max(entry.startedAt, Date())
    }
}

private final class ImportedSpansBox: @unchecked Sendable {
    private let lock = NSLock()
    private var spans: [MeetingUtteranceSpan] = []

    func append(_ span: MeetingUtteranceSpan) {
        lock.lock()
        spans.append(span)
        lock.unlock()
    }

    func snapshot() -> [MeetingUtteranceSpan] {
        lock.lock()
        defer { lock.unlock() }
        return spans
    }
}

/// Adapts a precomputed `MeetingOfflineDiarizer.Timeline` to
/// `MeetingSpeakerAttributing` for imported audio files so `MeetingStreamingTranscriber`
/// splits turns at word granularity using global VBx clusters.
private final class MeetingOfflineTimelineAttributor: MeetingSpeakerAttributing, @unchecked Sendable {
    private let timeline: MeetingOfflineDiarizer.Timeline
    private let rawToSpeaker: [String: MeetingSpeaker]
    let rawKeyToStorageKey: [String: String]

    init(timeline: MeetingOfflineDiarizer.Timeline, youSpeakerKey: String?) {
        self.timeline = timeline

        // Order speaker IDs deterministically by first segment appearance.
        var orderedRawIDs: [String] = []
        var seen = Set<String>()
        for segment in timeline.segments.sorted(by: { $0.startTimeSeconds < $1.startTimeSeconds }) {
            if seen.insert(segment.speakerId).inserted {
                orderedRawIDs.append(segment.speakerId)
            }
        }

        var map: [String: MeetingSpeaker] = [:]
        var storageMap: [String: String] = [:]
        var participantCount = 0
        for rawID in orderedRawIDs {
            if rawID == youSpeakerKey {
                map[rawID] = .you
                storageMap[rawID] = MeetingSpeaker.you.storageKey
            } else {
                let speaker: MeetingSpeaker = .participant(id: "SPEAKER_\(participantCount)")
                participantCount += 1
                map[rawID] = speaker
                storageMap[rawID] = speaker.storageKey
            }
        }
        self.rawToSpeaker = map
        self.rawKeyToStorageKey = storageMap
    }

    func feedAudio(_ samples: [Float]) {}

    func dominantMeetingSpeaker(from startTime: Float, to endTime: Float, fallback: MeetingSpeaker) -> MeetingSpeaker {
        guard let rawID = timeline.dominantSpeakerID(from: startTime, to: endTime) else {
            return fallback
        }
        return rawToSpeaker[rawID] ?? fallback
    }

    func speakerProbabilities(from startTime: Float, to endTime: Float) -> [MeetingSpeaker: Float] {
        let dist = timeline.speakerDistribution(from: startTime, to: endTime)
        var scores: [MeetingSpeaker: Float] = [:]
        for (rawID, weight) in dist where weight > 0 {
            if let mapped = rawToSpeaker[rawID] {
                scores[mapped, default: 0] += weight
            }
        }
        return scores
    }

    func cleanup() {}
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
