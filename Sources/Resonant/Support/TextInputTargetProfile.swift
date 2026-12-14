import Foundation
import os

struct TextInputTargetProfile: Equatable {
    enum Kind: Equatable {
        case unknown, codexApp, cmuxApp, terminalApp, electronEditorApp, firefoxEngineBrowser
        case microsoftOfficeApp, claudeWeb, discordDesktop, discordWeb, googleDocsWeb, gmailWeb, protonMailWeb
        case webMailClient  // Outlook, Fastmail, Yahoo Mail, Hey, Tuta, Zoho
        case linkedInWeb, grokBotApp, grokWeb, t3Web
    }

    let kind: Kind

    init(bundleID: String?, windowTitle: String? = nil, browserURL: String? = nil, bundleURL: URL? = nil) {
        kind = Self.resolveKind(bundleID: bundleID, windowTitle: windowTitle, browserURL: browserURL, bundleURL: bundleURL)
    }

    var bypassesAXValueInsertion: Bool {
        switch kind {
        case .codexApp, .terminalApp, .electronEditorApp, .firefoxEngineBrowser, .microsoftOfficeApp, .claudeWeb, .discordDesktop, .discordWeb, .googleDocsWeb, .gmailWeb, .protonMailWeb, .webMailClient, .linkedInWeb, .grokBotApp, .grokWeb, .t3Web:
            return true
        // Conductor (.cmuxApp) renders its composer in WKWebView (it's a Tauri
        // app), NOT Chromium/Electron. WebKit honors AX value writes — they fire
        // DOM input events — so AX insertion lands, and unlike synthetic Cmd+V it
        // is immune to Secure Event Input from Conductor's embedded terminal/PTY
        // panes. Keep it on the AX-insertion-first path (it still falls back to
        // Cmd+V when AX is unavailable). Bypassing AX here (the Chromium-webview
        // policy) left Cmd+V as the sole delivery path and regressed paste into
        // Conductor to the "Copied to clipboard" fallback.
        case .cmuxApp, .unknown:
            return false
        }
    }

    var bypassesCorrectionReadback: Bool {
        switch kind {
        case .codexApp, .cmuxApp, .terminalApp, .electronEditorApp, .firefoxEngineBrowser, .microsoftOfficeApp, .claudeWeb, .discordDesktop, .discordWeb, .grokBotApp, .grokWeb, .t3Web:
            return true
        case .unknown, .googleDocsWeb, .gmailWeb, .protonMailWeb, .webMailClient, .linkedInWeb:
            return false
        }
    }

    var prefersDirectTyping: Bool {
        switch kind {
        case .terminalApp:
            return true
        case .unknown, .codexApp, .cmuxApp, .electronEditorApp, .firefoxEngineBrowser, .microsoftOfficeApp, .claudeWeb, .discordDesktop, .discordWeb, .googleDocsWeb, .gmailWeb, .protonMailWeb, .webMailClient, .linkedInWeb, .grokBotApp, .grokWeb, .t3Web:
            return false
        }
    }

    /// Some targets reject AX writes but still expose a reliable enough
    /// read-only AX text snapshot that keyboard delivery should be treated as
    /// failed when it cannot be verified.
    var requiresVerifiedKeyboardDelivery: Bool {
        switch kind {
        case .unknown, .codexApp, .cmuxApp, .terminalApp, .electronEditorApp, .firefoxEngineBrowser, .microsoftOfficeApp, .claudeWeb, .discordDesktop, .discordWeb, .googleDocsWeb, .gmailWeb, .protonMailWeb, .webMailClient, .linkedInWeb, .grokBotApp, .grokWeb, .t3Web:
            return false
        }
    }

    var capturesFocusedFieldValue: Bool { !isChatComposerSurface }
    var collectsVisibleTextSnippets: Bool { !isChatComposerSurface }

