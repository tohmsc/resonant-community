import Foundation

enum CommandWebhookPreset: String, Codable, CaseIterable, Sendable {
    case grokbot
    case openclaw
    case agentThread = "agent-thread"
    case custom
}

enum CommandWebhookAuthMode: String, Codable, CaseIterable, Sendable {
    case none
    case bearer
    case header
    case hmac
}

enum CommandWebhookPayloadFormat: String, Codable, CaseIterable, Sendable {
    case text
    case message
    case prompt
    case content
    case envelope
}

enum CommandReplyMode: String, Codable, CaseIterable, Sendable {
    case adaptive
    case pill
    case openApp
}

struct CommandExecutionContext: Equatable, Sendable {
    var folderPath: String?
    var appName: String?
    var bundleId: String?
    var windowTitle: String?
    var selectedText: String?

    init(
        folderPath: String? = nil,
        appName: String? = nil,
        bundleId: String? = nil,
        windowTitle: String? = nil,
        selectedText: String? = nil
    ) {
        self.folderPath = folderPath
        self.appName = appName
        self.bundleId = bundleId
        self.windowTitle = windowTitle
        self.selectedText = selectedText
    }
}

struct CommandWebhookTestResult: Encodable, Equatable, Sendable {
    let ok: Bool
    let statusCode: Int?
    let latencyMs: Int
    let message: String
    let responsePreview: String?
}

struct CommandWebhookDestination: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var name: String
    var preset: CommandWebhookPreset
    var url: String
    var authMode: CommandWebhookAuthMode
    var authHeaderName: String?
    var signaturePrefix: String?
    var payloadFormat: CommandWebhookPayloadFormat
    var triggerPrefix: String?
    var includeContext: Bool
    var extraHeaderNames: [String]
    var enabled: Bool

    init(
        id: String = CommandWebhookDestination.makeID(),
        name: String,
        preset: CommandWebhookPreset = .custom,
        url: String,
        authMode: CommandWebhookAuthMode = .bearer,
        authHeaderName: String? = nil,
        signaturePrefix: String? = nil,
        payloadFormat: CommandWebhookPayloadFormat = .text,
        triggerPrefix: String? = nil,
        includeContext: Bool = false,
        extraHeaderNames: [String] = [],
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.preset = preset
        self.url = url
        self.authMode = authMode
        self.authHeaderName = authHeaderName
        self.signaturePrefix = signaturePrefix
        self.payloadFormat = payloadFormat
        self.triggerPrefix = triggerPrefix
        self.includeContext = includeContext
        self.extraHeaderNames = extraHeaderNames
        self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case preset
        case url
        case authMode
        case authHeaderName
        case signaturePrefix
        case payloadFormat
        case triggerPrefix
        case includeContext
        case extraHeaderNames
        case enabled
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case extraHeaders
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawId = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        self.id = Self.isValidID(rawId) ? rawId : Self.makeID()
        self.name = try c.decode(String.self, forKey: .name)
        self.preset = try c.decodeIfPresent(CommandWebhookPreset.self, forKey: .preset) ?? .custom
        self.url = try c.decode(String.self, forKey: .url)
        self.authMode = try c.decodeIfPresent(CommandWebhookAuthMode.self, forKey: .authMode) ?? .bearer
        self.authHeaderName = try c.decodeIfPresent(String.self, forKey: .authHeaderName)
        self.signaturePrefix = try c.decodeIfPresent(String.self, forKey: .signaturePrefix)
        self.payloadFormat = try c.decodeIfPresent(CommandWebhookPayloadFormat.self, forKey: .payloadFormat) ?? .text
        self.triggerPrefix = try c.decodeIfPresent(String.self, forKey: .triggerPrefix)
        self.includeContext = try c.decodeIfPresent(Bool.self, forKey: .includeContext) ?? false
        if let names = try c.decodeIfPresent([String].self, forKey: .extraHeaderNames) {
            self.extraHeaderNames = names
        } else if let legacy = try? decoder.container(keyedBy: LegacyCodingKeys.self),
                  let legacyHeaders = try? legacy.decodeIfPresent([String: String].self, forKey: .extraHeaders) {
            self.extraHeaderNames = legacyHeaders.keys.sorted()
        } else {
            self.extraHeaderNames = []
        }
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    var host: String? {
        Self.validateURL(url)?.host
    }

    var resolvedAuthHeaderName: String {
        let trimmed = authHeaderName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "X-API-Key" : trimmed
    }

    var resolvedSignatureHeaderName: String {
        let trimmed = authHeaderName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "X-Resonant-Signature" : trimmed
    }

    var resolvedSignaturePrefix: String {
        signaturePrefix ?? "sha256="
    }

    static func makeID() -> String {
        "webhook-\(UUID().uuidString.lowercased())"
    }

    static func isValidID(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("webhook-"),
              trimmed.count > "webhook-".count,
              trimmed.count <= 96,
              !trimmed.contains("..") else {
            return false
        }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
                || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                || scalar == "-" || scalar == "_"
        }
    }

    static func endpointOrigin(of raw: String) -> String? {
        guard let validated = validateURL(raw),
              let scheme = validated.url.scheme?.lowercased(),
              let rawHost = validated.url.host?.lowercased() else {
            return nil
        }
        let defaultPort = (scheme == "https") ? 443 : 80
        let port = validated.url.port ?? defaultPort
        let bareHost = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let formattedHost = bareHost.contains(":") ? "[\(bareHost)]" : bareHost
        return "\(scheme)://\(formattedHost):\(port)"
    }

    static func validateURL(_ raw: String) -> (url: URL, host: String, isLocalhost: Bool)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let rawHost = url.host,
              !rawHost.isEmpty
        else {
            return nil
        }
        let isLocal = MeetingWebhookSender.isLocalhost(url)
        guard scheme == "https" || (scheme == "http" && isLocal) else {
            return nil
        }
        let formattedHost: String = if let port = url.port {
            rawHost.contains(":") ? "[\(rawHost)]:\(port)" : "\(rawHost):\(port)"
        } else {
            rawHost
        }
        return (url: url, host: formattedHost, isLocalhost: isLocal)
    }
}

