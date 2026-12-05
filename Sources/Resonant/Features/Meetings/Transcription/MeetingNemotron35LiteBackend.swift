import FluidAudio
import Foundation
import os

/// Ultra-fast English meeting transcription backend backed by NVIDIA Nemotron 3.5
/// Transcribe Lite (ASR encoder + CTC timestamp head on GPU/ANE).
/// Shares one loaded `NemotronTranscribeLiteManager` across mic + system channels
/// via `MeetingSharedModelStore`.
@available(macOS 15, *)
final class MeetingNemotron35LiteBackend: MeetingTranscriptionBackend, @unchecked Sendable {

    let displayName = "Nemotron 3.5 Transcribe Lite"

    private static let log = Logger.resonant("MeetingNemotron35LiteBackend")

    private var manager: NemotronTranscribeLiteManager?
    private var holding = false

    func prepare(onStatus: @Sendable (String) -> Void) async throws {
        onStatus("Loading Nemotron 3.5 Lite model...")
        manager = try await MeetingSharedModelStore.shared.acquireNemotron35Lite()
        holding = true
    }

    func transcribe(_ samples: [Float], locale: Locale) async throws -> String {
        let segments = try await transcribeSegments(samples, locale: locale)
        return segments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func transcribeSegments(_ samples: [Float], locale: Locale) async throws -> [MeetingTranscriptionSegment] {
        guard !AppTerminationGate.isTerminating else {
            throw CancellationError()
        }
        guard let manager else {
            throw MeetingTranscriptionBackendError.notPrepared
        }
        let prepared = try TranscriberAudioSupport.preparedInput(samples)
        let result = try await manager.transcribe(audio: prepared.preparedSamples)
        let trimmedText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return [] }

        let sampleRate = Double(DictationAudioAnalyzer.sampleRate)
        let leadingOffset = Double(prepared.leadingPaddingSampleCount) / sampleRate
        let rawDuration = Double(prepared.originalSampleCount) / sampleRate

        var rawWords: [MeetingTranscribedWord] = []
        rawWords.reserveCapacity(result.words.count)
        for index in result.words.indices {
            let word = result.words[index]
            let shiftedStart = max(0, min(rawDuration, word.start - leadingOffset))
            let rawEnd: Double
            if index + 1 < result.words.count {
                let nextStart = max(shiftedStart, min(rawDuration, result.words[index + 1].start - leadingOffset))
                rawEnd = min(nextStart, shiftedStart + 0.8)
            } else {
                rawEnd = min(rawDuration, shiftedStart + 0.5)
            }
            rawWords.append(MeetingTranscribedWord(
                text: word.text,
                startOffset: shiftedStart,
                endOffset: max(shiftedStart, rawEnd)
            ))
        }

        let alignedWords = MeetingWordSpeakerAligner.alignWords(
            text: trimmedText,
            rawWords: rawWords,
            duration: rawDuration
        )
        return [MeetingTranscriptionSegment(text: trimmedText, words: alignedWords)]
    }

    func tearDown() async {
        guard holding else { return }
        holding = false
        manager = nil
        await MeetingSharedModelStore.shared.releaseNemotron35Lite()
    }
}
