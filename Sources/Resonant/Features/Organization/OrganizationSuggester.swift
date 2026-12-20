import Foundation

/// People in a meeting, from its calendar invite.
struct MeetingPerson: Codable, Equatable, Hashable {
    let name: String?
    let email: String?

    var domain: String? {
        guard let email, let at = email.lastIndex(of: "@") else { return nil }
        let d = email[email.index(after: at)...].lowercased().trimmingCharacters(in: .whitespaces)
        return d.isEmpty ? nil : d
    }

    /// Stable key for grouping: the email when there is one, else the name.
    var key: String { (email?.lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? (name?.lowercased() ?? "") }

    var displayName: String {
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        guard let email else { return "Unknown" }
        return String(email.split(separator: "@").first ?? Substring(email))
    }

    /// Pairs the invite's names and emails. Saved meetings keep them as two
    /// separately de-duplicated, sorted lists, so position says nothing about
    /// who owns which address. Pair only when it's unambiguous: a lone
    /// attendee, a "name" that is itself the address, or a name whose words
    /// match exactly one address's local part (and that address no other name).
    /// Everything else stays unpaired rather than risk giving Alice Bob's email.
    static func pair(names: [String], emails: [String]) -> [MeetingPerson] {
        var emails = emails.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.contains("@") }
        var personNames: [String] = []
        for raw in names.map({ $0.trimmingCharacters(in: .whitespaces) }) where !raw.isEmpty {
            if raw.contains("@") {
                // EventKit falls back to the address when there's no name.
                if !emails.contains(where: { $0.caseInsensitiveCompare(raw) == .orderedSame }) { emails.append(raw) }
            } else {
                personNames.append(raw)
            }
        }
        if personNames.count == 1, emails.count == 1 {
            return [MeetingPerson(name: personNames[0], email: emails[0])]
        }

        func tokens(_ name: String) -> [String] {
            name.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count >= 2 }
        }
        func local(_ email: String) -> String {
            String(email.lowercased().split(separator: "@").first ?? "")
        }
        func matches(_ name: String, _ email: String) -> Bool {
            let parts = tokens(name)
            let l = local(email)
            guard !parts.isEmpty, !l.isEmpty else { return false }
            // Every word of the name in the local part ("alicezane"), every word
            // of the local part in the name ("zane", "alice.zane"), or first
            // initial + last name ("azane").
            if parts.allSatisfy({ l.contains($0) }) { return true }
            let localParts = l.split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count >= 2 }
            if !localParts.isEmpty, localParts.allSatisfy(parts.contains) { return true }
            if parts.count >= 2, let first = parts.first?.first, let last = parts.last {
                return l == "\(first)\(last)" || l == "\(first).\(last)"
            }
            return false
        }

        var people: [MeetingPerson] = []
        var usedEmails = Set<Int>()
        var unpairedNames: [String] = []
        for name in personNames {
            let candidates = emails.indices.filter { !usedEmails.contains($0) && matches(name, emails[$0]) }
            if candidates.count == 1,
               personNames.filter({ matches($0, emails[candidates[0]]) }).count == 1 {
                usedEmails.insert(candidates[0])
                people.append(MeetingPerson(name: name, email: emails[candidates[0]]))
            } else {
                unpairedNames.append(name)
            }
        }
        people += emails.indices.filter { !usedEmails.contains($0) }.map { MeetingPerson(name: nil, email: emails[$0]) }
        people += unpairedNames.map { MeetingPerson(name: $0, email: nil) }
        return people
    }
}

/// Suggests where a meeting belongs, the way Granola does: from who was in it.
///
/// - A folder already holding meetings with the same people or the same company
///   domain is suggested, strongest match first ("3 meetings with acme.com").
/// - With no such folder there is no suggestion: Companies in the sidebar already
///   groups every external company's meetings automatically.
/// - Personal mail domains and your own company's domain never count.
enum OrganizationSuggester {

    /// A folder and the items in it, in display order (earlier wins ties).
    struct FolderMembers: Equatable {
        let id: String
        let name: String
        let order: Int
        let itemIDs: [String]
        var origin: String = "user"
    }