enum CommandSpokenPrefixMatcher {
    static func match(
        prompt: String,
        webhooks: [CommandWebhookDestination]
    ) -> (destination: CommandWebhookDestination, strippedPrompt: String)? {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return nil }

        let candidates = webhooks
            .compactMap { webhook -> (CommandWebhookDestination, String)? in
                guard webhook.enabled else { return nil }
                let prefix = webhook.triggerPrefix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !prefix.isEmpty else { return nil }
                return (webhook, prefix)
            }
            .sorted { $0.1.count > $1.1.count }

        for (webhook, prefix) in candidates {
            guard let prefixRange = trimmedPrompt.range(of: prefix, options: [.caseInsensitive, .anchored]) else {
                continue
            }
            var rest = trimmedPrompt[prefixRange.upperBound...]
            guard let first = rest.first else { continue }
            let startsWithSpace = first.isWhitespace
            let startsWithPunct = first == "," || first == ":" || first == "-"
            let startsWithPeriodSpace: Bool = {
                guard first == "." else { return false }
                let afterDot = rest.index(after: rest.startIndex)
                return afterDot < rest.endIndex && rest[afterDot].isWhitespace
            }()
            guard startsWithSpace || startsWithPunct || startsWithPeriodSpace else { continue }

            while let ch = rest.first, ch.isWhitespace {
                rest = rest.dropFirst()
            }
            if let ch = rest.first, ch == "," || ch == ":" || ch == "-" {
                rest = rest.dropFirst()
                while let ws = rest.first, ws.isWhitespace {
                    rest = rest.dropFirst()
                }
            } else if let ch = rest.first, ch == "." {
                let afterDot = rest.index(after: rest.startIndex)
                if afterDot < rest.endIndex && rest[afterDot].isWhitespace {
                    rest = rest.dropFirst()
                    while let ws = rest.first, ws.isWhitespace {
                        rest = rest.dropFirst()
                    }
                }
            }

            let stripped = String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !stripped.isEmpty else { continue }
            return (destination: webhook, strippedPrompt: stripped)
        }
        return nil
    }
}
