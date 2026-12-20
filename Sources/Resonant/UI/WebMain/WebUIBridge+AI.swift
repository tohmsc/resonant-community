import Foundation

/// Bridge handlers for unified AI Processing (Auto, Apple Intelligence,
/// Local AI via Ollama/LM Studio, Bring Your Own Key, and Subscription CLI).
/// Never exposes raw API keys over the JS bridge.
extension WebUIBridge {

    struct AppleIntelligenceDTO: Encodable, Equatable {
        let available: Bool
        let reason: String?
    }

    struct BYOKDTO: Encodable, Equatable {
        let provider: String
        let model: String
        let defaultModel: String
        let baseUrl: String
        let hasKey: Bool
        let keyHint: String?
    }

    struct LocalAIDTO: Encodable, Equatable {
        let preset: String
        let endpointUrl: String
        let model: String
        let hasKey: Bool
        let keyHint: String?
        let reachable: Bool
        let detectedModels: [String]
    }

    struct CLIDTO: Encodable, Equatable {
        let preferred: String
        let detected: [DetectedCLI]
    }

    struct AIStatusDTO: Encodable, Equatable {
        let mode: String
        let dictationCleanupEnabled: Bool
        let useCLIInAuto: Bool
        let resolvedDictation: AIEngineResolution
        let resolvedMeetings: AIEngineResolution
        let appleIntelligence: AppleIntelligenceDTO
        let byok: BYOKDTO
        let localAI: LocalAIDTO
        let cli: CLIDTO
    }

    struct AITestResultDTO: Encodable, Equatable {
        let ok: Bool
        let engine: String
        let latencyMs: Int
        let models: [String]
        let message: String
    }

    private struct AIUpdateParams: Decodable {
        var mode: String?
        var dictationCleanupEnabled: Bool?
        var useCLIInAuto: Bool?
        var byokProvider: String?
        var byokModel: String?
        var byokBaseUrl: String?
        var byokApiKey: String?
        var localAIPreset: String?
        var localAIEndpointUrl: String?
        var localAIModel: String?
        var localAIApiKey: String?
        var preferredCLI: String?
    }

    private struct AIClearKeyParams: Decodable {
        let target: String
    }

    private struct AIStatusParams: Decodable {
        var forceRefresh: Bool?
    }

