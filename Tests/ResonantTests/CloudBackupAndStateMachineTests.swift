import Foundation
import XCTest
@testable import Resonant

private final class MockCloudURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class CloudBackupAndStateMachineTests: XCTestCase {
    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockCloudURLProtocol.self]
        return URLSession(configuration: config)
    }

    func testSelfHostEndpointValidationRules() {
        XCTAssertEqual(
            SelfHostEndpointConfig.validate("https://resonant.acme.workers.dev///"),
            .success("https://resonant.acme.workers.dev")
        )
        XCTAssertEqual(
            SelfHostEndpointConfig.validate("http://localhost:8787/"),
            .success("http://localhost:8787")
        )
        XCTAssertEqual(
            SelfHostEndpointConfig.validate("http://example.com"),
            .failure(.insecureScheme)
        )
        XCTAssertEqual(
            SelfHostEndpointConfig.validate("https://user:pass@example.com"),
            .failure(.embeddedCredentialsNotAllowed)
        )
        XCTAssertEqual(
            SelfHostEndpointConfig.validate("   "),
            .failure(.emptyURL)
        )
    }

    func testBackupRestoreStateMachineEnforcesEndpointVerificationAndExclusivity() {
        var sm = BackupRestoreStateMachine(serverURL: "https://selfhost.example.workers.dev")
        XCTAssertFalse(sm.endpointVerified)

        // Cannot back up custom endpoint before health validation
        if case .success = sm.handle(.beginBackup(deviceName: "M4 Mac")) {
            XCTFail("Expected backup to be blocked before endpoint verification")
        }

        XCTAssertEqual(try? sm.handle(.beginEndpointValidation(serverURL: "https://selfhost.example.workers.dev")).get(), .validatingEndpoint)
        XCTAssertEqual(try? sm.handle(.endpointValidated).get(), .idle)
        XCTAssertTrue(sm.endpointVerified)

        XCTAssertEqual(try? sm.handle(.beginBackup(deviceName: "M4 Mac")).get(), .backingUp)
        // Conflicting restore rejected while backing up
        if case .success = sm.handle(.beginRestore(snapshotId: nil)) {
            XCTFail("Expected concurrent restore to be rejected")
        }

        let now = Date(timeIntervalSince1970: 1_760_000_000)
        XCTAssertEqual(
            try? sm.handle(.backupSucceeded(snapshotId: "bkp_001", byteSize: 2048, at: now)).get(),
            .synced
        )
        XCTAssertEqual(sm.lastSnapshotId, "bkp_001")
        XCTAssertEqual(sm.lastByteSize, 2048)

        // Mint setup token & fail/recover
        XCTAssertEqual(try? sm.handle(.beginMintSetupToken, now: now).get(), .mintingSetupToken)
        XCTAssertEqual(
            try? sm.handle(.setupTokenMinted(
                token: "rst_123",
                setupURL: "resonantmac://setup?token=rst_123&server=https%3A%2F%2Fselfhost.example.workers.dev",
                expiresAt: now.addingTimeInterval(900)
            ), now: now).get(),
            .setupTokenReady
        )
        XCTAssertEqual(try? sm.handle(.beginRedeemSetupToken(token: "rst_123"), now: now).get(), .redeemingSetupToken)
        XCTAssertEqual(try? sm.handle(.fail(message: "Expired", recoverable: true), now: now).get(), .failed)
        XCTAssertEqual(try? sm.handle(.reset, now: now).get(), .idle)
        XCTAssertGreaterThanOrEqual(sm.history.count, 8)
    }

    func testSetupDeepLinkParserValidatesTokenAndServer() {
        let valid = URL(string: "resonantmac://setup?token=rst_abc123&server=https%3A%2F%2Fresonant.acme.workers.dev")!
        XCTAssertEqual(
            SetupDeepLinkParser.parse(valid),
            SetupDeepLink(token: "rst_abc123", serverURL: "https://resonant.acme.workers.dev")
        )

        let defaultServer = URL(string: "resonantmac-dev://setup?token=rst_local")!
        XCTAssertEqual(
            SetupDeepLinkParser.parse(defaultServer),
            SetupDeepLink(token: "rst_local", serverURL: SelfHostEndpointConfig.defaultServerURL)
        )

        let insecureServer = URL(string: "resonantmac://setup?token=rst_abc&server=http%3A%2F%2Fevil.com")!
        XCTAssertNil(SetupDeepLinkParser.parse(insecureServer))

        let missingToken = URL(string: "resonantmac://setup?server=https%3A%2F%2Fwww.onresonant.com")!
        XCTAssertNil(SetupDeepLinkParser.parse(missingToken))
    }

    func testOriginTrustCredentialScopingAndScopedDeviceID() throws {
        // Default origin never requires extra trust and always allows credentials
        XCTAssertFalse(
            SelfHostEndpointConfig.requiresExplicitTrustConfirmation(
                for: "https://www.onresonant.com",
                approvedCustomOrigin: nil
            )
        )
        XCTAssertTrue(
            SelfHostEndpointConfig.canSendCloudCredential(
                to: "https://www.onresonant.com",
                approvedCustomOrigin: nil
            )
        )

        // New or unapproved custom origin requires explicit confirmation and blocks credentials until approved
        XCTAssertTrue(
            SelfHostEndpointConfig.requiresExplicitTrustConfirmation(
                for: "https://evil.example.com",
                approvedCustomOrigin: nil
            )
        )
        XCTAssertFalse(
            SelfHostEndpointConfig.canSendCloudCredential(
                to: "https://evil.example.com",
                approvedCustomOrigin: nil
            )
        )
        XCTAssertFalse(
            SelfHostEndpointConfig.canSendCloudCredential(
                to: "https://evil.example.com",
                approvedCustomOrigin: "https://resonant.acme.workers.dev"
            )
        )
        XCTAssertTrue(
            SelfHostEndpointConfig.canSendCloudCredential(
                to: "https://resonant.acme.workers.dev/custom/path",
                approvedCustomOrigin: "https://resonant.acme.workers.dev"
            )
        )

        // Explicitly approved custom origin does not re-prompt; unapproved origin always prompts
        XCTAssertFalse(
            SelfHostEndpointConfig.requiresExplicitTrustConfirmation(
                for: "https://resonant.acme.workers.dev",
                approvedCustomOrigin: "https://resonant.acme.workers.dev"
            )
        )
        XCTAssertTrue(
            SelfHostEndpointConfig.requiresExplicitTrustConfirmation(
                for: "https://resonant.acme.workers.dev",
                approvedCustomOrigin: nil
            )
        )

        // Redeem response decodes registered device ID and scopes persistence by origin + email
        let redeemJSON = """
        {"ok":true,"serverUrl":"https://resonant.acme.workers.dev","accountEmail":"User@Acme.com","device":{"id":"dev_redeemed_42","deviceName":"M4 Studio"},"latestBackup":null}
        """
        let decoded = try JSONDecoder().decode(DeviceSetupRedeemResponse.self, from: Data(redeemJSON.utf8))
        XCTAssertEqual(decoded.device?.id, "dev_redeemed_42")

        SelfHostEndpointConfig.saveRegisteredDeviceID(
            decoded.device?.id,
            forServerURL: "https://resonant.acme.workers.dev",
            accountEmail: decoded.accountEmail
        )
        XCTAssertEqual(
            SelfHostEndpointConfig.registeredDeviceID(
                forServerURL: "https://resonant.acme.workers.dev",
                accountEmail: "user@acme.com"
            ),
            "dev_redeemed_42"
        )
        XCTAssertNil(
            SelfHostEndpointConfig.registeredDeviceID(
                forServerURL: "https://www.onresonant.com",
                accountEmail: "user@acme.com"
            )
        )
        XCTAssertNil(
            SelfHostEndpointConfig.registeredDeviceID(
                forServerURL: "https://resonant.acme.workers.dev",
                accountEmail: "other@acme.com"
            )
        )
        // Clean up test Defaults entry
        SelfHostEndpointConfig.saveRegisteredDeviceID(
            nil,
            forServerURL: "https://resonant.acme.workers.dev",
            accountEmail: "user@acme.com"
        )
    }

    private static func requestBodyData(_ request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    func testCloudBackupClientHealthBackupAndSupportRequests() async throws {
        let client = CloudBackupClient(session: makeMockSession())

        MockCloudURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            switch path {
            case "/api/self-host/health":
                let json = """
                {"ok":true,"mode":"self-hosted","version":"1.0.0","d1Connected":true,"authEnabled":true,"backupEnabled":true,"teamsEnabled":true,"t3SupportWebhookEnabled":true}
                """
                return (response, Data(json.utf8))
            case "/api/cloud/backup":
                XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer test_tok")
                let json = """
                {"ok":true,"snapshot":{"id":"bkp_test1","deviceId":"dev_1","version":1,"checksum":"abc123","byteSize":512,"createdAt":1760000000000}}
                """
                return (response, Data(json.utf8))
            case "/api/support/request":
                if let body = Self.requestBodyData(req),
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    XCTAssertEqual(obj["diagnosticsFilename"] as? String, "Resonant-Diagnostics-20261210.txt")
                    let hasDiag = (obj["diagnosticsReport"] as? String)?.isEmpty == false
                    let json = """
                    {"ok":true,"ticketId":"sup_test1","state":"webhook_dispatched","t3Dispatched":true,"diagnosticsAttached":\(hasDiag ? "true" : "false")}
                    """
                    return (response, Data(json.utf8))
                }
                let json = """
                {"ok":true,"ticketId":"sup_test1","state":"webhook_dispatched","t3Dispatched":true}
                """
                return (response, Data(json.utf8))
            default:
                XCTFail("Unexpected path \(path)")
                return (response, Data())
            }
        }

        let health = try await client.checkHealth(baseURL: "https://resonant.acme.workers.dev")
        XCTAssertTrue(health.ok)
        XCTAssertTrue(health.d1Connected)
        XCTAssertEqual(health.mode, "self-hosted")

        let uploaded = try await client.uploadBackup(
            baseURL: "https://resonant.acme.workers.dev",
            authToken: "test_tok",
            payload: CloudBackupUploadRequest(
                deviceId: nil,
                deviceName: "Test Mac",
                appVersion: "0.1.106",
                macosVersion: "15.2",
                version: 1,
                bundle: CloudBackupBundle(
                    version: 1,
                    exportedAt: "2026-11-28T11:00:00Z",
                    hotkeyTrigger: "fn",
                    hotkeyMode: "hold",
                    transcriptionLanguage: "en",
                    mcpServerEnabled: true,
                    dictionaryEntries: [.init(spoken: "parakeet", written: "Parakeet")]
                )
            )
        )
        XCTAssertEqual(uploaded.snapshot.id, "bkp_test1")

        let ticket = try await client.submitSupportRequest(
            baseURL: "https://resonant.acme.workers.dev",
            authToken: "test_tok",
            payload: SupportRequestPayload(
                email: "user@example.com",
                name: "User",
                kind: "bug",
                severity: "should-fix",
                message: "Test support wake-up",
                source: "mac_app",
                appVersion: "0.1.106",
                macosVersion: "15.2",
                diagnosticsFilename: "Resonant-Diagnostics-20261210.txt",
                diagnosticsReport: "Resonant Diagnostic Report\nApp: 0.1.106"
            )
        )
        XCTAssertEqual(ticket.ticketId, "sup_test1")
        XCTAssertTrue(ticket.t3Dispatched)
        XCTAssertEqual(ticket.diagnosticsAttached, true)
    }

    func testDiagnosticReportAttachmentTextPreservesSummaryAndNewestLogsWithinByteLimit() {
        let baseDate = Date(timeIntervalSince1970: 1_765_386_000)
        let smallReport = SupportDiagnostics.DiagnosticReport(
            generatedAt: baseDate,
            summary: "App: 0.1.114\nModel: parakeet-tdt-0.6b-v3\nLanguage: uk (primed: en,uk)",
            entries: [
                .init(timestamp: baseDate, category: "Audio", level: "INFO", message: "Started capture"),
            ],
            logCollectionError: nil,
            windowMinutes: 30,
            redactedForHIPAA: false
        )
        XCTAssertEqual(smallReport.attachmentText(), smallReport.formattedText())

        let entries = (0..<200).map { idx in
            SupportDiagnostics.LogEntry(
                timestamp: baseDate.addingTimeInterval(Double(idx)),
                category: "Dictation",
                level: "INFO",
                message: "Event #\(idx) — Українська діагностика payload"
            )
        }
        let largeReport = SupportDiagnostics.DiagnosticReport(
            generatedAt: baseDate,
            summary: "App: 0.1.114\nModel: parakeet-tdt-0.6b-v3\nLanguage: uk (primed: en,uk)",
            entries: entries,
            logCollectionError: nil,
            windowMinutes: 30,
            redactedForHIPAA: false
        )
        let cap = 2_000
        let attached = largeReport.attachmentText(maxUTF8Bytes: cap)
        XCTAssertLessThanOrEqual(attached.utf8.count, cap)
        XCTAssertTrue(attached.contains("=== System & App Summary ==="))
        XCTAssertTrue(attached.contains("Language: uk (primed: en,uk)"))
        XCTAssertTrue(attached.contains("Earlier log entries omitted"))
        XCTAssertTrue(attached.contains("Event #199"))
        XCTAssertFalse(attached.contains("Event #0 "))

        XCTAssertLessThanOrEqual(largeReport.attachmentText(maxUTF8Bytes: 64).utf8.count, 64)
        XCTAssertEqual(largeReport.attachmentText(maxUTF8Bytes: 0), "")
    }

    func testSupportDiagnosticsSanitizesMicNamesPasteMetadataAndHIPAAIdentifiers() {
        let micSilence = SupportDiagnostics.sanitizeLogMessage(
            "Microphone delivering digital silence: Thomas's AirPods Pro"
        )
        XCTAssertFalse(micSilence.contains("Thomas"))
        XCTAssertFalse(micSilence.contains("AirPods"))
        XCTAssertTrue(micSilence.contains("Microphone delivering digital silence:"))

        let micFatal = SupportDiagnostics.sanitizeLogMessage(
            "Microphone unresponsive after restarts: Jane's Studio Mic"
        )
        XCTAssertFalse(micFatal.contains("Jane"))
        XCTAssertFalse(micFatal.contains("Studio Mic"))

        let pasteMeta = SupportDiagnostics.sanitizeLogMessage(
            "score=90,relation=focused,role=AXTextArea,subrole=-,title=Q4 Salary Plan,placeholder=Message #exec"
        )
        XCTAssertFalse(pasteMeta.contains("Q4 Salary Plan"))
        XCTAssertFalse(pasteMeta.contains("Message #exec"))
        XCTAssertTrue(pasteMeta.contains("role=AXTextArea"))

        let pasteWithCommas = SupportDiagnostics.sanitizeLogMessage(
            "score=90,role=AXTextArea,title=Draft, Alice,placeholder=Reply, Bob"
        )
        XCTAssertFalse(pasteWithCommas.contains("Draft"))
        XCTAssertFalse(pasteWithCommas.contains("Alice"))
        XCTAssertFalse(pasteWithCommas.contains("Reply"))
        XCTAssertFalse(pasteWithCommas.contains("Bob"))
        XCTAssertTrue(pasteWithCommas.contains("role=AXTextArea"))

        let pasteWithCommasAndNewlines = SupportDiagnostics.sanitizeLogMessage(
            "Inserted text via AX into score=90,relation=focused,role=AXTextArea,subrole=-,title=Draft, Alice Smith\nConfidential,placeholder=Reply, Bob\nSecond line"
        )
        XCTAssertFalse(pasteWithCommasAndNewlines.contains("Draft"))
        XCTAssertFalse(pasteWithCommasAndNewlines.contains("Alice Smith"))
        XCTAssertFalse(pasteWithCommasAndNewlines.contains("Confidential"))
        XCTAssertFalse(pasteWithCommasAndNewlines.contains("Reply"))
        XCTAssertFalse(pasteWithCommasAndNewlines.contains("Bob"))
        XCTAssertFalse(pasteWithCommasAndNewlines.contains("Second line"))

        let hipaaIDs = SupportDiagnostics.diagnosticIdentifiers(
            hipaaMode: true,
            crashDiagnosticsEnabled: true,
            analyticsEnabled: true,
            sentryUserID: "sentry_123",
            posthogDistinctID: "ph_456"
        )
        XCTAssertEqual(hipaaIDs.sentry, "off")
        XCTAssertEqual(hipaaIDs.posthog, "off")

        let analyticsOffIDs = SupportDiagnostics.diagnosticIdentifiers(
            hipaaMode: false,
            crashDiagnosticsEnabled: true,
            analyticsEnabled: false,
            sentryUserID: "sentry_123",
            posthogDistinctID: "ph_456"
        )
        XCTAssertEqual(analyticsOffIDs.sentry, "sentry_123")
        XCTAssertEqual(analyticsOffIDs.posthog, "off")
    }

    @MainActor
    func testResolveSupportServerURLFailsClosedInUnconfiguredCommunityBuild() {
        let communityPlist: [String: Any] = [
            "CFBundleIdentifier": "org.resonant.community",
            "ResonantDistribution": "community",
            AppEnvironment.InfoDictionaryKey.authBaseURL: ""
        ]
        XCTAssertNil(
            WebUIBridge.resolveSupportServerURL(
                processEnvironment: [:],
                infoDictionary: communityPlist,
                customCloudServerURL: nil
            )
        )
        XCTAssertEqual(
            WebUIBridge.resolveSupportServerURL(
                processEnvironment: [AppEnvironment.ProcessEnvironmentKey.authBaseURL: "https://support.example.com"],
                infoDictionary: communityPlist,
                customCloudServerURL: nil
            ),
            "https://support.example.com"
        )
        XCTAssertEqual(
            WebUIBridge.resolveSupportServerURL(
                processEnvironment: [:],
                infoDictionary: [
                    "CFBundleIdentifier": "org.resonant.community",
                    "ResonantDistribution": "community",
                    AppEnvironment.InfoDictionaryKey.authBaseURL: "https://plist-support.example.com"
                ],
                customCloudServerURL: nil
            ),
            "https://plist-support.example.com"
        )
        XCTAssertEqual(
            WebUIBridge.resolveSupportServerURL(
                processEnvironment: [:],
                infoDictionary: communityPlist,
                customCloudServerURL: "https://selfhost.example.com"
            ),
            "https://selfhost.example.com"
        )
        XCTAssertEqual(
            WebUIBridge.resolveSupportServerURL(
                processEnvironment: [:],
                infoDictionary: ["CFBundleIdentifier": "com.resonance.resonant"],
                customCloudServerURL: nil
            ),
            SelfHostEndpointConfig.defaultServerURL
        )
    }
}
