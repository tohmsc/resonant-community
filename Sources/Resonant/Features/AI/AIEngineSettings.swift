import Foundation

enum AIProcessingMode: String, CaseIterable, Codable, Sendable {
    case auto
    case apple
    case localAI = "local_ai"
    case byok
    case cli
    case offline
}

enum AIBYOKProvider: String, CaseIterable, Codable, Sendable {
    case anthropic
    case openai
    case gemini
    case openrouter
    case custom

    var displayName: String {
        switch self {
        case .anthropic: "Anthropic"
        case .openai: "OpenAI"
        case .gemini: "Google Gemini"
        case .openrouter: "OpenRouter"
        case .custom: "Custom (OpenAI-compatible)"
        }
    }

    var defaultModel: String {
        switch self {
        case .anthropic: "claude-sonnet-4-5"
        case .openai: "gpt-4.1-mini"
        case .gemini: "gemini-2.5-flash"
        case .openrouter: "anthropic/claude-sonnet-4.5"
        case .custom: ""
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .anthropic: "https://api.anthropic.com/v1/messages"
        case .openai: "https://api.openai.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai"
        case .openrouter: "https://openrouter.ai/api/v1"
        case .custom: ""
        }
    }

    var keyPlaceholder: String {
        switch self {
        case .anthropic: "sk-ant-..."
        case .openai: "sk-..."
        case .gemini: "AIza..."
        case .openrouter: "sk-or-..."
        case .custom: "API key"
        }
    }

