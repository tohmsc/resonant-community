import CryptoKit
import Foundation

/// Live privacy and AI engine policy snapshot evaluated at admission, before every chunk/request,
/// before every retry, and before every commit.
struct MemoryExtractionPolicySnapshot: Sendable, Equatable {
    let aiProcessingMode: AIProcessingMode
    let memoryAIExtractionEnabled: Bool
    let hipaaMode: Bool
    let byokProvider: AIBYOKProvider
    let byokModel: String
    let byokBaseURL: String
    let byokAPIKey: String
    let localAIPreset: LocalAIProviderPreset
    let localAIEndpointURL: String
    let localAIModel: String
    let localAIAPIKey: String?
    let localAIExplicitlyAuthorized: Bool

    init(
        aiProcessingMode: AIProcessingMode,
        memoryAIExtractionEnabled: Bool,
        hipaaMode: Bool = false,
        byokProvider: AIBYOKProvider = .anthropic,
        byokModel: String = "",
        byokBaseURL: String = "",
        byokAPIKey: String = "",
        localAIPreset: LocalAIProviderPreset = .ollama,
        localAIEndpointURL: String = LocalAIProviderPreset.ollama.defaultEndpointURL,
        localAIModel: String = LocalAIProviderPreset.ollama.defaultModel,
        localAIAPIKey: String? = nil,
        localAIExplicitlyAuthorized: Bool? = nil
    ) {
        self.aiProcessingMode = aiProcessingMode
        self.memoryAIExtractionEnabled = memoryAIExtractionEnabled
        self.hipaaMode = hipaaMode
        self.byokProvider = byokProvider
        self.byokModel = byokModel
        self.byokBaseURL = byokBaseURL
        self.byokAPIKey = byokAPIKey
        self.localAIPreset = localAIPreset
        self.localAIEndpointURL = localAIEndpointURL
        self.localAIModel = localAIModel
        self.localAIAPIKey = localAIAPIKey
        // Require explicit Local AI authorization (`.localAI` mode or explicit opt-in);
        // NEVER treat `.auto` as implicit authorization to probe localhost.
        self.localAIExplicitlyAuthorized = localAIExplicitlyAuthorized ?? (aiProcessingMode == .localAI)
    }

    @MainActor
    static func from(settings: SettingsManager) -> MemoryExtractionPolicySnapshot {
        let mode = settings.aiProcessingModeEnum
        let enabled = settings.memoryAIExtractionEnabled
        // Short-circuit BEFORE touching Keychain if offline or extraction disabled!
        if mode == .offline || !enabled {
            return MemoryExtractionPolicySnapshot(
                aiProcessingMode: mode,
                memoryAIExtractionEnabled: enabled,
                hipaaMode: settings.hipaaMode,
                localAIExplicitlyAuthorized: false
            )
        }
        let byokProvider = settings.aiBYOKProviderEnum
        let byokBaseURL = settings.aiBYOKBaseURL
        let byokKey = settings.hipaaMode
            ? ""
            : settings.byokAPIKey(for: byokProvider, customBaseURL: byokBaseURL)
                .trimmingCharacters(in: .whitespacesAndNewlines)

        let localEndpoint = settings.localAIEndpointURL
        let localPreset = LocalAIProviderPreset(rawValue: settings.localAIProviderPreset) ?? .ollama
        let localExplicitlyAuthorized = settings.localAIRefinementEnabled || mode == .localAI
        let localAllowedForHIPAA = !settings.hipaaMode || LocalAIMeetingRefiner.isLoopbackEndpointURL(localEndpoint)
        let localKey: String? = (localExplicitlyAuthorized && localAllowedForHIPAA)
            ? settings.localAIAPIKey(forEndpoint: localEndpoint).trimmingCharacters(in: .whitespacesAndNewlines)
            : nil

        return MemoryExtractionPolicySnapshot(
            aiProcessingMode: mode,
            memoryAIExtractionEnabled: enabled,
            hipaaMode: settings.hipaaMode,
            byokProvider: byokProvider,
            byokModel: settings.aiBYOKModel,
            byokBaseURL: byokBaseURL,
            byokAPIKey: byokKey,
            localAIPreset: localPreset,
            localAIEndpointURL: localEndpoint,
            localAIModel: settings.localAIModelName,
            localAIAPIKey: (localKey?.isEmpty == false) ? localKey : nil,
            localAIExplicitlyAuthorized: localExplicitlyAuthorized
        )
    }
}

enum MemoryExtractionSkipReason: String, Sendable, Equatable {
    case offlineOrDisabled = "offline_or_disabled"
    case cliExcluded = "cli_excluded_from_memory"
    case hipaaBlocked = "hipaa_blocked"
    case noEligibleEngine = "no_eligible_engine"
    case storeNotReady = "store_not_ready"
    case emptyContent = "empty_content"
    case budgetExceeded = "budget_exceeded"
}

enum MemoryExtractionDeferReason: String, Sendable, Equatable {
    case captureActive = "capture_active"
    case concurrencyLimited = "concurrency_limited"
}

enum MemoryExtractionFenceReason: String, Sendable, Equatable {
    case workspaceGenerationMismatch = "workspace_generation_mismatch"
    case storeNotReady = "store_not_ready"
    case sourceMissing = "source_missing"
    case revisionMismatch = "revision_mismatch"
    case suspendedForWorkspaceClear = "suspended_for_workspace_clear"
    case policyChangedMidFlight = "policy_changed_mid_flight"
    case cancelled = "cancelled"
}

struct MemoryExtractionVerificationStats: Sendable, Equatable {
    let emittedClaims: Int
    let verifiedClaims: Int
    let droppedUnverifiedQuotes: Int
    let droppedAmbiguousQuotes: Int
    let droppedNegatedCommitments: Int
    let verifiedMentions: Int
}

enum MemoryExtractionOutcome: Sendable, Equatable {
    case enriched(
        engineKind: MemoryExtractionEngineKind,
        engineLabel: String,
        stats: MemoryExtractionVerificationStats
    )
    case skipped(reason: MemoryExtractionSkipReason)
    case deferred(reason: MemoryExtractionDeferReason)
    case fenced(reason: MemoryExtractionFenceReason)
    case failed(MemoryExtractionError)
}

