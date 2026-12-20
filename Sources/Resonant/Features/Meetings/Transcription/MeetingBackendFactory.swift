import Foundation

/// Identifiers for the meeting transcription backends users can select.
/// Stored as raw strings in `Defaults` via `SettingsManager.meetingTranscriptionBackend`.
enum MeetingBackendKind: String, CaseIterable, Sendable {
    case parakeet
    case parakeetUltra
    case nemotron35Lite
    case qwen3
    case cohere
    case cohere2Nano
    case cohere2NanoANE
    case cohere2
    case deepgram

    var displayName: String {
        switch self {
        case .parakeet: return "Parakeet TDT v3"
        case .parakeetUltra: return "Parakeet Ultra"
        case .nemotron35Lite: return "Nemotron 3.5 Transcribe Lite"
        case .qwen3: return "Qwen3 ASR"
        case .cohere: return "Cohere Transcribe"
        case .cohere2Nano: return CohereTranscribe2Adapter.Variant.nano.meetingDisplayName
        case .cohere2NanoANE: return "Cohere Transcribe 2 Nano (ANE)"
        case .cohere2: return CohereTranscribe2Adapter.Variant.large.meetingDisplayName
        case .deepgram: return "Deepgram Nova-3"
        }
    }

    /// Why this backend can't be used right now, or nil when it's usable.
    ///
    /// The two cases are surfaced differently in the picker: a
    /// `.requiresNewerOS` backend stays visible but disabled with its reason
    /// so the user understands the gate, while a `.hidden` backend is omitted
    /// from the list entirely.
    enum Unavailability: Equatable {
        /// Listed but unselectable on this OS; the string is shown to the user.
        case requiresNewerOS(String)
        /// Omitted from the picker entirely.
        case hidden
    }

    var unavailability: Unavailability? {
        switch self {
        case .parakeet, .parakeetUltra, .cohere2Nano, .cohere2:
            return nil
        case .deepgram:
            // Keep the enum/coder path for forward compatibility, but do not
            // expose Deepgram until the matching Convex proxy action is deployed.
            return .hidden
        case .cohere2NanoANE:
            #if arch(arm64)
            if #available(macOS 15, *) { return nil }
            return .requiresNewerOS("Requires macOS 15")
            #else
            return .hidden
            #endif
        case .nemotron35Lite, .qwen3, .cohere:
            // All three require macOS 15 CoreML / ANE runtimes.
            if #available(macOS 15, *) { return nil }
            return .requiresNewerOS("Requires macOS 15")
        }
    }

    /// Whether this backend can be selected on the running OS.
    var isAvailable: Bool { unavailability == nil }

    /// Whether this backend appears in the settings picker. OS-gated backends
    /// still appear (disabled, with a reason); only `.hidden` ones are omitted.
    var isListedInPicker: Bool { unavailability != .hidden }

    /// Matching `Transcriber.id` in `ModelRegistry` when this backend shares
    /// on-disk model files with dictation.
    var sharedDictationModelID: String? {
        switch self {
        case .parakeet: return "parakeet-tdt-0.6b-v3"
        case .parakeetUltra: return "parakeet-ultra-0.6b"
        case .nemotron35Lite: return "nemotron-3.5-transcribe-lite"
        case .qwen3: return "qwen3-asr-0.6b"
        case .cohere: return "cohere-transcribe-q8"
        case .cohere2Nano: return CohereTranscribe2Adapter.Variant.nano.modelID
        case .cohere2NanoANE: return "cohere-transcribe-2-nano-ane"
        case .cohere2: return CohereTranscribe2Adapter.Variant.large.modelID
        case .deepgram: return nil
        }
    }
}

/// Resolves a `MeetingBackendKind` to a fresh backend instance.
/// Two instances are produced per meeting (mic + system); shared model
/// weights are deduplicated inside `MeetingSharedModelStore`.
enum MeetingBackendFactory {
    /// - Parameter deepgramCredentialsProvider: for the cloud backend, the
    ///   credentials of the account the meeting belongs to; `nil` uses
    ///   whoever is signed in.
    static func make(
        _ kind: MeetingBackendKind,
        deepgramCredentialsProvider: MeetingDeepgramBackend.CredentialsProvider? = nil
    ) -> any MeetingTranscriptionBackend {
        switch kind {
        case .parakeet:
            return MeetingParakeetBackend(variant: .parakeetV3)
        case .parakeetUltra:
            return MeetingParakeetBackend(variant: .parakeetUltra)
        case .nemotron35Lite:
            if #available(macOS 15, *) {
                return MeetingNemotron35LiteBackend()
            }
            return MeetingParakeetBackend()
        case .qwen3:
            if #available(macOS 15, *) {
                return MeetingQwen3Backend()
            }
            return MeetingParakeetBackend()
        case .cohere:
            if #available(macOS 15, *) {
                return MeetingCohereBackend()
            }
            return MeetingParakeetBackend()
        case .cohere2Nano:
            return MeetingCohere2Backend(variant: .nano)
        case .cohere2NanoANE:
            if #available(macOS 15, *) {
                return MeetingCohereBackend(variant: .transcribe2NanoANE)
            }
            return MeetingParakeetBackend()
        case .cohere2:
            return MeetingCohere2Backend(variant: .large)
        case .deepgram:
            if let deepgramCredentialsProvider {
                return MeetingDeepgramBackend(credentialsProvider: deepgramCredentialsProvider)
            }
            return MeetingDeepgramBackend()
        }
    }
}
