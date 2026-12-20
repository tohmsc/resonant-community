import Dispatch
import Foundation
import Observation
import os

enum ModelPreparationState: Equatable {
    case idle
    case downloading(progress: Double)
    case loading
    case ready
    case failed(message: String)

    var isPreparing: Bool {
        switch self {
        case .downloading, .loading:
            return true
        case .idle, .ready, .failed:
            return false
        }
    }

    var notchStatus: (stage: String, progress: Double) {
        switch self {
        case .downloading(let progress):
            return ("Downloading local model...", min(max(progress * 0.8, 0), 0.8))
        case .loading:
            return ("Loading local model...", 0.9)
        case .ready:
            return ("Local model ready", 1)
        case .failed:
            return ("Model failed to load", 0)
        case .idle:
            return ("Preparing local model...", 0)
        }
    }
}

enum ModelRegistryDeleteError: LocalizedError, Equatable {
    case downloadInProgress
    case modelInUse
    case unknownModel(String)

    var errorDescription: String? {
        switch self {
        case .downloadInProgress:
            return "Wait for the current model download to finish before removing files."
        case .modelInUse:
            return "Wait for transcription to finish before removing this model."
        case .unknownModel(let id):
            return "Unknown dictation model \(id)"
        }
    }
}

/// Central registry of available STT models.
/// SettingsManager stores the selected model ID; this resolves it to a live adapter.
@MainActor
@Observable
final class ModelRegistry {

    enum MemoryPressureLevel: Sendable {
        case warning
        case critical
    }

    private static let log = Logger.resonant("ModelRegistry")

    private(set) var all: [any Transcriber]
    private(set) var active: (any Transcriber)?

    // Download state
    var downloadProgress: Double = 0
    var downloadPhase: ModelDownloadProgress.Phase = .preparing
    var isDownloading = false
    var downloadError: String?
    var preparationState: ModelPreparationState = .idle

    /// Staged download state for fetching a non-active model in Settings while
    /// keeping the currently working model active for dictation.
    private(set) var stagedDownloadModelID: String?
    private(set) var stagedDownloadProgress: Double = 0
    private(set) var stagedDownloadPhase: ModelDownloadProgress.Phase = .preparing
    private(set) var stagedDownloadIsLoading = false
    private(set) var stagedDownloadErrorModelID: String?
    private(set) var stagedDownloadError: String?
    private(set) var stagedDownloadFailurePhase: ModelPreparationFailurePhase?

    var isAnyDictationDownloadInFlight: Bool {
        isActivelyDownloadingFiles || stagedDownloadModelID != nil
    }

    var stagedDownloadModel: (any Transcriber)? {
        guard let stagedDownloadModelID else { return nil }
        return all.first { $0.id == stagedDownloadModelID }
    }

    /// True while network files are actively downloading, false when merely loading
    /// an already-downloaded model into memory. Keeps `isDownloading` semantics intact
    /// for progress overlays while allowing users to switch away from a slow local load.
    var isActivelyDownloadingFiles: Bool {
        guard isDownloading else { return false }
        if case .loading = preparationState {
            return false
        }
        return true
    }

    /// User-facing status for the active preparation, or nil when not preparing.
    /// Surfaces the otherwise-silent "connecting / listing files" window so the
    /// UI isn't stuck on a frozen "0%" while the model is actually being fetched.
    var preparationStatusText: String? {
        guard isDownloading else { return nil }
        switch preparationState {
        case .loading:
            return "Loading local model…"
        default:
            return downloadPhase.statusText
        }
    }
    /// The model ID most recently chosen by the user in this session (via
    /// Settings or a persisted switch), so dictation errors can distinguish
    /// a newly chosen downloading model from an ordinary warm-up.
    private(set) var lastUserSelectedModelID: String?
    @ObservationIgnored private(set) var pendingSyncedModelID: String?
    private(set) var activePreparationSource: ModelPreparationSource?
    private(set) var lastFailurePhase: ModelPreparationFailurePhase?
    /// Becomes `true` once a local speech model has loaded and become ready in
    /// this session. Never resets back to `false` on mid-session model switches
    /// so download/loading status overlays remain visible after startup.
    private(set) var hasLoadedLocalModel: Bool
    @ObservationIgnored var onPreparationFinished: (@MainActor (_ completion: ModelPreparationCompletion) -> Void)?
    @ObservationIgnored var onMemoryPressure: (@MainActor (MemoryPressureLevel) -> Void)?
    @ObservationIgnored var canUnloadActiveModelUnderCriticalPressure: (@MainActor () -> Bool)?

    /// True when the active model was explicitly chosen in this session or is
    /// currently being prepared from Settings.
    var isPreparingRecentlyChosenModel: Bool {
        guard let active else { return false }
        return lastUserSelectedModelID == active.id || activePreparationSource == .settings
    }

    private var activePreparationRunID: UUID?
    @ObservationIgnored private var activePreparationTask: Task<Void, Never>?
    @ObservationIgnored private var stagedDownloadRunID: UUID?
    @ObservationIgnored private var stagedDownloadTask: Task<Void, Never>?
    @ObservationIgnored private var activePreparationContinuations: [UUID: CheckedContinuation<Void, Error>] = [:]
    @ObservationIgnored private var activePreparationProgressHandlers: [UUID: @Sendable (String, Double) -> Void] = [:]
    private var modelUseCounts: [String: Int] = [:]
    private let memoryPressureSourceLock = OSAllocatedUnfairLock<DispatchSourceMemoryPressure?>(initialState: nil)
    private let downloadStallPolicy: ModelDownloadStallPolicy
    private let captureAnalytics: (_ event: String, _ properties: [String: Any]) -> Void
    private let monotonicTime: () -> TimeInterval
    private let diskSpaceCheck: (any Transcriber) throws -> Void
    private let waitBeforeDownloadRetry: @Sendable (_ retryNumber: Int) async throws -> Void

