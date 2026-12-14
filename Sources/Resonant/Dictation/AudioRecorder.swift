@preconcurrency import AVFoundation
import Foundation
import ObjCExceptionCatcher
import os

/// Records mic audio as linear PCM CAF in app-owned recovery storage.
/// CAF supports an open-ended data chunk during recording, so a hard process
/// kill leaves materially more recoverable audio than an unfinalized MP4/AAC
/// container in the purgeable system temporary directory.
///
/// A selected microphone is captured through one `AVCaptureAudioDataOutput`
/// that `DictationCaptureSink` writes to disk. Starting a recording never
/// reconfigures the capture session: attaching an `AVCaptureAudioFileOutput`
/// at the press tore the graph down and rebuilt it, which stopped and
/// restarted the device and intermittently left a session that recorded nothing.
/// Fires onLevelUpdate at ~10 Hz during recording.
@MainActor
final class AudioRecorder: NSObject {

    private static let log = Logger.resonant("AudioRecorder")

    var onLevelUpdate: ((Float) async -> Void)?
    var onWarmSessionReadyChange: ((Bool) -> Void)?

    /// Instant-on: a warm session stays open and delivering between captures.
    private let isLowLatencyModeEnabled: @MainActor () -> Bool
    var shouldRetainWarmSession: @MainActor () -> Bool = { true }

    init(isLowLatencyModeEnabled: @escaping @MainActor () -> Bool = { SettingsManager.shared.lowLatencyMode }) {
        self.isLowLatencyModeEnabled = isLowLatencyModeEnabled
        super.init()
    }

    private var levelTimer: Task<Void, Never>?
    private let captureQueue = AudioCaptureHardwareCoordinator.lifecycleQueue
    nonisolated private let warmRequestGenerationGate = AudioWarmRequestGenerationGate()
    private var captureLifecycle = AudioCaptureLifecycleStateMachine()
    private var activeCapture: AudioCaptureContext?

    nonisolated let streamingAudio = DictationStreamingAudioBuffer()
    func prepareStreamingCapture(enabled: Bool) {
        if enabled {
            captureSink.enableStreaming(streamingAudio)
        } else {
            captureSink.disableStreaming()
            streamingAudio.reset()
        }
    }
    var previewAudioBuffer: DictationPreviewBuffer? { activeCapture?.previewSource?.buffer }

    /// Destination for every microphone buffer. Armed at hotkey key-down so the
    /// words spoken before `start` runs open the recording.
    nonisolated let captureSink = DictationCaptureSink()
    private var preRollArmTimeout: Task<Void, Never>?
    /// A key-down that never becomes a capture (chord, cancelled tap) must not
    /// leave the microphone's audio accumulating.
    private static let preRollArmTimeout: Duration = .seconds(3)

    /// True once words spoken now are kept even though `start` has not finished.
    var isCapturingPreRoll: Bool { captureSink.hasAudio }
    var firstRetainedAudioUptime: TimeInterval? { captureSink.firstAudioUptime ?? streamingAudio.firstAudioUptime }

    // Live warm-session AVFoundation objects are confined to `captureQueue`: created,
    // retained, and released ONLY inside captureQueue blocks. `nonisolated(unsafe)` opts them
    // out of the class's MainActor isolation so the serial queue is the sole synchronizer,
    // guaranteeing the prior input's KVO removeObserver on the shared AVCaptureDevice can
    // never run on another thread concurrently with a new input's -[AVCaptureDevice open:].
    nonisolated(unsafe) private var warmSessionQueueOnly: AVCaptureSession?
    nonisolated(unsafe) private var warmInputQueueOnly: AVCaptureDeviceInput?
    nonisolated(unsafe) private var warmPreviewSourceQueueOnly: DictationPreviewAudioSource?
    nonisolated(unsafe) private var warmSessionGenerationQueueOnly: UInt64?
    nonisolated(unsafe) private var warmSessionDeviceUIDQueueOnly: String?

    // MainActor-only metadata — never touches an AV object off the capture queue.
    private var warmSessionReadyFlag = false
    private var warmSessionDeviceUID: String?
    private var warmSessionIntent: WarmUpIntent?
    private var warmSessionPreviewEnabled = false

    // Monotonic, MainActor-only token. Bumped on every warmUp/teardown/promotion so a
    // superseded in-flight build can't flip readiness for a session that's being torn down.
    private var warmGeneration: UInt64 = 0

    /// Whether the most recent `start(...)` call promoted a warm capture session.
    /// Reset at the top of every `start(...)` so analytics reflects the active recording.
    private(set) var didUseWarmSession: Bool = false
    /// Input device the most recent capture resolved to, for failure telemetry:
    /// the persistent-silence cohort can't be diagnosed without knowing which
    /// device delivered the silence. Reset on next start.
    private(set) var lastCaptureDeviceName: String?
    private(set) var lastCaptureDeviceIsSystemDefault: Bool?

    /// Stalled-capture rebuilds performed during the most recent capture,
    /// for telemetry. Reset on next start.
    private(set) var lastCaptureRestartCount: Int = 0
    /// Audio kept from before `start` opened the file in the last capture,
    /// for telemetry. Reset on next start.
    private(set) var lastPreRollRecoveredMilliseconds: Int = 0
    /// Fired after each stalled-capture rebuild with whether a fresh session started.
    var onDeadCaptureRestart: ((Bool) -> Void)?
    /// Whether the last capture-session recording held any non-zero sample.
    /// False means the microphone delivered only digital silence (a muted
    /// device, or a capture graph a hardware change left behind). Nil for the
    /// system-default backend or before a recording finished. Reset on next start.
    private(set) var lastCaptureHadNonZeroAudio: Bool?
    /// Rebuilds of the last capture made because it delivered only exact
    /// zeros, for telemetry. Reset on next start.
    private(set) var lastCaptureDigitalSilenceRestartCount: Int = 0
    private var lastCaptureCanonicalSamples: (url: URL, samples: [Float])?

    private var warmHealthMonitor: Task<Void, Never>?
    private var warmReadySinceUptime: TimeInterval?
    private var lastWarmRebuildUptime: TimeInterval?
    /// An idle warm session that stopped delivering is rebuilt, so the next
    /// press finds a live microphone instead of discovering a dead one.
    private static let warmHealthCheckInterval: Duration = .seconds(2)
    private static let warmStalledAfterSeconds: TimeInterval = 3
    private static let minimumSecondsBetweenWarmRebuilds: TimeInterval = 15
    /// The last idle rebuild made for digital silence, so a hardware-muted
    /// microphone is rebuilt once rather than every 15 s. Cleared by an
    /// explicit teardown (device or hardware change, sleep, settings).
    private var warmDigitalSilenceRebuild: (deviceUID: String?, uptime: TimeInterval)?

    private static let minimumSystemDefaultRecordingDuration: TimeInterval = 0.3
    private static let minimumCaptureSessionRecordingDuration: TimeInterval = 0.3
    /// How long `start` waits for the first kept buffer before returning. A
    /// promoted session that stays silent this long is rebuilt at once.
    private static let promotedFirstAudioWait: TimeInterval = 0.3
    private static let coldFirstAudioWait: TimeInterval = 1.0
    /// Buffers lag the microphone by a few tens of ms; stop waits this long at
    /// most for the audio spoken up to the stop request to arrive.
    private static let stopTailDrainTimeout: TimeInterval = 0.12
    private static let startupCancellationJoinTimeoutNanoseconds: UInt64 = 250_000_000
    private static let deadCaptureRestartSettleTimeout: TimeInterval = 2.0

