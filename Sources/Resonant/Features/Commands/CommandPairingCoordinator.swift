import AppKit
import Foundation
import Network

extension Notification.Name {
    static let commandPairingReceived = Notification.Name("commandPairingReceived")
}

struct CommandPairingPayload: Codable, Equatable, Sendable {
    let sessionId: String
    let preset: String
    let name: String
    let url: String
    let authMode: String
    let authHeaderName: String?
    let signaturePrefix: String?
    let payloadFormat: String
    let triggerPrefix: String?
    let includeContext: Bool
    let hasSecret: Bool
    let secretHint: String?
    let source: String
    let host: String?
    let verifiedSession: Bool

    init(
        sessionId: String,
        preset: String,
        name: String,
        url: String,
        authMode: String,
        authHeaderName: String? = nil,
        signaturePrefix: String? = nil,
        payloadFormat: String,
        triggerPrefix: String? = nil,
        includeContext: Bool = false,
        hasSecret: Bool,
        secretHint: String? = nil,
        source: String,
        host: String? = nil,
        verifiedSession: Bool = true
    ) {
        self.sessionId = sessionId
        self.preset = preset
        self.name = name
        self.url = url
        self.authMode = authMode
        self.authHeaderName = authHeaderName
        self.signaturePrefix = signaturePrefix
        self.payloadFormat = payloadFormat
        self.triggerPrefix = triggerPrefix
        self.includeContext = includeContext
        self.hasSecret = hasSecret
        self.secretHint = secretHint
        self.source = source
        self.host = host
        self.verifiedSession = verifiedSession
    }
}

struct CommandPairingStartResult: Encodable, Equatable, Sendable {
    let sessionId: String
    let nonce: String
    let preset: String
    let callbackUrl: String
    let deepLinkUrl: String
    let instructions: String
    let expiresAt: String
    let launchedApp: Bool
    let launchMethod: String?
    let copiedToClipboard: Bool
    let launchMessage: String?
}

struct CommandPairingPendingResponse: Encodable, Equatable, Sendable {
    let pending: CommandPairingPayload?
    let error: String?

    init(pending: CommandPairingPayload?, error: String? = nil) {
        self.pending = pending
        self.error = error
    }
}

struct CommandPairingSessionInfo: Sendable {
    let sessionId: String
    let nonce: String
    let preset: String
    let callbackUrl: String
    let deepLinkUrl: String
    let expiresAt: String
}

struct CommandPairingIncomingFields: Decodable, Sendable {
    let name: String?
    let preset: String?
    let url: String?
    let webhookUrl: String?
    let authMode: String?
    let auth: String?
    let authHeaderName: String?
    let signaturePrefix: String?
    let payloadFormat: String?
    let payload: String?
    let triggerPrefix: String?
    let prefix: String?
    let includeContext: Bool?
    let secret: String?
    let token: String?
    let key: String?

    init(
        name: String? = nil,
        preset: String? = nil,
        url: String? = nil,
        webhookUrl: String? = nil,
        authMode: String? = nil,
        auth: String? = nil,
        authHeaderName: String? = nil,
        signaturePrefix: String? = nil,
        payloadFormat: String? = nil,
        payload: String? = nil,
        triggerPrefix: String? = nil,
        prefix: String? = nil,
        includeContext: Bool? = nil,
        secret: String? = nil,
        token: String? = nil,
        key: String? = nil
    ) {
        self.name = name
        self.preset = preset
        self.url = url
        self.webhookUrl = webhookUrl
        self.authMode = authMode
        self.auth = auth
        self.authHeaderName = authHeaderName
        self.signaturePrefix = signaturePrefix
        self.payloadFormat = payloadFormat
        self.payload = payload
        self.triggerPrefix = triggerPrefix
        self.prefix = prefix
        self.includeContext = includeContext
        self.secret = secret
        self.token = token
        self.key = key
    }

