import Foundation

struct EmailFocusedFieldContext: Equatable {
    let role: String?
    let subrole: String?
    let title: String?
    let placeholderValue: String?
    let identifier: String?
    let description: String?
    let help: String?
}

enum EmailContextSupport {
    private static let appContextPattern = #"\b(?:mail|gmail|outlook|olk|superhuman|spark|airmail|fastmail|hey|proton\s*mail|tuta(?:nota)?|yahoo\s+mail|icloud\s+mail|zoho\s+mail|aol\s+mail|gmx|thunderbird|canary\s+mail|mailmate|postbox|em\s*client|missive|mimestream|polymail|shortwave|mailspring|mailbird|smartemail)\b"#
    // Browser tab titles are split on spaced separators (" - ", " | ", " — ",
    // " – ", " · ", " :: ") and trailing browser/status suffixes are stripped
    // before checking the last page segment, so search/wiki/video titles like
    // "gmail - Google Search" or "Superhuman - YouTube" do not trigger.
    private static let titleSeparatorPattern = #"\s+(?:[-–—|·]|::)\s+"#
    private static let unreadCountEdgePattern = #"^(?:\(\d+\+?\)\s*)+|(?:\s*\(\d+\+?\))+$"#
    private static let browserStatusSuffixPattern = #"^(?:pinned|(?:high\s+)?memory\s+usage|audio\s+playing|muted|\d+(?:\.\d+)?\s*[kmgt]?b)$"#
    private static let exactWebmailTitleSegments: Set<String> = [
        "gmail",
        "outlook",
        "outlook web app",
        "superhuman",
        "fastmail",
        "proton mail",
        "protonmail",
        "tuta mail",
        "tutanota",
        "yahoo mail",
        "icloud mail",
        "zoho mail",
        "aol mail",
        "gmx",
        "gmx mail",
        "gmx posteingang",
        "missive",
        "shortwave",
        "roundcube",
        "roundcube webmail",
        "hey mail",
    ]
    private static let leadingWebmailTitleSegments: Set<String> = [
        "roundcube",
        "roundcube webmail",
    ]
    // Google Workspace can rebrand Gmail, so the tab reads
    // "Inbox - name@company.com - Acme Mail" with no "Gmail" in it.
    // Require "Mail" to end that title segment so phrases like "Acme Mail Order"
    // do not match.
    private static let webmailAccountTitlePattern = #"\s-\s[^\s@]+@[^\s@]+\.[a-z]{2,}\s-\s[^-\n]*\bmail(?=\s*(?:[-–—|·]|$))"#
    private static let browserBundlePrefixes = [
        "com.google.chrome.",
        "com.brave.browser.",
        "com.microsoft.edgemac.",
        "org.mozilla.firefox",
        "com.vivaldi.vivaldi.",
        "com.operasoftware.opera",
        "com.kagi.orion.",
        "com.sigmaos.",
        "com.wavebox.",
        "org.torproject.torbrowser",
        "net.mullvad.mullvadbrowser",
        "org.mozilla.librewolf",
        "io.gitlab.librewolf",
        "net.waterfox.",
        "com.pushplaylabs.sidekick",
        "com.rdbrck.shift",
    ]
    private static let browserAppNamePattern = #"\b(?:safari|chrome|chromium|brave|firefox|edge|arc|dia|orion|opera|vivaldi|duckduckgo|zen|comet|airc|sigmaos|wavebox|librewolf|mullvad|waterfox|sidekick|shift|tor\s+browser)\b"#
    private static let browserTitleSuffixPattern = #"^(?:google\s+chrome(?:\s+(?:beta|dev|canary))?|chrome(?:\s+(?:beta|dev|canary))?|chromium|brave(?:\s+browser)?(?:\s+(?:beta|nightly))?|safari(?:\s+technology\s+preview)?|(?:mozilla\s+)?firefox(?:\s+(?:developer\s+edition|nightly))?|microsoft\s+edge(?:\s+(?:beta|dev|canary))?|arc|dia|orion|opera(?:\s+(?:gx|beta|developer))?|vivaldi|duckduckgo|zen(?:\s+browser)?|comet|airc|sigmaos|wavebox|librewolf|mullvad\s+browser|waterfox|sidekick|shift|tor\s+browser)$"#
    // Dedicated webmail app hosts only (exclude marketing/pricing/help hosts
    // like proton.me/mail, www.hey.com/pricing, help.hey.com, www.shortwave.com).
    static let exactWebmailHosts: Set<String> = [
        "mail.google.com",
        "outlook.office.com",
        "outlook.office365.com",
        "outlook.office365.us",
        "outlook.office365.de",
        "partner.outlook.cn",
        "outlook.live.com",
        "outlook.cloud.microsoft",
        "mail.yahoo.com",
        "mail.proton.me",
        "mail.protonmail.com",
        "app.tuta.com",
        "mail.tuta.com",
        "app.tutanota.com",
        "mail.tutanota.com",
        "mail.aol.com",
        "mail.superhuman.com",
        "app.fastmail.com",
        "app.hey.com",
        "office.mailbox.org",
        "mail.mailbox.org",
        "app.mailfence.com",
        "mail.mailfence.com",
        "mail.missiveapp.com",
        "app.missiveapp.com",
        "app.shortwave.com",
    ]
    private static let pathScopedWebmailHosts: [String: [String]] = [
        "icloud.com": ["/mail"],
        "www.icloud.com": ["/mail"],
        "fastmail.com": ["/mail"],
        "www.fastmail.com": ["/mail"],
        "mailfence.com": ["/flat", "/sw"],
        "www.mailfence.com": ["/flat", "/sw"],
    ]
    private static let regionalWebmailHostPattern = #"^(?:mail\.zoho|(?:(?:[a-z0-9-]+\.)*navigator|3c(?:-[a-z0-9]+)?|mail|webmail)\.gmx)\.[a-z]{2,3}(?:\.[a-z]{2})?$"#
    private static let nonBodyFieldPattern = #"\b(?:subject|to|cc|bcc|from|sender|recipient|address|contacts?|search|find|filter|mailbox|folder)\b"#
    private static let bodyFieldPattern = #"\b(?:body|message|compose|reply|write|email body|mail body|content)\b"#

