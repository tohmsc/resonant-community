import Foundation

enum SurfaceClassifier {
    static func classify(hot: ContextExtractor.HotContext) -> SurfaceDescriptor {
        classify(
            appName: hot.appName,
            bundleId: hot.bundleId,
            windowTitle: hot.windowTitle,
            browserURL: hot.browserURL,
            focusedFieldContent: hot.focusedFieldContent
        )
    }

    static func classify(context: ContextExtractor.Context) -> SurfaceDescriptor {
        classify(
            appName: context.appName,
            bundleId: context.bundleId,
            windowTitle: context.windowTitle,
            browserURL: context.browserURL,
            focusedFieldContent: context.focusedFieldContent
        )
    }

    static func classify(
        appName: String?,
        bundleId: String?,
        windowTitle: String?,
        browserURL: String?,
        focusedFieldContent: String? = nil
    ) -> SurfaceDescriptor {
        let normalizedAppName = normalize(appName)?.lowercased() ?? ""
        let normalizedBundleId = normalize(bundleId)?.lowercased() ?? ""
        let normalizedWindowTitle = normalize(windowTitle) ?? ""
        let normalizedBrowserURL = normalize(browserURL)
        let host = hostName(from: normalizedBrowserURL)
        let normalizedHost = host?.lowercased() ?? ""
        let combined = [
            normalizedAppName,
            normalizedBundleId,
            normalizedWindowTitle.lowercased(),
        ].joined(separator: " ")

        let kind = surfaceKind(
            appName: normalizedAppName,
            bundleId: normalizedBundleId,
            windowTitle: normalizedWindowTitle,
            browserURL: normalizedBrowserURL,
            host: normalizedHost,
            combined: combined
        )
        let fieldKind = fieldKind(
            surfaceKind: kind,
            windowTitle: normalizedWindowTitle,
            browserURL: normalizedBrowserURL,
            focusedFieldContent: focusedFieldContent
        )

        return SurfaceDescriptor(
            kind: kind,
            appName: normalize(appName),
            bundleId: normalize(bundleId),
            windowTitle: normalize(windowTitle),
            browserURL: normalizedBrowserURL,
            siteHost: host,
            siteName: siteName(host: normalizedHost),
            fieldKind: fieldKind,
            conversationLabel: conversationLabel(
                kind: kind,
                appName: normalizedAppName,
                host: normalizedHost,
                windowTitle: normalizedWindowTitle
            ),
            documentLabel: documentLabel(kind: kind, windowTitle: normalizedWindowTitle),
            projectLabel: nil
        )
    }

    private static func surfaceKind(
        appName: String,
        bundleId: String,
        windowTitle: String,
        browserURL: String?,
        host: String,
        combined: String
    ) -> SurfaceKind {
        // Tier 1: Native app bundle IDs and explicit desktop app names.
        if bundleId == "com.apple.finder" || appName == "finder" {
            return .finder
        }
        if codeBundles.contains(bundleId) || codeApps.contains(appName) {
            return .code
        }
        if terminalBundles.contains(bundleId) || terminalApps.contains(appName) {
            return .terminal
        }
        if emailBundles.contains(bundleId) {
            return .email
        }
        if chatBundles.contains(bundleId) {
            return .chat
        }
        if docsBundles.contains(bundleId) {
            return .docs
        }

        // Tier 2: Known browser hosts and verified webmail URLs outrank arbitrary page titles.
        if EmailContextSupport.isVerifiedWebmailURL(browserURL) {
            return .email
        }
        if !host.isEmpty, let hostKind = authoritativeHostSurfaceKind(for: host) {
            return hostKind
        }

        // Tier 3: Window-title and generic metadata fallback.
        if containsAny(combined, emailNeedles) || EmailContextSupport.isWebmailAccountWindowTitle(windowTitle) {
            return .email
        }
        let lowercasedWindowTitle = windowTitle.lowercased()
        if matchesChatFallback(appName: appName, windowTitle: lowercasedWindowTitle, combined: combined) {
            return .chat
        }
        if matchesSocialFallback(appName: appName, windowTitle: lowercasedWindowTitle, combined: combined) {
            return .social
        }
        if containsAny(combined, taskNeedles) {
            return .task
        }
        if containsAny(combined, docsNeedles) {
            return .docs
        }
        if !host.isEmpty {
            return .browser
        }
        return .other
    }