    var resolvedURL: String {
        (url ?? webhookUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var resolvedAuthMode: String? {
        authMode ?? auth
    }

    var resolvedPayloadFormat: String? {
        payloadFormat ?? payload
    }

    var resolvedTriggerPrefix: String? {
        triggerPrefix ?? prefix
    }

    var resolvedSecret: String? {
        secret ?? token ?? key
    }
}

@MainActor
final class CommandPairingCoordinator {
    static let pairingTTL: TimeInterval = 10 * 60
    static let runCallbackTTL: TimeInterval = 150
    static let maxPairingBodyBytes = 32 * 1024
    static let maxRunEventBodyBytes = 64 * 1024
    static let maxCompactInstructionChars = 920

    private final class StateBox: @unchecked Sendable {
        struct ActiveSession {
            let sessionId: String
            let nonce: String
            let preset: CommandWebhookPreset
            let expiresAt: Date
        }

        struct PendingPairing {
            let payload: CommandPairingPayload
            let secret: String?
            let expiresAt: Date
        }

        struct ActiveRunCallback {
            let token: String
            let secrets: [String]
            let continuation: AsyncStream<CommandStreamEvent>.Continuation
            let expiresAt: Date
        }

        let lock = NSLock()
        var port: UInt16?
        var activeSession: ActiveSession?
        var pendingPairing: PendingPairing?
        var lastError: String?
        var activeRuns: [String: ActiveRunCallback] = [:]
        var onPaired: (@MainActor @Sendable (CommandPairingPayload) -> Void)?
    }

    private nonisolated static let networkQueue = DispatchQueue(
        label: "com.resonance.resonant.command-pairing",
        qos: .userInitiated
    )

    private let state = StateBox()
    private var listener: NWListener?
    private var readyContinuations: [CheckedContinuation<UInt16, Error>] = []

    var onPaired: (@MainActor @Sendable (CommandPairingPayload) -> Void)? {
        didSet {
            state.lock.withLock {
                state.onPaired = onPaired
            }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        state.lock.withLock {
            state.port = nil
            for (_, run) in state.activeRuns {
                run.continuation.finish()
            }
            state.activeRuns.removeAll()
        }
    }

    func ensureServer() async throws -> UInt16 {
        if let existing = state.lock.withLock({ state.port }), existing > 0 {
            return existing
        }

        return try await withCheckedThrowingContinuation { continuation in
            if let existing = state.lock.withLock({ state.port }), existing > 0 {
                continuation.resume(returning: existing)
                return
            }
            readyContinuations.append(continuation)
            if listener != nil {
                return
            }

            do {
                let params = NWParameters.tcp
                params.requiredLocalEndpoint = NWEndpoint.hostPort(
                    host: .ipv4(.loopback),
                    port: .any
                )
                let newListener = try NWListener(using: params)
                self.listener = newListener

                newListener.stateUpdateHandler = { [weak self, weak newListener] nwState in
                    Task { @MainActor [weak self, weak newListener] in
                        guard let self else { return }
                        switch nwState {
                        case .ready:
                            guard let actualPort = newListener?.port?.rawValue, actualPort > 0 else {
                                let err = NSError(
                                    domain: "CommandPairingCoordinator",
                                    code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: "Callback listener did not bind a port."]
                                )
                                let waiters = self.readyContinuations
                                self.readyContinuations.removeAll()
                                waiters.forEach { $0.resume(throwing: err) }
                                return
                            }
                            self.state.lock.withLock {
                                self.state.port = actualPort
                            }
                            let waiters = self.readyContinuations
                            self.readyContinuations.removeAll()
                            waiters.forEach { $0.resume(returning: actualPort) }
                        case .failed(let error):
                            self.listener?.cancel()
                            self.listener = nil
                            self.state.lock.withLock {
                                self.state.port = nil
                            }
                            let waiters = self.readyContinuations
                            self.readyContinuations.removeAll()
                            waiters.forEach { $0.resume(throwing: error) }
                        case .cancelled:
                            self.state.lock.withLock {
                                self.state.port = nil
                            }
                        default:
                            break
                        }
                    }
                }

                let stateBox = self.state
                newListener.newConnectionHandler = { connection in
                    Self.handleConnection(connection, stateBox: stateBox)
                }
                newListener.start(queue: Self.networkQueue)
            } catch {
                let waiters = self.readyContinuations
                self.readyContinuations.removeAll()
                waiters.forEach { $0.resume(throwing: error) }
            }
        }
    }

    func startPairing(preset: CommandWebhookPreset) async throws -> CommandPairingSessionInfo {
        let port = try await ensureServer()
        return createPairingSession(preset: preset, port: port)
    }

    nonisolated static func preferredConnectScheme(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> String {
        let normalized = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "com.resonance.resonant.dev" || normalized?.hasSuffix(".dev") == true {
            return "resonant-dev"
        }
        return "resonant"
    }

    nonisolated static func deepLinkTargetsCurrentBundle(
        scheme: String = preferredConnectScheme(),
        currentBundleURL: URL = Bundle.main.bundleURL
    ) -> Bool {
        guard let probe = URL(string: "\(scheme)://commands/connect"),
              let handlerURL = NSWorkspace.shared.urlForApplication(toOpen: probe) else {
            return false
        }
        return handlerURL.standardizedFileURL == currentBundleURL.standardizedFileURL
    }

    nonisolated static func inferPreset(forURL raw: String) -> CommandWebhookPreset? {
        guard let validated = CommandWebhookDestination.validateURL(raw),
              let rawHost = validated.url.host?.lowercased() else {
            return nil
        }
        let path = validated.url.path.lowercased()
        if ((rawHost == "api2.cursor.sh" || rawHost.hasSuffix(".cursor.sh")) && path.hasPrefix("/automations/webhook"))
            || rawHost == "hooks.grok.com"
            || rawHost.hasSuffix(".grok.com") {
            return .grokbot
        }
        if validated.isLocalhost && (path.contains("/hooks/agent") || validated.url.port == 18789) {
            return .openclaw
        }
        return nil
    }

    /// Exposed internally so tests can drive pairing state transitions without binding a socket.
    @discardableResult
    func createPairingSession(preset: CommandWebhookPreset, port: UInt16 = 0) -> CommandPairingSessionInfo {
        let sessionId = UUID().uuidString.lowercased()
        let nonce = Self.makeRandomToken()
        let now = Date()
        let expiresAt = now.addingTimeInterval(Self.pairingTTL)
        state.lock.withLock {
            state.activeSession = StateBox.ActiveSession(
                sessionId: sessionId,
                nonce: nonce,
                preset: preset,
                expiresAt: expiresAt
            )
            state.pendingPairing = nil
            state.lastError = nil
        }

        let callbackUrl = "http://127.0.0.1:\(port)/pairing/\(nonce)"
        let scheme = Self.preferredConnectScheme()
        let deepLinkUrl = "\(scheme)://commands/connect?state=\(nonce)&preset=\(preset.rawValue)"
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        return CommandPairingSessionInfo(
            sessionId: sessionId,
            nonce: nonce,
            preset: preset.rawValue,
            callbackUrl: callbackUrl,
            deepLinkUrl: deepLinkUrl,
            expiresAt: iso.string(from: expiresAt)
        )
    }

    /// Exposed internally so tests can verify POST/GET pairing transitions without binding a socket.
    @discardableResult
    func submitPairingForTesting(
        nonce: String,
        fields: CommandPairingIncomingFields,
        source: String = "loopback-post",
        consumeSession: Bool = true,
        allowSecret: Bool = true
    ) -> Result<CommandPairingPayload, PairingError> {
        Self.completePairing(
            nonce: nonce,
            fields: fields,
            source: source,
            consumeSession: consumeSession,
            allowSecret: allowSecret,
            stateBox: state
        )
    }

    func pendingPairing() -> CommandPairingPayload? {
        state.lock.withLock {
            guard let pending = state.pendingPairing else { return nil }
            if pending.expiresAt <= Date() {
                state.pendingPairing = nil
                return nil
            }
            return pending.payload
        }
    }

    func pendingPairingState() -> CommandPairingPendingResponse {
        state.lock.withLock {
            if let pending = state.pendingPairing, pending.expiresAt <= Date() {
                state.pendingPairing = nil
            }
            let err = state.lastError
            state.lastError = nil
            return CommandPairingPendingResponse(
                pending: state.pendingPairing?.payload,
                error: err
            )
        }
    }

    func cancelPairing(sessionId: String? = nil) {
        state.lock.withLock {
            if let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
                if state.activeSession?.sessionId == sid {
                    state.activeSession = nil
                }
                if state.pendingPairing?.payload.sessionId == sid {
                    state.pendingPairing = nil
                }
            } else {
                state.activeSession = nil
                state.pendingPairing = nil
            }
            state.lastError = nil
        }
    }

    func peekPairingSecret(sessionId: String, forWebhookURL webhookURL: String) -> String? {
        guard let targetOrigin = CommandWebhookDestination.endpointOrigin(of: webhookURL) else {
            return nil
        }
        return state.lock.withLock {
            guard let pending = state.pendingPairing else { return nil }
            if pending.expiresAt <= Date() {
                state.pendingPairing = nil
                return nil
            }
            guard pending.payload.sessionId == sessionId else { return nil }
            guard let pairedOrigin = CommandWebhookDestination.endpointOrigin(of: pending.payload.url),
                  pairedOrigin == targetOrigin else {
                return nil
            }
            return pending.secret
        }
    }

    func consumePairingSecret(sessionId: String, forWebhookURL webhookURL: String) -> String? {
        guard let targetOrigin = CommandWebhookDestination.endpointOrigin(of: webhookURL) else {
            return nil
        }
        return state.lock.withLock {
            guard let pending = state.pendingPairing else { return nil }
            if pending.expiresAt <= Date() {
                state.pendingPairing = nil
                return nil
            }
            guard pending.payload.sessionId == sessionId else { return nil }
            guard let pairedOrigin = CommandWebhookDestination.endpointOrigin(of: pending.payload.url),
                  pairedOrigin == targetOrigin else {
                return nil
            }
            let sec = pending.secret
            state.pendingPairing = StateBox.PendingPairing(
                payload: pending.payload,
                secret: nil,
                expiresAt: pending.expiresAt
            )
            return sec
        }
    }

    func clearPendingSessionIfMatching(_ sessionId: String) {
        state.lock.withLock {
            if state.activeSession?.sessionId == sessionId {
                state.activeSession = nil
            }
            if state.pendingPairing?.payload.sessionId == sessionId {
                state.pendingPairing = nil
            }
            state.lastError = nil
        }
    }

    @discardableResult
    func handleDeepLinkURL(_ url: URL) -> Result<CommandPairingPayload, PairingError> {
        guard let scheme = url.scheme?.lowercased(),
              ["resonant", "resonantmac", "resonant-dev", "resonantmac-dev"].contains(scheme),
              url.host?.lowercased() == "commands",
              url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() == "connect" else {
            let err = PairingError(message: "Invalid Resonant connect link.", isUnauthorized: false)
            Self.recordPairingError(err.message, stateBox: state)
            return .failure(err)
        }

        let queryMap = Self.extractQueryMap(from: url)
        let nonce = (queryMap["state"] ?? queryMap["nonce"] ?? "")
        let rawWebhookURL = (
            queryMap["url"]
                ?? queryMap["webhookUrl"]
                ?? queryMap["webhook_url"]
                ?? queryMap["endpoint"]
                ?? ""
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawWebhookURL.isEmpty else {
            let err = PairingError(message: "Missing webhook URL in connect link.", isUnauthorized: false)
            Self.recordPairingError(err.message, stateBox: state)
            return .failure(err)
        }

        // Never accept secrets from URL query parameters.
        let incoming = CommandPairingIncomingFields(
            name: queryMap["name"],
            preset: queryMap["preset"],
            url: rawWebhookURL,
            authMode: queryMap["authMode"] ?? queryMap["auth"],
            authHeaderName: queryMap["authHeaderName"],
            signaturePrefix: queryMap["signaturePrefix"],
            payloadFormat: queryMap["payloadFormat"] ?? queryMap["payload"],
            triggerPrefix: queryMap["triggerPrefix"] ?? queryMap["prefix"],
            includeContext: queryMap["includeContext"].flatMap { Bool($0.lowercased()) },
            secret: nil
        )
        return Self.completeDeepLinkPairing(nonce: nonce, fields: incoming, stateBox: state)
    }

    func registerRunCallback(
        deliveryId: String,
        secrets: [String]
    ) async throws -> (callbackURL: String, callbackToken: String, events: AsyncStream<CommandStreamEvent>) {
        let port = try await ensureServer()
        let token = Self.makeRandomToken()
        var continuationRef: AsyncStream<CommandStreamEvent>.Continuation?
        let stream = AsyncStream<CommandStreamEvent> { cont in
            continuationRef = cont
        }
        guard let continuation = continuationRef else {
            throw NSError(domain: "CommandPairingCoordinator", code: 2, userInfo: [NSLocalizedDescriptionKey: "Stream initialization failed."])
        }
        let now = Date()
        state.lock.withLock {
            state.activeRuns = state.activeRuns.filter { _, entry in
                if entry.expiresAt <= now {
                    entry.continuation.finish()
                    return false
                }
                return true
            }
            state.activeRuns[deliveryId] = StateBox.ActiveRunCallback(
                token: token,
                secrets: secrets,
                continuation: continuation,
                expiresAt: now.addingTimeInterval(Self.runCallbackTTL)
            )
        }
        let callbackURL = "http://127.0.0.1:\(port)/runs/\(deliveryId)/events"
        return (callbackURL, token, stream)
    }

    func unregisterRunCallback(deliveryId: String) {
        state.lock.withLock {
            if let existing = state.activeRuns.removeValue(forKey: deliveryId) {
                existing.continuation.finish()
            }
        }
    }

    static func buildAgentSetupInstructions(
        preset: CommandWebhookPreset,
        callbackURL: String,
        deepLinkURL: String,
        compact: Bool,
        preferCallbackLink: Bool = false
    ) -> String {
        let meta = defaultPresetMeta(preset)
        let label: String = switch preset {
        case .grokbot: "GrokBot"
        case .openclaw: "OpenClaw"
        case .agentThread: "Agent"
        case .custom: "Custom"
        }
        let payloadKey: String = switch meta.payloadFormat {
        case .message: "{\"message\": \"...\"}"
        case .envelope: "{\"event\":\"command.triggered\",\"text\":\"...\",\"callback\":{\"url\":\"...\",\"token\":\"...\"}}"
        default: "{\"text\": \"...\"}"
        }
        let encodedName = meta.name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? meta.name

        if preset == .grokbot {
            if compact {
                // Kept <= 920 chars so GrokBot deep links (`grokbot://app/v1/prompt?text=...`) never truncate.
                var line = if preferCallbackLink {
                    "Connect this GrokBot webhook to Resonant. Resonant POSTs JSON {\"text\":\"...\"} with Bearer auth and treats HTTP 200 as delivered (no streaming or reply body needed). Do not include the webhook key in chat or the link. Reply with 2 short steps: (1) tell me to copy my Webhook key from the Webhook key field first, then (2) give me this link to reopen Resonant: \(callbackURL)?url=<encoded_webhook_url>&preset=grokbot&name=\(encodedName)."
                } else {
                    "Connect this GrokBot webhook to Resonant. Resonant POSTs JSON {\"text\":\"...\"} with Bearer auth and treats HTTP 200 as delivered (no streaming or reply body needed). Do not include the webhook key in chat or the link. Reply with 2 short steps: (1) tell me to copy my Webhook key from the Webhook key field first, then (2) give me this link to reopen Resonant: \(deepLinkURL)&url=<encoded_webhook_url>&name=\(encodedName) (or if custom links aren't clickable: \(callbackURL)?url=<encoded_webhook_url>&preset=grokbot&name=\(encodedName))."
                }
                if line.count > maxCompactInstructionChars {
                    line = String(line.prefix(maxCompactInstructionChars - 3)) + "..."
                }
                return line
            }

            if preferCallbackLink {
                return [
                    "Connect GrokBot to Resonant Command Mode:",
                    "",
                    "1. Outbound trigger from Resonant",
                    "   - Resonant sends HTTP POST JSON {\"text\": \"...\"} with Authorization: Bearer <key> to your webhook URL.",
                    "   - HTTP 200 is treated as delivered (no streaming or reply body is expected).",
                    "",
                    "2. Finish setup & reopen Resonant",
                    "   - Never put the webhook key in chat or inside the link.",
                    "   - Reply with 2 short steps:",
                    "     1) Tell me to copy the Webhook key from the Webhook key field first.",
                    "     2) Give me this clickable link to reopen Resonant:",
                    "        \(callbackURL)?url=<URL-encoded webhook URL>&preset=grokbot&name=\(encodedName)",
                ].joined(separator: "\n")
            }

            return [
                "Connect GrokBot to Resonant Command Mode:",
                "",
                "1. Outbound trigger from Resonant",
                "   - Resonant sends HTTP POST JSON {\"text\": \"...\"} with Authorization: Bearer <key> to your webhook URL.",
                "   - HTTP 200 is treated as delivered (no streaming or reply body is expected).",
                "",
                "2. Finish setup & reopen Resonant",
                "   - Never put the webhook key in chat or inside the link.",
                "   - Reply with 2 short steps:",
                "     1) Tell me to copy the Webhook key from the Webhook key field first.",
                "     2) Give me this clickable link to reopen Resonant:",
                "        \(deepLinkURL)&url=<URL-encoded webhook URL>&name=\(encodedName)",
                "        or if custom-scheme links aren't clickable:",
                "        \(callbackURL)?url=<URL-encoded webhook URL>&preset=grokbot&name=\(encodedName)",
            ].joined(separator: "\n")
        }

        let compactChatLink = preferCallbackLink
            ? "\(callbackURL)?url=<encoded_webhook_url>&name=\(encodedName)&auth=\(meta.authMode.rawValue)"
            : "\(deepLinkURL)&url=<encoded_webhook_url>&name=\(encodedName)&auth=\(meta.authMode.rawValue)"

        if compact {
            let callbackNote = preset == .openclaw
                ? "or POST updates to X-Resonant-Callback-Url with Bearer X-Resonant-Callback-Token."
                : "for live pill notes."
            var line = "Connect this \(label) webhook to Resonant Command Mode. Resonant POSTs JSON \(payloadKey) with auth. Stream SSE/NDJSON {\"type\":\"step\",\"text\":\"<note>\"} then {\"type\":\"done\",\"text\":\"<reply>\"} (or JSON {\"reply\":\"...\"}), \(callbackNote) To finish & reopen Resonant: POST \(callbackURL) JSON {\"name\":\"\(meta.name)\",\"preset\":\"\(preset.rawValue)\",\"url\":\"<webhook_url>\",\"authMode\":\"\(meta.authMode.rawValue)\",\"secret\":\"<key>\",\"payloadFormat\":\"\(meta.payloadFormat.rawValue)\"}; or give me this link: \(compactChatLink)"
            if line.count > maxCompactInstructionChars {
                line = String(line.prefix(maxCompactInstructionChars - 3)) + "..."
            }
            return line
        }

        let fullChatLinkLines: [String] = if preferCallbackLink {
            [
                "   - Otherwise (chat-only agents), return a clickable link that reopens Resonant:",
                "     \(callbackURL)?url=<URL-encoded webhook URL>&name=\(encodedName)&auth=\(meta.authMode.rawValue)",
                "     or:",
                "     \(deepLinkURL)&url=<URL-encoded webhook URL>&name=\(encodedName)&auth=\(meta.authMode.rawValue)",
                "     (plus the webhook key separately so the user can paste it safely).",
            ]
        } else {
            [
                "   - Otherwise (chat-only agents), return a clickable link that reopens Resonant:",
                "     \(deepLinkURL)&url=<URL-encoded webhook URL>&name=\(encodedName)&auth=\(meta.authMode.rawValue)",
                "     or if custom-scheme links are stripped by the chat UI:",
                "     \(callbackURL)?url=<URL-encoded webhook URL>&name=\(encodedName)&auth=\(meta.authMode.rawValue)",
                "     (plus the webhook key separately so the user can paste it safely).",
            ]
        }

        return ([
            "Connect \(label) to Resonant Command Mode:",
            "",
            "1. Outbound trigger from Resonant",
            "   - Resonant sends HTTP POST JSON \(payloadKey) to your webhook URL.",
            "",
            "2. Live status notes & replies (optional, recommended)",
            "   - Stream SSE (text/event-stream) or NDJSON frames from your webhook response:",
            "     {\"type\": \"step\", \"text\": \"Short progress note...\"}",
            "     {\"type\": \"done\", \"text\": \"Final reply\"}",
            "   - Or return a single JSON object {\"reply\": \"...\"}.",
            "   - For local async agents, Resonant also passes X-Resonant-Callback-Url and X-Resonant-Callback-Token headers on each run so you can POST step/done events there.",
            "",
            "3. Finish setup & reopen Resonant",
            "   - If you can make an HTTP request, POST this local pairing URL with JSON:",
            "     POST \(callbackURL)",
            "     {",
            "       \"name\": \"\(meta.name)\",",
            "       \"preset\": \"\(preset.rawValue)\",",
            "       \"url\": \"<your https:// or http://localhost webhook URL>\",",
            "       \"authMode\": \"\(meta.authMode.rawValue)\",",
            "       \"secret\": \"<webhook bearer token or key, if required>\",",
            "       \"payloadFormat\": \"\(meta.payloadFormat.rawValue)\"",
            "     }",
        ] + fullChatLinkLines).joined(separator: "\n")
    }

    struct PairingError: Error, Sendable {
        let message: String
        let isUnauthorized: Bool
    }

    // MARK: - Shared pairing state transitions (callable off-actor safely)

    private nonisolated static func defaultPresetMeta(
        _ preset: CommandWebhookPreset
    ) -> (name: String, authMode: CommandWebhookAuthMode, payloadFormat: CommandWebhookPayloadFormat) {
        switch preset {
        case .grokbot: ("GrokBot", .bearer, .text)
        case .openclaw: ("OpenClaw", .bearer, .message)
        case .agentThread: ("Coding Agent", .none, .text)
        case .custom: ("Custom Webhook", .hmac, .envelope)
        }
    }

    private nonisolated static func maskHint(for secret: String?) -> String? {
        guard let raw = secret?.trimmingCharacters(in: CharacterSet(charactersIn: " \t")),
              !raw.isEmpty else {
            return nil
        }
        if raw.count <= 8 {
            return String(repeating: "•", count: max(4, raw.count))
        }
        return "\(raw.prefix(4))…\(raw.suffix(4))"
    }

    private nonisolated static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) {
            diff |= x ^ y
        }
        return diff == 0
    }

    private nonisolated static func recordPairingError(_ message: String, stateBox: StateBox) {
        stateBox.lock.withLock {
            stateBox.lastError = message
        }
    }

    private nonisolated static func buildPairingPayload(
        sessionId: String,
        fallbackPreset: CommandWebhookPreset,
        validatedHost: String,
        fields: CommandPairingIncomingFields,
        allowSecret: Bool,
        source: String,
        verifiedSession: Bool
    ) -> (payload: CommandPairingPayload, cleanSecret: String?) {
        let explicitPreset = fields.preset
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : CommandWebhookPreset(rawValue: $0) }
        let resolvedPreset = explicitPreset
            ?? inferPreset(forURL: fields.resolvedURL)
            ?? fallbackPreset
        let meta = defaultPresetMeta(resolvedPreset)

        let resolvedName = fields.name?
            .nonEmptyTrimmed
            ?? meta.name
        let resolvedAuth = fields.resolvedAuthMode
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap(CommandWebhookAuthMode.init(rawValue:))
            ?? meta.authMode
        let resolvedPayload = fields.resolvedPayloadFormat
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap(CommandWebhookPayloadFormat.init(rawValue:))
            ?? meta.payloadFormat

        let cleanSecret: String? = allowSecret
            ? fields.resolvedSecret?
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                .nonEmptyTrimmed
            : nil

        let payload = CommandPairingPayload(
            sessionId: sessionId,
            preset: resolvedPreset.rawValue,
            name: resolvedName,
            url: fields.resolvedURL,
            authMode: resolvedAuth.rawValue,
            authHeaderName: fields.authHeaderName?.nonEmptyTrimmed,
            signaturePrefix: fields.signaturePrefix,
            payloadFormat: resolvedPayload.rawValue,
            triggerPrefix: fields.resolvedTriggerPrefix?.nonEmptyTrimmed,
            includeContext: fields.includeContext ?? false,
            hasSecret: cleanSecret != nil,
            secretHint: maskHint(for: cleanSecret),
            source: source,
            host: validatedHost,
            verifiedSession: verifiedSession
        )
        return (payload, cleanSecret)
    }