    init(
        adapters: [any Transcriber]? = nil,
        downloadStallPolicy: ModelDownloadStallPolicy = .default,
        captureAnalytics: ((_ event: String, _ properties: [String: Any]) -> Void)? = nil,
        monotonicTime: @escaping () -> TimeInterval = {
            ProcessInfo.processInfo.systemUptime
        },
        diskSpaceCheck: ((any Transcriber) throws -> Void)? = nil,
        waitBeforeDownloadRetry: (@Sendable (_ retryNumber: Int) async throws -> Void)? = nil,
        installMemoryPressureMonitor: Bool = true
    ) {
        let adapters = adapters ?? Self.makeDefaultAdapters()
        all = adapters
        active = adapters.first
        hasLoadedLocalModel = adapters.first?.isLoaded ?? false
        self.downloadStallPolicy = downloadStallPolicy
        self.captureAnalytics = captureAnalytics ?? { event, properties in
            AnalyticsManager.shared.capture(event, properties: properties)
        }
        self.monotonicTime = monotonicTime
        self.diskSpaceCheck = diskSpaceCheck ?? { model in
            try Self.ensureDiskSpace(for: model)
        }
        self.waitBeforeDownloadRetry = waitBeforeDownloadRetry ?? { retryNumber in
            try await Task.sleep(for: .seconds(retryNumber == 1 ? 5 : 15))
        }
        if installMemoryPressureMonitor {
            startMemoryPressureMonitor()
        }
    }

    deinit {
        let source = memoryPressureSourceLock.withLock { current -> DispatchSourceMemoryPressure? in
            let existing = current
            current = nil
            return existing
        }
        source?.cancel()
    }

