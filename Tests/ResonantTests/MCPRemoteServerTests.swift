import CryptoKit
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
            TailscaleStatusInfo(installed: true, running: true, dnsName: "mac-studio.tail1234.ts.net")
        )

        let snippets = RemoteMCPManager.buildRemoteSnippets(
            activeURL: "https://cool.trycloudflare.com/mcp",
            bearerToken: "rmcp_abc"
        )
        XCTAssertEqual(snippets.claude, "claude mcp add --transport http resonant https://cool.trycloudflare.com/mcp")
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
}