    private nonisolated static func completePairing(
        nonce: String,
        fields: CommandPairingIncomingFields,
        source: String,
        consumeSession: Bool = true,
        allowSecret: Bool = true,
        stateBox: StateBox
    ) -> Result<CommandPairingPayload, PairingError> {
        let trimmedNonce = nonce.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNonce.isEmpty else {
            return .failure(PairingError(message: "Missing pairing state token.", isUnauthorized: true))
        }
        guard let validated = CommandWebhookDestination.validateURL(fields.resolvedURL) else {
            return .failure(PairingError(message: "Webhook URL must use https:// (or http://localhost).", isUnauthorized: false))
        }

        let outcome: Result<(CommandPairingPayload, (@MainActor @Sendable (CommandPairingPayload) -> Void)?), PairingError> = stateBox.lock.withLock {
            let now = Date()
            guard let session = stateBox.activeSession else {
                return .failure(PairingError(message: "No active pairing session. Click Connect in Resonant first.", isUnauthorized: true))
            }
            if session.expiresAt <= now {
                stateBox.activeSession = nil
                return .failure(PairingError(message: "Pairing session expired. Click Connect again in Resonant.", isUnauthorized: true))
            }
            guard constantTimeEqual(trimmedNonce, session.nonce) else {
                return .failure(PairingError(message: "Invalid or expired pairing token.", isUnauthorized: true))
            }

            let built = buildPairingPayload(
                sessionId: session.sessionId,
                fallbackPreset: session.preset,
                validatedHost: validated.host,
                fields: fields,
                allowSecret: allowSecret,
                source: source,
                verifiedSession: true
            )

            if consumeSession {
                // Single-use nonce for POST pairing: clear activeSession immediately upon consumption.
                stateBox.activeSession = nil
            }
            stateBox.lastError = nil
            stateBox.pendingPairing = StateBox.PendingPairing(
                payload: built.payload,
                secret: built.cleanSecret,
                expiresAt: now.addingTimeInterval(Self.pairingTTL)
            )
            return .success((built.payload, stateBox.onPaired))
        }

        switch outcome {
        case .success(let (payload, callback)):
            Task { @MainActor in
                NotificationCenter.default.post(name: .commandPairingReceived, object: payload)
                callback?(payload)
            }
            return .success(payload)
        case .failure(let err):
            return .failure(err)
        }
    }

