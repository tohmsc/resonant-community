import AVFoundation
import Foundation
import ObjCExceptionCatcher
import os

/// Plays bundled tactile WAV audio cues with procedural synthesis fallbacks.
final class AudioCuePlayer {

    enum CueKind: String, Equatable, Sendable {
        case start
        case stop
        case lock
        case success
        case warning
        case error
        case commandStart
        case memoStart
        case memoStop
        case agentStart
        case agentSuccess
        case agentFailure
    }

    enum EngineStartResult: Equatable, Sendable {
        case alreadyRunning
        case justStarted
        case failed
    }

    protocol EngineDriver: AnyObject {
        var cueFormat: AVAudioFormat? { get }
        var isRunning: Bool { get }
        var onConfigurationChange: ((UUID?) -> Void)? { get set }
        func ensureRunning() -> EngineStartResult
        func play(buffer: AVAudioPCMBuffer) -> NSException?
        @discardableResult
        func tearDown(matchingID: UUID?) -> Bool
        func pauseIfIdle()
    }

    private struct BufferCacheKey: Hashable {
        let kind: CueKind
        let sampleRateHz: Int
        let volumeMilli: Int
    }

    private struct ConfigState: Sendable {
        var enabled: Bool = true
        var volume: Float = 0.6
        var bypassHardwareInTests: Bool = true
    }

    static var isRunningUnderTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    static let shared: AudioCuePlayer = {
        let player = AudioCuePlayer()
        player.prewarm()
        return player
    }()

    private static let playbackQueue = DispatchQueue(label: "com.resonance.audiocue", qos: .userInitiated)

    private let driver: any EngineDriver
    private let hasInjectedDriver: Bool
    private let resourceURLProvider: (String) -> URL?
    private let coldStartSettleMs: Int
    private let idlePauseInterval: TimeInterval
    private let configLock: OSAllocatedUnfairLock<ConfigState>
    private let cueGenerationLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    /// Accessed exclusively on `Self.playbackQueue`.
    private var pendingDelayedCue: (kind: CueKind, generation: UInt64)?
    /// Accessed exclusively on `Self.playbackQueue`.
    private var engineReadyDeadline: DispatchTime?
    /// Accessed exclusively on `Self.playbackQueue`.
    private var bufferCache: [BufferCacheKey: AVAudioPCMBuffer] = [:]
    /// Accessed exclusively on `Self.playbackQueue`.
    private var idlePauseWorkItem: DispatchWorkItem?
    /// Accessed exclusively on `Self.playbackQueue`.
    private var lastActivityToken: UInt64 = 0

    /// Test observation hook invoked synchronously on the caller's thread when
    /// an enabled, non-muted cue is admitted.
    var onCueDispatched: ((CueKind, Float) -> Void)?

    var volume: Float {
        get { configLock.withLock { $0.volume } }
        set { configLock.withLock { $0.volume = newValue } }
    }

    var enabled: Bool {
        get { configLock.withLock { $0.enabled } }
        set { configLock.withLock { $0.enabled = newValue } }
    }

    var bypassHardwareInTests: Bool {
        get { configLock.withLock { $0.bypassHardwareInTests } }
        set { configLock.withLock { $0.bypassHardwareInTests = newValue } }
    }

    init(
        driver: (any EngineDriver)? = nil,
        coldStartSettleMs: Int = 35,
        idlePauseInterval: TimeInterval = 10.0,
        bypassHardwareInTests: Bool = true,
        resourceURLProvider: ((String) -> URL?)? = nil
    ) {
        self.hasInjectedDriver = driver != nil
        self.driver = driver ?? AVAudioCueEngineDriver()
        self.resourceURLProvider = resourceURLProvider ?? { resourceName in
            AppResources.resourceURL(
                forResource: resourceName,
                withExtension: "wav",
                subdirectory: "Sounds",
                inBundleNamed: AppResources.appBundleName
            )
        }
        self.coldStartSettleMs = coldStartSettleMs
        self.idlePauseInterval = idlePauseInterval
        self.configLock = OSAllocatedUnfairLock(
            initialState: ConfigState(
                enabled: true,
                volume: 0.6,
                bypassHardwareInTests: bypassHardwareInTests
            )
        )
        wireDriverCallbacks()
    }

