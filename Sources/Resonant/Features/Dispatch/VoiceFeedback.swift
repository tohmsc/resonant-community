import AppKit
import AVFoundation
import FluidAudio
import Foundation
import os

/// Local text-to-speech feedback using Paradee-8M v1.3 (distilled Kokoro TTS, ~12 MB int8).
@MainActor
final class VoiceFeedback {

    private static let log = Logger.resonant("VoiceFeedback")

    private var ttsManager: ParadeeManager?
    private var audioPlayer: AVAudioPlayer?
    private var onSpeechFinished: (() -> Void)?
    private var currentSynthesisTask: Task<Void, Never>?
    private(set) var isSpeaking = false

    private let voice: ParadeeVoice = .afHeart
    var volume: Float = 0.8
    var enabled = true

    /// Initialize the Paradee-8M v1.3 TTS engine. Call once during app setup.
    func initialize() async {
        do {
            let manager = ParadeeManager(version: .v13, variant: .int8)
            try await manager.initialize(voices: Set([voice]))
            ttsManager = manager
            Self.log.info("Paradee-8M v1.3 TTS initialized")
        } catch {
            Self.log.error("Paradee-8M v1.3 TTS init failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Speak the given text. Calls `onFinished` when playback completes.
    func speak(_ text: String, onFinished: (() -> Void)? = nil) {
        guard enabled, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            onFinished?()
            return
        }

        // Cancel any in-flight synthesis/playback before starting new speech.
        // Clear the old callback first so the cancellation cleanup doesn't
        // fire the NEW callback (the race Devin Review caught).
        let previousCallback = onSpeechFinished
        onSpeechFinished = nil
        stopInternal(fireCallback: false)
        previousCallback?()

        onSpeechFinished = onFinished
        isSpeaking = true

        currentSynthesisTask = Task { [weak self] in
            guard let self else { return }
            do {
                guard let manager = self.ttsManager else {
                    Self.log.warning("Paradee-8M TTS not initialized, skipping speech")
                    self.finishSpeaking(completedPlayback: false)
                    return
                }

                let samples = try await manager.synthesize(text: text, voice: self.voice)
                guard !Task.isCancelled else {
                    self.finishSpeaking(completedPlayback: false)
                    return
                }

                let audioData = Self.encodeWAV(samples: samples, sampleRate: manager.sampleRate)
                let player = try AVAudioPlayer(data: audioData)
                player.volume = self.volume
                self.audioPlayer = player
                guard player.play() else {
                    self.finishSpeaking(completedPlayback: false)
                    return
                }

                // Poll until playback finishes (AVAudioPlayer has no async API).
                while player.isPlaying && !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(100))
                }

                self.finishSpeaking(completedPlayback: !Task.isCancelled)
            } catch {
                if !Task.isCancelled {
                    Self.log.error("TTS synthesis failed: \(error.localizedDescription, privacy: .public)")
                }
                self.finishSpeaking(completedPlayback: false)
            }
        }
    }

    /// Encodes mono Float32 PCM samples (`[-1, 1]`) into a 16-bit PCM WAV buffer
    /// suitable for `AVAudioPlayer(data:)`.
    nonisolated static func encodeWAV(samples: [Float], sampleRate: Int) -> Data {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(samples.count * MemoryLayout<Int16>.size)
        let riffSize = UInt32(36) + dataSize

        var data = Data(capacity: 44 + Int(dataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(riffSize)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(channels)
        appendLE(UInt32(sampleRate))
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(dataSize)

        for sample in samples {
            let finite = sample.isFinite ? sample : 0
            let clamped = max(-1.0 as Float, min(1.0 as Float, finite))
            let scaled = Int16((clamped * Float(Int16.max)).rounded())
            appendLE(scaled)
        }
        return data
    }

    func stop() {
        stopInternal(fireCallback: true)
    }

    private func stopInternal(fireCallback: Bool) {
        currentSynthesisTask?.cancel()
        currentSynthesisTask = nil
        audioPlayer?.stop()
        audioPlayer = nil
        isSpeaking = false
        if fireCallback {
            let callback = onSpeechFinished
            onSpeechFinished = nil
            callback?()
        }
    }

    private func finishSpeaking(completedPlayback: Bool) {
        isSpeaking = false
        audioPlayer = nil
        currentSynthesisTask = nil
        let callback = onSpeechFinished
        onSpeechFinished = nil
        if completedPlayback {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        callback?()
    }
}
