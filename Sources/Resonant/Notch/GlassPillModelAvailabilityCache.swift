import Foundation

@MainActor
final class GlassPillModelAvailabilityCache {
    private struct ModelFingerprint: Equatable {
        let id: String
        let isDownloaded: Bool
        let isLoaded: Bool
    }

    private struct Key: Equatable {
        let openToken: Int
        let activeID: String?
        let activeIsLoaded: Bool
        let preparationState: ModelPreparationState
        let isDownloading: Bool
        let downloadProgressBucket: Int
        let stagedDownloadModelID: String?
        let stagedDownloadProgressBucket: Int
        let stagedDownloadIsLoading: Bool
        let stagedDownloadErrorModelID: String?
        let modelStates: [ModelFingerprint]
    }

    private var lastKey: Key?
    private var cachedOptions: [GlassPillModelOption] = []

    func options(for registry: ModelRegistry, openToken: Int) -> [GlassPillModelOption] {
        let key = Key(
            openToken: openToken,
            activeID: registry.active?.id,
            activeIsLoaded: registry.activeIsReady,
            preparationState: registry.preparationState,
            isDownloading: registry.isDownloading,
            downloadProgressBucket: Int((min(max(registry.downloadProgress, 0), 1) * 100).rounded()),
            stagedDownloadModelID: registry.stagedDownloadModelID,
            stagedDownloadProgressBucket: Int((min(max(registry.stagedDownloadProgress, 0), 1) * 100).rounded()),
            stagedDownloadIsLoading: registry.stagedDownloadIsLoading,
            stagedDownloadErrorModelID: registry.stagedDownloadErrorModelID,
            modelStates: registry.all.map {
                ModelFingerprint(id: $0.id, isDownloaded: $0.isDownloaded, isLoaded: $0.isLoaded)
            }
        )
        if lastKey == key {
            return cachedOptions
        }
        let options = GlassPillModelOption.listedWithAvailability(
            registry.all.map {
                (
                    id: $0.id,
                    name: $0.displayName,
                    status: GlassPillMenuProvider.modelOptionStatus(
                        for: registry.availabilityStatus(for: $0),
                        isDownloaded: $0.isDownloaded,
                        downloadSizeBytes: $0.downloadSizeBytes
                    )
                )
            },
            activeID: registry.active?.id,
            vendor: { SpeechModelVendor.resolve(modelID: $0) }
        )
        lastKey = key
        cachedOptions = options
        return options
    }
}
