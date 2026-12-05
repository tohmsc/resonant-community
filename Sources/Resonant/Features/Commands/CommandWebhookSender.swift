import Foundation
import os

/// Interactive HTTP POST transport for Command Mode webhooks (`Fn + Shift`).
///
/// Unlike `MeetingWebhookSender`, voice commands are interactive and may trigger
/// real side effects, so they use a short timeout, never auto-retry in the
/// background, and refuse HTTP redirects to avoid leaking secret headers.
final class CommandWebhookSender: Sendable {
    private static let logger = Logger.resonant("CommandWebhookSender")

    private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        static let shared = NoRedirectSessionDelegate()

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

    struct ValidatedHeaderConfig: Equatable, Sendable {
        let cleanedSecret: String
        let authHeaderName: String?
        let signaturePrefix: String
        let cleanedExtraHeaders: [(String, String)]

        static func == (lhs: ValidatedHeaderConfig, rhs: ValidatedHeaderConfig) -> Bool {
            lhs.cleanedSecret == rhs.cleanedSecret
                && lhs.authHeaderName == rhs.authHeaderName
                && lhs.signaturePrefix == rhs.signaturePrefix
                && lhs.cleanedExtraHeaders.count == rhs.cleanedExtraHeaders.count
                && zip(lhs.cleanedExtraHeaders, rhs.cleanedExtraHeaders).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        }
    }

    private static let reservedHeaderNames: Set<String> = [
        "host",
        "content-length",
        "content-type",
        "transfer-encoding",
        "connection",
        "user-agent",
        "x-resonant-delivery",
        "x-resonant-event",
        "x-resonant-timestamp",
    ]

    private let urlSession: URLSession
    private let streamSession: URLSession

    init(urlSession: URLSession? = nil, streamSession: URLSession? = nil) {
        let primary = urlSession ?? Self.makeDefaultSession()
        self.urlSession = primary
        self.streamSession = streamSession ?? (urlSession != nil ? primary : Self.makeStreamingSession())
    }

