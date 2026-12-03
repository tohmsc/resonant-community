import AVFoundation
import Foundation
import Observation

/// Background-capable Room Mode AAC `.m4a` recorder with real-time level metering
/// and graceful phone-call / audio-session interruption handling.
@MainActor
@Observable
final class MobileAudioRecorder: NSObject {
    struct CompletedRecording: Sendable {
        let fileURL: URL
        let startedAt: Date
        let endedAt: Date
        let durationSeconds: TimeInterval
    }

    private(set) var isRecording: Bool = false
    private(set) var isPaused: Bool = false
    private(set) var elapsedSeconds: TimeInterval = 0
    private(set) var currentLevel: Float = 0
    private(set) var levelHistory: [Float] = Array(repeating: 0.05, count: 48)
    private(set) var statusMessage: String?
    private(set) var errorMessage: String?

    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var activeFileURL: URL?
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var meterTimer: Timer?
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?

    override init() {
        super.init()
        observeInterruptions()
    }

    deinit {
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    func startRecording() async -> Bool {
        errorMessage = nil
        statusMessage = nil

        let granted = await requestMicrophonePermission()
        guard granted else {
            errorMessage = "Microphone permission is required to record meetings."
            return false
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers]
            )
            try session.setActive(true)

            let recordingsDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ResonantRecordings", isDirectory: true)
            try FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
            let fileURL = recordingsDir.appendingPathComponent("\(UUID().uuidString).m4a")

            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44_100.0,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]

            let audioRecorder = try AVAudioRecorder(url: fileURL, settings: settings)
            audioRecorder.isMeteringEnabled = true
            guard audioRecorder.prepareToRecord(), audioRecorder.record() else {
                errorMessage = "Could not start audio recorder."
                return false
            }

            self.recorder = audioRecorder
            self.activeFileURL = fileURL
            self.startedAt = Date()
            self.isRecording = true
            self.isPaused = false
            self.elapsedSeconds = 0
            self.currentLevel = 0
            self.levelHistory = Array(repeating: 0.05, count: 48)
            startMeterTimer()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func pause() {
        guard isRecording, !isPaused, let recorder else { return }
        recorder.pause()
        isPaused = true
        currentLevel = 0
        statusMessage = "Paused"
    }

    func resume() {
        guard isRecording, isPaused, let recorder else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            errorMessage = error.localizedDescription
        }
        if recorder.record() {
            isPaused = false
            statusMessage = nil
        }
    }

    func stopRecording() -> CompletedRecording? {
        stopMeterTimer()
        guard let recorder, let fileURL = activeFileURL else {
            resetState()
            return nil
        }

        let duration = max(elapsedSeconds, recorder.currentTime)
        let start = startedAt ?? Date().addingTimeInterval(-duration)
        let end = Date()
        recorder.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        resetState()
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        return CompletedRecording(
            fileURL: fileURL,
            startedAt: start,
            endedAt: end,
            durationSeconds: duration
        )
    }

    func cancelRecording() {
        stopMeterTimer()
        recorder?.stop()
        if let fileURL = activeFileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        resetState()
    }

    // MARK: - Private Helpers

    private func resetState() {
        recorder = nil
        activeFileURL = nil
        startedAt = nil
        isRecording = false
        isPaused = false
        elapsedSeconds = 0
        currentLevel = 0
        statusMessage = nil
    }

    private func startMeterTimer() {
        stopMeterTimer()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sampleMeters()
            }
        }
    }

    private func stopMeterTimer() {
        meterTimer?.invalidate()
        meterTimer = nil
    }

    private func sampleMeters() {
        guard let recorder, isRecording else { return }
        elapsedSeconds = recorder.currentTime
        if isPaused {
            currentLevel = 0
            return
        }
        recorder.updateMeters()
        let power = recorder.averagePower(forChannel: 0) // -160 dB to 0 dB
        let clamped = max(-55.0, min(0.0, power))
        let normalized = (clamped + 55.0) / 55.0
        currentLevel = normalized
        levelHistory.removeFirst()
        levelHistory.append(max(0.05, normalized))
    }

    private func observeInterruptions() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
                return
            }
            let optionsRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            Task { @MainActor [weak self] in
                self?.handleInterruption(type: type, options: options)
            }
        }
    }

    private func handleInterruption(
        type: AVAudioSession.InterruptionType,
        options: AVAudioSession.InterruptionOptions
    ) {
        guard isRecording else { return }
        switch type {
        case .began:
            recorder?.pause()
            isPaused = true
            currentLevel = 0
            statusMessage = "Paused for interruption (audio preserved)"
        case .ended:
            if options.contains(.shouldResume) {
                resume()
            } else {
                statusMessage = "Paused after interruption — tap Resume to continue"
            }
        @unknown default:
            break
        }
    }
}
