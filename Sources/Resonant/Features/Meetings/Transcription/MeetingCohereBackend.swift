import Defaults
import FluidAudio
import Foundation
import os

/// Transcription backend for Core ML / ANE Cohere Transcribe models (`03-2026`
/// and `2.0 Nano (ANE)` with 10 ms word timings). Shares loaded
/// `CoherePipeline.LoadedModels` across mic + system channels via
/// `MeetingSharedModelStore`.
@available(macOS 15, *)
final class MeetingCohereBackend: MeetingTranscriptionBackend, @unchecked Sendable {

    let variant: CohereTranscribeAdapter.Variant
    var displayName: String {
        variant == .transcribe2NanoANE ? "Cohere Transcribe 2 Nano (ANE)" : "Cohere Transcribe"
    }

    private static let log = Logger.resonant("MeetingCohereBackend")

    private let stateLock = NSLock()
    private let transcriptionLanguageProvider: @Sendable () -> String
    private let primedLanguagesProvider: @Sendable () -> [String]
    private var pipeline: CoherePipeline?
    private var models: CoherePipeline.LoadedModels?
    private var holding = false
    private var isTornDown = false
    private var prepareGeneration: UInt64 = 0
    private var loggedFallback = false

    init(
        variant: CohereTranscribeAdapter.Variant = .march2026,
        transcriptionLanguageProvider: @escaping @Sendable () -> String = { Defaults[.transcriptionLanguage] },
        primedLanguagesProvider: @escaping @Sendable () -> [String] = { Defaults[.primedLanguages] }
    ) {
        self.variant = variant
        self.transcriptionLanguageProvider = transcriptionLanguageProvider
        self.primedLanguagesProvider = primedLanguagesProvider
    }

    func prepare(onStatus: @Sendable (String) -> Void) async throws {
        let generation = stateLock.withLock { () -> UInt64 in
            prepareGeneration &+= 1
            isTornDown = false
            return prepareGeneration
        }
        onStatus("Loading \(displayName) model...")
        let acquired = try await MeetingSharedModelStore.shared.acquireCohere(variant: variant)
        let accepted = stateLock.withLock { () -> Bool in
            guard !Task.isCancelled, !isTornDown, prepareGeneration == generation else {
                return false
            }
            pipeline = acquired.0
            models = acquired.1
            holding = true
            return true
        }
        if !accepted {
            await MeetingSharedModelStore.shared.releaseCohere(variant: variant)
            throw CancellationError()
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
        let (pipeline, models) = stateLock.withLock { (self.pipeline, self.models) }
        guard let pipeline, let models else {
            throw MeetingTranscriptionBackendError.notPrepared
        }
        if variant == .transcribe2NanoANE {
            let prepared = try TranscriberAudioSupport.preparedInput(samples)
            let sampleRate = Double(DictationAudioAnalyzer.sampleRate)
            let leadingOffset = Double(prepared.leadingPaddingSampleCount) / sampleRate
            let rawDuration = Double(prepared.originalSampleCount) / sampleRate
            let primedLanguages = primedLanguagesProvider()
            let resolvedLanguage = CohereTranscribeAdapter.resolvedCoreMLLanguage(
                for: .transcribe2NanoANE,
                language: transcriptionLanguageProvider(),
                durationSeconds: rawDuration,
                primedLanguages: primedLanguages
            )
            let chunking = CohereTranscribeAdapter.resolvedCoreMLChunkingMode(
                resolvedLanguage: resolvedLanguage,
                primedLanguages: primedLanguages
            )
            let result = try await pipeline.transcribeLong(
                audio: prepared.preparedSamples,
                models: models,
                language: resolvedLanguage,
                transcriptMode: .verbatim,
                chunking: chunking,
                skipSilentWindows: true
            )
            let trimmedText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedText.isEmpty else { return [] }
            let words = Self.alignedWords(
                from: result.wordTimings,
                text: trimmedText,
                leadingOffset: leadingOffset,
                rawDuration: rawDuration
            )
            return [MeetingTranscriptionSegment(text: trimmedText, words: words)]
        }

        // VAD upstream caps segments well under Cohere's 35 s window — no chunking needed for 03-2026.
        let prepared = try TranscriberAudioSupport.preparedSamples(samples)
        let language = resolveLanguage(locale: locale)
        let result = try await pipeline.transcribe(audio: prepared, models: models, language: language)
        let trimmedText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return [] }
        return [MeetingTranscriptionSegment(text: trimmedText)]
    }

    func tearDown() async {
        let shouldRelease = stateLock.withLock { () -> Bool in
            prepareGeneration &+= 1
            isTornDown = true
            let wasHolding = holding
            holding = false
            pipeline = nil
            models = nil
            return wasHolding
        }
        guard shouldRelease else { return }
        await MeetingSharedModelStore.shared.releaseCohere(variant: variant)
    }

    static func alignedWords(
        from wordTimings: [WordTiming]?,
        text: String,
        leadingOffset: Double,
        rawDuration: Double
    ) -> [MeetingTranscribedWord] {
        guard let wordTimings, !wordTimings.isEmpty else { return [] }
        let shiftedWords: [MeetingTranscribedWord] = wordTimings.compactMap { timing in
            let trimmedWord = timing.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedWord.isEmpty else { return nil }
            let start = max(0, timing.startTime - leadingOffset)
            let end = min(rawDuration, timing.endTime - leadingOffset)
            guard end > 0, start <= rawDuration else { return nil }
            let clampedStart = min(rawDuration, start)
            return MeetingTranscribedWord(
                text: trimmedWord,
                startOffset: clampedStart,
                endOffset: max(clampedStart, end)
            )
        }
        return MeetingWordSpeakerAligner.alignWords(
            text: text,
            rawWords: shiftedWords,
            duration: rawDuration
        )
    }

    private func resolveLanguage(locale: Locale) -> CohereAsrConfig.Language {
        guard let code = locale.language.languageCode?.identifier.lowercased() else {
            return .english
        }
        if let match = CohereAsrConfig.Language(rawValue: code) {
            return match
        }
        if !loggedFallback {
            loggedFallback = true
            Self.log.info("Unsupported locale '\(code, privacy: .public)' for Cohere — falling back to English")
        }
        return .english
    }
}
