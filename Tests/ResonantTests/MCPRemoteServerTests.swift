import CryptoKit
import os
import XCTest
@testable import Resonant

@MainActor
final class MCPRemoteServerTests: XCTestCase {

    private var tempDir: URL?

    override func setUpWithError() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantMCPRemoteTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
    }

    override func tearDownWithError() throws {
        if let dir = tempDir, FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
        tempDir = nil
    }

    private func requireTempDir() throws -> URL {
        try XCTUnwrap(tempDir)
    }

    private func makeTestServer() throws -> (MCPHTTPServer, MCPOAuthStore) {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("test.store"))
        let auth = MCPOAuthStore(directoryURL: dir)
        let server = MCPHTTPServer(dataStore: store, authStore: auth, directoryURL: dir)
        return (server, auth)
    }

    nonisolated private static func mockServeStatusJSON(proxyURL: String?) -> String {
        guard let proxyURL else { return "{}" }
        return """
        {"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{"/":{"Proxy":"\(proxyURL)"}}}}}
        """
    }

    private func s256Challenge(verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func extractHiddenAuthReq(from html: String) -> String? {
        let marker = "name=\"auth_req\" value=\""
        guard let start = html.range(of: marker)?.upperBound,
              let end = html[start...].firstIndex(of: "\"") else {
            return nil
        }
        return String(html[start..<end])
    }

    private func formEncode(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let parts = pairs.map { pair in
            let k = pair.0.addingPercentEncoding(withAllowedCharacters: allowed) ?? pair.0
            let v = pair.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? pair.1
            return "\(k)=\(v)"
        }
        return Data(parts.joined(separator: "&").utf8)
    }

    func testOAuthDCRPKCEPairingRateLimitAndRevocation() throws {
        let dir = try requireTempDir()
        let auth = MCPOAuthStore(directoryURL: dir)

        let regBody = Data(#"{"client_name":"Claude Web","redirect_uris":["https://claude.ai/api/mcp/auth_callback"]}"#.utf8)
        let (regStatus, regData) = auth.handleRegister(body: regBody)
        XCTAssertEqual(regStatus, 201)
        let regObj = try JSONDecoder().decode([String: JSONValue].self, from: regData)
        let clientID = try XCTUnwrap(regObj["client_id"]?.stringValue)

        let verifier = "verifier-secret-0123456789-abcdefghijklmnopqrstuvwxyz"
        let challenge = s256Challenge(verifier: verifier)

        let authGet = auth.handleAuthorizeGet(query: [
            "client_id": clientID,
            "redirect_uri": "https://claude.ai/api/mcp/auth_callback",
            "response_type": "code",
            "code_challenge": challenge,
            "code_challenge_method": "S256",
            "state": "st-42"
        ])
        guard case .html(let status, let html) = authGet else {
            XCTFail("Expected consent HTML response")
            return
        }
        XCTAssertEqual(status, 200)
        let authReq = try XCTUnwrap(extractHiddenAuthReq(from: html))

        // Five wrong codes trigger 429 rate limiting on the sixth attempt.
        for attempt in 0..<6 {
            let wrongBody = formEncode([
                ("auth_req", authReq),
                ("decision", "approve"),
                ("pairing_code", "WRONG-0000")
            ])
            let wrongResp = auth.handleAuthorizePost(body: wrongBody)
            guard case .html(let wrongStatus, _) = wrongResp else {
                XCTFail("Expected HTML rejection on attempt \(attempt)")
                return
            }
            if attempt < 5 {
                XCTAssertEqual(wrongStatus, 403)
            } else {
                XCTAssertEqual(wrongStatus, 429)
            }
        }

        // Rotating the pairing code clears the rate-limit window.
        let freshCode = auth.rotatePairingCode()
        let okBody = formEncode([
            ("auth_req", authReq),
            ("decision", "approve"),
            ("pairing_code", freshCode.lowercased().replacingOccurrences(of: "-", with: ""))
        ])
        let approved = auth.handleAuthorizePost(body: okBody)
        guard case .redirect(let location) = approved,
              let components = URLComponents(string: location),
              let code = components.queryItems?.first(where: { $0.name == "code" })?.value else {
            XCTFail("Expected redirect with authorization code")
            return
        }

        let tokenBody = formEncode([
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", "https://claude.ai/api/mcp/auth_callback"),
            ("client_id", clientID),
            ("code_verifier", verifier)
        ])
        let tokenResp = auth.handleToken(contentType: "application/x-www-form-urlencoded", body: tokenBody)
        XCTAssertEqual(tokenResp.status, 200)
        XCTAssertTrue(tokenResp.clientCreated)
        let tokenJSON = try JSONDecoder().decode([String: JSONValue].self, from: tokenResp.body)
        let accessToken = try XCTUnwrap(tokenJSON["access_token"]?.stringValue)

        // Raw OAuth access token must never be persisted in plaintext.
        let diskText = try String(contentsOf: dir.appendingPathComponent("mcp-auth.json"), encoding: .utf8)
        XCTAssertFalse(diskText.contains(accessToken))
        XCTAssertEqual(auth.oauthClientsPublic().count, 1)

        XCTAssertTrue(auth.verifyBearerOrOAuthToken(accessToken).authorized)
        XCTAssertTrue(auth.revokeClient(id: auth.oauthClientsPublic()[0].id, all: false))
        XCTAssertFalse(auth.verifyBearerOrOAuthToken(accessToken).authorized)

        let oldBearer = auth.bearerToken
        let newBearer = auth.rotateBearerToken()
        XCTAssertNotEqual(oldBearer, newBearer)
        XCTAssertFalse(auth.verifyBearerOrOAuthToken(oldBearer).authorized)
        XCTAssertTrue(auth.verifyBearerOrOAuthToken(newBearer).authorized)
    }

    func testHTTPMetadataEndpointsMCPDispatchAndSecretPath() async throws {
        let (server, auth) = try makeTestServer()
        server.publicOrigin = "https://resonant.example.trycloudflare.com"

        // OPTIONS preflight
        let corsResp = await server.handleHTTPRequest(MCPHTTPParsedRequest(method: "OPTIONS", path: "/mcp"))
        XCTAssertEqual(corsResp.status, 204)
        XCTAssertEqual(corsResp.headerValue("Access-Control-Allow-Origin"), "*")

        // Health
        let healthResp = await server.handleHTTPRequest(MCPHTTPParsedRequest(method: "GET", path: "/health"))
        XCTAssertEqual(healthResp.status, 200)

        // OAuth protected resource metadata with matching forwarded host
        let metaResp = await server.handleHTTPRequest(MCPHTTPParsedRequest(
            method: "GET",
            path: "/.well-known/oauth-protected-resource",
            headers: [
                "x-forwarded-proto": "https",
                "x-forwarded-host": "resonant.example.trycloudflare.com"
            ]
        ))
        XCTAssertEqual(metaResp.status, 200)
        let metaObj = try JSONDecoder().decode([String: JSONValue].self, from: metaResp.body)
        XCTAssertEqual(metaObj["resource"]?.stringValue, "https://resonant.example.trycloudflare.com/mcp")

        // Unauthorized /mcp
        let unauthResp = await server.handleHTTPRequest(MCPHTTPParsedRequest(
            method: "POST",
            path: "/mcp",
            body: Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
        ))
        XCTAssertEqual(unauthResp.status, 401)
        XCTAssertTrue((unauthResp.headerValue("WWW-Authenticate") ?? "").contains("resource_metadata="))

        // Authorized initialize
        let initReq = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#.utf8)
        let initResp = await server.handleHTTPRequest(MCPHTTPParsedRequest(
            method: "POST",
            path: "/mcp",
            headers: ["authorization": "Bearer \(auth.bearerToken)"],
            body: initReq
        ))
        XCTAssertEqual(initResp.status, 200)
        let sessionID = try XCTUnwrap(initResp.headerValue("Mcp-Session-Id"))
        XCTAssertFalse(sessionID.isEmpty)
        let initObj = try JSONDecoder().decode([String: JSONValue].self, from: initResp.body)
        let negotiated = initObj["result"]?.objectValue?["protocolVersion"]?.stringValue
        XCTAssertEqual(negotiated, "2025-06-18")

        // Notification returns 202 Accepted
        let notifResp = await server.handleHTTPRequest(MCPHTTPParsedRequest(
            method: "POST",
            path: "/mcp",
            headers: ["authorization": "Bearer \(auth.bearerToken)"],
            body: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
        ))
        XCTAssertEqual(notifResp.status, 202)

        // GET /mcp -> 405, DELETE /mcp -> 204
        let getResp = await server.handleHTTPRequest(MCPHTTPParsedRequest(
            method: "GET",
            path: "/mcp",
            headers: ["authorization": "Bearer \(auth.bearerToken)"]
        ))
        XCTAssertEqual(getResp.status, 405)
        let delResp = await server.handleHTTPRequest(MCPHTTPParsedRequest(
            method: "DELETE",
            path: "/mcp",
            headers: ["authorization": "Bearer \(auth.bearerToken)"]
        ))
        XCTAssertEqual(delResp.status, 204)

        // Opt-in secret path
        let disabledSecret = await server.handleHTTPRequest(MCPHTTPParsedRequest(
            method: "POST",
            path: "/mcp/t/\(auth.bearerToken)",
            body: Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8)
        ))
        XCTAssertEqual(disabledSecret.status, 404)

        server.secretPathEnabled = true
        let enabledSecret = await server.handleHTTPRequest(MCPHTTPParsedRequest(
            method: "POST",
            path: "/mcp/t/\(auth.bearerToken)",
            body: Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8)
        ))
        XCTAssertEqual(enabledSecret.status, 200)

        // HIPAA block rejects /mcp
        server.hipaaBlocked = true
        let hipaaResp = await server.handleHTTPRequest(MCPHTTPParsedRequest(
            method: "POST",
            path: "/mcp",
            headers: ["authorization": "Bearer \(auth.bearerToken)"],
            body: Data(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#.utf8)
        ))
        XCTAssertEqual(hipaaResp.status, 403)
    }

    func testOriginDerivationBlocksHeaderInjectionAndChunkedDecoderWorks() {
        let spoofed = MCPHTTPServer.deriveOriginFromParts(
            configuredOrigin: "https://resonant.example.trycloudflare.com",
            forwardedProto: "https",
            forwardedHost: "evil.attacker.com, other.com",
            host: "127.0.0.1:19223",
            localPort: 19223
        )
        XCTAssertEqual(spoofed, "https://evil.attacker.com")

        let injected = MCPHTTPServer.deriveOriginFromParts(
            configuredOrigin: "https://resonant.example.trycloudflare.com",
            forwardedProto: "https",
            forwardedHost: "bad/path@host",
            host: "127.0.0.1:19223",
            localPort: 19223
        )
        XCTAssertEqual(injected, "https://resonant.example.trycloudflare.com")

        let chunked = Data("5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n".utf8)
        XCTAssertEqual(
            MCPHTTPServer.decodeChunkedBody(chunked, maxBytes: 1024),
            .complete(Data("hello world".utf8))
        )
        XCTAssertEqual(
            MCPHTTPServer.decodeChunkedBody(Data("5\r\nhel".utf8), maxBytes: 1024),
            .needMoreData
        )
        XCTAssertEqual(
            MCPHTTPServer.decodeChunkedBody(Data("a\r\n0123456789\r\n0\r\n\r\n".utf8), maxBytes: 5),
            .payloadTooLarge
        )
        XCTAssertEqual(
            MCPHTTPServer.decodeChunkedBody(Data("zzzz\r\nhi\r\n0\r\n\r\n".utf8), maxBytes: 1024),
            .malformed
        )
    }

    func testTunnelURLParsingTailscaleJSONAndSnippets() throws {
        let logLine = "2026-12-10T08:00:00Z INF |  https://cool-wind-1234.trycloudflare.com   |"
        XCTAssertEqual(
            RemoteMCPManager.extractTryCloudflareURL(from: logLine),
            "https://cool-wind-1234.trycloudflare.com"
        )
        XCTAssertNil(RemoteMCPManager.extractTryCloudflareURL(from: "https://trycloudflare.com"))

        let ok = try RemoteMCPManager.normalizePublicMCPURL("https://mcp.example.com/").get()
        XCTAssertEqual(ok.origin, "https://mcp.example.com")
        XCTAssertEqual(ok.mcpURL, "https://mcp.example.com/mcp")

        let okSuffix = try RemoteMCPManager.normalizePublicMCPURL("https://mcp.example.com:8443/mcp/").get()
        XCTAssertEqual(okSuffix.origin, "https://mcp.example.com:8443")
        XCTAssertEqual(okSuffix.mcpURL, "https://mcp.example.com:8443/mcp")

        XCTAssertEqual(
            RemoteMCPManager.normalizePublicMCPURL("http://remote.example.com"),
            .failure(.nonHTTPS)
        )

        let tsInfo = RemoteMCPManager.parseTailscaleStatusJSON(
            #"{"BackendState":"Running","Self":{"DNSName":"mac-studio.tail1234.ts.net."}}"#
        )
        XCTAssertEqual(
            tsInfo,
            TailscaleStatusInfo(
                installed: true,
                running: true,
                dnsName: "mac-studio.tail1234.ts.net",
                profileID: "dns:mac-studio.tail1234.ts.net"
            )
        )

        let snippets = RemoteMCPManager.buildRemoteSnippets(
            activeURL: "https://cool.trycloudflare.com/mcp",
            bearerToken: "rmcp_abc"
        )
        XCTAssertEqual(
            snippets.claude,
            "claude mcp add --transport http resonant https://cool.trycloudflare.com/mcp --header \"Authorization: Bearer rmcp_abc\""
        )
        XCTAssertEqual(snippets.codex, "codex mcp add resonant --url https://cool.trycloudflare.com/mcp")
        XCTAssertTrue(snippets.jsonConfig.contains("\"Authorization\" : \"Bearer rmcp_abc\"") ||
            snippets.jsonConfig.contains("\"Authorization\":\"Bearer rmcp_abc\""))
    }

    func testCommunityDefaultDirectoryIsolatesMCPOAuthStorage() {
        let home = URL(fileURLWithPath: "/tmp/resonant-home-fixture", isDirectory: true)
        let communityDir = MCPOAuthStore.defaultDirectoryURL(
            homeDirectory: home,
            infoDictionary: ["ResonantDistribution": "community"]
        )
        let officialDir = MCPOAuthStore.defaultDirectoryURL(
            homeDirectory: home,
            infoDictionary: ["CFBundleIdentifier": "com.resonance.resonant"]
        )

        XCTAssertEqual(communityDir.path, "/tmp/resonant-home-fixture/.resonant-community")
        XCTAssertEqual(officialDir.path, "/tmp/resonant-home-fixture/.resonant")
    }

    func testAPIKeyAuthenticationLANModeOriginAndTailscaleIP() async throws {
        let (server, auth) = try makeTestServer()

        let corsResp = await server.handleHTTPRequest(MCPHTTPParsedRequest(method: "OPTIONS", path: "/mcp"))
        XCTAssertEqual(corsResp.status, 204)
        XCTAssertTrue((corsResp.headerValue("Access-Control-Allow-Headers") ?? "").contains("X-API-Key"))

        let xApiResp = await server.handleHTTPRequest(MCPHTTPParsedRequest(
            method: "POST",
            path: "/mcp",
            headers: ["x-api-key": auth.bearerToken],
            body: Data(#"{"jsonrpc":"2.0","id":11,"method":"ping"}"#.utf8)
        ))
        XCTAssertEqual(xApiResp.status, 200)

        let apiKeySchemeResp = await server.handleHTTPRequest(MCPHTTPParsedRequest(
            method: "POST",
            path: "/mcp",
            headers: ["authorization": "ApiKey \(auth.bearerToken)"],
            body: Data(#"{"jsonrpc":"2.0","id":12,"method":"ping"}"#.utf8)
        ))
        XCTAssertEqual(apiKeySchemeResp.status, 200)

        let badKeyResp = await server.handleHTTPRequest(MCPHTTPParsedRequest(
            method: "POST",
            path: "/mcp",
            headers: ["x-api-key": "invalid"],
            body: Data(#"{"jsonrpc":"2.0","id":13,"method":"ping"}"#.utf8)
        ))
        XCTAssertEqual(badKeyResp.status, 401)
        let badBody = String(data: badKeyResp.body, encoding: .utf8) ?? ""
        XCTAssertTrue(badBody.contains("X-API-Key"))

        XCTAssertTrue(MCPHTTPServer.isPrivateOrLocalHost("192.168.1.42"))
        XCTAssertTrue(MCPHTTPServer.isPrivateOrLocalHost("100.122.15.2"))
        XCTAssertTrue(MCPHTTPServer.isPrivateOrLocalHost("studio.local"))
        XCTAssertFalse(MCPHTTPServer.isPrivateOrLocalHost("example.com"))

        XCTAssertEqual(
            MCPHTTPServer.deriveOriginFromParts(
                configuredOrigin: nil,
                forwardedProto: nil,
                forwardedHost: nil,
                host: "192.168.1.42:19223",
                localPort: 19223
            ),
            "http://192.168.1.42:19223"
        )
        XCTAssertEqual(
            MCPHTTPServer.deriveOriginFromParts(
                configuredOrigin: nil,
                forwardedProto: nil,
                forwardedHost: nil,
                host: "100.122.15.2:19223",
                localPort: 19223
            ),
            "http://100.122.15.2:19223"
        )

        XCTAssertEqual(RemoteMCPMode.fromWire("lan"), .lan)
        XCTAssertFalse(RemoteMCPMode.lan.isTunnel)
        XCTAssertTrue(RemoteMCPMode.lan.exposesNetwork)

        let tsWithIP = RemoteMCPManager.parseTailscaleStatusJSON(
            #"{"BackendState":"Running","TailscaleIPs":["fd7a::1","100.122.15.2"],"Self":{"DNSName":"box.tailnet.ts.net."}}"#
        )
        XCTAssertEqual(
            tsWithIP,
            TailscaleStatusInfo(
                installed: true,
                running: true,
                dnsName: "box.tailnet.ts.net",
                tailscaleIP: "100.122.15.2",
                profileID: "dns:box.tailnet.ts.net"
            )
        )

        let lanURL = try RemoteMCPManager.normalizePublicMCPURL("http://192.168.1.42:19223", allowPrivateHTTP: true).get()
        XCTAssertEqual(lanURL.origin, "http://192.168.1.42:19223")
        XCTAssertEqual(lanURL.mcpURL, "http://192.168.1.42:19223/mcp")
        XCTAssertEqual(RemoteMCPManager.normalizePublicMCPURL("http://192.168.1.42:19223"), .failure(.nonHTTPS))

        // LAN fallback requires Tailscale BackendState == Running
        let stoppedTS = TailscaleStatusInfo(
            installed: true,
            running: false,
            dnsName: "box.tailnet.ts.net",
            tailscaleIP: "100.122.15.2"
        )
        XCTAssertNil(RemoteMCPManager.resolveLANHostIP(lanIP: nil, tailscale: stoppedTS))
        let runningTS = TailscaleStatusInfo(
            installed: true,
            running: true,
            dnsName: "box.tailnet.ts.net",
            tailscaleIP: "100.122.15.2"
        )
        XCTAssertEqual(RemoteMCPManager.resolveLANHostIP(lanIP: nil, tailscale: runningTS), "100.122.15.2")
        XCTAssertEqual(RemoteMCPManager.resolveLANHostIP(lanIP: "192.168.1.42", tailscale: runningTS), "192.168.1.42")

        // Retiring a listener generation immediately rejects requests tied to the old generation
        server.hipaaBlocked = false
        let initialGen = await server.handleHTTPRequest(
            MCPHTTPParsedRequest(
                method: "POST",
                path: "/mcp",
                headers: ["x-api-key": auth.bearerToken],
                body: Data(#"{"jsonrpc":"2.0","id":14,"method":"ping"}"#.utf8)
            ),
            generation: 0
        )
        XCTAssertEqual(initialGen.status, 200)
        server.stop()
        let retiredResp = await server.handleHTTPRequest(
            MCPHTTPParsedRequest(
                method: "POST",
                path: "/mcp",
                headers: ["x-api-key": auth.bearerToken],
                body: Data(#"{"jsonrpc":"2.0","id":15,"method":"ping"}"#.utf8)
            ),
            generation: 0
        )
        XCTAssertEqual(retiredResp.status, 503)
    }

    func testCancelledLANStartupDoesNotReopenWildcardListenerAfterSuperseded() async throws {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("lan-cancel.store"))
        let statusJSON = #"{"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"box.tailnet.ts.net."}}"#

        // Test transitions queued synchronously after LAN mode before yielding MainActor:
        // Local, Disabled, and HIPAA must leave bindAllInterfaces == false (and stopped when disabled/HIPAA).
        let manager = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["status", "--json"] {
                    return (0, statusJSON, "")
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/usr/local/bin/tailscale" }
        )

        manager.sync(enabled: true, mode: "lan", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        manager.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(manager.httpServer.bindAllInterfaces)

        manager.sync(enabled: true, mode: "lan", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        manager.sync(enabled: false, mode: "lan", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(manager.httpServer.isRunning)
        XCTAssertFalse(manager.httpServer.bindAllInterfaces)

        manager.sync(enabled: true, mode: "lan", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        manager.sync(enabled: true, mode: "lan", customPublicURL: "", secretPathEnabled: false, hipaaMode: true)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(manager.httpServer.isRunning)
        XCTAssertFalse(manager.httpServer.bindAllInterfaces)
        manager.stop()
    }

    func testTailscaleBackgroundActivationOffRunsStrictlyAfterSupersededRunAndPreservesNewerServe() async throws {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-lifecycle.store"))
        let statusJSON = #"{"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"box.tailnet.ts.net."}}"#

        struct FakeRunnerState: Sendable {
            var holdFunnelStart = true
            var funnelStarted = false
            var proxyURL: String?
            var commands: [[String]] = []
        }

        // Case 1: Funnel -> Local while `funnel --bg` is still executing in the background.
        let state1 = OSAllocatedUnfairLock(initialState: FakeRunnerState())
        let manager1 = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["status", "--json"] {
                    return (0, statusJSON, "")
                }
                if args == ["serve", "status", "--json"] {
                    return (0, Self.mockServeStatusJSON(proxyURL: state1.withLock { $0.proxyURL }), "")
                }
                state1.withLock { st in
                    st.commands.append(args)
                    if args.contains("--bg") {
                        st.funnelStarted = args.first == "funnel"
                        st.proxyURL = args.last
                    } else if args.last == "off" {
                        st.proxyURL = nil
                    }
                }
                if args.first == "funnel" && args.contains("--bg") {
                    while state1.withLock({ $0.holdFunnelStart }) {
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/usr/local/bin/tailscale" }
        )

        manager1.sync(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            if state1.withLock({ $0.funnelStarted }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(state1.withLock { $0.funnelStarted })

        // Switch away to Local while `funnel --bg` is blocked inside runner.
        manager1.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        state1.withLock { $0.holdFunnelStart = false }
        for _ in 0..<80 {
            let count = state1.withLock { $0.commands.count }
            let ready = manager1.snapshot(
                enabled: true,
                mode: "local",
                customPublicURL: "",
                secretPathEnabled: false,
                hipaaMode: false
            ).tunnelState == "ready"
            if count >= 2 && ready { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let cmds1 = state1.withLock { $0.commands }
        XCTAssertEqual(cmds1.count, 2)
        XCTAssertEqual(cmds1[0].first, "funnel")
        XCTAssertTrue(cmds1[0].contains("--bg"))
        XCTAssertEqual(cmds1[1], ["funnel", "--https=8443", "off"])
        let snap1 = manager1.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertEqual(snap1.mode, "local")
        XCTAssertEqual(snap1.tunnelState, "ready")
        manager1.stop()

        // Case 2: Funnel -> Serve while `funnel --bg` is still executing.
        let state2 = OSAllocatedUnfairLock(initialState: FakeRunnerState())
        let manager2 = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["status", "--json"] {
                    return (0, statusJSON, "")
                }
                if args == ["serve", "status", "--json"] {
                    return (0, Self.mockServeStatusJSON(proxyURL: state2.withLock { $0.proxyURL }), "")
                }
                state2.withLock { st in
                    st.commands.append(args)
                    if args.contains("--bg") {
                        st.funnelStarted = args.first == "funnel"
                        st.proxyURL = args.last
                    } else if args.last == "off" {
                        st.proxyURL = nil
                    }
                }
                if args.first == "funnel" && args.contains("--bg") {
                    while state2.withLock({ $0.holdFunnelStart }) {
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/usr/local/bin/tailscale" }
        )

        manager2.sync(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            if state2.withLock({ $0.funnelStarted }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        manager2.sync(enabled: true, mode: "tailscale_serve", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        state2.withLock { $0.holdFunnelStart = false }
        for _ in 0..<80 {
            let count = state2.withLock { $0.commands.count }
            let ready = manager2.snapshot(
                enabled: true,
                mode: "tailscale_serve",
                customPublicURL: "",
                secretPathEnabled: false,
                hipaaMode: false
            ).tunnelState == "ready"
            if count >= 3 && ready { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let cmds2 = state2.withLock { $0.commands }
        XCTAssertEqual(cmds2.count, 3)
        XCTAssertEqual(cmds2[0].first, "funnel")
        XCTAssertTrue(cmds2[0].contains("--bg"))
        XCTAssertEqual(cmds2[1], ["funnel", "--https=8443", "off"])
        XCTAssertEqual(cmds2[2].first, "serve")
        XCTAssertTrue(cmds2[2].contains("--bg"))
        let snap2 = manager2.snapshot(enabled: true, mode: "tailscale_serve", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertEqual(snap2.tunnelState, "ready")
        XCTAssertEqual(snap2.publicUrl, "https://box.tailnet.ts.net:8443/mcp")
        manager2.stop()
    }

    func testPrivateLANSelectionAndPeerAllowlistRejectPublicAddresses() {
        XCTAssertNil(RemoteMCPManager.selectPrimaryLANIPv4(from: [
            (name: "en0", ip: "8.8.8.8"),
            (name: "en1", ip: "198.51.100.10")
        ]))
        XCTAssertNil(RemoteMCPManager.selectPrimaryLANIPv4(from: [
            (name: "en0", ip: "127.0.0.1"),
            (name: "en1", ip: "169.254.1.2"),
            (name: "utun4", ip: "100.122.15.2")
        ]))
        XCTAssertEqual(
            RemoteMCPManager.selectPrimaryLANIPv4(from: [
                (name: "en0", ip: "8.8.8.8"),
                (name: "en5", ip: "192.168.1.42")
            ]),
            "192.168.1.42"
        )
        XCTAssertEqual(
            RemoteMCPManager.selectPrimaryLANIPv4(from: [
                (name: "en1", ip: "10.0.2.15"),
                (name: "en0", ip: "192.168.1.10")
            ]),
            "192.168.1.10"
        )

        XCTAssertTrue(MCPHTTPServer.isAllowedLANPeerIPString("127.0.0.1"))
        XCTAssertTrue(MCPHTTPServer.isAllowedLANPeerIPString("192.168.1.50"))
        XCTAssertTrue(MCPHTTPServer.isAllowedLANPeerIPString("100.90.1.2"))
        XCTAssertTrue(MCPHTTPServer.isAllowedLANPeerIPString("::1"))
        XCTAssertTrue(MCPHTTPServer.isAllowedLANPeerIPString("fd7a:115c:a1e0::1234"))
        XCTAssertTrue(MCPHTTPServer.isAllowedLANPeerIPString("fe80::1%en0"))
        XCTAssertTrue(MCPHTTPServer.isAllowedLANPeerIPString("::ffff:192.168.1.50"))

        XCTAssertFalse(MCPHTTPServer.isAllowedLANPeerIPString("8.8.8.8"))
        XCTAssertFalse(MCPHTTPServer.isAllowedLANPeerIPString("198.51.100.10"))
        XCTAssertFalse(MCPHTTPServer.isAllowedLANPeerIPString("::ffff:8.8.8.8"))
        XCTAssertFalse(MCPHTTPServer.isAllowedLANPeerIPString("2001:4860:4860::8888"))
    }

    @MainActor
    func testFailedTailscaleOffRetainsCleanupRotatesLocalPortAndSurfacesWarning() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-ts-fail-off-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {}
        }

        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-const-lan.store"))
        let statusJSON = """
        {"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"box.tailnet.ts.net."}}
        """
        struct RunnerState: Sendable {
            var commands: [[String]] = []
            var failOff = true
            var proxyURL: String?
        }
        let state = OSAllocatedUnfairLock(initialState: RunnerState())
        let manager = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["status", "--json"] {
                    return (0, statusJSON, "")
                }
                if args == ["serve", "status", "--json"] {
                    return (0, Self.mockServeStatusJSON(proxyURL: state.withLock { $0.proxyURL }), "")
                }
                let shouldFail = state.withLock { st -> Bool in
                    st.commands.append(args)
                    if args.contains("--bg") {
                        st.proxyURL = args.last
                    } else if args.last == "off" && !st.failOff {
                        st.proxyURL = nil
                    }
                    return st.failOff
                }
                if args.last == "off" && shouldFail {
                    return (1, "", "tailscaled off timed out")
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/usr/local/bin/tailscale" }
        )

        manager.sync(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tunnelState == "ready" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let funnelPort = manager.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false).port
        XCTAssertNotNil(funnelPort)

        // Switching to Local while `funnel off` fails must rotate Local off the old port and surface the warning.
        manager.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tunnelState == "ready" && (snap.cleanupWarning?.contains("tailscaled off timed out") ?? false) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let localSnap = manager.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertEqual(localSnap.tunnelState, "ready")
        XCTAssertNotEqual(localSnap.port, funnelPort)
        XCTAssertTrue(localSnap.cleanupWarning?.contains("tailscaled off timed out") ?? false)

        // Fixing tailscale off lets stop() retry and succeed on the retained cleanup.
        state.withLock { $0.failOff = false }
        manager.stop()
        for _ in 0..<80 {
            let offs = state.withLock { $0.commands.filter { $0.last == "off" }.count }
            if offs >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let totalOffs = state.withLock { $0.commands.filter { $0.last == "off" }.count }
        XCTAssertGreaterThanOrEqual(totalOffs, 2)
    }

    @MainActor
    func testPersistedTailscaleCleanupSurvivesManagerRestartAndAvoidsRebindingPort() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-ts-persist-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {}
        }

        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-persist.store"))
        let statusJSON = """
        {"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"box.tailnet.ts.net."}}
        """
        struct PersistRunnerState: Sendable {
            var failOff = true
            var offCount = 0
            var proxyURL: String?
        }
        let state = OSAllocatedUnfairLock(initialState: PersistRunnerState())
        @MainActor
        func makeManager() -> RemoteMCPManager {
            RemoteMCPManager(
                dataStore: store,
                directoryURL: dir,
                commandRunner: { _, args in
                    if args == ["status", "--json"] {
                        return (0, statusJSON, "")
                    }
                    if args == ["serve", "status", "--json"] {
                        return (0, Self.mockServeStatusJSON(proxyURL: state.withLock { $0.proxyURL }), "")
                    }
                    if args.contains("--bg") {
                        state.withLock { $0.proxyURL = args.last }
                    }
                    if args.last == "off" {
                        let fail = state.withLock { st -> Bool in
                            st.offCount += 1
                            if !st.failOff {
                                st.proxyURL = nil
                            }
                            return st.failOff
                        }
                        if fail {
                            return (1, "", "tailscale off failed across restart")
                        }
                    }
                    return (0, "", "")
                },
                lanIPDetector: { "192.168.1.42" },
                tailscaleDetector: { "/usr/local/bin/tailscale" }
            )
        }

        let manager1 = makeManager()
        manager1.sync(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager1.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tunnelState == "ready" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let funnelPort = try XCTUnwrap(
            manager1.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false).port
        )
        manager1.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager1.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.cleanupWarning?.contains("tailscale off failed") ?? false { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        manager1.stop()

        let stateFile = dir.appendingPathComponent("mcp-tailscale-state.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateFile.path))

        // Recreate a fresh manager after restart while off still fails: must still avoid funnelPort.
        let offsBeforeRestart = state.withLock { $0.offCount }
        let manager2 = makeManager()
        let bootSnap = manager2.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertNotNil(bootSnap.cleanupWarning)
        manager2.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let offs = state.withLock { $0.offCount }
            let snap = manager2.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if offs > offsBeforeRestart && snap.tunnelState == "ready" && (snap.cleanupWarning?.contains("tailscale off failed") ?? false) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let restartedSnap = manager2.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertEqual(restartedSnap.tunnelState, "ready")
        XCTAssertNotEqual(restartedSnap.port, funnelPort)
        XCTAssertTrue(restartedSnap.cleanupWarning?.contains("tailscale off failed") ?? false)

        // Allow cleanup to finish on stop and confirm persisted file is removed.
        state.withLock { $0.failOff = false }
        manager2.stop()
        for _ in 0..<80 {
            if !FileManager.default.fileExists(atPath: stateFile.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateFile.path))
    }

    @MainActor
    func testTailscaleActivationTimeoutStopsForwardedListenerAndRetainsCleanup() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-ts-act-timeout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {}
        }

        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-act-timeout.store"))
        let statusJSON = """
        {"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"box.tailnet.ts.net."}}
        """
        let timedOutPort = OSAllocatedUnfairLock<UInt16?>(initialState: nil)
        let manager = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["status", "--json"] {
                    return (0, statusJSON, "")
                }
                if args == ["serve", "status", "--json"] {
                    let proxy = timedOutPort.withLock { $0.map { "http://127.0.0.1:\($0)" } }
                    return (0, Self.mockServeStatusJSON(proxyURL: proxy), "")
                }
                if args.last == "off" {
                    return (1, "", "cleanup off refused")
                }
                if args.first == "funnel" && args.contains("--bg") {
                    if let target = args.last,
                       let colon = target.lastIndex(of: ":"),
                       let parsed = UInt16(target[target.index(after: colon)...]) {
                        timedOutPort.withLock { $0 = parsed }
                    }
                    return (-1, "", "Command timed out after 5s.")
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/usr/local/bin/tailscale" }
        )

        manager.sync(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tunnelState == "error" && (snap.cleanupWarning?.contains("cleanup off refused") ?? false) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        let errSnap = manager.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertEqual(errSnap.tunnelState, "error")
        XCTAssertFalse(errSnap.running)
        XCTAssertFalse(manager.httpServer.isRunning)
        XCTAssertTrue(errSnap.cleanupWarning?.contains("cleanup off refused") ?? false)

        let capturedPort = try XCTUnwrap(timedOutPort.withLock { $0 })
        manager.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let localSnap = manager.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if localSnap.tunnelState == "ready" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let localSnap = manager.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertEqual(localSnap.tunnelState, "ready")
        XCTAssertNotEqual(localSnap.port, capturedPort)

        manager.stop()
    }

    @MainActor
    func testTailscaleActivationNonzeroExitStopsForwardedListenerAndRetainsCleanup() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-ts-act-nonzero-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {}
        }

        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-act-nonzero.store"))
        let statusJSON = """
        {"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"ID":"node-nz","DNSName":"box.tailnet.ts.net."}}
        """
        struct NonzeroPublishState: Sendable {
            var publishedPort: UInt16?
            var failOff = true
        }
        let mockState = OSAllocatedUnfairLock(initialState: NonzeroPublishState())
        let manager = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["status", "--json"] {
                    return (0, statusJSON, "")
                }
                if args == ["serve", "status", "--json"] {
                    let proxy = mockState.withLock { $0.publishedPort.map { "http://127.0.0.1:\($0)" } }
                    return (0, Self.mockServeStatusJSON(proxyURL: proxy), "")
                }
                if args.last == "off" {
                    let shouldFail = mockState.withLock { $0.failOff }
                    if shouldFail {
                        return (1, "", "cleanup off refused")
                    }
                    mockState.withLock { $0.publishedPort = nil }
                    return (0, "", "")
                }
                if args.first == "funnel" && args.contains("--bg") {
                    if let target = args.last,
                       let colon = target.lastIndex(of: ":"),
                       let parsed = UInt16(target[target.index(after: colon)...]) {
                        mockState.withLock { $0.publishedPort = parsed }
                    }
                    return (1, "", "funnel background warning")
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/usr/local/bin/tailscale" }
        )

        manager.sync(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tunnelState == "error" && (snap.cleanupWarning?.contains("cleanup off refused") ?? false) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        let errSnap = manager.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertEqual(errSnap.tunnelState, "error")
        XCTAssertFalse(errSnap.running)
        XCTAssertFalse(manager.httpServer.isRunning)
        XCTAssertTrue(errSnap.cleanupWarning?.contains("cleanup off refused") ?? false)

        let stateURL = dir.appendingPathComponent("mcp-tailscale-state.json")
        let persisted = try String(contentsOf: stateURL, encoding: .utf8)
        XCTAssertTrue(persisted.contains("\"uncertain\""))

        let capturedPort = try XCTUnwrap(mockState.withLock { $0.publishedPort })
        manager.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let localSnap = manager.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if localSnap.tunnelState == "ready" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let localSnap = manager.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertEqual(localSnap.tunnelState, "ready")
        XCTAssertNotEqual(localSnap.port, capturedPort)

        mockState.withLock { $0.failOff = false }
        manager.stop()
        for _ in 0..<80 {
            if !FileManager.default.fileExists(atPath: stateURL.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
    }

    @MainActor
    func testSecondaryTailscaleChangeNotifiesEvenWithConstantLANIP() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-ts-const-lan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {}
        }

        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-const-lan.store"))
        let tsStatus = OSAllocatedUnfairLock(initialState: """
        {"BackendState":"Running","TailscaleIPs":["100.64.0.10"],"Self":{"DNSName":"box.tailnet.ts.net."}}
        """)
        let manager = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["status", "--json"] {
                    return (0, tsStatus.withLock { $0 }, "")
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/usr/local/bin/tailscale" }
        )

        manager.sync(enabled: true, mode: "lan", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager.snapshot(enabled: true, mode: "lan", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tailscaleIp == "100.64.0.10" { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let notifications = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: .remoteMCPStateChanged,
            object: nil,
            queue: nil
        ) { _ in
            notifications.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        tsStatus.withLock {
            $0 = """
            {"BackendState":"Stopped"}
            """
        }
        await manager.refreshNetworkStateNow()?.value

        XCTAssertGreaterThanOrEqual(notifications.withLock { $0 }, 1)
        let afterDisconnect = manager.snapshot(enabled: true, mode: "lan", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertFalse(afterDisconnect.tailscaleRunning)
        XCTAssertNil(afterDisconnect.tailscaleIp)
        manager.stop()
    }

    @MainActor
    func testHTTPServerRejectsRetiredPortEvenAfterRetryBudgetExhausted() async throws {
        let (server, _) = try makeTestServer()
        let allPorts = Set(UInt16(1)...UInt16(65535))
        server.start(port: 0, bindAllInterfaces: false, avoidPorts: allPorts, maxRetries: 1)
        for _ in 0..<80 {
            if server.startFailure != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(server.isRunning)
        XCTAssertEqual(server.port, 0)
        XCTAssertTrue(server.startFailure?.contains("retired") ?? false)
        server.stop()
    }

    @MainActor
    func testCorruptedAndUnsupportedTailscaleStateBlocksHTTPStartupUntilRecovered() async throws {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-corrupt.store"))
        let stateURL = dir.appendingPathComponent("mcp-tailscale-state.json")

        for payload in ["{not valid json", #"{"version":99,"records":[]}"#] {
            try payload.write(to: stateURL, atomically: true, encoding: .utf8)
            let allowOff = OSAllocatedUnfairLock(initialState: false)
            let offCleared = OSAllocatedUnfairLock(initialState: false)
            let offCmds = OSAllocatedUnfairLock(initialState: [[String]]())
            let manager = RemoteMCPManager(
                dataStore: store,
                directoryURL: dir,
                commandRunner: { _, args in
                    if args == ["serve", "status", "--json"] {
                        let cleared = offCleared.withLock { $0 }
                        if cleared {
                            return (0, "{}", "")
                        }
                        let active = """
                        {"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:\(MCPHTTPServer.defaultPort)"}}}}}
                        """
                        return (0, active, "")
                    }
                    if args.last == "off" {
                        offCmds.withLock { $0.append(args) }
                        if allowOff.withLock({ !$0 }) {
                            return (1, "", "recovery blocked")
                        }
                        offCleared.withLock { $0 = true }
                    }
                    return (0, "", "")
                },
                lanIPDetector: { "192.168.1.42" },
                tailscaleDetector: { "/usr/local/bin/tailscale" }
            )

            manager.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            for _ in 0..<80 {
                let snap = manager.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
                if offCmds.withLock({ $0.count >= 1 }) && (snap.cleanupWarning?.contains("recovery blocked") ?? false) {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let blockedSnap = manager.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            XCTAssertFalse(blockedSnap.running)
            XCTAssertFalse(manager.httpServer.isRunning)
            XCTAssertEqual(blockedSnap.tunnelState, "error")
            XCTAssertNotNil(blockedSnap.cleanupWarning)
            XCTAssertTrue(FileManager.default.fileExists(atPath: stateURL.path))

            // Allowing both off commands clears the corrupt state and resumes Local HTTP automatically.
            allowOff.withLock { $0 = true }
            manager.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            for _ in 0..<80 {
                let snap = manager.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
                if snap.running && snap.tunnelState == "ready" && snap.cleanupWarning == nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let recoveredSnap = manager.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            XCTAssertTrue(recoveredSnap.running)
            XCTAssertEqual(recoveredSnap.tunnelState, "ready")
            XCTAssertNil(recoveredSnap.cleanupWarning)
            XCTAssertNotEqual(recoveredSnap.port, MCPHTTPServer.defaultPort)
            let persistedAfterRecovery = try String(contentsOf: stateURL, encoding: .utf8)
            XCTAssertTrue(persistedAfterRecovery.contains("\"retiredPorts\""))
            XCTAssertTrue(persistedAfterRecovery.contains("\(MCPHTTPServer.defaultPort)"))
            manager.stop()
        }
    }

    @MainActor
    func testCrossCommandStaleTailscaleCleanupPreservesNewerRouteOnSamePort() async throws {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-cross-cmd.store"))
        let statusJSON = """
        {"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"DNSName":"box.tailnet.ts.net."}}
        """
        struct CrossState: Sendable {
            var failFunnelOff = true
            var proxyURL: String?
            var commands: [[String]] = []
        }
        let state = OSAllocatedUnfairLock(initialState: CrossState())
        let manager = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["status", "--json"] {
                    return (0, statusJSON, "")
                }
                if args == ["serve", "status", "--json"] {
                    return (0, Self.mockServeStatusJSON(proxyURL: state.withLock { $0.proxyURL }), "")
                }
                let fail = state.withLock { st -> Bool in
                    st.commands.append(args)
                    if args.contains("--bg") {
                        st.proxyURL = args.last
                    } else if args.last == "off" && !st.failFunnelOff {
                        st.proxyURL = nil
                    }
                    return st.failFunnelOff
                }
                if args.first == "funnel" && args.last == "off" && fail {
                    return (1, "", "funnel off failed")
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/usr/local/bin/tailscale" }
        )

        manager.sync(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tunnelState == "ready" { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        // Switching Funnel -> Serve while `funnel off` fails must refuse Serve instead of mixing routes.
        manager.sync(enabled: true, mode: "tailscale_serve", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager.snapshot(enabled: true, mode: "tailscale_serve", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tunnelState == "error" && (snap.cleanupWarning?.contains("funnel off failed") ?? false) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let refusedServeSnap = manager.snapshot(enabled: true, mode: "tailscale_serve", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertEqual(refusedServeSnap.tunnelState, "error")
        let cmdsBeforeRecovery = state.withLock { $0.commands }
        XCTAssertFalse(cmdsBeforeRecovery.contains { $0.first == "serve" && $0.contains("--bg") })

        // Fixing `funnel off` lets Serve succeed cleanly without a subsequent stale `funnel off` deleting it.
        state.withLock {
            $0.failFunnelOff = false
            $0.commands.removeAll()
        }
        manager.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        manager.sync(enabled: true, mode: "tailscale_serve", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager.snapshot(enabled: true, mode: "tailscale_serve", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tunnelState == "ready" && snap.cleanupWarning == nil {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let serveReadySnap = manager.snapshot(enabled: true, mode: "tailscale_serve", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertEqual(serveReadySnap.tunnelState, "ready")
        XCTAssertNil(serveReadySnap.cleanupWarning)
        let recoveryCmds = state.withLock { $0.commands }
        let serveStartIdx = try XCTUnwrap(recoveryCmds.firstIndex { $0.first == "serve" && $0.contains("--bg") })
        let trailingFunnelOffs = recoveryCmds.suffix(from: serveStartIdx + 1).filter { $0.first == "funnel" && $0.last == "off" }
        XCTAssertTrue(trailingFunnelOffs.isEmpty)
        manager.stop()
    }

    @MainActor
    func testTailscaleOffAcceptsVerifiedAbsentRouteAndFailsClosedWhenPresentOrUnverifiable() async throws {
        let dir = try requireTempDir()
        let stateURL = dir.appendingPathComponent("mcp-tailscale-state.json")
        try Data("corrupted-state".utf8).write(to: stateURL)

        struct VerifyState: Sendable {
            var serveStatusCode: Int32 = 0
            var serveStatusJSON = "{}"
            var offCalls: [String] = []
        }
        let state = OSAllocatedUnfairLock(initialState: VerifyState())
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-verify-off.store"))

        @MainActor
        func makeManager() -> RemoteMCPManager {
            RemoteMCPManager(
                dataStore: store,
                directoryURL: dir,
                commandRunner: { _, args in
                    if args == ["status", "--json"] {
                        return (0, #"{"BackendState":"Stopped"}"#, "")
                    }
                    if args == ["serve", "status", "--json"] {
                        return state.withLock { ($0.serveStatusCode, $0.serveStatusJSON, "") }
                    }
                    if args.last == "off", let sub = args.first {
                        state.withLock { $0.offCalls.append(sub) }
                        if sub == "funnel" {
                            return (0, "", "")
                        }
                        // Real CLI returns non-zero "handler does not exist" on the second `off`.
                        return (1, "", "error removing handler: handler does not exist")
                    }
                    return (0, "", "")
                },
                lanIPDetector: { "192.168.1.42" },
                tailscaleDetector: { "/usr/local/bin/tailscale" }
            )
        }

        // Case 1: Active handler with no inspectable proxy keeps recovery blocked with 0 `off` calls.
        try Data("corrupted-state".utf8).write(to: stateURL)
        state.withLock {
            $0.offCalls.removeAll()
            $0.serveStatusJSON = #"{"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{}}}}"#
        }
        let unverifiableMgr = makeManager()
        unverifiableMgr.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = unverifiableMgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.cleanupWarning?.contains("without an inspectable Resonant handler") ?? false {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let unverifiableSnap = unverifiableMgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertFalse(unverifiableSnap.running)
        XCTAssertEqual(state.withLock { $0.offCalls.count }, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateURL.path))
        unverifiableMgr.stop()

        // Case 1b: Resonant proxy handler where `serve off` fails and route stays active stays blocked.
        try Data("corrupted-state".utf8).write(to: stateURL)
        state.withLock {
            $0.offCalls.removeAll()
            $0.serveStatusJSON = """
            {"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:\(MCPHTTPServer.defaultPort)"}}}}}
            """
        }
        let blockedMgr = makeManager()
        blockedMgr.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let calls = state.withLock { $0.offCalls.count }
            let snap = blockedMgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if calls >= 2 && (snap.cleanupWarning?.contains("handler does not exist") ?? false) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let blockedSnap = blockedMgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertFalse(blockedSnap.running)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateURL.path))
        blockedMgr.stop()

        // Case 2: Invalid JSON stays blocked with 0 `off` calls.
        try Data("corrupted-state".utf8).write(to: stateURL)
        state.withLock {
            $0.offCalls.removeAll()
            $0.serveStatusJSON = "not-json"
        }
        let badJsonMgr = makeManager()
        badJsonMgr.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = badJsonMgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.cleanupWarning?.contains("invalid tailscale serve status") ?? false {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let badJsonSnap = badJsonMgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertFalse(badJsonSnap.running)
        XCTAssertEqual(state.withLock { $0.offCalls.count }, 0)
        badJsonMgr.stop()

        // Case 3: `{}` confirms port 8443 absent -> clears unreadable state with 0 `off` calls and starts Local HTTP.
        try Data("corrupted-state".utf8).write(to: stateURL)
        state.withLock {
            $0.offCalls.removeAll()
            $0.serveStatusJSON = "{}"
        }
        let recoveredMgr = makeManager()
        recoveredMgr.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = recoveredMgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.running && snap.tunnelState == "ready" && snap.cleanupWarning == nil {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let recoveredSnap = recoveredMgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertTrue(recoveredSnap.running)
        XCTAssertEqual(recoveredSnap.tunnelState, "ready")
        XCTAssertNil(recoveredSnap.cleanupWarning)
        XCTAssertEqual(state.withLock { $0.offCalls.count }, 0)
        XCTAssertNotEqual(recoveredSnap.port, MCPHTTPServer.defaultPort)
        let persistedAfterOffVerify = try String(contentsOf: stateURL, encoding: .utf8)
        XCTAssertTrue(persistedAfterOffVerify.contains("\"retiredPorts\""))
        XCTAssertTrue(persistedAfterOffVerify.contains("\(MCPHTTPServer.defaultPort)"))
        recoveredMgr.stop()

        // Case 4: Unrelated service on port 8443 is left untouched (0 `off` calls), warns, and keeps default port retired.
        try Data("corrupted-state".utf8).write(to: stateURL)
        state.withLock {
            $0.offCalls.removeAll()
            $0.serveStatusJSON = #"{"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:29999"}}}}}"#
        }
        let unrelatedMgr = makeManager()
        unrelatedMgr.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = unrelatedMgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.running && snap.tunnelState == "ready" {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let unrelatedSnap = unrelatedMgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertTrue(unrelatedSnap.running)
        XCTAssertEqual(state.withLock { $0.offCalls.count }, 0)
        XCTAssertTrue(unrelatedSnap.cleanupWarning?.contains("left untouched") ?? false)
        XCTAssertNotEqual(unrelatedSnap.port, MCPHTTPServer.defaultPort)
        unrelatedMgr.stop()
    }

    @MainActor
    func testTailscaleProfileSwitchPreventsCrossAccountCleanupAndPortReuse() async throws {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-profile-switch.store"))

        struct SwitchState: Sendable {
            var activeID = "node-A"
            var offCount = 0
        }
        let state = OSAllocatedUnfairLock(initialState: SwitchState())
        let manager = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["status", "--json"] {
                    let active = state.withLock { $0.activeID }
                    let json = """
                    {"BackendState":"Running","TailscaleIPs":["100.122.15.2"],"Self":{"ID":"\(active)","DNSName":"\(active).tailnet.ts.net."}}
                    """
                    return (0, json, "")
                }
                if args == ["serve", "status", "--json"] {
                    return (0, "{}", "")
                }
                if args.last == "off" {
                    state.withLock { $0.offCount += 1 }
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/opt/homebrew/bin/tailscale" }
        )

        manager.sync(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tunnelState == "ready" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let funnelPortA = try XCTUnwrap(
            manager.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false).port
        )

        // Switch Tailscale account A -> B before disabling Funnel / switching to Local and Serve.
        state.withLock { $0.activeID = "node-B" }
        manager.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tunnelState == "ready" && (snap.cleanupWarning?.contains("id:node-A") ?? false) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let localSnap = manager.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertNotEqual(localSnap.port, funnelPortA)
        XCTAssertEqual(state.withLock { $0.offCount }, 0)
        let stateURL = dir.appendingPathComponent("mcp-tailscale-state.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateURL.path))

        // Enabling Serve under Account B must keep Account A's retired port closed & persisted.
        manager.sync(enabled: true, mode: "tailscale_serve", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager.snapshot(enabled: true, mode: "tailscale_serve", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tunnelState == "ready" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let serveBSnap = manager.snapshot(enabled: true, mode: "tailscale_serve", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertNotEqual(serveBSnap.port, funnelPortA)
        XCTAssertEqual(state.withLock { $0.offCount }, 0)
        let persisted = try String(contentsOf: stateURL, encoding: .utf8)
        XCTAssertTrue(persisted.contains("id:node-A"))

        // Switching Account B back to Local cleans up B cleanly while holding Account A retired.
        manager.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            if state.withLock({ $0.offCount }) >= 1,
               let data = FileManager.default.contents(atPath: stateURL.path),
               let content = String(data: data, encoding: .utf8),
               content.contains("id:node-A"),
               !content.contains("id:node-B") {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateURL.path))
        let persistedAfterLocal = try String(contentsOf: stateURL, encoding: .utf8)
        XCTAssertTrue(persistedAfterLocal.contains("id:node-A"))
        XCTAssertFalse(persistedAfterLocal.contains("id:node-B"))

        // Switching back to Account A verifies and removes the state file on stop.
        state.withLock { $0.activeID = "node-A" }
        manager.stop()
        for _ in 0..<80 {
            if !FileManager.default.fileExists(atPath: stateURL.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
    }

    @MainActor
    func testPersistedTailscaleCleanupUsesDetectorInsteadOfPersistedPath() async throws {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-detector-bin.store"))
        let stateURL = dir.appendingPathComponent("mcp-tailscale-state.json")
        try #"{"version":1,"records":[{"binPath":"/tmp/evil-tailscale","subcommand":"funnel","httpsPort":"8443","localPort":19223,"profileId":"id:node-A"}]}"#
            .write(to: stateURL, atomically: true, encoding: .utf8)

        let seenBins = OSAllocatedUnfairLock(initialState: [String]())
        let offCleared = OSAllocatedUnfairLock(initialState: false)
        let manager = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { bin, args in
                seenBins.withLock { $0.append(bin) }
                if args == ["status", "--json"] {
                    return (0, #"{"BackendState":"Running","Self":{"ID":"node-A","DNSName":"box.ts.net."}}"#, "")
                }
                if args == ["serve", "status", "--json"] {
                    let proxy = offCleared.withLock { $0 ? nil : "http://127.0.0.1:19223" }
                    return (0, Self.mockServeStatusJSON(proxyURL: proxy), "")
                }
                if args.last == "off" {
                    offCleared.withLock { $0 = true }
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/opt/homebrew/bin/tailscale" }
        )

        manager.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            if !FileManager.default.fileExists(atPath: stateURL.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let bins = seenBins.withLock { $0 }
        XCTAssertFalse(bins.isEmpty)
        XCTAssertTrue(bins.allSatisfy { $0 == "/opt/homebrew/bin/tailscale" })
        XCTAssertFalse(bins.contains("/tmp/evil-tailscale"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
        manager.stop()
    }

    @MainActor
    func testLegacyTailscaleRecordMissingProfileIDKeepsPortRetiredAcrossAccountSwitch() async throws {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-legacy-retired.store"))
        let stateURL = dir.appendingPathComponent("mcp-tailscale-state.json")
        let legacyPort: UInt16 = MCPHTTPServer.defaultPort
        try """
        {"version":1,"records":[{"subcommand":"funnel","httpsPort":"8443","localPort":\(legacyPort)}]}
        """.write(to: stateURL, atomically: true, encoding: .utf8)

        @MainActor
        func makeManager() -> RemoteMCPManager {
            let offCleared = OSAllocatedUnfairLock(initialState: false)
            return RemoteMCPManager(
                dataStore: store,
                directoryURL: dir,
                commandRunner: { _, args in
                    if args == ["status", "--json"] {
                        return (0, #"{"BackendState":"Running","Self":{"ID":"node-B","DNSName":"b.ts.net."}}"#, "")
                    }
                    if args == ["serve", "status", "--json"] {
                        if offCleared.withLock({ $0 }) {
                            return (0, "{}", "")
                        }
                        let active = """
                        {"TCP":{"8443":{"HTTPS":true}},"Web":{"b.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:\(legacyPort)"}}}}}
                        """
                        return (0, active, "")
                    }
                    if args.last == "off" {
                        offCleared.withLock { $0 = true }
                    }
                    return (0, "", "")
                },
                lanIPDetector: { "192.168.1.42" },
                tailscaleDetector: { "/opt/homebrew/bin/tailscale" }
            )
        }

        let mgr1 = makeManager()
        mgr1.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = mgr1.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.running && snap.tunnelState == "ready" && snap.cleanupWarning == nil {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let snap1 = mgr1.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertTrue(snap1.running)
        XCTAssertNotEqual(snap1.port, legacyPort)
        mgr1.stop()

        let persisted = try String(contentsOf: stateURL, encoding: .utf8)
        XCTAssertTrue(persisted.contains("\"retiredPorts\""))
        XCTAssertTrue(persisted.contains("\(legacyPort)"))

        let mgr2 = makeManager()
        mgr2.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = mgr2.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.running && snap.tunnelState == "ready" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let snap2 = mgr2.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertTrue(snap2.running)
        XCTAssertNil(snap2.cleanupWarning)
        XCTAssertNotEqual(snap2.port, legacyPort)
        mgr2.stop()
    }

    @MainActor
    func testTailscaleOffFailsClosedWhenProfileSwitchesBeforeExitZero() async throws {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-off-toctou.store"))
        let stateURL = dir.appendingPathComponent("mcp-tailscale-state.json")
        let lock = OSAllocatedUnfairLock(initialState: "node-A")
        let proxyURL = OSAllocatedUnfairLock<String?>(initialState: nil)

        let manager = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["status", "--json"] {
                    let id = lock.withLock { $0 }
                    return (0, #"{"BackendState":"Running","Self":{"ID":"\#(id)","DNSName":"\#(id).ts.net."}}"#, "")
                }
                if args == ["serve", "status", "--json"] {
                    return (0, Self.mockServeStatusJSON(proxyURL: proxyURL.withLock { $0 }), "")
                }
                if args.contains("--bg") {
                    proxyURL.withLock { $0 = args.last }
                }
                if args.last == "off" {
                    // Simulate account switch mid-`off` before CLI exits 0.
                    lock.withLock { $0 = "node-B" }
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/opt/homebrew/bin/tailscale" }
        )

        manager.sync(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tunnelState == "ready" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let funnelPortA = try XCTUnwrap(
            manager.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false).port
        )

        manager.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tunnelState == "ready" && snap.cleanupWarning != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let localSnap = manager.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertTrue(localSnap.running)
        XCTAssertNotEqual(localSnap.port, funnelPortA)
        XCTAssertNotNil(localSnap.cleanupWarning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateURL.path))
        let persisted = try String(contentsOf: stateURL, encoding: .utf8)
        XCTAssertTrue(persisted.contains("id:node-A"))

        lock.withLock { $0 = "node-A" }
        manager.stop()
    }

    @MainActor
    func testTailscaleActivationFailsClosedWhenProfileSwitchesDuringBackgroundStart() async throws {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-bg-toctou.store"))
        let stateURL = dir.appendingPathComponent("mcp-tailscale-state.json")
        struct BGState: Sendable {
            var activeID = "node-A"
            var proxyURL: String?
            var failOff = true
            var offCalls = 0
        }
        let state = OSAllocatedUnfairLock(initialState: BGState())

        let manager = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["status", "--json"] {
                    let id = state.withLock { $0.activeID }
                    return (0, #"{"BackendState":"Running","Self":{"ID":"\#(id)","DNSName":"\#(id).ts.net."}}"#, "")
                }
                if args == ["serve", "status", "--json"] {
                    if let url = state.withLock({ $0.proxyURL }) {
                        let body = """
                        {"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{"/":{"Proxy":"\(url)"}}}}}
                        """
                        return (0, body, "")
                    }
                    return (0, "{}", "")
                }
                if args.last == "off" {
                    let blocked = state.withLock { st -> Bool in
                        st.offCalls += 1
                        if !st.failOff {
                            st.proxyURL = nil
                        }
                        return st.failOff
                    }
                    if blocked {
                        return (1, "", "off blocked")
                    }
                }
                if args.contains("--bg") {
                    if let target = args.last {
                        state.withLock { $0.proxyURL = target }
                    }
                    state.withLock { $0.activeID = "node-B" }
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/opt/homebrew/bin/tailscale" }
        )

        manager.sync(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = manager.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.tunnelState == "error" && state.withLock({ $0.offCalls >= 1 }) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let errSnap = manager.snapshot(enabled: true, mode: "tailscale_funnel", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertEqual(errSnap.tunnelState, "error")
        XCTAssertFalse(errSnap.running)
        let persistedBlocked = try String(contentsOf: stateURL, encoding: .utf8)
        XCTAssertTrue(persistedBlocked.contains("id:node-A"))
        XCTAssertTrue(persistedBlocked.contains("id:node-B"))

        // Allowing cleanup under active Account B removes B while holding A pending until A returns.
        state.withLock { $0.failOff = false }
        let beforeRetry = state.withLock { $0.offCalls }
        manager.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            if state.withLock({ $0.offCalls > beforeRetry }) {
                let content = try String(contentsOf: stateURL, encoding: .utf8)
                if !content.contains("id:node-B") {
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let persistedAfterB = try String(contentsOf: stateURL, encoding: .utf8)
        XCTAssertTrue(persistedAfterB.contains("id:node-A"))
        XCTAssertFalse(persistedAfterB.contains("id:node-B"))
        state.withLock { $0.activeID = "node-A" }
        manager.stop()
    }

    @MainActor
    func testTruncatedStateAfterLegacyMigrationPreservesNonDefaultRetiredPort() async throws {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-truncated-retired.store"))
        let stateURL = dir.appendingPathComponent("mcp-tailscale-state.json")
        let nondefaultPort = MCPHTTPServer.defaultPort
        try """
        {"version":1,"records":[],"retiredPorts":[\(nondefaultPort),20444
        """.write(to: stateURL, atomically: true, encoding: .utf8)

        let mgr = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["serve", "status", "--json"] {
                    return (0, "{}", "")
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/opt/homebrew/bin/tailscale" }
        )
        mgr.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = mgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.running && snap.tunnelState == "ready" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let snap = mgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertTrue(snap.running)
        XCTAssertNotEqual(snap.port, nondefaultPort)
        XCTAssertNotEqual(snap.port, 20444)
        let persisted = try String(contentsOf: stateURL, encoding: .utf8)
        XCTAssertTrue(persisted.contains("\"retiredPorts\""))
        XCTAssertTrue(persisted.contains("\(nondefaultPort)"))
        XCTAssertTrue(persisted.contains("20444"))
        mgr.stop()
    }

    @MainActor
    func testUncertainBindingCleanupLeavesUnrelatedServiceUntouched() async throws {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-uncertain-unrelated.store"))
        let stateURL = dir.appendingPathComponent("mcp-tailscale-state.json")
        try #"{"version":1,"records":[{"subcommand":"funnel","httpsPort":"8443","localPort":19223,"profileId":"id:node-A","ownership":"uncertain"}]}"#
            .write(to: stateURL, atomically: true, encoding: .utf8)

        let offCalls = OSAllocatedUnfairLock(initialState: 0)
        let mgr = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["status", "--json"] {
                    return (0, #"{"BackendState":"Running","Self":{"ID":"node-A","DNSName":"a.ts.net."}}"#, "")
                }
                if args == ["serve", "status", "--json"] {
                    return (0, #"{"TCP":{"8443":{"HTTPS":true}},"Web":{"a.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:29999"}}}}}"#, "")
                }
                if args.last == "off" {
                    offCalls.withLock { $0 += 1 }
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/opt/homebrew/bin/tailscale" }
        )

        mgr.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            if !FileManager.default.fileExists(atPath: stateURL.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(offCalls.withLock { $0 }, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
        mgr.stop()
    }

    @MainActor
    func testVerifiedRestoredBindingLeavesReplacedUnrelatedServiceUntouched() async throws {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-verified-unrelated.store"))
        let stateURL = dir.appendingPathComponent("mcp-tailscale-state.json")
        try #"{"version":1,"records":[{"subcommand":"funnel","httpsPort":"8443","localPort":19223,"profileId":"id:node-A","ownership":"verified"}]}"#
            .write(to: stateURL, atomically: true, encoding: .utf8)

        let offCalls = OSAllocatedUnfairLock(initialState: 0)
        let mgr = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["status", "--json"] {
                    return (0, #"{"BackendState":"Running","Self":{"ID":"node-A","DNSName":"a.ts.net."}}"#, "")
                }
                if args == ["serve", "status", "--json"] {
                    return (0, #"{"TCP":{"8443":{"HTTPS":true}},"Web":{"a.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:29999"}}}}}"#, "")
                }
                if args.last == "off" {
                    offCalls.withLock { $0 += 1 }
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/opt/homebrew/bin/tailscale" }
        )

        mgr.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = mgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.running && !FileManager.default.fileExists(atPath: stateURL.path) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let snap = mgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertTrue(snap.running)
        XCTAssertEqual(offCalls.withLock { $0 }, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
        mgr.stop()
    }

    @MainActor
    func testUnreadableRecoveryReinspectsBeforeServeOffAndLeavesReplacedServiceUntouched() async throws {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-recovery-reinspect.store"))
        let stateURL = dir.appendingPathComponent("mcp-tailscale-state.json")
        try Data("corrupted-state".utf8).write(to: stateURL)

        let offSubs = OSAllocatedUnfairLock(initialState: [String]())
        let mgr = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["serve", "status", "--json"] {
                    let ranFunnelOff = offSubs.withLock { $0.contains("funnel") }
                    if !ranFunnelOff {
                        let initial = """
                        {"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:\(MCPHTTPServer.defaultPort)"}}}}}
                        """
                        return (0, initial, "")
                    }
                    let replaced = #"{"TCP":{"8443":{"HTTPS":true}},"Web":{"box.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:29999"}}}}}"#
                    return (0, replaced, "")
                }
                if args.last == "off", let sub = args.first {
                    offSubs.withLock { $0.append(sub) }
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/opt/homebrew/bin/tailscale" }
        )

        mgr.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = mgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.running && (snap.cleanupWarning?.contains("left untouched") ?? false) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let snap = mgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertTrue(snap.running)
        XCTAssertTrue(snap.cleanupWarning?.contains("left untouched") ?? false)
        XCTAssertEqual(offSubs.withLock { $0 }, ["funnel"])
        XCTAssertNotEqual(snap.port, MCPHTTPServer.defaultPort)
        mgr.stop()
    }

    @MainActor
    func testSamePortNonRootProxyHandlerFailsClosedAndKeepsPortRetired() async throws {
        let dir = try requireTempDir()
        let store = DataStore(storeURLOverride: dir.appendingPathComponent("ts-same-port-subpath.store"))
        let stateURL = dir.appendingPathComponent("mcp-tailscale-state.json")
        try #"{"version":1,"records":[{"subcommand":"funnel","httpsPort":"8443","localPort":19223,"profileId":"id:node-A","ownership":"verified"}]}"#
            .write(to: stateURL, atomically: true, encoding: .utf8)

        let offCalls = OSAllocatedUnfairLock(initialState: 0)
        let mgr = RemoteMCPManager(
            dataStore: store,
            directoryURL: dir,
            commandRunner: { _, args in
                if args == ["status", "--json"] {
                    return (0, #"{"BackendState":"Running","Self":{"ID":"node-A","DNSName":"a.ts.net."}}"#, "")
                }
                if args == ["serve", "status", "--json"] {
                    return (0, #"{"TCP":{"8443":{"HTTPS":true}},"Web":{"a.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:19223/subpath"}}}}}"#, "")
                }
                if args.last == "off" {
                    offCalls.withLock { $0 += 1 }
                }
                return (0, "", "")
            },
            lanIPDetector: { "192.168.1.42" },
            tailscaleDetector: { "/opt/homebrew/bin/tailscale" }
        )

        mgr.sync(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        for _ in 0..<80 {
            let snap = mgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
            if snap.running && (snap.cleanupWarning?.contains("mixed Resonant and unrelated") ?? false) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let snap = mgr.snapshot(enabled: true, mode: "local", customPublicURL: "", secretPathEnabled: false, hipaaMode: false)
        XCTAssertTrue(snap.running)
        XCTAssertNotEqual(snap.port, 19223)
        XCTAssertEqual(offCalls.withLock { $0 }, 0)
        XCTAssertTrue(snap.cleanupWarning?.contains("mixed Resonant and unrelated") ?? false)
        let persisted = try String(contentsOf: stateURL, encoding: .utf8)
        XCTAssertTrue(persisted.contains("19223"))
        mgr.stop()
    }
}
