import Foundation
import Network

/// Lightweight HTTP API server on localhost, exposing workspace data to local tools and agents.
/// Binds to 127.0.0.1 only — never exposed to the network.
@MainActor
@Observable
final class LocalAPIServer {

    nonisolated static let defaultPort: UInt16 = 19222
    nonisolated private static let networkQueue = DispatchQueue(
        label: "com.resonance.resonant.local-api",
        qos: .userInitiated
    )

    nonisolated private let queryEngine: WorkspaceQueryEngine
    nonisolated private let authToken: String?
    private var listener: NWListener?
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private(set) var port: UInt16 = 0
    private(set) var isRunning = false
    private(set) var startFailure: String?

    init(queryEngine: WorkspaceQueryEngine) {
        self.queryEngine = queryEngine
        self.authToken = Self.loadOrCreateToken()
        Self.removeLegacyCLI()
    }

    private static let legacyCLIMigrationKey = "didRemoveLegacyResonantCLI"

    /// One-shot migration: removes `~/.local/bin/resonant` if a prior version installed it.
    /// Gated by a UserDefaults marker so it never runs twice, and only deletes files whose
    /// contents match the old wrapper signature.
    private static func removeLegacyCLI() {
        let defaults = AppDefaults.suite
        guard !defaults.bool(forKey: legacyCLIMigrationKey) else { return }
        defer { defaults.set(true, forKey: legacyCLIMigrationKey) }

        let path = MCPManager.installDirectory.appendingPathComponent("resonant")
        let fm = FileManager.default
        guard fm.fileExists(atPath: path.path) else { return }
        guard let contents = try? String(contentsOf: path, encoding: .utf8),
              contents.contains("$HOME/.resonant/api.port") else {
            return
        }
        do {
            try fm.removeItem(at: path)
            print("[LocalAPI] Removed legacy CLI at \(path.path)")
        } catch {
            print("[LocalAPI] Failed to remove legacy CLI: \(error)")
        }
    }

    func start(port requestedPort: UInt16 = defaultPort) {
        guard !isRunning else { return }
        startFailure = nil
        guard authToken != nil else {
            isRunning = false
            removePortFile()
            startFailure = "Unable to persist auth token at \(Self.tokenFilePath.path)"
            return
        }
        bind(port: requestedPort, isRetry: false)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        startFailure = nil
        removePortFile()
    }

    private func bind(port requestedPort: UInt16, isRetry: Bool) {
        do {
            let listener = try makeListener(port: requestedPort, isRetry: isRetry)
            listener.start(queue: Self.networkQueue)
            self.listener = listener
        } catch {
            print("[LocalAPI] Failed to create listener: \(error)")
            if !isRetry {
                removePortFile()
                bind(port: 0, isRetry: true)
            } else {
                isRunning = false
                startFailure = "Failed to start local API: \(error.localizedDescription)"
            }
        }
    }

    private func makeListener(port requestedPort: UInt16, isRetry: Bool) throws -> NWListener {
        let params = NWParameters.tcp
        let endpointPort: NWEndpoint.Port
        if requestedPort == 0 {
            endpointPort = .any
        } else {
            endpointPort = NWEndpoint.Port(rawValue: requestedPort)!
        }
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: endpointPort
        )
        let listener = try NWListener(using: params)

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            Task { @MainActor [weak self, weak listener] in
                guard let self else { return }
                switch state {
                case .ready:
                    if let actualPort = listener?.port?.rawValue {
                        self.port = actualPort
                        self.isRunning = true
                        self.startFailure = nil
                        self.writePortFile()
                        print("[LocalAPI] Listening on 127.0.0.1:\(actualPort)")
                    }
                case .failed(let error):
                    print("[LocalAPI] Listener failed: \(error)")
                    listener?.cancel()
                    self.listener = nil
                    self.isRunning = false
                    self.removePortFile()
                    if !isRetry {
                        print("[LocalAPI] Retrying on ephemeral port…")
                        self.bind(port: 0, isRetry: true)
                    } else {
                        self.startFailure = "Port unavailable: \(error.localizedDescription)"
                    }
                case .cancelled:
                    self.isRunning = false
                    self.removePortFile()
                default:
                    break
                }
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }

