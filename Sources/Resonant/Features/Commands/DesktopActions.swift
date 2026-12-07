import AppKit
import Foundation

/// A concrete action on the user's Mac, run by the MCP write tools.
enum DesktopAction: Equatable, Sendable {
    case typeText(text: String, appHint: String?)
    case openURL(String)
    case openApp(name: String)
    case searchWorkspace(query: String)
    case draftTicket(title: String, body: String, service: TicketService)

    enum TicketService: Sendable {
        case linear
        case github
    }
}

struct DesktopActionResult: Equatable, Sendable {
    let success: Bool
    let summary: String
    let detail: String?

    static func ok(_ summary: String, detail: String? = nil) -> DesktopActionResult {
        DesktopActionResult(success: true, summary: summary, detail: detail)
    }

    static func failed(_ summary: String, detail: String? = nil) -> DesktopActionResult {
        DesktopActionResult(success: false, summary: summary, detail: detail)
    }
}

/// Maps a plain-language command ("open Slack", "google swift actors") to a
/// `DesktopAction` with fixed local rules. No model, no learned state.
enum DesktopCommandParser {
    static func action(for command: String) -> DesktopAction? {
        weatherAction(for: command)
            ?? explicitURLAction(for: command)
            ?? webSearchAction(for: command)
            ?? workspaceSearchAction(for: command)
            ?? openKnownAppAction(for: command)
            ?? ticketAction(for: command)
    }

    private static func folded(_ command: String) -> String {
        command
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
    }

    private static func weatherAction(for command: String) -> DesktopAction? {
        guard folded(command).contains("weather") else { return nil }

        let location = weatherLocation(from: command)
        let query = ["weather", location].compactMap { part in
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }.joined(separator: " ")

        return googleSearchAction(query: query)
    }

    private static func explicitURLAction(for command: String) -> DesktopAction? {
        let normalized = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns: [Regex<(Substring, Substring)>] = [
            #/(?i)\b(?:open|go to|visit)\s+(https?://[^\s]+)/#,
            #/(?i)\b(?:open|go to|visit)\s+([A-Za-z0-9.-]+\.[A-Za-z]{2,}(?:/[^\s]*)?)/#
        ]
        for pattern in patterns {
            if let match = firstCapture(pattern, in: normalized) {
                let url = match.lowercased().hasPrefix("http") ? match : "https://\(match)"
                return .openURL(url)
            }
        }
        return nil
    }

    private static func webSearchAction(for command: String) -> DesktopAction? {
        let normalized = folded(command)
        guard normalized.contains("google") || normalized.contains("search the web") else {
            return nil
        }

        let patterns: [Regex<(Substring, Substring)>] = [
            #/(?i)\b(?:google|search google for|search the web for|search for|look up|find)\s+(.+?)(?:\s+on\s+google)?$/#,
            #/(?i)\b(?:search|look up|find)\s+(.+?)\s+on\s+google$/#
        ]
        for pattern in patterns {
            guard var query = firstCapture(pattern, in: command) else { continue }
            query = cleanQuery(query)
            guard !query.isEmpty, query.lowercased() != "google" else { continue }
            return googleSearchAction(query: query)
        }
        return nil
    }

    private static func workspaceSearchAction(for command: String) -> DesktopAction? {
        let normalized = folded(command)
        let workspaceHints = [
            "workspace", "memory", "dictation", "dictations", "memo", "memos",
            "meeting", "meetings", "journal", "activity", "what did i say"
        ]
        guard workspaceHints.contains(where: normalized.contains) else { return nil }

        let patterns: [Regex<(Substring, Substring)>] = [
            #/(?i)\b(?:search|find|look up)\s+(?:my\s+)?(?:workspace|memory|dictations?|memos?|meetings?|journal|activity)\s+(?:for|about)?\s*(.+)$/#,
            #/(?i)\bwhat did i say about\s+(.+)$/#,
            #/(?i)\b(?:find|search)\s+(.+?)\s+in\s+(?:my\s+)?(?:workspace|memory|dictations?|memos?|meetings?|journal|activity)$/#
        ]
        for pattern in patterns {
            guard var query = firstCapture(pattern, in: command) else { continue }
            query = cleanQuery(query)
            guard !query.isEmpty else { continue }
            return .searchWorkspace(query: query)
        }
        return nil
    }

