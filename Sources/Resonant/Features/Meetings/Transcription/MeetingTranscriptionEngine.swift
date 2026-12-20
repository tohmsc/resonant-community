@preconcurrency import AVFoundation
import CoreAudio
import FluidAudio
import Foundation
import os

@available(macOS 14.2, *)
protocol MeetingSystemCaptureControlling: AnyObject, Sendable {
    var audioLevel: Float { get }
    var receivedBufferCount: Int { get }
    var hasReceivedNonZeroAudio: Bool { get }
    var outputDeviceName: String? { get }
    func bufferStream(scope: SystemAudioCapture.CaptureScope) async throws -> SystemAudioCapture.CaptureStreams
    func bufferEventStream(
        scope: SystemAudioCapture.CaptureScope,
        pauseGate: MeetingAudioPauseGate,
        eventStream: AsyncStream<MeetingAudioStreamEvent>
    ) async throws -> SystemAudioCapture.EventCaptureStreams
    func stop() async
    func startObservingDefaultOutputChanges(onChange: @escaping @Sendable () -> Void)
}

@available(macOS 14.2, *)
extension MeetingSystemCaptureControlling {
    var receivedBufferCount: Int { 0 }
    var hasReceivedNonZeroAudio: Bool { false }
    var outputDeviceName: String? { nil }

    func bufferEventStream(
        scope: SystemAudioCapture.CaptureScope,
        pauseGate: MeetingAudioPauseGate,
        eventStream: AsyncStream<MeetingAudioStreamEvent>
    ) async throws -> SystemAudioCapture.EventCaptureStreams {
        let legacy = try await bufferStream(scope: scope)
        Task.detached(priority: .userInitiated) {
            for await buffer in legacy.systemAudio {
                _ = pauseGate.yieldBuffer(buffer, captureUptime: ProcessInfo.processInfo.systemUptime)
            }
            pauseGate.finish()
        }
        return SystemAudioCapture.EventCaptureStreams(
            systemAudio: eventStream,
            pauseGate: pauseGate,
            resolvedDeviceTransport: legacy.resolvedDeviceTransport,
            isDeviceScoped: legacy.isDeviceScoped,
            boundDeviceUID: nil
        )
    }
}

@available(macOS 14.2, *)
extension SystemAudioCapture: MeetingSystemCaptureControlling {}

/// Orchestrates dual-channel transcription for meeting recording.
/// Mic channel (You) uses AVAudioEngine for the system default mic and AVCaptureSession
/// for explicitly selected mics; system channel (Them) uses SystemAudioCapture.
/// Each channel runs VAD + batch ASR via MeetingStreamingTranscriber.
///
/// Follows the HotMicManager pattern: @MainActor, off-main audio setup, stored tasks.
@MainActor
final class MeetingTranscriptionEngine {

    /// Called on the main actor when a complete utterance is transcribed.
    var onUtterance: ((MeetingUtterance) -> Void)?

    /// Called when the engine detects a fatal audio failure it cannot recover from.
    var onFatalError: ((String) -> Void)?

    /// Called when the system-audio silence watchdog trips or capture fails mid-session.
    var onSystemAudioSilent: ((MeetingSystemAudioIssueReason) -> Void)?

    /// Called when system audio returns after a silence trip within the same session.
    var onSystemAudioRecovered: (() -> Void)?

    /// Called when a non-fatal audio subsystem is unavailable (e.g. system audio tap
    /// denied by TCC). The meeting continues in a degraded mode — mic-only.
    var onWarning: ((String) -> Void)?

    /// Called when the mic route is chosen or changed by fallback: `(deviceUID, displayName, usesSystemDefault)`.
    var onMicrophoneInputChanged: ((String?, String, Bool) -> Void)?

    /// Called when the resolved system audio output device name changes (`nil` when unavailable/stopped).
    var onSystemAudioSourceChanged: ((String?) -> Void)?

    /// Called when the active microphone keeps delivering exact-zero audio past the silence grace window.
    var onMicrophoneSilent: ((String) -> Void)?

    /// Called when non-zero audio returns on the microphone after a silent-mic warning.
    var onMicrophoneRecovered: (() -> Void)?

    /// The meeting's Nemotron 3 timeline, completed by `teardown()`.
    struct FinishedSpeakerTimeline {
        let channel: MeetingAudioRecorder.Channel
        let diarizer: MeetingNemotronDiarizer
        /// Room Mode: live Voice ID decides which slot is "You".
        let keepsYou: Bool
        let leadingSilenceSeconds: TimeInterval
    }

    /// Channel and timeline span of every utterance this engine emitted, in
    /// emission order. With `finishedSpeakerTimeline`, lets the caller
    /// relabel speakers once the whole meeting is known (`MeetingSpeakerRelabeler`).
    private(set) var utteranceSpans: [MeetingUtteranceSpan] = []

    /// Set by `teardown()` when a Nemotron 3 diarizer ran. The caller owns it
    /// from then on and calls `cleanup()` when done.
    private(set) var finishedSpeakerTimeline: FinishedSpeakerTimeline?

    private(set) var micLevel: Float = 0
    private(set) var systemLevel: Float = 0

    /// Resolved audio transport of the current system-audio output device.
    /// Populated in `start()` after `SystemAudioCapture.bufferStream()` succeeds.
    private(set) var systemTransport: MeetingAudioTransport?
    private(set) var systemOutputDeviceName: String?
    private var systemOutputIsHeadphones = false

    struct TranscriberDrainResult: Equatable, Sendable {
        let completedCleanly: Bool
        let timedOutDuringFlush: Bool
        let allTasksExited: Bool
    }

    struct TeardownReport: Equatable, Sendable {
        let completedCleanly: Bool
        let allTranscriberTasksExited: Bool
        var didTruncateTranscript: Bool { !completedCleanly }
    }

    enum TeardownPolicy: Sendable {
        case finalize(flushTimeout: Duration = .seconds(30), cancelGrace: Duration = .seconds(2))
        case discard(cancelGrace: Duration = .milliseconds(500))

        /// Bounded flush + cancel grace for app termination so recent speech
        /// drains cleanly while any stuck CoreML call is detected before `exit()`.
        static func applicationTermination() -> TeardownPolicy {
            .finalize(flushTimeout: .seconds(1.5), cancelGrace: .seconds(4))
        }
    }

    private var micCaptureSource: (any MeetingMicrophoneCaptureSource)?
    /// Stored as Any to avoid @available propagation — conforms to MeetingSystemCaptureControlling at runtime.
    private var systemCapture: Any?
    private var systemCaptureFactory: (() -> Any)?
    private var micTranscriberTask: Task<Void, Never>?
    private var systemTranscriberTask: Task<Void, Never>?
    private var drainingSystemTranscriberTask: Task<Void, Never>?
    private var lingeringSystemTranscriberTasks: [Task<Void, Never>] = []
    private var activeSystemRestartTask: Task<Void, Never>?
    var restartDrainFlushTimeoutForTesting: Duration = .milliseconds(500)
    var restartDrainCancelGraceForTesting: Duration = .milliseconds(250)
    private var micTranscriber: MeetingStreamingTranscriber?
    private var systemTranscriber: MeetingStreamingTranscriber?
    private var lifecycleGeneration: UInt64 = 0
    private var shouldSuppressLateUtterances = false
    private var levelPollingTask: Task<Void, Never>?
    private var attachedLiveAudioMeter: MeetingLiveAudioMeter?
    private var systemSilenceWatchdogTask: Task<Void, Never>?
    private var systemSilenceTracker = MeetingAudioHealthPolicy.SystemSilenceTracker()
    private var micBackend: (any MeetingTranscriptionBackend)?
    private var systemBackend: (any MeetingTranscriptionBackend)?
    private var heldSharedVad = false
    private(set) var isPaused = false
    private var channelTimelineTracker: MeetingChannelTimelineTracker?
    private var roomDiarizer: MeetingSpeakerDiarizer?
    /// Nemotron 3 over the channel that carries several speakers: system audio
    /// on online calls (also the live labels), the room microphone in Room Mode
    /// (fed alongside Sortformer, used only at the end). One instance spans
    /// capture restarts, so speaker slots stay stable for the whole meeting.
    private var nemotronDiarizer: MeetingNemotronDiarizer?
    private var nemotronChannel: MeetingAudioRecorder.Channel = .system
    private var currentCaptureMode: MeetingCaptureMode = .onlineCall
    private var sessionStartedUptime: TimeInterval = 0
    private var baseMediaOffsetSeconds: TimeInterval = 0
    private let acousticEchoGate = MeetingAcousticEchoGate()

    /// Cached state used to rebuild the system-audio pipeline on device-switch restart
    /// without reloading backends or VAD models. Set in `start()`, cleared in `teardown()`.
    private var storedSystemVadProvider: (any MeetingVADProvider)?
    private weak var storedAudioRecorder: MeetingAudioRecorder?
    private var storedLocale: Locale?
    private var isSystemCaptureRestarting = false
    private var restartTimedOutDuringFlush = false
    private var systemRestartGeneration: UInt64 = 0

    /// Resolver for process-scoped taps. Nil when `meetingProcessScopedTapsEnabled`
    /// is off or on macOS 26+ (which handles bundle IDs via `CATapDescription.bundleIDs`).
    private var processResolver: MeetingAudioProcessResolver?
    /// True when the active capture is using a process-scoped tap (PID or bundle).
    private var usingProcessScope = false
    /// Watches for a meeting app to launch if none were running at session start.
    /// Active for 30 seconds on the legacy path; upgrades to process scope when one appears.
    private var processScopeBringUpTask: Task<Void, Never>?

