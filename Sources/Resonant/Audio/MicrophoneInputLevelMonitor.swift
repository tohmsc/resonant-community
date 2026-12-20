@preconcurrency import AVFoundation
import Accelerate
import CoreMedia
import Foundation
import ObjCExceptionCatcher
import Observation

/// Lightweight live input meter for Settings -> Microphone.
/// Serializes AVCaptureDeviceInput lifecycle on `AudioCaptureHardwareCoordinator.lifecycleQueue`
/// so it never races `AudioRecorder` or meeting capture on the shared AVCaptureDevice.
@MainActor
@Observable
final class MicrophoneInputLevelMonitor {
    enum Status: Equatable {
        case idle
        case permissionRequired
        case pickingUpAudio
        case noSignal
        case unavailable

        var rawValue: String {
            switch self {
            case .idle: return "idle"
            case .permissionRequired: return "permissionRequired"
            case .pickingUpAudio: return "pickingUpAudio"
            case .noSignal: return "noSignal"
            case .unavailable: return "unavailable"
            }
        }
    }

    private(set) var level: Float = 0
    private(set) var status: Status = .idle

    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var onCaptureActivityChange: (@MainActor @Sendable (Bool) -> Void)?
    @ObservationIgnored nonisolated(unsafe) private var sessionQueueOnly: AVCaptureSession?
    @ObservationIgnored nonisolated(unsafe) private var inputQueueOnly: AVCaptureDeviceInput?
    @ObservationIgnored nonisolated(unsafe) private var delegateQueueOnly: SampleDelegate?
    @ObservationIgnored private let sampleState = SampleState()

    static let audibleThreshold: Float = 0.035
    static let silenceTimeoutSeconds: TimeInterval = 2.0
    static let audibleGraceSeconds: TimeInterval = 3.0

    static func resolvedStatus(
        normalizedLevel: Float,
        now: TimeInterval,
        startedAt: TimeInterval,
        lastAudibleUptime: TimeInterval?,
        lastNonZeroUptime: TimeInterval?
    ) -> Status {
        if normalizedLevel >= audibleThreshold {
            return .pickingUpAudio
        }
        if let lastAudibleUptime, now - lastAudibleUptime < audibleGraceSeconds {
            return .pickingUpAudio
        }
        let silenceOrigin = lastNonZeroUptime ?? startedAt
        if now - silenceOrigin >= silenceTimeoutSeconds {
            return .noSignal
        }
        return .idle
    }

    func run(
        deviceUID: String?,
        onCaptureActivityChange: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) async {
        self.onCaptureActivityChange = onCaptureActivityChange
        stop()
        guard let deviceUID else { return }
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            status = .permissionRequired
            return
        }

        generation &+= 1
        let currentGeneration = generation
        let state = sampleState
        state.reset()
        level = 0
        status = .idle
        // Claim local capture ownership before opening hardware so CoreAudio's
        // runningSomewhere signal cannot trigger meeting auto-start.
        onCaptureActivityChange?(true)