    struct Suggestion: Codable, Equatable {
        /// "folder" = add to an existing folder. ("newFolder" is no longer produced;
        /// the field stays a string so older payloads still decode.)
        let kind: String
        let folderID: String?
        let name: String
        let reason: String
    }

    static let personalDomains: Set<String> = [
        "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "msn.com", "icloud.com",
        "me.com", "mac.com", "yahoo.com", "ymail.com", "aol.com", "proton.me", "protonmail.com", "pm.me",
        "gmx.com", "gmx.de", "gmx.net", "web.de", "hey.com", "fastmail.com", "tuta.com", "tuta.io", "tutanota.com",
        "zoho.com", "mail.com", "yandex.com", "qq.com", "163.com", "duck.com",
        // calendar plumbing, not people
        "resource.calendar.google.com", "group.calendar.google.com",
    ]

    /// Your own company: the domain of your email, plus any domain present in
    /// most meetings (at least 5 meetings, in 70% or more of them).
    static func ownDomains(userEmail: String?, meetings: [[MeetingPerson]]) -> Set<String> {
        var own: Set<String> = []
        if let d = MeetingPerson(name: nil, email: userEmail).domain { own.insert(d) }
        let withPeople = meetings.filter { !$0.isEmpty }
        guard withPeople.count >= 5 else { return own }
        var seen: [String: Int] = [:]
        for people in withPeople {
            for d in Set(people.compactMap(\.domain)) { seen[d, default: 0] += 1 }
        }
        for (d, n) in seen where Double(n) / Double(withPeople.count) >= 0.7 && !personalDomains.contains(d) {
            own.insert(d)
        }
        return own
    }

    static func companyDomains(_ people: [MeetingPerson], own: Set<String>) -> Set<String> {
        Set(people.compactMap(\.domain).filter { !personalDomains.contains($0) && !own.contains($0) })
    }

    /// "eng.acme.co.uk" → "Acme"; "northwind-traders.com" → "Northwind Traders".
    static func companyName(forDomain domain: String) -> String {
        let secondLevel: Set<String> = ["co", "com", "org", "net", "ac", "gov", "edu"]
        var parts = domain.lowercased().split(separator: ".").map(String.init)
        guard parts.count >= 2 else { return domain.capitalized }
        parts.removeLast() // TLD
        if parts.count >= 2, let last = parts.last, secondLevel.contains(last) { parts.removeLast() }
        let label = parts.last ?? domain
        return label.split(whereSeparator: { $0 == "-" || $0 == "_" }).map { $0.capitalized }.joined(separator: " ")
    }

    private static func resolvedDomainsAndNames(
        for group: [MeetingPerson],
        ownDomains own: Set<String>,
        companyByEmail: [String: OrganizationStore.ResolvedCompany],
        excludedCompanyEmails: Set<String>,
        selfEmails: Set<String>
    ) -> [(id: String, name: String, domain: String)] {
        var seen: Set<String> = []
        var out: [(id: String, name: String, domain: String)] = []
        for p in group {
            if let email = p.email?.lowercased() {
                if selfEmails.contains(email) { continue }
                if let resolved = companyByEmail[email] {
                    if seen.insert(resolved.id).inserted {
                        out.append((resolved.id, resolved.name, resolved.primaryDomain))
                    }
                    continue
                }
                if excludedCompanyEmails.contains(email) { continue }
            }
            if let d = p.domain?.lowercased(), !OrganizationStore.isGenericDomain(d), !own.contains(d) {
                let cid = OrganizationStore.implicitCompanyID(forDomain: d)
                if seen.insert(cid).inserted {
                    out.append((cid, companyName(forDomain: d), d))
                }
            }
        }
        return out
    }

    /// Precomputed per-folder inverted index for batch suggestion queries over
    /// unfiled meetings. Builds company/person/template lookups once per
    /// snapshot so company scoring is O(F * C_item) and single-email person
    /// hits resolve in O(1) without rescanning every filed meeting.
    struct SuggestionIndex {
        private struct PersonHit {
            let meetingOrder: Int
            let personOrder: Int
            let displayName: String
        }