    /// Shared state for mic audio health monitoring.
    private var micBufferTimestamp = OSAllocatedUnfairLock(initialState: Date())
    private let micHealthState = OSAllocatedUnfairLock(initialState: MeetingMicCaptureHealthState())
    private var micSessionStartedAt = Date()
    private var micStallRestartCount = 0
    private var micDigitalSilenceRestartCount = 0
    private var didWarnSilentMic = false
    private var healthWatchdogTask: Task<Void, Never>?
    private var configChangeObserver: NSObjectProtocol?

    /// Stored for mic engine restart after audio configuration changes.
    private var storedInputDeviceUID: String?
    private var storedMicPauseGate: MeetingAudioPauseGate?
    private var storedSystemPauseGate: MeetingAudioPauseGate?
    private var storedMicLevelRef: OSAllocatedUnfairLock<Float>?
    private var transcriptionReferenceDate: Date?
    private var isRestarting = OSAllocatedUnfairLock(initialState: false)
    private var retriedMicWithSystemDefault = false
    private var failedMicrophoneUIDs: Set<String> = []

    /// Wallclock of the most recent successful mic engine start. Used to debounce the
    /// AVAudioEngine configuration-change notification that fires ~100ms after every
    /// `engine.start()` call during normal I/O unit setup — reacting to that notification
    /// would cause an infinite restart loop.
    private var lastMicEngineStartAt: Date?

    /// Pending mic-engine restart task. `restartMicEngine()` schedules a delayed
    /// rebuild; we hold the handle so `teardown()` can cancel it before it
    /// reopens the microphone after the meeting has stopped.
    private var pendingMicRestartTask: Task<Void, Never>?

    /// Set by `teardown()` so any in-flight restart task aborts before
    /// touching audio after the engine is supposed to be down. Without this,
    /// the 500ms restart delay can outlive the user pressing stop.
    private var isTornDown = false
    private let micMutedForDictation = OSAllocatedUnfairLock(initialState: false)

    private let log = Logger.resonant("MeetingTranscriptionEngine")

    func setMicMutedForDictation(_ muted: Bool) {
        micMutedForDictation.withLock { $0 = muted }
        if muted {
            micHealthState.withLock { $0.digitalSilenceStartedAt = nil }
        } else {
            micBufferTimestamp.withLock { $0 = Date() }
            micHealthState.withLock { $0.digitalSilenceStartedAt = nil }
        }
    }

    /// Maximum consecutive restart attempts before giving up.
    private static let maxRestartAttempts = MeetingAudioHealthPolicy.maxMicRestartAttempts

    /// Cooldown window after an engine start during which configuration-change
    /// notifications are ignored as start-up noise rather than real device changes.
    private static let configChangeCooldownSeconds: TimeInterval = 3

    // MARK: - Lifecycle

    func start(
        inputDeviceUID: String?,
        audioRecorder: MeetingAudioRecorder? = nil,
        captureMode: MeetingCaptureMode,
        sessionStartedAt: Date = Date(),
        sessionStartedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        baseMediaOffsetSeconds: TimeInterval = 0,
        initiallyPaused: Bool = false,
        initialPauseStartedUptime: TimeInterval? = nil,
        completedInitialPauseIntervals: [(start: TimeInterval, end: TimeInterval)] = [],
        liveAudioMeter: MeetingLiveAudioMeter? = nil,
        deepgramCredentialsProvider: MeetingDeepgramBackend.CredentialsProvider? = nil
    ) async throws {
        guard !isTornDown, !Task.isCancelled else { throw CancellationError() }
        lifecycleGeneration &+= 1
        let startGeneration = lifecycleGeneration
        shouldSuppressLateUtterances = false
        restartTimedOutDuringFlush = false
        log.info("Starting meeting transcription engine capture_mode=\(captureMode.rawValue, privacy: .public)")
        self.storedInputDeviceUID = inputDeviceUID
        self.storedAudioRecorder = audioRecorder
        self.retriedMicWithSystemDefault = false
        self.transcriptionReferenceDate = sessionStartedAt
        self.sessionStartedUptime = sessionStartedUptime
        self.baseMediaOffsetSeconds = max(0, baseMediaOffsetSeconds)
        self.currentCaptureMode = captureMode
        self.acousticEchoGate.reset()
        self.attachedLiveAudioMeter = liveAudioMeter
        liveAudioMeter?.reset()
        let effectivePaused = initiallyPaused || isPaused
        isPaused = effectivePaused
        systemRestartGeneration = 0
        drainingSystemTranscriberTask = nil
        let timelineTracker = MeetingChannelTimelineTracker(startedUptime: sessionStartedUptime)
        for interval in completedInitialPauseIntervals {
            timelineTracker.setPaused(true, uptime: interval.start)
            timelineTracker.setPaused(false, uptime: interval.end)
            audioRecorder?.setPaused(true, uptime: interval.start)
            audioRecorder?.setPaused(false, uptime: interval.end)
        }
        if effectivePaused {
            let pauseUptime = initialPauseStartedUptime ?? ProcessInfo.processInfo.systemUptime
            timelineTracker.setPaused(true, uptime: pauseUptime)
            audioRecorder?.setPaused(true, uptime: pauseUptime)
            liveAudioMeter?.setPaused(true)
        }
        channelTimelineTracker = timelineTracker
        micHealthState.withLock { $0 = MeetingMicCaptureHealthState() }
        micStallRestartCount = 0
        micDigitalSilenceRestartCount = 0
        didWarnSilentMic = false
        systemSilenceTracker = MeetingAudioHealthPolicy.SystemSilenceTracker()

        // Preflight microphone permission before loading heavy speech/VAD models.
        guard await MeetingMicrophoneCapturePermission.ensureMicrophoneAccess() else {
            log.error("Meeting start blocked: microphone permission is not authorized")
            throw MeetingAudioCaptureError.microphonePermissionDenied
        }
        guard !isTornDown, !Task.isCancelled, lifecycleGeneration == startGeneration else {
            throw CancellationError()
        }

        // Online calls use separate ASR instances for mic and system audio.
        // Room mode is mic-only mixed-room audio, so it avoids grabbing system
        // audio and avoids loading a second backend.
        let backendKind = SettingsManager.shared.meetingTranscriptionBackend
        guard MeetingBackendDownloader.isDownloaded(backendKind) else {
            throw MeetingTranscriptionBackendError.modelNotDownloaded(backendKind)
        }
        let mic = MeetingBackendFactory.make(backendKind, deepgramCredentialsProvider: deepgramCredentialsProvider)
        let sys = captureMode == .onlineCall
            ? MeetingBackendFactory.make(backendKind, deepgramCredentialsProvider: deepgramCredentialsProvider)
            : nil
        // In Room Mode with Offline VBx installed and an active stem recorder,
        // live speaker labels come from Sortformer and post-meeting diarization is
        // replaced by Offline VBx, so skip loading Nemotron (~190 MB RAM + inference).
        let skipRoomNemotron = captureMode.usesRoomMicrophoneDiarization
            && audioRecorder != nil
            && MeetingOfflineDiarizer.isDownloaded()
        let nemotronLoad: Task<MeetingNemotronDiarizer?, Never>? = skipRoomNemotron
            ? nil
            : Task { await Self.loadNemotronDiarizer() }
        micBackend = mic
        systemBackend = sys
        nemotronChannel = captureMode.usesRoomMicrophoneDiarization ? .mic : .system
        let vadLoadTask = Task {
            try await MeetingSharedModelStore.shared.acquireVadManager()
        }
        let sharedVad: VadManager
        do {
            sharedVad = try await withTaskCancellationHandler {
                try await mic.prepare { [weak self] status in
                    self?.log.info("Mic backend: \(status)")
                }
                if let sys {
                    try await sys.prepare { [weak self] status in
                        self?.log.info("System backend: \(status)")
                    }
                }
                try Task.checkCancellation()
                let loaded = try await vadLoadTask.value
                try Task.checkCancellation()
                return loaded
            } onCancel: {
                vadLoadTask.cancel()
            }
            heldSharedVad = true
        } catch {
            vadLoadTask.cancel()
            if case .success = await vadLoadTask.result {
                await MeetingSharedModelStore.shared.releaseVadManager()
            }
            throw error
        }
        let micVad = sharedVad
        let sysVad: VadManager? = sys != nil ? sharedVad : nil

        let locale = Self.locale(forTranscriptionLanguage: SettingsManager.shared.transcriptionLanguage)
        storedLocale = locale

        // --- Mic channel ---
        let micLevelRef = OSAllocatedUnfairLock(initialState: Float(0))
        storedMicLevelRef = micLevelRef
        let (micStream, micContinuation) = AsyncStream<MeetingAudioStreamEvent>.makeStream(
            bufferingPolicy: MeetingAudioStreamBackpressure.eventBufferingPolicy
        )
        let initialMicGeneration = timelineTracker.currentPauseGeneration
        let micPauseGate = MeetingAudioPauseGate(
            initiallyPaused: isPaused,
            initialGeneration: initialMicGeneration,
            continuation: micContinuation
        )
        storedMicPauseGate = micPauseGate

        let micDiarizer: MeetingSpeakerDiarizer?
        if captureMode.usesRoomMicrophoneDiarization {
            let diarizer = MeetingSpeakerDiarizer()
            do {
                try await diarizer.prepare(allowDownload: false)
                await enrollRoomVoiceProfileIfAvailable(on: diarizer)
                micDiarizer = diarizer
                roomDiarizer = diarizer
            } catch {
                diarizer.cleanup()
                micDiarizer = nil
                roomDiarizer = nil
                log.warning("Room speaker diarization unavailable: \(error.localizedDescription)")
            }
        } else {
            micDiarizer = nil
            roomDiarizer = nil
        }

        let roomNemotron: MeetingNemotronDiarizer?
        if captureMode.usesRoomMicrophoneDiarization {
            roomNemotron = await adoptNemotronDiarizer(from: nemotronLoad)
        } else {
            roomNemotron = nil
        }

        let micSpeaker: MeetingSpeaker = captureMode.usesRoomMicrophoneDiarization
            ? .participant(id: "SPEAKER_0")
            : .you
        let micChannelLabel = captureMode.usesRoomMicrophoneDiarization ? "room" : "mic"

        let micTranscriber = MeetingStreamingTranscriber(
            backend: mic,
            locale: locale,
            language: SettingsManager.shared.transcriptionLanguage,
            vadManager: micVad,
            speaker: micSpeaker,
            channelLabel: micChannelLabel,
            diarizer: micDiarizer,
            initialPauseGeneration: initialMicGeneration,
            onAudioSamples: { [acousticEchoGate] samples, uptime in
                timelineTracker.recordFirstAudioIfNeeded(channel: .mic, captureUptime: uptime)
                audioRecorder?.append(samples, channel: .mic, uptime: uptime)
                if captureMode == .onlineCall {
                    acousticEchoGate.recordMicEnergy(samples: samples, uptime: uptime)
                }
                roomNemotron?.feedAudio(samples)
            },
            onFinal: makeUtteranceHandler(channel: .mic)
        )
        self.micTranscriber = micTranscriber

        try await setupMicEngine(
            inputDeviceUID: inputDeviceUID,
            pauseGate: micPauseGate,
            levelRef: micLevelRef
        )
        micPauseGate.setPaused(isPaused, generation: timelineTracker.currentPauseGeneration)
        guard !isTornDown, !Task.isCancelled else {
            stopMicCaptureSource()
            throw CancellationError()
        }
        micSessionStartedAt = Date()
        lastMicEngineStartAt = Date()
        micBufferTimestamp.withLock { $0 = Date() }

        micTranscriberTask = Task.detached(priority: .userInitiated) { [micTranscriber] in
            await micTranscriber.run(eventStream: micStream)
        }

        startLevelPolling(micLevelRef: micLevelRef)

        // --- Audio configuration change observer ---
        observeAudioConfigurationChanges()

        // --- Health watchdog ---
        startHealthWatchdog()

        guard captureMode == .onlineCall else {
            log.info("Meeting transcription engine started — room microphone channel active")
            return
        }

        // --- System audio channel ---
        guard #available(macOS 14.2, *) else {
            log.warning("System audio capture requires macOS 14.2+ — mic-only mode")
            return
        }

