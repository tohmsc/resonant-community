import XCTest
@testable import Resonant

final class CommandWebhookTests: XCTestCase {
    func testValidateURLAllowsHTTPSAndLoopbackOnly() {
        let https = CommandWebhookDestination.validateURL("https://api2.cursor.sh/automations/webhook/123")
        XCTAssertNotNil(https)
        XCTAssertEqual(https?.host, "api2.cursor.sh")
        XCTAssertEqual(https?.isLocalhost, false)

        let loopbackIP = CommandWebhookDestination.validateURL("http://127.0.0.1:18789/hooks/agent")
        XCTAssertNotNil(loopbackIP)
        XCTAssertEqual(loopbackIP?.host, "127.0.0.1:18789")
        XCTAssertEqual(loopbackIP?.isLocalhost, true)

        let loopbackName = CommandWebhookDestination.validateURL("http://localhost:3000/hook")
        XCTAssertNotNil(loopbackName)
        XCTAssertEqual(loopbackName?.isLocalhost, true)

        XCTAssertNotNil(CommandWebhookDestination.validateURL("http://[::1]:4000/hook"))
        XCTAssertNil(CommandWebhookDestination.validateURL("http://example.com/hook"))
        XCTAssertNil(CommandWebhookDestination.validateURL("ftp://example.com/hook"))
        XCTAssertNil(CommandWebhookDestination.validateURL(""))
    }

    func testValidatesWebhookIDsWithoutColonsAndRejectsLocalNames() {
        XCTAssertTrue(CommandWebhookDestination.isValidID(CommandWebhookDestination.makeID()))
        XCTAssertFalse(CommandWebhookDestination.isValidID("claude-code"))
        XCTAssertFalse(CommandWebhookDestination.isValidID("webhook-"))
        XCTAssertFalse(CommandWebhookDestination.isValidID("webhook:bad"))
        XCTAssertFalse(CommandWebhookDestination.isValidID("../escape"))
        XCTAssertFalse(CommandWebhookDestination.isValidID(""))
    }

    func testEndpointOriginNormalizesSchemeHostAndDefaultPort() {
        XCTAssertEqual(
            CommandWebhookDestination.endpointOrigin(of: "https://API2.Cursor.sh/automations/webhook/a"),
            "https://api2.cursor.sh:443"
        )
        XCTAssertEqual(
            CommandWebhookDestination.endpointOrigin(of: "https://api2.cursor.sh:443/other"),
            "https://api2.cursor.sh:443"
        )
        XCTAssertNotEqual(
            CommandWebhookDestination.endpointOrigin(of: "https://api2.cursor.sh/hook"),
            CommandWebhookDestination.endpointOrigin(of: "https://evil.example.com/hook")
        )
        XCTAssertEqual(
            CommandWebhookDestination.endpointOrigin(of: "http://[::1]:4000/hook"),
            "http://[::1]:4000"
        )
    }

    func testSpokenPrefixMatcherMatchesLongestEnabledBoundaryAndStrips() {
        let hooks = [
            CommandWebhookDestination(
                id: "webhook-fig",
                name: "Fig",
                url: "https://api2.cursor.sh/hook",
                triggerPrefix: "fig",
                enabled: true
            ),
            CommandWebhookDestination(
                id: "webhook-fig-pro",
                name: "Fig Studio",
                url: "https://api2.cursor.sh/hook2",
                triggerPrefix: "fig studio",
                enabled: true
            ),
            CommandWebhookDestination(
                id: "webhook-off",
                name: "Off",
                url: "https://api2.cursor.sh/hook3",
                triggerPrefix: "off",
                enabled: false
            ),
        ]

        let hit1 = CommandSpokenPrefixMatcher.match(prompt: "Fig, check my calendar", webhooks: hooks)
        XCTAssertEqual(hit1?.destination.id, "webhook-fig")
        XCTAssertEqual(hit1?.strippedPrompt, "check my calendar")

        let hit2 = CommandSpokenPrefixMatcher.match(prompt: "Fig. Check my email", webhooks: hooks)
        XCTAssertEqual(hit2?.destination.id, "webhook-fig")
        XCTAssertEqual(hit2?.strippedPrompt, "Check my email")

        let hit3 = CommandSpokenPrefixMatcher.match(prompt: "Fig studio: summarize", webhooks: hooks)
        XCTAssertEqual(hit3?.destination.id, "webhook-fig-pro")
        XCTAssertEqual(hit3?.strippedPrompt, "summarize")

        XCTAssertNil(CommandSpokenPrefixMatcher.match(prompt: "Figma design", webhooks: hooks))
        XCTAssertNil(CommandSpokenPrefixMatcher.match(prompt: "fig.js refactor", webhooks: hooks))
        XCTAssertNil(CommandSpokenPrefixMatcher.match(prompt: "Off, do work", webhooks: hooks))
        XCTAssertNil(CommandSpokenPrefixMatcher.match(prompt: "Fig,", webhooks: hooks))
    }

