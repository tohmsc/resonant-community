import Foundation

enum WritingStyleScope: String, Codable, Sendable, CaseIterable, Hashable {
    case chat
    case email
    case other
    case app

    var defaultLabel: String {
        switch self {
        case .chat: "Messages"
        case .email: "Email"
        case .other: "Everything else"
        case .app: "App"
        }
    }

    var isBuiltInSurface: Bool {
        self != .app
    }
}

enum WritingOpeningCase: String, Codable, Sendable, CaseIterable {
    case defaultRule = "default"
    case lowercase = "lowercase"
    case sentenceCase = "sentence_case"
}

enum WritingTrailingPeriod: String, Codable, Sendable, CaseIterable {
    case defaultRule = "default"
    case omit = "omit"
    case always = "always"
}

enum WritingAutoBullets: String, Codable, Sendable, CaseIterable {
    case defaultRule = "default"
    case off = "off"
}

struct WritingStyleRule: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var scope: WritingStyleScope
    var appMatch: String?
    var label: String
    var polishLevel: String?
    var openingCase: WritingOpeningCase
    var trailingPeriod: WritingTrailingPeriod
    var autoBullets: WritingAutoBullets
    var instruction: String
    var enabled: Bool

    init(
        id: String = UUID().uuidString,
        scope: WritingStyleScope,
        appMatch: String? = nil,
        label: String = "",
        polishLevel: String? = nil,
        openingCase: WritingOpeningCase = .defaultRule,
        trailingPeriod: WritingTrailingPeriod = .defaultRule,
        autoBullets: WritingAutoBullets = .defaultRule,
        instruction: String = "",
        enabled: Bool = true
    ) {
        self.id = id
        self.scope = scope
        self.appMatch = appMatch
        self.label = label
        self.polishLevel = polishLevel
        self.openingCase = openingCase
        self.trailingPeriod = trailingPeriod
        self.autoBullets = autoBullets
        self.instruction = instruction
        self.enabled = enabled
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawScope = try container.decode(String.self, forKey: .scope)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedScope = WritingStyleScope(rawValue: rawScope) else {
            throw DecodingError.dataCorruptedError(
                forKey: .scope,
                in: container,
                debugDescription: "Unknown WritingStyleScope: \(rawScope)"
            )
        }
        scope = parsedScope
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
        appMatch = try container.decodeIfPresent(String.self, forKey: .appMatch)
        label = try container.decodeIfPresent(String.self, forKey: .label) ?? ""
        polishLevel = try container.decodeIfPresent(String.self, forKey: .polishLevel)
        let rawOpening = try container.decodeIfPresent(String.self, forKey: .openingCase) ?? ""
        openingCase = WritingOpeningCase(rawValue: rawOpening) ?? .defaultRule
        let rawPeriod = try container.decodeIfPresent(String.self, forKey: .trailingPeriod) ?? ""
        trailingPeriod = WritingTrailingPeriod(rawValue: rawPeriod) ?? .defaultRule
        let rawBullets = try container.decodeIfPresent(String.self, forKey: .autoBullets) ?? ""
        autoBullets = WritingAutoBullets(rawValue: rawBullets) ?? .defaultRule
        instruction = try container.decodeIfPresent(String.self, forKey: .instruction) ?? ""
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    var stylePolicy: StylePolicy {
        let opening: OpeningCasePolicy = switch openingCase {
        case .defaultRule: .inherit
        case .lowercase: .lowercase
        case .sentenceCase: .sentenceCase
        }
        let bullets: ListMarkerPolicy = switch autoBullets {
        case .defaultRule: .inherit
        case .off: .omit
        }
        let period: TrailingPeriodPolicy = switch trailingPeriod {
        case .defaultRule: .inherit
        case .omit: .omit
        case .always: .require
        }
        return StylePolicy(
            openingCase: opening,
            listMarkers: bullets,
            trailingPeriod: period
        )
    }

    var resolvedPolishLevel: DictationPolishLevel? {
        guard scope == .app, let raw = polishLevel else { return nil }
        return DictationPolishLevel(rawValue: raw)
    }

    func aiStyleInstruction(autoPunctuationEnabled: Bool = true) -> String? {
        var hints: [String] = []
        switch openingCase {
        case .lowercase:
            hints.append("start with a lowercase letter")
        case .sentenceCase:
            hints.append("use sentence-case capitalization")
        case .defaultRule:
            break
        }
        if autoPunctuationEnabled {
            switch trailingPeriod {
            case .omit:
                hints.append("omit the trailing period")
            case .always:
                hints.append("end sentences with a period")
            case .defaultRule:
                break
            }
        }
        if autoBullets == .off {
            hints.append("do not format as bullet points")
        }

        let cleanNote = WritingStyleRuleEngine.sanitizeSingleLine(
            instruction,
            maxChars: WritingStyleRuleEngine.maxInstructionChars
        )
        if hints.isEmpty && cleanNote.isEmpty {
            return nil
        }

        var parts: [String] = []
        if !hints.isEmpty {
            parts.append(hints.joined(separator: "; "))
        }
        if !cleanNote.isEmpty {
            parts.append(cleanNote)
        }
        return parts.joined(separator: ". ")
    }
}

