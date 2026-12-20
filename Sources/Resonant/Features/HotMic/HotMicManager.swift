import Accelerate
@preconcurrency import AVFoundation
import CoreAudio
import FluidAudio
import Foundation
import ObjCExceptionCatcher
import os

/// Engine setup failures that AVFAudio reports as Objective-C exceptions or
/// unusable formats. Thrown so start, resume, and restart treat them like any
/// other setup error instead of crashing.
enum HotMicAudioEngineError: LocalizedError, Equatable {
    case invalidInputFormat(sampleRate: Double, channelCount: AVAudioChannelCount)
    case tapInstallFailed(String)
    case engineStartFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidInputFormat(let sampleRate, let channelCount):
            // %.0f, not Int(_:), which traps on the NaN or infinite rates rejected here.
            let rate = String(format: "%.0f", sampleRate)
            return "The microphone reported an unusable format (\(rate) Hz, \(channelCount) channels)."
        case .tapInstallFailed(let reason):
            return "The microphone tap could not be installed: \(reason)"
        case .engineStartFailed(let reason):
            return "The microphone could not start: \(reason)"
        }
    }
}

@MainActor
final class HotMicManager {

    /// The post-processed payload and the transcript it came from, so the
    /// delivery check can compare the two.
    var onPasteTriggered: ((_ text: String, _ rawTranscript: String) async -> Void)?
    var onStateUpdate: ((Float, String) -> Void)?
    var onFatalError: ((String) -> Void)?

    private(set) var isActive = false
    private(set) var isPaused = false
    private(set) var audioLevel: Float = 0

    private let postProcessor: PostProcessor
    var audioEngine: AVAudioEngine?
    var streamingManager: SlidingWindowAsrManager?
    private var updateConsumerTask: Task<Void, Never>?
    private var levelPollingTask: Task<Void, Never>?
    private var isProcessingPaste = false
    private var lastLevelUpdate = Date.distantPast
    private var storedInputDeviceUID: String?
    private var storedLevelRef: OSAllocatedUnfairLock<Float>?
    private var configChangeObserver: NSObjectProtocol?
    private var healthWatchdogTask: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    var lifecycleGeneration: UInt64 = 0
    private(set) var isStarting = false
    private var isStopping = false
    private var startupDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var stopDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var bufferTimestamp = OSAllocatedUnfairLock(initialState: Date())
    var isRestarting = OSAllocatedUnfairLock(initialState: false)
    let hardwareGeneration = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private var lastEngineStartAt: Date?
    private let log = Logger.resonant("HotMicManager")
    private static let healthTimeoutSeconds: TimeInterval = 10
    private static let maxRestartAttempts = 3
    private static let configChangeCooldownSeconds: TimeInterval = 3
    nonisolated static let engineReleaseDelay: TimeInterval = 5
    var shouldAllowMicrophoneActivation: @MainActor () -> Bool = { true }
    var isHardwareActivationVetoedOffMain: @Sendable () -> Bool = { false }
    var onActivationPausedByAdmissionLoss: (@MainActor () -> Void)?
    func markPausedForAdmissionLoss() { isActive = false; isPaused = (streamingManager != nil) }
    init(postProcessor: PostProcessor) { self.postProcessor = postProcessor }

    // MARK: - Lifecycle

    func start(inputDeviceUID: String?) async throws {
        guard !isActive, !isPaused, !isStarting, !isStopping else { return }
        isStarting = true
        let generation = lifecycleGeneration
        defer { finishStartupTransition() }

        let models = try await Task.detached(priority: .userInitiated) {
            try await AsrModels.loadFromCache(version: .v3)
        }.value
        guard generation == lifecycleGeneration, !Task.isCancelled, shouldAllowMicrophoneActivation() else { return }

        let manager = SlidingWindowAsrManager(config: .streaming)
        do {
            try await manager.loadModels(models)
            guard generation == lifecycleGeneration, !Task.isCancelled, shouldAllowMicrophoneActivation() else {
                await manager.cancel()
                return
            }
            try await manager.startStreaming(source: .microphone)
            guard generation == lifecycleGeneration, !Task.isCancelled, shouldAllowMicrophoneActivation() else {
                await manager.cancel()
                return
            }
            streamingManager = manager

            storedInputDeviceUID = inputDeviceUID
            try await setupAudioEngineOffMain(inputDeviceUID: inputDeviceUID)
            guard generation == lifecycleGeneration, !Task.isCancelled, shouldAllowMicrophoneActivation() else {
                teardownPipeline()
                await manager.cancel()
                streamingManager = nil
                return
            }
            lastEngineStartAt = Date()
            startConsumingUpdates(from: manager)
            observeAudioConfigurationChanges()
            startHealthWatchdog()

            isActive = true
            isPaused = false
            SentryManager.shared.hotMicToggled(enabled: true)
        } catch {
            let failedTasks = teardownPipeline()
            await manager.cancel()
            for task in failedTasks {
                await task.value
            }
            streamingManager = nil
            guard canProceedAfterEngineStartFailure(error, generation: generation) else { return }
            throw error
        }
    }

