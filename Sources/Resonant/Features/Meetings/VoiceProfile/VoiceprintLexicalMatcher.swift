import Foundation

/// Lexical, email-alias, nickname, and Contacts relationship classifiers used by
/// `VoiceprintIdentityMatcher`.
enum VoiceprintLexicalMatcher {

    enum LexicalRelation: Equatable {
        case exactEmailAlias
        case exactFullName
        case nicknameFullName
        case emailMatchesName
        case partialNameOrHandle
        case neutral
        case conflictingFullNames

        var isStrongCorroboration: Bool {
            switch self {
            case .exactEmailAlias, .exactFullName, .nicknameFullName, .emailMatchesName:
                return true
            case .partialNameOrHandle, .neutral, .conflictingFullNames:
                return false
            }
        }
    }

    enum ContactRelation: Equatable {
        case sameCard
        case differentCards
        case none
    }

    static func classifyLexicalRelation(
        displayNameA: String,
        emailA: String?,
        displayNameB: String,
        emailB: String?
    ) -> LexicalRelation {
        let emailsA = emailA.map { Set([$0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]) } ?? []
        let emailsB = emailB.map { Set([$0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]) } ?? []
        let gmailsA = Set(emailsA.compactMap(canonicalGmailAddress))
        let gmailsB = Set(emailsB.compactMap(canonicalGmailAddress))
        let localsA = Set(emailsA.compactMap(nonGenericEmailLocalPart))
        let localsB = Set(emailsB.compactMap(nonGenericEmailLocalPart))
        let tokensA = normalizedHumanTokens(displayNameA, excludingEmails: emailsA)
        let tokensB = normalizedHumanTokens(displayNameB, excludingEmails: emailsB)

        return evaluateLexicalRelation(
            tokensA: tokensA,
            hasHumanA: tokensA.count >= 2 && !displayNameA.contains("@"),
            gmailsA: gmailsA,
            localsA: localsA,
            tokensB: tokensB,
            hasHumanB: tokensB.count >= 2 && !displayNameB.contains("@"),
            gmailsB: gmailsB,
            localsB: localsB
        )
    }

    static func evaluateLexicalRelation(
        tokensA: [String],
        hasHumanA: Bool,
        gmailsA: Set<String>,
        localsA: Set<String>,
        tokensB: [String],
        hasHumanB: Bool,
        gmailsB: Set<String>,
        localsB: Set<String>
    ) -> LexicalRelation {
        if !gmailsA.isEmpty && !gmailsA.isDisjoint(with: gmailsB) {
            return .exactEmailAlias
        }
        if hasHumanA && hasHumanB && tokensA == tokensB {
            return .exactFullName
        }
        if hasHumanA && hasHumanB,
           let firstA = tokensA.first, let lastA = tokensA.last,
           let firstB = tokensB.first, let lastB = tokensB.last,
           lastA == lastB,
           namesAreEquivalent(firstA, firstB) {
            return .nicknameFullName
        }
        if hasHumanA && !localsB.isEmpty && emailLocalsMatchFullName(localsB, nameTokens: tokensA) {
            return .emailMatchesName
        }
        if hasHumanB && !localsA.isEmpty && emailLocalsMatchFullName(localsA, nameTokens: tokensB) {
            return .emailMatchesName
        }

        if let firstA = tokensA.first, let firstB = tokensB.first,
           firstA.count >= 2, firstB.count >= 2,
           namesAreEquivalent(firstA, firstB) {
            return .partialNameOrHandle
        }
        if !localsA.isEmpty && !localsB.isEmpty {
            let sharedLong = localsA.intersection(localsB).contains { $0.count >= 4 }
            if sharedLong {
                return .partialNameOrHandle
            }
        }
        if tokensA.count == 1 && hasHumanB, let single = tokensA.first, single.count >= 2 {
            if tokensB.contains(where: { namesAreEquivalent(single, $0) }) {
                return .partialNameOrHandle
            }
        }
        if tokensB.count == 1 && hasHumanA, let single = tokensB.first, single.count >= 2 {
            if tokensA.contains(where: { namesAreEquivalent(single, $0) }) {
                return .partialNameOrHandle
            }
        }

        if hasHumanA && hasHumanB {
            let setA = Set(tokensA)
            let setB = Set(tokensB)
            let anyTokenMatch = !setA.isDisjoint(with: setB)
                || tokensA.contains { tA in tokensB.contains { namesAreEquivalent(tA, $0) } }
            if !anyTokenMatch {
                return .conflictingFullNames
            }
        }

        return .neutral
    }