enum WritingStyleRuleEngine {
    static let maxRules = 32
    static let maxInstructionChars = 240
    static let maxAppMatchChars = 120
    static let maxLabelChars = 80

    private static let preservedAbbreviations: Set<String> = [
        "e.g.", "i.e.", "etc.", "vs.", "a.m.", "p.m.", "dr.", "mr.", "mrs.", "ms.", "prof.",
        "u.s.", "u.k.",
    ]

    private static let firstPersonWords: Set<String> = [
        "I", "I'm", "I’m", "I'll", "I’ll", "I've", "I’ve", "I'd", "I’d",
    ]

    static func decode(json: String) -> [WritingStyleRule] {
        guard let data = json.data(using: .utf8) else { return [] }
        do {
            let raw = try JSONSerialization.jsonObject(with: data)
            guard let array = raw as? [Any] else { return [] }
            return decodeElements(from: array)
        } catch {
            return []
        }
    }

    static func decode(jsonObject: Any) -> [WritingStyleRule]? {
        guard let array = jsonObject as? [Any],
              JSONSerialization.isValidJSONObject(jsonObject)
        else {
            return nil
        }
        return decodeElements(from: array)
    }

    private static func decodeElements(from array: [Any]) -> [WritingStyleRule] {
        let decoder = JSONDecoder()
        var parsed: [WritingStyleRule] = []
        for item in array {
            guard item is NSDictionary,
                  JSONSerialization.isValidJSONObject(item)
            else { continue }
            do {
                let itemData = try JSONSerialization.data(withJSONObject: item)
                let decoded = try decoder.decode(WritingStyleRule.self, from: itemData)
                parsed.append(decoded)
            } catch {
                continue
            }
        }
        return normalize(parsed)
    }

    static func encode(_ rules: [WritingStyleRule]) -> String {
        let normalized = normalize(rules)
        do {
            let data = try JSONEncoder().encode(normalized)
            return String(data: data, encoding: .utf8) ?? "[]"
        } catch {
            return "[]"
        }
    }

    static func normalize(_ rules: [WritingStyleRule]) -> [WritingStyleRule] {
        var result: [WritingStyleRule] = []
        var seenIDs: Set<String> = []
        var seenSurfaces: Set<WritingStyleScope> = []

        for var rule in rules {
            if result.count >= maxRules {
                break
            }

            if rule.scope.isBuiltInSurface {
                if !seenSurfaces.insert(rule.scope).inserted {
                    continue
                }
                rule.appMatch = nil
                rule.polishLevel = nil
            } else {
                let rawMatch = rule.appMatch ?? ""
                let cleanMatch = sanitizeSingleLine(rawMatch, maxChars: maxAppMatchChars)
                if cleanMatch.isEmpty {
                    continue
                }
                rule.appMatch = cleanMatch
                if let rawPolish = rule.polishLevel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   DictationPolishLevel(rawValue: rawPolish) != nil {
                    rule.polishLevel = rawPolish
                } else {
                    rule.polishLevel = nil
                }
            }

            let cleanID = sanitizeSingleLine(rule.id, maxChars: 80)
            if cleanID.isEmpty {
                switch rule.scope {
                case .chat: rule.id = "surface-chat"
                case .email: rule.id = "surface-email"
                case .other: rule.id = "surface-other"
                case .app: rule.id = UUID().uuidString.lowercased()
                }
            } else {
                rule.id = cleanID
            }
            if !seenIDs.insert(rule.id).inserted {
                continue
            }

            let cleanLabel = sanitizeSingleLine(rule.label, maxChars: maxLabelChars)
            if cleanLabel.isEmpty {
                if rule.scope == .app {
                    rule.label = rule.appMatch ?? "App"
                } else {
                    rule.label = rule.scope.defaultLabel
                }
            } else {
                rule.label = cleanLabel
            }

            rule.instruction = sanitizeSingleLine(rule.instruction, maxChars: maxInstructionChars)
            result.append(rule)
        }

        return result
    }