    static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 12
        return URLSession(
            configuration: config,
            delegate: NoRedirectSessionDelegate.shared,
            delegateQueue: nil
        )
    }

    static func makeStreamingSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 180
        return URLSession(
            configuration: config,
            delegate: NoRedirectSessionDelegate.shared,
            delegateQueue: nil
        )
    }

    func send(
        destination: CommandWebhookDestination,
        prompt: String,
        secret: String?,
        extraHeaders: [String: String] = [:],
        hipaaMode: Bool,
        context: CommandExecutionContext? = nil,
        deliveryId: UUID = UUID(),
        now: Date = Date()
    ) async -> CommandWebhookTestResult {
        let startedAt = ContinuousClock.now
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            return CommandWebhookTestResult(
                ok: false,
                statusCode: nil,
                latencyMs: 0,
                message: "No command text provided.",
                responsePreview: nil
            )
        }

        guard let validated = CommandWebhookDestination.validateURL(destination.url) else {
            return CommandWebhookTestResult(
                ok: false,
                statusCode: nil,
                latencyMs: elapsedMs(since: startedAt),
                message: "Webhook URL must use https:// (or http://localhost).",
                responsePreview: nil
            )
        }

        if hipaaMode && !validated.isLocalhost {
            return CommandWebhookTestResult(
                ok: false,
                statusCode: nil,
                latencyMs: elapsedMs(since: startedAt),
                message: "Remote command webhooks are blocked while HIPAA Mode is enabled.",
                responsePreview: nil
            )
        }

        let validatedHeaders: ValidatedHeaderConfig
        switch Self.validateHeadersAndAuth(
            destination: destination,
            secret: secret,
            extraHeaders: extraHeaders,
            requireSecret: true
        ) {
        case .success(let cfg):
            validatedHeaders = cfg
        case .failure(let error):
            return CommandWebhookTestResult(
                ok: false,
                statusCode: nil,
                latencyMs: elapsedMs(since: startedAt),
                message: error.message,
                responsePreview: nil
            )
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestampISO = isoFormatter.string(from: now)
        let unixTimestamp = String(Int(now.timeIntervalSince1970))

        let body: Data
        do {
            body = try Self.buildBody(
                prompt: trimmedPrompt,
                deliveryId: deliveryId.uuidString,
                timestampISO: timestampISO,
                format: destination.payloadFormat,
                includeContext: destination.includeContext && !hipaaMode,
                context: context,
                destinationName: destination.name
            )
        } catch {
            return CommandWebhookTestResult(
                ok: false,
                statusCode: nil,
                latencyMs: elapsedMs(since: startedAt),
                message: "Failed to encode payload: \(error.localizedDescription)",
                responsePreview: nil
            )
        }

        var request = URLRequest(url: validated.url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Resonant/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue(deliveryId.uuidString, forHTTPHeaderField: "X-Resonant-Delivery")
        request.setValue("command.triggered", forHTTPHeaderField: "X-Resonant-Event")

        for (key, value) in validatedHeaders.cleanedExtraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        Self.applyValidatedAuth(
            to: &request,
            body: body,
            unixTimestamp: unixTimestamp,
            destination: destination,
            validated: validatedHeaders
        )

        do {
            let (asyncBytes, response) = try await urlSession.bytes(for: request)
            let latencyMs = elapsedMs(since: startedAt)
            guard let http = response as? HTTPURLResponse else {
                asyncBytes.task.cancel()
                return CommandWebhookTestResult(
                    ok: false,
                    statusCode: nil,
                    latencyMs: latencyMs,
                    message: "Non-HTTP response from webhook.",
                    responsePreview: nil
                )
            }
            let status = http.statusCode
            let hasCredentials = destination.authMode != .none || !validatedHeaders.cleanedExtraHeaders.isEmpty
            let preview: String?
            if hasCredentials {
                asyncBytes.task.cancel()
                preview = nil
            } else {
                preview = await Self.readBoundedResponsePreview(from: asyncBytes)
            }
            Self.logger.info("Command webhook response host=\(validated.host, privacy: .public) status=\(status, privacy: .public) latency_ms=\(latencyMs, privacy: .public)")

            if (200..<300).contains(status) {
                return CommandWebhookTestResult(
                    ok: true,
                    statusCode: status,
                    latencyMs: latencyMs,
                    message: "HTTP \(status) · \(validated.host)",
                    responsePreview: preview
                )
            }
            return CommandWebhookTestResult(
                ok: false,
                statusCode: status,
                latencyMs: latencyMs,
                message: Self.failureMessage(status: status),
                responsePreview: preview
            )
        } catch let error as URLError {
            let latencyMs = elapsedMs(since: startedAt)
            let msg: String = switch error.code {
            case .timedOut:
                "Webhook timed out after 10s."
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet:
                "Could not reach \(validated.host)."
            default:
                "Webhook request failed (\(error.localizedDescription))."
            }
            Self.logger.warning("Command webhook network failure host=\(validated.host, privacy: .public) code=\(error.code.rawValue, privacy: .public)")
            return CommandWebhookTestResult(
                ok: false,
                statusCode: nil,
                latencyMs: latencyMs,
                message: msg,
                responsePreview: nil
            )
        } catch {
            let latencyMs = elapsedMs(since: startedAt)
            Self.logger.warning("Command webhook transport failure host=\(validated.host, privacy: .public)")
            return CommandWebhookTestResult(
                ok: false,
                statusCode: nil,
                latencyMs: latencyMs,
                message: "Webhook request failed (\(error.localizedDescription)).",
                responsePreview: nil
            )
        }
    }

    static func buildBody(
        prompt: String,
        deliveryId: String,
        timestampISO: String,
        format: CommandWebhookPayloadFormat,
        includeContext: Bool,
        context: CommandExecutionContext?,
        destinationName: String
    ) throws -> Data {
        var root: [String: Any] = [:]
        switch format {
        case .text:
            root["text"] = prompt
        case .message:
            root["message"] = prompt
        case .prompt:
            root["prompt"] = prompt
        case .content:
            root["content"] = prompt
        case .envelope:
            root["event"] = "command.triggered"
            root["deliveryId"] = deliveryId
            root["timestamp"] = timestampISO
            root["source"] = "resonant"
            root["target"] = destinationName
            root["text"] = prompt
        }

        if includeContext, let contextDict = buildContextObject(context) {
            root["context"] = contextDict
        }

        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    private static func buildContextObject(_ context: CommandExecutionContext?) -> [String: String]? {
        guard let context else { return nil }
        var dict: [String: String] = [:]
        if let folder = context.folderPath?.trimmingCharacters(in: .whitespacesAndNewlines), !folder.isEmpty {
            dict["folder"] = folder
        }
        if let app = context.appName?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
            dict["appName"] = app
        }
        if let bundle = context.bundleId?.trimmingCharacters(in: .whitespacesAndNewlines), !bundle.isEmpty {
            dict["bundleId"] = bundle
        }
        if let title = context.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            dict["windowTitle"] = String(title.prefix(200))
        }
        if let selected = context.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines), !selected.isEmpty {
            dict["selectedText"] = String(selected.prefix(2000))
        }
        return dict.isEmpty ? nil : dict
    }

    struct HeaderValidationError: Error, Equatable, Sendable {
        let message: String
    }

    static func validateHeadersAndAuth(
        destination: CommandWebhookDestination,
        secret: String?,
        extraHeaders: [String: String],
        requireSecret: Bool = true
    ) -> Result<ValidatedHeaderConfig, HeaderValidationError> {
        let horizontalWS = CharacterSet(charactersIn: " \t")
        let rawSecret = secret ?? ""
        if containsDisallowedHeaderBytes(rawSecret) {
            return .failure(HeaderValidationError(message: "Webhook key contains invalid control characters."))
        }
        let cleanedSecret = rawSecret.trimmingCharacters(in: horizontalWS)
        if requireSecret && destination.authMode != .none && cleanedSecret.isEmpty {
            return .failure(HeaderValidationError(message: "Missing webhook key or secret for \(destination.name)."))
        }

        let authHeaderName: String?
        let signaturePrefix: String
        switch destination.authMode {
        case .none:
            authHeaderName = nil
            signaturePrefix = ""
        case .bearer:
            authHeaderName = "Authorization"
            signaturePrefix = ""
        case .header:
            let hdr = destination.resolvedAuthHeaderName.trimmingCharacters(in: horizontalWS)
            guard isValidHeaderToken(hdr) else {
                return .failure(HeaderValidationError(message: "Authentication header name '\(hdr)' is invalid."))
            }
            guard !reservedHeaderNames.contains(hdr.lowercased()) else {
                return .failure(HeaderValidationError(message: "Authentication header '\(hdr)' cannot use a reserved header name."))
            }
            authHeaderName = hdr
            signaturePrefix = ""
        case .hmac:
            let hdr = destination.resolvedSignatureHeaderName.trimmingCharacters(in: horizontalWS)
            guard isValidHeaderToken(hdr) else {
                return .failure(HeaderValidationError(message: "Signature header name '\(hdr)' is invalid."))
            }
            guard !reservedHeaderNames.contains(hdr.lowercased()) else {
                return .failure(HeaderValidationError(message: "Signature header '\(hdr)' cannot use a reserved header name."))
            }
            let rawPrefix = destination.resolvedSignaturePrefix
            guard !containsDisallowedHeaderBytes(rawPrefix) else {
                return .failure(HeaderValidationError(message: "Signature prefix contains invalid control characters."))
            }
            authHeaderName = hdr
            signaturePrefix = rawPrefix
        }

        var cleanedExtra: [(String, String)] = []
        var seenLower = Set<String>()
        let authLower = authHeaderName?.lowercased()
        for (rawKey, rawValue) in extraHeaders.sorted(by: { $0.key < $1.key }) {
            let key = rawKey.trimmingCharacters(in: horizontalWS)
            guard isValidHeaderToken(key) else {
                return .failure(HeaderValidationError(message: "Invalid custom header name '\(key)'."))
            }
            let lowerKey = key.lowercased()
            guard !reservedHeaderNames.contains(lowerKey) else {
                return .failure(HeaderValidationError(message: "Custom header '\(key)' is reserved."))
            }
            if let authLower, lowerKey == authLower {
                return .failure(HeaderValidationError(message: "Custom header '\(key)' conflicts with authentication header."))
            }
            guard seenLower.insert(lowerKey).inserted else {
                return .failure(HeaderValidationError(message: "Duplicate custom header '\(key)'."))
            }
            guard !containsDisallowedHeaderBytes(rawValue) else {
                return .failure(HeaderValidationError(message: "Custom header '\(key)' contains invalid control characters."))
            }
            let value = rawValue.trimmingCharacters(in: horizontalWS)
            guard !value.isEmpty else {
                return .failure(HeaderValidationError(message: "Custom header '\(key)' cannot be empty."))
            }
            cleanedExtra.append((key, value))
        }

        return .success(ValidatedHeaderConfig(
            cleanedSecret: cleanedSecret,
            authHeaderName: authHeaderName,
            signaturePrefix: signaturePrefix,
            cleanedExtraHeaders: cleanedExtra
        ))
    }

    static func applyValidatedAuth(
        to request: inout URLRequest,
        body: Data,
        unixTimestamp: String,
        destination: CommandWebhookDestination,
        validated: ValidatedHeaderConfig
    ) {
        guard !validated.cleanedSecret.isEmpty else { return }
        switch destination.authMode {
        case .none:
            break
        case .bearer:
            request.setValue("Bearer \(validated.cleanedSecret)", forHTTPHeaderField: "Authorization")
        case .header:
            if let hdr = validated.authHeaderName {
                request.setValue(validated.cleanedSecret, forHTTPHeaderField: hdr)
            }
        case .hmac:
            if let hdr = validated.authHeaderName {
                let digest = MeetingWebhookSender.signature(for: body, timestamp: unixTimestamp, secret: validated.cleanedSecret)
                request.setValue(unixTimestamp, forHTTPHeaderField: "X-Resonant-Timestamp")
                request.setValue("\(validated.signaturePrefix)\(digest)", forHTTPHeaderField: hdr)
            }
        }
    }

    @discardableResult
    static func applyAuth(
        to request: inout URLRequest,
        body: Data,
        unixTimestamp: String,
        destination: CommandWebhookDestination,
        secret: String?
    ) -> Bool {
        switch validateHeadersAndAuth(destination: destination, secret: secret, extraHeaders: [:], requireSecret: true) {
        case .success(let cfg):
            applyValidatedAuth(to: &request, body: body, unixTimestamp: unixTimestamp, destination: destination, validated: cfg)
            return true
        case .failure:
            return false
        }
    }

    static func isValidHeaderToken(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128 else { return false }
        return trimmed.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39)
                || (b >= 0x41 && b <= 0x5A)
                || (b >= 0x61 && b <= 0x7A)
                || b == 0x21 || b == 0x23 || b == 0x24 || b == 0x25 || b == 0x26
                || b == 0x27 || b == 0x2A || b == 0x2B || b == 0x2D || b == 0x2E
                || b == 0x5E || b == 0x5F || b == 0x60 || b == 0x7C || b == 0x7E
        }
    }

    static func containsDisallowedHeaderBytes(_ raw: String) -> Bool {
        raw.utf8.contains { byte in
            byte == 0x7F || (byte < 0x20 && byte != 0x09)
        }
    }

    private static func readBoundedResponsePreview(from bytes: URLSession.AsyncBytes) async -> String? {
        let maxBytes = 16_384
        var data = Data()
        data.reserveCapacity(min(1024, maxBytes))
        do {
            for try await byte in bytes {
                if data.count >= maxBytes {
                    bytes.task.cancel()
                    return nil
                }
                data.append(byte)
            }
        } catch {
            return nil
        }
        return extractResponsePreview(from: data)
    }

    private static func failureMessage(status: Int) -> String {
        switch status {
        case 300..<400:
            return "Webhook redirected (HTTP \(status)); redirects are blocked for security."
        case 401, 403:
            return "Authentication rejected (HTTP \(status)). Check your webhook key."
        case 404:
            return "Webhook endpoint not found (HTTP 404)."
        case 429:
            return "Rate limited by webhook (HTTP 429)."
        default:
            return "Webhook returned HTTP \(status)."
        }
    }

    private static func extractResponsePreview(from data: Data) -> String? {
        guard !data.isEmpty, data.count <= 16_384 else { return nil }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["message", "status", "detail", "error", "text"] {
                if let str = json[key] as? String {
                    let clean = cleanPreview(str)
                    if !clean.isEmpty { return clean }
                }
            }
        }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let clean = cleanPreview(text)
        return clean.isEmpty ? nil : clean
    }

    private static func cleanPreview(_ raw: String) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if collapsed.count <= 160 {
            return collapsed
        }
        return String(collapsed.prefix(157)) + "..."
    }

    private func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: ContinuousClock.now)
        let ms = Double(duration.components.seconds) * 1000.0
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000.0
        return max(0, Int(ms.rounded()))
    }

    private static let streamMaxBodyBytes = 256 * 1024

    func sendStreaming(
        destination: CommandWebhookDestination,
        prompt: String,
        secret: String?,
        extraHeaders: [String: String] = [:],
        hipaaMode: Bool,
        context: CommandExecutionContext? = nil,
        deliveryId: UUID = UUID(),
        now: Date = Date(),
        callbackURL: String? = nil,
        callbackToken: String? = nil,
        onEvent: @Sendable (CommandStreamEvent) -> Void = { _ in }
    ) async -> CommandStreamSummary {
        let startedAt = ContinuousClock.now
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            return CommandStreamSummary(
                ok: false,
                statusCode: nil,
                latencyMs: 0,
                message: "No command text provided.",
                replyText: nil,
                steps: [],
                isAsyncAck: false
            )
        }

        guard let validated = CommandWebhookDestination.validateURL(destination.url) else {
            return CommandStreamSummary(
                ok: false,
                statusCode: nil,
                latencyMs: elapsedMs(since: startedAt),
                message: "Webhook URL must use https:// (or http://localhost).",
                replyText: nil,
                steps: [],
                isAsyncAck: false
            )
        }

        if hipaaMode && !validated.isLocalhost {
            return CommandStreamSummary(
                ok: false,
                statusCode: nil,
                latencyMs: elapsedMs(since: startedAt),
                message: "Remote command webhooks are blocked while HIPAA Mode is enabled.",
                replyText: nil,
                steps: [],
                isAsyncAck: false
            )
        }

        let validatedHeaders: ValidatedHeaderConfig
        switch Self.validateHeadersAndAuth(
            destination: destination,
            secret: secret,
            extraHeaders: extraHeaders,
            requireSecret: true
        ) {
        case .success(let cfg):
            validatedHeaders = cfg
        case .failure(let error):
            return CommandStreamSummary(
                ok: false,
                statusCode: nil,
                latencyMs: elapsedMs(since: startedAt),
                message: error.message,
                replyText: nil,
                steps: [],
                isAsyncAck: false
            )
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestampISO = isoFormatter.string(from: now)
        let unixTimestamp = String(Int(now.timeIntervalSince1970))

        var body: Data
        do {
            let baseData = try Self.buildBody(
                prompt: trimmedPrompt,
                deliveryId: deliveryId.uuidString,
                timestampISO: timestampISO,
                format: destination.payloadFormat,
                includeContext: destination.includeContext && !hipaaMode,
                context: context,
                destinationName: destination.name
            )
            if validated.isLocalhost,
               destination.payloadFormat == .envelope,
               let callbackURL,
               let callbackToken,
               var obj = try JSONSerialization.jsonObject(with: baseData) as? [String: Any] {
                obj["callback"] = ["url": callbackURL, "token": callbackToken]
                body = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
            } else {
                body = baseData
            }
        } catch {
            return CommandStreamSummary(
                ok: false,
                statusCode: nil,
                latencyMs: elapsedMs(since: startedAt),
                message: "Failed to encode payload: \(error.localizedDescription)",
                replyText: nil,
                steps: [],
                isAsyncAck: false
            )
        }

        var request = URLRequest(url: validated.url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream, application/x-ndjson, application/json, text/plain", forHTTPHeaderField: "Accept")
        request.setValue("Resonant/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue(deliveryId.uuidString, forHTTPHeaderField: "X-Resonant-Delivery")
        request.setValue("command.triggered", forHTTPHeaderField: "X-Resonant-Event")
        if validated.isLocalhost, let callbackURL, let callbackToken {
            request.setValue(callbackURL, forHTTPHeaderField: "X-Resonant-Callback-Url")
            request.setValue(callbackToken, forHTTPHeaderField: "X-Resonant-Callback-Token")
        }

        for (key, value) in validatedHeaders.cleanedExtraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        Self.applyValidatedAuth(
            to: &request,
            body: body,
            unixTimestamp: unixTimestamp,
            destination: destination,
            validated: validatedHeaders
        )

        var secretsForScrub: [String] = []
        if !validatedHeaders.cleanedSecret.isEmpty {
            secretsForScrub.append(validatedHeaders.cleanedSecret)
        }
        for (_, val) in validatedHeaders.cleanedExtraHeaders where !val.isEmpty {
            secretsForScrub.append(val)
        }

        do {
            let (asyncBytes, response) = try await streamSession.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                asyncBytes.task.cancel()
                return CommandStreamSummary(
                    ok: false,
                    statusCode: nil,
                    latencyMs: elapsedMs(since: startedAt),
                    message: "Non-HTTP response from webhook.",
                    replyText: nil,
                    steps: [],
                    isAsyncAck: false
                )
            }
            let status = http.statusCode
            guard (200..<300).contains(status) else {
                asyncBytes.task.cancel()
                return CommandStreamSummary(
                    ok: false,
                    statusCode: status,
                    latencyMs: elapsedMs(since: startedAt),
                    message: Self.failureMessage(status: status),
                    replyText: nil,
                    steps: [],
                    isAsyncAck: false
                )
            }

            let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
            let ctLower = contentType.lowercased()
            let isExplicitStream = ctLower.contains("text/event-stream")
                || ctLower.contains("ndjson")
                || ctLower.contains("jsonl")

            if isExplicitStream {
                var parser = CommandWebhookStreamParser()
                var steps: [String] = []
                var deltaAcc = ""
                var explicitReply: String?
                var streamError: String?
                var lastDeltaEmit = ContinuousClock.now - .seconds(1)
                var lineChunk = Data()
                var totalBytes = 0

                func consume(_ events: [CommandStreamEvent]) {
                    for ev in events {
                        switch ev {
                        case .step(let note):
                            let clean = CommandWebhookStreamParserHelper.scrubCredentials(note, secrets: secretsForScrub)
                            if let norm = CommandWebhookStreamParserHelper.normalizeStepNote(clean) {
                                if steps.last != norm && steps.count < 24 {
                                    steps.append(norm)
                                }
                                onEvent(.step(norm))
                            }
                        case .delta(let chunk):
                            let clean = CommandWebhookStreamParserHelper.scrubCredentials(chunk, secrets: secretsForScrub)
                            deltaAcc.append(clean)
                            onEvent(.delta(clean))
                            if lastDeltaEmit.duration(to: ContinuousClock.now) >= .milliseconds(400) {
                                lastDeltaEmit = ContinuousClock.now
                                if let note = CommandWebhookStreamParserHelper.normalizeStepNote(deltaAcc) {
                                    onEvent(.step(note))
                                }
                            }
                        case .reply(let r):
                            let clean = CommandWebhookStreamParserHelper.scrubCredentials(r, secrets: secretsForScrub)
                            if !clean.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                explicitReply = clean
                                onEvent(.reply(clean))
                            }
                        case .error(let err):
                            let clean = CommandWebhookStreamParserHelper.scrubCredentials(err, secrets: secretsForScrub)
                            streamError = clean
                            onEvent(.error(clean))
                        case .done:
                            onEvent(.done)
                        }
                    }
                }

                for try await byte in asyncBytes {
                    if Task.isCancelled {
                        asyncBytes.task.cancel()
                        return CommandStreamSummary(
                            ok: false,
                            statusCode: status,
                            latencyMs: elapsedMs(since: startedAt),
                            message: "Command cancelled.",
                            replyText: nil,
                            steps: steps,
                            isAsyncAck: false
                        )
                    }
                    totalBytes += 1
                    lineChunk.append(byte)
                    if byte == 0x0A || lineChunk.count >= 1024 {
                        consume(parser.feed(lineChunk))
                        lineChunk.removeAll(keepingCapacity: true)
                    }
                    if totalBytes >= Self.streamMaxBodyBytes {
                        asyncBytes.task.cancel()
                        break
                    }
                }
                if !lineChunk.isEmpty {
                    consume(parser.feed(lineChunk))
                }
                consume(parser.finish())

                if let streamError {
                    return CommandStreamSummary(
                        ok: false,
                        statusCode: status,
                        latencyMs: elapsedMs(since: startedAt),
                        message: streamError,
                        replyText: nil,
                        steps: steps,
                        isAsyncAck: false
                    )
                }
                let finalReply = explicitReply ?? {
                    let t = deltaAcc.trimmingCharacters(in: .whitespacesAndNewlines)
                    return t.isEmpty ? nil : t
                }()
                let latency = elapsedMs(since: startedAt)
                let summaryMessage = finalReply != nil
                    ? "Reply from \(destination.name)"
                    : "HTTP \(status) · \(validated.host)"
                return CommandStreamSummary(
                    ok: true,
                    statusCode: status,
                    latencyMs: latency,
                    message: summaryMessage,
                    replyText: finalReply,
                    steps: steps,
                    isAsyncAck: finalReply == nil && steps.isEmpty
                )
            }

            // Buffered response: inspect if body actually looks like SSE or NDJSON; else parseSingleResponse
            var bodyData = Data()
            for try await byte in asyncBytes {
                if Task.isCancelled {
                    asyncBytes.task.cancel()
                    return CommandStreamSummary(
                        ok: false,
                        statusCode: status,
                        latencyMs: elapsedMs(since: startedAt),
                        message: "Command cancelled.",
                        replyText: nil,
                        steps: [],
                        isAsyncAck: false
                    )
                }
                bodyData.append(byte)
                if bodyData.count >= Self.streamMaxBodyBytes {
                    asyncBytes.task.cancel()
                    break
                }
            }
            let latency = elapsedMs(since: startedAt)

            if let text = String(data: bodyData, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let looksSSE = trimmed.hasPrefix("data:") || trimmed.hasPrefix("event:")
                let looksNDJSON = trimmed.contains("\n") && trimmed.split(separator: "\n").allSatisfy {
                    let s = $0.trimmingCharacters(in: .whitespaces)
                    return s.isEmpty || (s.hasPrefix("{") && s.hasSuffix("}"))
                }
                if looksSSE || looksNDJSON {
                    var parser = CommandWebhookStreamParser()
                    let evs = parser.feed(bodyData) + parser.finish()
                    var steps: [String] = []
                    var deltaAcc = ""
                    var explicitReply: String?
                    var errMsg: String?
                    for ev in evs {
                        switch ev {
                        case .step(let s):
                            let clean = CommandWebhookStreamParserHelper.scrubCredentials(s, secrets: secretsForScrub)
                            if let norm = CommandWebhookStreamParserHelper.normalizeStepNote(clean) {
                                if steps.last != norm && steps.count < 24 { steps.append(norm) }
                                onEvent(.step(norm))
                            }
                        case .delta(let d):
                            let clean = CommandWebhookStreamParserHelper.scrubCredentials(d, secrets: secretsForScrub)
                            deltaAcc.append(clean)
                            onEvent(.delta(clean))
                        case .reply(let r):
                            let clean = CommandWebhookStreamParserHelper.scrubCredentials(r, secrets: secretsForScrub)
                            if !clean.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                explicitReply = clean
                                onEvent(.reply(clean))
                            }
                        case .error(let e):
                            let clean = CommandWebhookStreamParserHelper.scrubCredentials(e, secrets: secretsForScrub)
                            errMsg = clean
                            onEvent(.error(clean))
                        case .done:
                            onEvent(.done)
                        }
                    }
                    if let errMsg {
                        return CommandStreamSummary(
                            ok: false,
                            statusCode: status,
                            latencyMs: latency,
                            message: errMsg,
                            replyText: nil,
                            steps: steps,
                            isAsyncAck: false
                        )
                    }
                    let finalReply = explicitReply ?? {
                        let t = deltaAcc.trimmingCharacters(in: .whitespacesAndNewlines)
                        return t.isEmpty ? nil : t
                    }()
                    return CommandStreamSummary(
                        ok: true,
                        statusCode: status,
                        latencyMs: latency,
                        message: finalReply != nil ? "Reply from \(destination.name)" : "HTTP \(status) · \(validated.host)",
                        replyText: finalReply,
                        steps: steps,
                        isAsyncAck: finalReply == nil && steps.isEmpty
                    )
                }
            }

            switch CommandWebhookStreamParserHelper.parseSingleResponse(
                contentType: contentType,
                body: bodyData,
                secrets: secretsForScrub
            ) {
            case .reply(let reply):
                return CommandStreamSummary(
                    ok: true,
                    statusCode: status,
                    latencyMs: latency,
                    message: "Reply from \(destination.name)",
                    replyText: reply,
                    steps: [],
                    isAsyncAck: false
                )
            case .asyncAck(let note):
                let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
                let genericStatuses: Set<String> = [
                    "ok", "accepted", "queued", "triggered", "received",
                    "success", "succeeded", "started", "pending", "dispatched", "scheduled"
                ]
                let displayMessage: String = if let trimmedNote,
                                                !trimmedNote.isEmpty,
                                                !genericStatuses.contains(trimmedNote.lowercased()) {
                    "\(trimmedNote) · \(destination.name)"
                } else {
                    "Sent to \(destination.name)."
                }
                return CommandStreamSummary(
                    ok: true,
                    statusCode: status,
                    latencyMs: latency,
                    message: displayMessage,
                    replyText: nil,
                    steps: [],
                    isAsyncAck: true
                )
            case .error(let err):
                return CommandStreamSummary(
                    ok: false,
                    statusCode: status,
                    latencyMs: latency,
                    message: err,
                    replyText: nil,
                    steps: [],
                    isAsyncAck: false
                )
            case .empty:
                return CommandStreamSummary(
                    ok: true,
                    statusCode: status,
                    latencyMs: latency,
                    message: "Sent to \(destination.name).",
                    replyText: nil,
                    steps: [],
                    isAsyncAck: true
                )
            }
        } catch is CancellationError {
            return CommandStreamSummary(
                ok: false,
                statusCode: nil,
                latencyMs: elapsedMs(since: startedAt),
                message: "Command cancelled.",
                replyText: nil,
                steps: [],
                isAsyncAck: false
            )
        } catch let error as URLError {
            let latencyMs = elapsedMs(since: startedAt)
            if error.code == .cancelled {
                return CommandStreamSummary(
                    ok: false,
                    statusCode: nil,
                    latencyMs: latencyMs,
                    message: "Command cancelled.",
                    replyText: nil,
                    steps: [],
                    isAsyncAck: false
                )
            }
            let msg: String = switch error.code {
            case .timedOut:
                "Webhook timed out waiting for reply."
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet:
                "Could not reach \(validated.host)."
            default:
                "Webhook request failed (\(error.localizedDescription))."
            }
            return CommandStreamSummary(
                ok: false,
                statusCode: nil,
                latencyMs: latencyMs,
                message: msg,
                replyText: nil,
                steps: [],
                isAsyncAck: false
            )
        } catch {
            return CommandStreamSummary(
                ok: false,
                statusCode: nil,
                latencyMs: elapsedMs(since: startedAt),
                message: "Webhook request failed (\(error.localizedDescription)).",
                replyText: nil,
                steps: [],
                isAsyncAck: false
            )
        }
    }
}