    static func isEmailContext(
        appName: String?,
        bundleId: String?,
        windowTitle: String?,
        browserURL: String?
    ) -> Bool {
        let appCandidates = [appName, bundleId]
            .compactMap { $0?.trimmedNilIfEmpty }

        if appCandidates.contains(where: { $0.matchesPattern(appContextPattern) }) {
            return true
        }

        if let rawURL = browserURL?.trimmedNilIfEmpty {
            if hasNonWebScheme(rawURL) {
                return false
            }
            if let url = parsedWebURL(rawURL),
               let host = normalizedHost(from: url) {
                let path = url.path.lowercased()
                if isWebmailURL(host: host, path: path) {
                    return true
                }
                if isCustomWebmailHost(host) && isWebmailAppPath(path) {
                    return true
                }
                return (isCustomWebmailHost(host) || isWebmailAppPath(path))
                    && matchesWebmailWindowTitle(windowTitle)
            }
        }

        guard isBrowserApp(appName: appName, bundleId: bundleId) else {
            return false
        }

        return matchesWebmailWindowTitle(windowTitle)
    }

    static func isVerifiedWebmailURL(_ browserURL: String?) -> Bool {
        guard let rawURL = browserURL?.trimmedNilIfEmpty,
              !hasNonWebScheme(rawURL),
              let url = parsedWebURL(rawURL),
              let host = normalizedHost(from: url) else {
            return false
        }
        let path = url.path.lowercased()
        if isWebmailURL(host: host, path: path) {
            return true
        }
        return isCustomWebmailHost(host) && isWebmailAppPath(path)
    }

    static func isWebmailAccountWindowTitle(_ windowTitle: String?) -> Bool {
        windowTitle?.matchesPattern(webmailAccountTitlePattern) == true
    }