    static func surfaceScope(for surfaceKind: SurfaceKind) -> WritingStyleScope {
        switch surfaceKind {
        case .chat, .social:
            return .chat
        case .email:
            return .email
        default:
            return .other
        }
    }

    static func effectiveSurfaceScope(for surface: SurfaceDescriptor) -> WritingStyleScope {
        let host = normalizedHost(surface.siteHost) ?? hostFromURL(surface.browserURL)
        let isBrowser = EmailContextSupport.isBrowserApp(
            appName: surface.appName,
            bundleId: surface.bundleId
        ) || host != nil
        if isBrowser {
            let hasBrowserURL = hasNonEmptyMetadata([surface.browserURL])
            if EmailContextSupport.isVerifiedWebmailURL(hasBrowserURL ? surface.browserURL : surface.siteHost) {
                return .email
            }
            guard let host,
                  let hostKind = SurfaceClassifier.authoritativeHostSurfaceKind(for: host) else {
                return .other
            }
            return surfaceScope(for: hostKind)
        }
        if EmailContextSupport.isEmailContext(
            appName: surface.appName,
            bundleId: surface.bundleId,
            windowTitle: surface.windowTitle,
            browserURL: surface.browserURL
        ) || surface.bundleId?.lowercased() == "com.readdle.smartemail-mac" {
            return .email
        }
        if SurfaceClassifier.isNativeChatOrSocialApp(
            appName: surface.appName,
            bundleId: surface.bundleId
        ) {
            return .chat
        }
        return .other
    }

    static func verifiedHost(for surface: SurfaceDescriptor) -> String? {
        guard let host = normalizedHost(surface.siteHost) ?? hostFromURL(surface.browserURL) else {
            return nil
        }
        let stripped = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return stripped.isEmpty ? nil : stripped
    }

    static func isBrowserSurface(_ surface: SurfaceDescriptor) -> Bool {
        EmailContextSupport.isBrowserApp(
            appName: surface.appName,
            bundleId: surface.bundleId
        ) || verifiedHost(for: surface) != nil
    }