    private func wireDriverCallbacks() {
        driver.onConfigurationChange = { [weak self] engineID in
            guard let self else { return }
            Self.playbackQueue.async { [weak self] in
                guard let self else { return }
                guard self.driver.tearDown(matchingID: engineID) else { return }
                self.engineReadyDeadline = nil
                self.bufferCache.removeAll()
                self.cancelIdlePause()
                let activePending = self.pendingDelayedCue.flatMap { pending in
                    self.cueGenerationLock.withLock { $0 == pending.generation } ? pending.kind : nil
                }
                self.pendingDelayedCue = nil
                let nextGen = self.cueGenerationLock.withLock { state -> UInt64 in
                    state &+= 1
                    return state
                }
                // Only restart the engine immediately if an actual user cue was
                // queued during cold-start settle; while idle, let the next cue
                // start lazily so CoreAudio HAL doesn't idle-spin 24/7.
                if let activePending, self.shouldUseAudioHardware() {
                    let startResult = self.driver.ensureRunning()
                    if startResult == .justStarted {
                        self.markColdStartSettleWindow()
                    }
                    if startResult != .failed {
                        let deadline = self.engineReadyDeadline ?? .now()
                        self.scheduleDelayedPlay(kind: activePending, generation: nextGen, deadline: deadline)
                    }
                }
            }
        }
    }

    /// Must be called on `Self.playbackQueue`.
    private func markColdStartSettleWindow() {
        engineReadyDeadline = .now() + .milliseconds(max(0, coldStartSettleMs))
    }

    private func shouldUseAudioHardware() -> Bool {
        let config = configLock.withLock { $0 }
        guard config.enabled else { return false }
        if !hasInjectedDriver && config.bypassHardwareInTests && Self.isRunningUnderTests {
            return false
        }
        return true
    }

    // MARK: - Engine lifecycle

    /// Pre-warms the output audio engine on the cue queue so the first user cue
    /// plays immediately without a cold-start settle wait.
    /// Pre-warms the output audio engine on the cue queue so the first user cue
    /// plays immediately without a cold-start settle wait, then pauses once idle.
    func prewarm() {
        guard shouldUseAudioHardware() else { return }
        Self.playbackQueue.async { [weak self] in
            guard let self, self.shouldUseAudioHardware() else { return }
            let result = self.driver.ensureRunning()
            if result == .justStarted {
                self.markColdStartSettleWindow()
            }
            if result != .failed {
                self.scheduleIdlePause()
            }
        }
    }

    /// Stops and releases the underlying audio engine cleanly (e.g., at shutdown).
    func tearDown() {
        cueGenerationLock.withLock { $0 &+= 1 }
        Self.playbackQueue.async { [weak self] in
            guard let self else { return }
            self.cancelIdlePause()
            self.pendingDelayedCue = nil
            self.engineReadyDeadline = nil
            self.bufferCache.removeAll()
            _ = self.driver.tearDown(matchingID: nil)
        }
    }

    private func cancelIdlePause() {
        lastActivityToken &+= 1
        idlePauseWorkItem?.cancel()
        idlePauseWorkItem = nil
    }