        private struct IndexedFolder {
            let id: String
            let name: String
            let order: Int
            let itemIDSet: Set<String>
            let emailHits: [String: [PersonHit]]
            let companyHits: [String: (label: String, count: Int)]
            let templateKeywords: [String]
        }

        private let ownDomains: Set<String>
        private let companyByEmail: [String: OrganizationStore.ResolvedCompany]
        private let excludedCompanyEmails: Set<String>
        private let selfEmails: Set<String>
        private let dismissedItemIDs: Set<String>
        private let folders: [IndexedFolder]

        init(
            folders: [FolderMembers],
            peopleByItem: [String: [MeetingPerson]],
            ownDomains own: Set<String>,
            companyByEmail: [String: OrganizationStore.ResolvedCompany] = [:],
            excludedCompanyEmails: Set<String> = [],
            selfEmails: Set<String> = [],
            templates: [MeetingFolder.ProjectTemplate] = [],
            dismissedItemIDs: Set<String> = []
        ) {
            self.ownDomains = own
            self.companyByEmail = companyByEmail
            self.excludedCompanyEmails = excludedCompanyEmails
            self.selfEmails = selfEmails
            self.dismissedItemIDs = dismissedItemIDs

            var indexed: [IndexedFolder] = []
            indexed.reserveCapacity(folders.count)
            for folder in folders {
                var emailHits: [String: [PersonHit]] = [:]
                var companyHits: [String: (label: String, count: Int)] = [:]
                for (meetingOrder, other) in folder.itemIDs.enumerated() {
                    guard let otherPeople = peopleByItem[other], !otherPeople.isEmpty else { continue }
                    var seenEmailsInMeeting: Set<String> = []
                    for (personOrder, p) in otherPeople.enumerated() {
                        guard let e = p.email?.lowercased(), !selfEmails.contains(e) else { continue }
                        let eligible = companyByEmail[e] != nil
                            || !(p.domain.map { own.contains($0.lowercased()) } ?? false)
                        guard eligible, seenEmailsInMeeting.insert(e).inserted else { continue }
                        emailHits[e, default: []].append(
                            PersonHit(meetingOrder: meetingOrder, personOrder: personOrder, displayName: p.displayName)
                        )
                    }
                    for co in OrganizationSuggester.resolvedDomainsAndNames(
                        for: otherPeople,
                        ownDomains: own,
                        companyByEmail: companyByEmail,
                        excludedCompanyEmails: excludedCompanyEmails,
                        selfEmails: selfEmails
                    ) {
                        var cur = companyHits[co.id] ?? (co.domain.isEmpty ? co.name : co.domain, 0)
                        cur.count += 1
                        companyHits[co.id] = cur
                    }
                }
                let templateKeywords = templates.first(where: {
                    folder.origin == "template:\($0.id)"
                        || $0.id == folder.id
                        || $0.name.caseInsensitiveCompare(folder.name) == .orderedSame
                })?.suggestedKeywords ?? []
                indexed.append(IndexedFolder(
                    id: folder.id,
                    name: folder.name,
                    order: folder.order,
                    itemIDSet: Set(folder.itemIDs),
                    emailHits: emailHits,
                    companyHits: companyHits,
                    templateKeywords: templateKeywords
                ))
            }
            self.folders = indexed
        }