/// Zero-Convex, policy-gated, budget-capped, generation-fenced router for background AI memory extraction.
///
/// Guarantees:
/// - **Offline / disabled short-circuit:** returns `.skipped(.offlineOrDisabled)` BEFORE any probe,
///   Keychain read, loopback check, or network byte.
/// - **Subscription CLI exclusion:** NEVER probes or launches `claude`/`codex` subprocesses.
/// - **HIPAA hard gate:** blocks BYOK and non-loopback Local AI; allows ONLY Apple Intelligence,
///   explicitly authorized loopback Local AI (`127.0.0.1` / `localhost` / `::1`), or deterministic-only.
/// - **Live policy re-check:** evaluated at admission, before every chunk/HTTP dispatch, before every retry,
///   and inside SQLite's write transaction before commit.
/// - **Capture-pause gate:** defers immediately with 0 calls while dictation or meeting recording is active.
/// - **Hard daily caps & concurrency = 1:** atomic pre-call budget reservation persisted to `0o600` file.
actor MemoryExtractionRouter {
    typealias PolicyProvider = @Sendable () async -> MemoryExtractionPolicySnapshot
    typealias CaptureActiveProvider = @Sendable () async -> Bool
    typealias LocalAIProbe = @Sendable (_ endpointURL: String, _ apiKey: String?) async -> [String]?

    let store: MemoryStore
    let budgetTracker: MemoryExtractionBudgetTracker

    private var policyProvider: PolicyProvider
    private var isCaptureActive: CaptureActiveProvider
    private let transport: any MemoryHTTPTransport
    private let appleExtractor: AppleIntelligenceMemoryExtractor
    private let customLocalAIProbe: LocalAIProbe?
    private let localAIMaxChunkChars: Int
    private let byokMaxChunkChars: Int
    private let clock: @Sendable () -> Date
    private let retryDelayNanoseconds: UInt64

    /// Tracks active extraction cancellation closures so `clearWorkspace()` / `clearAndPause()` can cancel immediately.
    private var activeCancelHandlers: [UUID: @Sendable () -> Void] = [:]
    private var isQuiesced = false

    init(
        store: MemoryStore,
        budgetTracker: MemoryExtractionBudgetTracker? = nil,
        budgetLimits: MemoryExtractionBudgetLimits = .default,
        policyProvider: @escaping PolicyProvider,
        isCaptureActive: @escaping CaptureActiveProvider = { false },
        transport: any MemoryHTTPTransport = StrictMemoryURLSessionTransport.shared,
        appleExtractor: AppleIntelligenceMemoryExtractor = AppleIntelligenceMemoryExtractor(),
        localAIProbe: LocalAIProbe? = nil,
        localAIMaxChunkChars: Int = 12_000,
        byokMaxChunkChars: Int = 18_000,
        retryDelayNanoseconds: UInt64 = 150_000_000,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.budgetTracker = budgetTracker ?? MemoryExtractionBudgetTracker(
            paths: store.paths,
            limits: budgetLimits,
            clock: clock
        )
        self.policyProvider = policyProvider
        self.isCaptureActive = isCaptureActive
        self.transport = transport
        self.appleExtractor = appleExtractor
        self.customLocalAIProbe = localAIProbe
        self.localAIMaxChunkChars = max(1_000, localAIMaxChunkChars)
        self.byokMaxChunkChars = max(1_000, byokMaxChunkChars)
        self.retryDelayNanoseconds = retryDelayNanoseconds
        self.clock = clock
    }

    func attachCaptureActiveProvider(_ provider: @escaping CaptureActiveProvider) {
        self.isCaptureActive = provider
    }

    func attachPolicyProvider(_ provider: @escaping PolicyProvider) {
        self.policyProvider = provider
    }

    func hasAvailableConcurrencySlot() async -> Bool {
        await budgetTracker.hasAvailableConcurrencySlot()
    }

    /// Cancels all in-flight extraction tasks (e.g., on `clearAndPause()` or shutdown).
    func cancelAllInFlight() {
        let handlers = Array(activeCancelHandlers.values)
        activeCancelHandlers.removeAll()
        for cancel in handlers {
            cancel()
        }
    }

    /// Quiesces admissions, cancels all in-flight extractions, and wipes the persisted budget file.
    /// Invoked during `clearWorkspace()`.
    func cancelAllInFlightAndWipeBudget() async {
        isQuiesced = true
        cancelAllInFlight()
        try? await budgetTracker.wipe()
    }

    func resumeAfterWorkspaceClear() {
        isQuiesced = false
    }

    // MARK: - Main Extraction & Fenced Commit Entrypoint

    /// Runs policy-gated, provenance-verified, generation-fenced AI extraction for `request`.
    func extractAndCommit(_ request: MemoryExtractionRequest) async -> MemoryExtractionOutcome {
        // 1. Offline / disabled short-circuit BEFORE ANY probe, Keychain check, or store work!
        let initialPolicy = await policyProvider()
        if initialPolicy.aiProcessingMode == .offline || !initialPolicy.memoryAIExtractionEnabled {
            return .skipped(reason: .offlineOrDisabled)
        }
        if isQuiesced {
            return .fenced(reason: .suspendedForWorkspaceClear)
        }
        if initialPolicy.aiProcessingMode == .cli {
            // Subscription CLI is strictly excluded from memory extraction — 0 probes, 0 launches!
            return .skipped(reason: .cliExcluded)
        }
        if await isCaptureActive() {
            return .deferred(reason: .captureActive)
        }
        guard !request.canonicalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .skipped(reason: .emptyContent)
        }

        // Verify store readiness, workspace generation, AND live source existence + exact revision_hash
        // BEFORE probing/selecting any provider or acquiring a concurrency slot!
        if let fenceOutcome = await verifyLiveSourceForRequest(request) {
            return fenceOutcome
        }

        // Concurrency cap gate (default maxConcurrentExtractions == 1).
        guard await budgetTracker.tryAcquireConcurrencySlot() else {
            return .deferred(reason: .concurrencyLimited)
        }

        let taskID = UUID()
        let runnerTask = Task<MemoryExtractionOutcome, Never> { [self] in
            await self.runExtractionBody(request: request, initialPolicy: initialPolicy)
        }
        activeCancelHandlers[taskID] = { runnerTask.cancel() }
        let outcome = await runnerTask.value
        activeCancelHandlers.removeValue(forKey: taskID)
        await budgetTracker.releaseConcurrencySlot()
        return outcome
    }

    private func runExtractionBody(
        request: MemoryExtractionRequest,
        initialPolicy: MemoryExtractionPolicySnapshot
    ) async -> MemoryExtractionOutcome {
        let budgetEpoch = await budgetTracker.currentWorkspaceEpoch()

        // Resolve the eligible zero-Convex extractor (strictly excluding CLI).
        let selection = await resolveExtractor(policy: initialPolicy, request: request)
        let extractor: any MemoryExtractor
        switch selection {
        case .selected(let chosen):
            extractor = chosen
        case .deferred(let reason):
            return .deferred(reason: reason)
        case .skipped(let reason):
            return .skipped(reason: reason)
        case .fenced(let reason):
            return .fenced(reason: reason)
        }

        // Execute with bounded retries (`maxRetriesPerSource`), re-checking live policy bound to
        // the extractor's ACTUAL destination URL + live source/revision existence and reserving
        // budget atomically BEFORE every chunk dispatch AND before every retry!
        let maxRetries = budgetTracker.limits.maxRetriesPerSource
        var attempt = 0
        var lastError: MemoryExtractionError = .unavailable("Extraction failed.")

        while attempt <= maxRetries {
            if Task.isCancelled || isQuiesced {
                return .fenced(reason: isQuiesced ? .suspendedForWorkspaceClear : .cancelled)
            }
            if await budgetTracker.currentWorkspaceEpoch() != budgetEpoch {
                return .fenced(reason: .suspendedForWorkspaceClear)
            }

            // Re-check live policy, capture state, destination URL/origin, AND live source/revision
            // existence before every attempt (and before every retry!).
            if let gateOutcome = await checkLiveExecutionGate(
                expectedEngine: extractor.engineKind,
                destinationEndpointURL: extractor.destinationEndpointURL,
                request: request
            ) {
                return gateOutcome
            }

            let isRetryAttempt = attempt > 0
            let budget = self.budgetTracker
            let sourceKey = request.sourceBudgetKey

            do {
                let output = try await extractor.extract(request: request) { [self] chunkIndex, destinationEndpointURL, estIn, estOut in
                    let quiescedNow = await self.isRouterQuiesced()
                    if Task.isCancelled || quiescedNow {
                        return .denied(.cancelled)
                    }
                    if await budget.currentWorkspaceEpoch() != budgetEpoch {
                        return .denied(.cancelled)
                    }
                    // Checkpoint 2: live policy, capture, HIPAA, ACTUAL destination URL/origin,
                    // generation, AND live source/revision existence immediately before EVERY chunk / HTTP send!
                    if let deniedError = await self.liveChunkPolicyError(
                        expectedEngine: extractor.engineKind,
                        destinationEndpointURL: destinationEndpointURL,
                        request: request
                    ) {
                        return .denied(deniedError)
                    }
                    // Atomic budget reservation BEFORE every chargeable request (and retry).
                    let isRetryCharge = isRetryAttempt && chunkIndex == 0
                    switch await budget.reserveChargeableRequest(
                        sourceKey: sourceKey,
                        estimatedInputTokens: estIn,
                        estimatedOutputTokens: estOut,
                        isRetry: isRetryCharge,
                        expectedEpoch: budgetEpoch
                    ) {
                    case .admitted(let reservation):
                        // Post-reservation re-verification strictly BEFORE provider dispatch:
                        // `reserveChargeableRequest` awaits the budget actor and persists the ledger,
                        // during which the source may be deleted/refined, workspace quiesced/cleared,
                        // capture started, or policy flipped. Re-verify immediately and refund on failure
                        // so 0 outbound provider calls fire!
                        let quiescedAfterReserve = await self.isRouterQuiesced()
                        let epochAfterReserve = await budget.currentWorkspaceEpoch()
                        if Task.isCancelled || quiescedAfterReserve || epochAfterReserve != budgetEpoch {
                            await budget.release(reservation: reservation, expectedEpoch: budgetEpoch)
                            return .denied(.cancelled)
                        }
                        if let postReserveError = await self.liveChunkPolicyError(
                            expectedEngine: extractor.engineKind,
                            destinationEndpointURL: destinationEndpointURL,
                            request: request
                        ) {
                            await budget.release(reservation: reservation, expectedEpoch: budgetEpoch)
                            return .denied(postReserveError)
                        }
                        return .allowed(reservation)
                    case .denied(.workspaceEpochMismatch):
                        return .denied(.cancelled)
                    case .denied(let reason):
                        return .denied(.budgetDenied(reason))
                    }
                }

                // Fence BEFORE usage reconciliation so a late-returning provider after `clearWorkspace()`
                // NEVER recreates `memory_extraction_budget.json` or commits stale claims!
                if Task.isCancelled || isQuiesced {
                    return .fenced(reason: isQuiesced ? .suspendedForWorkspaceClear : .cancelled)
                }
                if await budget.currentWorkspaceEpoch() != budgetEpoch {
                    return .fenced(reason: .suspendedForWorkspaceClear)
                }
                if let fenceOutcome = await verifyLiveSourceForRequest(request) {
                    return fenceOutcome
                }

                // Reconcile actual token usage reported by provider (epoch-fenced inside tracker too).
                for chunk in output.chunks {
                    await budget.reconcileActualUsage(
                        reservation: chunk.reservation,
                        expectedEpoch: budgetEpoch,
                        actualInputTokens: chunk.actualInputTokens,
                        actualOutputTokens: chunk.actualOutputTokens
                    )
                }

                if Task.isCancelled || isQuiesced {
                    return .fenced(reason: isQuiesced ? .suspendedForWorkspaceClear : .cancelled)
                }

                // Checkpoint 3 (pre-commit live policy + live source check): if policy flipped to
                // offline/disabled, endpoint origin changed, HIPAA blocked the engine, or the source
                // was deleted/refined while in flight, discard cleanly!
                if let gateOutcome = await checkLiveExecutionGate(
                    expectedEngine: extractor.engineKind,
                    destinationEndpointURL: extractor.destinationEndpointURL,
                    request: request
                ) {
                    return gateOutcome
                }

                // Strictly verify all quotes, reject hallucinations/ambiguity/negations, sanitize dates & owners!
                let materialized = Self.materializeVerifiedPayload(
                    output: output,
                    request: request,
                    observedAt: request.startedAt ?? clock()
                )

                // Checkpoint 4: generation + revision + readiness fenced SQLite write transaction!
                let commitResult = try await store.commitExtractedClaims(
                    sourceType: request.sourceType,
                    sourceID: request.sourceID,
                    revisionHash: request.revisionHash,
                    expectedWorkspaceGeneration: request.workspaceGeneration,
                    claims: materialized.claims,
                    mentions: materialized.mentions
                )

                switch commitResult {
                case .committed:
                    return .enriched(
                        engineKind: output.engineKind,
                        engineLabel: output.engineLabel,
                        stats: materialized.stats
                    )
                case .fenced(let reason):
                    return .fenced(reason: reason)
                }
            } catch let extractionError as MemoryExtractionError {
                lastError = extractionError
                switch extractionError {
                case .cancelled:
                    return .fenced(reason: isQuiesced ? .suspendedForWorkspaceClear : .cancelled)
                case .deferredCaptureActive:
                    return .deferred(reason: .captureActive)
                case .fenced(let reason):
                    return .fenced(reason: reason)
                case .policyDenied:
                    return .fenced(reason: .policyChangedMidFlight)
                case .hipaaBlocked:
                    return .skipped(reason: .hipaaBlocked)
                case .budgetDenied:
                    return .skipped(reason: .budgetExceeded)
                default:
                    break
                }
                guard extractionError.isRetryable, attempt < maxRetries else {
                    return .failed(extractionError)
                }
                attempt += 1
                if retryDelayNanoseconds > 0 {
                    try? await Task.sleep(nanoseconds: retryDelayNanoseconds)
                }
            } catch is CancellationError {
                return .fenced(reason: isQuiesced ? .suspendedForWorkspaceClear : .cancelled)
            } catch {
                return .failed(.networkError(error.localizedDescription))
            }
        }

        return .failed(lastError)
    }

    // MARK: - Live Policy & Engine Resolution

    private enum ExtractorResolution {
        case selected(any MemoryExtractor)
        case deferred(MemoryExtractionDeferReason)
        case skipped(MemoryExtractionSkipReason)
        case fenced(MemoryExtractionFenceReason)
    }

    private enum LocalAIProbeAuthorization: Sendable, Equatable {
        case authorized(apiKey: String?)
        case deferred(MemoryExtractionDeferReason)
        case fenced(MemoryExtractionFenceReason)
        case denied
    }

    private enum LocalAIProbeResult: Sendable, Equatable {
        case models([String])
        case deferred(MemoryExtractionDeferReason)
        case fenced(MemoryExtractionFenceReason)
        case unavailable
    }

    private func resolveExtractor(
        policy: MemoryExtractionPolicySnapshot,
        request: MemoryExtractionRequest
    ) async -> ExtractorResolution {
        guard policy.aiProcessingMode != .offline, policy.memoryAIExtractionEnabled else {
            return .skipped(.offlineOrDisabled)
        }
        if isQuiesced {
            return .fenced(.suspendedForWorkspaceClear)
        }
        if Task.isCancelled {
            return .fenced(.cancelled)
        }
        if await isCaptureActive() {
            return .deferred(.captureActive)
        }
        if case .fenced(let fenceReason) = await verifyLiveSourceForRequest(request) {
            return .fenced(fenceReason)
        }

        let byokEndpoint = policy.byokProvider.resolvedEndpointURL(customBaseURL: policy.byokBaseURL)
        let byokKeyClean = policy.byokAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let byokValidConfig = !policy.hipaaMode
            && !byokKeyClean.isEmpty
            && LocalAIMeetingRefiner.isAllowedEndpointURL(byokEndpoint)

        let localEndpointAllowed = LocalAIMeetingRefiner.isAllowedEndpointURL(policy.localAIEndpointURL)
        let localLoopbackOK = !policy.hipaaMode || LocalAIMeetingRefiner.isLoopbackEndpointURL(policy.localAIEndpointURL)
        let localEligible = policy.localAIExplicitlyAuthorized && localEndpointAllowed && localLoopbackOK

        func makeBYOK() -> BYOKMemoryExtractor {
            BYOKMemoryExtractor(
                provider: policy.byokProvider,
                apiKey: byokKeyClean,
                model: policy.byokModel,
                customBaseURL: policy.byokBaseURL,
                hipaaMode: policy.hipaaMode,
                aiProcessingMode: policy.aiProcessingMode,
                maxChunkChars: byokMaxChunkChars,
                transport: transport
            )
        }

        func probeAndMakeLocalAI() async -> ExtractorResolution {
            guard localEligible else { return .skipped(.noEligibleEngine) }
            if isQuiesced { return .fenced(.suspendedForWorkspaceClear) }
            if Task.isCancelled { return .fenced(.cancelled) }
            if await isCaptureActive() { return .deferred(.captureActive) }
            if case .fenced(let fenceReason) = await verifyLiveSourceForRequest(request) {
                return .fenced(fenceReason)
            }

            // Re-check live policy, explicit Local AI authorization, and HIPAA loopback gate
            // BEFORE issuing ANY probe!
            let live = await policyProvider()
            guard live.aiProcessingMode != .offline,
                  live.memoryAIExtractionEnabled,
                  live.localAIExplicitlyAuthorized,
                  (live.aiProcessingMode == .localAI || live.aiProcessingMode == .auto),
                  LocalAIMeetingRefiner.isAllowedEndpointURL(live.localAIEndpointURL),
                  let expectedOrigin = LocalAIMeetingRefiner.endpointOrigin(of: live.localAIEndpointURL),
                  (!live.hipaaMode || LocalAIMeetingRefiner.isLoopbackEndpointURL(live.localAIEndpointURL)) else {
                return .skipped(.noEligibleEngine)
            }

            let probeResult: LocalAIProbeResult
            if let customProbe = customLocalAIProbe {
                if let probed = await customProbe(live.localAIEndpointURL, live.localAIAPIKey) {
                    probeResult = .models(probed)
                } else {
                    probeResult = .unavailable
                }
            } else {
                probeResult = await Self.defaultLocalAIProbe(
                    endpointURL: live.localAIEndpointURL,
                    transport: transport,
                    authorizeProbe: { [self] probeURL, endpointOrigin in
                        await self.authorizeLocalAIProbe(
                            url: probeURL,
                            endpointOrigin: endpointOrigin,
                            request: request
                        )
                    }
                )
            }

            // Always propagate mid-probe quiesce/cancellation/capture-active/source-fencing
            // even if the probe returned unavailable/nil!
            if isQuiesced { return .fenced(.suspendedForWorkspaceClear) }
            if Task.isCancelled { return .fenced(.cancelled) }
            if await isCaptureActive() { return .deferred(.captureActive) }
            if case .fenced(let fenceReason) = await verifyLiveSourceForRequest(request) {
                return .fenced(fenceReason)
            }

            let models: [String]
            switch probeResult {
            case .models(let parsed):
                models = parsed
            case .deferred(let reason):
                return .deferred(reason)
            case .fenced(let reason):
                return .fenced(reason)
            case .unavailable:
                return .skipped(.noEligibleEngine)
            }

            // Re-read live policy after probe so any mid-probe change is honored immediately.
            let liveAfter = await policyProvider()
            guard liveAfter.aiProcessingMode != .offline,
                  liveAfter.memoryAIExtractionEnabled,
                  liveAfter.localAIExplicitlyAuthorized,
                  (liveAfter.aiProcessingMode == .localAI || liveAfter.aiProcessingMode == .auto),
                  LocalAIMeetingRefiner.isAllowedEndpointURL(liveAfter.localAIEndpointURL),
                  LocalAIMeetingRefiner.endpointOrigin(of: liveAfter.localAIEndpointURL) == expectedOrigin,
                  (!liveAfter.hipaaMode || LocalAIMeetingRefiner.isLoopbackEndpointURL(liveAfter.localAIEndpointURL)) else {
                return .skipped(.noEligibleEngine)
            }
            if isQuiesced { return .fenced(.suspendedForWorkspaceClear) }
            if Task.isCancelled { return .fenced(.cancelled) }
            if await isCaptureActive() { return .deferred(.captureActive) }
            if case .fenced(let fenceReason) = await verifyLiveSourceForRequest(request) {
                return .fenced(fenceReason)
            }

            let configuredModel = liveAfter.localAIModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveModel = configuredModel.isEmpty
                ? (models.first ?? liveAfter.localAIPreset.defaultModel)
                : configuredModel
            guard !effectiveModel.isEmpty else { return .skipped(.noEligibleEngine) }
            return .selected(LoopbackLocalAIMemoryExtractor(
                endpointURL: liveAfter.localAIEndpointURL,
                model: effectiveModel,
                apiKey: liveAfter.localAIAPIKey,
                preset: liveAfter.localAIPreset,
                hipaaMode: liveAfter.hipaaMode,
                maxChunkChars: localAIMaxChunkChars,
                transport: transport
            ))
        }

        switch policy.aiProcessingMode {
        case .offline:
            return .skipped(.offlineOrDisabled)

        case .cli:
            // Subscription CLI is strictly excluded from memory extraction.
            return .skipped(.cliExcluded)

        case .byok:
            if policy.hipaaMode {
                return .skipped(.hipaaBlocked)
            }
            guard byokValidConfig else {
                return .skipped(.noEligibleEngine)
            }
            return .selected(makeBYOK())

        case .localAI:
            if policy.hipaaMode && !LocalAIMeetingRefiner.isLoopbackEndpointURL(policy.localAIEndpointURL) {
                return .skipped(.hipaaBlocked)
            }
            return await probeAndMakeLocalAI()

        case .apple:
            if appleExtractor.isAvailable {
                return .selected(appleExtractor)
            }
            return .skipped(.noEligibleEngine)

        case .auto:
            // Zero-Convex allowlist in `.auto`: BYOK (non-HIPAA) -> Local AI (loopback under HIPAA) -> Apple Intelligence.
            // Subscription CLI is NEVER considered!
            if byokValidConfig {
                return .selected(makeBYOK())
            }
            let localResolution = await probeAndMakeLocalAI()
            switch localResolution {
            case .selected, .deferred, .fenced:
                return localResolution
            case .skipped:
                break
            }
            if appleExtractor.isAvailable {
                return .selected(appleExtractor)
            }
            return .skipped(.noEligibleEngine)
        }
    }

    private func isRouterQuiesced() -> Bool {
        isQuiesced
    }

    private func verifyLiveSourceForRequest(_ request: MemoryExtractionRequest) async -> MemoryExtractionOutcome? {
        let status = await store.verifyLiveSourceState(
            sourceType: request.sourceType,
            sourceID: request.sourceID,
            expectedRevisionHash: request.revisionHash,
            expectedWorkspaceGeneration: request.workspaceGeneration
        )
        switch status {
        case .valid:
            return nil
        case .suspendedForWorkspaceClear:
            return .fenced(reason: .suspendedForWorkspaceClear)
        case .storeNotReady:
            return .fenced(reason: .storeNotReady)
        case .workspaceGenerationMismatch:
            return .fenced(reason: .workspaceGenerationMismatch)
        case .sourceMissing:
            return .fenced(reason: .sourceMissing)
        case .revisionMismatch:
            return .fenced(reason: .revisionMismatch)
        }
    }

    private func authorizeLocalAIProbe(
        url: URL,
        endpointOrigin: String,
        request: MemoryExtractionRequest
    ) async -> LocalAIProbeAuthorization {
        guard !isQuiesced else { return .fenced(.suspendedForWorkspaceClear) }
        guard !Task.isCancelled else { return .fenced(.cancelled) }
        guard !(await isCaptureActive()) else { return .deferred(.captureActive) }
        if case .fenced(let fenceReason) = await verifyLiveSourceForRequest(request) {
            return .fenced(fenceReason)
        }

        let live = await policyProvider()
        guard live.aiProcessingMode != .offline,
              live.memoryAIExtractionEnabled,
              live.localAIExplicitlyAuthorized,
              (live.aiProcessingMode == .localAI || live.aiProcessingMode == .auto) else {
            return .denied
        }

        let probeURLString = url.absoluteString
        guard LocalAIMeetingRefiner.isAllowedEndpointURL(probeURLString),
              let probeOrigin = LocalAIMeetingRefiner.endpointOrigin(of: probeURLString),
              probeOrigin == endpointOrigin else {
            return .denied
        }
        guard LocalAIMeetingRefiner.isAllowedEndpointURL(live.localAIEndpointURL),
              let liveOrigin = LocalAIMeetingRefiner.endpointOrigin(of: live.localAIEndpointURL),
              liveOrigin == probeOrigin else {
            return .denied
        }
        if live.hipaaMode {
            guard LocalAIMeetingRefiner.isLoopbackEndpointURL(probeURLString),
                  LocalAIMeetingRefiner.isLoopbackEndpointURL(live.localAIEndpointURL) else {
                return .denied
            }
        }
        let trimmedKey = live.localAIAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .authorized(apiKey: (trimmedKey?.isEmpty == false) ? trimmedKey : nil)
    }

    private func checkLiveExecutionGate(
        expectedEngine: MemoryExtractionEngineKind,
        destinationEndpointURL: String?,
        request: MemoryExtractionRequest
    ) async -> MemoryExtractionOutcome? {
        if isQuiesced {
            return .fenced(reason: .suspendedForWorkspaceClear)
        }
        if await isCaptureActive() {
            return .deferred(reason: .captureActive)
        }
        let live = await policyProvider()
        if live.aiProcessingMode == .offline || !live.memoryAIExtractionEnabled {
            return .fenced(reason: .policyChangedMidFlight)
        }
        if live.aiProcessingMode == .cli {
            return .skipped(reason: .cliExcluded)
        }
        switch expectedEngine {
        case .byok:
            if live.hipaaMode {
                return .skipped(reason: .hipaaBlocked)
            }
            guard let dest = destinationEndpointURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !dest.isEmpty,
                  LocalAIMeetingRefiner.isAllowedEndpointURL(dest),
                  let destOrigin = LocalAIMeetingRefiner.endpointOrigin(of: dest) else {
                return .fenced(reason: .policyChangedMidFlight)
            }
            let liveBYOKEndpoint = live.byokProvider.resolvedEndpointURL(customBaseURL: live.byokBaseURL)
            guard let liveOrigin = LocalAIMeetingRefiner.endpointOrigin(of: liveBYOKEndpoint),
                  destOrigin == liveOrigin,
                  !live.byokAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  (live.aiProcessingMode == .auto || live.aiProcessingMode == .byok) else {
                return .fenced(reason: .policyChangedMidFlight)
            }
        case .localAI:
            guard let dest = destinationEndpointURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !dest.isEmpty,
                  LocalAIMeetingRefiner.isAllowedEndpointURL(dest),
                  let destOrigin = LocalAIMeetingRefiner.endpointOrigin(of: dest) else {
                return .fenced(reason: .policyChangedMidFlight)
            }
            // Bind HIPAA check directly to the ACTUAL dispatch destination URL (never only live settings!).
            if live.hipaaMode && !LocalAIMeetingRefiner.isLoopbackEndpointURL(dest) {
                return .skipped(reason: .hipaaBlocked)
            }
            if live.hipaaMode && !LocalAIMeetingRefiner.isLoopbackEndpointURL(live.localAIEndpointURL) {
                return .skipped(reason: .hipaaBlocked)
            }
            guard let liveOrigin = LocalAIMeetingRefiner.endpointOrigin(of: live.localAIEndpointURL),
                  destOrigin == liveOrigin,
                  live.localAIExplicitlyAuthorized,
                  (live.aiProcessingMode == .auto || live.aiProcessingMode == .localAI) else {
                return .fenced(reason: .policyChangedMidFlight)
            }
        case .appleIntelligence:
            if live.aiProcessingMode != .auto && live.aiProcessingMode != .apple {
                return .fenced(reason: .policyChangedMidFlight)
            }
        case .deterministicOnly:
            return .skipped(reason: .noEligibleEngine)
        }
        // Verify store readiness, workspace generation, AND live source existence + exact revision_hash!
        if let fenceOutcome = await verifyLiveSourceForRequest(request) {
            return fenceOutcome
        }
        return nil
    }

    private func liveChunkPolicyError(
        expectedEngine: MemoryExtractionEngineKind,
        destinationEndpointURL: String?,
        request: MemoryExtractionRequest
    ) async -> MemoryExtractionError? {
        guard let gate = await checkLiveExecutionGate(
            expectedEngine: expectedEngine,
            destinationEndpointURL: destinationEndpointURL,
            request: request
        ) else {
            return nil
        }
        switch gate {
        case .skipped(let reason) where reason == .hipaaBlocked:
            return .hipaaBlocked("HIPAA policy blocked chunk dispatch.")
        case .deferred(let reason) where reason == .captureActive:
            return .deferredCaptureActive
        case .fenced(let reason):
            return .fenced(reason)
        default:
            return .policyDenied("Live extraction policy denied chunk dispatch.")
        }
    }

    // MARK: - Default Non-Redirecting Local AI Probe

    private static func defaultLocalAIProbe(
        endpointURL: String,
        transport: any MemoryHTTPTransport,
        authorizeProbe: @Sendable (_ url: URL, _ endpointOrigin: String) async -> LocalAIProbeAuthorization
    ) async -> LocalAIProbeResult {
        guard LocalAIMeetingRefiner.isAllowedEndpointURL(endpointURL),
              let expectedOrigin = LocalAIMeetingRefiner.endpointOrigin(of: endpointURL) else {
            return .unavailable
        }
        if let modelsURL = LocalAIMeetingRefiner.modelsListURL(from: endpointURL) {
            switch await authorizeProbe(modelsURL, expectedOrigin) {
            case .denied:
                return .unavailable
            case .deferred(let reason):
                return .deferred(reason)
            case .fenced(let reason):
                return .fenced(reason)
            case .authorized(let liveKey):
                var req = URLRequest(url: modelsURL)
                req.httpMethod = "GET"
                req.timeoutInterval = 1.0
                if let key = liveKey, !key.isEmpty {
                    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                }
                if let (data, resp) = try? await transport.send(req),
                   (200..<300).contains(resp.statusCode),
                   let parsed = LocalAIMeetingRefiner.parseModelsResponseStrict(data) {
                    return .models(parsed)
                }
            }
        }
        if let tagsURL = LocalAIMeetingRefiner.ollamaTagsFallbackURL(from: endpointURL) {
            switch await authorizeProbe(tagsURL, expectedOrigin) {
            case .denied:
                return .unavailable
            case .deferred(let reason):
                return .deferred(reason)
            case .fenced(let reason):
                return .fenced(reason)
            case .authorized(let liveKey):
                var req = URLRequest(url: tagsURL)
                req.httpMethod = "GET"
                req.timeoutInterval = 1.0
                if let key = liveKey, !key.isEmpty {
                    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                }
                if let (data, resp) = try? await transport.send(req),
                   (200..<300).contains(resp.statusCode),
                   let parsed = LocalAIMeetingRefiner.parseModelsResponseStrict(data) {
                    return .models(parsed)
                }
            }
        }
        return .unavailable
    }

    // MARK: - Provenance Verification & Claim/Mention Materialization

    struct MaterializedExtraction: Sendable, Equatable {
        let claims: [MemoryClaimObservation]
        let mentions: [MemorySourceMention]
        let stats: MemoryExtractionVerificationStats
    }

    /// Verifies every extracted claim and mention against `request.canonicalText` via
    /// `NormalizedSourceMap` and `MemoryProvenanceVerifier`. Drops hallucinated, ambiguous,
    /// trivially short, or negated commitments; preserves relative dates without fabricating `due_at`;
    /// resolves owners honestly without fabrication.
    static func materializeVerifiedPayload(
        output: MemoryExtractorOutput,
        request: MemoryExtractionRequest,
        observedAt: Date
    ) -> MaterializedExtraction {
        let sourceMap = NormalizedSourceMap(originalText: request.canonicalText)

        var claims: [MemoryClaimObservation] = []
        var mentions: [MemorySourceMention] = []
        var seenClaimDedup = Set<String>()
        var seenMentionDedup = Set<String>()

        var emittedClaims = 0
        var droppedUnverified = 0
        var droppedAmbiguous = 0
        var droppedNegated = 0

        let participantEmailSet = Set(
            request.participants.compactMap { $0.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )

        func makeStableID(kind: String, byteStart: Int, byteEnd: Int, text: String) -> String {
            let norm = NormalizedSourceMap.normalizeQuote(text).lowercased()
            let key = "\(request.sourceType.rawValue)|\(request.sourceID)|\(kind)|\(request.fieldVariant)|\(byteStart)|\(byteEnd)|\(norm)"
            let digest = SHA256.hash(data: Data(key.utf8))
            let hex = digest.map { String(format: "%02x", $0) }.joined().prefix(16)
            return "\(request.sourceType.rawValue):\(request.sourceID):llm:\(kind):\(hex)"
        }

        func topicRawKey(from raw: String?) -> String? {
            guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            let norm = MemorySourceSnapshotBuilder.normalizeTopicLabel(raw)
            return norm.count >= 2 ? "topic:\(norm)" : nil
        }

        for chunk in output.chunks {
            let window = chunk.windowByteRange
            let resp = chunk.response

            // 1. Commitments
            for c in resp.commitments {
                emittedClaims += 1
                let cleanText = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanText.isEmpty else {
                    droppedUnverified += 1
                    continue
                }

                let verifiedSpan: MemoryProvenanceVerifier.VerifiedQuoteSpan
                switch MemoryProvenanceVerifier.verifyQuote(
                    c.quote,
                    in: sourceMap,
                    segments: request.segments,
                    speakerKey: c.speakerKey,
                    timestampSec: c.timestampSec,
                    windowByteRange: window
                ) {
                case .verified(let span):
                    verifiedSpan = span
                case .rejected(.ambiguousMatch):
                    droppedAmbiguous += 1
                    continue
                case .rejected(.emptyOrTrivialQuote), .rejected(.notFound):
                    droppedUnverified += 1
                    continue
                }

                // Negation hygiene: evaluate full enclosing source clause + quote + claim text
                // for ANY verb; NEVER store negated/cancelled commitments as active open commitments.
                if MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: cleanText,
                    quote: verifiedSpan.verbatimQuote,
                    enclosingClause: verifiedSpan.enclosingClause,
                    quoteRangeInEnclosingClause: verifiedSpan.quoteRangeInEnclosingClause,
                    explicitNegated: c.negated
                ) {
                    droppedNegated += 1
                    continue
                }

                let due = MemoryProvenanceVerifier.sanitizeDueDate(
                    dueText: c.dueText,
                    dueAtISO: c.dueAt,
                    sourcePassage: verifiedSpan.enclosingClause
                )
                let owner = MemoryProvenanceVerifier.resolveVerifiedOwner(
                    rawOwner: c.owner,
                    verifiedSpan: verifiedSpan,
                    participants: request.participants,
                    sourceType: request.sourceType
                )
                let counterpartyKey: String? = {
                    guard let cp = c.counterparty?.trimmingCharacters(in: .whitespacesAndNewlines), !cp.isEmpty else {
                        return nil
                    }
                    let resolvedCP = MemoryProvenanceVerifier.resolveVerifiedOwner(
                        rawOwner: cp,
                        verifiedSpan: verifiedSpan,
                        participants: request.participants,
                        sourceType: request.sourceType
                    )
                    return resolvedCP.ownerRawKey == "unknown" ? nil : resolvedCP.ownerRawKey
                }()

                let dedupKey = "commitment|\(verifiedSpan.byteStart)|\(verifiedSpan.byteEnd)|\(NormalizedSourceMap.normalizeQuote(cleanText).lowercased())"
                guard seenClaimDedup.insert(dedupKey).inserted else { continue }

                let conf = min(1.0, max(0.1, c.confidence ?? 0.85))
                claims.append(MemoryClaimObservation(
                    stableItemID: makeStableID(
                        kind: "commitment",
                        byteStart: verifiedSpan.byteStart,
                        byteEnd: verifiedSpan.byteEnd,
                        text: cleanText
                    ),
                    kind: "commitment",
                    origin: "extracted_llm",
                    text: cleanText,
                    ownerRawKey: owner.ownerRawKey,
                    ownerRole: owner.ownerRole.rawValue,
                    counterpartyRawKey: counterpartyKey,
                    topicRawKey: topicRawKey(from: c.topic),
                    dueText: due.dueText,
                    dueAt: due.dueAt,
                    explicitCompleted: c.completed,
                    fieldVariant: request.fieldVariant,
                    byteStart: verifiedSpan.byteStart,
                    byteEnd: verifiedSpan.byteEnd,
                    speakerKey: verifiedSpan.speakerKey,
                    timestampSec: verifiedSpan.timestampSec,
                    quote: verifiedSpan.verbatimQuote,
                    confidence: conf,
                    observedAt: observedAt
                ))
            }

            // 2. Decisions, Facts, Open Questions
            let nonCommitmentItems: [(kind: String, text: String, quote: String, topic: String?, speakerKey: String?, timestampSec: Double?, confidence: Double?)] =
                resp.decisions.map { ("decision", $0.text, $0.quote, $0.topic, $0.speakerKey, $0.timestampSec, $0.confidence) }
                + resp.facts.map { ("fact", $0.text, $0.quote, $0.topic, $0.speakerKey, $0.timestampSec, $0.confidence) }
                + resp.openQuestions.map { ("open_question", $0.text, $0.quote, $0.topic, $0.speakerKey, $0.timestampSec, $0.confidence) }

            for item in nonCommitmentItems {
                emittedClaims += 1
                let cleanText = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanText.isEmpty else {
                    droppedUnverified += 1
                    continue
                }
                let verifiedSpan: MemoryProvenanceVerifier.VerifiedQuoteSpan
                switch MemoryProvenanceVerifier.verifyQuote(
                    item.quote,
                    in: sourceMap,
                    segments: request.segments,
                    speakerKey: item.speakerKey,
                    timestampSec: item.timestampSec,
                    windowByteRange: window
                ) {
                case .verified(let span):
                    verifiedSpan = span
                case .rejected(.ambiguousMatch):
                    droppedAmbiguous += 1
                    continue
                case .rejected(.emptyOrTrivialQuote), .rejected(.notFound):
                    droppedUnverified += 1
                    continue
                }

                let dedupKey = "\(item.kind)|\(verifiedSpan.byteStart)|\(verifiedSpan.byteEnd)|\(NormalizedSourceMap.normalizeQuote(cleanText).lowercased())"
                guard seenClaimDedup.insert(dedupKey).inserted else { continue }

                let conf = min(1.0, max(0.1, item.confidence ?? 0.85))
                claims.append(MemoryClaimObservation(
                    stableItemID: makeStableID(
                        kind: item.kind,
                        byteStart: verifiedSpan.byteStart,
                        byteEnd: verifiedSpan.byteEnd,
                        text: cleanText
                    ),
                    kind: item.kind,
                    origin: "extracted_llm",
                    text: cleanText,
                    ownerRawKey: nil,
                    ownerRole: MemoryClaimOwnerRole.other.rawValue,
                    counterpartyRawKey: nil,
                    topicRawKey: topicRawKey(from: item.topic),
                    dueText: nil,
                    dueAt: nil,
                    explicitCompleted: false,
                    fieldVariant: request.fieldVariant,
                    byteStart: verifiedSpan.byteStart,
                    byteEnd: verifiedSpan.byteEnd,
                    speakerKey: verifiedSpan.speakerKey,
                    timestampSec: verifiedSpan.timestampSec,
                    quote: verifiedSpan.verbatimQuote,
                    confidence: conf,
                    observedAt: observedAt
                ))
            }

            // 3. Topics (must be grounded via verified quote or direct match inside chunk window)
            for topic in resp.topics {
                let cleanName = topic.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let norm = MemorySourceSnapshotBuilder.normalizeTopicLabel(cleanName)
                guard norm.count >= 2 else { continue }

                var verifiedRange: Range<Int>?
                if let q = topic.quote, !q.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if case .verified(let span) = MemoryProvenanceVerifier.verifyQuote(
                        q,
                        in: sourceMap,
                        segments: request.segments,
                        windowByteRange: window
                    ) {
                        verifiedRange = span.byteStart..<span.byteEnd
                    } else {
                        continue
                    }
                } else {
                    // Require literal appearance inside this chunk window to prevent hallucinated topics.
                    let matches = sourceMap.findAllNormalizedMatches(for: cleanName)
                        .filter { $0.lowerBound >= window.lowerBound && $0.upperBound <= window.upperBound }
                    guard let first = matches.first else { continue }
                    verifiedRange = first
                }

                let rawKey = "topic:\(norm)"
                let dedupKey = "topic|\(rawKey)"
                guard seenMentionDedup.insert(dedupKey).inserted else { continue }

                mentions.append(MemorySourceMention(
                    entityKind: MemoryEntityKind.topic.rawValue,
                    rawKey: rawKey,
                    keyOrigin: MemoryKeyOrigin.topicLabel,
                    displayName: cleanName,
                    email: nil,
                    domain: nil,
                    role: "extracted_llm_topic",
                    byteStart: verifiedRange?.lowerBound,
                    byteEnd: verifiedRange?.upperBound,
                    timestampSec: nil
                ))
            }

            // 4. People mentions (grounded in chunk window; never forge ungrounded emails!)
            for person in resp.peopleMentions {
                let cleanName = person.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let normName = MemoryIdentityResolver.normalizeName(cleanName)
                guard normName.count >= 2,
                      normName != "self", normName != "me", normName != "you", normName != "unknown" else {
                    continue
                }

                var verifiedRange: Range<Int>?
                var verifiedTimestamp: Double?
                var verifiedQuoteLower = ""
                if let q = person.quote, !q.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if case .verified(let span) = MemoryProvenanceVerifier.verifyQuote(
                        q,
                        in: sourceMap,
                        segments: request.segments,
                        windowByteRange: window
                    ) {
                        verifiedRange = span.byteStart..<span.byteEnd
                        verifiedTimestamp = span.timestampSec
                        verifiedQuoteLower = NormalizedSourceMap.normalizeQuote(span.verbatimQuote).lowercased()
                    } else {
                        continue
                    }
                } else {
                    let matches = sourceMap.findAllNormalizedMatches(for: cleanName)
                        .filter { $0.lowerBound >= window.lowerBound && $0.upperBound <= window.upperBound }
                    guard let first = matches.first else { continue }
                    verifiedRange = first
                    verifiedQuoteLower = NormalizedSourceMap.normalizeQuote(cleanName).lowercased()
                }

                // Only attach email if grounded in allowlisted participants or verbatim quote!
                let groundedEmail: String? = {
                    guard let rawEmail = person.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                          rawEmail.contains("@"), !rawEmail.hasPrefix("@"), !rawEmail.hasSuffix("@") else {
                        return nil
                    }
                    if participantEmailSet.contains(rawEmail) || verifiedQuoteLower.contains(rawEmail) {
                        return rawEmail
                    }
                    return nil
                }()

                let rawKey = groundedEmail.map { "email:\($0)" } ?? "name:\(normName)"
                let keyOrigin = groundedEmail != nil ? MemoryKeyOrigin.email : MemoryKeyOrigin.extractedName
                let domain = groundedEmail?.split(separator: "@").last.map(String.init)
                let dedupKey = "person|\(rawKey)"
                guard seenMentionDedup.insert(dedupKey).inserted else { continue }

                mentions.append(MemorySourceMention(
                    entityKind: MemoryEntityKind.person.rawValue,
                    rawKey: rawKey,
                    keyOrigin: keyOrigin,
                    displayName: cleanName,
                    email: groundedEmail,
                    domain: domain,
                    role: "extracted_llm_person",
                    byteStart: verifiedRange?.lowerBound,
                    byteEnd: verifiedRange?.upperBound,
                    timestampSec: verifiedTimestamp
                ))
            }
        }

        let stats = MemoryExtractionVerificationStats(
            emittedClaims: emittedClaims,
            verifiedClaims: claims.count,
            droppedUnverifiedQuotes: droppedUnverified,
            droppedAmbiguousQuotes: droppedAmbiguous,
            droppedNegatedCommitments: droppedNegated,
            verifiedMentions: mentions.count
        )
        return MaterializedExtraction(claims: claims, mentions: mentions, stats: stats)
    }
}