    private static let knownApps: [(aliases: [String], app: String)] = [
        (["slack"], "Slack"),
        (["safari"], "Safari"),
        (["chrome", "google chrome"], "Google Chrome"),
        (["linear"], "Linear"),
        (["cursor"], "Cursor"),
        (["claude", "claude code"], "Claude"),
        (["terminal"], "Terminal"),
        (["finder"], "Finder"),
        (["calendar"], "Calendar"),
        (["mail"], "Mail"),
        (["notes"], "Notes"),
        (["messages", "imessage"], "Messages"),
        (["notion"], "Notion"),
        (["figma"], "Figma"),
        (["github desktop"], "GitHub Desktop")
    ]

    private static func openKnownAppAction(for command: String) -> DesktopAction? {
        let normalized = folded(command)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = ["open up ", "open ", "launch ", "switch to ", "go to ", "bring up "]
        guard prefixes.contains(where: normalized.hasPrefix) else { return nil }

        let requestedApp = prefixes.reduce(normalized) { current, prefix in
            current.hasPrefix(prefix) ? String(current.dropFirst(prefix.count)) : current
        }
        let cleanedRequestedApp = requestedApp
            .replacingOccurrences(of: #"(?i)^the\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)\s+please$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)\s+(?:app|application|window)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let known = knownApps.first(where: { $0.aliases.contains(cleanedRequestedApp) }) else {
            return nil
        }
        return .openApp(name: known.app)
    }

    private static func ticketAction(for command: String) -> DesktopAction? {
        let normalized = folded(command)
        guard normalized.contains(#/\b(?:create|make|add|file|open)\s+(?:a\s+|an\s+|new\s+)?(?:linear\s+|github\s+)?(?:ticket|issue|task)\b|\b(?:linear|github)\b.*\b(?:ticket|issue|task)\b/#) else {
            return nil
        }

        let service: DesktopAction.TicketService = normalized.contains("github") ? .github : .linear
        let titlePatterns: [Regex<(Substring, Substring)>] = [
            #/(?i)\b(?:to|for)\s+(.+)$/#,
            #/(?i)\b(?:called|titled|named)\s+(.+)$/#,
            #/(?i)^\s*(?:create|make|add|file|open)\s+(?:a\s+|an\s+|new\s+)?(?:linear|github)?\s*(?:ticket|issue|task)\s+(.+)$/#
        ]

        let title = titlePatterns
            .compactMap { firstCapture($0, in: command).flatMap(cleanDictatedContent) }
            .first { !$0.isEmpty }
            ?? cleanDictatedContent(command)
            ?? "New task"

        return .draftTicket(title: title, body: "Created from Resonant command: \(command)", service: service)
    }

    private static func googleSearchAction(query: String) -> DesktopAction? {
        var components = URLComponents(string: "https://www.google.com/search")
        components?.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = components?.url else { return nil }
        return .openURL(url.absoluteString)
    }