    private func startMemoryPressureMonitor() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let flags = source.data
            let level: MemoryPressureLevel = flags.contains(.critical) ? .critical : .warning
            MainActor.assumeIsolated {
                self.handleMemoryPressure(level)
            }
        }
        memoryPressureSourceLock.withLock { existing in
            existing?.cancel()
            existing = source
        }
        source.resume()
    }

    private static func makeDefaultAdapters() -> [any Transcriber] {
        var adapters: [any Transcriber] = [
            FluidAudioAdapter(variant: .parakeetV3),
            FluidAudioAdapter(variant: .parakeetUltra),
        ]
        #if arch(arm64)
        adapters.append(ParakeetUnifiedAdapter())
        adapters.append(NemotronDictationAdapter())
        adapters.append(NemotronUnifiedAdapter())
        #endif
        if #available(macOS 15, *) {
            adapters.append(FluidAudioAdapter(variant: .bark3Clean))
            adapters.append(NemotronTranscribeLiteAdapter())
            adapters.append(Qwen3AudioAdapter())
            // Cohere ships INT8-on-ANE; the q8 weights need the macOS 15 ANE runtime.
            adapters.append(CohereTranscribeAdapter())
            #if arch(arm64)
            // Cohere Transcribe 2 Nano (CoreML/ANE via FluidAudio 0.18.6): ultra-low ~45 MB RAM on Neural Engine.
            adapters.append(CohereTranscribeAdapter(variant: .transcribe2NanoANE))
            #endif
        }
        // Cohere Transcribe 2 (GGUF via CTranscribe) runs on Metal GPU / CPU on macOS 13+.
        adapters.append(CohereTranscribe2Adapter(variant: .nano))
        adapters.append(CohereTranscribe2Adapter(variant: .large))
        return adapters
    }

    func select(id: String, persistSelection: Bool = true, cancellingDownload: Bool = false) {
        guard !isAnyDictationDownloadInFlight || cancellingDownload else { return }
        guard let match = all.first(where: { $0.id == id }) else { return }
        if active?.id == match.id, isDownloading {
            // Already loading or downloading this exact model; avoid cancelling and restarting it.
            return
        }
        if stagedDownloadModelID != nil, cancellingDownload {
            cancelStagedDownload()
        }
        applySelection(match, persistSelection: persistSelection, startLoadIfNeeded: persistSelection)
    }

    private func applySelection(
        _ match: any Transcriber,
        persistSelection: Bool,
        startLoadIfNeeded: Bool
    ) {
        if isDownloading {
            cancelActivePreparationForSwitch()
        }
        if stagedDownloadErrorModelID == match.id {
            stagedDownloadErrorModelID = nil
            stagedDownloadError = nil
            stagedDownloadFailurePhase = nil
        }
        active = match
        unloadUnusedModels()
        if match.isLoaded {
            hasLoadedLocalModel = true
        }
        preparationState = match.isLoaded ? .ready : .idle
        downloadProgress = match.isDownloaded ? 1 : 0
        downloadError = nil
        lastFailurePhase = nil
        if persistSelection {
            pendingSyncedModelID = nil
            lastUserSelectedModelID = match.id
            SettingsManager.shared.selectedModelId = match.id
            if startLoadIfNeeded, match.isDownloaded, !match.isLoaded {
                Task { [weak self] in
                    guard let self, self.active?.id == match.id else { return }
                    try? await self.prepareActive(source: .settings)
                }
            }
        }
    }

    func availabilityStatus(for model: any Transcriber) -> ModelAvailabilityStatus {
        if stagedDownloadModelID == model.id {
            return stagedDownloadIsLoading
                ? .loading
                : .downloading(progress: min(max(stagedDownloadProgress, 0), 1))
        }
        if stagedDownloadErrorModelID == model.id, let errorMessage = stagedDownloadError {
            return .failed(phase: stagedDownloadFailurePhase ?? .download, message: errorMessage)
        }
        if active?.id == model.id {
            switch preparationState {
            case .downloading(let progress):
                return .downloading(progress: min(max(max(progress, downloadProgress), 0), 1))
            case .loading:
                return .loading
            case .failed(let message):
                return .failed(phase: lastFailurePhase, message: message)
            case .idle, .ready:
                break
            }
        }
        if model.isLoaded {
            return .ready
        }
        if model.isDownloaded || !model.requiresDownload {
            return .downloaded
        }
        return .needsDownload(sizeBytes: model.downloadSizeBytes)
    }

    func bestFallbackModel(
        excluding targetID: String,
        preferredID: String? = nil
    ) -> ModelSwitchFallbackOption? {
        ModelSwitchPolicy.bestFallback(
            from: all.map {
                (
                    id: $0.id,
                    name: $0.displayName,
                    isDownloaded: $0.isDownloaded || !$0.requiresDownload,
                    isLoaded: $0.isLoaded
                )
            },
            excluding: targetID,
            preferredID: preferredID
        )
    }

    func assessSwitch(
        to id: String,
        preferredFallbackID: String? = nil
    ) -> ModelSwitchAssessment {
        guard let match = all.first(where: { $0.id == id }) else {
            return .unknown
        }
        let cleanName = ModelSwitchPolicy.cleanName(match.displayName)
        let fallback = bestFallbackModel(excluding: id, preferredID: preferredFallbackID ?? active?.id)

        if stagedDownloadModelID == id {
            return .alreadyPreparing(
                id: id,
                name: cleanName,
                isDownloading: !stagedDownloadIsLoading,
                progress: stagedDownloadIsLoading ? nil : stagedDownloadProgress
            )
        }
        if active?.id == id {
            if match.isLoaded {
                return .alreadyActiveReady
            }
            if preparationState.isPreparing {
                return .alreadyPreparing(
                    id: id,
                    name: cleanName,
                    isDownloading: isActivelyDownloadingFiles,
                    progress: isActivelyDownloadingFiles ? downloadProgress : nil
                )
            }
        }

        if match.isLoaded {
            return .instantReady(id: id, name: cleanName)
        }
        if match.isDownloaded || !match.requiresDownload {
            return .needsWarmLoad(id: id, name: cleanName, fallback: fallback)
        }
        do {
            try diskSpaceCheck(match)
        } catch {
            return .insufficientDiskSpace(
                id: id,
                name: cleanName,
                message: error.localizedDescription,
                fallback: fallback
            )
        }
        return .needsDownload(
            id: id,
            name: cleanName,
            sizeBytes: match.downloadSizeBytes,
            sizeLabel: ModelSwitchPolicy.formattedSize(bytes: match.downloadSizeBytes),
            fallback: fallback
        )
    }

    private func cancelActivePreparationForSwitch() {
        let oldTask = activePreparationTask
        let continuations = activePreparationContinuations
        activePreparationRunID = nil
        activePreparationSource = nil
        activePreparationTask = nil
        activePreparationProgressHandlers.removeAll()
        activePreparationContinuations.removeAll()
        isDownloading = false
        oldTask?.cancel()
        for continuation in continuations.values {
            continuation.resume(throwing: CancellationError())
        }
    }

    /// Pin a model for an entire decode/recovery operation, including awaits
    /// and extra segment passes. Changing the selection must not evict it in
    /// the middle of that operation.
    func retainForUse(_ model: any Transcriber) {
        modelUseCounts[model.id, default: 0] += 1
    }

    func releaseAfterUse(_ model: any Transcriber) {
        let remaining = max(0, modelUseCounts[model.id, default: 0] - 1)
        modelUseCounts[model.id] = remaining == 0 ? nil : remaining
        unloadUnusedModels()
    }

    func isInUse(id: String) -> Bool {
        modelUseCounts[id, default: 0] > 0
    }

    /// Unload and delete cached weights for a dictation model when idle.
    func deleteDownloadedModel(id: String, persistFallbackSelection: Bool = false) throws {
        guard !isDownloading, stagedDownloadModelID == nil else { throw ModelRegistryDeleteError.downloadInProgress }
        guard let model = all.first(where: { $0.id == id }) else {
            throw ModelRegistryDeleteError.unknownModel(id)
        }
        guard !isInUse(id: id) else { throw ModelRegistryDeleteError.modelInUse }
        model.unload()
        model.purgeDownloadedModel()
        if stagedDownloadErrorModelID == id {
            stagedDownloadErrorModelID = nil
            stagedDownloadError = nil
            stagedDownloadFailurePhase = nil
        }
        if active?.id == id {
            if let fallback = bestFallbackModel(excluding: id),
               let fallbackModel = all.first(where: { $0.id == fallback.id }) {
                applySelection(fallbackModel, persistSelection: persistFallbackSelection, startLoadIfNeeded: false)
            } else {
                preparationState = .idle
                downloadProgress = 0
                downloadError = nil
                lastFailurePhase = nil
            }
        }
        if lastUserSelectedModelID == id {
            lastUserSelectedModelID = nil
        }
    }

    func cancelStagedDownload() {
        let task = stagedDownloadTask
        stagedDownloadRunID = nil
        stagedDownloadTask = nil
        stagedDownloadModelID = nil
        stagedDownloadIsLoading = false
        stagedDownloadProgress = 0
        stagedDownloadPhase = .preparing
        task?.cancel()
        unloadUnusedModels()
    }

    func applySyncedModelSelection(_ modelID: String, persistSelection: Bool = true) {
        guard all.contains(where: { $0.id == modelID }) else { return }
        guard lastUserSelectedModelID == nil else {
            pendingSyncedModelID = nil
            return
        }
        if isAnyDictationDownloadInFlight || isDownloading {
            pendingSyncedModelID = modelID
            return
        }
        pendingSyncedModelID = nil
        select(id: modelID, persistSelection: persistSelection)
    }

    func consumePendingSyncedModelSelectionIfReady(
        after completion: ModelPreparationCompletion,
        persistSelection: Bool = true
    ) {
        guard let pendingID = pendingSyncedModelID,
              !isAnyDictationDownloadInFlight,
              !isDownloading else {
            return
        }
        pendingSyncedModelID = nil
        guard completion.source != .settings,
              lastUserSelectedModelID == nil,
              all.contains(where: { $0.id == pendingID }) else {
            return
        }
        select(id: pendingID, persistSelection: persistSelection)
    }

    /// Downloads a non-active dictation model in the background while keeping
    /// the current working model loaded, switching and warming the new model
    /// only after download verification and loading both succeed.
    @discardableResult
    func startStagedDownloadAndSwitch(
        id: String,
        source: ModelPreparationSource = .settings,
        persistSelection: Bool = true
    ) -> Bool {
        guard !isAnyDictationDownloadInFlight else { return false }
        guard let target = all.first(where: { $0.id == id }) else { return false }
        let hasWorkingActive = active.map { $0.isLoaded || $0.isDownloaded } ?? false
        if active?.id == id || !hasWorkingActive {
            if active?.id != id {
                applySelection(target, persistSelection: persistSelection, startLoadIfNeeded: false)
            }
            return ensureActivePreparationStarted(source: source)
        }
        if persistSelection {
            pendingSyncedModelID = nil
        }
        let runID = UUID()
        let startedAt = monotonicTime()
        stagedDownloadRunID = runID
        stagedDownloadModelID = target.id
        stagedDownloadIsLoading = target.isDownloaded
        stagedDownloadProgress = target.isDownloaded ? 1 : 0
        stagedDownloadPhase = .preparing
        stagedDownloadErrorModelID = nil
        stagedDownloadError = nil
        stagedDownloadFailurePhase = nil
        captureAnalytics(
            ModelPreparationTelemetry.Event.started.rawValue,
            ModelPreparationTelemetry.properties(
                modelID: target.id,
                source: source,
                phase: target.isDownloaded ? "load" : "download",
                downloadRequired: !target.isDownloaded
            )
        )
        stagedDownloadTask = Task { @MainActor [weak self] in
            await self?.runStagedDownload(
                runID: runID,
                target: target,
                source: source,
                startedAt: startedAt,
                persistSelection: persistSelection
            )
        }
        return true
    }

    private func unloadUnusedModels() {
        for model in all where model.id != active?.id
            && model.id != stagedDownloadModelID
            && modelUseCounts[model.id, default: 0] == 0 && model.hasHeldResources {
            model.unload()
        }
    }

    func handleMemoryPressure(_ level: MemoryPressureLevel) {
        unloadUnusedModels()
        onMemoryPressure?(level)
        guard level == .critical,
              let active,
              active.isLoaded,
              active.downloadSizeBytes >= 1_000_000_000,
              !isInUse(id: active.id),
              !isDownloading,
              !isAnyDictationDownloadInFlight,
              (canUnloadActiveModelUnderCriticalPressure?() ?? true) else {
            return
        }
        Self.log.notice("Unloading idle large model \(active.id, privacy: .public) under critical memory pressure")
        active.unload()
        preparationState = .idle
    }

    /// Synchronously reserves and starts an active model preparation task if none
    /// is already running and the active model isn't loaded yet. Returns `true`
    /// when preparation is now in flight (either already running or freshly started).
    @discardableResult
    func ensureActivePreparationStarted(source: ModelPreparationSource = .unknown) -> Bool {
        if activePreparationRunID != nil, activePreparationTask != nil {
            return true
        }
        guard let model = active else { return false }
        if model.isLoaded {
            hasLoadedLocalModel = true
            preparationState = .ready
            return false
        }
        _ = beginActivePreparation(model: model, source: source)
        return true
    }

    /// Load the active model. Downloads first if needed.
    /// Heavy work (CoreML compilation) runs on a detached task so the main actor stays responsive.
    /// - Parameters:
    ///   - source: Telemetry trigger source.
    ///   - joinInFlight: When `true`, concurrent callers await the active preparation
    ///     (and receive its progress updates / terminal outcome) rather than returning early.
    ///   - onProgress: Called with (stage description, progress 0…1) as loading advances.
    func prepareActive(
        source: ModelPreparationSource = .unknown,
        joinInFlight: Bool = false,
        onProgress: (@Sendable (String, Double) -> Void)? = nil
    ) async throws {
        if let existingRunID = activePreparationRunID, activePreparationTask != nil {
            guard joinInFlight else { return }
            try await awaitPreparationWaiter(runID: existingRunID, onProgress: onProgress)
            return
        }
        try Task.checkCancellation()
        guard let model = active else { return }
        if model.isLoaded {
            hasLoadedLocalModel = true
            preparationState = .ready
            return
        }

        let runID = beginActivePreparation(model: model, source: source)
        try await awaitPreparationWaiter(runID: runID, onProgress: onProgress)
    }

    private func beginActivePreparation(
        model: any Transcriber,
        source: ModelPreparationSource
    ) -> UUID {
        let runID = UUID()
        let startedAt = monotonicTime()
        let downloadRequired = !model.isDownloaded
        let initialPhase = downloadRequired ? "download" : "load"
        activePreparationRunID = runID
        activePreparationSource = source
        if source == .settings && downloadRequired {
            lastUserSelectedModelID = model.id
        }
        isDownloading = true
        preparationState = model.isDownloaded ? .loading : .downloading(progress: 0)
        downloadProgress = model.isDownloaded ? 1 : 0
        downloadPhase = .preparing
        downloadError = nil
        lastFailurePhase = nil
        captureAnalytics(
            ModelPreparationTelemetry.Event.started.rawValue,
            ModelPreparationTelemetry.properties(
                modelID: model.id,
                source: source,
                phase: initialPhase,
                downloadRequired: downloadRequired
            )
        )
        activePreparationTask = Task { @MainActor [weak self] in
            await self?.runPreparation(
                runID: runID,
                model: model,
                source: source,
                startedAt: startedAt,
                downloadRequired: downloadRequired
            )
        }
        return runID
    }

    private func awaitPreparationWaiter(
        runID: UUID,
        onProgress: (@Sendable (String, Double) -> Void)?
    ) async throws {
        let waiterID = UUID()
        if let onProgress {
            activePreparationProgressHandlers[waiterID] = onProgress
        }
        defer {
            activePreparationProgressHandlers.removeValue(forKey: waiterID)
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard activePreparationRunID == runID, activePreparationTask != nil else {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else if let downloadError, case .failed = preparationState {
                        continuation.resume(throwing: TranscriberError.downloadFailed(downloadError))
                    } else {
                        continuation.resume(returning: ())
                    }
                    return
                }
                if Task.isCancelled {
                    activePreparationContinuations[waiterID] = continuation
                    cancelPreparationWaiter(waiterID: waiterID, runID: runID)
                    return
                }
                activePreparationContinuations[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPreparationWaiter(waiterID: waiterID, runID: runID)
            }
        }
    }

    private func cancelPreparationWaiter(waiterID: UUID, runID: UUID) {
        activePreparationProgressHandlers.removeValue(forKey: waiterID)
        guard activePreparationContinuations[waiterID] != nil else { return }
        if activePreparationContinuations.count == 1,
           activePreparationRunID == runID,
           let task = activePreparationTask {
            // Sole remaining waiter: cancel the underlying preparation and let
            // `runPreparation` resume this waiter once telemetry and cleanup finish.
            task.cancel()
            return
        }
        if let continuation = activePreparationContinuations.removeValue(forKey: waiterID) {
            continuation.resume(throwing: CancellationError())
        }
    }

    private func broadcastPreparationProgress(runID: UUID, stage: String, progress: Double) {
        guard activePreparationRunID == runID else { return }
        for handler in activePreparationProgressHandlers.values {
            handler(stage, progress)
        }
    }

    private func finishPreparation(
        runID: UUID,
        result: Result<Void, Error>,
        completion: ModelPreparationCompletion? = nil
    ) {
        if activePreparationRunID == runID {
            isDownloading = false
            activePreparationRunID = nil
            activePreparationSource = nil
            activePreparationTask = nil
            activePreparationProgressHandlers.removeAll()
            let continuations = activePreparationContinuations
            activePreparationContinuations.removeAll()
            for continuation in continuations.values {
                continuation.resume(with: result)
            }
        }
        if let completion {
            onPreparationFinished?(completion)
        }
    }

    private func downloadModelWithRetries(
        model: any Transcriber,
        priorInvocationCount: Int = 0,
        isStillActive: @escaping @MainActor () -> Bool,
        onAttemptStarted: @escaping @MainActor () -> Void,
        onProgressUpdate: @escaping @MainActor (ModelDownloadProgress) -> Void,
        onRetryScheduled: @escaping @MainActor (Int) -> Void
    ) async throws {
        var invocationCount = 0
        var retryCount = 0
        while true {
            guard isStillActive() else {
                throw CancellationError()
            }
            SentryManager.shared.downloadStart(modelId: model.id)
            invocationCount += 1
            onAttemptStarted()
            do {
                try await runModelDownloadWithStallTimeout(
                    modelDisplayName: model.displayName,
                    policy: downloadStallPolicy
                ) { markProgress in
                    try await model.download { update in
                        markProgress(update.phase)
                        Task { @MainActor in
                            guard isStillActive() else { return }
                            onProgressUpdate(update)
                        }
                    }
                }
                SentryManager.shared.downloadComplete(modelId: model.id)
                guard model.isDownloaded else {
                    throw ModelIncompleteDownloadError(modelDisplayName: model.displayName)
                }
                return
            } catch let error as CancellationError {
                throw error
            } catch let error as ModelDownloadStallError {
                // A stall already burned its full silence budget with zero
                // progress — surface it now; retry / hotkey recovery owns it.
                SentryManager.shared.downloadError(modelId: model.id, error: error)
                throw error
            } catch {
                // One transient 429/503 or dropped connection must not fail
                // the whole install; completed files are skipped on retry.
                SentryManager.shared.downloadError(modelId: model.id, error: error)
                guard priorInvocationCount + invocationCount < 3 else { throw error }
                retryCount += 1
                onRetryScheduled(retryCount)
                try await waitBeforeDownloadRetry(retryCount)
            }
        }
    }

    private func recordPreparationFailure(
        model: any Transcriber,
        source: ModelPreparationSource,
        phase: String,
        downloadRequired: Bool,
        didInvokeDownload: Bool,
        startedAt: TimeInterval,
        downloadRetryCount: Int,
        invocationCount: Int,
        didAttemptRecovery: Bool,
        error: Error,
        wasCancelled: Bool
    ) {
        if !wasCancelled {
            SentryManager.shared.modelError(modelId: model.id, error: error)
            SentryManager.shared.captureException(error, context: [
                "model_id": model.id,
                "phase": phase,
                "download_attempts": invocationCount
            ])
        }
        captureAnalytics(
            ModelPreparationTelemetry.Event.failed.rawValue,
            ModelPreparationTelemetry.properties(
                modelID: model.id,
                source: source,
                phase: phase,
                downloadRequired: downloadRequired,
                additional: [
                    "download_performed": didInvokeDownload,
                    "duration_ms": elapsedMilliseconds(since: startedAt),
                    "download_retry_count": downloadRetryCount,
                    "recovery_used": didAttemptRecovery,
                    "error_kind": ModelPreparationTelemetry.failureKind(for: error),
                ]
            )
        )
    }

    private func shouldPreserveCacheOnLoadError(
        _ error: Error,
        for model: any Transcriber
    ) async throws -> Bool {
        try Task.checkCancellation()
        if error is CancellationError {
            throw error
        }
        if error is ModelLoadTimeoutError, model.preservesVerifiedDownloadOnLoadTimeout {
            return true
        }
        if let cohereError = error as? CohereTranscribe2LoadError,
           case .resourceUnavailable = cohereError {
            return true
        }
        let integrity = try await model.verifyDownloadedIntegrity()
        try Task.checkCancellation()
        switch integrity {
        case .verified, .unverifiable:
            return true
        case .corrupt, .noManifest:
            return false
        }
    }

    private func runStagedDownload(
        runID: UUID,
        target: any Transcriber,
        source: ModelPreparationSource,
        startedAt: TimeInterval,
        persistSelection: Bool
    ) async {
        let downloadRequired = !target.isDownloaded
        let isStillActive: @MainActor () -> Bool = { [weak self] in
            guard let self, self.stagedDownloadRunID == runID, !Task.isCancelled else { return false }
            return true
        }
        var phase = downloadRequired ? "download" : "load"
        var didAttemptRecovery = false
        var didInvokeDownload = false
        var invocationCount = 0
        var retryCount = 0
        do {
            while true {
                guard stagedDownloadRunID == runID, !Task.isCancelled else {
                    throw CancellationError()
                }
                if !target.isDownloaded {
                    phase = "download"
                    stagedDownloadIsLoading = false
                    try diskSpaceCheck(target)
                    didInvokeDownload = true
                    try await downloadModelWithRetries(
                        model: target,
                        priorInvocationCount: invocationCount,
                        isStillActive: isStillActive,
                        onAttemptStarted: { invocationCount += 1 },
                        onProgressUpdate: { [weak self] update in
                            guard let self, self.stagedDownloadRunID == runID else { return }
                            self.stagedDownloadPhase = update.phase
                            self.stagedDownloadProgress = update.fraction
                        },
                        onRetryScheduled: { _ in retryCount += 1 }
                    )
                }
                guard stagedDownloadRunID == runID, !Task.isCancelled else {
                    throw CancellationError()
                }
                phase = "load"
                stagedDownloadIsLoading = true
                stagedDownloadProgress = 1
                SentryManager.shared.modelLoad(modelId: target.id)
                do {
                    if !target.isLoaded {
                        try await runModelLoadWithTimeout(
                            modelDisplayName: target.displayName,
                            timeoutSeconds: downloadStallPolicy.loadTimeoutSeconds,
                            drainGraceSeconds: downloadStallPolicy.loadDrainGraceSeconds
                        ) {
                            try await target.load()
                        }
                    }
                    guard stagedDownloadRunID == runID, !Task.isCancelled else {
                        if active?.id != target.id && !isInUse(id: target.id) {
                            target.unload()
                        }
                        throw CancellationError()
                    }
                    break
                } catch {
                    if Task.isCancelled || error is CancellationError || stagedDownloadRunID != runID {
                        if active?.id != target.id && !isInUse(id: target.id) {
                            target.unload()
                        }
                        throw (error is CancellationError) ? error : CancellationError()
                    }
                    if try await shouldPreserveCacheOnLoadError(error, for: target) {
                        if active?.id != target.id && !isInUse(id: target.id) {
                            target.unload()
                        }
                        throw error
                    }
                    guard stagedDownloadRunID == runID, !Task.isCancelled else {
                        if active?.id != target.id && !isInUse(id: target.id) {
                            target.unload()
                        }
                        throw CancellationError()
                    }
                    guard !didAttemptRecovery else {
                        if active?.id != target.id && !isInUse(id: target.id) {
                            target.unload()
                        }
                        throw error
                    }
                    didAttemptRecovery = true
                    phase = "download"
                    target.purgeDownloadedModel()
                    stagedDownloadIsLoading = false
                    stagedDownloadProgress = 0
                    stagedDownloadPhase = .preparing
                    continue
                }
            }

            stagedDownloadModelID = nil
            stagedDownloadIsLoading = false
            stagedDownloadProgress = 0
            stagedDownloadPhase = .preparing
            stagedDownloadTask = nil
            stagedDownloadRunID = nil

            applySelection(target, persistSelection: persistSelection, startLoadIfNeeded: false)
            hasLoadedLocalModel = true
            preparationState = .ready
            SentryManager.shared.modelReady(modelId: target.id)
            captureAnalytics(
                ModelPreparationTelemetry.Event.succeeded.rawValue,
                ModelPreparationTelemetry.properties(
                    modelID: target.id,
                    source: source,
                    phase: phase,
                    downloadRequired: downloadRequired,
                    additional: [
                        "download_performed": didInvokeDownload,
                        "duration_ms": elapsedMilliseconds(since: startedAt),
                        "download_retry_count": retryCount,
                        "recovery_used": didAttemptRecovery,
                    ]
                )
            )
            let completion = ModelPreparationCompletion(
                modelID: target.id,
                modelDisplayName: target.displayName,
                source: source,
                didDownload: didInvokeDownload,
                wasCancelled: false,
                failedPhase: nil,
                errorMessage: nil
            )
            onPreparationFinished?(completion)
        } catch {
            let wasCancelled = AnalyticsEventSanitizer.isCancellation(error)
            if active?.id != target.id && !isInUse(id: target.id) {
                target.unload()
            }
            recordPreparationFailure(
                model: target,
                source: source,
                phase: phase,
                downloadRequired: downloadRequired,
                didInvokeDownload: didInvokeDownload,
                startedAt: startedAt,
                downloadRetryCount: retryCount,
                invocationCount: invocationCount,
                didAttemptRecovery: didAttemptRecovery,
                error: error,
                wasCancelled: wasCancelled
            )
            let failedPhase: ModelPreparationFailurePhase? = wasCancelled
                ? nil
                : (phase == "load" ? .load : .download)
            if stagedDownloadRunID == runID {
                stagedDownloadModelID = nil
                stagedDownloadIsLoading = false
                stagedDownloadProgress = 0
                stagedDownloadPhase = .preparing
                stagedDownloadTask = nil
                stagedDownloadRunID = nil
                if !wasCancelled {
                    stagedDownloadErrorModelID = target.id
                    stagedDownloadError = error.localizedDescription
                    stagedDownloadFailurePhase = failedPhase
                }
            }
            let completion = ModelPreparationCompletion(
                modelID: target.id,
                modelDisplayName: target.displayName,
                source: source,
                didDownload: didInvokeDownload,
                wasCancelled: wasCancelled,
                failedPhase: failedPhase,
                errorMessage: error.localizedDescription
            )
            onPreparationFinished?(completion)
        }
    }

    private func runPreparation(
        runID: UUID,
        model: any Transcriber,
        source: ModelPreparationSource,
        startedAt: TimeInterval,
        downloadRequired: Bool
    ) async {
        var phase = downloadRequired ? "download" : "load"
        var didAttemptRecovery = false
        var didInvokeDownload = false
        var downloadInvocationCount = 0
        var downloadRetryCount = 0

        do {
            while true {
                guard activePreparationRunID == runID else {
                    throw CancellationError()
                }
                if !model.isDownloaded {
                    phase = "download"
                    preparationState = .downloading(progress: downloadProgress)
                    try diskSpaceCheck(model)
                    didInvokeDownload = true
                    try await downloadModelWithRetries(
                        model: model,
                        priorInvocationCount: downloadInvocationCount,
                        isStillActive: { [weak self] in
                            guard let self, self.activePreparationRunID == runID else { return false }
                            return !Task.isCancelled
                        },
                        onAttemptStarted: { downloadInvocationCount += 1 },
                        onProgressUpdate: { [weak self] update in
                            guard let self,
                                  self.activePreparationRunID == runID,
                                  case .downloading = self.preparationState else { return }
                            self.downloadPhase = update.phase
                            self.downloadProgress = update.fraction
                            self.preparationState = .downloading(progress: update.fraction)
                            self.broadcastPreparationProgress(
                                runID: runID,
                                stage: update.phase.statusText,
                                progress: update.fraction * 0.8
                            )
                        },
                        onRetryScheduled: { [weak self] _ in
                            downloadRetryCount += 1
                            guard let self else { return }
                            self.broadcastPreparationProgress(
                                runID: runID,
                                stage: "Retrying download…",
                                progress: self.downloadProgress * 0.8
                            )
                        }
                    )
                }
                guard activePreparationRunID == runID else {
                    throw CancellationError()
                }
                phase = "load"
                SentryManager.shared.modelLoad(modelId: model.id)
                preparationState = .loading
                broadcastPreparationProgress(
                    runID: runID,
                    stage: "Loading local model…",
                    progress: 0.9
                )
                do {
                    if !model.isLoaded {
                        try await runModelLoadWithTimeout(
                            modelDisplayName: model.displayName,
                            timeoutSeconds: downloadStallPolicy.loadTimeoutSeconds,
                            drainGraceSeconds: downloadStallPolicy.loadDrainGraceSeconds
                        ) {
                            try await model.load()
                        }
                    }
                    guard activePreparationRunID == runID else {
                        throw CancellationError()
                    }
                    hasLoadedLocalModel = true
                    preparationState = .ready
                    SentryManager.shared.modelReady(modelId: model.id)
                    break
                } catch {
                    if Task.isCancelled || error is CancellationError || activePreparationRunID != runID {
                        throw (error is CancellationError) ? error : CancellationError()
                    }
                    if try await shouldPreserveCacheOnLoadError(error, for: model) {
                        throw error
                    }
                    guard activePreparationRunID == runID, !Task.isCancelled else {
                        throw CancellationError()
                    }
                    guard !didAttemptRecovery else {
                        throw error
                    }
                    didAttemptRecovery = true
                    phase = "download"
                    model.purgeDownloadedModel()
                    downloadProgress = 0
                    downloadPhase = .preparing
                    downloadError = nil
                    preparationState = .downloading(progress: 0)
                    broadcastPreparationProgress(
                        runID: runID,
                        stage: "Downloading local model…",
                        progress: 0
                    )
                    continue
                }
            }
            captureAnalytics(
                ModelPreparationTelemetry.Event.succeeded.rawValue,
                ModelPreparationTelemetry.properties(
                    modelID: model.id,
                    source: source,
                    phase: phase,
                    downloadRequired: downloadRequired,
                    additional: [
                        "download_performed": didInvokeDownload,
                        "duration_ms": elapsedMilliseconds(since: startedAt),
                        "download_retry_count": downloadRetryCount,
                        "recovery_used": didAttemptRecovery,
                    ]
                )
            )
            let completion = ModelPreparationCompletion(
                modelID: model.id,
                modelDisplayName: model.displayName,
                source: source,
                didDownload: didInvokeDownload,
                wasCancelled: false,
                failedPhase: nil,
                errorMessage: nil
            )
            finishPreparation(runID: runID, result: .success(()), completion: completion)
        } catch {
            let wasCancelled = AnalyticsEventSanitizer.isCancellation(error)
            recordPreparationFailure(
                model: model,
                source: source,
                phase: phase,
                downloadRequired: downloadRequired,
                didInvokeDownload: didInvokeDownload,
                startedAt: startedAt,
                downloadRetryCount: downloadRetryCount,
                invocationCount: downloadInvocationCount,
                didAttemptRecovery: didAttemptRecovery,
                error: error,
                wasCancelled: wasCancelled
            )
            let failedPhase: ModelPreparationFailurePhase? = wasCancelled
                ? nil
                : (phase == "load" ? .load : .download)
            if activePreparationRunID == runID {
                lastFailurePhase = failedPhase
                downloadError = error.localizedDescription
                preparationState = .failed(message: error.localizedDescription)
            }
            let completion = ModelPreparationCompletion(
                modelID: model.id,
                modelDisplayName: model.displayName,
                source: source,
                didDownload: didInvokeDownload,
                wasCancelled: wasCancelled,
                failedPhase: failedPhase,
                errorMessage: error.localizedDescription
            )
            finishPreparation(runID: runID, result: .failure(error), completion: completion)
        }
    }

    private func elapsedMilliseconds(since startedAt: TimeInterval) -> Int {
        max(0, Int((monotonicTime() - startedAt) * 1_000))
    }

    var activeIsReady: Bool { active?.isLoaded ?? false }

    /// Refreshes `hasLoadedLocalModel` if a transcriber self-loaded outside
    /// `prepareActive` (e.g., via a direct `transcribe` call).
    func noteModelLoadedIfReady(_ model: (any Transcriber)? = nil) {
        let target = model ?? active
        if target?.isLoaded == true, !hasLoadedLocalModel {
            hasLoadedLocalModel = true
        }
    }

    /// A 500 MB download onto a nearly-full disk fails with a raw Cocoa error
    /// and, worse, the load-phase self-heal then churns the same 500 MB
    /// forever. Refuse up front with copy the user can act on.
    private static func ensureDiskSpace(for model: any Transcriber) throws {
        let headroomBytes: Int64 = 300_000_000
        let supportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        guard let supportURL,
              let values = try? supportURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let available = values.volumeAvailableCapacityForImportantUsage
        else {
            return  // Capacity unknowable — don't block the install on it.
        }
        let remaining = max(0, model.downloadSizeBytes - model.onDiskCacheBytes)
        let required = remaining + headroomBytes
        if available < required {
            let neededGB = Double(required) / 1_000_000_000
            throw ModelDiskCapacityError(message: String(
                format: "Not enough free disk space — about %.1f GB is needed. Free up space, then retry.",
                neededGB
            ))
        }
    }
}