        let started: Bool = await withCheckedContinuation { continuation in
            AudioCaptureHardwareCoordinator.lifecycleQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: false)
                    return
                }
                self.teardownOnLifecycleQueue()
                guard let device = AudioInputDeviceManager.resolveCaptureDevice(uid: deviceUID) else {
                    continuation.resume(returning: false)
                    return
                }
                var input: AVCaptureDeviceInput?
                let exception = ObjCTryCatch {
                    input = try? AVCaptureDeviceInput(device: device)
                }
                guard exception == nil, let input else {
                    continuation.resume(returning: false)
                    return
                }
                let session = AVCaptureSession()
                let output = AVCaptureAudioDataOutput()
                let settingsException = ObjCTryCatch {
                    output.audioSettings = [
                        AVFormatIDKey: Int(kAudioFormatLinearPCM),
                        AVSampleRateKey: 16_000.0,
                        AVNumberOfChannelsKey: 1,
                        AVLinearPCMBitDepthKey: 16,
                        AVLinearPCMIsFloatKey: false,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false,
                    ]
                }
                guard settingsException == nil else {
                    continuation.resume(returning: false)
                    return
                }
                let delegate = SampleDelegate(state: state)
                let sampleQueue = DispatchQueue(label: "com.resonance.resonant.settings-mic-meter", qos: .utility)
                output.setSampleBufferDelegate(delegate, queue: sampleQueue)

                session.beginConfiguration()
                guard session.canAddInput(input), session.canAddOutput(output) else {
                    session.commitConfiguration()
                    continuation.resume(returning: false)
                    return
                }
                session.addInput(input)
                session.addOutput(output)
                session.commitConfiguration()
                session.startRunning()
                guard session.isRunning else {
                    continuation.resume(returning: false)
                    return
                }

                self.sessionQueueOnly = session
                self.inputQueueOnly = input
                self.delegateQueueOnly = delegate
                continuation.resume(returning: true)
            }
        }

        // Only the active generation may tear down; a replacement run already
        // queued teardown of our session and owns the monitor now.
        guard generation == currentGeneration else { return }
        guard !Task.isCancelled else {
            stop()
            return
        }
        guard started else {
            stop(preservingStatus: .unavailable)
            return
        }

        let startedAt = ProcessInfo.processInfo.systemUptime
        var lastAudibleUptime: TimeInterval?

        var lastPublishedLevel: Float = -1
        var lastPublishedStatus: Status?
        while !Task.isCancelled, generation == currentGeneration {
            let snapshot = state.consumeSnapshot()
            let normalized = AudioRecorder.normalizedAudioPower(snapshot.averagePowerDb)
            if lastPublishedLevel < 0 || (normalized == 0 && level != 0) || abs(normalized - level) >= 0.004 {
                level = normalized
                lastPublishedLevel = normalized
            }
            let now = ProcessInfo.processInfo.systemUptime
            if normalized >= Self.audibleThreshold {
                lastAudibleUptime = now
            }
            let resolved = Self.resolvedStatus(
                normalizedLevel: normalized,
                now: now,
                startedAt: startedAt,
                lastAudibleUptime: lastAudibleUptime,
                lastNonZeroUptime: snapshot.lastNonZeroUptime
            )
            if resolved != lastPublishedStatus {
                status = resolved
                lastPublishedStatus = resolved
            }
            try? await Task.sleep(for: .milliseconds(100))
        }

        if generation == currentGeneration {
            stop()
        }
    }

    func stop(preservingStatus finalStatus: Status = .idle) {
        generation &+= 1
        let stopGeneration = generation
        level = 0
        status = finalStatus
        let notify = onCaptureActivityChange
        AudioCaptureHardwareCoordinator.lifecycleQueue.async { [weak self] in
            self?.teardownOnLifecycleQueue()
            // Release meeting-automation suppression only after the capture
            // session has actually stopped on the hardware lifecycle queue.
            Task { @MainActor [weak self] in
                guard let self, self.generation == stopGeneration else { return }
                notify?(false)
            }
        }
    }

    deinit {
        let session = sessionQueueOnly
        let input = inputQueueOnly
        let delegate = delegateQueueOnly
        let notify = onCaptureActivityChange
        guard session != nil || input != nil || delegate != nil || notify != nil else { return }
        AudioCaptureHardwareCoordinator.lifecycleQueue.async {
            if let session, session.isRunning {
                session.stopRunning()
            }
            withExtendedLifetime((session, input, delegate)) {}
            Task { @MainActor in
                notify?(false)
            }
        }
    }

    nonisolated private func teardownOnLifecycleQueue() {
        if let session = sessionQueueOnly, session.isRunning {
            session.stopRunning()
        }
        sessionQueueOnly = nil
        inputQueueOnly = nil
        delegateQueueOnly = nil
    }

    private final class SampleState: @unchecked Sendable {
        struct Snapshot {
            let averagePowerDb: Float
            let lastNonZeroUptime: TimeInterval?
        }

        private let lock = NSLock()
        private var squaredSum: Double = 0
        private var sampleCount = 0
        private var lastNonZeroUptime: TimeInterval?

        func reset() {
            lock.withLock {
                squaredSum = 0
                sampleCount = 0
                lastNonZeroUptime = nil
            }
        }

        func append(_ samples: UnsafeBufferPointer<Int16>, arrivalUptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            guard !samples.isEmpty else { return }
            var intSumSq: Int64 = 0
            for sample in samples {
                let s = Int64(sample)
                intSumSq &+= s * s
            }
            let normalizedSq = Double(intSumSq) / (32_768.0 * 32_768.0)
            lock.withLock {
                squaredSum += normalizedSq
                sampleCount += samples.count
                if normalizedSq > 0 { lastNonZeroUptime = arrivalUptime }
            }
        }

        func consumeSnapshot() -> Snapshot {
            lock.withLock {
                defer {
                    squaredSum = 0
                    sampleCount = 0
                }
                let db: Float
                if sampleCount > 0, squaredSum > 0 {
                    db = max(-160, Float(10 * log10(squaredSum / Double(sampleCount))))
                } else {
                    db = -160
                }
                return Snapshot(averagePowerDb: db, lastNonZeroUptime: lastNonZeroUptime)
            }
        }
    }

    private final class SampleDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
        let state: SampleState
        init(state: SampleState) { self.state = state }

        func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
            guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
            var lengthAtOffset = 0
            var totalLength = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(
                block,
                atOffset: 0,
                lengthAtOffsetOut: &lengthAtOffset,
                totalLengthOut: &totalLength,
                dataPointerOut: &dataPointer
            ) == kCMBlockBufferNoErr, totalLength >= MemoryLayout<Int16>.size else { return }
            let count = totalLength / MemoryLayout<Int16>.size
            if let dataPointer, lengthAtOffset >= totalLength {
                dataPointer.withMemoryRebound(to: Int16.self, capacity: count) { ptr in
                    state.append(UnsafeBufferPointer(start: ptr, count: count))
                }
            } else {
                var samples = [Int16](repeating: 0, count: count)
                let copyStatus = samples.withUnsafeMutableBytes { raw in
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Int16>.size, destination: raw.baseAddress!)
                }
                guard copyStatus == kCMBlockBufferNoErr else { return }
                samples.withUnsafeBufferPointer { state.append($0) }
            }
        }
    }
}