/// Bounded, deduplicated FIFO queue of `(MemorySourceType, UUID)` identifiers for incremental
/// memory updates deferred due to active audio capture or extraction concurrency caps.
///
/// Safety guarantees:
/// - Stores ONLY `(sourceType, sourceID)` IDs — NEVER raw transcript/note text.
/// - Bounded FIFO (`maxCapacity`, default 128) with deduplication.
/// - Cleared completely on `clearWorkspace()` or `clearAndPause()` (bumping `clearGeneration` so
///   any in-flight task from an earlier generation cannot re-enqueue stale IDs).
/// - Per-source removal (`remove(type:id:)`) drops queued IDs immediately on deletion and bumps
///   that key's deletion epoch so a concurrent pre-delete deferral cannot re-enqueue a deleted source.
actor MemoryPendingExtractionQueue {
    struct Key: Hashable, Sendable {
        let type: MemorySourceType
        let id: UUID
    }

    struct AdmissionToken: Sendable, Equatable {
        let clearGeneration: UInt64
        let keyDeleteEpoch: UInt64
    }

    private let maxCapacity: Int
    private var fifo: [Key] = []
    private var clearGeneration: UInt64 = 0
    private var deletedEpochs: [Key: UInt64] = [:]
    private var isDraining = false
    private var needsAnotherDrainPass = false

    init(maxCapacity: Int = 128) {
        self.maxCapacity = max(1, maxCapacity)
    }

    func captureAdmissionToken(type: MemorySourceType, id: UUID) -> AdmissionToken {
        let key = Key(type: type, id: id)
        return AdmissionToken(
            clearGeneration: clearGeneration,
            keyDeleteEpoch: deletedEpochs[key] ?? 0
        )
    }

    func currentClearGeneration() -> UInt64 {
        clearGeneration
    }

    @discardableResult
    func enqueue(
        type: MemorySourceType,
        id: UUID,
        token: AdmissionToken? = nil,
        front: Bool = false
    ) -> Bool {
        let key = Key(type: type, id: id)
        if let token {
            guard token.clearGeneration == clearGeneration,
                  (deletedEpochs[key] ?? 0) == token.keyDeleteEpoch else {
                return false
            }
        }
        if fifo.contains(key) {
            return false
        }
        if fifo.count >= maxCapacity {
            if front {
                fifo.removeLast()
            } else {
                fifo.removeFirst()
            }
        }
        if front {
            fifo.insert(key, at: 0)
        } else {
            fifo.append(key)
        }
        return true
    }

    func remove(type: MemorySourceType, id: UUID) {
        let key = Key(type: type, id: id)
        deletedEpochs[key, default: 0] &+= 1
        if deletedEpochs.count > maxCapacity * 4 {
            deletedEpochs.removeAll(keepingCapacity: true)
            deletedEpochs[key] = 1
        }
        fifo.removeAll { $0 == key }
    }

    func clearAll() {
        clearGeneration &+= 1
        fifo.removeAll()
        deletedEpochs.removeAll()
        needsAnotherDrainPass = false
    }

    func dequeue() -> (key: Key, token: AdmissionToken)? {
        guard !fifo.isEmpty else { return nil }
        let key = fifo.removeFirst()
        let token = AdmissionToken(
            clearGeneration: clearGeneration,
            keyDeleteEpoch: deletedEpochs[key] ?? 0
        )
        return (key, token)
    }

    func isEmpty() -> Bool {
        fifo.isEmpty
    }

    func count() -> Int {
        fifo.count
    }

    func beginDrainOrScheduleFollowUp() -> Bool {
        if isDraining {
            needsAnotherDrainPass = true
            return false
        }
        isDraining = true
        needsAnotherDrainPass = false
        return true
    }

    func finishDrainPassShouldContinue() -> Bool {
        if needsAnotherDrainPass && !fifo.isEmpty {
            needsAnotherDrainPass = false
            return true
        }
        isDraining = false
        needsAnotherDrainPass = false
        return false
    }

    func finishDrainPaused() {
        isDraining = false
        needsAnotherDrainPass = false
    }
}