    static func hasNonEmptyMetadata(_ values: [String?]) -> Bool {
        values.contains { value in
            guard let value else { return false }
            return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    static func hasValidTargetContext(for surface: SurfaceDescriptor?) -> Bool {
        guard let surface else { return false }
        return hasNonEmptyMetadata([
            surface.appName,
            surface.bundleId,
            surface.windowTitle,
            surface.browserURL,
            surface.siteHost,
        ])
    }

    static func resolve(
        rules: [WritingStyleRule],
        surface: SurfaceDescriptor,
        surfaceScopeOverride: WritingStyleScope? = nil
    ) -> WritingStyleRule? {
        guard hasValidTargetContext(for: surface) else { return nil }
        return resolve(
            rules: rules,
            appName: surface.appName,
            bundleId: surface.bundleId,
            browserURL: surface.browserURL,
            siteHost: surface.siteHost,
            surfaceKind: surface.kind,
            surfaceScopeOverride: surfaceScopeOverride ?? effectiveSurfaceScope(for: surface)
        )
    }

    static func resolve(
        rules: [WritingStyleRule],
        appName: String?,
        bundleId: String?,
        browserURL: String?,
        siteHost: String? = nil,
        surfaceKind: SurfaceKind,
        surfaceScopeOverride: WritingStyleScope? = nil
    ) -> WritingStyleRule? {
        guard hasNonEmptyMetadata([appName, bundleId, browserURL, siteHost]) else {
            return nil
        }
        let host = normalizedHost(siteHost) ?? hostFromURL(browserURL)
        var bestRule: WritingStyleRule?
        var bestScore = 0
        var bestLen = 0

        for rule in rules where rule.enabled && rule.scope == .app {
            guard let rawMatch = rule.appMatch else { continue }
            var query = rawMatch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if query.hasSuffix(".") {
                let candidate = String(query.dropLast())
                if candidate == "localhost" || isValidDomainQuery(candidate) {
                    query = candidate
                }
            }
            guard !query.isEmpty else { continue }

            let score = appMatchScore(
                query: query,
                appName: appName,
                bundleId: bundleId,
                host: host
            )
            guard score > 0 else { continue }

            let matchLen = query.count
            if score > bestScore || (score == bestScore && matchLen > bestLen) {
                bestRule = rule
                bestScore = score
                bestLen = matchLen
            }
        }

        if let bestRule {
            return bestRule
        }

        let targetScope = surfaceScopeOverride ?? surfaceScope(for: surfaceKind)
        return rules.first { $0.enabled && $0.scope == targetScope }
    }

    static func lowercasedOpening(in text: String) -> String {
        guard let idx = text.firstIndex(where: \.isLetter) else { return text }
        let letter = text[idx]
        guard letter.isUppercase,
              !shouldSkipOpeningCaseRewrite(text, firstAlphaIndex: idx),
              !isFirstPersonOrAcronym(text, firstAlphaIndex: idx)
        else {
            return text
        }
        var out = text
        out.replaceSubrange(idx...idx, with: letter.lowercased())
        return out
    }

    static func shouldSkipSentenceCaseOpening(in text: String) -> Bool {
        guard let idx = text.firstIndex(where: \.isLetter) else { return false }
        return shouldSkipOpeningCaseRewrite(text, firstAlphaIndex: idx)
            || isIntentionalCamelBrand(text, firstAlphaIndex: idx)
    }

    static func removingTrailingPeriod(from text: String) -> String {
        let trimmed = trimmedTrailingWhitespace(text)
        guard trimmed.hasSuffix("."),
              !trimmed.hasSuffix(".."),
              !endsWithPreservedAbbreviation(trimmed)
        else {
            return text
        }
        return String(trimmed.dropLast())
    }

    static func applyDeterministicFormatting(
        _ text: String,
        policy: StylePolicy,
        autoPunctuationEnabled: Bool,
        preserveEmailClosing: Bool = false,
        fallbackSenderName: String? = nil
    ) -> String {
        var out = text

        switch policy.openingCase {
        case .lowercase:
            out = lowercasedOpening(in: out)
        case .sentenceCase:
            if let idx = out.firstIndex(where: \.isLetter) {
                let letter = out[idx]
                if letter.isLowercase, !shouldSkipSentenceCaseOpening(in: out) {
                    out.replaceSubrange(idx...idx, with: letter.uppercased())
                }
            }
        case .inherit:
            break
        }

        if autoPunctuationEnabled {
            switch policy.trailingPeriod {
            case .omit:
                out = removingTrailingPeriod(from: out)
            case .require:
                let trimmed = trimmedTrailingWhitespace(out)
                if preserveEmailClosing
                    && EmailSignatureSupport.hasTrailingClosing(trimmed, fallbackSenderName: fallbackSenderName) {
                    break
                }
                out = TextFormatter.ensuredTrailingPunctuation(trimmed)
            case .inherit:
                break
            }
        }

        return out
    }

    static func lineHasListMarker(_ line: Substring) -> Bool {
        TextFormatter.lineHasListMarker(line)
    }

    static func listMarkerLineCount(in text: String) -> Int {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .filter { lineHasListMarker($0) }
            .count
    }

    static func introducedBulletList(original: String, candidate: String) -> Bool {
        listMarkerLineCount(in: candidate) > listMarkerLineCount(in: original)
    }

    static func restoreCanonicalCasings(
        _ text: String,
        writtenForms: [String],
        learnedCasings: [String: String]
    ) -> String {
        guard !text.isEmpty, !(writtenForms.isEmpty && learnedCasings.isEmpty) else {
            return text
        }
        var wordCasings = learnedCasings
        var multiWordForms: [String] = []
        var seenMulti = Set<String>()

        for raw in writtenForms {
            let written = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !written.isEmpty, written.contains(where: \.isUppercase) else { continue }
            if written.contains(where: \.isWhitespace) {
                if seenMulti.insert(written.lowercased()).inserted {
                    multiWordForms.append(written)
                }
            } else {
                wordCasings[written.lowercased()] = written
            }
        }

        var out = text
        for phrase in multiWordForms.sorted(by: { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }) {
            out = replaceWholePhraseCaseInsensitively(out, phrase: phrase)
        }

        if !wordCasings.isEmpty {
            out = LearnedCasingApplier.apply(wordCasings, to: out)
        }
        return out
    }

    private static func replaceWholePhraseCaseInsensitively(
        _ text: String,
        phrase: String
    ) -> String {
        let urlRanges = LearnedCasingApplier.protectedURLRanges(in: text)
        var ranges: [Range<String.Index>] = []
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let found = text.range(of: phrase, options: .caseInsensitive, range: searchStart..<text.endIndex) {
            if !LearnedCasingApplier.overlapsAny(found, in: urlRanges),
               isWholePhraseBoundary(in: text, range: found),
               String(text[found]) != phrase {
                ranges.append(found)
            }
            searchStart = found.upperBound
        }
        guard !ranges.isEmpty else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        var cursor = text.startIndex
        for range in ranges {
            result.append(contentsOf: text[cursor..<range.lowerBound])
            result.append(phrase)
            cursor = range.upperBound
        }
        result.append(contentsOf: text[cursor..<text.endIndex])
        return result
    }

    private static func isWholePhraseBoundary(in text: String, range: Range<String.Index>) -> Bool {
        if range.lowerBound > text.startIndex {
            let prev = text[text.index(before: range.lowerBound)]
            if prev.isLetter || prev.isNumber || prev == "_" || prev == "@" || prev == "." {
                return false
            }
        }
        if range.upperBound < text.endIndex {
            let next = text[range.upperBound]
            if next.isLetter || next.isNumber || next == "_" || next == "@" {
                return false
            }
            if next == "." {
                let afterDotStart = text.index(after: range.upperBound)
                var count = 0
                var idx = afterDotStart
                while idx < text.endIndex && text[idx].isASCII && text[idx].isLetter {
                    count += 1
                    if count >= 2 { return false }
                    idx = text.index(after: idx)
                }
            }
        }
        return true
    }

    static func sanitizeSingleLine(_ raw: String, maxChars: Int) -> String {
        var cleaned = ""
        cleaned.reserveCapacity(min(raw.count, maxChars))
        var pendingSpace = false

        for scalar in raw.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !cleaned.isEmpty {
                    pendingSpace = true
                }
                continue
            }
            if pendingSpace {
                if cleaned.count + 1 >= maxChars {
                    break
                }
                cleaned.append(" ")
                pendingSpace = false
            }
            if cleaned.count >= maxChars {
                break
            }
            cleaned.unicodeScalars.append(scalar)
        }

        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isValidHostLabel(_ label: Substring) -> Bool {
        !label.isEmpty
            && !label.hasPrefix("-")
            && !label.hasSuffix("-")
            && label.allSatisfy { ch in
                ch.isASCII && (ch.isLowercase || ch.isNumber || ch == "-")
            }
    }

    private static func isValidDomainQuery(_ query: String) -> Bool {
        if query.contains(where: \.isWhitespace) || query.hasSuffix(".exe") {
            return false
        }
        let labels = query.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy(isValidHostLabel)
    }

    private static func appMatchScore(
        query: String,
        appName: String?,
        bundleId: String?,
        host: String?
    ) -> Int {
        let appLower = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let bundleLower = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let hostLower = host ?? ""

        let strippedHost = hostLower.hasPrefix("www.") ? String(hostLower.dropFirst(4)) : hostLower
        let isDomainQuery = isValidDomainQuery(query)
        let isExactHostQuery = query == "localhost" || isDomainQuery
        if isExactHostQuery, !hostLower.isEmpty, hostLower == query || strippedHost == query {
            return 5
        }
        if isDomainQuery, !hostLower.isEmpty, hostLower.hasSuffix("." + query) {
            return 4
        }
        if bundleLower == query || appLower == query {
            return 3
        }
        if query.count >= 2,
           !isDomainQuery,
           containsOnTokenBoundary(query, in: appLower) || containsOnTokenBoundary(query, in: bundleLower) {
            return 1
        }
        return 0
    }

    private static func isTokenChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber
    }

