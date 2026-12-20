import FluidAudio
import Foundation
import Observation

/// Drives downloads for local meeting backends from inside the Meetings
/// settings tab. Reuses the dictation `Transcriber` adapters so model files
/// land in the exact paths `MeetingSharedModelStore` reads from, and so the
/// Cohere vocab.json workaround in `CohereTranscribeAdapter.download` runs
/// regardless of which tab triggered the download. Cloud backends are treated
/// as already available and do not download model files.
@MainActor
@Observable
final class MeetingBackendDownloader {

    /// Backend currently downloading, or nil when idle.
    private(set) var activeKind: MeetingBackendKind?

    /// Fraction complete (0…1) for `activeKind`.
    private(set) var progress: Double = 0

    /// Last download error, cleared on a new attempt.
    private(set) var lastError: String?

    /// Backend that produced `lastError`, so the UI shows the failure on the failed row.
    private(set) var lastErrorKind: MeetingBackendKind?

    /// File-existence check. Cheap; safe to call in view body.
    static func isDownloaded(_ kind: MeetingBackendKind) -> Bool {
        if kind == .deepgram { return true }
        guard let adapter = makeAdapter(kind) else { return false }
        return adapter.isDownloaded
    }

    /// Approximate on-disk size for the given backend, formatted for the UI.
    static func downloadSizeText(_ kind: MeetingBackendKind) -> String {
        switch kind {
        case .parakeet: return "~500 MB"
        case .parakeetUltra: return "~630 MB"
        case .nemotron35Lite: return "~1.3 GB"
        case .qwen3: return ModelFileManifest.qwen3AsrF32.approximateSizeText
        case .cohere: return "~2 GB"
        case .cohere2Nano: return CohereTranscribe2Adapter.Variant.nano.downloadSizeText
        case .cohere2NanoANE: return ModelFileManifest.cohereTranscribe2NanoANE.approximateSizeText
        case .cohere2: return CohereTranscribe2Adapter.Variant.large.downloadSizeText
        case .deepgram: return "Cloud API"
        }
    }

    func clearError() {
        lastError = nil
        lastErrorKind = nil
    }

    /// Download the backend files. The meeting engine loads the selected model
    /// when a recording starts.
    func download(_ kind: MeetingBackendKind) async {
        guard activeKind == nil else { return }
        activeKind = kind
        progress = 0
        lastError = nil
        lastErrorKind = nil
        defer { activeKind = nil }

        do {
            switch kind {
            case .parakeet:
                try await FluidAudioAdapter.downloadFilesOnly(variant: .parakeetV3) { [weak self] update in
                    Task { @MainActor [weak self] in self?.progress = update.fraction }
                }
            case .parakeetUltra:
                try await FluidAudioAdapter.downloadFilesOnly(variant: .parakeetUltra) { [weak self] update in
                    Task { @MainActor [weak self] in self?.progress = update.fraction }
                }
            case .nemotron35Lite:
                guard #available(macOS 15, *) else {
                    lastError = "Nemotron 3.5 Transcribe Lite requires macOS 15."
                    lastErrorKind = kind
                    return
                }
                try await NemotronTranscribeLiteAdapter.downloadFilesOnly { [weak self] update in
                    Task { @MainActor [weak self] in self?.progress = update.fraction }
                }
            case .qwen3:
                guard #available(macOS 15, *) else {
                    lastError = "Qwen3 requires macOS 15."
                    lastErrorKind = kind
                    return
                }
                try await Qwen3AudioAdapter.downloadFilesOnly { [weak self] update in
                    Task { @MainActor [weak self] in self?.progress = update.fraction }
                }
            case .cohere:
                guard #available(macOS 15, *) else {
                    lastError = "Cohere requires macOS 15."
                    lastErrorKind = kind
                    return
                }
                try await CohereTranscribeAdapter.downloadFilesOnly { [weak self] update in
                    Task { @MainActor [weak self] in self?.progress = update.fraction }
                }
            case .cohere2Nano:
                try await CohereTranscribe2Adapter.downloadFilesOnly(variant: .nano) { [weak self] update in
                    Task { @MainActor [weak self] in self?.progress = update.fraction }
                }
            case .cohere2NanoANE:
                guard #available(macOS 15, *) else {
                    lastError = "Cohere Transcribe 2 Nano (ANE) requires macOS 15."
                    lastErrorKind = kind
                    return
                }
                try await CohereTranscribeAdapter.downloadFilesOnly(variant: .transcribe2NanoANE) { [weak self] update in
                    Task { @MainActor [weak self] in self?.progress = update.fraction }
                }
            case .cohere2:
                try await CohereTranscribe2Adapter.downloadFilesOnly(variant: .large) { [weak self] update in
                    Task { @MainActor [weak self] in self?.progress = update.fraction }
                }
            case .deepgram:
                progress = 1
                return
            }
            guard Self.isDownloaded(kind) else {
                throw TranscriberError.downloadFailed("\(kind.displayName) files are incomplete.")
            }
            progress = 1
        } catch {
            lastError = error.localizedDescription
            lastErrorKind = kind
        }
    }

    private static func makeAdapter(_ kind: MeetingBackendKind) -> (any Transcriber)? {
        switch kind {
        case .parakeet:
            return FluidAudioAdapter(variant: .parakeetV3)
        case .parakeetUltra:
            return FluidAudioAdapter(variant: .parakeetUltra)
        case .nemotron35Lite:
            if #available(macOS 15, *) { return NemotronTranscribeLiteAdapter() }
            return nil
        case .qwen3:
            if #available(macOS 15, *) { return Qwen3AudioAdapter() }
            return nil
        case .cohere:
            if #available(macOS 15, *) { return CohereTranscribeAdapter() }
            return nil
        case .cohere2Nano:
            return CohereTranscribe2Adapter(variant: .nano)
        case .cohere2NanoANE:
            if #available(macOS 15, *) { return CohereTranscribeAdapter(variant: .transcribe2NanoANE) }
            return nil
        case .cohere2:
            return CohereTranscribe2Adapter(variant: .large)
        case .deepgram:
            return nil
        }
    }
}