    var isChatComposerSurface: Bool {
        switch kind {
        case .codexApp, .claudeWeb, .discordDesktop, .discordWeb:
            return true
        case .unknown, .cmuxApp, .terminalApp, .electronEditorApp, .firefoxEngineBrowser, .microsoftOfficeApp, .googleDocsWeb, .gmailWeb, .protonMailWeb, .webMailClient, .linkedInWeb, .grokBotApp, .grokWeb, .t3Web:
            return false
        }
    }

    var autoSendDelay: Duration {
        switch kind {
        case .codexApp, .cmuxApp, .grokBotApp:
            return .milliseconds(180)
        case .claudeWeb, .discordDesktop, .discordWeb, .linkedInWeb, .grokWeb, .t3Web:
            return .milliseconds(220)
        case .terminalApp, .electronEditorApp, .firefoxEngineBrowser, .microsoftOfficeApp, .googleDocsWeb, .gmailWeb, .protonMailWeb, .webMailClient, .unknown:
            return .milliseconds(80)
        }
    }

    // Electron-based editors whose webview inputs silently accept AX writes
    // without firing DOM events — bypass AX and use Cmd+V instead.
    private static let electronEditorBundleIDs: Set<String> = [
        "com.microsoft.vscode",
        "com.todesktop.230313mzl4w4u92",  // Cursor (AI code editor)
        "com.t3tools.t3code",
    ]

    private static let exactBundleIDRules: [(kind: Kind, ids: Set<String>)] = [
        (.codexApp, ["com.openai.codex"]),
        // The CMUX desktop app currently ships as Conductor.app with this bundle identifier.
        (.cmuxApp, ["com.conductor.app"]),
        // Firefox-engine browsers whose AX implementation inserts
        // kAXSelectedTextAttribute at position 0 instead of the cursor.
        (.firefoxEngineBrowser, [
            "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
            "app.zen-browser.desktop", "io.github.nicholasbeach.zen-browser",
        ]),
        (.terminalApp, ["com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.warp-stable"]),
        // Microsoft Office desktop apps use a custom paginated document canvas
        // whose flat UTF-16 AXValue/AXSelectedTextRange offsets drift from the
        // live caret — bypass AX insertion/readback and deliver via Cmd+V.
        (.microsoftOfficeApp, ["com.microsoft.word", "com.microsoft.powerpoint", "com.microsoft.excel", "com.microsoft.onenote.mac"]),
        (.discordDesktop, ["com.hnc.discord", "com.hnc.discordcanary", "com.hnc.discordptb"]),
    ]

    private static let microsoftWordWebHosts = [
        "word.cloud.microsoft", "word-edit.officeapps.live.com", "word-view.officeapps.live.com",
    ]

    private static let webHostRules: [(kind: Kind, hosts: [String])] = [
        (.googleDocsWeb, ["docs.google.com"]),
        (.microsoftOfficeApp, microsoftWordWebHosts),
        (.gmailWeb, ["mail.google.com"]),
        (.claudeWeb, ["claude.ai", "anthropic.com"]),
        (.discordWeb, ["discord.com", "discordapp.com"]),
        (.linkedInWeb, ["linkedin.com"]),
        (.protonMailWeb, ["mail.proton.me", "protonmail.com"]),
        (.webMailClient, [
            "outlook.live.com", "outlook.office.com", "outlook.office365.com",
            "app.fastmail.com", "mail.yahoo.com", "app.hey.com",
            "app.tuta.com", "mail.tutanota.com", "mail.zoho.com", "mail.zoho.eu", "canarymail.io",
        ]),
        (.grokWeb, ["grok.com"]),
        (.t3Web, ["t3.chat", "t3.codes"]),
    ]

    private static let browserTitleRules: [(kind: Kind, needles: [String])] = [
        (.googleDocsWeb, ["google docs"]),
        (.gmailWeb, ["gmail"]),
        (.claudeWeb, ["claude"]),
        (.discordWeb, ["discord"]),
        (.linkedInWeb, ["linkedin"]),
        (.protonMailWeb, ["proton mail", "protonmail"]),
        (.webMailClient, ["outlook", "fastmail", "yahoo mail", "tuta mail", "tutanota", "zoho mail", "canary mail"]),
        (.t3Web, ["t3 code", "t3 chat"]),
        (.grokWeb, ["grokbot", "grok bot"]),
    ]