    private static func containsOnTokenBoundary(_ query: String, in text: String) -> Bool {
        guard !query.isEmpty else { return false }
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: query, range: searchStart..<text.endIndex) {
            let validStart = range.lowerBound == text.startIndex
                || !isTokenChar(text[text.index(before: range.lowerBound)])
            let validEnd = range.upperBound == text.endIndex
                || !isTokenChar(text[range.upperBound])
            if validStart && validEnd {
                return true
            }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }

    private static func normalizedHost(_ raw: String?) -> String? {
        guard var host = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty
        else { return nil }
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

    private static func hostFromURL(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        if !trimmed.contains(where: \.isWhitespace),
           let components = URLComponents(string: trimmed, encodingInvalidCharacters: true),
           let encoded = components.encodedHost,
           !encoded.isEmpty,
           !encoded.contains("%") {
            return normalizedHost(encoded)
        }
        if let parsed = URL(string: trimmed), let host = parsed.host, !host.isEmpty {
            return normalizedHost(host)
        }
        let withoutScheme: String
        if trimmed.lowercased().hasPrefix("https://") {
            withoutScheme = String(trimmed.dropFirst(8))
        } else if trimmed.lowercased().hasPrefix("http://") {
            withoutScheme = String(trimmed.dropFirst(7))
        } else {
            withoutScheme = trimmed
        }
        let hostPort = withoutScheme.split(whereSeparator: { $0 == "/" || $0 == "?" || $0 == "#" }).first
        guard let hostPart = hostPort?.split(separator: ":").first else { return nil }
        guard let host = normalizedHost(String(hostPart)),
              host.contains(".") || host == "localhost"
        else { return nil }
        return host
    }

    private static func shouldSkipOpeningCaseRewrite(_ text: String, firstAlphaIndex: String.Index) -> Bool {
        let prefix = text[..<firstAlphaIndex]
        if prefix.hasSuffix("@") || prefix.hasSuffix("#") {
            return true
        }
        return LearnedCasingApplier.protectedURLRanges(in: text).contains {
            $0.lowerBound <= firstAlphaIndex && firstAlphaIndex < $0.upperBound
        }
    }

    private static func isFirstPersonOrAcronym(_ text: String, firstAlphaIndex: String.Index) -> Bool {
        let rest = text[firstAlphaIndex...]
        let token = String(rest.prefix(while: { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "’" }))
        if firstPersonWords.contains(token) {
            return true
        }
        let head = String(token.split(whereSeparator: { $0 == "'" || $0 == "’" }).first ?? Substring(token))
        let alphaChars = head.filter(\.isLetter)
        return alphaChars.count >= 2 && alphaChars.allSatisfy(\.isUppercase)
    }

    private static func isIntentionalCamelBrand(_ text: String, firstAlphaIndex: String.Index) -> Bool {
        let rest = text[firstAlphaIndex...]
        let token = rest.prefix(while: { $0.isLetter || $0.isNumber })
        guard let first = token.first, first.isLowercase else { return false }
        return token.dropFirst().contains(where: \.isUppercase)
    }

    private static func endsWithPreservedAbbreviation(_ trimmed: String) -> Bool {
        let lastWhitespace = trimmed.lastIndex(where: \.isWhitespace)
        let rawLast: Substring = if let lastWhitespace {
            trimmed[trimmed.index(after: lastWhitespace)...]
        } else {
            trimmed[...]
        }
        let openingTrimSet = CharacterSet(charactersIn: "([\"'“‘")
        let lastToken = String(rawLast)
            .trimmingCharacters(in: openingTrimSet)
            .lowercased()
        if preservedAbbreviations.contains(lastToken) {
            return true
        }
        var stem = lastToken
        while stem.hasSuffix(".") {
            stem.removeLast()
        }
        let segments = stem.split(separator: ".", omittingEmptySubsequences: false)
        return segments.count >= 2 && segments.allSatisfy { $0.count == 1 }
    }

    private static func trimmedTrailingWhitespace(_ text: String) -> String {
        var result = text
        while let last = result.last, last.isWhitespace {
            result.removeLast()
        }
        return result
    }
}
