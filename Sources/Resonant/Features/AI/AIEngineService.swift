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

    @MainActor
    static func probeCapabilities(settings: SettingsManager) async -> AICapabilities {
        let initialMode = settings.aiProcessingModeEnum
        let initialPreset = LocalAIProviderPreset(rawValue: settings.localAIProviderPreset) ?? .ollama
        let configuredEndpoint = settings.localAIEndpointURL

        let authorizeConfiguredEndpoint: @MainActor () -> ProbeAuth = {
            guard !Task.isCancelled else { return .denied }
            let liveEndpoint = settings.localAIEndpointURL
            guard LocalAIMeetingRefiner.endpointOrigin(of: liveEndpoint)
                    == LocalAIMeetingRefiner.endpointOrigin(of: configuredEndpoint),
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

        if case .allowed = authorizeConfiguredEndpoint(),
           let models = await fetchModels(endpointURL: configuredEndpoint, authorize: authorizeConfiguredEndpoint) {
            localReachable = true
            detectedModels = models
        } else if !Task.isCancelled,
                  settings.aiProcessingModeEnum == .auto,
                  initialMode == .auto,
                  (LocalAIProviderPreset(rawValue: settings.localAIProviderPreset) ?? .ollama) == .ollama,
                  settings.localAIEndpointURL == LocalAIProviderPreset.ollama.defaultEndpointURL {
            // Also check LM Studio's default localhost port cleanly when user left Ollama at default.
            let lmEndpoint = LocalAIProviderPreset.lmStudio.defaultEndpointURL
            let authorizeLoopbackFallback: @MainActor () -> ProbeAuth = {
                guard !Task.isCancelled,
                      settings.aiProcessingModeEnum == .auto,
                      (LocalAIProviderPreset(rawValue: settings.localAIProviderPreset) ?? .ollama) == .ollama,
                      settings.localAIEndpointURL == LocalAIProviderPreset.ollama.defaultEndpointURL else {
                    return .denied
                }
                return .allowed(apiKey: nil)
            }
            if let lmModels = await fetchModels(endpointURL: lmEndpoint, authorize: authorizeLoopbackFallback) {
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

        let clis = await Task.detached(priority: .userInitiated) {
            SubscriptionCLIRunner.detectInstalled()
        }.value

        return AICapabilities(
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
    }

    @MainActor
    static func complete(
        system: String,
        user: String,
        task: AITaskKind,
        settings: SettingsManager,
        maxTokens: Int = 1200
    ) async -> (text: String, engineLabel: String)? {
        guard !Task.isCancelled,
              settings.aiProcessingModeEnum != .offline,
              (task != .dictationCleanup || settings.aiDictationCleanupEnabled)
        else { return nil }
        let initialMode = settings.aiProcessingModeEnum
        let capabilities = await probeCapabilities(settings: settings)
        let resolved = AIEngineResolver.resolve(mode: initialMode, task: task, capabilities: capabilities)

        // Re-check live privacy, mode, cleanup toggle, credentials, and task cancellation immediately
        // before every dispatch so mid-flight changes never leak a subsequent request.
        func isAllowedNow(_ engine: String) -> Bool {
            guard !Task.isCancelled else { return false }
            if task == .dictationCleanup && !settings.aiDictationCleanupEnabled {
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
            guard !effectiveModel.isEmpty else { return nil }
            let label = "\(provider.displayName) · \(effectiveModel)"
            if provider == .anthropic {
                if let text = try? await callAnthropic(apiKey: byokKey, model: effectiveModel, system: system, user: user, maxTokens: maxTokens) {
                    return (text, label)
                }
                return nil
            }
            let endpoint = provider.resolvedEndpointURL(customBaseURL: baseURL)
            guard LocalAIMeetingRefiner.isAllowedEndpointURL(endpoint) else { return nil }
            if let text = try? await callOpenAICompatible(endpointURL: endpoint, apiKey: byokKey, model: effectiveModel, system: system, user: user, maxTokens: maxTokens) {
                return (text, label)
            }
            return nil
        }

        func tryLocalAI() async -> (String, String)? {
            guard isAllowedNow("local_ai"),
                  capabilities.localAIReachable,
                  LocalAIMeetingRefiner.isAllowedEndpointURL(capabilities.localAIEndpointURL),
                  (!settings.hipaaMode || LocalAIMeetingRefiner.isLoopbackEndpointURL(capabilities.localAIEndpointURL))
            else { return nil }

            let liveEndpoint = settings.localAIEndpointURL
            let liveEndpointOrigin = LocalAIMeetingRefiner.endpointOrigin(of: liveEndpoint)
            let targetOrigin = LocalAIMeetingRefiner.endpointOrigin(of: capabilities.localAIEndpointURL)
            let isConfiguredEndpoint = targetOrigin != nil && targetOrigin == liveEndpointOrigin
            let isValidAutodetectedLoopback = capabilities.localAIUsedAutodetectedLoopback
                && settings.aiProcessingModeEnum == .auto
                && liveEndpoint == LocalAIProviderPreset.ollama.defaultEndpointURL
                && LocalAIMeetingRefiner.isLoopbackEndpointURL(capabilities.localAIEndpointURL)
            guard isConfiguredEndpoint || isValidAutodetectedLoopback else {
                return nil
            }

            let configuredModel = settings.localAIModelName.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveModel = configuredModel.isEmpty
                ? (capabilities.detectedLocalModels.first ?? capabilities.localAIPreset.defaultModel)
                : configuredModel
            guard !effectiveModel.isEmpty else { return nil }

            let liveLocalKey = isConfiguredEndpoint
                ? settings.localAIAPIKey(forEndpoint: capabilities.localAIEndpointURL)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            let effectiveKey = liveLocalKey.isEmpty ? nil : liveLocalKey

            let label = "\(capabilities.localAIPreset.displayName) · \(effectiveModel)"
            if let text = try? await callOpenAICompatible(
                endpointURL: capabilities.localAIEndpointURL,
                apiKey: effectiveKey,
                model: effectiveModel,
                system: system,
                user: user,
                maxTokens: maxTokens
            ) {
                return (text, label)
            }
            return nil
        }

        func tryCLI() async -> (String, String)? {
            guard isAllowedNow("cli"),
                  let cli = AIEngineResolver.selectedCLI(from: capabilities.detectedCLIs, preferred: settings.aiPreferredCLIEnum)
            else { return nil }
            if let text = try? await SubscriptionCLIRunner.run(cli: cli, systemPrompt: system, userPrompt: user, timeoutSeconds: 60) {
                return (text, "\(cli.name) (Subscription)")
            }
            return nil
        }

        func tryApple() async -> (String, String)? {
            guard isAllowedNow("apple"), AppleFoundationModelProvider.isAvailable else { return nil }
            if let text = await AppleFoundationModelProvider.generateText(instructions: system, prompt: user) {
                return (text, "Apple Intelligence (On-device)")
            }
            return nil
        }

        switch resolved.engineId {
        case "byok":
            if let hit = await tryBYOK() { return hit }
            if settings.aiProcessingModeEnum == .auto {
                if let hit = await tryLocalAI() { return hit }
                if let hit = await tryCLI() { return hit }
                if let hit = await tryApple() { return hit }
            }
        case "local_ai":
            if let hit = await tryLocalAI() { return hit }
            if settings.aiProcessingModeEnum == .auto {
                if let hit = await tryCLI() { return hit }
                if let hit = await tryApple() { return hit }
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
    static func cleanupDictation(
        transcript: String,
        contextHint: String?,
        dictionaryTerms: [String],
        settings: SettingsManager
    ) async -> (text: String, engineLabel: String)? {
        guard settings.aiDictationCleanupEnabled,
              !Task.isCancelled,
              settings.aiProcessingModeEnum != .offline else { return nil }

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
        let hasExternalCandidate = hasValidBYOK || hasAllowedLocal

        if !hasExternalCandidate, mode == .auto || mode == .apple {
            if let appleCleaned = await AppleFoundationModelProvider.cleanupDictation(
                transcript: transcript,
                contextHint: contextHint,
                dictionaryTerms: dictionaryTerms
            ) {
                return (appleCleaned, "Apple Intelligence (On-device)")
            }
            return nil
        }

        var parts: [String] = []
        if let contextHint, !contextHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append("Context: \(contextHint)")
        }
        if !dictionaryTerms.isEmpty {
            parts.append("Preferred terms/spellings: \(dictionaryTerms.prefix(40).joined(separator: ", "))")
        }
        parts.append("Raw dictation:\n\(transcript)")

        let system = """
        Clean up dictated speech punctuation, capitalization, paragraphing, and obvious speech-to-text errors.
        Keep the speaker's exact meaning, facts, numbers, and names intact.
        Output ONLY the cleaned text with no quotes, markdown wrapper, or preamble.
        """
        return await complete(
            system: system,
            user: parts.joined(separator: "\n\n"),
            task: .dictationCleanup,
            settings: settings,
            maxTokens: 700
        )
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
                throw ServiceError.unavailable("Claude Code CLI (`claude`) was not found on this Mac.")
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
                message: "\(cli.name) responded cleanly in zero-tool single-turn mode."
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
                message: "\(cli.name) responded cleanly in zero-tool single-turn mode."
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

    @MainActor
    static func fetchModels(
        endpointURL: String,
        session: URLSession? = nil,
        authorize: @MainActor () -> ProbeAuth
    ) async -> [String]? {
        guard LocalAIMeetingRefiner.isAllowedEndpointURL(endpointURL) else { return nil }
        if let modelsURL = LocalAIMeetingRefiner.modelsListURL(from: endpointURL) {
            guard case .allowed(let liveKey) = authorize() else { return nil }
            if let (data, status) = await get(url: modelsURL, apiKey: liveKey, session: session),
               (200..<300).contains(status),
               let parsed = LocalAIMeetingRefiner.parseModelsResponseStrict(data) {
                return parsed
            }
        }
        if let tagsURL = LocalAIMeetingRefiner.ollamaTagsFallbackURL(from: endpointURL) {
            guard case .allowed(let liveKey) = authorize() else { return nil }
            if let (data, status) = await get(url: tagsURL, apiKey: liveKey, session: session),
               (200..<300).contains(status),
               let parsed = LocalAIMeetingRefiner.parseModelsResponseStrict(data) {
                return parsed
            }
        }
        return nil
    }

    private static func get(url: URL, apiKey: String?, session: URLSession? = nil) async -> (Data, Int)? {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 0.85
        if let apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, resp) = try? await (session ?? probeSession).data(for: req) else { return nil }
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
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
        maxTokens: Int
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

        let (data, response) = try await completionSession.data(for: request)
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
