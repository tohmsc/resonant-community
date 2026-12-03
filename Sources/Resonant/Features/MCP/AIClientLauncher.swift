import AppKit
import Foundation

/// Resolves macOS deep links, local CLI/app launches, and safe clipboard/browser
/// fallbacks when opening an AI client from Settings › AI Apps or dispatching a
/// voice command.
@MainActor
enum AIClientLauncher {
    struct TargetDescriptor: Identifiable, Sendable {
        let id: String
        let name: String
        let supportsPromptDeepLink: Bool
    }

    struct LaunchOutcome: Sendable {
        let opened: Bool
        let clientId: String
        let clientName: String
        let method: String
        let copiedToClipboard: Bool
        let message: String?
        let replyText: String?
        let steps: [String]
        let itemId: String?
        let deliveredPrompt: Bool

        init(
            opened: Bool,
            clientId: String,
            clientName: String,
            method: String,
            copiedToClipboard: Bool,
            message: String?,
            replyText: String? = nil,
            steps: [String] = [],
            itemId: String? = nil,
            deliveredPrompt: Bool = false
        ) {
            self.opened = opened
            self.clientId = clientId
            self.clientName = clientName
            self.method = method
            self.copiedToClipboard = copiedToClipboard
            self.message = message
            self.replyText = replyText
            self.steps = steps
            self.itemId = itemId
            self.deliveredPrompt = deliveredPrompt
        }
    }

    struct DeepLinkResolution: Sendable {
        let url: URL
        let includesPrompt: Bool
        let truncated: Bool
    }

    static let defaultChatPrompt = "Hello! I connected Resonant via MCP. Let's test my setup."

    /// Primary AI clients surfaced in Settings › Commands and the AI Apps launcher.
    static let commandTargets: [TargetDescriptor] = [
        TargetDescriptor(id: "claude-code", name: "Claude Code", supportsPromptDeepLink: true),
        TargetDescriptor(id: "claude-desktop", name: "Claude Desktop", supportsPromptDeepLink: true),
        TargetDescriptor(id: "openclaw", name: "OpenClaw", supportsPromptDeepLink: true),
        TargetDescriptor(id: "grokbot", name: "GrokBot", supportsPromptDeepLink: true),
        TargetDescriptor(id: "cursor", name: "Cursor", supportsPromptDeepLink: true),
        TargetDescriptor(id: "codex", name: "Codex", supportsPromptDeepLink: true),
        TargetDescriptor(id: "chatgpt", name: "ChatGPT", supportsPromptDeepLink: false),
        TargetDescriptor(id: "zed", name: "Zed", supportsPromptDeepLink: true),
        TargetDescriptor(id: "perplexity", name: "Perplexity", supportsPromptDeepLink: false),
        TargetDescriptor(id: "raycast", name: "Raycast", supportsPromptDeepLink: false),
        TargetDescriptor(id: "warp", name: "Warp", supportsPromptDeepLink: false),
        TargetDescriptor(id: "vscode", name: "VS Code", supportsPromptDeepLink: false),
        TargetDescriptor(id: "rex", name: "Rex", supportsPromptDeepLink: false),
    ]

    static func supportsPromptDeepLink(clientId: String) -> Bool {
        if let target = commandTargets.first(where: { $0.id == clientId }) {
            return target.supportsPromptDeepLink
        }
        return false
    }

    static func targetDescriptors() -> [TargetDescriptor] {
        var seen = Set(commandTargets.map(\.id))
        var result = commandTargets
        for client in MCPClientCatalog.all where !seen.contains(client.id) {
            seen.insert(client.id)
            result.append(
                TargetDescriptor(
                    id: client.id,
                    name: client.rawValue,
                    supportsPromptDeepLink: false
                )
            )
        }
        return result
    }