    private static func fieldKind(
        surfaceKind: SurfaceKind,
        windowTitle: String,
        browserURL: String?,
        focusedFieldContent: String?
    ) -> FieldKind {
        let title = windowTitle.lowercased()
        let url = browserURL?.lowercased() ?? ""
        if surfaceKind == .search || title.contains("search") || url.contains("/search") {
            return .search
        }
        if surfaceKind == .terminal {
            return .terminal
        }
        if surfaceKind == .code {
            return .code
        }
        if surfaceKind == .social {
            return .comment
        }
        if surfaceKind == .email {
            if title.contains("reply") || (focusedFieldContent?.isEmpty == false) {
                return .reply
            }
            return .compose
        }
        if surfaceKind == .chat {
            return .compose
        }
        if surfaceKind == .docs {
            return .richText
        }
        if surfaceKind == .task {
            return .comment
        }
        return .unknown
    }

    private static func conversationLabel(
        kind: SurfaceKind,
        appName: String,
        host: String,
        windowTitle: String
    ) -> String? {
        guard [.email, .chat, .social, .task].contains(kind) else { return nil }
        let label = cleanedWindowTitle(windowTitle, appName: appName, host: host)
        return label.isEmpty ? nil : String(label.prefix(120))
    }

    private static func documentLabel(kind: SurfaceKind, windowTitle: String) -> String? {
        guard [.docs, .code, .browser].contains(kind) else { return nil }
        let label = cleanedWindowTitle(windowTitle, appName: "", host: "")
        return label.isEmpty ? nil : String(label.prefix(120))
    }