    func stop() async {
        if isStopping {
            await waitForStopCompletion()
            return
        }
        guard isActive || isPaused || isStarting || streamingManager != nil else { return }
        isStopping = true
        lifecycleGeneration &+= 1
        revokePendingMicrophoneStarts()
        isActive = false
        isPaused = false

        let pipelineTasks = teardownPipeline()
        let manager = streamingManager
        await manager?.cancel()
        await waitForStartupCompletion()
        for task in pipelineTasks {
            await task.value
        }
        // A start may have reached audio setup before observing the generation
        // change. Retire anything it installed while this stop was suspended.
        let latePipelineTasks = teardownPipeline()
        await streamingManager?.cancel()
        for task in latePipelineTasks {
            await task.value
        }
        streamingManager = nil
        isActive = false
        isPaused = false
        audioLevel = 0
        storedInputDeviceUID = nil
        storedLevelRef = nil
        SentryManager.shared.hotMicToggled(enabled: false)
        finishStopTransition()
    }

    /// Explicit clear/shutdown spelling for callers that require a fully
    /// retired startup, restart, consumer, and audio pipeline boundary.
    func stopAndWait() async {
        await stop()
    }

    func pause() async {
        revokePendingMicrophoneStarts()
        guard isActive, !isPaused else { return }
        lifecycleGeneration &+= 1
        isPaused = true
        isActive = false

        let pipelineTasks = teardownPipeline()
        try? await streamingManager?.reset()
        for task in pipelineTasks {
            await task.value
        }
    }

    func resume() async throws {
        guard isPaused, let manager = streamingManager, !isStarting, !isStopping else { return }
        isStarting = true
        let generation = lifecycleGeneration
        defer { finishStartupTransition() }
        let staleTasks = teardownPipeline()
        for task in staleTasks {
            await task.value
        }
        guard generation == lifecycleGeneration, !Task.isCancelled, shouldAllowMicrophoneActivation() else { return }

        do {
            try await manager.reset()
            guard generation == lifecycleGeneration, !Task.isCancelled, shouldAllowMicrophoneActivation() else { return }
            let device = await AudioInputDeviceManager.configuredDevice(using: SettingsManager.shared)
            guard generation == lifecycleGeneration, !Task.isCancelled, shouldAllowMicrophoneActivation() else { return }
            guard let uid = device?.id else {
                throw AudioRecorderError.noInputDevice
            }
            storedInputDeviceUID = uid
            try await setupAudioEngineOffMain(inputDeviceUID: uid)
            guard generation == lifecycleGeneration, !Task.isCancelled, shouldAllowMicrophoneActivation() else {
                teardownPipeline()
                return
            }
            lastEngineStartAt = Date()
            startConsumingUpdates(from: manager)
            observeAudioConfigurationChanges()
            startHealthWatchdog()
            isPaused = false
            isActive = true
        } catch {
            let failedPipelineTasks = teardownPipeline()
            for task in failedPipelineTasks {
                await task.value
            }
            guard canProceedAfterEngineStartFailure(error, generation: generation) else { return }
            SentryManager.shared.hotMicError(error)
            isPaused = true
            isActive = false
            throw error
        }
    }