    /// 16 kHz mono 16-bit little-endian linear PCM — the transcriber's native input.
    nonisolated private static var captureAudioSettings: [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    // MARK: - Warm session

    /// Why a warm session is being requested. `.persistent` keeps the historical
    /// contract (a standing live session — and its mic-in-use indicator — only
    /// when the user opted into low-latency mode). `.imminentCapture` is the
    /// speculative build at dictation trigger time: the mic is expected to be
    /// live within moments anyway, so the session may ramp for every user; it
    /// is torn down when the capture finishes without promoting it.
    enum WarmUpIntent: Equatable {
        case persistent
        case imminentCapture

        static func merged(
            existing: WarmUpIntent?,
            requested: WarmUpIntent
        ) -> WarmUpIntent {
            if existing == .persistent || requested == .persistent {
                return .persistent
            }
            return .imminentCapture
        }
    }

    @discardableResult
    private func advanceWarmGeneration(publishVeto: Bool = true) -> UInt64 {
        warmGeneration &+= 1
        if publishVeto {
            warmRequestGenerationGate.publishVeto(warmGeneration)
        }
        return warmGeneration
    }

    func warmUp(selectedInputDeviceUID: String?, intent: WarmUpIntent = .persistent) {
        // Persistent warming of the default mic is reserved for low-latency
        // mode. Avoid a default-device lookup on speculative key-down when a
        // concrete route is already known.
        if intent == .persistent {
            let isSystemDefault = selectedInputDeviceUID == nil
                || selectedInputDeviceUID == AVCaptureDevice.default(for: .audio)?.uniqueID
            if isSystemDefault, !isLowLatencyModeEnabled() {
                teardownWarmSession()
                return
            }
        }

        // A speculative build must never trigger the microphone TCC prompt —
        // that belongs to the explicit capture start.
        if intent == .imminentCapture,
           AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            return
        }

        // Resolve to a concrete UID so the warm session and subsequent recording can match.
        let resolvedUID = selectedInputDeviceUID ?? AVCaptureDevice.default(for: .audio)?.uniqueID
        if let silenceRebuild = warmDigitalSilenceRebuild, silenceRebuild.deviceUID != resolvedUID {
            warmDigitalSilenceRebuild = nil
        }

        let previewEnabled = SettingsManager.shared.liveTranscriptPreviewEnabled
            || (SettingsManager.shared.liveFieldStreamingEnabled && SettingsManager.shared.autoPasteEnabled)
        if warmSessionIntent != nil, warmSessionDeviceUID == resolvedUID,
           warmSessionPreviewEnabled == previewEnabled {
            // A capture-time speculative request may reuse a persistent warm
            // session, but must not downgrade its ownership. Otherwise a
            // failed capture start leaves the session live while AppState is
            // told that low-latency warming is no longer ready.
            let mergedIntent = WarmUpIntent.merged(
                existing: warmSessionIntent,
                requested: intent
            )
            warmSessionIntent = mergedIntent
            onWarmSessionReadyChange?(warmSessionReadyFlag && mergedIntent == .persistent)
            return
        }

        // Supersede any in-flight create/teardown and record the desired state. The generation
        // is read only on the MainActor; it gates the readiness flip below so a superseded
        // build can't mark a session "ready" after a newer warmUp/teardown.
        let generation = advanceWarmGeneration()
        warmSessionReadyFlag = false
        warmSessionDeviceUID = resolvedUID
        warmSessionIntent = intent
        warmSessionPreviewEnabled = previewEnabled
        onWarmSessionReadyChange?(false)

        let requestedInputDeviceUID = selectedInputDeviceUID
        // Instant-on keeps the graph running so the first buffer after a
        // press is already flowing. Otherwise the output stays off until a
        // key-down arms the sink.
        let keepsDelivering = isLowLatencyModeEnabled()
        captureQueue.async { [weak self] in
            guard let self else { return }

            // This must be the first lifecycle decision in the block. Wake or
            // hardware recovery publishes a newer generation synchronously,
            // allowing queued work to exit before any AVFoundation touch.
            guard self.warmRequestGenerationGate.isCurrent(generation) else { return }

            // Release the prior warm session/input on THIS serial queue before opening a new
            // device, so the old input's KVO removeObserver on the shared AVCaptureDevice can
            // never run on another thread concurrently with a new input's -[AVCaptureDevice open:].
            self.releaseWarmSessionObjectsOnQueue()

            guard let device = AudioInputDeviceManager.resolveCaptureDevice(uid: requestedInputDeviceUID) else {
                Task { @MainActor in self.markWarmSessionFailed(generation: generation) }
                return
            }

            var input: AVCaptureDeviceInput?
            var inputCreationFailed = false
            // Invalidation can race a block that has already begun releasing
            // its previous session. Run the crashing initializer through the
            // second generation seam itself, before creating/configuring a
            // session. An initializer already executing is the only work that
            // cannot be cancelled.
            guard self.warmRequestGenerationGate.performIfCurrent(
                generation,
                operation: {
                    inputCreationFailed = ObjCTryCatch {
                        input = try? AVCaptureDeviceInput(device: device)
                    } != nil
                }
            ) else { return }
            // On any failure the local `session`/`input` are released here on captureQueue as
            // the closure returns — no AVFoundation object ever crosses to the main thread.
            guard !inputCreationFailed, let createdInput = input else {
                Task { @MainActor in self.markWarmSessionFailed(generation: generation) }
                return
            }
            // `publish` makes a newer generation visible even when it had to
            // wait for an already-running initializer. Do not proceed to
            // session configuration after such an in-flight invalidation.
            guard self.warmRequestGenerationGate.isCurrent(generation) else { return }

            let session = AVCaptureSession()
            session.beginConfiguration()
            guard session.canAddInput(createdInput) else {
                session.commitConfiguration()
                Task { @MainActor in self.markWarmSessionFailed(generation: generation) }
                return
            }
            session.addInput(createdInput)
            // The data output is the session's only output and is the same
            // one the recording uses, so promotion changes nothing in the graph.
            let previewSource = DictationPreviewAudioSource.attach(
                to: session,
                sink: self.captureSink,
                stream: self.streamingAudio
            )
            session.commitConfiguration()
            previewSource?.setCaptureEnabled(keepsDelivering || self.captureSink.isArmed)

            session.startRunning()
            guard session.isRunning else {
                Task { @MainActor in self.markWarmSessionFailed(generation: generation) }
                return
            }

            // The live objects live only in queue-confined storage; they are released only on
            // this serial queue (in releaseWarmSessionObjectsOnQueue or promotion).
            self.warmSessionQueueOnly = session
            self.warmInputQueueOnly = createdInput
            self.warmPreviewSourceQueueOnly = previewSource
            self.warmSessionGenerationQueueOnly = generation
            self.warmSessionDeviceUIDQueueOnly = resolvedUID

            // Hand only the generation token (a value) back to the MainActor to flip readiness;
            // no AVFoundation object is captured by this @MainActor hop.
            Task { @MainActor in self.markWarmSessionReady(generation: generation) }
        }
    }

    func teardownWarmSession() {
        // An explicit teardown (device or hardware change, sleep, settings)
        // earns a digitally silent microphone another rebuild.
        warmDigitalSilenceRebuild = nil
        // Supersede any in-flight warm create and clear MainActor-visible readiness.
        advanceWarmGeneration()
        warmSessionReadyFlag = false
        warmSessionDeviceUID = nil
        warmSessionIntent = nil
        stopWarmHealthMonitor()
        onWarmSessionReadyChange?(false)

        // Release the live AV objects on the serial queue so the input's KVO removeObserver on
        // the shared device never runs on the main thread.
        captureQueue.async { [weak self] in
            self?.releaseWarmSessionObjectsOnQueue()
        }
    }

    /// Waits until all previously submitted warm lifecycle work and teardown
    /// have drained. Call `teardownWarmSession()` synchronously before awaiting
    /// this barrier when establishing a release-before-open boundary.
    func waitForWarmSessionTeardown() async {
        await withCheckedContinuation { continuation in
            captureQueue.async { [weak self] in
                self?.releaseWarmSessionObjectsOnQueue()
                continuation.resume()
            }
        }
    }

    /// Releases the queue-confined warm session/input. MUST be called on `captureQueue`.
    nonisolated private func releaseWarmSessionObjectsOnQueue() {
        if let session = warmSessionQueueOnly, session.isRunning {
            session.stopRunning()
        }
        warmSessionQueueOnly = nil
        warmInputQueueOnly = nil
        warmPreviewSourceQueueOnly = nil
        warmSessionGenerationQueueOnly = nil
        warmSessionDeviceUIDQueueOnly = nil
    }

    /// Flips warm readiness on only if this build wasn't superseded. MainActor-isolated.
    private func markWarmSessionReady(generation: UInt64) {
        guard warmGeneration == generation else { return }
        warmSessionReadyFlag = true
        if warmSessionIntent == .persistent {
            onWarmSessionReadyChange?(true)
            startWarmHealthMonitor(generation: generation)
        }
    }

