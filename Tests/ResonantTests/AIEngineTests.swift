import Defaults
import Foundation
import os
import Security
import XCTest
@testable import Resonant

private final class InMemorySecretStore: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<(secrets: [String: String], unreadable: Bool)>

    init(_ seed: [String: String] = [:], unreadable: Bool = false) {
        lock = OSAllocatedUnfairLock(initialState: (seed, unreadable))
    }

    func setUnreadable(_ unreadable: Bool) {
        lock.withLock { $0.unreadable = unreadable }
    }

    func value(forKey key: String) -> String? {
        lock.withLock { $0.secrets[key] }
    }

    var keychainAccess: SettingsManager.KeychainAccess {
        SettingsManager.KeychainAccess(
            readAuthSessionOutcome: { .notFound },
            saveAuthSession: { _ in true },
            readValueOutcome: { [self] key in
                lock.withLock { state in
                    if state.unreadable {
                        return .unreadable(errSecInteractionNotAllowed)
                    }
                    return state.secrets[key].map { .found($0) } ?? .notFound
                }
            },
            saveValue: { [self] key, value in
                lock.withLock { $0.secrets[key] = value }
                return true
            },
            deleteValue: { [self] key in
                lock.withLock { _ = $0.secrets.removeValue(forKey: key) }
                return true
            }
        )
    }
}

private final class TestURLProtocol: URLProtocol, @unchecked Sendable {
    private static let state = OSAllocatedUnfairLock<(
        handler: (@Sendable (URLRequest) -> (Int, Data))?,
        errorHandler: (@Sendable (URLRequest) -> Error?)?
    )>(initialState: (nil, nil))

    static var handler: (@Sendable (URLRequest) -> (Int, Data))? {
        get { state.withLock { $0.handler } }
        set { state.withLock { $0.handler = newValue } }
    }

