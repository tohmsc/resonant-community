import AVFoundation
import Foundation
import Speech

public enum OnDeviceDictationError: LocalizedError, Sendable {
    case microphonePermissionDenied
    case speechPermissionDenied
    case recognizerUnavailable
    case onDeviceRecognitionUnsupported
    case audioInputUnavailable

    public var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "Microphone permission is required for voice typing."
        case .speechPermissionDenied:
            return "Speech Recognition permission is required for offline dictation."
        case .recognizerUnavailable:
            return "On-device speech recognizer is currently unavailable."
        case .onDeviceRecognitionUnsupported:
            return "On-device offline speech recognition is not supported for this locale on this device."
        case .audioInputUnavailable:
            return "No microphone input is available."
        }
    }
}

/// Pluggable on-device offline dictation engine protocol.
/// Provides a clean seam for Apple Speech (`SFSpeechRecognizer` / iOS 26 `SpeechAnalyzer`)
/// and future local `FluidAudio` Parakeet backends on 8 GB+ iPhones.
@MainActor
protocol MobileDictationEngine: AnyObject {
    var engineName: String { get }
    var isOnDeviceAvailable: Bool { get }
    func requestPermissions() async -> Bool
    func startStreaming(
        locale: Locale,
        onPartial: @escaping @MainActor (String) -> Void,
        onLevel: @escaping @MainActor (Float) -> Void
    ) async throws
    func stopAndFinalize() async throws -> String
    func cancel() async
}

/// User-selectable on-device speech model for `ResonantMobile`.
enum MobileDictationEnginePreference: String, CaseIterable, Sendable {
    case cohere2Nano
    case appleSpeech

    var title: String {
        switch self {
        case .cohere2Nano: "Cohere Transcribe 2 Nano"
        case .appleSpeech: "Apple On-Device Speech"
        }
    }

    var subtitle: String {
        switch self {
        case .cohere2Nano: "14 languages · auto-detect · ~530 MB"
        case .appleSpeech: "Built into iOS · 0 MB"
        }
    }
}

/// Factory selecting the best documented on-device speech backend for the host iOS version.
enum MobileDictationEngineFactory {
    @MainActor
    static func makeDefault(locale: Locale = .current) -> any MobileDictationEngine {
        make(preference: .appleSpeech, locale: locale, modelStore: nil)
    }

    @MainActor
    static func make(
        preference: MobileDictationEnginePreference,
        locale: Locale = .current,
        modelStore: CohereTranscribe2NanoModelStore?
    ) -> any MobileDictationEngine {
        if preference == .cohere2Nano,
           let modelStore,
           modelStore.isDownloaded
        {
            return CohereTranscribe2NanoMobileEngine(modelStore: modelStore)
        }
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return AppleSpeechDictationEngine(
                locale: locale,
                preferredLabel: "On-Device Speech (iOS 26)"
            )
        }
        #endif
        return AppleSpeechDictationEngine(locale: locale, preferredLabel: "On-Device Speech")
    }
}

/// Documented 100% offline dictation engine backed by `SFSpeechRecognizer` with
/// `requiresOnDeviceRecognition = true` and `AVAudioEngine` live RMS metering.
@MainActor
final class AppleSpeechDictationEngine: MobileDictationEngine {
    let engineName: String

    private var recognizer: SFSpeechRecognizer?
    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var activeSessionID: UUID = UUID()
    private var latestTranscript: String = ""
    private var finalizeContinuation: CheckedContinuation<String, Error>?
    private var finalizeTimeoutTask: Task<Void, Never>?
    private var isCapturing = false

    init(locale: Locale = .current, preferredLabel: String = "On-Device Speech") {
        self.engineName = preferredLabel
        self.recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    }

    var isOnDeviceAvailable: Bool {
        guard let recognizer else { return false }
        return recognizer.isAvailable && recognizer.supportsOnDeviceRecognition
    }

    func requestPermissions() async -> Bool {
        let micGranted: Bool = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
        guard micGranted else { return false }

        let speechStatus: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        return speechStatus == .authorized
    }