        return listener
    }

    // MARK: - Connection handling

    private nonisolated static let maxHeaderBytes = 65536
    private nonisolated static let maxBodyBytes = 4 * 1024 * 1024
    private nonisolated static let headerTerminator = Data("\r\n\r\n".utf8)

    private nonisolated func handleConnection(_ connection: NWConnection) {
        connection.start(queue: Self.networkQueue)
        receiveHeaders(connection: connection, accumulated: Data())
    }

    /// Accumulates bytes until `\r\n\r\n` (end of HTTP headers) is seen, then
    /// reads any `Content-Length` body bytes for `POST` requests.
    private nonisolated func receiveHeaders(connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }

            if let error {
                self.sendResponse(
                    connection: connection,
                    status: 500,
                    body: ["error": "Connection failed: \(error.localizedDescription)"]
                )
                return
            }

            var buffer = accumulated
            if let data, !data.isEmpty {
                buffer.append(data)
            }

            if let range = buffer.range(of: Self.headerTerminator) {
                if range.lowerBound > Self.maxHeaderBytes {
                    self.sendResponse(connection: connection, status: 431, body: ["error": "Request headers too large"])
                    return
                }
                let headerData = buffer.subdata(in: 0..<range.lowerBound)
                guard let headerString = String(data: headerData, encoding: .utf8) else {
                    self.sendResponse(connection: connection, status: 400, body: ["error": "Invalid request"])
                    return
                }
                let parsed = Self.parseHTTPRequest(headerString)
                guard parsed.method == "GET" || parsed.method == "POST" else {
                    self.sendResponse(connection: connection, status: 405, body: ["error": "Method not allowed"])
                    return
                }

                // Authenticate BEFORE reading any request body so unauthenticated callers
                // cannot force the server to buffer megabytes of memory.
                if let authFailure = self.authorizationFailure(for: parsed) {
                    self.sendResponse(connection: connection, response: authFailure)
                    return
                }

                // GET requests (including public GET /status) carry no body — dispatch
                // immediately so unauthenticated callers cannot buffer memory.
                if parsed.method == "GET" {
                    self.dispatchRequest(parsedHeader: parsed, bodyData: Data(), connection: connection)
                    return
                }

                if parsed.method == "POST",
                   let transferEncoding = parsed.headers["transfer-encoding"]?.lowercased(),
                   transferEncoding.contains("chunked") {
                    self.sendResponse(connection: connection, status: 411, body: ["error": "Chunked transfer encoding is not supported. Send a Content-Length header."])
                    return
                }

                let initialBody = buffer.subdata(in: range.upperBound..<buffer.count)
                let contentLength = Self.parseContentLength(from: parsed.headers)

                if contentLength < 0 {
                    self.sendResponse(connection: connection, status: 400, body: ["error": "Invalid Content-Length header"])
                    return
                }
                if contentLength > Self.maxBodyBytes {
                    self.sendResponse(connection: connection, status: 413, body: ["error": "Request body too large"])
                    return
                }

                if contentLength > 0 && initialBody.count < contentLength {
                    if isComplete {
                        self.sendResponse(connection: connection, status: 400, body: ["error": "Incomplete request body"])
                        return
                    }
                    self.receiveBody(
                        connection: connection,
                        parsedHeader: parsed,
                        accumulatedBody: initialBody,
                        expectedLength: contentLength
                    )
                    return
                }

                let bodyData = contentLength > 0 ? Data(initialBody.prefix(contentLength)) : Data()
                self.dispatchRequest(parsedHeader: parsed, bodyData: bodyData, connection: connection)
                return
            }

            if buffer.count >= Self.maxHeaderBytes {
                self.sendResponse(connection: connection, status: 431, body: ["error": "Request headers too large"])
                return
            }

            if isComplete {
                self.sendResponse(connection: connection, status: 400, body: ["error": "Malformed request"])
                return
            }

            self.receiveHeaders(connection: connection, accumulated: buffer)
        }
    }

    private struct ParsedHTTPHeader: Sendable {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
    }

    private nonisolated func receiveBody(
        connection: NWConnection,
        parsedHeader: ParsedHTTPHeader,
        accumulatedBody: Data,
        expectedLength: Int
    ) {
        let remaining = expectedLength - accumulatedBody.count
        guard remaining > 0 else {
            dispatchRequest(
                parsedHeader: parsedHeader,
                bodyData: Data(accumulatedBody.prefix(expectedLength)),
                connection: connection
            )
            return
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: min(remaining, 65536)) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if let error {
                self.sendResponse(
                    connection: connection,
                    status: 500,
                    body: ["error": "Connection failed: \(error.localizedDescription)"]
                )
                return
            }

            var buffer = accumulatedBody
            if let data, !data.isEmpty {
                buffer.append(data)
            }

            if buffer.count >= expectedLength {
                self.dispatchRequest(
                    parsedHeader: parsedHeader,
                    bodyData: Data(buffer.prefix(expectedLength)),
                    connection: connection
                )
                return
            }

            if isComplete {
                self.sendResponse(connection: connection, status: 400, body: ["error": "Incomplete request body"])
                return
            }

            self.receiveBody(
                connection: connection,
                parsedHeader: parsedHeader,
                accumulatedBody: buffer,
                expectedLength: expectedLength
            )
        }
    }

    private nonisolated func dispatchRequest(parsedHeader: ParsedHTTPHeader, bodyData: Data, connection: NWConnection) {
        Task { [weak self] in
            guard let self else {
                connection.cancel()
                return
            }
            let response: RouteResponse
            if parsedHeader.method == "POST" {
                response = await self.routePost(path: parsedHeader.path, query: parsedHeader.query, bodyData: bodyData)
            } else {
                response = await self.route(path: parsedHeader.path, query: parsedHeader.query)
            }
            self.sendResponse(connection: connection, response: response)
        }
    }

    private nonisolated static func parseContentLength(from headers: [String: String]) -> Int {
        guard let raw = headers["content-length"] else { return 0 }
        guard let value = Int(raw), value >= 0 else { return -1 }
        return value
    }

    private nonisolated func authorizationFailure(for parsed: ParsedHTTPHeader) -> RouteResponse? {
        let cleanPath = parsed.path.hasPrefix("/v1/") ? String(parsed.path.dropFirst(3)) : parsed.path
        if parsed.method == "GET" && cleanPath == "/status" {
            return nil
        }
        guard let authToken else {
            return RouteResponse(status: 503, body: [
                "error": "Auth unavailable. Unable to persist the API token at \(Self.tokenFileDisplayPath())."
            ])
        }
        let provided = parsed.headers["authorization"] ?? ""
        let presented: String
        if provided.lowercased().hasPrefix("bearer ") {
            presented = String(provided.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespaces)
        } else {
            presented = provided.trimmingCharacters(in: .whitespaces)
        }
        if presented != authToken {
            return RouteResponse(status: 401, body: [
                "error": "Unauthorized. Pass the token from \(Self.tokenFileDisplayPath()) as 'Authorization: Bearer <token>'."
            ])
        }
        return nil
    }

    private nonisolated func routePost(
        path: String,
        query: [String: String],
        bodyData: Data
    ) async -> RouteResponse {
        let cleanPath = path.hasPrefix("/v1/") ? String(path.dropFirst(3)) : path

        if cleanPath == "/tools/call" {
            guard let bodyObject = Self.parseJSONArguments(from: bodyData) else {
                return RouteResponse(status: 400, body: ["error": "Invalid JSON body."])
            }
            let toolName = bodyObject["name"]?.stringValue ?? query["name"] ?? ""
            guard !toolName.isEmpty else {
                return RouteResponse(status: 400, body: ["error": "Missing required parameter: name"])
            }
            let toolArgs: [String: JSONValue]
            if let nested = bodyObject["arguments"]?.objectValue {
                toolArgs = nested
            } else {
                var flattened = bodyObject
                flattened.removeValue(forKey: "name")
                toolArgs = flattened
            }
            let result = await callWorkspaceTool(toolName, arguments: toolArgs)
            return toolRouteResponse(result)
        }

        if let meetingID = Self.extractMeetingRefinementId(from: cleanPath) {
            guard var args = Self.parseJSONArguments(from: bodyData) else {
                return RouteResponse(status: 400, body: ["error": "Invalid JSON body."])
            }
            args["id"] = .string(meetingID.uuidString)
            let result = await callWorkspaceTool("save_meeting_refinement", arguments: args)
            return toolRouteResponse(result)
        }

        return RouteResponse(status: 405, body: ["error": "POST is supported on /v1/tools/call and /v1/meetings/:id/refinement."])
    }

    // MARK: - Routing

    private struct RouteResponse {
        let status: Int
        let body: Any? // must be JSON-serializable when rawJSONData is nil
        let rawJSONData: Data?

        init(status: Int, body: Any) {
            self.status = status
            self.body = body
            self.rawJSONData = nil
        }

        init(status: Int, rawJSONData: Data) {
            self.status = status
            self.body = nil
            self.rawJSONData = rawJSONData
        }
    }

    private nonisolated func route(path: String, query: [String: String]) async -> RouteResponse {

        // Strip /v1 prefix if present
        let cleanPath: String
        if path.hasPrefix("/v1/") {
            cleanPath = String(path.dropFirst(3))
        } else {
            cleanPath = path
        }

        switch cleanPath {

        case "/tools":
            let tools = WorkspaceTools.allTools.map { tool in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "inputSchema": tool.inputSchema.apiValue
                ]
            }
            return RouteResponse(status: 200, body: ["tools": tools, "count": tools.count])

        case "/tools/call":
            guard let name = query["name"], !name.isEmpty else {
                return RouteResponse(status: 400, body: ["error": "Missing required parameter: name"])
            }
            if name == "save_meeting_refinement" {
                return RouteResponse(status: 405, body: ["error": "Use POST /v1/tools/call or POST /v1/meetings/:id/refinement for write tools."])
            }
            let result = await callWorkspaceTool(name, arguments: Self.toolArguments(from: query, dropping: ["name"]))
            return toolRouteResponse(result)

        case "/search":
            guard let q = query["q"], !q.isEmpty else {
                return RouteResponse(status: 400, body: ["error": "Missing required parameter: q"])
            }
            let result = await callWorkspaceTool("search", arguments: Self.toolArguments(from: query, aliases: ["q": "query"]))
            let results = result.payload.objectValue?["results"]?.apiArray ?? []
            return RouteResponse(status: result.isError ? 400 : 200, body: result.isError ? result.apiBody : ["results": results, "count": results.count])

        case "/recent":
            let result = await callWorkspaceTool("recent_activity", arguments: Self.toolArguments(from: query))
            let items = result.payload.objectValue?["items"]?.apiArray ?? []
            return RouteResponse(status: result.isError ? 400 : 200, body: result.isError ? result.apiBody : ["items": items, "count": items.count])

        case "/meetings":
            let result = await callWorkspaceTool("list_meetings", arguments: Self.toolArguments(from: query))
            let meetings = result.payload.objectValue?["meetings"]?.apiArray ?? []
            return RouteResponse(status: 200, body: ["meetings": meetings, "count": meetings.count])

        case "/dictations":
            let result = await callWorkspaceTool("list_dictations", arguments: Self.toolArguments(from: query))
            let dictations = result.payload.objectValue?["dictations"]?.apiArray ?? []
            return RouteResponse(status: 200, body: ["dictations": dictations, "count": dictations.count])

        case "/memos":
            let result = await callWorkspaceTool("list_memos", arguments: Self.toolArguments(from: query))
            let memos = result.payload.objectValue?["memos"]?.apiArray ?? []
            return RouteResponse(status: 200, body: ["memos": memos, "count": memos.count])

        case "/journal":
            let result = await callWorkspaceTool("get_journal", arguments: Self.toolArguments(from: query))
            if result.isError {
                return RouteResponse(status: 400, body: result.apiBody)
            }
            if let journal = result.payload.objectValue?["journal"], journal != .null {
                return RouteResponse(status: 200, body: journal.apiValue)
            }
            return RouteResponse(status: 404, body: ["error": "No journal entry for that date."])

        case "/ambient/timeline":
            let result = await callWorkspaceTool("ambient_timeline", arguments: Self.toolArguments(from: query))
            let items = result.payload.objectValue?["snapshots"]?.apiArray ?? []
            return RouteResponse(status: 200, body: ["items": items, "count": items.count])

        case "/ambient/usage":
            let result = await callWorkspaceTool("ambient_app_usage", arguments: Self.toolArguments(from: query))
            let apps = result.payload.objectValue?["usage"]?.apiArray ?? []
            return RouteResponse(status: 200, body: ["apps": apps, "count": apps.count])

        case "/ambient/search":
            guard let q = query["q"], !q.isEmpty else {
                return RouteResponse(status: 400, body: ["error": "Missing required parameter: q"])
            }
            let result = await callWorkspaceTool("ambient_search", arguments: Self.toolArguments(from: query, aliases: ["q": "query"]))
            let results = result.payload.objectValue?["results"]?.apiArray ?? []
            return RouteResponse(status: result.isError ? 400 : 200, body: result.isError ? result.apiBody : ["results": results, "count": results.count])

        case "/memory/person-brief":
            let result = await callWorkspaceTool(
                "get_person_brief",
                arguments: Self.toolArguments(from: query, aliases: ["q": "query"])
            )
            return toolRouteResponse(result)

        case "/memory/topic-context":
            let result = await callWorkspaceTool(
                "get_topic_context",
                arguments: Self.toolArguments(from: query, aliases: ["q": "query"])
            )
            return toolRouteResponse(result)

        case "/status":
            return RouteResponse(status: 200, body: [
                "server": "resonant",
                "version": "1.0.0",
                "auth": "Bearer token required on all endpoints except /status. Token lives at \(Self.tokenFileDisplayPath()).",
                "endpoints": [
                    "/search",
                    "/recent",
                    "/meetings",
                    "/dictations",
                    "/memos",
                    "/journal",
                    "/tools",
                    "/tools/call",
                    "POST /tools/call",
                    "POST /meetings/:id/refinement",
                    "/ambient/timeline",
                    "/ambient/usage",
                    "/ambient/search",
                    "/memory/person-brief",
                    "/memory/topic-context"
                ],
                "tools": "Canonical MCP-compatible tool surface. Call /tools for schemas, then /tools/call?name=search&query=...",
                "timeline_params": "All list endpoints accept: from, to (dates: YYYY-MM-DD, ISO8601, 'today', 'yesterday', '3d', '2w', '1m'), days (int), hours (recent only)"
            ])

        default:
            // Check for /meetings/:id, /dictations/:id, /memos/:id
            if let id = Self.extractId(from: cleanPath, prefix: "/meetings/") {
                let result = await callWorkspaceTool("get_meeting", arguments: ["id": .string(id.uuidString)])
                if let meeting = result.payload.objectValue?["meeting"], meeting != .null {
                    return RouteResponse(status: 200, body: meeting.apiValue)
                }
                return RouteResponse(status: 404, body: ["error": "Meeting not found"])
            }
            if let id = Self.extractId(from: cleanPath, prefix: "/dictations/") {
                let result = await callWorkspaceTool("get_dictation", arguments: ["id": .string(id.uuidString)])
                if let dictation = result.payload.objectValue?["dictation"], dictation != .null {
                    return RouteResponse(status: 200, body: dictation.apiValue)
                }
                return RouteResponse(status: 404, body: ["error": "Dictation not found"])
            }
            if let id = Self.extractId(from: cleanPath, prefix: "/memos/") {
                let result = await callWorkspaceTool("get_memo", arguments: ["id": .string(id.uuidString)])
                if let memo = result.payload.objectValue?["memo"], memo != .null {
                    return RouteResponse(status: 200, body: memo.apiValue)
                }
                return RouteResponse(status: 404, body: ["error": "Memo not found"])
            }

            return RouteResponse(status: 404, body: ["error": "Not found. Try /status for available endpoints."])
        }
    }

    private nonisolated func callWorkspaceTool(
        _ name: String,
        arguments: [String: JSONValue]
    ) async -> WorkspaceToolCallResult {
        await WorkspaceTools.handle(
            tool: name,
            arguments: arguments,
            dataStore: queryEngine.dataStore
        )
    }

    private nonisolated static let compactMemoryToolNames: Set<String> = [
        "get_person_brief",
        "get_topic_context",
        "memory_search",
        "list_commitments",
        "memory_status"
    ]

    private nonisolated func toolRouteResponse(_ result: WorkspaceToolCallResult) -> RouteResponse {
        let status = result.isError ? 400 : 200
        if Self.compactMemoryToolNames.contains(result.toolName) {
            // Encode with the exact same compact JSON serializer as MCPTools (no .prettyPrinted)
            // so embedded context packet bytes match `serialized_bytes` byte-for-byte.
            let envelope: JSONValue = .object([
                "tool": .string(result.toolName),
                "isError": .bool(result.isError),
                "payload": result.payload
            ])
            return RouteResponse(
                status: status,
                rawJSONData: MemoryContextPacketSerializer.encodeCompactJSON(envelope)
            )
        }
        return RouteResponse(status: status, body: result.apiBody)
    }

    private nonisolated static func toolArguments(
        from query: [String: String],
        aliases: [String: String] = [:],
        dropping droppedKeys: Set<String> = []
    ) -> [String: JSONValue] {
        var args: [String: JSONValue] = [:]
        for (rawKey, rawValue) in query where !droppedKeys.contains(rawKey) {
            let key = aliases[rawKey] ?? rawKey
            args[key] = queryValue(rawValue)
        }
        return args
    }

    private nonisolated static func queryValue(_ value: String) -> JSONValue {
        if let int = Int(value) {
            return .int(int)
        }
        if value == "true" {
            return .bool(true)
        }
        if value == "false" {
            return .bool(false)
        }
        return .string(value)
    }

    private nonisolated static func extractId(from path: String, prefix: String) -> UUID? {
        guard path.hasPrefix(prefix) else { return nil }
        let idString = String(path.dropFirst(prefix.count))
        return UUID(uuidString: idString)
    }

    nonisolated static func extractMeetingRefinementId(from path: String) -> UUID? {
        let cleanPath = path.hasPrefix("/v1/") ? String(path.dropFirst(3)) : path
        let prefix = "/meetings/"
        let suffix = "/refinement"
        guard cleanPath.hasPrefix(prefix), cleanPath.hasSuffix(suffix) else { return nil }
        let idStart = cleanPath.index(cleanPath.startIndex, offsetBy: prefix.count)
        let idEnd = cleanPath.index(cleanPath.endIndex, offsetBy: -suffix.count)
        guard idStart < idEnd else { return nil }
        return UUID(uuidString: String(cleanPath[idStart..<idEnd]))
    }

    nonisolated static func parseJSONArguments(from bodyData: Data) -> [String: JSONValue]? {
        guard !bodyData.isEmpty else { return [:] }
        return try? JSONDecoder().decode([String: JSONValue].self, from: bodyData)
    }

    // MARK: - HTTP helpers

    private nonisolated static func parseHTTPRequest(
        _ raw: String
    ) -> ParsedHTTPHeader {
        let lines = raw.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return ParsedHTTPHeader(method: "", path: "/", query: [:], headers: [:])
        }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else {
            return ParsedHTTPHeader(method: "", path: "/", query: [:], headers: [:])
        }

        let method = String(parts[0])
        let fullPath = String(parts[1])

        let pathAndQuery = fullPath.split(separator: "?", maxSplits: 1)
        let path = String(pathAndQuery[0])
        var queryParams: [String: String] = [:]

        if pathAndQuery.count > 1 {
            let queryString = String(pathAndQuery[1])
            for pair in queryString.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 {
                    let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                    let value = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                    queryParams[key] = value
                }
            }
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colonIdx]).lowercased()
            let value = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        return ParsedHTTPHeader(method: method, path: path, query: queryParams, headers: headers)
    }

    private nonisolated func sendResponse(connection: NWConnection, response: RouteResponse) {
        if let rawJSONData = response.rawJSONData {
            sendRawJSONResponse(connection: connection, status: response.status, jsonData: rawJSONData)
        } else {
            sendResponse(connection: connection, status: response.status, body: response.body ?? [:])
        }
    }

    private nonisolated func sendResponse(connection: NWConnection, status: Int, body: Any) {
        let jsonData: Data
        if let data = try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys]) {
            jsonData = data
        } else {
            jsonData = Data("{\"error\":\"Serialization failed\"}".utf8)
        }
        sendRawJSONResponse(connection: connection, status: status, jsonData: jsonData)
    }

    private nonisolated func sendRawJSONResponse(connection: NWConnection, status: Int, jsonData: Data) {
        let statusText: String
        switch status {
        case 200: statusText = "OK"
        case 400: statusText = "Bad Request"
        case 401: statusText = "Unauthorized"
        case 404: statusText = "Not Found"
        case 405: statusText = "Method Not Allowed"
        case 411: statusText = "Length Required"
        case 413: statusText = "Payload Too Large"
        case 431: statusText = "Request Header Fields Too Large"
        case 503: statusText = "Service Unavailable"
        case 500: statusText = "Internal Server Error"
        default:  statusText = "Error"
        }

        let header = [
            "HTTP/1.1 \(status) \(statusText)",
            "Content-Type: application/json",
            "Content-Length: \(jsonData.count)",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")

        var responseData = Data(header.utf8)
        responseData.append(jsonData)

        connection.send(content: responseData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Port file

    nonisolated static func defaultPortFileURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> URL {
        MCPOAuthStore.defaultDirectoryURL(
            homeDirectory: homeDirectory,
            infoDictionary: infoDictionary
        ).appendingPathComponent("api.port")
    }

    private nonisolated static var portFilePath: URL {
        defaultPortFileURL()
    }

    private func writePortFile() {
        let url = Self.portFilePath
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? "\(port)".write(to: url, atomically: true, encoding: .utf8)
    }

    private func removePortFile() {
        try? FileManager.default.removeItem(at: Self.portFilePath)
    }

    // MARK: - Auth token

    nonisolated static func tokenFileDisplayPath(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> String {
        AppEnvironment.isCommunityDistribution(infoDictionary: infoDictionary)
            ? "~/.resonant-community/api.token"
            : "~/.resonant/api.token"
    }

    nonisolated static func defaultTokenFileURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> URL {
        MCPOAuthStore.defaultDirectoryURL(
            homeDirectory: homeDirectory,
            infoDictionary: infoDictionary
        ).appendingPathComponent("api.token")
    }

    private nonisolated static var tokenFilePath: URL {
        defaultTokenFileURL()
    }

    private static func loadOrCreateToken() -> String? {
        let url = tokenFilePath
        let fm = FileManager.default
        if let data = try? Data(contentsOf: url),
           let existing = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !existing.isEmpty {
            enforceTokenFilePermissions(at: url)
            return existing
        }
        let token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        do {
            try fm.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if fm.fileExists(atPath: url.path) {
                try token.write(to: url, atomically: true, encoding: .utf8)
            } else {
                let data = Data(token.utf8)
                guard fm.createFile(
                    atPath: url.path,
                    contents: data,
                    attributes: [.posixPermissions: 0o600]
                ) else {
                    return nil
                }
            }
        } catch {
            print("[LocalAPI] Failed to persist auth token: \(error)")
            return nil
        }

        enforceTokenFilePermissions(at: url)
        return token
    }

    nonisolated static func enforceTokenFilePermissions(at url: URL) {
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            print("[LocalAPI] Failed to restrict auth token permissions: \(error)")
        }
    }
}

private extension WorkspaceToolCallResult {
    var apiBody: Any {
        [
            "tool": toolName,
            "isError": isError,
            "payload": payload.apiValue
        ]
    }
}

private extension JSONValue {
    var apiArray: [Any]? {
        if case .array(let values) = self {
            return values.map(\.apiValue)
        }
        return nil
    }

    var apiValue: Any {
        switch self {
        case .null:
            return NSNull()
        case .bool(let value):
            return value
        case .int(let value):
            return value
        case .double(let value):
            return value
        case .string(let value):
            return value
        case .array(let values):
            return values.map(\.apiValue)
        case .object(let object):
            return object.mapValues(\.apiValue)
        }
    }
}