    /// Named providers always resolve to their fixed official endpoint so a previously saved
    /// custom URL can never receive another provider's key or transcript.
    func resolvedEndpointURL(customBaseURL: String) -> String {
        switch self {
        case .anthropic: Self.anthropic.defaultBaseURL
        case .openai: Self.openai.defaultBaseURL
        case .gemini: Self.gemini.defaultBaseURL
        case .openrouter: Self.openrouter.defaultBaseURL
        case .custom: customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

enum AISubscriptionCLI: String, CaseIterable, Codable, Sendable {
    case auto
    case claude
    case codex
    case gemini

    var displayName: String {
        switch self {
        case .auto: "Automatic"
        case .claude: "Claude Code"
        case .codex: "Codex CLI (ChatGPT)"
        case .gemini: "Gemini CLI"
        }
    }
}

enum AITaskKind: Sendable {
    case dictationCleanup
    case selectionTransform
    case meetingNotes
    case transcriptAsk
}

struct DetectedCLI: Encodable, Equatable, Sendable {
    let id: String
    let name: String
    let path: String
}

struct AICapabilities: Sendable {
    let appleIntelligenceAvailable: Bool
    let appleIntelligenceReason: String?
    let byokConfigured: Bool
    let byokProvider: AIBYOKProvider
    let byokModel: String
    let byokBaseURL: String
    let localAIReachable: Bool
    let localAIPreset: LocalAIProviderPreset
    let localAIEndpointURL: String
    let localAIModel: String
    let detectedLocalModels: [String]
    let detectedCLIs: [DetectedCLI]
    let preferredCLI: AISubscriptionCLI
    let useCLIInAuto: Bool
    let hipaaMode: Bool
    let localAIUsedAutodetectedLoopback: Bool

    init(
        appleIntelligenceAvailable: Bool,
        appleIntelligenceReason: String?,
        byokConfigured: Bool,
        byokProvider: AIBYOKProvider,
        byokModel: String,
        byokBaseURL: String,
        localAIReachable: Bool,
        localAIPreset: LocalAIProviderPreset,
        localAIEndpointURL: String,
        localAIModel: String,
        detectedLocalModels: [String],
        detectedCLIs: [DetectedCLI],
        preferredCLI: AISubscriptionCLI,
        useCLIInAuto: Bool,
        hipaaMode: Bool = false,
        localAIUsedAutodetectedLoopback: Bool = false
    ) {
        self.appleIntelligenceAvailable = appleIntelligenceAvailable
        self.appleIntelligenceReason = appleIntelligenceReason
        self.byokConfigured = byokConfigured
        self.byokProvider = byokProvider
        self.byokModel = byokModel
        self.byokBaseURL = byokBaseURL
        self.localAIReachable = localAIReachable
        self.localAIPreset = localAIPreset
        self.localAIEndpointURL = localAIEndpointURL
        self.localAIModel = localAIModel
        self.detectedLocalModels = detectedLocalModels
        self.detectedCLIs = detectedCLIs
        self.preferredCLI = preferredCLI
        self.useCLIInAuto = useCLIInAuto
        self.hipaaMode = hipaaMode
        self.localAIUsedAutodetectedLoopback = localAIUsedAutodetectedLoopback
    }
}

struct AIEngineResolution: Encodable, Equatable, Sendable {
    let engineId: String
    let label: String
    let detail: String
}

enum AIEngineResolver {

    /// Picks the active subscription CLI for Meetings & Ask.
    /// `.auto` chooses the first installed CLI in priority order; an explicit selection matches only that CLI.
    static func selectedCLI(from detected: [DetectedCLI], preferred: AISubscriptionCLI) -> DetectedCLI? {
        switch preferred {
        case .auto:
            for id in ["claude", "codex", "gemini"] {
                if let hit = detected.first(where: { $0.id == id }) {
                    return hit
                }
            }
            return detected.first
        case .claude, .codex, .gemini:
            return detected.first(where: { $0.id == preferred.rawValue })
        }
    }

    static func resolve(
        mode: AIProcessingMode,
        task: AITaskKind,
        capabilities: AICapabilities
    ) -> AIEngineResolution {
        func byokResolution() -> AIEngineResolution {
            let trimmedModel = capabilities.byokModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveModel = trimmedModel.isEmpty ? capabilities.byokProvider.defaultModel : trimmedModel
            let suffix = effectiveModel.isEmpty ? "" : " · \(effectiveModel)"
            return AIEngineResolution(
                engineId: "byok",
                label: "\(capabilities.byokProvider.displayName)\(suffix)",
                detail: "Runs directly from your Mac using your Keychain-stored API key."
            )
        }

        func localAIResolution() -> AIEngineResolution {
            let trimmedModel = capabilities.localAIModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveModel = trimmedModel.isEmpty
                ? (capabilities.detectedLocalModels.first ?? capabilities.localAIPreset.defaultModel)
                : trimmedModel
            let suffix = effectiveModel.isEmpty ? "" : " · \(effectiveModel)"
            return AIEngineResolution(
                engineId: "local_ai",
                label: "\(capabilities.localAIPreset.displayName)\(suffix)",
                detail: "Connected to your local OpenAI-compatible runtime at \(capabilities.localAIEndpointURL)."
            )
        }

        func cliResolution(for cli: DetectedCLI) -> AIEngineResolution {
            AIEngineResolution(
                engineId: "cli",
                label: "\(cli.name) (Subscription)",
                detail: "Uses your signed-in local \(cli.name) in isolated single-turn mode."
            )
        }

        func appleResolution(detail: String = "Runs natively on this Mac via Apple Foundation Models.") -> AIEngineResolution {
            AIEngineResolution(
                engineId: "apple",
                label: "Apple Intelligence (On-device)",
                detail: detail
            )
        }

        func offlineResolution(detail: String) -> AIEngineResolution {
            AIEngineResolution(
                engineId: "offline",
                label: "Built-in offline",
                detail: detail
            )
        }

        func onDeviceFallback(detail: String) -> AIEngineResolution {
            if capabilities.appleIntelligenceAvailable {
                return appleResolution(detail: detail)
            }
            return offlineResolution(detail: detail)
        }

        let allowRemote = !capabilities.hipaaMode
        let localIsLoopback = LocalAIMeetingRefiner.isLoopbackEndpointURL(capabilities.localAIEndpointURL)
        let localAllowed = capabilities.localAIReachable && (allowRemote || localIsLoopback)
        let byokAllowed = capabilities.byokConfigured && allowRemote
        let cliCandidate = selectedCLI(from: capabilities.detectedCLIs, preferred: capabilities.preferredCLI)

        switch mode {
        case .offline:
            return offlineResolution(detail: "Deterministic on-device punctuation and keyword/citation Q&A.")

        case .auto:
            if byokAllowed {
                return byokResolution()
            }
            if localAllowed {
                return localAIResolution()
            }
            if allowRemote,
               task != .dictationCleanup && task != .selectionTransform,
               capabilities.useCLIInAuto,
               let cli = cliCandidate {
                return cliResolution(for: cli)
            }
            if capabilities.appleIntelligenceAvailable {
                return appleResolution()
            }
            return offlineResolution(
                detail: capabilities.appleIntelligenceReason
                    ?? "Deterministic on-device formatting and keyword/citation Q&A."
            )

        case .byok:
            if !allowRemote {
                return onDeviceFallback(detail: "HIPAA mode keeps processing on this Mac — remote API keys are disabled.")
            }
            if capabilities.byokConfigured {
                return byokResolution()
            }
            return onDeviceFallback(
                detail: "Add a \(capabilities.byokProvider.displayName) API key to enable BYOK — falling back for now."
            )

        case .localAI:
            if capabilities.hipaaMode && !localIsLoopback {
                return onDeviceFallback(detail: "HIPAA mode allows only localhost endpoints — staying on-device.")
            }
            if localAllowed {
                return localAIResolution()
            }
            return onDeviceFallback(
                detail: "Local AI server unreachable at \(capabilities.localAIEndpointURL) — check Ollama or LM Studio."
            )

        case .cli:
            if !allowRemote {
                return onDeviceFallback(detail: "HIPAA mode keeps processing on this Mac — subscription CLIs are disabled.")
            }
            if task == .dictationCleanup {
                return onDeviceFallback(detail: "Subscription CLIs are reserved for Meetings & Ask so dictation stays instant.")
            }
            if task == .selectionTransform {
                return onDeviceFallback(detail: "Subscription CLIs are reserved for Meetings & Ask so selection edits stay fast.")
            }
            if let cli = cliCandidate {
                return cliResolution(for: cli)
            }
            let missingName = capabilities.preferredCLI == .auto
                ? "Subscription CLI (Claude Code, Codex, or Gemini)"
                : capabilities.preferredCLI.displayName
            return onDeviceFallback(detail: "\(missingName) not found — using built-in fallback for now.")

        case .apple:
            if capabilities.appleIntelligenceAvailable {
                return appleResolution()
            }
            return offlineResolution(
                detail: capabilities.appleIntelligenceReason ?? "Apple Intelligence is unavailable on this Mac."
            )
        }
    }

    static func maskAPIKey(_ key: String) -> String? {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count <= 8 {
            return "••••"
        }
        return "\(trimmed.prefix(4))…\(trimmed.suffix(4))"
    }
}