struct ModelDownloadStallPolicy: Sendable {
    /// Stall budget for the byte-transfer phase, where the backend emits a
    /// progress tick per downloaded chunk. Silence here really does mean a
    /// hung transfer.
    let downloadTimeoutSeconds: TimeInterval
    /// Stall budget for the preparing (connecting / file-listing) and finalizing
    /// phases. The backend makes several sequential HuggingFace API calls while
    /// listing files and emits no progress in between, so this window is silent
    /// by design — a slow or rate-limited listing must not be misread as a hung
    /// download. Hence a far more generous budget than the byte-transfer phase.
    let preparingTimeoutSeconds: TimeInterval
    let pollIntervalNanoseconds: UInt64
    let loadTimeoutSeconds: TimeInterval
    /// How long the load watchdog waits for the abandoned load task to actually
    /// stop after the deadline fires. The caller's recovery purges and re-fetches
    /// the same cache directory, so control must not return while the load — which
    /// can itself download and write files — is still running.
    let loadDrainGraceSeconds: TimeInterval

    init(
        downloadTimeoutSeconds: TimeInterval,
        preparingTimeoutSeconds: TimeInterval,
        pollIntervalNanoseconds: UInt64,
        loadTimeoutSeconds: TimeInterval,
        loadDrainGraceSeconds: TimeInterval = 15
    ) {
        self.downloadTimeoutSeconds = downloadTimeoutSeconds
        self.preparingTimeoutSeconds = preparingTimeoutSeconds
        self.pollIntervalNanoseconds = pollIntervalNanoseconds
        self.loadTimeoutSeconds = loadTimeoutSeconds
        self.loadDrainGraceSeconds = loadDrainGraceSeconds
    }