    /// Launches the requested client or dispatches `prompt` (and optional `folderPath`)
    /// using the best supported deep link, CLI, app bundle, or web fallback.
    @discardableResult
    static func open(
        clientId: String,
        prompt: String? = nil,
        folderPath: String? = nil,
        copyFallbackToClipboard: Bool = true
    ) -> LaunchOutcome {
        let trimmedPrompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePrompt = (trimmedPrompt?.isEmpty == false) ? trimmedPrompt : nil
        let normalizedFolder = normalizeFolderPath(folderPath)
        let catalogClient = MCPClientCatalog.all.first(where: { $0.id == clientId })
        let clientName = catalogClient?.rawValue
            ?? commandTargets.first(where: { $0.id == clientId })?.name
            ?? clientId

        let composedPrompt = composePrompt(
            effectivePrompt,
            folderPath: normalizedFolder,
            supportsNativeFolderParam: supportsNativeFolderParam(clientId: clientId)
        )

        // 1. Try native deep link if a handler app is registered on macOS.
        if let deep = resolveDeepLink(
            clientId: clientId,
            prompt: composedPrompt,
            folderPath: normalizedFolder
        ), hasURLHandler(for: deep.url), NSWorkspace.shared.open(deep.url) {
            let needsClipboard = composedPrompt != nil && (!deep.includesPrompt || deep.truncated)
            var copied = false
            if needsClipboard && copyFallbackToClipboard, let composedPrompt {
                copyToPasteboard(composedPrompt)
                copied = true
            }
            let deliveredPrompt = (composedPrompt == nil) || (deep.includesPrompt && !deep.truncated)
            let message: String
            if !deep.includesPrompt && copied {
                message = "Opened \(clientName). Prompt copied to clipboard — press ⌘V to paste."
            } else if deep.truncated && copied {
                message = "Opened \(clientName) (full prompt also copied to clipboard)."
            } else {
                message = "Opened \(clientName)."
            }
            return LaunchOutcome(
                opened: true,
                clientId: clientId,
                clientName: clientName,
                method: deep.includesPrompt ? "deeplink" : "app",
                copiedToClipboard: copied,
                message: message,
                deliveredPrompt: deliveredPrompt
            )
        }

        // 2. OpenClaw headless CLI fallback when `openclaw` binary is available.
        if clientId == "openclaw", let composedPrompt,
           let binary = resolveBinary(named: "openclaw"),
           launchProcess(
               executablePath: binary,
               arguments: ["agent", "--message", composedPrompt],
               workingDirectory: normalizedFolder
           )
        {
            return LaunchOutcome(
                opened: true,
                clientId: clientId,
                clientName: clientName,
                method: "cli",
                copiedToClipboard: false,
                message: "Sent command to OpenClaw CLI.",
                deliveredPrompt: true
            )
        }

        // 3. Open installed desktop application if present (and copy prompt so user can paste).
        var copied = false
        if copyFallbackToClipboard, let composedPrompt {
            copyToPasteboard(composedPrompt)
            copied = true
        }

        if let appURL = resolveInstalledApplicationURL(clientId: clientId, catalogClient: catalogClient),
           openApplicationSync(at: appURL)
        {
            return LaunchOutcome(
                opened: true,
                clientId: clientId,
                clientName: clientName,
                method: "app",
                copiedToClipboard: copied,
                message: copied
                    ? "Opened \(clientName). Prompt copied to clipboard — press ⌘V to paste."
                    : "Opened \(clientName).",
                deliveredPrompt: composedPrompt == nil
            )
        }

        // 4. Web fallback URL with query param when applicable.
        if let webURL = makeWebFallbackURL(clientId: clientId, prompt: composedPrompt),
           NSWorkspace.shared.open(webURL)
        {
            let webIncludesPrompt = !(composedPrompt ?? "").isEmpty
            return LaunchOutcome(
                opened: true,
                clientId: clientId,
                clientName: clientName,
                method: "web",
                copiedToClipboard: copied,
                message: "Opened \(clientName) in your browser.",
                deliveredPrompt: webIncludesPrompt
            )
        }

        return LaunchOutcome(
            opened: false,
            clientId: clientId,
            clientName: clientName,
            method: copied ? "clipboard" : "unavailable",
            copiedToClipboard: copied,
            message: copied
                ? "\(clientName) isn't installed locally. Copied prompt to clipboard."
                : "Could not find \(clientName) installed on this Mac.",
            deliveredPrompt: false
        )
    }

    // MARK: - URL builders (internal for unit tests)

