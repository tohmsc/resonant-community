import Foundation
import Network
import os

struct MCPHTTPHeader: Sendable, Equatable {
    let name: String
    let value: String
}

struct MCPHTTPParsedRequest: Sendable, Equatable {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data

    init(
        method: String,
        path: String,
        query: [String: String] = [:],
        headers: [String: String] = [:],
        body: Data = Data()
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
    }
}

struct MCPHTTPResponse: Sendable, Equatable {
    let status: Int
    let headers: [MCPHTTPHeader]
    let body: Data

    func headerValue(_ name: String) -> String? {
        let lower = name.lowercased()
        for header in headers where header.name.lowercased() == lower {
            return header.value
        }
        return nil
    }
}

enum MCPChunkedDecodeResult: Sendable, Equatable {
    case complete(Data)
    case needMoreData
    case payloadTooLarge
    case malformed
}

struct MCPParsedHTTPHead: Sendable, Equatable {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
}

private struct MCPOAuthProtectedResourceMetadata: Encodable, Sendable {
    let resource: String
    let authorizationServers: [String]
    let bearerMethodsSupported: [String]
    let scopesSupported: [String]

    enum CodingKeys: String, CodingKey {
        case resource
        case authorizationServers = "authorization_servers"
        case bearerMethodsSupported = "bearer_methods_supported"
        case scopesSupported = "scopes_supported"
    }
}

private struct MCPOAuthAuthorizationServerMetadata: Encodable, Sendable {
    let issuer: String
    let authorizationEndpoint: String
    let tokenEndpoint: String
    let registrationEndpoint: String
    let responseTypesSupported: [String]
    let grantTypesSupported: [String]
    let codeChallengeMethodsSupported: [String]
    let tokenEndpointAuthMethodsSupported: [String]
    let scopesSupported: [String]

    enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case registrationEndpoint = "registration_endpoint"
        case responseTypesSupported = "response_types_supported"
        case grantTypesSupported = "grant_types_supported"
        case codeChallengeMethodsSupported = "code_challenge_methods_supported"
        case tokenEndpointAuthMethodsSupported = "token_endpoint_auth_methods_supported"
        case scopesSupported = "scopes_supported"
    }
}

private struct MCPToolsListPayload: Encodable, Sendable {
    let tools: [MCPTool]
}

private struct MCPConnectionState {
    var generation: UInt64 = 0
    var connections: [ObjectIdentifier: NWConnection] = [:]
}

@MainActor
@Observable
final class MCPHTTPServer {
    nonisolated static let defaultPort: UInt16 = 19223
    nonisolated static let supportedProtocolVersions: [String] = [
        "2025-06-18",
        "2025-03-26",
        "2024-11-05"
    ]
    nonisolated static let defaultProtocolVersion = "2025-03-26"

    nonisolated private static let networkQueue = DispatchQueue(
        label: "com.resonance.resonant.mcp-http",
        qos: .userInitiated
    )
    nonisolated private static let maxHeaderBytes = 65_536
    nonisolated static let maxBodyBytes = 4 * 1024 * 1024
    nonisolated private static let headerTerminator = Data("\r\n\r\n".utf8)
    nonisolated private static let crlf = Data("\r\n".utf8)
    nonisolated private static let consentCSP =
        "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'"

    private let dataStore: DataStore
    let authStore: MCPOAuthStore
    private let directoryURL: URL
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()

    var onClientsChanged: (@MainActor () -> Void)?
    var hipaaBlocked = false
    var secretPathEnabled = false
    var publicOrigin: String?

    private(set) var port: UInt16 = 0
    private(set) var isRunning = false
    private(set) var bindAllInterfaces = false
    private(set) var startFailure: String?
    private var listener: NWListener?
    @ObservationIgnored nonisolated private let connectionLock = OSAllocatedUnfairLock(initialState: MCPConnectionState())