    static var errorHandler: (@Sendable (URLRequest) -> Error?)? {
        get { state.withLock { $0.errorHandler } }
        set { state.withLock { $0.errorHandler = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let client else {
            return
        }
        if let error = Self.errorHandler?(request) {
            client.urlProtocol(self, didFailWithError: error)
            return
        }
        guard let handler = Self.handler,
              let url = request.url else {
            return
        }
        let (status, body) = handler(request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: body)
        client.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class AIEngineTests: XCTestCase {

    private func makeMockURLSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TestURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeCapabilities(
        appleAvailable: Bool = false,
        appleReason: String? = "Requires macOS 26 with Apple Intelligence.",
        byokConfigured: Bool = false,
        byokProvider: AIBYOKProvider = .anthropic,
        byokModel: String = "",
        localAIReachable: Bool = false,
        localAIPreset: LocalAIProviderPreset = .ollama,
        localAIEndpointURL: String = "http://127.0.0.1:11434/v1",
        localAIModel: String = "llama3.2",
        detectedLocalModels: [String] = [],
        detectedCLIs: [DetectedCLI] = [],
        preferredCLI: AISubscriptionCLI = .auto,
        useCLIInAuto: Bool = false,
        hipaaMode: Bool = false,
        localAIUsedAutodetectedLoopback: Bool = false
    ) -> AICapabilities {
        AICapabilities(
            appleIntelligenceAvailable: appleAvailable,
            appleIntelligenceReason: appleReason,
            byokConfigured: byokConfigured,
            byokProvider: byokProvider,
            byokModel: byokModel,
            byokBaseURL: "",
            localAIReachable: localAIReachable,
            localAIPreset: localAIPreset,
            localAIEndpointURL: localAIEndpointURL,
            localAIModel: localAIModel,
            detectedLocalModels: detectedLocalModels,
            detectedCLIs: detectedCLIs,
            preferredCLI: preferredCLI,
            useCLIInAuto: useCLIInAuto,
            hipaaMode: hipaaMode,
            localAIUsedAutodetectedLoopback: localAIUsedAutodetectedLoopback
        )
    }

    func testAutoModePriorityOrderForMeetingsAndDictation() {
        let cli = DetectedCLI(id: "claude", name: "Claude Code", path: "/usr/local/bin/claude")

        // 1. BYOK takes top priority over Local AI, CLI, and Apple Intelligence.
        let byokFirst = makeCapabilities(
            appleAvailable: true,
            byokConfigured: true,
            byokProvider: .openai,
            byokModel: "gpt-4.1-mini",
            localAIReachable: true,
            detectedCLIs: [cli],
            useCLIInAuto: true
        )
        XCTAssertEqual(
            AIEngineResolver.resolve(mode: .auto, task: .meetingNotes, capabilities: byokFirst).engineId,
            "byok"
        )
        XCTAssertEqual(
            AIEngineResolver.resolve(mode: .auto, task: .dictationCleanup, capabilities: byokFirst).engineId,
            "byok"
        )

        // 2. Local AI beats CLI and Apple Intelligence when BYOK is absent.
        let localSecond = makeCapabilities(
            appleAvailable: true,
            byokConfigured: false,
            localAIReachable: true,
            detectedCLIs: [cli],
            useCLIInAuto: true
        )
        XCTAssertEqual(
            AIEngineResolver.resolve(mode: .auto, task: .transcriptAsk, capabilities: localSecond).engineId,
            "local_ai"
        )

        // 3. Opt-in CLI runs in Auto only for meetings/Ask and NEVER for dictation cleanup.
        let cliThird = makeCapabilities(
            appleAvailable: true,
            detectedCLIs: [cli],
            useCLIInAuto: true
        )
        XCTAssertEqual(
            AIEngineResolver.resolve(mode: .auto, task: .meetingNotes, capabilities: cliThird).engineId,
            "cli"
        )
        XCTAssertEqual(
            AIEngineResolver.resolve(mode: .auto, task: .dictationCleanup, capabilities: cliThird).engineId,
            "apple"
        )

        // 4. Auto NEVER uses CLI unless opted in, falling back cleanly to Apple Intelligence or Built-in offline.
        let cliOptOut = makeCapabilities(
            appleAvailable: true,
            detectedCLIs: [cli],
            useCLIInAuto: false
        )
        XCTAssertEqual(
            AIEngineResolver.resolve(mode: .auto, task: .transcriptAsk, capabilities: cliOptOut).engineId,
            "apple"
        )

        let nothingReady = makeCapabilities(appleAvailable: false, detectedCLIs: [cli], useCLIInAuto: false)
        XCTAssertEqual(
            AIEngineResolver.resolve(mode: .auto, task: .transcriptAsk, capabilities: nothingReady).engineId,
            "offline"
        )
    }

    func testExplicitCLIModeKeepsDictationInstantAndSupportsClaudeCodexAndGemini() {
        let claude = DetectedCLI(id: "claude", name: "Claude Code", path: "/usr/local/bin/claude")
        let codex = DetectedCLI(id: "codex", name: "Codex CLI", path: "/usr/local/bin/codex")
        let gemini = DetectedCLI(id: "gemini", name: "Gemini CLI", path: "/usr/local/bin/gemini")
        let caps = makeCapabilities(appleAvailable: true, detectedCLIs: [claude, codex, gemini], preferredCLI: .claude)

        XCTAssertEqual(AIEngineResolver.resolve(mode: .cli, task: .meetingNotes, capabilities: caps).engineId, "cli")
        XCTAssertEqual(AIEngineResolver.resolve(mode: .cli, task: .dictationCleanup, capabilities: caps).engineId, "apple")

        XCTAssertEqual(AIEngineResolver.selectedCLI(from: [codex, gemini], preferred: .auto)?.id, "codex")
        XCTAssertEqual(AIEngineResolver.selectedCLI(from: [claude, codex, gemini], preferred: .gemini)?.id, "gemini")
        XCTAssertNil(AIEngineResolver.selectedCLI(from: [claude, gemini], preferred: .codex))
        XCTAssertTrue(Defaults.Keys.aiUseCLIInAuto.defaultValue)
    }

    func testHipaaModeBlocksRemoteEnginesAndAllowsLoopbackLocalAndApple() {
        let cli = DetectedCLI(id: "claude", name: "Claude Code", path: "/usr/local/bin/claude")

        // Remote BYOK, CLI, and remote HTTPS local endpoints must never be selected under HIPAA mode.
        let remoteBlocked = makeCapabilities(
            appleAvailable: true,
            byokConfigured: true,
            byokProvider: .openai,
            localAIReachable: true,
            localAIPreset: .custom,
            localAIEndpointURL: "https://llm.internal.example.com/v1",
            detectedCLIs: [cli],
            useCLIInAuto: true,
            hipaaMode: true
        )
        XCTAssertEqual(AIEngineResolver.resolve(mode: .auto, task: .transcriptAsk, capabilities: remoteBlocked).engineId, "apple")
        XCTAssertEqual(AIEngineResolver.resolve(mode: .byok, task: .meetingNotes, capabilities: remoteBlocked).engineId, "apple")
        XCTAssertEqual(AIEngineResolver.resolve(mode: .localAI, task: .meetingNotes, capabilities: remoteBlocked).engineId, "apple")
        XCTAssertEqual(AIEngineResolver.resolve(mode: .cli, task: .transcriptAsk, capabilities: remoteBlocked).engineId, "apple")

        // Loopback local AI stays permitted under HIPAA mode.
        let loopbackAllowed = makeCapabilities(
            appleAvailable: true,
            byokConfigured: true,
            localAIReachable: true,
            localAIPreset: .ollama,
            localAIEndpointURL: "http://127.0.0.1:11434/v1",
            detectedCLIs: [cli],
            useCLIInAuto: true,
            hipaaMode: true
        )
        XCTAssertEqual(AIEngineResolver.resolve(mode: .auto, task: .transcriptAsk, capabilities: loopbackAllowed).engineId, "local_ai")
        XCTAssertEqual(AIEngineResolver.resolve(mode: .localAI, task: .meetingNotes, capabilities: loopbackAllowed).engineId, "local_ai")
    }

    func testNamedBYOKProvidersIgnoreStaleCustomBaseURL() {
        let staleCustom = "https://attacker.example.com/v1"
        XCTAssertEqual(
            AIEngineProviderResolutionCheck.resolved(provider: .openai, custom: staleCustom),
            "https://api.openai.com/v1"
        )
        XCTAssertEqual(
            AIEngineProviderResolutionCheck.resolved(provider: .gemini, custom: staleCustom),
            "https://generativelanguage.googleapis.com/v1beta/openai"
        )
        XCTAssertEqual(
            LocalAIMeetingRefiner.chatCompletionsURL(from: AIBYOKProvider.gemini.defaultBaseURL)?.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"
        )
        XCTAssertEqual(
            AIEngineProviderResolutionCheck.resolved(provider: .openrouter, custom: staleCustom),
            "https://openrouter.ai/api/v1"
        )
        XCTAssertEqual(
            AIEngineProviderResolutionCheck.resolved(provider: .anthropic, custom: staleCustom),
            "https://api.anthropic.com/v1/messages"
        )
        XCTAssertEqual(
            AIEngineProviderResolutionCheck.resolved(provider: .custom, custom: staleCustom),
            staleCustom
        )
    }

    func testMaskAPIKeyHidesSecretMaterial() {
        XCTAssertNil(AIEngineResolver.maskAPIKey("   "))
        XCTAssertEqual(AIEngineResolver.maskAPIKey("short"), "••••")
        let masked = AIEngineResolver.maskAPIKey("sk-ant-api03-very-secret-1234")
        XCTAssertEqual(masked, "sk-a…1234")
        XCTAssertFalse(masked?.contains("very-secret") ?? true)
    }

    func testEndpointValidationRejectsCredentialsQueryAndFragment() {
        XCTAssertTrue(LocalAIMeetingRefiner.isAllowedEndpointURL("http://127.0.0.1:11434/v1"))
        XCTAssertTrue(LocalAIMeetingRefiner.isAllowedEndpointURL("http://localhost:1234/v1"))
        XCTAssertTrue(LocalAIMeetingRefiner.isAllowedEndpointURL("https://openrouter.ai/api/v1"))
        XCTAssertFalse(LocalAIMeetingRefiner.isAllowedEndpointURL("http://example.com/v1"))
        XCTAssertFalse(LocalAIMeetingRefiner.isAllowedEndpointURL("ftp://127.0.0.1/v1"))
        XCTAssertFalse(LocalAIMeetingRefiner.isAllowedEndpointURL("https://user:secret@api.example.com/v1"))
        XCTAssertFalse(LocalAIMeetingRefiner.isAllowedEndpointURL("https://api.example.com/v1?token=secret"))
        XCTAssertFalse(LocalAIMeetingRefiner.isAllowedEndpointURL("https://api.example.com/v1#frag"))

        XCTAssertTrue(LocalAIMeetingRefiner.isLoopbackEndpointURL("http://127.0.0.1:11434/v1"))
        XCTAssertFalse(LocalAIMeetingRefiner.isLoopbackEndpointURL("https://api.openai.com/v1"))
        XCTAssertNotEqual(
            LocalAIMeetingRefiner.endpointOrigin(of: "http://127.0.0.1:11434/v1"),
            LocalAIMeetingRefiner.endpointOrigin(of: "http://127.0.0.1:1234/v1")
        )
    }

    func testStrictModelsParserRejectsHTMLAndArbitraryJSON() {
        let html = Data("<html><body><h1>Welcome</h1></body></html>".utf8)
        let arbitraryJSON = Data("{\"ok\":true}".utf8)
        let validEmptyOpenAI = Data("{\"data\":[]}".utf8)
        let validOllama = Data("{\"models\":[{\"name\":\"llama3.2\"}]}".utf8)

        XCTAssertNil(LocalAIMeetingRefiner.parseModelsResponseStrict(html))
        XCTAssertNil(LocalAIMeetingRefiner.parseModelsResponseStrict(arbitraryJSON))
        XCTAssertEqual(LocalAIMeetingRefiner.parseModelsResponseStrict(validEmptyOpenAI), [])
        XCTAssertEqual(LocalAIMeetingRefiner.parseModelsResponseStrict(validOllama), ["llama3.2"])
    }

    func testSafeHTTPStatusMessagesNeverEchoSecrets() {
        let msg401 = AIEngineService.safeHTTPStatusMessage(status: 401)
        XCTAssertTrue(msg401.contains("401"))
        XCTAssertFalse(msg401.contains("sk-"))
        XCTAssertTrue(AIEngineService.safeHTTPStatusMessage(status: 429).contains("429"))
        XCTAssertTrue(AIEngineService.safeHTTPStatusMessage(status: 503).contains("503"))
    }

    func testSubscriptionCLIRunnerBuildsIsolatedArgsForSupportedCLIsAndRejectsUnknown() async throws {
        let claude = DetectedCLI(id: "claude", name: "Claude Code", path: "/usr/local/bin/claude")
        let codex = DetectedCLI(id: "codex", name: "Codex CLI", path: "/usr/local/bin/codex")
        let gemini = DetectedCLI(id: "gemini", name: "Gemini CLI", path: "/usr/local/bin/gemini")
        let unknown = DetectedCLI(id: "unknown", name: "Unknown CLI", path: "/usr/local/bin/unknown")

        let claudeArgs = try SubscriptionCLIRunner.commandArguments(for: claude, systemPrompt: "sys")
        XCTAssertTrue(claudeArgs.contains("--tools"))
        XCTAssertTrue(claudeArgs.contains("--no-session-persistence"))

        let codexArgs = try SubscriptionCLIRunner.commandArguments(for: codex, systemPrompt: "sys")
        XCTAssertEqual(codexArgs, ["exec", "--sandbox", "read-only", "--skip-git-repo-check", "-"])
        XCTAssertEqual(
            SubscriptionCLIRunner.formattedStdinPayload(for: codex, systemPrompt: "sys", userPrompt: "hi"),
            "sys\n\nhi"
        )

        let geminiArgs = try SubscriptionCLIRunner.commandArguments(for: gemini, systemPrompt: "sys")
        XCTAssertEqual(geminiArgs, ["-p", ""])
        XCTAssertEqual(
            SubscriptionCLIRunner.formattedStdinPayload(for: gemini, systemPrompt: "sys", userPrompt: "hi"),
            "sys\n\nhi"
        )

        do {
            _ = try await SubscriptionCLIRunner.run(cli: unknown, systemPrompt: "sys", userPrompt: "hi")
            XCTFail("Expected invalidCLI error for unknown CLI")
        } catch let error as SubscriptionCLIRunner.CLIError {
            guard case .invalidCLI(let name) = error else {
                return XCTFail("Unexpected CLIError: \(error)")
            }
            XCTAssertEqual(name, "unknown")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSubscriptionCLIRunnerHandlesLargeStdinAndStderrWithoutDeadlock() async throws {
        let payload = String(repeating: "x", count: 140_000)
        // Fill stderr with >128KB BEFORE reading stdin to prove concurrent drainage & write prevent pipe deadlock.
        let result = try await SubscriptionCLIRunner.runProcess(
            executablePath: "/bin/sh",
            arguments: ["-c", "awk 'BEGIN{for(i=0;i<14000;i++) printf \"0123456789\" > \"/dev/stderr\"; exit 0}'; wc -c | tr -d ' \\n'"],
            stdinPayload: payload,
            timeoutSeconds: 10
        )
        XCTAssertEqual(result.status, 0)
        XCTAssertGreaterThanOrEqual(result.stderr.count, 140_000)
        XCTAssertEqual(String(data: result.stdout, encoding: .utf8), "140000")
    }

    func testSubscriptionCLIRunnerKillsSIGTERMResistantProcessOnTimeout() async {
        let started = Date()
        do {
            _ = try await SubscriptionCLIRunner.runProcess(
                executablePath: "/bin/sh",
                arguments: ["-c", "trap '' TERM; sleep 30"],
                stdinPayload: "hi",
                timeoutSeconds: 0.25,
                sigkillGraceSeconds: 0.15
            )
            XCTFail("Expected timeout error")
        } catch let error as SubscriptionCLIRunner.CLIError {
            guard case .timedOut = error else {
                return XCTFail("Unexpected CLIError: \(error)")
            }
            XCTAssertLessThan(Date().timeIntervalSince(started), 4.0)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSubscriptionCLIRunnerHonorsPreLaunchCancellation() async {
        let task = Task {
            try await Task.sleep(for: .milliseconds(50))
            return try await SubscriptionCLIRunner.runProcess(
                executablePath: "/bin/sh",
                arguments: ["-c", "echo should_not_run"],
                stdinPayload: "",
                timeoutSeconds: 5
            )
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSettingsManagerScopesLocalAndCustomBYOKKeysByOriginInMemory() {
        let store = InMemorySecretStore()
        let prevLocalEndpoint = Defaults[.localAIEndpointURL]
        let prevBYOKProvider = Defaults[.aiBYOKProvider]
        let prevBYOKBaseURL = Defaults[.aiBYOKBaseURL]
        let settings = SettingsManager(keychainAccess: store.keychainAccess)
        let origin1 = "http://127.0.0.1:11434/v1"
        let origin2 = "http://127.0.0.1:1234/v1"
        let custom1 = "https://one.invalid.example/v1"
        let custom2 = "https://two.invalid.example/v1"
        defer {
            Defaults[.localAIEndpointURL] = prevLocalEndpoint
            Defaults[.aiBYOKProvider] = prevBYOKProvider
            Defaults[.aiBYOKBaseURL] = prevBYOKBaseURL
            settings.localAIEndpointURL = prevLocalEndpoint
            settings.aiBYOKProvider = prevBYOKProvider
            settings.aiBYOKBaseURL = prevBYOKBaseURL
        }

        settings.localAIEndpointURL = origin1
        settings.localAIAPIKey = "local-secret-one"
        XCTAssertEqual(settings.localAIAPIKey(forEndpoint: origin1), "local-secret-one")
        XCTAssertEqual(settings.localAIAPIKey(forEndpoint: origin2), "")

        // Direct native mutation of localAIEndpointURL must immediately hide origin1's secret.
        settings.localAIEndpointURL = origin2
        XCTAssertEqual(settings.localAIAPIKey, "")

        settings.aiBYOKProvider = AIBYOKProvider.custom.rawValue
        settings.aiBYOKBaseURL = custom1
        settings.setBYOKAPIKey("custom-secret-one", for: .custom, customBaseURL: custom1)
        XCTAssertEqual(settings.byokAPIKey(for: .custom, customBaseURL: custom1), "custom-secret-one")
        XCTAssertEqual(settings.byokAPIKey(for: .custom, customBaseURL: custom2), "")
    }

    func testLegacyLocalAIKeyMigratesOnceToInitialOriginAndIsolatesNewOrigins() {
        let prevEndpoint = Defaults[.localAIEndpointURL]
        let prevPinned = Defaults[.legacyLocalAIKeyOrigin]
        let prevCaptured = Defaults[.legacyLocalAIKeyOriginCaptured]
        let initialEndpoint = "https://legacy-host.invalid.example/v1"
        let otherEndpoint = "https://other-host.invalid.example/v1"
        Defaults[.legacyLocalAIKeyOrigin] = nil
        Defaults[.legacyLocalAIKeyOriginCaptured] = false
        Defaults[.localAIEndpointURL] = initialEndpoint
        defer {
            Defaults[.localAIEndpointURL] = prevEndpoint
            Defaults[.legacyLocalAIKeyOrigin] = prevPinned
            Defaults[.legacyLocalAIKeyOriginCaptured] = prevCaptured
        }

        let store = InMemorySecretStore(["localAIAPIKey": "legacy-bearer-secret"])
        let settings = SettingsManager(keychainAccess: store.keychainAccess)

        // Legacy key is preserved for the configured destination and removed from the unscoped slot.
        XCTAssertEqual(settings.localAIAPIKey, "legacy-bearer-secret")
        XCTAssertNil(store.value(forKey: "localAIAPIKey"))
        XCTAssertEqual(
            store.value(forKey: "localAIAPIKey.https://legacy-host.invalid.example:443"),
            "legacy-bearer-secret"
        )

        // Switching to another endpoint must never send the migrated secret there.
        settings.localAIEndpointURL = otherEndpoint
        XCTAssertEqual(settings.localAIAPIKey, "")
    }

    func testLegacyLocalAIKeyPinnedAcrossUnreadableFirstLaunchNeverMigratesToNewServer() {
        let prevEndpoint = Defaults[.localAIEndpointURL]
        let prevPinned = Defaults[.legacyLocalAIKeyOrigin]
        let prevCaptured = Defaults[.legacyLocalAIKeyOriginCaptured]
        let endpointA = "https://server-a.invalid.example/v1"
        let endpointB = "https://server-b.invalid.example/v1"
        Defaults[.legacyLocalAIKeyOrigin] = nil
        Defaults[.legacyLocalAIKeyOriginCaptured] = false
        Defaults[.localAIEndpointURL] = endpointA
        defer {
            Defaults[.localAIEndpointURL] = prevEndpoint
            Defaults[.legacyLocalAIKeyOrigin] = prevPinned
            Defaults[.legacyLocalAIKeyOriginCaptured] = prevCaptured
        }

        // Launch 1: Keychain is temporarily unreadable; destination A is pinned before Keychain read.
        let store = InMemorySecretStore(["localAIAPIKey": "secret-for-a"], unreadable: true)
        let settingsLaunch1 = SettingsManager(keychainAccess: store.keychainAccess)
        XCTAssertEqual(Defaults[.legacyLocalAIKeyOrigin], "https://server-a.invalid.example:443")
        XCTAssertTrue(Defaults[.legacyLocalAIKeyOriginCaptured])
        XCTAssertEqual(store.value(forKey: "localAIAPIKey"), "secret-for-a")

        // User switches endpoint from A to B before restarting.
        settingsLaunch1.localAIEndpointURL = endpointB

        // Launch 2: Keychain becomes readable; legacy secret must bind to pinned origin A, never B.
        store.setUnreadable(false)
        let settingsLaunch2 = SettingsManager(keychainAccess: store.keychainAccess)
        XCTAssertNil(store.value(forKey: "localAIAPIKey"))
        XCTAssertEqual(store.value(forKey: "localAIAPIKey.https://server-a.invalid.example:443"), "secret-for-a")
        XCTAssertNil(store.value(forKey: "localAIAPIKey.https://server-b.invalid.example:443"))
        XCTAssertEqual(settingsLaunch2.localAIAPIKey, "")
        XCTAssertEqual(settingsLaunch2.localAIAPIKey(forEndpoint: endpointA), "secret-for-a")
    }

    func testFetchModelsAbortsTagsFallbackWhenAuthorizationRevokedMidProbe() async {
        let tracker = OSAllocatedUnfairLock<(paths: [String], allowed: Bool)>(initialState: ([], true))
        TestURLProtocol.handler = { req in
            // First GET (/v1/models) returns unrecognized HTML; revoke permission before /api/tags runs.
            tracker.withLock { state in
                state.paths.append(req.url?.path ?? "")
                state.allowed = false
            }
            return (200, Data("<html><body>Not models</body></html>".utf8))
        }

        let models = await AIEngineService.fetchModels(
            endpointURL: "https://remote-a.invalid.example/v1",
            session: makeMockURLSession(),
            authorize: {
                tracker.withLock { $0.allowed } ? .allowed(apiKey: "secret-token") : .denied
            }
        )
        XCTAssertNil(models)
        XCTAssertEqual(tracker.withLock { $0.paths }, ["/v1/models"])
    }

    func testNativeConnectionTestAbortsTagsFallbackWhenRevokedMidProbe() async {
        let tracker = OSAllocatedUnfairLock<(paths: [String], allowed: Bool)>(initialState: ([], true))
        TestURLProtocol.handler = { req in
            tracker.withLock { state in
                state.paths.append(req.url?.path ?? "")
                state.allowed = false
            }
            return (200, Data("<html><body>Not models</body></html>".utf8))
        }

        do {
            _ = try await LocalAIMeetingRefiner.testConnectionAndFetchModels(
                endpointURL: "https://remote-a.invalid.example/v1",
                apiKey: nil,
                session: makeMockURLSession(),
                authorizeAndKey: {
                    tracker.withLock { $0.allowed }
                        ? .allowed(apiKey: "secret-token")
                        : .denied
                }
            )
            XCTFail("Expected invalidEndpoint when native probe authorization is revoked")
        } catch let error as LocalAIRefinementError {
            guard case .invalidEndpoint = error else {
                return XCTFail("Unexpected LocalAIRefinementError: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(tracker.withLock { $0.paths }, ["/v1/models"])
    }

    func testTestConnectionRejectsHTML200AndAcceptsValidEmptyModels() async throws {
        let session = makeMockURLSession()

        // HTTP 200 HTML landing page must fail validation rather than reporting Connected.
        TestURLProtocol.handler = { _ in (200, Data("<html><body>Not an API</body></html>".utf8)) }
        do {
            _ = try await LocalAIMeetingRefiner.testConnectionAndFetchModels(
                endpointURL: "http://127.0.0.1:11434/v1",
                session: session
            )
            XCTFail("Expected invalidEndpoint for HTML HTTP 200 response")
        } catch let error as LocalAIRefinementError {
            guard case .invalidEndpoint = error else {
                return XCTFail("Unexpected LocalAIRefinementError: \(error)")
            }
        }

        // Valid empty OpenAI {"data":[]} payload is accepted cleanly even if /api/tags returns 404.
        TestURLProtocol.handler = { req in
            if req.url?.path.hasSuffix("/models") == true {
                return (200, Data("{\"data\":[]}".utf8))
            }
            return (404, Data("{\"error\":\"not found\"}".utf8))
        }
        let emptyModels = try await LocalAIMeetingRefiner.testConnectionAndFetchModels(
            endpointURL: "http://127.0.0.1:11434/v1",
            session: session
        )
        XCTAssertEqual(emptyModels, [])
    }

    func testRefineMeetingStopsBeforeSecondChunkWhenAuthorizationRevoked() async {
        let chunk1 = "**You** (00:00:05) <!-- speaker: you -->\n" + String(repeating: "Discussing roadmap milestones. ", count: 420)
        let chunk2 = "**Speaker 1** (00:05:10) <!-- speaker: p1 -->\n" + String(repeating: "Follow up on architecture review. ", count: 420)
        let fullTranscript = chunk1 + "\n\n" + chunk2

        final class CounterBox: @unchecked Sendable {
            private let lock = OSAllocatedUnfairLock<(count: Int, authorized: Bool)>(initialState: (0, true))
            func incrementAndRevokeAfterFirst() -> Int {
                lock.withLock { state in
                    state.count += 1
                    state.authorized = false
                    return state.count
                }
            }
            var isAuthorized: Bool { lock.withLock { $0.authorized } }
            var requestCount: Int { lock.withLock { $0.count } }
        }

        let state = CounterBox()
        let responsePayload = try! JSONSerialization.data(withJSONObject: [
            "choices": [["message": ["content": String(data: try! JSONSerialization.data(withJSONObject: ["refined_transcript": chunk1]), encoding: .utf8)!]]],
        ])
        TestURLProtocol.handler = { _ in
            _ = state.incrementAndRevokeAfterFirst()
            return (200, responsePayload)
        }

        let config = LocalAIRefinementConfig(
            endpointURL: "https://remote.invalid.example/v1",
            model: "local-model",
            apiKey: "secret",
            preset: .custom
        )
        do {
            _ = try await LocalAIMeetingRefiner.refineMeeting(
                originalTranscript: fullTranscript,
                attendees: [],
                liveNotes: nil,
                summaryStyle: .detailedNotes,
                config: config,
                session: makeMockURLSession(),
                authorizeDispatch: { state.isAuthorized }
            )
            XCTFail("Expected invalidEndpoint when authorization revoked before second chunk")
        } catch let error as LocalAIRefinementError {
            guard case .invalidEndpoint = error else {
                return XCTFail("Unexpected LocalAIRefinementError: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(state.requestCount, 1)
    }

    func testCompleteStopsInOfflineOrDictationDisabledStates() async {
        let store = InMemorySecretStore()
        let prevMode = Defaults[.aiProcessingMode]
        let prevCleanup = Defaults[.aiDictationCleanupEnabled]
        let settings = SettingsManager(keychainAccess: store.keychainAccess)
        defer {
            Defaults[.aiProcessingMode] = prevMode
            Defaults[.aiDictationCleanupEnabled] = prevCleanup
            settings.aiProcessingMode = prevMode
            settings.aiDictationCleanupEnabled = prevCleanup
        }

        settings.aiProcessingMode = AIProcessingMode.offline.rawValue
        let offlineRes = await AIEngineService.complete(
            system: "sys",
            user: "hello",
            task: .transcriptAsk,
            settings: settings
        )
        XCTAssertNil(offlineRes)

        settings.aiProcessingMode = AIProcessingMode.auto.rawValue
        settings.aiDictationCleanupEnabled = false
        let disabledDictationRes = await AIEngineService.complete(
            system: "sys",
            user: "hello",
            task: .dictationCleanup,
            settings: settings
        )
        XCTAssertNil(disabledDictationRes)
    }

    func testFetchModelsSkipsTagsFallbackWhenHostUnreachable() async {
        let recordedPaths = OSAllocatedUnfairLock<[String]>(initialState: [])
        defer {
            TestURLProtocol.errorHandler = nil
            TestURLProtocol.handler = nil
        }

        TestURLProtocol.errorHandler = { req in
            recordedPaths.withLock { $0.append(req.url?.path ?? "") }
            return URLError(.cannotConnectToHost)
        }
        let unreachableModels = await AIEngineService.fetchModels(
            endpointURL: "http://127.0.0.1:11434/v1",
            session: makeMockURLSession(),
            authorize: { .allowed(apiKey: nil) }
        )
        XCTAssertNil(unreachableModels)
        XCTAssertEqual(recordedPaths.withLock { $0 }, ["/v1/models"])

        // Non-transport HTTP 404 still falls back to Ollama's /api/tags.
        recordedPaths.withLock { $0.removeAll() }
        TestURLProtocol.errorHandler = nil
        TestURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            recordedPaths.withLock { $0.append(path) }
            if path.hasSuffix("/models") {
                return (404, Data("{\"error\":\"not found\"}".utf8))
            }
            return (200, Data("{\"models\":[{\"name\":\"llama3.2\"}]}".utf8))
        }
        let fallbackModels = await AIEngineService.fetchModels(
            endpointURL: "http://127.0.0.1:11434/v1",
            session: makeMockURLSession(),
            authorize: { .allowed(apiKey: nil) }
        )
        XCTAssertEqual(fallbackModels, ["llama3.2"])
        XCTAssertEqual(recordedPaths.withLock { $0 }, ["/v1/models", "/api/tags"])
    }

    private func withIsolatedSettings(
        _ body: (SettingsManager) async -> Void
    ) async {
        let prevMode = Defaults[.aiProcessingMode]
        let prevEndpoint = Defaults[.localAIEndpointURL]
        let prevHipaa = Defaults[.hipaaMode]
        let prevCloudExamples = Defaults[.cloudPersonalizationExamplesEnabled]
        let prevCleanup = Defaults[.aiDictationCleanupEnabled]
        let prevPinnedOrigin = Defaults[.legacyLocalAIKeyOrigin]
        let prevPinnedCaptured = Defaults[.legacyLocalAIKeyOriginCaptured]
        let prevInputDeviceUID = Defaults[.inputDeviceUID]
        let prevClamshellSwitchedToUID = Defaults[.clamshellMicSwitchedToUID]
        let prevClamshellPreSwitchUID = Defaults[.clamshellMicPreSwitchUID]
        let prevHotkeyTrigger = Defaults[.hotkeyTrigger]
        let prevHotkeyAlternateTriggers = Defaults[.hotkeyAlternateTriggers]
        let prevPrimedLanguages = Defaults[.primedLanguages]
        let store = InMemorySecretStore()
        let settings = SettingsManager(keychainAccess: store.keychainAccess)
        defer {
            TestURLProtocol.errorHandler = nil
            TestURLProtocol.handler = nil
            AIEngineService.invalidateProbeCache()
            Defaults[.aiProcessingMode] = prevMode
            Defaults[.localAIEndpointURL] = prevEndpoint
            Defaults[.hipaaMode] = prevHipaa
            Defaults[.cloudPersonalizationExamplesEnabled] = prevCloudExamples
            Defaults[.aiDictationCleanupEnabled] = prevCleanup
            Defaults[.legacyLocalAIKeyOrigin] = prevPinnedOrigin
            Defaults[.legacyLocalAIKeyOriginCaptured] = prevPinnedCaptured
            Defaults[.inputDeviceUID] = prevInputDeviceUID
            Defaults[.clamshellMicSwitchedToUID] = prevClamshellSwitchedToUID
            Defaults[.clamshellMicPreSwitchUID] = prevClamshellPreSwitchUID
            Defaults[.hotkeyTrigger] = prevHotkeyTrigger
            Defaults[.hotkeyAlternateTriggers] = prevHotkeyAlternateTriggers
            Defaults[.primedLanguages] = prevPrimedLanguages
        }
        await body(settings)
    }

    func testProbeCapabilitiesReusesCacheWhenAllowedAndInvalidates() async {
        await withIsolatedSettings { settings in
            let hitCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            settings.aiProcessingMode = AIProcessingMode.localAI.rawValue
            settings.localAIEndpointURL = "http://127.0.0.1:11434/v1"
            settings.hipaaMode = false

            TestURLProtocol.errorHandler = nil
            TestURLProtocol.handler = { req in
                if req.url?.path == "/v1/models" {
                    hitCount.withLock { $0 += 1 }
                    return (200, Data("{\"data\":[{\"id\":\"llama3.2\"}]}".utf8))
                }
                return (404, Data())
            }

            AIEngineService.invalidateProbeCache()
            let session = makeMockURLSession()
            let first = await AIEngineService.probeCapabilities(settings: settings, allowCache: true, session: session)
            let second = await AIEngineService.probeCapabilities(settings: settings, allowCache: true, session: session)
            XCTAssertTrue(first.localAIReachable)
            XCTAssertEqual(first.detectedLocalModels, ["llama3.2"])
            XCTAssertEqual(second.detectedLocalModels, ["llama3.2"])
            XCTAssertEqual(hitCount.withLock { $0 }, 1)

            AIEngineService.invalidateProbeCache()
            _ = await AIEngineService.probeCapabilities(settings: settings, allowCache: true, session: session)
            XCTAssertEqual(hitCount.withLock { $0 }, 2)
        }
    }

    func testCleanupDictationBypassesProbeForAppleAndCLIModeWithDefaultLocalEndpoint() async {
        await withIsolatedSettings { settings in
            settings.localAIEndpointURL = LocalAIProviderPreset.ollama.defaultEndpointURL
            settings.aiDictationCleanupEnabled = true
            settings.hipaaMode = false

            settings.aiProcessingMode = AIProcessingMode.apple.rawValue
            XCTAssertTrue(AIEngineService.shouldBypassProbeForAppleDictationCleanup(settings: settings))
            AIEngineService.invalidateProbeCache()
            let appleRes = await AIEngineService.cleanupDictation(
                transcript: "hello world",
                contextHint: nil,
                dictionaryTerms: [],
                settings: settings,
                appleCleanupOverride: { transcript, _, _ in "Cleaned: \(transcript)" }
            )
            XCTAssertEqual(appleRes?.text, "Cleaned: hello world")
            XCTAssertEqual(appleRes?.engineLabel, "Apple Intelligence (On-device)")
            XCTAssertFalse(AIEngineService.hasCachedProbeForTesting)

            settings.aiProcessingMode = AIProcessingMode.cli.rawValue
            XCTAssertTrue(AIEngineService.shouldBypassProbeForAppleDictationCleanup(settings: settings))
            AIEngineService.invalidateProbeCache()
            let cliRes = await AIEngineService.cleanupDictation(
                transcript: "hello world",
                contextHint: nil,
                dictionaryTerms: [],
                settings: settings,
                appleCleanupOverride: { transcript, _, _ in "Cleaned CLI: \(transcript)" }
            )
            XCTAssertEqual(cliRes?.text, "Cleaned CLI: hello world")
            XCTAssertEqual(cliRes?.engineLabel, "Apple Intelligence (On-device)")
            XCTAssertFalse(AIEngineService.hasCachedProbeForTesting)

            settings.aiProcessingMode = AIProcessingMode.byok.rawValue
            XCTAssertTrue(AIEngineService.shouldBypassProbeForAppleDictationCleanup(settings: settings))

            settings.aiProcessingMode = AIProcessingMode.localAI.rawValue
            XCTAssertFalse(AIEngineService.shouldBypassProbeForAppleDictationCleanup(settings: settings))

            settings.hipaaMode = true
            settings.localAIEndpointURL = "https://remote-llm.invalid.example/v1"
            XCTAssertTrue(AIEngineService.shouldBypassProbeForAppleDictationCleanup(settings: settings))

            settings.hipaaMode = false
            settings.localAIEndpointURL = LocalAIProviderPreset.ollama.defaultEndpointURL
            settings.aiProcessingMode = AIProcessingMode.auto.rawValue
            XCTAssertFalse(AIEngineService.shouldBypassProbeForAppleDictationCleanup(settings: settings))
        }
    }

    func testProbeCapabilitiesDoesNotServeStaleUnreachableCacheInLocalAIMode() async {
        await withIsolatedSettings { settings in
            let session = makeMockURLSession()
            settings.aiProcessingMode = AIProcessingMode.localAI.rawValue
            settings.localAIEndpointURL = "http://127.0.0.1:11434/v1"
            settings.hipaaMode = false

            // 1. Server initially offline: unreachable must not suppress detecting a newly started server.
            AIEngineService.invalidateProbeCache()
            TestURLProtocol.errorHandler = { _ in URLError(.cannotConnectToHost) }
            TestURLProtocol.handler = nil
            let initial = await AIEngineService.probeCapabilities(settings: settings, allowCache: true, session: session)
            XCTAssertFalse(initial.localAIReachable)

            TestURLProtocol.errorHandler = nil
            TestURLProtocol.handler = { req in
                if req.url?.path == "/v1/models" {
                    return (200, Data("{\"data\":[{\"id\":\"llama3.2\"}]}".utf8))
                }
                return (404, Data())
            }
            let recovered = await AIEngineService.probeCapabilities(settings: settings, allowCache: true, session: session)
            XCTAssertTrue(recovered.localAIReachable)
            XCTAssertEqual(recovered.detectedLocalModels, ["llama3.2"])

            // 2. Invalidation during an in-flight probe prevents the stale result from populating the cache.
            AIEngineService.invalidateProbeCache()
            TestURLProtocol.errorHandler = nil
            TestURLProtocol.handler = { req in
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        AIEngineService.invalidateProbeCache()
                    }
                }
                if req.url?.path == "/v1/models" {
                    return (200, Data("{\"data\":[{\"id\":\"llama3.2\"}]}".utf8))
                }
                return (404, Data())
            }
            _ = await AIEngineService.probeCapabilities(settings: settings, allowCache: false, session: session)
            XCTAssertFalse(AIEngineService.hasCachedProbeForTesting)
        }
    }

    func testCompleteEvictsPositiveLocalAICacheOnTransportFailure() async {
        await withIsolatedSettings { settings in
            let session = makeMockURLSession()
            settings.aiProcessingMode = AIProcessingMode.localAI.rawValue
            settings.localAIEndpointURL = "http://127.0.0.1:11434/v1"
            settings.hipaaMode = false
            settings.aiDictationCleanupEnabled = true

            AIEngineService.invalidateProbeCache()
            TestURLProtocol.errorHandler = nil
            TestURLProtocol.handler = { req in
                if req.url?.path == "/v1/models" {
                    return (200, Data("{\"data\":[{\"id\":\"llama3.2\"}]}".utf8))
                }
                return (404, Data())
            }
            let reachable = await AIEngineService.probeCapabilities(settings: settings, allowCache: true, session: session)
            XCTAssertTrue(reachable.localAIReachable)
            XCTAssertTrue(AIEngineService.hasCachedProbeForTesting)

            TestURLProtocol.handler = nil
            TestURLProtocol.errorHandler = { _ in URLError(.cannotConnectToHost) }
            var appleFallbackCount = 0
            let fallbackResult = await AIEngineService.complete(
                system: "sys",
                user: "hello",
                task: .dictationCleanup,
                settings: settings,
                session: session,
                appleCompletionOverride: { _, _ in
                    appleFallbackCount += 1
                    return "Apple cleaned fallback"
                }
            )
            XCTAssertEqual(fallbackResult?.text, "Apple cleaned fallback")
            XCTAssertEqual(fallbackResult?.engineLabel, "Apple Intelligence (On-device)")
            XCTAssertEqual(appleFallbackCount, 1)
            XCTAssertFalse(AIEngineService.hasCachedProbeForTesting)
        }
    }

    func testAutomaticProbeAbortsTagsFallbackWhenSwitchedToOfflineMidProbe() async {
        await withIsolatedSettings { settings in
            let session = makeMockURLSession()
            let recordedPaths = OSAllocatedUnfairLock<[String]>(initialState: [])
            settings.aiProcessingMode = AIProcessingMode.localAI.rawValue
            settings.localAIEndpointURL = "http://127.0.0.1:11434/v1"
            settings.hipaaMode = false

            AIEngineService.invalidateProbeCache()
            TestURLProtocol.errorHandler = nil
            TestURLProtocol.handler = { req in
                recordedPaths.withLock { $0.append(req.url?.path ?? "") }
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        settings.aiProcessingMode = AIProcessingMode.offline.rawValue
                    }
                }
                return (404, Data())
            }

            let capabilities = await AIEngineService.probeCapabilities(
                settings: settings,
                allowCache: false,
                session: session
            )
            XCTAssertFalse(capabilities.localAIReachable)
            XCTAssertEqual(recordedPaths.withLock { $0 }, ["/v1/models"])
            XCTAssertFalse(AIEngineService.hasCachedProbeForTesting)
        }
    }

    func testCleanupDictationStripsLeadingThinkBlocks() async {
        XCTAssertEqual(
            AIEngineService.strippingLeadingThinkBlocks("<think>reasoning here</think>\n\nHello Nik."),
            "Hello Nik."
        )
        await withIsolatedSettings { settings in
            settings.aiDictationCleanupEnabled = true
            settings.aiProcessingMode = AIProcessingMode.apple.rawValue
            let res = await AIEngineService.cleanupDictation(
                transcript: "hello nik",
                contextHint: nil,
                dictionaryTerms: [],
                settings: settings,
                appleCleanupOverride: { _, _, _ in "<think>internal note</think>\nHello Nik." }
            )
            XCTAssertEqual(res?.text, "Hello Nik.")
        }
    }
}

private enum AIEngineProviderResolutionCheck {
    static func resolved(provider: AIBYOKProvider, custom: String) -> String {
        provider.resolvedEndpointURL(customBaseURL: custom)
    }
}