    private func scheduleIdlePause() {
        cancelIdlePause()
        guard idlePauseInterval > 0 else { return }
        let token = lastActivityToken
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.lastActivityToken == token,
                  self.pendingDelayedCue == nil else { return }
            self.idlePauseWorkItem = nil
            self.engineReadyDeadline = nil
            self.driver.pauseIfIdle()
        }
        idlePauseWorkItem = work
        Self.playbackQueue.asyncAfter(deadline: .now() + idlePauseInterval, execute: work)
    }

    private func cachedBuffer(for kind: CueKind, format: AVAudioFormat, volume: Float) -> AVAudioPCMBuffer? {
        let key = BufferCacheKey(
            kind: kind,
            sampleRateHz: Int(format.sampleRate.rounded()),
            volumeMilli: Int((volume * 1000).rounded())
        )
        if let cached = bufferCache[key] {
            return cached
        }
        guard let built = makeBuffer(for: kind, format: format, volume: volume) else {
            return nil
        }
        // Evict older entries for the same kind at stale sample rates or volumes.
        bufferCache = bufferCache.filter { $0.key.kind != kind }
        bufferCache[key] = built
        return built
    }

    // MARK: - Public cues

    func playStart() {
        enqueueCue(.start)
    }

    func playStop() {
        enqueueCue(.stop)
    }

    func playLock() {
        enqueueCue(.lock)
    }

    func playSuccess() {
        enqueueCue(.success)
    }

    func playWarning() {
        enqueueCue(.warning)
    }

    func playError() {
        enqueueCue(.error)
    }

    func playCommandStart() {
        enqueueCue(.commandStart)
    }

    func playMemoStart() {
        enqueueCue(.memoStart)
    }

    func playMemoStop() {
        enqueueCue(.memoStop)
    }

    func playAgentStart() {
        enqueueCue(.agentStart)
    }

    func playAgentSuccess() {
        enqueueCue(.agentSuccess)
    }

    func playAgentFailure() {
        enqueueCue(.agentFailure)
    }

    // MARK: - Bundled WAV loading & buffer synthesis

    static func bundledResourceName(for kind: CueKind) -> String? {
        switch kind {
        case .start:
            return "cue_start"
        case .stop:
            return "cue_stop"
        case .success:
            return "cue_paste"
        case .error:
            return "cue_error"
        case .lock:
            return "cue_lock"
        case .commandStart:
            return "cue_command_start"
        case .memoStart:
            return "cue_memo_start"
        case .memoStop:
            return "cue_memo_stop"
        case .warning, .agentStart, .agentSuccess, .agentFailure:
            return nil
        }
    }

    func makeBuffer(for kind: CueKind, format: AVAudioFormat, volume: Float) -> AVAudioPCMBuffer? {
        let clampedVolume = min(max(volume, 0), 1)
        if let bundled = loadBundledBuffer(for: kind, format: format, volume: clampedVolume) {
            return bundled
        }
        return synthesizeBuffer(for: kind, format: format, volume: clampedVolume)
    }

    func loadBundledBuffer(for kind: CueKind, format: AVAudioFormat, volume: Float) -> AVAudioPCMBuffer? {
        guard format.commonFormat == .pcmFormatFloat32,
              !format.isInterleaved,
              format.sampleRate > 0,
              format.channelCount > 0,
              let resourceName = Self.bundledResourceName(for: kind),
              let url = resourceURLProvider(resourceName)
        else {
            return nil
        }

        let sourceBuffer: AVAudioPCMBuffer
        let processingFormat: AVAudioFormat
        do {
            let audioFile = try AVAudioFile(forReading: url)
            let totalFrames = audioFile.length
            guard totalFrames > 0, totalFrames <= Int64(UInt32.max) else {
                return nil
            }
            processingFormat = audioFile.processingFormat
            let frameCapacity = AVAudioFrameCount(totalFrames)
            guard let readBuffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: frameCapacity) else {
                return nil
            }
            try audioFile.read(into: readBuffer)
            guard readBuffer.frameLength > 0 else {
                return nil
            }
            sourceBuffer = readBuffer
        } catch {
            return nil
        }

        guard let outputBuffer = convertBuffer(sourceBuffer, from: processingFormat, to: format) else {
            return nil
        }

        return applyVolumeAndTailFade(to: outputBuffer, format: format, volume: min(max(volume, 0), 1))
    }

    private func convertBuffer(
        _ sourceBuffer: AVAudioPCMBuffer,
        from sourceFormat: AVAudioFormat,
        to targetFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        if sourceFormat.sampleRate == targetFormat.sampleRate,
           sourceFormat.channelCount == targetFormat.channelCount,
           sourceFormat.commonFormat == targetFormat.commonFormat,
           sourceFormat.isInterleaved == targetFormat.isInterleaved {
            guard let copy = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: sourceBuffer.frameLength),
                  let srcData = sourceBuffer.floatChannelData,
                  let dstData = copy.floatChannelData
            else {
                return nil
            }
            copy.frameLength = sourceBuffer.frameLength
            let frameCount = Int(sourceBuffer.frameLength)
            for ch in 0..<Int(targetFormat.channelCount) {
                dstData[ch].update(from: srcData[ch], count: frameCount)
            }
            return copy
        }

        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            return nil
        }
        let ratio = targetFormat.sampleRate / max(sourceFormat.sampleRate, 1)
        let estimatedFrames = AVAudioFrameCount(ceil(Double(sourceBuffer.frameLength) * ratio)) + 64
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: estimatedFrames) else {
            return nil
        }

        var didSupplyInput = false
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if didSupplyInput {
                outStatus.pointee = .endOfStream
                return nil
            }
            didSupplyInput = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }

        guard conversionError == nil, status != .error, outputBuffer.frameLength > 0 else {
            return nil
        }
        return outputBuffer
    }

    private func applyVolumeAndTailFade(
        to buffer: AVAudioPCMBuffer,
        format: AVAudioFormat,
        volume: Float
    ) -> AVAudioPCMBuffer? {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(format.channelCount)
        guard frameCount > 0, channelCount > 0, let channelData = buffer.floatChannelData else {
            return nil
        }

        // Apply a 2 ms protective cosine tail taper so resampling never leaves a non-zero edge click.
        let fadeFrames = min(frameCount, max(1, Int((format.sampleRate * 0.002).rounded())))
        let fadeStart = frameCount - fadeFrames

        for ch in 0..<channelCount {
            let samples = channelData[ch]
            for i in 0..<frameCount {
                let sample = samples[i]
                guard sample.isFinite else {
                    return nil
                }
                var scaled = min(1.0, max(-1.0, sample * volume))
                if i >= fadeStart {
                    let fadeGain: Float
                    if i == frameCount - 1 || fadeFrames <= 1 {
                        fadeGain = 0
                    } else {
                        let progress = Float(i - fadeStart) / Float(fadeFrames - 1)
                        fadeGain = 0.5 * (1.0 + cos(.pi * progress))
                    }
                    scaled *= fadeGain
                }
                samples[i] = scaled
            }
        }

        return buffer
    }

    private func synthesizeBuffer(for kind: CueKind, format: AVAudioFormat, volume: Float) -> AVAudioPCMBuffer? {
        switch kind {
        case .start:
            return makeClick(format: format, volume: volume, frequency: 420, durationMs: 58, decay: 0.55)
        case .stop:
            return makeClick(format: format, volume: volume, frequency: 320, durationMs: 64, decay: 0.65)
        case .lock:
            return makeChord(format: format, volume: volume, frequencies: [523, 659, 784], durationMs: 110)
        case .success:
            return makeClick(format: format, volume: volume, frequency: 480, durationMs: 55, decay: 0.60)
        case .warning:
            return makeChord(format: format, volume: volume, frequencies: [440, 523], durationMs: 120)
        case .error:
            return makeClick(format: format, volume: volume, frequency: 180, durationMs: 80, decay: 0.4)
        case .commandStart:
            return makeChord(format: format, volume: volume, frequencies: [494, 740], durationMs: 110)
        case .memoStart:
            return makeClick(format: format, volume: volume, frequency: 360, durationMs: 75, decay: 0.45)
        case .memoStop:
            return makeChord(format: format, volume: volume, frequencies: [392, 294], durationMs: 95)
        case .agentStart:
            return makeAgentGesture(
                format: format,
                volume: volume,
                frequencies: [294, 587, 1175],
                durationMs: 150,
                rises: true,
                shimmer: 0.9
            )
        case .agentSuccess:
            return makeAgentGesture(
                format: format,
                volume: volume,
                frequencies: [440, 660, 880, 1320],
                durationMs: 190,
                rises: true,
                shimmer: 1.0
            )
        case .agentFailure:
            return makeAgentGesture(
                format: format,
                volume: volume,
                frequencies: [392, 294, 196],
                durationMs: 170,
                rises: false,
                shimmer: 0.38
            )
        }
    }

    private func makeClick(
        format: AVAudioFormat,
        volume: Float,
        frequency: Double,
        durationMs: Int,
        decay: Double
    ) -> AVAudioPCMBuffer? {
        let frameCount = AVAudioFrameCount(format.sampleRate * Double(durationMs) / 1000)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let data = buffer.floatChannelData?[0]
        else {
            return nil
        }

        buffer.frameLength = frameCount

        let duration = Double(durationMs) / 1000
        for i in 0..<Int(frameCount) {
            let t = Double(i) / format.sampleRate
            let x = min(1, max(0, t / max(duration, 0.001)))
            let attack = 1 - exp(-x * 42)
            let release = pow(max(0, 1 - x), 1.6)
            let envelope = attack * release * exp(-t * decay * 8)
            let osc = sin(2 * .pi * frequency * t)
            data[i] = Float(osc * envelope * 0.28) * volume
        }

        return buffer
    }

    private func makeChord(
        format: AVAudioFormat,
        volume: Float,
        frequencies: [Double],
        durationMs: Int
    ) -> AVAudioPCMBuffer? {
        let frameCount = AVAudioFrameCount(format.sampleRate * Double(durationMs) / 1000)
        guard frameCount > 0,
              !frequencies.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let data = buffer.floatChannelData?[0]
        else {
            return nil
        }

        buffer.frameLength = frameCount

        let duration = Double(durationMs) / 1000
        for i in 0..<Int(frameCount) {
            let t = Double(i) / format.sampleRate
            // Smooth 15ms tail fade-out prevents an audible click at buffer end.
            let fadeOut = min(1.0, max(0.0, (duration - t) / 0.015))
            let envelope = exp(-t * 12) * (1 - exp(-t * 80)) * fadeOut
            var sample: Double = 0
            for (idx, freq) in frequencies.enumerated() {
                let stagger = Double(idx) * 0.02
                let localT = max(0, t - stagger)
                sample += sin(2 * .pi * freq * localT)
            }
            data[i] = Float(sample / Double(frequencies.count) * envelope) * volume
        }

        return buffer
    }

    private func makeAgentGesture(
        format: AVAudioFormat,
        volume: Float,
        frequencies: [Double],
        durationMs: Int,
        rises: Bool,
        shimmer: Double
    ) -> AVAudioPCMBuffer? {
        let frameCount = AVAudioFrameCount(format.sampleRate * Double(durationMs) / 1000)
        guard frameCount > 0,
              !frequencies.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let data = buffer.floatChannelData?[0]
        else {
            return nil
        }

        buffer.frameLength = frameCount

        let duration = Double(durationMs) / 1000
        for i in 0..<Int(frameCount) {
            let t = Double(i) / format.sampleRate
            let x = min(1, max(0, t / max(duration, 0.001)))
            let attack = 1 - exp(-x * 18)
            let release = pow(max(0, 1 - x), 1.35)
            let envelope = attack * release
            let sweep = rises ? (0.96 + x * 0.12) : (1.07 - x * 0.18)
            var sample: Double = 0

            for (idx, frequency) in frequencies.enumerated() {
                let phaseDrift = sin(2 * .pi * (4.0 + Double(idx) * 1.7) * t) * 0.35 * shimmer
                let partial = sin(2 * .pi * frequency * sweep * t + phaseDrift)
                let delayedX = max(0, x - Double(idx) * 0.04)
                let partialEnvelope = min(1, delayedX * 12)
                sample += partial * partialEnvelope
            }

            sample /= max(1, Double(frequencies.count))

            let glassFrequency = rises
                ? 1_480 + 420 * x
                : 1_280 - 380 * x
            let glass = sin(2 * .pi * glassFrequency * t) * exp(-x * 5.4) * 0.18 * shimmer
            let softNoise = sin(2 * .pi * 73 * t) * sin(2 * .pi * 131 * t) * 0.018 * shimmer
            let mixed = (sample * 0.72 + glass + softNoise) * envelope

            data[i] = Float(max(-0.95, min(0.95, mixed))) * volume
        }

        return buffer
    }

    // MARK: - Playback

    private func enqueueCue(_ kind: CueKind) {
        let config = configLock.withLock { $0 }
        let clampedVol = min(max(config.volume, 0), 1)
        guard config.enabled, clampedVol > 0.001 else { return }

        onCueDispatched?(kind, clampedVol)

        if !hasInjectedDriver && config.bypassHardwareInTests && Self.isRunningUnderTests {
            return
        }

        Self.playbackQueue.async { [self] in
            let current = configLock.withLock { $0 }
            let liveVol = min(max(current.volume, 0), 1)
            guard current.enabled, liveVol > 0.001 else { return }

            let gen = cueGenerationLock.withLock { state -> UInt64 in
                state &+= 1
                return state
            }
            cancelIdlePause()

            switch driver.ensureRunning() {
            case .failed:
                pendingDelayedCue = nil
                engineReadyDeadline = nil
                return
            case .alreadyRunning:
                if let deadline = engineReadyDeadline, DispatchTime.now() < deadline {
                    scheduleDelayedPlay(kind: kind, generation: gen, deadline: deadline)
                    return
                }
                engineReadyDeadline = nil
                pendingDelayedCue = nil
                guard let format = driver.cueFormat,
                      let buffer = cachedBuffer(for: kind, format: format, volume: liveVol)
                else {
                    return
                }
                if let exception = driver.play(buffer: buffer) {
                    print("[AudioCuePlayer] Caught exception during play: \(exception.name.rawValue) — \(exception.reason ?? "unknown")")
                    bufferCache.removeAll()
                    _ = driver.tearDown(matchingID: nil)
                    engineReadyDeadline = nil
                    if driver.ensureRunning() == .justStarted {
                        markColdStartSettleWindow()
                        scheduleDelayedPlay(kind: kind, generation: gen, deadline: engineReadyDeadline ?? .now())
                    }
                } else {
                    scheduleIdlePause()
                }
            case .justStarted:
                // Let CoreAudio complete one IO cycle after starting instead of
                // dropping the cue that triggered the cold start.
                markColdStartSettleWindow()
                scheduleDelayedPlay(kind: kind, generation: gen, deadline: engineReadyDeadline ?? .now())
            }
        }
    }

    private func scheduleDelayedPlay(kind: CueKind, generation: UInt64, deadline: DispatchTime) {
        pendingDelayedCue = (kind: kind, generation: generation)
        Self.playbackQueue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            let isLatest = self.cueGenerationLock.withLock { $0 == generation }
            guard isLatest else {
                if self.pendingDelayedCue?.generation == generation {
                    self.pendingDelayedCue = nil
                }
                return
            }
            self.pendingDelayedCue = nil
            self.engineReadyDeadline = nil

            let current = self.configLock.withLock { $0 }
            let liveVol = min(max(current.volume, 0), 1)
            guard current.enabled, liveVol > 0.001 else { return }

            guard self.driver.isRunning,
                  let format = self.driver.cueFormat,
                  let buffer = self.cachedBuffer(for: kind, format: format, volume: liveVol)
            else {
                return
            }

            if let exception = self.driver.play(buffer: buffer) {
                print("[AudioCuePlayer] Caught exception during settle play: \(exception.name.rawValue) — \(exception.reason ?? "unknown")")
                self.bufferCache.removeAll()
                _ = self.driver.tearDown(matchingID: nil)
                self.engineReadyDeadline = nil
            } else {
                self.scheduleIdlePause()
            }
        }
    }
}

