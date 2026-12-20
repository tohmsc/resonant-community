import AppKit

let firstArgument = CommandLine.arguments.dropFirst().first

// Clipboard polls must have their own AppKit cache and must not initialize
// the GUI, telemetry, or stores. This branch also works in the packaged app.
if firstArgument == AmbientClipboardWorker.argument {
    let status = MainActor.assumeIsolated {
        AmbientClipboardWorker.run(arguments: Array(CommandLine.arguments.dropFirst(2)))
    }
    exit(status)
} else if firstArgument == AmbientClipboardWorker.daemonArgument {
    let status = MainActor.assumeIsolated {
        AmbientClipboardWorker.runDaemon(arguments: Array(CommandLine.arguments.dropFirst(2)))
    }
    exit(status)
// When launched with --mcp, run as a headless MCP stdio server instead of the GUI.
} else if firstArgument == "--mcp" {
    Task { @MainActor in
        let dataStore = DataStore(storeURLOverride: AppRuntime.developmentStoreOverride())
        await dataStore.setup()
        let server = MCPServer(dataStore: dataStore)
        await server.run()
        exit(0)
    }
    RunLoop.main.run()
// When launched with --test-harness, run the headless observable test harness CLI.
} else if firstArgument == "--test-harness" {
    Task { @MainActor in
        let code = await HarnessCLI.run(arguments: CommandLine.arguments)
        exit(code)
    }
    RunLoop.main.run()
} else {
    let app = NSApplication.shared
    let delegate = MainActor.assumeIsolated { AppDelegate() }
    app.delegate = delegate
    app.run()
}
