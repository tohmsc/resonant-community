// Adapted from anomalyco/hex (MIT License)
//
// Copyright (c) 2026 Christopher Langton
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import Foundation

/// Vocabulary protection shared with the schema-3 safety kernel.
struct CleanupV3ProtectedTerms: Equatable, Sendable {
    private let terms: Set<String>

    init(_ rawTerms: [String] = []) {
        var collected: Set<String> = []
        for phrase in rawTerms {
            for piece in phrase.split(whereSeparator: { $0.unicodeScalars.allSatisfy(\.properties.isWhitespace) }) {
                let normalized = Self.bare(String(piece))
                if normalized.unicodeScalars.count >= 2 {
                    collected.insert(normalized)
                }
            }
        }
        self.terms = collected
    }

    func contains(_ word: String) -> Bool {
        terms.contains(Self.bare(word))
    }

    static func bare(_ word: String) -> String {
        let lowered = word.lowercased().precomposedStringWithCanonicalMapping
        let scalars = Array(lowered.unicodeScalars)
        var start = 0
        while start < scalars.count {
            let ch = scalars[start]
            if isWordScalar(ch) || ch == "$" || ch == "#" { break }
            start += 1
        }
        var end = scalars.count
        while end > start {
            let ch = scalars[end - 1]
            if isWordScalar(ch) || ch == "%" { break }
            end -= 1
        }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start..<end])
        return String(view)
    }

    fileprivate static func isNumericScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber:
            true
        default:
            false
        }
    }

    fileprivate static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || isNumericScalar(scalar) || scalar == "_"
    }
}