    private static func weatherLocation(from command: String) -> String {
        guard let match = command.matches(of: #/(?i)\bin\s+(.+)$/#).last else { return "" }

        var location = String(match.1)
        let removals: [Regex<Substring>] = [
            #/(?i)\s+on\s+google\b.*$/#,
            #/(?i)\s+in\s+google\b.*$/#,
            #/(?i)\s+using\s+google\b.*$/#
        ]
        for pattern in removals {
            location = location.replacing(pattern, with: "")
        }
        return location.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanQuery(_ query: String) -> String {
        query
            .replacingOccurrences(of: #"(?i)\b(on|using)\s+google\b"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanDictatedContent(_ content: String) -> String? {
        let trimmed = content
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'`"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func firstCapture(_ regex: Regex<(Substring, Substring)>, in text: String) -> String? {
        text.firstMatch(of: regex).map { String($0.1) }
    }
}

/// Runs a `DesktopAction` with the app's own delivery and workspace search.
@MainActor
struct DesktopActionExecutor {
    let pasteManager: PasteManager
    let dataStore: DataStore

    func execute(_ action: DesktopAction) async -> DesktopActionResult {
        switch action {
        case .typeText(let text, let appHint):
            return await typeText(text, appHint: appHint)
        case .openURL(let urlString):
            return openURL(urlString)
        case .openApp(let name):
            return await openApp(name)
        case .searchWorkspace(let query):
            return await searchWorkspace(query)
        case .draftTicket(let title, let body, let service):
            return await draftTicket(title: title, body: body, service: service)
        }
    }

    private func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func typeText(_ text: String, appHint: String?) async -> DesktopActionResult {
        var targetApp = NSWorkspace.shared.frontmostApplication
        if let hint = appHint?.lowercased(),
           let hinted = NSWorkspace.shared.runningApplications.first(where: {
               $0.localizedName?.lowercased().contains(hint) == true
           }) {
            targetApp = hinted
        }

        let delivered = await pasteManager.deliver(
            text: text,
            copyToClipboard: true,
            autoPaste: true,
            autoSend: false,
            targetApplication: targetApp,
            deliveryMode: .automatic
        )

        let appName = targetApp?.localizedName ?? "the active app"
        return delivered ? .ok("Typed into \(appName)") : .failed("Failed to type into \(appName)")
    }

    private func openURL(_ urlString: String) -> DesktopActionResult {
        guard let url = URL(string: urlString) else {
            return .failed("Invalid URL: \(urlString)")
        }
        guard NSWorkspace.shared.open(url) else {
            return .failed("Could not open \(url.host ?? urlString)")
        }
        return .ok("Opened \(url.host ?? urlString)")
    }

    private func openApp(_ name: String) async -> DesktopActionResult {
        let workspace = NSWorkspace.shared

        if let running = workspace.runningApplications.first(where: {
            $0.localizedName?.lowercased() == name.lowercased()
        }) {
            let displayName = running.localizedName ?? name
            return running.activate() ? .ok("Switched to \(displayName)") : .failed("Could not switch to \(displayName)")
        }

        let appURL = URL(fileURLWithPath: "/Applications/\(name).app")
        if FileManager.default.fileExists(atPath: appURL.path) {
            return await withCheckedContinuation { continuation in
                workspace.openApplication(
                    at: appURL,
                    configuration: NSWorkspace.OpenConfiguration()
                ) { app, error in
                    if let error {
                        continuation.resume(returning: .failed("Could not open \(name)", detail: error.localizedDescription))
                    } else if app != nil {
                        continuation.resume(returning: .ok("Opened \(name)"))
                    } else {
                        continuation.resume(returning: .failed("Could not open \(name)"))
                    }
                }
            }
        }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-a", name]
        do {
            try task.run()
        } catch {
            return .failed("Could not open \(name)", detail: error.localizedDescription)
        }
        let status: Int32 = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                task.waitUntilExit()
                continuation.resume(returning: task.terminationStatus)
            }
        }
        return status == 0
            ? .ok("Opened \(name)")
            : .failed("Could not open \(name)", detail: "`open -a \(name)` exited with status \(status).")
    }

    private func searchWorkspace(_ query: String) async -> DesktopActionResult {
        let result = await WorkspaceTools.handle(
            tool: "search",
            arguments: ["query": .string(query), "limit": .int(5)],
            dataStore: dataStore
        )
        if result.isError {
            return .failed("Search failed", detail: result.errorMessage)
        }

        let items = result.payload.objectValue?["results"]?.arrayValue ?? []
        if items.isEmpty {
            return .ok("No results found for \"\(query)\"")
        }

        let summaries = items.prefix(3).map { item -> String in
            let object = item.objectValue ?? [:]
            let type = object["type"]?.stringValue ?? ""
            let text = object["text"]?.stringValue ?? ""
            return "[\(type)] \(text.prefix(100))"
        }
        return .ok("Found \(items.count) results for \"\(query)\"", detail: summaries.joined(separator: "\n"))
    }

    /// Opens the tracker and copies a draft: direct creation needs an API integration.
    private func draftTicket(
        title: String,
        body: String,
        service: DesktopAction.TicketService
    ) async -> DesktopActionResult {
        let draft = "Title: \(title)\nBody: \(body)"
        copyToClipboard(draft)
        switch service {
        case .linear:
            let opened = await openApp("Linear")
            if !opened.success, let url = URL(string: "https://linear.app") {
                NSWorkspace.shared.open(url)
            }
            return .ok(
                "Linear ticket ready: \(title)",
                detail: "\(draft)\n\nCopied draft to clipboard and opened Linear. Direct creation requires a Linear API integration."
            )
        case .github:
            if let url = URL(string: "https://github.com/issues") {
                NSWorkspace.shared.open(url)
            }
            return .ok(
                "GitHub issue ready: \(title)",
                detail: "\(draft)\n\nCopied draft to clipboard and opened GitHub issues. Direct creation requires a GitHub API integration."
            )
        }
    }
}
