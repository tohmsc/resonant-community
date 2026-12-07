@preconcurrency import FluidAudio
import Foundation

/// Generic actor-isolated reference-counted resource slot with concurrent load coalescing.
/// Used internally by `MeetingSharedModelStore` and unit-tested directly without requiring
/// heavyweight CoreML weight downloads on disk.
actor MeetingSharedResourceSlot<Value: Sendable> {
    private var externalValue: Value?
    private var lastExternalGeneration: UInt64 = 0
    private var cachedValue: Value?
    private var refCount = 0
    private var loadTask: Task<Value, Error>?
    private let loader: @Sendable () async throws -> Value

    init(loader: @escaping @Sendable () async throws -> Value) {
        self.loader = loader
    }

    var currentRefCount: Int { refCount }
    var hasCachedValue: Bool { cachedValue != nil || externalValue != nil }

    func registerExternalValue(_ value: Value?, generation: UInt64? = nil) {
        if let generation {
            guard generation >= lastExternalGeneration else { return }
            lastExternalGeneration = generation
        }
        externalValue = value
        if let value {
            cachedValue = value
        } else if refCount == 0 {
            cachedValue = nil
        }
    }

    func acquire() async throws -> Value {
        if let value = cachedValue ?? externalValue {
            cachedValue = value
            refCount += 1
            return value
        }
        if let inflight = loadTask {
            let value = try await inflight.value
            refCount += 1
            return value
        }
        let loader = self.loader
        let task = Task<Value, Error> {
            try await loader()
        }
        loadTask = task
        do {
            let value = try await task.value
            cachedValue = value
            refCount += 1
            loadTask = nil
            return value
        } catch {
            loadTask = nil
            throw error
        }
    }

    func release() {
        refCount = max(0, refCount - 1)
        if refCount == 0 {
            cachedValue = externalValue
        }
    }

    func invalidateCurrentIf(_ shouldInvalidate: (Value) -> Bool) {
        if let ext = externalValue, shouldInvalidate(ext) {
            externalValue = nil
        }
        if let cached = cachedValue, shouldInvalidate(cached) {
            cachedValue = nil
        }
    }
}