extension AudioCuePlayer.EngineDriver {
    func pauseIfIdle() {}
}

// MARK: - AVAudioEngine driver

private final class AVAudioCueEngineDriver: AudioCuePlayer.EngineDriver {
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var configObserver: NSObjectProtocol?
    private var activeEngineID: UUID?
    private(set) var cueFormat: AVAudioFormat?

    var onConfigurationChange: ((UUID?) -> Void)?

    var isRunning: Bool {
        engine?.isRunning ?? false
    }

    deinit {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        playerNode?.stop()
        engine?.stop()
    }

    func ensureRunning() -> AudioCuePlayer.EngineStartResult {
        if engine == nil || playerNode == nil || cueFormat == nil {
            let newEngine = AVAudioEngine()
            let newNode = AVAudioPlayerNode()
            let outputFormat = newEngine.outputNode.outputFormat(forBus: 0)
            let sampleRate = outputFormat.sampleRate > 0 ? outputFormat.sampleRate : 44_100

            guard let monoFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
            ) else {
                return .failed
            }

            let graphException = ObjCTryCatch {
                newEngine.attach(newNode)
                newEngine.connect(newNode, to: newEngine.mainMixerNode, format: monoFormat)
                newEngine.prepare()
            }
            if let graphException {
                print("[AudioCuePlayer] Caught exception preparing cue engine: \(graphException.name.rawValue) — \(graphException.reason ?? "unknown")")
                return .failed
            }

            let engineID = UUID()
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: newEngine,
                queue: nil
            ) { [weak self] _ in
                self?.onConfigurationChange?(engineID)
            }

