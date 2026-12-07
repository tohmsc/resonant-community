import Foundation

/// Current availability of a dictation speech model for immediate use or switching.
enum ModelAvailabilityStatus: Equatable, Sendable {
    case ready
    case downloaded
    case loading
    case downloading(progress: Double)
    case needsDownload(sizeBytes: Int64)
    case failed(phase: ModelPreparationFailurePhase?, message: String)
}

/// Candidate model that can take over immediately when the target model is still
/// downloading, loading, or unavailable.
struct ModelSwitchFallbackOption: Equatable, Sendable {
    let id: String
    let name: String
    let isLoaded: Bool
}

/// Result of checking whether switching to a model can happen immediately, needs
/// warm loading, requires downloading, or lacks disk space.
enum ModelSwitchAssessment: Equatable, Sendable {
    case alreadyActiveReady
    case instantReady(id: String, name: String)
    case needsWarmLoad(id: String, name: String, fallback: ModelSwitchFallbackOption?)
    case needsDownload(id: String, name: String, sizeBytes: Int64, sizeLabel: String, fallback: ModelSwitchFallbackOption?)
    case insufficientDiskSpace(id: String, name: String, message: String, fallback: ModelSwitchFallbackOption?)
    case alreadyPreparing(id: String, name: String, isDownloading: Bool, progress: Double?)
    case unknown
}

/// Pure policy helpers for model switching, size labels, and fallback selection.
enum ModelSwitchPolicy {
    static func cleanName(_ displayName: String?) -> String {
        DictationModelDownloadGuidance.cleanModelName(displayName) ?? "Speech model"
    }

    static func formattedSize(bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        let gb = Double(bytes) / 1_000_000_000
        if gb >= 1.0 {
            return String(format: "%.1f GB", gb)
        }
        let mb = max(1, Int((Double(bytes) / 1_000_000).rounded()))
        return "\(mb) MB"
    }

    static func bestFallback(
        from models: [(id: String, name: String, isDownloaded: Bool, isLoaded: Bool)],
        excluding targetID: String,
        preferredID: String?
    ) -> ModelSwitchFallbackOption? {
        let candidates = models.filter { $0.id != targetID }
        if let preferredID,
           let preferredLoaded = candidates.first(where: { $0.id == preferredID && $0.isLoaded }) {
            return ModelSwitchFallbackOption(
                id: preferredLoaded.id,
                name: cleanName(preferredLoaded.name),
                isLoaded: true
            )
        }
        if let anyLoaded = candidates.first(where: { $0.isLoaded }) {
            return ModelSwitchFallbackOption(
                id: anyLoaded.id,
                name: cleanName(anyLoaded.name),
                isLoaded: true
            )
        }
        if let preferredID,
           let preferredDownloaded = candidates.first(where: { $0.id == preferredID && $0.isDownloaded }) {
            return ModelSwitchFallbackOption(
                id: preferredDownloaded.id,
                name: cleanName(preferredDownloaded.name),
                isLoaded: false
            )
        }
        if let anyDownloaded = candidates.first(where: { $0.isDownloaded }) {
            return ModelSwitchFallbackOption(
                id: anyDownloaded.id,
                name: cleanName(anyDownloaded.name),
                isLoaded: false
            )
        }
        return nil
    }
}