    private func finishStartupTransition() {
        isStarting = false
        let waiters = startupDrainWaiters
        startupDrainWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func waitForStartupCompletion() async {
        guard isStarting else { return }
        await withCheckedContinuation { continuation in
            startupDrainWaiters.append(continuation)
        }
    }

    private func finishStopTransition() {
        isStopping = false
        let waiters = stopDrainWaiters
        stopDrainWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func waitForStopCompletion() async {
        guard isStopping else { return }
        await withCheckedContinuation { continuation in
            stopDrainWaiters.append(continuation)
        }
    }

    // MARK: - Update handling & hot word detection

    private func handleUpdate(_ update: SlidingWindowTranscriptionUpdate) async {
        guard let manager = streamingManager, !isProcessingPaste else { return }

        let hotWord = SettingsManager.shared.hotWord
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !hotWord.isEmpty else { return }

        let confirmed = await manager.confirmedTranscript
        let volatile = await manager.volatileTranscript
        let displayText = [confirmed, volatile]
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        onStateUpdate?(audioLevel, displayText)

        let searchText = displayText.lowercased()
        guard let range = searchText.range(of: hotWord, options: .backwards) else { return }
        SentryManager.shared.hotMicWakeDetected()

        let payloadEnd = searchText.distance(from: searchText.startIndex, to: range.lowerBound)
        let rawPayload = String(displayText.prefix(payloadEnd))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !rawPayload.isEmpty else {
            await resetAndClearDisplay(manager)
            return
        }

        isProcessingPaste = true
        defer { isProcessingPaste = false }

        let finalText = await postProcessor.process(rawPayload, language: SettingsManager.shared.transcriptionLanguage)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !finalText.isEmpty else {
            await resetAndClearDisplay(manager)
            return
        }

        SentryManager.shared.hotMicDispatch(wordCount: finalText.split(separator: " ").count)
        await onPasteTriggered?(finalText, rawPayload)
        await resetAndClearDisplay(manager)
    }

    // MARK: - Private helpers

    private func startConsumingUpdates(from manager: SlidingWindowAsrManager) {
        updateConsumerTask = Task { [weak self] in
            let updateStream = await manager.transcriptionUpdates
            for await update in updateStream {
                guard !Task.isCancelled else { break }
                await self?.handleUpdate(update)
            }
        }
    }

    @discardableResult
    func teardownPipeline() -> [Task<Void, Never>] {
        revokePendingMicrophoneStarts()
        let tasks = [healthWatchdogTask, levelPollingTask, updateConsumerTask, restartTask].compactMap { $0 }
        tasks.forEach { $0.cancel() }
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
        healthWatchdogTask = nil
        levelPollingTask = nil
        if let engine = audioEngine {
            audioEngine = nil
            Self.retireEngine(engine, removingTap: true)
        }
        updateConsumerTask = nil
        restartTask = nil
        isRestarting.withLock { $0 = false }
        return tasks
    }

    private func resetAndClearDisplay(_ manager: SlidingWindowAsrManager) async {
        try? await manager.reset()
        onStateUpdate?(audioLevel, "")
    }

    // MARK: - AVAudioEngine

    /// Builds and starts the audio engine off the main thread so `engine.start()`
    /// (which synchronously initialises audio hardware) cannot hang the UI.
    private func setupAudioEngineOffMain(inputDeviceUID: String?) async throws {
        let manager = streamingManager
        let levelRef = storedLevelRef ?? OSAllocatedUnfairLock(initialState: Float(0))
        storedLevelRef = levelRef
        let timestampRef = bufferTimestamp
        let activationToken = makeHardwareActivationToken()

        let engine = try await Task.detached(priority: .userInitiated) {
            try activationToken.ensurePermitted()
            let engine = AVAudioEngine()
            var inputNodeReady = false
            do {
                if let uid = inputDeviceUID {
                    try Self.setInputDevice(uid: uid, on: engine)
                }

                let inputNode = engine.inputNode
                inputNodeReady = true
                let format = try Self.tapFormat(
                    hardware: inputNode.inputFormat(forBus: 0),
                    current: inputNode.outputFormat(forBus: 0)
                )
                let forwarder = manager.map(StreamingAudioForwarder.init)

                let tapBlock: AVAudioNodeTapBlock = { buffer, _ in
                    guard activationToken.isPermitted, let forwarder else { return }
                    timestampRef.withLock { $0 = Date() }

                    // Meter before forwarding. The first channel read builds the
                    // buffer's channel-pointer table without a lock; racing the
                    // recognizer's first read, either side could get a NULL
                    // channel (the APPLE-IOS-XB race).
                    if let channelData = buffer.floatChannelData?[0] {
                        let frameLength = vDSP_Length(buffer.frameLength)
                        var rms: Float = 0
                        vDSP_rmsqv(channelData, 1, &rms, frameLength)
                        let level = min(1.0, rms * 5.0)
                        levelRef.withLock { $0 = level }
                    }

                    forwarder.send(buffer)
                }

                // AVFAudio raises NSExceptions, not Swift errors, from both calls,
                // e.g. when the hardware format changes after `tapFormat` read it
                // (APPLE-IOS-ER). Rethrow them so start, resume, and restart recover.
                try activationToken.ensurePermitted()
                if let exception = ObjCTryCatch({
                    inputNode.installTap(onBus: 0, bufferSize: 4096, format: format, block: tapBlock)
                }) {
                    throw HotMicAudioEngineError.tapInstallFailed(exception.reason ?? exception.name.rawValue)
                }

                try activationToken.ensurePermitted()
                var startError: Error?
                if let exception = ObjCTryCatch({
                    do {
                        try engine.start()
                    } catch {
                        startError = error
                    }
                }) {
                    throw HotMicAudioEngineError.engineStartFailed(exception.reason ?? exception.name.rawValue)
                }
                if let startError {
                    throw startError
                }
                try activationToken.ensurePermitted()
                return engine
            } catch {
                Self.retireEngine(engine, removingTap: inputNodeReady)
                throw error
            }
        }.value

        try acceptStartedEngineIfPermitted(engine, token: activationToken)
        bufferTimestamp.withLock { $0 = Date() }

        levelPollingTask?.cancel()
        levelPollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, let self, self.isActive, !self.isPaused else { break }
                let nextLevel = levelRef.withLock { $0 }
                if (nextLevel == 0 && self.audioLevel != 0) || abs(nextLevel - self.audioLevel) >= 0.004 {
                    self.audioLevel = nextLevel
                }
            }
        }
    }