/// Owns shared heavy CoreML meeting models across concurrent channels and callers.
/// Mic + system meeting channels acquire from the same store so the ANE
/// doesn't allocate duplicate weights:
/// - Dictation and Meetings can share cached `Parakeet TDT v3` weights (`AsrModels`)
/// - Both meeting channels (plus audio imports) share one `VadManager` (`VadStreamState` is per channel)
/// - Qwen3 and Cohere retain macOS 15+ reference counting across channels
///
/// Ref-counted per acquire/release pair so weights free as soon as callers tear down,
/// and coalesces concurrent acquires during startup.
actor MeetingSharedModelStore {

    static let shared = MeetingSharedModelStore()

    @available(macOS 15, *)
    private struct CohereHandle: Sendable {
        let pipeline: CoherePipeline
        let models: CoherePipeline.LoadedModels
    }

    private let parakeetSlot: MeetingSharedResourceSlot<AsrModels>
    private let parakeetUltraSlot: MeetingSharedResourceSlot<AsrModels>
    private let vadSlot: MeetingSharedResourceSlot<VadManager>
    private let cohere2NanoSlot: MeetingSharedResourceSlot<CohereTranscribe2Handle>
    private let cohere2LargeSlot: MeetingSharedResourceSlot<CohereTranscribe2Handle>

    // Stored via Any? so macOS 14 deployment target compiles without @available on actor.
    private var qwen3Storage: Any?
    private var qwen3Refs = 0
    private var qwen3LoadTaskStorage: Any?

    private var cohereStorage: Any?
    private var cohereRefs = 0
    private var cohereLoadTaskStorage: Any?

    private var nemotron35LiteStorage: Any?
    private var nemotron35LiteRefs = 0
    private var nemotron35LiteLoadTaskStorage: Any?

    init(
        parakeetLoader: @escaping @Sendable () async throws -> AsrModels = {
            try await Task.detached(priority: .userInitiated) {
                try await AsrModels.loadFromCache(version: .v3)
            }.value
        },
        parakeetUltraLoader: @escaping @Sendable () async throws -> AsrModels = {
            try await Task.detached(priority: .userInitiated) {
                try await AsrModels.loadFromCache(version: .ultra)
            }.value
        },
        vadLoader: @escaping @Sendable () async throws -> VadManager = {
            try await Task.detached(priority: .userInitiated) {
                try await VadManager()
            }.value
        },
        cohere2NanoLoader: @escaping @Sendable () async throws -> CohereTranscribe2Handle = {
            try await MeetingSharedModelStore.loadCohere2Handle(variant: .nano)
        },
        cohere2LargeLoader: @escaping @Sendable () async throws -> CohereTranscribe2Handle = {
            try await MeetingSharedModelStore.loadCohere2Handle(variant: .large)
        }
    ) {
        self.parakeetSlot = MeetingSharedResourceSlot(loader: parakeetLoader)
        self.parakeetUltraSlot = MeetingSharedResourceSlot(loader: parakeetUltraLoader)
        self.vadSlot = MeetingSharedResourceSlot(loader: vadLoader)
        self.cohere2NanoSlot = MeetingSharedResourceSlot(loader: cohere2NanoLoader)
        self.cohere2LargeSlot = MeetingSharedResourceSlot(loader: cohere2LargeLoader)
    }

    var activeReferenceCounts: (parakeet: Int, vad: Int, qwen3: Int, cohere: Int) {
        get async {
            let p = await parakeetSlot.currentRefCount
            let v = await vadSlot.currentRefCount
            return (p, v, qwen3Refs, cohereRefs)
        }
    }

    var hasCachedParakeetModels: Bool {
        get async { await parakeetSlot.hasCachedValue }
    }

    var hasCachedVadManager: Bool {
        get async { await vadSlot.hasCachedValue }
    }

    // MARK: Parakeet TDT v3

    /// Lets dictation publish its loaded Parakeet weights for meeting sessions to reuse.
    func registerDictationParakeetModels(_ models: AsrModels?, generation: UInt64? = nil) async {
        await parakeetSlot.registerExternalValue(models, generation: generation)
    }

    func acquireParakeetModels() async throws -> AsrModels {
        try await parakeetSlot.acquire()
    }

    func releaseParakeetModels() async {
        await parakeetSlot.release()
    }

    // MARK: Parakeet Ultra

    func registerDictationParakeetUltraModels(_ models: AsrModels?, generation: UInt64? = nil) async {
        await parakeetUltraSlot.registerExternalValue(models, generation: generation)
    }

    func acquireParakeetUltraModels() async throws -> AsrModels {
        try await parakeetUltraSlot.acquire()
    }

    func releaseParakeetUltraModels() async {
        await parakeetUltraSlot.release()
    }

    // MARK: Silero VAD

    func acquireVadManager() async throws -> VadManager {
        try await vadSlot.acquire()
    }

    func releaseVadManager() async {
        await vadSlot.release()
    }

    // MARK: Qwen3

    @available(macOS 15, *)
    func acquireQwen3() async throws -> Qwen3AsrManager {
        if let qwen3 = qwen3Storage as? Qwen3AsrManager {
            qwen3Refs += 1
            return qwen3
        }
        if let inflight = qwen3LoadTaskStorage as? Task<Qwen3AsrManager, Error> {
            let manager = try await inflight.value
            qwen3Refs += 1
            return manager
        }
        let task = Task<Qwen3AsrManager, Error> {
            let manager = Qwen3AsrManager()
            try await manager.loadModels(from: Qwen3AsrModels.defaultCacheDirectory())
            return manager
        }
        qwen3LoadTaskStorage = task
        do {
            let manager = try await task.value
            qwen3Storage = manager
            qwen3Refs += 1
            qwen3LoadTaskStorage = nil
            return manager
        } catch {
            qwen3LoadTaskStorage = nil
            throw error
        }
    }

    @available(macOS 15, *)
    func releaseQwen3() {
        qwen3Refs = max(0, qwen3Refs - 1)
        if qwen3Refs == 0 {
            qwen3Storage = nil
        }
    }

    // MARK: Cohere

    @available(macOS 15, *)
    func acquireCohere() async throws -> (CoherePipeline, CoherePipeline.LoadedModels) {
        if let cohere = cohereStorage as? CohereHandle {
            cohereRefs += 1
            return (cohere.pipeline, cohere.models)
        }
        if let inflight = cohereLoadTaskStorage as? Task<CohereHandle, Error> {
            let handle = try await inflight.value
            cohereRefs += 1
            return (handle.pipeline, handle.models)
        }
        let task = Task<CohereHandle, Error> {
            let dir = MLModelConfigurationUtils.defaultModelsDirectory(for: .cohereTranscribeCoreml)
            let models = try await CoherePipeline.loadModels(
                encoderDir: dir, decoderDir: dir, vocabDir: dir
            )
            return CohereHandle(pipeline: CoherePipeline(), models: models)
        }
        cohereLoadTaskStorage = task
        do {
            let handle = try await task.value
            cohereStorage = handle
            cohereRefs += 1
            cohereLoadTaskStorage = nil
            return (handle.pipeline, handle.models)
        } catch {
            cohereLoadTaskStorage = nil
            throw error
        }
    }

    @available(macOS 15, *)
    func releaseCohere() {
        cohereRefs = max(0, cohereRefs - 1)
        if cohereRefs == 0 {
            cohereStorage = nil
        }
    }

    // MARK: Nemotron 3.5 Transcribe Lite

    @available(macOS 15, *)
    func acquireNemotron35Lite() async throws -> NemotronTranscribeLiteManager {
        if let manager = nemotron35LiteStorage as? NemotronTranscribeLiteManager {
            nemotron35LiteRefs += 1
            return manager
        }
        if let inflight = nemotron35LiteLoadTaskStorage as? Task<NemotronTranscribeLiteManager, Error> {
            let manager = try await inflight.value
            nemotron35LiteRefs += 1
            return manager
        }
        let task = Task<NemotronTranscribeLiteManager, Error> {
            try await Task.detached(priority: .userInitiated) {
                let models = try NemotronTranscribeLiteModels.load(
                    from: NemotronTranscribeLiteAdapter.modelDirectory()
                )
                return NemotronTranscribeLiteManager(models: models)
            }.value
        }
        nemotron35LiteLoadTaskStorage = task
        do {
            let manager = try await task.value
            nemotron35LiteStorage = manager
            nemotron35LiteRefs += 1
            nemotron35LiteLoadTaskStorage = nil
            return manager
        } catch {
            nemotron35LiteLoadTaskStorage = nil
            throw error
        }
    }

    @available(macOS 15, *)
    func releaseNemotron35Lite() {
        nemotron35LiteRefs = max(0, nemotron35LiteRefs - 1)
        if nemotron35LiteRefs == 0 {
            nemotron35LiteStorage = nil
        }
    }

    // MARK: Cohere Transcribe 2

    func acquireCohere2(variant: CohereTranscribe2Adapter.Variant) async throws -> CohereTranscribe2Handle {
        let slot: MeetingSharedResourceSlot<CohereTranscribe2Handle> = switch variant {
        case .nano: cohere2NanoSlot
        case .large: cohere2LargeSlot
        }
        let first = try await slot.acquire()
        if first.isUsable {
            return first
        }
        // Discard a terminally failed or closed handle across all waiters before retrying.
        await slot.invalidateCurrentIf { !$0.isUsable }
        await slot.release()
        let retry = try await slot.acquire()
        guard retry.isUsable else {
            await slot.invalidateCurrentIf { !$0.isUsable }
            await slot.release()
            throw TranscriberError.notLoaded
        }
        return retry
    }

    func releaseCohere2(variant: CohereTranscribe2Adapter.Variant) async {
        switch variant {
        case .nano: await cohere2NanoSlot.release()
        case .large: await cohere2LargeSlot.release()
        }
    }

    private static func loadCohere2Handle(
        variant: CohereTranscribe2Adapter.Variant
    ) async throws -> CohereTranscribe2Handle {
        try await CohereTranscribe2Adapter.loadHandle(variant: variant, warmUp: true)
    }
}