            self.engine = newEngine
            self.playerNode = newNode
            self.activeEngineID = engineID
            self.cueFormat = monoFormat
        }

        guard let engine else {
            return .failed
        }

        if engine.isRunning {
            return .alreadyRunning
        }

        var startError: Error?
        let startException = ObjCTryCatch {
            do {
                try engine.start()
            } catch {
                startError = error
            }
        }
        if let startException {
            print("[AudioCuePlayer] Caught exception starting cue engine: \(startException.name.rawValue) — \(startException.reason ?? "unknown")")
            _ = tearDown(matchingID: nil)
            return .failed
        }
        if let startError {
            print("[AudioCuePlayer] Failed to start cue engine: \(startError.localizedDescription)")
            _ = tearDown(matchingID: nil)
            return .failed
        }

        return .justStarted
    }

    func play(buffer: AVAudioPCMBuffer) -> NSException? {
        guard let playerNode, let engine, engine.isRunning else {
            return NSException(
                name: .internalInconsistencyException,
                reason: "AudioCuePlayer engine not running",
                userInfo: nil
            )
        }

        return ObjCTryCatch {
            if playerNode.isPlaying {
                playerNode.stop()
            }
            playerNode.scheduleBuffer(buffer, at: nil, options: [.interrupts], completionHandler: nil)
            playerNode.play()
        }
    }

    func pauseIfIdle() {
        guard let engine, engine.isRunning else { return }
        playerNode?.stop()
        engine.pause()
    }

    @discardableResult
    func tearDown(matchingID: UUID?) -> Bool {
        if let matchingID, activeEngineID != matchingID {
            return false
        }
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        _ = ObjCTryCatch {
            playerNode?.stop()
            engine?.stop()
        }
        engine = nil
        playerNode = nil
        activeEngineID = nil
        cueFormat = nil
        return true
    }
}
