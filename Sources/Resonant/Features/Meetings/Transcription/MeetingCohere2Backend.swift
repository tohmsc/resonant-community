import Defaults
import Foundation
import os

/// Meeting transcription backend for Cohere Transcribe 2 (`2.0 Nano` and `2.0`).
/// Shares one loaded `CohereTranscribe2Handle` across mic + system channels via
/// `MeetingSharedModelStore`, delivering aligned word timings across 14 languages.
final class MeetingCohere2Backend: MeetingTranscriptionBackend, @unchecked Sendable {

    let variant: CohereTranscribe2Adapter.Variant
    var displayName: String { variant.meetingDisplayName }

    private static let log = Logger.resonant("MeetingCohere2Backend")

    private let store: MeetingSharedModelStore
    private let transcriptionLanguageProvider: @Sendable () -> String
    private let primedLanguagesProvider: @Sendable () -> [String]
    private let stateLock = NSLock()
    private var handle: CohereTranscribe2Handle?
    private var holding = false
    private var isTornDown = false
    private var prepareGeneration: UInt64 = 0
    private var lastDetectedLanguage: String?

    init(
        variant: CohereTranscribe2Adapter.Variant,
        store: MeetingSharedModelStore = .shared,
        transcriptionLanguageProvider: @escaping @Sendable () -> String = { Defaults[.transcriptionLanguage] },
        primedLanguagesProvider: @escaping @Sendable () -> [String] = { Defaults[.primedLanguages] }
    ) {
        self.variant = variant
        self.store = store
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
        let acquired = try await store.acquireCohere2(variant: variant)
        let accepted = stateLock.withLock { () -> Bool in
            guard !Task.isCancelled, !isTornDown, prepareGeneration == generation, acquired.isUsable else {
                return false
            }
            handle = acquired
            holding = true
            lastDetectedLanguage = nil
            return true
        }
        if !accepted {
            await store.releaseCohere2(variant: variant)
            let cancelledOrTornDown = Task.isCancelled || stateLock.withLock { isTornDown || prepareGeneration != generation }
            if cancelledOrTornDown {
                throw CancellationError()
            }
            throw MeetingTranscriptionBackendError.notPrepared
        }
    }

    func transcribe(_ samples: [Float], locale: Locale) async throws -> String {
        let segments = try await transcribeSegments(samples, locale: locale)
        return segments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func transcribeSegments(_ samples: [Float], locale _: Locale) async throws -> [MeetingTranscriptionSegment] {
        guard !AppTerminationGate.isTerminating else {
            throw CancellationError()
        }
        let (handle, priorDetected) = stateLock.withLock { (self.handle, self.lastDetectedLanguage) }
        guard let handle else {
            throw MeetingTranscriptionBackendError.notPrepared
        }
        guard handle.isUsable else {
            await tearDown()
            throw MeetingTranscriptionBackendError.notPrepared
        }

        let prepared = try TranscriberAudioSupport.preparedInput(samples)
        let sampleRate = Double(DictationAudioAnalyzer.sampleRate)
        let leadingOffset = Double(prepared.leadingPaddingSampleCount) / sampleRate
        let rawDuration = Double(prepared.originalSampleCount) / sampleRate

        let hint = Self.resolveMeetingLanguageHint(
            configuredLanguage: transcriptionLanguageProvider(),
            durationSeconds: rawDuration,
            lastDetectedLanguage: priorDetected,
            primedLanguages: primedLanguagesProvider()
        )

        let result: CohereTranscribe2Handle.Result
        do {
            result = try await handle.transcribe(
                samples: prepared.preparedSamples,
                languageHint: hint,
                style: .verbatim
            )
        } catch {
            if !handle.isUsable {
                await tearDown()
            }
            throw error
        }

        if let detected = CohereTranscribe2Adapter.normalizedBaseLanguageCode(result.detectedLanguage),
           CohereTranscribe2Adapter.supportedLanguages.contains(detected)
        {
            stateLock.withLock {
                lastDetectedLanguage = detected
            }
        }

        let trimmedText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return [] }

        let shiftedWords: [MeetingTranscribedWord] = result.words.compactMap { word in
            let trimmedWord = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedWord.isEmpty else { return nil }
            let start = max(0, word.startTime - leadingOffset)
            let end = min(rawDuration, word.endTime - leadingOffset)
            guard end > 0, start <= rawDuration else { return nil }
            let clampedStart = min(rawDuration, start)
            return MeetingTranscribedWord(
                text: trimmedWord,
                startOffset: clampedStart,
                endOffset: max(clampedStart, end)
            )
        }

        let alignedWords = MeetingWordSpeakerAligner.alignWords(
            text: trimmedText,
            rawWords: shiftedWords,
            duration: rawDuration
        )
        return [MeetingTranscriptionSegment(text: trimmedText, words: alignedWords)]
    }

    func tearDown() async {
        let shouldRelease: Bool = stateLock.withLock {
            prepareGeneration &+= 1
            isTornDown = true
            let wasHolding = holding
            holding = false
            handle = nil
            lastDetectedLanguage = nil
            return wasHolding
        }
        guard shouldRelease else { return }
        await store.releaseCohere2(variant: variant)
    }

    /// Resolves the language hint for a meeting segment without ever forcing the
    /// macOS system locale when auto-detect is selected:
    /// - Explicit user setting (anything except `"auto"`/empty) is honored at every duration.
    /// - In `"auto"` mode, segments >= 4 s auto-detect freely. Note that `transcribe.cpp`
    ///   v0.6.0 `cohere_v2` detects implicitly (`detectedLanguage` empty), so `< 4 s`
    ///   segments fall back cleanly to a single supported primed language (or keep auto
    ///   when multiple/none are primed), while still using `lastDetectedLanguage` if populated.
    static func resolveMeetingLanguageHint(
        configuredLanguage: String,
        durationSeconds: Double,
        lastDetectedLanguage: String?,
        primedLanguages: [String]
    ) -> String? {
        if let explicit = CohereTranscribe2Adapter.normalizedBaseLanguageCode(configuredLanguage) {
            return CohereTranscribe2Adapter.resolvedLanguageHint(
                explicit,
                durationSeconds: durationSeconds,
                primedLanguages: []
            )
        }
        guard durationSeconds < CohereTranscribe2Adapter.shortClipAutoDetectThresholdSeconds else {
            return nil
        }
        if let lastDetected = CohereTranscribe2Adapter.normalizedBaseLanguageCode(lastDetectedLanguage),
           CohereTranscribe2Adapter.supportedLanguages.contains(lastDetected)
        {
            return lastDetected
        }
        return CohereTranscribe2Adapter.resolvedLanguageHint(
            nil,
            durationSeconds: durationSeconds,
            primedLanguages: primedLanguages
        )
    }
}
