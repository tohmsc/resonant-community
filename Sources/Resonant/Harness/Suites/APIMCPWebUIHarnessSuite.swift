import Foundation

/// Tests MCPServer over live in-memory stdio Pipes, WorkspaceQueryEngine/WorkspaceTools,
/// LocalAPIServer static security checks, and WebUIBridge contract conversions.
@MainActor
struct APIMCPWebUIHarnessSuite: HarnessSuite {
    let id = "api_mcp_webui"
    let title = "MCP Server, Local API & WebUI Bridge"
    let description = "Verifies live MCP JSON-RPC protocol over Pipes, WorkspaceQueryEngine search, token permissions, and WebUIBridge DTO mapping."

    func run(context: HarnessRunContext) async -> HarnessSuiteResult {
        await HarnessCaseRunner.executeSuite(
            id: id,
            title: title,
            description: description,
            context: context,
            cases: [
                HarnessCase("mcp_stdio_roundtrip", "MCPServer initialize, tools/list & tools/call over Pipe") {
                    try await runMCPRoundtripCase()
                },
                HarnessCase("local_api_token_permissions", "LocalAPIServer enforces 0600 permissions on isolated token file") {
                    try runTokenPermissionsCase()
                },
                HarnessCase("webui_bridge_contract", "WebUIBridge items, word count, legacy tabs & dev URL guard") {
                    try runWebUIBridgeCase()
                },
            ]
        )
    }

    private func runMCPRoundtripCase() async throws -> HarnessCaseOutcome {
        let sandbox = try HarnessSandbox(name: "mcp-e2e")
        defer { sandbox.cleanup() }
        let store = try await sandbox.makeDataStore()

        let entry = DictationEntry(
            id: UUID(),
            text: "Observable harness telemetry benchmark on Parakeet v3.",
            appName: "Cursor",
            bundleId: "com.todesktop.230313mzl4w4u92",
            wordCount: 7,
            duration: 3.2,
            mode: .dictation,
            date: Date()
        )
        _ = await store.save(entry)

        let input = Pipe()
        let output = Pipe()
        let requests = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search","arguments":{"query":"Parakeet"}}}"#,
        ].joined(separator: "\n") + "\n"

        input.fileHandleForWriting.write(Data(requests.utf8))
        input.fileHandleForWriting.closeFile()

        let server = MCPServer(
            dataStore: store,
            input: input.fileHandleForReading,
            output: output.fileHandleForWriting
        )
        await server.run()
        output.fileHandleForWriting.closeFile()

        let responseData = output.fileHandleForReading.readDataToEndOfFile()
        let responseText = String(data: responseData, encoding: .utf8) ?? ""
        let lines = responseText.split(separator: "\n").map(String.init)

        return HarnessCaseOutcome(
            summary: "MCPServer processed 3 JSON-RPC requests -> \(lines.count) response line(s) against isolated DataStore",
            assertions: [
                HarnessAssertionResult(name: "received_3_responses", passed: lines.count == 3, expected: "3", actual: "\(lines.count)"),
                HarnessAssertionResult(name: "initialize_protocol_ok", passed: responseText.contains(#""protocolVersion":"2024-11-05""#), expected: "2024-11-05", actual: "present=\(responseText.contains("2024-11-05"))"),
                HarnessAssertionResult(name: "tools_list_includes_search", passed: responseText.contains(#""search""#), expected: "contains search", actual: "present=\(responseText.contains("search"))"),
                HarnessAssertionResult(name: "search_returns_seeded_dictation", passed: responseText.contains("Observable harness telemetry benchmark"), expected: "seeded text found", actual: "found=\(responseText.contains("Observable harness telemetry benchmark"))"),
            ]
        )
    }

    private func runTokenPermissionsCase() throws -> HarnessCaseOutcome {
        let sandbox = try HarnessSandbox(name: "api-token-perm")
        defer { sandbox.cleanup() }
        let tokenURL = sandbox.fileURL("api.token")
        try "sandbox-secret-token".write(to: tokenURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tokenURL.path)

        LocalAPIServer.enforceTokenFilePermissions(at: tokenURL)
        let perms = try FileManager.default.attributesOfItem(atPath: tokenURL.path)[.posixPermissions] as? NSNumber

        return HarnessCaseOutcome(
            summary: "Enforced POSIX 0600 permissions on isolated token file",
            assertions: [
                HarnessAssertionResult(name: "token_mode_0600", passed: perms?.intValue == 0o600, expected: "0600", actual: String(format: "%04o", perms?.intValue ?? 0)),
            ]
        )
    }

    private func runWebUIBridgeCase() throws -> HarnessCaseOutcome {
        let now = Date()
        let feed = [
            FeedItem(id: UUID(), kind: .dictation, text: "First dictation", date: now, appName: "Slack", bundleId: nil, contextLabel: nil, windowTitle: nil, browserURL: nil, audioPath: nil, metadata: ["wordCount": "12"]),
            FeedItem(id: UUID(), kind: .achievement, text: "Level up", date: now, appName: nil, bundleId: nil, contextLabel: nil, windowTitle: nil, browserURL: nil, audioPath: nil, metadata: [:]),
            FeedItem(id: UUID(), kind: .meeting, text: "Weekly Sync", date: now, appName: "Zoom", bundleId: nil, contextLabel: nil, windowTitle: nil, browserURL: nil, audioPath: nil, metadata: ["title": "Weekly Sync", "wordCount": "300"]),
            FeedItem(id: UUID(), kind: .memo, text: "quick voice note", date: now, appName: nil, bundleId: nil, contextLabel: nil, windowTitle: nil, browserURL: nil, audioPath: nil, metadata: ["title": "Walk"]),
        ]
        let items = WebUIBridge.items(from: feed)
        let wordsToday = WebUIBridge.wordsToday(in: feed, now: now)
        let localhostAllowed = WebMainWindow.devServerURL(environment: ["RESONANT_WEBUI_DEV_URL": "http://localhost:5178"]) != nil
        let remoteBlocked = WebMainWindow.devServerURL(environment: ["RESONANT_WEBUI_DEV_URL": "https://evil.example.com"]) == nil

        return HarnessCaseOutcome(
            summary: "WebUIBridge mapped \(items.count) items (wordsToday=\(wordsToday)), localhost dev guard enforced",
            assertions: [
                HarnessAssertionResult(name: "drops_achievements_keeps_dictation_meeting_memo", passed: items.map(\.kind) == ["dictation", "meeting", "memo"], expected: "dictation,meeting,memo", actual: items.map(\.kind).joined(separator: ",")),
                HarnessAssertionResult(name: "words_today_sums_dictations_only", passed: wordsToday == 12, expected: "12", actual: "\(wordsToday)"),
                HarnessAssertionResult(name: "dev_server_localhost_only", passed: localhostAllowed && remoteBlocked, expected: "localhost only", actual: "local=\(localhostAllowed), blocked=\(remoteBlocked)"),
            ]
        )
    }
}
