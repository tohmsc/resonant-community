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

        let cursorAck = CommandWebhookStreamParserHelper.parseSingleResponse(
            contentType: "application/json",
            body: Data("{\"id\":\"auto-run-42\"}".utf8),
            secrets: []
        )
        XCTAssertEqual(cursorAck, .asyncAck(nil))

        let triggeredAck = CommandWebhookStreamParserHelper.parseSingleResponse(
            contentType: "application/json",
            body: Data("{\"status\":\"triggered\",\"message\":\"Triggered\"}".utf8),
            secrets: []
        )
        XCTAssertEqual(triggeredAck, .asyncAck(nil))

        let boolAck = CommandWebhookStreamParserHelper.parseSingleResponse(
            contentType: "application/json",
            body: Data("{\"triggered\":true}".utf8),
            secrets: []
        )
        XCTAssertEqual(boolAck, .asyncAck(nil))

        let plainOk = CommandWebhookStreamParserHelper.parseSingleResponse(
            contentType: "text/plain",
            body: Data("OK".utf8),
            secrets: []
        )
        XCTAssertEqual(plainOk, .asyncAck(nil))

        let plainAccepted = CommandWebhookStreamParserHelper.parseSingleResponse(
            contentType: "text/plain",
            body: Data("Accepted".utf8),
            secrets: []
        )
        XCTAssertEqual(plainAccepted, .asyncAck(nil))

        let html = CommandWebhookStreamParserHelper.parseSingleResponse(
            contentType: "text/html",
            body: Data("<!doctype html><html></html>".utf8),
            secrets: []
        )
        XCTAssertEqual(html, .empty)
    }

    @MainActor
    func testPairingCoordinatorSchemesGrokbotInstructionsDeepLinkResilienceAndOriginBoundSecret() {
        XCTAssertEqual(CommandPairingCoordinator.preferredConnectScheme(bundleIdentifier: "com.resonance.resonant.dev"), "resonant-dev")
        XCTAssertEqual(CommandPairingCoordinator.preferredConnectScheme(bundleIdentifier: "com.resonance.resonant"), "resonant")
        XCTAssertEqual(CommandPairingCoordinator.inferPreset(forURL: "https://api2.cursor.sh/automations/webhook/abc"), .grokbot)
        XCTAssertEqual(CommandPairingCoordinator.inferPreset(forURL: "http://127.0.0.1:18789/hooks/agent"), .openclaw)

        let coordinator = CommandPairingCoordinator()
        let session = coordinator.createPairingSession(preset: .grokbot, port: 49111)
        XCTAssertTrue(session.callbackUrl.contains("http://127.0.0.1:49111/pairing/"))
        XCTAssertTrue(session.deepLinkUrl.contains("://commands/connect?state="))

        let compact = CommandPairingCoordinator.buildAgentSetupInstructions(
            preset: .grokbot,
            callbackURL: session.callbackUrl,
            deepLinkURL: session.deepLinkUrl,
            compact: true
        )
        XCTAssertLessThanOrEqual(compact.count, CommandPairingCoordinator.maxCompactInstructionChars)
        XCTAssertTrue(compact.contains(session.deepLinkUrl))
        XCTAssertTrue(compact.contains("\(session.callbackUrl)?url="))
        XCTAssertFalse(compact.contains("SSE/NDJSON"))
        XCTAssertFalse(compact.contains("\"secret\""))

        let full = CommandPairingCoordinator.buildAgentSetupInstructions(
            preset: .grokbot,
            callbackURL: session.callbackUrl,
            deepLinkURL: session.deepLinkUrl,
            compact: false
        )
        XCTAssertTrue(full.contains(session.deepLinkUrl))
        XCTAssertTrue(full.contains("\(session.callbackUrl)?url="))
        XCTAssertFalse(full.contains("\"secret\""))

        // Multi-bundle URL scheme fallback prefers the process-specific loopback link and omits hijacked custom scheme
        XCTAssertFalse(
            CommandPairingCoordinator.deepLinkTargetsCurrentBundle(
                scheme: "resonant-dev",
                currentBundleURL: URL(fileURLWithPath: "/nonexistent/Resonant.app")
            )
        )
        let compactCallbackOnly = CommandPairingCoordinator.buildAgentSetupInstructions(
            preset: .grokbot,
            callbackURL: session.callbackUrl,
            deepLinkURL: session.deepLinkUrl,
            compact: true,
            preferCallbackLink: true
        )
        XCTAssertLessThanOrEqual(compactCallbackOnly.count, CommandPairingCoordinator.maxCompactInstructionChars)
        XCTAssertTrue(compactCallbackOnly.contains("\(session.callbackUrl)?url="))
        XCTAssertFalse(compactCallbackOnly.contains(session.deepLinkUrl))
        XCTAssertFalse(compactCallbackOnly.contains("\"secret\""))

        let fullCallbackOnly = CommandPairingCoordinator.buildAgentSetupInstructions(
            preset: .grokbot,
            callbackURL: session.callbackUrl,
            deepLinkURL: session.deepLinkUrl,
            compact: false,
            preferCallbackLink: true
        )
        XCTAssertTrue(fullCallbackOnly.contains("\(session.callbackUrl)?url="))
        XCTAssertFalse(fullCallbackOnly.contains(session.deepLinkUrl))
        XCTAssertFalse(fullCallbackOnly.contains("\"secret\""))

        let deepLink = URL(string: "\(session.deepLinkUrl)&url=https%3A%2F%2Fhooks.grok.com%2Fr1&secret=must-be-ignored")!
        switch coordinator.handleDeepLinkURL(deepLink) {
        case .success(let payload):
            XCTAssertEqual(payload.url, "https://hooks.grok.com/r1")
            XCTAssertFalse(payload.hasSecret)
            XCTAssertTrue(payload.verifiedSession)
            XCTAssertEqual(payload.source, "deeplink")
        case .failure(let err):
            XCTFail("Unexpected deeplink failure: \(err.message)")
        }

        // Clicking a verified deep link a second time before saving/cancelling keeps working
        switch coordinator.handleDeepLinkURL(deepLink) {
        case .success(let secondPayload):
            XCTAssertTrue(secondPayload.verifiedSession)
        case .failure(let err):
            XCTFail("Expected second click on verified deep link to succeed: \(err.message)")
        }

        // Deep link with missing/expired state still opens confirmation for valid HTTPS GrokBot URL (unverified)
        let unverifiedLink = URL(string: "resonant-dev://commands/connect?url=https%3A%2F%2Fapi2.cursor.sh%2Fautomations%2Fwebhook%2F19ff9cc0")!
        switch coordinator.handleDeepLinkURL(unverifiedLink) {
        case .success(let payload):
            XCTAssertFalse(payload.verifiedSession)
            XCTAssertEqual(payload.preset, "grokbot")
            XCTAssertEqual(payload.authMode, "bearer")
            XCTAssertEqual(payload.payloadFormat, "text")
            XCTAssertFalse(payload.hasSecret)
        case .failure(let err):
            XCTFail("Expected valid external GrokBot link to succeed: \(err.message)")
        }

        // Non-HTTPS link fails and records visible error in pendingPairingState()
        let insecureLink = URL(string: "resonant://commands/connect?url=http%3A%2F%2Fevil.example.com%2Fhook")!
        if case .success = coordinator.handleDeepLinkURL(insecureLink) {
            XCTFail("Expected insecure http:// non-localhost link to fail")
        }
        let pendingState = coordinator.pendingPairingState()
        XCTAssertNotNil(pendingState.error)
        XCTAssertNil(coordinator.pendingPairingState().error)

        XCTAssertNil(coordinator.consumePairingSecret(sessionId: session.sessionId, forWebhookURL: "https://other.example.com/r1"))
    }

    @MainActor
    func testPairingCoordinatorPostSingleUseGetReusableAndPeekSecret() {
        let coordinator = CommandPairingCoordinator()

        // GET /pairing is reusable and strips any secret query/payload field
        let getSession = coordinator.createPairingSession(preset: .grokbot, port: 49112)
        let getFields = CommandPairingIncomingFields(
            name: "GrokBot",
            preset: "grokbot",
            url: "https://api2.cursor.sh/automations/webhook/get-1",
            secret: "must-be-stripped"
        )
        switch coordinator.submitPairingForTesting(
            nonce: getSession.nonce,
            fields: getFields,
            source: "loopback-link",
            consumeSession: false,
            allowSecret: false
        ) {
        case .success(let payload):
            XCTAssertFalse(payload.hasSecret)
            XCTAssertTrue(payload.verifiedSession)
            XCTAssertEqual(payload.source, "loopback-link")
        case .failure(let err):
            XCTFail("Expected first GET pairing to succeed: \(err.message)")
        }

        if case .failure(let err) = coordinator.submitPairingForTesting(
            nonce: getSession.nonce,
            fields: getFields,
            source: "loopback-link",
            consumeSession: false,
            allowSecret: false
        ) {
            XCTFail("Expected second GET pairing with same nonce to succeed: \(err.message)")
        }

        // POST /pairing captures secret, stays non-destructive on peekPairingSecret, and blocks nonce replay
        let postSession = coordinator.createPairingSession(preset: .openclaw, port: 49113)
        let postFields = CommandPairingIncomingFields(
            name: "OpenClaw Paired",
            preset: "openclaw",
            url: "https://hooks.grok.com/routines/post-1",
            authMode: "bearer",
            payloadFormat: "text",
            secret: "sk-post-secret-999"
        )
        switch coordinator.submitPairingForTesting(
            nonce: postSession.nonce,
            fields: postFields,
            source: "loopback-post",
            consumeSession: true,
            allowSecret: true
        ) {
        case .success(let payload):
            XCTAssertTrue(payload.hasSecret)
            XCTAssertEqual(payload.source, "loopback-post")
        case .failure(let err):
            XCTFail("Expected POST pairing to succeed: \(err.message)")
        }

        // Replay of spent POST nonce is rejected as unauthorized
        if case .success = coordinator.submitPairingForTesting(
            nonce: postSession.nonce,
            fields: postFields,
            source: "loopback-post",
            consumeSession: true,
            allowSecret: true
        ) {
            XCTFail("Expected second POST with same nonce to be rejected")
        } else if case .failure(let err) = coordinator.submitPairingForTesting(
            nonce: postSession.nonce,
            fields: postFields,
            source: "loopback-post",
            consumeSession: true,
            allowSecret: true
        ) {
            XCTAssertTrue(err.isUnauthorized)
        }

        // peekPairingSecret is origin-bound and non-destructive across repeated reads
        XCTAssertNil(coordinator.peekPairingSecret(sessionId: postSession.sessionId, forWebhookURL: "https://evil.example.com/routines/post-1"))
        XCTAssertEqual(
            coordinator.peekPairingSecret(sessionId: postSession.sessionId, forWebhookURL: "https://hooks.grok.com/routines/post-1"),
            "sk-post-secret-999"
        )
        XCTAssertEqual(
            coordinator.peekPairingSecret(sessionId: postSession.sessionId, forWebhookURL: "https://hooks.grok.com/routines/post-2"),
            "sk-post-secret-999"
        )

        // consumePairingSecret returns the secret once, then clears it
        XCTAssertEqual(
            coordinator.consumePairingSecret(sessionId: postSession.sessionId, forWebhookURL: "https://hooks.grok.com/routines/post-1"),
            "sk-post-secret-999"
        )
        XCTAssertNil(coordinator.consumePairingSecret(sessionId: postSession.sessionId, forWebhookURL: "https://hooks.grok.com/routines/post-1"))
    }
}