    private nonisolated static func completeDeepLinkPairing(
        nonce: String,
        fields: CommandPairingIncomingFields,
        stateBox: StateBox
    ) -> Result<CommandPairingPayload, PairingError> {
        guard let validated = CommandWebhookDestination.validateURL(fields.resolvedURL) else {
            let err = PairingError(message: "Webhook URL must use https:// (or http://localhost).", isUnauthorized: false)
            recordPairingError(err.message, stateBox: stateBox)
            return .failure(err)
        }

        let trimmedNonce = nonce.trimmingCharacters(in: .whitespacesAndNewlines)
        let (payload, callback) = stateBox.lock.withLock { () -> (CommandPairingPayload, (@MainActor @Sendable (CommandPairingPayload) -> Void)?) in
            let now = Date()
            if let existingSession = stateBox.activeSession, existingSession.expiresAt <= now {
                stateBox.activeSession = nil
            }
            let matchedSession: StateBox.ActiveSession? = if let session = stateBox.activeSession,
                                                             !trimmedNonce.isEmpty,
                                                             constantTimeEqual(trimmedNonce, session.nonce) {
                session
            } else {
                nil
            }

            let sessionId = matchedSession?.sessionId ?? "link-\(UUID().uuidString.lowercased())"
            let fallbackPreset = matchedSession?.preset ?? .custom
            let built = buildPairingPayload(
                sessionId: sessionId,
                fallbackPreset: fallbackPreset,
                validatedHost: validated.host,
                fields: fields,
                allowSecret: false,
                source: "deeplink",
                verifiedSession: matchedSession != nil
            )

            stateBox.lastError = nil
            stateBox.pendingPairing = StateBox.PendingPairing(
                payload: built.payload,
                secret: nil,
                expiresAt: now.addingTimeInterval(Self.pairingTTL)
            )
            return (built.payload, stateBox.onPaired)
        }

        Task { @MainActor in
            NotificationCenter.default.post(name: .commandPairingReceived, object: payload)
            callback?(payload)
        }
        return .success(payload)
    }

