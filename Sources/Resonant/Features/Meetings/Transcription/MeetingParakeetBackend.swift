import FluidAudio
import Foundation

/// Transcription backend for Parakeet-TDT v3 (multilingual batch ASR).
/// Shares one cached `AsrModels` weight bundle across channels and dictation
/// via `MeetingSharedModelStore`, while giving each channel its own `AsrManager`.
/// @unchecked Sendable: asrManager is written once in prepare() before any transcribe() calls.
final class MeetingParakeetBackend: MeetingTranscriptionBackend, @unchecked Sendable {

    let variant: FluidAudioAdapter.Variant
    var displayName: String {
        switch variant {
        case .parakeetV3: return "Parakeet TDT v3"
        case .parakeetUltra: return "Parakeet Ultra"
        case .bark3Clean: return "Bark 3.0 Clean"
        }
    }
    private let store: MeetingSharedModelStore
    private var asrManager: AsrManager?
    private var cachedDecoderLayerCount = 2
    private var holding = false

    init(
        variant: FluidAudioAdapter.Variant = .parakeetV3,
        store: MeetingSharedModelStore = .shared
    ) {
        self.variant = variant
        self.store = store
    }

    func prepare(onStatus: @Sendable (String) -> Void) async throws {
        onStatus("Loading \(displayName) model...")
        let models: AsrModels
        if variant == .parakeetUltra {
            models = try await store.acquireParakeetUltraModels()
        } else {
            models = try await store.acquireParakeetModels()
        }
        do {
            let asr = AsrManager(config: .default)
            try await asr.loadModels(models)
            self.cachedDecoderLayerCount = await asr.decoderLayerCount
            self.asrManager = asr
            self.holding = true
        } catch {
            if variant == .parakeetUltra {
                await store.releaseParakeetUltraModels()
            } else {
                await store.releaseParakeetModels()
            }
            throw error
        }
    }

    func transcribe(_ samples: [Float], locale: Locale) async throws -> String {
        let segments = try await transcribeSegments(samples, locale: locale)
        return segments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func transcribeSegments(_ samples: [Float], locale: Locale) async throws -> [MeetingTranscriptionSegment] {
        guard !AppTerminationGate.isTerminating else {
            throw CancellationError()
        }
        guard let asrManager else {
            throw MeetingTranscriptionBackendError.notPrepared
        }
        let prepared = try TranscriberAudioSupport.preparedInput(samples)
        var decoderState = TdtDecoderState.make(decoderLayers: cachedDecoderLayerCount)
        let language = FluidAudioLanguageHint.map(locale.language.languageCode?.identifier)
        let result = try await asrManager.transcribe(
            prepared.preparedSamples,
            decoderState: &decoderState,
            language: language
        )
        TranscriptionSpacingDebug.logSuspiciousSampleIfNeeded(result, source: "meeting")

        let trimmedText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return [] }

        let sampleRate = Double(DictationAudioAnalyzer.sampleRate)
        let leadingOffset = Double(prepared.leadingPaddingSampleCount) / sampleRate
        let rawDuration = Double(prepared.originalSampleCount) / sampleRate

        var words: [MeetingTranscribedWord] = []
        if let tokenTimings = result.tokenTimings, !tokenTimings.isEmpty {
            let builtWords = buildWordTimings(from: tokenTimings)
            let shiftedWords: [MeetingTranscribedWord] = builtWords.compactMap { timing in
                let start = max(0, timing.startTime - leadingOffset)
                let end = min(rawDuration, timing.endTime - leadingOffset)
                guard end > 0, start <= rawDuration else { return nil }
                return MeetingTranscribedWord(
                    text: timing.word,
                    startOffset: min(rawDuration, start),
                    endOffset: max(min(rawDuration, start), end)
                )
            }
            words = MeetingWordSpeakerAligner.alignWords(
                text: trimmedText,
                rawWords: shiftedWords,
                duration: rawDuration
            )
        }

        return [MeetingTranscriptionSegment(text: trimmedText, words: words)]
    }

    func tearDown() async {
        guard holding else { return }
        holding = false
        asrManager = nil
        if variant == .parakeetUltra {
            await store.releaseParakeetUltraModels()
        } else {
            await store.releaseParakeetModels()
        }
    }
}
