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

struct CleanupV3FormattingPermissions: Equatable, Sendable {
    let allowPunctuationInsertion: Bool
    let allowLineBreaks: Bool
    let allowBullets: Bool

    init(
        allowPunctuationInsertion: Bool = true,
        allowLineBreaks: Bool = true,
        allowBullets: Bool = true
    ) {
        self.allowPunctuationInsertion = allowPunctuationInsertion
        self.allowLineBreaks = allowLineBreaks
        self.allowBullets = allowBullets
    }
}

/// Schema-3 structural decoder and seam-aware renderer.
///
/// Scoped for Resonant's disfluency pipeline: deletes detected fillers, false starts, and
/// self-corrections while running permanent safety vetoes and repairing punctuation/casing
/// only at deletion seams (`seamOnlyFormatting = true`), leaving Resonant's ITN and
/// punctuation formatters authoritative everywhere else.
enum CleanupV3Decoder {
    private static let closingWrappers: Set<Unicode.Scalar> = [
        "\"", "'", "\u{201d}", "\u{2019}", ")", "]", "}",
    ]
    private static let trailingClauseMarks: Set<Unicode.Scalar> = [
        ",", ".", "?", "!", ";", ":", "\u{2014}", "\u{2013}",
    ]
    private static let rawPunctMarks: Set<Unicode.Scalar> = [
        ",", ".", "?", "!", ";", ":",
    ]
    private static let terminalMarks: Set<Unicode.Scalar> = [
        ".", "?", "!",
    ]

    static func decode(
        atoms: CleanupV3Atoms,
        logits: [CleanupV3Logits],
        config: CleanupV3Config,
        asr: CleanupV3Asr,
        protectedTerms: CleanupV3ProtectedTerms,
        removeFillers: Bool = true,
        removeFalseStarts: Bool = true,
        seamOnlyFormatting: Bool = true,
        formatting: CleanupV3FormattingPermissions = CleanupV3FormattingPermissions()
    ) throws -> (rendered: String, states: [Int], restored: Int) {
        guard atoms.items.count == logits.count else {
            throw CleanupV3Config.ConfigError.invalid("cleanup v3 atom count mismatch")
        }
        var settings = config.decode(for: asr)
        // Resonant runs its own deterministic ITN and punctuation formatters downstream.
        settings.useItn = false

        var emissions = logits.map(\.action)
        if !settings.deleteOpeners || !removeFillers {
            for index in emissions.indices {
                emissions[index][1] = -.infinity
                emissions[index][2] = -.infinity
            }
        }
        if !removeFillers {
            for index in emissions.indices {
                for state in 1...6 {
                    emissions[index][state] = -.infinity
                }
            }
        }
        if !removeFalseStarts {
            for index in emissions.indices {
                for state in 7...14 {
                    emissions[index][state] = -.infinity
                }
            }
        }

        var states = CleanupV3CRF.actionCRF(config.actionCRF, keepBias: settings.keepBias)
            .gated(emissions, floor: settings.minSpanProb)
        var actions = states.map(CleanupV3Action.fromState)
        let paired = states.map { $0 >= 11 }
        let words = atoms.items.map(\.core)
        let restored = CleanupV3Safety.enforce(
            words: words,
            actions: &actions,
            paired: paired,
            terms: protectedTerms
        )
        for index in states.indices where !actions[index].isDelete {
            states[index] = 0
        }
        let rendered = render(
            atoms: atoms,
            logits: logits,
            actions: actions,
            pair: config.punctPair,
            decode: settings,
            asr: asr,
            seamOnlyFormatting: seamOnlyFormatting,
            formatting: formatting
        )
        return (rendered, states, restored)
    }

    private static func winner(_ logits: [Float], floor: Double) -> Int {
        var peak: Float = -.infinity
        for value in logits where value > peak {
            peak = value
        }
        guard peak.isFinite else { return 0 }
        let best = logits.firstIndex(of: peak) ?? 0
        var total = 0.0
        for value in logits {
            total += exp(Double(value - peak))
        }
        return (1.0 / total) >= floor ? best : 0
    }

    static func casing(_ raw: String, edit: Int) -> String {
        let scalars = Array(raw.unicodeScalars)
        guard let first = scalars.first else { return "" }
        switch edit {
        case 1:
            var out = String(first).uppercased()
            var tail = String.UnicodeScalarView()
            tail.append(contentsOf: scalars.dropFirst())
            out.append(String(tail))
            return out
        case 2:
            var out = String(first).lowercased()
            var tail = String.UnicodeScalarView()
            tail.append(contentsOf: scalars.dropFirst())
            out.append(String(tail))
            return out
        case 3:
            return raw.uppercased()
        default:
            return raw
        }
    }

    static func punctuation(core: String, sep: String, edit: Int, next: String?) -> (String, String) {
        if edit == 0 || (next == nil && (edit == 7 || edit == 8)) {
            return (core, sep)
        }
        let scalars = Array(core.unicodeScalars)
        var end = scalars.count
        while end > 0 && closingWrappers.contains(scalars[end - 1]) {
            end -= 1
        }
        var bareEnd = end
        while bareEnd > 0 && trailingClauseMarks.contains(scalars[bareEnd - 1]) {
            bareEnd -= 1
        }
        let bare = string(scalars[0..<bareEnd])
        let suffix = string(scalars[end..<scalars.count])
        let mark: String = switch edit {
        case 2: ","
        case 3: "."
        case 4: "?"
        case 5: "!"
        case 6: ":"
        default: ""
        }
        let out = "\(bare)\(mark)\(suffix)"

        var gapScalars = String.UnicodeScalarView()
        for ch in sep.unicodeScalars where ch != "\u{2014}" && ch != "\u{2013}" && ch != "-" {
            gapScalars.append(ch)
        }
        var gap = String(gapScalars)
        switch edit {
        case 7:
            gap = "\n"
        case 8:
            gap = "\n- "
        default:
            if gap.isEmpty,
               !sep.isEmpty,
               let right = next {
                let rightFirstCJK = right.unicodeScalars.first.map(CleanupV3Atoms.cjk) ?? false
                let bareLastCJK = bare.unicodeScalars.last.map(CleanupV3Atoms.cjk) ?? false
                if !rightFirstCJK && !bareLastCJK {
                    gap.append(" ")
                }
            }
        }
        return (out, gap)
    }