        func suggestions(
            forItem itemID: String,
            title: String = "",
            people: [MeetingPerson],
            limit: Int = 2
        ) -> [Suggestion] {
            guard !dismissedItemIDs.contains(itemID) else { return [] }

            var emails: Set<String> = []
            for p in people {
                guard let email = p.email?.lowercased(), !selfEmails.contains(email) else { continue }
                emails.insert(email)
            }
            let itemCompanyIDs = Set(OrganizationSuggester.resolvedDomainsAndNames(
                for: people,
                ownDomains: ownDomains,
                companyByEmail: companyByEmail,
                excludedCompanyEmails: excludedCompanyEmails,
                selfEmails: selfEmails
            ).map(\.id))

            struct Score {
                let folderID: String
                let folderName: String
                let folderOrder: Int
                var points = 0
                var sharedPerson: String?
                var companyHits: [String: (label: String, count: Int)] = [:]
                var keywordHit: String?
            }

            var scored: [Score] = []
            for folder in folders where !folder.itemIDSet.contains(itemID) {
                var s = Score(folderID: folder.id, folderName: folder.name, folderOrder: folder.order)

                if !emails.isEmpty && !folder.emailHits.isEmpty {
                    var matchedLists: [[PersonHit]] = []
                    for email in emails {
                        if let hits = folder.emailHits[email], !hits.isEmpty {
                            matchedLists.append(hits)
                        }
                    }
                    if matchedLists.count == 1, let single = matchedLists.first {
                        s.points += 2 * single.count
                        s.sharedPerson = single[0].displayName
                    } else if matchedLists.count > 1 {
                        var distinctMeetings: Set<Int> = []
                        var earliest: PersonHit?
                        for list in matchedLists {
                            for hit in list {
                                distinctMeetings.insert(hit.meetingOrder)
                                if let cur = earliest {
                                    if hit.meetingOrder < cur.meetingOrder
                                        || (hit.meetingOrder == cur.meetingOrder && hit.personOrder < cur.personOrder) {
                                        earliest = hit
                                    }
                                } else {
                                    earliest = hit
                                }
                            }
                        }
                        s.points += 2 * distinctMeetings.count
                        s.sharedPerson = earliest?.displayName
                    }
                }

                if !itemCompanyIDs.isEmpty && !folder.companyHits.isEmpty {
                    for cid in itemCompanyIDs {
                        if let hit = folder.companyHits[cid] {
                            s.points += hit.count
                            s.companyHits[cid] = hit
                        }
                    }
                }

                if !title.isEmpty,
                   !folder.templateKeywords.isEmpty,
                   let kw = folder.templateKeywords.first(where: { title.localizedCaseInsensitiveContains($0) }) {
                    s.points += 1
                    s.keywordHit = kw
                }

                if s.points > 0 { scored.append(s) }
            }

            let folderSuggestions = scored
                .sorted { $0.points != $1.points ? $0.points > $1.points : $0.folderOrder < $1.folderOrder }
                .prefix(limit)
                .map { s -> Suggestion in
                    let reason: String
                    if let (_, hit) = s.companyHits.max(by: { $0.value.count < $1.value.count }) {
                        reason = hit.count == 1 ? "1 meeting with \(hit.label) is here" : "\(hit.count) meetings with \(hit.label) are here"
                    } else if let sharedPerson = s.sharedPerson {
                        reason = "\(sharedPerson) is in meetings here"
                    } else if let kw = s.keywordHit {
                        reason = "Title matches “\(kw)”"
                    } else {
                        reason = "Matches this project"
                    }
                    return Suggestion(kind: "folder", folderID: s.folderID, name: s.folderName, reason: reason)
                }
            return Array(folderSuggestions)
        }
    }

    static func suggestions(
        forItem itemID: String,
        title: String = "",
        people: [MeetingPerson],
        folders: [FolderMembers],
        peopleByItem: [String: [MeetingPerson]],
        ownDomains own: Set<String>,
        companyByEmail: [String: OrganizationStore.ResolvedCompany] = [:],
        excludedCompanyEmails: Set<String> = [],
        selfEmails: Set<String> = [],
        templates: [MeetingFolder.ProjectTemplate] = [],
        dismissedItemIDs: Set<String> = [],
        limit: Int = 2
    ) -> [Suggestion] {
        guard !dismissedItemIDs.contains(itemID) else { return [] }
        let index = SuggestionIndex(
            folders: folders,
            peopleByItem: peopleByItem,
            ownDomains: own,
            companyByEmail: companyByEmail,
            excludedCompanyEmails: excludedCompanyEmails,
            selfEmails: selfEmails,
            templates: templates,
            dismissedItemIDs: dismissedItemIDs
        )
        return index.suggestions(forItem: itemID, title: title, people: people, limit: limit)
    }