    // MARK: - Resilience

    private func observeAudioConfigurationChanges() {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleConfigurationChange()
            }
        }
    }

    private func handleConfigurationChange() {
        if let startedAt = lastEngineStartAt,
           Date().timeIntervalSince(startedAt) < Self.configChangeCooldownSeconds {
            log.debug("Audio configuration change inside start cooldown — ignoring")
            return
        }
        log.warning("Audio configuration changed — restarting hot mic engine")
        restartEngine()
    }

    private func startHealthWatchdog() {
        healthWatchdogTask?.cancel()
        healthWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled else { break }
                guard self.isActive else { continue }

                let lastBuffer = self.bufferTimestamp.withLock { $0 }
                let elapsed = Date().timeIntervalSince(lastBuffer)
                let restarting = self.isRestarting.withLock { $0 }

                if elapsed > Self.healthTimeoutSeconds, !restarting {
                    self.log.warning("No hot mic buffer for \(Int(elapsed))s — attempting restart")
                    self.restartEngine()
                }
            }
        }
    }

    func recoverUnavailableInput(devices: [AudioInputDevice], lidClosed: Bool) {
        guard isActive, let uid = storedInputDeviceUID else { return }
        let route = MicrophoneRoutingPolicy.candidates(
            devices: devices, selection: .device(uid), priorityUIDs: [], lidClosed: lidClosed
        ).first
        if route?.id != uid { restartEngine() }
    }

    private func restartEngine(attempt: Int = 1) {
        guard isRestarting.withLock({ let was = $0; $0 = true; return !was }) else { return }
        guard isActive else { isRestarting.withLock { $0 = false }; return }
        let generation = lifecycleGeneration
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
        if let engine = audioEngine {
            audioEngine = nil
            Self.retireEngine(engine, removingTap: true)
        }
        revokePendingMicrophoneStarts()
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, self.shouldContinueRestartAttempt(generation: generation) else { return }
            do {
                let device = await AudioInputDeviceManager.configuredDevice(using: SettingsManager.shared)
                guard self.shouldContinueRestartAttempt(generation: generation) else { return }
                guard let device else { throw AudioRecorderError.noInputDevice }
                self.storedInputDeviceUID = device.id
                try await self.setupAudioEngineOffMain(inputDeviceUID: device.id)
                guard self.shouldContinueRestartAttempt(generation: generation) else { return }
                self.lastEngineStartAt = Date()
                self.observeAudioConfigurationChanges()
                self.bufferTimestamp.withLock { $0 = Date() }
                self.isRestarting.withLock { $0 = false }
                self.log.info("Hot mic engine restarted successfully (attempt \(attempt))")
            } catch {
                guard self.shouldRetryRestartAfterError(error, generation: generation) else { return }
                self.log.error("Hot mic engine restart failed (attempt \(attempt)): \(error.localizedDescription)")
                SentryManager.shared.hotMicError(error)
                if attempt < Self.maxRestartAttempts {
                    let delay = Double(1 << (attempt - 1))
                    try? await Task.sleep(for: .seconds(delay))
                    guard self.shouldContinueRestartAttempt(generation: generation) else { return }
                    self.restartEngine(attempt: attempt + 1)
                } else {
                    self.log.error("Hot mic engine restart exhausted \(Self.maxRestartAttempts) attempts")
                    self.onFatalError?("Microphone stopped responding. Toggle hot mic off and on to recover.")
                }
            }
        }
    }

    /// Shared with DictationLivePreviewController — binds an AVAudioEngine's
    /// input to a specific CoreAudio device by UID.
    nonisolated static func setInputDevice(uid: String, on engine: AVAudioEngine) throws {
        var propSize: UInt32 = 0
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &propSize)
        let deviceCount = Int(propSize) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: deviceCount)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &propSize, &devices)

        var targetDeviceID: AudioDeviceID = 0
        for id in devices {
            var uidValue: Unmanaged<CFString>?
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var uidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyData(id, &uidAddr, 0, nil, &uidSize, &uidValue) == noErr,
               let uidValue,
               (uidValue.takeRetainedValue() as String) == uid {
                targetDeviceID = id
                break
            }
        }

        guard targetDeviceID != 0 else { throw AudioRecorderError.noInputDevice }

        if let audioUnit = engine.inputNode.audioUnit {
            var deviceID = targetDeviceID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &deviceID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            guard status == noErr else { throw AudioRecorderError.startFailed }
        } else {
            throw AudioRecorderError.startFailed
        }
    }

    /// The format to tap the input node with. AVFAudio raises "Input HW format
    /// and tap format not matching" unless the tap's sample rate equals the
    /// hardware's (APPLE-IOS-ER). Right after a device or Bluetooth profile
    /// switch the node's output format can still describe the old route, so it
    /// is only used when it agrees with the hardware.
    nonisolated static func tapFormat(
        hardware: AVAudioFormat,
        current: AVAudioFormat
    ) throws -> AVAudioFormat {
        guard isUsableFormat(hardware) else {
            throw HotMicAudioEngineError.invalidInputFormat(
                sampleRate: hardware.sampleRate,
                channelCount: hardware.channelCount
            )
        }
        if isUsableFormat(current), current.sampleRate == hardware.sampleRate {
            return current
        }
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: hardware.sampleRate,
            channels: hardware.channelCount
        ) else {
            throw HotMicAudioEngineError.invalidInputFormat(
                sampleRate: hardware.sampleRate,
                channelCount: hardware.channelCount
            )
        }
        return format
    }

    nonisolated private static func isUsableFormat(_ format: AVAudioFormat) -> Bool {
        format.sampleRate.isFinite && format.sampleRate > 0 && format.channelCount > 0
    }

    /// Stops `engine` now and releases it later. Its IO unit queues CoreAudio
    /// property-listener blocks that message it without retaining it, and a
    /// stop usually lands while the device is still changing. Releasing the
    /// engine at once let a queued block run against freed memory
    /// (APPLE-IOS-WA), so the last reference goes on a later main-queue turn.
    nonisolated static func retireEngine(
        _ engine: AVAudioEngine,
        removingTap: Bool,
        releaseAfter delay: TimeInterval = engineReleaseDelay
    ) {
        if let exception = ObjCTryCatch({
            if removingTap {
                engine.inputNode.removeTap(onBus: 0)
            }
            engine.stop()
        }) {
            Logger.resonant("HotMicManager").error(
                "Hot mic engine teardown raised \(exception.name.rawValue, privacy: .public)"
            )
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            withExtendedLifetime(engine) {}
        }
    }
}