    static func canonicalGmailAddress(_ rawEmail: String) -> String? {
        let lower = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = lower.split(separator: "@", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let domain = String(parts[1])
        guard domain == "gmail.com" || domain == "googlemail.com" else { return nil }
        var local = String(parts[0])
        if let plusIdx = local.firstIndex(of: "+") {
            local = String(local[..<plusIdx])
        }
        local = local.replacingOccurrences(of: ".", with: "")
        guard !local.isEmpty else { return nil }
        return "\(local)@gmail.com"
    }

    static func nonGenericEmailLocalPart(_ rawEmail: String) -> String? {
        let lower = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let at = lower.firstIndex(of: "@") else { return nil }
        var local = String(lower[..<at])
        if let plus = local.firstIndex(of: "+") {
            local = String(local[..<plus])
        }
        let folded = foldText(local)
        let alnum = String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        guard alnum.count >= 2, !genericRoleLocalParts.contains(alnum) else { return nil }
        return folded
    }

    static func normalizedHumanTokens(_ rawName: String, excludingEmails: Set<String>) -> [String] {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("@") else { return [] }
        let lower = trimmed.lowercased()
        for email in excludingEmails {
            if let local = email.split(separator: "@").first,
               String(local).lowercased() == lower {
                return []
            }
        }
        let folded = foldText(trimmed)
        return folded
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    private static func emailLocalsMatchFullName(_ locals: Set<String>, nameTokens: [String]) -> Bool {
        guard nameTokens.count >= 2 else { return false }
        let first = nameTokens[0]
        let last = nameTokens[nameTokens.count - 1]
        for rawLocal in locals {
            let localTokens = foldText(rawLocal)
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 2 }
            let joined = localTokens.joined()
            if joined == "\(first)\(last)" || joined == "\(last)\(first)" {
                return true
            }
            if let firstInitial = first.first, last.count >= 2 {
                if joined == "\(firstInitial)\(last)" || joined == "\(last)\(firstInitial)" {
                    return true
                }
            }
            if localTokens.count >= 2 {
                let firstMatches = localTokens.contains { namesAreEquivalent($0, first) }
                let lastMatches = localTokens.contains { $0 == last }
                if firstMatches && lastMatches {
                    return true
                }
            }
        }
        return false
    }

    private static func foldText(_ text: String) -> String {
        text
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func namesAreEquivalent(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard let groupA = nicknameCanonicalGroupByToken[a],
              let groupB = nicknameCanonicalGroupByToken[b] else {
            return false
        }
        return groupA == groupB
    }

    private static let genericRoleLocalParts: Set<String> = [
        "info", "hello", "support", "admin", "team", "sales", "contact", "office",
        "noreply", "no-reply", "donotreply", "calendar", "billing", "help", "hr",
        "press", "media", "hi", "mail", "jobs", "careers", "legal", "privacy", "security"
    ]

    private static let nicknameGroups: [[String]] = [
        ["alex", "alexander", "alexandra", "alexei", "sasha", "xander"],
        ["andrew", "andy", "drew"], ["anthony", "tony"], ["arthur", "art", "artie"],
        ["benjamin", "ben", "benji", "benny"], ["bradley", "brad"], ["cameron", "cam"],
        ["catherine", "kate", "katie", "kathy", "cat", "katherine", "kathryn"],
        ["charles", "charlie", "chuck", "chas"], ["christopher", "chris", "topher"],
        ["daniel", "dan", "danny"], ["david", "dave", "davey"],
        ["deborah", "deb", "debbie", "debra"], ["donald", "don", "donnie"],
        ["douglas", "doug"], ["edward", "ed", "eddie", "ned", "ted"],
        ["elizabeth", "liz", "lizzy", "beth", "betty", "eliza", "bess"],
        ["emily", "em", "emmy"], ["frederick", "fred", "freddy"], ["gabriel", "gabe"],
        ["geoffrey", "geoff", "jeff", "jeffrey"], ["gregory", "greg"],
        ["henry", "hank", "harry"], ["jacob", "jake"],
        ["james", "jim", "jimmy", "jamie"], ["jennifer", "jen", "jenny"],
        ["jessica", "jess", "jessie"], ["john", "jon", "johnny", "jack"],
        ["jonathan", "jon", "jonny", "nathan"], ["joseph", "joe", "joey"],
        ["joshua", "josh"], ["kenneth", "ken", "kenny"], ["kimberly", "kim"],
        ["lawrence", "larry"], ["leonard", "leo", "len", "lenny"],
        ["madeline", "maddie", "maddy"], ["margaret", "maggie", "meg", "peggy", "marge"],
        ["matthew", "matt", "matty"], ["maximilian", "max"],
        ["michael", "mike", "mikey", "mick"], ["natalie", "nat"],
        ["nathaniel", "nate", "nathan"], ["nicholas", "nick", "nicky"],
        ["oliver", "ollie"], ["patricia", "pat", "patty", "trish"],
        ["patrick", "pat", "paddy"], ["peter", "pete"], ["philip", "phil"],
        ["raymond", "ray"], ["rebecca", "becky", "becca"],
        ["richard", "rich", "rick", "ricky", "dick"],
        ["robert", "rob", "bob", "bobby", "robbie"], ["ronald", "ron", "ronnie"],
        ["russell", "russ"], ["samuel", "sam", "sammy"], ["samantha", "sam", "sammy"],
        ["stephanie", "steph"], ["stephen", "steven", "steve"],
        ["susan", "sue", "susie", "suzy"], ["theodore", "theo", "ted", "teddy"],
        ["thomas", "tom", "tommy"], ["timothy", "tim", "timmy"],
        ["victoria", "vicki", "vicky", "tori"], ["vincent", "vince", "vinny"],
        ["walter", "walt"], ["william", "will", "bill", "billy", "liam"],
        ["zachary", "zach", "zack"]
    ]

    private static let nicknameCanonicalGroupByToken: [String: Int] = {
        var map: [String: Int] = [:]
        for (groupIndex, names) in nicknameGroups.enumerated() {
            for token in names {
                map[token] = groupIndex
            }
        }
        return map
    }()
}