    // MARK: - Auto-tagging

    /// Suggests 1–3 concise lowercase tags from app, URL domain, and topic
    /// keywords. Deterministic and offline-safe.
    static func autoTags(
        title: String,
        text: String,
        appName: String?,
        bundleId: String?,
        url: String?,
        kind: String
    ) -> [String] {
        var result: [String] = []
        func append(_ tag: String) {
            guard result.count < 3, !result.contains(tag) else { return }
            result.append(tag)
        }

        // 1. URL domain signals (most specific when dictating inside a browser).
        var matchedURLCategory = false
        if let rawURL = url?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty {
            let host = (URL(string: rawURL)?.host ?? URL(string: "https://\(rawURL)")?.host ?? rawURL)
                .lowercased()
            if let domainTag = domainAutoTag(host: host, kind: kind) {
                append(domainTag)
                matchedURLCategory = true
            }
        }

        // 2. App / bundle signals.
        if !matchedURLCategory, let appTag = appAutoTag(appName: appName, bundleId: bundleId, kind: kind) {
            append(appTag)
        }

        // 3. Topic keywords from title + text.
        let combined = "\(title) \(text)".lowercased()
        let words = Set(
            combined.split { !$0.isLetter && !$0.isNumber && $0 != "-" }
                .map(String.init)
        )
        if !words.isEmpty {
            for (tag, keywords) in topicAutoTagRules {
                if result.count >= 3 { break }
                if keywords.contains(where: { kw in
                    kw.contains(" ") ? combined.contains(kw) : words.contains(kw)
                }) {
                    append(tag)
                }
            }
        }

        return result
    }

    private static func domainAutoTag(host: String, kind: String) -> String? {
        let rules: [(tag: String, hosts: [String])] = [
            ("email", ["mail.google.com", "mail.proton.me", "outlook.live.com", "outlook.office.com", "superhuman.com", "fastmail.com", "app.hey.com", "hey.com"]),
            ("chat", ["slack.com", "discord.com", "web.whatsapp.com", "web.telegram.org", "messages.google.com"]),
            ("code", ["github.com", "gitlab.com", "bitbucket.org", "stackoverflow.com", "vercel.com", "replit.com", "codesandbox.io"]),
            ("design", ["figma.com", "framer.com", "dribbble.com", "miro.com"]),
            ("docs", ["docs.google.com", "notion.so", "notion.site", "coda.io", "craft.do", "confluence"]),
            ("tasks", ["linear.app", "atlassian.net", "jira", "asana.com", "trello.com", "shortcut.com", "height.app"]),
            ("calendar", ["calendar.google.com", "cal.com", "calendly.com"]),
        ]
        // Teams hosts both chat and calls: a Teams link on a meeting is the call
        // itself, so it says nothing about the topic (like Zoom or Meet).
        if host == "teams.microsoft.com" || host.hasSuffix(".teams.microsoft.com") {
            return kind == "meeting" ? nil : "chat"
        }
        let labels = host.split(separator: ".")
        for rule in rules {
            if rule.hosts.contains(where: { ruleHost in
                if ruleHost.contains(".") {
                    return host == ruleHost || host.hasSuffix(".\(ruleHost)")
                }
                return labels.contains(Substring(ruleHost))
            }) {
                return rule.tag
            }
        }
        if kind != "meeting", ["meet.google.com", "zoom.us"].contains(where: { host == $0 || host.hasSuffix(".\($0)") }) {
            return "meeting"
        }
        return nil
    }

