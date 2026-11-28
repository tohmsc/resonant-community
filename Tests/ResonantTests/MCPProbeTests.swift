import XCTest
@testable import Resonant

final class MCPProbeTests: XCTestCase {

    private func script(_ body: String) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-probe-\(UUID().uuidString).sh")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.path
    }

    func testProbeCountsToolsFromAServerThatAnswers() async throws {
        // Reads the three requests, then answers like a real server would.
        let path = try script("""
        read a; read b; read c
        echo '{"id":1,"jsonrpc":"2.0","result":{"protocolVersion":"2024-11-05"}}'
        echo '{"id":2,"jsonrpc":"2.0","result":{"tools":[{"name":"search"},{"name":"get_meeting"},{"name":"list_memos"}]}}'
        """)
        let result = await MCPProbe.run(executable: path, timeout: 5)
        XCTAssertEqual(result, .success(toolCount: 3))
    }

    func testProbeReportsAServerThatExitsOrHangs() async throws {
        let exits = try script("exit 1")
        guard case .failure = await MCPProbe.run(executable: exits, timeout: 5) else { return XCTFail("exit should fail") }
        let hangs = try script("sleep 30")
        let result = await MCPProbe.run(executable: hangs, timeout: 1)
        XCTAssertEqual(result, .failure("Server didn't answer within 1 seconds."))
    }

    func testParseErrorsAndPartialOutput() {
        XCTAssertNil(MCPProbe.parse(Data(#"{"id":1,"result":{}}"#.utf8)))
        XCTAssertEqual(MCPProbe.parse(Data("{\"id\":2,\"error\":{\"message\":\"boom\"}}\n".utf8)), .failure("Server replied with an error: boom"))
    }

    func testCodexCommandParsing() {
        let toml = """
        model = "x"

        [mcp_servers.resonant]
        command = "/Users/example/.local/bin/resonant-mcp"

        [mcp_servers.other]
        command = "/bin/other"
        """
        XCTAssertEqual(MCPConfigWriter.codexTOMLCommand(in: toml, serverKey: "resonant"), "/Users/example/.local/bin/resonant-mcp")
        XCTAssertNil(MCPConfigWriter.codexTOMLCommand(in: "[mcp_servers.other]\ncommand = \"x\"", serverKey: "resonant"))
        XCTAssertEqual(MCPConfigWriter.codexTOMLCommand(in: "[mcp_servers.resonant]\nargs = []", serverKey: "resonant"), "")
    }

    func testClientState() {
        let script = "/Users/example/.local/bin/resonant-mcp"
        XCTAssertEqual(MCPManager.state(installed: false, command: nil, script: script, serverOK: true), .notInstalled)
        XCTAssertEqual(MCPManager.state(installed: true, command: nil, script: script, serverOK: true), .notRegistered)
        XCTAssertEqual(MCPManager.state(installed: true, command: "/old/path", script: script, serverOK: true), .wrongPath)
        XCTAssertEqual(MCPManager.state(installed: true, command: script, script: script, serverOK: false), .serverFailed)
        XCTAssertEqual(MCPManager.state(installed: true, command: script, script: script, serverOK: true), .ok)
        // ChatGPT shares Codex's config: a CLI-only Mac must not show ChatGPT as connected.
        XCTAssertEqual(MCPManager.state(installed: false, command: script, script: script, serverOK: true), .notInstalled)
        XCTAssertEqual(MCPManager.state(installed: true, command: script, script: script, serverOK: true, disabled: true), .disabled)
        XCTAssertEqual(MCPManager.state(installed: true, command: nil, script: script, serverOK: true, unreadable: true), .manual)
    }
}

final class MCPConfigShapesTests: XCTestCase {

    private func tempConfig(_ text: String?) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-shapes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("settings.json")
        if let text { try text.write(to: url, atomically: true, encoding: .utf8) }
        return url
    }

    private func register(_ target: MCPManager.ConfigTarget) async {
        let script = target.url.deletingLastPathComponent().appendingPathComponent("bin/resonant-mcp")
        _ = await MCPConfigWriter(serverKey: "resonant").serializedInstallAndRegister(
            executablePath: "/Applications/Resonant.app/Contents/MacOS/Resonant",
            scriptURL: script, installDirectory: script.deletingLastPathComponent(),
            entryData: Data(#"{"command":"\#(script.path)"}"#.utf8), targets: [target], all: [target])
    }

    private func json(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func testDottedKeyAndTypedEntryKeepOtherSettings() async throws {
        let url = try tempConfig(#"{"amp.theme":"dark","amp.mcpServers":{"other":{"command":"x"}}}"#)
        let target = MCPManager.ConfigTarget(url: url, format: .jsonAt(keyPath: ["amp.mcpServers"], entry: .command))
        await register(target)
        let config = try json(url)
        XCTAssertEqual(config["amp.theme"] as? String, "dark")
        let servers = try XCTUnwrap(config["amp.mcpServers"] as? [String: Any])
        XCTAssertNotNil(servers["other"])
        XCTAssertNotNil(MCPConfigWriter.configuredCommand(target: target, serverKey: "resonant"))
    }

    func testNestedKeyPathWithStdioAndLocalArrayEntries() async throws {
        let vscode = MCPManager.ConfigTarget(url: try tempConfig(nil), format: .jsonAt(keyPath: ["servers"], entry: .typedStdio))
        await register(vscode)
        let entry = try XCTUnwrap((try json(vscode.url)["servers"] as? [String: Any])?["resonant"] as? [String: Any])
        XCTAssertEqual(entry["type"] as? String, "stdio")

        let opencode = MCPManager.ConfigTarget(url: try tempConfig(#"{"$schema":"https://opencode.ai/config.json"}"#),
                                               format: .jsonAt(keyPath: ["mcp"], entry: .localArray))
        await register(opencode)
        let oc = try XCTUnwrap((try json(opencode.url)["mcp"] as? [String: Any])?["resonant"] as? [String: Any])
        XCTAssertEqual(oc["type"] as? String, "local")
        XCTAssertEqual((oc["command"] as? [String])?.count, 1)
        XCTAssertEqual(MCPConfigWriter.configuredCommand(target: opencode, serverKey: "resonant"), (oc["command"] as? [String])?.first)
    }

    func testCommentedJSONIsNeverRewritten() async throws {
        let text = "{\n  // Zed settings\n  \"theme\": \"One\"\n}"
        let url = try tempConfig(text)
        await register(MCPManager.ConfigTarget(url: url, format: .jsonAt(keyPath: ["context_servers"], entry: .command)))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    func testRepairKeepsTheUsersOwnSettings() async throws {
        // An old Resonant path with a custom timeout: refresh fixes the path only.
        let toml = try tempConfig(nil).deletingLastPathComponent().appendingPathComponent("config.toml")
        try "[mcp_servers.resonant]\ncommand = \"/old/place/resonant-mcp\"\nstartup_timeout_sec = 30\n\n[tools]\nweb_search = true\n"
            .write(to: toml, atomically: true, encoding: .utf8)
        let codex = MCPManager.ConfigTarget(url: toml, format: .codexToml)
        await register(codex)
        let text = try String(contentsOf: toml, encoding: .utf8)
        XCTAssertTrue(text.contains("startup_timeout_sec = 30"))
        XCTAssertTrue(text.contains("[tools]"))
        XCTAssertFalse(text.contains("/old/place"))
        XCTAssertEqual(text.components(separatedBy: "[mcp_servers.resonant]").count, 2)

        let url = try tempConfig(#"{"mcpServers":{"resonant":{"command":"/old/resonant-mcp","env":{"K":"V"},"timeout":60}}}"#)
        await register(MCPManager.ConfigTarget(url: url, format: .json))
        let entry = try XCTUnwrap((try json(url)["mcpServers"] as? [String: Any])?["resonant"] as? [String: Any])
        XCTAssertEqual(entry["timeout"] as? Int, 60)
        XCTAssertEqual((entry["env"] as? [String: String])?["K"], "V")
        XCTAssertNotEqual(entry["command"] as? String, "/old/resonant-mcp")
    }

    func testAWorkingEntryIsNotRewritten() async throws {
        let url = try tempConfig(nil)
        let target = MCPManager.ConfigTarget(url: url, format: .json)
        await register(target)
        // The user adds their own key; the next refresh must leave the file byte-for-byte.
        var config = try json(url)
        var servers = config["mcpServers"] as! [String: Any]
        var entry = servers["resonant"] as! [String: Any]
        entry["timeout"] = 99
        servers["resonant"] = entry
        config["mcpServers"] = servers
        try JSONSerialization.data(withJSONObject: config).write(to: url)
        let before = try Data(contentsOf: url)
        await register(target)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testSomeoneElsesResonantEntryIsNeverTouched() async throws {
        let original = #"{"servers":{"resonant":{"command":"/Users/example/bin/team-mcp"}}}"#
        let url = try tempConfig(original)
        let target = MCPManager.ConfigTarget(url: url, format: .jsonAt(keyPath: ["servers"], entry: .typedStdio))
        await register(target)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original)
        let script = url.deletingLastPathComponent().appendingPathComponent("bin/resonant-mcp")
        _ = await MCPConfigWriter(serverKey: "resonant").serializedDeregisterAndRemove(all: [target], scriptURL: script)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original)
    }

    func testStatusForDisabledAndCommentedConfigs() throws {
        let off = try tempConfig(#"{"mcp":{"resonant":{"type":"local","command":["/x/resonant-mcp"],"enabled":false}}}"#)
        let status = MCPConfigWriter.entryStatus(target: .init(url: off, format: .jsonAt(keyPath: ["mcp"], entry: .localArray)), serverKey: "resonant")
        XCTAssertEqual(status.command, "/x/resonant-mcp")
        XCTAssertTrue(status.disabled)

        let commented = try tempConfig("{\n // mine\n \"servers\": {}\n}")
        let target = MCPManager.ConfigTarget(url: commented, format: .jsonAt(keyPath: ["servers"], entry: .typedStdio))
        XCTAssertTrue(MCPConfigWriter.entryStatus(target: target, serverKey: "resonant").unreadable)
        let hint = MCPConfigWriter.manualHint(for: target, serverKey: "resonant", commandPath: "/Users/example/.local/bin/resonant-mcp")
        XCTAssertTrue(hint.contains(#""servers""#))
        XCTAssertTrue(hint.contains(#""type":"stdio""#))
    }

    func testHealthLight() {
        func report(serverOK: Bool, _ states: [MCPManager.ClientCheck.State]) -> MCPManager.CheckReport {
            let client = MCPClientCatalog.all[0]
            return .init(serverOK: serverOK, toolCount: 3, serverDetail: "",
                         clients: states.map { .init(client: client, state: $0, detail: "") })
        }
        XCTAssertEqual(MCPManager.health(active: false, report: nil), .off)
        XCTAssertEqual(MCPManager.health(active: true, report: nil), .unknown)
        XCTAssertEqual(MCPManager.health(active: true, report: report(serverOK: true, [.ok, .manual, .notInstalled])), .ok)
        XCTAssertEqual(MCPManager.health(active: true, report: report(serverOK: true, [.ok, .notRegistered])), .warn)
        XCTAssertEqual(MCPManager.health(active: true, report: report(serverOK: false, [.ok])), .error)
    }

    func testCatalogIsWellFormed() {
        let all = MCPClientCatalog.all
        XCTAssertEqual(Set(all.map(\.id)).count, all.count, "ids are unique")
        XCTAssertEqual(Set(all.map(\.rawValue)).count, all.count, "names are unique")
        XCTAssertLessThanOrEqual(all.count, 50)
        for client in all {
            if let path = client.configPath { XCTAssertTrue(path.hasPrefix("~/"), "\(client.id) config is per-user") }
            else { XCTAssertNotNil(client.manualHint, "\(client.id) needs a manual hint") }
        }
    }
}

/// Read-only look at this Mac: `RESONANT_MCP_DIAG=1 swift test --filter MCPCatalogDiagnostics`.
final class MCPCatalogDiagnostics: XCTestCase {
    func testPrintThisMac() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RESONANT_MCP_DIAG"] == "1")
        for client in MCPClientCatalog.all where client.isInstalled {
            let command = client.configTarget.flatMap { MCPConfigWriter.configuredCommand(target: $0, serverKey: "resonant") }
            print("MCPDIAG \(client.rawValue): auto=\(client.canAutoRegister) command=\(command ?? "-")")
        }
    }
}
