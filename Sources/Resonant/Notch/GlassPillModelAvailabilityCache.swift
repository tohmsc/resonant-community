import Foundation

@MainActor
final class GlassPillModelAvailabilityCache {
    private struct Key: Equatable {
        let openToken: Int
        let activeID: String?
        let activeIsLoaded: Bool
        let preparationState: ModelPreparationState
        let isDownloading: Bool
        let downloadProgressBucket: Int
        let modelCount: Int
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
            modelCount: registry.all.count
        )
        if lastKey == key {
            return cachedOptions
        }
        let options = GlassPillModelOption.listedWithAvailability(
            registry.all.map {
                (
                    id: $0.id,
                    name: $0.displayName,
                    status: GlassPillMenuProvider.modelOptionStatus(for: registry.availabilityStatus(for: $0))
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