        guard let sys, let sysVad else {
            log.warning("System backend unavailable — continuing mic-only")
            return
        }

        storedSystemVadProvider = FluidAudioVADProvider(manager: sysVad)
        storedAudioRecorder = audioRecorder

        let capture = makeSystemCapture()
        systemCapture = capture

        let initialScope = resolveInitialCaptureScope()
        let initialGeneration = timelineTracker.currentPauseGeneration
        let (sysStream, sysContinuation) = AsyncStream<MeetingAudioStreamEvent>.makeStream(
            bufferingPolicy: MeetingAudioStreamBackpressure.eventBufferingPolicy
        )
        let systemPauseGate = MeetingAudioPauseGate(
            initiallyPaused: isPaused,
            initialGeneration: initialGeneration,
            continuation: sysContinuation
        )
        storedSystemPauseGate = systemPauseGate
        let captureStreams: SystemAudioCapture.EventCaptureStreams
        do {
            captureStreams = try await capture.bufferEventStream(
                scope: initialScope,
                pauseGate: systemPauseGate,
                eventStream: sysStream
            )
        } catch {
            if isTornDown || lifecycleGeneration != startGeneration {
                await capture.stop()
                if (systemCapture as AnyObject?) === capture {
                    systemCapture = nil
                }
                throw CancellationError()
            }
            log.error("System audio capture failed, continuing mic-only: \(error.localizedDescription)")
            systemPauseGate.finish()
            if storedSystemPauseGate === systemPauseGate {
                storedSystemPauseGate = nil
            }
            systemCapture = nil
            systemTransport = nil
            systemOutputDeviceName = nil
            onSystemAudioSourceChanged?(nil)
            systemOutputIsHeadphones = false
            usingProcessScope = false
            processScopeBringUpTask?.cancel()
            processResolver?.stop()
            processResolver = nil
            if let sys = systemBackend { await sys.tearDown() }
            systemBackend = nil
            systemSilenceTracker.markTripped()
            onWarning?(error.localizedDescription)
            onSystemAudioSilent?(.captureFailed)
            return
        }
        guard !isTornDown, !Task.isCancelled, lifecycleGeneration == startGeneration else {
            await capture.stop()
            systemPauseGate.finish()
            if (systemCapture as AnyObject?) === capture {
                systemCapture = nil
            }
            if storedSystemPauseGate === systemPauseGate {
                storedSystemPauseGate = nil
            }
            throw CancellationError()
        }
        let syncedStartGeneration = timelineTracker.currentPauseGeneration
        systemPauseGate.setPaused(isPaused, generation: syncedStartGeneration)
        systemTransport = captureStreams.resolvedDeviceTransport
        systemOutputDeviceName = capture.outputDeviceName
        onSystemAudioSourceChanged?(systemOutputDeviceName)
        systemOutputIsHeadphones = MeetingAudioTransportInfo.defaultOutputIsHeadphones()
        usingProcessScope = !captureStreams.isDeviceScoped

        let systemDiarizer = await adoptNemotronDiarizer(from: nemotronLoad)
        guard !isTornDown,
              !Task.isCancelled,
              lifecycleGeneration == startGeneration,
              (systemCapture as AnyObject?) === capture
        else {
            await capture.stop()
            systemPauseGate.finish()
            if (systemCapture as AnyObject?) === capture {
                systemCapture = nil
            }
            if storedSystemPauseGate === systemPauseGate {
                storedSystemPauseGate = nil
            }
            systemDiarizer?.cleanup()
            if finishedSpeakerTimeline?.diarizer === systemDiarizer {
                finishedSpeakerTimeline = nil
            }
            throw CancellationError()
        }

        let postDiarizerGeneration = timelineTracker.currentPauseGeneration
        systemPauseGate.setPaused(isPaused, generation: postDiarizerGeneration)

        let systemTranscriber = MeetingStreamingTranscriber(
            backend: sys,
            locale: locale,
            language: SettingsManager.shared.transcriptionLanguage,
            vadManager: sysVad,
            speaker: MeetingSpeaker.them,
            channelLabel: "system",
            diarizer: systemDiarizer,
            initialPauseGeneration: initialGeneration,
            onAudioSamples: { [acousticEchoGate] samples, uptime in
                timelineTracker.recordFirstAudioIfNeeded(channel: .system, captureUptime: uptime)
                audioRecorder?.append(samples, channel: .system, uptime: uptime)
                acousticEchoGate.recordSystemEnergy(samples: samples, uptime: uptime)
            },
            onFinal: makeUtteranceHandler(channel: .system)
        )
        self.systemTranscriber = systemTranscriber

        systemTranscriberTask = Task.detached(priority: .userInitiated) { [systemTranscriber] in
            await systemTranscriber.run(eventStream: captureStreams.systemAudio)
        }