    private static func appAutoTag(appName: String?, bundleId: String?, kind: String) -> String? {
        let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let bundle = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !name.isEmpty || !bundle.isEmpty else { return nil }

        let codeTokens = [
            "xcode", "vscode", "visual studio code", "cursor", "windsurf", "zed",
            "jetbrains", "intellij", "webstorm", "pycharm", "goland", "clion", "rider",
            "sublime", "nova", "neovim", "terminal", "iterm", "warp", "ghostty",
            "alacritty", "kitty", "github desktop", "tower", "fork",
        ]
        if matchesAny(codeTokens, in: name, bundle: bundle) { return "code" }

        // Teams is a chat app, but a meeting recorded in it was a call, not a chat.
        if kind != "meeting", matchesAny(["teams"], in: name, bundle: bundle) { return "chat" }

        let chatTokens = [
            "slack", "discord", "whatsapp", "telegram", "signal",
            "messages", "imessage", "messenger", "beeper", "zulip", "element",
        ]
        if matchesAny(chatTokens, in: name, bundle: bundle) { return "chat" }

        let emailBundleTokens = ["apple.mail", "superhuman", "spark", "mimestream", "airmail", "thunderbird", "outlook", "canary mail", "canarymail", "mailmate", "postbox", "protonmail"]
        if name == "mail" || matchesAny(emailBundleTokens, in: name, bundle: bundle) { return "email" }

        let designTokens = ["figma", "sketch", "framer", "photoshop", "illustrator", "pixelmator", "affinity", "blender"]
        if matchesAny(designTokens, in: name, bundle: bundle) { return "design" }

        let docsBundleTokens = ["notion", "obsidian", "apple.notes", "bear", "craft", "ulysses", "ia writer", "typora", "pages", "logseq", "evernote"]
        if name == "notes" || matchesAny(docsBundleTokens, in: name, bundle: bundle) { return "docs" }

        let tasksTokens = ["linear", "jira", "things", "todoist", "asana"]
        if matchesAny(tasksTokens, in: name, bundle: bundle) { return "tasks" }

        let aiTokens = ["claude", "chatgpt", "codex", "perplexity", "conductor"]
        if matchesAny(aiTokens, in: name, bundle: bundle) { return "ai" }

        if kind != "meeting", matchesAny(["zoom", "google meet", "facetime", "webex"], in: name, bundle: bundle) {
            return "meeting"
        }
        return nil
    }

    private static func matchesAny(_ tokens: [String], in name: String, bundle: String) -> Bool {
        let nameWords = Set(name.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let bundleParts = bundle.split { $0 == "." || $0 == "-" || $0 == "_" }.map(String.init)
        return tokens.contains { token in
            if token.contains(" ") || token.contains(".") {
                return name.contains(token) || bundle.contains(token)
            }
            if nameWords.contains(token) {
                return true
            }
            return bundleParts.contains { part in
                part == token || (token.count >= 5 && part.hasPrefix(token))
            }
        }
    }

    private static let topicAutoTagRules: [(tag: String, keywords: [String])] = [
        ("bug", ["bug", "bugs", "crash", "crashes", "regression", "broken", "hotfix", "stacktrace", "exception", "rollback", "debug"]),
        ("pricing", ["pricing", "price", "invoice", "billing", "subscription", "arr", "mrr", "discount", "budget", "revenue"]),
        ("hiring", ["hiring", "hire", "candidate", "interview", "recruiting", "recruiter", "resume", "headcount", "onboarding"]),
        ("design", ["design", "figma", "mockup", "wireframe", "prototype", "typography", "layout", "ux", "ui", "brand", "canvas"]),
        ("standup", ["standup", "stand-up", "daily", "blocker", "blockers", "sprint", "retro", "retrospective", "scrum"]),
        ("roadmap", ["roadmap", "milestone", "milestones", "quarter", "q1", "q2", "q3", "q4", "priority", "priorities", "strategy", "okr", "okrs", "planning"]),
        ("legal", ["legal", "contract", "nda", "msa", "dpa", "compliance", "gdpr", "hipaa", "soc2", "terms", "privacy", "attorney", "lawyer"]),
        ("release", ["release", "ship", "shipping", "launch", "deploy", "deployment", "beta", "rollout", "changelog"]),
        ("investor", ["investor", "investors", "fundraise", "fundraising", "pitch", "board"]),
        ("customer", ["customer", "customers", "client", "clients", "prospect", "demo", "churn", "renewal", "enterprise"]),
    ]
}