    init(
        dataStore: DataStore,
        authStore: MCPOAuthStore = MCPOAuthStore(),
        directoryURL: URL = MCPOAuthStore.defaultDirectoryURL
    ) {
        self.dataStore = dataStore
        self.authStore = authStore
        self.directoryURL = directoryURL
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.sortedKeys]
        self.encoder = jsonEncoder
    }

    func start(
        port requestedPort: UInt16 = MCPHTTPServer.defaultPort,
        bindAllInterfaces: Bool = false,
        avoidPorts: Set<UInt16> = [],
        maxRetries: Int = 3
    ) {
        if isRunning || listener != nil {
            if self.bindAllInterfaces == bindAllInterfaces && !avoidPorts.contains(self.port) {
                return
            }
            stop()
        }
        self.bindAllInterfaces = bindAllInterfaces
        startFailure = nil
        let initialPort = avoidPorts.contains(requestedPort) ? 0 : requestedPort
        bind(
            port: initialPort,
            bindAllInterfaces: bindAllInterfaces,
            avoidPorts: avoidPorts,
            retriesRemaining: max(0, maxRetries)
        )
    }

    func stop() {
        _ = retireAllConnections()
        let activeListener = listener
        listener = nil
        activeListener?.cancel()
        port = 0
        isRunning = false
        bindAllInterfaces = false
        startFailure = nil
        removePortFile()
    }

    private func bind(
        port requestedPort: UInt16,
        bindAllInterfaces: Bool,
        avoidPorts: Set<UInt16>,
        retriesRemaining: Int
    ) {
        let generation = retireAllConnections()
        do {
            let newListener = try makeListener(
                port: requestedPort,
                bindAllInterfaces: bindAllInterfaces,
                avoidPorts: avoidPorts,
                generation: generation,
                retriesRemaining: retriesRemaining
            )
            self.listener = newListener
            newListener.start(queue: Self.networkQueue)
        } catch {
            if retriesRemaining > 0 {
                removePortFile()
                bind(
                    port: 0,
                    bindAllInterfaces: bindAllInterfaces,
                    avoidPorts: avoidPorts,
                    retriesRemaining: retriesRemaining - 1
                )
            } else {
                isRunning = false
                startFailure = "Failed to start MCP HTTP server: \(error.localizedDescription)"
            }
        }
    }

    private func makeListener(
        port requestedPort: UInt16,
        bindAllInterfaces: Bool,
        avoidPorts: Set<UInt16>,
        generation: UInt64,
        retriesRemaining: Int
    ) throws -> NWListener {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let endpointPort: NWEndpoint.Port
        if requestedPort == 0 {
            endpointPort = .any
        } else {
            guard let explicitPort = NWEndpoint.Port(rawValue: requestedPort) else {
                throw NSError(
                    domain: "MCPHTTPServer",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Invalid port \(requestedPort)"]
                )
            }
            endpointPort = explicitPort
        }
        let newListener: NWListener
        if bindAllInterfaces {
            if requestedPort == 0 {
                newListener = try NWListener(using: params)
            } else {
                newListener = try NWListener(using: params, on: endpointPort)
            }
        } else {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: .ipv4(.loopback),
                port: endpointPort
            )
            newListener = try NWListener(using: params)
        }

        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            Task { @MainActor [weak self, weak newListener] in
                guard let self, let newListener, self.listener === newListener else { return }
                switch state {
                case .ready:
                    if let actualPort = newListener.port?.rawValue {
                        if avoidPorts.contains(actualPort) {
                            newListener.cancel()
                            _ = self.retireAllConnections()
                            self.listener = nil
                            self.port = 0
                            self.isRunning = false
                            self.removePortFile()
                            if retriesRemaining > 0 {
                                self.bind(
                                    port: 0,
                                    bindAllInterfaces: bindAllInterfaces,
                                    avoidPorts: avoidPorts,
                                    retriesRemaining: retriesRemaining - 1
                                )
                            } else {
                                self.startFailure =
                                    "Unable to bind an MCP HTTP port not retired by pending Tailscale cleanup."
                            }
                            return
                        }
                        self.port = actualPort
                        self.isRunning = true
                        self.startFailure = nil
                        self.writePortFile()
                    }
                case .failed(let error):
                    newListener.cancel()
                    self.listener = nil
                    self.port = 0
                    self.isRunning = false
                    self.removePortFile()
                    if retriesRemaining > 0 {
                        self.bind(
                            port: 0,
                            bindAllInterfaces: bindAllInterfaces,
                            avoidPorts: avoidPorts,
                            retriesRemaining: retriesRemaining - 1
                        )
                    } else {
                        self.startFailure = "Port unavailable: \(error.localizedDescription)"
                    }
                case .cancelled:
                    self.port = 0
                    self.isRunning = false
                    self.removePortFile()
                default:
                    break
                }
            }
        }

        newListener.newConnectionHandler = { [weak self, weak newListener] connection in
            if let boundPort = newListener?.port?.rawValue, avoidPorts.contains(boundPort) {
                connection.cancel()
                return
            }
            self?.handleConnection(
                connection,
                generation: generation,
                restrictToPrivatePeers: bindAllInterfaces
            )
        }

        return newListener
    }

    // MARK: - HTTP Routing & Streamable MCP Dispatch

    func handleHTTPRequest(
        _ request: MCPHTTPParsedRequest,
        generation: UInt64? = nil
    ) async -> MCPHTTPResponse {
        if let generation, !isGenerationActive(generation) {
            return Self.withCORSHeaders(
                Self.jsonErrorResponse(status: 503, error: "MCP HTTP listener retired.")
            )
        }
        let response = await routeHTTPRequest(request)
        return Self.withCORSHeaders(response)
    }

    private func routeHTTPRequest(_ request: MCPHTTPParsedRequest) async -> MCPHTTPResponse {
        let method = request.method.uppercased()
        if method == "OPTIONS" {
            return MCPHTTPResponse(status: 204, headers: [], body: Data())
        }

        let path = request.path
        if method == "GET" && path == "/health" {
            return Self.jsonBytesResponse(
                status: 200,
                data: Data("{\"ok\":true,\"server\":\"resonant-mcp\"}".utf8)
            )
        }

        if method == "GET" &&
            (path == "/.well-known/oauth-protected-resource" ||
                path == "/.well-known/oauth-protected-resource/mcp") {
            let origin = Self.deriveOrigin(
                configuredOrigin: publicOrigin,
                headers: request.headers,
                localPort: port
            )
            let metadata = MCPOAuthProtectedResourceMetadata(
                resource: "\(origin)/mcp",
                authorizationServers: [origin],
                bearerMethodsSupported: ["header"],
                scopesSupported: ["mcp"]
            )
            return encodeJSONHTTPResponse(status: 200, value: metadata)
        }

        if method == "GET" && path == "/.well-known/oauth-authorization-server" {
            let origin = Self.deriveOrigin(
                configuredOrigin: publicOrigin,
                headers: request.headers,
                localPort: port
            )
            let metadata = MCPOAuthAuthorizationServerMetadata(
                issuer: origin,
                authorizationEndpoint: "\(origin)/oauth/mcp/authorize",
                tokenEndpoint: "\(origin)/oauth/mcp/token",
                registrationEndpoint: "\(origin)/oauth/mcp/register",
                responseTypesSupported: ["code"],
                grantTypesSupported: ["authorization_code"],
                codeChallengeMethodsSupported: ["S256"],
                tokenEndpointAuthMethodsSupported: ["none"],
                scopesSupported: ["mcp"]
            )
            return encodeJSONHTTPResponse(status: 200, value: metadata)
        }

        if method == "POST" && path == "/oauth/mcp/register" {
            if request.body.count > Self.maxBodyBytes {
                return Self.jsonErrorResponse(status: 413, error: "Request body too large")
            }
            let (status, body) = authStore.handleRegister(body: request.body)
            return Self.jsonBytesResponse(status: status, data: body)
        }

        if path == "/oauth/mcp/authorize" {
            if method == "GET" {
                return Self.authorizeResponse(authStore.handleAuthorizeGet(query: request.query))
            }
            if method == "POST" {
                if request.body.count > Self.maxBodyBytes {
                    return Self.jsonErrorResponse(status: 413, error: "Request body too large")
                }
                return Self.authorizeResponse(authStore.handleAuthorizePost(body: request.body))
            }
            return Self.jsonErrorResponse(status: 405, error: "Method not allowed.")
        }

        if method == "POST" && path == "/oauth/mcp/token" {
            if request.body.count > Self.maxBodyBytes {
                return Self.jsonErrorResponse(status: 413, error: "Request body too large")
            }
            let contentType = request.headers["content-type"]
            let tokenResult = authStore.handleToken(contentType: contentType, body: request.body)
            if tokenResult.clientCreated {
                onClientsChanged?()
            }
            return Self.jsonBytesResponse(
                status: tokenResult.status,
                data: tokenResult.body,
                extraHeaders: [MCPHTTPHeader(name: "Cache-Control", value: "no-store")]
            )
        }

        if path == "/mcp" {
            return await handleMCPRoute(request: request, secretPathToken: nil)
        }

        if path.hasPrefix("/mcp/t/") {
            let token = String(path.dropFirst("/mcp/t/".count))
            if !token.isEmpty && !token.contains("/") {
                return await handleMCPRoute(request: request, secretPathToken: token)
            }
        }

        return Self.jsonErrorResponse(status: 404, error: "Not found")
    }

    private func handleMCPRoute(
        request: MCPHTTPParsedRequest,
        secretPathToken: String?
    ) async -> MCPHTTPResponse {
        let method = request.method.uppercased()

        if let secretToken = secretPathToken {
            if !secretPathEnabled {
                return Self.jsonErrorResponse(status: 404, error: "Not found")
            }
            guard authStore.verifySecretPathToken(secretToken) else {
                return unauthorizedMCPResponse(headers: request.headers)
            }
        }

        if hipaaBlocked {
            return Self.jsonErrorResponse(
                status: 403,
                error: "Remote MCP is unavailable while HIPAA mode is enabled."
            )
        }

        if method == "GET" {
            return Self.jsonErrorResponse(
                status: 405,
                error: "Method not allowed. Use POST /mcp for JSON-RPC requests.",
                extraHeaders: [MCPHTTPHeader(name: "Allow", value: "POST, DELETE, OPTIONS")]
            )
        }

        if method == "DELETE" {
            return MCPHTTPResponse(status: 204, headers: [], body: Data())
        }

        guard method == "POST" else {
            return Self.jsonErrorResponse(
                status: 405,
                error: "Method not allowed. Use POST /mcp for JSON-RPC requests.",
                extraHeaders: [MCPHTTPHeader(name: "Allow", value: "POST, DELETE, OPTIONS")]
            )
        }

        if secretPathToken == nil {
            let credential = Self.extractAuthCredential(from: request.headers)
            let authResult = authStore.verifyBearerOrOAuthToken(credential)
            guard authResult.authorized else {
                return unauthorizedMCPResponse(headers: request.headers)
            }
            if authResult.clientUpdated {
                onClientsChanged?()
            }
        }

        return await executeMCPPost(request: request)
    }

    private func executeMCPPost(request: MCPHTTPParsedRequest) async -> MCPHTTPResponse {
        if request.body.count > Self.maxBodyBytes {
            return Self.jsonErrorResponse(status: 413, error: "Request body too large")
        }

        let parsedValue: JSONValue
        do {
            parsedValue = try decoder.decode(JSONValue.self, from: request.body)
        } catch {
            return jsonRPCErrorHTTPResponse(
                status: 400,
                id: nil,
                error: JSONRPCError(code: -32700, message: "Parse error")
            )
        }

        let incomingSessionID = Self.validatedSessionID(from: request.headers["mcp-session-id"])
        var sawInitialize = false
        let responseValue: JSONValue

        switch parsedValue {
        case .array(let items):
            if items.isEmpty {
                return jsonRPCErrorHTTPResponse(
                    status: 400,
                    id: nil,
                    error: JSONRPCError(code: -32600, message: "Invalid Request")
                )
            }
            var responses: [JSONValue] = []
            for item in items {
                guard let rpcReq = decodeJSONRPCRequest(from: item) else {
                    responses.append(encodeInvalidRequestValue())
                    continue
                }
                if rpcReq.method == "initialize" {
                    sawInitialize = true
                }
                if let rpcResp = await dispatchHTTPJSONRPC(rpcReq),
                   let respValue = encodeToJSONValue(rpcResp) {
                    responses.append(respValue)
                }
            }
            if responses.isEmpty {
                return MCPHTTPResponse(status: 202, headers: [], body: Data())
            }
            responseValue = .array(responses)

        case .object:
            guard let rpcReq = decodeJSONRPCRequest(from: parsedValue) else {
                return jsonRPCErrorHTTPResponse(
                    status: 400,
                    id: nil,
                    error: JSONRPCError(code: -32600, message: "Invalid Request")
                )
            }
            sawInitialize = (rpcReq.method == "initialize")
            guard let rpcResp = await dispatchHTTPJSONRPC(rpcReq) else {
                return MCPHTTPResponse(status: 202, headers: [], body: Data())
            }
            guard let encoded = encodeToJSONValue(rpcResp) else {
                return jsonRPCErrorHTTPResponse(
                    status: 500,
                    id: nil,
                    error: JSONRPCError.internalError("Serialization failed")
                )
            }
            responseValue = encoded

        default:
            return jsonRPCErrorHTTPResponse(
                status: 400,
                id: nil,
                error: JSONRPCError(code: -32600, message: "Invalid Request")
            )
        }

        var responseHeaders: [MCPHTTPHeader] = []
        if sawInitialize || incomingSessionID != nil {
            let sessionID = incomingSessionID ?? UUID().uuidString.lowercased()
            responseHeaders.append(MCPHTTPHeader(name: "Mcp-Session-Id", value: sessionID))
        }
        return encodeJSONHTTPResponse(status: 200, value: responseValue, extraHeaders: responseHeaders)
    }

    func dispatchHTTPJSONRPC(_ request: JSONRPCRequest) async -> JSONRPCResponse? {
        if request.method.hasPrefix("notifications/") {
            return nil
        }

        switch request.method {
        case "initialize":
            let requested = request.params?.objectValue?["protocolVersion"]?.stringValue
            let negotiated = Self.negotiateProtocolVersion(requested: requested)
            let result = MCPInitializeResult(
                protocolVersion: negotiated,
                capabilities: MCPCapabilities(
                    tools: MCPToolsCapability(listChanged: false)
                ),
                serverInfo: MCPServerInfo(name: "resonant", version: "1.0.0")
            )
            return encodeRPCResponse(id: request.id, value: result)

        case "tools/list":
            return encodeRPCResponse(id: request.id, value: MCPToolsListPayload(tools: MCPTools.allTools))

        case "tools/call":
            guard let paramsObj = request.params?.objectValue,
                  let toolName = paramsObj["name"]?.stringValue else {
                return JSONRPCResponse(id: request.id, error: .invalidParams)
            }
            let arguments = paramsObj["arguments"]?.objectValue
            let result = await MCPTools.handle(tool: toolName, arguments: arguments, dataStore: dataStore)
            return encodeRPCResponse(id: request.id, value: result)

        case "ping":
            return JSONRPCResponse(id: request.id, result: .object([:]))

        default:
            return JSONRPCResponse(id: request.id, error: .methodNotFound)
        }
    }

    nonisolated static func negotiateProtocolVersion(requested: String?) -> String {
        if let requested, supportedProtocolVersions.contains(requested) {
            return requested
        }
        return defaultProtocolVersion
    }

    // MARK: - Encoding & HTTP Helpers

    private func decodeJSONRPCRequest(from value: JSONValue) -> JSONRPCRequest? {
        do {
            let data = try encoder.encode(value)
            return try decoder.decode(JSONRPCRequest.self, from: data)
        } catch {
            return nil
        }
    }

    private func encodeToJSONValue<T: Encodable>(_ value: T) -> JSONValue? {
        do {
            let data = try encoder.encode(value)
            return try decoder.decode(JSONValue.self, from: data)
        } catch {
            return nil
        }
    }

    private func encodeRPCResponse<T: Encodable>(id: JSONRPCId?, value: T) -> JSONRPCResponse {
        guard let encoded = encodeToJSONValue(value) else {
            return JSONRPCResponse(id: id, error: .internalError("Failed to encode result"))
        }
        return JSONRPCResponse(id: id, result: encoded)
    }

    private func encodeInvalidRequestValue() -> JSONValue {
        let resp = JSONRPCResponse(id: nil, error: JSONRPCError(code: -32600, message: "Invalid Request"))
        if let val = encodeToJSONValue(resp) {
            return val
        }
        return .object(["jsonrpc": .string("2.0")])
    }

    private func jsonRPCErrorHTTPResponse(status: Int, id: JSONRPCId?, error: JSONRPCError) -> MCPHTTPResponse {
        let resp = JSONRPCResponse(id: id, error: error)
        return encodeJSONHTTPResponse(status: status, value: resp)
    }

    private func encodeJSONHTTPResponse<T: Encodable>(
        status: Int,
        value: T,
        extraHeaders: [MCPHTTPHeader] = []
    ) -> MCPHTTPResponse {
        do {
            let data = try encoder.encode(value)
            return Self.jsonBytesResponse(status: status, data: data, extraHeaders: extraHeaders)
        } catch {
            return Self.jsonBytesResponse(
                status: 500,
                data: Data("{\"error\":\"Serialization failed\"}".utf8),
                extraHeaders: extraHeaders
            )
        }
    }

    private func unauthorizedMCPResponse(headers: [String: String]) -> MCPHTTPResponse {
        let origin = Self.deriveOrigin(configuredOrigin: publicOrigin, headers: headers, localPort: port)
        let challenge = "Bearer realm=\"resonant-mcp\", resource_metadata=\"\(origin)/.well-known/oauth-protected-resource\""
        return Self.jsonErrorResponse(
            status: 401,
            error: "Unauthorized. Pass X-API-Key: <api-key>, Authorization: Bearer <api-key>, or authenticate via OAuth 2.1.",
            extraHeaders: [MCPHTTPHeader(name: "WWW-Authenticate", value: challenge)]
        )
    }

    private nonisolated static func authorizeResponse(_ result: MCPOAuthAuthorizeResponse) -> MCPHTTPResponse {
        switch result {
        case .html(let status, let html):
            return MCPHTTPResponse(
                status: status,
                headers: [
                    MCPHTTPHeader(name: "Content-Type", value: "text/html; charset=utf-8"),
                    MCPHTTPHeader(name: "Content-Security-Policy", value: consentCSP),
                    MCPHTTPHeader(name: "X-Frame-Options", value: "DENY"),
                    MCPHTTPHeader(name: "Cache-Control", value: "no-store")
                ],
                body: Data(html.utf8)
            )
        case .redirect(let location):
            return MCPHTTPResponse(
                status: 302,
                headers: [
                    MCPHTTPHeader(name: "Location", value: location),
                    MCPHTTPHeader(name: "Cache-Control", value: "no-store")
                ],
                body: Data()
            )
        case .badRequest(let status, let error):
            let payload: [String: JSONValue] = [
                "error": .string("invalid_request"),
                "error_description": .string(error)
            ]
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let bodyData: Data
            do {
                bodyData = try encoder.encode(payload)
            } catch {
                bodyData = Data("{\"error\":\"invalid_request\"}".utf8)
            }
            return MCPHTTPResponse(
                status: status,
                headers: [
                    MCPHTTPHeader(name: "Content-Type", value: "application/json"),
                    MCPHTTPHeader(name: "Cache-Control", value: "no-store")
                ],
                body: bodyData
            )
        }
    }

    private nonisolated static func jsonBytesResponse(
        status: Int,
        data: Data,
        extraHeaders: [MCPHTTPHeader] = []
    ) -> MCPHTTPResponse {
        var headers = [MCPHTTPHeader(name: "Content-Type", value: "application/json")]
        headers.append(contentsOf: extraHeaders)
        return MCPHTTPResponse(status: status, headers: headers, body: data)
    }

    private nonisolated static func jsonErrorResponse(
        status: Int,
        error: String,
        extraHeaders: [MCPHTTPHeader] = []
    ) -> MCPHTTPResponse {
        let payload = ["error": error]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bodyData: Data
        do {
            bodyData = try encoder.encode(payload)
        } catch {
            bodyData = Data("{\"error\":\"Internal error\"}".utf8)
        }
        return jsonBytesResponse(status: status, data: bodyData, extraHeaders: extraHeaders)
    }

    private nonisolated static func withCORSHeaders(_ response: MCPHTTPResponse) -> MCPHTTPResponse {
        let cors: [MCPHTTPHeader] = [
            MCPHTTPHeader(name: "Access-Control-Allow-Origin", value: "*"),
            MCPHTTPHeader(name: "Access-Control-Allow-Methods", value: "GET, POST, DELETE, OPTIONS"),
            MCPHTTPHeader(
                name: "Access-Control-Allow-Headers",
                value: "Authorization, X-API-Key, Content-Type, Accept, Mcp-Session-Id, MCP-Protocol-Version"
            ),
            MCPHTTPHeader(
                name: "Access-Control-Expose-Headers",
                value: "Mcp-Session-Id, WWW-Authenticate"
            )
        ]
        var merged = response.headers
        for header in cors {
            let lower = header.name.lowercased()
            if !merged.contains(where: { $0.name.lowercased() == lower }) {
                merged.append(header)
            }
        }
        return MCPHTTPResponse(status: response.status, headers: merged, body: response.body)
    }

    private nonisolated static func extractAuthCredential(from headers: [String: String]) -> String {
        if let rawAuth = headers["authorization"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawAuth.isEmpty {
            let lower = rawAuth.lowercased()
            for prefix in ["bearer ", "apikey "] where lower.hasPrefix(prefix) {
                let value = String(rawAuth.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty {
                    return value
                }
            }
        }
        if let rawApiKey = headers["x-api-key"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawApiKey.isEmpty {
            return rawApiKey
        }
        return ""
    }

    private nonisolated static func validatedSessionID(from raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.utf8.count <= 128 else {
            return nil
        }
        for scalar in trimmed.unicodeScalars {
            if !scalar.isASCII || CharacterSet.controlCharacters.contains(scalar) {
                return nil
            }
        }
        return trimmed
    }

    // MARK: - Origin Derivation

    nonisolated static func deriveOrigin(
        configuredOrigin: String?,
        headers: [String: String],
        localPort: UInt16
    ) -> String {
        deriveOriginFromParts(
            configuredOrigin: configuredOrigin,
            forwardedProto: headers["x-forwarded-proto"],
            forwardedHost: headers["x-forwarded-host"],
            host: headers["host"],
            localPort: localPort
        )
    }

    nonisolated static func deriveOriginFromParts(
        configuredOrigin: String?,
        forwardedProto: String?,
        forwardedHost: String?,
        host: String?,
        localPort: UInt16
    ) -> String {
        let sanitizedProto = firstCSVToken(forwardedProto)?
            .lowercased()
            .nilIfNotEqualTo("https", or: "http")

        let rawForwardedHost = firstCSVToken(forwardedHost)
        let candidateHost = rawForwardedHost ?? host
        let sanitizedHost = candidateHost.flatMap { sanitizeAuthority($0) }

        if let configuredOrigin,
           let parsed = URL(string: configuredOrigin),
           let origHost = parsed.host {
            if let reqHost = sanitizedHost {
                let reqHostname = authorityHostname(reqHost)
                if reqHostname.caseInsensitiveCompare(origHost) == .orderedSame ||
                    (sanitizedProto == "https" && isLoopbackHost(reqHostname)) {
                    return configuredOrigin
                }
            } else if sanitizedProto == "https" {
                return configuredOrigin
            }
        }

        if let authority = sanitizedHost {
            let hostname = authorityHostname(authority)
            let scheme = sanitizedProto ?? (isPrivateOrLocalHost(hostname) ? "http" : "https")
            return "\(scheme)://\(authority)"
        }

        let effectivePort = localPort == 0 ? defaultPort : localPort
        return "http://127.0.0.1:\(effectivePort)"
    }

    private nonisolated static func firstCSVToken(_ raw: String?) -> String? {
        guard let raw else { return nil }
        guard let first = raw.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).first else {
            return nil
        }
        let trimmed = String(first).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private nonisolated static func sanitizeAuthority(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 255 else { return nil }
        let forbidden: Set<UInt8> = [
            UInt8(ascii: "/"),
            UInt8(ascii: "\\"),
            UInt8(ascii: "@"),
            UInt8(ascii: "?"),
            UInt8(ascii: "#")
        ]
        for byte in trimmed.utf8 {
            if byte < 0x20 || byte == 0x7f || byte == 0x20 || byte == 0x09 || forbidden.contains(byte) {
                return nil
            }
        }
        guard URL(string: "https://\(trimmed)")?.host != nil else { return nil }
        return trimmed
    }

    private nonisolated static func authorityHostname(_ authority: String) -> String {
        if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
            return String(authority[...close])
        }
        if let colon = authority.lastIndex(of: ":") {
            return String(authority[..<colon])
        }
        return authority
    }

    private nonisolated static func isLoopbackHost(_ hostname: String) -> Bool {
        let lower = hostname.lowercased()
        return lower == "localhost" || lower == "127.0.0.1" || lower == "::1" || lower == "[::1]"
    }

    nonisolated static func parseIPv4Octets(_ host: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        guard let a = UInt8(parts[0]),
              let b = UInt8(parts[1]),
              let c = UInt8(parts[2]),
              let d = UInt8(parts[3]) else {
            return nil
        }
        return (a, b, c, d)
    }

    nonisolated static func isRFC1918PrivateIPv4(_ octets: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        let (a, b, _, _) = octets
        return a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
    }

    nonisolated static func isPrivateIPv4(_ octets: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        isRFC1918PrivateIPv4(octets) || isTailscaleCGNAT(octets) || octets.0 == 127
    }

    nonisolated static func isTailscaleCGNAT(_ octets: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        octets.0 == 100 && (64...127).contains(octets.1)
    }

    nonisolated private static func isAllowedLANIPv4Octets(_ octets: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        octets.0 == 127
            || isRFC1918PrivateIPv4(octets)
            || isTailscaleCGNAT(octets)
            || (octets.0 == 169 && octets.1 == 254)
    }

    nonisolated private static func isAllowedLANIPv6(_ addr: IPv6Address) -> Bool {
        if addr.isIPv4Mapped, let mapped = addr.asIPv4 {
            let bytes = Array(mapped.rawValue)
            guard bytes.count == 4 else { return false }
            return isAllowedLANIPv4Octets((bytes[0], bytes[1], bytes[2], bytes[3]))
        }
        let bytes = Array(addr.rawValue)
        guard bytes.count == 16 else { return false }
        let isLoopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
        let isULA = (bytes[0] & 0xfe) == 0xfc
        let isLinkLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80
        return isLoopback || isULA || isLinkLocal
    }

    nonisolated static func isAllowedLANPeerIPString(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let unwrapped: String
        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            unwrapped = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
        } else {
            unwrapped = trimmed
        }
        let clean = unwrapped
            .split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? unwrapped
        if let octets = parseIPv4Octets(clean) {
            return isAllowedLANIPv4Octets(octets)
        }
        if let v6 = IPv6Address(clean) {
            return isAllowedLANIPv6(v6)
        }
        return false
    }

    nonisolated static func isAllowedLANPeerEndpoint(_ endpoint: NWEndpoint) -> Bool {
        switch endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let addr):
                let bytes = Array(addr.rawValue)
                guard bytes.count == 4 else { return false }
                return isAllowedLANIPv4Octets((bytes[0], bytes[1], bytes[2], bytes[3]))
            case .ipv6(let addr):
                return isAllowedLANIPv6(addr)
            case .name(let name, _):
                return isAllowedLANPeerIPString(name) || isLoopbackHost(name)
            @unknown default:
                return false
            }
        default:
            return false
        }
    }

    nonisolated static func isPrivateOrLocalHost(_ hostname: String) -> Bool {
        let lower = hostname.lowercased()
        if isLoopbackHost(lower) || lower.hasSuffix(".local") {
            return true
        }
        if let octets = parseIPv4Octets(lower) {
            return isPrivateIPv4(octets)
        }
        return false
    }

    // MARK: - Socket Connection Handling & HTTP/1.1 Parser

    nonisolated var currentListenerGeneration: UInt64 {
        connectionLock.withLock { $0.generation }
    }

    nonisolated func isGenerationActive(_ generation: UInt64) -> Bool {
        connectionLock.withLock { $0.generation == generation }
    }

    private nonisolated func retireAllConnections() -> UInt64 {
        let (nextGeneration, activeConnections) = connectionLock.withLock { state -> (UInt64, [NWConnection]) in
            state.generation &+= 1
            let drained = Array(state.connections.values)
            state.connections.removeAll()
            return (state.generation, drained)
        }
        for connection in activeConnections {
            connection.cancel()
        }
        return nextGeneration
    }

    private nonisolated func registerConnection(_ connection: NWConnection, forGeneration generation: UInt64) -> Bool {
        connectionLock.withLock { state in
            guard state.generation == generation else { return false }
            state.connections[ObjectIdentifier(connection)] = connection
            return true
        }
    }

    private nonisolated func unregisterConnection(_ connection: NWConnection) {
        _ = connectionLock.withLock { state in
            state.connections.removeValue(forKey: ObjectIdentifier(connection))
        }
    }

    private nonisolated func closeConnection(_ connection: NWConnection) {
        unregisterConnection(connection)
        connection.cancel()
    }

    private nonisolated func handleConnection(
        _ connection: NWConnection,
        generation: UInt64,
        restrictToPrivatePeers: Bool = false
    ) {
        if restrictToPrivatePeers && !Self.isAllowedLANPeerEndpoint(connection.endpoint) {
            connection.cancel()
            return
        }
        guard registerConnection(connection, forGeneration: generation) else {
            connection.cancel()
            return
        }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.unregisterConnection(connection)
            default:
                break
            }
        }
        connection.start(queue: Self.networkQueue)
        receiveHeaders(connection: connection, accumulated: Data(), generation: generation)
    }

    private nonisolated func receiveHeaders(connection: NWConnection, accumulated: Data, generation: UInt64) {
        guard isGenerationActive(generation) else {
            closeConnection(connection)
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self, self.isGenerationActive(generation) else {
                self?.unregisterConnection(connection)
                connection.cancel()
                return
            }
            if let error {
                self.sendErrorAndClose(connection: connection, status: 500, message: "Connection failed: \(error.localizedDescription)")
                return
            }

            var buffer = accumulated
            if let data, !data.isEmpty {
                buffer.append(data)
            }

            if let range = buffer.range(of: Self.headerTerminator) {
                if range.lowerBound > Self.maxHeaderBytes {
                    self.sendErrorAndClose(connection: connection, status: 431, message: "Request headers too large")
                    return
                }
                let headerData = buffer.subdata(in: 0..<range.lowerBound)
                guard let headerString = String(data: headerData, encoding: .utf8),
                      let parsedHead = Self.parseHTTPHeader(headerString) else {
                    self.sendErrorAndClose(connection: connection, status: 400, message: "Invalid HTTP request")
                    return
                }
                let initialBody = Data(buffer[range.upperBound...])
                self.readRemainingBody(
                    connection: connection,
                    head: parsedHead,
                    initialBody: initialBody,
                    isComplete: isComplete,
                    generation: generation
                )
                return
            }

            if buffer.count >= Self.maxHeaderBytes {
                self.sendErrorAndClose(connection: connection, status: 431, message: "Request headers too large")
                return
            }
            if isComplete {
                self.sendErrorAndClose(connection: connection, status: 400, message: "Malformed HTTP request")
                return
            }
            self.receiveHeaders(connection: connection, accumulated: buffer, generation: generation)
        }
    }

    private nonisolated func readRemainingBody(
        connection: NWConnection,
        head: MCPParsedHTTPHead,
        initialBody: Data,
        isComplete: Bool,
        generation: UInt64
    ) {
        guard isGenerationActive(generation) else {
            closeConnection(connection)
            return
        }
        let method = head.method.uppercased()
        if method == "GET" || method == "DELETE" || method == "OPTIONS" {
            dispatchParsedRequest(head: head, body: Data(), connection: connection, generation: generation)
            return
        }

        let transferEncoding = (head.headers["transfer-encoding"] ?? "").lowercased()
        if transferEncoding.contains("chunked") {
            processChunkedBuffer(
                connection: connection,
                head: head,
                buffer: initialBody,
                isComplete: isComplete,
                generation: generation
            )
            return
        }

        let contentLength = Self.parseContentLength(from: head.headers)
        if contentLength < 0 {
            sendErrorAndClose(connection: connection, status: 400, message: "Invalid Content-Length header")
            return
        }
        if contentLength > Self.maxBodyBytes {
            sendErrorAndClose(connection: connection, status: 413, message: "Request body too large")
            return
        }
        if contentLength == 0 || initialBody.count >= contentLength {
            let bodyData = contentLength > 0 ? Data(initialBody.prefix(contentLength)) : Data()
            dispatchParsedRequest(head: head, body: bodyData, connection: connection, generation: generation)
            return
        }
        if isComplete {
            sendErrorAndClose(connection: connection, status: 400, message: "Incomplete request body")
            return
        }
        receiveFixedBody(
            connection: connection,
            head: head,
            accumulated: initialBody,
            expectedLength: contentLength,
            generation: generation
        )
    }

    private nonisolated func receiveFixedBody(
        connection: NWConnection,
        head: MCPParsedHTTPHead,
        accumulated: Data,
        expectedLength: Int,
        generation: UInt64
    ) {
        guard isGenerationActive(generation) else {
            closeConnection(connection)
            return
        }
        let remaining = expectedLength - accumulated.count
        connection.receive(minimumIncompleteLength: 1, maximumLength: min(remaining, 65_536)) { [weak self] data, _, isComplete, error in
            guard let self, self.isGenerationActive(generation) else {
                self?.unregisterConnection(connection)
                connection.cancel()
                return
            }
            if let error {
                self.sendErrorAndClose(connection: connection, status: 500, message: "Connection failed: \(error.localizedDescription)")
                return
            }
            var buffer = accumulated
            if let data, !data.isEmpty {
                buffer.append(data)
            }
            if buffer.count >= expectedLength {
                self.dispatchParsedRequest(
                    head: head,
                    body: Data(buffer.prefix(expectedLength)),
                    connection: connection,
                    generation: generation
                )
                return
            }
            if isComplete {
                self.sendErrorAndClose(connection: connection, status: 400, message: "Incomplete request body")
                return
            }
            self.receiveFixedBody(
                connection: connection,
                head: head,
                accumulated: buffer,
                expectedLength: expectedLength,
                generation: generation
            )
        }
    }

    private nonisolated func processChunkedBuffer(
        connection: NWConnection,
        head: MCPParsedHTTPHead,
        buffer: Data,
        isComplete: Bool,
        generation: UInt64
    ) {
        guard isGenerationActive(generation) else {
            closeConnection(connection)
            return
        }
        switch Self.decodeChunkedBody(buffer, maxBytes: Self.maxBodyBytes) {
        case .complete(let body):
            dispatchParsedRequest(head: head, body: body, connection: connection, generation: generation)
        case .payloadTooLarge:
            sendErrorAndClose(connection: connection, status: 413, message: "Request body too large")
        case .malformed:
            sendErrorAndClose(connection: connection, status: 400, message: "Malformed chunked request body")
        case .needMoreData:
            if isComplete {
                sendErrorAndClose(connection: connection, status: 400, message: "Incomplete chunked request body")
                return
            }
            if buffer.count > Self.maxBodyBytes + 131_072 {
                sendErrorAndClose(connection: connection, status: 413, message: "Request body too large")
                return
            }
            receiveMoreChunkedBody(connection: connection, head: head, accumulated: buffer, generation: generation)
        }
    }

    private nonisolated func receiveMoreChunkedBody(
        connection: NWConnection,
        head: MCPParsedHTTPHead,
        accumulated: Data,
        generation: UInt64
    ) {
        guard isGenerationActive(generation) else {
            closeConnection(connection)
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, self.isGenerationActive(generation) else {
                self?.unregisterConnection(connection)
                connection.cancel()
                return
            }
            if let error {
                self.sendErrorAndClose(connection: connection, status: 500, message: "Connection failed: \(error.localizedDescription)")
                return
            }
            var buffer = accumulated
            if let data, !data.isEmpty {
                buffer.append(data)
            }
            self.processChunkedBuffer(
                connection: connection,
                head: head,
                buffer: buffer,
                isComplete: isComplete,
                generation: generation
            )
        }
    }

    private nonisolated func dispatchParsedRequest(
        head: MCPParsedHTTPHead,
        body: Data,
        connection: NWConnection,
        generation: UInt64
    ) {
        let request = MCPHTTPParsedRequest(
            method: head.method,
            path: head.path,
            query: head.query,
            headers: head.headers,
            body: body
        )
        Task { @MainActor [weak self] in
            guard let self else {
                connection.cancel()
                return
            }
            guard self.isRunning, self.isGenerationActive(generation) else {
                self.closeConnection(connection)
                return
            }
            let response = await self.handleHTTPRequest(request, generation: generation)
            guard self.isRunning, self.isGenerationActive(generation) else {
                self.closeConnection(connection)
                return
            }
            self.sendRawResponse(connection: connection, response: response)
        }
    }

    private nonisolated func sendErrorAndClose(connection: NWConnection, status: Int, message: String) {
        let base = Self.jsonErrorResponse(status: status, error: message)
        let response = Self.withCORSHeaders(base)
        sendRawResponse(connection: connection, response: response)
    }

    private nonisolated func sendRawResponse(connection: NWConnection, response: MCPHTTPResponse) {
        var lines = ["HTTP/1.1 \(response.status) \(Self.reasonPhrase(for: response.status))"]
        for header in response.headers {
            let safeName = Self.stripHeaderNewlines(header.name)
            let safeValue = Self.stripHeaderNewlines(header.value)
            if !safeName.isEmpty {
                lines.append("\(safeName): \(safeValue)")
            }
        }
        lines.append("Content-Length: \(response.body.count)")
        lines.append("Connection: close")
        lines.append("")
        lines.append("")

        var payload = Data(lines.joined(separator: "\r\n").utf8)
        payload.append(response.body)

        connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
            self?.unregisterConnection(connection)
            connection.cancel()
        })
    }

    private nonisolated static func stripHeaderNewlines(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
    }

    private nonisolated static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 302: return "Found"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status \(status)"
        }
    }

    nonisolated static func parseHTTPHeader(_ headerString: String) -> MCPParsedHTTPHead? {
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let (path, query) = parseTargetAndQuery(rawTarget)

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colonIndex = line.firstIndex(of: ":") else { continue }
            let name = line[..<colonIndex].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                headers[name] = value
            }
        }
        return MCPParsedHTTPHead(method: method, path: path, query: query, headers: headers)
    }

    private nonisolated static func parseTargetAndQuery(_ rawTarget: String) -> (String, [String: String]) {
        if let components = URLComponents(string: rawTarget) {
            let cleanPath = components.path.isEmpty ? "/" : components.path
            var queryDict: [String: String] = [:]
            if let items = components.queryItems {
                for item in items {
                    queryDict[item.name] = item.value ?? ""
                }
            }
            return (cleanPath, queryDict)
        }
        guard let qIndex = rawTarget.firstIndex(of: "?") else {
            return (rawTarget.isEmpty ? "/" : rawTarget, [:])
        }
        let pathPart = String(rawTarget[..<qIndex])
        return (pathPart.isEmpty ? "/" : pathPart, [:])
    }

    private nonisolated static func parseContentLength(from headers: [String: String]) -> Int {
        guard let raw = headers["content-length"]?.trimmingCharacters(in: .whitespaces),
              !raw.isEmpty else {
            return 0
        }
        guard let value = Int(raw), value >= 0 else { return -1 }
        return value
    }

    nonisolated static func decodeChunkedBody(_ raw: Data, maxBytes: Int) -> MCPChunkedDecodeResult {
        var decoded = Data()
        var offset = raw.startIndex

        while true {
            guard let lineRange = raw[offset...].range(of: crlf) else {
                return .needMoreData
            }
            let sizeLineData = raw[offset..<lineRange.lowerBound]
            guard let sizeLine = String(data: sizeLineData, encoding: .ascii) else {
                return .malformed
            }
            let sizeToken = sizeLine.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let hexPart = String(sizeToken).trimmingCharacters(in: .whitespaces)
            guard !hexPart.isEmpty, let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                return .malformed
            }
            offset = lineRange.upperBound

            if chunkSize == 0 {
                if raw.distance(from: offset, to: raw.endIndex) < 2 {
                    return .needMoreData
                }
                if raw[offset] == UInt8(ascii: "\r") && raw[raw.index(after: offset)] == UInt8(ascii: "\n") {
                    return .complete(decoded)
                }
                guard let trailerEnd = raw[offset...].range(of: headerTerminator) else {
                    return .needMoreData
                }
                _ = trailerEnd
                return .complete(decoded)
            }

            if decoded.count + chunkSize > maxBytes {
                return .payloadTooLarge
            }

            let available = raw.distance(from: offset, to: raw.endIndex)
            if available < chunkSize + 2 {
                return .needMoreData
            }

            let chunkEnd = raw.index(offset, offsetBy: chunkSize)
            let crlfStart = chunkEnd
            let crlfSecond = raw.index(after: crlfStart)
            guard raw[crlfStart] == UInt8(ascii: "\r") && raw[crlfSecond] == UInt8(ascii: "\n") else {
                return .malformed
            }
            decoded.append(raw[offset..<chunkEnd])
            offset = raw.index(after: crlfSecond)
        }
    }

    // MARK: - Port File Lifecycle

    private var portFileURL: URL {
        directoryURL.appendingPathComponent("mcp-http.port")
    }

    private func writePortFile() {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try "\(port)".write(to: portFileURL, atomically: true, encoding: .utf8)
        } catch {
            print("[MCPHTTP] Failed to write port file: \(error)")
        }
    }

    private func removePortFile() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: portFileURL.path) else { return }
        do {
            try fm.removeItem(at: portFileURL)
        } catch {
            print("[MCPHTTP] Failed to remove port file: \(error)")
        }
    }
}

private extension String {
    func nilIfNotEqualTo(_ first: String, or second: String) -> String? {
        if self == first || self == second {
            return self
        }
        return nil
    }
}