        // Device-switch and process-scope listeners run only after the initial consumer
        // is published so a concurrent restart can never be overwritten during startup.
        if captureStreams.isDeviceScoped {
            capture.startObservingDefaultOutputChanges { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.handleSystemAudioDeviceChanged()
                }
            }
        }

        processResolver?.onChange = { [weak self] resolved in
            Task { @MainActor [weak self] in
                await self?.handleProcessResolverChanged(resolved)
            }
        }

        if SettingsManager.shared.meetingProcessScopedTapsEnabled,
           !usingProcessScope,
           processResolver != nil {
            startProcessScopeBringUpWatcher()
        }

        startSystemSilenceWatchdog()

        // Reconcile if default output switched while awaiting Nemotron diarizer load.
        if captureStreams.isDeviceScoped,
           let boundUID = captureStreams.boundDeviceUID,
           let currentDefaultUID = SystemAudioCapture.currentDefaultOutputDeviceUID(),
           currentDefaultUID != boundUID {
            log.warning("Default output device changed during startup — restarting system audio tap")
            await restartSystemCapture(scope: .device(nil))
        }

        log.info("Meeting transcription engine started — mic + system channels active")
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        isPaused = paused
        let generation = channelTimelineTracker?.setPaused(paused, uptime: nowUptime) ?? 0
        if paused {
            storedMicPauseGate?.setPaused(true, generation: generation)
            storedSystemPauseGate?.setPaused(true, generation: generation)
            storedAudioRecorder?.setPaused(true, uptime: nowUptime)
            attachedLiveAudioMeter?.setPaused(true)
            micLevel = 0
            systemLevel = 0
            micHealthState.withLock { $0.digitalSilenceStartedAt = nil }
        } else {
            storedMicPauseGate?.setPaused(false, generation: generation)
            storedSystemPauseGate?.setPaused(false, generation: generation)
            storedAudioRecorder?.setPaused(false, uptime: nowUptime)
            attachedLiveAudioMeter?.setPaused(false)
            micBufferTimestamp.withLock { $0 = Date() }
            let hasReceivedAnyBuffer = micHealthState.withLock { state in
                state.digitalSilenceStartedAt = nil
                return state.receivedBufferCount > 0
            }
            if !hasReceivedAnyBuffer {
                micSessionStartedAt = Date()
            }
        }
    }

    private func startLevelPolling(micLevelRef: OSAllocatedUnfairLock<Float>) {
        levelPollingTask?.cancel()
        levelPollingTask = Task { [weak self] in
            while !Task.isCancelled {
                let interval = MeetingLiveAudioMeter.pollingInterval(for: SystemLoadMonitor.shared.level)
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { break }
                if self.isPaused {
                    if self.micLevel != 0 { self.micLevel = 0 }
                    if self.systemLevel != 0 { self.systemLevel = 0 }
                    self.attachedLiveAudioMeter?.setPaused(true)
                    continue
                }
                let rawMic = micLevelRef.withLock { $0 }
                let rawSys: Float
                if #available(macOS 14.2, *),
                   let capture = self.systemCapture as? any MeetingSystemCaptureControlling {
                    rawSys = capture.audioLevel
                } else {
                    rawSys = 0
                }
                if abs(self.micLevel - rawMic) > 0.008 || (rawMic == 0 && self.micLevel != 0) {
                    self.micLevel = rawMic
                }
                if abs(self.systemLevel - rawSys) > 0.008 || (rawSys == 0 && self.systemLevel != 0) {
                    self.systemLevel = rawSys
                }
                self.attachedLiveAudioMeter?.update(micLevel: rawMic, systemLevel: rawSys)
            }
        }
    }

    nonisolated static func locale(forTranscriptionLanguage language: String) -> Locale {
        language == "auto" ? Locale.current : Locale(identifier: language)
    }

    private func makeUtteranceHandler(
        channel: MeetingAudioRecorder.Channel
    ) -> @Sendable (MeetingTranscribedSegment) async -> Void {
        { [weak self] segment in
            await self?.emitUtterance(segment, channel: channel)
        }
    }

    private func emitUtterance(_ segment: MeetingTranscribedSegment, channel: MeetingAudioRecorder.Channel) {
        guard !shouldSuppressLateUtterances else { return }
        let referenceDate = transcriptionReferenceDate ?? Date()
        let leadingSilence = storedAudioRecorder?.recordedLeadingSilenceSeconds(for: channel)
            ?? channelTimelineTracker?.leadingSilenceSeconds(for: channel)
            ?? 0
        let segmentMediaOffset = max(0, leadingSilence + segment.start)
        let pauseOffsetAdjustment = channelTimelineTracker?.wallClockPauseOffset(
            forPauseGeneration: segment.pauseGeneration
        ) ?? 0
        let timestamp = referenceDate.addingTimeInterval(segmentMediaOffset + pauseOffsetAdjustment)
        let mediaOffset = baseMediaOffsetSeconds + segmentMediaOffset
        let utterance = MeetingUtterance(
            id: UUID(),
            text: segment.text,
            speaker: segment.speaker,
            timestamp: timestamp,
            mediaOffsetSeconds: mediaOffset
        )

        if currentCaptureMode == .onlineCall {
            if channel == .system {
                acousticEchoGate.recordSystemUtterance(utterance)
            } else if channel == .mic && utterance.speaker == .you,
                      (systemTransport?.allowsAcousticEchoGate ?? false),
                      !systemOutputIsHeadphones {
                let micStartUptime = sessionStartedUptime + segmentMediaOffset + pauseOffsetAdjustment
                let endOffset = max(segmentMediaOffset, leadingSilence + segment.end)
                let micEndUptime = sessionStartedUptime + endOffset + pauseOffsetAdjustment
                if acousticEchoGate.shouldSuppressShortMicEcho(
                    micText: utterance.text,
                    micTimestamp: utterance.timestamp,
                    micStartUptime: micStartUptime,
                    micEndUptime: micEndUptime
                ) {
                    log.debug("Suppressed short acoustic echo on mic channel")
                    return
                }
            }
        }

        utteranceSpans.append(MeetingUtteranceSpan(
            utteranceID: utterance.id,
            channel: channel,
            text: segment.text,
            timestamp: utterance.timestamp,
            start: segment.start,
            end: segment.end,
            words: segment.words
        ))
        onUtterance?(utterance)
    }

    /// Optional: without the model, calls keep the plain "Them" label and
    /// Room Mode keeps its live Sortformer labels.
    private static func loadNemotronDiarizer() async -> MeetingNemotronDiarizer? {
        guard MeetingNemotronDiarizer.isDownloaded() else { return nil }
        let diarizer = MeetingNemotronDiarizer()
        do {
            try await diarizer.prepare()
            return diarizer
        } catch {
            diarizer.cleanup()
            Logger.resonant("MeetingTranscriptionEngine")
                .warning("Nemotron 3 speaker diarization unavailable: \(error.localizedDescription)")
            return nil
        }
    }

    private func adoptNemotronDiarizer(
        from load: Task<MeetingNemotronDiarizer?, Never>?
    ) async -> MeetingNemotronDiarizer? {
        guard let load else { return nil }
        let diarizer = await load.value
        guard !isTornDown else {
            diarizer?.cleanup()
            return nil
        }
        nemotronDiarizer = diarizer
        return diarizer
    }

    private func enrollRoomVoiceProfileIfAvailable(on diarizer: MeetingSpeakerDiarizer) async {
        let store = MeetingVoiceProfileStore()
        guard store.hasEnrollment else { return }

        do {
            let rootURL = store.rootURL
            let enrollmentFileName = store.enrollmentFileName
            let samples = try await Task.detached(priority: .userInitiated) {
                try MeetingVoiceProfileStore(
                    rootURL: rootURL,
                    enrollmentFileName: enrollmentFileName
                ).loadEnrollmentSamples()
            }.value

            let didEnroll = try await Task.detached(priority: .userInitiated) {
                try diarizer.enrollLocalUserVoice(samples: samples)
            }.value

            if didEnroll {
                log.info("Room Mode Voice ID enrollment ready")
            } else {
                log.warning("Room Mode Voice ID enrollment skipped: no speaker slot")
            }
        } catch {
            log.warning("Room Mode Voice ID enrollment unavailable: \(error.localizedDescription)")
        }
    }

    // MARK: - System-Audio Silence Watchdog

    private func startSystemSilenceWatchdog() {
        systemSilenceTracker = MeetingAudioHealthPolicy.SystemSilenceTracker()

        systemSilenceWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { break }
                self.tickSystemSilenceWatchdog()
            }
        }
    }

    private func tickSystemSilenceWatchdog() {
        let receivedBuffers: Int
        let hasNonZeroAudio: Bool
        if #available(macOS 14.2, *),
           let capture = systemCapture as? any MeetingSystemCaptureControlling {
            receivedBuffers = capture.receivedBufferCount
            hasNonZeroAudio = capture.hasReceivedNonZeroAudio
        } else {
            receivedBuffers = 0
            hasNonZeroAudio = false
        }

        switch systemSilenceTracker.tick(
            dt: 1.0,
            isPaused: isPaused,
            isRestarting: isSystemCaptureRestarting,
            micLevel: micLevel,
            systemLevel: systemLevel,
            receivedBufferCount: receivedBuffers,
            hasReceivedNonZeroAudio: hasNonZeroAudio
        ) {
        case .healthy:
            break
        case .restartStalledTap:
            log.warning("System audio tap delivered 0 buffers — restarting tap")
            if #available(macOS 14.2, *) {
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    await self.restartSystemCapture(
                        scope: self.resolveInitialCaptureScope(),
                        isDeviceSwitch: false
                    )
                }
            }
        case .tripSilentSystem:
            log.warning("System audio silent past threshold with active mic — tripping watchdog")
            onSystemAudioSilent?(.noAudioDetected)
        case .recovered:
            log.info("System audio recovered after silence trip")
            onSystemAudioRecovered?()
        }
    }

    // MARK: - System Audio Device-Switch Handling

    /// Invoked when `kAudioHardwarePropertyDefaultOutputDevice` changes mid-session.
    /// Delegates to the shared restart path against the new default output.
    @available(macOS 14.2, *)
    private func handleSystemAudioDeviceChanged() async {
        log.warning("Default output device changed — restarting system audio tap")
        await restartSystemCapture(scope: .device(nil))
    }

    // MARK: - Process-Scoped Capture

    /// Decides which `CaptureScope` to use for the initial tap, based on the opt-in
    /// setting, running meeting apps, and OS version. On macOS 26+ we hand bundle IDs
    /// directly to `CATapDescription.bundleIDs`; on older systems we enumerate
    /// `NSWorkspace.runningApplications` and translate PIDs via the resolver.
    @available(macOS 14.2, *)
    private func resolveInitialCaptureScope() -> SystemAudioCapture.CaptureScope {
        guard SettingsManager.shared.meetingProcessScopedTapsEnabled else {
            return .device(nil)
        }

        if #available(macOS 26.0, *) {
            log.info("Process-scoped requested: using bundleIDs path (macOS 26+)")
            return .bundleIDs(MeetingAudioProcessResolver.knownMeetingBundleIDs)
        }

        let resolver: MeetingAudioProcessResolver
        if let existing = processResolver {
            resolver = existing
        } else {
            let created = MeetingAudioProcessResolver()
            created.start()
            processResolver = created
            resolver = created
        }

        let initialIDs = resolver.current.ids
        guard !initialIDs.isEmpty else {
            log.info("Process-scoped requested but no meeting app running; falling back to device scope with bring-up watcher")
            return .device(nil)
        }

        log.info("Process-scoped requested: \(initialIDs.count) meeting process(es) resolved")
        return .processObjectIDs(initialIDs)
    }

    /// Called by the resolver when the set of running meeting apps changes.
    /// Restarts the system tap against the new PID list — no-op on macOS 26+.
    @available(macOS 14.2, *)
    private func handleProcessResolverChanged(_ resolved: MeetingAudioProcessResolver.ResolvedProcesses) async {
        guard !isSystemCaptureRestarting else { return }

        if !usingProcessScope {
            // First discovery — upgrade from device scope.
            if !resolved.ids.isEmpty {
                await upgradeToProcessScope(ids: resolved.ids)
            }
            return
        }

        // Already process-scoped: restart against new PID set (or fall back if empty).
        if resolved.ids.isEmpty {
            log.info("All meeting apps quit; leaving last-known process tap in place until new app appears")
            return
        }
        await restartSystemCapture(scope: .processObjectIDs(resolved.ids))
    }

    @available(macOS 14.2, *)
    private func startProcessScopeBringUpWatcher() {
        processScopeBringUpTask?.cancel()
        processScopeBringUpTask = Task { [weak self] in
            let deadline = Date().addingTimeInterval(30)
            while !Task.isCancelled, Date() < deadline {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                guard !self.usingProcessScope,
                      let resolver = self.processResolver,
                      !resolver.current.ids.isEmpty
                else { continue }
                await self.upgradeToProcessScope(ids: resolver.current.ids)
                return
            }
        }
    }

    @available(macOS 14.2, *)
    private func upgradeToProcessScope(ids: [AudioObjectID]) async {
        guard !usingProcessScope, !ids.isEmpty else { return }
        log.info("Upgrading capture scope: device → processObjectIDs (\(ids.count))")
        await restartSystemCapture(scope: .processObjectIDs(ids))
        if usingProcessScope {
            processScopeBringUpTask?.cancel()
            processScopeBringUpTask = nil
        }
    }

    @available(macOS 14.2, *)
    private func makeSystemCapture() -> any MeetingSystemCaptureControlling {
        if let custom = systemCaptureFactory?() as? any MeetingSystemCaptureControlling {
            return custom
        }
        return SystemAudioCapture()
    }

    var systemTranscriberForTesting: MeetingStreamingTranscriber? { systemTranscriber }
    var activeSystemCaptureForTesting: Any? { systemCapture }
    var systemTranscriberTaskForTesting: Task<Void, Never>? { systemTranscriberTask }
    var lingeringSystemTranscriberTaskCountForTesting: Int { lingeringSystemTranscriberTasks.count }

    @available(macOS 14.2, *)
    func configureForSystemCaptureRestartTesting(
        systemCaptureFactory: @escaping () -> Any,
        backend: any MeetingTranscriptionBackend,
        vadProvider: any MeetingVADProvider,
        initialCapture: any MeetingSystemCaptureControlling,
        initialTranscriber: MeetingStreamingTranscriber?,
        initialTranscriberTask: Task<Void, Never>?,
        micCaptureSource: (any MeetingMicrophoneCaptureSource)? = nil
    ) {
        self.isTornDown = false
        self.lifecycleGeneration &+= 1
        self.restartTimedOutDuringFlush = false
        self.lingeringSystemTranscriberTasks.removeAll()
        self.drainingSystemTranscriberTask = nil
        self.transcriptionReferenceDate = Date()
        self.storedLocale = Locale(identifier: "en")
        self.systemCaptureFactory = systemCaptureFactory
        self.systemBackend = backend
        self.storedSystemVadProvider = vadProvider
        self.systemCapture = initialCapture
        self.systemTranscriber = initialTranscriber
        self.systemTranscriberTask = initialTranscriberTask
        self.micCaptureSource = micCaptureSource
    }

    func configureForTeardownTesting(
        micBackend: (any MeetingTranscriptionBackend)? = nil,
        micTranscriberTask: Task<Void, Never>? = nil,
        systemTranscriberTask: Task<Void, Never>? = nil
    ) {
        self.isTornDown = false
        self.shouldSuppressLateUtterances = false
        self.restartTimedOutDuringFlush = false
        self.lingeringSystemTranscriberTasks.removeAll()
        self.drainingSystemTranscriberTask = nil
        self.transcriptionReferenceDate = Date()
        self.micBackend = micBackend
        self.micTranscriberTask = micTranscriberTask
        self.systemTranscriberTask = systemTranscriberTask
    }

    func makeUtteranceHandlerForTesting(channel: MeetingAudioRecorder.Channel) -> @Sendable (MeetingTranscribedSegment) async -> Void {
        makeUtteranceHandler(channel: channel)
    }

    @available(macOS 14.2, *)
    func triggerSystemCaptureRestartForTesting(scope: SystemAudioCapture.CaptureScope = .device(nil)) async {
        await restartSystemCapture(scope: scope)
    }

    /// Shared restart path used by both default-output-device changes and scope
    /// upgrades. Tears down the existing system capture and re-spawns against the
    /// requested scope without touching the mic, backend, or VAD.
    @available(macOS 14.2, *)
    private func restartSystemCapture(
        scope: SystemAudioCapture.CaptureScope,
        isDeviceSwitch: Bool = true
    ) async {
        guard !isTornDown, !isSystemCaptureRestarting, activeSystemRestartTask == nil else { return }
        guard systemBackend != nil, storedSystemVadProvider != nil else {
            log.debug("Scope restart ignored — no active system backend")
            return
        }

        let generation = lifecycleGeneration
        let restartGeneration = systemRestartGeneration
        isSystemCaptureRestarting = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSystemCaptureRestart(
                scope: scope,
                generation: generation,
                restartGeneration: restartGeneration,
                isDeviceSwitch: isDeviceSwitch
            )
        }
        activeSystemRestartTask = task
        await task.value
    }

    @available(macOS 14.2, *)
    private func performSystemCaptureRestart(
        scope: SystemAudioCapture.CaptureScope,
        generation: UInt64,
        restartGeneration: UInt64,
        isDeviceSwitch: Bool
    ) async {
        defer {
            isSystemCaptureRestarting = false
            activeSystemRestartTask = nil
        }

        guard !isTornDown,
              !Task.isCancelled,
              lifecycleGeneration == generation,
              systemRestartGeneration == restartGeneration,
              lingeringSystemTranscriberTasks.isEmpty,
              let sys = systemBackend,
              let sysVad = storedSystemVadProvider
        else { return }

        let oldSystemTranscriberTask = systemTranscriberTask
        let previousSystemTranscriber = systemTranscriber
        drainingSystemTranscriberTask = oldSystemTranscriberTask
        systemTranscriberTask = nil
        systemTranscriber = nil
        storedSystemPauseGate?.finish()
        storedSystemPauseGate = nil

        if let oldCapture = systemCapture as? any MeetingSystemCaptureControlling {
            systemCapture = nil
            await oldCapture.stop()
        } else {
            systemCapture = nil
        }

        guard !isTornDown,
              !Task.isCancelled,
              lifecycleGeneration == generation,
              systemRestartGeneration == restartGeneration
        else {
            return
        }

        if let oldSystemTranscriberTask {
            let drain = await Self.drainTranscriberTasks(
                [oldSystemTranscriberTask],
                flushTimeout: restartDrainFlushTimeoutForTesting,
                cancelGrace: restartDrainCancelGraceForTesting,
                cancelTasksOnCallerCancellation: false
            )
            if drain.timedOutDuringFlush {
                restartTimedOutDuringFlush = true
            }
            if isTornDown || Task.isCancelled || systemRestartGeneration != restartGeneration {
                if drain.allTasksExited, drainingSystemTranscriberTask == oldSystemTranscriberTask {
                    drainingSystemTranscriberTask = nil
                }
                return
            }
            if drainingSystemTranscriberTask == oldSystemTranscriberTask {
                drainingSystemTranscriberTask = nil
            }
            if !drain.allTasksExited {
                lingeringSystemTranscriberTasks.append(oldSystemTranscriberTask)
                log.error("Previous system transcriber task outlived restart drain; retaining ownership and refusing backend reuse until teardown")
                systemSilenceTracker.markTripped()
                onWarning?("System audio could not restart because the previous transcription task is still finishing.")
                onSystemAudioSilent?(.captureFailed)
                return
            }
        } else {
            drainingSystemTranscriberTask = nil
        }

        guard !isTornDown,
              !Task.isCancelled,
              lifecycleGeneration == generation,
              systemRestartGeneration == restartGeneration,
              systemBackend != nil
        else { return }

        let newCapture = makeSystemCapture()
        systemCapture = newCapture

        let startGeneration = channelTimelineTracker?.currentPauseGeneration ?? 0
        let (sysStream, sysContinuation) = AsyncStream<MeetingAudioStreamEvent>.makeStream(
            bufferingPolicy: MeetingAudioStreamBackpressure.eventBufferingPolicy
        )
        let systemPauseGate = MeetingAudioPauseGate(
            initiallyPaused: isPaused,
            initialGeneration: startGeneration,
            continuation: sysContinuation
        )
        storedSystemPauseGate = systemPauseGate
        let newStreams: SystemAudioCapture.EventCaptureStreams
        do {
            newStreams = try await newCapture.bufferEventStream(
                scope: scope,
                pauseGate: systemPauseGate,
                eventStream: sysStream
            )
        } catch {
            await newCapture.stop()
            systemPauseGate.finish()
            if storedSystemPauseGate === systemPauseGate {
                storedSystemPauseGate = nil
            }
            if (systemCapture as AnyObject?) === newCapture {
                systemCapture = nil
            }
            guard !isTornDown,
                  !Task.isCancelled,
                  lifecycleGeneration == generation,
                  systemRestartGeneration == restartGeneration
            else {
                return
            }
            log.error("Scope restart failed: \(error.localizedDescription)")
            systemSilenceTracker.markTripped()
            onSystemAudioSilent?(.captureFailed)
            return
        }

        guard !isTornDown,
              !Task.isCancelled,
              lifecycleGeneration == generation,
              systemRestartGeneration == restartGeneration,
              systemBackend != nil
        else {
            await newCapture.stop()
            systemPauseGate.finish()
            if storedSystemPauseGate === systemPauseGate {
                storedSystemPauseGate = nil
            }
            if (systemCapture as AnyObject?) === newCapture {
                systemCapture = nil
            }
            return
        }

        let syncedGeneration = channelTimelineTracker?.currentPauseGeneration ?? startGeneration
        systemPauseGate.setPaused(isPaused, generation: syncedGeneration)

        systemTransport = newStreams.resolvedDeviceTransport
        systemOutputDeviceName = newCapture.outputDeviceName
        onSystemAudioSourceChanged?(systemOutputDeviceName)
        systemOutputIsHeadphones = MeetingAudioTransportInfo.defaultOutputIsHeadphones()
        usingProcessScope = !newStreams.isDeviceScoped

        if newStreams.isDeviceScoped {
            newCapture.startObservingDefaultOutputChanges { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.handleSystemAudioDeviceChanged()
                }
            }
        }

        let audioRecorder = storedAudioRecorder
        let timelineTracker = channelTimelineTracker
        let locale = storedLocale ?? Self.locale(forTranscriptionLanguage: SettingsManager.shared.transcriptionLanguage)
        // Preserve the channel timeline offset from the drained previous transcriber so
        // timestamps and the shared diarizer stay aligned across capture restarts.
        let resumedSampleOffset = previousSystemTranscriber?.ingestedSampleCount ?? 0
        let systemTranscriber = MeetingStreamingTranscriber(
            backend: sys,
            locale: locale,
            language: SettingsManager.shared.transcriptionLanguage,
            vadProvider: sysVad,
            speaker: MeetingSpeaker.them,
            channelLabel: "system-restart",
            diarizer: nemotronDiarizer,
            initialSampleOffset: resumedSampleOffset,
            initialPauseGeneration: startGeneration,
            onAudioSamples: { [acousticEchoGate] samples, uptime in
                timelineTracker?.recordFirstAudioIfNeeded(channel: .system, captureUptime: uptime)
                audioRecorder?.append(samples, channel: .system, uptime: uptime)
                acousticEchoGate.recordSystemEnergy(samples: samples, uptime: uptime)
            },
            onFinal: makeUtteranceHandler(channel: .system)
        )
        self.systemTranscriber = systemTranscriber

        systemTranscriberTask = Task.detached(priority: .userInitiated) { [systemTranscriber] in
            await systemTranscriber.run(eventStream: newStreams.systemAudio)
        }

        systemSilenceTracker.resetForTapRestart(isDeviceSwitch: isDeviceSwitch)

        if newStreams.isDeviceScoped,
           let boundUID = newStreams.boundDeviceUID,
           let currentDefaultUID = SystemAudioCapture.currentDefaultOutputDeviceUID(),
           currentDefaultUID != boundUID {
            Task { @MainActor [weak self] in
                await self?.handleSystemAudioDeviceChanged()
            }
        }

        let scopeLabel = newStreams.isDeviceScoped ? "device" : "process"
        log.info("System capture scope restart complete (scope: \(scopeLabel, privacy: .public))")
    }

    // MARK: - Audio Configuration Change Handling

    func switchMicrophoneInput(to inputDeviceUID: String?) {
        let hadSilentMicWarning = didWarnSilentMic
        storedInputDeviceUID = inputDeviceUID
        failedMicrophoneUIDs.removeAll()
        retriedMicWithSystemDefault = false
        micStallRestartCount = 0
        micDigitalSilenceRestartCount = 0
        didWarnSilentMic = false
        micHealthState.withLock { $0 = MeetingMicCaptureHealthState() }
        micSessionStartedAt = Date()
        if hadSilentMicWarning {
            onMicrophoneRecovered?()
        }
        let routeLabel = inputDeviceUID == nil ? "system default" : "selected input"
        log.notice("Switching meeting microphone route to \(routeLabel, privacy: .public)")
        restartMicEngine()
    }

    /// Observes AVAudioEngine.configurationChangeNotification to handle audio device
    /// changes (Bluetooth disconnect, headphone plug/unplug, etc.) that silently stop
    /// the engine from producing buffers.
    private func observeAudioConfigurationChanges() {
        guard let notificationObject = micCaptureSource?.configurationChangeNotificationObject else { return }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: notificationObject,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAudioConfigurationChange()
            }
        }
    }

    private func handleAudioConfigurationChange() {
        // AVAudioEngine posts a configuration-change notification ~100ms after every
        // engine.start() as its I/O unit initializes. Ignore notifications that arrive
        // within the cooldown window; the 10s health watchdog will still catch a
        // genuinely silent mic if this was a real device event.
        if let startedAt = lastMicEngineStartAt,
           Date().timeIntervalSince(startedAt) < Self.configChangeCooldownSeconds {
            log.debug("Audio configuration change inside start cooldown — ignoring")
            return
        }
        log.warning("Audio configuration changed — restarting mic engine")
        restartMicEngine()
    }

    /// Tears down the current mic source and rebuilds it, keeping the same
    /// stream continuation so the transcriber task keeps consuming seamlessly.
    private func restartMicEngine(attempt: Int = 1) {
        guard !isTornDown else { return }
        guard isRestarting.withLock({ guard !$0 else { return false }; $0 = true; return true }) else { return }
        guard let pauseGate = storedMicPauseGate,
              let levelRef = storedMicLevelRef else {
            log.error("Cannot restart mic engine — missing pause gate or level ref")
            isRestarting.withLock { $0 = false }
            return
        }

        let previousDeviceName = micCaptureSource?.displayName

        // Remove old observer before tearing down
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }

        // Tear down current mic source
        stopMicCaptureSource()

        // Rebuild after a short delay to let the audio subsystem settle.
        // The handle is stored so `teardown()` can cancel a pending restart
        // before it reopens the microphone post-stop.
        pendingMicRestartTask?.cancel()
        pendingMicRestartTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled, !self.isTornDown else { return }

            do {
                try await self.setupMicEngine(
                    inputDeviceUID: self.storedInputDeviceUID,
                    pauseGate: pauseGate,
                    levelRef: levelRef
                )
                guard !self.isTornDown else {
                    // teardown raced ahead — undo the capture source we just started
                    self.stopMicCaptureSource()
                    self.isRestarting.withLock { $0 = false }
                    return
                }
                self.micHealthState.withLock { $0 = MeetingMicCaptureHealthState() }
                self.micSessionStartedAt = Date()
                self.lastMicEngineStartAt = Date()
                self.observeAudioConfigurationChanges()
                self.micBufferTimestamp.withLock { $0 = Date() }
                self.isRestarting.withLock { $0 = false }
                self.log.info("Mic engine restarted successfully (attempt \(attempt))")
            } catch {
                self.isRestarting.withLock { $0 = false }
                self.log.error("Mic engine restart failed (attempt \(attempt)): \(error.localizedDescription)")

                if attempt < Self.maxRestartAttempts, !self.isTornDown {
                    let delay = 0.5 * Double(attempt)
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, !self.isTornDown else { return }
                    self.restartMicEngine(attempt: attempt + 1)
                } else if !self.isTornDown {
                    let deviceName = previousDeviceName ?? "your microphone"
                    self.log.error("Mic engine restart exhausted \(Self.maxRestartAttempts) attempts — recording cannot continue")
                    self.onFatalError?("Not receiving audio from \(deviceName). Check your microphone and try again.")
                }
            }
        }
    }

    // MARK: - Health Watchdog

    /// Periodically checks that mic buffers are still flowing and carrying non-zero audio.
    /// Restarts or falls back if the mic stalls or delivers extended digital silence.
    private func startHealthWatchdog() {
        healthWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled, !self.isTornDown else { break }

                let paused = self.isPaused
                let muted = self.micMutedForDictation.withLock { $0 }
                let restarting = self.isRestarting.withLock { $0 }
                if paused || muted {
                    self.micBufferTimestamp.withLock { $0 = Date() }
                    self.micHealthState.withLock { $0.digitalSilenceStartedAt = nil }
                    continue
                }

                let now = Date()
                let snapshot = self.micHealthState.withLock { $0 }
                if self.didWarnSilentMic, snapshot.hasEverReceivedNonZeroAudio {
                    self.didWarnSilentMic = false
                    self.log.info("Microphone audio recovered from digital silence")
                    self.onMicrophoneRecovered?()
                }

                let lastBuffer = self.micBufferTimestamp.withLock { $0 }
                let secondsSinceEngineStart = now.timeIntervalSince(self.micSessionStartedAt)
                let secondsSinceLastBuffer = snapshot.receivedBufferCount > 0
                    ? now.timeIntervalSince(lastBuffer)
                    : nil
                let secondsOfDigitalSilence = snapshot.digitalSilenceStartedAt.map {
                    now.timeIntervalSince($0)
                }

                let decision = MeetingAudioHealthPolicy.evaluateMicHealth(
                    secondsSinceEngineStart: secondsSinceEngineStart,
                    hasReceivedAnyBuffer: snapshot.receivedBufferCount > 0,
                    secondsSinceLastBuffer: secondsSinceLastBuffer,
                    hasEverReceivedNonZeroAudio: snapshot.hasEverReceivedNonZeroAudio,
                    secondsOfDigitalSilence: secondsOfDigitalSilence,
                    isPaused: paused,
                    isMutedForDictation: muted,
                    isRestarting: restarting,
                    stallRestartsSoFar: self.micStallRestartCount,
                    digitalSilenceRestartsSoFar: self.micDigitalSilenceRestartCount,
                    didWarnSilentMic: self.didWarnSilentMic
                )

                switch decision {
                case .healthy:
                    break
                case .restartStalled:
                    self.micStallRestartCount += 1
                    self.fallbackOrRestartStalledMic(reason: "stalled")
                case .restartDigitalSilence:
                    self.micDigitalSilenceRestartCount += 1
                    self.fallbackOrRestartStalledMic(reason: "digital silence")
                case .warnSilentMic:
                    self.didWarnSilentMic = true
                    let deviceName = self.micCaptureSource?.displayName ?? "your microphone"
                    let message = DictationMicrophoneGuidance.silentMicrophoneMessage(deviceName: deviceName)
                    self.log.warning("Microphone delivering digital silence")
                    self.onMicrophoneSilent?(message)
                case .fatalUnresponsive:
                    let deviceName = self.micCaptureSource?.displayName ?? "your microphone"
                    self.log.error("Microphone unresponsive after restarts")
                    self.onFatalError?("Not receiving audio from \(deviceName). Check your microphone and try again.")
                    return
                }
            }
        }
    }

    private func fallbackOrRestartStalledMic(reason: String) {
        if let failedUID = storedInputDeviceUID, !retriedMicWithSystemDefault {
            failedMicrophoneUIDs.insert(failedUID)
            retriedMicWithSystemDefault = true
            storedInputDeviceUID = nil
            log.error("Mic \(reason, privacy: .public) on selected input — retrying with system default microphone")
        } else {
            log.error("Mic \(reason, privacy: .public) — attempting restart")
        }
        restartMicEngine()
    }

    // MARK: - Teardown

    /// Strict teardown order: stop producers → settle in-flight restarts → drain/flush transcribers → release backends/diarizers.
    @discardableResult
    func teardown(
        policy: TeardownPolicy = .finalize(),
        awaitResourceRelease: Bool = false,
        onLingeringTasksRegistered: (@Sendable () -> Void)? = nil,
        onLingeringTasksExited: (@Sendable () -> Void)? = nil
    ) async -> TeardownReport {
        log.info("Tearing down meeting transcription engine")
        // Set first so any in-flight restart task aborts before touching audio.
        isTornDown = true
        lifecycleGeneration &+= 1
        systemRestartGeneration &+= 1
        if case .discard = policy {
            shouldSuppressLateUtterances = true
        }

        // Remove config change observer
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }

        // Cancel watchdogs, timers, and pending restarts
        pendingMicRestartTask?.cancel()
        pendingMicRestartTask = nil
        healthWatchdogTask?.cancel()
        healthWatchdogTask = nil
        levelPollingTask?.cancel()
        levelPollingTask = nil
        attachedLiveAudioMeter?.reset()
        attachedLiveAudioMeter = nil
        systemSilenceWatchdogTask?.cancel()
        systemSilenceWatchdogTask = nil
        processScopeBringUpTask?.cancel()
        processScopeBringUpTask = nil
        processResolver?.stop()
        processResolver = nil

        // 1. Stop audio producers immediately so no post-stop mic/system audio is captured,
        // then settle any in-flight system capture restart before collecting transcribers.
        stopMicCaptureSource()
        storedMicPauseGate?.finish()
        storedMicPauseGate = nil

        if #available(macOS 14.2, *), let capture = systemCapture as? any MeetingSystemCaptureControlling {
            await capture.stop()
        }
        storedSystemPauseGate?.finish()
        storedSystemPauseGate = nil
        systemCapture = nil

        if let restartTask = activeSystemRestartTask {
            restartTask.cancel()
            await restartTask.value
            activeSystemRestartTask = nil
            if #available(macOS 14.2, *), let capture = systemCapture as? any MeetingSystemCaptureControlling {
                await capture.stop()
            }
            storedSystemPauseGate?.finish()
            storedSystemPauseGate = nil
            systemCapture = nil
        }
        let hadRestartFlushTimeout = restartTimedOutDuringFlush

        // 2. Drain transcriber tasks (flush accepted speech on finalize; cancel immediately on discard)
        let activeTranscriberTasks = [
            micTranscriberTask,
            systemTranscriberTask,
            drainingSystemTranscriberTask,
        ].compactMap { $0 } + lingeringSystemTranscriberTasks
        micTranscriberTask = nil
        systemTranscriberTask = nil
        drainingSystemTranscriberTask = nil
        lingeringSystemTranscriberTasks.removeAll()

        let drainResult: TranscriberDrainResult
        switch policy {
        case .finalize(let flushTimeout, let cancelGrace):
            drainResult = await Self.drainTranscriberTasks(
                activeTranscriberTasks,
                flushTimeout: flushTimeout,
                cancelGrace: cancelGrace
            )
        case .discard(let cancelGrace):
            drainResult = await Self.drainTranscriberTasks(
                activeTranscriberTasks,
                flushTimeout: .zero,
                cancelGrace: cancelGrace
            )
        }
        shouldSuppressLateUtterances = true
        micTranscriber = nil
        systemTranscriber = nil

        let finalLeadingSilence = storedAudioRecorder?.recordedLeadingSilenceSeconds(for: nemotronChannel)
            ?? channelTimelineTracker?.leadingSilenceSeconds(for: nemotronChannel)
            ?? 0
        isPaused = false
        channelTimelineTracker = nil

        // 3. Finalize diarizers & release shared models ONLY after consumers have quiesced; if a
        // non-cooperative task refused to exit within grace, defer resource cleanup
        // until the task finishes so live ASR/diarization never races teardown.
        let mic = micBackend
        let sys = systemBackend
        let capturedRoomDiarizer = roomDiarizer
        let capturedNemotronDiarizer = nemotronDiarizer
        let capturedNemotronChannel = nemotronChannel
        roomDiarizer = nil
        self.nemotronDiarizer = nil
        micBackend = nil
        systemBackend = nil
        let releaseVad = heldSharedVad
        heldSharedVad = false

        if drainResult.allTasksExited {
            capturedRoomDiarizer?.cleanup()
            if let capturedNemotronDiarizer {
                do {
                    try capturedNemotronDiarizer.finish()
                    finishedSpeakerTimeline = FinishedSpeakerTimeline(
                        channel: capturedNemotronChannel,
                        diarizer: capturedNemotronDiarizer,
                        keepsYou: capturedNemotronChannel == .mic,
                        leadingSilenceSeconds: finalLeadingSilence
                    )
                } catch {
                    capturedNemotronDiarizer.cleanup()
                    log.warning("Nemotron 3 timeline could not be finished: \(error.localizedDescription)")
                }
            }
            if mic != nil || sys != nil || releaseVad {
                if awaitResourceRelease {
                    if let mic { await mic.tearDown() }
                    if let sys { await sys.tearDown() }
                    if releaseVad { await MeetingSharedModelStore.shared.releaseVadManager() }
                } else {
                    Task.detached(priority: .utility) {
                        if let mic { await mic.tearDown() }
                        if let sys { await sys.tearDown() }
                        if releaseVad { await MeetingSharedModelStore.shared.releaseVadManager() }
                    }
                }
            }
        } else {
            log.error("Transcriber tasks did not exit within grace period; deferring backend/diarizer teardown until tasks finish")
            onLingeringTasksRegistered?()
            Task.detached(priority: .utility) {
                defer { onLingeringTasksExited?() }
                for task in activeTranscriberTasks {
                    _ = await task.value
                }
                capturedRoomDiarizer?.cleanup()
                capturedNemotronDiarizer?.cleanup()
                if let mic { await mic.tearDown() }
                if let sys { await sys.tearDown() }
                if releaseVad { await MeetingSharedModelStore.shared.releaseVadManager() }
            }
        }

        // 4. Clear stored state
        storedMicLevelRef = nil
        transcriptionReferenceDate = nil
        storedSystemVadProvider = nil
        storedAudioRecorder = nil
        storedLocale = nil
        isSystemCaptureRestarting = false
        restartTimedOutDuringFlush = false
        usingProcessScope = false
        retriedMicWithSystemDefault = false
        failedMicrophoneUIDs.removeAll()

        micLevel = 0
        micMutedForDictation.withLock { $0 = false }
        micHealthState.withLock { $0 = MeetingMicCaptureHealthState() }
        micStallRestartCount = 0
        micDigitalSilenceRestartCount = 0
        didWarnSilentMic = false
        systemLevel = 0
        systemTransport = nil
        systemOutputDeviceName = nil
        onSystemAudioSourceChanged?(nil)
        systemOutputIsHeadphones = false
        systemSilenceTracker = MeetingAudioHealthPolicy.SystemSilenceTracker()
        acousticEchoGate.reset()
        sessionStartedUptime = 0
        baseMediaOffsetSeconds = 0

        let report = TeardownReport(
            completedCleanly: drainResult.completedCleanly && !hadRestartFlushTimeout,
            allTranscriberTasksExited: drainResult.allTasksExited
        )
        return report
    }

    @discardableResult
    func teardown(discard: Bool) async -> TeardownReport {
        await teardown(policy: discard ? .discard() : .finalize())
    }

    @discardableResult
    nonisolated static func drainTranscriberTasks(
        _ tasks: [Task<Void, Never>],
        flushTimeout: Duration = .seconds(30),
        cancelGrace: Duration = .seconds(2),
        cancelTasksOnCallerCancellation: Bool = true
    ) async -> TranscriberDrainResult {
        guard !tasks.isEmpty else {
            return TranscriberDrainResult(
                completedCleanly: true,
                timedOutDuringFlush: false,
                allTasksExited: true
            )
        }
        if flushTimeout > .zero {
            let drained = await awaitTasks(tasks, timeout: flushTimeout)
            if drained {
                return TranscriberDrainResult(
                    completedCleanly: true,
                    timedOutDuringFlush: false,
                    allTasksExited: true
                )
            }
        }
        if Task.isCancelled && !cancelTasksOnCallerCancellation {
            return TranscriberDrainResult(
                completedCleanly: false,
                timedOutDuringFlush: false,
                allTasksExited: false
            )
        }
        for task in tasks {
            task.cancel()
        }
        let exited = await awaitTasks(tasks, timeout: cancelGrace)
        return TranscriberDrainResult(
            completedCleanly: false,
            timedOutDuringFlush: flushTimeout > .zero,
            allTasksExited: exited
        )
    }

    private nonisolated static func awaitTasks(_ tasks: [Task<Void, Never>], timeout: Duration) async -> Bool {
        let gate = TranscriberDrainGate()
        let waiter = Task.detached(priority: .userInitiated) {
            for task in tasks {
                _ = await task.value
            }
            gate.resolve(true)
        }
        let timer = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(for: timeout)
            gate.resolve(false)
        }
        let finishedInTime = await withTaskCancellationHandler {
            await gate.wait()
        } onCancel: {
            waiter.cancel()
            timer.cancel()
            gate.resolve(false)
        }
        timer.cancel()
        if !finishedInTime {
            waiter.cancel()
        }
        return finishedInTime
    }

    // MARK: - Mic Engine Setup

    /// Sets up the mic source through a small capture interface. The engine owns
    /// orchestration; the source owns hardware-specific capture details.
    private func setupMicEngine(
        inputDeviceUID: String?,
        pauseGate: MeetingAudioPauseGate,
        levelRef: OSAllocatedUnfairLock<Float>
    ) async throws {
        let permissionStatus = MeetingMicrophoneCapturePermission.statusDescription()
        log.notice("Mic setup requested permission=\(permissionStatus, privacy: .public) selected_uid_present=\((inputDeviceUID != nil), privacy: .public)")

        guard await MeetingMicrophoneCapturePermission.ensureMicrophoneAccess() else {
            log.error("Mic setup blocked: microphone permission is not authorized")
            throw MeetingAudioCaptureError.microphonePermissionDenied
        }
        // Permission can suspend while teardown wins. Re-check before even
        // constructing a source so a retired meeting cannot enqueue a fresh
        // microphone open after the permission sheet resolves.
        guard MeetingMicrophoneCaptureStartPolicy.shouldBeginSourceStart(
            isTornDown: isTornDown,
            isTaskCancelled: Task.isCancelled
        ) else { throw CancellationError() }

        let (_, unusedLegacyContinuation) = AsyncStream<AVAudioPCMBuffer>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let context = MeetingMicrophoneCaptureContext(
            continuation: unusedLegacyContinuation,
            pauseGate: pauseGate,
            levelRef: levelRef,
            bufferTimestamp: micBufferTimestamp,
            micMutedForDictation: micMutedForDictation,
            healthState: micHealthState,
            log: log
        )
        let selection: MicrophoneSelection
        let resolvedAutoDevice: AudioInputDevice?
        if let inputDeviceUID {
            selection = .device(inputDeviceUID)
            resolvedAutoDevice = nil
        } else if retriedMicWithSystemDefault {
            // Health-watchdog recovery explicitly requested system default; never auto-pick a failed running mic.
            selection = .systemDefault
            resolvedAutoDevice = nil
        } else if !SettingsManager.shared.meetingUseSelectedMicrophone {
            let runningUIDs = await Task.detached(priority: .userInitiated) {
                CoreAudioMeetingAudioSignalSource.runningInputDeviceUIDs()
            }.value
            guard !isTornDown, !Task.isCancelled else { throw CancellationError() }
            resolvedAutoDevice = await AudioInputDeviceManager.resolveMeetingMicrophone(
                using: SettingsManager.shared,
                runningDeviceUIDs: runningUIDs,
                excluding: failedMicrophoneUIDs
            )
            selection = resolvedAutoDevice.map { .device($0.id) } ?? .systemDefault
        } else {
            selection = .systemDefault
            resolvedAutoDevice = nil
        }

        let candidates: [AudioInputDevice]
        if let resolvedAutoDevice {
            candidates = [resolvedAutoDevice]
        } else {
            let primary = await AudioInputDeviceManager.configuredCandidates(
                using: SettingsManager.shared,
                selection: selection,
                excluding: failedMicrophoneUIDs
            )
            if primary.isEmpty && !failedMicrophoneUIDs.isEmpty {
                candidates = await AudioInputDeviceManager.configuredCandidates(
                    using: SettingsManager.shared,
                    selection: selection
                )
            } else {
                candidates = primary
            }
        }
        guard !isTornDown, !Task.isCancelled else { throw CancellationError() }
        guard let device = candidates.first else { throw MeetingAudioCaptureError.noInputDevice }
        let source = MeetingMicrophoneCaptureSourceFactory.make(inputDeviceUID: device.id, context: context)

        do {
            try await startMicCaptureSource(source)
            let resolvedUID = source.resolvedDeviceUID ?? device.id
            storedInputDeviceUID = resolvedUID
            onMicrophoneInputChanged?(resolvedUID, source.displayName, source.usesSystemDefault)
            return
        } catch {
            guard !isTornDown, !Task.isCancelled else { throw CancellationError() }
            let fallbackCandidates = await AudioInputDeviceManager.configuredCandidates(
                using: SettingsManager.shared,
                selection: selection,
                excluding: failedMicrophoneUIDs.union([device.id])
            )
            guard !isTornDown, !Task.isCancelled else { throw CancellationError() }
            guard let fallbackDevice = fallbackCandidates.first else { throw error }
            let fallback = MeetingMicrophoneCaptureSourceFactory.make(inputDeviceUID: fallbackDevice.id, context: context)
            try await startMicCaptureSource(fallback)
            let resolvedUID = fallback.resolvedDeviceUID ?? fallbackDevice.id
            storedInputDeviceUID = resolvedUID
            retriedMicWithSystemDefault = fallback.usesSystemDefault
            log.notice("Preferred microphone unavailable; switched to \(fallbackDevice.name, privacy: .private(mask: .hash))")
            onMicrophoneInputChanged?(resolvedUID, fallback.displayName, fallback.usesSystemDefault)
        }
    }

    /// Installs ownership before suspension so teardown can always enqueue a
    /// stop behind an in-flight source start on the shared lifecycle queue.
    private func startMicCaptureSource(
        _ source: any MeetingMicrophoneCaptureSource
    ) async throws {
        guard MeetingMicrophoneCaptureStartPolicy.shouldBeginSourceStart(
            isTornDown: isTornDown,
            isTaskCancelled: Task.isCancelled
        ) else { throw CancellationError() }

        micCaptureSource = source
        do {
            try await source.start()
        } catch {
            discardMicCaptureSource(source)
            throw error
        }

        guard MeetingMicrophoneCaptureStartPolicy.shouldRetainStartedSource(
            isTornDown: isTornDown,
            isTaskCancelled: Task.isCancelled,
            isStillCurrent: isCurrentMicCaptureSource(source)
        ) else {
            discardMicCaptureSource(source)
            throw CancellationError()
        }
    }

    private func isCurrentMicCaptureSource(
        _ source: any MeetingMicrophoneCaptureSource
    ) -> Bool {
        guard let current = micCaptureSource else { return false }
        return current === source
    }

    private func discardMicCaptureSource(
        _ source: any MeetingMicrophoneCaptureSource
    ) {
        source.stop()
        if isCurrentMicCaptureSource(source) {
            micCaptureSource = nil
        }
    }

    private func stopMicCaptureSource() {
        let source = micCaptureSource
        micCaptureSource = nil
        source?.stop()
    }
}

enum MeetingMicrophoneCaptureStartPolicy {
    static func shouldBeginSourceStart(
        isTornDown: Bool,
        isTaskCancelled: Bool
    ) -> Bool {
        !isTornDown && !isTaskCancelled
    }

    static func shouldRetainStartedSource(
        isTornDown: Bool,
        isTaskCancelled: Bool,
        isStillCurrent: Bool
    ) -> Bool {
        !isTornDown && !isTaskCancelled && isStillCurrent
    }
}

private final class TranscriberDrainGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var resolved: Bool?

    func wait() async -> Bool {
        await withCheckedContinuation { cont in
            let ready: Bool? = lock.withLock {
                if let resolved { return resolved }
                continuation = cont
                return nil
            }
            if let ready {
                cont.resume(returning: ready)
            }
        }
    }

    func resolve(_ value: Bool) {
        let target: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard resolved == nil else { return nil }
            resolved = value
            let c = continuation
            continuation = nil
            return c
        }
        target?.resume(returning: value)
    }
}