    func testBuildBodyFormatsAndOptionalContext() throws {
        let context = CommandExecutionContext(
            folderPath: "/Users/example/Code/resonant",
            appName: "Cursor",
            bundleId: "com.todesktop.230313mzl4w4u92",
            windowTitle: "AppState.swift",
            selectedText: "let x = 1"
        )

        let textData = try CommandWebhookSender.buildBody(
            prompt: "hello",
            deliveryId: "del-1",
            timestampISO: "2026-12-03T12:00:00Z",
            format: .text,
            includeContext: false,
            context: context,
            destinationName: "Fig"
        )
        let textObj = try XCTUnwrap(JSONSerialization.jsonObject(with: textData) as? [String: Any])
        XCTAssertEqual(textObj["text"] as? String, "hello")
        XCTAssertNil(textObj["context"])

        let msgData = try CommandWebhookSender.buildBody(
            prompt: "deploy",
            deliveryId: "del-2",
            timestampISO: "2026-12-03T12:00:00Z",
            format: .message,
            includeContext: true,
            context: context,
            destinationName: "OpenClaw"
        )
        let msgObj = try XCTUnwrap(JSONSerialization.jsonObject(with: msgData) as? [String: Any])
        XCTAssertEqual(msgObj["message"] as? String, "deploy")
        let ctxObj = try XCTUnwrap(msgObj["context"] as? [String: String])
        XCTAssertEqual(ctxObj["folder"], "/Users/example/Code/resonant")
        XCTAssertEqual(ctxObj["appName"], "Cursor")

        let envData = try CommandWebhookSender.buildBody(
            prompt: "ping",
            deliveryId: "del-3",
            timestampISO: "2026-12-03T12:00:00Z",
            format: .envelope,
            includeContext: false,
            context: nil,
            destinationName: "Custom"
        )
        let envObj = try XCTUnwrap(JSONSerialization.jsonObject(with: envData) as? [String: Any])
        XCTAssertEqual(envObj["event"] as? String, "command.triggered")
        XCTAssertEqual(envObj["deliveryId"] as? String, "del-3")
        XCTAssertEqual(envObj["source"] as? String, "resonant")
        XCTAssertEqual(envObj["target"] as? String, "Custom")
        XCTAssertEqual(envObj["text"] as? String, "ping")
    }

    func testValidateHeadersAndAuthRejectsCRLFAndConflicts() throws {
        let dest = CommandWebhookDestination(name: "Fig", url: "https://example.com/hook", authMode: .bearer)

        if case .success = CommandWebhookSender.validateHeadersAndAuth(
            destination: dest,
            secret: "tok\r\nX-Injected: evil",
            extraHeaders: [:]
        ) {
            XCTFail("Expected CRLF in secret to fail validation")
        }

        if case .success = CommandWebhookSender.validateHeadersAndAuth(
            destination: dest,
            secret: "valid-secret",
            extraHeaders: ["X-Thread": "one\r\ntwo"]
        ) {
            XCTFail("Expected CRLF grapheme cluster in extra header to fail validation")
        }

        if case .success = CommandWebhookSender.validateHeadersAndAuth(
            destination: dest,
            secret: "valid-secret",
            extraHeaders: ["Authorization": "Bearer override"]
        ) {
            XCTFail("Expected conflicting Authorization extra header to fail validation")
        }

        let badCustomHdr = CommandWebhookDestination(
            name: "Hdr",
            url: "https://example.com/hook",
            authMode: .header,
            authHeaderName: "Bad Header:Name"
        )
        if case .success = CommandWebhookSender.validateHeadersAndAuth(
            destination: badCustomHdr,
            secret: "key-1",
            extraHeaders: [:]
        ) {
            XCTFail("Expected invalid auth header token to fail validation")
        }

        let body = Data("{\"text\":\"hi\"}".utf8)

        var bearerReq = URLRequest(url: URL(string: "https://example.com/hook")!)
        let bearerDest = CommandWebhookDestination(name: "Fig", url: "https://example.com/hook", authMode: .bearer)
        XCTAssertTrue(CommandWebhookSender.applyAuth(to: &bearerReq, body: body, unixTimestamp: "1700000000", destination: bearerDest, secret: "tok-123"))
        XCTAssertEqual(bearerReq.value(forHTTPHeaderField: "Authorization"), "Bearer tok-123")

        var hdrReq = URLRequest(url: URL(string: "https://example.com/hook")!)
        let hdrDest = CommandWebhookDestination(name: "Custom", url: "https://example.com/hook", authMode: .header, authHeaderName: "X-Custom-Auth")
        XCTAssertTrue(CommandWebhookSender.applyAuth(to: &hdrReq, body: body, unixTimestamp: "1700000000", destination: hdrDest, secret: "key-abc"))
        XCTAssertEqual(hdrReq.value(forHTTPHeaderField: "X-Custom-Auth"), "key-abc")

        var hmacReq = URLRequest(url: URL(string: "https://example.com/hook")!)
        let hmacDest = CommandWebhookDestination(name: "HMAC", url: "https://example.com/hook", authMode: .hmac, authHeaderName: "X-Sig", signaturePrefix: "sha256=")
        XCTAssertTrue(CommandWebhookSender.applyAuth(to: &hmacReq, body: body, unixTimestamp: "1700000000", destination: hmacDest, secret: "hmac-sec"))
        XCTAssertEqual(hmacReq.value(forHTTPHeaderField: "X-Resonant-Timestamp"), "1700000000")
        let expectedSig = "sha256=" + MeetingWebhookSender.signature(for: body, timestamp: "1700000000", secret: "hmac-sec")
        XCTAssertEqual(hmacReq.value(forHTTPHeaderField: "X-Sig"), expectedSig)
    }