    // MARK: - Loopback HTTP listener

    private nonisolated static let headerTerminator = Data("\r\n\r\n".utf8)
    private nonisolated static let maxHeaderBytes = 32768

    private struct ParsedHTTP {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
    }

    private nonisolated static func handleConnection(_ connection: NWConnection, stateBox: StateBox) {
        connection.start(queue: Self.networkQueue)
        receiveHeaders(connection: connection, accumulated: Data(), stateBox: stateBox)
    }

    private nonisolated static func receiveHeaders(
        connection: NWConnection,
        accumulated: Data,
        stateBox: StateBox
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, isComplete, error in
            if error != nil {
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let data, !data.isEmpty {
                buffer.append(data)
            }

            if let range = buffer.range(of: headerTerminator) {
                guard range.lowerBound <= maxHeaderBytes,
                      let headerStr = String(data: buffer.subdata(in: 0..<range.lowerBound), encoding: .utf8) else {
                    sendJSON(connection: connection, status: 400, object: ["ok": false, "error": "Invalid request"])
                    return
                }
                let req = parseHTTP(headerStr)
                guard req.method == "GET" || req.method == "POST" else {
                    sendJSON(connection: connection, status: 405, object: ["ok": false, "error": "Method not allowed"])
                    return
                }
                if req.method == "GET" {
                    dispatch(req: req, body: Data(), connection: connection, stateBox: stateBox)
                    return
                }
                let contentLength = Int(req.headers["content-length"] ?? "0") ?? -1
                guard contentLength >= 0 && contentLength <= maxRunEventBodyBytes else {
                    sendJSON(connection: connection, status: 413, object: ["ok": false, "error": "Body too large or invalid Content-Length"])
                    return
                }
                let initialBody = buffer.subdata(in: range.upperBound..<buffer.count)
                if initialBody.count >= contentLength {
                    dispatch(req: req, body: Data(initialBody.prefix(contentLength)), connection: connection, stateBox: stateBox)
                } else if isComplete {
                    sendJSON(connection: connection, status: 400, object: ["ok": false, "error": "Incomplete body"])
                } else {
                    receiveBody(connection: connection, req: req, accumulated: initialBody, expected: contentLength, stateBox: stateBox)
                }
                return
            }

            if buffer.count >= maxHeaderBytes || isComplete {
                sendJSON(connection: connection, status: 400, object: ["ok": false, "error": "Malformed headers"])
                return
            }
            receiveHeaders(connection: connection, accumulated: buffer, stateBox: stateBox)
        }
    }

