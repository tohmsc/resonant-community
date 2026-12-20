@preconcurrency import FluidAudio
import Foundation

struct MeetingSharedResourceLoadTimeoutError: LocalizedError, Sendable {
    var errorDescription: String? {
        "Timed out loading shared model resources."
    }
}

struct MeetingSharedResourceLoadInFlightLimitError: LocalizedError, Sendable {
    var errorDescription: String? {
        "Previous model load attempts are still finishing in the background. Restart Resonant and try again."
    }
}

/// Generic actor-isolated reference-counted resource slot with concurrent load coalescing.
/// Used internally by `MeetingSharedModelStore` and unit-tested directly without requiring
/// heavyweight CoreML weight downloads on disk.
actor MeetingSharedResourceSlot<Value: Sendable> {
    private enum WaiterState {
        case pending(generation: UInt64)
        case attached(generation: UInt64, continuation: CheckedContinuation<Value, Error>)
        case completed(Result<Value, Error>)
    }

    private var externalValue: Value?
    private var lastExternalGeneration: UInt64 = 0
    private var cachedValue: Value?
    private var refCount = 0
    private var loadTask: Task<Void, Never>?
    private var loadTimeoutTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var inFlightLoads = 0
    private var waiters: [UUID: WaiterState] = [:]
    private let loadTimeout: Duration?
    private let maxInFlightLoads: Int?
    private let timeoutError: (@Sendable () -> Error)?
    private let inFlightLimitError: (@Sendable () -> Error)?
    private let loader: @Sendable (Bool) async throws -> Value
    private let onEvict: (@Sendable (Value) -> Void)?

    init(
        loadTimeout: Duration? = nil,
        maxInFlightLoads: Int? = nil,
        timeoutError: (@Sendable () -> Error)? = nil,
        inFlightLimitError: (@Sendable () -> Error)? = nil,
        loader: @escaping @Sendable () async throws -> Value,
        onEvict: (@Sendable (Value) -> Void)? = nil
    ) {
        self.loadTimeout = loadTimeout
        self.maxInFlightLoads = maxInFlightLoads
        self.timeoutError = timeoutError
        self.inFlightLimitError = inFlightLimitError
        self.loader = { _ in try await loader() }
        self.onEvict = onEvict
    }

    init(
        loadTimeout: Duration? = nil,
        maxInFlightLoads: Int? = nil,
        timeoutError: (@Sendable () -> Error)? = nil,
        inFlightLimitError: (@Sendable () -> Error)? = nil,
        preferGPULoader: @escaping @Sendable (Bool) async throws -> Value,
        onEvict: (@Sendable (Value) -> Void)? = nil
    ) {
        self.loadTimeout = loadTimeout
        self.maxInFlightLoads = maxInFlightLoads
        self.timeoutError = timeoutError
        self.inFlightLimitError = inFlightLimitError
        self.loader = preferGPULoader
        self.onEvict = onEvict
    }

    var currentRefCount: Int { refCount }
    var hasCachedValue: Bool { cachedValue != nil || externalValue != nil }
    var activeInFlightLoadCount: Int { inFlightLoads }
    var activeWaiterCount: Int {
        waiters.values.reduce(0) { count, state in
            switch state {
            case .pending, .attached:
                return count + 1
            case .completed:
                return count
            }
        }
    }

    func registerExternalValue(_ value: Value?, generation: UInt64? = nil) {
        if let generation {
            guard generation >= lastExternalGeneration else { return }
            lastExternalGeneration = generation
        }
        externalValue = value
        if let value {
            cachedValue = value
        } else if refCount == 0 {
            let evicted = cachedValue
            cachedValue = nil
            if let evicted {
                onEvict?(evicted)
            }
        }
    }

    func acquireIfLoaded() -> Value? {
        if let value = cachedValue ?? externalValue {
            cachedValue = value
            refCount += 1
            return value
        }
        return nil
    }

    func acquire() async throws -> Value {
        if let value = cachedValue ?? externalValue {
            cachedValue = value
            refCount += 1
            return value
        }
        try Task.checkCancellation()

        let generation = try startLoadIfNeeded()
        let waiterID = UUID()
        waiters[waiterID] = .pending(generation: generation)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Task {
                    self.attachWaiter(id: waiterID, continuation: continuation)
                }
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: waiterID, generation: generation)
            }
        }
    }

    private func startLoadIfNeeded() throws -> UInt64 {
        if loadTask != nil {
            return loadGeneration
        }
        if let maxInFlightLoads, inFlightLoads >= maxInFlightLoads {
            throw inFlightLimitError?() ?? MeetingSharedResourceLoadInFlightLimitError()
        }
        let preferGPU = inFlightLoads == 0
        inFlightLoads += 1
        loadGeneration &+= 1
        let generation = loadGeneration
        let loader = self.loader
        let onEvict = self.onEvict
        loadTask = Task<Void, Never> { [weak self] in
            let result: Result<Value, Error>
            do {
                result = .success(try await loader(preferGPU))
            } catch {
                result = .failure(error)
            }
            if let self {
                await self.completeLoad(generation: generation, result: result)
            } else if case .success(let value) = result {
                onEvict?(value)
            }
        }
        if let loadTimeout {
            loadTimeoutTask?.cancel()
            loadTimeoutTask = Task<Void, Never> { [weak self] in
                do {
                    try await Task.sleep(for: loadTimeout)
                } catch {
                    return
                }
                await self?.failLoadOnTimeout(generation: generation)
            }
        }
        return generation
    }

    private func attachWaiter(id: UUID, continuation: CheckedContinuation<Value, Error>) {
        switch waiters[id] {
        case .pending(let generation):
            waiters[id] = .attached(generation: generation, continuation: continuation)
        case .completed(let result):
            waiters.removeValue(forKey: id)
            continuation.resume(with: result)
        case .attached, nil:
            continuation.resume(throwing: CancellationError())
        }
    }

    private func cancelWaiter(id: UUID, generation: UInt64) {
        guard let state = waiters.removeValue(forKey: id) else {
            return
        }
        switch state {
        case .pending:
            abandonLoadIfOrphaned(generation: generation)
        case .attached(_, let continuation):
            continuation.resume(throwing: CancellationError())
            abandonLoadIfOrphaned(generation: generation)
        case .completed(let result):
            if case .success = result {
                release()
            }
        }
    }

    private func abandonLoadIfOrphaned(generation: UInt64) {
        guard generation == loadGeneration, loadTask != nil else {
            return
        }
        let hasActiveWaiter = waiters.values.contains { state in
            switch state {
            case .pending(let g), .attached(let g, _):
                return g == generation
            case .completed:
                return false
            }
        }
        guard !hasActiveWaiter else {
            return
        }
        loadTimeoutTask?.cancel()
        loadTimeoutTask = nil
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1
    }

    private func failLoadOnTimeout(generation: UInt64) {
        guard generation == loadGeneration, loadTask != nil else {
            return
        }
        loadTimeoutTask = nil
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1

        let error: Error = timeoutError?() ?? MeetingSharedResourceLoadTimeoutError()
        let failure: Result<Value, Error> = .failure(error)
        for (id, state) in waiters {
            switch state {
            case .pending(let g) where g == generation:
                waiters[id] = .completed(failure)
            case .attached(let g, let continuation) where g == generation:
                waiters.removeValue(forKey: id)
                continuation.resume(with: failure)
            default:
                break
            }
        }
    }

    private func completeLoad(generation: UInt64, result: Result<Value, Error>) {
        inFlightLoads = max(0, inFlightLoads - 1)
        guard generation == loadGeneration else {
            if case .success(let value) = result {
                onEvict?(value)
            }
            return
        }
        loadTimeoutTask?.cancel()
        loadTimeoutTask = nil
        loadTask = nil

        var matchingIDs: [UUID] = []
        for (id, state) in waiters {
            switch state {
            case .pending(let g), .attached(let g, _):
                if g == generation {
                    matchingIDs.append(id)
                }
            case .completed:
                break
            }
        }

        guard !matchingIDs.isEmpty else {
            if case .success(let value) = result {
                onEvict?(value)
            }
            return
        }

        if case .success(let value) = result {
            cachedValue = value
        }

        for id in matchingIDs {
            guard let state = waiters[id] else { continue }
            if case .success = result {
                refCount += 1
            }
            switch state {
            case .attached(_, let continuation):
                waiters.removeValue(forKey: id)
                continuation.resume(with: result)
            case .pending:
                waiters[id] = .completed(result)
            case .completed:
                break
            }
        }
    }

    func release() {
        refCount = max(0, refCount - 1)
        if refCount == 0 {
            let previous = cachedValue
            cachedValue = externalValue
            if externalValue == nil, let previous {
                onEvict?(previous)
            }
        }
    }

    func invalidateCurrentIf(_ shouldInvalidate: (Value) -> Bool) {
        var evicted: Value?
        if let ext = externalValue, shouldInvalidate(ext) {
            externalValue = nil
            evicted = ext
        }
        if let cached = cachedValue, shouldInvalidate(cached) {
            cachedValue = nil
            evicted = evicted ?? cached
        }
        if let evicted {
            onEvict?(evicted)
        }
    }

    func evictIfIdle() {
        guard refCount == 0, externalValue == nil, let cached = cachedValue else { return }
        cachedValue = nil
        onEvict?(cached)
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

    private var cohere2NanoANEStorage: Any?
    private var cohere2NanoANERefs = 0
    private var cohere2NanoANELoadTaskStorage: Any?

    private var nemotron35LiteStorage: Any?
    private var nemotron35LiteRefs = 0
    private var nemotron35LiteLoadTaskStorage: Any?

    init(
        parakeetLoader: @escaping @Sendable () async throws -> AsrModels = {
            try await Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                return try AsrModels.loadLocal(from: AsrModels.defaultCacheDirectory(for: .v3), version: .v3)
            }.value
        },
        parakeetUltraLoader: @escaping @Sendable () async throws -> AsrModels = {
            try await Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                return try AsrModels.loadLocal(from: AsrModels.defaultCacheDirectory(for: .ultra), version: .ultra)
            }.value
        },
        vadLoader: @escaping @Sendable () async throws -> VadManager = {
            try await Task.detached(priority: .userInitiated) {
                try await VadManager()
            }.value
        },
        cohere2NanoLoader: (@Sendable () async throws -> CohereTranscribe2Handle)? = nil,
        cohere2LargeLoader: (@Sendable () async throws -> CohereTranscribe2Handle)? = nil
    ) {
        self.parakeetSlot = MeetingSharedResourceSlot(loader: parakeetLoader)
        self.parakeetUltraSlot = MeetingSharedResourceSlot(loader: parakeetUltraLoader)
        self.vadSlot = MeetingSharedResourceSlot(loader: vadLoader)
        let sharedLoadTimeout = Duration.seconds(Int64(ModelDownloadStallPolicy.default.loadTimeoutSeconds))
        self.cohere2NanoSlot = MeetingSharedResourceSlot(
            loadTimeout: sharedLoadTimeout,
            maxInFlightLoads: 2,
            timeoutError: { ModelLoadTimeoutError(modelDisplayName: CohereTranscribe2Adapter.Variant.nano.displayName) },
            inFlightLimitError: {
                CohereTranscribe2LoadError.resourceUnavailable(
                    "Previous \(CohereTranscribe2Adapter.Variant.nano.displayName) load attempts are still finishing in the background. Restart Resonant and try again."
                )
            },
            preferGPULoader: { preferGPU in
                if let cohere2NanoLoader {
                    return try await cohere2NanoLoader()
                }
                return try await MeetingSharedModelStore.loadCohere2Handle(variant: .nano, preferGPU: preferGPU)
            },
            onEvict: { $0.closeAsync() }
        )
        self.cohere2LargeSlot = MeetingSharedResourceSlot(
            loadTimeout: sharedLoadTimeout,
            maxInFlightLoads: 2,
            timeoutError: { ModelLoadTimeoutError(modelDisplayName: CohereTranscribe2Adapter.Variant.large.displayName) },
            inFlightLimitError: {
                CohereTranscribe2LoadError.resourceUnavailable(
                    "Previous \(CohereTranscribe2Adapter.Variant.large.displayName) load attempts are still finishing in the background. Restart Resonant and try again."
                )
            },
            preferGPULoader: { preferGPU in
                if let cohere2LargeLoader {
                    return try await cohere2LargeLoader()
                }
                return try await MeetingSharedModelStore.loadCohere2Handle(variant: .large, preferGPU: preferGPU)
            },
            onEvict: { $0.closeAsync() }
        )
    }

    var activeReferenceCounts: (parakeet: Int, vad: Int, qwen3: Int, cohere: Int) {
        get async {
            let p = await parakeetSlot.currentRefCount
            let v = await vadSlot.currentRefCount
            return (p, v, qwen3Refs, cohereRefs + cohere2NanoANERefs)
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

    func acquireParakeetModelsIfLoaded() async -> AsrModels? {
        await parakeetSlot.acquireIfLoaded()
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

    func acquireParakeetUltraModelsIfLoaded() async -> AsrModels? {
        await parakeetUltraSlot.acquireIfLoaded()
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
    func acquireCohere(
        variant: CohereTranscribeAdapter.Variant = .march2026
    ) async throws -> (CoherePipeline, CoherePipeline.LoadedModels) {
        if let cohere = cachedCohereHandle(for: variant) {
            incrementCohereRefs(for: variant)
            return (cohere.pipeline, cohere.models)
        }
        if let inflight = inflightCohereLoadTask(for: variant) {
            let handle = try await inflight.value
            incrementCohereRefs(for: variant)
            return (handle.pipeline, handle.models)
        }
        let task = Task<CohereHandle, Error> {
            if variant == .transcribe2NanoANE, !CohereTranscribeAdapter.isDownloaded(variant: .transcribe2NanoANE) {
                throw MeetingTranscriptionBackendError.modelNotDownloaded(.cohere2NanoANE)
            }
            let dir = CohereTranscribeAdapter.modelDirectory(for: variant)
            let models = try await CoherePipeline.loadModels(
                encoderDir: dir,
                decoderDir: dir,
                vocabDir: dir,
                model: variant.cohereModel,
                wordTimestamps: variant == .transcribe2NanoANE
            )
            return CohereHandle(pipeline: CoherePipeline(), models: models)
        }
        setCohereLoadTask(task, for: variant)
        do {
            let handle = try await task.value
            setCohereHandle(handle, for: variant)
            incrementCohereRefs(for: variant)
            setCohereLoadTask(nil, for: variant)
            return (handle.pipeline, handle.models)
        } catch {
            setCohereLoadTask(nil, for: variant)
            throw error
        }
    }

    @available(macOS 15, *)
    func releaseCohere(variant: CohereTranscribeAdapter.Variant = .march2026) {
        switch variant {
        case .march2026:
            cohereRefs = max(0, cohereRefs - 1)
            if cohereRefs == 0 {
                cohereStorage = nil
            }
        case .transcribe2NanoANE:
            cohere2NanoANERefs = max(0, cohere2NanoANERefs - 1)
            if cohere2NanoANERefs == 0 {
                cohere2NanoANEStorage = nil
            }
        }
    }

    @available(macOS 15, *)
    private func cachedCohereHandle(for variant: CohereTranscribeAdapter.Variant) -> CohereHandle? {
        switch variant {
        case .march2026: return cohereStorage as? CohereHandle
        case .transcribe2NanoANE: return cohere2NanoANEStorage as? CohereHandle
        }
    }

    @available(macOS 15, *)
    private func setCohereHandle(_ handle: CohereHandle?, for variant: CohereTranscribeAdapter.Variant) {
        switch variant {
        case .march2026: cohereStorage = handle
        case .transcribe2NanoANE: cohere2NanoANEStorage = handle
        }
    }

    @available(macOS 15, *)
    private func inflightCohereLoadTask(for variant: CohereTranscribeAdapter.Variant) -> Task<CohereHandle, Error>? {
        switch variant {
        case .march2026: return cohereLoadTaskStorage as? Task<CohereHandle, Error>
        case .transcribe2NanoANE: return cohere2NanoANELoadTaskStorage as? Task<CohereHandle, Error>
        }
    }

    @available(macOS 15, *)
    private func setCohereLoadTask(_ task: Task<CohereHandle, Error>?, for variant: CohereTranscribeAdapter.Variant) {
        switch variant {
        case .march2026: cohereLoadTaskStorage = task
        case .transcribe2NanoANE: cohere2NanoANELoadTaskStorage = task
        }
    }

    @available(macOS 15, *)
    private func incrementCohereRefs(for variant: CohereTranscribeAdapter.Variant) {
        switch variant {
        case .march2026: cohereRefs += 1
        case .transcribe2NanoANE: cohere2NanoANERefs += 1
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

    /// Evicts any cached weights that have zero active references and no external holder.
    func evictIdleCaches() async {
        await parakeetSlot.evictIfIdle()
        await parakeetUltraSlot.evictIfIdle()
        await vadSlot.evictIfIdle()
        await cohere2NanoSlot.evictIfIdle()
        await cohere2LargeSlot.evictIfIdle()
        if qwen3Refs == 0 {
            qwen3Storage = nil
        }
        if cohereRefs == 0 {
            cohereStorage = nil
        }
        if cohere2NanoANERefs == 0 {
            cohere2NanoANEStorage = nil
        }
        if nemotron35LiteRefs == 0 {
            nemotron35LiteStorage = nil
        }
    }

    func invalidateCohere2(
        variant: CohereTranscribe2Adapter.Variant,
        if predicate: (CohereTranscribe2Handle) -> Bool
    ) async {
        switch variant {
        case .nano: await cohere2NanoSlot.invalidateCurrentIf(predicate)
        case .large: await cohere2LargeSlot.invalidateCurrentIf(predicate)
        }
    }

    func cohere2RefCount(variant: CohereTranscribe2Adapter.Variant) async -> Int {
        switch variant {
        case .nano: await cohere2NanoSlot.currentRefCount
        case .large: await cohere2LargeSlot.currentRefCount
        }
    }

    func isParakeetMeetingBusy(
        variant: FluidAudioAdapter.Variant,
        excludingOwnedReference: Bool
    ) async -> Bool {
        let count: Int
        switch variant {
        case .parakeetV3:
            count = await parakeetSlot.currentRefCount
        case .parakeetUltra:
            count = await parakeetUltraSlot.currentRefCount
        case .bark3Clean:
            return false
        }
        return count > (excludingOwnedReference ? 1 : 0)
    }

    private static func loadCohere2Handle(
        variant: CohereTranscribe2Adapter.Variant,
        preferGPU: Bool = CohereTranscribe2Handle.defaultPreferGPU
    ) async throws -> CohereTranscribe2Handle {
        try await CohereTranscribe2Adapter.loadHandle(
            variant: variant,
            warmUp: true,
            preferGPU: preferGPU && CohereTranscribe2Handle.defaultPreferGPU
        )
    }
}
