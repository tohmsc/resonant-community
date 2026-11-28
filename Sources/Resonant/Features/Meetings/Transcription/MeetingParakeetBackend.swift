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
        guard let asrManager else {
            throw MeetingTranscriptionBackendError.notPrepared
        }
        let preparedSamples = try TranscriberAudioSupport.preparedSamples(samples)
        var decoderState = TdtDecoderState.make(decoderLayers: await asrManager.decoderLayerCount)
        let language = FluidAudioLanguageHint.map(locale.language.languageCode?.identifier)
        let result = try await asrManager.transcribe(preparedSamples, decoderState: &decoderState, language: language)
        TranscriptionSpacingDebug.logSuspiciousSampleIfNeeded(result, source: "meeting")

        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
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