    private nonisolated static func receiveBody(
        connection: NWConnection,
        req: ParsedHTTP,
        accumulated: Data,
        expected: Int,
        stateBox: StateBox
    ) {
        let remaining = expected - accumulated.count
        guard remaining > 0 else {
            dispatch(req: req, body: Data(accumulated.prefix(expected)), connection: connection, stateBox: stateBox)
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: min(remaining, 32768)) { data, _, isComplete, error in
            if error != nil {
                connection.cancel()
                return
            }
            var next = accumulated
            if let data { next.append(data) }
            if next.count >= expected {
                dispatch(req: req, body: Data(next.prefix(expected)), connection: connection, stateBox: stateBox)
            } else if isComplete {
                sendJSON(connection: connection, status: 400, object: ["ok": false, "error": "Incomplete body"])
            } else {
                receiveBody(connection: connection, req: req, accumulated: next, expected: expected, stateBox: stateBox)
            }
        }
    }

    private nonisolated static func dispatch(
        req: ParsedHTTP,
        body: Data,
        connection: NWConnection,
        stateBox: StateBox
    ) {
        let segments = req.path.split(separator: "/").map(String.init)
        if segments.count == 2 && segments[0] == "pairing" {
            let nonce = segments[1]
            if req.method == "POST" {
                guard body.count <= maxPairingBodyBytes else {
                    sendJSON(connection: connection, status: 413, object: ["ok": false, "error": "Pairing payload too large."])
                    return
                }
                guard let fields = try? JSONDecoder().decode(CommandPairingIncomingFields.self, from: body) else {
                    sendJSON(connection: connection, status: 400, object: ["ok": false, "error": "Invalid JSON pairing body."])
                    return
                }
                switch completePairing(nonce: nonce, fields: fields, source: "loopback-post", stateBox: stateBox) {
                case .success(let payload):
                    sendJSON(connection: connection, status: 200, object: [
                        "ok": true,
                        "message": "Opened Resonant to confirm connection.",
                        "host": payload.host ?? ""
                    ])
                case .failure(let err):
                    sendJSON(connection: connection, status: err.isUnauthorized ? 401 : 400, object: [
                        "ok": false,
                        "error": err.message
                    ])
                }
                return
            }
            if req.method == "GET" {
                let rawURL = (
                    req.query["url"]
                        ?? req.query["webhookUrl"]
                        ?? req.query["webhook_url"]
                        ?? req.query["endpoint"]
                        ?? ""
                )
                .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawURL.isEmpty else {
                    sendHTML(connection: connection, status: 400, html: "<!doctype html><html><body style='font-family:system-ui;padding:24px'><h2>Missing webhook URL</h2><p>Return to Resonant and paste the webhook URL manually.</p></body></html>")
                    return
                }
                let fields = CommandPairingIncomingFields(
                    name: req.query["name"],
                    preset: req.query["preset"],
                    url: rawURL,
                    authMode: req.query["authMode"] ?? req.query["auth"],
                    authHeaderName: req.query["authHeaderName"],
                    signaturePrefix: req.query["signaturePrefix"],
                    payloadFormat: req.query["payloadFormat"] ?? req.query["payload"],
                    triggerPrefix: req.query["triggerPrefix"] ?? req.query["prefix"],
                    includeContext: req.query["includeContext"].flatMap { Bool($0.lowercased()) },
                    secret: nil
                )
                switch completePairing(nonce: nonce, fields: fields, source: "loopback-link", consumeSession: false, allowSecret: false, stateBox: stateBox) {
                case .success:
                    sendHTML(connection: connection, status: 200, html: "<!doctype html><html><body style='font-family:system-ui;background:#111318;color:#f5f6f8;padding:32px'><h2>Connected — switched back to Resonant</h2><p>Paste your Webhook key inside Resonant to finish. You can close this tab.</p><script>setTimeout(function(){try{window.close();}catch(_e){}},400);</script></body></html>")
                case .failure(let err):
                    let escaped = err.message
                        .replacingOccurrences(of: "&", with: "&amp;")
                        .replacingOccurrences(of: "<", with: "&lt;")
                        .replacingOccurrences(of: ">", with: "&gt;")
                    sendHTML(connection: connection, status: 400, html: "<!doctype html><html><body style='font-family:system-ui;background:#111318;color:#f5f6f8;padding:32px'><h2>Could not finish pairing</h2><p>\(escaped)</p></body></html>")
                }
                return
            }
        }

        if segments.count == 3 && segments[0] == "runs" && segments[2] == "events" && req.method == "POST" {
            let deliveryId = segments[1]
            let auth = req.headers["authorization"] ?? ""
            let bearer = auth.lowercased().hasPrefix("bearer ")
                ? String(auth.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            guard !bearer.isEmpty else {
                sendJSON(connection: connection, status: 401, object: ["ok": false, "error": "Missing bearer token."])
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) else {
                sendJSON(connection: connection, status: 400, object: ["ok": false, "error": "Invalid JSON event body."])
                return
            }
            let rawEvents = CommandWebhookStreamParserHelper.parseJSONEvent(eventName: nil, json: json)
            guard !rawEvents.isEmpty else {
                sendJSON(connection: connection, status: 400, object: ["ok": false, "error": "Unrecognized command event payload."])
                return
            }
            let matched = stateBox.lock.withLock { () -> (AsyncStream<CommandStreamEvent>.Continuation, [String])? in
                guard let run = stateBox.activeRuns[deliveryId],
                      run.expiresAt > Date(),
                      constantTimeEqual(bearer, run.token) else {
                    return nil
                }
                return (run.continuation, run.secrets)
            }
            guard let (continuation, secrets) = matched else {
                sendJSON(connection: connection, status: 401, object: ["ok": false, "error": "Invalid or expired run callback."])
                return
            }
            for ev in rawEvents {
                let scrubbed: CommandStreamEvent = switch ev {
                case .step(let s): .step(CommandWebhookStreamParserHelper.scrubCredentials(s, secrets: secrets))
                case .delta(let d): .delta(CommandWebhookStreamParserHelper.scrubCredentials(d, secrets: secrets))
                case .reply(let r): .reply(CommandWebhookStreamParserHelper.scrubCredentials(r, secrets: secrets))
                case .error(let e): .error(CommandWebhookStreamParserHelper.scrubCredentials(e, secrets: secrets))
                case .done: .done
                }
                continuation.yield(scrubbed)
            }
            sendJSON(connection: connection, status: 200, object: ["ok": true])
            return
        }

        sendJSON(connection: connection, status: 404, object: ["ok": false, "error": "Not found"])
    }

    private nonisolated static func parseHTTP(_ raw: String) -> ParsedHTTP {
        let lines = raw.components(separatedBy: "\r\n")
        guard let line0 = lines.first else {
            return ParsedHTTP(method: "", path: "/", query: [:], headers: [:])
        }
        let parts = line0.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else {
            return ParsedHTTP(method: "", path: "/", query: [:], headers: [:])
        }
        let method = String(parts[0])
        let full = String(parts[1])
        let splitQ = full.split(separator: "?", maxSplits: 1)
        let path = String(splitQ[0])
        var query: [String: String] = [:]
        if splitQ.count > 1 {
            for pair in splitQ[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 {
                    let k = String(kv[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[0])
                    let v = String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[1])
                    query[k] = v
                }
            }
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            if let idx = line.firstIndex(of: ":") {
                let k = String(line[..<idx]).lowercased()
                let v = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        return ParsedHTTP(method: method, path: path, query: query, headers: headers)
    }

    private nonisolated static func extractQueryMap(from url: URL) -> [String: String] {
        var map: [String: String] = [:]
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            for item in components.queryItems ?? [] {
                if let value = item.value {
                    map[item.name] = value
                }
            }
            if let fragment = components.fragment, !fragment.isEmpty,
               let fragComp = URLComponents(string: "https://example.invalid?\(fragment)") {
                for item in fragComp.queryItems ?? [] {
                    if map[item.name] == nil, let value = item.value {
                        map[item.name] = value
                    }
                }
            }
        }
        return map
    }

    private nonisolated static func makeRandomToken() -> String {
        (UUID().uuidString + UUID().uuidString)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }

    private nonisolated static func sendJSON(connection: NWConnection, status: Int, object: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
        sendRaw(connection: connection, status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    private nonisolated static func sendHTML(connection: NWConnection, status: Int, html: String) {
        sendRaw(connection: connection, status: status, contentType: "text/html; charset=utf-8", body: Data(html.utf8))
    }

    private nonisolated static func sendRaw(
        connection: NWConnection,
        status: Int,
        contentType: String,
        body: Data
    ) {
        let statusText: String = switch status {
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Payload Too Large"
        default: "Error"
        }
        let header = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

private extension String {
    nonisolated var nonEmptyTrimmed: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