    private func startWarmHealthMonitor(generation: UInt64) {
        stopWarmHealthMonitor()
        guard isLowLatencyModeEnabled() else { return }
        warmReadySinceUptime = ProcessInfo.processInfo.systemUptime
        warmHealthMonitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.warmHealthCheckInterval)
                guard !Task.isCancelled, let self else { return }
                self.rebuildStalledWarmSessionIfNeeded(generation: generation)
            }
        }
    }

    private func stopWarmHealthMonitor() {
        warmHealthMonitor?.cancel()
        warmHealthMonitor = nil
        warmReadySinceUptime = nil
    }

    private func rebuildStalledWarmSessionIfNeeded(generation: UInt64) {
        guard warmGeneration == generation, warmSessionReadyFlag,
              warmSessionIntent == .persistent,
              isLowLatencyModeEnabled(),
              captureLifecycle.phase == .idle || captureLifecycle.phase == .terminal,
              let readySince = warmReadySinceUptime else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let lastDelivery = captureSink.lastDeliveryUptime
        let lastActivity = max(readySince, lastDelivery ?? 0)
        let isStalled = now - lastActivity >= Self.warmStalledAfterSeconds
        let deviceUID = warmSessionDeviceUID
        var isDigitallySilent = false
        if !isStalled {
            let previousSilenceRebuild = warmDigitalSilenceRebuild?.deviceUID == deviceUID
                ? warmDigitalSilenceRebuild?.uptime
                : nil
            isDigitallySilent = CaptureStallPolicy.isWarmSessionDigitallySilent(
                secondsSinceSessionStart: now - readySince,
                secondsSinceLastDelivery: lastDelivery.map { now - $0 },
                secondsSinceDigitalSilenceBegan: captureSink.digitalSilenceStartUptime.map { now - $0 }
            ) && CaptureStallPolicy.mayRebuildWarmSessionForDigitalSilence(
                secondsSincePreviousSilenceRebuild: previousSilenceRebuild.map { now - $0 },
                secondsSinceLastNonZeroDelivery: captureSink.lastNonZeroDeliveryUptime.map { now - $0 }
            )
        }
        guard isStalled || isDigitallySilent else { return }
        if let lastRebuild = lastWarmRebuildUptime,
           now - lastRebuild < Self.minimumSecondsBetweenWarmRebuilds {
            return
        }
        lastWarmRebuildUptime = now
        if isDigitallySilent {
            Self.log.error("Warm microphone session delivers only digital silence; rebuilding it once")
        } else {
            Self.log.error("Warm microphone session stopped delivering audio; rebuilding it")
        }
        teardownWarmSession()
        warmUp(selectedInputDeviceUID: deviceUID, intent: .persistent)
        if isDigitallySilent {
            // Set after the teardown, which clears it for explicit teardowns.
            warmDigitalSilenceRebuild = (deviceUID, now)
        }
    }

    /// Clears warm readiness for a failed build unless a newer build/teardown superseded it.
    private func markWarmSessionFailed(generation: UInt64) {
        guard warmGeneration == generation else { return }
        warmSessionReadyFlag = false
        warmSessionDeviceUID = nil
        warmSessionIntent = nil
        onWarmSessionReadyChange?(false)
    }

    // MARK: - Pre-roll

    /// Starts keeping what the microphone hears, from the hotkey press on.
    /// `start` writes it to the head of the recording. A no-op while a
    /// capture is in flight; without a warm session the first audio arrives
    /// once one is built.
    func armPreRoll() {
        guard captureLifecycle.phase == .idle || captureLifecycle.phase == .terminal else { return }
        captureSink.arm()
        captureQueue.async { [weak self] in
            self?.warmPreviewSourceQueueOnly?.setCaptureEnabled(true)
        }
        preRollArmTimeout?.cancel()
        preRollArmTimeout = Task { [weak self] in
            try? await Task.sleep(for: Self.preRollArmTimeout)
            guard !Task.isCancelled, let self,
                  self.captureLifecycle.phase == .idle || self.captureLifecycle.phase == .terminal
            else { return }
            self.disarmPreRoll()
        }
    }

    private func disarmPreRoll() {
        if captureLifecycle.phase == .idle || captureLifecycle.phase == .terminal {
            captureSink.disableStreaming()
            streamingAudio.reset()
        }
        preRollArmTimeout?.cancel()
        preRollArmTimeout = nil
        retirePreRoll()
    }

    /// Drops audio that never became a recording and returns a warm session
    /// to its idle delivery state.
    private func retirePreRoll() {
        captureSink.disarm()
        let keepsDelivering = isLowLatencyModeEnabled()
        captureQueue.async { [weak self] in
            self?.warmPreviewSourceQueueOnly?.setCaptureEnabled(keepsDelivering)
        }
    }

    // MARK: - Start

    func start(
        selectedInputDeviceUID: String?,
        outputURL: URL? = nil,
        recordingRetention: DictationRecordingRetentionPolicy = .recoverable
    ) async throws -> URL {
        didUseWarmSession = false
        preRollArmTimeout?.cancel()
        preRollArmTimeout = nil
        lastCaptureDeviceName = nil
        lastCaptureDeviceIsSystemDefault = nil
        lastCaptureRestartCount = 0
        lastCaptureDigitalSilenceRestartCount = 0
        lastCaptureHadNonZeroAudio = nil
        lastPreRollRecoveredMilliseconds = 0
        lastCaptureCanonicalSamples = nil

        // A completed context stays installed so late stop/cancel callers can still join
        // its cached terminal operation. It is retired only when the next start begins.
        if captureLifecycle.phase == .terminal {
            if let terminalContext = activeCapture,
               terminalContext.recordingRetention == .ephemeral
                || terminalContext.cancellationRequested {
                _ = deleteRecordingIfNeeded(
                    terminalContext,
                    url: terminalContext.outputURL
                )
            }
            guard captureLifecycle.reset() else { throw AudioRecorderError.startFailed }
            activeCapture = nil
        }
        guard let generation = captureLifecycle.beginStart() else {
            throw AudioRecorderError.startFailed
        }

        let context = AudioCaptureContext(
            generation: generation,
            recordingRetention: recordingRetention
        )
        activeCapture = context

        return try await withTaskCancellationHandler {
            let url = try await context.startOperation.value { [weak self, weak context] in
                guard let self, let context else { throw CancellationError() }
                return try await self.performStart(
                    context: context,
                    selectedInputDeviceUID: selectedInputDeviceUID,
                    outputURL: outputURL ?? self.reserveRecoveryCaptureURL()
                )
            }
            if Task.isCancelled || context.cancellationRequested {
                await cancel(context: context)
                throw CancellationError()
            }
            return url
        } onCancel: {
            // A caller-side timeout/cancellation must not abandon a recorder that is still
            // being constructed. Finalization joins the cached start task, then tears down
            // and deletes that generation's provisional file.
            Task { @MainActor [weak self, weak context] in
                guard let self, let context, self.owns(context) else { return }
                await self.cancel(context: context)
            }
        }
    }

    private func performStart(
        context: AudioCaptureContext,
        selectedInputDeviceUID: String?,
        outputURL: URL
    ) async throws -> URL {
        // Outside low-latency mode no live session may outlast the capture
        // attempt: a speculative (imminent-capture) warm build that was not
        // promoted would otherwise keep the mic open — and the mic-in-use
        // indicator lit — after the recording ends or fails. The generation
        // bump also strands any still-in-flight build, whose stored session is
        // then released by the FIFO capture queue.
        defer {
            if !isLowLatencyModeEnabled() {
                teardownWarmSession()
            }
        }
        do {
            guard await Self.ensureMicrophoneAccess() else {
                SentryManager.shared.microphoneError(AudioRecorderError.microphonePermissionDenied)
                throw AudioRecorderError.microphonePermissionDenied
            }
            guard owns(context) else { throw CancellationError() }
            guard !context.cancellationRequested else { throw CancellationError() }

            let resolvedDeviceName = AudioInputDeviceManager.resolveCaptureDevice(
                uid: selectedInputDeviceUID
            )?.localizedName
            SentryManager.shared.micCaptureStart(deviceName: resolvedDeviceName)

            // Promote a matching warm session when available. Concrete device
            // requests always bind that device; only nil opts into OS routing.
            let defaultMicUID = AVCaptureDevice.default(for: .audio)?.uniqueID
            let resolvedUID = selectedInputDeviceUID ?? defaultMicUID
            lastCaptureDeviceName = resolvedDeviceName
                ?? AVCaptureDevice.default(for: .audio)?.localizedName
            lastCaptureDeviceIsSystemDefault = selectedInputDeviceUID == nil
                || selectedInputDeviceUID == defaultMicUID

            // Promotion joins the same lifecycle queue as warm construction.
            // Resolve it there directly instead of polling MainActor readiness
            // every 10 ms before enqueuing the actual start operation.
            let shouldResolveMatchingWarmBuild = AudioWarmPromotionPolicy
                .shouldResolveOnCaptureQueue(
                    requestedDeviceUID: warmSessionDeviceUID,
                    captureDeviceUID: resolvedUID
                )

            let url: URL
            if shouldResolveMatchingWarmBuild, let deviceUID = resolvedUID {
                // The MainActor readiness notification may not have run even though the
                // matching warm build completed on captureQueue. Resolve
                // that generation on the queue: promote it if it completed, otherwise
                // retire its objects before constructing the cold capture-session fallback.
                context.backend = .captureSession
                url = try await startCaptureSessionRecording(
                    selectedInputDeviceUID: deviceUID,
                    outputURL: outputURL,
                    context: context
                )
            } else if let selectedInputDeviceUID {
                // Bind a concrete route even if it currently equals the OS default.
                // A default-input change must not silently switch an active capture.
                context.backend = .captureSession
                url = try await startCaptureSessionRecording(
                    selectedInputDeviceUID: selectedInputDeviceUID,
                    outputURL: outputURL,
                    context: context
                )
            } else {
                context.backend = .systemDefault
                url = try await startSystemDefaultRecording(
                    outputURL: outputURL,
                    context: context
                )
            }

            guard owns(context), captureLifecycle.captureDidStart(context.generation) else {
                cleanupCaptureResources(context, deleteRecording: true)
                throw CancellationError()
            }
            return url
        } catch {
            retirePreRoll()
            cleanupCaptureResources(context, deleteRecording: true)
            if owns(context), !context.finalizationOperation.isStarted {
                _ = captureLifecycle.markTerminal(context.generation)
            }
            throw AudioCaptureStartupErrorPolicy.errorToThrow(
                error,
                cancellationRequested: context.cancellationRequested || Task.isCancelled
            )
        }
    }

    private func startSystemDefaultRecording(
        outputURL: URL,
        context: AudioCaptureContext
    ) async throws -> URL {
        stopLevelPolling()
        // This backend records through AVAudioRecorder, not the sink.
        retirePreRoll()

        let url = outputURL
        context.outputURL = url
        let stopDelegate = RecorderStopDelegate()
        stopDelegate.onFinish = { [weak self, weak context] success in
            Task { @MainActor [weak self, weak context] in
                guard let self, let context else { return }
                self.handleRecorderFinished(
                    successfully: success,
                    outputURL: url,
                    context: context
                )
            }
        }

        let settings = Self.captureAudioSettings

        let rec: AVAudioRecorder = try await withCheckedThrowingContinuation { continuation in
            captureQueue.async {
                do {
                    let recorder = try AVAudioRecorder(url: url, settings: settings)
                    recorder.isMeteringEnabled = true
                    recorder.delegate = stopDelegate
                    recorder.prepareToRecord()

                    guard recorder.record() else {
                        throw AudioRecorderError.startFailed
                    }
                    continuation.resume(returning: recorder)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        guard owns(context) else {
            stopDelegate.onFinish = nil
            captureQueue.async {
                if rec.isRecording {
                    rec.stop()
                }
            }
            throw CancellationError()
        }

        context.recorder = rec
        context.recorderStopDelegate = stopDelegate
        context.recordingStartedAt = Date()

        startLevelPolling()
        return url
    }

    private func startCaptureSessionRecording(
        selectedInputDeviceUID: String,
        outputURL: URL,
        context: AudioCaptureContext
    ) async throws -> URL {
        stopLevelPolling()

        let url = outputURL
        context.outputURL = url
        context.captureDeviceUID = selectedInputDeviceUID

        // Capture the exact matching warm generation before superseding its MainActor
        // readiness notification. The FIFO capture queue can then promote that generation
        // even if its MainActor readiness notification has not run yet.
        let warmPromotionGeneration = warmSessionDeviceUID == selectedInputDeviceUID
            ? warmGeneration
            : nil
        // Keep an in-flight warm build on the SAME device open for promotion below
        // instead of vetoing it and constructing hardware twice.
        advanceWarmGeneration(publishVeto: warmPromotionGeneration == nil)
        warmSessionReadyFlag = false
        warmSessionDeviceUID = nil
        warmSessionIntent = nil
        stopWarmHealthMonitor()
        onWarmSessionReadyChange?(false)

        let sink = captureSink
        let streamingAudio = streamingAudio
        let started: StartedCaptureSession = try await withCheckedThrowingContinuation { continuation in
            captureQueue.async {
                var promoted: BuiltCaptureSession?
                if AudioWarmPromotionPolicy.canPromote(
                    requestedGeneration: warmPromotionGeneration,
                    requestedDeviceUID: selectedInputDeviceUID,
                    builtGeneration: self.warmSessionGenerationQueueOnly,
                    builtDeviceUID: self.warmSessionDeviceUIDQueueOnly
                ),
                   let session = self.warmSessionQueueOnly,
                   let input = self.warmInputQueueOnly,
                   let source = self.warmPreviewSourceQueueOnly,
                   session.isRunning,
                   Self.isWorthPromoting(source, sink: sink) {
                    // Ownership transfers to the active recording; clear queue-confined refs.
                    promoted = BuiltCaptureSession(session: session, input: input, source: source)
                    self.warmSessionQueueOnly = nil
                    self.warmInputQueueOnly = nil
                    self.warmPreviewSourceQueueOnly = nil
                    self.warmSessionGenerationQueueOnly = nil
                    self.warmSessionDeviceUIDQueueOnly = nil
                } else {
                    // Not promoting (or warm objects gone or stalled): release them
                    // on this queue before opening the device again.
                    self.releaseWarmSessionObjectsOnQueue()
                }

                var token: UInt64?
                do {
                    // The file is open before a cold device starts, so its
                    // first buffer is already part of the recording.
                    let recordingToken = try sink.beginRecording(to: url)
                    token = recordingToken
                    let built: BuiltCaptureSession
                    if let promoted {
                        promoted.source.setCaptureEnabled(true)
                        built = promoted
                    } else {
                        built = try Self.buildCaptureSession(
                            deviceUID: selectedInputDeviceUID,
                            sink: sink,
                            stream: streamingAudio,
                            reusing: nil
                        )
                    }
                    continuation.resume(returning: StartedCaptureSession(
                        built: built,
                        token: recordingToken,
                        didPromoteWarmSession: promoted != nil
                    ))
                } catch {
                    if let token { sink.abort(token) }
                    if let promoted, promoted.session.isRunning {
                        promoted.session.stopRunning()
                    }
                    continuation.resume(throwing: error)
                }
            }
        }

        guard owns(context), !context.cancellationRequested else {
            let built = started.built
            captureQueue.async {
                sink.abort(started.token)
                if built.session.isRunning {
                    built.session.stopRunning()
                }
                withExtendedLifetime(built) {}
            }
            throw context.cancellationRequested ? CancellationError() : AudioRecorderError.startFailed
        }

        context.captureSession = started.built.session
        context.captureInput = started.built.input
        context.previewSource = started.built.source
        context.sinkToken = started.token
        context.recordingStartedAt = Date()
        didUseWarmSession = started.didPromoteWarmSession

        let hasAudio = await waitForFirstKeptAudio(
            timeout: started.didPromoteWarmSession
                ? Self.promotedFirstAudioWait
                : Self.coldFirstAudioWait,
            context: context
        )
        guard owns(context), !context.cancellationRequested else {
            throw context.cancellationRequested ? CancellationError() : AudioRecorderError.startFailed
        }
        if !hasAudio, started.didPromoteWarmSession, !context.backendRestartInFlight {
            // The warm session was running but is not delivering. Rebuild now
            // instead of leaving the stall watchdog to notice a second later.
            Self.log.error("Promoted warm session delivered no audio; rebuilding the capture session")
            beginStalledCaptureRestart(context: context)
        }
        startLevelPolling()
        return url
    }

    /// A warm session is promoted when it is delivering audio now, or when
    /// its output was switched on too recently to have delivered yet. One
    /// that delivers on schedule but only exact zeros is left for a fresh
    /// session: a hardware change can leave such a graph behind, and
    /// promoting it records nothing.
    nonisolated private static func isWorthPromoting(
        _ source: DictationPreviewAudioSource,
        sink: DictationCaptureSink
    ) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard let enabledSince = source.enabledSinceUptime else { return true }
        if now - enabledSince < CaptureStallPolicy.firstBufferGraceSeconds { return true }
        let secondsSinceLastDelivery = sink.lastDeliveryUptime.map { now - $0 }
        guard CaptureStallPolicy.isWarmSessionDelivering(
            secondsSinceLastDelivery: secondsSinceLastDelivery
        ) else { return false }
        if CaptureStallPolicy.isWarmSessionDigitallySilent(
            secondsSinceSessionStart: now - enabledSince,
            secondsSinceLastDelivery: secondsSinceLastDelivery,
            secondsSinceDigitalSilenceBegan: sink.digitalSilenceStartUptime.map { now - $0 }
        ) {
            log.error("Warm microphone session delivers only digital silence; starting a fresh session")
            return false
        }
        return true
    }

    /// Builds and starts a session whose only output feeds `sink`. Runs on the capture queue.
    nonisolated private static func buildCaptureSession(
        deviceUID: String,
        sink: DictationCaptureSink,
        stream: DictationStreamingAudioBuffer,
        reusing existingSource: DictationPreviewAudioSource?
    ) throws -> BuiltCaptureSession {
        guard let device = AudioInputDeviceManager.resolveCaptureDevice(uid: deviceUID) else {
            throw AudioRecorderError.noInputDevice
        }
        var input: AVCaptureDeviceInput?
        var creationError: Error?
        let exception = ObjCTryCatch {
            do {
                input = try AVCaptureDeviceInput(device: device)
            } catch {
                creationError = error
            }
        }
        guard exception == nil, let input else {
            throw creationError ?? AudioRecorderError.startFailed
        }

        let session = AVCaptureSession()
        session.beginConfiguration()
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw AudioRecorderError.startFailed
        }
        session.addInput(input)
        guard let source = DictationPreviewAudioSource.attach(
            to: session,
            reusing: existingSource,
            sink: sink,
            stream: stream
        ) else {
            session.commitConfiguration()
            throw AudioRecorderError.startFailed
        }
        session.commitConfiguration()
        source.setCaptureEnabled(true)
        session.startRunning()
        guard session.isRunning else {
            throw AudioRecorderError.startFailed
        }
        return BuiltCaptureSession(session: session, input: input, source: source)
    }

    private func waitForFirstKeptAudio(
        timeout: TimeInterval,
        context: AudioCaptureContext
    ) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !captureSink.hasAudio {
            guard owns(context), !context.cancellationRequested,
                  ProcessInfo.processInfo.systemUptime < deadline else {
                return captureSink.hasAudio
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    func reserveRecoveryCaptureURL() throws -> URL {
        let directory = AppSupportPaths.resonantRoot()
            .appendingPathComponent("recovery", isDirectory: true)
            .appendingPathComponent("captures", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )
        return directory.appendingPathComponent(
            "resonant_recording_\(UUID().uuidString).caf"
        )
    }

    // MARK: - Stop

    func stop(effectiveEndUptime: TimeInterval? = nil) async throws -> URL? {
        guard let context = activeCapture else { return nil }
        if context.requestedEffectiveEndUptime == nil {
            context.requestedEffectiveEndUptime = effectiveEndUptime
        }
        if effectiveEndUptime != nil {
            streamingAudio.seal()
        }
        guard captureLifecycle.requestFinalization(context.generation, intent: .stop) else {
            return nil
        }

        do {
            let result = try await sharedFinalization(for: context)
            if context.cancellationRequested {
                lastCaptureCanonicalSamples = nil
                throw CancellationError()
            }
            switch result {
            case .finished(let url):
                return url
            case .cancelled:
                throw CancellationError()
            }
        } catch {
            if error is CancellationError || context.cancellationRequested {
                throw CancellationError()
            }
            reportCaptureFailureOnce(error, context: context)
            throw error
        }
    }

    /// Cancels the active capture. A returned task means startup did not
    /// quiesce inside the bounded join; callers must keep new capture blocked
    /// until that task completes, while remaining free to update UI immediately.
    @discardableResult
    func cancel() async -> Task<Void, Never>? {
        guard let context = activeCapture else { return nil }
        let startupIsIncomplete = context.startOperation.isStarted
            && !context.startOperation.isCompleted
        context.cancellationRequested = true
        guard captureLifecycle.requestFinalization(context.generation, intent: .cancel) else {
            deleteRecordingIfNeeded(context, url: context.outputURL)
            return nil
        }

        let completion = Task { @MainActor [weak self, weak context] in
            guard let self, let context else { return }
            await self.cancel(context: context)
        }
        if startupIsIncomplete {
            // The startup watchdog must not wait forever for a blocking
            // permission or AVFoundation start call. The retained context and
            // completion task still own eventual cleanup and deletion. Return
            // that task so AppState can remain busy until ownership is retired.
            let didJoin = await AudioCaptureCancellationJoin.wait(
                for: completion,
                timeoutNanoseconds: Self.startupCancellationJoinTimeoutNanoseconds
            )
            return didJoin ? nil : completion
        } else {
            await completion.value
            return nil
        }
    }

    private func cancel(context: AudioCaptureContext) async {
        guard owns(context) else {
            deleteRecordingIfNeeded(context, url: context.outputURL)
            return
        }
        context.cancellationRequested = true
        guard captureLifecycle.requestFinalization(context.generation, intent: .cancel) else {
            deleteRecordingIfNeeded(context, url: context.outputURL)
            return
        }
        do {
            _ = try await sharedFinalization(for: context)
        } catch {}
        deleteRecordingIfNeeded(context, url: context.outputURL)
    }

    private func sharedFinalization(
        for context: AudioCaptureContext
    ) async throws -> AudioCaptureFinalizationResult {
        try await context.finalizationOperation.value { [weak self, weak context] in
            guard let self, let context else { return .cancelled }
            return try await self.completeFinalization(context)
        }
    }

    private func completeFinalization(
        _ context: AudioCaptureContext
    ) async throws -> AudioCaptureFinalizationResult {
        do {
            guard try await context.startOperation.existingValue() != nil else {
                throw AudioRecorderError.startFailed
            }

            let url: URL?
            if let backendCompletion = context.backendCompletion {
                url = try backendCompletion.get()
            } else {
                switch context.backend {
                case .captureSession:
                    url = try await stopCaptureSessionRecording(context: context)
                case .systemDefault:
                    url = try await stopSystemDefaultRecording(context: context)
                case nil:
                    throw AudioRecorderError.startFailed
                }
            }

            streamingAudio.seal()
            cleanupCaptureResources(context, deleteRecording: false, keepSessionWarm: true)
            retirePreRoll()
            if context.cancellationRequested {
                lastCaptureCanonicalSamples = nil
                streamingAudio.reset()
                deleteRecordingIfNeeded(context, url: url ?? context.outputURL)
                markTerminalIfCurrent(context)
                return .cancelled
            }
            markTerminalIfCurrent(context)
            return .finished(url)
        } catch {
            lastCaptureCanonicalSamples = nil
            streamingAudio.reset()
            retirePreRoll()
            cleanupCaptureResources(
                context,
                deleteRecording: context.recordingRetention
                    .deletesRecordingAfterFailedFinalization(
                        cancellationRequested: context.cancellationRequested
                    )
            )
            markTerminalIfCurrent(context)
            if context.cancellationRequested {
                return .cancelled
            }
            throw error
        }
    }

    // MARK: - Level metering (10 Hz)

    private func startLevelPolling() {
        stopLevelPolling()
        levelTimer = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                self.restartStalledCaptureIfNeeded()
                if let callback = self.onLevelUpdate {
                    let normalized = self.currentAudioLevel()
                    await callback(normalized)
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func stopLevelPolling() {
        levelTimer?.cancel()
        levelTimer = nil
    }

    private func currentAudioLevel() -> Float {
        guard let context = activeCapture else { return 0 }

        if let recorder = context.recorder {
            recorder.updateMeters()
            return Self.normalizedAudioPower(recorder.averagePower(forChannel: 0))
        }
        guard context.backend == .captureSession else { return 0 }
        return Self.normalizedAudioPower(captureSink.consumeAveragePower())
    }

    // MARK: - Stalled-capture watchdog

    /// Level polling calls this each tick. A capture session can keep claiming
    /// to run while its graph delivers nothing ("out of buffers"), and every
    /// second spoken into it is lost. The sink and its file stay as they are;
    /// only the session is rebuilt, so the recording continues after the gap.
    private func restartStalledCaptureIfNeeded() {
        guard let context = activeCapture,
              owns(context),
              captureLifecycle.phase == .recording,
              context.backend == .captureSession,
              !context.backendRestartInFlight,
              !context.finalizationOperation.isStarted,
              !context.cancellationRequested,
              context.sinkToken != nil,
              let enabledSince = context.previewSource?.enabledSinceUptime
        else { return }

        // A failed rebuild leaves no new session; count its grace from the attempt.
        let sessionStart = max(enabledSince, context.lastRestartUptime ?? 0)
        let now = ProcessInfo.processInfo.systemUptime
        let secondsSinceLastDelivery = captureSink.lastDeliveryUptime.map { now - $0 }
        if CaptureStallPolicy.shouldRestart(
            secondsSinceSessionStart: now - sessionStart,
            secondsSinceLastDelivery: secondsSinceLastDelivery,
            restartsSoFar: context.backendRestartCount
        ) {
            Self.log.error("Capture session stopped delivering audio; rebuilding it (restart \(context.backendRestartCount + 1, privacy: .public))")
            beginStalledCaptureRestart(context: context)
            return
        }

        // Buffers arriving on time with every sample zero is a dead graph
        // too. A muted microphone looks the same, hence one rebuild at most.
        guard CaptureStallPolicy.shouldRestartForDigitalSilence(
            secondsSinceSessionStart: now - sessionStart,
            secondsSinceLastDelivery: secondsSinceLastDelivery,
            secondsSinceDigitalSilenceBegan: captureSink.digitalSilenceStartUptime.map { now - $0 },
            captureHasNonZeroAudio: captureSink.currentCaptureHasNonZeroAudio,
            restartsSoFar: context.backendRestartCount,
            digitalSilenceRestartsSoFar: context.digitalSilenceRestartCount
        ) else { return }

        context.digitalSilenceRestartCount += 1
        lastCaptureDigitalSilenceRestartCount = context.digitalSilenceRestartCount
        Self.log.error("Capture session delivers only digital silence; rebuilding it (restart \(context.backendRestartCount + 1, privacy: .public))")
        beginStalledCaptureRestart(context: context)
    }

    private func beginStalledCaptureRestart(context: AudioCaptureContext) {
        context.backendRestartCount += 1
        context.backendRestartInFlight = true
        context.lastRestartUptime = ProcessInfo.processInfo.systemUptime

        let oldSession = context.captureSession
        let oldInput = context.captureInput
        let source = context.previewSource
        let deviceUID = context.captureDeviceUID
        let sink = captureSink
        let streamingAudio = streamingAudio
        captureQueue.async { [weak self] in
            // Release the stalled session's hold on the device before opening it again.
            if let oldSession, oldSession.isRunning {
                oldSession.stopRunning()
            }
            var built: BuiltCaptureSession?
            if let deviceUID {
                built = try? Self.buildCaptureSession(
                    deviceUID: deviceUID,
                    sink: sink,
                    stream: streamingAudio,
                    reusing: source
                )
            }
            withExtendedLifetime((oldSession, oldInput)) {}
            let rebuilt = built
            Task { @MainActor [weak self] in
                guard let self else {
                    rebuilt?.session.stopRunning()
                    return
                }
                self.finishStalledCaptureRestart(context: context, rebuilt: rebuilt)
            }
        }
    }

    private func finishStalledCaptureRestart(
        context: AudioCaptureContext,
        rebuilt: BuiltCaptureSession?
    ) {
        context.backendRestartInFlight = false
        // The old session was stopped on the capture queue either way.
        context.captureSession = nil
        context.captureInput = nil

        guard let rebuilt else {
            onDeadCaptureRestart?(false)
            return
        }
        guard owns(context), context.sinkToken != nil else {
            captureQueue.async {
                if rebuilt.session.isRunning {
                    rebuilt.session.stopRunning()
                }
                withExtendedLifetime(rebuilt) {}
            }
            return
        }
        context.captureSession = rebuilt.session
        context.captureInput = rebuilt.input
        context.previewSource = rebuilt.source
        lastCaptureRestartCount += 1
        onDeadCaptureRestart?(true)
    }

    /// Finalization must not race a rebuild that is mid-swap: wait for the
    /// in-flight attempt to settle so cleanup stops the session that is live.
    private func waitForDeadCaptureRestartToSettle(_ context: AudioCaptureContext) async {
        let deadline = Date().addingTimeInterval(Self.deadCaptureRestartSettleTimeout)
        while context.backendRestartInFlight, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func stopCaptureSessionRecording(context: AudioCaptureContext) async throws -> URL? {
        await waitForDeadCaptureRestartToSettle(context)
        guard let token = context.sinkToken else {
            return context.outputURL
        }

        let effectiveEndUptime = context.requestedEffectiveEndUptime
        if effectiveEndUptime == nil {
            await ensureMinimumRecordingDuration(context)
        }
        let tailDrainRequestedAt = effectiveEndUptime.map {
            $0 + DictationCaptureSink.effectiveEndTrimToleranceSeconds
        } ?? ProcessInfo.processInfo.systemUptime
        await drainCaptureTail(for: token, requestedAt: tailDrainRequestedAt)

        // Closing the file can touch the disk; keep it off the main actor.
        let sink = captureSink
        let summary = await withCheckedContinuation { (continuation: CheckedContinuation<DictationCaptureSink.Summary?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: sink.finish(token, effectiveEndUptime: effectiveEndUptime))
            }
        }
        context.sinkToken = nil

        guard let summary else {
            throw AudioRecorderError.finishFailed("recording was no longer active")
        }
        lastPreRollRecoveredMilliseconds = summary.preRollFrameCount * 1000 / DictationAudioAnalyzer.sampleRate
        // Read before cleanup decides whether this session may stay warm:
        // `finish` has already reset the sink's per-capture state.
        context.didObserveNonZeroAudio = summary.hasNonZeroAudio
        lastCaptureHadNonZeroAudio = summary.hasNonZeroAudio
        if summary.trimmedToEmpty {
            _ = deleteRecordingIfNeeded(context, url: summary.url)
            return nil
        }
        if !summary.hasNonZeroAudio, summary.frameCount > 0 {
            Self.log.error("Recording held only digital silence (\(summary.frameCount, privacy: .public) frames)")
        }
        if let writeFailure = summary.writeFailure {
            Self.log.error("Recording file write failed: \(writeFailure, privacy: .public)")
        }
        guard summary.frameCount > 0 else {
            throw AudioRecorderError.finishFailed(
                summary.writeFailure ?? "the microphone delivered no audio"
            )
        }
        if let samples = summary.canonicalSamples {
            lastCaptureCanonicalSamples = (url: summary.url, samples: samples)
        }
        return summary.url
    }

    /// Consumes buffered 16 kHz mono samples from the latest finished capture matching `url`,
    /// avoiding a stop-time disk read and CAF decode when the recording fit in memory.
    func consumeCanonicalSamples(for url: URL) -> [Float]? {
        defer { lastCaptureCanonicalSamples = nil }
        guard let cached = lastCaptureCanonicalSamples, cached.url == url else {
            return nil
        }
        return cached.samples
    }

    /// Waits until a buffer that arrived after the stop request has committed both
    /// its disk append and its signal metadata, so the final word is not cut by
    /// the capture graph or in-flight write.
    private func drainCaptureTail(for token: UInt64, requestedAt: TimeInterval) async {
        let deadline = requestedAt + Self.stopTailDrainTimeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let committed = captureSink.lastCommittedDeliveryUptime(for: token),
               committed >= requestedAt {
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func stopSystemDefaultRecording(context: AudioCaptureContext) async throws -> URL? {
        stopLevelPolling()
        if let backendCompletion = context.backendCompletion {
            return try backendCompletion.get()
        }

        // `AVAudioRecorder` does not expose per-buffer timestamps, so
        // `.systemDefault` fallback skips the minimum-duration pad for retroactive
        // lone taps and relies on `effectiveEndUptime` for policy classification
        // and metrics.
        if context.requestedEffectiveEndUptime == nil {
            await ensureMinimumRecordingDuration(context)
        }
        if let backendCompletion = context.backendCompletion {
            return try backendCompletion.get()
        }

        guard let recorder = context.recorder else {
            return context.outputURL
        }

        guard recorder.isRecording else {
            return context.outputURL
        }

        return try await withCheckedThrowingContinuation { continuation in
            context.recorderStopContinuation = continuation
            captureQueue.async {
                recorder.stop()
            }
        }
    }

    private func handleRecorderFinished(
        successfully: Bool,
        outputURL expectedOutputURL: URL,
        context: AudioCaptureContext
    ) {
        guard context.backendCompletion == nil else { return }
        let continuation = context.recorderStopContinuation
        context.recorderStopContinuation = nil
        context.recordingStartedAt = nil

        let result: Result<URL, Error>
        if successfully {
            result = .success(expectedOutputURL)
            continuation?.resume(returning: expectedOutputURL)
        } else {
            let error = AudioRecorderError.finishFailed("recording did not finish successfully")
            result = .failure(error)
            continuation?.resume(throwing: error)
        }
        context.backendCompletion = result

        // During an explicit finalization, keep every AV object and delegate retained
        // until the shared operation observes this result and marks the generation terminal.
        guard !context.finalizationOperation.isStarted else { return }
        if case .failure(let error) = result {
            reportCaptureFailureOnce(error, context: context)
        }
        cleanupCaptureResources(
            context,
            deleteRecording: !successfully
                && context.recordingRetention.deletesRecordingAfterFailedFinalization(
                    cancellationRequested: context.cancellationRequested
                )
        )
        markTerminalIfCurrent(context)
    }

    private func cleanupCaptureResources(
        _ context: AudioCaptureContext,
        deleteRecording: Bool,
        keepSessionWarm: Bool = false
    ) {
        if activeCapture === context {
            stopLevelPolling()
        }

        let teardownError = AudioRecorderError.finishFailed("recording session torn down")
        if let continuation = context.recorderStopContinuation {
            context.recorderStopContinuation = nil
            continuation.resume(throwing: teardownError)
        }

        let recorder = context.recorder
        context.recorder = nil
        context.recorderStopDelegate?.onFinish = nil
        context.recorderStopDelegate = nil

        let session = context.captureSession
        let input = context.captureInput
        let previewSource = context.previewSource
        previewSource?.buffer.deactivate()
        context.previewSource = nil
        context.captureSession = nil
        context.captureInput = nil
        context.recordingStartedAt = nil

        // A recording that was not finished through `stop` is closed here so
        // its file has a valid header whether it is kept or deleted.
        if let token = context.sinkToken {
            context.sinkToken = nil
            let sink = captureSink
            DispatchQueue.global(qos: .utility).async {
                sink.abort(token)
            }
        }

        if keepSessionWarm, let session, let input, let previewSource,
           let deviceUID = context.captureDeviceUID,
           shouldKeepSessionWarm(context, source: previewSource) {
            keepWarm(session: session, input: input, source: previewSource, deviceUID: deviceUID)
        } else if recorder != nil || session != nil || input != nil {
            captureQueue.async {
                if let recorder, recorder.isRecording {
                    recorder.stop()
                }
                if let session, session.isRunning {
                    session.stopRunning()
                }
                withExtendedLifetime((recorder, session, input, previewSource)) {}
            }
        }

        if deleteRecording {
            lastCaptureCanonicalSamples = nil
            deleteRecordingIfNeeded(context, url: context.outputURL)
        }
    }

    /// Instant-on keeps a finished capture's session as the next warm session
    /// when it is still delivering, so a press right after a dictation is as
    /// instant as one after a long pause. Closing and reopening the device
    /// left a few hundred ms in which the microphone was not yet live.
    ///
    /// A session that recorded only exact zeros, or has gone digitally silent
    /// since, is closed instead: recycling it would hand the same dead graph
    /// to the next recording.
    private func shouldKeepSessionWarm(
        _ context: AudioCaptureContext,
        source: DictationPreviewAudioSource
    ) -> Bool {
        guard isLowLatencyModeEnabled(),
              shouldRetainWarmSession(),
              context.backend == .captureSession,
              warmSessionIntent == nil,
              !context.backendRestartInFlight,
              context.didObserveNonZeroAudio else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        let secondsSinceLastDelivery = captureSink.lastDeliveryUptime.map { now - $0 }
        guard CaptureStallPolicy.isWarmSessionDelivering(secondsSinceLastDelivery: secondsSinceLastDelivery) else { return false }
        guard let enabledSince = source.enabledSinceUptime else { return true }
        let silence = CaptureStallPolicy.secondsOfDigitalSilence(
            secondsSinceSessionStart: now - max(enabledSince, context.lastRestartUptime ?? 0),
            secondsSinceLastDelivery: secondsSinceLastDelivery,
            secondsSinceDigitalSilenceBegan: captureSink.digitalSilenceStartUptime.map { now - $0 }
        )
        return (silence ?? 0) < CaptureStallPolicy.digitalSilenceRestartAfterSeconds
    }

    private func keepWarm(
        session: AVCaptureSession,
        input: AVCaptureDeviceInput,
        source: DictationPreviewAudioSource,
        deviceUID: String
    ) {
        let generation = advanceWarmGeneration()
        warmSessionReadyFlag = true
        warmSessionDeviceUID = deviceUID
        warmSessionIntent = .persistent
        warmSessionPreviewEnabled = SettingsManager.shared.liveTranscriptPreviewEnabled
            || (SettingsManager.shared.liveFieldStreamingEnabled && SettingsManager.shared.autoPasteEnabled)
        let kept = BuiltCaptureSession(session: session, input: input, source: source)
        captureQueue.async { [weak self] in
            guard let self, self.warmRequestGenerationGate.isCurrent(generation), kept.session.isRunning else {
                // Superseded by a newer warm request or teardown.
                if kept.session.isRunning {
                    kept.session.stopRunning()
                }
                withExtendedLifetime(kept) {}
                return
            }
            self.releaseWarmSessionObjectsOnQueue()
            self.warmSessionQueueOnly = kept.session
            self.warmInputQueueOnly = kept.input
            self.warmPreviewSourceQueueOnly = kept.source
            self.warmSessionGenerationQueueOnly = generation
            self.warmSessionDeviceUIDQueueOnly = deviceUID
        }
        onWarmSessionReadyChange?(true)
        startWarmHealthMonitor(generation: generation)
    }

    @discardableResult
    private func deleteRecordingIfNeeded(_ context: AudioCaptureContext, url: URL?) -> Bool {
        guard let url else { return true }
        if context.didDeleteRecording {
            return !FileManager.default.fileExists(atPath: url.path)
        }
        let deleted = DictationRecordingFileDeletion.removeIfPresent(url)
        context.didDeleteRecording = deleted
        return deleted
    }

    private func reportCaptureFailureOnce(_ error: Error, context: AudioCaptureContext) {
        guard !context.didReportFailure else { return }
        context.didReportFailure = true
        SentryManager.shared.micCaptureError(error)
    }

    private func owns(_ context: AudioCaptureContext) -> Bool {
        activeCapture === context && captureLifecycle.isCurrent(context.generation)
    }

    private func markTerminalIfCurrent(_ context: AudioCaptureContext) {
        guard owns(context) else { return }
        _ = captureLifecycle.markTerminal(context.generation)
    }

    private func recordingFinishedSuccessfully(with error: Error) -> Bool {
        let nsError = error as NSError
        return (nsError.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool) == true
    }

    private func ensureMinimumRecordingDuration(_ context: AudioCaptureContext) async {
        guard let recordingStartedAt = context.recordingStartedAt else { return }

        let minimumDuration: TimeInterval
        switch context.backend {
        case .systemDefault:
            minimumDuration = Self.minimumSystemDefaultRecordingDuration
        case .captureSession:
            minimumDuration = Self.minimumCaptureSessionRecordingDuration
        case nil:
            return
        }

        let elapsed = Date().timeIntervalSince(recordingStartedAt)
        let remaining = minimumDuration - elapsed
        guard remaining > 0 else { return }

        try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
    }

    nonisolated static func normalizedAudioPower(_ power: Float) -> Float {
        guard power.isFinite else { return 0 }
        let floor: Float = -60
        return max(0, min(1, (power - floor) / abs(floor)))
    }

    private static func ensureMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }
}

enum AudioCaptureCancellationJoin {
    static func wait(
        for completion: Task<Void, Never>,
        timeoutNanoseconds: UInt64
    ) async -> Bool {
        let observer = Task<Bool, Never> {
            await completion.value
            return true
        }
        return await DictationAsyncDeadline.valueIfReady(
            observer,
            timeoutNanoseconds: timeoutNanoseconds
        ) ?? false
    }
}

enum AudioCaptureStartupErrorPolicy {
    static func errorToThrow(
        _ error: Error,
        cancellationRequested: Bool
    ) -> Error {
        cancellationRequested ? CancellationError() : error
    }
}

enum AudioWarmPromotionPolicy {
    /// A matching in-flight build is resolved on captureQueue even when its MainActor
    /// readiness notification arrives just after the bounded speculative-warm wait.
    static func shouldResolveOnCaptureQueue(
        requestedDeviceUID: String?,
        captureDeviceUID: String?
    ) -> Bool {
        guard let requestedDeviceUID, let captureDeviceUID else { return false }
        return requestedDeviceUID == captureDeviceUID
    }

    /// Queue-confined AVFoundation objects may be promoted only for the exact warm
    /// generation and microphone selected by this capture attempt.
    static func canPromote(
        requestedGeneration: UInt64?,
        requestedDeviceUID: String,
        builtGeneration: UInt64?,
        builtDeviceUID: String?
    ) -> Bool {
        guard let requestedGeneration, let builtGeneration, let builtDeviceUID else {
            return false
        }
        return requestedGeneration == builtGeneration
            && requestedDeviceUID == builtDeviceUID
    }
}

/// Caches one actor-isolated asynchronous operation so reentrant and late callers
/// share the same result. An in-flight operation cannot be reset out from under waiters.
@MainActor
final class SharedAsyncOperation<Success: Sendable> {
    private var task: Task<Success, Error>?
    private var completed = false

    var isStarted: Bool { task != nil }
    var isCompleted: Bool { completed }

    func value(
        starting operation: @escaping @MainActor @Sendable () async throws -> Success
    ) async throws -> Success {
        if let task {
            return try await observe(task)
        }

        let task = Task { @MainActor in
            try await operation()
        }
        self.task = task
        return try await observe(task)
    }

    func existingValue() async throws -> Success? {
        guard let task else { return nil }
        return try await observe(task)
    }

    @discardableResult
    func reset() -> Bool {
        guard task == nil || completed else { return false }
        task = nil
        completed = false
        return true
    }

    private func observe(_ task: Task<Success, Error>) async throws -> Success {
        do {
            let value = try await task.value
            completed = true
            return value
        } catch {
            completed = true
            throw error
        }
    }
}

enum AudioCaptureLifecyclePhase: Equatable, Sendable {
    case idle
    case starting
    case recording
    case finalizing
    case terminal
}

enum AudioCaptureFinalizationIntent: Sendable {
    case stop
    case cancel
}

/// Pure lifecycle seam used by AudioRecorder to prohibit overlapping starts while
/// allowing every stop/cancel caller for one generation to join its terminal operation.
struct AudioCaptureLifecycleStateMachine: Sendable {
    private var nextGeneration: UInt64 = 0
    private(set) var generation: UInt64?
    private(set) var phase: AudioCaptureLifecyclePhase = .idle
    private(set) var cancellationRequested = false

    mutating func beginStart() -> UInt64? {
        guard phase == .idle else { return nil }
        nextGeneration &+= 1
        generation = nextGeneration
        phase = .starting
        cancellationRequested = false
        return nextGeneration
    }

    func isCurrent(_ generation: UInt64) -> Bool {
        self.generation == generation && phase != .idle
    }

    @discardableResult
    mutating func captureDidStart(_ generation: UInt64) -> Bool {
        guard self.generation == generation else { return false }
        switch phase {
        case .starting:
            phase = .recording
            return true
        case .finalizing:
            // A stop/cancel arrived while AVFoundation was still starting. Keep the
            // finalizing phase; its shared task will stop the newly retained backend.
            return true
        case .idle, .recording, .terminal:
            return false
        }
    }

    @discardableResult
    mutating func requestFinalization(
        _ generation: UInt64,
        intent: AudioCaptureFinalizationIntent
    ) -> Bool {
        guard self.generation == generation else { return false }
        if intent == .cancel {
            cancellationRequested = true
        }

        switch phase {
        case .starting, .recording:
            phase = .finalizing
            return true
        case .finalizing, .terminal:
            return true
        case .idle:
            return false
        }
    }

    @discardableResult
    mutating func markTerminal(_ generation: UInt64) -> Bool {
        guard self.generation == generation, phase != .idle else { return false }
        phase = .terminal
        return true
    }

    /// Resets only idle or fully terminal state. Active/finalizing ownership can never
    /// be discarded, which keeps delegates and continuations reachable until completion.
    @discardableResult
    mutating func reset() -> Bool {
        guard phase == .idle || phase == .terminal else { return false }
        generation = nil
        phase = .idle
        cancellationRequested = false
        return true
    }
}

private enum AudioCaptureBackend: Sendable {
    case systemDefault
    case captureSession
}

private enum AudioCaptureFinalizationResult: Sendable {
    case finished(URL?)
    case cancelled
}

/// Owns every resource associated with one capture generation. AudioRecorder retains
/// a terminal context until the next start so late stop/cancel calls share its result.
@MainActor
private final class AudioCaptureContext {
    let generation: UInt64
    let recordingRetention: DictationRecordingRetentionPolicy
    let startOperation = SharedAsyncOperation<URL>()
    let finalizationOperation = SharedAsyncOperation<AudioCaptureFinalizationResult>()

    var backend: AudioCaptureBackend?
    var outputURL: URL?
    var recordingStartedAt: Date?
    var requestedEffectiveEndUptime: TimeInterval?
    var backendCompletion: Result<URL, Error>?
    var cancellationRequested = false
    var didDeleteRecording = false
    var didReportFailure = false

    var recorder: AVAudioRecorder?
    var recorderStopDelegate: RecorderStopDelegate?
    var recorderStopContinuation: CheckedContinuation<URL, Error>?

    var captureSession: AVCaptureSession?
    var captureInput: AVCaptureDeviceInput?
    var previewSource: DictationPreviewAudioSource?
    /// Names this capture's recording in the sink; nil once it is finished or aborted.
    var sinkToken: UInt64?

    /// Device UID this capture recorded from, kept so the stalled-capture
    /// watchdog can rebuild a session for the same microphone.
    var captureDeviceUID: String?
    var backendRestartCount = 0
    /// Rebuilds made because the session delivered only exact zeros; capped
    /// separately so a muted microphone is rebuilt once, not three times.
    var digitalSilenceRestartCount = 0
    var backendRestartInFlight = false
    var lastRestartUptime: TimeInterval?
    /// Whether the finished recording held any non-zero sample. Read from the
    /// sink's summary before cleanup, which decides whether to keep the session warm.
    var didObserveNonZeroAudio = false

    init(
        generation: UInt64,
        recordingRetention: DictationRecordingRetentionPolicy
    ) {
        self.generation = generation
        self.recordingRetention = recordingRetention
    }
}

enum AudioRecorderError: LocalizedError {
    case microphonePermissionDenied
    case startFailed
    case noInputDevice
    case finishFailed(String)

    var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "Microphone access is required."
        case .startFailed:
            return "Recording could not start."
        case .noInputDevice:
            return "No microphone input device is available."
        case .finishFailed(let reason):
            return "Recording could not finish: \(reason)"
        }
    }
}

/// A started capture session and the source that drains it. Created and
/// released on the capture queue; the main actor only holds references.
private struct BuiltCaptureSession: @unchecked Sendable {
    let session: AVCaptureSession
    let input: AVCaptureDeviceInput
    let source: DictationPreviewAudioSource
}

private struct StartedCaptureSession: @unchecked Sendable {
    let built: BuiltCaptureSession
    let token: UInt64
    let didPromoteWarmSession: Bool
}

private final class RecorderStopDelegate: NSObject, AVAudioRecorderDelegate, @unchecked Sendable {
    var onFinish: ((Bool) -> Void)?

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        onFinish?(flag)
    }
}
