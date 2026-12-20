import Foundation

enum AIEngineService {

    enum ServiceError: LocalizedError, Sendable {
        case invalidEndpoint
        case missingAPIKey(String)
        case httpError(Int, String)
        case emptyResponse
        case unavailable(String)

        var errorDescription: String? {
            switch self {
            case .invalidEndpoint:
                return "Enter an HTTPS URL (or localhost http:// for local AI)."
            case .missingAPIKey(let provider):
                return "Enter a \(provider) API key first."
            case .httpError(let status, let detail):
                return detail.isEmpty ? "AI provider returned HTTP \(status)." : detail
            case .emptyResponse:
                return "The AI provider returned an empty response."
            case .unavailable(let reason):
                return reason
            }
        }
    }

    private final class StrictRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        static let shared = StrictRedirectDelegate()

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let probeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 0.85
        config.timeoutIntervalForResource = 1.2
        return URLSession(
            configuration: config,
            delegate: StrictRedirectDelegate.shared,
            delegateQueue: nil
        )
    }()

    private static let completionSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 90
        return URLSession(
            configuration: config,
            delegate: StrictRedirectDelegate.shared,
            delegateQueue: nil
        )
    }()

    static func safeHTTPStatusMessage(status: Int) -> String {
        switch status {
        case 401, 403:
            return "Authentication failed (HTTP \(status)). Check your API key and account permissions."
        case 404:
            return "Endpoint or model not found (HTTP 404). Check the base URL and model name."
        case 429:
            return "Rate limit or quota exceeded (HTTP 429). Try again shortly."
        case 500...599:
            return "Provider server error (HTTP \(status)). Try again shortly."
        default:
            return "AI provider rejected the request (HTTP \(status))."
        }
    }

    private struct CachedCapabilities {
        let capabilities: AICapabilities
        let recordedAt: Date
        let fingerprint: String
    }

    @MainActor private static var probeCache: CachedCapabilities?
    @MainActor private static var probeCacheGeneration: UInt64 = 0
    private static let positiveProbeCacheTTL: TimeInterval = 60
    private static let negativeAutoProbeCacheTTL: TimeInterval = 60

    @MainActor
    static var hasCachedProbeForTesting: Bool {
        probeCache != nil
    }

    @MainActor
    static func invalidateProbeCache() {
        probeCache = nil
        probeCacheGeneration &+= 1
    }

    @MainActor
    private static func probeFingerprint(for settings: SettingsManager) -> String {
        [
            settings.aiProcessingMode,
            settings.localAIProviderPreset,
            settings.localAIEndpointURL,
            settings.localAIModelName,
            settings.aiBYOKProvider,
            settings.aiBYOKModel,
            settings.aiBYOKBaseURL,
            settings.aiPreferredCLI,
            settings.aiUseCLIInAuto ? "1" : "0",
            settings.hipaaMode ? "1" : "0",
        ].joined(separator: "|")
    }

    @MainActor
    static func probeCapabilities(
        settings: SettingsManager,
        allowCache: Bool = false,
        session: URLSession? = nil,
        isStillEligible: (@MainActor () -> Bool)? = nil
    ) async -> AICapabilities {
        let fingerprint = probeFingerprint(for: settings)
        let startGeneration = probeCacheGeneration
        if allowCache,
           let cached = probeCache,
           cached.fingerprint == fingerprint {
            let effectiveTTL: TimeInterval
            if cached.capabilities.localAIReachable {
                effectiveTTL = positiveProbeCacheTTL
            } else if settings.aiProcessingModeEnum == .localAI {
                // Always re-probe unreachable local endpoints so newly started servers are detected immediately.
                effectiveTTL = 0
            } else {
                effectiveTTL = negativeAutoProbeCacheTTL
            }
            if effectiveTTL > 0, Date().timeIntervalSince(cached.recordedAt) < effectiveTTL {
                return cached.capabilities
            }
        }
        let initialMode = settings.aiProcessingModeEnum
        let initialPreset = LocalAIProviderPreset(rawValue: settings.localAIProviderPreset) ?? .ollama
        let configuredEndpoint = settings.localAIEndpointURL

        let cliDetectionTask = Task.detached(priority: .userInitiated) {
            SubscriptionCLIRunner.detectInstalled()
        }
        defer { cliDetectionTask.cancel() }

        let authorizeConfiguredEndpoint: @MainActor () -> ProbeAuth = {
            guard !Task.isCancelled,
                  settings.aiProcessingModeEnum != .offline,
                  isStillEligible?() ?? true else { return .denied }
            let liveEndpoint = settings.localAIEndpointURL
            guard let liveIdentity = LocalAIMeetingRefiner.normalizedEndpointIdentity(of: liveEndpoint),
                  liveIdentity == LocalAIMeetingRefiner.normalizedEndpointIdentity(of: configuredEndpoint),
                  LocalAIMeetingRefiner.isAllowedEndpointURL(configuredEndpoint),
                  (!settings.hipaaMode || LocalAIMeetingRefiner.isLoopbackEndpointURL(configuredEndpoint)) else {
                return .denied
            }
            let key = settings.localAIAPIKey(forEndpoint: configuredEndpoint)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .allowed(apiKey: key.isEmpty ? nil : key)
        }

        var localReachable = false
        var effectiveEndpoint = configuredEndpoint
        var effectivePreset = initialPreset
        var detectedModels: [String] = []
        var usedAutodetectedLoopback = false
        let ollamaDefaultIdentity = LocalAIMeetingRefiner.normalizedEndpointIdentity(
            of: LocalAIProviderPreset.ollama.defaultEndpointURL
        )

        if case .allowed = authorizeConfiguredEndpoint(),
           let models = await fetchModels(endpointURL: configuredEndpoint, session: session, authorize: authorizeConfiguredEndpoint) {
            localReachable = true
            detectedModels = models
        } else if !Task.isCancelled,
                  isStillEligible?() ?? true,
                  settings.aiProcessingModeEnum == .auto,
                  initialMode == .auto,
                  (LocalAIProviderPreset(rawValue: settings.localAIProviderPreset) ?? .ollama) == .ollama,
                  let ollamaDefaultIdentity,
                  LocalAIMeetingRefiner.normalizedEndpointIdentity(of: settings.localAIEndpointURL) == ollamaDefaultIdentity {
            // Also check LM Studio's default localhost port cleanly when user left Ollama at default.
            let lmEndpoint = LocalAIProviderPreset.lmStudio.defaultEndpointURL
            let authorizeLoopbackFallback: @MainActor () -> ProbeAuth = {
                guard !Task.isCancelled,
                      isStillEligible?() ?? true,
                      settings.aiProcessingModeEnum == .auto,
                      (LocalAIProviderPreset(rawValue: settings.localAIProviderPreset) ?? .ollama) == .ollama,
                      LocalAIMeetingRefiner.normalizedEndpointIdentity(of: settings.localAIEndpointURL) == ollamaDefaultIdentity else {
                    return .denied
                }
                return .allowed(apiKey: nil)
            }
            if let lmModels = await fetchModels(endpointURL: lmEndpoint, session: session, authorize: authorizeLoopbackFallback) {
                localReachable = true
                effectiveEndpoint = lmEndpoint
                effectivePreset = .lmStudio
                detectedModels = lmModels
                usedAutodetectedLoopback = true
            }
        }

        let byokProvider = settings.aiBYOKProviderEnum
        let byokBaseURL = settings.aiBYOKBaseURL
        let byokKeyPresent = !settings.byokAPIKey(for: byokProvider, customBaseURL: byokBaseURL)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let byokEndpoint = byokProvider.resolvedEndpointURL(customBaseURL: byokBaseURL)
        let byokConfigured = byokKeyPresent
            && (byokProvider != .custom || LocalAIMeetingRefiner.isAllowedEndpointURL(byokEndpoint))

        let clis: [DetectedCLI]
        if Task.isCancelled {
            cliDetectionTask.cancel()
            clis = []
        } else {
            clis = await withTaskCancellationHandler {
                await cliDetectionTask.value
            } onCancel: {
                cliDetectionTask.cancel()
            }
        }

        let result = AICapabilities(
            appleIntelligenceAvailable: AppleFoundationModelProvider.isAvailable,
            appleIntelligenceReason: AppleFoundationModelProvider.unavailableReason,
            byokConfigured: byokConfigured,
            byokProvider: byokProvider,
            byokModel: settings.aiBYOKModel,
            byokBaseURL: byokBaseURL,
            localAIReachable: localReachable,
            localAIPreset: effectivePreset,
            localAIEndpointURL: effectiveEndpoint,
            localAIModel: settings.localAIModelName,
            detectedLocalModels: detectedModels,
            detectedCLIs: clis,
            preferredCLI: settings.aiPreferredCLIEnum,
            useCLIInAuto: settings.aiUseCLIInAuto,
            hipaaMode: settings.hipaaMode,
            localAIUsedAutodetectedLoopback: usedAutodetectedLoopback
        )
        if !Task.isCancelled,
           isStillEligible?() ?? true,
           probeCacheGeneration == startGeneration,
           probeFingerprint(for: settings) == fingerprint {
            probeCache = CachedCapabilities(capabilities: result, recordedAt: Date(), fingerprint: fingerprint)
        }
        return result
    }

    struct SelectionTransformDirectResult: Equatable, Sendable {
        let outcome: SelectionTransformOutcome
        let engineLabel: String
    }

    @MainActor
    static func complete(
        system: String,
        user: String,
        task: AITaskKind,
        settings: SettingsManager,
        maxTokens: Int = 1200,
        session: URLSession? = nil,
        appleCompletionOverride: (@MainActor (_ system: String, _ user: String) async -> String?)? = nil
    ) async -> (text: String, engineLabel: String)? {
        await complete(
            system: system,
            userProvider: { _, _ in user },
            task: task,
            settings: settings,
            maxTokens: maxTokens,
            session: session,
            appleCompletionOverride: appleCompletionOverride
        )
    }

    @MainActor
    static func complete(
        system: String,
        userProvider: @MainActor (_ engine: String, _ endpointURL: String?) -> String?,
        task: AITaskKind,
        settings: SettingsManager,
        maxTokens: Int = 1200,
        session: URLSession? = nil,
        appleCompletionOverride: (@MainActor (_ system: String, _ user: String) async -> String?)? = nil
    ) async -> (text: String, engineLabel: String)? {
        guard !Task.isCancelled,
              settings.aiProcessingModeEnum != .offline,
              (task != .dictationCleanup || settings.aiDictationCleanupEnabled)
        else { return nil }
        let initialMode = settings.aiProcessingModeEnum
        let allowCache = (task == .dictationCleanup || task == .selectionTransform)
        let capabilities = await probeCapabilities(
            settings: settings,
            allowCache: allowCache,
            session: session,
            isStillEligible: {
                settings.aiProcessingModeEnum != .offline
                    && (task != .dictationCleanup || settings.aiDictationCleanupEnabled)
            }
        )
        let resolved = AIEngineResolver.resolve(mode: initialMode, task: task, capabilities: capabilities)
        return await completeWithResolved(
            system: system,
            userProvider: userProvider,
            task: task,
            settings: settings,
            capabilities: capabilities,
            resolved: resolved,
            maxTokens: maxTokens,
            session: session,
            appleCompletionOverride: appleCompletionOverride
        )
    }

    @MainActor
    private static func completeWithResolved(
        system: String,
        userProvider: @MainActor (_ engine: String, _ endpointURL: String?) -> String?,
        task: AITaskKind,
        settings: SettingsManager,
        capabilities: AICapabilities,
        resolved: AIEngineResolution,
        maxTokens: Int,
        session: URLSession? = nil,
        appleCompletionOverride: (@MainActor (_ system: String, _ user: String) async -> String?)? = nil
    ) async -> (text: String, engineLabel: String)? {
        // Re-check live privacy, mode, cleanup toggle, credentials, and task cancellation immediately
        // before every dispatch so mid-flight changes never leak a subsequent request.
        func isAllowedNow(_ engine: String) -> Bool {
            guard !Task.isCancelled else { return false }
            if task == .dictationCleanup && !settings.aiDictationCleanupEnabled {
                return false
            }
            if task == .selectionTransform && !settings.selectionTransformEnabled {
                return false
            }
            let liveMode = settings.aiProcessingModeEnum
            guard liveMode != .offline else { return false }
            switch engine {
            case "byok":
                return !settings.hipaaMode && (liveMode == .auto || liveMode == .byok)
            case "local_ai":
                return liveMode == .auto || liveMode == .localAI
            case "cli":
                return !settings.hipaaMode
                    && task != .dictationCleanup
                    && task != .selectionTransform
                    && (liveMode == .cli || (liveMode == .auto && settings.aiUseCLIInAuto))
            case "apple":
                return liveMode != .offline
            default:
                return false
            }
        }

        func tryBYOK() async -> (String, String)? {
            guard isAllowedNow("byok") else { return nil }
            let provider = settings.aiBYOKProviderEnum
            let baseURL = settings.aiBYOKBaseURL
            let byokKey = settings.byokAPIKey(for: provider, customBaseURL: baseURL)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !byokKey.isEmpty else { return nil }
            let byokModel = settings.aiBYOKModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveModel = byokModel.isEmpty ? provider.defaultModel : byokModel
            let endpoint = provider.resolvedEndpointURL(customBaseURL: baseURL)
            guard !effectiveModel.isEmpty,
                  let activeUser = userProvider("byok", endpoint) else { return nil }
            let label = "\(provider.displayName) · \(effectiveModel)"
            if provider == .anthropic {
                if let text = try? await callAnthropic(apiKey: byokKey, model: effectiveModel, system: system, user: activeUser, maxTokens: maxTokens) {
                    return (text, label)
                }
                return nil
            }
            guard LocalAIMeetingRefiner.isAllowedEndpointURL(endpoint) else { return nil }
            if let text = try? await callOpenAICompatible(endpointURL: endpoint, apiKey: byokKey, model: effectiveModel, system: system, user: activeUser, maxTokens: maxTokens) {
                return (text, label)
            }
            return nil
        }

        enum LocalAIAttempt {
            case succeeded(String, String)
            case unreachable
            case failed
        }

        func tryLocalAI() async -> LocalAIAttempt {
            guard isAllowedNow("local_ai"),
                  capabilities.localAIReachable,
                  LocalAIMeetingRefiner.isAllowedEndpointURL(capabilities.localAIEndpointURL),
                  (!settings.hipaaMode || LocalAIMeetingRefiner.isLoopbackEndpointURL(capabilities.localAIEndpointURL))
            else { return .failed }

            let liveEndpoint = settings.localAIEndpointURL
            let liveEndpointIdentity = LocalAIMeetingRefiner.normalizedEndpointIdentity(of: liveEndpoint)
            let targetIdentity = LocalAIMeetingRefiner.normalizedEndpointIdentity(of: capabilities.localAIEndpointURL)
            let isConfiguredEndpoint = targetIdentity != nil && targetIdentity == liveEndpointIdentity
            let isValidAutodetectedLoopback = capabilities.localAIUsedAutodetectedLoopback
                && settings.aiProcessingModeEnum == .auto
                && liveEndpointIdentity != nil
                && liveEndpointIdentity == LocalAIMeetingRefiner.normalizedEndpointIdentity(
                    of: LocalAIProviderPreset.ollama.defaultEndpointURL
                )
                && LocalAIMeetingRefiner.isLoopbackEndpointURL(capabilities.localAIEndpointURL)
            guard isConfiguredEndpoint || isValidAutodetectedLoopback else {
                return .failed
            }

            let configuredModel = settings.localAIModelName.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveModel = configuredModel.isEmpty
                ? (capabilities.detectedLocalModels.first ?? capabilities.localAIPreset.defaultModel)
                : configuredModel
            guard !effectiveModel.isEmpty,
                  let activeUser = userProvider("local_ai", capabilities.localAIEndpointURL)
            else { return .failed }

            let liveLocalKey = isConfiguredEndpoint
                ? settings.localAIAPIKey(forEndpoint: capabilities.localAIEndpointURL)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            let effectiveKey = liveLocalKey.isEmpty ? nil : liveLocalKey

            let label = "\(capabilities.localAIPreset.displayName) · \(effectiveModel)"
            do {
                let text = try await callOpenAICompatible(
                    endpointURL: capabilities.localAIEndpointURL,
                    apiKey: effectiveKey,
                    model: effectiveModel,
                    system: system,
                    user: activeUser,
                    maxTokens: maxTokens,
                    session: session
                )
                return .succeeded(text, label)
            } catch {
                if isTransportUnreachableError(error) {
                    if let cached = probeCache,
                       cached.capabilities.localAIReachable,
                       let cachedIdentity = LocalAIMeetingRefiner.normalizedEndpointIdentity(
                           of: cached.capabilities.localAIEndpointURL
                       ),
                       cachedIdentity == LocalAIMeetingRefiner.normalizedEndpointIdentity(
                           of: capabilities.localAIEndpointURL
                       ) {
                        invalidateProbeCache()
                    }
                    return .unreachable
                }
                return .failed
            }
        }

        func tryCLI() async -> (String, String)? {
            guard isAllowedNow("cli"),
                  let cli = AIEngineResolver.selectedCLI(from: capabilities.detectedCLIs, preferred: settings.aiPreferredCLIEnum),
                  let activeUser = userProvider("cli", nil)
            else { return nil }
            if let text = try? await SubscriptionCLIRunner.run(cli: cli, systemPrompt: system, userPrompt: activeUser, timeoutSeconds: 60) {
                return (text, "\(cli.name) (Subscription)")
            }
            return nil
        }

        func tryApple() async -> (String, String)? {
            guard isAllowedNow("apple"),
                  let activeUser = userProvider("apple", nil)
            else { return nil }
            if let appleCompletionOverride {
                if let text = await appleCompletionOverride(system, activeUser) {
                    return (text, "Apple Intelligence (On-device)")
                }
                return nil
            }
            guard AppleFoundationModelProvider.isAvailable else { return nil }
            if task == .dictationCleanup
                && system == AppleFoundationModelProvider.dictationCleanupInstructions {
                if let text = await AppleFoundationModelProvider.generateDictationCleanup(
                    prompt: activeUser,
                    shouldReplenish: { @MainActor @Sendable in
                        settings.aiDictationCleanupEnabled && settings.aiProcessingModeEnum != .offline
                    }
                ) {
                    return (text, "Apple Intelligence (On-device)")
                }
                return nil
            }
            if let text = await AppleFoundationModelProvider.generateText(instructions: system, prompt: activeUser) {
                return (text, "Apple Intelligence (On-device)")
            }
            return nil
        }

        switch resolved.engineId {
        case "byok":
            if let hit = await tryBYOK() { return hit }
            if settings.aiProcessingModeEnum == .auto {
                if case .succeeded(let text, let label) = await tryLocalAI() { return (text, label) }
                if let hit = await tryCLI() { return hit }
                if let hit = await tryApple() { return hit }
            }
        case "local_ai":
            switch await tryLocalAI() {
            case .succeeded(let text, let label):
                return (text, label)
            case .unreachable:
                if settings.aiProcessingModeEnum == .auto {
                    if let hit = await tryCLI() { return hit }
                    if let hit = await tryApple() { return hit }
                } else if settings.aiProcessingModeEnum == .localAI {
                    if let hit = await tryApple() { return hit }
                }
            case .failed:
                if settings.aiProcessingModeEnum == .auto {
                    if let hit = await tryCLI() { return hit }
                    if let hit = await tryApple() { return hit }
                }
            }
        case "cli":
            if let hit = await tryCLI() { return hit }
            if settings.aiProcessingModeEnum == .auto, let hit = await tryApple() { return hit }
        case "apple":
            if let hit = await tryApple() { return hit }
        default:
            break
        }
        return nil
    }

    @MainActor
    static func shouldBypassProbeForAppleDictationCleanup(settings: SettingsManager) -> Bool {
        let mode = settings.aiProcessingModeEnum
        let hipaaMode = settings.hipaaMode
        let byokProvider = settings.aiBYOKProviderEnum
        let byokBaseURL = settings.aiBYOKBaseURL
        let byokKey = settings.byokAPIKey(for: byokProvider, customBaseURL: byokBaseURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let byokEndpoint = byokProvider.resolvedEndpointURL(customBaseURL: byokBaseURL)
        let hasValidBYOK = !hipaaMode
            && !byokKey.isEmpty
            && (byokProvider != .custom || LocalAIMeetingRefiner.isAllowedEndpointURL(byokEndpoint))
        let hasAllowedLocal = LocalAIMeetingRefiner.isAllowedEndpointURL(settings.localAIEndpointURL)
            && (!hipaaMode || LocalAIMeetingRefiner.isLoopbackEndpointURL(settings.localAIEndpointURL))

        switch mode {
        case .apple, .cli:
            return true
        case .byok:
            return !hasValidBYOK
        case .localAI:
            return !hasAllowedLocal
        case .auto:
            return !hasValidBYOK && !hasAllowedLocal
        case .offline:
            return false
        }
    }

    @MainActor
    private static func isEligibleForBackgroundLocalAIProbe(_ settings: SettingsManager) -> Bool {
        settings.aiDictationCleanupEnabled
            && (settings.aiProcessingModeEnum == .auto || settings.aiProcessingModeEnum == .localAI)
    }

    @MainActor
    static func prewarmCapabilityCache(settings: SettingsManager) async {
        guard !Task.isCancelled, isEligibleForBackgroundLocalAIProbe(settings) else {
            return
        }
        _ = await probeCapabilities(
            settings: settings,
            allowCache: true,
            isStillEligible: {
                isEligibleForBackgroundLocalAIProbe(settings)
            }
        )
    }

    @MainActor
    static func prewarmAppleDictationIfResolved(settings: SettingsManager) async {
        guard !Task.isCancelled,
              settings.aiDictationCleanupEnabled,
              settings.aiProcessingModeEnum != .offline,
              AppleFoundationModelProvider.isAvailable else {
            return
        }
        if shouldBypassProbeForAppleDictationCleanup(settings: settings) {
            await AppleFoundationModelProvider.prewarmDictationCleanup()
            return
        }
        guard isEligibleForBackgroundLocalAIProbe(settings) else {
            return
        }
        let capabilities = await probeCapabilities(
            settings: settings,
            allowCache: true,
            isStillEligible: {
                isEligibleForBackgroundLocalAIProbe(settings)
            }
        )
        guard !Task.isCancelled,
              settings.aiDictationCleanupEnabled,
              settings.aiProcessingModeEnum != .offline,
              AppleFoundationModelProvider.isAvailable else {
            return
        }
        if AIEngineResolver.resolve(
            mode: settings.aiProcessingModeEnum,
            task: .dictationCleanup,
            capabilities: capabilities
        ).engineId == "apple" {
            await AppleFoundationModelProvider.prewarmDictationCleanup()
        }
    }

    @MainActor
    static func cleanupDictation(
        transcript: String,
        contextHint: String?,
        dictionaryTerms: [String],
        styleInstruction: String? = nil,
        polishLevel: DictationPolishLevel = .clean,
        editExemplars: [DictationEditExemplar] = [],
        cleanupProfile: CloudProcessingSupport.CleanupPromptProfile = .default,
        settings: SettingsManager,
        session: URLSession? = nil,
        dispatchAuthorizer: (@MainActor (_ engine: String, _ endpointURL: String?) -> DirectCleanupDispatchInputs?)? = nil,
        appleCleanupOverride: (@MainActor (_ transcript: String, _ contextHint: String?, _ dictionaryTerms: [String]) async -> String?)? = nil,
        appleCompletionOverride: (@MainActor (_ system: String, _ user: String) async -> String?)? = nil
    ) async -> (text: String, engineLabel: String)? {
        await performCleanupDictation(
            transcript: transcript,
            contextHint: contextHint,
            dictionaryTerms: dictionaryTerms,
            styleInstruction: styleInstruction,
            polishLevel: polishLevel,
            editExemplars: editExemplars,
            cleanupProfile: cleanupProfile,
            settings: settings,
            session: session,
            dispatchAuthorizer: dispatchAuthorizer,
            appleCleanupOverride: appleCleanupOverride,
            appleCompletionOverride: appleCompletionOverride
        )
    }

    nonisolated static func strippingLeadingThinkBlocks(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(
                of: #"^(?:\s*<think>[\s\S]*?</think>)+\s*"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @MainActor
    static func transformSelection(
        command: String,
        selectedText: String,
        surroundingBefore: String? = nil,
        surroundingAfter: String? = nil,
        appKey: String? = nil,
        windowTitle: String? = nil,
        intentMode: SelectionTransformIntentMode,
        forceEdit: Bool = false,
        lengthPolicy: CloudProcessingSupport.SelectionTransformLengthPolicy,
        settings: SettingsManager,
        completionOverride: (@MainActor (_ system: String, _ user: String, _ maxTokens: Int) async -> (text: String, engineLabel: String)?)? = nil
    ) async -> Result<SelectionTransformDirectResult, TransformFailure>? {
        guard !Task.isCancelled else { return nil }
        let normalizedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedCommand.isEmpty,
              SelectionTransformSupport.hasTransformableSelectedText(selectedText) else {
            return .failure(.emptyInput)
        }

        var resolvedEngine: (capabilities: AICapabilities, resolved: AIEngineResolution)?
        if completionOverride == nil {
            guard settings.selectionTransformEnabled,
                  settings.aiProcessingModeEnum != .offline else {
                return nil
            }
            let capabilities = await probeCapabilities(
                settings: settings,
                allowCache: true,
                isStillEligible: {
                    settings.selectionTransformEnabled && settings.aiProcessingModeEnum != .offline
                }
            )
            guard !Task.isCancelled,
                  settings.selectionTransformEnabled,
                  settings.aiProcessingModeEnum != .offline else {
                return nil
            }
            let resolved = AIEngineResolver.resolve(
                mode: settings.aiProcessingModeEnum,
                task: .selectionTransform,
                capabilities: capabilities
            )
            guard resolved.engineId != "offline" else {
                return nil
            }
            resolvedEngine = (capabilities, resolved)
        }

        let maxTokens = max(256, min(4_096, lengthPolicy.approximateMaxOutputTokens))
        let appDetails = selectionTransformAppDetails(appKey: appKey, windowTitle: windowTitle)
        let system = selectionTransformSystemPrompt(
            intentMode: intentMode,
            forceEdit: forceEdit,
            lengthPolicy: lengthPolicy
        )
        let user = selectionTransformUserPrompt(
            command: normalizedCommand,
            selectedText: selectedText,
            surroundingBefore: surroundingBefore,
            surroundingAfter: surroundingAfter,
            appKey: appKey,
            windowTitle: windowTitle
        )

        func runAttempt(systemPrompt: String, userPrompt: String) async -> (text: String, engineLabel: String)? {
            if let completionOverride {
                return await completionOverride(systemPrompt, userPrompt, maxTokens)
            }
            guard let resolvedEngine else { return nil }
            return await completeWithResolved(
                system: systemPrompt,
                userProvider: { _, _ in userPrompt },
                task: .selectionTransform,
                settings: settings,
                capabilities: resolvedEngine.capabilities,
                resolved: resolvedEngine.resolved,
                maxTokens: maxTokens
            )
        }

        guard let firstReply = await runAttempt(systemPrompt: system, userPrompt: user) else {
            return .failure(.serverError("AI provider did not return a response."))
        }

        let firstParsed = parseSelectionTransformResponse(
            firstReply.text,
            selectedText: selectedText,
            command: normalizedCommand,
            intentMode: intentMode,
            forceEdit: forceEdit,
            lengthPolicy: lengthPolicy,
            appContext: appDetails
        )
        switch firstParsed {
        case .success(let outcome):
            return .success(SelectionTransformDirectResult(outcome: outcome, engineLabel: firstReply.engineLabel))
        case .failure(.outputRejected(let reason))
            where ConvexClient.shouldRetrySelectionTransformSanitizerFailure(reason) || reason == "invalid-format":
            let retryForceEdit = forceEdit || (reason != "invalid-format" && intentMode == .likelyEdit)
            let retrySystem = selectionTransformSystemPrompt(
                intentMode: intentMode,
                forceEdit: retryForceEdit,
                lengthPolicy: lengthPolicy
            )
            let retryInstruction: String
            if reason == "invalid-format" {
                retryInstruction = "\(normalizedCommand)\n\nRespond ONLY with a single valid JSON object matching {\"intent\":\"edit\"|\"replace\"|\"unclear\",\"text\":\"...\"}."
            } else if retryForceEdit {
                retryInstruction = ConvexClient.strictSelectionTransformRetryCommand(
                    command: normalizedCommand,
                    reason: reason,
                    maxOutputCharacters: lengthPolicy.maxOutputCharacters
                )
            } else {
                retryInstruction = ConvexClient.uncertainSelectionTransformRetryCommand(
                    command: normalizedCommand,
                    reason: reason,
                    maxOutputCharacters: lengthPolicy.maxOutputCharacters,
                    includeJSONEnvelopeReminder: true
                )
            }
            let retryUser = selectionTransformUserPrompt(
                command: retryInstruction,
                selectedText: selectedText,
                surroundingBefore: surroundingBefore,
                surroundingAfter: surroundingAfter,
                appKey: appKey,
                windowTitle: windowTitle
            )
            guard let retryReply = await runAttempt(systemPrompt: retrySystem, userPrompt: retryUser) else {
                return .failure(.outputRejected(reason))
            }
            let retryParsed = parseSelectionTransformResponse(
                retryReply.text,
                selectedText: selectedText,
                command: normalizedCommand,
                intentMode: intentMode,
                forceEdit: retryForceEdit,
                lengthPolicy: lengthPolicy,
                appContext: appDetails
            )
            switch retryParsed {
            case .success(let outcome):
                return .success(SelectionTransformDirectResult(outcome: outcome, engineLabel: retryReply.engineLabel))
            case .failure(let retryFailure):
                return .failure(retryFailure)
            }
        case .failure(let failure):
            return .failure(failure)
        }
    }

    nonisolated static func selectionTransformSystemPrompt(
        intentMode: SelectionTransformIntentMode,
        forceEdit: Bool,
        lengthPolicy: CloudProcessingSupport.SelectionTransformLengthPolicy
    ) -> String {
        let intentInstructions: String
        if forceEdit {
            intentInstructions = """
            The user wants to transform <selected_text> according to <spoken_command>.
            Always return {"intent":"edit","text":"<replacement>"}.
            """
        } else {
            let hintLine = intentMode == .likelyEdit
                ? "The spoken utterance is very likely an edit instruction for <selected_text>, unless it is unmistakably new unrelated dictation meant to replace it."
                : "Decide from <selected_text> and <spoken_command> whether the speaker is giving an instruction about <selected_text> (\"edit\"), dictating new wording unrelated to editing <selected_text> (\"replace\"), or if it is genuinely ambiguous (\"unclear\"). Never splice <selected_text> onto unrelated new dictation; when unsure between overwriting the user's text and asking, prefer \"unclear\"."
            intentInstructions = """
            \(hintLine)
            JSON values:
            - "edit": put the exact replacement for <selected_text> in "text".
            - "replace": put "" in "text" (the speaker dictated new text to type over the selection).
            - "unclear": put "" in "text" (could not tell edit vs dictation).
            """
        }

        return """
        You transform highlighted text based on a user's spoken instruction.
        Respond ONLY with a single JSON object matching {"intent":"edit"|"replace"|"unclear","text":"..."} with no markdown fences, preamble, or explanation.
        \(intentInstructions)

        Rules for "edit":
        - Return ONLY the exact replacement for <selected_text> in "text". Never repeat <before_selection> or <after_selection>.
        - Speech-to-text homophones & mishearings: <spoken_command> comes from speech recognition. Resolve phonetic near-matches against words actually present in <selected_text> (for example "high" -> "Hi", "deer" -> "Dear", "4"/"four" -> "for", "there"/"their", "to"/"too"/"two").
        - Preserve existing formatting, markdown, language, and casing unless asked to change them.
        - When asked for bullet points or a list, return clean markdown bullets starting with "- ".
        - Keep "text" under \(lengthPolicy.maxOutputCharacters) characters unless the selected text itself requires that space.
        - Never wrap plain prose in quotes or code blocks, never emit labels or explanations ("Here is...", "Rewritten text:", etc.), and never echo prompt XML tags (<app>, <selected_text>, <before_selection>, <after_selection>, <spoken_command>).
        """
    }

    nonisolated static func selectionTransformAppDetails(
        appKey: String? = nil,
        windowTitle: String? = nil
    ) -> String? {
        let details = [appKey, windowTitle]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "other" }
            .joined(separator: " | ")
        return details.isEmpty ? nil : details
    }

    nonisolated static func selectionTransformUserPrompt(
        command: String,
        selectedText: String,
        surroundingBefore: String? = nil,
        surroundingAfter: String? = nil,
        appKey: String? = nil,
        windowTitle: String? = nil
    ) -> String {
        var sections: [String] = []
        if let appDetails = selectionTransformAppDetails(appKey: appKey, windowTitle: windowTitle) {
            sections.append("<app>\(appDetails)</app>")
        }
        if let surroundingBefore {
            let cleanedBefore = SelectionTransformSupport.strippingAttachmentPlaceholders(surroundingBefore)
            if !cleanedBefore.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                sections.append("<before_selection>\n\(cleanedBefore)\n</before_selection>")
            }
        }
        let promptSelectedText = SelectionTransformSupport.strippingAttachmentPlaceholders(selectedText)
        sections.append("<selected_text>\n\(promptSelectedText)\n</selected_text>")
        if let surroundingAfter {
            let cleanedAfter = SelectionTransformSupport.strippingAttachmentPlaceholders(surroundingAfter)
            if !cleanedAfter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                sections.append("<after_selection>\n\(cleanedAfter)\n</after_selection>")
            }
        }
        sections.append("<spoken_command>\n\(command)\n</spoken_command>")
        return sections.joined(separator: "\n\n")
    }

    private struct SelectionTransformJSONPayload: Decodable {
        let intent: String?
        let text: String?
    }

    nonisolated static func parseSelectionTransformResponse(
        _ raw: String,
        selectedText: String,
        command: String,
        intentMode: SelectionTransformIntentMode,
        forceEdit: Bool,
        lengthPolicy: CloudProcessingSupport.SelectionTransformLengthPolicy,
        appContext: String? = nil
    ) -> Result<SelectionTransformOutcome, TransformFailure> {
        var working = strippingLeadingThinkBlocks(raw)
        working = strippingOuterCodeFence(working)

        if let payload = decodeSelectionTransformJSON(from: working) {
            let normalizedIntent = payload.intent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if forceEdit {
                if let normalizedIntent, normalizedIntent != "edit" {
                    return .failure(.outputRejected("invalid-format"))
                }
            } else {
                if normalizedIntent == "replace" {
                    return .success(.replace)
                }
                if normalizedIntent == "unclear" {
                    return .success(.unclear)
                }
                if let normalizedIntent, normalizedIntent != "edit" {
                    return .failure(.outputRejected("invalid-format"))
                }
                if normalizedIntent == nil && intentMode == .uncertain {
                    return .failure(.outputRejected("invalid-format"))
                }
            }
            let sanitized = CloudProcessingSupport.sanitizeSelectionTransformOutput(
                selectedText: selectedText,
                result: payload.text,
                command: command,
                lengthPolicy: lengthPolicy,
                structuredReply: true,
                appContext: appContext
            )
            if sanitized.accepted {
                if CloudProcessingSupport.selectionTransformEditRepeatsSpeech(
                    output: sanitized.text,
                    command: command,
                    forceEdit: forceEdit
                ), !CloudProcessingSupport.selectionTransformEditRepeatsSpeech(
                    output: selectedText,
                    command: command,
                    forceEdit: forceEdit
                ) {
                    if intentMode == .uncertain && !forceEdit {
                        return .success(.replace)
                    }
                    return .failure(.outputRejected("command-echo"))
                }
                return .success(.edited(sanitized.text))
            }
            return .failure(.outputRejected(sanitized.reason ?? "unknown"))
        }

        if working.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
            return .failure(.outputRejected("invalid-format"))
        }

        guard intentMode == .likelyEdit || forceEdit else {
            return .failure(.outputRejected("invalid-format"))
        }

        let sanitized = CloudProcessingSupport.sanitizeSelectionTransformOutput(
            selectedText: selectedText,
            result: working,
            command: command,
            lengthPolicy: lengthPolicy,
            structuredReply: false,
            appContext: appContext
        )
        if sanitized.accepted {
            if CloudProcessingSupport.selectionTransformEditRepeatsSpeech(
                output: sanitized.text,
                command: command,
                forceEdit: forceEdit
            ) && !CloudProcessingSupport.selectionTransformEditRepeatsSpeech(
                output: selectedText,
                command: command,
                forceEdit: forceEdit
            ) {
                return .failure(.outputRejected("command-echo"))
            }
            return .success(.edited(sanitized.text))
        }
        return .failure(.outputRejected(sanitized.reason ?? "unknown"))
    }

    private nonisolated static func strippingOuterCodeFence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return trimmed }
        let lines = trimmed.components(separatedBy: "\n")
        guard lines.count >= 2,
              lines.first?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true,
              lines.last?.trimmingCharacters(in: .whitespaces) == "```" else {
            return trimmed
        }
        return lines.dropFirst().dropLast().joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func decodeSelectionTransformJSON(from text: String) -> SelectionTransformJSONPayload? {
        guard let firstBrace = text.firstIndex(of: "{"),
              let lastBrace = text.lastIndex(of: "}"),
              firstBrace < lastBrace else {
            return nil
        }
        let candidate = String(text[firstBrace...lastBrace])
        guard let data = candidate.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(SelectionTransformJSONPayload.self, from: data)
    }

    @MainActor
    static func testConfiguration(
        settings: SettingsManager
    ) async throws -> (engine: String, latencyMs: Int, models: [String], message: String) {
        let start = Date()
        let initialMode = settings.aiProcessingModeEnum
        let capabilities = await probeCapabilities(settings: settings)
        let elapsedMs = { max(1, Int((Date().timeIntervalSince(start) * 1000).rounded())) }

        try Task.checkCancellation()
        let liveMode = settings.aiProcessingModeEnum
        let liveHipaa = settings.hipaaMode
        guard initialMode == liveMode else {
            throw ServiceError.unavailable("AI mode changed while testing — run the test again.")
        }

        let targetEngine: String
        switch liveMode {
        case .byok:
            if liveHipaa {
                throw ServiceError.unavailable("HIPAA mode keeps processing on this Mac — remote API keys are disabled.")
            }
            let byokKey = settings.byokAPIKey(for: settings.aiBYOKProviderEnum, customBaseURL: settings.aiBYOKBaseURL)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !byokKey.isEmpty else {
                throw ServiceError.missingAPIKey(settings.aiBYOKProviderEnum.displayName)
            }
            targetEngine = "byok"
        case .localAI:
            guard LocalAIMeetingRefiner.isAllowedEndpointURL(capabilities.localAIEndpointURL) else {
                throw ServiceError.invalidEndpoint
            }
            if liveHipaa && !LocalAIMeetingRefiner.isLoopbackEndpointURL(capabilities.localAIEndpointURL) {
                throw ServiceError.unavailable("HIPAA mode allows only localhost endpoints.")
            }
            guard capabilities.localAIReachable else {
                throw ServiceError.unavailable("Could not reach \(capabilities.localAIEndpointURL). Make sure Ollama or LM Studio is running.")
            }
            return (
                engine: "\(capabilities.localAIPreset.displayName)",
                latencyMs: elapsedMs(),
                models: capabilities.detectedLocalModels,
                message: capabilities.detectedLocalModels.isEmpty
                    ? "Connected to \(capabilities.localAIEndpointURL)."
                    : "Connected — \(capabilities.detectedLocalModels.count) local model(s) ready."
            )
        case .cli:
            if liveHipaa {
                throw ServiceError.unavailable("HIPAA mode keeps processing on this Mac — subscription CLIs are disabled.")
            }
            guard let cli = AIEngineResolver.selectedCLI(from: capabilities.detectedCLIs, preferred: settings.aiPreferredCLIEnum) else {
                let message = settings.aiPreferredCLIEnum == .auto
                    ? "No supported subscription CLI (Claude Code, Codex CLI, or Gemini CLI) was found on this Mac."
                    : "\(settings.aiPreferredCLIEnum.displayName) was not found on this Mac."
                throw ServiceError.unavailable(message)
            }
            _ = try await SubscriptionCLIRunner.run(
                cli: cli,
                systemPrompt: "Reply with the single word OK.",
                userPrompt: "Ping",
                timeoutSeconds: 20
            )
            return (
                engine: "\(cli.name) (Subscription)",
                latencyMs: elapsedMs(),
                models: capabilities.detectedLocalModels,
                message: "\(cli.name) responded cleanly in isolated single-turn mode."
            )
        case .apple:
            guard capabilities.appleIntelligenceAvailable else {
                throw ServiceError.unavailable(capabilities.appleIntelligenceReason ?? "Apple Intelligence unavailable.")
            }
            targetEngine = "apple"
        case .offline:
            return (
                engine: "Built-in offline",
                latencyMs: elapsedMs(),
                models: capabilities.detectedLocalModels,
                message: "Built-in deterministic offline formatting and citation Q&A are active."
            )
        case .auto:
            targetEngine = AIEngineResolver.resolve(mode: .auto, task: .transcriptAsk, capabilities: capabilities).engineId
        }

        try Task.checkCancellation()

        if targetEngine == "byok" {
            guard !settings.hipaaMode, settings.aiProcessingModeEnum != .offline else {
                throw ServiceError.unavailable("HIPAA mode keeps processing on this Mac.")
            }
            let provider = settings.aiBYOKProviderEnum
            let baseURL = settings.aiBYOKBaseURL
            let apiKey = settings.byokAPIKey(for: provider, customBaseURL: baseURL)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !apiKey.isEmpty else {
                throw ServiceError.missingAPIKey(provider.displayName)
            }
            let model = settings.aiBYOKModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? provider.defaultModel
                : settings.aiBYOKModel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !model.isEmpty else {
                throw ServiceError.unavailable("Enter a model name for \(provider.displayName) first.")
            }
            if provider == .anthropic {
                _ = try await callAnthropic(apiKey: apiKey, model: model, system: "Reply with OK.", user: "Ping", maxTokens: 16)
            } else {
                let endpoint = provider.resolvedEndpointURL(customBaseURL: baseURL)
                guard LocalAIMeetingRefiner.isAllowedEndpointURL(endpoint) else {
                    throw ServiceError.invalidEndpoint
                }
                _ = try await callOpenAICompatible(endpointURL: endpoint, apiKey: apiKey, model: model, system: "Reply with OK.", user: "Ping", maxTokens: 16)
            }
            return (
                engine: "\(provider.displayName) · \(model)",
                latencyMs: elapsedMs(),
                models: capabilities.detectedLocalModels,
                message: "\(provider.displayName) key verified (\(model))."
            )
        }

        if targetEngine == "local_ai" {
            return (
                engine: capabilities.localAIPreset.displayName,
                latencyMs: elapsedMs(),
                models: capabilities.detectedLocalModels,
                message: capabilities.detectedLocalModels.isEmpty
                    ? "Local server reachable at \(capabilities.localAIEndpointURL)."
                    : "Local server ready — \(capabilities.detectedLocalModels.count) model(s) detected."
            )
        }

        if targetEngine == "cli",
           !settings.hipaaMode,
           settings.aiProcessingModeEnum != .offline,
           let cli = AIEngineResolver.selectedCLI(from: capabilities.detectedCLIs, preferred: settings.aiPreferredCLIEnum) {
            _ = try await SubscriptionCLIRunner.run(
                cli: cli,
                systemPrompt: "Reply with the single word OK.",
                userPrompt: "Ping",
                timeoutSeconds: 20
            )
            return (
                engine: "\(cli.name) (Subscription)",
                latencyMs: elapsedMs(),
                models: capabilities.detectedLocalModels,
                message: "\(cli.name) responded cleanly in isolated single-turn mode."
            )
        }

        if targetEngine == "apple", settings.aiProcessingModeEnum != .offline {
            let reply = await AppleFoundationModelProvider.generateText(instructions: "Reply with OK.", prompt: "Ping")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let reply, !reply.isEmpty else {
                throw ServiceError.unavailable("Apple Intelligence did not return a response. Check System Settings › Apple Intelligence & Siri.")
            }
            return (
                engine: "Apple Intelligence (On-device)",
                latencyMs: elapsedMs(),
                models: capabilities.detectedLocalModels,
                message: "Apple Intelligence is ready on this Mac."
            )
        }

        return (
            engine: "Built-in offline",
            latencyMs: elapsedMs(),
            models: capabilities.detectedLocalModels,
            message: "Auto fell back to Built-in offline (configure Local AI, BYOK, or enable Apple Intelligence to upgrade)."
        )
    }

    // MARK: - HTTP helpers

    enum ProbeAuth {
        case denied
        case allowed(apiKey: String?)
    }

    private enum HTTPGetOutcome {
        case response(Data, Int)
        case unreachable
        case failed
    }

    @MainActor
    static func fetchModels(
        endpointURL: String,
        session: URLSession? = nil,
        authorize: @MainActor () -> ProbeAuth
    ) async -> [String]? {
        guard LocalAIMeetingRefiner.isAllowedEndpointURL(endpointURL) else { return nil }
        if let modelsURL = LocalAIMeetingRefiner.modelsListURL(from: endpointURL) {
            guard case .allowed(let liveKey) = authorize() else { return nil }
            switch await get(url: modelsURL, apiKey: liveKey, session: session) {
            case .response(let data, let status):
                if (200..<300).contains(status),
                   let parsed = LocalAIMeetingRefiner.parseModelsResponseStrict(data) {
                    return parsed
                }
            case .unreachable:
                return nil
            case .failed:
                break
            }
        }
        if let tagsURL = LocalAIMeetingRefiner.ollamaTagsFallbackURL(from: endpointURL) {
            guard case .allowed(let liveKey) = authorize() else { return nil }
            if case .response(let data, let status) = await get(url: tagsURL, apiKey: liveKey, session: session),
               (200..<300).contains(status),
               let parsed = LocalAIMeetingRefiner.parseModelsResponseStrict(data) {
                return parsed
            }
        }
        return nil
    }

    private static func isTransportUnreachableError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .cannotConnectToHost, .timedOut, .networkConnectionLost,
             .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }

    private static func get(url: URL, apiKey: String?, session: URLSession? = nil) async -> HTTPGetOutcome {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 0.85
        if let apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, resp) = try await (session ?? probeSession).data(for: req)
            return .response(data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            return isTransportUnreachableError(error) ? .unreachable : .failed
        }
    }

    private static func callAnthropic(
        apiKey: String,
        model: String,
        system: String,
        user: String,
        maxTokens: Int
    ) async throws -> String {
        let url = URL(string: AIBYOKProvider.anthropic.defaultBaseURL)!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let body: [String: Any] = [
            "model": model,
            "max_tokens": max(64, maxTokens),
            "system": system,
            "messages": [
                ["role": "user", "content": user],
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await completionSession.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw ServiceError.httpError(status, safeHTTPStatusMessage(status: status))
        }

        struct AnthropicResponse: Decodable {
            struct Block: Decodable {
                let type: String?
                let text: String?
            }
            let content: [Block]?
        }

        let decoded = try JSONDecoder().decode(AnthropicResponse.self, from: data)
        let text = (decoded.content ?? [])
            .filter { $0.type == "text" }
            .compactMap(\.text)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ServiceError.emptyResponse }
        return text
    }

    private static func callOpenAICompatible(
        endpointURL: String,
        apiKey: String?,
        model: String,
        system: String,
        user: String,
        maxTokens: Int,
        session: URLSession? = nil
    ) async throws -> String {
        guard let url = LocalAIMeetingRefiner.chatCompletionsURL(from: endpointURL) else {
            throw ServiceError.invalidEndpoint
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let body: [String: Any] = [
            "model": model,
            "temperature": 0.15,
            "max_tokens": max(64, maxTokens),
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await (session ?? completionSession).data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw ServiceError.httpError(status, safeHTTPStatusMessage(status: status))
        }

        struct ChatResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message?
            }
            let choices: [Choice]?
        }

        let decoded = try JSONDecoder().decode(ChatResponse.self, from: data)
        guard let text = decoded.choices?.first?.message?.content?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            throw ServiceError.emptyResponse
        }
        return text
    }

    @MainActor
    static func completeWithImage(
        system: String,
        user: String,
        imageBase64: String,
        mimeType: String = "image/png",
        task: AITaskKind,
        settings: SettingsManager,
        maxTokens: Int = 500,
        session: URLSession? = nil
    ) async -> (text: String, engineLabel: String)? {
        guard !Task.isCancelled, !settings.hipaaMode, settings.aiProcessingModeEnum != .offline else { return nil }
        let capabilities = await probeCapabilities(settings: settings, allowCache: true, session: session)
        let currentMode = settings.aiProcessingModeEnum
        guard !Task.isCancelled, !settings.hipaaMode, currentMode != .offline else { return nil }
        let resolved = AIEngineResolver.resolve(mode: currentMode, task: task, capabilities: capabilities)

        func tryBYOKVision() async -> (String, String)? {
            let mode = settings.aiProcessingModeEnum
            guard !Task.isCancelled, !settings.hipaaMode, mode == .auto || mode == .byok else { return nil }
            let provider = settings.aiBYOKProviderEnum
            let baseURL = settings.aiBYOKBaseURL
            let byokKey = settings.byokAPIKey(for: provider, customBaseURL: baseURL)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !byokKey.isEmpty else { return nil }
            let byokModel = settings.aiBYOKModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveModel = byokModel.isEmpty ? provider.defaultModel : byokModel
            guard !effectiveModel.isEmpty else { return nil }
            let label = "\(provider.displayName) · \(effectiveModel)"
            if provider == .anthropic {
                do {
                    let text = try await callAnthropicVision(
                        apiKey: byokKey,
                        model: effectiveModel,
                        system: system,
                        user: user,
                        imageBase64: imageBase64,
                        mimeType: mimeType,
                        maxTokens: maxTokens,
                        session: session
                    )
                    return (text, label)
                } catch {
                    return nil
                }
            }
            let endpoint = provider.resolvedEndpointURL(customBaseURL: baseURL)
            guard LocalAIMeetingRefiner.isAllowedEndpointURL(endpoint) else { return nil }
            do {
                let text = try await callOpenAICompatibleVision(
                    endpointURL: endpoint,
                    apiKey: byokKey,
                    model: effectiveModel,
                    system: system,
                    user: user,
                    imageBase64: imageBase64,
                    mimeType: mimeType,
                    maxTokens: maxTokens,
                    session: session
                )
                return (text, label)
            } catch {
                return nil
            }
        }

        func tryLocalAIVision() async -> (String, String)? {
            let mode = settings.aiProcessingModeEnum
            guard !Task.isCancelled,
                  !settings.hipaaMode,
                  mode == .auto || mode == .localAI,
                  capabilities.localAIReachable,
                  LocalAIMeetingRefiner.isAllowedEndpointURL(capabilities.localAIEndpointURL) else {
                return nil
            }
            let configuredModel = settings.localAIModelName.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveModel = configuredModel.isEmpty
                ? (capabilities.detectedLocalModels.first ?? capabilities.localAIPreset.defaultModel)
                : configuredModel
            guard !effectiveModel.isEmpty else { return nil }
            let key = settings.localAIAPIKey(forEndpoint: capabilities.localAIEndpointURL)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveKey = key.isEmpty ? nil : key
            do {
                let text = try await callOpenAICompatibleVision(
                    endpointURL: capabilities.localAIEndpointURL,
                    apiKey: effectiveKey,
                    model: effectiveModel,
                    system: system,
                    user: user,
                    imageBase64: imageBase64,
                    mimeType: mimeType,
                    maxTokens: maxTokens,
                    session: session
                )
                return (text, "\(capabilities.localAIPreset.displayName) · \(effectiveModel)")
            } catch {
                return nil
            }
        }

        switch resolved.engineId {
        case "byok":
            if let hit = await tryBYOKVision() { return hit }
            return await tryLocalAIVision()
        case "local_ai":
            if let hit = await tryLocalAIVision() { return hit }
            return await tryBYOKVision()
        default:
            if let hit = await tryBYOKVision() { return hit }
            return await tryLocalAIVision()
        }
    }

    private static func callAnthropicVision(
        apiKey: String,
        model: String,
        system: String,
        user: String,
        imageBase64: String,
        mimeType: String,
        maxTokens: Int,
        session: URLSession? = nil
    ) async throws -> String {
        guard let url = URL(string: AIBYOKProvider.anthropic.defaultBaseURL) else {
            throw ServiceError.invalidEndpoint
        }
        struct ImageSource: Encodable {
            let type: String
            let media_type: String
            let data: String
        }
        struct ContentBlock: Encodable {
            let type: String
            let text: String?
            let source: ImageSource?
        }
        struct Message: Encodable {
            let role: String
            let content: [ContentBlock]
        }
        struct Payload: Encodable {
            let model: String
            let max_tokens: Int
            let system: String
            let messages: [Message]
        }
        let body = Payload(
            model: model,
            max_tokens: max(64, maxTokens),
            system: system,
            messages: [
                Message(
                    role: "user",
                    content: [
                        ContentBlock(
                            type: "image",
                            text: nil,
                            source: ImageSource(type: "base64", media_type: mimeType, data: imageBase64)
                        ),
                        ContentBlock(type: "text", text: user, source: nil),
                    ]
                )
            ]
        )
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await (session ?? completionSession).data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw ServiceError.httpError(status, safeHTTPStatusMessage(status: status))
        }
        struct AnthropicResponse: Decodable {
            struct Block: Decodable {
                let type: String?
                let text: String?
            }
            let content: [Block]?
        }
        let decoded = try JSONDecoder().decode(AnthropicResponse.self, from: data)
        let text = (decoded.content ?? [])
            .filter { $0.type == "text" }
            .compactMap(\.text)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ServiceError.emptyResponse }
        return text
    }

    private static func callOpenAICompatibleVision(
        endpointURL: String,
        apiKey: String?,
        model: String,
        system: String,
        user: String,
        imageBase64: String,
        mimeType: String,
        maxTokens: Int,
        session: URLSession? = nil
    ) async throws -> String {
        guard let url = LocalAIMeetingRefiner.chatCompletionsURL(from: endpointURL) else {
            throw ServiceError.invalidEndpoint
        }
        struct ImageURLRef: Encodable {
            let url: String
        }
        struct ContentPart: Encodable {
            let type: String
            let text: String?
            let image_url: ImageURLRef?
        }
        struct UserMessage: Encodable {
            let role: String
            let content: [ContentPart]
        }
        struct SystemMessage: Encodable {
            let role: String
            let content: String
        }
        struct EncodableMessage: Encodable {
            let system: SystemMessage?
            let user: UserMessage?

            func encode(to encoder: Encoder) throws {
                if let system {
                    try system.encode(to: encoder)
                } else if let user {
                    try user.encode(to: encoder)
                }
            }
        }
        struct Payload: Encodable {
            let model: String
            let temperature: Double
            let max_tokens: Int
            let messages: [EncodableMessage]
        }
        let dataURI = "data:\(mimeType);base64,\(imageBase64)"
        let body = Payload(
            model: model,
            temperature: 0.15,
            max_tokens: max(64, maxTokens),
            messages: [
                EncodableMessage(system: SystemMessage(role: "system", content: system), user: nil),
                EncodableMessage(
                    system: nil,
                    user: UserMessage(
                        role: "user",
                        content: [
                            ContentPart(type: "text", text: user, image_url: nil),
                            ContentPart(type: "image_url", text: nil, image_url: ImageURLRef(url: dataURI)),
                        ]
                    )
                ),
            ]
        )
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await (session ?? completionSession).data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw ServiceError.httpError(status, safeHTTPStatusMessage(status: status))
        }
        struct ChatResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message?
            }
            let choices: [Choice]?
        }
        let decoded = try JSONDecoder().decode(ChatResponse.self, from: data)
        guard let text = decoded.choices?.first?.message?.content?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            throw ServiceError.emptyResponse
        }
        return text
    }
}