    static func resolveDeepLink(
        clientId: String,
        prompt: String?,
        folderPath: String?
    ) -> DeepLinkResolution? {
        let nonEmptyPrompt = (prompt?.isEmpty == false) ? prompt : nil

        switch clientId {
        case "claude-code":
            var components = URLComponents(string: "claude-cli://open")
            var items: [URLQueryItem] = []
            if let folderPath, !folderPath.isEmpty {
                items.append(URLQueryItem(name: "cwd", value: folderPath))
            }
            if let nonEmptyPrompt {
                items.append(URLQueryItem(name: "q", value: nonEmptyPrompt))
            }
            components?.queryItems = items.isEmpty ? nil : items
            guard let url = components?.url else { return nil }
            return DeepLinkResolution(url: url, includesPrompt: nonEmptyPrompt != nil, truncated: false)

        case "claude-desktop":
            var components = URLComponents(string: "claude://claude.ai/new")
            if let nonEmptyPrompt {
                components?.queryItems = [URLQueryItem(name: "q", value: nonEmptyPrompt)]
            }
            guard let url = components?.url else { return nil }
            return DeepLinkResolution(url: url, includesPrompt: nonEmptyPrompt != nil, truncated: false)

        case "openclaw":
            var components = URLComponents(string: "openclaw://agent")
            if let nonEmptyPrompt {
                components?.queryItems = [URLQueryItem(name: "message", value: nonEmptyPrompt)]
            }
            guard let url = components?.url else { return nil }
            return DeepLinkResolution(url: url, includesPrompt: nonEmptyPrompt != nil, truncated: false)

        case "grokbot":
            var components = URLComponents(string: "grokbot://app/v1/prompt")
            var truncated = false
            if let nonEmptyPrompt {
                // GrokBot scheme expects single-line text capped around 1,000 characters.
                let flattened = nonEmptyPrompt
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                truncated = flattened.count > 1000
                let limited = String(flattened.prefix(1000))
                components?.queryItems = [URLQueryItem(name: "text", value: limited)]
            }
            guard let url = components?.url else { return nil }
            return DeepLinkResolution(url: url, includesPrompt: nonEmptyPrompt != nil, truncated: truncated)

        case "cursor":
            if let nonEmptyPrompt {
                var components = URLComponents(string: "cursor://anysphere.cursor-deeplink/prompt")
                let truncated = nonEmptyPrompt.count > 7500
                let limited = String(nonEmptyPrompt.prefix(7500))
                components?.queryItems = [URLQueryItem(name: "text", value: limited)]
                guard let url = components?.url else { return nil }
                return DeepLinkResolution(url: url, includesPrompt: true, truncated: truncated)
            }
            if let folderPath, !folderPath.isEmpty {
                let encodedPath = folderPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? folderPath
                guard let url = URL(string: "cursor://file\(encodedPath.hasPrefix("/") ? "" : "/")\(encodedPath)") else { return nil }
                return DeepLinkResolution(url: url, includesPrompt: false, truncated: false)
            }
            guard let url = URL(string: "cursor://") else { return nil }
            return DeepLinkResolution(url: url, includesPrompt: false, truncated: false)

        case "codex":
            var components = URLComponents(string: "codex://new")
            if let nonEmptyPrompt {
                components?.queryItems = [URLQueryItem(name: "query", value: nonEmptyPrompt)]
            }
            guard let url = components?.url else { return nil }
            return DeepLinkResolution(url: url, includesPrompt: nonEmptyPrompt != nil, truncated: false)

        case "chatgpt":
            guard let url = URL(string: "chatgpt://") else { return nil }
            return DeepLinkResolution(url: url, includesPrompt: false, truncated: false)

        case "zed":
            var components = URLComponents(string: "zed://agent")
            if let nonEmptyPrompt {
                components?.queryItems = [URLQueryItem(name: "prompt", value: nonEmptyPrompt)]
            }
            guard let url = components?.url else { return nil }
            return DeepLinkResolution(url: url, includesPrompt: nonEmptyPrompt != nil, truncated: false)

        case "perplexity":
            guard let url = URL(string: "perplexity://") else { return nil }
            return DeepLinkResolution(url: url, includesPrompt: false, truncated: false)

        case "raycast":
            guard let url = URL(string: "raycast://extensions/raycast/raycast-ai/ai-chat") else { return nil }
            return DeepLinkResolution(url: url, includesPrompt: false, truncated: false)

        case "warp":
            if let folderPath, !folderPath.isEmpty {
                var components = URLComponents(string: "warp://action/new_window")
                components?.queryItems = [URLQueryItem(name: "path", value: folderPath)]
                guard let url = components?.url else { return nil }
                return DeepLinkResolution(url: url, includesPrompt: false, truncated: false)
            }
            guard let url = URL(string: "warp://") else { return nil }
            return DeepLinkResolution(url: url, includesPrompt: false, truncated: false)

        case "vscode":
            if let folderPath, !folderPath.isEmpty {
                let encoded = folderPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? folderPath
                guard let url = URL(string: "vscode://file\(encoded.hasPrefix("/") ? "" : "/")\(encoded)") else { return nil }
                return DeepLinkResolution(url: url, includesPrompt: false, truncated: false)
            }
            guard let url = URL(string: "vscode://") else { return nil }
            return DeepLinkResolution(url: url, includesPrompt: false, truncated: false)

        default:
            return nil
        }
    }

    static func makeDeepLinkURL(
        clientId: String,
        prompt: String?,
        folderPath: String?
    ) -> URL? {
        resolveDeepLink(clientId: clientId, prompt: prompt, folderPath: folderPath)?.url
    }