    private static func matchesWebmailWindowTitle(_ windowTitle: String?) -> Bool {
        guard let title = windowTitle?.trimmedNilIfEmpty else { return false }
        if isWebmailAccountWindowTitle(title) {
            return true
        }

        var segments = title
            .replacingOccurrences(of: titleSeparatorPattern, with: "\n", options: .regularExpression)
            .split(separator: "\n")
            .compactMap { rawSegment -> String? in
                let stripped = String(rawSegment)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: unreadCountEdgePattern, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return stripped.isEmpty ? nil : stripped
            }

        // Strip trailing browser-name and tab-status segments ("- Pinned - High
        // memory usage - 845 MB - Brave") so the last remaining segment is the
        // web app brand rather than an earlier search query or article title.
        while segments.count > 1, let last = segments.last {
            let lower = last.lowercased()
            if lower.matchesPattern(browserTitleSuffixPattern)
                || lower.matchesPattern(browserStatusSuffixPattern) {
                segments.removeLast()
            } else {
                break
            }
        }

        guard let lastSegment = segments.last else { return false }
        if lastSegment == "HEY" {
            return true
        }
        if exactWebmailTitleSegments.contains(lastSegment.lowercased()) {
            return true
        }
        if let firstSegment = segments.first,
           leadingWebmailTitleSegments.contains(firstSegment.lowercased()) {
            return true
        }
        // iCloud Mail titles its tab "Mail - iCloud" (followed by optional browser suffix).
        if segments.count >= 2,
           segments[segments.count - 2].lowercased() == "mail",
           lastSegment.lowercased() == "icloud" {
            return true
        }
        return false
    }

    static func isBrowserApp(appName: String?, bundleId: String?) -> Bool {
        if let bundle = bundleId?.trimmedNilIfEmpty?.lowercased() {
            if BrowserCatalog.isBrowser(bundle) {
                return true
            }
            guard !bundle.contains(".app."), !bundle.contains(".webapp.") else {
                return false
            }
            return browserBundlePrefixes.contains(where: { bundle.hasPrefix($0) })
        }

        // Fallback when bundleId is unavailable (e.g. partial AX context or tests).
        return appName?.trimmedNilIfEmpty?.matchesPattern(browserAppNamePattern) == true
    }

    private static func hasNonWebScheme(_ rawURL: String) -> Bool {
        if let schemeRange = rawURL.range(of: "://") {
            let scheme = rawURL[..<schemeRange.lowerBound].lowercased()
            return scheme != "http" && scheme != "https"
        }
        return rawURL.range(
            of: #"^[a-zA-Z][a-zA-Z0-9+.-]*:(?!\d+(?:[/?#]|$))"#,
            options: .regularExpression
        ) != nil
    }

    private static func parsedWebURL(_ rawURL: String) -> URL? {
        guard !hasNonWebScheme(rawURL) else { return nil }
        let candidate = rawURL.contains("://") ? rawURL : "https://\(rawURL)"

        let url = URL(string: candidate)
            ?? candidate
                .addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
                .flatMap(URL.init(string:))
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    private static func normalizedHost(from url: URL) -> String? {
        guard var host = url.host?.trimmedNilIfEmpty?.lowercased() else {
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
        return host
    }

    private static func isWebmailURL(host: String, path: String) -> Bool {
        if exactWebmailHosts.contains(host) || host.hasSuffix(".mail.yahoo.com") {
            return true
        }
        if let prefixes = pathScopedWebmailHosts[host] {
            return prefixes.contains { path == $0 || path.hasPrefix("\($0)/") }
        }
        return host.matchesPattern(regionalWebmailHostPattern)
    }

    private static func isCustomWebmailHost(_ host: String) -> Bool {
        host.hasPrefix("mail.") || host.hasPrefix("webmail.")
            || host.hasPrefix("owa.") || host.hasPrefix("exchange.")
            || host.hasPrefix("outlook.")
    }

    private static func isWebmailAppPath(_ path: String) -> Bool {
        path == "/owa" || path.hasPrefix("/owa/")
            || path == "/roundcube" || path.hasPrefix("/roundcube/")
            || path == "/webmail" || path.hasPrefix("/webmail/")
    }

    static func isLikelyEmailBodyField(_ context: EmailFocusedFieldContext?) -> Bool {
        guard let context else { return true }

        let role = context.role?.lowercased()
        let subrole = context.subrole?.lowercased()
        if subrole?.contains("secure") == true {
            return false
        }

        let metadata = [
            context.title,
            context.placeholderValue,
            context.identifier,
            context.description,
            context.help,
        ]
            .compactMap { $0?.trimmedNilIfEmpty }
            .joined(separator: " ")
            .lowercased()

        if metadata.matchesPattern(nonBodyFieldPattern) {
            return false
        }

        if metadata.matchesPattern(bodyFieldPattern) {
            return true
        }

        if role == "axtextarea" {
            return true
        }

        if role == "axtextfield" || role == "axcombobox" || subrole == "axsearchfield" {
            return false
        }

        return true
    }
}

private extension String {
    var trimmedNilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func matchesPattern(_ pattern: String) -> Bool {
        range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
