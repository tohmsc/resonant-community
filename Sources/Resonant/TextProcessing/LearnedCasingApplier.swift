import Foundation

/// Applies learned casing preferences — the case-only corrections the user
/// keeps making that the dictionary pipeline discards ("figma" → "Figma",
/// "John.Doe@Company.com" for a re-cased email). Keys are lowercased tokens;
/// values carry the user's preferred casing.
enum LearnedCasingApplier {
    private static let maxReplacementsPerToken = 12

    static func apply(_ casings: [String: String], to text: String) -> String {
        guard !casings.isEmpty, !text.isEmpty else { return text }

        var result = text
        // Longest keys first so an email preference wins over a word
        // preference embedded inside it. A preferred value equal to its key is
        // still meaningful: it lowercases a token the ASR keeps capitalizing.
        for (key, preferred) in casings.sorted(by: { $0.key.count > $1.key.count }) {
            guard !key.isEmpty else { continue }
            result = applyOne(key: key, preferred: preferred, to: result)
        }
        return result
    }

    private static func applyOne(key: String, preferred: String, to text: String) -> String {
        let escaped = NSRegularExpression.escapedPattern(for: key)
        let pattern: String
        if key.contains("@") {
            // Full email address: bound by non-address characters.
            pattern = #"(?i)(?<![A-Za-z0-9._%+-])"# + escaped + #"(?![A-Za-z0-9.-])"#
        } else {
            // Plain word: never re-case the leading label of a domain
            // ("substack" in "substack.com"), an email local part or domain
            // label (either side of "@"), or a handle ("@figma").
            pattern = #"(?i)(?<![@.])\b"# + escaped + #"\b(?!\.[A-Za-z]{2,})(?!@)"#
        }

        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        let matches = Array(regex.matches(in: text, range: range).prefix(maxReplacementsPerToken))
        guard !matches.isEmpty else { return text }

        let urlRanges = protectedURLRanges(in: text)
        let isAllLowercase = preferred.first.map(\.isLowercase) == true
            && !preferred.contains(where: \.isUppercase)
        var replacements: [Range<String.Index>] = []
        replacements.reserveCapacity(matches.count)
        for match in matches {
            guard let textRange = Range(match.range, in: text),
                  !overlapsAny(textRange, in: urlRanges)
            else { continue }
            let current = String(text[textRange])
            guard current != preferred else { continue }
            // An all-lowercase preference must not undo sentence-initial capitalization,
            // whereas mixed-case brands (e.g. "iPhone") should restore cleanly.
            if isAllLowercase, isSentenceInitial(textRange, in: text) { continue }
            replacements.append(textRange)
        }
        guard !replacements.isEmpty else { return text }

        var result = ""
        result.reserveCapacity(text.count)
        var cursor = text.startIndex
        for replacement in replacements {
            guard replacement.lowerBound >= cursor else { continue }
            result.append(contentsOf: text[cursor..<replacement.lowerBound])
            result.append(preferred)
            cursor = replacement.upperBound
        }
        result.append(contentsOf: text[cursor..<text.endIndex])
        return result
    }

    static func protectedURLRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var tokenStart: String.Index?