    func testStreamParserHandlesSSEFramesNDJSONAsyncAckAndRedactsSecrets() {
        var parser = CommandWebhookStreamParser()
        let chunk1 = Data("event: step\ndata: {\"note\":\"Searching inbox...\"}\n\ndata: {\"type\":\"delta\",\"delta\":\"Hello \"}\n".utf8)
        let chunk2 = Data("data: {\"type\":\"delta\",\"delta\":\"world\"}\n\ndata: {\"type\":\"done\",\"reply\":\"Used sk-super-secret-1234\"}\n\ndata: [DONE]\n\n".utf8)
        var events = parser.feed(chunk1)
        events.append(contentsOf: parser.feed(chunk2))
        events.append(contentsOf: parser.finish())

        XCTAssertEqual(events, [
            .step("Searching inbox..."),
            .delta("Hello "),
            .delta("world"),
            .reply("Used sk-super-secret-1234"),
            .done,
            .done,
        ])

        let scrubbed = CommandWebhookStreamParserHelper.scrubCredentials("Used sk-super-secret-1234", secrets: ["sk-super-secret-1234", "tiny"])
        XCTAssertEqual(scrubbed, "Used [redacted]")

        let ack = CommandWebhookStreamParserHelper.parseSingleResponse(
            contentType: "application/json",
            body: Data("{\"ok\":true,\"runId\":\"run-1\",\"message\":\"queued\"}".utf8),
            secrets: []
        )
        XCTAssertEqual(ack, .asyncAck(nil))

        let html = CommandWebhookStreamParserHelper.parseSingleResponse(
            contentType: "text/html",
            body: Data("<!doctype html><html></html>".utf8),
            secrets: []
        )
        XCTAssertEqual(html, .empty)
    }

    @MainActor
    func testPairingCoordinatorEnforcesSingleUseNonceIgnoresQuerySecretsAndBindsOrigin() {
        let coordinator = CommandPairingCoordinator()
        let session = coordinator.createPairingSession(preset: .grokbot, port: 49111)
        XCTAssertTrue(session.callbackUrl.contains("http://127.0.0.1:49111/pairing/"))
        XCTAssertTrue(session.deepLinkUrl.contains("resonant://commands/connect?state="))

        let compact = CommandPairingCoordinator.buildAgentSetupInstructions(
            preset: .grokbot,
            callbackURL: session.callbackUrl,
            deepLinkURL: session.deepLinkUrl,
            compact: true
        )
        XCTAssertLessThanOrEqual(compact.count, CommandPairingCoordinator.maxCompactInstructionChars)

        let deepLink = URL(string: "\(session.deepLinkUrl)&url=https%3A%2F%2Fhooks.grok.com%2Fr1&secret=must-be-ignored")!
        switch coordinator.handleDeepLinkURL(deepLink) {
        case .success(let payload):
            XCTAssertEqual(payload.url, "https://hooks.grok.com/r1")
            XCTAssertFalse(payload.hasSecret)
            XCTAssertEqual(payload.source, "deeplink")
        case .failure(let err):
            XCTFail("Unexpected deeplink failure: \(err.message)")
        }

        // Single-use nonce rejects replay
        if case .success = coordinator.handleDeepLinkURL(deepLink) {
            XCTFail("Expected replay with spent nonce to fail")
        }

        XCTAssertNil(coordinator.consumePairingSecret(sessionId: session.sessionId, forWebhookURL: "https://other.example.com/r1"))
    }
}