    private static func cleanedWindowTitle(_ title: String, appName: String, host: String) -> String {
        var parts = title
            .split(separator: "—")
            .flatMap { $0.split(separator: "-") }
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if let last = parts.last?.lowercased(),
           !appName.isEmpty,
           (last == appName || last.contains(appName)) {
            parts.removeLast()
        }
        if let last = parts.last?.lowercased(),
           !host.isEmpty,
           last.contains(host) {
            parts.removeLast()
        }
        return parts.first ?? title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func hostName(from browserURL: String?) -> String? {
        guard let raw = normalize(browserURL) else { return nil }
        let withScheme = raw.contains("://") ? raw : "https://\(raw)"
        guard !withScheme.contains(where: \.isWhitespace) else { return nil }
        var host: String
        if let components = URLComponents(string: withScheme, encodingInvalidCharacters: true),
           let encoded = components.encodedHost,
           !encoded.isEmpty,
           !encoded.contains("%") {
            host = encoded.lowercased()
        } else if let direct = URL(string: withScheme)?.host, !direct.isEmpty {
            host = direct.lowercased()
        } else {
            return nil
        }
        if host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty,
              !host.hasPrefix("."),
              !host.hasSuffix("."),
              !host.contains("..")
        else { return nil }
        let stripped = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return stripped.isEmpty ? nil : stripped
    }

    private static let siteNamesByHost: [(hosts: Set<String>, name: String)] = [
        (["mail.google.com"], "Gmail"),
        (["outlook.office.com", "outlook.live.com", "outlook.com"], "Outlook"),
        (["reddit.com"], "Reddit"),
        (["x.com", "twitter.com"], "X"),
        (["github.com"], "GitHub"),
        (["linear.app"], "Linear"),
        (["notion.so", "notion.site"], "Notion"),
        (["slack.com"], "Slack"),
        (["teams.microsoft.com"], "Teams"),
        (["whatsapp.com"], "WhatsApp"),
        (["telegram.org"], "Telegram"),
    ]

    private static func siteName(host: String) -> String? {
        guard !host.isEmpty else { return nil }
        for entry in siteNamesByHost where matchesHost(host, in: entry.hosts) {
            return entry.name
        }
        return host.split(separator: ".").first.map(String.init)
    }

    static func isNativeChatOrSocialApp(appName: String?, bundleId: String?) -> Bool {
        let normalizedBundle = normalize(bundleId)?.lowercased() ?? ""
        if !normalizedBundle.isEmpty {
            if chatBundles.contains(normalizedBundle) {
                return true
            }
            if emailBundles.contains(normalizedBundle)
                || codeBundles.contains(normalizedBundle)
                || terminalBundles.contains(normalizedBundle)
                || docsBundles.contains(normalizedBundle)
                || normalizedBundle == "com.apple.finder" {
                return false
            }
        }
        guard let normalizedApp = normalize(appName)?.lowercased(), !normalizedApp.isEmpty else {
            return false
        }
        if nativeChatExactApps.contains(normalizedApp) {
            return true
        }
        return containsAny(normalizedApp, nativeChatAppTokens)
    }

    static func authoritativeHostSurfaceKind(for rawHost: String) -> SurfaceKind? {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty else { return nil }
        if matchesHost(host, in: emailHosts) {
            return .email
        }
        if matchesHost(host, in: chatHosts) {
            return .chat
        }
        if matchesHost(host, in: socialHosts) {
            return .social
        }
        if matchesHost(host, in: taskHosts) {
            return .task
        }
        if matchesHost(host, in: docsHosts) {
            return .docs
        }
        if searchHosts.contains(host) {
            return .search
        }
        return nil
    }

    private static func matchesHost(_ host: String, in hosts: Set<String>) -> Bool {
        guard !host.isEmpty else { return false }
        return hosts.contains { host == $0 || host.hasSuffix(".\($0)") }
    }

    private static func matchesChatFallback(
        appName: String,
        windowTitle: String,
        combined: String
    ) -> Bool {
        if containsAny(combined, chatNeedles) {
            return true
        }
        if appName == "messages"
            || containsWord("apple messages", in: combined)
            || containsWord("google messages", in: combined) {
            return true
        }
        if appName == "signal" || containsWord("signal desktop", in: combined) {
            return true
        }
        if appName == "microsoft teams" || containsWord("microsoft teams", in: combined) {
            return true
        }
        return false
    }

    private static func matchesSocialFallback(
        appName: String,
        windowTitle: String,
        combined: String
    ) -> Bool {
        if containsAny(combined, socialNeedles) {
            return true
        }
        if containsDomain("x.com", in: combined)
            || containsDomain("threads.net", in: combined)
            || containsDomain("threads.com", in: combined) {
            return true
        }
        if appName == "threads"
            || windowTitle == "threads"
            || windowTitle.hasSuffix(" - threads")
            || windowTitle.hasSuffix(" — threads")
            || windowTitle.hasSuffix(" | threads") {
            return true
        }
        return false
    }

    private static func isDomainLabelChar(_ ch: Character) -> Bool {
        (ch.isASCII && (ch.isLetter || ch.isNumber)) || ch == "-"
    }

    private static func containsDomain(_ domain: String, in text: String) -> Bool {
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: domain, options: .caseInsensitive, range: searchStart..<text.endIndex) {
            let validStart = range.lowerBound == text.startIndex
                || !isDomainLabelChar(text[text.index(before: range.lowerBound)])
            let validEnd: Bool
            if range.upperBound == text.endIndex {
                validEnd = true
            } else {
                let after = text[range.upperBound]
                validEnd = !isDomainLabelChar(after) && after != "."
            }
            if validStart && validEnd {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private static func containsWord(_ needle: String, in text: String) -> Bool {
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: needle, options: .caseInsensitive, range: searchStart..<text.endIndex) {
            let validStart: Bool
            if range.lowerBound == text.startIndex {
                validStart = true
            } else {
                let prev = text[text.index(before: range.lowerBound)]
                validStart = !prev.isLetter && !prev.isNumber
            }
            let validEnd: Bool
            if range.upperBound == text.endIndex {
                validEnd = true
            } else {
                let next = text[range.upperBound]
                validEnd = !next.isLetter && !next.isNumber
            }
            if validStart && validEnd {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private static func containsAny(_ haystack: String, _ needles: Set<String>) -> Bool {
        needles.contains(where: { containsWord($0, in: haystack) })
    }

    private static func normalize(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static let emailBundles: Set<String> = [
        "com.apple.mail",
        "com.microsoft.outlook",
        "com.readdle.smartemail-mac",
    ]
    private static let emailHosts: Set<String> = EmailContextSupport.exactWebmailHosts
    private static let emailNeedles: Set<String> = [
        "gmail", "outlook", "apple mail", "proton mail", "fastmail", "superhuman"
    ]

    private static let chatBundles: Set<String> = [
        "com.tinyspeck.slackmacgap",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.hnc.discord",
        "org.whispersystems.signal-desktop",
        "ru.keepcoder.telegram",
        "net.whatsapp.whatsapp",
        "com.apple.messages",
        "com.apple.mobilesms",
        "im.riot.app",
        "com.mattermost.desktop",
        "org.zulip.zulip-electron",
        "com.facebook.archon",
        "com.facebook.archon.developerid",
        "com.beeper.beeper-desktop",
    ]
    private static let nativeChatExactApps: Set<String> = [
        "messages", "teams", "threads", "x"
    ]
    private static let nativeChatAppTokens: Set<String> = [
        "slack", "discord", "ms-teams", "telegram", "whatsapp", "signal", "messenger",
        "imessage", "apple messages", "google messages", "google chat", "microsoft teams",
        "element", "mattermost", "zulip", "twitter", "reddit", "linkedin",
        "hacker news", "mastodon", "bluesky", "beeper",
    ]
    private static let chatHosts: Set<String> = [
        "slack.com",
        "app.slack.com",
        "teams.microsoft.com",
        "discord.com",
        "telegram.org",
        "web.telegram.org",
        "whatsapp.com",
        "web.whatsapp.com",
        "messenger.com",
        "messages.google.com",
        "chat.google.com",
    ]
    private static let chatNeedles: Set<String> = [
        "slack", "discord", "telegram", "whatsapp", "google chat", "imessage"
    ]

    private static let socialHosts: Set<String> = [
        "reddit.com",
        "x.com",
        "twitter.com",
        "linkedin.com",
        "news.ycombinator.com",
        "bsky.app",
        "mastodon.social",
        "threads.net",
        "threads.com",
    ]
    private static let socialNeedles: Set<String> = [
        "reddit", "twitter", "linkedin", "hacker news", "mastodon", "bluesky"
    ]

    private static let codeBundles: Set<String> = [
        "com.apple.dt.xcode",
        "com.microsoft.vscode",
        "com.todesktop.230313mzl4w4u92",
        "dev.zed.zed",
        "com.jetbrains.intellij",
        "com.jetbrains.pycharm",
        "com.jetbrains.webstorm",
    ]
    private static let codeApps: Set<String> = [
        "xcode", "visual studio code", "code", "cursor", "zed", "intellij idea", "pycharm", "webstorm"
    ]

    private static let terminalBundles: Set<String> = [
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "dev.warp.warp-stable",
    ]
    private static let terminalApps: Set<String> = ["terminal", "iterm2", "warp"]

    private static let docsBundles: Set<String> = [
        "com.microsoft.word",
        "com.apple.pages",
        "com.apple.iwork.pages",
        "md.obsidian",
        "notion.id",
    ]
    private static let docsHosts: Set<String> = [
        "docs.google.com",
        "www.notion.so",
        "notion.so",
    ]
    private static let docsNeedles: Set<String> = [
        "google docs", "notion", "obsidian", "microsoft word", "apple pages"
    ]

    private static let taskHosts: Set<String> = [
        "linear.app",
        "jira.com",
        "atlassian.net",
        "app.asana.com",
        "todoist.com",
        "github.com",
    ]
    private static let taskNeedles: Set<String> = [
        "linear", "jira", "asana", "todoist", "github issue", "pull request"
    ]

    private static let searchHosts: Set<String> = [
        "google.com",
        "duckduckgo.com",
        "bing.com",
        "perplexity.ai",
    ]
}