        for idx in text.indices {
            if text[idx].isWhitespace {
                if let start = tokenStart {
                    collectTokenURLRanges(in: text[start..<idx], into: &ranges)
                    tokenStart = nil
                }
            } else if tokenStart == nil {
                tokenStart = idx
            }
        }
        if let start = tokenStart {
            collectTokenURLRanges(in: text[start..<text.endIndex], into: &ranges)
        }
        return ranges
    }

    static func overlapsAny(
        _ range: Range<String.Index>,
        in protectedRanges: [Range<String.Index>]
    ) -> Bool {
        protectedRanges.contains { range.lowerBound < $0.upperBound && $0.lowerBound < range.upperBound }
    }

    private static let openingDelimiters: Set<Character> = [
        "(", "[", "{", "<", "\"", "'", "“", "‘",
    ]
    private static let trailingDelimiters: Set<Character> = [
        "]", "}", ">", "\"", "'", "”", "’", ",", ".", ";", "!", "?",
    ]
    private static let trailingSentencePunctuation: Set<Character> = [
        ",", ".", ";", "!", "?", "\"", "'", "”", "’",
    ]

    private static func collectTokenURLRanges(
        in token: Substring,
        into ranges: inout [Range<String.Index>]
    ) {
        if let wholeRange = trimmedURLRange(in: token) {
            ranges.append(wholeRange)
        }
        collectMarkdownLinkURLRanges(in: token, into: &ranges)
        collectEmbeddedURLRanges(in: token, into: &ranges)
    }

    private static func stripTrailingSentencePunctuation(in slice: Substring) -> String.Index {
        var e = slice.endIndex
        while e > slice.startIndex {
            let prev = slice.index(before: e)
            if trailingSentencePunctuation.contains(slice[prev]) {
                e = prev
            } else {
                break
            }
        }
        return e
    }

    private static func collectMarkdownLinkURLRanges(
        in token: Substring,
        into ranges: inout [Range<String.Index>]
    ) {
        var scan = token.startIndex
        while scan < token.endIndex,
              let marker = token[scan..<token.endIndex].range(of: "](") {
            let destStart = marker.upperBound
            var depth = 0
            var destEnd = token.endIndex
            var idx = destStart
            while idx < token.endIndex {
                let ch = token[idx]
                if ch == "(" {
                    depth += 1
                } else if ch == ")" {
                    if depth == 0 {
                        destEnd = idx
                        break
                    }
                    depth -= 1
                }
                idx = token.index(after: idx)
            }
            var s = destStart
            var e = destEnd
            if token[s..<e].hasPrefix("<"), token[s..<e].hasSuffix(">"), token.distance(from: s, to: e) >= 2 {
                s = token.index(after: s)
                e = token.index(before: e)
            }
            e = stripTrailingSentencePunctuation(in: token[s..<e])
            if s < e, isURLLikeToken(token[s..<e]) {
                ranges.append(s..<e)
            }
            scan = destEnd < token.endIndex ? token.index(after: destEnd) : token.endIndex
        }
    }

    private static func hasASCIIPrefix(_ slice: Substring, lowercasePrefix: String) -> Bool {
        var sIdx = slice.startIndex
        for pChar in lowercasePrefix {
            guard sIdx < slice.endIndex else { return false }
            guard let sVal = slice[sIdx].asciiValue, let pVal = pChar.asciiValue else {
                return false
            }
            let lowerS = (sVal >= 65 && sVal <= 90) ? sVal + 32 : sVal
            if lowerS != pVal {
                return false
            }
            sIdx = slice.index(after: sIdx)
        }
        return true
    }

    private static func embeddedURLPrefixCount(in slice: Substring, atDelimiter: Bool) -> Int? {
        for prefix in ["https://", "http://", "mailto:"] {
            if hasASCIIPrefix(slice, lowercasePrefix: prefix) {
                return prefix.count
            }
        }
        if atDelimiter && hasASCIIPrefix(slice, lowercasePrefix: "www.") {
            return 4
        }
        return nil
    }

    private static func collectEmbeddedURLRanges(
        in token: Substring,
        into ranges: inout [Range<String.Index>]
    ) {
        var cursor = token.startIndex
        while cursor < token.endIndex {
            let atDelimiter: Bool
            if cursor == token.startIndex {
                atDelimiter = true
            } else {
                let prev = token[token.index(before: cursor)]
                atDelimiter = !prev.isLetter && !prev.isNumber
            }
            let tail = token[cursor..<token.endIndex]
            guard let prefixCount = embeddedURLPrefixCount(in: tail, atDelimiter: atDelimiter) else {
                cursor = token.index(after: cursor)
                continue
            }
            let afterPrefix = token.index(cursor, offsetBy: prefixCount)
            var parenDepth = 0
            var bracketDepth = 0
            var braceDepth = 0
            var angleDepth = 0
            var urlEnd = token.endIndex
            var idx = afterPrefix
            while idx < token.endIndex {
                let ch = token[idx]
                if ch == "(" {
                    parenDepth += 1
                } else if ch == ")" {
                    if parenDepth == 0 { urlEnd = idx; break }
                    parenDepth -= 1
                } else if ch == "[" {
                    bracketDepth += 1
                } else if ch == "]" {
                    if bracketDepth == 0 { urlEnd = idx; break }
                    bracketDepth -= 1
                } else if ch == "{" {
                    braceDepth += 1
                } else if ch == "}" {
                    if braceDepth == 0 { urlEnd = idx; break }
                    braceDepth -= 1
                } else if ch == "<" {
                    angleDepth += 1
                } else if ch == ">" {
                    if angleDepth == 0 { urlEnd = idx; break }
                    angleDepth -= 1
                } else if ch == "\"" || ch == "'" || ch == "”" || ch == "’" {
                    urlEnd = idx
                    break
                }
                idx = token.index(after: idx)
            }
            let trimmedEnd = stripTrailingSentencePunctuation(in: token[cursor..<urlEnd])
            if trimmedEnd > afterPrefix, isURLLikeToken(token[cursor..<trimmedEnd]) {
                ranges.append(cursor..<trimmedEnd)
                cursor = trimmedEnd
            } else {
                cursor = afterPrefix
            }
        }
    }

    private static func trimmedURLRange(in token: Substring) -> Range<String.Index>? {
        var s = token.startIndex
        var e = token.endIndex
        while s < e && openingDelimiters.contains(token[s]) {
            s = token.index(after: s)
        }
        while e > s {
            let prev = token.index(before: e)
            let ch = token[prev]
            if ch == ")" {
                var opens = 0
                var closes = 0
                for c in token[s..<e] {
                    if c == "(" { opens += 1 } else if c == ")" { closes += 1 }
                }
                if closes > opens {
                    e = prev
                } else {
                    break
                }
            } else if trailingDelimiters.contains(ch) {
                e = prev
            } else {
                break
            }
        }
        guard s < e, isURLLikeToken(token[s..<e]) else { return nil }
        return s..<e
    }

    private static func isURLLikeToken(_ token: Substring) -> Bool {
        let lower = token.lowercased()
        if lower.hasPrefix("http://")
            || lower.hasPrefix("https://")
            || lower.hasPrefix("mailto:")
            || lower.hasPrefix("www.") {
            return true
        }
        guard let sepIdx = token.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) else {
            return false
        }
        let hostWithPort = token[..<sepIdx]
        let hostPart: Substring
        if let colonIdx = hostWithPort.firstIndex(of: ":") {
            hostPart = hostWithPort[..<colonIdx]
            let portText = hostWithPort[hostWithPort.index(after: colonIdx)...]
            guard !portText.isEmpty,
                  portText.count <= 5,
                  portText.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let port = Int(portText),
                  (1...65535).contains(port)
            else {
                return false
            }
        } else {
            hostPart = hostWithPort
        }
        return ProtectedURLHostValidator.isValidHost(hostPart)
    }

    private static func isSentenceInitial(_ range: Range<String.Index>, in text: String) -> Bool {
        var index = range.lowerBound
        while index > text.startIndex {
            index = text.index(before: index)
            let character = text[index]
            if character.isWhitespace || character.isNewline { continue }
            return ".!?".contains(character)
        }
        return true
    }
}