    static func makeWebFallbackURL(clientId: String, prompt: String?) -> URL? {
        let baseString: String
        let queryParam: String
        switch clientId {
        case "claude-code":
            baseString = "https://claude.ai/code"
            queryParam = "q"
        case "claude-desktop":
            baseString = "https://claude.ai/new"
            queryParam = "q"
        case "cursor":
            baseString = "https://cursor.com/link/prompt"
            queryParam = "text"
        case "grokbot":
            baseString = "https://grok.com/"
            queryParam = "q"
        case "codex", "chatgpt":
            baseString = "https://chatgpt.com/"
            queryParam = "q"
        case "perplexity":
            baseString = "https://www.perplexity.ai/"
            queryParam = "q"
        default:
            return nil
        }
        var components = URLComponents(string: baseString)
        if let prompt, !prompt.isEmpty {
            components?.queryItems = [URLQueryItem(name: queryParam, value: prompt)]
        }
        return components?.url
    }

    // MARK: - Helpers

    private static func normalizeFolderPath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return (trimmed as NSString).expandingTildeInPath
    }

    private static func supportsNativeFolderParam(clientId: String) -> Bool {
        switch clientId {
        case "claude-code", "warp", "vscode":
            return true
        default:
            return false
        }
    }

    private static func composePrompt(
        _ prompt: String?,
        folderPath: String?,
        supportsNativeFolderParam: Bool
    ) -> String? {
        guard let prompt, !prompt.isEmpty else { return nil }
        guard !supportsNativeFolderParam, let folderPath, !folderPath.isEmpty else {
            return prompt
        }
        return "Workspace: \(folderPath)\n\n\(prompt)"
    }

    private static func hasURLHandler(for url: URL) -> Bool {
        NSWorkspace.shared.urlForApplication(toOpen: url) != nil
    }

    private static func resolveInstalledApplicationURL(
        clientId: String,
        catalogClient: MCPClientCatalog.Client?
    ) -> URL? {
        let extraBundleIDs: [String]
        switch clientId {
        case "claude-code", "claude-desktop":
            extraBundleIDs = ["com.anthropic.claudefordesktop"]
        case "grokbot":
            extraBundleIDs = ["ai.x.Grok", "com.xai.grok", "ai.x.GrokBot"]
        case "cursor":
            extraBundleIDs = ["com.todesktop.230313mzl4w4u92"]
        case "codex":
            extraBundleIDs = ["com.openai.codex"]
        case "chatgpt":
            extraBundleIDs = ["com.openai.chat"]
        case "zed":
            extraBundleIDs = ["dev.zed.Zed"]
        case "raycast":
            extraBundleIDs = ["com.raycast.macos"]
        case "warp":
            extraBundleIDs = ["dev.warp.Warp-Stable"]
        case "vscode":
            extraBundleIDs = ["com.microsoft.VSCode"]
        default:
            extraBundleIDs = []
        }

        let catalogBundleIDs: [String] = if clientId == "chatgpt" {
            // Catalog lists com.openai.codex because ChatGPT shares Codex's MCP config;
            // never launch Codex when the user explicitly asked for ChatGPT.
            (catalogClient?.bundleIds ?? []).filter { $0 != "com.openai.codex" }
        } else {
            catalogClient?.bundleIds ?? []
        }

        for bundleID in extraBundleIDs + catalogBundleIDs {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                return url
            }
        }

        let fm = FileManager.default
        for rawPath in (catalogClient?.detectPaths ?? []) {
            let expanded = (rawPath as NSString).expandingTildeInPath
            if expanded.hasSuffix(".app"), fm.fileExists(atPath: expanded) {
                return URL(fileURLWithPath: expanded)
            }
        }

        return nil
    }

    private static func openApplicationSync(at appURL: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: appURL.path) else { return false }
        return NSWorkspace.shared.open(appURL)
    }

    private static func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private static func resolveBinary(named name: String) -> String? {
        let fm = FileManager.default
        let envPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        let standardPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "~/.local/bin",
            "~/.npm-global/bin",
            "~/.openclaw/bin",
        ]
        for dir in standardPaths + envPaths where !dir.isEmpty {
            let expandedDir = (dir as NSString).expandingTildeInPath
            let candidate = (expandedDir as NSString).appendingPathComponent(name)
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func launchProcess(
        executablePath: String,
        arguments: [String],
        workingDirectory: String?
    ) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        if let workingDirectory, !workingDirectory.isEmpty {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: workingDirectory, isDirectory: &isDir), isDir.boolValue {
                process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
            }
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            return true
        } catch {
            return false
        }
    }
}