    static let `default` = ModelDownloadStallPolicy(
        downloadTimeoutSeconds: 120,
        preparingTimeoutSeconds: 300,
        pollIntervalNanoseconds: 250_000_000,
        loadTimeoutSeconds: 240
    )

    func timeoutSeconds(for phase: ModelDownloadProgress.Phase) -> TimeInterval {
        switch phase {
        case .downloading:
            return downloadTimeoutSeconds
        case .preparing, .finalizing:
            return preparingTimeoutSeconds
        }
    }
}

struct ModelDownloadStallError: LocalizedError {
    let modelDisplayName: String
    let timeoutSeconds: TimeInterval

    var errorDescription: String? {
        "\(modelDisplayName) download made no progress for \(Int(timeoutSeconds)) seconds. Try again."
    }
}

private final class ModelDownloadActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var lastProgressAt = Date()
    // Until the first tick arrives the backend is contacting the host and
    // listing files, so treat the initial phase as `.preparing`.
    private var phase: ModelDownloadProgress.Phase = .preparing

    func markProgress(phase: ModelDownloadProgress.Phase) {
        lock.withLock {
            lastProgressAt = Date()
            self.phase = phase
        }
    }

    /// The current phase if it has exceeded its (phase-specific) stall budget,
    /// otherwise nil.
    func stalledPhase(policy: ModelDownloadStallPolicy) -> ModelDownloadProgress.Phase? {
        lock.withLock {
            let elapsed = Date().timeIntervalSince(lastProgressAt)
            return elapsed >= policy.timeoutSeconds(for: phase) ? phase : nil
        }
    }
}

