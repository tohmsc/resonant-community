import Foundation

/// The AI apps Resonant connects to, most used first (top 50, macOS, local
/// stdio MCP only). Verified against each app's docs in November 2026.
///
/// Rules for entries:
/// - `config` is set only where the file is documented and plain JSON (or
///   Codex TOML) that Resonant can safely rewrite. Files with comments
///   (JSONC/JSON5), YAML, app databases, and paths we couldn't confirm get a
///   `manual` hint instead, so we never write somewhere the app won't read.
/// - Detection never relies on a folder Resonant itself creates for another
///   app (e.g. `~/.copilot` is written for VS Code, so Copilot CLI is found by
///   its binary only).
enum MCPClientCatalog {
    typealias Client = MCPManager.MCPClient

    /// Configs older Resonant versions wrote to that apps no longer read
    /// (Windsurf moved to ~/.config/devin). Turning MCP off cleans them too.
    static let retiredTargets: [MCPManager.ConfigTarget] = [
        .init(url: Client.expand("~/.codeium/windsurf/mcp_config.json"), format: .json),
    ]

    static let all: [Client] = [
        Client("claude-code", "Claude Code", paths: ["~/.claude"], binaries: ["claude"],
               config: "~/.claude.json"),
        Client("cursor", "Cursor", bundleIds: ["com.todesktop.230313mzl4w4u92"], paths: ["/Applications/Cursor.app"],
               binaries: ["cursor-agent"], config: "~/.cursor/mcp.json"),
        Client("vscode", "VS Code", bundleIds: ["com.microsoft.VSCode"], paths: ["/Applications/Visual Studio Code.app"],
               config: "~/Library/Application Support/Code/User/mcp.json",
               format: .jsonAt(keyPath: ["servers"], entry: .typedStdio)),
        Client("chatgpt", "ChatGPT", bundleIds: ["com.openai.codex"], paths: ["/Applications/ChatGPT.app"],
               config: "~/.codex/config.toml", format: .codexToml),
        Client("codex", "Codex", paths: ["~/.codex"], binaries: ["codex"],
               config: "~/.codex/config.toml", format: .codexToml),
        Client("claude-desktop", "Claude Desktop", bundleIds: ["com.anthropic.claudefordesktop"],
               paths: ["/Applications/Claude.app"],
               config: "~/Library/Application Support/Claude/claude_desktop_config.json"),
        Client("gemini-cli", "Gemini CLI", binaries: ["gemini"], config: "~/.gemini/settings.json"),
        Client("copilot-cli", "GitHub Copilot CLI", binaries: ["copilot"], config: "~/.copilot/mcp-config.json",
               format: .jsonAt(keyPath: ["mcpServers"], entry: .copilotLocal)),
        Client("windsurf", "Windsurf", bundleIds: ["com.exafunction.windsurf"],
               paths: ["/Applications/Windsurf.app", "/Applications/Devin.app", "~/.codeium/windsurf"],
               binaries: ["windsurf", "devin"], config: "~/.config/devin/mcp_config.json"),
        Client("cline", "Cline", paths: ["~/.cline"], binaries: ["cline"],
               config: "~/.cline/data/settings/cline_mcp_settings.json",
               format: .jsonAt(keyPath: ["mcpServers"], entry: .typedStdio)),
        Client("antigravity", "Antigravity", bundleIds: ["com.google.antigravity"],
               paths: ["/Applications/Antigravity.app", "~/.antigravity"], binaries: ["antigravity", "agy"],
               config: "~/.gemini/config/mcp_config.json"),
        Client("jetbrains", "JetBrains AI Assistant", paths: ["~/Library/Application Support/JetBrains"], config: nil,
               manual: "In your JetBrains IDE: Settings › Tools › AI Assistant › Model Context Protocol › Add, choose STDIO and paste the command."),
        Client("junie", "Junie", paths: ["~/.junie"], binaries: ["junie"], config: "~/.junie/mcp/mcp.json"),
        Client("kiro", "Kiro", bundleIds: ["dev.kiro.desktop"], paths: ["/Applications/Kiro.app", "~/.kiro"],
               binaries: ["kiro", "kiro-cli"], config: "~/.kiro/settings/mcp.json"),
        Client("opencode", "OpenCode", bundleIds: ["ai.opencode.desktop"], paths: ["/Applications/OpenCode.app"],
               binaries: ["opencode"], config: "~/.config/opencode/opencode.json",
               format: .jsonAt(keyPath: ["mcp"], entry: .localArray)),
        Client("zed", "Zed", bundleIds: ["dev.zed.Zed"], paths: ["/Applications/Zed.app"], binaries: ["zed"], config: nil,
               manual: "In ~/.config/zed/settings.json add \"context_servers\": { \"resonant\": { \"command\": \"<command>\" } }. Zed reloads it live."),
        Client("roo-code", "Roo Code", paths: ["~/Library/Application Support/Code/User/globalStorage/rooveterinaryinc.roo-cline"],
               config: "~/Library/Application Support/Code/User/globalStorage/rooveterinaryinc.roo-cline/settings/mcp_settings.json"),
        Client("kilo-code", "Kilo Code", paths: ["~/.config/kilo", "~/.kilocode"], binaries: ["kilo"], config: nil,
               manual: "In ~/.config/kilo/kilo.jsonc add under \"mcp\": \"resonant\": { \"type\": \"local\", \"command\": [\"<command>\"], \"enabled\": true }."),
        Client("amp", "Amp", paths: ["~/.config/amp"], binaries: ["amp"], config: "~/.config/amp/settings.json",
               format: .jsonAt(keyPath: ["amp.mcpServers"], entry: .command)),
        Client("warp", "Warp", bundleIds: ["dev.warp.Warp-Stable"], paths: ["/Applications/Warp.app"], config: "~/.warp/.mcp.json"),
        Client("continue", "Continue", paths: ["~/.continue"], binaries: ["cn"], config: nil,
               manual: "In ~/.continue/config.yaml add to mcpServers: - name: resonant, command: <command>."),
        Client("lm-studio", "LM Studio", paths: ["/Applications/LM Studio.app", "~/.lmstudio"], binaries: ["lms"],
               config: "~/.lmstudio/mcp.json"),
        Client("trae", "Trae", paths: ["/Applications/Trae.app"], binaries: ["trae"], config: nil,
               manual: "In Trae: Settings › MCP › Add › Add manually, and paste the command as a stdio server."),
        Client("qwen-code", "Qwen Code", paths: ["~/.qwen"], binaries: ["qwen"], config: "~/.qwen/settings.json"),
        Client("factory", "Factory Droid", paths: ["~/.factory"], binaries: ["droid"], config: "~/.factory/mcp.json",
               format: .jsonAt(keyPath: ["mcpServers"], entry: .typedStdio)),
        Client("auggie", "Augment Auggie", paths: ["~/.augment"], binaries: ["auggie"], config: "~/.augment/settings.json",
               format: .jsonAt(keyPath: ["mcpServers"], entry: .typedStdio)),
        Client("augment", "Augment Code", config: nil,
               manual: "In the Augment panel: Settings › MCP › + and paste the command."),
        Client("goose", "Goose", bundleIds: ["com.block.goose"], paths: ["/Applications/Goose.app"], binaries: ["goose"], config: nil,
               manual: "Run `goose configure` › Add Extension › Command-line Extension, name it resonant and paste the command."),
        Client("raycast", "Raycast", bundleIds: ["com.raycast.macos"], paths: ["/Applications/Raycast.app"], config: nil,
               manual: "In Raycast run Install MCP Server, name it Resonant and paste the command."),
        Client("crush", "Crush", paths: ["~/.config/crush"], binaries: ["crush"], config: "~/.config/crush/crush.json",
               format: .jsonAt(keyPath: ["mcp"], entry: .typedStdio)),
        Client("openclaw", "OpenClaw", paths: ["~/.openclaw"], binaries: ["openclaw"], config: "~/.openclaw/openclaw.json",
               format: .jsonAt(keyPath: ["mcp", "servers"], entry: .transportStdio)),
        Client("hermes", "Hermes Agent", paths: ["~/.hermes"], binaries: ["hermes"], config: nil,
               manual: "In ~/.hermes/config.yaml add under mcp_servers: resonant: { command: <command> }."),
        Client("cherry-studio", "Cherry Studio", bundleIds: ["com.kangfenmao.CherryStudio"], paths: ["/Applications/Cherry Studio.app"], config: nil,
               manual: "In Cherry Studio: Settings › MCP Servers › Add, choose STDIO and paste the command."),
        Client("jan", "Jan", bundleIds: ["jan.ai.app"], paths: ["/Applications/Jan.app"], binaries: ["jan"],
               config: "~/Library/Application Support/Jan/data/mcp_config.json",
               format: .jsonAt(keyPath: ["mcpServers"], entry: .activeCommand)),
        Client("anythingllm", "AnythingLLM", paths: ["/Applications/AnythingLLM.app"],
               config: "~/Library/Application Support/anythingllm-desktop/storage/plugins/anythingllm_mcp_servers.json"),
        Client("perplexity", "Perplexity", paths: ["/Applications/Perplexity.app"], config: nil,
               manual: "In Perplexity: Settings › Connectors › Add connector (needs the PerplexityXPC helper), and paste the command."),
        Client("msty", "Msty Studio", paths: ["/Applications/Msty Studio.app", "/Applications/Msty.app"], config: nil,
               manual: "In Msty: Toolbox › Tools › Add New Tool › STDIO / JSON, and paste the command."),
        Client("xcode", "Xcode", bundleIds: ["com.apple.dt.Xcode"], paths: ["/Applications/Xcode.app"], config: nil,
               manual: "Xcode's coding assistant reads agent settings from ~/Library/Developer/Xcode/CodingAssistant. Add Resonant there as a stdio server with the command."),
        Client("tabnine", "Tabnine", paths: ["~/.tabnine"], binaries: ["tabnine"], config: "~/.tabnine/agent/settings.json"),
        Client("pi", "pi", paths: ["~/.pi/agent"], binaries: ["pi"], config: "~/.pi/agent/mcp.json"),
        Client("amazon-q", "Amazon Q CLI", paths: ["~/.aws/amazonq"], binaries: ["q"], config: "~/.aws/amazonq/mcp.json"),
        Client("kimi", "Kimi Code", paths: ["~/.kimi-code"], binaries: ["kimi"], config: "~/.kimi-code/mcp.json"),
        Client("mistral-vibe", "Mistral Vibe", paths: ["~/.vibe"], binaries: ["vibe"], config: nil,
               manual: "In ~/.vibe/config.toml add an entry to mcp_servers with name = \"resonant\" and command = \"<command>\"."),
        Client("boltai", "BoltAI", paths: ["/Applications/BoltAI.app", "~/.boltai"], config: "~/.boltai/mcp.json"),
        Client("5ire", "5ire", paths: ["/Applications/5ire.app"], config: nil,
               manual: "In 5ire: Tools › New, choose a local (stdio) tool and paste the command."),
        Client("witsy", "Witsy", bundleIds: ["com.nabocorp.witsy"], paths: ["/Applications/Witsy.app"], config: nil,
               manual: "In Witsy: Settings › MCP › Add a custom server (stdio) and paste the command."),
        Client("void", "Void", bundleIds: ["com.voideditor.code"], paths: ["/Applications/Void.app"], binaries: ["void"],
               config: "~/.void-editor/mcp.json"),
        Client("rovo-dev", "Rovo Dev", paths: ["~/.rovodev"], config: nil,
               manual: "Run `acli rovodev mcp` to open its MCP config and add a stdio server named resonant with the command."),
    ]
}