    private static let electronFrameworkNames = [
        "Electron Framework.framework",
        "Chromium Embedded Framework.framework",
    ]

    private static let electronShellCache = OSAllocatedUnfairLock(initialState: [String: Bool]())

    private static func resolveKind(
        bundleID: String?,
        windowTitle: String?,
        browserURL: String?,
        bundleURL: URL?
    ) -> Kind {
        let parsedURL = normalizedURL(from: browserURL)
        let normalizedBundleID = normalize(bundleID)
        if let id = normalizedBundleID {
            if let matched = exactBundleIDRules.first(where: { $0.ids.contains(id) }) {
                if matched.kind == .firefoxEngineBrowser,
                   isMicrosoftWordWebHost(parsedURL)
                    || (normalize(windowTitle).map {
                        isMicrosoftWordWindowTitle($0, browserURL: parsedURL)
                    } ?? false) {
                    return .microsoftOfficeApp
                }
                return matched.kind
            }
            if isElectronEditorBundleID(id) { return .electronEditorApp }
            if isGrokBotBundleID(id) { return .grokBotApp }
        }

        if let url = parsedURL,
           let host = url.host?.lowercased(),
           !host.isEmpty {
            if let matched = webHostRules.first(where: { rule in rule.hosts.contains { isHost(host, $0) } }) {
                return matched.kind
            }
            if isGrokXPath(host: host, path: url.path) { return .grokWeb }
        }

        if BrowserCatalog.isBrowser(normalizedBundleID) {
            if let title = normalize(windowTitle) {
                if isMicrosoftWordWindowTitle(title, browserURL: parsedURL) {
                    return .microsoftOfficeApp
                }
                if let matched = browserTitleRules.first(where: { rule in rule.needles.contains { title.contains($0) } }) {
                    return matched.kind
                }
                if isHeyMailWindowTitle(title) { return .webMailClient }
                if isGrokWindowTitle(title) { return .grokWeb }
            }
            return .unknown
        }

        if let bundleURL {
            if let appName = normalize(bundleURL.deletingPathExtension().lastPathComponent) {
                if isGrokBotAppName(appName) { return .grokBotApp }
                if isT3CodeAppName(appName) { return .electronEditorApp }
            }
            if isElectronOrChromiumShell(bundleURL: bundleURL) { return .electronEditorApp }
        }

        return .unknown
    }

    private static func isElectronEditorBundleID(_ id: String) -> Bool {
        electronEditorBundleIDs.contains(id) || id.hasPrefix("com.t3tools.t3code.")
    }

    private static func isGrokBotBundleID(_ id: String) -> Bool {
        id == "ai.x.grok" || id.hasPrefix("ai.x.grok.")
            || id == "com.xai.grok" || id.hasPrefix("com.xai.grok.")
            || id == "com.x.grok" || id.hasPrefix("com.x.grok.")
            || id.contains("grokbot") || id.contains("grok-bot")
    }

    private static func isGrokBotAppName(_ appName: String) -> Bool {
        appName == "grokbot" || appName == "grok bot" || appName == "grok"
            || appName.hasPrefix("grokbot ") || appName.hasPrefix("grok bot ") || appName.hasPrefix("grok-bot")
    }

    private static func isT3CodeAppName(_ appName: String) -> Bool {
        appName == "t3 code" || appName == "t3code"
            || appName.hasPrefix("t3 code ") || appName.hasPrefix("t3-code")
    }