private final class ModelDownloadCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?

    func finish(_ result: Result<Void, Error>) {
        lock.withLock {
            guard self.result == nil else { return }
            self.result = result
        }
    }

    func currentResult() -> Result<Void, Error>? {
        lock.withLock {
            result
        }
    }
}

struct ModelLoadTimeoutError: LocalizedError {
    let modelDisplayName: String

    var errorDescription: String? {
        "\(modelDisplayName) is taking too long to load. Try again."
    }
}

struct ModelDiskCapacityError: LocalizedError {
    let message: String

    var errorDescription: String? { message }
}

struct ModelIncompleteDownloadError: LocalizedError {
    let modelDisplayName: String

    var errorDescription: String? {
        "\(modelDisplayName) files are incomplete."
    }
}

private func runModelDownloadWithStallTimeout(
    modelDisplayName: String,
    policy: ModelDownloadStallPolicy,
    operation: @escaping @Sendable (_ markProgress: @escaping @Sendable (ModelDownloadProgress.Phase) -> Void) async throws -> Void
) async throws {
    let activity = ModelDownloadActivity()
    let completion = ModelDownloadCompletion()
    let downloadTask = Task.detached(priority: .userInitiated) {
        do {
            try Task.checkCancellation()
            try await operation { phase in
                activity.markProgress(phase: phase)
            }
            completion.finish(.success(()))
        } catch {
            completion.finish(.failure(error))
        }
    }
    defer { downloadTask.cancel() }

    while true {
        if let result = completion.currentResult() {
            try result.get()
            return
        }

        if let stalledPhase = activity.stalledPhase(policy: policy) {
            throw ModelDownloadStallError(
                modelDisplayName: modelDisplayName,
                timeoutSeconds: policy.timeoutSeconds(for: stalledPhase)
            )
        }

        try await Task.sleep(nanoseconds: policy.pollIntervalNanoseconds)
    }
}