    func startStreaming(
        locale: Locale = .current,
        onPartial: @escaping @MainActor (String) -> Void,
        onLevel: @escaping @MainActor (Float) -> Void
    ) async throws {
        await cancel()

        let speechAuth = SFSpeechRecognizer.authorizationStatus()
        guard speechAuth == .authorized else {
            throw OnDeviceDictationError.speechPermissionDenied
        }

        let activeRecognizer = SFSpeechRecognizer(locale: locale)
            ?? recognizer
            ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        guard let activeRecognizer, activeRecognizer.isAvailable else {
            throw OnDeviceDictationError.recognizerUnavailable
        }
        guard activeRecognizer.supportsOnDeviceRecognition else {
            throw OnDeviceDictationError.onDeviceRecognitionUnsupported
        }
        self.recognizer = activeRecognizer

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = true
        let sessionID = UUID()
        self.activeSessionID = sessionID
        self.recognitionRequest = request
        self.latestTranscript = ""

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw OnDeviceDictationError.audioInputUnavailable
        }

        final class MeterThrottleBox: @unchecked Sendable {
            private let lock = NSLock()
            private var lastEmittedAt: CFAbsoluteTime = 0
            private let minInterval: CFAbsoluteTime = 0.10 // ~10 Hz max

            func shouldEmit(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
                lock.withLock {
                    guard now - lastEmittedAt >= minInterval else { return false }
                    lastEmittedAt = now
                    return true
                }
            }
        }
        let meterThrottle = MeterThrottleBox()

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak request] buffer, _ in
            request?.append(buffer)
            guard meterThrottle.shouldEmit() else { return }
            let level = Self.computeNormalizedLevel(from: buffer)
            Task { @MainActor in
                onLevel(level)
            }
        }

        audioEngine.prepare()
        try audioEngine.start()
        isCapturing = true

        recognitionTask = activeRecognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionID == sessionID else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    self.latestTranscript = text
                    onPartial(text)
                    if result.isFinal {
                        self.finishPendingContinuation(forSessionID: sessionID, with: .success(text))
                    }
                } else if let error {
                    let fallback = self.latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !fallback.isEmpty {
                        self.finishPendingContinuation(forSessionID: sessionID, with: .success(fallback))
                    } else {
                        self.finishPendingContinuation(forSessionID: sessionID, with: .failure(error))
                    }
                }
            }
        }
    }

    func stopAndFinalize() async throws -> String {
        guard isCapturing else {
            return latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let sessionID = activeSessionID
        isCapturing = false
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        recognitionRequest?.endAudio()

        let finalText: String = try await withCheckedThrowingContinuation { continuation in
            self.finalizeContinuation = continuation
            self.finalizeTimeoutTask?.cancel()
            self.finalizeTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(2500))
                guard !Task.isCancelled, let self, self.activeSessionID == sessionID else { return }
                let fallback = self.latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                self.finishPendingContinuation(forSessionID: sessionID, with: .success(fallback))
            }
        }

        cleanupRecognitionObjects()
        return finalText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func cancel() async {
        let cancelledID = activeSessionID
        activeSessionID = UUID()
        isCapturing = false
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = nil
        audioEngine.inputNode.removeTap(onBus: 0)
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        finishPendingContinuation(forSessionID: cancelledID, with: .success(""), force: true)
        cleanupRecognitionObjects()
        latestTranscript = ""
    }

    private func cleanupRecognitionObjects() {
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = nil
        recognitionTask = nil
        recognitionRequest = nil
    }

    private func finishPendingContinuation(
        forSessionID sessionID: UUID,
        with result: Result<String, Error>,
        force: Bool = false
    ) {
        guard force || activeSessionID == sessionID else { return }
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = nil
        guard let continuation = finalizeContinuation else { return }
        finalizeContinuation = nil
        continuation.resume(with: result)
    }

    private nonisolated static func computeNormalizedLevel(from buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }
        var sumSquares: Float = 0
        for i in 0..<frameLength {
            let sample = channelData[i]
            sumSquares += sample * sample
        }
        let rms = sqrt(sumSquares / Float(frameLength))
        let db = 20 * log10(max(rms, 0.000_01))
        let clamped = max(-50.0, min(0.0, db))
        return (clamped + 50.0) / 50.0
    }
}