    static func render(
        atoms: CleanupV3Atoms,
        logits: [CleanupV3Logits],
        actions: [CleanupV3Action],
        pair: CleanupV3PairReadout,
        decode: CleanupV3Decode,
        asr: CleanupV3Asr,
        seamOnlyFormatting: Bool = true,
        formatting: CleanupV3FormattingPermissions = CleanupV3FormattingPermissions()
    ) -> String {
        let kept = actions.enumerated().compactMap { index, action in
            action.isDelete ? nil : index
        }
        var out = atoms.leading

        for (m, start) in kept.enumerated() {
            let core = atoms.items[start].core
            let atom = atoms.items[start]
            let next = (m + 1 < kept.count) ? kept[m + 1] : nil
            let right = next ?? actions.count
            let seam = right > start + 1
            let hadDeletedBefore = start > 0 && actions[start - 1].isDelete

            var features = [Float](repeating: 0, count: 131)
            for k in 0..<64 {
                features[k] = logits[start].left[k]
            }
            if let j = next {
                for k in 0..<64 {
                    features[64 + k] = logits[j].right[k]
                }
            }
            features[128] = seam ? 1 : 0
            let hasCommaOrDash = atom.core.hasSuffix(",")
                || atom.trailingSep.contains("\u{2014}")
                || atom.trailingSep.contains("\u{2013}")
                || atom.trailingSep.contains("--")
            features[129] = hasCommaOrDash ? 1 : 0
            let hadDeletedTerminal = ((start + 1) < right) && atoms.items[(start + 1)..<right].contains { deleted in
                endsWithScalar(in: terminalMarks, strippingClosingWrappersFrom: deleted.core)
            }
            features[130] = hadDeletedTerminal ? 1 : 0

            var scores = [Float](repeating: 0, count: 9)
            for row in 0..<9 {
                var sum = pair.bias[row]
                let weights = pair.weight[row]
                for col in 0..<131 {
                    sum += weights[col] * features[col]
                }
                scores[row] = sum
            }

            let rawPunct = endsWithScalar(in: rawPunctMarks, strippingClosingWrappersFrom: atom.core)
                || atom.trailingSep.contains("\u{2014}")
                || atom.trailingSep.contains("\u{2013}")
                || atom.trailingSep.contains("--")

            for edit in 1..<9 {
                let asrAllowed: Bool
                if asr.punctuated {
                    asrAllowed = (seam || (!seamOnlyFormatting && rawPunct)) && (1...4).contains(edit)
                } else {
                    asrAllowed = seam || (!seamOnlyFormatting && !rawPunct && (2...4).contains(edit))
                }
                let settingAllowed: Bool = switch edit {
                case 1:
                    true
                case 2...6:
                    formatting.allowPunctuationInsertion
                case 7:
                    formatting.allowLineBreaks
                case 8:
                    formatting.allowBullets
                default:
                    false
                }
                let allowed = asrAllowed && settingAllowed
                if !allowed || (next == nil && (edit == 7 || edit == 8)) {
                    scores[edit] = -.infinity
                }
            }

            let surfaceLocked = CleanupV3Safety.surfaceLocked(core)
            let punctFloor = (asr.punctuated && !seam)
                ? Double(decode.minNonseamPunctEditProb)
                : decode.minPunctEditProb
            let punctEdit: Int
            if surfaceLocked || (seamOnlyFormatting && !seam) {
                punctEdit = 0
            } else {
                punctEdit = winner(scores, floor: punctFloor)
            }

            let caseLocked = CleanupV3Safety.caseLocked(core)
            let caseEdit: Int
            if caseLocked || (seamOnlyFormatting && !hadDeletedBefore) {
                caseEdit = 0
            } else {
                caseEdit = winner(logits[start].casing, floor: decode.minCaseEditProb)
            }

            let casedCore = casing(core, edit: caseEdit)
            let trailing = (next == nil && seam)
                ? (atoms.items.last?.trailingSep ?? atom.trailingSep)
                : atom.trailingSep
            let (finalCore, sep) = punctuation(
                core: casedCore,
                sep: trailing,
                edit: punctEdit,
                next: next.map { atoms.items[$0].core }
            )
            out.append(finalCore)
            out.append(sep)
        }

        return out
    }

    private static func endsWithScalar(
        in set: Set<Unicode.Scalar>,
        strippingClosingWrappersFrom text: String
    ) -> Bool {
        let scalars = Array(text.unicodeScalars)
        var end = scalars.count
        while end > 0 && closingWrappers.contains(scalars[end - 1]) {
            end -= 1
        }
        guard end > 0 else { return false }
        return set.contains(scalars[end - 1])
    }

    private static func string(_ slice: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: slice)
        return String(view)
    }
}