/// Permanent pure safety invariants for Cleanup Tagger v3 (`safety.rs` + `CleanupV3Safety.swift`).
enum CleanupV3Safety {
    private static let fullwidthPunct: Set<Unicode.Scalar> = [
        "。", "、", "，", "！", "？", "：", "；",
    ]
    private static let codeSurfaceMarks: Set<Unicode.Scalar> = [
        "@", "/", "\\", "_", "`", "-",
    ]
    private static let closingWrappers: Set<Unicode.Scalar> = [
        "\"", "'", "\u{201d}", "\u{2019}", ")", "]", "}", "\u{00bb}",
    ]
    private static let openingWrappers: Set<Unicode.Scalar> = [
        "\"", "'", "(", "[", "{", "\u{201c}", "\u{2018}", "\u{00ab}",
    ]
    private static let terminalMarks: Set<Unicode.Scalar> = [
        ".", "?", "!", "。", "？", "！",
    ]
    private static let negations: Set<String> = [
        "no", "not", "never", "none", "nothing", "nobody", "cannot", "neither", "nor", "without",
    ]
    private static let vocalBackchannels: Set<String> = [
        "uh-huh", "mm-hmm", "mm-hm", "uh-uh",
    ]
    private static let quotativeLeft: Set<String> = [
        "am", "is", "are", "was", "were", "be", "been",
        "i'm", "he's", "she's", "it's", "we're", "they're", "you're",
        "say", "says", "said", "go", "goes", "went",
    ]
    private static let quotativeRight: Set<String> = [
        "i", "we", "you", "he", "she", "they", "it",
        "let's", "wait", "stop", "hey", "wow", "oh", "what", "why", "how",
    ]
    private static let spokenNumberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
        "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy",
        "eighty", "ninety", "hundred", "thousand", "million", "billion",
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth",
        "tenth", "eleventh", "twelfth",
    ]

    /// Lowercase, NFC-normalized token with leading/trailing non-alphanumeric scalars stripped,
    /// preserving internal apostrophes and hyphens (e.g., `"Don't,"` -> `"don't"`, `"uh-huh"` -> `"uh-huh"`).
    static func normalizeToken(_ word: String) -> String {
        let lowered = word.lowercased().precomposedStringWithCanonicalMapping
        let scalars = Array(lowered.unicodeScalars)
        var start = 0
        while start < scalars.count && !isAlphanumeric(scalars[start]) {
            start += 1
        }
        var end = scalars.count
        while end > start && !isAlphanumeric(scalars[end - 1]) {
            end -= 1
        }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start..<end])
        return String(view)
    }

    static func surfaceLocked(_ word: String) -> Bool {
        let scalars = Array(word.unicodeScalars)
        if scalars.contains(where: CleanupV3Atoms.cjk)
            || scalars.contains(where: { fullwidthPunct.contains($0) })
            || scalars.contains(where: { codeSurfaceMarks.contains($0) })
            || word.hasPrefix("--") {
            return true
        }
        let hasNumeric = scalars.contains(where: CleanupV3ProtectedTerms.isNumericScalar)
        if hasNumeric {
            let normalized = normalizeToken(word)
            let allAsciiDigits = !normalized.isEmpty
                && normalized.unicodeScalars.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
            if !allAsciiDigits {
                return true
            }
        }
        if zip(scalars, scalars.dropFirst()).contains(where: { $0.properties.isLowercase && $1.properties.isUppercase }) {
            return true
        }
        if word.contains(".") {
            let alnumParts = word.split(separator: ".", omittingEmptySubsequences: false).filter { part in
                part.unicodeScalars.contains(where: isAlphanumeric)
            }
            if alnumParts.count > 1 {
                return true
            }
        }
        return false
    }

    static func caseLocked(_ word: String) -> Bool {
        surfaceLocked(word) || word.unicodeScalars.contains(where: CleanupV3ProtectedTerms.isNumericScalar)
    }

    private static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || CleanupV3ProtectedTerms.isNumericScalar(scalar)
    }

    private static func isNegation(_ bare: String) -> Bool {
        negations.contains(bare) || bare.hasSuffix("n't")
    }

    private static func isProtected(_ word: String, terms: CleanupV3ProtectedTerms) -> Bool {
        let bare = normalizeToken(word).replacingOccurrences(of: "\u{2019}", with: "'")
        if vocalBackchannels.contains(bare) {
            return terms.contains(word)
        }
        return terms.contains(word)
            || caseLocked(word)
            || word.unicodeScalars.contains(where: CleanupV3Atoms.cjk)
            || word.contains("-")
            || isNegation(bare)
    }

    private static func endsTerminal(_ word: String) -> Bool {
        let scalars = Array(word.unicodeScalars)
        var end = scalars.count
        while end > 0 && closingWrappers.contains(scalars[end - 1]) {
            end -= 1
        }
        guard end > 0 else { return false }
        return terminalMarks.contains(scalars[end - 1])
    }

    private static func endsClauseSeparator(_ word: String) -> Bool {
        let scalars = Array(word.unicodeScalars)
        var end = scalars.count
        while end > 0 && closingWrappers.contains(scalars[end - 1]) {
            end -= 1
        }
        guard end > 0 else { return false }
        return scalars[end - 1] == ";" || scalars[end - 1] == ":"
    }

    private static func startsUppercaseLetter(_ word: String) -> Bool {
        let scalars = Array(word.unicodeScalars)
        var start = 0
        while start < scalars.count && openingWrappers.contains(scalars[start]) {
            start += 1
        }
        guard start < scalars.count else { return false }
        return scalars[start].properties.isUppercase
    }

    private static func isQuotative(_ words: [String], at index: Int) -> Bool {
        guard index > 0, index + 1 < words.count, normalizeToken(words[index]) == "like" else {
            return false
        }
        let left = normalizeToken(words[index - 1]).replacingOccurrences(of: "\u{2019}", with: "'")
        let right = normalizeToken(words[index + 1]).replacingOccurrences(of: "\u{2019}", with: "'")
        guard quotativeLeft.contains(left) else { return false }
        let nextWord = words[index + 1]
        if let first = nextWord.unicodeScalars.first, first == "\"" || first == "\u{201c}" || first == "\u{2018}" {
            return true
        }
        return quotativeRight.contains(right)
    }

    /// Emphatic auxiliary or transitive verb `"like"` (`"I do like the..."`, `"you actually like it"`).
    private static func grammaticalVerbLike(_ words: [String], at index: Int) -> Bool {
        guard index > 0, index + 1 < words.count, normalizeToken(words[index]) == "like" else {
            return false
        }
        let prevRaw = words[index - 1]
        guard let prevLast = prevRaw.unicodeScalars.last,
              isAlphanumeric(prevLast) || prevLast == "'" || prevLast == "\u{2019}" else {
            return false
        }
        let left = normalizeToken(prevRaw).replacingOccurrences(of: "\u{2019}", with: "'")
        let right = normalizeToken(words[index + 1]).replacingOccurrences(of: "\u{2019}", with: "'")
        let isGerund = right.count >= 5
            && right.hasSuffix("ing")
            && !["anything", "everything", "nothing", "something"].contains(right)
        let definiteObjects: Set<String> = [
            "the", "this", "that", "these", "those", "it", "them", "him", "her",
            "us", "me", "you", "my", "our", "your", "his", "its", "their",
        ]
        let isDefiniteObjOrGerund = isGerund || definiteObjects.contains(right)
        let isAnyNPOrGerund = isDefiniteObjOrGerund || right == "a" || right == "an"
        let prev2: String? = if index >= 2,
                                let last = words[index - 2].unicodeScalars.last,
                                isAlphanumeric(last) || last == "'" || last == "\u{2019}" {
            normalizeToken(words[index - 2]).replacingOccurrences(of: "\u{2019}", with: "'")
        } else {
            nil
        }

        switch left {
        case "don't", "doesn't", "didn't":
            return isAnyNPOrGerund
        case "do", "does", "did":
            let modalBlocked: Set<String> = [
                "to", "let's", "lets", "can", "could", "will", "would", "shall", "should", "may", "might", "must",
            ]
            return isDefiniteObjOrGerund && prev2.map { !modalBlocked.contains($0) } ?? false
        case "actually", "really":
            let pronouns: Set<String> = ["i", "you", "we", "they", "who"]
            return isAnyNPOrGerund && prev2.map { pronouns.contains($0) } ?? false
        default:
            return false
        }
    }

    private static func subordinateIMean(_ words: [String], actions: [CleanupV3Action], at index: Int) -> Bool {
        guard index > 0, index + 1 < words.count,
              actions[index] == .deleteFiller,
              actions[index + 1] == .deleteFiller,
              normalizeToken(words[index]) == "i",
              normalizeToken(words[index + 1]) == "mean",
              let prevLast = words[index - 1].unicodeScalars.last,
              isAlphanumeric(prevLast) else {
            return false
        }
        return ["when", "whenever", "what", "whatever", "if"].contains(normalizeToken(words[index - 1]))
    }

    private static func idiomaticLaLa(_ words: [String], at index: Int) -> Bool {
        guard normalizeToken(words[index]) == "la" else { return false }
        let nextIsLa = (index + 1 < words.count) && normalizeToken(words[index + 1]) == "la"
        let prevIsLa = index > 0 && normalizeToken(words[index - 1]) == "la"
        return nextIsLa || prevIsLa
    }

    private static func clauseBoundaryRepeat(_ words: [String], start: Int, end: Int) -> Bool {
        guard end - start == 1, start > 0, end + 1 < words.count else { return false }
        let word = words[start]
        guard word.hasSuffix(",") else { return false }
        let bare = normalizeToken(word)
        guard ["it", "that", "this"].contains(bare), normalizeToken(words[end]) == bare else {
            return false
        }
        let prevRaw = words[start - 1]
        guard let prevLast = prevRaw.unicodeScalars.last, isAlphanumeric(prevLast) else {
            return false
        }
        let prev = normalizeToken(prevRaw)
        let blockedPrev: Set<String> = [
            "and", "but", "or", "nor", "so", "yet", "if", "when", "whenever", "while",
            "because", "since", "although", "though", "unless", "until", "whereas",
            "whether", "where", "i", "you", "he", "she", "we", "they", "who",
            "the", "a", "an", "am", "is", "are", "was", "were",
        ]
        if blockedPrev.contains(prev) { return false }
        if start == 1 && ["at", "by", "for", "from", "in", "of", "on", "to", "with"].contains(prev) {
            return false
        }
        let next2 = normalizeToken(words[end + 1]).replacingOccurrences(of: "\u{2019}", with: "'")
        let blockedNext2: Set<String> = [
            "i", "you", "he", "she", "we", "they", "the", "a", "an",
            "my", "our", "your", "his", "her", "their",
        ]
        return !blockedNext2.contains(next2)
    }

    private static func clauseFinalActually(
        _ words: [String],
        actions: [CleanupV3Action],
        start: Int,
        end: Int
    ) -> Bool {
        guard end - start >= 2,
              (start..<end).contains(where: { actions[$0] == .deleteCorrection }),
              normalizeToken(words[end - 1]) == "actually" else {
            return false
        }
        return end == words.count
            || endsTerminal(words[end - 1])
            || endsClauseSeparator(words[end - 1])
    }

    private static func pairedReplacementAllows(
        _ words: [String],
        start: Int,
        end: Int,
        index: Int,
        terms: CleanupV3ProtectedTerms
    ) -> Bool {
        guard end < words.count else { return false }
        let word = words[index]
        let bare = normalizeToken(word).replacingOccurrences(of: "\u{2019}", with: "'")
        let right = words[end]
        let rightBare = normalizeToken(right).replacingOccurrences(of: "\u{2019}", with: "'")
        if isNegation(bare) {
            let cueNo = bare == "no"
                && !["what", "why", "how", "where", "who", "when"].contains(rightBare)
                && (start..<end).contains { j in
                    ["wait", "sorry", "mean", "meant", "instead", "rather"].contains(normalizeToken(words[j]))
                }
            if !cueNo && !isNegation(rightBare) {
                return false
            }
        }
        if word.unicodeScalars.contains(where: CleanupV3ProtectedTerms.isNumericScalar)
            && !right.unicodeScalars.contains(where: CleanupV3ProtectedTerms.isNumericScalar)
            && !spokenNumberWords.contains(rightBare) {
            return false
        }
        if word.unicodeScalars.contains(where: CleanupV3Atoms.cjk)
            && !right.unicodeScalars.contains(where: CleanupV3Atoms.cjk) {
            return false
        }
        if (surfaceLocked(word) || word.contains("-"))
            && !surfaceLocked(right)
            && !right.contains("-")
            && !(startsUppercaseLetter(word) && startsUppercaseLetter(right)) {
            return false
        }
        if terms.contains(word)
            && !terms.contains(right)
            && !surfaceLocked(right)
            && !(startsUppercaseLetter(word) && startsUppercaseLetter(right)) {
            return false
        }
        return true
    }

    private static func repeatedMask(
        _ words: [String],
        actions: [CleanupV3Action],
        start: Int,
        end: Int
    ) -> [Bool] {
        let len = end - start
        var validTail = [Bool](repeating: false, count: len + 1)
        var stepEnd = [(Int, Bool)?](repeating: nil, count: len)
        validTail[len] = true
        if len > 0 {
            for off in stride(from: len - 1, through: 0, by: -1) {
                let idx = start + off
                if actions[idx] == .deleteFiller && validTail[off + 1] {
                    validTail[off] = true
                    stepEnd[off] = (off + 1, false)
                    continue
                }
                for nextOff in stride(from: len, through: off + 1, by: -1) {
                    guard validTail[nextOff] else { continue }
                    let n = nextOff - off
                    guard end + n <= words.count,
                          actions[end..<(end + n)].allSatisfy({ !$0.isDelete }),
                          zip(words[idx..<(start + nextOff)], words[end..<(end + n)]).allSatisfy({ a, b in
                              let na = normalizeToken(a)
                              return !na.isEmpty && na == normalizeToken(b)
                          }),
                          !(n == 1 && ["no", "not", "never"].contains(normalizeToken(words[idx]))) else {
                        continue
                    }
                    validTail[off] = true
                    stepEnd[off] = (nextOff, true)
                    break
                }
            }
        }
        var mask = [Bool](repeating: false, count: len)
        if var cur = (0..<len).first(where: { validTail[$0] }) {
            while cur < stepEnd.count, let step = stepEnd[cur] {
                if step.1 {
                    for pos in cur..<step.0 {
                        mask[pos] = true
                    }
                }
                cur = step.0
            }
        }
        return mask
    }

    @discardableResult
    static func enforce(
        words: [String],
        actions: inout [CleanupV3Action],
        paired: [Bool],
        terms: CleanupV3ProtectedTerms
    ) -> Int {
        var restored = 0
        var start = 0
        while start < actions.count {
            guard actions[start].isDelete else {
                start += 1
                continue
            }
            let kind = actions[start]
            let end: Int
            if kind == .deleteFiller || kind == .deleteOpener {
                end = (start..<actions.count).first(where: { actions[$0] != kind }) ?? actions.count
            } else {
                end = (start..<actions.count).first(where: { !actions[$0].isDelete }) ?? actions.count
            }

            let prevKept = (0..<start).reversed().first(where: { !actions[$0].isDelete })
            if let p = prevKept, !endsTerminal(words[p]),
               let termIdx = (start..<end).first(where: { endsTerminal(words[$0]) }),
               !(start...termIdx).allSatisfy({ actions[$0] == .deleteFiller }) {
                let n = termIdx + 1 - start
                let exactRepeat = end + n <= words.count
                    && actions[end..<(end + n)].allSatisfy({ !$0.isDelete })
                    && zip(words[start...termIdx], words[end..<(end + n)]).allSatisfy({ a, b in
                        let na = normalizeToken(a)
                        return !na.isEmpty && na == normalizeToken(b)
                    })
                    && !(n == 1 && (["no", "not", "never"].contains(normalizeToken(words[start]))
                        || !endsTerminal(words[end])))
                if !exactRepeat {
                    for index in start...termIdx {
                        actions[index] = .keep
                    }
                    restored += n
                    start = termIdx + 1
                    continue
                }
            }

            let len = end - start
            let spanPaired = start == 0 || !paired[start - 1] || actions[start - 1].isDelete
            let repeated = repeatedMask(words, actions: actions, start: start, end: end)
            let veto = clauseFinalActually(words, actions: actions, start: start, end: end)
                || clauseBoundaryRepeat(words, start: start, end: end)
                || (start..<end).contains { i in
                    ((isQuotative(words, at: i) || grammaticalVerbLike(words, at: i)) && actions[i].isDelete)
                        || idiomaticLaLa(words, at: i)
                        || (!repeated[i - start]
                            && isProtected(words[i], terms: terms)
                            && !(spanPaired && paired[i] && pairedReplacementAllows(words, start: start, end: end, index: i, terms: terms)))
                }

            if veto {
                for index in start..<end {
                    actions[index] = .keep
                }
                restored += len
            } else {
                for i in start..<end where subordinateIMean(words, actions: actions, at: i) {
                    actions[i] = .keep
                    actions[i + 1] = .keep
                    restored += 2
                }
            }
            start = end
        }

        if !actions.isEmpty && actions.allSatisfy(\.isDelete) {
            restored += actions.count
            for index in actions.indices {
                actions[index] = .keep
            }
        }
        return restored
    }
}