    func handleAI(method: String, params: [String: Any]) async throws -> any Encodable {
        let appState = try requireAppState()

        switch method {
        case "ai.status":
            let p = try? BridgeParams.decode(AIStatusParams.self, from: params)
            return await aiStatusDTO(appState: appState, allowCache: !(p?.forceRefresh ?? false))

        case "ai.update":
            let p = try BridgeParams.decode(AIUpdateParams.self, from: params)
            let settings = appState.settingsManager
            if let rawMode = p.mode, let mode = AIProcessingMode(rawValue: rawMode) {
                settings.aiProcessingMode = mode.rawValue
            }
            if let enabled = p.dictationCleanupEnabled {
                settings.aiDictationCleanupEnabled = enabled
            }
            if let useCLI = p.useCLIInAuto {
                settings.aiUseCLIInAuto = useCLI
            }
            if let rawProvider = p.byokProvider, let provider = AIBYOKProvider(rawValue: rawProvider) {
                settings.aiBYOKProvider = provider.rawValue
            }
            if let model = p.byokModel {
                settings.aiBYOKModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let baseUrl = p.byokBaseUrl {
                let trimmed = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && !LocalAIMeetingRefiner.isAllowedEndpointURL(trimmed) {
                    throw BridgeError(errorDescription: "Enter an HTTPS URL (or localhost http:// for a local endpoint).")
                }
                settings.aiBYOKBaseURL = trimmed
            }
            if let incomingKey = p.byokApiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
               !incomingKey.isEmpty {
                let provider = settings.aiBYOKProviderEnum
                if provider == .custom && LocalAIMeetingRefiner.endpointOrigin(of: settings.aiBYOKBaseURL) == nil {
                    throw BridgeError(errorDescription: "Enter a valid https:// Base URL before saving a Custom API key.")
                }
                settings.setBYOKAPIKey(incomingKey, for: provider, customBaseURL: settings.aiBYOKBaseURL)
            }
            if let rawPreset = p.localAIPreset, let preset = LocalAIProviderPreset(rawValue: rawPreset) {
                settings.localAIProviderPreset = preset.rawValue
                if p.localAIEndpointUrl == nil {
                    settings.localAIEndpointURL = preset.defaultEndpointURL
                }
            }
            if let endpoint = p.localAIEndpointUrl {
                let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
                guard LocalAIMeetingRefiner.isAllowedEndpointURL(trimmed) else {
                    throw BridgeError(errorDescription: "Local AI requires http://localhost (127.0.0.1) or an https:// URL.")
                }
                settings.localAIEndpointURL = trimmed
            }
            if let model = p.localAIModel {
                settings.localAIModelName = model.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let incomingLocalKey = p.localAIApiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
               !incomingLocalKey.isEmpty {
                guard LocalAIMeetingRefiner.endpointOrigin(of: settings.localAIEndpointURL) != nil else {
                    throw BridgeError(errorDescription: "Enter a valid Endpoint URL before saving a Local AI API key.")
                }
                settings.setLocalAIAPIKey(incomingLocalKey, forEndpoint: settings.localAIEndpointURL)
            }
            if let rawCLI = p.preferredCLI, let cli = AISubscriptionCLI(rawValue: rawCLI) {
                settings.aiPreferredCLI = cli.rawValue
            }
            AIEngineService.invalidateProbeCache()
            push("meeting.changed", payload: nil)
            return await aiStatusDTO(appState: appState, allowCache: false)

        case "ai.clearKey":
            let p = try BridgeParams.decode(AIClearKeyParams.self, from: params, errorDescription: "ai.clearKey needs target")
            switch p.target {
            case "byok":
                appState.settingsManager.setBYOKAPIKey("", for: appState.settingsManager.aiBYOKProviderEnum, customBaseURL: appState.settingsManager.aiBYOKBaseURL)
            case "local_ai":
                appState.settingsManager.setLocalAIAPIKey("", forEndpoint: appState.settingsManager.localAIEndpointURL)
            default:
                throw BridgeError(errorDescription: "Unknown key target \(p.target)")
            }
            AIEngineService.invalidateProbeCache()
            push("meeting.changed", payload: nil)
            return await aiStatusDTO(appState: appState, allowCache: false)

        case "ai.test":
            do {
                let res = try await AIEngineService.testConfiguration(settings: appState.settingsManager)
                return AITestResultDTO(
                    ok: true,
                    engine: res.engine,
                    latencyMs: res.latencyMs,
                    models: res.models,
                    message: res.message
                )
            } catch {
                let safeMessage: String
                if let serviceError = error as? AIEngineService.ServiceError {
                    safeMessage = serviceError.localizedDescription
                } else if let cliError = error as? SubscriptionCLIRunner.CLIError {
                    safeMessage = cliError.localizedDescription
                } else {
                    safeMessage = "Connection failed. Check the endpoint URL, network, and credentials."
                }
                return AITestResultDTO(
                    ok: false,
                    engine: "",
                    latencyMs: 0,
                    models: [],
                    message: safeMessage
                )
            }

        default:
            throw BridgeError(errorDescription: "Unknown AI method \(method)")
        }
    }

    private func aiStatusDTO(appState: AppState, allowCache: Bool = true) async -> AIStatusDTO {
        let settings = appState.settingsManager
        let capabilities = await AIEngineService.probeCapabilities(settings: settings, allowCache: allowCache)
        let mode = settings.aiProcessingModeEnum
        let byokProvider = settings.aiBYOKProviderEnum
        let rawByokKey = settings.byokAPIKey(for: byokProvider, customBaseURL: settings.aiBYOKBaseURL)
        let rawLocalKey = settings.localAIAPIKey(forEndpoint: settings.localAIEndpointURL)

        return AIStatusDTO(
            mode: mode.rawValue,
            dictationCleanupEnabled: settings.aiDictationCleanupEnabled,
            useCLIInAuto: settings.aiUseCLIInAuto,
            resolvedDictation: AIEngineResolver.resolve(mode: mode, task: .dictationCleanup, capabilities: capabilities),
            resolvedMeetings: AIEngineResolver.resolve(mode: mode, task: .meetingNotes, capabilities: capabilities),
            appleIntelligence: AppleIntelligenceDTO(
                available: capabilities.appleIntelligenceAvailable,
                reason: capabilities.appleIntelligenceReason
            ),
            byok: BYOKDTO(
                provider: byokProvider.rawValue,
                model: settings.aiBYOKModel,
                defaultModel: byokProvider.defaultModel,
                baseUrl: settings.aiBYOKBaseURL,
                hasKey: !rawByokKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                keyHint: AIEngineResolver.maskAPIKey(rawByokKey)
            ),
            localAI: LocalAIDTO(
                preset: capabilities.localAIPreset.rawValue,
                endpointUrl: settings.localAIEndpointURL,
                model: settings.localAIModelName,
                hasKey: !rawLocalKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                keyHint: AIEngineResolver.maskAPIKey(rawLocalKey),
                reachable: capabilities.localAIReachable,
                detectedModels: capabilities.detectedLocalModels
            ),
            cli: CLIDTO(
                preferred: settings.aiPreferredCLIEnum.rawValue,
                detected: capabilities.detectedCLIs
            )
        )
    }
}