// Deliberately NOT a task group: a group cannot exit until every child
// finishes, and a child awaiting a load that ignores cancellation (CoreML
// compilation, or `Task.value`, which never throws on waiter cancellation)
// would block the timeout from ever propagating — the watchdog itself would
// hang. Mirror the download watchdog instead: poll a first-wins completion
// box and, at the deadline, cancel the load task and drain it for a bounded
// grace period so no writer outlives the call.
private func runModelLoadWithTimeout(
    modelDisplayName: String,
    timeoutSeconds: TimeInterval,
    drainGraceSeconds: TimeInterval,
    operation: @escaping @Sendable () async throws -> Void
) async throws {
    let completion = ModelDownloadCompletion()
    let loadTask = Task.detached(priority: .userInitiated) {
        do {
            try await operation()
            completion.finish(.success(()))
        } catch {
            completion.finish(.failure(error))
        }
    }
    defer { loadTask.cancel() }

    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while true {
        if let result = completion.currentResult() {
            try result.get()
            return
        }
        if Date() >= deadline {
            // The abandoned load may still be writing into the model cache —
            // FluidAudio's load re-downloads whatever is missing — while the
            // caller's recovery purges that same directory and starts a fresh
            // download into it. Stop the load and wait for it to actually
            // terminate before handing back control.
            loadTask.cancel()
            let graceDeadline = Date().addingTimeInterval(drainGraceSeconds)
            while completion.currentResult() == nil, !Task.isCancelled, Date() < graceDeadline {
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            // A load that finished anyway during the drain is a real success;
            // reporting a timeout would purge a healthy cache.
            if let result = completion.currentResult(), case .success = result {
                return
            }
            try Task.checkCancellation()
            throw ModelLoadTimeoutError(modelDisplayName: modelDisplayName)
        }
        try await Task.sleep(nanoseconds: 25_000_000)
    }
}
