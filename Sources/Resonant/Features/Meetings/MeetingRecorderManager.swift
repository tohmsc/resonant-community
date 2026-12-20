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
    struct RecoveredSessionRecord: Sendable, Equatable {
        let id: UUID
        let startedAt: Date
        let endedAt: Date
        let markdownPath: String
        let syncUpdatedAt: Date?
        let sourceDeviceID: String?
        let deletionEpoch: UInt64?
    }

    struct RecoveryResult: Sendable, Equatable {
        var recoveredCount = 0
        var missingCount = 0
        var recoveredWordCount = 0
        var recoveredSessionIDs: [UUID] = []
        var recoveredSessions: [RecoveredSessionRecord] = []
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
    /// Durable persistence handler returning whether metadata + archive Markdown succeeded;
    /// when `false`, active JSONL is preserved for orphan recovery.
    var onSessionEndedDidPersist: ((CompletedMeetingSession) async -> Bool)?
    /// Optional durable-outcome callback for `importAudioFile(...)`. When set, its return value
    /// determines whether `importAudioFile` succeeded (false retains staging audio & retry state).
    var onImportSessionEnded: ((CompletedMeetingSession) async -> Bool)?
    var onError: ((String) -> Void)?
    var onWarning: ((String) -> Void)?
    var onMicrophoneSilent: ((String) -> Void)?
    var onMicrophoneRecovered: (() -> Void)?
    var onSystemAudioSilent: ((MeetingSystemAudioIssueReason) -> Void)?
    var onSystemAudioRecovered: (() -> Void)?
    var onSystemAudioTransportDetected: ((MeetingAudioTransport) -> Void)?
    var onActiveSpeakerLifecycleHint: ((MeetingActiveSpeakerObserver.LifecycleHint) -> Void)?
    /// Fired whenever meeting capture lifecycle transitions back to idle (startup failure,
    /// cancellation, discard, session end, or audio import completion).
    var onCaptureStateBecameIdle: (() -> Void)?

    #if DEBUG
    /// Optional test hook invoked immediately after `lifecycle.beginStartingSession()`
    /// while `isStartingSession == true`.
    var debugOnStartSessionEntered: (@Sendable () async -> Void)?

    /// Places the lifecycle into a synthetic recording state for unit tests without touching audio hardware.
    func debugBeginSyntheticRecordingForTesting(sessionID: UUID = UUID(), startedAt: Date = Date()) {
        let info = MeetingSessionInfo(
            id: sessionID,
            startedAt: startedAt,
            detectedApp: nil,
            suggestedTitle: "Synthetic Test Meeting",
            captureContext: nil,
            captureMode: .onlineCall,
            transcriptionBackendAtStart: "local",
            jsonlRelativePath: "meetings/\(sessionID.uuidString).jsonl",
            jsonlURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("\(sessionID.uuidString).jsonl"),
            selectedTemplateID: nil
        )
        lifecycle.markRecordingStarted(info)
    }

    /// Sets the elapsed time the pill and companion show, for captures and tests.
    func debugSetDisplayedElapsedForTesting(_ seconds: TimeInterval) {
        displayedElapsedSeconds = seconds
    }

    /// Installs a caller-constructed `MeetingSessionInfo` as the active recording session for tests.
    func debugInstallActiveSession(_ session: MeetingSessionInfo) {
        lifecycle.markRecordingStarted(session)
    }
    #endif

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
    private var sessionStartGeneration: UInt64 = 0
    private var inFlightOrphanAudioSweepID: UUID?
    private var inFlightOrphanAudioSweepTask: Task<Void, Never>?
    private(set) var activeMicrophoneUID: String?
    private(set) var activeMicrophoneName: String?
    private(set) var activeSystemAudioDeviceName: String?
    private(set) var activeMicrophoneUsesSystemDefault = true
    private(set) var lastUtteranceAt: Date?
    private(set) var systemAudioSilentSince: Date?
    private(set) var systemAudioStatus = "System audio"
    private(set) var captureMode: MeetingCaptureMode = .onlineCall
    private(set) var isPaused = false
    private(set) var pausedDurationSeconds: TimeInterval = 0
    private(set) var selectedTemplateID: String?
    private(set) var displayedElapsedSeconds: TimeInterval = 0
    private(set) var screenShareActive = false
    private(set) var screenCaptureUserPaused = false
    private(set) var screenSharePresenter: String?
    private(set) var liveScreenScenes: [MeetingScreenScene] = []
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
        let segmentStart = segmentRecordingStartedAt ?? start
        let activePause = isPaused ? (pauseStartedAt.map { max(0, now.timeIntervalSince($0)) } ?? 0) : 0
        let segmentElapsed = max(0, now.timeIntervalSince(segmentStart) - pausedDurationSeconds - activePause)
        return priorRecordedSeconds + segmentElapsed
    }

    var isSystemAudioSilent: Bool {
        systemAudioSilentSince != nil
    }

    var isSystemAudioQuietOrSilent: Bool {
        if systemAudioSilentSince != nil { return true }
        guard let lastSystemAudibleAt else { return false }
        return Date().timeIntervalSince(lastSystemAudibleAt) >= MeetingAutoStopEvaluator.silentCallSpeechGrace
    }

    func secondsOfContinuousSilence(now: Date = Date()) -> TimeInterval? {
        guard isRecording, !isPaused, let lastActivity = lastContinuousAudioActivityAt else {
            return nil
        }
        return max(0, now.timeIntervalSince(lastActivity))
    }

    /// Seconds elapsed since the last recognized utterance or >=2s of sustained mic/system audio.
    /// Single-frame notification dings do not advance `lastSustainedSpeechOrAudioAt`.
    func secondsOfSustainedSilence(now: Date = Date()) -> TimeInterval? {
        guard isRecording, !isPaused else { return nil }
        let latestActivity: Date?
        switch (lastSustainedSpeechOrAudioAt, lastUtteranceAt) {
        case let (audio?, utterance?):
            latestActivity = max(audio, utterance)
        case let (audio?, nil):
            latestActivity = audio
        case let (nil, utterance?):
            latestActivity = utterance
        case (nil, nil):
            latestActivity = nil
        }
        guard let latestActivity else { return nil }
        return max(0, now.timeIntervalSince(latestActivity))
    }

    /// Seconds elapsed since the user's microphone last had a recognized `.you` utterance or >=2s of sustained mic audio.
    func secondsOfSustainedMicSilence(now: Date = Date()) -> TimeInterval? {
        guard isRecording, !isPaused else { return nil }
        let latestActivity: Date?
        switch (lastSustainedMicAudioAt, lastMicUtteranceAt) {
        case let (audio?, utterance?):
            latestActivity = max(audio, utterance)
        case let (audio?, nil):
            latestActivity = audio
        case let (nil, utterance?):
            latestActivity = utterance
        case (nil, nil):
            latestActivity = nil
        }
        guard let latestActivity else { return nil }
        return max(0, now.timeIntervalSince(latestActivity))
    }

    func secondsSinceLastUtterance(now: Date = Date()) -> TimeInterval? {
        guard let lastUtteranceAt else { return nil }
        return max(0, now.timeIntervalSince(lastUtteranceAt))
    }

    func secondsSinceLastMicUtterance(now: Date = Date()) -> TimeInterval? {
        guard let lastMicUtteranceAt else { return nil }
        return max(0, now.timeIntervalSince(lastMicUtteranceAt))
    }

    // MARK: - Private

    private var engine: MeetingTranscriptionEngine?
    private var sessionWriter: MeetingSessionWriter?
    private var utteranceAppendContinuation: AsyncStream<MeetingUtterance>.Continuation?
    private var utteranceAppendTask: Task<Void, Never>?
    private var audioRecorder: MeetingAudioRecorder?
    private var elapsedTimerTask: Task<Void, Never>?
    private var lifecycle = MeetingSessionLifecycle()
    private var finalizationWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private let lingeringTranscriberTasksCount = OSAllocatedUnfairLock(initialState: 0)
    var hasUnexitedBackgroundInferenceTasks: Bool {
        lingeringTranscriberTasksCount.withLock { $0 > 0 }
    }
    private var workspaceClearPrepared = false
    private var pauseStartedAt: Date?
    private var pauseStartedUptime: TimeInterval?
    private var startupCompletedPauseIntervals: [(start: TimeInterval, end: TimeInterval)] = []
    private var isMicMutedForDictation = false
    private(set) var lastMicUtteranceAt: Date?
    private var lastSystemAudibleAt: Date?
    private var lastContinuousAudioActivityAt: Date?
    private var lastSustainedSpeechOrAudioAt: Date?
    private var lastSustainedMicAudioAt: Date?
    private var consecutiveSystemActiveTicks = 0
    private var consecutiveMicActiveTicks = 0
    private var engineHasStarted = false
    private var sessionRecordsSavedAudio = false
    private var activeSpeakerObserver: MeetingActiveSpeakerObserver?
    private var screenContextObserver: MeetingScreenContextObserver?
    private let liveEchoFilter = MeetingLiveEchoFilter()
    private var runningInputSignalSource: CoreAudioMeetingAudioSignalSource?
    private var microphoneAutoRouteTask: Task<Void, Never>?
    private var lastObservedRunningInputUIDs: Set<String> = []
    private var lastAutoMicrophoneSwitchAt: Date?
    private var micSilenceStartedAt: Date?
    private var isEvaluatingAutoMicrophoneSwitch = false
    private var priorRecordedSeconds: TimeInterval = 0
    private var segmentRecordingStartedAt: Date?
    private var priorUtteranceCount = 0
    private var priorSpeakerAliases: MeetingSpeakerAliasMap = [:]
    private var priorAudioURL: URL?
    private var priorScreenScenes: [MeetingScreenScene] = []
    private var isContinuationSession = false
    private var continuationIsOfflineSyncOnly = false
    private var continuationPriorDeletionEpoch: UInt64?
    private var continuationPriorSyncUpdatedAt: Date?
    private var continuationPriorSourceDeviceID: String?

    private func resetContinuationState() {
        priorRecordedSeconds = 0
        segmentRecordingStartedAt = nil
        priorUtteranceCount = 0
        priorSpeakerAliases = [:]
        priorAudioURL = nil
        priorScreenScenes = []
        isContinuationSession = false
        continuationIsOfflineSyncOnly = false
        continuationPriorDeletionEpoch = nil
        continuationPriorSyncUpdatedAt = nil
        continuationPriorSourceDeviceID = nil
    }

    private static let autoSwitchMicActiveThreshold: Float = 0.005
    private static let micSilenceReRouteDelaySeconds: TimeInterval = 6
    private static let autoMicrophoneSwitchCooldownSeconds: TimeInterval = 3

    struct ImportPipelineOverrides: Sendable {
        var makeBackend: @Sendable (MeetingBackendKind) throws -> any MeetingTranscriptionBackend
        var makeVAD: (@Sendable () async throws -> any MeetingVADProvider)?
        var decodeAudio: @Sendable (URL) throws -> AsyncThrowingStream<AVAudioPCMBuffer, Error>
        var audioDuration: @Sendable (URL) throws -> TimeInterval
        var makeDiarizer: @Sendable (URL) async -> (any MeetingSpeakerAttributing)?
    }

    var importOverridesForTesting: ImportPipelineOverrides?
    var finalizeTeardownPolicyForTesting: MeetingTranscriptionEngine.TeardownPolicy = .finalize()
    var terminationTeardownPolicyForTesting: MeetingTranscriptionEngine.TeardownPolicy = .applicationTermination()
    var beforeOrphanRecoveryDatabaseWriteForTesting: (@MainActor (UUID) async -> Void)?
    var sessionWriterForTesting: MeetingSessionWriter? { sessionWriter }
    var engineForTesting: MeetingTranscriptionEngine? { engine }

    func beginRecordingForTesting(sessionID: UUID = UUID()) {
        let info = MeetingSessionInfo(
            id: sessionID,
            startedAt: Date(),
            detectedApp: nil,
            suggestedTitle: "Test Meeting",
            captureContext: nil,
            captureMode: .onlineCall,
            transcriptionBackendAtStart: "parakeet",
            jsonlRelativePath: "",
            jsonlURL: AppSupportPaths.resonantRoot()
        )
        lifecycle.markRecordingStarted(info)
    }

    func waitForFinalization() async {
        guard isFinalizing else { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard isFinalizing else {
                    continuation.resume()
                    return
                }
                finalizationWaiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finalizationWaiters.removeValue(forKey: waiterID)?.resume()
            }
        }
    }

    private func resumeFinalizationWaiters() {
        let waiters = finalizationWaiters
        finalizationWaiters.removeAll()
        for continuation in waiters.values {
            continuation.resume()
        }
    }

    func configureForStopTesting(
        sessionID: UUID = UUID(),
        writer: MeetingSessionWriter,
        engine: MeetingTranscriptionEngine
    ) -> Bool {
        guard lifecycle.beginStartingSession() else { return false }
        let info = MeetingSessionInfo(
            id: sessionID,
            startedAt: Date(),
            detectedApp: nil,
            suggestedTitle: "Test Meeting",
            captureContext: nil,
            captureMode: .onlineCall,
            transcriptionBackendAtStart: "parakeet",
            jsonlRelativePath: "",
            jsonlURL: AppSupportPaths.resonantRoot()
        )
        lifecycle.markRecordingStarted(info)
        lifecycle.finishStartingSession()
        sessionWriter = writer
        startUtteranceAppendQueue(for: writer)
        engine.onUtterance = { [weak self] utterance in
            guard let self else { return }
            self.liveUtterances.append(utterance)
            self.utteranceAppendContinuation?.yield(utterance)
        }
        self.engine = engine
        return true
    }

    private let log = Logger.resonant("MeetingRecorderManager")

    // MARK: - Init

    init() {}

    // MARK: - Session Lifecycle

    func seedNotepadForSessionStart(
        initialLiveNotes: String,
        initialPostMeetingNotes: String,
        initialBookmarks: [MeetingBookmark] = []
    ) {
        notepad.onChange = nil
        notepad.clear()
        if !initialLiveNotes.isEmpty || !initialPostMeetingNotes.isEmpty {
            notepad.replace(
                liveNotes: initialLiveNotes,
                postMeetingNotes: initialPostMeetingNotes
            )
        }
        if !initialBookmarks.isEmpty {
            notepad.bookmarks = initialBookmarks
        }
    }

    private func notifyCaptureStateIdleIfNeeded() {
        if !lifecycle.isRecording && !lifecycle.isStartingSession && !lifecycle.isFinalizing && !lifecycle.isDiscarding {
            onCaptureStateBecameIdle?()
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
        continuation: MeetingContinuationSeed? = nil,
        shouldContinue: @escaping @MainActor @Sendable () -> Bool = { true }
    ) async {
        guard !workspaceClearPrepared, shouldContinue() else { return }
        guard lifecycle.beginStartingSession() else { return }
        sessionStartGeneration &+= 1
        defer {
            lifecycle.finishStartingSession()
            notifyCaptureStateIdleIfNeeded()
        }
        while let sweepTask = inFlightOrphanAudioSweepTask {
            await sweepTask.value
        }
        guard !workspaceClearPrepared, shouldContinue(), !Task.isCancelled else {
            lifecycle.markStartFailed()
            return
        }
        #if DEBUG
        if let hook = debugOnStartSessionEntered {
            await hook()
        }
        guard !workspaceClearPrepared, shouldContinue(), !Task.isCancelled else {
            lifecycle.markStartFailed()
            return
        }
        #endif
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
        let effectiveStartedAt = continuation?.originalStartedAt ?? now
        let isContinuation = continuation != nil
        let initialPriorUtterances = continuation?.priorUtterances ?? []
        let sessionStartedUptime = ProcessInfo.processInfo.systemUptime
        let transcriptionBackendAtStart = SettingsManager.shared.meetingTranscriptionBackend.rawValue
        let resolvedCaptureMode = captureModeOverride ?? MeetingCaptureMode.resolve(
            detectedApp: detectedApp,
            captureContext: captureContext
        )

        // Create JSONL writer
        let writer: MeetingSessionWriter
        do {
            writer = try MeetingSessionWriter(sessionID: sessionID, initialUtterances: initialPriorUtterances)
        } catch {
            log.error("Failed to create session writer: \(error.localizedDescription)")
            onError?("Could not start meeting recording.")
            return
        }
        sessionWriter = writer
        startUtteranceAppendQueue(for: writer)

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
            resetContinuationState()
            await drainUtteranceAppendQueue()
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
            startedAt: effectiveStartedAt,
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
            selectedTemplateID: selectedTemplateID,
            isContinuation: isContinuation,
            isOfflineSyncOnly: continuation?.isOfflineSyncOnly == true,
            priorDeletionEpoch: continuation?.priorDeletionEpoch,
            priorSyncUpdatedAt: continuation?.priorSyncUpdatedAt,
            priorSourceDeviceID: continuation?.priorSourceDeviceID
        )

        isContinuationSession = isContinuation
        continuationIsOfflineSyncOnly = continuation?.isOfflineSyncOnly == true
        continuationPriorDeletionEpoch = continuation?.priorDeletionEpoch
        continuationPriorSyncUpdatedAt = continuation?.priorSyncUpdatedAt
        continuationPriorSourceDeviceID = continuation?.priorSourceDeviceID
        segmentRecordingStartedAt = now
        priorRecordedSeconds = continuation?.priorRecordedSeconds ?? 0
        priorUtteranceCount = initialPriorUtterances.count
        priorSpeakerAliases = continuation?.priorSpeakerAliases ?? [:]
        priorAudioURL = continuation?.priorAudioURL
        priorScreenScenes = continuation?.priorScreenScenes ?? []

        lifecycle.markRecordingStarted(info)
        liveUtterances = Array(initialPriorUtterances.suffix(Self.liveUtteranceLimit))
        activeMicrophoneUID = nil
        activeMicrophoneName = nil
        activeSystemAudioDeviceName = nil
        activeMicrophoneUsesSystemDefault = true
        lastUtteranceAt = nil
        lastMicUtteranceAt = nil
        systemAudioSilentSince = nil
        lastSustainedSpeechOrAudioAt = nil
        lastSustainedMicAudioAt = nil
        consecutiveSystemActiveTicks = 0
        consecutiveMicActiveTicks = 0
        captureMode = resolvedCaptureMode
        systemAudioStatus = resolvedCaptureMode == .room ? "Room audio" : "System audio"
        isPaused = false
        pausedDurationSeconds = 0
        pauseStartedAt = nil
        pauseStartedUptime = nil
        startupCompletedPauseIntervals = []
        engineHasStarted = false
        displayedElapsedSeconds = priorRecordedSeconds
        self.selectedTemplateID = selectedTemplateID
        liveEchoFilter.reset()
        liveAudioMeter.reset()
        seedNotepadForSessionStart(
            initialLiveNotes: initialLiveNotes,
            initialPostMeetingNotes: initialPostMeetingNotes,
            initialBookmarks: continuation?.priorBookmarks ?? []
        )

        // Start transcription engine
        let transcriptionEngine = MeetingTranscriptionEngine()
        transcriptionEngine.onUtterance = { [weak self] utterance in
            guard let self else { return }
            if resolvedCaptureMode == .onlineCall {
                if utterance.speaker == .you {
                    if self.liveEchoFilter.shouldSuppressMicUtterance(utterance) {
                        return
                    }
                } else {
                    self.liveEchoFilter.recordSystemUtterance(utterance)
                }
            }
            let utteranceAt = Date()
            self.lastUtteranceAt = utteranceAt
            self.lastSustainedSpeechOrAudioAt = utteranceAt
            if utterance.speaker == .you {
                self.lastMicUtteranceAt = utteranceAt
                self.lastSustainedMicAudioAt = utteranceAt
            }
            self.liveUtterances.append(utterance)
            self.log.info("Live meeting utterance appended speaker=\(utterance.speaker.storageKey, privacy: .public) words=\(utterance.text.split(separator: " ").count, privacy: .public) live_count=\(self.liveUtterances.count, privacy: .public)")
            let limit = Self.liveUtteranceLimit
            if self.liveUtterances.count > limit {
                self.liveUtterances.removeFirst(self.liveUtterances.count - limit)
            }
            self.utteranceAppendContinuation?.yield(utterance)
        }
        transcriptionEngine.onFatalError = { [weak self] message in
            self?.onError?(message)
        }
        transcriptionEngine.onSystemAudioSilent = { [weak self] reason in
            if self?.systemAudioSilentSince == nil {
                self?.systemAudioSilentSince = Date()
            }
            self?.onSystemAudioSilent?(reason)
        }
        transcriptionEngine.onSystemAudioRecovered = { [weak self] in
            self?.systemAudioSilentSince = nil
            self?.onSystemAudioRecovered?()
        }
        transcriptionEngine.onSystemAudioSourceChanged = { [weak self] name in
            self?.activeSystemAudioDeviceName = name
        }
        transcriptionEngine.onWarning = { [weak self] message in
            self?.onWarning?(message)
        }
        transcriptionEngine.onMicrophoneSilent = { [weak self] message in
            self?.onMicrophoneSilent?(message)
        }
        transcriptionEngine.onMicrophoneRecovered = { [weak self] in
            self?.onMicrophoneRecovered?()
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
                baseMediaOffsetSeconds: continuation?.effectiveBaseMediaOffsetSeconds ?? 0,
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
            transcriptionEngine.setMicMutedForDictation(isMicMutedForDictation)
            if workspaceClearPrepared || !shouldContinue() {
                await discardSession()
                return
            }
            if let transport = transcriptionEngine.systemTransport {
                systemAudioStatus = transport.displayLabel
                onSystemAudioTransportDetected?(transport)
            }
            activeSystemAudioDeviceName = transcriptionEngine.systemOutputDeviceName
        } catch {
            let shouldReportFailure = shouldContinue() && !workspaceClearPrepared
            let hadPriorContinuation = isContinuationSession || !priorScreenScenes.isEmpty
            log.error("Failed to start transcription: \(error.localizedDescription)")
            lifecycle.markStartFailed()
            resetContinuationState()
            stopMicrophoneAutoRoutingMonitor()
            activeMicrophoneUID = nil
            activeMicrophoneName = nil
            activeSystemAudioDeviceName = nil
            activeMicrophoneUsesSystemDefault = true
            lastUtteranceAt = nil
            lastMicUtteranceAt = nil
            systemAudioSilentSince = nil
            systemAudioStatus = "System audio"
            captureMode = .onlineCall
            isPaused = false
            isMicMutedForDictation = false
            lastSystemAudibleAt = nil
            lastContinuousAudioActivityAt = nil
            lastSustainedSpeechOrAudioAt = nil
            lastSustainedMicAudioAt = nil
            consecutiveSystemActiveTicks = 0
            consecutiveMicActiveTicks = 0
            pausedDurationSeconds = 0
            pauseStartedAt = nil
            pauseStartedUptime = nil
            startupCompletedPauseIntervals = []
            engineHasStarted = false
            sessionRecordsSavedAudio = false
            activeSpeakerObserver?.stop()
            activeSpeakerObserver = nil
            screenContextObserver?.discardAndCleanup(deleteSessionDirectory: !hadPriorContinuation)
            screenContextObserver = nil
            screenShareActive = false
            screenSharePresenter = nil
            liveScreenScenes = []
            self.selectedTemplateID = nil
            displayedElapsedSeconds = 0
            liveEchoFilter.reset()
            liveAudioMeter.reset()
            _ = await transcriptionEngine.teardown(
                policy: .discard(),
                onLingeringTasksRegistered: { [lingeringTranscriberTasksCount] in
                    lingeringTranscriberTasksCount.withLock { $0 += 1 }
                },
                onLingeringTasksExited: { [lingeringTranscriberTasksCount] in
                    lingeringTranscriberTasksCount.withLock { $0 = max(0, $0 - 1) }
                }
            )
            engine = nil
            await drainUtteranceAppendQueue()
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
            observer.onLifecycleHint = { [weak self] hint in
                Task { @MainActor [weak self] in
                    self?.onActiveSpeakerLifecycleHint?(hint)
                }
            }
            observer.start(
                detectedApp: detectedApp,
                browserURL: captureContext?.conferencingURL
            )
            activeSpeakerObserver = observer
        } else {
            activeSpeakerObserver = nil
        }

        screenShareActive = false
        screenCaptureUserPaused = false
        screenSharePresenter = nil
        liveScreenScenes = priorScreenScenes
        let screenObserver = MeetingScreenContextObserver(
            sessionID: sessionID,
            settingsManager: SettingsManager.shared,
            elapsedProvider: { [weak self] in
                self?.effectiveRecordingElapsed() ?? 0
            },
            detectedAppProvider: { [weak self] in
                self?.activeSession?.detectedApp
            },
            browserURLProvider: { [weak self] in
                self?.activeSession?.captureContext?.conferencingURL
            },
            onScenesUpdated: { [weak self] scenes, isSharing, presenter in
                guard let self else { return }
                let merged = MeetingScreenContextAnalyzer.mergeScenes(
                    prior: self.priorScreenScenes,
                    incoming: scenes
                )
                let changed = self.liveScreenScenes != merged
                    || self.screenShareActive != isSharing
                    || self.screenSharePresenter != presenter
                self.liveScreenScenes = merged
                self.screenShareActive = isSharing
                self.screenSharePresenter = presenter
                if changed {
                    NotificationCenter.default.post(name: .meetingScreenContextChanged, object: nil)
                }
            }
        )
        screenObserver.setPaused(isPaused)
        screenObserver.start()
        screenContextObserver = screenObserver

        // Elapsed timer for live pill & companion header
        let initialActivityNow = Date()
        lastSystemAudibleAt = initialActivityNow
        lastContinuousAudioActivityAt = initialActivityNow
        lastSustainedSpeechOrAudioAt = initialActivityNow
        lastSustainedMicAudioAt = initialActivityNow
        consecutiveSystemActiveTicks = 0
        consecutiveMicActiveTicks = 0
        elapsedTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isRecording else { break }
                if !self.isPaused {
                    let tickNow = Date()
                    self.displayedElapsedSeconds = self.effectiveRecordingElapsed(now: tickNow)
                    if let engine = self.engine {
                        if engine.systemLevel > 0.005 {
                            self.lastSystemAudibleAt = tickNow
                            self.lastContinuousAudioActivityAt = tickNow
                        }
                        if engine.micLevel > 0.01 {
                            self.lastContinuousAudioActivityAt = tickNow
                        }
                        if engine.systemLevel > 0.008 {
                            self.consecutiveSystemActiveTicks += 1
                            if self.consecutiveSystemActiveTicks >= 2 {
                                self.lastSustainedSpeechOrAudioAt = tickNow
                            }
                        } else {
                            self.consecutiveSystemActiveTicks = 0
                        }
                        if engine.micLevel > 0.015 {
                            self.consecutiveMicActiveTicks += 1
                            if self.consecutiveMicActiveTicks >= 2 {
                                self.lastSustainedSpeechOrAudioAt = tickNow
                                self.lastSustainedMicAudioAt = tickNow
                            }
                        } else {
                            self.consecutiveMicActiveTicks = 0
                        }
                    }
                    await self.checkSilentMicrophoneAutoReRouteIfNeeded()
                } else {
                    self.micSilenceStartedAt = nil
                    self.consecutiveSystemActiveTicks = 0
                    self.consecutiveMicActiveTicks = 0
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
        consecutiveSystemActiveTicks = 0
        consecutiveMicActiveTicks = 0
        displayedElapsedSeconds = effectiveRecordingElapsed()
        engine?.setPaused(true)
        activeSpeakerObserver?.setPaused(true, uptime: nowUptime)
        screenContextObserver?.setPaused(true)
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
        let resumedNow = Date()
        lastSystemAudibleAt = resumedNow
        lastContinuousAudioActivityAt = resumedNow
        lastSustainedSpeechOrAudioAt = resumedNow
        lastSustainedMicAudioAt = resumedNow
        consecutiveSystemActiveTicks = 0
        consecutiveMicActiveTicks = 0
        displayedElapsedSeconds = effectiveRecordingElapsed(now: resumedNow)
        engine?.setPaused(false)
        activeSpeakerObserver?.setPaused(false, uptime: nowUptime)
        screenContextObserver?.setPaused(false)
        liveAudioMeter.setPaused(false)
        log.info("Meeting recording resumed")
    }

    func setMicMutedForDictation(_ muted: Bool) {
        isMicMutedForDictation = muted
        engine?.setMicMutedForDictation(muted)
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

    func setScreenCaptureUserPaused(_ paused: Bool) {
        screenCaptureUserPaused = paused
        screenContextObserver?.setUserPaused(paused)
        NotificationCenter.default.post(name: .meetingScreenContextChanged, object: nil)
    }

    func captureScreenNow(label: String? = nil) async -> MeetingScreenContextObserver.CaptureNowOutcome {
        guard isRecording else {
            return MeetingScreenContextObserver.CaptureNowOutcome(
                ok: false,
                scene: nil,
                error: "Start recording a meeting first to capture its screen."
            )
        }
        guard let observer = screenContextObserver else {
            return MeetingScreenContextObserver.CaptureNowOutcome(
                ok: false,
                scene: nil,
                error: "Screen context observer is unavailable."
            )
        }
        return await observer.captureNow(label: label)
    }

    func updateActiveTitle(_ title: String?) {
        _ = lifecycle.updateActiveTitle(title)
    }

    func selectTemplate(_ templateID: String?) {
        selectedTemplateID = templateID
        _ = lifecycle.updateActiveTemplateID(templateID)
    }

    func endSession(forTermination: Bool = false) async {
        let stopDate = Date()
        let finalElapsedAtStop = effectiveRecordingElapsed(now: stopDate)
        guard let session = lifecycle.beginEndingSession() else {
            // Defensive cleanup even if state is inconsistent
            notifyCaptureStateIdleIfNeeded()
            return
        }
        defer { resumeFinalizationWaiters() }

        if isPaused, let pauseStartedAt {
            pausedDurationSeconds += max(0, stopDate.timeIntervalSince(pauseStartedAt))
        }
        let totalPaused = pausedDurationSeconds
        let currentTemplateID = session.selectedTemplateID ?? selectedTemplateID
        let wasContinuation = isContinuationSession
        let capturedContinuationIsOfflineSyncOnly = continuationIsOfflineSyncOnly
        let capturedContinuationPriorDeletionEpoch = continuationPriorDeletionEpoch ?? session.priorDeletionEpoch
        let capturedContinuationPriorSyncUpdatedAt = continuationPriorSyncUpdatedAt ?? session.priorSyncUpdatedAt
        let capturedContinuationPriorSourceDeviceID = continuationPriorSourceDeviceID ?? session.priorSourceDeviceID
        let segmentStart = segmentRecordingStartedAt ?? stopDate
        let capturedPriorSeconds = priorRecordedSeconds
        let capturedPriorUtteranceCount = priorUtteranceCount
        let capturedPriorAliases = priorSpeakerAliases
        let capturedPriorAudioURL = priorAudioURL
        let capturedPriorScreenScenes = priorScreenScenes
        resetContinuationState()

        // Stop elapsed timer, active-speaker observer & auto-routing monitor
        let uiObservations = activeSpeakerObserver?.stopAndSnapshot() ?? []
        activeSpeakerObserver = nil
        let segmentScreenScenes = screenContextObserver?.stopAndSnapshot(
            finalElapsedSeconds: finalElapsedAtStop
        ) ?? liveScreenScenes
        let capturedScreenScenes = MeetingScreenContextAnalyzer.mergeScenes(
            prior: capturedPriorScreenScenes,
            incoming: segmentScreenScenes
        )
        screenContextObserver = nil
        screenShareActive = false
        screenCaptureUserPaused = false
        screenSharePresenter = nil
        liveScreenScenes = []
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

        // Teardown transcription engine (strict order: drain accepted speech before closing writer)
        let teardownReport: MeetingTranscriptionEngine.TeardownReport
        if let transcriptionEngine = engine {
            let policy = forTermination ? terminationTeardownPolicyForTesting : finalizeTeardownPolicyForTesting
            teardownReport = await transcriptionEngine.teardown(
                policy: policy,
                awaitResourceRelease: forTermination,
                onLingeringTasksRegistered: { [lingeringTranscriberTasksCount] in
                    lingeringTranscriberTasksCount.withLock { $0 += 1 }
                },
                onLingeringTasksExited: { [lingeringTranscriberTasksCount] in
                    lingeringTranscriberTasksCount.withLock { $0 = max(0, $0 - 1) }
                }
            )
        } else {
            teardownReport = MeetingTranscriptionEngine.TeardownReport(
                completedCleanly: true,
                allTranscriberTasksExited: true
            )
        }
        let utteranceSpans = engine?.utteranceSpans ?? []
        let speakerTimeline = engine?.finishedSpeakerTimeline
        engine = nil

        // Drain ordered writer queue, then close session writer and get utterances
        await drainUtteranceAppendQueue()

        // Close session writer and get utterances
        var utterances: [MeetingUtterance]
        if let writer = sessionWriter {
            utterances = await writer.close()
        } else {
            utterances = []
        }
        if teardownReport.didTruncateTranscript {
            onWarning?("Meeting transcript may be incomplete because final transcription did not finish in time.")
        }

        let expectedAudio = saveAudio && audioRecorder != nil
        let finishedRecording = await audioRecorder?.finishWithStems(retainMix: saveAudio)
        defer { finishedRecording?.cleanupStems() }
        var recordingURL = saveAudio ? finishedRecording?.mixURL : nil
        var shouldDeleteRecordingAfterSave = recordingURL != nil
        if expectedAudio && recordingURL == nil {
            // Init succeeded but finish() dropped the file — the recorder's
            // onCaptureFailed already fired for write/mix errors. This branch
            // also catches the "no samples captured" case, where the user gets
            // no warning otherwise.
            onWarning?("Meeting audio was not saved. Recording captured no audio.")
        }

        if wasContinuation,
           let priorAudio = capturedPriorAudioURL,
           FileManager.default.fileExists(atPath: priorAudio.path),
           let newMixURL = recordingURL {
            let audioDir = AppSupportPaths.resonantRoot()
                .appendingPathComponent("meetings-active/audio", isDirectory: true)
            let combinedURL = audioDir
                .appendingPathComponent("\(session.id.uuidString.lowercased())-combined.wav")
            do {
                try await Task.detached(priority: .userInitiated) {
                    try MeetingAudioRecorder.concatenateAudio(
                        existingURL: priorAudio,
                        appendingURL: newMixURL,
                        outputURL: combinedURL
                    )
                }.value
                await Self.removeFileOffMain(newMixURL)
                recordingURL = combinedURL
                shouldDeleteRecordingAfterSave = true
            } catch {
                let recoveredAudioDir = AppSupportPaths.resonantRoot()
                    .appendingPathComponent("meetings-recovered/audio", isDirectory: true)
                try? FileManager.default.createDirectory(at: recoveredAudioDir, withIntermediateDirectories: true)
                let preservedURL = recoveredAudioDir
                    .appendingPathComponent("\(session.id.uuidString.lowercased())-part-\(Int(Date().timeIntervalSince1970)).wav")
                var finalPreservedPath = newMixURL.path
                do {
                    try FileManager.default.moveItem(at: newMixURL, to: preservedURL)
                    finalPreservedPath = preservedURL.path
                } catch {
                    // Keep `newMixURL` in place if moving to `meetings-recovered/audio` fails.
                }
                log.error("Failed to concatenate continued meeting audio (\(error.localizedDescription)); preserved unmerged segment at \(finalPreservedPath, privacy: .public)")
                onWarning?("Could not append new audio to the earlier recording; keeping previous audio and preserving the new segment on disk.")
                recordingURL = nil
                shouldDeleteRecordingAfterSave = false
            }
        }

        let splitIndex = wasContinuation ? min(capturedPriorUtteranceCount, utterances.count) : 0
        let priorUtterances = Array(utterances.prefix(splitIndex))
        let newUtterances = Array(utterances.dropFirst(splitIndex))

        let droppedTargetChannel = finishedRecording?.droppedWriteChannels.contains(targetChannel) ?? false
        let refined: (utterances: [MeetingUtterance], speakerAliases: MeetingSpeakerAliasMap)
        if forTermination || newUtterances.isEmpty {
            // During app termination, skip post-meeting offline CoreML diarization so
            // C++ static destructors never race late CoreML/MPSGraph evaluations.
            speakerTimeline?.diarizer.cleanup()
            refined = (newUtterances, [:])
        } else {
            refined = await refineSpeakersAfterSession(
                sessionID: session.id,
                utterances: newUtterances,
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
        }
        // Delete temporary unmixed stems immediately after diarization completes,
        // before `onSessionEnded` clears `activeJSONLPath` or persists to disk.
        finishedRecording?.cleanupStems()

        let finalSpeakerAliases: MeetingSpeakerAliasMap
        if wasContinuation {
            let merged = MeetingContinuationSpeakerMerger.merge(
                priorUtterances: priorUtterances,
                priorAliases: capturedPriorAliases,
                newUtterances: refined.utterances,
                newAliases: refined.speakerAliases,
                captureMode: captureModeAtStop
            )
            utterances = merged.utterances
            finalSpeakerAliases = merged.speakerAliases
        } else {
            utterances = refined.utterances
            finalSpeakerAliases = refined.speakerAliases
        }

        let interSegmentGap = wasContinuation
            ? max(0, segmentStart.timeIntervalSince(session.startedAt) - capturedPriorSeconds)
            : 0

        let completed = CompletedMeetingSession(
            id: session.id,
            startedAt: session.startedAt,
            endedAt: stopDate,
            detectedApp: session.detectedApp,
            suggestedTitle: session.suggestedTitle,
            captureContext: session.captureContext,
            speakerAliases: finalSpeakerAliases,
            utterances: utterances,
            liveNotes: notepad.liveNotes,
            postMeetingNotes: notepad.postMeetingNotes,
            recordingURL: recordingURL,
            shouldDeleteRecordingAfterSave: shouldDeleteRecordingAfterSave,
            bookmarks: notepad.bookmarks,
            screenScenes: capturedScreenScenes,
            selectedTemplateID: currentTemplateID,
            pausedDurationSeconds: interSegmentGap + totalPaused,
            isOfflineSyncOnly: capturedContinuationIsOfflineSyncOnly,
            isContinuation: wasContinuation,
            priorUtteranceCount: priorUtterances.count,
            priorDeletionEpoch: capturedContinuationPriorDeletionEpoch,
            priorSyncUpdatedAt: capturedContinuationPriorSyncUpdatedAt,
            priorSourceDeviceID: capturedContinuationPriorSourceDeviceID
        )

        log.info("Meeting session ended: \(session.id.uuidString) — \(utterances.count) utterances, \(completed.wordCount) words")

        notepad.onChange = nil
        lifecycle.detachFinalizedSession()
        activeMicrophoneUID = nil
        activeMicrophoneName = nil
        activeSystemAudioDeviceName = nil
        activeMicrophoneUsesSystemDefault = true
        lastUtteranceAt = nil
        lastMicUtteranceAt = nil
        systemAudioSilentSince = nil
        systemAudioStatus = "System audio"
        captureMode = .onlineCall
        isPaused = false
        isMicMutedForDictation = false
        lastSystemAudibleAt = nil
        lastContinuousAudioActivityAt = nil
        lastSustainedSpeechOrAudioAt = nil
        lastSustainedMicAudioAt = nil
        consecutiveSystemActiveTicks = 0
        consecutiveMicActiveTicks = 0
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

        let didPersist: Bool
        if let persistHandler = onSessionEndedDidPersist {
            didPersist = await persistHandler(completed)
        } else {
            await onSessionEnded?(completed)
            didPersist = true
        }

        // Hold `isFinalizing` true through the callback so a fast restart
        // (manual or auto-detect) cannot interleave a new session with the
        // old one's persistence/UI mutations. `startMeetingRecording` gates
        // on this flag.
        lifecycle.finishFinalizingSession()
        notifyCaptureStateIdleIfNeeded()

        // Clean up JSONL only after successful finalization; preserve for recovery if archiving failed.
        if didPersist, let writer = sessionWriter {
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
        screenContextObserver?.discardAndCleanup(
            deleteSessionDirectory: !isContinuationSession && priorScreenScenes.isEmpty
        )
        screenContextObserver = nil
        screenShareActive = false
        screenCaptureUserPaused = false
        screenSharePresenter = nil
        liveScreenScenes = []
        sessionRecordsSavedAudio = false
        stopMicrophoneAutoRoutingMonitor()
        elapsedTimerTask?.cancel()
        elapsedTimerTask = nil

        let discardedEngine = engine
        discardedEngine?.onUtterance = nil
        engine = nil
        let discardedAppendContinuation = utteranceAppendContinuation
        utteranceAppendContinuation = nil
        let discardedAppendTask = utteranceAppendTask
        utteranceAppendTask = nil
        let discardedWriter = sessionWriter
        sessionWriter = nil
        let discardedRecorder = audioRecorder
        audioRecorder = nil

        notepad.onChange = nil
        liveUtterances = []
        activeMicrophoneUID = nil
        activeMicrophoneName = nil
        activeSystemAudioDeviceName = nil
        activeMicrophoneUsesSystemDefault = true
        lastUtteranceAt = nil
        lastMicUtteranceAt = nil
        systemAudioSilentSince = nil
        systemAudioStatus = "System audio"
        captureMode = .onlineCall
        isPaused = false
        isMicMutedForDictation = false
        lastSystemAudibleAt = nil
        lastContinuousAudioActivityAt = nil
        lastSustainedSpeechOrAudioAt = nil
        lastSustainedMicAudioAt = nil
        consecutiveSystemActiveTicks = 0
        consecutiveMicActiveTicks = 0
        pausedDurationSeconds = 0
        pauseStartedAt = nil
        pauseStartedUptime = nil
        startupCompletedPauseIntervals = []
        engineHasStarted = false
        selectedTemplateID = nil
        displayedElapsedSeconds = 0
        resetContinuationState()
        liveEchoFilter.reset()
        liveAudioMeter.reset()
        notepad.clear()

        if let discardedEngine {
            _ = await discardedEngine.teardown(
                policy: .discard(),
                onLingeringTasksRegistered: { [lingeringTranscriberTasksCount] in
                    lingeringTranscriberTasksCount.withLock { $0 += 1 }
                },
                onLingeringTasksExited: { [lingeringTranscriberTasksCount] in
                    lingeringTranscriberTasksCount.withLock { $0 = max(0, $0 - 1) }
                }
            )
        }

        discardedAppendContinuation?.finish()
        discardedAppendTask?.cancel()
        await discardedAppendTask?.value

        if let discardedWriter {
            _ = await discardedWriter.close()
            await discardedWriter.deleteFile()
        }
        await discardedRecorder?.discard()

        lifecycle.finishDiscardingSession()
        notifyCaptureStateIdleIfNeeded()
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
        await runTrackedOrphanAudioSweep {
            await Self.sweepOrphanedMeetingAudioDirectoryOffMain(excludingActiveSessionID: nil)
        }
    }

    func finishWorkspaceClear() {
        workspaceClearPrepared = false
    }

    // MARK: - Audio File Import

    /// Import a pre-recorded audio file and transcribe it through the meeting pipeline.
    /// When `localOnly` is `true` (e.g. offline iPhone sync), cloud transcription backends such as
    /// Deepgram are never selected and cloud credentials are never supplied.
    /// Returns `true` if the import produced a completed session, `false` on any failure.
    @discardableResult
    func importAudioFile(
        url: URL,
        captureContext: MeetingCaptureContext? = nil,
        meetingID: UUID? = nil,
        initialLiveNotes: String = "",
        initialPostMeetingNotes: String = "",
        localOnly: Bool = false,
        mobileInput: MobileTranscriptionInput? = nil
    ) async -> Bool {
        guard !workspaceClearPrepared else { return false }
        guard lifecycle.beginImport() else {
            onError?("Cannot import while a meeting is recording.")
            return false
        }
        defer {
            resumeFinalizationWaiters()
            notifyCaptureStateIdleIfNeeded()
        }

        let configuredBackend = SettingsManager.shared.meetingTranscriptionBackend
        let backendKindAtStart: MeetingBackendKind
        if localOnly && configuredBackend == .deepgram {
            let localCandidates: [MeetingBackendKind] = [.parakeet, .parakeetUltra, .nemotron35Lite, .qwen3, .cohere2Nano, .cohere2NanoANE, .cohere2, .cohere]
            guard let fallbackLocal = localCandidates.first(where: { $0.isAvailable && MeetingBackendDownloader.isDownloaded($0) }) else {
                onError?("Download a local speech model in Settings › Speech Models to transcribe iPhone recordings offline.")
                lifecycle.finishImport()
                return false
            }
            backendKindAtStart = fallbackLocal
        } else {
            backendKindAtStart = configuredBackend
        }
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

        let sessionID = meetingID ?? UUID()
        onSessionAccepted?(sessionID)
        let ownerAuthSessionID = authSessionIDForMeeting?(sessionID)
        let deepgramProvider = localOnly ? nil : deepgramCredentialsProvider?(ownerAuthSessionID)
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
            let backend: any MeetingTranscriptionBackend
            if let makeOverrideBackend = importOverridesForTesting?.makeBackend {
                backend = try makeOverrideBackend(backendKindAtStart)
            } else {
                guard MeetingBackendDownloader.isDownloaded(backendKindAtStart) else {
                    throw MeetingTranscriptionBackendError.modelNotDownloaded(backendKindAtStart)
                }
                backend = MeetingBackendFactory.make(
                    backendKindAtStart,
                    deepgramCredentialsProvider: deepgramProvider
                )
            }
            try await backend.prepare { [weak self] status in
                self?.log.info("Import backend: \(status)")
            }
            defer { Task { await backend.tearDown() } }
            var acquiredSharedVad = false
            defer {
                if acquiredSharedVad {
                    Task { await MeetingSharedModelStore.shared.releaseVadManager() }
                }
            }
            let vadProvider: any MeetingVADProvider
            if let makeOverrideVAD = importOverridesForTesting?.makeVAD {
                vadProvider = try await makeOverrideVAD()
            } else {
                let vad = try await MeetingSharedModelStore.shared.acquireVadManager()
                acquiredSharedVad = true
                vadProvider = FluidAudioVADProvider(manager: vad)
            }
            let diarizer: (any MeetingSpeakerAttributing)?
            let offlineTimeline: MeetingOfflineDiarizer.Timeline?
            let importYouKey: String?
            if let makeOverrideDiarizer = importOverridesForTesting?.makeDiarizer {
                diarizer = await makeOverrideDiarizer(url)
                offlineTimeline = nil
                importYouKey = nil
            } else {
                let preparedImport = await prepareImportDiarizer(url: url, captureContext: resolvedCaptureContext)
                diarizer = preparedImport.attributor
                offlineTimeline = preparedImport.offlineTimeline
                importYouKey = preparedImport.youSpeakerKey
            }
            defer { diarizer?.cleanup() }

            let bufferStream = try (importOverridesForTesting?.decodeAudio ?? {
                try Self.decodeAudioFileThrowing(url: $0)
            })(url)
            let importedAudioDuration = try (importOverridesForTesting?.audioDuration ?? {
                try Self.audioDuration(url: $0)
            })(url)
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
                vadProvider: vadProvider,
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
            try await transcriber.run(throwingStream: bufferStream)
            try Task.checkCancellation()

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
                liveNotes: initialLiveNotes,
                postMeetingNotes: initialPostMeetingNotes,
                recordingURL: SettingsManager.shared.meetingSaveAudio ? url : nil,
                shouldDeleteRecordingAfterSave: false,
                isOfflineSyncOnly: localOnly,
                mobileInput: mobileInput
            )

            log.info("Import complete: \(utterances.count) utterances, \(completed.wordCount) words")
            didDeliverEnded = true
            let didPersist: Bool
            if let onImportSessionEnded {
                didPersist = await onImportSessionEnded(completed)
            } else {
                await onSessionEnded?(completed)
                didPersist = true
            }

            // Match live session finalization: keep the lifecycle gate closed
            // until persistence/UI callbacks finish so another session cannot
            // interleave with import completion.
            lifecycle.finishImport()
            await writer.deleteFile()
            return didPersist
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
                let orgPeopleRecords = await MainActor.run { OrganizationStore.shared.state.people }
                for enrollment in fusion.autoEnrollments {
                    let target = OrganizationStore.canonicalEnrollmentTarget(
                        forKey: enrollment.candidate.personKey,
                        displayName: enrollment.candidate.displayName,
                        email: enrollment.candidate.email,
                        records: orgPeopleRecords
                    )
                    _ = try? vault.enrollOrUpdate(
                        personKey: enrollment.candidate.personKey,
                        displayName: enrollment.candidate.displayName,
                        email: enrollment.candidate.email,
                        embedding: enrollment.embedding,
                        speechSeconds: enrollment.speechSeconds,
                        sourceMeetingID: sessionID,
                        expectedClearGeneration: clearGeneration,
                        canonicalTarget: target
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
        let resolvedEmbedding: [Float]? = await {
            if let cached = await Task.detached(priority: .userInitiated, operation: {
                MeetingVoiceProfileStore(rootURL: rootURL, enrollmentFileName: fileName)
                    .cachedWeSpeakerEmbedding()
            }).value {
                return cached
            }
            guard let samples = try? await Task.detached(priority: .userInitiated, operation: {
                try MeetingVoiceProfileStore(rootURL: rootURL, enrollmentFileName: fileName)
                    .loadEnrollmentSamples()
            }).value,
            let computed = try? await offlineDiarizer.embedAudio(samples: samples) else {
                return nil
            }
            Task.detached(priority: .utility) {
                MeetingVoiceProfileStore(rootURL: rootURL, enrollmentFileName: fileName)
                    .saveCachedWeSpeakerEmbedding(computed)
            }
            return computed
        }()
        guard let localEmbedding = resolvedEmbedding else {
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
                try await diarizer.diarize(Self.decodeAudioFileThrowing(url: url))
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

    private func startUtteranceAppendQueue(for writer: MeetingSessionWriter) {
        utteranceAppendTask?.cancel()
        let (stream, continuation) = AsyncStream<MeetingUtterance>.makeStream(bufferingPolicy: .unbounded)
        utteranceAppendContinuation = continuation
        utteranceAppendTask = Task(priority: .userInitiated) {
            for await utterance in stream {
                await writer.append(utterance)
            }
        }
    }

    private func drainUtteranceAppendQueue() async {
        utteranceAppendContinuation?.finish()
        utteranceAppendContinuation = nil
        if let task = utteranceAppendTask {
            utteranceAppendTask = nil
            await task.value
        }
    }

    protocol AudioFileChunkReading: AnyObject {
        var processingFormat: AVAudioFormat { get }
        var length: AVAudioFramePosition { get }
        var framePosition: AVAudioFramePosition { get }
        func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws
    }

    enum MeetingAudioDecodeError: LocalizedError, Equatable {
        case converterCreationFailed
        case bufferAllocationFailed
        case readFailed(String)
        case conversionFailed(String)

        var errorDescription: String? {
            switch self {
            case .converterCreationFailed:
                return "Could not create audio format converter."
            case .bufferAllocationFailed:
                return "Could not allocate audio decode buffer."
            case .readFailed(let message):
                return "Audio file read failed: \(message)"
            case .conversionFailed(let message):
                return "Audio format conversion failed: \(message)"
            }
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
                let orgPeopleRecords = await MainActor.run { OrganizationStore.shared.state.people }
                for enrollment in fusion.autoEnrollments {
                    let target = OrganizationStore.canonicalEnrollmentTarget(
                        forKey: enrollment.candidate.personKey,
                        displayName: enrollment.candidate.displayName,
                        email: enrollment.candidate.email,
                        records: orgPeopleRecords
                    )
                    _ = try? vault.enrollOrUpdate(
                        personKey: enrollment.candidate.personKey,
                        displayName: enrollment.candidate.displayName,
                        email: enrollment.candidate.email,
                        embedding: enrollment.embedding,
                        speechSeconds: enrollment.speechSeconds,
                        sourceMeetingID: sessionID,
                        expectedClearGeneration: clearGeneration,
                        canonicalTarget: target
                    )
                }
            }
            return (alignedUtterances, fusion.resolvedAliases)
        }.value
    }

    /// Decode an audio file lazily to a pull-based stream of 16kHz mono Float32 buffers.
    nonisolated static func decodeAudioFile(url: URL) throws -> AsyncStream<AVAudioPCMBuffer> {
        let file = try AVAudioFile(forReading: url)
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        )!
        let decoder = AudioFileBufferDecoder(
            file: file,
            targetFormat: targetFormat
        )
        return AsyncStream(
            unfolding: {
                try? await decoder.nextBuffer()
            },
            onCancel: {
                decoder.cancel()
            }
        )
    }

    /// Decode an audio file lazily to a pull-based throwing stream of 16kHz mono Float32 buffers.
    nonisolated static func decodeAudioFileThrowing(
        url: URL,
        onReadForTesting: (@Sendable () -> Void)? = nil
    ) throws -> AsyncThrowingStream<AVAudioPCMBuffer, Error> {
        let file = try AVAudioFile(forReading: url)
        return decodeAudioFileThrowing(source: file, onReadForTesting: onReadForTesting)
    }

    nonisolated static func decodeAudioFileThrowing(
        source: any AudioFileChunkReading,
        onReadForTesting: (@Sendable () -> Void)? = nil
    ) -> AsyncThrowingStream<AVAudioPCMBuffer, Error> {
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        )!
        let decoder = AudioFileBufferDecoder(
            file: source,
            targetFormat: targetFormat,
            onReadForTesting: onReadForTesting
        )
        return AsyncThrowingStream {
            try await withTaskCancellationHandler {
                try await decoder.nextBuffer()
            } onCancel: {
                decoder.cancel()
            }
        }
    }

    private actor AudioFileBufferDecoder {
        private let file: any AudioFileChunkReading
        private let targetFormat: AVAudioFormat
        private let converter: AVAudioConverter?
        private let sourceFrameCapacity: AVAudioFrameCount = 8192
        private let outputCapacity: AVAudioFrameCount
        private let readBuffer: AVAudioPCMBuffer?
        private let onReadForTesting: (@Sendable () -> Void)?
        private var finished = false
        private let cancelled = OSAllocatedUnfairLock(initialState: false)

        init(
            file: any AudioFileChunkReading,
            targetFormat: AVAudioFormat,
            onReadForTesting: (@Sendable () -> Void)? = nil
        ) {
            self.file = file
            self.targetFormat = targetFormat
            self.onReadForTesting = onReadForTesting
            let sourceFormat = file.processingFormat
            self.converter = AVAudioConverter(from: sourceFormat, to: targetFormat)
            let ratio = sourceFormat.sampleRate > 0 ? (targetFormat.sampleRate / sourceFormat.sampleRate) : 1.0
            self.outputCapacity = max(
                AVAudioFrameCount(1024),
                AVAudioFrameCount(ceil(Double(sourceFrameCapacity) * ratio)) + 64
            )
            self.readBuffer = AVAudioPCMBuffer(
                pcmFormat: sourceFormat,
                frameCapacity: sourceFrameCapacity
            )
        }

        nonisolated func cancel() {
            cancelled.withLock { $0 = true }
        }

        func nextBuffer() throws -> AVAudioPCMBuffer? {
            if finished {
                return nil
            }
            if Task.isCancelled || cancelled.withLock({ $0 }) {
                finished = true
                throw CancellationError()
            }
            guard let converter else {
                finished = true
                throw MeetingAudioDecodeError.converterCreationFailed
            }
            guard let readBuffer else {
                finished = true
                throw MeetingAudioDecodeError.bufferAllocationFailed
            }

            let file = self.file
            let sourceFrameCapacity = self.sourceFrameCapacity
            let onReadForTesting = self.onReadForTesting

            while !Task.isCancelled && !cancelled.withLock({ $0 }) {
                guard let outputBuffer = AVAudioPCMBuffer(
                    pcmFormat: targetFormat,
                    frameCapacity: outputCapacity
                ) else {
                    finished = true
                    throw MeetingAudioDecodeError.bufferAllocationFailed
                }

                var error: NSError?
                let feedState = AudioDecodeFeedState()

                let status = autoreleasepool {
                    converter.convert(to: outputBuffer, error: &error) { _, outStatus in
                        if feedState.reachedEOF || file.framePosition >= file.length {
                            feedState.reachedEOF = true
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                        if feedState.didProvideInput {
                            // Signal no more input in this convert call without latching permanent EOF.
                            outStatus.pointee = .noDataNow
                            return nil
                        }
                        readBuffer.frameLength = 0
                        onReadForTesting?()
                        do {
                            try file.read(into: readBuffer, frameCount: sourceFrameCapacity)
                            guard readBuffer.frameLength > 0 else {
                                feedState.reachedEOF = true
                                outStatus.pointee = .endOfStream
                                return nil
                            }
                            feedState.didProvideInput = true
                            outStatus.pointee = .haveData
                            return readBuffer
                        } catch {
                            feedState.readError = error
                            feedState.reachedEOF = true
                            outStatus.pointee = .endOfStream
                            return nil
                        }
                    }
                }

                if let readError = feedState.readError {
                    finished = true
                    throw MeetingAudioDecodeError.readFailed(readError.localizedDescription)
                }

                if let error {
                    print("[MeetingRecorderManager] Audio decode error: \(error)")
                    finished = true
                    throw MeetingAudioDecodeError.conversionFailed(error.localizedDescription)
                }

                if status == .error {
                    finished = true
                    throw MeetingAudioDecodeError.conversionFailed("Audio converter reported an error.")
                }

                let shouldTerminate = status == .endOfStream
                    || (outputBuffer.frameLength == 0 && !feedState.didProvideInput && !feedState.reachedEOF)
                if shouldTerminate {
                    finished = true
                }

                if outputBuffer.frameLength > 0 {
                    return outputBuffer
                }

                if finished {
                    return nil
                }
            }

            finished = true
            throw CancellationError()
        }
    }

    private final class AudioDecodeFeedState: @unchecked Sendable {
        var didProvideInput = false
        var reachedEOF = false
        var readError: Error?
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

    /// Stops or drains any active meeting recording/startup/finalization/discard
    /// before app exit and returns `true` iff all background inference tasks exited.
    func prepareForApplicationTermination(waitForLingeringTasks: Bool = false) async -> Bool {
        while lifecycle.isStartingSession {
            if Task.isCancelled {
                return false
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        if lifecycle.isRecording {
            await endSession(forTermination: true)
        } else if lifecycle.isFinalizing {
            await waitForFinalization()
        } else if lifecycle.isDiscarding {
            while lifecycle.isDiscarding {
                if Task.isCancelled {
                    return false
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        if waitForLingeringTasks {
            while hasUnexitedBackgroundInferenceTasks {
                if Task.isCancelled {
                    return false
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        return !hasUnexitedBackgroundInferenceTasks
            && !lifecycle.isRecording
            && !lifecycle.isFinalizing
            && !lifecycle.isStartingSession
            && !lifecycle.isDiscarding
    }

    // MARK: - Crash Recovery

    /// Captures existing persisted sessions that still carry an active JSONL
    /// marker before new recordings can start during launch.
    func snapshotOrphanedSessionIDs(dataStore: DataStore) async -> Set<UUID> {
        let descriptor = FetchDescriptor<MeetingEntry>(
            predicate: #Predicate { $0.activeJSONLPath != nil }
        )
        let entries = await dataStore.fetchInBackground(descriptor)
        let activeID = activeSession?.id
        return Set(entries.map(\.id)).subtracting(activeID.map { [$0] } ?? [])
    }

    private struct OrphanMarkerSnapshot: Sendable {
        let id: UUID
        let activeJSONLPath: String
        let startedAt: Date
        let syncUpdatedAt: Date?
        let sourceDeviceID: String?
    }

    @MainActor
    private final class OrphanRecoveryAccumulator {
        var result = RecoveryResult()
        var preservedSessionIDs: Set<UUID> = []
    }

    private nonisolated static func matchesOrphanMarker(
        _ candidate: MeetingEntry,
        expected: OrphanMarkerSnapshot
    ) -> Bool {
        guard candidate.syncDeletedAt == nil,
              candidate.activeJSONLPath == expected.activeJSONLPath,
              candidate.sourceDeviceID == expected.sourceDeviceID,
              abs(candidate.startedAt.timeIntervalSince(expected.startedAt)) < 0.0005 else {
            return false
        }
        switch (candidate.syncUpdatedAt, expected.syncUpdatedAt) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            return abs(lhs.timeIntervalSince(rhs)) < 0.0005
        default:
            return false
        }
    }

    func recoverOrphanedSessions(
        dataStore: DataStore,
        archiveWriter: ArchiveWriter,
        onlySessionIDs: Set<UUID>? = nil,
        appSupportRoot: URL? = nil,
        temporaryDirectory: URL? = nil,
        serializeMeetingMutation: (@Sendable (UUID, @escaping @Sendable () async -> Void) async -> Void)? = nil,
        meetingSyncGuard: (@MainActor (UUID, Date, String?) -> (@Sendable () -> Bool))? = nil,
        currentDeletionEpoch: (@MainActor (UUID) -> UInt64)? = nil
    ) async -> RecoveryResult {
        guard !Task.isCancelled else { return RecoveryResult() }
        let resolvedAppSupportRoot: URL?
        if let appSupportRoot {
            resolvedAppSupportRoot = appSupportRoot
        } else if temporaryDirectory == nil {
            resolvedAppSupportRoot = AppSupportPaths.resonantRoot()
        } else {
            resolvedAppSupportRoot = nil
        }
        let accumulator = OrphanRecoveryAccumulator()

        if let resolvedAppSupportRoot, onlySessionIDs.map({ !$0.isEmpty }) ?? true {
            let descriptor = FetchDescriptor<MeetingEntry>(
                predicate: #Predicate { $0.activeJSONLPath != nil }
            )
            let orphans: [MeetingEntry]
            do {
                orphans = try await dataStore.fetchInBackgroundChecked(descriptor)
            } catch {
                log.warning("Skipping orphaned meeting recovery because active marker lookup failed: \(error.localizedDescription)")
                return accumulator.result
            }
            guard !Task.isCancelled else { return RecoveryResult() }

            var eligibleMarkers: [(marker: OrphanMarkerSnapshot, canCommit: @Sendable () -> Bool, deletionEpoch: UInt64?)] = []
            for entry in orphans {
                if let activeID = activeSession?.id, entry.id == activeID {
                    accumulator.preservedSessionIDs.insert(entry.id)
                    continue
                }
                if let onlySessionIDs, !onlySessionIDs.contains(entry.id) {
                    accumulator.preservedSessionIDs.insert(entry.id)
                    continue
                }
                guard let path = entry.activeJSONLPath else { continue }
                let marker = OrphanMarkerSnapshot(
                    id: entry.id,
                    activeJSONLPath: path,
                    startedAt: entry.startedAt,
                    syncUpdatedAt: entry.syncUpdatedAt,
                    sourceDeviceID: entry.sourceDeviceID
                )
                let canCommit: @Sendable () -> Bool
                if let meetingSyncGuard {
                    let baselineUpdatedAt = entry.syncUpdatedAt ?? entry.endedAt ?? entry.startedAt
                    canCommit = meetingSyncGuard(entry.id, baselineUpdatedAt, entry.sourceDeviceID)
                } else {
                    canCommit = { true }
                }
                let deletionEpoch = currentDeletionEpoch?(entry.id)
                eligibleMarkers.append((marker, canCommit, deletionEpoch))
            }

            if !eligibleMarkers.isEmpty {
                log.info("Found \(eligibleMarkers.count) orphaned meeting session(s) — recovering")

                for (marker, canCommit, initialDeletionEpoch) in eligibleMarkers {
                    guard !Task.isCancelled else { break }
                    let recoverSingleOrphan: @MainActor @Sendable () async -> Void = { [weak self] in
                        guard let self, !Task.isCancelled else { return }
                        let entryID = marker.id
                        if let activeID = self.activeSession?.id, entryID == activeID {
                            accumulator.preservedSessionIDs.insert(entryID)
                            return
                        }
                        guard canCommit() else {
                            return
                        }

                        var singleDescriptor = FetchDescriptor<MeetingEntry>(
                            predicate: #Predicate { $0.id == entryID }
                        )
                        singleDescriptor.fetchLimit = 1
                        let fetchedEntry: MeetingEntry?
                        do {
                            fetchedEntry = try await dataStore.fetchInBackgroundChecked(singleDescriptor).first
                        } catch {
                            accumulator.preservedSessionIDs.insert(entryID)
                            self.log.warning("Preserving orphaned session \(entryID.uuidString) because revalidation lookup failed: \(error.localizedDescription)")
                            return
                        }

                        guard !Task.isCancelled else { return }
                        guard canCommit(),
                              let entry = fetchedEntry,
                              Self.matchesOrphanMarker(entry, expected: marker),
                              let path = entry.activeJSONLPath else {
                            return
                        }

                        let url = resolvedAppSupportRoot.appendingPathComponent(path)

                        if FileManager.default.fileExists(atPath: url.path) {
                            let utterances = MeetingSessionWriter.reconstruct(from: url)
                            guard !Task.isCancelled else { return }
                            guard canCommit() else { return }

                            let hasPriorAudioPath = entry.audioPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                            let isContinuedOrphan = entry.durationSeconds > 0 || hasPriorAudioPath
                            let maxUtteranceOffset = utterances.compactMap(\.mediaOffsetSeconds).max() ?? 0
                            let recoveredDurationOverride = isContinuedOrphan
                                ? max(entry.durationSeconds, maxUtteranceOffset)
                                : nil
                            let completed = CompletedMeetingSession(
                                id: entry.id,
                                startedAt: entry.startedAt,
                                endedAt: self.recoveredEndDate(for: entry, url: url),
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
                                screenScenes: entry.screenScenes,
                                selectedTemplateID: entry.templateID,
                                durationSecondsOverride: recoveredDurationOverride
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

                            let previousRefinedTranscriptPath = entry.refinedTranscriptPath
                            let previousMarkdownPath = entry.markdownPath
                            let previousOriginalTranscriptPath = entry.originalTranscriptPath
                            let hadOriginalBeforeRecovery = previousOriginalTranscriptPath != nil

                            // Complete this session's archive + DB + cleanup commit boundary
                            // before rechecking Task cancellation for the next orphan.
                            let writeResult = await archiveWriter.writeMeeting(
                                session: completed,
                                entry: recoveredEntry,
                                refreshOriginalTranscript: hadOriginalBeforeRecovery,
                                shouldProceed: canCommit
                            )
                            guard canCommit() else {
                                await archiveWriter.rollbackNewlyCreatedMeetingFiles(writeResult)
                                return
                            }
                            guard let recoveredMarkdownPath = recoveredEntry.markdownPath,
                                  !recoveredMarkdownPath.isEmpty
                            else {
                                await archiveWriter.rollbackNewlyCreatedMeetingFiles(writeResult)
                                accumulator.preservedSessionIDs.insert(entryID)
                                self.log.warning("Preserving orphaned session \(entryID.uuidString) because archive Markdown write failed")
                                return
                            }
                            let recoveredAudioPath = recoveredEntry.audioPath ?? entry.audioPath
                            let recoveredOriginalTranscriptPath = recoveredEntry.originalTranscriptPath
                            if let beforeWriteHook = self.beforeOrphanRecoveryDatabaseWriteForTesting {
                                await beforeWriteHook(entryID)
                            }
                            let didUpdateRow = await dataStore.performBackgroundWrite { context -> Bool in
                                guard canCommit() else { return false }
                                var descriptor = FetchDescriptor<MeetingEntry>(
                                    predicate: #Predicate { $0.id == entryID }
                                )
                                descriptor.fetchLimit = 1
                                guard let persisted = try context.fetch(descriptor).first,
                                      Self.matchesOrphanMarker(persisted, expected: marker) else {
                                    return false
                                }
                                persisted.endedAt = completed.endedAt
                                persisted.wordCount = completed.wordCount
                                persisted.durationSeconds = completed.durationSeconds
                                persisted.activeJSONLPath = nil
                                persisted.audioPath = recoveredAudioPath
                                persisted.markdownPath = recoveredMarkdownPath
                                if hadOriginalBeforeRecovery {
                                    persisted.originalTranscriptPath = recoveredOriginalTranscriptPath
                                } else if let recoveredOriginalTranscriptPath {
                                    persisted.originalTranscriptPath = recoveredOriginalTranscriptPath
                                }
                                if persisted.refinedTranscriptPath != nil {
                                    persisted.refinedTranscriptPath = nil
                                    persisted.refinedTranscriptModel = nil
                                    persisted.refinedTranscriptUpdatedAt = nil
                                    persisted.preRefinementSummary = nil
                                    persisted.hasPreRefinementSummaryBackup = nil
                                }
                                return true
                            }
                            guard didUpdateRow == true else {
                                await archiveWriter.rollbackNewlyCreatedMeetingFiles(writeResult)
                                accumulator.preservedSessionIDs.insert(entryID)
                                self.log.warning("Preserving orphaned session \(entryID.uuidString) because database update failed")
                                return
                            }
                            if previousRefinedTranscriptPath != nil {
                                let overlayArchivePath = previousMarkdownPath ?? recoveredMarkdownPath
                                await Task.detached(priority: .utility) {
                                    try? ArchiveWriter.removeRefinedOverlays(
                                        archivePath: overlayArchivePath,
                                        refinedTranscriptPath: previousRefinedTranscriptPath,
                                        originalTranscriptPath: previousOriginalTranscriptPath,
                                        appSupportRoot: resolvedAppSupportRoot
                                    )
                                }.value
                            }
                            await Self.removeFileOffMain(url)
                            // TODO: rebuild a mixed audio file from the mic/system stems
                            // when `meetingSaveAudio` was on. For now we drop the audio
                            // (transcript already recovered) and clean the stems so they
                            // don't leak on disk.
                            Self.removeOrphanedMeetingAudioStems(sessionID: entryID, appSupportRoot: resolvedAppSupportRoot)

                            self.log.info("Recovered orphaned session: \(entry.id.uuidString) — \(utterances.count) utterances")
                            accumulator.result.recoveredCount += 1
                            accumulator.result.recoveredWordCount += completed.wordCount
                            accumulator.result.recoveredSessionIDs.append(entryID)
                            accumulator.result.recoveredSessions.append(
                                RecoveredSessionRecord(
                                    id: entryID,
                                    startedAt: entry.startedAt,
                                    endedAt: completed.endedAt,
                                    markdownPath: recoveredMarkdownPath,
                                    syncUpdatedAt: marker.syncUpdatedAt,
                                    sourceDeviceID: marker.sourceDeviceID,
                                    deletionEpoch: initialDeletionEpoch
                                )
                            )
                        } else {
                            // JSONL gone — stub the entry
                            guard !Task.isCancelled else { return }
                            guard canCommit() else { return }
                            if let beforeWriteHook = self.beforeOrphanRecoveryDatabaseWriteForTesting {
                                await beforeWriteHook(entryID)
                            }
                            let didStubRow = await dataStore.performBackgroundWrite { context -> Bool in
                                guard canCommit() else { return false }
                                var descriptor = FetchDescriptor<MeetingEntry>(
                                    predicate: #Predicate { $0.id == entryID }
                                )
                                descriptor.fetchLimit = 1
                                guard let persisted = try context.fetch(descriptor).first,
                                      Self.matchesOrphanMarker(persisted, expected: marker) else {
                                    return false
                                }
                                persisted.endedAt = persisted.startedAt
                                persisted.durationSeconds = 0
                                persisted.activeJSONLPath = nil
                                return true
                            }
                            guard didStubRow == true else {
                                accumulator.preservedSessionIDs.insert(entryID)
                                self.log.warning("Preserving orphaned session stems for \(entryID.uuidString) because database stub write failed")
                                return
                            }
                            Self.removeOrphanedMeetingAudioStems(sessionID: entryID, appSupportRoot: resolvedAppSupportRoot)
                            self.log.warning("Orphaned session JSONL missing: \(entry.id.uuidString)")
                            accumulator.result.missingCount += 1
                        }
                    }

                    if let serializeMeetingMutation {
                        await serializeMeetingMutation(marker.id) {
                            await recoverSingleOrphan()
                        }
                    } else {
                        await recoverSingleOrphan()
                    }
                }
            }
        }

        if !Task.isCancelled, !lifecycle.isStartingSession, !lifecycle.isFinalizing, !lifecycle.isDiscarding {
            var excludedSessionIDs = accumulator.preservedSessionIDs
            if resolvedAppSupportRoot != nil {
                let remainingActiveDescriptor = FetchDescriptor<MeetingEntry>(
                    predicate: #Predicate { $0.activeJSONLPath != nil }
                )
                let remainingActiveMarkers: [MeetingEntry]
                do {
                    remainingActiveMarkers = try await dataStore.fetchInBackgroundChecked(remainingActiveDescriptor)
                } catch {
                    log.warning("Skipping orphaned meeting audio sweep because active marker lookup failed: \(error.localizedDescription)")
                    return accumulator.result
                }
                guard !Task.isCancelled, !lifecycle.isStartingSession, !lifecycle.isFinalizing, !lifecycle.isDiscarding else {
                    return accumulator.result
                }
                excludedSessionIDs.formUnion(remainingActiveMarkers.map(\.id))
            }
            let activeIDSnapshot = activeSession?.id
            if let activeID = activeIDSnapshot {
                excludedSessionIDs.insert(activeID)
            }
            let startGeneration = sessionStartGeneration
            await runTrackedOrphanAudioSweep {
                await Self.sweepOrphanedMeetingAudioDirectoryOffMain(
                    excludingActiveSessionID: activeIDSnapshot,
                    excludingSessionIDs: excludedSessionIDs,
                    appSupportRoot: appSupportRoot,
                    temporaryDirectory: temporaryDirectory,
                    shouldDeleteAudioCandidates: { [weak self] in
                        guard let self else { return false }
                        return !Task.isCancelled
                            && !self.workspaceClearPrepared
                            && !self.lifecycle.isStartingSession
                            && !self.lifecycle.isFinalizing
                            && !self.lifecycle.isDiscarding
                            && self.sessionStartGeneration == startGeneration
                    }
                )
            }
        }
        return accumulator.result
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

    nonisolated static func preserveUnarchivedContinuationAudio(
        from sourceURL: URL,
        sessionID: UUID,
        suffix: String = "combined",
        appSupportRoot: URL = AppSupportPaths.resonantRoot()
    ) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else { return nil }
        let recoveredAudioDir = appSupportRoot.appendingPathComponent("meetings-recovered/audio", isDirectory: true)
        do {
            try fm.createDirectory(at: recoveredAudioDir, withIntermediateDirectories: true)
            let ext = sourceURL.pathExtension.isEmpty ? "wav" : sourceURL.pathExtension.lowercased()
            let base = "\(sessionID.uuidString.lowercased())-\(suffix)-\(Int(Date().timeIntervalSince1970))"
            var destinationURL = recoveredAudioDir.appendingPathComponent("\(base).\(ext)")
            if fm.fileExists(atPath: destinationURL.path) {
                let unique = UUID().uuidString.lowercased().prefix(8)
                destinationURL = recoveredAudioDir.appendingPathComponent("\(base)-\(unique).\(ext)")
            }
            try fm.moveItem(at: sourceURL, to: destinationURL)
            return destinationURL
        } catch {
            return nil
        }
    }

    nonisolated static func clearRecoveredMeetingAudioDirectory(
        appSupportRoot: URL = AppSupportPaths.resonantRoot()
    ) -> Bool {
        let fm = FileManager.default
        let recoveredAudioDir = appSupportRoot.appendingPathComponent("meetings-recovered/audio", isDirectory: true)
        guard fm.fileExists(atPath: recoveredAudioDir.path) else { return true }
        guard let files = try? fm.contentsOfDirectory(
            at: recoveredAudioDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        var allRemoved = true
        for file in files {
            do {
                try fm.removeItem(at: file)
            } catch {
                allRemoved = false
            }
        }
        return allRemoved
    }

    private func runTrackedOrphanAudioSweep(_ operation: @escaping @MainActor () async -> Void) async {
        let sweepID = UUID()
        let task = Task { @MainActor in
            await operation()
        }
        inFlightOrphanAudioSweepID = sweepID
        inFlightOrphanAudioSweepTask = task
        defer {
            if inFlightOrphanAudioSweepID == sweepID {
                inFlightOrphanAudioSweepID = nil
                inFlightOrphanAudioSweepTask = nil
            }
        }
        await task.value
    }

    /// Runs `sweepOrphanedMeetingAudioDirectory` on a background utility task
    /// so directory enumeration cannot stall `@MainActor`, then re-validates on
    /// `@MainActor` before unlinking candidates so sessions started in parallel
    /// cannot lose live audio stems (APPLE-IOS-148).
    nonisolated static func sweepOrphanedMeetingAudioDirectoryOffMain(
        excludingActiveSessionID: UUID? = nil,
        excludingSessionIDs: Set<UUID> = [],
        appSupportRoot: URL? = nil,
        audioRootDirectory: URL? = nil,
        temporaryDirectory: URL? = nil,
        shouldDeleteAudioCandidates: (@MainActor @Sendable () -> Bool)? = nil
    ) async {
        let candidates = await Task.detached(priority: .utility) {
            Self.collectOrphanedMeetingAudioCandidates(
                excludingActiveSessionID: excludingActiveSessionID,
                excludingSessionIDs: excludingSessionIDs,
                appSupportRoot: appSupportRoot,
                audioRootDirectory: audioRootDirectory,
                temporaryDirectory: temporaryDirectory
            )
        }.value
        guard !candidates.isEmpty else { return }
        if let shouldDeleteAudioCandidates {
            let shouldDelete = await shouldDeleteAudioCandidates()
            guard shouldDelete else { return }
        }
        await Task.detached(priority: .utility) {
            for file in candidates {
                do {
                    try FileManager.default.removeItem(at: file)
                } catch {
                    // Best-effort cleanup; remaining files are retried on the next sweep.
                }
            }
        }.value
    }

    /// Removes any orphaned WAV files under `meetings-active/audio/` that do not
    /// belong to excluded or live active sessions (for example, crashes after
    /// `activeJSONLPath` was cleared or before a `MeetingEntry` row existed), plus
    /// stale FluidAudio and voiceprint vault temp files within the scoped locations.
    nonisolated static func sweepOrphanedMeetingAudioDirectory(
        excludingActiveSessionID: UUID? = nil,
        excludingSessionIDs: Set<UUID> = [],
        appSupportRoot: URL? = nil,
        audioRootDirectory: URL? = nil,
        temporaryDirectory: URL? = nil
    ) {
        let candidates = collectOrphanedMeetingAudioCandidates(
            excludingActiveSessionID: excludingActiveSessionID,
            excludingSessionIDs: excludingSessionIDs,
            appSupportRoot: appSupportRoot,
            audioRootDirectory: audioRootDirectory,
            temporaryDirectory: temporaryDirectory
        )
        for file in candidates {
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                // Best-effort cleanup; remaining files are retried on the next sweep.
            }
        }
    }

    private nonisolated static func collectOrphanedMeetingAudioCandidates(
        excludingActiveSessionID: UUID?,
        excludingSessionIDs: Set<UUID>,
        appSupportRoot: URL?,
        audioRootDirectory: URL?,
        temporaryDirectory: URL?
    ) -> [URL] {
        let hasCustomLocation = appSupportRoot != nil || audioRootDirectory != nil || temporaryDirectory != nil

        let resolvedTemporaryDirectory: URL?
        if let temporaryDirectory {
            resolvedTemporaryDirectory = temporaryDirectory
        } else if !hasCustomLocation {
            resolvedTemporaryDirectory = FileManager.default.temporaryDirectory
        } else {
            resolvedTemporaryDirectory = nil
        }
        if let resolvedTemporaryDirectory {
            MeetingOfflineDiarizer.sweepStaleFluidAudioTempFiles(temporaryDirectory: resolvedTemporaryDirectory)
        }

        let resolvedVoiceprintRoot: URL?
        if let appSupportRoot {
            resolvedVoiceprintRoot = appSupportRoot.appendingPathComponent("VoiceProfile", isDirectory: true)
        } else if !hasCustomLocation {
            resolvedVoiceprintRoot = MeetingVoiceprintVault.defaultRootURL()
        } else {
            resolvedVoiceprintRoot = nil
        }
        if let resolvedVoiceprintRoot {
            MeetingVoiceprintVault(rootURL: resolvedVoiceprintRoot).sweepTemporaryFiles()
        }

        let resolvedAudioRoot: URL?
        if let audioRootDirectory {
            resolvedAudioRoot = audioRootDirectory
        } else if let appSupportRoot {
            resolvedAudioRoot = appSupportRoot.appendingPathComponent("meetings-active/audio", isDirectory: true)
        } else if !hasCustomLocation {
            resolvedAudioRoot = AppSupportPaths.resonantRoot()
                .appendingPathComponent("meetings-active/audio", isDirectory: true)
        } else {
            resolvedAudioRoot = nil
        }

        guard let root = resolvedAudioRoot else {
            return []
        }
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        } catch {
            return []
        }

        var excludedIDs = excludingSessionIDs
        if let excludingActiveSessionID {
            excludedIDs.insert(excludingActiveSessionID)
        }
        let excludedPrefixes = excludedIDs.map { "\($0.uuidString.lowercased())-" }
        return files.filter { file in
            let fileName = file.lastPathComponent.lowercased()
            return !excludedPrefixes.contains(where: { fileName.hasPrefix($0) })
        }
    }

    /// Removes the per-channel mic/system/mix WAV files that `MeetingAudioRecorder`
    /// writes under `meetings-active/audio/` for an in-progress meeting. Called
    /// from crash recovery so a killed app doesn't leak audio stems on disk.
    private static func removeOrphanedMeetingAudioStems(
        sessionID: UUID,
        appSupportRoot: URL = AppSupportPaths.resonantRoot()
    ) {
        let baseName = sessionID.uuidString.lowercased()
        let root = appSupportRoot
            .appendingPathComponent("meetings-active/audio", isDirectory: true)
        for suffix in ["-mic.wav", "-system.wav", "-mix.wav", "-combined.wav"] {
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

extension AVAudioFile: MeetingRecorderManager.AudioFileChunkReading {}