    private static func isElectronOrChromiumShell(bundleURL: URL) -> Bool {
        let key = bundleURL.standardizedFileURL.path
        if let cached = electronShellCache.withLock({ $0[key] }) {
            return cached
        }
        let frameworksURL = bundleURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        let fm = FileManager.default
        let detected = electronFrameworkNames.contains {
            fm.fileExists(atPath: frameworksURL.appendingPathComponent($0, isDirectory: true).path)
        }
        electronShellCache.withLock { cache in
            if cache.count >= 128 { cache.removeAll() }
            cache[key] = detected
        }
        return detected
    }

    private static func containsDelimitedTitleToken(_ title: String, _ token: String) -> Bool {
        title == token
            || title.hasSuffix(" - \(token)") || title.hasSuffix(" — \(token)") || title.hasSuffix(" | \(token)")
            || title.hasPrefix("\(token) - ") || title.hasPrefix("\(token) — ") || title.hasPrefix("\(token) | ")
            || title.contains(" - \(token) - ") || title.contains(" — \(token) — ")
    }

    private static func isHeyMailWindowTitle(_ title: String) -> Bool {
        containsDelimitedTitleToken(title, "hey")
            || title.contains("hey mail") || title.contains("hey.com")
    }

    private static func isGrokWindowTitle(_ title: String) -> Bool {
        containsDelimitedTitleToken(title, "grok")
            || title == "grok.com" || title == "grok / x" || title.hasPrefix("grok / ")
            || title.contains(" | grok | ") || title.contains(" - grok — ") || title.contains(" — grok - ")
    }

    private static func isSearchResultURL(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased(), let path = url?.path.lowercased() else { return false }
        return ((host.hasPrefix("google.") || host.contains(".google.")) && path.hasPrefix("/search"))
            || ((isHost(host, "bing.com") || isHost(host, "kagi.com")) && path.hasPrefix("/search"))
            || isHost(host, "duckduckgo.com")
            || isHost(host, "search.yahoo.com")
            || isHost(host, "search.brave.com")
            || isHost(host, "perplexity.ai")
    }

    private static func isMicrosoftWordWebHost(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased(), !host.isEmpty else { return false }
        return microsoftWordWebHosts.contains { isHost(host, $0) }
    }

    private static let trailingBrowserTitleNames: [String] = Array(
        Set(
            BrowserCatalog.allBundleIDs.compactMap {
                BrowserCatalog.displayName(for: $0)?.lowercased()
            } + ["mozilla firefox", "zen browser", "chrome"]
        )
    )
    .sorted { $0.count == $1.count ? $0 < $1 : $0.count > $1.count }

    private static func strippingTrailingBrowserName(from title: String) -> String {
        let separators = [" - ", " \u{2014} ", " \u{2013} ", " | "]
        for name in trailingBrowserTitleNames {
            for separator in separators {
                let suffix = separator + name
                if title.hasSuffix(suffix) {
                    return String(title.dropLast(suffix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return title
    }

    private static func isMicrosoftWordWindowTitle(
        _ title: String,
        browserURL: URL?
    ) -> Bool {
        guard !isSearchResultURL(browserURL) else { return false }
        let pageTitle = strippingTrailingBrowserName(from: title)
        let token = "microsoft word"
        return pageTitle == token
            || pageTitle.hasSuffix(" - \(token)")
            || pageTitle.hasSuffix(" \u{2014} \(token)")
            || pageTitle.hasSuffix(" \u{2013} \(token)")
            || pageTitle.hasSuffix(" | \(token)")
    }

    private static func isGrokXPath(host: String, path: String) -> Bool {
        let lowerPath = path.lowercased()
        return (isHost(host, "x.com") || isHost(host, "twitter.com"))
            && (lowerPath == "/i/grok" || lowerPath.hasPrefix("/i/grok/"))
    }

    private static func normalizedURL(from browserURL: String?) -> URL? {
        normalize(browserURL).flatMap(URL.init(string:))
    }

    private static func isHost(_ host: String, _ apex: String) -> Bool {
        host == apex || host.hasSuffix("." + apex)
    }

    private static func normalize(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }
}
